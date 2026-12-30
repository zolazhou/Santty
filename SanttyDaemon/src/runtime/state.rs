//! The live snapshot and the Swift history format have different timeline
//! shapes. In particular history has no in-flight status or pending approvals.
use super::*;
use AgentTimelineItem as Item;
use AgentTurnStatus as Status;
use serde::de::DeserializeOwned;

fn convert<T: DeserializeOwned>(v: impl serde::Serialize) -> Result<T> {
    Ok(serde_json::from_value(serde_json::to_value(v)?)?)
}
fn restore_item(v: PersistedTimelineItem) -> Result<Item> {
    Ok(match v {
        PersistedTimelineItem::AssistantText { id, text } => Item::AssistantText {
            id,
            text,
            isStreaming: false,
        },
        PersistedTimelineItem::Thinking {
            id,
            text,
            durationSeconds,
        } => Item::Thinking {
            id,
            text,
            durationSeconds,
            isStreaming: false,
            startedAt: None,
        },
        PersistedTimelineItem::ResolvedApproval {
            id,
            title,
            outcomeLabel,
        } => Item::Notice {
            id,
            text: format!("{title} · {outcomeLabel}"),
        },
        PersistedTimelineItem::ResolvedQuestion {
            request,
            resolution,
        } => Item::Question {
            request,
            resolution: Some(resolution),
        },
        other => convert(other)?,
    })
}
fn save_item(i: &Item) -> Result<Option<PersistedTimelineItem>> {
    Ok(Some(match i {
        Item::Approval {
            request,
            resolution: Some(decision),
        } => {
            let label = match decision {
                AgentApprovalDecision::Cancelled {} => "Cancelled".into(),
                AgentApprovalDecision::Selected { optionID } => request
                    .options
                    .iter()
                    .find(|o| &o.id == optionID)
                    .map(|o| o.label.clone())
                    .unwrap_or_else(|| optionID.clone()),
            };
            PersistedTimelineItem::ResolvedApproval {
                id: request.id.clone(),
                title: request.title.clone(),
                outcomeLabel: label,
            }
        }
        Item::Question {
            request,
            resolution: Some(resolution),
        } => PersistedTimelineItem::ResolvedQuestion {
            request: request.clone(),
            resolution: resolution.clone(),
        },
        Item::Approval { .. } | Item::Question { .. } => return Ok(None),
        other => convert(other)?,
    }))
}
pub(super) fn new(
    req: &AgentSessionEnsureRequest,
    past: Option<PersistedAgentThread>,
) -> Result<AgentThreadCoreState> {
    let mut c = AgentThreadCoreState {
        capabilities: NativeAgentCapabilities {
            supportsResume: false,
            supportsSessionList: false,
            supportsImageInput: false,
            supportsModelSelection: false,
            supportsPermissionModes: false,
            supportedPermissionModes: vec![],
            supportsSteering: false,
            supportsSlashCommands: false,
        },
        threadID: req.threadID,
        title: String::new(),
        createdAt: now(),
        updatedAt: now(),
        isPinned: false,
        forkOrigin: None,
        providerID: req.launchSpec.providerID.clone(),
        workingDirectory: req.workingDirectory.clone(),
        connectionState: AgentConnectionState::Idle {},
        sessionID: None,
        serverName: None,
        serverVersion: None,
        availableModels: vec![],
        selectedModelID: req.modelID.clone(),
        selectedReasoningEffort: req.reasoningEffort.clone(),
        permissionMode: req.permissionMode.clone(),
        availableCommands: vec![],
        subscriptionUsage: None,
        contextUsage: None,
        turns: vec![],
        pendingApprovals: vec![],
        pendingQuestions: vec![],
        providerBindings: Default::default(),
        pendingHandoff: None,
        revision: 0,
        generatedItemCounter: 0,
    };
    if let Some(t) = past.or_else(|| {
        req.initialThread
            .clone()
            .filter(|t| t.summary.id == req.threadID)
    }) {
        let s = t.summary;
        c.title = s.title;
        c.createdAt = s.createdAt;
        c.updatedAt = s.updatedAt;
        c.isPinned = s.isPinned;
        c.forkOrigin = t.forkOrigin;
        c.providerID = s.activeProviderID;
        c.workingDirectory = s.workingDirectory;
        c.selectedModelID = s.activeModelID;
        c.selectedReasoningEffort = s.activeReasoningEffort;
        c.providerBindings = t.providerBindings;
        for turn in t.turns {
            let items = turn
                .items
                .into_iter()
                .map(restore_item)
                .collect::<Result<Vec<_>>>()?;
            for i in &items {
                if let Item::AssistantText { id, .. }
                | Item::Thinking { id, .. }
                | Item::Plan { id, .. }
                | Item::Notice { id, .. }
                | Item::Error { id, .. }
                | Item::Handoff { id, .. } = i
                {
                    c.generatedItemCounter = c.generatedItemCounter.max(
                        id.rsplit('-')
                            .next()
                            .and_then(|s| s.parse().ok())
                            .unwrap_or(0),
                    )
                }
            }
            c.turns.push(AgentTurn {
                id: turn.id,
                providerID: turn.providerID,
                modelID: turn.modelID,
                userText: turn.userText,
                userImages: turn.userImages.unwrap_or_default(),
                status: convert(turn.status)?,
                items,
                usage: convert(turn.usage)?,
                changesSummary: turn.changesSummary,
                startedAt: turn.startedAt,
                finishedAt: turn.finishedAt,
            });
        }
    }
    Ok(c)
}
pub(super) fn preview(c: &AgentThreadCoreState) -> Option<String> {
    c.turns.last()?.items.iter().rev().find_map(|i| {
        if let Item::AssistantText { text, .. } = i {
            Some(text.trim().chars().take(140).collect())
        } else {
            None
        }
    })
}
pub(super) fn history(c: &AgentThreadCoreState) -> Result<PersistedAgentThread> {
    let mut turns = vec![];
    for t in &c.turns {
        let status = if matches!(t.status, Status::Running {} | Status::WaitingApproval {}) {
            PersistedTurnStatus::Failed {
                _0: "Interrupted before completion".into(),
            }
        } else {
            convert(&t.status)?
        };
        turns.push(PersistedAgentTurn {
            id: t.id.clone(),
            providerID: t.providerID.clone(),
            modelID: t.modelID.clone(),
            userText: t.userText.clone(),
            userImages: (!t.userImages.is_empty()).then(|| t.userImages.clone()),
            status,
            items: t
                .items
                .iter()
                .filter_map(|i| save_item(i).transpose())
                .collect::<Result<_>>()?,
            usage: convert(&t.usage)?,
            changesSummary: t.changesSummary.clone(),
            startedAt: t.startedAt,
            finishedAt: t.finishedAt,
        });
    }
    Ok(PersistedAgentThread {
        version: 1,
        forkOrigin: c.forkOrigin.clone(),
        providerBindings: c.providerBindings.clone(),
        turns,
        summary: AgentThreadSummary {
            id: c.threadID,
            title: c.title.clone(),
            workingDirectory: c.workingDirectory.clone(),
            activeProviderID: c.providerID.clone(),
            activeModelID: c.selectedModelID.clone(),
            activeReasoningEffort: c.selectedReasoningEffort.clone(),
            turnCount: c.turns.len() as i64,
            lastPreview: preview(c).unwrap_or_else(|| {
                c.turns
                    .last()
                    .map(|v| v.userText.chars().take(140).collect())
                    .unwrap_or_default()
            }),
            createdAt: c.createdAt,
            updatedAt: c.updatedAt,
            isPinned: c.isPinned,
            isArchived: false,
        },
    })
}
pub(super) fn busy(c: &AgentThreadCoreState) -> bool {
    !c.pendingApprovals.is_empty()
        || !c.pendingQuestions.is_empty()
        || c.turns
            .last()
            .is_some_and(|v| matches!(v.status, Status::Running {} | Status::WaitingApproval {}))
}
fn finish(c: &mut AgentThreadCoreState, status: Status) {
    if let Some(t) = c.turns.last_mut()
        && matches!(t.status, Status::Running {} | Status::WaitingApproval {})
    {
        t.status = status;
        t.finishedAt = Some(now());
        for item in &mut t.items {
            match item {
                Item::AssistantText { isStreaming, .. } | Item::Thinking { isStreaming, .. } => {
                    *isStreaming = false
                }
                _ => {}
            }
        }
        if let Some(binding) = c.providerBindings.get_mut(&c.providerID) {
            binding.lastSyncedTurnID = Some(t.id.clone());
            binding.updatedAt = now()
        }
    }
    c.pendingApprovals.clear();
    c.pendingQuestions.clear()
}
pub(super) fn apply(c: &mut AgentThreadCoreState, e: &Event) {
    use Event::*;
    c.revision += 1;
    c.updatedAt = now();
    match e {
        SessionReady {
            sessionID,
            serverName,
            serverVersion,
            capabilities,
            models,
            selectedModelID,
            selectedReasoningEffort,
        } => {
            c.connectionState = AgentConnectionState::Ready {
                sessionID: sessionID.clone(),
            };
            c.sessionID = Some(sessionID.clone());
            c.serverName = serverName.clone();
            c.serverVersion = serverVersion.clone();
            c.capabilities = capabilities.clone();
            c.availableModels = models.clone();
            c.selectedModelID = selectedModelID.clone();
            c.selectedReasoningEffort = selectedReasoningEffort.clone();
            let last = c
                .providerBindings
                .get(&c.providerID)
                .filter(|b| &b.nativeSessionID == sessionID)
                .and_then(|b| b.lastSyncedTurnID.clone());
            c.providerBindings.insert(
                c.providerID.clone(),
                ProviderSessionBinding {
                    providerID: c.providerID.clone(),
                    nativeSessionID: sessionID.clone(),
                    lastSyncedTurnID: last,
                    updatedAt: now(),
                },
            );
        }
        CommandsUpdated { _0 } => c.availableCommands = _0.clone(),
        ModelChanged {
            modelID,
            reasoningEffort,
            model,
        } => {
            if let Some(model) = model
                && let Some(entry) = c.availableModels.iter_mut().find(|m| m.id == model.id)
            {
                entry.clone_from(model);
            }
            c.selectedModelID = Some(modelID.clone());
            c.selectedReasoningEffort = reasoningEffort.clone()
        }
        PermissionModeChanged { _0 } => c.permissionMode = _0.clone(),
        SubscriptionUsageUpdated { _0 } => c.subscriptionUsage = _0.clone(),
        ContextUsageUpdated { _0 } => c.contextUsage = Some(_0.clone()),
        ProviderSwitched {
            toProvider,
            pendingHandoff,
            ..
        } => {
            c.providerID = toProvider.clone();
            c.pendingHandoff = pendingHandoff.clone();
            c.sessionID = None;
            c.selectedModelID = None;
            c.selectedReasoningEffort = None;
            c.availableCommands.clear();
            c.subscriptionUsage = None;
            c.contextUsage = None;
        }
        UserTurnSubmitted {
            turnID,
            text,
            imagePaths,
            providerID,
            modelID,
        } => {
            if c.title.is_empty() {
                c.title = text
                    .lines()
                    .next()
                    .unwrap_or_default()
                    .chars()
                    .take(80)
                    .collect()
            }
            let mut items = vec![];
            if let Some(
                AgentPendingHandoff::Full {
                    fromProvider: Some(from),
                }
                | AgentPendingHandoff::Delta {
                    fromProvider: from, ..
                },
            ) = c.pendingHandoff.take()
            {
                c.generatedItemCounter += 1;
                items.push(Item::Handoff {
                    id: format!("handoff-{}", c.generatedItemCounter),
                    fromProvider: from,
                    toProvider: c.providerID.clone(),
                });
            }
            c.turns.push(AgentTurn {
                id: turnID.clone(),
                providerID: providerID.clone(),
                modelID: modelID.clone(),
                userText: text.clone(),
                userImages: imagePaths.clone(),
                status: Status::Running {},
                items,
                usage: None,
                changesSummary: None,
                startedAt: now(),
                finishedAt: None,
            })
        }
        TurnStarted { .. } => {}
        TextDelta { itemID, delta, .. } | ThinkingDelta { itemID, delta, .. } => {
            let thinking = matches!(e, ThinkingDelta { .. });
            let Some(t) = c.turns.last_mut() else { return };
            let existing = if let Some(key) = itemID {
                t.items.iter_mut().find(|item|matches!(item,Item::AssistantText{id,..}|Item::Thinking{id,..} if id==key))
            } else {
                t.items.last_mut()
            };
            match existing {
                Some(Item::AssistantText { text, .. }) if !thinking => text.push_str(delta),
                Some(Item::Thinking { text, .. }) if thinking => text.push_str(delta),
                _ => {
                    c.generatedItemCounter += 1;
                    let id = itemID
                        .clone()
                        .unwrap_or_else(|| format!("item-{}", c.generatedItemCounter));
                    t.items.push(if thinking {
                        Item::Thinking {
                            id,
                            text: delta.clone(),
                            isStreaming: true,
                            startedAt: Some(now()),
                            durationSeconds: None,
                        }
                    } else {
                        Item::AssistantText {
                            id,
                            text: delta.clone(),
                            isStreaming: true,
                        }
                    })
                }
            }
        }
        ToolCallStarted { call, .. } => {
            if let Some(t) = c.turns.last_mut() {
                t.items.push(Item::ToolCall { _0: call.clone() })
            }
        }
        ToolCallUpdated {
            callID,
            title,
            kind,
            status,
            locations,
            rawInput,
            outputText,
            diffs,
            ..
        } => {
            if let Some(t) = c.turns.last_mut()
                && let Some(Item::ToolCall { _0: v }) = t
                    .items
                    .iter_mut()
                    .rev()
                    .find(|i| matches!(i,Item::ToolCall{_0:v} if &v.id==callID))
            {
                if let Some(x) = title {
                    v.title = x.clone()
                }
                if let Some(x) = kind {
                    v.kind = x.clone()
                }
                if let Some(x) = status {
                    v.status = x.clone()
                }
                if let Some(x) = locations {
                    v.locations = x.clone()
                }
                if rawInput.is_some() {
                    v.rawInput = rawInput.clone()
                }
                if outputText.is_some() {
                    v.outputText = outputText.clone()
                }
                if let Some(x) = diffs {
                    v.diffs = x.clone()
                }
            }
        }
        ApprovalRequested { _0: r } | ApprovalAutoApproved { _0: r, .. } => {
            let resolution = if let ApprovalAutoApproved { decision, .. } = e {
                Some(decision.clone())
            } else {
                c.pendingApprovals.push(r.clone());
                None
            };
            // ACP may request permission for a model switch between turns.
            if let Some(t) = c.turns.last_mut()
                && matches!(t.status, Status::Running {} | Status::WaitingApproval {})
            {
                if resolution.is_none() {
                    t.status = Status::WaitingApproval {};
                }
                t.items.push(Item::Approval {
                    request: r.clone(),
                    resolution,
                })
            }
        }
        QuestionRequested { _0: r } => {
            c.pendingQuestions.push(r.clone());
            if let Some(t) = c.turns.last_mut() {
                t.items.push(Item::Question {
                    request: r.clone(),
                    resolution: None,
                })
            }
        }
        ApprovalResolved {
            requestID,
            decision,
            ..
        } => {
            c.pendingApprovals.retain(|r| &r.id != requestID);
            if let Some(t) = c.turns.last_mut() {
                if c.pendingApprovals.is_empty() && matches!(t.status, Status::WaitingApproval {}) {
                    t.status = Status::Running {}
                }
                for item in &mut t.items {
                    if let Item::Approval {
                        request,
                        resolution,
                    } = item
                        && &request.id == requestID
                    {
                        *resolution = Some(decision.clone())
                    }
                }
            }
        }
        QuestionResolved {
            requestID,
            resolution,
            ..
        } => {
            c.pendingQuestions.retain(|r| &r.id != requestID);
            if let Some(t) = c.turns.last_mut() {
                for item in &mut t.items {
                    if let Item::Question {
                        request,
                        resolution: r,
                    } = item
                        && &request.id == requestID
                    {
                        *r = Some(resolution.clone())
                    }
                }
            }
        }
        PlanUpdated { entries, .. } => {
            if let Some(t) = c.turns.last_mut() {
                c.generatedItemCounter += 1;
                t.items.push(Item::Plan {
                    id: format!("plan-{}", c.generatedItemCounter),
                    entries: entries.clone(),
                })
            }
        }
        TurnCompleted {
            stopReason, usage, ..
        } => {
            if let Some(t) = c.turns.last_mut() {
                t.usage = usage.clone()
            }
            finish(
                c,
                Status::Completed {
                    _0: stopReason.clone(),
                },
            )
        }
        TurnChangesSummaryUpdated { turnID, summary } => {
            if let Some(t) = c.turns.iter_mut().find(|t| &t.id == turnID) {
                t.changesSummary = summary.clone()
            }
        }
        Error {
            message,
            recoverable,
        } => {
            finish(
                c,
                Status::Failed {
                    _0: message.clone(),
                },
            );
            if !recoverable {
                c.connectionState = AgentConnectionState::Failed {
                    _0: message.clone(),
                }
            }
        }
        Notice { _0: text } => {
            if busy(c)
                && let Some(t) = c.turns.last_mut()
            {
                c.generatedItemCounter += 1;
                t.items.push(Item::Notice {
                    id: format!("notice-{}", c.generatedItemCounter),
                    text: text.clone(),
                })
            }
        }
        Disconnected { reason } => {
            finish(
                c,
                Status::Failed {
                    _0: reason.clone().unwrap_or_else(|| "Disconnected".into()),
                },
            );
            c.connectionState = AgentConnectionState::Closed {};
        }
    }
}

