import Foundation

/// An individual step displayed inside an `AgentActivityGroup` (either a reasoning block
/// or a tool call). Absorbing thinking steps into the group keeps a contiguous work segment
/// intact until an intermediate assistant output splits it.
enum AgentActivityStep: Equatable, Sendable {
    case thinking(
        id: String,
        text: String,
        isStreaming: Bool,
        durationSeconds: TimeInterval?
    )
    case toolCall(AgentToolCallSnapshot)

    var id: String {
        switch self {
        case let .thinking(id, _, _, _): id
        case let .toolCall(call): "tool:\(call.id)"
        }
    }

    /// Stable identifier seed for deriving an activity group's ID.
    var groupSeedID: String {
        switch self {
        case let .thinking(id, _, _, _): id
        case let .toolCall(call): call.id
        }
    }

    var isActive: Bool {
        switch self {
        case let .thinking(_, _, isStreaming, _):
            return isStreaming
        case let .toolCall(call):
            return call.status == .inProgress || call.status == .pending
        }
    }
}

/// Flattened row model consumed by `AgentTimelineTableView` (`NSTableView`).
/// Keeping rows granular allows finalized Markdown blocks to stay cached while only
/// the trailing active block invalidates during streaming.
enum AgentTimelineRow: Equatable {
    case userMessage(id: String, text: String, imagePaths: [String])
    case turnWorkHeader(id: String, title: String, isExpanded: Bool)
    case markdownProse(id: String, source: String, isFinal: Bool, indentLevel: Int = 0)
    case markdownTable(id: String, source: String, isFinal: Bool, indentLevel: Int = 0)
    case codeBlock(id: String, language: String?, code: String, isFinal: Bool, indentLevel: Int = 0)
    case thinking(
        id: String,
        text: String,
        isStreaming: Bool,
        durationSeconds: TimeInterval? = nil,
        isExpanded: Bool,
        indentLevel: Int = 0
    )
    case activityGroup(
        id: String,
        titleOverride: String? = nil,
        steps: [AgentActivityStep],
        approvedToolCallIDs: Set<String>,
        isTurnActive: Bool,
        isDefaultExpanded: Bool,
        isExpanded: Bool,
        expandedStepIDs: Set<String>,
        indentLevel: Int = 0
    )
    case toolCall(id: String, call: AgentToolCallSnapshot, isExpanded: Bool)
    case approval(id: String, request: AgentApprovalRequest, resolution: AgentApprovalDecision?, indentLevel: Int = 0)
    case plan(id: String, entries: [AgentPlanEntry], indentLevel: Int = 0)
    case handoff(id: String, fromProvider: NativeAgentProviderID, toProvider: NativeAgentProviderID)
    case notice(id: String, text: String, isError: Bool, indentLevel: Int = 0)
    case turnStatus(id: String, status: AgentTurnStatus, usage: AgentTokenUsage?)

    var id: String {
        switch self {
        case let .userMessage(id, _, _): id
        case let .turnWorkHeader(id, _, _): id
        case let .markdownProse(id, _, _, _): id
        case let .markdownTable(id, _, _, _): id
        case let .codeBlock(id, _, _, _, _): id
        case let .thinking(id, _, _, _, _, _): id
        case let .activityGroup(id, _, _, _, _, _, _, _, _): id
        case let .toolCall(id, _, _): id
        case let .approval(id, _, _, _): id
        case let .plan(id, _, _): id
        case let .handoff(id, _, _): id
        case let .notice(id, _, _, _): id
        case let .turnStatus(id, _, _): id
        }
    }

    private enum WorkEntry {
        case activitySegment(
            id: String,
            steps: [AgentActivityStep],
            approvedToolCallIDs: Set<String>
        )
        case assistantText(id: String, text: String, isStreaming: Bool)
        case approval(request: AgentApprovalRequest, resolution: AgentApprovalDecision)
        case plan(id: String, entries: [AgentPlanEntry])
        case handoff(id: String, fromProvider: NativeAgentProviderID, toProvider: NativeAgentProviderID)
        case notice(id: String, text: String, isError: Bool)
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

