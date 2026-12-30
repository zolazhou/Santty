use santty_daemon_proto::dto::*;
use serde_json::Value;
mod common;
use common::roundtrip;
#[test]
fn rpc() {
    let doc: Value =
        serde_json::from_str(include_str!("../../../contracts/corpus/rpc/methods.json")).unwrap();
    let methods = doc["methods"].as_object().unwrap();
    assert_eq!(methods.len(), 59);
    let notifications = doc["notifications"].as_object().unwrap();
    assert_eq!(notifications.len(), 9);
    check::<Value, DaemonEmptyResult>(&methods["app.register"]);
    check::<(), Vec<Value>>(&methods["app.list"]);
    check::<Value, Value>(&methods["app.invoke"]);
    check::<Value, DaemonEmptyResult>(&methods["app.respond"]);
    assert_eq!(
        notifications["app.request"]["request"],
        methods["app.invoke"]["params"]["request"]
    );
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
    check::<MobileDevicePorts, MobileDevicePorts>(&methods["mobile.ports"]);
    check::<MobileRevokeDeviceParams, MobileServerStatus>(&methods["mobile.device.revoke"]);
    check::<(), MobileHostEndpointsResult>(&methods["mobile.endpoints"]);
    roundtrip::<AgentSessionEventEnvelope>(&notifications["session.event"]);
    roundtrip::<DaemonThreadIDParams>(&notifications["session.mobileStopped"]);
    roundtrip::<Vec<AgentRuntimeSessionSummary>>(&notifications["sessions.updated"]);
    roundtrip::<Heartbeat>(&notifications["daemon.heartbeat"]);
    roundtrip::<GitActionProgressEvent>(&notifications["git.progress"]);
    roundtrip::<HerdrBridgeEventPayload>(&notifications["herdr.event"]);
    roundtrip::<MobileWorkspaceSnapshot>(&notifications["workspaces.updated"]);
    roundtrip::<AgentModelCatalogSnapshot>(&notifications["models.updated"]);
    if let Some(dir) = std::env::var_os("SANTTY_VERIFY_RUST_ROUNDTRIP_DIR") {
        let file =
            std::fs::File::create_new(std::path::Path::new(&dir).join("session.json")).unwrap();
        let session = roundtrip::<AgentSessionEnsureResponse>(&methods["session.ensure"]["result"]);
        serde_json::to_writer(file, &session).unwrap();
    }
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
    let mut doc: Value = serde_json::from_str(include_str!(
        "../../../contracts/corpus/enums/thread_and_timeline.json"
    ))
    .unwrap();
    doc["connectionStates"] = roundtrip::<Vec<AgentConnectionState>>(&doc["connectionStates"]);
    doc["turnStatuses"] = roundtrip::<Vec<AgentTurnStatus>>(&doc["turnStatuses"]);
    doc["timelineItems"] = roundtrip::<Vec<AgentTimelineItem>>(&doc["timelineItems"]);
    doc["persistedTimelineItems"] =
        roundtrip::<Vec<PersistedTimelineItem>>(&doc["persistedTimelineItems"]);
    doc["persistedTurnStatuses"] =
        roundtrip::<Vec<PersistedTurnStatus>>(&doc["persistedTurnStatuses"]);
    doc["approvalDecisions"] = roundtrip::<Vec<AgentApprovalDecision>>(&doc["approvalDecisions"]);
    doc["questionResolutions"] =
        roundtrip::<Vec<AgentQuestionResolution>>(&doc["questionResolutions"]);
    doc["pendingHandoffs"] = roundtrip::<Vec<AgentPendingHandoff>>(&doc["pendingHandoffs"]);
    doc["notableTransitions"] =
        roundtrip::<Vec<AgentNotableTransition>>(&doc["notableTransitions"]);
    doc["layoutNodes"] = roundtrip::<Vec<MobileWorkspaceLayoutNode>>(&doc["layoutNodes"]);
    doc["jsonValues"] = roundtrip::<Vec<serde_json::Value>>(&doc["jsonValues"]);
    let events = roundtrip::<Vec<AgentSessionEvent>>(
        &serde_json::from_str(include_str!(
            "../../../contracts/corpus/enums/agent_session_events.json"
        ))
        .unwrap(),
    );
    if let Some(dir) = std::env::var_os("SANTTY_VERIFY_RUST_ROUNDTRIP_DIR") {
        let dir = std::path::Path::new(&dir).join("enums");
        std::fs::create_dir(&dir).unwrap();
        for (name, value) in [
            ("thread_and_timeline.json", doc),
            ("agent_session_events.json", events),
        ] {
            serde_json::to_writer(std::fs::File::create_new(dir.join(name)).unwrap(), &value)
                .unwrap();
        }
    }
}