pub(super) fn status(c: &AgentThreadCoreState) -> Option<String> {
    if let Some(req) = c.pendingApprovals.first() {
        return Some(if req.title.trim().is_empty() {
            "Approval required".into()
        } else {
            format!("Approval required: {}", req.title.trim())
        });
    }
    if let Some(req) = c.pendingQuestions.first() {
        return Some(
            req.questions
                .first()
                .map(|q| q.prompt.clone())
                .or_else(|| req.title.clone())
                .unwrap_or_else(|| "Waiting for your answer".into()),
        );
    }
    if let Some(turn) = c.turns.last() {
        return match &turn.status {
            Status::Completed { .. } => preview(c),
            Status::Failed { _0 } => Some(_0.clone()),
            Status::WaitingApproval {} => Some("Waiting for your response".into()),
            Status::Running {} => Some(
                turn.items
                    .iter()
                    .rev()
                    .find_map(|i| match i {
                        Item::ToolCall { _0: call }
                            if matches!(
                                call.status,
                                AgentToolCallStatus::InProgress | AgentToolCallStatus::Pending
                            ) =>
                        {
                            Some(call.title.clone())
                        }
                        _ => None,
                    })
                    .unwrap_or_else(|| "Working…".into()),
            ),
        };
    }
    match &c.connectionState {
        AgentConnectionState::Connecting {} => Some("Connecting…".into()),
        AgentConnectionState::Failed { _0 } => Some(_0.clone()),
        _ => None,
    }
}