            let lastWorkIndex = turn.items.lastIndex(where: Self.isWorkPhaseItem)

            guard let lastWorkIndex else {
                // Pure conversational turn (no thinking, tool calls, plans, or resolved approvals).
                for item in turn.items {
                    appendStandaloneItem(item, indentLevel: 0, expandedRowIDs: expandedRowIDs, to: &rows)
                }
                if turn.status.isActive || turn.usage != nil {
                    rows.append(.turnStatus(id: "status:\(turn.id)", status: turn.status, usage: turn.usage))
                }
                continue
            }

            let workSlice = turn.items[...lastWorkIndex]
            let trailingSlice = turn.items[(lastWorkIndex + 1)...]
            let hasTrailingAssistantText = trailingSlice.contains { item in
                if case let .assistantText(_, text, _) = item {
                    return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                return false
            }

            // Group contiguous thinking + tool calls inside the work phase,
            // splitting only on intermediate assistant text or non-absorbed items.
            var workEntries: [WorkEntry] = []
            var pendingSteps: [AgentActivityStep] = []
            var pendingCallIDs = Set<String>()

            func flushPendingSteps() {
                guard !pendingSteps.isEmpty else { return }
                let seedID = pendingSteps[0].groupSeedID
                let groupID = "activity:\(turn.id):\(seedID)"
                let relevantApprovedIDs = approvedToolCallIDs.intersection(pendingCallIDs)
                workEntries.append(.activitySegment(
                    id: groupID,
                    steps: pendingSteps,
                    approvedToolCallIDs: relevantApprovedIDs
                ))
                pendingSteps.removeAll(keepingCapacity: true)
                pendingCallIDs.removeAll(keepingCapacity: true)
            }

            for item in workSlice {
                switch item {
                case let .toolCall(call):
                    pendingSteps.append(.toolCall(call))
                    pendingCallIDs.insert(call.id)

                case let .thinking(itemID, text, isStreaming, _, durationSeconds):
                    // Keep contiguous work segments intact across thinking steps.
                    pendingSteps.append(.thinking(
                        id: itemID,
                        text: text,
                        isStreaming: isStreaming,
                        durationSeconds: durationSeconds
                    ))

                case let .approval(request, resolution):
                    // Active pending approvals render in the docked approval card above Composer.
                    guard let resolution else { continue }
                    // Keep contiguous activity groups intact when a resolved approval belongs to
                    // one of the calls already in the active segment.
                    if case .selected = resolution,
                       let toolCallID = request.toolCallID,
                       pendingCallIDs.contains(toolCallID) {
                        continue
                    }
                    flushPendingSteps()
                    workEntries.append(.approval(request: request, resolution: resolution))

                case let .assistantText(itemID, text, isStreaming):
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        continue
                    }
                    flushPendingSteps()
                    workEntries.append(.assistantText(id: itemID, text: text, isStreaming: isStreaming))

                case let .plan(itemID, entries):
                    guard !entries.isEmpty else { continue }
                    flushPendingSteps()
                    workEntries.append(.plan(id: itemID, entries: entries))

                case let .handoff(itemID, fromProvider, toProvider):
                    flushPendingSteps()
                    workEntries.append(.handoff(id: itemID, fromProvider: fromProvider, toProvider: toProvider))

                case let .notice(itemID, text):
                    flushPendingSteps()
                    workEntries.append(.notice(id: itemID, text: text, isError: false))

                case let .error(itemID, text):
                    flushPendingSteps()
                    workEntries.append(.notice(id: itemID, text: text, isError: true))
                }
            }
            flushPendingSteps()

            emitWorkEntries(
                workEntries,
                turn: turn,
                hasTrailingAssistantText: hasTrailingAssistantText,
                expandedRowIDs: expandedRowIDs,
                collapsedGroupIDs: collapsedGroupIDs,
                to: &rows
            )

            // Final assistant reply + any trailing handoff/error/notice stay outside the work group.
            for item in trailingSlice {
                appendStandaloneItem(item, indentLevel: 0, expandedRowIDs: expandedRowIDs, to: &rows)
            }

