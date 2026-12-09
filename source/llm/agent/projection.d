/// Complete agent-owned view snapshots and revisioned live projection events.
/// One controller owns the live typed context so persisted history and in-flight output never duplicate each other.
module llm.agent.projection;

import std.algorithm : all, filter, map, startsWith;
import std.array : array, empty;
import std.conv : ConvException, to;
import std.json : JSONType, JSONValue, parseJSON;
import std.sumtype : match;

import llm.agent.attachment : AgentSnapshotBuilder, ownedSnapshot;
import llm.agent.protocol;
import llm.chat : Message, Role, ToolMessage, ToolResponse, VisionMessage;
import llm.types : IStreamCallback, ProcessResult, ServerStat, StreamMessage, StreamToolCall;
import llm.ui.typed : ToolFlags, TypedEmitContext, TypedTurnProjection, contentBlockId, durationMsOf,
    makeBlockData, queryBatchId, reasoningBlockId, responseBatchId, withResultPairs;
import llm.ui.types : TuiPhase, UiBlockData, UiBlockUpsert, UiRuntimeStatus,
    UiTurnData, UiTurnRemove, UiTurnUpsert;
import llm.utility : ToolResultPairs, summarizeToolCallArguments,
    summarizeToolCallBodies, summarizeToolResponse, unpackToolResultPairs;
import llmfun_tui;
import my.actor : WeakAddress;

struct AgentInitialState {
    JSONValue document;
    TypedTurnProjection projection;
    string[] inputHistory;
    string sessionId;
    AgentStats stats;
}

interface AgentProjectionSource {
    AgentInitialState initialStateSnapshot();
    long currentTurnId();
    ToolFlags projectionToolFlags();
}

struct AgentProjectionHostState {
    AgentLifecycleState lifecycle;
    string activeRunId;
}

interface AgentViewProjectionSink {
    void sendViewDelta(WeakAddress destination, AgentViewDelta delta);
}

final class AgentViewProjection : AgentSnapshotBuilder {
    private {
        AgentProjectionSource source;
        AgentProjectionHostState delegate() hostState;
        AgentViewProjectionSink sink;
        WeakAddress liveDestination;
        string liveAgentId;
        ulong liveAttachmentEpoch;
        bool liveEnabled;

        TypedEmitContext typedContext;
        TypedTurnProjection liveProjection;
        bool mergeLiveTurnWithSource;
        UiBlockData[] supplementalBlocks;
        ulong revision;
        ulong threadGeneration;
        ulong pipelineGeneration;
        ulong noticeCursor;
        ulong noticeSequence;
        string currentRunId;
        string currentTerminalId;
        UiRuntimeStatus liveRuntimeStatus;
        bool hasLiveRuntimeStatus;
        PipelineAssociation pipelineAssociation;
    }

    this(AgentProjectionSource source,
            AgentProjectionHostState delegate() hostState, AgentViewProjectionSink sink)
    in (source !is null)
    in (hostState !is null)
    in (sink !is null) {
        this.source = source;
        this.hostState = hostState;
        this.sink = sink;
        revision = 1;
        threadGeneration = 1;
        pipelineGeneration = 1;
    }

    override ulong projectionRevision() {
        return revision;
    }

    void rebaseRevision(ulong minimumRevision) {
        if (revision < minimumRevision)
            revision = minimumRevision;
    }

    override AgentViewSnapshot build(string agentId, ulong attachmentEpoch,
            string operationId, string snapshotId) {
        return ownedSnapshot(currentSnapshot(agentId, attachmentEpoch,
                operationId, snapshotId, revision));
    }

    bool liveDeltasEnabled() const @safe nothrow {
        return liveEnabled;
    }

    void enableLive(string agentId, ulong attachmentEpoch, WeakAddress destination)
    in (agentId.length != 0) {
        liveAgentId = agentId.idup;
        liveAttachmentEpoch = attachmentEpoch;
        liveDestination = destination;
        liveEnabled = true;
    }

