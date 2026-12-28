import Foundation

public struct AgentThreadReadRequest: Codable, Sendable {
    public let threadID: UUID
    public var startTurn: Int?
    public var endTurn: Int?
    public var includeTools: Bool?

    public init(threadID: UUID, startTurn: Int? = nil, endTurn: Int? = nil, includeTools: Bool = false) {
        self.threadID = threadID
        self.startTurn = startTurn
        self.endTurn = endTurn
        self.includeTools = includeTools
    }

    public func validate() throws {
        if let startTurn, startTurn < 1 { throw ThreadReadError.invalid("--start-turn must be at least 1.") }
        if let endTurn, endTurn < 1 { throw ThreadReadError.invalid("--end-turn must be at least 1.") }
        if let startTurn, let endTurn, endTurn < startTurn || endTurn - startTurn >= 1_000 {
            throw ThreadReadError.invalid("Supply 1-based inclusive --start-turn and --end-turn covering at most 1000 turns.")
        }
    }
}

public enum ThreadReadError: LocalizedError, Sendable {
    case invalid(String)
    case notFound

    public var errorDescription: String? {
        switch self {
        case .invalid(let message): message
        case .notFound: "Agent thread not found."
        }
    }

    public var rpcCode: Int {
        switch self {
        case .invalid: -32602
        case .notFound: -32004
        }
    }
}

/// Preserve the original CLI JSON fields without pulling the AppKit control protocol into the runtime.
public struct AgentThreadReadResult: Codable, Sendable {
    public private(set) var version = 2
    public let text: String
    public let truncated: Bool
    public let threadID: UUID
    public let title: String
    public var startTurn: Int?
    public var endTurn: Int?
    public let totalTurns: Int
}

public enum AgentThreadReadFormatter {
    public static let maximumBytes = 256 * 1024
    private static let maxToolOutputChars = 8_192
    private static let maxDiffChars = 8_192

    public static func response(for thread: PersistedAgentThread, request: AgentThreadReadRequest) throws -> AgentThreadReadResult {
        try render(id: thread.summary.id, title: thread.summary.title, totalTurns: thread.turns.count, request: request) {
            thread.turns[$0].toDomain(defaultProviderID: thread.summary.activeProviderID)
        }
    }

    public static func response(for snapshot: AgentThreadCoreState, request: AgentThreadReadRequest) throws -> AgentThreadReadResult {
        try render(id: snapshot.threadID, title: snapshot.title, totalTurns: snapshot.turns.count, request: request) {
            snapshot.turns[$0]
        }
    }

    private static func render(
        id: UUID, title: String, totalTurns: Int, request: AgentThreadReadRequest,
        turnAt: (Int) -> AgentTurn
    ) throws -> AgentThreadReadResult {
        try request.validate()
        guard id == request.threadID else { throw ThreadReadError.notFound }
        guard totalTurns > 0 else {
            if let startTurn = request.startTurn {
                throw ThreadReadError.invalid("--start-turn \(startTurn) exceeds the thread's turn count (0).")
            }
            return AgentThreadReadResult(
                text: "",
                truncated: false,
                threadID: id,
                title: title,
                totalTurns: 0
            )
        }

        let start = request.startTurn ?? 1
        if start > totalTurns {
            throw ThreadReadError.invalid("--start-turn \(start) exceeds the thread's turn count (\(totalTurns)).")
        }
        let end = min(request.endTurn ?? totalTurns, totalTurns)
        let separator = "\n\n---\n\n"
        var output = ""
        var returnedEnd = start
        var didTruncate = false

        for number in start...end {
            let turn = turnAt(number - 1)
            let text = renderTurn(turn, number: number, includeTools: request.includeTools == true)
            let chunk = number == start ? text : separator + text
            let remaining = maximumBytes - output.utf8.count
            if chunk.utf8.count <= remaining {
                output += chunk
                returnedEnd = number
            } else {
                if number == start {
                    output = boundedUTF8Prefix(chunk, limit: maximumBytes)
                    returnedEnd = number
                } else if remaining > 128 {
                    output += boundedUTF8Prefix(chunk, limit: remaining)
                    returnedEnd = number
                }
                didTruncate = true
                break
            }
        }

        return AgentThreadReadResult(
            text: output,
            truncated: didTruncate,
            threadID: id,
            title: title,
            startTurn: start,
            endTurn: returnedEnd,
            totalTurns: totalTurns
        )
    }

