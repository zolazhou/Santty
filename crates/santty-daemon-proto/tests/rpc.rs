use santty_daemon_proto::dto::*;
use serde_json::Value;
mod common;
use common::roundtrip;
#[test]
fn rpc() {
    let doc: Value =
        serde_json::from_str(include_str!("../../../contracts/corpus/rpc/methods.json")).unwrap();
    let methods = doc["methods"].as_object().unwrap();
    assert_eq!(methods.len(), 54);
    let notifications = doc["notifications"].as_object().unwrap();
    assert_eq!(notifications.len(), 7);
    check::<(), AgentDaemonInfo>(&methods["daemon.hello"]);
    check::<(), DaemonDrainResult>(&methods["daemon.drain"]);
    check::<DaemonThreadListParams, Vec<AgentThreadSummary>>(&methods["thread.list"]);
    check::<AgentThreadReadRequest, AgentThreadReadResult>(&methods["thread.read"]);
    check::<DaemonThreadIDParams, PersistedAgentThread>(&methods["thread.get"]);
    check::<DaemonThreadForkParams, AgentThreadSummary>(&methods["thread.fork"]);
    check::<PersistedAgentThread, DaemonEmptyResult>(&methods["thread.save"]);
    check::<DaemonThreadIDParams, DaemonEmptyResult>(&methods["thread.delete"]);
    check::<DaemonThreadIDParams, DaemonEmptyResult>(&methods["thread.togglePin"]);
    check::<DaemonArchiveImageParams, DaemonArchiveImageResult>(
        &methods["attachment.archiveImage"],
    );
    check::<DaemonUploadAttachmentParams, DaemonUploadAttachmentResult>(
        &methods["attachment.upload"],
    );
    check::<DaemonGetAttachmentParams, DaemonGetAttachmentResult>(&methods["attachment.get"]);
    check::<DaemonListWorkspaceFilesParams, DaemonListWorkspaceFilesResult>(
        &methods["workspace.listFiles"],
    );
    check::<DaemonReadWorkspaceFileParams, DaemonReadWorkspaceFileResult>(
        &methods["workspace.readFile"],
    );
    check::<DaemonOpenInNeovimParams, AgentNeovimOpenResult>(&methods["workspace.openInNeovim"]);
    check::<(), Vec<AgentProviderAvailability>>(&methods["providers.list"]);
    check::<(), AgentModelCatalogSnapshot>(&methods["models.catalog"]);
    check::<(), AgentModelCatalogSnapshot>(&methods["models.subscribe"]);
    check::<DaemonProbeProviderModelsParams, AgentModelCatalogSnapshot>(&methods["models.probe"]);
    check::<DaemonSetModelFavoriteParams, AgentModelCatalogSnapshot>(
        &methods["models.setFavorite"],
    );
    check::<DaemonUpdateModelCatalogParams, AgentModelCatalogSnapshot>(
        &methods["models.updateCache"],
    );
    check::<(), Vec<AgentRuntimeSessionSummary>>(&methods["session.list"]);
    check::<(), Vec<AgentRuntimeSessionSummary>>(&methods["sessions.subscribe"]);
    check::<(), DaemonEmptyResult>(&methods["sessions.unsubscribe"]);
    check::<AgentSessionEnsureRequest, AgentSessionEnsureResponse>(&methods["session.ensure"]);
    check::<DaemonSubscribeSessionParams, AgentSessionSubscribePayload>(
        &methods["session.subscribe"],
    );
    check::<DaemonThreadIDParams, DaemonEmptyResult>(&methods["session.unsubscribe"]);
    check::<AgentSessionSendTurnRequest, DaemonEmptyResult>(&methods["turn.send"]);
    check::<DaemonThreadIDParams, DaemonEmptyResult>(&methods["turn.cancel"]);
    check::<DaemonApprovalRespondParams, DaemonInteractionRespondResult>(
        &methods["approval.respond"],
    );
    check::<DaemonQuestionRespondParams, DaemonInteractionRespondResult>(
        &methods["question.respond"],
    );
    check::<DaemonThreadIDParams, DaemonEmptyResult>(&methods["session.refreshSubscriptionUsage"]);
    check::<DaemonSetModelParams, DaemonEmptyResult>(&methods["session.setModel"]);
    check::<DaemonSetPermissionModeParams, DaemonEmptyResult>(
        &methods["session.setPermissionMode"],
    );
    check::<AgentSessionSwitchProviderRequest, AgentSessionEnsureResponse>(
        &methods["session.switchProvider"],
    );
    check::<DaemonThreadIDParams, DaemonEmptyResult>(&methods["session.stop"]);
    check::<DaemonGitStatusParams, GitWorkingTreeStatus>(&methods["git.status"]);
    check::<GitGenerateCommitRequest, GitCommitSuggestion>(&methods["git.generateCommitMessage"]);
    check::<GitRunStackedActionRequest, GitStackedActionResult>(&methods["git.runStackedAction"]);
    check::<DaemonGitCancelParams, DaemonEmptyResult>(&methods["git.cancelAction"]);
    check::<(), HerdrBridgeStatusResult>(&methods["herdr.status"]);
    check::<HerdrBridgeTerminalListParams, HerdrBridgeTerminalListResult>(
        &methods["herdr.terminal.list"],
    );
    check::<HerdrBridgeTerminalRunParams, HerdrBridgeTerminalRunResult>(
        &methods["herdr.terminal.run"],
    );
    check::<HerdrBridgeTerminalAttachParams, HerdrBridgeTerminalAttachResult>(
        &methods["herdr.terminal.attach"],
    );
    check::<HerdrBridgeTerminalDetachParams, DaemonEmptyResult>(&methods["herdr.terminal.detach"]);
    check::<HerdrBridgeTerminalKillParams, DaemonEmptyResult>(&methods["herdr.terminal.kill"]);
    check::<(), HerdrBridgeEventPayload>(&methods["herdr.events.subscribe"]);
    check::<(), MobileWorkspaceSnapshot>(&methods["workspace.snapshot"]);
    check::<(), MobileWorkspaceSnapshot>(&methods["workspace.subscribe"]);
    check::<(), MobileServerStatus>(&methods["mobile.status"]);
    check::<MobileServerConfigureParams, MobileServerStatus>(&methods["mobile.configure"]);
    check::<(), MobilePairCreateResult>(&methods["mobile.pair.create"]);
    check::<MobileRevokeDeviceParams, MobileServerStatus>(&methods["mobile.device.revoke"]);
    check::<(), MobileHostEndpointsResult>(&methods["mobile.endpoints"]);
    roundtrip::<AgentSessionEventEnvelope>(&notifications["session.event"]);
    roundtrip::<Vec<AgentRuntimeSessionSummary>>(&notifications["sessions.updated"]);
    roundtrip::<Heartbeat>(&notifications["daemon.heartbeat"]);
    roundtrip::<GitActionProgressEvent>(&notifications["git.progress"]);
    roundtrip::<HerdrBridgeEventPayload>(&notifications["herdr.event"]);
    roundtrip::<MobileWorkspaceSnapshot>(&notifications["workspaces.updated"]);
    roundtrip::<AgentModelCatalogSnapshot>(&notifications["models.updated"]);
}
fn check<
    P: serde::de::DeserializeOwned + serde::Serialize,
    R: serde::de::DeserializeOwned + serde::Serialize,
