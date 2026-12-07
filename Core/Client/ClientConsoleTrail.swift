import Foundation

/// One message of the client's `SharedJSContext` console, as CDP reports it
/// in `Runtime.consoleAPICalled` or `Runtime.exceptionThrown`.
nonisolated struct ClientConsoleMessage: Sendable, Equatable {
    /// The console call (`log`, `error`, `startGroupCollapsed`, `timeEnd`, …),
    /// or `exception` for an uncaught throw.
    let type: String
    let text: String
    /// Milliseconds since the epoch, as the client stamped it.
    let timestamp: Double

    /// The message a CDP event carries, or nil for any other event.
    init?(event: [String: Any]) {
        let params = event["params"] as? [String: Any]
        switch event["method"] as? String {
        case "Runtime.consoleAPICalled":
            guard let params, let type = params["type"] as? String else { return nil }
            let args = params["args"] as? [[String: Any]] ?? []
            self.init(
                type: type,
                text: args.map(Self.text(ofArgument:)).joined(separator: " "),
                timestamp: params["timestamp"] as? Double ?? 0,
            )
        case "Runtime.exceptionThrown":
            guard let details = params?["exceptionDetails"] as? [String: Any] else { return nil }
            let exception = details["exception"] as? [String: Any]
            self.init(
                type: "exception",
                text: exception?["description"] as? String ?? details["text"] as? String ?? "exception",
                timestamp: params?["timestamp"] as? Double ?? 0,
            )
        default:
            return nil
        }
    }

    init(type: String, text: String, timestamp: Double) {
        self.type = type
        self.text = text
        self.timestamp = timestamp
    }

    private static func text(ofArgument argument: [String: Any]) -> String {
        switch argument["value"] {
        case let text as String: text
        case let value?: "\(value)"
        case nil: argument["description"] as? String ?? argument["type"] as? String ?? ""
        }
    }
}

/// Picks, from the client's console, the lines that say how far Steam's own
/// startup got, so the event log names the phase a stuck client stopped in.
///
/// Steam's UI logs each init phase ("SteamApp Init - Before Login - Client
/// transport", "… - Most remaining services", "… - ControllerStore") as a
/// collapsed group once every step in it has resolved, then the phase total
/// as a `timeEnd`. The last phase in the log is the last one that finished;
/// the transport lines say whether the UI reached the client at all.
///
/// CDP replays the whole console to each new session, and the bridge
/// reconnects within one client run, so a line already seen is skipped.
nonisolated struct ClientConsoleTrail {
    /// Errors and transport lines logged per connection, so a console that
    /// keeps erroring cannot fill the event log. Phase lines are outside the
    /// share: a run logs a few dozen at most, and they are what a stuck
    /// client's log must end with.
    static let linesPerConnection = 40
    static let maxLineLength = 300
    /// Keys remembered for skipping replays: more than one client run's worth.
    private static let rememberedKeys = 512

    private var seen: Set<String> = []
    private var seenOrder: [String] = []
    private var loggedThisConnection = 0

    /// Called when the bridge opens a new session to the client.
    mutating func newConnection() {
        loggedThisConnection = 0
    }

    /// The line to log for `message`, or nil when it says nothing about
    /// startup, was logged already, or this connection used its share.
    mutating func line(for message: ClientConsoleMessage) -> String? {
        let isPhase = Self.isPhase(message)
        guard isPhase || Self.isMilestone(message) else { return nil }
        let text = Self.redacted(Self.firstLine(of: message.text))
        let key = "\(message.timestamp)|\(message.type)|\(text)"
        guard !seen.contains(key) else { return nil }
        if !isPhase {
            guard loggedThisConnection < Self.linesPerConnection else { return nil }
            loggedThisConnection += 1
        }
        remember(key)
        return message.type == "log" ? text : "\(message.type): \(text)"
    }

    /// A Steam init phase or its total: the lines that name how far startup got.
    static func isPhase(_ message: ClientConsoleMessage) -> Bool {
        switch message.type {
        case "startGroupCollapsed", "startGroup", "timeEnd":
            message.text.hasPrefix("SteamApp Init") || message.text.hasPrefix("WaitForServicesInitialized")
        default:
            false
        }
    }

    static func isMilestone(_ message: ClientConsoleMessage) -> Bool {
        let text = message.text
        switch message.type {
        case "startGroupCollapsed", "startGroup", "timeEnd":
            return isPhase(message)
        case "error", "assert", "exception":
            return true
        default:
            return text.hasPrefix("CWebSocketConnection")
                || text.hasPrefix("WebUITransportStore")
                || text.contains("FAILED TO INITIALIZE")
        }
    }

    /// The line with URL queries and fragments, and anything after a
    /// token-, key-, password- or session-like name, replaced by `…`: the event
    /// log goes into reports users share.
    static func redacted(_ line: String) -> String {
        var line = line.replacing(/(?i)(\b[a-z][a-z0-9+.-]*:\/\/[^\s?#]*)[?#][^\s]*/) { "\($0.output.1)?…" }
        line = line.replacing(
            /(?i)\b([a-z_]*(?:token|key|password|passwd|secret|session|auth|cookie)[a-z_]*)(\s*[=:]\s*)\S+/,
        ) { "\($0.output.1)\($0.output.2)…" }
        return line
    }

    private static func firstLine(of text: String) -> String {
        let line = text.prefix { $0 != "\n" && $0 != "\r" }
        return line.count > maxLineLength ? String(line.prefix(maxLineLength)) + "…" : String(line)
    }

    private mutating func remember(_ key: String) {
        seen.insert(key)
        seenOrder.append(key)
        if seenOrder.count > Self.rememberedKeys {
            seen.remove(seenOrder.removeFirst())
        }
    }
}
