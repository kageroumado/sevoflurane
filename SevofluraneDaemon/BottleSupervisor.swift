import Foundation
import os

/// Keeps the bottled Steam client alive, in the process that outlives the app.
///
/// The client is healthy only when CDP answers *and* lists the
/// `SharedJSContext` page; a port without it is a half-wedged client. A new
/// client invalidates CLIENT_SESSION and the transport ports, so recovery ends
/// by reloading the app's page through the bridge's 302. Everything the page
/// owns crosses ``AppLink``; with no app attached the cycle still keeps the
/// client alive.
@MainActor
final class BottleSupervisor {
    typealias Health = SupervisorHealth
    typealias Fault = SupervisorFault
    typealias BootPhase = SupervisorBootPhase
    typealias HealthInputs = SupervisorHealthInputs

    private(set) var health: Health = .starting

    /// Called whenever the verdict moves.
    var onHealthChange: ((Health) -> Void)?

    /// Whether the client has answered since this daemon started or last
    /// quit; until then every failure is the first launch still happening.
    var hasSeenClientUp = false
    /// Whether this boot has looked for a wineserver that answers no one.
    var checkedForStaleServer = false
    /// Adopted programs whose launch is under way, from request to spawn, so a
    /// request meanwhile starts no second copy (a first companion launch takes
    /// up to a minute).
    var programsStarting: Set<Int> = []
    /// When each adopted program was last spawned. Until `pgrep` sees it or a
    /// minute passes, a new request is an extra click: the process takes
    /// seconds to appear under Rosetta.
    var programsSpawnedAt: [Int: ContinuousClock.Instant] = [:]
    /// The watch that hands the bottle back its renderer (``watchLaunchRenderer()``).
    var launchRendererWatch: Task<Void, Never>?
    /// Seconds into a boot before Wine's log is read for "cannot connect":
    /// a launcher that cannot reach its server says so within a few seconds.
    static let staleServerCheckAfter = 12
    /// Whether this session's client has been healthy once: what tells a
    /// launch from a recovery, in the verdict and in the log.
    var hasBeenHealthy = false

    private var isPaused = false

    /// Whether anyone wants a client. Until an app attaches, a control verb
    /// arrives or a running client is adopted, the cycle launches nothing;
    /// otherwise the probe after a quit would relaunch the bottle.
    var wantsClient = false
    var restartPhase = ""
    private var progressPhase: String?
    private var lastProbe: ClientLifecycle.ClientState = .down
    private var pageServicesUp = false
    var fault: Fault?
    private var boot: BootPhase = .idle
    /// When the current boot phase began: `.awaitingClient` and
    /// `.awaitingServices` have budgets of their own, so each starts a clock.
    private var bootBegan: ContinuousClock.Instant?

    private var healthInputs: HealthInputs {
        HealthInputs(
            isPaused: isPaused || !wantsClient,
            isRestarting: isRestarting,
            restartPhase: restartPhase,
            progressPhase: progressPhase ?? boot.progressText(elapsedSeconds: bootSeconds),
            isPageBooting: boot == .pageBooting,
            lastProbe: lastProbe,
            pageServicesUp: pageServicesUp,
            hasBeenHealthy: hasBeenHealthy,
            isAwaitingSignIn: isAwaitingSignIn,
            fault: fault,
        )
    }

    /// Re-derives health from the current inputs; every input change ends here.
    func refreshHealth() {
        let derived = Health.evaluate(healthInputs)
        guard health != derived else { return }
        health = derived
        if derived == .healthy { PerfProbe.poi.emitEvent("Healthy") }
        onHealthChange?(derived)
    }

    /// How long the current boot phase has been running.
    private var bootSeconds: Int {
        guard let bootBegan else { return 0 }
        return Int(bootBegan.duration(to: .now).components.seconds)
    }

    /// The clocks the cycle keeps, in seconds, as they stand on an idle Mac.
    /// The cycle reads them through ``patient(_:)``.
    private enum Timing {
        /// How long a launch has to bring CDP up before it is a failure.
        static let clientBoot = 180
        /// How long Steam's own services have to initialize before the page
        /// is booted without them.
        static let clientServices = 120
        /// How long a page that answers with no services is left alone.
        static let servicesGrace = 90
        /// How long a live client's DevTools server may stay mute before the
        /// client counts as down.
        static let muteClient = 30
    }

    // MARK: - The Mac the client runs on

    /// The Mac's load, read at every probe; the clocks stretch by
    /// ``HostPressure/patience`` under it.
    private(set) var pressure = HostPressure()
    private let pressureSampler = HostPressureSampler()
    var onPressureChange: ((HostPressure) -> Void)?

