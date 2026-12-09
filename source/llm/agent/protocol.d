/// Value protocols shared by agent execution, hosts, and view receivers.
/// Correlated identities make retries and stale deliveries safe without treating UI content as control output.
module llm.agent.protocol;

import core.time : Duration, msecs;
import std.sumtype : SumType;

import llm.agent.session_port : AgentSessionDescriptor, SessionMetaSnapshot;
import llm.config : LlmConfig;
import llm.metric.monitor : ToolCallEvent;
import llm.types : ProcessResult;
import llm.ui.types : UiBlockData, UiBlockUpsert, UiPipelineAgentStart,
    UiPipelineClear, UiPipelineStreamChatMessage, UiPipelineStreamDone,
    UiPipelineToolCall, UiPipelineToolResult, UiRuntimeStatus, UiTurnData,
    UiTurnRemove, UiTurnUpsert;
import my.actor : WeakAddress;

struct AgentStats {
    long contextUsed, contextMax, compactAt;
    double tokensPerSecond;
    string model;
}

enum ExecutionKind : ubyte {
    completed,
    stopped,
    processResult,
    failed
}

enum PersistenceKind : ubyte {
    success,
    noOp,
    error
}

enum PresentationKind : ubyte {
    success,
    failure,
    recoveryRequired
}

enum DrainKind : ubyte {
    success,
    degraded,
    unconfirmed
}

struct DrainOutcome {
    DrainKind kind;
    string error;
}

enum CommandResultKind : ubyte {
    accepted,
    succeeded,
    rejected,
    failed,
    timedOut
}

struct CommandResult {
    string requestId;
    CommandResultKind kind;
    string error;
}

enum AttachmentState : ubyte {
    detached,
    snapshotPending,
    attached
}

enum AgentLifecycleState : ubyte {
    construction,
    loading,
    waiting,
    running,
    stopping,
    draining,
    blocked,
    stopped
}

struct ExecutionOutcome {
    ExecutionKind kind;
    ProcessResult result;
    string error;
}

struct PersistenceOutcome {
    PersistenceKind kind;
    string error;
    bool dirty;
}

struct PresentationOutcome {
    PresentationKind kind;
    string error;
}

/// Value-only boundary from an acknowledged committed terminal to a replacement incarnation.
struct StableResumeCheckpoint {
    SessionMetaSnapshot session;
    bool resumeAllowed;
}

struct TurnTerminal {
    string runId, terminalId;
    ExecutionOutcome execution;
    PersistenceOutcome persistence;
    PresentationOutcome presentation;
    AgentStats finalStats;
    SessionMetaSnapshot session;
    bool resumeAllowed;
}

/// Completion of the required final/ready exchanges that guard session replacement.
struct SessionSwitchFinalization {
    string runId, terminalId;
    bool successful;
    string error;
}

struct AgentViewSnapshot {
    string agentId;
    ulong attachmentEpoch;
    string operationId, snapshotId;
    ulong projectionRevision;
    UiTurnData[] turns;
    UiBlockData[] blocks;
    string[] inputHistory;
    /// Session whose chat produced `inputHistory`. The receiver re-seeds the
    /// recalled history only when this identity changes, so locally submitted
    /// lines (slash commands included, which never enter the chat) survive the
    /// projection replacements that happen within one session.
    string sessionId;
    ulong threadResetGeneration, pipelineResetGeneration;
    UiRuntimeStatus runtimeStatus;
    string currentRunId, currentTerminalId;
    bool ready;
    ulong noticeGeneration;
    PipelineAssociation pipeline;
}

enum PipelineAssociationStatus : ubyte {
    none,
    active,
    completed,
    interrupted,
    failed
}

struct PipelineAssociation {
    string lastDisplayId;
    PipelineAssociationStatus status;
    ulong lastLaneSequence;
}

struct AgentViewReplacement {
    UiTurnData[] turns;
    UiBlockData[] blocks;
    string[] inputHistory;
    /// Session whose chat produced `inputHistory` (see AgentViewSnapshot).
    string sessionId;
    ulong threadResetGeneration, pipelineResetGeneration;
    UiRuntimeStatus runtimeStatus;
    bool ready;
    ulong noticeGeneration;
    PipelineAssociation pipeline;
}

alias AgentViewDeltaPayload = SumType!(UiTurnUpsert, UiBlockUpsert,
        UiTurnRemove, UiRuntimeStatus, AgentViewReplacement);

struct AgentViewDelta {
    string agentId;
    ulong attachmentEpoch;
    ulong projectionRevision;
    string runId, terminalId;
    AgentViewDeltaPayload payload;
}

struct PipelineDisplayGrant {
    string agentId;
    ulong attachmentEpoch;
    string displayId;
    long contextMax;
    LlmConfig invocationConfig; // fresh deep copy using activeCodeModel; sender drops all references
    string modelDisplay;
}

struct PipelineMetricDelta {
    string agentId;
    ulong attachmentEpoch;
    string displayId, deltaId;
    ToolCallEvent[] events;
}

struct PipelineMetricResult {
    string deltaId;
    bool accepted;
    string error;
}

interface PipelineControlReplyPort {
    void pipelineGrant(PipelineDisplayGrant grant);
    void pipelineFenceAck(LaneFenceAck ack);
    void pipelineMetricResult(PipelineMetricResult result);
    void pipelineCommandResult(CommandResult result);
    void pipelineAgentDied(string error);
}

struct AgentStopped {
    string shutdownId;
    PersistenceOutcome commitOutcome;
    DrainOutcome drainOutcome;
}

