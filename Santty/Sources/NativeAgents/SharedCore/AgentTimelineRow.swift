import Foundation
import Markdown
import SanttyAgentClient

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

struct AgentTimelineTurnAnchor: Equatable, Sendable {
    let turnID: String
    let rowRange: Range<Int>
}

/// Flattened row model consumed by `AgentTimelineTableView` (`NSTableView`).
/// Keeping rows granular allows finalized Markdown blocks to stay cached while only
/// the trailing active block invalidates during streaming.
enum AgentTimelineRow: Equatable, Identifiable {
    case userMessage(id: String, text: String, imagePaths: [String], timestamp: Date)
    case turnWorkHeader(id: String, title: String, isExpanded: Bool)
    case markdownProse(id: String, source: String, isFinal: Bool, indentLevel: Int = 0)
    case outputImages(id: String, images: [AgentOutputImage], indentLevel: Int)
    case markdownDivider(id: String, indentLevel: Int = 0)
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
    case activityGroupHeader(
        id: String,
        title: String,
        isActive: Bool,
        isExpanded: Bool,
        indentLevel: Int = 0
    )
    case activityStep(
        id: String,
        groupID: String,
        step: AgentActivityStep,
        isApproved: Bool,
        isExpanded: Bool,
        indentLevel: Int = 0,
        isDirect: Bool = false
    )
    case toolCall(id: String, call: AgentToolCallSnapshot, isExpanded: Bool)
    case approval(id: String, request: AgentApprovalRequest, resolution: AgentApprovalDecision?, indentLevel: Int = 0)
    case question(id: String, request: AgentQuestionRequest, resolution: AgentQuestionResolution, indentLevel: Int = 0)
    case plan(id: String, entries: [AgentPlanEntry], indentLevel: Int = 0)
    case handoff(id: String, fromProvider: NativeAgentProviderID, toProvider: NativeAgentProviderID)
    case notice(id: String, text: String, isError: Bool, indentLevel: Int = 0)
    case turnStatus(id: String, status: AgentTurnStatus)
    case turnFooter(id: String, turnID: String, copyText: String, timestamp: Date, canFork: Bool)
    case forkOrigin(AgentThreadForkOrigin, available: Bool)
    case turnChangesSummary(id: String, turnID: String, summary: AgentTurnChangesSummary)