    void disableLive() {
        liveEnabled = false;
        liveDestination = WeakAddress.init;
        liveAgentId = null;
        liveAttachmentEpoch = 0;
    }

    void activateRun() {
        setCurrentRun();
    }

    void beginQuery(string query) {
        setCurrentRun();
        mergeLiveTurnWithSource = false;
        typedContext = new TypedEmitContext;
        typedContext.turnId = source.currentTurnId();
        typedContext.toolFlags = source.projectionToolFlags();
        typedContext.messageCount = 0;
        liveProjection = TypedTurnProjection.init;
        emitTurn(UiTurnData(typedContext.turnId, TuiTurnState_Running, 0));
        emitBlock(makeBlockData(typedContext.turnId, "query", queryBatchId(typedContext.turnId),
                TuiBlockKind_Prose, TuiBlockStatus_None, 0, null, "user", query, 0));
    }

    void resumeTurn() {
        setCurrentRun();
        ensureTypedContext();
        emitTurn(UiTurnData(typedContext.turnId, TuiTurnState_Running, typedContext.messageCount));
    }

    void observeResult(ProcessResult result) {
        ensureTypedContext();
        auto context = typedContext;

        bool[string] stepCallIds;
        foreach (ref message; result.chat) {
            message.match!((ToolMessage value) {
                foreach (call; value.toolCalls.type == JSONType.array ? value.toolCalls.array : [
                    ])
                    stepCallIds[jsonStringAt(call, "id")] = true;
            }, (_) {});
        }
        ToolResponse[string] responsesById;
        foreach (ref message; result.chat) {
            message.match!((ToolResponse value) {
                if (value.toolCallId in stepCallIds)
                    responsesById[value.toolCallId] = value;
            }, (_) {});
        }

        bool finalAnswerSeen;
        string finalAnswerBatchId;
        string finalAnswerBody;
        long finalAnswerDuration;
        foreach (ref message; result.chat) {
            message.match!((Message value) {
                if (value.role != Role.assistant)
                    return;
                const batch = context.batchIndex++;
                const batchId = responseBatchId(context.turnId, batch);
                const duration = durationMsOf(value.processTime());
                if (!value.thinking.empty)
                    emitBlock(makeBlockData(context.turnId, reasoningBlockId(batch),
                        batchId, TuiBlockKind_Reasoning, TuiBlockStatus_None,
                        TuiBlockFlag_Collapsible, null, null, value.thinking, duration));
                emitBlock(makeBlockData(context.turnId, contentBlockId(batch), batchId,
                    TuiBlockKind_Prose, TuiBlockStatus_None, 0, null,
                    value.role.to!string, value.content, duration));
                ++context.messageCount;
            }, (ToolMessage value) {
                const batch = context.batchIndex++;
                const batchId = responseBatchId(context.turnId, batch);
                const duration = durationMsOf(value.processTime());
                if (!value.thinking.empty)
                    emitBlock(makeBlockData(context.turnId, reasoningBlockId(batch),
                        batchId, TuiBlockKind_Reasoning, TuiBlockStatus_None,
                        TuiBlockFlag_Collapsible, null, null, value.thinking, duration));
                const calls = summarizeToolCallBodies(value.toolCalls, 1000);
                const callsJson = value.toolCalls.type == JSONType.array ? value.toolCalls.array
                    : [];
                size_t index;
                foreach (call; callsJson) {
                    const callId = jsonStringAt(call, "id");
                    auto functionValue = "function" in call;
                    const name = functionValue !is null ? jsonStringAt(*functionValue, "name")
                        : null;
                    ++index;
                    if (callId.empty || name.empty)
                        continue;
                    string meta;
                    int status = TuiBlockStatus_Cancelled;
                    long callDuration;
                    ToolResultPairs pairs;
                    if (auto response = callId in responsesById) {
                        meta = summarizeToolResponse(*response, 1000);
                        status = response.success() ? TuiBlockStatus_Ok : TuiBlockStatus_Failed;
                        callDuration = durationMsOf(response.processTime());
                        pairs = unpackToolResultPairs(*response);
                    }
                    const 
                    body = index <= calls.length ? calls[index - 1] : null;
                    emitBlock(withResultPairs(makeBlockData(value.turnId != 0 ? value.turnId : context.turnId, callId,
                        batchId, TuiBlockKind_Tool, status,
                        context.toolFlags.of(name), name, meta, body, callDuration), pairs));
                    context.clearLiveCall(callId);
                }
                context.messageCount += cast(int) callsJson.length;
                if (value.isFinalAnswer()) {
                    finalAnswerSeen = true;
                    finalAnswerBatchId = batchId;
                    finalAnswerBody = value.getFinalAnswer();
                    finalAnswerDuration = durationMsOf(value.processTime());
                }
            }, (ToolResponse value) {
                ++context.messageCount;
                if (value.toolCallId in responsesById)
                    return;
                const batch = context.batchIndex++;
                emitBlock(withResultPairs(makeBlockData(value.turnId != 0 ? value.turnId
                    : context.turnId, value.toolCallId, responseBatchId(context.turnId,
                    batch), TuiBlockKind_Tool, value.success()
                    ? TuiBlockStatus_Ok : TuiBlockStatus_Failed, context.toolFlags.of(value.toolName), value.toolName,
                    summarizeToolResponse(value, 1000), null, durationMsOf(value.processTime())),
                    unpackToolResultPairs(value)));
                context.clearLiveCall(value.toolCallId);
            }, (VisionMessage value) {
                emitBlock(makeBlockData(context.turnId, "vision#" ~ to!string(++context.visionSeq),
                    queryBatchId(context.turnId), TuiBlockKind_Prose, TuiBlockStatus_None,
                    0, null, "user", value.content ~ " (with image)", 0));
            });
        }

        if (finalAnswerSeen) {
            emitBlock(makeBlockData(context.turnId, "answer", finalAnswerBatchId, TuiBlockKind_Answer,
                    TuiBlockStatus_None, 0, null, null, finalAnswerBody, finalAnswerDuration));
            context.closedByAnswer = true;
            emitTurn(UiTurnData(context.turnId, TuiTurnState_Done, context.messageCount));
        }
    }