    /// A clock of ``Timing`` as it stands under the current pressure.
    private func patient(_ seconds: Int) -> Int {
        Int((Double(seconds) * pressure.patience).rounded())
    }

    /// Waits for healthy within a boot's clocks at the current load; false when
    /// the clocks ran out, supervision paused, or the supervisor gave up.
    func waitForHealthy() async -> Bool {
        let began = ContinuousClock.now
        while began.duration(to: .now)
            < .seconds(patient(Timing.clientBoot + Timing.clientServices + Timing.servicesGrace)) {
            switch health {
            case .healthy: return true
            case .gaveUp, .paused: return false
            default: try? await Task.sleep(for: .seconds(1))
            }
        }
        return health == .healthy
    }

    /// The reason for a restart or a fault, with the Mac's state beside it
    /// where that state is part of the story.
    private func withPressure(_ reason: String) -> String {
        guard pressure.isElevated else { return reason }
        return "\(reason) — on a loaded Mac: \(pressure.causes.joined(separator: "; "))"
    }

    /// Rising pressure counts at once so clocks stretch before they run out;
    /// falling pressure counts only once it has held.
    private func samplePressure() async {
        // Off the actor: a reading takes 10 ms idle, 60 ms at a loaded p95.
        let reading = await pressureSampler.sampleOffActor()
        if reading.patience < pressure.patience || (!reading.isElevated && pressure.isElevated) {
            calmerReadings += 1
            guard calmerReadings >= Self.calmerReadingsToSettle else { return }
        }
        calmerReadings = 0
        let before = pressure
        pressure = reading
        guard reading.rounded != before.rounded else { return }
        if reading.isElevated != before.isElevated || reading.patience != before.patience {
            log.log(.supervisor, reading.sentence.map {
                "host: \($0) Waits are \(Int(reading.patience))× as long."
            } ?? "host: back to ordinary levels")
        }
        onPressureChange?(reading)
    }

    private var calmerReadings = 0
    /// About fifteen seconds of probes.
    private static let calmerReadingsToSettle = 5

    // MARK: - The Steam session

    /// The client's connection log, followed at the probe cadence: the only
    /// place that says the account signed in elsewhere, after which Steam
    /// never reconnects.
    private var connectionLog: SteamConnectionLog.Follower?
    /// Called when the session is lost to another sign-in or comes back.
    var onSessionChange: ((SteamSessionLoss?) -> Void)?

    /// The session lost to another sign-in of the account. It sits beside the
    /// verdict: a restart would sign the other client out.
    var sessionLoss: SteamSessionLoss? {
        connectionLog?.loss
    }

    private func followConnectionLog() {
        let before = sessionLoss
        let file = SteamBottle.connectionLog
        if connectionLog?.file != file { connectionLog = SteamConnectionLog.Follower(file: file) }
        _ = connectionLog?.read()
        let after = sessionLoss
        guard after != before else { return }
        if let after {
            log.log(
                .client,
                "Steam was signed out: \(after.account) signed in on another client "
                    + "('\(after.reason.logWords)' at \(after.date.formatted(date: .omitted, time: .standard))) "
                    + "— Steam does not reconnect by itself",
            )
        } else {
            log.log(.client, "Steam is signed in again")
        }
        onSessionChange?(after)
    }

    var statusText: String {
        health.statusText
    }

    /// The app's half of supervision: the page, Steam's popups, and the
    /// bridge's socket to the client.
    let app: AppLink
    let log = EventLog.shared

    /// Whether the machine waits on a human to sign in: the page holds Steam's
    /// login popup, or the client's boot showed its sign-in window. Every
    /// recovery timer consults this, because a reload over the login window
    /// quits Steam.
    var isAwaitingSignIn: Bool {
        app.facts.isAwaitingSignIn || clientShowsLoginWindow
    }

    /// Hands the signed-out state to the page once its login popup exists.
    private func refreshSignInState() {
        if app.facts.isAwaitingSignIn { clientShowsLoginWindow = false }
    }

