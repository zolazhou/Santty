import Foundation
@testable import Santty

// Reference behavior for the original Swift CLI protocol tests.
struct CLIInvocation {
    var request: CLIRequest
    var json = false
    var socket: String?
    var readsStdin = false

    static func parse(_ arguments: [String]) throws -> CLIInvocation {
        var args = arguments
        func take(_ description: String) throws -> String {
            guard !args.isEmpty else { throw CLIError("Missing \(description).") }
            return args.removeFirst()
        }
        var command = try take("command")
        if command == "pane" { command += "." + (try take("pane subcommand")) }
        if command == "thread" { command += "." + (try take("thread subcommand")) }
        guard ["list", "read", "search", "thread.read", "capabilities"].contains(command) || CLIRequest.paneCommands.contains(command) else {
            throw CLIError("Unknown command: \(command)")
        }
        var result = CLIInvocation(request: CLIRequest(command: command))
        if command == "thread.read" {
            guard let id = UUID(uuidString: try take("thread UUID")) else { throw CLIError("Invalid thread UUID.") }
            result.request.threadID = id
        } else if ["read", "search"].contains(command) || (result.request.isMutation && command != "pane.new") {
            guard let id = UUID(uuidString: try take("pane UUID")) else { throw CLIError("Invalid pane UUID. Run santty list --json.") }
            result.request.paneID = id
        }
        if command == "search" { result.request.query = try take("search text") }
        if command == "pane.rename" { result.request.name = try take("name (use an empty string to clear)") }
        if command == "pane.send-key" { result.request.key = try take("key") }
        var seen: Set<String> = []
        while !args.isEmpty {
            let flag = args.removeFirst()
            guard seen.insert(flag).inserted else { throw CLIError("Duplicate option: \(flag)") }
            switch flag {
            case "--app" where command == "thread.read": result.request.openThreadOnly = true
            case "--json": result.json = true
            case "--socket": result.socket = try take("socket path")
            case "--request-id": result.request.requestID = try take("request ID")
            case "--workspace":
                guard let id = UUID(uuidString: try take("workspace UUID")) else { throw CLIError("Invalid workspace UUID.") }
                result.request.workspaceID = id
            case "--type": result.request.paneType = try take("pane type")
            case "--url": result.request.url = try take("browser URL")
            case "--direction": result.request.direction = try take("direction")
            case "--text": result.request.text = try take("text")
            case "--stdin": result.readsStdin = true
            case "--focus": result.request.focus = true
            case "--activate": result.request.activate = true
            case "--force": result.request.force = true
            case "--ignore-case": result.request.ignoreCase = true
            case "--include-tools": result.request.includeTools = true
            case "--tail", "--start-line", "--end-line", "--start-turn", "--end-turn", "--limit", "--amount":
                guard let count = Int(try take("integer for \(flag)")) else { throw CLIError("\(flag) requires an integer.") }
                switch flag {
                case "--tail": result.request.tail = count
                case "--start-line": result.request.startLine = count
                case "--end-line": result.request.endLine = count
                case "--start-turn": result.request.startTurn = count
                case "--end-turn": result.request.endTurn = count
                case "--limit": result.request.limit = count
                default: result.request.amount = count
                }
            default: throw CLIError("Unknown option: \(flag)")
            }
        }
        if result.readsStdin {
            guard command == "pane.send-text", result.request.text == nil else {
                throw CLIError("--stdin requires send-text and cannot be combined with --text.")
            }
        }
        // Validate before connecting. The actual server-scoped retry ID and stdin
        // payload are installed later and validated again before sending.
        var validation = result.request
        if validation.isMutation, validation.requestID == nil {
            validation.requestID = CLIRequestToken(instance: UUID()).rawValue
        }
        if result.readsStdin { validation.text = "stdin" }
        try validation.validate()
        return result
    }
}

enum CLIInstanceDiscovery {
    static func resolve(explicit: String?, inherited: String?,
                        candidates: [String], probe: (String) throws -> CLIResponse) throws -> String {
        if let explicit { return explicit }
        var paths = Array(Set(candidates + (inherited.map { [$0] } ?? []))).sorted()
        guard paths.count <= 64 else { throw CLIError("Too many Santty sockets; choose --socket explicitly.") }
        if let inherited { paths.removeAll { $0 == inherited }; paths.insert(inherited, at: 0) }
        let deadline = Date().addingTimeInterval(3)
        var live: [String] = []
        for path in paths {
            guard Date() < deadline else { throw CLIError("Santty instance discovery timed out; choose --socket explicitly.") }
            guard let response = try? probe(path), response.version == 2, response.error == nil else { continue }
            if path == inherited { return path }
            live.append(path)
        }
        guard live.count == 1 else {
            throw CLIError(live.isEmpty ? "No Santty instance is available for this terminal. Enable CLI access and connect its view."
                : "Multiple Santty instances match. Choose --socket explicitly:\n" + live.joined(separator: "\n"))
        }
        return live[0]
    }
}
