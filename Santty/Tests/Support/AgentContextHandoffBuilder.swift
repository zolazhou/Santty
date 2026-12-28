import SanttyAgentClient
import Foundation

/// Builds a token-budgeted portable context handoff preamble (inspired by T3 Code's
/// cross-provider handoff) when switching Agents mid-thread or when a native session expires.
/// - Supports both `.full` handoffs (fresh session) and `.delta(sinceTurnID:)` handoffs
///   (resuming an existing provider session with only the turns that happened while it was inactive).
/// - Estimates token budgets with ASCII vs. non-ASCII (CJK) density awareness instead of raw char counts.
/// - Preserves the original first turn in the slice so long-horizon intent is never lost, packs the
///   most recent turns backwards, preserves tool-only / image-only / interrupted turns, and emits a
///   `santty thread read` pointer whenever history is omitted or summarized.
enum AgentContextHandoffBuilder {
    private static let threadReader = "santty thread read"

    enum Mode: Sendable, Equatable {
        case full
        case delta(sinceTurnID: String)
    }

    static let defaultMaxTokens = 16_000
    static let minimumConfigurableTokens = 1_024
    static let maximumConfigurableTokens = 64_000
    static let tokenCapEnvironmentKey = "SANTTY_CONTEXT_HANDOFF_TOKEN_CAP"

    private static let perTurnUserMaxTokens = 1_200
    private static let perTurnAssistantMaxTokens = 1_600
    private static let maxToolCallsPerTurn = 12
    private static let maxImagesPerTurn = 8

    private struct NumberedTurn {
        let number: Int // 1-based index into full thread turns
        let turn: AgentTurn
    }

    private struct RenderedTurn {
        let number: Int
        let text: String
        let tokenCount: Int
        let wasTruncatedOrSummarized: Bool
    }

