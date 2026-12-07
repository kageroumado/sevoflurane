import Foundation
import Testing
@testable import Sevoflurane

/// Which client console lines reach the event log.
struct ClientConsoleTrailTests {
    private func console(_ type: String, _ text: String, at timestamp: Double = 1) -> ClientConsoleMessage {
        ClientConsoleMessage(type: type, text: text, timestamp: timestamp)
    }

    @Test
    func `startup phases and the transport are logged, routine lines are skipped`() {
        var trail = ClientConsoleTrail()
        let lines = [
            console("log", "setting locale: en"),
            console("log", "CWebSocketConnection (steamUI): websocket open"),
            console("log", "WebUITransportStore: Connection status: connected"),
            console("startGroupCollapsed", "SteamApp Init - Before Login - Client transport - 296.4ms"),
            console("log", "async URLStore - 80.3ms"),
            console("endGroup", "console.groupEnd"),
            console("timeEnd", "SteamApp Init - Before Login total time: 627.1 ms"),
            console("warning", "SetOOBEComplete"),
            console("timeEnd", "friendsui FriendStore Init: 1848.8 ms"),
        ].compactMap { trail.line(for: $0) }
        #expect(lines == [
            "CWebSocketConnection (steamUI): websocket open",
            "WebUITransportStore: Connection status: connected",
            "startGroupCollapsed: SteamApp Init - Before Login - Client transport - 296.4ms",
            "timeEnd: SteamApp Init - Before Login total time: 627.1 ms",
        ])
    }

    @Test
    func `errors and exceptions are logged by their first line`() {
        var trail = ClientConsoleTrail()
        #expect(trail.line(for: console("error", "FAILED TO INITIALIZE THE STORES\n    at a (x.js:1)"))
            == "error: FAILED TO INITIALIZE THE STORES")
        #expect(trail.line(for: console("exception", "TypeError: e is undefined\n    at b")) == "exception: TypeError: e is undefined")
    }

    @Test
    func `a replay on reconnect is skipped, the next client run is logged again`() {
        var trail = ClientConsoleTrail()
        let phase = console("startGroupCollapsed", "SteamApp Init - Before Login - ControllerStore - 79.8ms", at: 10)
        #expect(trail.line(for: phase) != nil)
        trail.newConnection()
        #expect(trail.line(for: phase) == nil)
        let restarted = console("startGroupCollapsed", "SteamApp Init - Before Login - ControllerStore - 79.8ms", at: 99)
        #expect(trail.line(for: restarted) != nil)
    }

    @Test
    func `one connection logs at most its share`() {
        var trail = ClientConsoleTrail()
        let logged = (0 ..< 100).compactMap { trail.line(for: console("error", "boom", at: Double($0))) }
        #expect(logged.count == ClientConsoleTrail.linesPerConnection)
        trail.newConnection()
        #expect(trail.line(for: console("error", "boom", at: 1000)) != nil)
    }

    @Test
    func `a noisy replay still leaves room for the phase lines`() {
        var trail = ClientConsoleTrail()
        _ = (0 ..< 100).compactMap { trail.line(for: console("error", "boom \($0)", at: Double($0))) }
        let phase = console("timeEnd", "SteamApp Init - Before Login total time: 627 ms", at: 200)
        #expect(trail.line(for: phase) == "timeEnd: SteamApp Init - Before Login total time: 627 ms")
    }

    @Test
    func `queries and secrets are kept out of the log`() {
        var trail = ClientConsoleTrail()
        let line = trail.line(for: console(
            "error", "Failed to load https://api.steampowered.com/x?access_token=abc123 refresh_token=def456", at: 1,
        ))
        #expect(line == "error: Failed to load https://api.steampowered.com/x?… refresh_token=…")
    }

    @Test
    func `a CDP console event becomes a message with its arguments joined`() {
        let event: [String: Any] = [
            "method": "Runtime.consoleAPICalled",
            "params": [
                "type": "timeEnd",
                "timestamp": 1_765_000_000_000.5,
                "args": [["type": "string", "value": "SteamApp Init - Before Login total time: 627 ms"]],
            ],
        ]
        #expect(ClientConsoleMessage(event: event)
            == console("timeEnd", "SteamApp Init - Before Login total time: 627 ms", at: 1_765_000_000_000.5))
        let thrown: [String: Any] = [
            "method": "Runtime.exceptionThrown",
            "params": ["timestamp": 2.0, "exceptionDetails": ["text": "Uncaught", "exception": ["description": "Error: x"]]],
        ]
        #expect(ClientConsoleMessage(event: thrown) == console("exception", "Error: x", at: 2))
        #expect(ClientConsoleMessage(event: ["method": "Runtime.bindingCalled", "params": [:]]) == nil)
    }
}
