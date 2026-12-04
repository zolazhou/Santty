import Foundation

/// Builds a token-budgeted portable context handoff preamble (inspired by T3 Code's
/// cross-provider handoff) when switching Agents mid-thread or when a native session expires.
/// - Preserves the original first user request so long-horizon intent is never lost.
/// - Packs the most recent turns (user prompt, assistant text, concise tool/diff outcomes)
///   backwards up to `maxCharacters`, omitting internal chain-of-thought and raw huge logs.
enum AgentContextHandoffBuilder {
    static let defaultMaxCharacters = 24_000

    static func buildWirePrompt(
        priorTurns: [AgentTurn],
        fromProvider: NativeAgentProviderID?,
        toProvider: NativeAgentProviderID,
        newUserMessage: String,
        maxCharacters: Int = defaultMaxCharacters
    ) -> String {
        let nonEmptyTurns = priorTurns.filter { turn in
            !turn.userText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || turn.items.contains {
                    if case let .assistantText(_, text, _) = $0 { return !text.isEmpty }
                    return false
                }
        }
        guard !nonEmptyTurns.isEmpty else { return newUserMessage }

        let renderedTurns = nonEmptyTurns.map { renderTurn($0) }
        let selected = selectBudgetedTurns(renderedTurns, maxCharacters: max(2_000, maxCharacters))

        let fromLabel = fromProvider.map { displayName(for: $0) } ?? "a previous session"
        let toLabel = displayName(for: toProvider)
        let header = """
        <prior_conversation_handoff>
        This conversation is continuing from \(fromLabel) into \(toLabel). Use the prior context below to answer seamlessly without asking the user to repeat themselves.

        \(selected)
        </prior_conversation_handoff>

        """
        return header + newUserMessage
    }

    private static func renderTurn(_ turn: AgentTurn) -> String {
        var sections: [String] = []
        let userText = turn.userText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !userText.isEmpty {
            sections.append("User:\n\(truncate(userText, limit: 3_000))")
        }

        var toolLines: [String] = []
        var assistantParts: [String] = []

        for item in turn.items {
            switch item {
            case let .assistantText(_, text, _):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    assistantParts.append(trimmed)
                }
            case let .toolCall(call):
                var summary = "- \(call.title) [\(call.status.rawValue)]"
                if !call.diffs.isEmpty {
                    let paths = call.diffs.map(\.path).joined(separator: ", ")
                    summary += " (edited: \(paths))"
                } else if !call.locations.isEmpty {
                    let locs = call.locations.prefix(3).joined(separator: ", ")
                    summary += " (\(locs))"
                }
                toolLines.append(summary)
            case .thinking, .approval, .plan, .handoff, .notice, .error:
                // Omit internal chain-of-thought and transient UI noise.
                break
            }
        }

        if !toolLines.isEmpty {
            let capped = Array(toolLines.prefix(12)).joined(separator: "\n")
            sections.append("Tools:\n\(capped)")
        }
        if !assistantParts.isEmpty {
            let joined = assistantParts.joined(separator: "\n\n")
            sections.append("Assistant:\n\(truncate(joined, limit: 4_000))")
        }

        return sections.joined(separator: "\n")
    }

    private static func selectBudgetedTurns(_ rendered: [String], maxCharacters: Int) -> String {
        guard !rendered.isEmpty else { return "" }
        let full = rendered.joined(separator: "\n\n---\n\n")
        if full.count <= maxCharacters {
            return full
        }

        // Always keep the first turn (original goal), truncated if needed, then pack latest turns backwards.
        let first = truncate(rendered[0], limit: min(2_400, maxCharacters / 3))
        var remainingBudget = maxCharacters - first.count - 120
        var tail: [String] = []

        for idx in stride(from: rendered.count - 1, through: 1, by: -1) {
            let candidate = rendered[idx]
            let cost = candidate.count + 7
            if cost <= remainingBudget {
                tail.append(candidate)
                remainingBudget -= cost
            } else if tail.isEmpty, remainingBudget > 400 {
                tail.append(truncate(candidate, limit: remainingBudget))
                remainingBudget = 0
                break
            } else {
                break
            }
        }

        tail.reverse()
        let omittedCount = max(0, rendered.count - 1 - tail.count)
        var parts = [first]
        if omittedCount > 0 {
            parts.append("[... \(omittedCount) earlier turn(s) omitted for context budget ...]")
        }
        parts.append(contentsOf: tail)
        return parts.joined(separator: "\n\n---\n\n")
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let safeLimit = max(32, limit - 16)
        return String(text.prefix(safeLimit)) + "\n…[truncated]"
    }

    private static func displayName(for providerID: NativeAgentProviderID) -> String {
        NativeAgentProviderDescriptor.builtIn(for: providerID)?.displayName ?? providerID.rawValue
    }
}