    static func configuredMaxTokens(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        guard let raw = environment[tokenCapEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let parsed = Int(raw)
        else {
            return defaultMaxTokens
        }
        return min(maximumConfigurableTokens, max(minimumConfigurableTokens, parsed))
    }

    /// Conservative cross-script token estimator:
    /// ASCII averages ~3.5 chars/token (code & English prose); non-ASCII scalars (e.g. CJK) average ~1 token/scalar.
    static func estimateTokens(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var asciiScalars = 0
        var nonASCIIScalars = 0
        for scalar in text.unicodeScalars {
            if scalar.isASCII {
                asciiScalars += 1
            } else {
                nonASCIIScalars += 1
            }
        }
        return max(1, Int(ceil(Double(asciiScalars) / 3.5 + Double(nonASCIIScalars))))
    }

    static func buildWirePrompt(
        priorTurns: [AgentTurn],
        fromProvider: NativeAgentProviderID?,
        toProvider: NativeAgentProviderID,
        newUserMessage: String,
        mode: Mode = .full,
        threadID: UUID? = nil,
        maxTokens: Int = configuredMaxTokens()
    ) -> String {
        let numberedAll = priorTurns.enumerated().map { NumberedTurn(number: $0.offset + 1, turn: $0.element) }
        let effectiveMode: Mode
        let scopedTurns: [NumberedTurn]

        switch mode {
        case .full:
            effectiveMode = .full
            scopedTurns = numberedAll
        case let .delta(sinceTurnID):
            if let anchorIdx = priorTurns.lastIndex(where: { $0.id == sinceTurnID }) {
                effectiveMode = .delta(sinceTurnID: sinceTurnID)
                let startIndex = anchorIdx + 1
                scopedTurns = startIndex < numberedAll.count ? Array(numberedAll[startIndex...]) : []
            } else {
                // Defensive fallback: if the anchor turn cannot be located, send full history.
                effectiveMode = .full
                scopedTurns = numberedAll
            }
        }

        let eligibleTurns = scopedTurns.filter { isEligibleTurn($0.turn) }
        guard !eligibleTurns.isEmpty else { return newUserMessage }

        let renderedTurns = eligibleTurns.map { renderTurn($0, targetProvider: toProvider) }
        let selection = selectBudgetedTurns(
            renderedTurns,
            maxTokens: max(256, maxTokens),
            threadID: threadID
        )

        let fromLabel = fromProvider.map { displayName(for: $0) } ?? "a previous session"
        let toLabel = displayName(for: toProvider)

        let introLine: String
        switch effectiveMode {
        case .full:
            introLine = "This conversation is continuing from \(fromLabel) into \(toLabel). Use the prior context below to answer seamlessly without asking the user to repeat themselves."
        case .delta:
            introLine = "You are resuming your existing \(toLabel) session in this conversation. While you were inactive, the conversation continued with \(fromLabel). Below are only the new turns since your last turn; combine them with your existing session memory and answer seamlessly without asking the user to repeat themselves."
        }

        var footerNote = ""
        if let threadID, !selection.didOmitTurns, selection.hadTruncatedOrSummarizedContent {
            let firstNum = eligibleTurns.first?.number ?? 1
            let lastNum = eligibleTurns.last?.number ?? priorTurns.count
            footerNote = "\n\nNote: Full turn text and tool outputs are available on demand via `\(threadReader) \(threadID.uuidString) --start-turn \(firstNum) --end-turn \(lastNum) --include-tools`."
        }

        let header = """
        <prior_conversation_handoff>
        \(introLine)

        \(selection.body)\(footerNote)
        </prior_conversation_handoff>

        """
        return header + newUserMessage
    }

    private static func isEligibleTurn(_ turn: AgentTurn) -> Bool {
        if !turn.userText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if !turn.userImages.isEmpty {
            return true
        }
        return turn.items.contains { item in
            switch item {
            case let .assistantText(_, text, _):
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .toolCall:
                return true
            case let .question(_, resolution):
                return resolution != nil
            case .thinking, .approval, .plan, .handoff, .notice, .error:
                return false
            }
        }
    }

    private static func renderTurn(
        _ entry: NumberedTurn,
        targetProvider: NativeAgentProviderID
    ) -> RenderedTurn {
        let turn = entry.turn
        var sections: [String] = []
        var wasTruncatedOrSummarized = false

        var heading = "### Turn \(entry.number)"
        if let providerID = turn.providerID, providerID != targetProvider {
            heading += " (\(displayName(for: providerID)))"
        }
        switch turn.status {
        case .completed(.cancelled):
            heading += " [interrupted]"
        case let .failed(reason):
            let cleanedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanedReason.isEmpty {
                heading += " [failed]"
            } else {
                let shortReason = truncateByCharacters(cleanedReason, limit: 120)
                heading += " [failed: \(shortReason)]"
            }
        case .running, .waitingApproval, .completed:
            break
        }
        sections.append(heading)

        let userText = turn.userText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !userText.isEmpty {
            let truncated = truncate(userText, maxTokens: perTurnUserMaxTokens)
            if truncated.wasTruncated { wasTruncatedOrSummarized = true }
            sections.append("User:\n\(truncated.text)")
        }

        if !turn.userImages.isEmpty {
            wasTruncatedOrSummarized = true
            let names = turn.userImages.prefix(maxImagesPerTurn).map {
                let name = ($0 as NSString).lastPathComponent
                return name.isEmpty ? $0 : name
            }
            let suffix = turn.userImages.count > maxImagesPerTurn
                ? ", +\(turn.userImages.count - maxImagesPerTurn) more"
                : ""
            sections.append("Attachments: [\(turn.userImages.count) image(s): \(names.joined(separator: ", "))\(suffix)]")
        }

        var toolLines: [String] = []
        var questionLines: [String] = []
        var assistantParts: [String] = []

        for item in turn.items {
            switch item {
            case let .assistantText(_, text, _):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    assistantParts.append(trimmed)
                }
            case let .toolCall(call):
                wasTruncatedOrSummarized = true
                var summary = "- \(call.title) [\(call.status.rawValue)]"
                if !call.diffs.isEmpty {
                    let paths = call.diffs.map(\.path).joined(separator: ", ")
                    summary += " (edited: \(paths))"
                } else if !call.locations.isEmpty {
                    let locs = call.locations.prefix(3).joined(separator: ", ")
                    summary += " (\(locs))"
                }
                toolLines.append(summary)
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
                    questionLines.append("- Q: \(question.prompt)\n  A: \(answerText)")
                }
            case .thinking, .approval, .plan, .handoff, .notice, .error:
                // Omit internal chain-of-thought and transient UI noise.
                break
            }
        }

        if !toolLines.isEmpty {
            var capped = Array(toolLines.prefix(maxToolCallsPerTurn))
            if toolLines.count > maxToolCallsPerTurn {
                capped.append("- … (\(toolLines.count - maxToolCallsPerTurn) more tool call(s))")
            }
            sections.append("Tools:\n\(capped.joined(separator: "\n"))")
        }
        if !questionLines.isEmpty {
            sections.append("Questions:\n\(questionLines.joined(separator: "\n"))")
        }
        if !assistantParts.isEmpty {
            let joined = assistantParts.joined(separator: "\n\n")
            let truncated = truncate(joined, maxTokens: perTurnAssistantMaxTokens)
            if truncated.wasTruncated { wasTruncatedOrSummarized = true }
            sections.append("Assistant:\n\(truncated.text)")
        }