            if turn.status.isActive || turn.usage != nil {
                rows.append(.turnStatus(id: "status:\(turn.id)", status: turn.status, usage: turn.usage))
            }
        }

        return rows
    }

    private static func isWorkPhaseItem(_ item: AgentTimelineItem) -> Bool {
        switch item {
        case .toolCall, .thinking:
            return true
        case let .plan(_, entries):
            return !entries.isEmpty
        case let .approval(_, resolution):
            return resolution != nil
        case .assistantText, .handoff, .notice, .error:
            return false
        }
    }

    private static func emitWorkEntries(
        _ workEntries: [WorkEntry],
        turn: AgentTurn,
        hasTrailingAssistantText: Bool,
        expandedRowIDs: Set<String>,
        collapsedGroupIDs: Set<String>,
        to rows: inout [AgentTimelineRow]
    ) {
        guard !workEntries.isEmpty else { return }

        // Pure single-thinking turn (no tool calls, no intermediate text): keep a clean single row.
        if workEntries.count == 1,
           case let .activitySegment(_, steps, _) = workEntries[0],
           steps.count == 1,
           case let .thinking(id, text, isStreaming, durationSeconds) = steps[0] {
            rows.append(.thinking(
                id: id,
                text: text,
                isStreaming: isStreaming,
                durationSeconds: durationSeconds,
                isExpanded: expandedRowIDs.contains(id),
                indentLevel: 0
            ))
            return
        }

        if turn.status.isActive {
            // Active turn: show live progress directly without an outer "Worked for ..." wrapper yet.
            for (index, entry) in workEntries.enumerated() {
                let isTrailingActive = (index == workEntries.count - 1) && !hasTrailingAssistantText
                appendWorkEntry(
                    entry,
                    indentLevel: 0,
                    titleOverride: nil,
                    isTrailingActive: isTrailingActive,
                    expandedRowIDs: expandedRowIDs,
                    collapsedGroupIDs: collapsedGroupIDs,
                    to: &rows
                )
            }
            return
        }

        // Completed turn:
        let workDurationTitle = AgentDurationFormatter.workedTitle(
            startedAt: turn.startedAt,
            finishedAt: turn.finishedAt
        )

        // Single activity segment with no intermediate output: merge outer "Worked for Xm"
        // directly onto the group header to avoid two-level redundant collapsing.
        if workEntries.count == 1,
           case .activitySegment = workEntries[0] {
            appendWorkEntry(
                workEntries[0],
                indentLevel: 0,
                titleOverride: workDurationTitle,
                isTrailingActive: false,
                expandedRowIDs: expandedRowIDs,
                collapsedGroupIDs: collapsedGroupIDs,
                to: &rows
            )
            return
        }

        // Multi-segment work phase (split by intermediate assistant text / plan / approval):
        // wrap the whole turn's work under one outer "Worked for Xm" header.
        let workID = "work:\(turn.id)"
        let isWorkExpanded = expandedRowIDs.contains(workID)
        let headerTitle = workDurationTitle ?? "Worked"
        rows.append(.turnWorkHeader(id: workID, title: headerTitle, isExpanded: isWorkExpanded))

        guard isWorkExpanded else { return }
        for entry in workEntries {
            appendWorkEntry(
                entry,
                indentLevel: 1,
                titleOverride: nil,
                isTrailingActive: false,
                expandedRowIDs: expandedRowIDs,
                collapsedGroupIDs: collapsedGroupIDs,
                to: &rows
            )
        }
    }

    private static func appendWorkEntry(
        _ entry: WorkEntry,
        indentLevel: Int,
        titleOverride: String?,
        isTrailingActive: Bool,
        expandedRowIDs: Set<String>,
        collapsedGroupIDs: Set<String>,
        to rows: inout [AgentTimelineRow]
    ) {
        switch entry {
        case let .activitySegment(id, steps, approvedToolCallIDs):
            let relevantExpandedSteps = Set(
                steps.map(\.id).filter { expandedRowIDs.contains($0) }
            )
            let isDefaultExpanded = isTrailingActive
            let isExpanded = isDefaultExpanded
                ? !collapsedGroupIDs.contains(id)
                : expandedRowIDs.contains(id)
            rows.append(.activityGroup(
                id: id,
                titleOverride: titleOverride,
                steps: steps,
                approvedToolCallIDs: approvedToolCallIDs,
                isTurnActive: isTrailingActive,
                isDefaultExpanded: isDefaultExpanded,
                isExpanded: isExpanded,
                expandedStepIDs: relevantExpandedSteps,
                indentLevel: indentLevel
            ))

        case let .assistantText(itemID, text, isStreaming):
            appendMarkdownBlocks(itemID: itemID, text: text, isStreaming: isStreaming, indentLevel: indentLevel, to: &rows)

        case let .approval(request, resolution):
            rows.append(.approval(
                id: "approval:\(request.id)",
                request: request,
                resolution: resolution,
                indentLevel: indentLevel
            ))

        case let .plan(itemID, entries):
            rows.append(.plan(id: itemID, entries: entries, indentLevel: indentLevel))

        case let .handoff(itemID, fromProvider, toProvider):
            rows.append(.handoff(id: itemID, fromProvider: fromProvider, toProvider: toProvider))

        case let .notice(itemID, text, isError):
            rows.append(.notice(id: itemID, text: text, isError: isError, indentLevel: indentLevel))
        }
    }

    private static func appendStandaloneItem(
        _ item: AgentTimelineItem,
        indentLevel: Int,
        expandedRowIDs: Set<String>,
        to rows: inout [AgentTimelineRow]
    ) {
        switch item {
        case let .assistantText(itemID, text, isStreaming):
            appendMarkdownBlocks(itemID: itemID, text: text, isStreaming: isStreaming, indentLevel: indentLevel, to: &rows)

        case let .thinking(itemID, text, isStreaming, _, durationSeconds):
            rows.append(.thinking(
                id: itemID,
                text: text,
                isStreaming: isStreaming,
                durationSeconds: durationSeconds,
                isExpanded: expandedRowIDs.contains(itemID),
                indentLevel: indentLevel
            ))

        case let .toolCall(call):
            let rowID = "tool:\(call.id)"
            rows.append(.toolCall(id: rowID, call: call, isExpanded: expandedRowIDs.contains(rowID)))

        case let .approval(request, resolution):
            guard let resolution else { return }
            rows.append(.approval(
                id: "approval:\(request.id)",
                request: request,
                resolution: resolution,
                indentLevel: indentLevel
            ))

        case let .plan(itemID, entries):
            if !entries.isEmpty {
                rows.append(.plan(id: itemID, entries: entries, indentLevel: indentLevel))
            }

        case let .handoff(itemID, fromProvider, toProvider):
            rows.append(.handoff(id: itemID, fromProvider: fromProvider, toProvider: toProvider))

        case let .notice(itemID, text):
            rows.append(.notice(id: itemID, text: text, isError: false, indentLevel: indentLevel))

        case let .error(itemID, text):
            rows.append(.notice(id: itemID, text: text, isError: true, indentLevel: indentLevel))
        }
    }

    private static func appendMarkdownBlocks(
        itemID: String,
        text: String,
        isStreaming: Bool,
        indentLevel: Int,
        to rows: inout [AgentTimelineRow]
    ) {
        let blocks = StreamingBlockSplitter.split(text, isStreaming: isStreaming)
        for block in blocks {
            switch block {
            case let .prose(index, source, isFinal):
                rows.append(.markdownProse(
                    id: "\(itemID):p:\(index)",
                    source: source,
                    isFinal: isFinal,
                    indentLevel: indentLevel
                ))
            case let .table(index, source, isFinal):
                rows.append(.markdownTable(
                    id: "\(itemID):t:\(index)",
                    source: source,
                    isFinal: isFinal,
                    indentLevel: indentLevel
                ))
            case let .codeBlock(index, language, code, isFinal):
                rows.append(.codeBlock(
                    id: "\(itemID):c:\(index)",
                    language: language,
                    code: code,
                    isFinal: isFinal,
                    indentLevel: indentLevel
                ))
            }
        }
    }
}