    private var loop: Task<Void, Never>?
    var clientFailures = 0
    /// The current run of client-probe failures, with its duration and the
    /// pressure met (``ClientOutage``).
    private var outage: ClientOutage?
    /// A game window is on screen (from the probe's window scan).
    private var gameIsUp = false
    private var probeCycleCount = 0
    private var pageFailures = 0
    /// Reloads given to the current page outage; after two, the next try
    /// rebuilds the web view.
    private var pageReloads = 0
    /// When the client was last asked a question its main thread answers, and
    /// how many in a row it left unanswered.
    var lastNativeProbe = Date.distantPast
    var nativeSilences = 0
    /// When the first question of the current run of silences went unanswered.
    var nativeSilentSince: Date?
    /// Whether the last main-thread probe got no answer from the page, so the
    /// next one that does not is not logged again.
    var nativeProbeUnanswered = false
    /// Whether the current stall was already swept, sampled and reported
    /// during a game, so later probes neither repeat that nor log it again.
    var stuckReported = false
    var isRestarting = false
    /// A restart asked for mid-ladder, with its reason; the ladder runs again
    /// from the top instead of finishing the old boot.
    var restartAgain: String?
    /// An engine or bottle to move onto once the ladder has the running
    /// client down (``switchEngine(to:bottle:)``).
    var pendingSwitch: EngineSwitch?
    /// A shader-cache clear the next ladder pass makes between its stop and
    /// its launch (``clearShaderCache()``).
    var pendingShaderCacheClear = false
    /// The provisioning failure the log has already named.
    var reportedProvisioningBlock: String?
    /// The prefix outside Sevoflurane's bottles whose client the log has
    /// already named as holding the CDP port.
    var reportedOutsideClient: String?
    /// Callers of ``ladderFinished()`` waiting for the running ladder.
    var ladderWaiters: [CheckedContinuation<Void, Never>] = []
    struct EngineSwitch {
        let engine: Engine
        let bottle: String?
        /// Whether the switch becomes the stored choice. A switch the ladder
        /// found on disk by itself leaves an unnamed choice unnamed.
        var persists = true
    }
    var recentRestarts: [Date] = []
    /// The restart whose boot is not classified yet; a boot that ends at the
    /// login window takes it back out of the crash-loop budget.
    var pendingRestart: Date?
    /// The client's own sign-in window, seen by the boot's popup sweep. It
    /// ends the wait for services, which a signed-out client never initializes.
    var clientShowsLoginWindow = false
    private var lastPageRecovery = Date.distantPast
    /// Whether the current services outage already got its one page reload —
    /// the next escalation is a client restart.
    private var serviceRecoveryTried = false
    /// Whether this daemon already sampled a client whose services never
    /// came up. One episode names the wait; every later restart repeats it.
    private var servicesEvidenceKept = false
    /// Whether the current crash loop already got its one hygiene pass
    /// (htmlcache purge + headless client repair) — the next stop is `gaveUp`.
    var hygieneTried = false
    /// Whether the login window was up last cycle; its going away with the
    /// services down means sign-in just finished and the page needs a reload.
    private var wasAwaitingSignIn = false
    /// Why the library opens by itself once everything is healthy; the reason
    /// picks the log line.
    private var showLibraryOnHealthy: LibraryOpening?
    /// What armed the automatic library opening.
    enum LibraryOpening: Equatable, Sendable {
        /// A person opened Sevoflurane and came for the window.
        case theUserOpenedTheApp
        /// Sign-in completed; ending in silence reads as a crash.
        case signInFinished

        var note: String {
            switch self {
            case .theUserOpenedTheApp: "the client is up — opening Steam's window"
            case .signInFinished: "sign-in finished — opening the library"
            }
        }
    }

    /// Puts Steam's window on screen as soon as the client is healthy.
    func showLibraryWhenHealthy(_ reason: LibraryOpening = .theUserOpenedTheApp) {
        showLibraryOnHealthy = reason
    }

    /// Dedupes the "Wine window visible" log line across probe cycles.
    private var wineWindowsVisible = false
    /// When the current client launch began, for the boot-audit line at the
    /// healthy transition.
    var clientStartedAt: ContinuousClock.Instant?
    /// ``clientStartedAt`` on the wall clock, which dump file dates are on.
    private var clientLaunchDate: Date? {
        clientStartedAt.map { started in
            let elapsed = (ContinuousClock.now - started).components
            return Date.now.addingTimeInterval(-(Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18))
        }
    }
    /// Set once quit teardown begins; blocks every path that could relaunch
    /// the client mid-teardown.
    var isQuitting = false

    init(app: AppLink) {
        self.app = app
    }

    /// Why the probe cycle woke.
    ///
    /// Every observable death wakes the cycle; the interval is a ceiling on
    /// how long an unobservable change can hide.
    nonisolated enum Wake: Equatable, Sendable {
        case tick
        case launcherExited(Int32)
        /// The bridge lost its transport to the client, which it sees before
        /// the launcher exits.
        case clientConnectionLost
        /// A control verb asked for a cycle rather than waiting one out.
        case control(String)
        case gameWindowChanged

        /// What the log says when this wake starts a cycle; nil for a tick.
        var note: String? {
            switch self {
            case .tick: nil
            case let .launcherExited(status): "the wine launcher exited (status \(status))"
            case .clientConnectionLost: "the client's transport closed"
            case let .control(verb): verb
            case .gameWindowChanged: "a game window appeared or went away"
            }
        }
    }

