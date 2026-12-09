/// Value protocols shared by agent execution, hosts, and view receivers.
/// Correlated identities make retries and stale deliveries safe without treating UI content as control output.
module llm.agent.protocol;

import core.time : Duration, msecs;
import std.json : JSONType, JSONValue;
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

/// Durable permission to continue the last turn of a session (`extra["resume"]`).
enum ResumeState : ubyte {
    unknown, // no valid session assignment is loaded: nothing is known
    closed, // key absent or open:false (a schema version this build cannot read is unreadable)
    unreadable, // key present but malformed (not an object, non-bool open, v out of range)
    open // open:true: the last durable state is inside an unfinished turn
}

/// Schema version written into `extra["resume"]["v"]`.
enum resumeMarkerVersion = 1;

/// Hard cap for the diagnostic run id carried by the marker.
enum maxResumeRunIdBytes = 256;

/// Value form of the `extra["resume"]` header key. Copyable, no I/O.
struct ResumeBoundary {
    ResumeState state = ResumeState.unknown;
    /// Diagnostic only: the run that opened the turn. Never used for gating.
    string runId;
    /// Written schema version. It is `resumeMarkerVersion` for every readable value, 0 otherwise.
    /// (`version` is a D keyword, hence the longer name.)
    int schemaVersion;

    bool isOpen() const @safe pure nothrow {
        return state == ResumeState.open;
    }
}

/// The boundary to write for a turn that has not finished.
/// Keeps `runId` only when it is at most `maxResumeRunIdBytes` (otherwise the id is
/// dropped, matching the read rule). Run ids are ASCII by construction.
ResumeBoundary resumeOpen(string runId) @safe pure nothrow {
    auto boundary = ResumeBoundary(ResumeState.open, null, resumeMarkerVersion);
    if (runId.length <= maxResumeRunIdBytes)
        boundary.runId = runId;
    return boundary;
}

/// The boundary to write for a completed turn and for `/clear`.
ResumeBoundary resumeClosed() @safe pure nothrow {
    return ResumeBoundary(ResumeState.closed, null, resumeMarkerVersion);
}

/// Total read of `extra["resume"]`. Never throws, never logs.
ResumeBoundary decodeResumeBoundary(JSONValue extra) @safe nothrow {
    try
        return decodeResumeMarker(extra);
    catch (Exception)
        return ResumeBoundary(ResumeState.unreadable, null, 0);
}

/// Canonical JSON for `extra["resume"]`: `{"v":1,"open":<bool>}` plus `"runId"` when set.
/// `open` encodes open and every other state encodes as closed. The written schema version is
/// always the one this build reads, so a marker we write is a marker we can read back - which
/// also caps the run id here, not only in `resumeOpen`. Fields this build does not know are
/// dropped rather than merged: the encoder is canonical, and no reader depends on them.
JSONValue encodeResumeBoundary(ResumeBoundary boundary) @safe {
    auto marker = JSONValue.emptyObject;
    marker["v"] = resumeMarkerVersion;
    marker["open"] = boundary.isOpen;
    if (boundary.runId.length != 0 && boundary.runId.length <= maxResumeRunIdBytes)
        marker["runId"] = boundary.runId;
    return marker;
}

/// Separated from `decodeResumeBoundary` because the JSON accessors throw:
/// the entry point must stay `nothrow` and every caller treats a refusal as safety-critical.
private ResumeBoundary decodeResumeMarker(JSONValue extra) @safe {
    if (extra.type != JSONType.object)
        return ResumeBoundary(ResumeState.closed, null, resumeMarkerVersion);
    const marker = "resume" in extra.objectNoRef;
    if (marker is null)
        return ResumeBoundary(ResumeState.closed, null, resumeMarkerVersion);
    if (marker.type != JSONType.object)
        return ResumeBoundary(ResumeState.unreadable, null, 0);

    const fields = marker.objectNoRef;
    if (auto rawSchemaVersion = "v" in fields) {
        // Only what `parseJSON` produces for a version-shaped value counts. Anything else
        // (string, float, boolean, container) is a marker this build cannot read.
        const readable = rawSchemaVersion.type == JSONType.integer
            && rawSchemaVersion.integer >= 1 && rawSchemaVersion.integer <= resumeMarkerVersion;
        if (!readable)
            return ResumeBoundary(ResumeState.unreadable, null, 0);
    }

    const rawOpen = "open" in fields;
    if (rawOpen is null || (rawOpen.type != JSONType.true_ && rawOpen.type != JSONType.false_))
        return ResumeBoundary(ResumeState.unreadable, null, 0);

    auto boundary = ResumeBoundary(rawOpen.type == JSONType.true_
            ? ResumeState.open : ResumeState.closed, null, resumeMarkerVersion);
    if (auto rawRunId = "runId" in fields)
        if (rawRunId.type == JSONType.string && rawRunId.str.length <= maxResumeRunIdBytes)
            boundary.runId = rawRunId.str.idup;
    return boundary;
}