>(
    v: &Value,
) {
    roundtrip::<P>(&v["params"]);
    roundtrip::<R>(&v["result"]);
}
#[test]
fn enums() {
    let doc: Value = serde_json::from_str(include_str!(
        "../../../contracts/corpus/enums/thread_and_timeline.json"
    ))
    .unwrap();
    roundtrip::<Vec<AgentConnectionState>>(&doc["connectionStates"]);
    roundtrip::<Vec<AgentTurnStatus>>(&doc["turnStatuses"]);
    roundtrip::<Vec<AgentTimelineItem>>(&doc["timelineItems"]);
    roundtrip::<Vec<PersistedTimelineItem>>(&doc["persistedTimelineItems"]);
    roundtrip::<Vec<PersistedTurnStatus>>(&doc["persistedTurnStatuses"]);
    roundtrip::<Vec<AgentApprovalDecision>>(&doc["approvalDecisions"]);
    roundtrip::<Vec<AgentQuestionResolution>>(&doc["questionResolutions"]);
    roundtrip::<Vec<AgentPendingHandoff>>(&doc["pendingHandoffs"]);
    roundtrip::<Vec<AgentNotableTransition>>(&doc["notableTransitions"]);
    roundtrip::<Vec<MobileWorkspaceLayoutNode>>(&doc["layoutNodes"]);
    roundtrip::<Vec<serde_json::Value>>(&doc["jsonValues"]);
    roundtrip::<Vec<AgentSessionEvent>>(
        &serde_json::from_str(include_str!(
            "../../../contracts/corpus/enums/agent_session_events.json"
        ))
        .unwrap(),
    );
}