/// StartTurn and ResumeTurn use distinct run identities even when they resume existing chat history.
struct StartTurn {
    string requestId;
    string runId;
    string query;
}

struct ResumeTurn {
    string requestId;
    string runId;
}

struct StopTurn {
    string requestId;
    string runId;
}

struct ClearChat {
    string requestId;
}

struct ForceCompact {
    string requestId;
}

struct ChangeModel {
    string requestId;
    string selector;
}

struct RefreshPrompt {
    string requestId;
}

/// A continuation id distinguishes a delayed duplicate from the next outstanding advance in the same run.
struct ContinueRun {
    string runId;
    string continuationId;
}

struct AssignSession {
    string requestId;
    AgentSessionDescriptor descriptor;
}

/// The expected active id prevents a staged delete from activating against an unknown assignment.
struct StageSuccessor {
    string requestId;
    string operationId;
    string expectedActiveId;
    AgentSessionDescriptor successor;
}

struct ActivateSuccessor {
    string requestId;
    string operationId;
    string expectedActiveId;
    string successorId;
}

struct RecoverActiveDelete {
    string requestId;
    string operationId;
    string expectedActiveId;
    string successorId;
}

/// The command result carries the original activation request, so duplicates replay the same acknowledged value.
struct ActiveSessionChanged {
    string operationId;
    string oldActiveId, newActiveId;
    CommandResult result;
    SessionMetaSnapshot session;
}

struct RenameActive {
    string requestId;
    string title;
}

struct SetActivePin {
    string requestId;
    bool pinned;
}

/// An empty agent id selects no view. Selection is control traffic, never projection content.
struct SelectView {
    string requestId;
    string operationId;
    string agentId;
    ulong attachmentEpoch;
}

struct AttachView {
    string requestId;
    WeakAddress destination;
    string agentId;
    ulong attachmentEpoch;
}

struct DetachView {
    string requestId;
    string agentId;
    ulong attachmentEpoch;
}

struct SubscribeStats {
    string requestId;
    WeakAddress subscriber;
}

struct SnapshotAck {
    string agentId;
    ulong attachmentEpoch;
    string operationId, snapshotId;
    ulong projectionRevision;
    bool accepted;
    string error;
}

enum LifecycleControlKind : ubyte {
    turnFinal,
    ready,
    pipelineStarted,
    pipelineClosed
}

/// Required final/ready and pipeline bracket transitions share the same retry budget as snapshots.
struct LifecycleControl {
    string agentId;
    ulong attachmentEpoch;
    string operationId;
    string runId, terminalId;
    string displayId;
    ulong projectionRevision;
    LifecycleControlKind kind;
}

struct ReadyAck {
    string agentId;
    ulong attachmentEpoch;
    string operationId;
    string runId, terminalId;
    string displayId;
    ulong projectionRevision;
    LifecycleControlKind kind;
    bool accepted;
    string error;
}

/// A missing snapshot id denotes a lifecycle-control failure rather than an attachment failure.
struct AttachmentUnavailable {
    string requestId;
    string agentId;
    ulong attachmentEpoch;
    string operationId, snapshotId;
    string runId, terminalId;
    string displayId;
    PresentationKind presentation = PresentationKind.recoveryRequired;
    string error;
}

/// Production delayed sends carry enough identity to invalidate every stale timer without inspecting content.
struct ViewAckTimeout {
    string agentId;
    ulong attachmentEpoch;
    string operationId, snapshotId;
    string runId, terminalId;
    string displayId;
    uint attempt;
}

struct BeginPipelineDisplay {
    string requestId;
    string displayId;
    string query;
}

struct EndPipelineDisplay {
    string requestId;
    string displayId;
    PipelineAssociationStatus status;
    ulong lastLaneSequence;
    string error;
}

alias PipelineLanePayload = SumType!(UiPipelineStreamChatMessage, UiPipelineStreamDone,
        UiPipelineAgentStart, UiPipelineToolCall, UiPipelineToolResult, UiPipelineClear);

/// Lane payloads stay on the bounded lane path, and only their envelopes are part of this protocol.
struct PipelineLaneEnvelope {
    string agentId;
    ulong attachmentEpoch;
    string displayId;
    ulong sequence;
    PipelineLanePayload payload;
}

struct PipelineLaneFence {
    string agentId;
    ulong attachmentEpoch;
    string displayId;
    ulong lastSequence;
}

struct LaneFenceAck {
    string agentId;
    ulong attachmentEpoch;
    string displayId;
    ulong lastSequence;
    bool accepted;
    string error;
}

struct Shutdown {
    string requestId;
    string shutdownId;
    string reason;
}

/// Host completion and dependent completion are barriers, never substitutes for AgentStopped.
struct HostDone {
    string shutdownId;
    CommandResult result;
}

struct DependentUserStopped {
    string shutdownId;
    string userId;
    CommandResult result;
}

immutable RequiredAckTimeout = 250.msecs;
immutable RequiredAckAttempts = 3; // initial + two retries

interface ViewAckScheduler {
    void schedule(string operationId, string snapshotId, Duration delay);
    void cancel(string operationId);
}

/// User-facing explanation shared by the interactive and one-shot paths when
/// the harness terminates a run that exhausted its loop-protection ladder.
string agentStuckInLoopNotice() @safe pure nothrow @nogc {
    return "harness: Agent forcefully terminated because it got stuck in a loop.\n"
        ~ "You can restart it with /c.\nIf it gets stuck again then the model is stuck "
        ~ "in an internal prediction loop. Clear the context (/clear) and run your query again.";
}