    void closeRun(bool stopped, string runId, string terminalId) {
        currentRunId = runId.idup;
        currentTerminalId = terminalId.idup;
        auto context = typedContext;
        if (context is null) {
            ++revision;
            return;
        }
        if (stopped) {
            foreach (call; context.liveCalls)
                emitBlock(makeBlockData(call.turnId, call.id, call.batchId, TuiBlockKind_Tool,
                        TuiBlockStatus_Cancelled, context.toolFlags.of(call.title),
                        call.title, null, call.body, 0));
            context.liveCalls = null;
            emitTurn(UiTurnData(context.turnId, TuiTurnState_Interrupted, context.messageCount));
            return;
        }
        if (context.closedByAnswer) {
            ++revision;
            typedContext = null;
            liveProjection = TypedTurnProjection.init;
            return;
        }
        context.liveCalls = null;
        emitTurn(UiTurnData(context.turnId, TuiTurnState_Interrupted, context.messageCount));
    }

    void closeDisplayTurn(bool stopped) {
        auto context = typedContext;
        if (context is null) {
            ++revision;
            return;
        }
        context.liveCalls = null;
        emitTurn(UiTurnData(context.turnId, stopped ? TuiTurnState_Interrupted
                : TuiTurnState_Done, context.messageCount));
        typedContext = null;
        liveProjection = TypedTurnProjection.init;
    }

    void replaceCompressedHistory() {
        ++threadGeneration;
        resetLiveHistory();
        replaceCurrent();
    }

