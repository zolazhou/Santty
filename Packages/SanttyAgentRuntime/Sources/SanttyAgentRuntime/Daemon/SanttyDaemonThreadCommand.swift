import Foundation

extension SanttyDaemonCLI {
    private struct ThreadCommand {
        let request: AgentThreadReadRequest
        let socket: String
        let json: Bool

        init(_ arguments: [String]) throws {
            var args = arguments[...]
            guard args.popFirst() == "read" else {
                throw ThreadReadError.invalid("Expected thread read <thread-id>.")
            }
            guard let rawID = args.popFirst(), let id = UUID(uuidString: rawID) else {
                throw ThreadReadError.invalid("thread read requires a thread UUID.")
            }
            var request = AgentThreadReadRequest(threadID: id)
            var socket = SanttyDaemonPaths.defaultSocketPath()
            var flags: Set<String> = []
            while let flag = args.popFirst() {
                guard flags.insert(flag).inserted else {
                    throw ThreadReadError.invalid("Duplicate option: \(flag)")
                }
                switch flag {
                case "--socket":
                    guard let path = args.popFirst(), !path.isEmpty, !path.hasPrefix("--") else {
                        throw ThreadReadError.invalid("Missing socket path.")
                    }
                    socket = path
                case "--start-turn", "--end-turn":
                    guard let value = args.popFirst(), let number = Int(value) else {
                        throw ThreadReadError.invalid("\(flag) requires an integer.")
                    }
                    if flag == "--start-turn" { request.startTurn = number }
                    else { request.endTurn = number }
                case "--include-tools": request.includeTools = true
                case "--json": break
                default: throw ThreadReadError.invalid("Unknown option: \(flag)")
                }
            }
            try request.validate()
            self.request = request
            self.socket = socket
            self.json = flags.contains("--json")
        }
    }

    static func runThreadCommand(_ arguments: [String]) async -> Int32 {
        let name = commandName == "santtyd" ? "santtyd thread" : "santty thread"
        if arguments.isEmpty || arguments == ["help"] || arguments.contains("--help") || arguments.contains("-h") {
            print("""
            Usage: \(name) read <thread-id> [--start-turn N] [--end-turn M] [--include-tools] [--json] [--socket PATH]
            Read from the running daemon. Turns are 1-based and inclusive. Output is limited to 256 KiB.
            """)
            if commandName == "santty server" {
                print("Use santty thread read <thread-id> --app for an open pane via the GUI control socket.")
            }
            return 0
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let command = try ThreadCommand(arguments)
            let client = SanttyDaemonClient(socketPath: command.socket, autoLaunch: false, autoDrainOnVersionMismatch: false)
            let result: AgentThreadReadResult
            do {
                result = try await client.readThread(command.request)
            } catch {
                await client.disconnect()
                throw error
            }
            await client.disconnect()
            if command.json {
                print(String(decoding: try encoder.encode(result), as: UTF8.self))
            } else {
                if !result.text.isEmpty {
                    print(result.text, terminator: result.text.hasSuffix("\n") ? "" : "\n")
                }
                if result.truncated {
                    FileHandle.standardError.write(Data("\(name): output truncated at 256 KiB. Use --json for turn metadata.\n".utf8))
                }
            }
            return 0
        } catch {
            let transport = error as? AgentTransportError
            let code: String
            if error is ThreadReadError || transport?.code == -32602 {
                code = "invalid_request"
            } else if transport?.code == ThreadReadError.notFound.rpcCode {
                code = "thread_not_found"
            } else {
                code = "operation_failed"
            }
            let message = transport?.kind == .unsupported
                ? "The running santtyd does not support thread reads. Update and restart it when idle."
                : error.localizedDescription
            if arguments.contains("--json") {
                struct Failure: Encodable {
                    let version = 2
                    let error: String
                    let errorCode: String
                }
                if let data = try? encoder.encode(Failure(error: message, errorCode: code)) {
                    print(String(decoding: data, as: UTF8.self))
                }
            } else {
                FileHandle.standardError.write(Data("\(name): \(message)\n".utf8))
            }
            return 1
        }
    }
}
