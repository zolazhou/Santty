//! Protocol v2 DTOs. Preserve Swift field spelling, including ID and URL suffixes.
#![allow(non_snake_case)]
use crate::{SwiftRefDate, SwiftUuid, UnixMsI64};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Heartbeat {
    pub ts: i64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentDaemonInfo {
    pub daemonID: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hostID: Option<String>,
    pub protocolVersion: i64,
    pub binaryVersion: String,
    pub pid: i32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub socketPath: Option<String>,
    pub isInProcess: bool,
    pub activeSessionCount: i64,
    pub runningTurnCount: i64,
    pub isDraining: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonDrainResult {
    pub drainedImmediately: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonThreadListParams {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workingDirectory: Option<String>,
    pub includeAllDirectories: bool,
    pub query: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentThreadSummary {
    pub id: SwiftUuid,
    pub title: String,
    pub workingDirectory: String,
    pub activeProviderID: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub activeModelID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub activeReasoningEffort: Option<String>,
    pub turnCount: i64,
    pub lastPreview: String,
    pub createdAt: SwiftRefDate,
    pub updatedAt: SwiftRefDate,
    pub isPinned: bool,
    pub isArchived: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentThreadReadRequest {
    pub threadID: SwiftUuid,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub startTurn: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub endTurn: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub includeTools: Option<bool>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentThreadReadResult {
    pub version: i64,
    pub text: String,
    pub truncated: bool,
    pub threadID: SwiftUuid,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub startTurn: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub endTurn: Option<i64>,
    pub totalTurns: i64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonThreadIDParams {
    pub threadID: SwiftUuid,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PersistedAgentThread {
    pub version: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub forkOrigin: Option<AgentThreadForkOrigin>,
    pub summary: AgentThreadSummary,
    pub providerBindings: BTreeMap<String, ProviderSessionBinding>,
    pub turns: Vec<PersistedAgentTurn>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonThreadForkParams {
    pub threadID: SwiftUuid,
    pub throughTurnID: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonEmptyResult {
    pub ok: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonArchiveImageParams {
    pub path: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonArchiveImageResult {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonUploadAttachmentParams {
    pub filename: String,
    pub base64Data: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonUploadAttachmentResult {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attachment: Option<AgentUploadedAttachment>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonGetAttachmentParams {
    pub pathOrID: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonGetAttachmentResult {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attachmentID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mimeType: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base64Data: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonListWorkspaceFilesParams {
    pub workingDirectory: String,
    pub query: String,
    pub limit: i64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonListWorkspaceFilesResult {
    pub files: Vec<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonReadWorkspaceFileParams {
    pub workingDirectory: String,
    pub path: String,
    pub maxBytes: i64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonReadWorkspaceFileResult {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file: Option<AgentWorkspaceFileContent>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonOpenInNeovimParams {
    pub workingDirectory: String,
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub line: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub column: Option<i64>,
    pub preferredPIDs: Vec<i32>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentNeovimOpenResult {
    pub opened: bool,
    pub resolvedPath: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub socketPath: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pid: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub matchedPreferredPID: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workingDirectory: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentProviderAvailability {
    pub providerID: String,
    pub displayName: String,
    pub protocolKind: NativeAgentProtocolKind,
    pub executableName: String,
    pub defaultArguments: Vec<String>,
    pub installed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resolvedExecutablePath: Option<String>,
    pub isManagedAdapter: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentModelCatalogSnapshot {
    pub revision: u64,
    pub modelsByProvider: BTreeMap<String, Vec<NativeAgentModelInfo>>,
    pub favorites: Vec<AgentModelFavorite>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonProbeProviderModelsParams {
    pub providerID: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonSetModelFavoriteParams {
    pub providerID: String,
    pub modelID: String,
    pub isFavorite: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonUpdateModelCatalogParams {
    pub providerID: String,
    pub models: Vec<NativeAgentModelInfo>,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct MobileAgentPaneTarget {
    pub anchorPaneID: SwiftUuid,
    pub newPaneID: SwiftUuid,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentRuntimeSessionSummary {
    pub threadID: SwiftUuid,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mobilePaneTarget: Option<MobileAgentPaneTarget>,
    pub providerID: String,
    pub providerDisplayName: String,
    pub title: String,
    pub workingDirectory: String,
    pub connectionState: AgentConnectionState,
    pub isBusy: bool,
    pub hasPendingApproval: bool,
    pub hasPendingQuestion: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub statusMessage: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lastAssistantSummary: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lastNotableEvent: Option<AgentRuntimeSessionNotableEvent>,
    pub subscriberCount: i64,
    pub epoch: u64,
    pub latestSeq: u64,
    pub updatedAt: SwiftRefDate,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentSessionEnsureRequest {
    pub threadID: SwiftUuid,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mobilePaneTarget: Option<MobileAgentPaneTarget>,
    pub launchSpec: AgentProviderLaunchSpec,
    pub workingDirectory: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resumeSessionID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modelID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reasoningEffort: Option<String>,
    pub permissionMode: NativeAgentPermissionMode,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub initialThread: Option<PersistedAgentThread>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentSessionEnsureResponse {
    pub threadID: SwiftUuid,
    pub epoch: u64,
    pub latestSeq: u64,
    pub snapshot: AgentThreadCoreState,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonSubscribeSessionParams {
    pub threadID: SwiftUuid,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub epoch: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub afterSeq: Option<u64>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentSessionSubscribePayload {
    pub threadID: SwiftUuid,
    pub epoch: u64,
    pub latestSeq: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub snapshot: Option<AgentThreadCoreState>,
    pub replayedEvents: Vec<AgentSessionEventEnvelope>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentSessionSendTurnRequest {
    pub threadID: SwiftUuid,
    pub turnID: String,
    pub displayText: String,
    pub wireText: String,
    pub imagePaths: Vec<String>,
    pub attachments: Vec<AgentPromptAttachment>,
    pub delivery: AgentPromptDelivery,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonApprovalRespondParams {
    pub threadID: SwiftUuid,
    pub requestID: String,
    pub decision: AgentApprovalDecision,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonInteractionRespondResult {
    pub status: AgentInteractionRespondStatus,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonQuestionRespondParams {
    pub threadID: SwiftUuid,
    pub requestID: String,
    pub resolution: AgentQuestionResolution,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonSetModelParams {
    pub threadID: SwiftUuid,
    pub modelID: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reasoningEffort: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonSetPermissionModeParams {
    pub threadID: SwiftUuid,
    pub mode: NativeAgentPermissionMode,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentSessionSwitchProviderRequest {
    pub threadID: SwiftUuid,
    pub launchSpec: AgentProviderLaunchSpec,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modelID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reasoningEffort: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permissionMode: Option<NativeAgentPermissionMode>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonGitStatusParams {
    pub workingDirectory: String,
    pub includeRemotePRLookup: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitWorkingTreeStatus {
    pub isGitRepository: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub repoRoot: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    pub isDetachedHead: bool,
    pub isUnbornHead: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub upstreamRef: Option<String>,
    pub aheadCount: i64,
    pub behindCount: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub defaultBranch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub inProgressOperation: Option<GitInProgressOperation>,
    pub hasMergeConflicts: bool,
    pub files: Vec<GitChangedFile>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hostKind: Option<GitChangeRequestHostKind>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub existingPullRequest: Option<GitPullRequestSummary>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitGenerateCommitRequest {
    pub workingDirectory: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub filePaths: Option<Vec<String>>,
    pub includeBranch: bool,
    pub settings: GitWritingSettings,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preferredProviderID: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitCommitSuggestion {
    pub subject: String,
    pub body: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    pub commitMessage: String,
    pub writerUsed: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitRunStackedActionRequest {
    pub actionID: String,
    pub workingDirectory: String,
    pub action: GitStackedAction,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub commitMessage: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub filePaths: Option<Vec<String>>,
    pub featureBranch: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub customBranchName: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expectedBranch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub threadID: Option<SwiftUuid>,
    pub settings: GitWritingSettings,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preferredProviderID: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitStackedActionResult {
    pub action: GitStackedAction,
    pub branch: GitBranchStepResult,
    pub commit: GitCommitStepResult,
    pub push: GitPushStepResult,
    pub pr: GitPRStepResult,
    pub summaryTitle: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub summaryDetail: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonGitCancelParams {
    pub actionID: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeStatusResult {
    pub available: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub coreID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub coreName: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub machines: Vec<HerdrBridgeMachine>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeTerminalListParams {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paneID: Option<SwiftUuid>,
    pub includeFinished: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub coreID: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeTerminalListResult {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paneID: Option<SwiftUuid>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub coreID: Option<String>,
    pub terminals: Vec<HerdrBridgeTerminal>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeTerminalRunParams {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expectedCoreID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workingDirectory: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remoteCoreID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paneID: Option<SwiftUuid>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeTerminalRunResult {
    pub terminal: HerdrBridgeTerminal,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeTerminalAttachParams {
    pub coreID: String,
    pub address: String,
    pub remote: bool,
    pub cols: u16,
    pub rows: u16,
    pub historyLines: i64,
    pub observe: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub display: Option<BTreeMap<String, serde_json::Value>>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeTerminalAttachResult {
    pub channel: u32,
    pub terminal: HerdrBridgeTerminal,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeTerminalDetachParams {
    pub channel: u32,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeTerminalKillParams {
    pub coreID: String,
    pub address: String,
    pub remote: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeEventPayload {
    pub kind: HerdrEventKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub coreID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub coreName: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub terminals: Option<Vec<HerdrBridgeTerminal>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub terminal: Option<HerdrBridgeTerminal>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub removedRoutedAddress: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub machines: Option<Vec<HerdrBridgeMachine>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileWorkspaceSnapshot {
    pub available: bool,
    pub revision: u64,
    pub updatedAtMs: UnixMsI64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selectedWorkspaceID: Option<SwiftUuid>,
    pub workspaces: Vec<MobileWorkspaceItem>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileServerStatus {
    pub enabled: bool,
    pub listening: bool,
    pub bindHost: String,
    pub port: u16,
    pub hostName: String,
    pub daemonID: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hostID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hostPubKey: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayHostID: Option<String>,
    pub addresses: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub endpoints: Option<Vec<MobileEndpointHint>>,
    pub devices: Vec<MobileDeviceSummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lastError: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relay: Option<MobileRelayStatus>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileServerConfigureParams {
    pub enabled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bindHost: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub port: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayEnabled: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayURL: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayHostToken: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayClientToken: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobilePairCreateResult {
    pub payload: MobilePairingQRPayload,
    pub expiresAtMs: UnixMsI64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileDevicePorts {
    pub deviceID: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ports: Option<Vec<u16>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selfService: Option<bool>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileRevokeDeviceParams {
    pub deviceID: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileHostEndpointsResult {
    pub hostID: String,
    pub hostName: String,
    pub port: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hostPubKey: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayHostID: Option<String>,
    pub endpoints: Vec<MobileEndpointHint>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentSessionEventEnvelope {
    pub threadID: SwiftUuid,
    pub epoch: u64,
    pub seq: u64,
    pub event: AgentSessionEvent,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitActionProgressEvent {
    pub actionID: String,
    pub workingDirectory: String,
    pub action: GitStackedAction,
    pub kind: GitActionProgressKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phase: Option<GitActionPhase>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phases: Option<Vec<GitActionPhase>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outputLine: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub errorMessage: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub createdBranch: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentConnectionState {
    #[serde(rename = "idle")]
    Idle {},
    #[serde(rename = "connecting")]
    Connecting {},
    #[serde(rename = "ready")]
    Ready { sessionID: String },
    #[serde(rename = "failed")]
    Failed { _0: String },
    #[serde(rename = "closed")]
    Closed {},
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentTurnStatus {
    #[serde(rename = "running")]
    Running {},
    #[serde(rename = "waitingApproval")]
    WaitingApproval {},
    #[serde(rename = "completed")]
    Completed { _0: AgentStopReason },
    #[serde(rename = "failed")]
    Failed { _0: String },
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentTimelineItem {
    #[serde(rename = "assistantText")]
    AssistantText {
        id: String,
        text: String,
        isStreaming: bool,
    },
    #[serde(rename = "thinking")]
    Thinking {
        id: String,
        text: String,
        isStreaming: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        startedAt: Option<SwiftRefDate>,
        #[serde(skip_serializing_if = "Option::is_none")]
        durationSeconds: Option<f64>,
    },
    #[serde(rename = "toolCall")]
    ToolCall { _0: AgentToolCallSnapshot },
    #[serde(rename = "approval")]
    Approval {
        request: AgentApprovalRequest,
        #[serde(skip_serializing_if = "Option::is_none")]
        resolution: Option<AgentApprovalDecision>,
    },
    #[serde(rename = "question")]
    Question {
        request: AgentQuestionRequest,
        #[serde(skip_serializing_if = "Option::is_none")]
        resolution: Option<AgentQuestionResolution>,
    },
    #[serde(rename = "plan")]
    Plan {
        id: String,
        entries: Vec<AgentPlanEntry>,
    },
    #[serde(rename = "handoff")]
    Handoff {
        id: String,
        fromProvider: String,
        toProvider: String,
    },
    #[serde(rename = "notice")]
    Notice { id: String, text: String },
    #[serde(rename = "error")]
    Error { id: String, text: String },
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum PersistedTimelineItem {
    #[serde(rename = "assistantText")]
    AssistantText { id: String, text: String },
    #[serde(rename = "thinking")]
    Thinking {
        id: String,
        text: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        durationSeconds: Option<f64>,
    },
    #[serde(rename = "toolCall")]
    ToolCall { _0: PersistedToolCall },
    #[serde(rename = "resolvedApproval")]
    ResolvedApproval {
        id: String,
        title: String,
        outcomeLabel: String,
    },
    #[serde(rename = "resolvedQuestion")]
    ResolvedQuestion {
        request: AgentQuestionRequest,
        resolution: AgentQuestionResolution,
    },
    #[serde(rename = "plan")]
    Plan {
        id: String,
        entries: Vec<PersistedPlanEntry>,
    },
    #[serde(rename = "handoff")]
    Handoff {
        id: String,
        fromProvider: String,
        toProvider: String,
    },
    #[serde(rename = "notice")]
    Notice { id: String, text: String },
    #[serde(rename = "error")]
    Error { id: String, text: String },
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum PersistedTurnStatus {
    #[serde(rename = "completed")]
    Completed { _0: AgentStopReason },
    #[serde(rename = "failed")]
    Failed { _0: String },
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentApprovalDecision {
    #[serde(rename = "selected")]
    Selected { optionID: String },
    #[serde(rename = "cancelled")]
    Cancelled {},
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentQuestionResolution {
    #[serde(rename = "answered")]
    Answered { _0: Vec<AgentQuestionAnswer> },
    #[serde(rename = "cancelled")]
    Cancelled {},
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentPendingHandoff {
    #[serde(rename = "full")]
    Full {
        #[serde(skip_serializing_if = "Option::is_none")]
        fromProvider: Option<String>,
    },
    #[serde(rename = "delta")]
    Delta {
        fromProvider: String,
        sinceTurnID: String,
    },
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentNotableTransition {
    #[serde(rename = "waitingApproval")]
    WaitingApproval { request: AgentApprovalRequest },
    #[serde(rename = "waitingQuestion")]
    WaitingQuestion { request: AgentQuestionRequest },
    #[serde(rename = "turnCompleted")]
    TurnCompleted {
        turnID: String,
        stopReason: AgentStopReason,
    },
    #[serde(rename = "turnFailed")]
    TurnFailed {
        #[serde(skip_serializing_if = "Option::is_none")]
        turnID: Option<String>,
        message: String,
    },
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum MobileWorkspaceLayoutNode {
    #[serde(rename = "panel")]
    Panel { _0: SwiftUuid },
    #[serde(rename = "split")]
    Split {
        axis: MobileWorkspaceSplitAxis,
        children: Vec<MobileWorkspaceLayoutNode>,
        fractions: Vec<f64>,
    },
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentSessionEvent {
    #[serde(rename = "sessionReady")]
    SessionReady {
        sessionID: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        serverName: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        serverVersion: Option<String>,
        capabilities: NativeAgentCapabilities,
        models: Vec<NativeAgentModelInfo>,
        #[serde(skip_serializing_if = "Option::is_none")]
        selectedModelID: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        selectedReasoningEffort: Option<String>,
    },
    #[serde(rename = "commandsUpdated")]
    CommandsUpdated { _0: Vec<AgentSlashCommand> },
    #[serde(rename = "modelChanged")]
    ModelChanged {
        modelID: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        reasoningEffort: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        model: Option<NativeAgentModelInfo>,
    },
    #[serde(rename = "permissionModeChanged")]
    PermissionModeChanged { _0: NativeAgentPermissionMode },
    #[serde(rename = "subscriptionUsageUpdated")]
    SubscriptionUsageUpdated {
        #[serde(skip_serializing_if = "Option::is_none")]
        _0: Option<AgentSubscriptionUsage>,
    },
    #[serde(rename = "contextUsageUpdated")]
    ContextUsageUpdated { _0: AgentContextUsage },
    #[serde(rename = "providerSwitched")]
    ProviderSwitched {
        fromProvider: String,
        toProvider: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        pendingHandoff: Option<AgentPendingHandoff>,
    },
    #[serde(rename = "userTurnSubmitted")]
    UserTurnSubmitted {
        turnID: String,
        text: String,
        imagePaths: Vec<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        providerID: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        modelID: Option<String>,
    },
    #[serde(rename = "turnStarted")]
    TurnStarted { turnID: String },
    #[serde(rename = "textDelta")]
    TextDelta {
        #[serde(skip_serializing_if = "Option::is_none")]
        turnID: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        itemID: Option<String>,
        delta: String,
    },
    #[serde(rename = "thinkingDelta")]
    ThinkingDelta {
        #[serde(skip_serializing_if = "Option::is_none")]
        turnID: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        itemID: Option<String>,
        delta: String,
    },
    #[serde(rename = "toolCallStarted")]
    ToolCallStarted {
        #[serde(skip_serializing_if = "Option::is_none")]
        turnID: Option<String>,
        call: AgentToolCallSnapshot,
    },
    #[serde(rename = "toolCallUpdated")]
    ToolCallUpdated {
        #[serde(skip_serializing_if = "Option::is_none")]
        turnID: Option<String>,
        callID: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        kind: Option<AgentToolCallKind>,
        #[serde(skip_serializing_if = "Option::is_none")]
        status: Option<AgentToolCallStatus>,
        #[serde(skip_serializing_if = "Option::is_none")]
        locations: Option<Vec<String>>,
        #[serde(skip_serializing_if = "Option::is_none")]
        rawInput: Option<serde_json::Value>,
        #[serde(skip_serializing_if = "Option::is_none")]
        outputText: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        diffs: Option<Vec<AgentFileDiff>>,
    },
    #[serde(rename = "approvalRequested")]
    ApprovalRequested { _0: AgentApprovalRequest },
    #[serde(rename = "approvalAutoApproved")]
    ApprovalAutoApproved {
        _0: AgentApprovalRequest,
        decision: AgentApprovalDecision,
    },
    #[serde(rename = "approvalResolved")]
    ApprovalResolved {
        requestID: String,
        decision: AgentApprovalDecision,
        #[serde(skip_serializing_if = "Option::is_none")]
        timedOut: Option<bool>,
    },
    #[serde(rename = "questionRequested")]
    QuestionRequested { _0: AgentQuestionRequest },
    #[serde(rename = "questionResolved")]
    QuestionResolved {
        requestID: String,
        resolution: AgentQuestionResolution,
        #[serde(skip_serializing_if = "Option::is_none")]
        timedOut: Option<bool>,
    },
    #[serde(rename = "planUpdated")]
    PlanUpdated {
        #[serde(skip_serializing_if = "Option::is_none")]
        turnID: Option<String>,
        entries: Vec<AgentPlanEntry>,
    },
    #[serde(rename = "turnCompleted")]
    TurnCompleted {
        #[serde(skip_serializing_if = "Option::is_none")]
        turnID: Option<String>,
        stopReason: AgentStopReason,
        #[serde(skip_serializing_if = "Option::is_none")]
        usage: Option<AgentTokenUsage>,
    },
    #[serde(rename = "turnChangesSummaryUpdated")]
    TurnChangesSummaryUpdated {
        turnID: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        summary: Option<AgentTurnChangesSummary>,
    },
    #[serde(rename = "notice")]
    Notice { _0: String },
    #[serde(rename = "error")]
    Error { message: String, recoverable: bool },
    #[serde(rename = "disconnected")]
    Disconnected {
        #[serde(skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SanttyDaemonRPCRequest {
    pub jsonrpc: String,
    pub id: u64,
    pub method: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub params: Option<serde_json::Value>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SanttyDaemonRPCResponse {
    pub jsonrpc: String,
    pub id: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<serde_json::Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<SanttyDaemonRPCError>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SanttyDaemonRPCNotification {
    pub jsonrpc: String,
    pub method: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub params: Option<serde_json::Value>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentThreadForkOrigin {
    pub threadID: SwiftUuid,
    pub turnID: String,
    pub title: String,
    pub turnNumber: i64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProviderSessionBinding {
    pub providerID: String,
    pub nativeSessionID: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lastSyncedTurnID: Option<String>,
    pub updatedAt: SwiftRefDate,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PersistedAgentTurn {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub providerID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modelID: Option<String>,
    pub userText: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub userImages: Option<Vec<String>>,
    pub status: PersistedTurnStatus,
    pub items: Vec<PersistedTimelineItem>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub usage: Option<PersistedTokenUsage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub changesSummary: Option<AgentTurnChangesSummary>,
    pub startedAt: SwiftRefDate,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub finishedAt: Option<SwiftRefDate>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentUploadedAttachment {
    pub attachmentID: String,
    pub path: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentWorkspaceFileContent {
    pub resolvedPath: String,
    pub content: String,
    pub truncated: bool,
    pub byteCount: i64,
    pub isBinary: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum NativeAgentProtocolKind {
    #[serde(rename = "acp")]
    Acp,
    #[serde(rename = "codexAppServer")]
    CodexAppServer,
    #[serde(rename = "piRPC")]
    PiRPC,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NativeAgentModelInfo {
    pub id: String,
    pub displayName: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    pub reasoningOptions: Vec<NativeAgentReasoningOption>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub defaultReasoningID: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentModelFavorite {
    pub providerID: String,
    pub modelID: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentRuntimeSessionNotableEvent {
    pub deduplicationKey: String,
    pub kind: AgentRuntimeNotableKind,
    pub verb: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub body: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentProviderLaunchSpec {
    pub providerID: String,
    pub displayName: String,
    pub protocolKind: NativeAgentProtocolKind,
    pub executableName: String,
    pub defaultArguments: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub executableOverridePath: Option<String>,
    pub extraArguments: Vec<String>,
    pub extraEnvironment: BTreeMap<String, String>,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum NativeAgentPermissionMode {
    #[serde(rename = "ask")]
    Ask,
    #[serde(rename = "autoEdit")]
    AutoEdit,
    #[serde(rename = "auto")]
    Auto,
    #[serde(rename = "fullAccess")]
    FullAccess,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentThreadCoreState {
    pub capabilities: NativeAgentCapabilities,
    pub threadID: SwiftUuid,
    pub title: String,
    pub createdAt: SwiftRefDate,
    pub updatedAt: SwiftRefDate,
    pub isPinned: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub forkOrigin: Option<AgentThreadForkOrigin>,
    pub providerID: String,
    pub workingDirectory: String,
    pub connectionState: AgentConnectionState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sessionID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub serverName: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub serverVersion: Option<String>,
    pub availableModels: Vec<NativeAgentModelInfo>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selectedModelID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selectedReasoningEffort: Option<String>,
    pub permissionMode: NativeAgentPermissionMode,
    pub availableCommands: Vec<AgentSlashCommand>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subscriptionUsage: Option<AgentSubscriptionUsage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub contextUsage: Option<AgentContextUsage>,
    pub turns: Vec<AgentTurn>,
    pub pendingApprovals: Vec<AgentApprovalRequest>,
    pub pendingQuestions: Vec<AgentQuestionRequest>,
    #[serde(with = "swift_bindings")]
    pub providerBindings: BTreeMap<String, ProviderSessionBinding>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pendingHandoff: Option<AgentPendingHandoff>,
    pub revision: u64,
    pub generatedItemCounter: u64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentPromptAttachment {
    pub id: SwiftUuid,
    pub url: String,
    pub displayName: String,
    pub isImage: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mimeType: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentPromptDelivery {
    #[serde(rename = "standard")]
    Standard,
    #[serde(rename = "steer")]
    Steer,
    #[serde(rename = "followUp")]
    FollowUp,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentInteractionRespondStatus {
    #[serde(rename = "applied")]
    Applied,
    #[serde(rename = "alreadyResolved")]
    AlreadyResolved,
    #[serde(rename = "notFound")]
    NotFound,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum GitInProgressOperation {
    #[serde(rename = "merge")]
    Merge,
    #[serde(rename = "cherry_pick")]
    CherryPick,
    #[serde(rename = "revert")]
    Revert,
    #[serde(rename = "sequencer")]
    Sequencer,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitChangedFile {
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub previousPath: Option<String>,
    pub kind: AgentTurnFileChangeKind,
    pub isStaged: bool,
    pub isUnstaged: bool,
    pub isUntracked: bool,
    pub isUnmerged: bool,
    pub addedLines: i64,
    pub removedLines: i64,
    pub isBinary: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum GitChangeRequestHostKind {
    #[serde(rename = "github")]
    Github,
    #[serde(rename = "gitlab")]
    Gitlab,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitPullRequestSummary {
    pub number: i64,
    pub title: String,
    pub url: String,
    pub baseBranch: String,
    pub headBranch: String,
    pub hostKind: GitChangeRequestHostKind,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitWritingSettings {
    pub styleMode: GitWritingStyleMode,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub customInstructions: Option<String>,
    pub followChangeRequestTemplates: bool,
    pub writerCLI: GitTextGeneratorCLI,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modelOverride: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub executableOverridePath: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum GitStackedAction {
    #[serde(rename = "commit")]
    Commit,
    #[serde(rename = "commit_push")]
    CommitPush,
    #[serde(rename = "commit_push_pr")]
    CommitPushPR,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitBranchStepResult {
    pub status: GitStepStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitCommitStepResult {
    pub status: GitStepStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub commitSha: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subject: Option<String>,
    pub indexSyncFailed: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitPushStepResult {
    pub status: GitStepStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remoteName: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branchName: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub upstreamRef: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitPRStepResult {
    pub status: GitStepStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub number: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub baseBranch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub headBranch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hostKind: Option<GitChangeRequestHostKind>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeMachine {
    pub id: String,
    pub name: String,
    pub state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub why: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeTerminal {
    pub coreID: String,
    pub address: String,
    pub remote: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pid: Option<i32>,
    pub title: String,
    pub cwd: String,
    pub state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub foreground: Option<HerdrBridgeTerminalForeground>,
    pub cols: u16,
    pub rows: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exitCode: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status: Option<HerdrBridgeProgramStatus>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub records: Option<BTreeMap<String, HerdrBridgeProgramStatus>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reported: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turn: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub statusMs: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub template: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileWorkspaceItem {
    pub id: SwiftUuid,
    pub name: String,
    pub kind: MobileWorkspaceKind,
    pub isSidebar: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remoteCoreID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remoteCoreName: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selectedTabID: Option<SwiftUuid>,
    pub tabs: Vec<MobileWorkspaceTab>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileEndpointHint {
    pub kind: MobileEndpointKind,
    pub host: String,
    pub port: u16,
    pub useTLS: bool,
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub interfaceName: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayURL: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayHostID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hostPubKey: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayToken: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileDeviceSummary {
    pub id: String,
    pub name: String,
    pub createdAtMs: UnixMsI64,
    pub lastSeenAtMs: UnixMsI64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileRelayStatus {
    pub enabled: bool,
    pub state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayURL: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayHostID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hostPubKey: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub latencyMs: Option<i64>,
    pub activeStreams: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lastError: Option<String>,
    pub hasHostToken: bool,
    pub hasClientToken: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobilePairingQRPayload {
    pub version: i64,
    pub hostName: String,
    pub daemonID: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hostID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hostPubKey: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayHostID: Option<String>,
    pub hosts: Vec<String>,
    pub port: u16,
    pub pairingCode: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub endpoints: Option<Vec<MobileEndpointHint>>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum GitActionProgressKind {
    #[serde(rename = "action_started")]
    ActionStarted,
    #[serde(rename = "phase_started")]
    PhaseStarted,
    #[serde(rename = "hook_output")]
    HookOutput,
    #[serde(rename = "action_finished")]
    ActionFinished,
    #[serde(rename = "action_failed")]
    ActionFailed,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum GitActionPhase {
    #[serde(rename = "branch")]
    Branch,
    #[serde(rename = "commit")]
    Commit,
    #[serde(rename = "push")]
    Push,
    #[serde(rename = "pr")]
    Pr,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentStopReason {
    #[serde(rename = "endTurn")]
    EndTurn,
    #[serde(rename = "maxTokens")]
    MaxTokens,
    #[serde(rename = "maxTurnRequests")]
    MaxTurnRequests,
    #[serde(rename = "refusal")]
    Refusal,
    #[serde(rename = "cancelled")]
    Cancelled,
    #[serde(rename = "unknown")]
    Unknown,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentToolCallSnapshot {
    pub id: String,
    pub title: String,
    pub kind: AgentToolCallKind,
    pub status: AgentToolCallStatus,
    pub locations: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rawInput: Option<serde_json::Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outputText: Option<String>,
    pub diffs: Vec<AgentFileDiff>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentApprovalRequest {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub toolCallID: Option<String>,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subtitle: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    pub kind: AgentToolCallKind,
    pub options: Vec<AgentApprovalOption>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expiresAt: Option<SwiftRefDate>,
    pub diffs: Vec<AgentFileDiff>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentQuestionRequest {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub toolCallID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub questions: Vec<AgentQuestionItem>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expiresAt: Option<SwiftRefDate>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentPlanEntry {
    pub content: String,
    pub status: AgentPlanStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub priority: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PersistedToolCall {
    pub id: String,
    pub title: String,
    pub kind: AgentToolCallKind,
    pub status: AgentToolCallStatus,
    pub locations: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outputText: Option<String>,
    pub diffs: Vec<PersistedFileDiff>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PersistedPlanEntry {
    pub content: String,
    pub status: AgentPlanStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub priority: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentQuestionAnswer {
    pub questionID: String,
    pub selectedOptionIDs: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub customText: Option<String>,
    pub displayValues: Vec<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum MobileWorkspaceSplitAxis {
    #[serde(rename = "horizontal")]
    Horizontal,
    #[serde(rename = "vertical")]
    Vertical,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NativeAgentCapabilities {
    pub supportsResume: bool,
    pub supportsSessionList: bool,
    pub supportsImageInput: bool,
    pub supportsModelSelection: bool,
    pub supportsPermissionModes: bool,
    pub supportedPermissionModes: Vec<NativeAgentPermissionMode>,
    pub supportsSteering: bool,
    pub supportsSlashCommands: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentSlashCommand {
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub inputHint: Option<String>,
    pub kind: AgentSlashCommandKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub insertionText: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentSubscriptionUsage {
    pub windows: Vec<UsageWindow>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plan: Option<String>,
    pub checkedAt: SwiftRefDate,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentContextUsage {
    pub usedTokens: i64,
    pub contextWindow: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub costUSD: Option<f64>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentToolCallKind {
    #[serde(rename = "read")]
    Read,
    #[serde(rename = "edit")]
    Edit,
    #[serde(rename = "delete")]
    Delete,
    #[serde(rename = "move")]
    Move,
    #[serde(rename = "search")]
    Search,
    #[serde(rename = "execute")]
    Execute,
    #[serde(rename = "think")]
    Think,
    #[serde(rename = "fetch")]
    Fetch,
    #[serde(rename = "mcp")]
    Mcp,
    #[serde(rename = "other")]
    Other,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentToolCallStatus {
    #[serde(rename = "pending")]
    Pending,
    #[serde(rename = "inProgress")]
    InProgress,
    #[serde(rename = "completed")]
    Completed,
    #[serde(rename = "failed")]
    Failed,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentFileDiff {
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub oldText: Option<String>,
    pub newText: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unifiedPatch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub startLine: Option<i64>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentTokenUsage {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub inputTokens: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outputTokens: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cachedTokens: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub costUSD: Option<f64>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentTurnChangesSummary {
    pub files: Vec<AgentTurnFileChange>,
    pub totalAddedLines: i64,
    pub totalRemovedLines: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub repoRootPath: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SanttyDaemonRPCError {
    pub code: i64,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PersistedTokenUsage {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub inputTokens: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outputTokens: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cachedTokens: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub costUSD: Option<f64>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NativeAgentReasoningOption {
    pub id: String,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub variantModelID: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentRuntimeNotableKind {
    #[serde(rename = "waitingApproval")]
    WaitingApproval,
    #[serde(rename = "waitingQuestion")]
    WaitingQuestion,
    #[serde(rename = "turnCompleted")]
    TurnCompleted,
    #[serde(rename = "turnFailed")]
    TurnFailed,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentTurn {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub providerID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modelID: Option<String>,
    pub userText: String,
    pub userImages: Vec<String>,
    pub status: AgentTurnStatus,
    pub items: Vec<AgentTimelineItem>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub usage: Option<AgentTokenUsage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub changesSummary: Option<AgentTurnChangesSummary>,
    pub startedAt: SwiftRefDate,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub finishedAt: Option<SwiftRefDate>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentTurnFileChangeKind {
    #[serde(rename = "added")]
    Added,
    #[serde(rename = "modified")]
    Modified,
    #[serde(rename = "deleted")]
    Deleted,
    #[serde(rename = "renamed")]
    Renamed,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum GitWritingStyleMode {
    #[serde(rename = "conventional_commits")]
    ConventionalCommits,
    #[serde(rename = "repo_conventions")]
    RepoConventions,
    #[serde(rename = "custom")]
    Custom,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum GitTextGeneratorCLI {
    #[serde(rename = "auto")]
    Auto,
    #[serde(rename = "claude")]
    Claude,
    #[serde(rename = "codex")]
    Codex,
    #[serde(rename = "pi")]
    Pi,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeTerminalForeground {
    pub pid: i32,
    pub name: String,
    pub cwd: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HerdrBridgeProgramStatus {
    pub state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub msg: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub progress: Option<u8>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum MobileWorkspaceKind {
    #[serde(rename = "local")]
    Local,
    #[serde(rename = "herdr")]
    Herdr,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileWorkspaceTab {
    pub id: SwiftUuid,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub focusedPaneID: Option<SwiftUuid>,
    pub panes: Vec<MobileWorkspacePane>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub layout: Option<MobileWorkspaceLayoutNode>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum MobileEndpointKind {
    #[serde(rename = "lan")]
    Lan,
    #[serde(rename = "tailscale")]
    Tailscale,
    #[serde(rename = "custom")]
    Custom,
    #[serde(rename = "tunnel")]
    Tunnel,
    #[serde(rename = "relay")]
    Relay,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentApprovalOption {
    pub id: String,
    pub label: String,
    pub kind: AgentApprovalOptionKind,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentQuestionItem {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub header: Option<String>,
    pub prompt: String,
    pub inputKind: AgentQuestionInputKind,
    pub options: Vec<AgentQuestionOption>,
    pub allowsOther: bool,
    pub isSecret: bool,
    pub isRequired: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub defaultValue: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentPlanStatus {
    #[serde(rename = "pending")]
    Pending,
    #[serde(rename = "inProgress")]
    InProgress,
    #[serde(rename = "completed")]
    Completed,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PersistedFileDiff {
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub oldText: Option<String>,
    pub newText: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unifiedPatch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub startLine: Option<i64>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentSlashCommandKind {
    #[serde(rename = "command")]
    Command,
    #[serde(rename = "skill")]
    Skill,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentTurnFileChange {
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub previousPath: Option<String>,
    pub kind: AgentTurnFileChangeKind,
    pub addedLines: i64,
    pub removedLines: i64,
    pub isBinary: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unifiedPatch: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileWorkspacePane {
    pub id: SwiftUuid,
    pub kind: MobileWorkspacePaneKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub browserURL: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub herdr: Option<MobileWorkspaceHerdrBinding>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agentSession: Option<MobileWorkspaceAgentSession>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentApprovalOptionKind {
    #[serde(rename = "allowOnce")]
    AllowOnce,
    #[serde(rename = "allowAlways")]
    AllowAlways,
    #[serde(rename = "rejectOnce")]
    RejectOnce,
    #[serde(rename = "rejectAlways")]
    RejectAlways,
    #[serde(rename = "other")]
    Other,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AgentQuestionInputKind {
    #[serde(rename = "singleSelect")]
    SingleSelect,
    #[serde(rename = "multiSelect")]
    MultiSelect,
    #[serde(rename = "text")]
    Text,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentQuestionOption {
    pub id: String,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum MobileWorkspacePaneKind {
    #[serde(rename = "localTerminal")]
    LocalTerminal,
    #[serde(rename = "herdrTerminal")]
    HerdrTerminal,
    #[serde(rename = "browser")]
    Browser,
    #[serde(rename = "workspaces")]
    Workspaces,
    #[serde(rename = "agents")]
    Agents,
    #[serde(rename = "agentSession")]
    AgentSession,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileWorkspaceHerdrBinding {
    pub coreID: String,
    pub address: String,
    pub remote: bool,
    pub viewerOnly: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MobileWorkspaceAgentSession {
    pub providerID: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub threadID: Option<SwiftUuid>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sessionID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modelID: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reasoningEffort: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permissionMode: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HerdrEventKind {
    Snapshot,
    TerminalUpdated,
    TerminalRemoved,
    MachinesUpdated,
    Disconnected,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GitStepStatus {
    Created,
    SkippedNotRequested,
    SkippedNoChanges,
    Pushed,
    OpenedExisting,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UsageWindow {
    pub pool: String,
    pub label: String,
    pub usedPercent: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resetsAt: Option<SwiftRefDate>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub minutes: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    pub id: String,
}

// Swift dictionaries keyed by NativeAgentProviderID use alternating keys and
// values. PersistedAgentThread instead has String keys and encodes an object.
mod swift_bindings {
    use super::*;
    use serde::{
        Deserializer, Serializer,
        de::{Error, SeqAccess, Visitor},
        ser::SerializeSeq,
    };
    type Bindings = BTreeMap<String, ProviderSessionBinding>;
    pub fn serialize<S: Serializer>(map: &Bindings, s: S) -> Result<S::Ok, S::Error> {
        let mut seq = s.serialize_seq(Some(map.len() * 2))?;
        for (k, v) in map {
            seq.serialize_element(k)?;
            seq.serialize_element(v)?;
        }
        seq.end()
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Bindings, D::Error> {
        struct Pairs;
        impl<'de> Visitor<'de> for Pairs {
            type Value = Bindings;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("alternating provider IDs and bindings")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Bindings, A::Error> {
                let mut map = Bindings::new();
                while let Some(key) = seq.next_element()? {
                    let value = seq
                        .next_element()?
                        .ok_or_else(|| A::Error::custom("missing provider binding"))?;
                    if map.insert(key, value).is_some() {
                        return Err(A::Error::custom("duplicate provider ID"));
                    }
                }
                Ok(map)
            }
        }
        d.deserialize_seq(Pairs)
    }
}