    void replaceAssignedState() {
        ++threadGeneration;
        ++pipelineGeneration;
        currentRunId = null;
        currentTerminalId = null;
        pipelineAssociation = PipelineAssociation.init;
        resetLiveHistory();
        replaceCurrent();
    }

    void clearThread() {
        ++threadGeneration;
        currentRunId = null;
        currentTerminalId = null;
        resetLiveHistory();
        replaceCurrent();
    }

    void clearPipeline() {
        ++pipelineGeneration;
        pipelineAssociation = PipelineAssociation.init;
        replaceCurrent();
    }

    void closePipeline(PipelineAssociation association) {
        pipelineAssociation = association;
        pipelineAssociation.lastDisplayId = pipelineAssociation.lastDisplayId.idup;
        ++pipelineGeneration;
        replaceCurrent();
    }

    bool finalRunBoundary(out string runId, out string terminalId) const {
        if (currentRunId.length == 0 || currentTerminalId.length == 0)
            return false;
        runId = currentRunId;
        terminalId = currentTerminalId;
        return true;
    }

    void removeTurn(long turnId) {
        liveProjection.turns = liveProjection.turns.filter!(turn => turn.id != turnId).array;
        liveProjection.blocks = liveProjection.blocks.filter!(block => block.turnId != turnId)
            .array;
        emitPayload(AgentViewDeltaPayload(UiTurnRemove(turnId)));
    }

    void publishNotice(string text) {
        ++noticeCursor;
        ++noticeSequence;
        const turnId = source.currentTurnId();
        auto block = makeBlockData(turnId, "notice#" ~ to!string(noticeSequence),
                queryBatchId(turnId), TuiBlockKind_Notice, TuiBlockStatus_None,
                0, null, null, text, 0);
        supplementalBlocks ~= ownedUiBlock(block);
        emitBlock(block, false);
    }

    void updateRuntimeStatus(AgentStats stats, TuiPhase phase, string detail = null) {
        liveRuntimeStatus = runtimeStatusFrom(stats, phase, detail);
        hasLiveRuntimeStatus = true;
        emitPayload(AgentViewDeltaPayload(liveRuntimeStatus));
    }

    IStreamCallback makeStreamCallback(long contextSize, string modelName) {
        return new AgentProjectionStreamCallback(this, contextSize, modelName);
    }

    private void streamMessageUpdate(StreamMessage message,
            StreamToolCall[] tools, ServerStat stats, long contextSize, string modelName) {
        AgentStats current;
        current.contextUsed = stats.context;
        current.contextMax = contextSize;
        current.compactAt = (contextSize * 9) / 10;
        current.tokensPerSecond = stats.predictedPerSecond;
        current.model = modelName;
        const phase = !tools.empty ? TuiPhase.tooling : message.content.empty
            ? TuiPhase.thinking : TuiPhase.writing;
        updateRuntimeStatus(current, phase, tools.empty ? null : tools[$ - 1].toolName);

        ensureTypedContext();
        auto context = typedContext;
        if (!message.reasoning.empty)
            emitBlock(makeBlockData(context.turnId, reasoningBlockId(context.batchIndex),
                    context.batchId, TuiBlockKind_Reasoning,
                    TuiBlockStatus_None, TuiBlockFlag_Collapsible, null,
                    null, message.reasoning, 0));
        emitBlock(makeBlockData(context.turnId, contentBlockId(context.batchIndex), context.batchId,
                TuiBlockKind_Prose, TuiBlockStatus_None, 0, null,
                context.role, message.content, 0));
        foreach (tool; tools.filter!(value => !value.id.empty)) {
            const body_ = summarizedCallBody(tool.arguments);
            emitBlock(makeBlockData(context.turnId, tool.id, context.batchId, TuiBlockKind_Tool,
                    TuiBlockStatus_Pending, context.toolFlags.of(tool.toolName),
                    tool.toolName, null, body_, 0));
            context.recordLiveCall(tool.id, tool.toolName, body_);
        }
    }

