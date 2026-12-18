import Foundation
import Testing
@testable import Sevoflurane

/// The WINEDEBUG channels a launch carries, and how Debug mode folds its own
/// set together with a bottle's `wine-debug` channels instead of replacing
/// them — `debug.env` is read after `bottle.env`, so a bare level-one set
/// would drop a `+d3d` set by hand.
struct WineLogChannelCompositionTests {
    /// Debug off, custom channels set: no fold happens. `bottle.env` carries
    /// the bottle's channels verbatim and no `debug.env` exists, so a launch
    /// carries exactly what was set — ``WineLog/effectiveChannels(debugMode:)``
    /// returns the channels unchanged when the mode is off.
    @Test
    func `a launch's header names the channels in force, Debug mode's while it is on`() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(WineLog.header(label: "client", at: date, debugMode: true)
            .hasSuffix("client (WINEDEBUG=\(WineLog.debugModeChannels))\n"))
        #expect(WineLog.header(label: "client", at: date, debugMode: false)
            .hasSuffix("client (WINEDEBUG=\(WineLog.channels))\n"))
    }

    @Test
    func `debug off carries the custom channels unfolded`() {
        // The composition is Debug mode's alone; with the mode off the bottle
        // string is authoritative as written. The effective set is `channels`
        // itself, not a fold of it — the same string that lands in bottle.env.
        #expect(WineLog.effectiveChannels(debugMode: false) == WineLog.channels)
    }

    /// Debug on, custom channels set: Debug mode's always-on and diagnostic
    /// channels, with the bottle's `+d3d` folded in and kept — the D6 case.
    @Test
    func `debug on folds the custom channels in without dropping any`() {
        let composed = WineLog.compose(WineLog.levelOne, with: "+d3d,err+all")
        #expect(composed == "err+all,+pid,+seh,+loaddll,+d3d")
        // Everything the mode needs and the channel the tester added are all
        // present, so a game produces trace:d3d lines.
        for token in ["err+all", "+pid", "+seh", "+loaddll", "+d3d"] {
            #expect(composed.split(separator: ",").contains { $0 == token }, "missing \(token)")
        }
    }

    /// Debug on, no custom channels: the mode's own level-one set, unchanged
    /// from folding the always-on default into it.
    @Test
    func `debug on with no custom set is the mode's own channels`() {
        #expect(WineLog.compose(WineLog.levelOne, with: WineLog.levelZero) == WineLog.levelOne)
    }

    /// A channel named on both sides takes the addition's token, so a tester
    /// can raise or lower a class the mode already set.
    @Test
    func `the addition wins where both name a channel`() {
        #expect(WineLog.compose("err+all,+seh", with: "warn+seh") == "err+all,warn+seh")
        #expect(WineLog.compose("err+all,+pid", with: "-pid") == "err+all,-pid")
    }

    /// A token's channel is the text after its sign, whichever class prefixes
    /// it, so `+seh` and `warn+seh` collapse to one entry.
    @Test
    func `a class prefix does not make a token a different channel`() {
        #expect(WineLog.compose("+seh", with: "trace+seh") == "trace+seh")
        #expect(WineLog.compose("fixme-heap", with: "+heap") == "+heap")
    }

    /// Empty and whitespace-padded tokens are dropped, so a stray comma cannot
    /// write an empty `WINEDEBUG` fragment the engine reads as an unset.
    @Test
    func `blank tokens are ignored`() {
        #expect(WineLog.compose("err+all, ,+pid", with: "") == "err+all,+pid")
        #expect(WineLog.compose("", with: "+d3d") == "+d3d")
    }
}

