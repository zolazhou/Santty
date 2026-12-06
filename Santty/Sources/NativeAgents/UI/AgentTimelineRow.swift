import Foundation

/// Flattened row model consumed by `AgentTimelineTableView` (`NSTableView`).
/// Keeping rows granular allows finalized Markdown blocks to stay cached while only
/// the trailing active block invalidates during streaming.
enum AgentTimelineRow: Equatable {
    case userMessage(id: String, text: String, imagePaths: [String])
    case markdownProse(id: String, source: String, isFinal: Bool)
    case markdownTable(id: String, source: String, isFinal: Bool)
    case codeBlock(id: String, language: String?, code: String, isFinal: Bool)
    case thinking(id: String, text: String, isStreaming: Bool, isExpanded: Bool)
    case activityGroup(
        id: String,
        calls: [AgentToolCallSnapshot],
        approvedToolCallIDs: Set<String>,
        isTurnActive: Bool,
        isExpanded: Bool,
        expandedCallIDs: Set<String>
    )
    case toolCall(id: String, call: AgentToolCallSnapshot, isExpanded: Bool)
    case approval(id: String, request: AgentApprovalRequest, resolution: AgentApprovalDecision?)
    case plan(id: String, entries: [AgentPlanEntry])
    case handoff(id: String, fromProvider: NativeAgentProviderID, toProvider: NativeAgentProviderID)
    case notice(id: String, text: String, isError: Bool)
    case turnStatus(id: String, status: AgentTurnStatus, usage: AgentTokenUsage?)

    var id: String {
        switch self {
        case let .userMessage(id, _, _): id
        case let .markdownProse(id, _, _): id
        case let .markdownTable(id, _, _): id
        case let .codeBlock(id, _, _, _): id
        case let .thinking(id, _, _, _): id
        case let .activityGroup(id, _, _, _, _, _): id
        case let .toolCall(id, _, _): id
        case let .approval(id, _, _): id
        case let .plan(id, _): id
        case let .handoff(id, _, _): id
        case let .notice(id, _, _): id
        case let .turnStatus(id, _, _): id
        }
    }

    static func flatten(
        turns: [AgentTurn],
        expandedRowIDs: Set<String>,
        collapsedGroupIDs: Set<String> = []
    ) -> [AgentTimelineRow] {
        var rows: [AgentTimelineRow] = []
        rows.reserveCapacity(turns.count * 4)

        for turn in turns {
            let displayText: String
            let displayImages: [String]
            if !turn.userImages.isEmpty {
                displayText = turn.userText
                displayImages = turn.userImages
            } else if turn.userText.contains("@") {
                let extracted = AgentUserImageExtractor.extract(from: turn.userText)
                displayText = extracted.cleanedText
                displayImages = extracted.imagePaths
            } else {
                displayText = turn.userText
                displayImages = []
            }

            if !displayText.isEmpty || !displayImages.isEmpty {
                rows.append(.userMessage(id: "user:\(turn.id)", text: displayText, imagePaths: displayImages))
            }

            // Collect tool call IDs that were explicitly approved in this turn so
            // they can carry the protection shield without splitting the activity feed.
            var approvedToolCallIDs = Set<String>()
            for item in turn.items {
                if case let .approval(request, resolution) = item,
                   case .selected = resolution,
                   let toolCallID = request.toolCallID, !toolCallID.isEmpty {
                    approvedToolCallIDs.insert(toolCallID)
                }
            }

            var pendingCalls: [AgentToolCallSnapshot] = []
            var pendingCallIDs = Set<String>()

            func flushPendingCalls(isTrailingActiveGroup: Bool) {
                guard !pendingCalls.isEmpty else { return }
                let groupID = "activity:\(turn.id):\(pendingCalls[0].id)"
                let relevantExpandedCalls = Set(
                    pendingCalls
                        .map { "tool:\($0.id)" }
                        .filter { expandedRowIDs.contains($0) }
                )
                let relevantApprovedIDs = approvedToolCallIDs.intersection(pendingCallIDs)
                rows.append(.activityGroup(
                    id: groupID,
                    calls: pendingCalls,
                    approvedToolCallIDs: relevantApprovedIDs,
                    isTurnActive: isTrailingActiveGroup && turn.status.isActive,
                    isExpanded: !collapsedGroupIDs.contains(groupID),
                    expandedCallIDs: relevantExpandedCalls
                ))
                pendingCalls.removeAll(keepingCapacity: true)
                pendingCallIDs.removeAll(keepingCapacity: true)
            }

            for item in turn.items {
                switch item {
                case let .toolCall(call):
                    pendingCalls.append(call)
                    pendingCallIDs.insert(call.id)

                case let .approval(request, resolution):
                    // Active pending approvals render in the docked approval card above Composer.
                    guard let resolution else { continue }
                    // Keep contiguous activity groups intact when a resolved approval belongs to
                    // one of the calls already in the active group.
                    if case .selected = resolution,
                       let toolCallID = request.toolCallID,
                       pendingCallIDs.contains(toolCallID) {
                        continue
                    }
                    flushPendingCalls(isTrailingActiveGroup: false)
                    rows.append(.approval(
                        id: "approval:\(request.id)",
                        request: request,
                        resolution: resolution
                    ))

                case let .assistantText(itemID, text, isStreaming):
                    flushPendingCalls(isTrailingActiveGroup: false)
                    let blocks = StreamingBlockSplitter.split(text, isStreaming: isStreaming)
                    for block in blocks {
                        switch block {
                        case let .prose(index, source, isFinal):
                            rows.append(.markdownProse(
                                id: "\(itemID):p:\(index)",
                                source: source,
                                isFinal: isFinal
                            ))
                        case let .table(index, source, isFinal):
                            rows.append(.markdownTable(
                                id: "\(itemID):t:\(index)",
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
                    flushPendingCalls(isTrailingActiveGroup: false)
                    rows.append(.thinking(
                        id: itemID,
                        text: text,
                        isStreaming: isStreaming,
                        isExpanded: expandedRowIDs.contains(itemID)
                    ))

                case let .plan(itemID, entries):
                    flushPendingCalls(isTrailingActiveGroup: false)
                    if !entries.isEmpty {
                        rows.append(.plan(id: itemID, entries: entries))
                    }

                case let .handoff(itemID, fromProvider, toProvider):
                    flushPendingCalls(isTrailingActiveGroup: false)
                    rows.append(.handoff(id: itemID, fromProvider: fromProvider, toProvider: toProvider))

                case let .notice(itemID, text):
                    flushPendingCalls(isTrailingActiveGroup: false)
                    rows.append(.notice(id: itemID, text: text, isError: false))

                case let .error(itemID, text):
                    flushPendingCalls(isTrailingActiveGroup: false)
                    rows.append(.notice(id: itemID, text: text, isError: true))
                }
            }

            flushPendingCalls(isTrailingActiveGroup: true)

            if turn.status.isActive || turn.usage != nil {
                rows.append(.turnStatus(id: "status:\(turn.id)", status: turn.status, usage: turn.usage))
            }
        }

        return rows
    }
}