    private void streamMessageDone() {
        if (typedContext is null)
            return;
        auto context = typedContext;
        foreach (call; context.liveCalls)
            emitBlock(makeBlockData(call.turnId, call.id, call.batchId, TuiBlockKind_Tool,
                    TuiBlockStatus_Running, context.toolFlags.of(call.title),
                    call.title, null, call.body, 0));
    }

    private void setCurrentRun() {
        currentRunId = hostState().activeRunId.idup;
        currentTerminalId = null;
        hasLiveRuntimeStatus = false;
    }

    private void ensureTypedContext() {
        if (typedContext !is null)
            return;
        typedContext = new TypedEmitContext;
        typedContext.turnId = source.currentTurnId();
        typedContext.toolFlags = source.projectionToolFlags();
        mergeLiveTurnWithSource = true;
        auto current = source.initialStateSnapshot();
        foreach (turn; current.projection.turns) {
            if (turn.id == typedContext.turnId)
                typedContext.messageCount = turn.messageCount;
        }
        const batchPrefix = to!string(typedContext.turnId) ~ "#";
        foreach (block; current.projection.blocks) {
            if (block.turnId != typedContext.turnId)
                continue;
            typedContext.batchIndex = maxCounter(typedContext.batchIndex,
                    numericSuccessor(block.batchId, batchPrefix));
            typedContext.visionSeq = maxCounter(typedContext.visionSeq,
                    numericSuccessor(block.id, "vision#") - 1);
        }
        liveProjection = TypedTurnProjection.init;
    }

    private void resetLiveHistory() {
        typedContext = null;
        liveProjection = TypedTurnProjection.init;
        mergeLiveTurnWithSource = false;
        supplementalBlocks = null;
        noticeSequence = 0;
    }

    private UiRuntimeStatus runtimeStatusFrom(AgentStats stats, TuiPhase phase, string detail) @safe pure {
        UiRuntimeStatus status;
        status.phase = phase;
        status.detail = detail.idup;
        status.contextUsed = stats.contextUsed;
        status.contextMax = stats.contextMax;
        status.compactAt = stats.compactAt;
        status.tokensPerSecond = stats.tokensPerSecond;
        status.model = stats.model.idup;
        return status;
    }

    private AgentViewSnapshot currentSnapshot(string agentId, ulong attachmentEpoch,
            string operationId, string snapshotId, ulong snapshotRevision) {
        auto current = source.initialStateSnapshot();
        auto host = hostState();
        AgentViewSnapshot snapshot;
        snapshot.agentId = agentId.idup;
        snapshot.attachmentEpoch = attachmentEpoch;
        snapshot.operationId = operationId.idup;
        snapshot.snapshotId = snapshotId.idup;
        snapshot.projectionRevision = snapshotRevision;
        snapshot.turns = current.projection.turns;
        snapshot.blocks = current.projection.blocks;
        if (typedContext !is null) {
            const liveTurn = typedContext.turnId;
            if (!mergeLiveTurnWithSource) {
                snapshot.turns = snapshot.turns.filter!(turn => turn.id != liveTurn).array;
                snapshot.blocks = snapshot.blocks.filter!(block => block.turnId != liveTurn).array;
            }
            foreach (turn; liveProjection.turns) {
                bool replaced;
                foreach (index, existing; snapshot.turns) {
                    if (existing.id != turn.id)
                        continue;
                    snapshot.turns[index] = turn;
                    replaced = true;
                    break;
                }
                if (!replaced)
                    snapshot.turns ~= turn;
            }
            foreach (block; liveProjection.blocks) {
                bool replaced;
                foreach (index, existing; snapshot.blocks) {
                    if (existing.turnId != block.turnId || existing.id != block.id)
                        continue;
                    snapshot.blocks[index] = block;
                    replaced = true;
                    break;
                }
                if (!replaced)
                    snapshot.blocks ~= block;
            }
        }
        snapshot.blocks ~= supplementalBlocks;
        snapshot.inputHistory = current.inputHistory;
        snapshot.sessionId = current.sessionId;
        snapshot.threadResetGeneration = threadGeneration;
        snapshot.pipelineResetGeneration = pipelineGeneration;
        const running = host.lifecycle == AgentLifecycleState.running
            || host.lifecycle == AgentLifecycleState.stopping;
        snapshot.runtimeStatus = runtimeStatusFrom(current.stats, running
                ? TuiPhase.thinking : TuiPhase.idle, null);
        if (running && hasLiveRuntimeStatus) {
            snapshot.runtimeStatus = liveRuntimeStatus;
            snapshot.runtimeStatus.detail = snapshot.runtimeStatus.detail.idup;
            snapshot.runtimeStatus.model = snapshot.runtimeStatus.model.idup;
        }
        snapshot.currentRunId = currentRunId.idup;
        snapshot.currentTerminalId = currentTerminalId.idup;
        snapshot.ready = host.lifecycle == AgentLifecycleState.waiting;
        snapshot.noticeGeneration = noticeCursor;
        snapshot.pipeline = pipelineAssociation;
        snapshot.pipeline.lastDisplayId = snapshot.pipeline.lastDisplayId.idup;
        current = AgentInitialState.init;
        return snapshot;
    }