/// How the log survives its own rotation while other processes write to it.
struct WineLogRotationTests {
    @Test
    func `rotation keeps an inherited writer at the end of the file`() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("winelog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("wine.log")

        let early = try #require(WineLog.handle(labeled: "client", at: url, rotatingOver: 1000))
        early.write(Data((String(repeating: "x", count: 2000) + "\n").utf8))
        // The next launch finds the file over the limit and truncates it while
        // the client still holds its descriptor.
        let late = try #require(WineLog.handle(labeled: "game", at: url, rotatingOver: 1000))
        early.write(Data("client line\n".utf8))
        try early.close()
        try late.close()

        let contents = try Data(contentsOf: url)
        #expect(!contents.contains(0))
        #expect(contents.count < 1000)
        #expect(String(decoding: contents, as: UTF8.self).hasSuffix("client line\n"))
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("wine.old.log").path))
    }
}

/// How the log stays bounded while processes that are not ours keep writing.
struct LogCapTests {
    private func scratch() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("logcap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func size(of url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? -1
    }

    @Test
    func `a writer that never stops is held under the cap while it writes`() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("wine.log")
        let writer = try #require(WineLog.handle(labeled: "client", at: url, rotatingOver: 10000))
        let cap = LogCap(url: url, limit: 10000, rest: .milliseconds(10))
        cap.arm()
        cap.settle()
        defer { cap.disarm() }

        // A client that stays up and keeps writing, with no launch to open the
        // log again: 110 KB in all.
        let line = Data("0120:trace:seh:dispatch_exception code=e06d7363 flags=1\n".utf8)
        var largest = 0
        for _ in 0 ..< 40 {
            for _ in 0 ..< 50 { try writer.write(contentsOf: line) }
            try await Task.sleep(for: .milliseconds(15))
            largest = max(largest, size(of: url))
        }
        try writer.close()
        let deadline = ContinuousClock.now + .seconds(3)
        while size(of: url) > 10000, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(largest < 60000)
        #expect(size(of: url) <= 10000)
        let old = directory.appendingPathComponent("wine.old.log")
        #expect(size(of: old) > 0)
        #expect(size(of: old) <= 20000)
        #expect(try !Data(contentsOf: url).contains(0))
    }

    @Test
    func `rotation sets aside only the tail, from a whole line`() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("wine.log")
        let lines = (0 ..< 500).map { "line \($0) of the trail\n" }.joined()
        try Data(lines.utf8).write(to: url)

        #expect(LogCap.rotateIfLarge(url, over: 1000))

        #expect(size(of: url) == 0)
        let old = try String(contentsOf: directory.appendingPathComponent("wine.old.log"), encoding: .utf8)
        #expect(old.utf8.count <= 1000)
        #expect(old.hasPrefix("line "))
        #expect(old.hasSuffix("line 499 of the trail\n"))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("wine.old.log.partial").path))
    }

    @Test
    func `a run's trail is read across a rotation`() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("wine.log")
        let writer = try #require(WineLog.handle(labeled: "client", at: url, rotatingOver: 1000))
        try writer.write(contentsOf: Data((String(repeating: "x", count: 600) + "\n").utf8))
        let runStart = LogCap.position(of: url)
        try writer.write(contentsOf: Data("sevo:run pid=7 exe=a.exe appid=480\n".utf8))
        try writer.write(contentsOf: Data((String(repeating: "y", count: 600) + "\n").utf8))

        #expect(LogCap.rotateIfLarge(url, over: 1000))
        try writer.write(contentsOf: Data("after the rotation\n".utf8))
        try writer.close()

        #expect(LogCap.position(of: url) > runStart)
        let read = String(decoding: LogCap.growth(of: url, since: runStart, atMost: 1_000_000).data, as: UTF8.self)
        #expect(read.hasPrefix("sevo:run pid=7 exe=a.exe appid=480\n"))
        #expect(read.hasSuffix("after the rotation\n"))
        #expect(LogCap.growth(of: url, since: LogCap.position(of: url), atMost: 1_000_000).data.isEmpty)
    }

    @Test
    func `a log under the bound is left alone`() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("wine.log")
        try Data("short\n".utf8).write(to: url)

        #expect(!LogCap.rotateIfLarge(url, over: 1000))
        #expect(size(of: url) == 6)
    }
}