    private var wakeups: AsyncStream<Wake>.Continuation?
    private var pendingTick: Task<Void, Never>?

    func start() {
        // A launch's renderer from before this helper started still holds the bottle.
        watchLaunchRenderer()
        guard loop == nil else { return }
        // The page the app just booted needs time to reach the bridge before
        // an unanswered probe means anything.
        lastPageRecovery = .now
        // One buffered wake: a burst that lands during a cycle runs one more
        // cycle, not one per wake. `probe()` reads the world, never the reason.
        let (wakes, continuation) = AsyncStream<Wake>.makeStream(
            bufferingPolicy: .bufferingNewest(1),
        )
        wakeups = continuation
        // The launcher's termination handler runs on its own queue.
        ClientLifecycle.clientDidExit = { [weak self] status in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.wake(.launcherExited(status)) }
            }
        }
        log.log(.supervisor, "supervision started (probing CDP :\(BridgePorts.cdp), bridge :\(BridgePorts.steamUI))")
        loop = Task(name: "Client supervision") { [weak self] in
            for await _ in wakes {
                guard let self else { return }
                await probe()
                scheduleTick()
            }
        }
        wake(.tick)
    }

    /// A new app process is rendering Steam: the recovery clocks restart, so
    /// its new page is not judged by a grace that ran out while no app ran.
    func appDidAttach() {
        lastPageRecovery = .now
        pageFailures = 0
        pageReloads = 0
        serviceRecoveryTried = false
        refreshHealth()
    }

    /// Something asked for a client; the first ask starts a cycle at once.
    func wantClient(because reason: String) {
        guard !wantsClient else { return }
        wantsClient = true
        log.log(.supervisor, "supervision is live: \(reason)")
        refreshHealth()
        wake(.control(reason))
    }

    /// Runs a cycle as soon as the current one ends; wakes that arrive during
    /// a cycle share the next one. Each is logged as it arrives.
    func wake(_ reason: Wake) {
        if let note = reason.note {
            log.log(.supervisor, "probe cycle woken: \(note)")
        }
        wakeups?.yield(reason)
    }

    /// Arms the next tick at the current interval, re-read after every cycle.
    private func scheduleTick() {
        pendingTick?.cancel()
        let interval = probeInterval
        pendingTick = Task(name: "Probe tick") { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            self?.wake(.tick)
        }
    }

    /// The probe cadence: quick while converging or recovering, relaxed while
    /// healthy, near-dormant while a game runs so supervision takes no CPU from
    /// it. `.starting` probes every second because the healthy transition
    /// rides a tick and sets every boot audit's time.
    private var probeInterval: Duration {
        if boot == .awaitingClient || boot == .awaitingServices {
            // CDP arrives at an arbitrary moment past ~15 s.
            return bootSeconds < 15 ? .seconds(3) : .seconds(1)
        }
        switch health {
        case .healthy: return gameIsUp ? .seconds(60) : .seconds(8)
        case .starting: return .seconds(1)
        default: return .seconds(3)
        }
    }

    /// Pausing is a flag, never a health value: whatever assigns health next
    /// would overwrite it, and a restart ladder would undo the pause.
    func setPaused(_ paused: Bool, note: String) {
        guard isPaused != paused else { return }
        isPaused = paused
        if !paused {
            clientFailures = 0
            outage = nil
            pageFailures = 0
            pageServicesUp = false
            fault = nil
        }
        log.log(.supervisor, note)
        refreshHealth()
        if !paused { wake(.control(note)) }
    }

    // MARK: - Probe cycle

    private func probe() async {
        await samplePressure()
        if !isQuitting { followConnectionLog() }
        if isPaused || isRestarting || isQuitting {
            // The display hold follows the game even during a restart or pause.
            if gameIsUp { _ = await observeWineWindows() }
            return
        }
        probeCycleCount += 1
        let cycle = PerfProbe.supervisor.beginInterval("ProbeCycle")
        await probeChain()
        PerfProbe.supervisor.endInterval(
            "ProbeCycle", cycle, "\(self.statusText, privacy: .public)",
        )
    }

    private func probeChain() async {
        refreshSignInState()
        // Progress and a degraded fault are found anew each cycle. `gaveUp`
        // stands until the client answers or a human asks for a restart:
        // nothing re-asserts a crash loop.
        progressPhase = nil
        if case .degraded = fault { fault = nil }
        let wineWindows = await observeWineWindows()

        let clientProbe = PerfProbe.supervisor.beginInterval("ClientProbe")
        let client = await ClientLifecycle.probeClient()
        PerfProbe.supervisor.endInterval(
            "ClientProbe", clientProbe, "\(String(describing: client), privacy: .public)",
        )
        lastProbe = client
        guard client == .up else {
            await handleClientDown(client, wineWindows: wineWindows)
            refreshHealth()
            return
        }
        // A client is adopted only once it is known to be the configured
        // bottle's: CDP is one fixed port, and any bottle's client can hold it.
        let sweepIdentity = !hasSeenClientUp
            || (health == .healthy && !gameIsUp && probeCycleCount.isMultiple(of: 8))
        guard await confirmClientIdentity(sweep: sweepIdentity) else {
            refreshHealth()
            return
        }
        clientFailures = 0
        outage = nil
        hasSeenClientUp = true
        wantClient(because: "a client is already running")
        if case .gaveUp = fault {
            fault = nil
            log.log(.supervisor, "client recovered on its own")
        }

        // The sweep opens a DevTools session per CEF popup, so it runs every
        // cycle only while converging, every eighth cycle when healthy, and
        // never while a game runs. `.awaitingClient` sweeps at the end of its
        // connect instead, over that connection.
        if !gameIsUp, boot != .awaitingClient,
           boot != .idle || health != .healthy || probeCycleCount.isMultiple(of: 8) {
            await sweepClientPopups(duringStartup: boot != .idle)
        }

        if await advanceBoot() {
            refreshHealth()
            return
        }

        guard app.isAttached else {
            // No app, no page: a client that answers CDP is as healthy as this
            // cycle can tell.
            endBoot()
            pageServicesUp = true
            refreshHealth()
            return
        }
        await reactToPage(wineWindows: wineWindows)
        refreshHealth()
    }

    /// Moves the client's boot on one step; answers whether the boot owns this
    /// cycle.
    private func advanceBoot() async -> Bool {
        switch boot {
        case .idle, .pageBooting:
            return false
        case .awaitingClient:
            let waited = bootSeconds
            PerfProbe.poi.emitEvent("ClientBack", "up after ~\(waited)s")
            log.log(.client, "client is back — CDP + SharedJSContext up after ~\(waited)s")
            progressPhase = "connecting to the client"
            refreshHealth()
            await app.connectToClient()
            await sweepClientPopups(duringStartup: true)
            enterBoot(.awaitingServices)
            progressPhase = boot.progressText(elapsedSeconds: bootSeconds)
            return true
        case .awaitingServices:
            progressPhase = boot.progressText(elapsedSeconds: bootSeconds)
            guard app.isAttached else {
                log.log(.client, "client is up with no app attached — the boot ends here")
                endBoot()
                return false
            }
            if isAwaitingSignIn {
                // A signed-out client never initializes its services, so the
                // sign-in window ends this wait. A reload over it quits Steam.
                log.log(.client, "the client is showing its sign-in window — waiting for sign-in")
                await bootPage()
                dropPendingRestart()
                return true
            }
            if await ClientLifecycle.clientServicesReady() == true {
                log.log(.client, "client services ready — booting the page with a live session")
                await bootPage()
            } else if bootSeconds >= patient(Timing.clientServices) {
                log.log(.client, "client services did not arrive in time — booting the page anyway")
                await bootPage()
            }
            return true
        }
    }

    /// Starts a boot phase and its clock.
    func enterBoot(_ phase: BootPhase) {
        boot = phase
        bootBegan = .now
        checkedForStaleServer = false
    }

    func endBoot() {
        boot = .idle
        bootBegan = nil
    }

    private func reactToPage(wineWindows: [WineWindowWatch.Window]) async {
        switch await PageProbe.state() {
        case .bridgeDown:
            endBoot()
            pageServicesUp = false
            fault = .degraded("bridge is down — relaunch Sevoflurane")
            transition(
                logging: .bridge,
                "in-process bridge on :\(BridgePorts.steamUI) is unreachable",
            )
        case let .notAnswering(detail):
            await recoverSilentPage(detail: detail)
        case .answering(servicesUp: false):
            endBoot()
            pageServicesUp = false
            await recoverDeadServices(wineWindows: wineWindows)
        case .answering(servicesUp: true):
            await noteEverythingUp(wineWindows: wineWindows)
        }
    }

    /// The page is up but not answering: a second failure in a row reloads the
    /// UI, and a page two reloads did not fix is rebuilt.
    private func recoverSilentPage(detail: String) async {
        endBoot()
        pageServicesUp = false
        pageFailures += 1
        if pageFailures >= 2,
           Date.now.timeIntervalSince(lastPageRecovery) > Double(patient(Timing.servicesGrace)) {
            lastPageRecovery = .now
            pageFailures = 0
            if pageReloads >= 2 {
                log.log(
                    .page,
                    "page not answering with a healthy client after \(pageReloads) reloads "
                        + "(\(detail)) — rebuilding the UI page",
                )
                pageReloads = 0
                await app.send(.rebuild)
                fault = .degraded("rebuilding the UI…")
            } else {
                log.log(.page, "page not answering with a healthy client (\(detail)) — reloading the UI")
                pageReloads += 1
                await app.send(.reload)
                fault = .degraded("reloading the UI…")
            }
        } else {
            fault = .degraded("page not answering (\(detail))")
            transition(logging: .page, "page not answering: \(detail)")
        }
    }

    /// Client, bridge, page and Steam's services all answer.
    private func noteEverythingUp(wineWindows: [WineWindowWatch.Window]) async {
        if await clientMainThreadIsStuck() { return }
        endBoot()
        hasBeenHealthy = true
        pageServicesUp = true
        pageFailures = 0
        pageReloads = 0
        serviceRecoveryTried = false
        hygieneTried = false
        wasAwaitingSignIn = false
        clientShowsLoginWindow = false
        pendingRestart = nil
        // A steam.exe window is a VGUI dialog (rescue, update, EULA) and
        // degrades the verdict; a webhelper window is a leaked toast, logged.
        if wineWindows.contains(where: { $0.owner.lowercased() == "steam.exe" }) {
            fault = .degraded("Steam surfaced a dialog — see the log")
            transition(
                logging: .supervisor,
                "everything probes healthy but a steam.exe dialog is up — reporting, not acting",
            )
        } else {
            let becameHealthy = health != .healthy
            fault = nil
            transition(
                logging: .supervisor,
                "healthy: client, bridge, page, and Steam services all up",
            )
            if becameHealthy, let began = clientStartedAt {
                clientStartedAt = nil
                log.log(
                    .supervisor,
                    "boot audit: \(began.duration(to: .now).components.seconds)s "
                        + "from launch to healthy",
                )
            }
            if becameHealthy, let opening = showLibraryOnHealthy {
                showLibraryOnHealthy = nil
                log.log(.supervisor, opening.note)
                await app.send(.showLibrary)
            }
            // Right after the client comes up, then every eighth cycle for a respawn.
            if !gameIsUp, becameHealthy || probeCycleCount.isMultiple(of: 8) {
                Task(name: "Wine tray suppression") { await Self.suppressWineTray() }
            }
        }
    }

    /// Scans for visible Wine windows (``WineWindowWatch``), which are never
    /// clicked. Appearance and disappearance are each logged once.
    private func observeWineWindows() async -> [WineWindowWatch.Window] {
        let scan = await WineWindowWatch.scan()
        if scan.gameWindowUp != gameIsUp {
            gameIsUp = scan.gameWindowUp
            // The authoritative edge for games the launch watch missed, and for the exit.
            if let game = scan.game {
                GameDisplayHold.gameDidAppear(for: "\(game.owner) (pid \(game.pid))")
            } else {
                GameDisplayHold.gameDidExit()
            }
            wake(.gameWindowChanged)
        }
        let wineWindows = scan.wineWindows
        if !wineWindows.isEmpty, !wineWindowsVisible {
            wineWindowsVisible = true
            log.log(
                .client,
                "Wine window visible: \(WineWindowWatch.describe(wineWindows)) "
                    + "— Steam surfaced UI (its watchdog dialog, or an update/EULA prompt)",
            )
        } else if wineWindows.isEmpty, wineWindowsVisible {
            wineWindowsVisible = false
            log.log(.client, "Wine windows gone")
        }
        return wineWindows
    }

    private func handleClientDown(
        _ client: ClientLifecycle.ClientState,
        wineWindows: [WineWindowWatch.Window],
    ) async {
        let reason = switch client {
        case .portWithoutContext: "CDP is up but lists no SharedJSContext — half-wedged client"
        case .busy: "CDP is slow to answer — the client is busy"
        default: "CDP unreachable — client down"
        }
        clientFailures += 1
        if clientFailures == 1 || outage == nil {
            outage = ClientOutage(patience: pressure.patience)
        } else {
            outage?.meet(patience: pressure.patience)
        }
        guard let outage else { return }
        if case .gaveUp = fault { return }
        if boot == .awaitingClient {
            advanceBootWait(wineWindows: wineWindows)
            return
        }
        // A mute DevTools server on a live process is slow until mute for
        // ``Timing/muteClient``: a swapped-out CEF misses short `/json`
        // timeouts, and each false restart is a two-minute outage.
        let processAlive = await ClientLifecycle.clientProcessAlive()
        // The bridge's open socket says a mute client is loaded, not gone.
        let clientSocketOpen = app.facts.isClientConnected
        // That holds for four mute windows at the outage's worst pressure, and
        // for as long as a game is up or just launched: a restart would take
        // Steam from it.
        let gameProtected = gameIsUp || ClientOutage.gameInFlight(
            armedAt: RunLog.armedRuns().map(\.started), within: ClientOutage.launchWindow,
        )
        let busyButConnected = client == .busy && clientSocketOpen
            && (gameProtected || outage.busyGraceHolds(muteWindow: Timing.muteClient))
        let deadLongEnough = !busyButConnected && clientFailures >= 3
            && outage.muteLongEnough(muteWindow: Timing.muteClient)
        let restart: String? = if !wineWindows.isEmpty, hasSeenClientUp {
            reason + " with a Wine dialog up — Steam's own watchdog likely fired"
        } else if !processAlive || deadLongEnough {
            if processAlive {
                withPressure(reason + " for \(Int(outage.elapsed()))s")
            } else if hasSeenClientUp {
                "the client process is gone"
            } else {
                "starting the client"
            }
        } else {
            nil
        }
        guard let restart else {
            if hasSeenClientUp {
                fault = .degraded(withPressure(reason))
                transition(logging: .client, withPressure(reason))
            }
            return
        }
        // A live client about to be replaced is sampled first: the restart
        // ends the processes that hold the only record of the wait. The
        // conditions are the ones `restartClient` starts under.
        if processAlive, wantsClient, !isQuitting {
            await keepMuteClientEvidence()
            // A restart asked for while the sample ran is this one.
            guard !isRestarting else { return }
        }
        await restartClient(reason: restart)
    }

    /// Keeps what this outage's mute client leaves (``StuckClientSample``),
    /// once per outage.
    private func keepMuteClientEvidence() async {
        guard outage?.takeSample() == true, let began = outage?.began else { return }
        await keepStuckClientEvidence(.devTools, since: began)
    }

    /// Reports progress while a launch converges: CDP arrives past ~15 s, and a
    /// first-ever boot may show the updater for minutes.
    private func advanceBootWait(wineWindows: [WineWindowWatch.Window]) {
        let waited = bootSeconds
        let limit = patient(Timing.clientBoot)
        if waited >= limit {
            endBoot()
            let reason = withPressure("client did not come back within \(limit)s of launch")
            fault = .degraded(reason)
            transition(logging: .client, reason)
            return
        }
        // A launch against a wineserver that answers no one exits at once,
        // and every relaunch does the same until that server is gone.
        if waited >= Self.staleServerCheckAfter, !checkedForStaleServer {
            checkedForStaleServer = true
            if let stale = StaleWineserver.pid(in: StaleWineserver.logTail()), StaleWineserver.end(stale) {
                log.log(.client, "boot audit: ended wineserver \(stale), which held the bottle and answered no one")
                endBoot()
                return
            }
        }
        // A Wine window with CDP dead 24 s in is Steam saying something instead
        // of starting; skipped on a first-ever boot, whose updater may show for
        // minutes.
        if waited >= 24, hasSeenClientUp, !wineWindows.isEmpty {
            log.log(
                .client,
                "boot audit: wedged — " + WineWindowWatch.describe(wineWindows)
                    + " up with CDP dead after \(waited)s; the ladder decides from here",
            )
            endBoot()
            return
        }
        progressPhase = boot.progressText(elapsedSeconds: waited)
    }

    /// Hides the client's visible CEF popups (the page renders them natively)
    /// and remembers a sign-in window among them.
    private func sweepClientPopups(duringStartup: Bool) async {
        let hidden = await ClientLifecycle.hideVisibleClientPopups()
        guard !hidden.isEmpty else { return }
        if hidden.contains(where: ClientLifecycle.isLoginWindow) {
            clientShowsLoginWindow = true
        }
        log.log(
            .client,
            duringStartup
                ? "hid the client's own CEF window during startup: "
                + hidden.joined(separator: ", ")
                : "hid the client's own CEF window: \(hidden.joined(separator: ", ")) "
                + "— the page renders these natively",
        )
    }

    /// Reloads the app's page at a new client. Refused while the page holds
    /// Steam's login window: the reload detaches that popup, and Steam reads
    /// the unload as the user closing it and quits.
    private func bootPage() async {
        lastPageRecovery = .now
        pageFailures = 0
        progressPhase = nil
        guard !app.facts.isAwaitingSignIn else {
            log.log(.page, "signed out with the login window up — leaving the page as it is")
            endBoot()
            return
        }
        await app.send(.reload)
        enterBoot(.pageBooting)
    }

    /// Drops the restart that led here from the crash-loop budget: a sign-out
    /// is not a crash.
    private func dropPendingRestart() {
        guard let stamp = pendingRestart else { return }
        pendingRestart = nil
        recentRestarts.removeAll { $0 == stamp }
    }

    /// The page answers but Steam's stores never initialized: after the grace,
    /// one reload, then a client restart, since a reload alone reattaches to a
    /// dead UI session.
    private func recoverDeadServices(wineWindows: [WineWindowWatch.Window]) async {
        if clientShowsLoginWindow, !app.facts.isAwaitingSignIn,
           await ClientLifecycle.clientServicesReady() == true {
            // The client signed itself in before the page adopted its sign-in
            // window; nothing else clears the boot's sighting.
            clientShowsLoginWindow = false
            log.log(.client, "the client signed in by itself — its sign-in window is gone")
        }
        if isAwaitingSignIn {
            // Waiting on a human: the recovery clock holds so no reload tears
            // the login window down mid-type.
            wasAwaitingSignIn = true
            lastPageRecovery = .now
            serviceRecoveryTried = false
            dropPendingRestart()
            transition(
                logging: .supervisor,
                "Steam services down with the login window up — waiting for sign-in",
            )
            return
        }
        if wasAwaitingSignIn {
            // Sign-in just finished: a page booted signed out never initializes
            // its services in place, so it reloads now, not after the 90 s grace.
            wasAwaitingSignIn = false
            lastPageRecovery = .now
            pageFailures = 0
            // The library opens by itself once everything is up: sign-in
            // ending in silence reads as a crash.
            showLibraryOnHealthy = .signInFinished
            let promoted = Self.promotedBottlePIDs()
            if !promoted.isEmpty {
                // The login window made winemac.drv promote the process into the
                // Dock for good; only its exit removes the icon
                // (TransformProcessType on another process is procNotFound).
                log.log(
                    .client,
                    "signed in — restarting the client to shed the Wine Dock icon "
                        + "(promoted pids \(promoted))",
                )
                await restartClient(reason: "finishing sign-in")
                return
            }
            log.log(.page, "signed in — reloading the UI so the page boots with a session")
            await app.send(.reload)
            enterBoot(.pageBooting)
            return
        }
        guard Date.now.timeIntervalSince(lastPageRecovery) > Double(patient(Timing.servicesGrace)) else {
            // Stores still filling: progress, never degraded.
            progressPhase = "waiting for Steam's services…"
            transition(logging: .page, "page up, Steam services not initialized yet")
            return
        }
        if !wineWindows.isEmpty {
            // The rescue-dialog wedge: the webhelper is gone, so a reload would
            // reattach to a dead session.
            log.log(.client, "services dead with a Wine dialog up — restarting the client")
            await restartClient(reason: "client UI session dead, Steam's watchdog dialog visible")
        } else if serviceRecoveryTried {
            await restartClientWithoutServices()
        } else {
            serviceRecoveryTried = true
            log.log(.page, "Steam services never initialized — reloading the UI")
            lastPageRecovery = .now
            await app.send(.reload)
            fault = .degraded("reloading the UI…")
        }
    }

    /// A reload did not bring the services up: the client's UI session is
    /// dead. The first such client this daemon meets is sampled before it
    /// goes, so the report names what it waited on.
    private func restartClientWithoutServices() async {
        log.log(
            .client,
            "Steam services still down after a reload — "
                + "the client's UI session is dead; restarting the client",
        )
        if !servicesEvidenceKept {
            servicesEvidenceKept = true
            servicesEvidenceKept = await keepStuckClientEvidence(.services, since: clientLaunchDate ?? .now)
        }
        await restartClient(reason: "client UI session dead (services never initialized)")
    }

    /// Re-derives health and logs the message only when the verdict moved.
    func transition(logging category: EventLog.Category, _ message: String) {
        let before = health
        refreshHealth()
        guard health != before else { return }
        log.log(category, message)
    }
}