    private void replaceCurrent() {
        const nextRevision = ++revision;
        auto current = currentSnapshot(liveAgentId, liveAttachmentEpoch, null, null, nextRevision);
        AgentViewReplacement replacement;
        replacement.turns = current.turns;
        replacement.blocks = current.blocks;
        replacement.inputHistory = current.inputHistory;
        replacement.sessionId = current.sessionId;
        replacement.threadResetGeneration = current.threadResetGeneration;
        replacement.pipelineResetGeneration = current.pipelineResetGeneration;
        replacement.runtimeStatus = current.runtimeStatus;
        replacement.ready = current.ready;
        replacement.noticeGeneration = current.noticeGeneration;
        replacement.pipeline = current.pipeline;
        publishDelta(nextRevision, AgentViewDeltaPayload(replacement));
        current = AgentViewSnapshot.init;
    }

    private void emitTurn(UiTurnData turn) {
        foreach (index, existing; liveProjection.turns) {
            if (existing.id == turn.id) {
                liveProjection.turns[index] = turn;
                emitPayload(AgentViewDeltaPayload(UiTurnUpsert(turn)));
                return;
            }
        }
        liveProjection.turns ~= turn;
        emitPayload(AgentViewDeltaPayload(UiTurnUpsert(turn)));
    }

    private void emitBlock(UiBlockData block, bool retain = true) {
        if (retain) {
            auto owned = ownedUiBlock(block);
            foreach (index, existing; liveProjection.blocks) {
                if (existing.turnId == owned.turnId && existing.id == owned.id) {
                    liveProjection.blocks[index] = owned;
                    emitPayload(AgentViewDeltaPayload(UiBlockUpsert(block)));
                    return;
                }
            }
            liveProjection.blocks ~= owned;
        }
        emitPayload(AgentViewDeltaPayload(UiBlockUpsert(block)));
    }

    private void emitPayload(AgentViewDeltaPayload payload) {
        publishDelta(++revision, payload);
    }

    private void publishDelta(ulong deltaRevision, AgentViewDeltaPayload payload) {
        if (!liveEnabled)
            return;
        AgentViewDelta delta;
        delta.agentId = liveAgentId.idup;
        delta.attachmentEpoch = liveAttachmentEpoch;
        delta.projectionRevision = deltaRevision;
        delta.runId = currentRunId.idup;
        delta.terminalId = currentTerminalId.idup;
        delta.payload = payload;
        auto outgoing = ownedViewDelta(delta);
        scope (exit)
            outgoing = AgentViewDelta.init;
        sink.sendViewDelta(liveDestination, ownedViewDelta(outgoing));
        delta = AgentViewDelta.init;
    }
}