    var id: String {
        switch self {
        case let .userMessage(id, _, _, _): id
        case let .turnWorkHeader(id, _, _): id
        case let .markdownProse(id, _, _, _): id
        case let .outputImages(id, _, _): id
        case let .markdownDivider(id, _): id
        case let .markdownTable(id, _, _, _): id
        case let .codeBlock(id, _, _, _, _): id
        case let .thinking(id, _, _, _, _, _): id
        case let .activityGroupHeader(id, _, _, _, _): id
        case let .activityStep(id, _, _, _, _, _, _): id
        case let .toolCall(id, _, _): id
        case let .approval(id, _, _, _): id
        case let .question(id, _, _, _): id
        case let .plan(id, _, _): id
        case let .handoff(id, _, _): id
        case let .notice(id, _, _, _): id
        case let .turnStatus(id, _): id
        case let .turnFooter(id, _, _, _, _): id
        case let .forkOrigin(origin, _): "fork:\(origin.threadID)"
        case let .turnChangesSummary(id, _, _): id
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
        expandedRowIDs: Set<String>
    ) -> [AgentTimelineRow] {
        flattenWithTurnAnchors(turns: turns, expandedRowIDs: expandedRowIDs).rows
    }

    #if os(macOS)
    static func flattenWithTurnAnchors(
        turns: [AgentTurn],
        expandedRowIDs: Set<String>,
        forkOrigin: AgentThreadForkOrigin? = nil,
        originAvailable: Bool = false,
        outputImages: AgentOutputImageResolver? = nil
    ) -> (rows: [AgentTimelineRow], turnAnchors: [AgentTimelineTurnAnchor]) {
        flattenWithTurnAnchorsCore(
            turns: turns,
            expandedRowIDs: expandedRowIDs,
            forkOrigin: forkOrigin,
            originAvailable: originAvailable,
            expandOutputImages: outputImages.map { resolver in
                { rows, start in resolver.expandProse(in: &rows, startingAt: start) }
            }
        )
    }
    #else
    static func flattenWithTurnAnchors(
        turns: [AgentTurn],
        expandedRowIDs: Set<String>,
        forkOrigin: AgentThreadForkOrigin? = nil,
        originAvailable: Bool = false
    ) -> (rows: [AgentTimelineRow], turnAnchors: [AgentTimelineTurnAnchor]) {
        flattenWithTurnAnchorsCore(
            turns: turns,
            expandedRowIDs: expandedRowIDs,
            forkOrigin: forkOrigin,
            originAvailable: originAvailable,
            expandOutputImages: nil
        )
    }
    #endif

    private static func flattenWithTurnAnchorsCore(
        turns: [AgentTurn],
        expandedRowIDs: Set<String>,
        forkOrigin: AgentThreadForkOrigin?,
        originAvailable: Bool,
        expandOutputImages: ((inout [AgentTimelineRow], Int) -> Void)?
    ) -> (rows: [AgentTimelineRow], turnAnchors: [AgentTimelineTurnAnchor]) {
        var rows: [AgentTimelineRow] = []
        rows.reserveCapacity(turns.count * 4)
        var turnAnchors: [AgentTimelineTurnAnchor] = []
        turnAnchors.reserveCapacity(turns.count)

        for turn in turns {
            let turnStartRow = rows.count
            defer {
                turnAnchors.append(AgentTimelineTurnAnchor(turnID: turn.id, rowRange: turnStartRow..<rows.count))
            }
            let displayText: String
            let displayImages: [String]
            if !turn.userImages.isEmpty {
                displayText = turn.userText
                displayImages = turn.userImages
            } else {
                #if os(macOS)
                if turn.userText.contains("@") {
                    let extracted = AgentUserImageExtractor.extract(from: turn.userText)
                    displayText = extracted.cleanedText
                    displayImages = extracted.imagePaths
                } else {
                    displayText = turn.userText
                    displayImages = []
                }
                #else
                displayText = turn.userText
                displayImages = []
                #endif
            }

            if !displayText.isEmpty || !displayImages.isEmpty {
                rows.append(.userMessage(
                    id: "user:\(turn.id)",
                    text: displayText,
                    imagePaths: displayImages,
                    timestamp: turn.startedAt
                ))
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

            let hasResolvedQuestion = turn.items.contains { item in
                if case let .question(_, resolution) = item { return resolution != nil }
                return false
            }

            if hasResolvedQuestion {
                emitTurnItemsSplitByQuestions(
                    turn: turn,
                    approvedToolCallIDs: approvedToolCallIDs,
                    expandedRowIDs: expandedRowIDs,
                    to: &rows
                )
            } else {
                emitTurnItemsSegment(
                    items: ArraySlice(turn.items),
                    turn: turn,
                    approvedToolCallIDs: approvedToolCallIDs,
                    allowWorkDurationTitle: true,
                    isFinalSegmentOfTurn: true,
                    segmentSeedPrefix: nil,
                    expandedRowIDs: expandedRowIDs,
                    to: &rows
                )
            }

            expandOutputImages?(&rows, turnStartRow)

            if turn.status.isActive && turn.items.isEmpty {
                rows.append(.turnStatus(id: "status:\(turn.id)", status: turn.status))
            }
            if !turn.status.isActive {
                let copyText = Self.copyableAssistantText(for: turn)
                if !copyText.isEmpty || turn.canFork {
                    rows.append(.turnFooter(
                        id: "footer:\(turn.id)",
                        turnID: turn.id,
                        copyText: copyText,
                        timestamp: turn.finishedAt ?? turn.startedAt,
                        canFork: turn.canFork
                    ))
                }
            }
            if !turn.status.isActive, let changesSummary = turn.changesSummary, !changesSummary.isEmpty {
                rows.append(.turnChangesSummary(id: "changes:\(turn.id)", turnID: turn.id, summary: changesSummary))
            }
            if let forkOrigin, forkOrigin.turnID == turn.id {
                rows.append(.forkOrigin(forkOrigin, available: originAvailable))
            }
        }

        return (rows, turnAnchors)
    }

    /// Extracts the assistant's copyable response text for a turn, intentionally
    /// excluding tool calls, reasoning/thinking blocks, approvals, and status notices.
    static func copyableAssistantText(for turn: AgentTurn) -> String {
        var parts: [String] = []
        for item in turn.items {
            if case let .assistantText(_, text, _) = item {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    parts.append(trimmed)
                }
            }
        }
        return parts.joined(separator: "\n\n")
    }

    /// Splits a turn's items around resolved `.question` cards so Q&A feedback remains
    /// directly visible at top level between adjacent work segments (even after the turn finishes).
    private static func emitTurnItemsSplitByQuestions(
        turn: AgentTurn,
        approvedToolCallIDs: Set<String>,
        expandedRowIDs: Set<String>,
        to rows: inout [AgentTimelineRow]
    ) {
        var segmentStart = turn.items.startIndex
        var segmentIndex = 0
        for idx in turn.items.indices {
            if case let .question(request, resolution) = turn.items[idx], let resolution {
                if segmentStart < idx {
                    emitTurnItemsSegment(
                        items: turn.items[segmentStart..<idx],
                        turn: turn,
                        approvedToolCallIDs: approvedToolCallIDs,
                        allowWorkDurationTitle: false,
                        isFinalSegmentOfTurn: false,
                        segmentSeedPrefix: "seg\(segmentIndex)",
                        expandedRowIDs: expandedRowIDs,
                        to: &rows
                    )
                    segmentIndex += 1
                }
                rows.append(.question(
                    id: "question:\(request.id)",
                    request: request,
                    resolution: resolution,
                    indentLevel: 0
                ))
                segmentStart = turn.items.index(after: idx)
            }
        }
        if segmentStart < turn.items.endIndex {
            emitTurnItemsSegment(
                items: turn.items[segmentStart..<turn.items.endIndex],
                turn: turn,
                approvedToolCallIDs: approvedToolCallIDs,
                allowWorkDurationTitle: false,
                isFinalSegmentOfTurn: true,
                segmentSeedPrefix: "seg\(segmentIndex)",
                expandedRowIDs: expandedRowIDs,
                to: &rows
            )
        }
    }

    private static func emitTurnItemsSegment(
        items: ArraySlice<AgentTimelineItem>,
        turn: AgentTurn,
        approvedToolCallIDs: Set<String>,
        allowWorkDurationTitle: Bool,
        isFinalSegmentOfTurn: Bool,
        segmentSeedPrefix: String?,
        expandedRowIDs: Set<String>,
        to rows: inout [AgentTimelineRow]
    ) {
        let lastWorkIndex = items.lastIndex(where: Self.isWorkPhaseItem)

        guard let lastWorkIndex else {
            // Pure conversational segment (no thinking, tool calls, plans, or resolved approvals).
            for item in items {
                appendStandaloneItem(item, indentLevel: 0, expandedRowIDs: expandedRowIDs, to: &rows)
            }
            return
        }

        let workSlice = items[...lastWorkIndex]
        let trailingSlice = items[items.index(after: lastWorkIndex)...]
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

            case .question:
                // Pending questions render in the docked question card; resolved questions split segments above.
                continue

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
            allowWorkDurationTitle: allowWorkDurationTitle,
            isFinalSegmentOfTurn: isFinalSegmentOfTurn,
            segmentSeedPrefix: segmentSeedPrefix,
            expandedRowIDs: expandedRowIDs,
            to: &rows
        )

        // Final assistant reply + any trailing handoff/error/notice stay outside the work group.
        for item in trailingSlice {
            appendStandaloneItem(item, indentLevel: 0, expandedRowIDs: expandedRowIDs, to: &rows)
        }
    }

