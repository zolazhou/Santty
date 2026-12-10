import Foundation

/// Read-only formatter backing `santty thread read <thread-id> [--start-turn N] [--end-turn M] [--include-tools]`.
/// Enforces a UTF-8-safe 256 KiB response ceiling matching `CLITextSnapshot.maximumBytes`.
enum AgentThreadReadFormatter {
    static let maximumBytes = CLITextSnapshot.maximumBytes
    private static let maxToolOutputChars = 8_192
    private static let maxDiffChars = 8_192

    static func response(for thread: PersistedAgentThread, request: CLIRequest) throws -> CLIResponse {
        try request.validate()
        guard request.command == "thread.read" else {
            throw CLIError("Expected thread.read request.")
        }

        let totalTurns = thread.turns.count
        guard totalTurns > 0 else {
            if let startTurn = request.startTurn {
                throw CLIError("--start-turn \(startTurn) exceeds the thread's turn count (0).")
            }
            return CLIResponse(
                text: "",
                truncated: false,
                threadID: thread.summary.id,
                title: thread.summary.title,
                totalTurns: 0
            )
        }

        let start = request.startTurn ?? 1
        if start > totalTurns {
            throw CLIError("--start-turn \(start) exceeds the thread's turn count (\(totalTurns)).")
        }
        let end = min(request.endTurn ?? totalTurns, totalTurns)
        let includeTools = request.includeTools == true

        var renderedTurns: [(number: Int, text: String)] = []
        renderedTurns.reserveCapacity(end - start + 1)
        for turnNumber in start...end {
            let persistedTurn = thread.turns[turnNumber - 1]
            let domainTurn = persistedTurn.toDomain(defaultProviderID: thread.summary.activeProviderID)
            let formatted = renderTurn(domainTurn, number: turnNumber, includeTools: includeTools)
            renderedTurns.append((number: turnNumber, text: formatted))
        }

        let separator = "\n\n---\n\n"
        var output = ""
        var returnedEnd = start
        var didTruncate = false

        for (offset, entry) in renderedTurns.enumerated() {
            let chunk = offset == 0 ? entry.text : (separator + entry.text)
            let remaining = maximumBytes - output.utf8.count
            if chunk.utf8.count <= remaining {
                output += chunk
                returnedEnd = entry.number
            } else {
                if offset == 0 {
                    output = boundedUTF8Prefix(chunk, limit: maximumBytes)
                    returnedEnd = entry.number
                } else if remaining > 128 {
                    output += boundedUTF8Prefix(chunk, limit: remaining)
                    returnedEnd = entry.number
                }
                didTruncate = true
                break
            }
        }

        return CLIResponse(
            text: output,
            truncated: didTruncate,
            threadID: thread.summary.id,
            title: thread.summary.title,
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
