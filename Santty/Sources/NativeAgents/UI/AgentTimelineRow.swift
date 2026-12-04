import Foundation

/// Flattened row model consumed by `AgentTimelineTableView` (`NSTableView`).
/// Keeping rows granular allows finalized Markdown blocks to stay cached while only
/// the trailing active block invalidates during streaming.
enum AgentTimelineRow: Equatable {
    case userMessage(id: String, text: String)
    case markdownProse(id: String, source: String, isFinal: Bool)
    case codeBlock(id: String, language: String?, code: String, isFinal: Bool)
    case thinking(id: String, text: String, isStreaming: Bool, isExpanded: Bool)
    case toolCall(id: String, call: AgentToolCallSnapshot, isExpanded: Bool)
    case approval(id: String, request: AgentApprovalRequest, resolution: AgentApprovalDecision?)
    case plan(id: String, entries: [AgentPlanEntry])
    case handoff(id: String, fromProvider: NativeAgentProviderID, toProvider: NativeAgentProviderID)
    case notice(id: String, text: String, isError: Bool)
    case turnStatus(id: String, status: AgentTurnStatus, usage: AgentTokenUsage?)

    var id: String {
        switch self {
        case let .userMessage(id, _): id
        case let .markdownProse(id, _, _): id
        case let .codeBlock(id, _, _, _): id
        case let .thinking(id, _, _, _): id
        case let .toolCall(id, _, _): id
        case let .approval(id, _, _): id
        case let .plan(id, _): id
        case let .handoff(id, _, _): id
        case let .notice(id, _, _): id
        case let .turnStatus(id, _, _): id
        }
    }

    static func flatten(turns: [AgentTurn], expandedRowIDs: Set<String>) -> [AgentTimelineRow] {
        var rows: [AgentTimelineRow] = []
        rows.reserveCapacity(turns.count * 4)

        for turn in turns {
            if !turn.userText.isEmpty {
                rows.append(.userMessage(id: "user:\(turn.id)", text: turn.userText))
            }

            for item in turn.items {
                switch item {
                case let .assistantText(itemID, text, isStreaming):
                    let blocks = StreamingBlockSplitter.split(text, isStreaming: isStreaming)
                    for block in blocks {
                        switch block {
                        case let .prose(index, source, isFinal):
                            rows.append(.markdownProse(
                                id: "\(itemID):p:\(index)",
                                source: source,
                                isFinal: isFinal
                            ))
                        case let .codeBlock(index, language, code, isFinal):
                            rows.append(.codeBlock(
                                id: "\(itemID):c:\(index)",
                                language: language,
                                code: code,
                                isFinal: isFinal
                            ))
                        }
                    }

                case let .thinking(itemID, text, isStreaming):
                    rows.append(.thinking(
                        id: itemID,
                        text: text,
                        isStreaming: isStreaming,
                        isExpanded: expandedRowIDs.contains(itemID)
                    ))

                case let .toolCall(call):
                    let rowID = "tool:\(call.id)"
                    rows.append(.toolCall(
                        id: rowID,
                        call: call,
                        isExpanded: expandedRowIDs.contains(rowID)
                    ))

                case let .approval(request, resolution):
                    // Active pending approvals are rendered in the docked approval card above Composer;
                    // resolved approvals leave a quiet one-line audit note in the timeline.
                    if let resolution {
                        rows.append(.approval(
                            id: "approval:\(request.id)",
                            request: request,
                            resolution: resolution
                        ))
                    }

                case let .plan(itemID, entries):
                    if !entries.isEmpty {
                        rows.append(.plan(id: itemID, entries: entries))
                    }

                case let .handoff(itemID, fromProvider, toProvider):
                    rows.append(.handoff(id: itemID, fromProvider: fromProvider, toProvider: toProvider))

                case let .notice(itemID, text):
                    rows.append(.notice(id: itemID, text: text, isError: false))

                case let .error(itemID, text):
                    rows.append(.notice(id: itemID, text: text, isError: true))
                }
            }

            if turn.status.isActive || turn.usage != nil {
                rows.append(.turnStatus(id: "status:\(turn.id)", status: turn.status, usage: turn.usage))
            }
        }

        return rows
    }
}