    private static func isWorkPhaseItem(_ item: AgentTimelineItem) -> Bool {
        switch item {
        case .toolCall, .thinking:
            return true
        case let .plan(_, entries):
            return !entries.isEmpty
        case let .approval(_, resolution):
            return resolution != nil
        case .question, .assistantText, .handoff, .notice, .error:
            return false
        }
    }

    private static func emitWorkEntries(
        _ workEntries: [WorkEntry],
        turn: AgentTurn,
        hasTrailingAssistantText: Bool,
        allowWorkDurationTitle: Bool,
        isFinalSegmentOfTurn: Bool,
        segmentSeedPrefix: String?,
        expandedRowIDs: Set<String>,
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

        if turn.status.isActive || !allowWorkDurationTitle {
            // Active turn (or work segment adjacent to a resolved Q&A card): show activity groups directly.
            for (index, entry) in workEntries.enumerated() {
                let isTrailingActive = turn.status.isActive
                    && isFinalSegmentOfTurn
                    && (index == workEntries.count - 1)
                    && !hasTrailingAssistantText
                appendWorkEntry(
                    entry,
                    indentLevel: 0,
                    titleOverride: nil,
                    isTrailingActive: isTrailingActive,
                    expandedRowIDs: expandedRowIDs,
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
                to: &rows
            )
            return
        }

        // Multi-segment work phase (split by intermediate assistant text / plan / approval):
        // wrap the whole turn's work under one outer "Worked for Xm" header.
        let workID = segmentSeedPrefix.map { "work:\(turn.id):\($0)" } ?? "work:\(turn.id)"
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
        to rows: inout [AgentTimelineRow]
    ) {
        switch entry {
        case let .activitySegment(id, steps, approvedToolCallIDs):
            if !isTrailingActive, titleOverride == nil, steps.count == 1, !steps[0].isActive {
                let onlyStep = steps[0]
                let isApproved: Bool
                if case let .toolCall(call) = onlyStep {
                    isApproved = approvedToolCallIDs.contains(call.id)
                } else {
                    isApproved = false
                }
                rows.append(.activityStep(
                    id: id,
                    groupID: id,
                    step: onlyStep,
                    isApproved: isApproved,
                    isExpanded: expandedRowIDs.contains(id),
                    indentLevel: indentLevel,
                    isDirect: true
                ))
                return
            }

            let isExpanded = expandedRowIDs.contains(id)
            let title = AgentToolCallPresentation.groupHeaderTitle(
                forSteps: steps,
                isTurnActive: isTrailingActive,
                isExpanded: isExpanded,
                titleOverride: titleOverride
            )
            let isActive = isTrailingActive || steps.contains(where: \.isActive)
            rows.append(.activityGroupHeader(
                id: id,
                title: title,
                isActive: isActive,
                isExpanded: isExpanded,
                indentLevel: indentLevel
            ))

            guard isExpanded else { return }
            for step in steps {
                let isApproved: Bool
                if case let .toolCall(call) = step {
                    isApproved = approvedToolCallIDs.contains(call.id)
                } else {
                    isApproved = false
                }
                rows.append(.activityStep(
                    id: "\(id)::\(step.id)",
                    groupID: id,
                    step: step,
                    isApproved: isApproved,
                    isExpanded: expandedRowIDs.contains(step.id),
                    indentLevel: indentLevel,
                    isDirect: false
                ))
            }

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

        case let .question(request, resolution):
            guard let resolution else { return }
            rows.append(.question(
                id: "question:\(request.id)",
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
            case let .thematicBreak(index, _):
                rows.append(.markdownDivider(
                    id: "\(itemID):hr:\(index)",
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

struct AgentOutputImage: Equatable, Sendable {
    let path: String
    let caption: String
}

#if os(macOS)
/// One resolver per local timeline. Reuse parsed blocks while later turns stream.
final class AgentOutputImageResolver {
    let workingDirectory: String
    private enum Part {
        case text(String)
        case image(AgentOutputImage)
    }
    private var cache: [String: [Part]] = [:]

    init(workingDirectory: String) {
        self.workingDirectory = workingDirectory
    }

    func expandProse(in rows: inout [AgentTimelineRow], startingAt start: Int) {
        var expanded: [AgentTimelineRow] = []
        var pending: [AgentOutputImage] = []
        var groupID = ""
        var groupIndent = 0
        func flushImages() {
            guard !pending.isEmpty else { return }
            expanded.append(.outputImages(id: groupID, images: pending, indentLevel: groupIndent))
            pending = []
        }

        var cursor = start
        for index in start..<rows.count {
            guard case let .markdownProse(id, source, isFinal, indent) = rows[index],
                  source.contains("](") else { continue }
            let parts = cache[source] ?? split(source)
            if isFinal, cache[source] == nil {
                if cache.count >= 512 { cache.removeAll(keepingCapacity: true) }
                cache[source] = parts
            }
            guard !parts.isEmpty else { continue }
            if cursor != index || groupIndent != indent { flushImages() }
            expanded.append(contentsOf: rows[cursor..<index])
            cursor = index + 1
            for (offset, part) in parts.enumerated() {
                let partID = "\(id):\(offset)"
                switch part {
                case let .text(text):
                    flushImages()
                    expanded.append(.markdownProse(id: partID, source: text, isFinal: isFinal, indentLevel: indent))
                case let .image(image):
                    if pending.isEmpty {
                        groupID = partID
                        groupIndent = indent
                    }
                    pending.append(image)
                }
            }
        }
        guard cursor > start else { return }
        flushImages()
        rows.replaceSubrange(start..<cursor, with: expanded)
    }

    private func split(_ source: String) -> [Part] {
        let map = MarkdownSourceMap(source)
        var parts: [Part] = []
        var cursor = 0
        func appendText(until end: Int, beforeImage: Bool) {
            let text = map.source.substring(with: NSRange(location: cursor, length: end - cursor))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            if beforeImage, !parts.isEmpty, ["·", "•", "|", ",", "，", "、"].contains(text) { return }
            parts.append(.text(text))
        }
        func visit(_ node: any Markup) {
            let destination: String?
            let label: String
            switch node {
            case let image as Markdown.Image:
                destination = image.source
                label = image.plainText
            case let link as Link:
                destination = link.destination
                label = link.plainText
            default:
                for child in node.children { visit(child) }
                return
            }
            guard let link = MarkdownFileLink.parse(destination: destination),
                  AgentUserImageExtractor.isImageFilePath(link.filePath),
                  let url = link.resolvedFileURL(relativeTo: workingDirectory),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return }

            // Consume formatting and list markers that wrap only this image.
            var span = node
            while let parent = span.parent, parent.childCount == 1, !(parent is Document) {
                span = parent
            }
            guard let range = map.range(span.range), range.location >= cursor else { return }
            appendText(until: range.location, beforeImage: true)
            let caption = label.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append(.image(AgentOutputImage(path: url.path, caption: caption.isEmpty ? url.lastPathComponent : caption)))
            cursor = NSMaxRange(range)
        }
        visit(Document(parsing: source))
        guard !parts.isEmpty else { return [] }
        appendText(until: map.source.length, beforeImage: false)
        return parts
    }
}
#endif