    private static func renderTurn(_ turn: AgentTurn, number: Int, includeTools: Bool) -> String {
        var sections: [String] = []
        var heading = "### Turn \(number)"
        if let providerID = turn.providerID {
            let name = NativeAgentProviderDescriptor.builtIn(for: providerID)?.displayName ?? providerID.rawValue
            heading += " (\(name))"
        }
        switch turn.status {
        case .completed(.cancelled):
            heading += " [interrupted]"
        case let .failed(reason):
            let cleaned = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            heading += cleaned.isEmpty ? " [failed]" : " [failed: \(cleaned)]"
        case .running, .waitingApproval, .completed:
            break
        }
        sections.append(heading)

        let userText = turn.userText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !userText.isEmpty {
            sections.append("User:\n\(userText)")
        }

        if !turn.userImages.isEmpty {
            let names = turn.userImages.map { path -> String in
                let name = (path as NSString).lastPathComponent
                return name.isEmpty ? path : name
            }
            sections.append("Attachments: [\(turn.userImages.count) image(s): \(names.joined(separator: ", "))]")
        }

        var toolSections: [String] = []
        var questionSections: [String] = []
        var assistantParts: [String] = []

        for item in turn.items {
            switch item {
            case let .assistantText(_, text, _):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    assistantParts.append(trimmed)
                }
            case let .toolCall(call):
                var block = "- \(call.title) [\(call.status.rawValue)]"
                if !call.diffs.isEmpty {
                    let paths = call.diffs.map(\.path).joined(separator: ", ")
                    block += " (edited: \(paths))"
                } else if !call.locations.isEmpty {
                    let locs = call.locations.prefix(5).joined(separator: ", ")
                    block += " (\(locs))"
                }
                if includeTools {
                    if let out = call.outputText?.trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty {
                        let clipped = out.count > maxToolOutputChars
                            ? String(out.prefix(maxToolOutputChars)) + "\n…[truncated]"
                            : out
                        block += "\n  Output:\n\(clipped)"
                    }
                    for diff in call.diffs {
                        if let patch = diff.unifiedPatch?.trimmingCharacters(in: .whitespacesAndNewlines), !patch.isEmpty {
                            let clipped = patch.count > maxDiffChars
                                ? String(patch.prefix(maxDiffChars)) + "\n…[truncated]"
                                : patch
                            block += "\n  Diff (\(diff.path)):\n\(clipped)"
                        } else if !diff.newText.isEmpty {
                            let clipped = diff.newText.count > maxDiffChars
                                ? String(diff.newText.prefix(maxDiffChars)) + "\n…[truncated]"
                                : diff.newText
                            block += "\n  New content (\(diff.path)):\n\(clipped)"
                        }
                    }
                }
                toolSections.append(block)
            case let .question(request, resolution):
                guard let resolution else { break }
                let answersByID: [String: AgentQuestionAnswer]
                if case let .answered(answers) = resolution {
                    answersByID = Dictionary(uniqueKeysWithValues: answers.map { ($0.questionID, $0) })
                } else {
                    answersByID = [:]
                }
                for question in request.questions {
                    let answerText: String
                    if let ans = answersByID[question.id], !ans.isEmpty {
                        answerText = question.isSecret ? "••••••••" : ans.formattedDisplayText
                    } else {
                        answerText = "Skipped"
                    }
                    questionSections.append("- Q: \(question.prompt)\n  A: \(answerText)")
                }
            case .thinking, .approval, .plan, .handoff, .notice, .error:
                break
            }
        }

        if !toolSections.isEmpty {
            sections.append("Tools:\n\(toolSections.joined(separator: "\n"))")
        }
        if !questionSections.isEmpty {
            sections.append("Questions:\n\(questionSections.joined(separator: "\n"))")
        }
        if !assistantParts.isEmpty {
            sections.append("Assistant:\n\(assistantParts.joined(separator: "\n\n"))")
        }

        return sections.joined(separator: "\n")
    }

    private static func boundedUTF8Prefix(_ text: String, limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var bytes = Array(text.utf8.prefix(limit))
        while String(bytes: bytes, encoding: .utf8) == nil {
            bytes.removeLast()
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