        let body = sections.joined(separator: "\n")
        return RenderedTurn(
            number: entry.number,
            text: body,
            tokenCount: estimateTokens(body),
            wasTruncatedOrSummarized: wasTruncatedOrSummarized
        )
    }

    private struct SelectionResult {
        let body: String
        let didOmitTurns: Bool
        let hadTruncatedOrSummarizedContent: Bool
    }

    private static func selectBudgetedTurns(
        _ rendered: [RenderedTurn],
        maxTokens: Int,
        threadID: UUID?
    ) -> SelectionResult {
        guard !rendered.isEmpty else {
            return SelectionResult(body: "", didOmitTurns: false, hadTruncatedOrSummarizedContent: false)
        }
        let separator = "\n\n---\n\n"
        let separatorTokens = 3
        let totalTokens = rendered.reduce(0) { $0 + $1.tokenCount } + max(0, rendered.count - 1) * separatorTokens
        let anyTruncated = rendered.contains(where: \.wasTruncatedOrSummarized)

        if totalTokens <= maxTokens {
            return SelectionResult(
                body: rendered.map(\.text).joined(separator: separator),
                didOmitTurns: false,
                hadTruncatedOrSummarizedContent: anyTruncated
            )
        }

        // Single-turn over-budget case: keep that turn truncated to fit the budget.
        if rendered.count == 1 {
            let truncated = truncate(rendered[0].text, maxTokens: maxTokens)
            return SelectionResult(
                body: truncated.text,
                didOmitTurns: false,
                hadTruncatedOrSummarizedContent: anyTruncated || truncated.wasTruncated
            )
        }

        // Always keep the first turn in the slice (original goal / earliest delta anchor),
        // then pack the most recent turns backwards within the remaining token budget.
        let firstCap = max(64, min(1_200, maxTokens / 3))
        let firstTruncated = truncate(rendered[0].text, maxTokens: firstCap)
        let firstTokens = estimateTokens(firstTruncated.text)
        let noticeReserve = threadID != nil ? 48 : 24
        var remainingBudget = max(0, maxTokens - firstTokens - noticeReserve)
        var tail: [RenderedTurn] = []

        for idx in stride(from: rendered.count - 1, through: 1, by: -1) {
            let candidate = rendered[idx]
            let cost = candidate.tokenCount + separatorTokens
            if cost <= remainingBudget {
                tail.append(candidate)
                remainingBudget -= cost
            } else if tail.isEmpty, remainingBudget >= 80 {
                let clipped = truncate(candidate.text, maxTokens: remainingBudget)
                tail.append(RenderedTurn(
                    number: candidate.number,
                    text: clipped.text,
                    tokenCount: estimateTokens(clipped.text),
                    wasTruncatedOrSummarized: true
                ))
                remainingBudget = 0
                break
            } else {
                break
            }
        }

        tail.reverse()
        let omittedCount = max(0, rendered.count - 1 - tail.count)
        var parts = [firstTruncated.text]

        if omittedCount > 0 {
            let firstOmitted = rendered[1].number
            let lastOmitted = rendered[rendered.count - 1 - tail.count].number
            let rangeText = firstOmitted == lastOmitted
                ? "turn \(firstOmitted)"
                : "turns \(firstOmitted)–\(lastOmitted)"
            let notice: String
            if let threadID {
                notice = "[... \(rangeText) (\(omittedCount) earlier turn(s)) omitted for context budget. Inspect on demand: `\(threadReader) \(threadID.uuidString) --start-turn \(firstOmitted) --end-turn \(lastOmitted)` (add `--include-tools` for full tool outputs/diffs) ...]"
            } else {
                notice = "[... \(rangeText) (\(omittedCount) earlier turn(s)) omitted for context budget ...]"
            }
            parts.append(notice)
        }

        parts.append(contentsOf: tail.map(\.text))
        return SelectionResult(
            body: parts.joined(separator: separator),
            didOmitTurns: omittedCount > 0,
            hadTruncatedOrSummarizedContent: true
        )
    }

    private static func truncate(_ text: String, maxTokens: Int) -> (text: String, wasTruncated: Bool) {
        guard estimateTokens(text) > maxTokens else { return (text, false) }
        let suffix = "\n…[truncated]"
        let targetTokens = max(8, maxTokens - estimateTokens(suffix))
        var consumedCost = 0.0
        var endIndex = text.startIndex
        for idx in text.indices {
            let ch = text[idx]
            var chCost = 0.0
            for scalar in ch.unicodeScalars {
                chCost += scalar.isASCII ? (1.0 / 3.5) : 1.0
            }
            if consumedCost + chCost > Double(targetTokens) {
                break
            }
            consumedCost += chCost
            endIndex = text.index(after: idx)
        }
        return (String(text[..<endIndex]) + suffix, true)
    }

    private static func truncateByCharacters(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let safeLimit = max(16, limit - 1)
        return String(text.prefix(safeLimit)) + "…"
    }

    private static func displayName(for providerID: NativeAgentProviderID) -> String {
        NativeAgentProviderDescriptor.builtIn(for: providerID)?.displayName ?? providerID.rawValue
    }
}

extension AgentPendingHandoff {
    var builderMode: AgentContextHandoffBuilder.Mode {
        switch self {
        case .full: .full
        case let .delta(_, sinceTurnID): .delta(sinceTurnID: sinceTurnID)
        }
    }
}