private int numericSuccessor(string text, string prefix) {
    if (!text.startsWith(prefix))
        return -1;
    const suffix = text[prefix.length .. $];
    if (suffix.empty || !suffix.all!(character => character >= '0' && character <= '9'))
        return -1;
    try
        return to!int(suffix) + 1;
    catch (ConvException)
        return -1;
}

private int maxCounter(int current, int candidate) @safe pure nothrow {
    return candidate > current ? candidate : current;
}

private final class AgentProjectionStreamCallback : IStreamCallback {
    private AgentViewProjection projection;
    private long contextSize;
    private string modelName;

    this(AgentViewProjection projection, long contextSize, string modelName) {
        this.projection = projection;
        this.contextSize = contextSize;
        this.modelName = modelName.idup;
    }

    override void messageUpdate(StreamMessage message, StreamToolCall[] tools, ServerStat stats) {
        projection.streamMessageUpdate(message, tools, stats, contextSize, modelName);
    }

    override void streamMessageDone() {
        projection.streamMessageDone();
    }

    override void setId(string id) {
    }

    override IStreamCallback clone() {
        return new AgentProjectionStreamCallback(projection, contextSize, modelName);
    }
}

AgentViewDelta ownedViewDelta(AgentViewDelta source) {
    source.agentId = source.agentId.idup;
    source.runId = source.runId.idup;
    source.terminalId = source.terminalId.idup;
    auto payload = source.payload;
    payload.match!((UiTurnUpsert value) {
        source.payload = AgentViewDeltaPayload(value);
    }, (UiBlockUpsert value) {
        value.block = ownedUiBlock(value.block);
        source.payload = AgentViewDeltaPayload(value);
    }, (UiTurnRemove value) { source.payload = AgentViewDeltaPayload(value); },
            (UiRuntimeStatus value) {
        value.detail = value.detail.idup;
        value.model = value.model.idup;
        source.payload = AgentViewDeltaPayload(value);
    }, (AgentViewReplacement value) {
        value.turns = value.turns.dup;
        value.blocks = value.blocks.map!(ownedUiBlock).array;
        value.inputHistory = value.inputHistory.map!(entry => entry.idup).array;
        value.sessionId = value.sessionId;
        value.runtimeStatus.detail = value.runtimeStatus.detail.idup;
        value.runtimeStatus.model = value.runtimeStatus.model.idup;
        value.pipeline.lastDisplayId = value.pipeline.lastDisplayId.idup;
        source.payload = AgentViewDeltaPayload(value);
    });
    return source;
}

private UiBlockData ownedUiBlock(UiBlockData source) {
    source.id = source.id.idup;
    source.batchId = source.batchId.idup;
    source.title = source.title.idup;
    source.meta = source.meta.idup;
    source.body = source.body.idup;
    source.resultKeys = source.resultKeys.map!(value => value.idup).array;
    source.resultValues = source.resultValues.map!(value => value.idup).array;
    source.resultRaw = source.resultRaw.idup;
    return source;
}

private string jsonStringAt(const JSONValue object, string key) {
    if (object.type != JSONType.object)
        return null;
    auto value = key in object;
    if (value is null || value.type != JSONType.string)
        return null;
    return value.str;
}

private string summarizedCallBody(string arguments) {
    try
        return summarizeToolCallArguments(parseJSON(arguments), 1000);
    catch (Exception)
        return truncatedCallBody(arguments);
}

private string truncatedCallBody(string payload) {
    if (payload.length <= 1000)
        return payload;
    size_t end = 1000;
    while (end > 0 && (payload[end] & 0xC0) == 0x80)
        --end;
    return payload[0 .. end] ~ "...";
}
