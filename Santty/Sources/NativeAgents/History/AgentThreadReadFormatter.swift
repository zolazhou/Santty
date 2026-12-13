import Foundation
import SanttyAgentRuntime

// Compatibility adapter for existing App control socket clients, including open remote panes.
extension AgentThreadReadFormatter {
    static func response(for thread: PersistedAgentThread, request: CLIRequest) throws -> CLIResponse {
        try request.validate()
        guard request.command == "thread.read", let id = request.threadID else {
            throw CLIError("Expected thread.read request.")
        }
        do {
            let result = try response(for: thread, request: AgentThreadReadRequest(
                threadID: id, startTurn: request.startTurn, endTurn: request.endTurn,
                includeTools: request.includeTools == true
            ))
            return CLIResponse(
                text: result.text, truncated: result.truncated, threadID: result.threadID,
                title: result.title, startTurn: result.startTurn, endTurn: result.endTurn,
                totalTurns: result.totalTurns
            )
        } catch {
            throw CLIError(error.localizedDescription)
        }
    }
}