@("a resume marker decodes by the documented read table")
@safe unittest {
    import std.json : parseJSON;

    assert(decodeResumeBoundary(JSONValue.init) == resumeClosed(), "a null extra is closed");
    assert(decodeResumeBoundary(parseJSON(`{}`)) == resumeClosed(), "an absent key is closed");
    assert(decodeResumeBoundary(parseJSON(`{"resume":false}`)) == ResumeBoundary(
            ResumeState.unreadable, null, 0));
    assert(decodeResumeBoundary(parseJSON(`{"resume":{}}`)) == ResumeBoundary(
            ResumeState.unreadable, null, 0), "a missing open is not a bool");
    assert(decodeResumeBoundary(parseJSON(`{"resume":{"open":"yes"}}`)) == ResumeBoundary(
            ResumeState.unreadable, null, 0));
    assert(decodeResumeBoundary(parseJSON(`{"resume":{"open":true}}`)) == resumeOpen(""));
    assert(decodeResumeBoundary(
            parseJSON(`{"resume":{"open":true,"runId":"run-9"}}`)) == resumeOpen("run-9"));
    assert(decodeResumeBoundary(parseJSON(`{"resume":{"open":false}}`)) == resumeClosed());
    assert(decodeResumeBoundary(parseJSON(`{"resume":{"open":false,"runId":"run-9"}}`)) == ResumeBoundary(
            ResumeState.closed, "run-9", resumeMarkerVersion));
    assert(decodeResumeBoundary(parseJSON(`{"resume":{"v":1,"open":true}}`)) == resumeOpen(""));
    assert(decodeResumeBoundary(parseJSON(`{"resume":{"v":0,"open":true}}`)) == ResumeBoundary(
            ResumeState.unreadable, null, 0));
    assert(decodeResumeBoundary(parseJSON(`{"resume":{"v":2,"open":true}}`)) == ResumeBoundary(
            ResumeState.unreadable, null, 0), "a future schema is not guessed at");
    assert(decodeResumeBoundary(parseJSON(`{"resume":{"v":"1","open":true}}`)) == ResumeBoundary(
            ResumeState.unreadable, null, 0));
    assert(decodeResumeBoundary(parseJSON(`{"resume":{"v":1.5,"open":true}}`)) == ResumeBoundary(
            ResumeState.unreadable, null, 0), "a float version is not an integer");
    assert(decodeResumeBoundary(parseJSON(`{"resume":{"v":true,"open":true}}`)) == ResumeBoundary(
            ResumeState.unreadable, null, 0), "a bool version is not an integer");
    assert(decodeResumeBoundary(parseJSON(`{"resume":{"open":true,"runId":7}}`)) == resumeOpen(""));
    assert(decodeResumeBoundary(parseJSON(`{"title":"x","resume":{"open":true,"future":[1,2]}}`)) == resumeOpen(""),
            "unknown fields inside the marker are ignored");
    assert(decodeResumeBoundary(parseJSON(`{"resume":{"open":false}}`)) == decodeResumeBoundary(
            parseJSON(`{}`)), "absent equals open:false, so nothing is rewritten");
}

@("a resume marker round trips and drops an oversized run id")
@safe unittest {
    import std.json : parseJSON;

    static JSONValue asExtra(JSONValue marker) @safe {
        auto extra = JSONValue.emptyObject;
        extra["resume"] = marker;
        return extra;
    }

    const encoded = encodeResumeBoundary(resumeOpen("run-7-run"));
    assert(encoded["v"].integer == resumeMarkerVersion);
    assert(encoded["open"].type == JSONType.true_);
    assert(encoded["runId"].str == "run-7-run");
    assert(decodeResumeBoundary(asExtra(encoded)) == resumeOpen("run-7-run"));

    auto oversized = new char[maxResumeRunIdBytes + 44];
    oversized[] = 'r';
    const longId = oversized.idup;
    assert(resumeOpen(longId).runId.length == 0, "an oversized id is dropped on write");
    assert(resumeOpen(longId).state == ResumeState.open);
    const decodedLong = decodeResumeBoundary(
            parseJSON(`{"resume":{"open":true,"runId":"` ~ longId ~ `"}}`));
    assert(decodedLong.runId.length == 0 && decodedLong.isOpen, "and dropped on read");

    const handBuilt = encodeResumeBoundary(ResumeBoundary(ResumeState.open,
            longId, resumeMarkerVersion));
    assert(!("runId" in handBuilt), "the encoder caps the id as well, so its output stays readable");
    assert(handBuilt["open"].type == JSONType.true_);

    const defaultEncoded = encodeResumeBoundary(ResumeBoundary.init);
    assert(defaultEncoded["open"].type == JSONType.false_, "unknown never reaches the file");
    assert(decodeResumeBoundary(asExtra(defaultEncoded)) == resumeClosed());
    assert(resumeClosed().schemaVersion == resumeMarkerVersion);
}

struct PresentationOutcome {
    PresentationKind kind;
    string error;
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

/// System-wide halt, the same operation as the UI Stop control, differing only in that the pauser expects an ack carrying `sweepId`.
struct PauseTurn {
    string requestId;
    ulong sweepId;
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
