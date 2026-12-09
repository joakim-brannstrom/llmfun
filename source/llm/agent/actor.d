/// Execution-owner actor for main-agent resources and correlated resumable runs.
/// Thread-affine construction is deferred to the actor path and concrete services stay behind generic interfaces.
module llm.agent.actor;

import core.time : Duration;
import logger = std.logger;
import std.algorithm : among;
import std.conv : to;
import std.datetime : Clock;
import std.exception : collectException, ifThrown;
import std.json : JSONType, JSONValue;
import std.typecons : Nullable, nullable;

public import llm.agent.projection : AgentInitialState;

import llm.agent;
import llm.agent.attachment;
import llm.agent.pipeline_display;
import llm.agent.protocol;
import llm.agent.stats;
import llm.agent.telemetry : AgentTelemetry, AgentTelemetrySnapshot, SnapshotResendReason;
import llm.agent_md : agentMdSwitchMaySummarize, processAgentMd;
import llm.agent.projection : AgentProjectionHostState, AgentProjectionSource,
    AgentViewProjection, AgentViewProjectionSink;
import llm.agent.run_driver : AgentRunDriver;
import llm.agent.run_finalizer;
import llm.agent.session_controller;
import llm.agent.session_port;
import llm.agent.shutdown;
import llm.config : AgentsMdPrompt, LlmConfig, effectiveAgentsMd;
import llm.metric.monitor : ToolCallEvent;

// The one upward edge to the bus package. The agent actor **is** the participant endpoint and implements `BusEndpoint`, so it imports the contract and the batch type only - never `core`, `tools` or `client`.
import llm.msgbus.endpoint : BusEndpoint;
import llm.msgbus.types : BusBatch, BusCounters;
import llm.rag.access : OwnedRagAccess, RagAccess, RagAccessFactory;
import llm.rag.dialogue_index : DialogueIndex;
import llm.rag.dialogue_worker : CompletionGate, DiDrained;
import llm.rag.reasoning_index : ReasoningIndex;
import llm.summary_agent : SummaryAgent;
import llm.tool_call : ExecuteFuncResult;
import llm.tool_call.announcer : ToolRegistryAnnouncer;
import llm.tool_call.async_port : MsgbusControl;
import llm.types : ProcessResult;
import llm.ui.typed : ToolFlags, buildTypedTurns;
import llm.ui.types : TuiPhase;
import llm.utility : clearStopAgent, compressionResultToString, isStopAgentTriggered, stopAgent;

import my.actor : ActorRef, ExitMsg, WeakAddress, dynSend, monitor;
import my.actor.channel : dynDelayedSend;
import my.actor.system_msg : DownMsg;
import my.path : Path;

struct AgentBootstrap {
    string agentId;
    AgentSessionDescriptor initialSession;
    LlmConfig config;
    bool noCwdConfig;
    string agentsMdFile;
}

struct AgentBootstrapReady {
    string agentId;
    AgentLifecycleState state;
    SessionMetaSnapshot session;
    string error;
}

struct AgentBootstrapFailed {
    string agentId;
    AgentLifecycleState state;
    string error;
}

struct AgentActorStatus {
    AgentLifecycleState state;
    string activeRunId;
    string expectedContinuationId;
    bool continuationOutstanding;
    bool resumeAllowed;
    bool viewRecoveryRequired;
    bool dirty;
    /// The run has a tool batch open and waits for its answers: no terminal has been published and no next request has been built.
    bool turnSuspended;
}

interface AgentPresentation {
    void beginQuery(string query);
    void resumeTurn();
    void observeResult(ProcessResult result);
    void replaceCompressedHistory();
    void clearThread();
    void clearPipeline();
    void closeRun(bool stopped);
    void notice(string text);
    void afterRun();
}

interface AgentLocalResources : AgentProjectionSource {
    void loadAssignedSession(JSONValue document, string sessionId);
    void installProjection(AgentViewProjection projection);
    AgentInitialState initialStateSnapshot();
    AgentStats currentStats();
    SkillManifestSnapshot skillManifest(string agentId);
    void ingestRecentEvents(ToolCallEvent[] events);
    ModelSelectionSnapshot currentModelSelection(string agentId);
    ModelChangeOutcome changeModel(string selector, string agentId);
    void rebuildPrompt(bool forceRefresh);
    LlmConfig configurationSnapshot();
    JSONValue sessionDocument();
    long nextTurnId();
    void beginPipelineTurn();
    void appendQuery(string query);
    void beginRun();
    /// Reset the process-wide run facts so `!taskDone()` always describes the current turn.
    /// Called at run acceptance (before turn-start compression) and on session load. It must not
    /// throw, because a throwing acceptance would leave the actor inside `startTurn`'s catch with
    /// a half-accepted run.
    void resetRunFacts() nothrow;
    ProcessResult advance(out bool keepRunning, void delegate(ProcessResult) resultObserver);
    void observeResult(ProcessResult result);
    bool taskDone();

    /// Whether the last step left a tool batch open, i.e. the turn is suspended until the answers arrive.
    bool hasOpenBatch() const @safe nothrow;

    /// Hands one pending tool call's answer to the agent.
    /// Params:
    ///   callId = the model call id the answer belongs to.
    ///   result = the answer the callee returned for that call.
    /// Returns: true iff the answer filled the batch's last slot and wrote its pairs - the resume signal, and the only one. A stale or duplicated delivery returns false.
    bool toolResultArrived(ulong callId, ExecuteFuncResult result) @safe nothrow;

    /// Resolves every still-waiting call with the synthetic failure, so a turn whose callee died (or was stopped) completes instead of hanging.
    /// Params:
    ///   reason = the trace detail that names why the calls were abandoned.
    /// Returns: true iff it wrote the pairs.
    bool abandonPendingToolCalls(string reason) @safe nothrow;

    /// Installs the view-only "a tool call started" sink. The agent calls it once per dispatched call. Nothing of it reaches the transcript.
    void observeToolDispatch(void delegate(string name, string callId) nothrow sink) @safe nothrow;

    /// The participant-side bus control handle (`attach`, `pauseAck`, `clear`) the agent's tool context was given, or null when no bus is wired.
    /// The actor calls it from its own thread: `attach` at start, then the pause ack.
    MsgbusControl msgbusControl();

    /// Handles the bus's answer to the post-compression query by appending the rendered "what am I waiting for" block as a system message.
    /// Params:
    ///   text = the rendered block. Empty when nothing is open, and then nothing is appended.
    ///   sessionId = the session the query was fired under. An answer whose stamp does not name the session the resources currently run is dropped, so a session switch can never let a stale block into the new chat.
    void injectPendingRequests(string text, string sessionId);

    /// Publishes the bus counters the agent actor received: one `MetricMonitor` event per arrival, on the agent's thread.
    /// The monitor is agent-owned and not thread-safe, so the bus actor cannot hold it - this seam is the one path the counters take to the metric file.
    void publishBusCounters(BusCounters counters);
    SummaryAgent.CompressResult compressHistory(bool force, out bool attempted, out string notice);
    void clearHistory();
    void beginQueryProjection(string query);
    void resumeTurnProjection();
    void replaceCompressionProjection();
    void clearThreadProjection();
    void clearPipelineProjection();
    void closeRunProjection(bool stopped);
    void publishNotice(string text);
    void afterRun();
    /// Recompute the tool pool and the model-facing tools array from the live registry.
    void onToolRegistryChanged();
    bool beginShutdownDrain(WeakAddress replyTo, CompletionGate gate);
    void releaseForShutdown();
}

/// Standard agent-local ownership without exposing the Agent, model, monitor, prompt or indices to the host.
class StandardAgentLocalResources : AgentLocalResources {
    private {
        Agent agent;
        LlmConfig config;
        RagAccess ragAccess;
        DialogueIndex dialogueIndex;
        ReasoningIndex reasoningIndex;
        AgentRunDriver driver;
        void delegate(ProcessResult) resultObserver;
        SummaryAgent.ProgressCallback compressCallback;
        bool delegate() interrupt;
        AgentPresentation presentation;
        AgentViewProjection projection;
        string sessionId;
        bool zeroRuntimeStats;
        bool noCwdConfig;
        Path agentsMdFile;
    }

    bool agentMdRebuildPending;

    this(Agent agent, LlmConfig config, RagAccess ragAccess, void delegate(ProcessResult) resultObserver = null,
            SummaryAgent.ProgressCallback compressCallback = null,
            bool delegate() interrupt = null, DialogueIndex dialogueIndex = null,
            ReasoningIndex reasoningIndex = null, AgentPresentation presentation = null,
            bool noCwdConfig = false, Path agentsMdFile = Path.init)
    in (agent !is null) {
        this.agent = agent;
        this.config = config;
        this.ragAccess = ragAccess;
        this.dialogueIndex = dialogueIndex;
        this.reasoningIndex = reasoningIndex;
        this.resultObserver = resultObserver;
        this.compressCallback = compressCallback;
        if (interrupt is null) {
            this.interrupt = () => isStopAgentTriggered();
        } else {
            this.interrupt = interrupt;
        }
        this.presentation = presentation;
        this.noCwdConfig = noCwdConfig;
        this.agentsMdFile = agentsMdFile;
        driver = new AgentRunDriver(agent);
    }

    override void loadAssignedSession(JSONValue document, string sessionId) {
        this.sessionId = sessionId;
        agent.setCompressionCheckpointSessionId(sessionId);
        agent.chat.clear();
        agent.chat.load(document);
        agent.chat.resetResponseIndex();
        agent.syncContextFromChat();
        agent.toolContext().broker.activated = null;
        agent.onToolRegistryChanged();
        agent.seedBrokerFromChat();
        driver = new AgentRunDriver(agent);
        zeroRuntimeStats = false;
        resetRunFacts();
    }

    override void onToolRegistryChanged() {
        agent.onToolRegistryChanged();
    }

    override void installProjection(AgentViewProjection projection) {
        this.projection = projection;
        resetModelStream();
    }

    void resetModelStream() {
        if (projection !is null) {
            agent.setStreamUpdate(projection.makeStreamCallback(agent.modelContextSize,
                    config.activeModelDisplayName()));
        }
    }

    override long currentTurnId() {
        return agent.chat.currentTurnId();
    }

    override ToolFlags projectionToolFlags() {
        return ToolFlags((in string name) => config.isHiddenTool(name));
    }

    override AgentInitialState initialStateSnapshot() {
        import std.algorithm : map;
        import std.array : array;
        import std.json : parseJSON;

        auto persistedProjection = buildTypedTurns(agent.chat.getMessages(), projectionToolFlags());
        AgentInitialState result;
        result.document = parseJSON(agent.chat.toSaveJson().toString());
        result.projection.turns = persistedProjection.turns.dup;
        result.projection.blocks.length = persistedProjection.blocks.length;
        foreach (index, block; persistedProjection.blocks) {
            auto copy = block;
            copy.resultKeys = block.resultKeys.dup;
            copy.resultValues = block.resultValues.dup;
            result.projection.blocks[index] = copy;
        }
        result.inputHistory = agent.getUserQueries().map!(query => query.content).array;
        result.sessionId = sessionId;
        result.stats = currentStats();
        return result;
    }

    override AgentStats currentStats() {
        AgentStats stats;
        stats.contextUsed = zeroRuntimeStats ? 0 : agent.stat.context;
        stats.contextMax = agent.modelContextSize;
        stats.compactAt = (stats.contextMax * 9) / 10;
        stats.tokensPerSecond = zeroRuntimeStats ? 0.0 : agent.stat.predictedPerSecond;
        stats.model = config.activeModelDisplayName();
        return stats;
    }

    override void ingestRecentEvents(ToolCallEvent[] events) {
        if (agent.monitor is null)
            throw new Exception("main metric monitor is unavailable");
        agent.monitor.ingestRecentEvents(events);
    }

    override SkillManifestSnapshot skillManifest(string agentId) {
        auto manager = agent.toolContext().getSkillManager();
        return snapshotSkillManifest(agentId, manager is null ? null : manager.getManifest());
    }

    override ModelSelectionSnapshot currentModelSelection(string agentId) {
        ModelSelectionSnapshot selection;
        selection.agentId = agentId;
        selection.activeCodeModelIndex = config.activeCodeModelIndex;
        selection.model = config.activeModelDisplayName();
        return selection;
    }

    override ModelChangeOutcome changeModel(string selector, string agentId) {
        import std.string : strip;

        ModelChangeOutcome outcome;
        selector = selector.strip;
        if (config.codeModels.length == 0) {
            outcome.error = "no models are configured";
            return outcome;
        }

        outcome.oldModel = config.activeModelDisplayName();
        const index = ifThrown(selector.to!long, -1L);
        if (index >= 0) {
            if (index >= config.codeModels.length) {
                outcome.error = "Invalid model index '" ~ selector ~ "'. Valid indices: 0-" ~ (
                        config.codeModels.length - 1).to!string ~ ".";
                return outcome;
            }
            config.activeCodeModelIndex = index;
        } else {
            auto selectionError = selectLocalModelByName(selector);
            if (selectionError.length != 0) {
                outcome.error = "failed to switch model: " ~ selectionError;
                return outcome;
            }
        }

        auto selected = config.activeCodeModel();
        outcome.recomputingPrompt = agentMdSwitchMaySummarize(config, selected, agentsMdFile);
        agent.resetModel(selected);
        resetModelStream();
        rebuildPrompt(false);
        outcome.selection = currentModelSelection(agentId);
        return outcome;
    }

    private string selectLocalModelByName(string name) {
        import std.algorithm : filter, map;
        import std.conv : text;
        import std.string : toLower;

        if (name.length == 0)
            return "Model name cannot be empty";

        const lowerName = name.toLower;
        size_t matchCount;
        size_t matchIndex = size_t.max;
        foreach (index, model; config.codeModels) {
            if (model.display.toLower == lowerName) {
                ++matchCount;
                matchIndex = index;
            }
        }
        if (matchCount == 0) {
            return i"No model matches '$(name)'. Available models: $(
                    config.codeModels.map!(model => model.display))".text;
        }
        if (matchCount > 1) {
            return i"Ambiguous model name '$(name)'. Matches: $(config.codeModels
                    .filter!(model => model.display.toLower == lowerName)
                    .map!(model => model.display))".text;
        }
        config.activeCodeModelIndex = matchIndex;
        return null;
    }

    override void rebuildPrompt(bool forceRefresh) {
        auto activeModel = config.activeCodeModel();
        auto agentsMd = effectiveAgentsMd(config, activeModel);
        auto state = processAgentMd(config, noCwdConfig, ragAccess,
                forceRefresh, agentsMd, activeModel, agentsMdFile);
        auto manager = agent.toolContext().getSkillManager();
        agent.setSystemPrompt(config.getPrompt(skillManager: manager, promptName: config.agentPrompt,
                addSkills: true, agentsMd: AgentsMdPrompt(state.summary, state.ragTopic)));
    }

    override LlmConfig configurationSnapshot() {
        return config;
    }

    override JSONValue sessionDocument() {
        import std.json : parseJSON;

        return parseJSON(agent.chat.toSaveJson().toString());
    }

    override long nextTurnId() {
        return cast(long) agent.chat.nextTurnId();
    }

    override void beginPipelineTurn() {
        agent.chat.beginNewTurn();
    }

    override void appendQuery(string query) {
        agent.addUserQuery(query);
    }

    override void beginRun() {
        driver.beginRun();
    }

    override void resetRunFacts() nothrow {
        agent.taskDone_ = false;
        agent.taskDoneMessage_ = null;
    }

    override ProcessResult advance(out bool keepRunning, void delegate(ProcessResult) observer) {
        return driver.advance(keepRunning, observer, compressCallback, interrupt);
    }

    override void observeResult(ProcessResult result) {
        zeroRuntimeStats = false;
        if (presentation !is null)
            presentation.observeResult(result);
        if (resultObserver !is null)
            resultObserver(result);
    }

    override bool taskDone() {
        return agent.taskDone_;
    }

    override bool hasOpenBatch() const @safe nothrow {
        return agent.hasOpenBatch();
    }

    override bool toolResultArrived(ulong callId, ExecuteFuncResult result) @safe nothrow {
        return agent.addToolResult(callId, result);
    }

    override bool abandonPendingToolCalls(string reason) @safe nothrow {
        return agent.abortPending(reason);
    }

    override void observeToolDispatch(void delegate(string name, string callId) nothrow sink) @safe nothrow {
        agent.toolDispatched = sink;
    }

    override MsgbusControl msgbusControl() {
        auto context = agent is null ? null : agent.toolContext();
        return context is null ? null : context.msgbusControl();
    }

    override void injectPendingRequests(string text, string sessionId) {
        if (sessionId != this.sessionId)
            return; // the answer names the session the query was fired under; a
        // switch overtook it in flight, so the new chat gets nothing
        agent.injectPendingRequests(text);
    }

    override void publishBusCounters(BusCounters counters) {
        import llm.msgbus.metrics : publishBusMetrics;

        publishBusMetrics(counters, agent.monitor, agent.name);
    }

    override SummaryAgent.CompressResult compressHistory(bool force,
            out bool attempted, out string notice) {
        attempted = force || agent.needCompression;
        if (!attempted)
            return SummaryAgent.CompressResult.init;
        agent.setCompressionCheckpointSessionId(sessionId);
        const contextUsed = agent.stat.context;
        auto compressed = agent.compress(force: force, callback: compressCallback);
        notice = compressionResultToString(compressed.compressed, compressed.originalLength, compressed.newLength,
                compressed.keptXCount, compressed.keptXTokens, contextUsed,
                compressed.newContextSize);
        return compressed;
    }

    override void clearHistory() {
        agent.clearHistory();
        zeroRuntimeStats = true;
    }

    override void beginQueryProjection(string query) {
        if (presentation !is null)
            presentation.beginQuery(query);
    }

    override void resumeTurnProjection() {
        if (presentation !is null)
            presentation.resumeTurn();
    }

    override void replaceCompressionProjection() {
        if (presentation !is null)
            presentation.replaceCompressedHistory();
    }

    override void clearThreadProjection() {
        if (presentation !is null)
            presentation.clearThread();
    }

    override void clearPipelineProjection() {
        if (presentation !is null)
            presentation.clearPipeline();
    }

    override void closeRunProjection(bool stopped) {
        if (presentation !is null)
            presentation.closeRun(stopped);
    }

    override void publishNotice(string text) {
        if (presentation !is null)
            presentation.notice(text);
    }

    override void afterRun() {
        if (agentMdRebuildPending) {
            agentMdRebuildPending = false;
            rebuildPrompt(false);
        }
        if (presentation !is null)
            presentation.afterRun();
    }

    override bool beginShutdownDrain(WeakAddress replyTo, CompletionGate gate) {
        if (dialogueIndex is null)
            return false;
        dialogueIndex.beginDispose(replyTo, gate);
        return true;
    }

    override void releaseForShutdown() {
        if (agent !is null) {
            auto context = agent.toolContext();
            if (context !is null) {
                context.setDialogueIndex(null);
                context.setReasoningIndex(null);
            }
            agent.monitor = null;
            agent.toolCtx = null;
        }
        agent = null;
        config = LlmConfig.init;
        ragAccess = null;
        dialogueIndex = null;
        reasoningIndex = null;
        driver = null;
        resultObserver = null;
        compressCallback = null;
        interrupt = null;
        presentation = null;
        projection = null;
        sessionId = null;
        agentsMdFile = Path.init;
        agentMdRebuildPending = false;
    }
}

interface AgentResourceFactory {
    RagAccessFactory ragAccessFactory();
    LlmConfig copyConfigOnAgentThread(LlmConfig source);
    AgentLocalResources createOnAgentThread(AgentBootstrap bootstrap,
            RagAccess ragAccess, WeakAddress agentAddress);
}

private final class ActorViewSink : AgentViewSink, AgentViewProjectionSink {
    private AgentActor actor;

    this(AgentActor actor) {
        this.actor = actor;
    }

    override void sendSnapshot(WeakAddress destination, AgentViewSnapshot snapshot) {
        dynSend(destination, "snapshotOffer", snapshot);
    }

    override void sendLifecycleControl(WeakAddress destination, LifecycleControl control) {
        dynSend(destination, "lifecycleControl", control);
    }

    override void sendViewDelta(WeakAddress destination, AgentViewDelta delta) {
        dynSend(destination, "viewDelta", delta);
    }

    override void attachmentAccepted(string requestId) {
        actor.attachmentDidAttach(requestId);
    }

    override void attachmentUnavailable(AttachmentUnavailable outcome) {
        actor.publishAttachmentUnavailable(outcome);
    }

    override void sessionSwitchFinalized(SessionSwitchFinalization outcome) {
        actor.publishSessionSwitchFinalization(outcome);
    }
}

private final class ActorPipelineDisplayHost : AgentPipelineDisplayHost, AgentPipelineMetricHost {
    private AgentActor actor;

    this(AgentActor actor) {
        this.actor = actor;
    }

    override void allocateDisplayTurn() {
        actor.localResources.beginPipelineTurn();
    }

    override AgentStats displayStats() {
        return actor.localResources.currentStats();
    }

    override LlmConfig displayConfiguration() {
        return actor.localResources.configurationSnapshot();
    }

    override LlmConfig copyDisplayConfiguration(LlmConfig source) {
        return actor.resourceFactory.copyConfigOnAgentThread(source);
    }

    override void publishDisplayGrant(PipelineDisplayGrant grant) {
        if (actor.pipelineReplies !is null) {
            actor.pipelineReplies.pipelineGrant(grant);
            return;
        }
        if (actor.supervisor.empty)
            throw new Exception("pipeline display grant host is unavailable");
        dynSend(actor.supervisor, "pipelineDisplayGrant", grant);
    }

    override void publishDisplayResult(CommandResult result) {
        actor.sendPipelineDisplayResult(result);
    }

    override void publishDisplayUnavailable(AttachmentUnavailable outcome) {
        actor.publishAttachmentUnavailable(outcome);
    }

    override void ingestPipelineEvents(ToolCallEvent[] events) {
        actor.localResources.ingestRecentEvents(events);
    }

    override void displayFinished() {
        actor.pipelineDisplayFinished();
    }
}

private final class ActorViewAckScheduler : ViewAckScheduler {
    private WeakAddress target;
    private AgentAttachment attachment;
    AgentPipelineDisplay pipelineDisplay;

    this(WeakAddress target) {
        this.target = target;
    }

    override void schedule(string operationId, string snapshotId, Duration timeoutDelay) {
        auto timeout = attachment.timeoutFor(operationId, snapshotId);
        if (timeout.operationId.length == 0 && pipelineDisplay !is null)
            timeout = pipelineDisplay.timeoutFor(operationId, snapshotId);
        if (timeout.operationId.length == 0)
            throw new Exception("ack timer does not identify a current view control");
        dynDelayedSend(target, Clock.currTime + timeoutDelay, "viewAckTimeout", timeout);
    }

    override void cancel(string operationId) {
        // Delayed messages are invalidated by operation, snapshot and attempt identity.
    }
}

private final class ActorFinalizationPort : RunFinalizationPort {
    private AgentActor actor;

    this(AgentActor actor) {
        this.actor = actor;
    }

    override PersistenceOutcome commitClosedRun() {
        return actor.commitActiveSession(actor.resumeMarker(actor.turnStillOpen()));
    }

    override bool durableResumeAllowed() {
        return actor.durableResumeAllowed();
    }

    override PresentationOutcome closeFinalView(TurnTerminal terminal) {
        PresentationOutcome outcome;
        const stopped = terminal.execution.kind == ExecutionKind.stopped;
        try
            actor.projection.closeRun(stopped, terminal.runId, terminal.terminalId);
        catch (Exception e)
            appendPresentationError(outcome, e.msg);
        try
            actor.localResources.closeRunProjection(stopped);
        catch (Exception e)
            appendPresentationError(outcome, e.msg);
        if (actor.lastResultAvailable
                && actor.advanceResult.status == ProcessResult.Status.agentStuckInLoop) {
            const notice = agentStuckInLoopNotice();
            try
                actor.projection.publishNotice(notice);
            catch (Exception e)
                appendPresentationError(outcome, e.msg);
            try
                actor.localResources.publishNotice(notice);
            catch (Exception e)
                appendPresentationError(outcome, e.msg);
        }
        try {
            auto stats = actor.localResources.currentStats();
            actor.projection.updateRuntimeStatus(stats, TuiPhase.idle);
        } catch (Exception e)
            appendPresentationError(outcome, e.msg, "runtime status");
        try
            actor.localResources.afterRun();
        catch (Exception e)
            appendPresentationError(outcome, e.msg, "afterRun");
        if (actor.attachment !is null) {
            auto lifecycle = actor.attachment.closeRun(terminal.runId, terminal.terminalId);
            if (lifecycle.synchronousFailure)
                appendPresentationError(outcome, lifecycle.error);
        }
        return outcome;
    }

    private static void appendPresentationError(ref PresentationOutcome outcome,
            string error, string stage = null) {
        outcome.kind = PresentationKind.recoveryRequired;
        if (outcome.error.length != 0)
            outcome.error ~= "; ";
        if (stage.length != 0)
            outcome.error ~= stage ~ ": ";
        outcome.error ~= error;
    }

    override AgentStats finalStats() {
        return actor.localResources.currentStats();
    }

    override SessionMetaSnapshot finalSession() {
        return actor.sessions.snapshot();
    }

    override void publishFinalStats(AgentStats stats) {
        actor.publishFinalRunStats(stats);
    }

    override void publishTurnTerminal(TurnTerminal terminal) {
        actor.publishTerminal(terminal);
    }
}

private final class ActorShutdownHost : AgentShutdownHost {
    private AgentActor actor;

    this(AgentActor actor) {
        this.actor = actor;
    }

    override PersistenceOutcome commitForShutdown() {
        actor.telemetryOrCreate().beginDrain();
        return actor.commitActiveSession();
    }

    override bool beginIndexDrain(WeakAddress replyTo, CompletionGate gate) {
        return actor.localResources is null
            ? false : actor.localResources.beginShutdownDrain(replyTo, gate);
    }

    override void scheduleDrainTimeout(AgentShutdownTimeout timeout, Duration delay) {
        dynDelayedSend(actor.self.address, Clock.currTime + delay, "agentShutdownTimeout", timeout);
    }

    override void releaseForShutdown() {
        scope (exit) {
            actor.localResources = null;
            actor.sessions = null;
            actor.attachment = null;
            actor.projection = null;
            actor.pipelineDisplay = null;
            actor.viewSink = null;
            actor.statsPublisher = null;
            actor.pipelineReplies = null;
            actor.hasDeferredPipelineAttachment = false;
            actor.deferredPipelineAttachment = AttachView.init;
        }
        if (actor.localResources !is null)
            actor.localResources.releaseForShutdown();
    }

    override string closeRagForShutdown() {
        return actor.closeOwnedRag();
    }

    override void publishAgentStopped(AgentStopped stopped) {
        auto telemetry = actor.telemetryOrCreate();
        telemetry.recordDrain(stopped.drainOutcome.kind);
        if (actor.supervisor.empty) {
            telemetry.recordAgentStopped(false);
            throw new Exception("shutdown result host is unavailable");
        }
        try
            dynSend(actor.supervisor, "agentStopped", stopped);
        catch (Exception e) {
            telemetry.recordAgentStopped(false);
            throw e;
        }
        telemetry.recordAgentStopped(true);
        actor.publishTelemetrySummary();
    }

    override void terminateAfterShutdown() {
        actor.state = AgentLifecycleState.stopped;
        actor.self.forceShutdown();
    }
}

private enum AdvancePhase {
    beforeResult,
    observer,
    decision
}

/// Why a pending tool call was resolved without an answer. Trace-only: the model always sees `Agent.neverFinishedToolCall`, whatever happened here.
private enum calleeDiedReason = "the message bus is gone";
private enum stoppedToolCallReason = "the turn was stopped";

/// The agent actor is the participant's endpoint itself: `busDeliver`, `busPause` and `busResume` arrive in its own mailbox, so it implements the bus's delivery contract directly - no intermediary actor exists.
class AgentActor : BusEndpoint {
    private {
        AgentResourceFactory resourceFactory;
        AgentSessionPort sessionPort;
        AgentBootstrap bootstrap;
        WeakAddress supervisor;
        ActorRef self;
        OwnedRagAccess ownedRag;
        AgentLocalResources localResources;
        AgentSessionController sessions;
        RunFinalizer runFinalizer;
        RunFinalizationPort finalizationPort;
        AgentShutdownController shutdownController;
        AgentAttachment attachment;
        AgentViewProjection projection;
        ActorViewSink viewSink;
        AgentStatsPublisher statsPublisher;
        AgentTelemetry telemetry;
        SkillManifestSnapshot publishedSkillManifest;
        bool hasSkillManifest;
        ModelSelectionSnapshot publishedModelSelection;
        bool hasModelSelection;
        AgentPipelineDisplay pipelineDisplay;
        AttachView deferredPipelineAttachment;
        PipelineControlReplyPort pipelineReplies;
        bool hasDeferredPipelineAttachment;
        bool pipelineRestorationPending;
        bool pipelineDisplayActive;
        bool continuationSent;
        AgentLifecycleState state = AgentLifecycleState.construction;
        string activeRunId;
        /// Run being closed, captured before `closeCurrentRun` clears `activeRunId`.
        /// Only names the closed marker, and nothing decides on it.
        string closingRunId;
        string expectedContinuationId;
        /// Run IDs are unique per incarnation, and lifetime continuation IDs prevent ABA even on invalid run-ID reuse.
        ulong continuationSequence;
        bool continuationOutstanding;
        bool drainAfterAdvance;
        bool advanceInProgress;
        AdvancePhase advancePhase;
        ProcessResult advanceResult;
        bool lastResultAvailable;
        bool resumeAllowed;
        bool viewRecoveryRequired;
        /// The run has a tool batch open and waits for its answers: no turn terminal is published, user input stays queued and no next request is built until the delivery that fills the last slot resumes the turn.
        bool turnSuspended;
        /// The pause delivery hold: `pauseTurn` sets it and no new run starts while it is set. `busResume` clears it.
        bool paused;
        /// The sweep a run stopped by a pause still owes an ack for. The ack is sent when that run has actually stopped (`finishRun`), not on arrival.
        bool pauseAckOwed;
        ulong pauseSweepId;
        /// A run a pause accepted a stop for (it was running, or already stopping when the sweep arrived).
        /// Its terminal is never resumable through `ResumeTurn` - a resume starts a fresh turn over the queued work - and the latch outlives a `busResume` that lands before the run has finished stopping, which `paused` alone would not.
        bool pauseStoppedRun;
        /// The async callee this agent monitors - the bus, learned from the shell's `observeAsyncCallee` message (queued after the spawn, so it is processed after the attach).
        /// Empty until then. v1 has no other async callee, so a set of monitored callees with per-call attribution is deliberately not built.
        WeakAddress asyncCallee;
        /// Set once `self` holds this actor's own handle.
        bool spawned;
        /// The last batch the bus delivered (v1: recorded and dropped - nothing is answered). Read back by the smoke test.
        BusBatch lastBusBatch_;
    }

    this(AgentResourceFactory resources, AgentSessionPort sessions, AgentBootstrap bootstrap, WeakAddress supervisor,
            PipelineControlReplyPort pipelineReplies = null, AgentTelemetry telemetry = null)
    in (resources !is null)
    in (sessions !is null) {
        resourceFactory = resources;
        sessionPort = sessions;
        this.bootstrap = bootstrap;
        this.supervisor = supervisor;
        this.pipelineReplies = pipelineReplies;
        this.telemetry = telemetry;
    }

    // Message handlers are `nothrow`: this actor ends when the shell asks it
    // to, never because a handler met an Exception. An `Error` still ends the
    // thread - it is not an exception and nothing here catches it. A handler
    // body therefore stays an ordinary method that may throw, and the boundary
    // around it converts the failure into the typed result the protocol
    // already carries for that exchange. No conversion swallows: the failure
    // reaches the host as a `CommandResult`, an `ActiveSessionChanged`, an
    // `AttachmentUnavailable`, a `PipelineMetricResult` or the run's
    // `ProcessResult`, and the line stays in the log.

    /// Diagnostics for a handler failure. The logger is the only thing here
    /// that can throw, so whatever it raises is collected.
    private void logDispatchFailure(string handler, string detail) nothrow {
        logger.errorf("agent %s %s failed: %s", bootstrap.agentId, handler,
                detail).collectException;
    }

    /// Answer a correlated command with the protocol's refusal.
    private void refuseDispatch(string handler, string requestId, string detail) nothrow {
        if (requestId.length == 0) {
            logDispatchFailure(handler, detail);
            return;
        }
        sendCommandResult(CommandResult(requestId, CommandResultKind.rejected,
                handler ~ ": " ~ detail));
    }

    /// Answer a pipeline-display command on the port the pipeline reads.
    private void refusePipelineDispatch(string handler, string requestId, string detail) nothrow {
        if (requestId.length == 0) {
            logDispatchFailure(handler, detail);
            return;
        }
        sendPipelineDisplayResult(CommandResult(requestId,
                CommandResultKind.rejected, handler ~ ": " ~ detail));
    }

    /// Answer a successor activation or recovery: the session host correlates
    /// it on the delete `operationId` and additionally requires the inner
    /// result to carry the activation/recovery `requestId`, which is a
    /// different value (`<operationId>-activate`). `newActiveId` stays empty -
    /// the assignment did not change - and the real error is what the host
    /// reports.
    private void refuseActivation(string handler, string operationId,
            string requestId, string expectedActiveId, string detail) nothrow {
        logDispatchFailure(handler, detail);
        ActiveSessionChanged changed;
        changed.operationId = operationId;
        changed.oldActiveId = expectedActiveId;
        changed.result = CommandResult(requestId, CommandResultKind.failed, handler ~ ": " ~ detail);
        changed.session = snapshotOrEmpty(handler);
        publishActiveSessionChanged(changed);
    }

    /// Answer active metadata: the host correlates on the request id and
    /// requires the identity to be unchanged, so an unchanged `oldActiveId`
    /// and `newActiveId` are what carries the failure instead of masking it as
    /// a different session.
    private void refuseMetadata(string handler, string requestId, string detail) nothrow {
        logDispatchFailure(handler, detail);
        auto current = snapshotOrEmpty(handler);
        ActiveSessionChanged changed;
        changed.operationId = requestId;
        changed.oldActiveId = current.descriptor.sessionId;
        changed.newActiveId = current.descriptor.sessionId;
        changed.result = CommandResult(requestId, CommandResultKind.failed, handler ~ ": " ~ detail);
        changed.session = current;
        publishActiveSessionChanged(changed);
    }

    /// Answer a session assignment: the host correlates on the request id, and
    /// an empty `newActiveId` is how it tells "not activated" from "activated".
    private void refuseAssignment(string handler, string requestId, string detail) nothrow {
        logDispatchFailure(handler, detail);
        auto current = snapshotOrEmpty(handler);
        publishActiveSessionChanged(requestId, current.descriptor.sessionId,
                null, current, CommandResultKind.failed, handler ~ ": " ~ detail);
    }

    /// The session snapshot a failure reply carries. An unusable controller
    /// reports an empty one rather than hiding the failure behind it.
    private SessionMetaSnapshot snapshotOrEmpty(string handler) nothrow {
        try
            return sessions is null ? SessionMetaSnapshot.init : sessions.snapshot();
        catch (Exception e) {
            logDispatchFailure(handler, "session snapshot unavailable: " ~ e.msg);
            return SessionMetaSnapshot.init;
        }
    }

    /// Tell the supervisor the view can no longer be trusted, so it asks for a
    /// recovery instead of believing an ack that never landed.
    private void refuseAttachment(string handler, AttachmentUnavailable unavailable, string detail) nothrow {
        logDispatchFailure(handler, detail);
        unavailable.error = handler ~ ": " ~ detail;
        try
            publishAttachmentUnavailable(unavailable);
        catch (Exception e)
            logDispatchFailure(handler, "attachment failure publication failed: " ~ e.msg);
    }

    /// Reject a fence the display could not apply: the pipeline must not read
    /// an unapplied fence as satisfied.
    private void refuseLaneFence(string handler, LaneFenceAck ack, string detail) nothrow {
        logDispatchFailure(handler, detail);
        if (pipelineReplies is null) {
            logDispatchFailure(handler, "a rejected fence has no pipeline host");
            return;
        }
        auto rejected = ack;
        rejected.accepted = false;
        rejected.error = handler ~ ": " ~ detail;
        try
            pipelineReplies.pipelineFenceAck(rejected);
        catch (Exception e)
            logDispatchFailure(handler, "fence reply failed: " ~ e.msg);
    }

    /// Reject a metric delta the display could not ingest.
    private void refuseMetricDelta(string handler, string deltaId, string detail) nothrow {
        logDispatchFailure(handler, detail);
        PipelineMetricResult result;
        result.deltaId = deltaId;
        result.error = handler ~ ": " ~ detail;
        try {
            if (pipelineReplies !is null)
                pipelineReplies.pipelineMetricResult(result);
            else if (!supervisor.empty)
                dynSend(supervisor, "pipelineMetricResult", result);
        } catch (Exception e)
            logDispatchFailure(handler, "metric result publication failed: " ~ e.msg);
    }

    /// End the active run with a typed failure instead of dying mid-turn.
    /// Without an active run there is no terminal to end, so the failure is
    /// answered on the command port the request came from, if it had one.
    private void refuseRunStep(string handler, string detail, string requestId = null) nothrow {
        logDispatchFailure(handler, detail);
        if (activeRunId.length == 0) {
            refuseDispatch(handler, requestId, detail);
            return;
        }
        try
            failAdvance(handler ~ ": " ~ detail);
        catch (Exception e)
            logDispatchFailure(handler, "run failure publication failed: " ~ e.msg);
    }

    /// A control notification that could not be applied leaves its graceful
    /// path wedged, so the agent ends here. The supervisor's missing
    /// `AgentStopped` accounting is the honest record of that outcome.
    private void abortDispatch(string handler, string detail) nothrow {
        logDispatchFailure(handler, detail);
        notifyPipelineAgentDied(handler ~ ": " ~ detail);
        if (spawned)
            self.forceShutdown();
    }

    void onSpawn(ActorRef self) nothrow {
        // Register before the agent is built: a notice queued during onSpawn
        // is handled after it returns, when the agent exists.
        notifyAnnouncer(self, "register");
        try
            handleSpawn(self);
        catch (Exception e)
            failBootstrap("agent spawn failed: " ~ e.msg);
    }

    private void handleSpawn(ActorRef self) {
        captureSelf(self);
        start();
    }

    /// Send one announcer message ("register" / "unregister") for this actor.
    /// The announcer is looked up on the System at call time: a missing System
    /// or announcer is a quiet no-op, a failed lookup or send is logged and
    /// never thrown.
    private void notifyAnnouncer(ActorRef self, string method) nothrow {
        try {
            auto sys = self.homeSystem();
            if (sys is null)
                return;
            auto announcer = sys.lookup(ToolRegistryAnnouncer.registryKey);
            if (!announcer.empty)
                dynSend(announcer, method, self.address());
        } catch (Exception e)
            logger.errorf("agent %s announcer %s failed: %s",
                    bootstrap.agentId, method, e.msg).collectException;
    }

    void start() nothrow {
        try
            handleStart();
        catch (Exception e)
            failBootstrap("agent start failed: " ~ e.msg);
    }

    private void handleStart() {
        if (state != AgentLifecycleState.construction) {
            logger.tracef("agent %s ignored start in state %s", bootstrap.agentId, state);
            return;
        }
        state = AgentLifecycleState.loading;
        try {
            auto ragFactory = resourceFactory.ragAccessFactory();
            if (ragFactory is null)
                throw new Exception("Agent RAG factory is unavailable");
            ownedRag = ragFactory.open();
            if (ownedRag is null)
                throw new Exception("Agent RAG construction failed");

            auto resourceBootstrap = bootstrap;
            resourceBootstrap.config = resourceFactory.copyConfigOnAgentThread(bootstrap.config);
            localResources = resourceFactory.createOnAgentThread(resourceBootstrap,
                    ownedRag, self.address);
            resourceBootstrap = AgentBootstrap.init;
            if (localResources is null)
                throw new Exception("Agent resource construction failed");

            // The agent actor attaches itself here. `handleStart` is reached from `onSpawn`, so the endpoint is set before any later message (a turn, a tool call, a `busDeliver`) can be dispatched.
            if (auto control = localResources.msgbusControl())
                control.attach(self.address);

            // The started tool is a view-only fact: its pair only reaches the transcript when the batch completes, so the actor is what the UI hears it from.
            localResources.observeToolDispatch(&notifyToolStarted);

            sessions = new AgentSessionController(sessionPort);
            string recoveryNotice;
            auto loaded = sessions.stage(bootstrap.initialSession);
            if (loaded.ok()) {
                try {
                    localResources.loadAssignedSession(loaded.document,
                            loaded.meta.descriptor.sessionId);
                    sessions.activateStaged();
                    restoreResumeMarker();
                } catch (Exception e) {
                    telemetryOrCreate().recordLoadFailure();
                    recoveryNotice = recoverInitialSession(e.msg);
                }
            } else {
                telemetryOrCreate().recordLoadFailure();
                recoveryNotice = recoverInitialSession(loaded.error);
            }
            loaded.document = JSONValue.init;
            projection = new AgentViewProjection(localResources, &projectionHostState, viewSink);
            localResources.installProjection(projection);
            if (attachment is null) {
                auto scheduler = new ActorViewAckScheduler(self.address);
                attachment = new AgentAttachment(projection, viewSink,
                        scheduler, &resumeDueContinuation, telemetryOrCreate());
                scheduler.attachment = attachment;
            }
            auto pipelineScheduler = new ActorViewAckScheduler(self.address);
            pipelineScheduler.attachment = attachment;
            pipelineDisplay = new AgentPipelineDisplay(projection, localResources, &projectionHostState,
                    viewSink, viewSink, pipelineScheduler, new ActorPipelineDisplayHost(this));
            pipelineScheduler.pipelineDisplay = pipelineDisplay;
            bootstrap.config = LlmConfig.init;
            state = sessions.sessionBlocked ? AgentLifecycleState.blocked
                : AgentLifecycleState.waiting;
            synchronizeAgentMetadata(true);
            publishRunStats();
            if (recoveryNotice.length != 0) {
                try
                    projection.publishNotice(recoveryNotice);
                catch (Exception e)
                    logger.errorf("agent %s recovery view notice failed: %s",
                            bootstrap.agentId, e.msg).collectException;
                try
                    localResources.publishNotice(recoveryNotice);
                catch (Exception e)
                    logger.errorf("agent %s recovery notice failed: %s",
                            bootstrap.agentId, e.msg).collectException;
            }
            publishReady();
        } catch (Exception e) {
            failBootstrap(e.msg);
        }
    }

    private string recoverInitialSession(string originalError) {
        telemetryOrCreate().recordQuarantineFailure();
        sessions.block(bootstrap.initialSession, "session could not be loaded: " ~ originalError);
        auto fresh = sessions.stageFresh(bootstrap.initialSession);
        if (!fresh.ok()) {
            sessions.block(bootstrap.initialSession,
                    "session could not be loaded: " ~ originalError
                    ~ "; fresh recovery failed: " ~ fresh.error);
            return null;
        }
        try {
            localResources.loadAssignedSession(fresh.document, fresh.meta.descriptor.sessionId);
            sessions.activateStaged();
            return "The selected session could not be loaded (" ~ originalError
                ~ "). Opened fresh session '" ~ shortSessionId(
                        fresh.meta.descriptor.sessionId) ~ "' without modifying the original file.";
        } catch (Exception e) {
            sessions.block(bootstrap.initialSession, "fresh session activation failed: " ~ e.msg);
            return null;
        }
    }

    /// Tool-registry change notice from the System's `ToolRegistryAnnouncer`:
    /// recompute the tool pool and the model-facing tools array from the live
    /// registry. Harmless when no agent exists (not yet built or already gone): a no-op.
    void toolRegistryChanged() nothrow {
        if (localResources is null) {
            logger.tracef("agent %s tool registry changed without local resources",
                    bootstrap.agentId).collectException;
            return;
        }
        try
            localResources.onToolRegistryChanged();
        catch (Exception e)
            logger.errorf("agent %s tool registry change failed: %s",
                    bootstrap.agentId, e.msg).collectException;
    }

    void attachView(AttachView command) nothrow {
        try
            handleAttachView(command);
        catch (Exception e)
            refuseDispatch("attachView", command.requestId, e.msg);
    }

    private void handleAttachView(AttachView command) {
        const attachable = state == AgentLifecycleState.waiting || state == AgentLifecycleState.running
            || state == AgentLifecycleState.stopping || state == AgentLifecycleState.blocked;
        if (attachment is null || localResources is null || !attachable || shutdownRequested
                || command.destination.empty || command.agentId != bootstrap.agentId) {
            rejectCommand(command.requestId,
                    "attach requires a live agent, a matching identity and a selected view");
            return;
        }
        if (pipelineDisplayActive && pipelineDisplay !is null) {
            deferredPipelineAttachment = command;
            hasDeferredPipelineAttachment = true;
            projection.disableLive();
            if (attachment.currentAgentId.length != 0) {
                auto detach = DetachView(null, attachment.currentAgentId,
                        attachment.currentAttachmentEpoch);
                attachment.detach(detach);
            }
            pipelineDisplay.detach();
            if (pipelineRestorationPending)
                finishPipelineRestoration();
            return;
        }
        projection.disableLive();
        attachment.attach(command, continuationOutstanding);
    }

    void detachView(DetachView command) nothrow {
        try
            handleDetachView(command);
        catch (Exception e)
            refuseDispatch("detachView", command.requestId, e.msg);
    }

    private void handleDetachView(DetachView command) {
        const deferredMatch = hasDeferredPipelineAttachment && command.agentId == deferredPipelineAttachment.agentId
            && command.attachmentEpoch == deferredPipelineAttachment.attachmentEpoch;
        const currentMatch = attachment !is null && command.agentId == attachment.currentAgentId
            && command.attachmentEpoch == attachment.currentAttachmentEpoch;
        if (attachment is null || (!currentMatch && !deferredMatch)) {
            rejectCommand(command.requestId, "detach does not identify the current agent and epoch");
            return;
        }
        if (deferredMatch)
            hasDeferredPipelineAttachment = false;
        projection.disableLive();
        if (currentMatch)
            attachment.detach(command);
        if (pipelineDisplayActive && pipelineDisplay !is null)
            pipelineDisplay.detach();
        if (pipelineRestorationPending)
            finishPipelineRestoration();
        if (command.requestId.length != 0)
            sendCommandResult(CommandResult(command.requestId, CommandResultKind.succeeded, null));
    }

    void snapshotAck(SnapshotAck ack) nothrow {
        try
            handleSnapshotAck(ack);
        catch (Exception e) {
            AttachmentUnavailable unavailable;
            unavailable.agentId = ack.agentId;
            unavailable.attachmentEpoch = ack.attachmentEpoch;
            unavailable.operationId = ack.operationId;
            unavailable.snapshotId = ack.snapshotId;
            refuseAttachment("snapshotAck", unavailable, e.msg);
        }
    }

    private void handleSnapshotAck(SnapshotAck ack) {
        if (attachment is null)
            return;
        sampleCommandMailbox();
        const pendingBefore = attachment.state == AttachmentState.snapshotPending;
        const attemptsBefore = attachment.snapshotAttempts;
        const offeredBefore = attachment.currentOfferedRevision;
        const builderRevision = projection is null ? 0UL : projection.projectionRevision();
        attachment.acknowledge(ack);
        if (pendingBefore && attachment.state == AttachmentState.attached) {
            telemetryOrCreate().recordSnapshotAccepted();
            return;
        }
        if (pendingBefore && attachment.snapshotAttempts > attemptsBefore)
            telemetryOrCreate().recordSnapshotResend(snapshotResendReason(ack,
                    offeredBefore, builderRevision));
        recordSnapshotExhaustion(pendingBefore);
    }

    void readyAck(ReadyAck ack) nothrow {
        try
            handleReadyAck(ack);
        catch (Exception e) {
            AttachmentUnavailable unavailable;
            unavailable.agentId = ack.agentId;
            unavailable.attachmentEpoch = ack.attachmentEpoch;
            unavailable.operationId = ack.operationId;
            unavailable.runId = ack.runId;
            unavailable.terminalId = ack.terminalId;
            unavailable.displayId = ack.displayId;
            refuseAttachment("readyAck", unavailable, e.msg);
        }
    }

    private void handleReadyAck(ReadyAck ack) {
        if (attachment !is null)
            attachment.acknowledge(ack);
        if (pipelineDisplay !is null)
            pipelineDisplay.acknowledge(ack);
        if (pipelineRestorationPending && attachment !is null
                && !attachment.requiredLifecyclePending)
            finishPipelineRestoration();
    }

    void laneFenceAck(LaneFenceAck ack) nothrow {
        try
            handleLaneFenceAck(ack);
        catch (Exception e)
            refuseLaneFence("laneFenceAck", ack, e.msg);
    }

    private void handleLaneFenceAck(LaneFenceAck ack) {
        if (pipelineDisplay !is null)
            pipelineDisplay.acknowledgeFence(ack);
        if (pipelineReplies !is null)
            pipelineReplies.pipelineFenceAck(ack);
    }

    void pipelineMetricDelta(PipelineMetricDelta delta) nothrow {
        try
            handlePipelineMetricDelta(delta);
        catch (Exception e)
            refuseMetricDelta("pipelineMetricDelta", delta.deltaId, e.msg);
    }

    private void handlePipelineMetricDelta(PipelineMetricDelta delta) {
        PipelineMetricResult result;
        if (pipelineDisplay is null) {
            result.deltaId = delta.deltaId;
            result.error = "pipeline metric ingestion is unavailable";
        } else
            result = pipelineDisplay.ingestMetricDelta(delta);
        if (pipelineReplies !is null) {
            pipelineReplies.pipelineMetricResult(result);
            return;
        }
        if (supervisor.empty) {
            logger.error("pipeline metric result has no display host");
            return;
        }
        try
            dynSend(supervisor, "pipelineMetricResult", result);
        catch (Exception e)
            logger.errorf("pipeline metric result publication failed: %s", e.msg);
    }

    void viewAckTimeout(ViewAckTimeout timeout) nothrow {
        try
            handleViewAckTimeout(timeout);
        catch (Exception e) {
            AttachmentUnavailable unavailable;
            unavailable.agentId = timeout.agentId;
            unavailable.attachmentEpoch = timeout.attachmentEpoch;
            unavailable.operationId = timeout.operationId;
            unavailable.snapshotId = timeout.snapshotId;
            unavailable.runId = timeout.runId;
            unavailable.terminalId = timeout.terminalId;
            unavailable.displayId = timeout.displayId;
            refuseAttachment("viewAckTimeout", unavailable, e.msg);
        }
    }

    private void handleViewAckTimeout(ViewAckTimeout timeout) {
        sampleCommandMailbox();
        const pendingBefore = attachment !is null
            && attachment.state == AttachmentState.snapshotPending;
        const attemptsBefore = attachment is null ? 0 : attachment.snapshotAttempts;
        if (attachment !is null)
            attachment.expire(timeout);
        if (pendingBefore && attachment !is null && attachment.snapshotAttempts > attemptsBefore) {
            telemetryOrCreate().recordSnapshotAckTimeout();
            telemetryOrCreate().recordSnapshotResend(SnapshotResendReason.ackTimeout);
        }
        recordSnapshotExhaustion(pendingBefore);
        if (pipelineDisplay !is null)
            pipelineDisplay.expire(timeout);
    }

    void beginPipelineDisplay(BeginPipelineDisplay command) nothrow {
        try
            handleBeginPipelineDisplay(command);
        catch (Exception e)
            refusePipelineDispatch("beginPipelineDisplay", command.requestId, e.msg);
    }

    private void handleBeginPipelineDisplay(BeginPipelineDisplay command) {
        if (pipelineDisplay is null) {
            sendPipelineDisplayResult(CommandResult(command.requestId,
                    CommandResultKind.rejected, "pipeline display support is unavailable"));
            return;
        }
        if (!pipelineDisplay.known(command.displayId)) {
            const attachable = waitingWithResources && !pipelineDisplayActive
                && sessions.hasValidAssignment && !sessions.sessionBlocked
                && !viewRecoveryRequired && attachment !is null
                && attachment.state == AttachmentState.attached
                && !attachment.requiredLifecyclePending && !attachment.currentDestination.empty;
            if (!attachable) {
                sendPipelineDisplayResult(CommandResult(command.requestId, CommandResultKind.rejected,
                        "pipeline display requires an idle agent with an acknowledged attached view"));
                return;
            }
        }
        pipelineDisplayActive = true;
        auto result = pipelineDisplay.begin(command, attachment.currentDestination,
                attachment.currentAgentId, attachment.currentAttachmentEpoch);
        pipelineDisplayActive = pipelineDisplay.active();
        sendPipelineDisplayResult(result);
    }

    void endPipelineDisplay(EndPipelineDisplay command) nothrow {
        try
            handleEndPipelineDisplay(command);
        catch (Exception e)
            refusePipelineDispatch("endPipelineDisplay", command.requestId, e.msg);
    }

    private void handleEndPipelineDisplay(EndPipelineDisplay command) {
        if (pipelineDisplay is null) {
            sendPipelineDisplayResult(CommandResult(command.requestId,
                    CommandResultKind.rejected, "pipeline display support is unavailable"));
            return;
        }
        auto result = pipelineDisplay.end(command);
        if (pipelineReplies !is null || result.kind != CommandResultKind.accepted)
            sendPipelineDisplayResult(result);
    }

    void subscribeStats(SubscribeStats command) nothrow {
        try
            handleSubscribeStats(command);
        catch (Exception e)
            refuseDispatch("subscribeStats", command.requestId, e.msg);
    }

    private void handleSubscribeStats(SubscribeStats command) {
        if (statsPublisher is null || command.subscriber.empty || shutdownRequested) {
            rejectCommand(command.requestId, "stats subscription requires a live subscriber");
            return;
        }
        const added = statsPublisher.subscribe(command.subscriber);
        if (added)
            publishCurrentMetadata(command.subscriber);
        sendCommandResult(CommandResult(command.requestId, CommandResultKind.succeeded, null));
    }

    void startTurn(StartTurn command) nothrow {
        try
            handleStartTurn(command);
        catch (Exception e)
            refuseRunStep("startTurn", e.msg, command.requestId);
    }

    private void handleStartTurn(StartTurn command) {
        sampleCommandMailbox();
        if (paused) {
            rejectCommand(command.requestId, "the session is paused; wait for the resume");
            return;
        }
        if (!canAcceptRun || command.runId.length == 0 || command.query.length == 0) {
            rejectCommand(command.requestId,
                    "a new query requires waiting state, a non-empty query and a fresh run id");
            return;
        }
        if (!acceptRunIdentity(command.runId)) {
            rejectCommand(command.requestId, "the requested run id is already active");
            return;
        }
        sendCommandResult(CommandResult(command.requestId, CommandResultKind.accepted, null));
        try {
            projection.activateRun();
            localResources.appendQuery(command.query);
            sessions.markDirty();
            compressForTurnStart();
            // The query and any turn-start compression are durable before the
            // first model call, so a kill here is resumable. A failed commit is recorded
            // and repaired by the next commit and never aborts the turn.
            commitActiveSession(resumeMarker(true));
            projection.beginQuery(command.query);
            localResources.beginQueryProjection(command.query);
            localResources.beginRun();
            publishRunStats();
            scheduleNextContinuation();
        } catch (Exception e) {
            sessions.markDirty();
            failRunSetup(e.msg);
        }
    }

    void resumeTurn(ResumeTurn command) nothrow {
        try
            handleResumeTurn(command);
        catch (Exception e)
            refuseRunStep("resumeTurn", e.msg, command.requestId);
    }

    private void handleResumeTurn(ResumeTurn command) {
        if (paused) {
            rejectCommand(command.requestId, "the session is paused; wait for the resume");
            return;
        }
        if (!canAcceptRun) {
            rejectCommand(command.requestId,
                    "resume requires an idle agent (state: " ~ state.to!string ~ ")");
            return;
        }
        if (command.runId.length == 0) {
            rejectCommand(command.requestId, "resume requires a run id");
            return;
        }
        const boundary = sessions is null ? ResumeBoundary.init : sessions.resumeBoundary();
        final switch (boundary.state) {
        case ResumeState.open:
            break;
        case ResumeState.closed:
            rejectCommand(command.requestId,
                    "resume requires an open turn: the last durable turn is complete");
            return;
        case ResumeState.unreadable:
        case ResumeState.unknown:
            rejectCommand(command.requestId,
                    "resume requires an open turn: the session resume marker is unreadable");
            return;
        }
        if (!acceptRunIdentity(command.runId)) {
            rejectCommand(command.requestId, "the requested run id is already active");
            return;
        }
        resumeAllowed = false;
        sendCommandResult(CommandResult(command.requestId, CommandResultKind.accepted, null));
        try {
            projection.resumeTurn();
            localResources.resumeTurnProjection();
            compressForTurnStart();
            // The resumed query and any turn-start compression are durable before the
            // first model call, so a kill here is resumable. A failed commit is recorded
            // and repaired by the next commit and never aborts the turn.
            commitActiveSession(resumeMarker(true));
            localResources.beginRun();
            publishRunStats();
            scheduleNextContinuation();
        } catch (Exception e) {
            sessions.markDirty();
            failRunSetup(e.msg);
        }
    }

    void stageSuccessor(StageSuccessor command) nothrow {
        try
            handleStageSuccessor(command);
        catch (Exception e)
            refuseDispatch("stageSuccessor", command.requestId, e.msg);
    }

    private void handleStageSuccessor(StageSuccessor command) {
        if (!sessionDeletionAllowed) {
            rejectCommand(command.requestId,
                    "active deletion requires waiting state without pipeline display or pending lifecycle");
            return;
        }
        sendCommandResult(sessions.stageSuccessor(command));
    }

    void recoverActiveDelete(RecoverActiveDelete command) nothrow {
        try
            handleRecoverActiveDelete(command);
        catch (Exception e)
            refuseActivation("recoverActiveDelete", command.operationId,
                    command.requestId, command.expectedActiveId, e.msg);
    }

    private void handleRecoverActiveDelete(RecoverActiveDelete command) {
        const current = sessions is null ? SessionMetaSnapshot.init : sessions.snapshot();
        CommandResultKind kind;
        string error;
        if (!sessionDeletionAllowed) {
            kind = CommandResultKind.rejected;
            error = "active deletion recovery requires waiting state without pipeline display or pending lifecycle";
        } else if (current.descriptor.sessionId != command.successorId) {
            kind = CommandResultKind.failed;
            error = "the actual active session does not match the deletion successor";
        } else {
            error = completeAssignedActivation();
            kind = error.length == 0 ? CommandResultKind.succeeded : CommandResultKind.failed;
            if (kind == CommandResultKind.failed)
                telemetryOrCreate().recordDeletePartialOutcome();
        }
        ActiveSessionChanged changed;
        changed.operationId = command.operationId;
        changed.oldActiveId = command.expectedActiveId;
        changed.newActiveId = current.descriptor.sessionId;
        changed.result = CommandResult(command.requestId, kind, error);
        changed.session = sessions is null ? current : sessions.snapshot();
        publishActiveSessionChanged(changed);
    }

    void activateSuccessor(ActivateSuccessor command) nothrow {
        try
            handleActivateSuccessor(command);
        catch (Exception e)
            refuseActivation("activateSuccessor", command.operationId,
                    command.requestId, command.expectedActiveId, e.msg);
    }

    private void handleActivateSuccessor(ActivateSuccessor command) {
        ActiveSessionChanged cached;
        if (sessions !is null && sessions.cachedSuccessorActivation(command.operationId, cached)) {
            publishActiveSessionChanged(cached);
            return;
        }
        if (!sessionDeletionAllowed) {
            const current = sessions is null ? SessionMetaSnapshot.init : sessions.snapshot();
            ActiveSessionChanged rejected;
            rejected.operationId = command.operationId;
            rejected.oldActiveId = current.descriptor.sessionId;
            rejected.result = CommandResult(command.requestId, CommandResultKind.rejected,
                    "active deletion requires waiting state without pipeline display or pending lifecycle");
            rejected.session = current;
            publishActiveSessionChanged(rejected);
            return;
        }
        auto changed = sessions.activateSuccessor(command,
                () => localResources.sessionDocument(), (JSONValue document, string sessionId) {
            localResources.loadAssignedSession(document, sessionId);
        }, () => completeAssignedActivation());
        if (sessions.sessionBlocked)
            state = AgentLifecycleState.blocked;
        if (changed.result.kind == CommandResultKind.failed
                && changed.newActiveId.length != 0 && changed.newActiveId != changed.oldActiveId)
            telemetryOrCreate().recordDeletePartialOutcome();
        publishActiveSessionChanged(changed);
    }

    void renameActive(RenameActive command) nothrow {
        try
            handleRenameActive(command);
        catch (Exception e)
            refuseMetadata("renameActive", command.requestId, e.msg);
    }

    private void handleRenameActive(RenameActive command) {
        const current = sessions is null ? SessionMetaSnapshot.init : sessions.snapshot();
        auto kind = CommandResultKind.succeeded;
        string error;
        if (!activeMetadataAllowed) {
            kind = CommandResultKind.rejected;
            error = "active metadata requires a valid assignment and no pipeline display";
        } else {
            auto renamed = sessions.renameActive(command.title);
            if (!renamed.ok) {
                kind = CommandResultKind.failed;
                error = renamed.error;
            } else {
                publishRunStats(true);
            }
        }
        ActiveSessionChanged changed;
        changed.operationId = command.requestId;
        changed.oldActiveId = current.descriptor.sessionId;
        changed.newActiveId = current.descriptor.sessionId;
        changed.result = CommandResult(command.requestId, kind, error);
        changed.session = kind == CommandResultKind.succeeded ? sessions.snapshot() : current;
        publishActiveSessionChanged(changed);
    }

    void setActivePin(SetActivePin command) nothrow {
        try
            handleSetActivePin(command);
        catch (Exception e)
            refuseMetadata("setActivePin", command.requestId, e.msg);
    }

    private void handleSetActivePin(SetActivePin command) {
        const current = sessions is null ? SessionMetaSnapshot.init : sessions.snapshot();
        const allowed = activeMetadataAllowed;
        ActiveSessionChanged changed;
        changed.operationId = command.requestId;
        changed.oldActiveId = current.descriptor.sessionId;
        changed.newActiveId = current.descriptor.sessionId;
        changed.result = CommandResult(command.requestId, allowed
                ? CommandResultKind.succeeded : CommandResultKind.rejected,
                allowed ? null : "active pin requires a valid assignment and no pipeline display");
        changed.session = current;
        if (allowed)
            publishRunStats(true);
        publishActiveSessionChanged(changed);
    }

    void assignSession(AssignSession command) nothrow {
        try
            handleAssignSession(command);
        catch (Exception e)
            refuseAssignment("assignSession", command.requestId, e.msg);
    }

    private void handleAssignSession(AssignSession command) {
        const current = sessions is null ? SessionMetaSnapshot.init : sessions.snapshot();
        const assignable = localResources !is null && projection !is null
            && runFinalizer !is null && !runFinalizer.active
            && !pipelineDisplayActive && (attachment is null || !attachment.requiredLifecyclePending)
            && (state == AgentLifecycleState.waiting || state == AgentLifecycleState.blocked);
        if (sessions is null || !assignable || command.requestId.length == 0
                || command.descriptor.sessionId.length == 0
                || command.descriptor.absolutePath.length == 0) {
            publishActiveSessionChanged(command.requestId, current.descriptor.sessionId,
                    null, current, CommandResultKind.rejected,
                    "assignment requires a finalized waiting or blocked agent and a valid descriptor");
            return;
        }
        if (sessions.hasValidAssignment) {
            auto persistence = commitActiveSession();
            if (persistence.kind == PersistenceKind.error) {
                publishActiveSessionChanged(command.requestId, current.descriptor.sessionId, null, sessions.snapshot(),
                        CommandResultKind.failed,
                        "current session commit failed: " ~ persistence.error);
                return;
            }
            if (current.descriptor.sessionId == command.descriptor.sessionId
                    && current.descriptor.absolutePath == command.descriptor.absolutePath) {
                string metadataError;
                try
                    synchronizeAgentMetadata(true);
                catch (Exception e)
                    metadataError = "same-session metadata synchronization failed: " ~ e.msg;
                // The contract's second call site: this branch's guard makes the two ids equal, so the helper returns at once - a same-session assign is not a switch and never clears the bus.
                clearBusOnSessionSwitch(current.descriptor.sessionId, command.descriptor.sessionId);
                publishActiveSessionChanged(command.requestId,
                        current.descriptor.sessionId, current.descriptor.sessionId,
                        sessions.snapshot(), metadataError.length == 0
                        ? CommandResultKind.succeeded : CommandResultKind.failed, metadataError);
                return;
            }
        }

        auto loaded = sessions.stage(command.descriptor);
        if (!loaded.ok()) {
            sessions.discardStaged();
            publishActiveSessionChanged(command.requestId, current.descriptor.sessionId,
                    null, sessions.snapshot(), CommandResultKind.failed, loaded.error);
            return;
        }

        JSONValue rollbackDocument;
        const hadValidAssignment = sessions.hasValidAssignment;
        if (hadValidAssignment) {
            try
                rollbackDocument = localResources.sessionDocument();
            catch (Exception e) {
                sessions.discardStaged();
                publishActiveSessionChanged(command.requestId, current.descriptor.sessionId,
                        null, sessions.snapshot(), CommandResultKind.failed,
                        "could not preserve the current session before activation: " ~ e.msg);
                return;
            }
        }
        string activationError;
        try {
            localResources.loadAssignedSession(loaded.document, loaded.meta.descriptor.sessionId);
            sessions.activateStaged();
        } catch (Exception e) {
            activationError = e.msg;
            sessions.discardStaged();
            if (hadValidAssignment) {
                try {
                    localResources.loadAssignedSession(rollbackDocument,
                            current.descriptor.sessionId);
                } catch (Exception rollbackFailure) {
                    sessions.block(current.descriptor,
                            "assignment failed and the previous session could not be restored: "
                            ~ rollbackFailure.msg);
                    state = AgentLifecycleState.blocked;
                }
            }
            publishActiveSessionChanged(command.requestId, current.descriptor.sessionId, null, sessions.snapshot(),
                    CommandResultKind.failed, "staged session activation failed: " ~ activationError);
            return;
        }

        const activationFailures = completeAssignedActivation();
        // A session switch starts a clean bus - the agent's own participant survives, so the live capability is not invalidated.
        clearBusOnSessionSwitch(current.descriptor.sessionId,
                sessions.snapshot().descriptor.sessionId);
        publishActiveSessionChanged(command.requestId, current.descriptor.sessionId, sessions.snapshot()
                .descriptor.sessionId, sessions.snapshot(), activationFailures.length == 0
                ? CommandResultKind.succeeded : CommandResultKind.failed, activationFailures);
    }

    /// Resets the bus when a session is assigned: only a different session is a switch, and the same-session metadata path has equal ids and clears nothing.
    /// Params:
    ///   previousSessionId = the session the resources ran before.
    ///   assignedSessionId = the session the assignment names.
    /// A missing bus control handle (one-shot, a test agent) is not an error: the assignment proceeds without a bus.
    private void clearBusOnSessionSwitch(string previousSessionId, string assignedSessionId) {
        if (assignedSessionId == previousSessionId || localResources is null)
            return;
        if (auto control = localResources.msgbusControl()) {
            control.clear();
            // The switch is the first of the two explicit emission moments: the counters are asked for right after the clear.
            // They are cumulative history - the clear does not touch them - so this asks for the bus's whole life so far, not the fresh session's state.
            control.requestCounters();
        }
    }

    void stopTurn(StopTurn command) nothrow {
        try
            handleStopTurn(command);
        catch (Exception e)
            refuseDispatch("stopTurn", command.requestId, e.msg);
    }

    private void handleStopTurn(StopTurn command) {
        if (activeRunId.length != 0 && command.runId.length != 0 && command.runId != activeRunId) {
            rejectCommand(command.requestId, "stop identifies a different active run");
            return;
        }
        requestStop();
        if (state == AgentLifecycleState.running || state == AgentLifecycleState.stopping) {
            state = AgentLifecycleState.stopping;
            sendCommandResult(CommandResult(command.requestId, CommandResultKind.accepted, null));
        } else {
            sendCommandResult(CommandResult(command.requestId, CommandResultKind.succeeded, null));
            return;
        }
        // A suspended turn has no advance to interrupt, so the stop has to reach it another way: resolving the open batch lets the turn end as stopped instead of waiting for answers nobody will stop asking for.
        stopSuspendedTurn();
    }

    void pauseTurn(PauseTurn command) nothrow {
        try
            handlePauseTurn(command);
        catch (Exception e)
            refuseDispatch("pauseTurn", command.requestId, e.msg);
    }

    /// The pause transport: the same interrupt path as `stopTurn`, plus the delivery hold.
    /// `paused` is what makes "delivered, no run starts" true. The ack goes out once the run has actually stopped, not here - and never for a pause that was refused.
    private void handlePauseTurn(PauseTurn command) {
        if (state.among(AgentLifecycleState.construction, AgentLifecycleState.loading,
                AgentLifecycleState.stopped) || shutdownRequested) {
            rejectCommand(command.requestId,
                    "pause requires a live agent that is not shutting down");
            return;
        }
        paused = true;
        requestStop();
        CommandResultKind kind;
        if (state == AgentLifecycleState.running) {
            state = AgentLifecycleState.stopping;
            pauseAckOwed = true;
            pauseSweepId = command.sweepId;
            pauseStoppedRun = true;
            kind = CommandResultKind.accepted;
        } else if (state == AgentLifecycleState.stopping) {
            // On its way out already: the sweep must not wait for a terminal. The run is still one a pause accepted for - it stays unresumable.
            acknowledgePause(command.sweepId);
            pauseStoppedRun = true;
            kind = CommandResultKind.accepted;
        } else {
            // Nothing is running: the hold is the whole effect, and the sweep does not wait for a run that does not exist.
            acknowledgePause(command.sweepId);
            kind = CommandResultKind.succeeded;
        }
        sendCommandResult(CommandResult(command.requestId.idup, kind, null));
        // The same interrupt path as `stopTurn`: a turn suspended on a tool batch has no advance to interrupt, so its open batch is resolved here instead of waiting for answers nobody will stop asking for.
        // That is what finishes a paused run. `finishRun` sends the ack it still owes.
        if (kind == CommandResultKind.accepted)
            stopSuspendedTurn();
        logger.tracef("msgbus: agent %s pause sweep %s %s", bootstrap.agentId,
                command.sweepId, kind.to!string).collectException;
    }

    /// The bus endpoint's receive side: the bus reaches this actor directly, never through an intermediary. v1 records the last batch for the smoke test and drops it: no reply is ever sent.
    /// Params:
    ///   batch = one or more envelopes. Its `items` are borrowed, so the recorded copy owns its own.
    override void busDeliver(BusBatch batch) nothrow @safe {
        lastBusBatch_ = BusBatch(batch.items.dup);
        logger.tracef("msgbus: agent %s received %s item(s), v1 drops them",
                bootstrap.agentId, batch.items.length).collectException;
    }

    /// The last batch the bus delivered - the v1 smoke test reads this back.
    /// Package-only and unsynchronised: `busDeliver` writes it on the actor's thread, so a reader has to be on that thread too.
    package const(BusBatch) lastBusBatch() const @safe {
        return lastBusBatch_;
    }

    /// The bus endpoint's pause: the sweep becomes a `PauseTurn` command on this actor's own thread - the same interrupt path as the UI Stop control.
    /// It is what a `BusEndpoint.busPause` put reaches, so the signature is exact and the handler is `nothrow` like every other message handler.
    override void busPause(ulong sweepId) nothrow {
        try
            dynSend(self.address, "pauseTurn",
                    PauseTurn("msgbus-pause-" ~ sweepId.to!string, sweepId));
        catch (Exception e)
            logDispatchFailure("busPause", e.msg);
    }

    /// The bus endpoint's resume: the wake that lifts the hold, scheduled on the actor's own thread like the pause it releases.
    override void busResume() nothrow {
        try
            dynSend(self.address, "resumeFromPause");
        catch (Exception e)
            logDispatchFailure("busResume", e.msg);
    }

    /// The wake `busResume` schedules: clears the pause hold. It does not start a turn by itself - with no queued delivery there is nothing to start.
    void resumeFromPause() nothrow {
        try
            handleResumeFromPause();
        catch (Exception e)
            logDispatchFailure("resumeFromPause", e.msg);
    }

    private void handleResumeFromPause() {
        paused = false;
    }

    /// "I have actually stopped": the participant-side call on its own client.
    /// A pause accepted for a running turn acks here, once, when that run has stopped. One that found nothing to stop acks at once. With no bus wired there is nothing to ack.
    private void acknowledgePause(ulong sweepId) nothrow {
        try {
            if (localResources is null)
                return;
            auto control = localResources.msgbusControl();
            if (control !is null)
                control.pauseAck(sweepId);
        } catch (Exception e)
            logger.errorf("agent %s pause ack failed: %s", bootstrap.agentId,
                    e.msg).collectException;
    }

    /// A failure while a delivery or a callee's death is handled must cost the turn, not the agent: while a run is active it goes through the same boundary the run path uses and the turn reports a terminal.
    /// With no active run there is no turn left to fail, so the dispatch boundary applies - and an `Error` still ends this actor's thread, nothing here catches it.
    private void failToolDelivery(string handler, string detail) nothrow {
        if (runFinalizer !is null && runFinalizer.active) {
            try {
                advancePhase = AdvancePhase.decision;
                failAdvance(handler ~ ": " ~ detail);
                return;
            } catch (Exception e)
                detail = detail ~ "; failing the turn failed: " ~ e.msg;
        }
        abortDispatch(handler, detail);
    }

    /// Ends a suspended turn on a stop: the pending calls get the synthetic failure, the pairs are written where the model can see them, and the turn finishes - no further request is built for a turn that is over.
    private void stopSuspendedTurn() {
        if (!turnSuspended || localResources is null)
            return;
        turnSuspended = false;
        if (localResources.abandonPendingToolCalls(stoppedToolCallReason) && sessions !is null)
            sessions.markDirty();
        finishStableRun();
    }

    void shutdown(Shutdown command) nothrow {
        try
            handleShutdown(command);
        catch (Exception e)
            refuseDispatch("shutdown", command.requestId, e.msg);
    }

    private void handleShutdown(Shutdown command) {
        if (shutdownController is null) {
            rejectCommand(command.requestId, "shutdown controller is unavailable");
            return;
        }
        auto decision = shutdownController.request(command, state);
        if (decision.reply.kind == CommandResultKind.accepted)
            requestStop();
        sendCommandResult(decision.reply);
        if (!decision.first)
            return;

        state = AgentLifecycleState.stopping;
        // The shutdown is the second of the two explicit emission moments: the counters are asked for at the first decision, so the answer has the whole drain to travel and be published before the actor is force-stopped.
        // A drain that outpaces the bus loses the event - the one cost of emission without a timer.
        if (localResources !is null) {
            if (auto control = localResources.msgbusControl())
                control.requestCounters();
        }
        drainAfterAdvance = runFinalizer !is null && runFinalizer.active;
        if (advanceInProgress)
            return;
        if (runFinalizer !is null && runFinalizer.active) {
            // A suspended turn ends here too, without resolving its batch: the agent is going away and none of the batch reached the transcript, so there is no caller left to answer and nothing to keep consistent.
            finishStableRun();
            return;
        }
        beginShutdownSafePoint();
    }

    void diDrained(DiDrained outcome) nothrow {
        try
            handleDiDrained(outcome);
        catch (Exception e)
            abortDispatch("diDrained", e.msg);
    }

    private void handleDiDrained(DiDrained outcome) {
        if (shutdownController !is null)
            shutdownController.diDrained(outcome);
    }

    void agentShutdownTimeout(AgentShutdownTimeout timeout) nothrow {
        try
            handleAgentShutdownTimeout(timeout);
        catch (Exception e)
            abortDispatch("agentShutdownTimeout", e.msg);
    }

    private void handleAgentShutdownTimeout(AgentShutdownTimeout timeout) {
        telemetryOrCreate().recordDrainTimeout();
        if (shutdownController !is null)
            shutdownController.deadline(timeout);
    }

    void clearChat(ClearChat command) nothrow {
        try
            handleClearChat(command);
        catch (Exception e)
            refuseDispatch("clearChat", command.requestId, e.msg);
    }

    private void handleClearChat(ClearChat command) {
        if (!waitingWithResources) {
            rejectCommand(command.requestId, "clear is waiting-only");
            return;
        }
        string[] failures;
        const sessionId = sessions.snapshot().descriptor.sessionId;
        sessions.markDirty();
        try
            localResources.clearHistory();
        catch (Exception e)
            appendFailure(failures, "clear history", e.msg);
        try {
            projection.clearThread();
            localResources.clearThreadProjection();
        } catch (Exception e)
            appendFailure(failures, "thread clear", e.msg);
        try {
            projection.clearPipeline();
            localResources.clearPipelineProjection();
        } catch (Exception e)
            appendFailure(failures, "pipeline clear", e.msg);

        auto persistence = commitActiveSession(resumeMarker(false));
        if (persistence.kind == PersistenceKind.error)
            appendFailure(failures, "clear commit", persistence.error);
        try {
            auto stats = localResources.currentStats();
            projection.updateRuntimeStatus(stats, TuiPhase.idle);
            emitStats(stats, false);
        } catch (Exception e)
            appendFailure(failures, "clear stats publication", e.msg);
        // The durable marker decides: on a successful clear it is closed, on a failed commit it
        // is the last durable value.
        resumeAllowed = durableResumeAllowed();
        if (failures.length == 0) {
            try {
                projection.publishNotice(
                        "Cleared chat history in session '" ~ shortSessionId(sessionId) ~ "'.");
                localResources.publishNotice(
                        "Cleared chat history in session '" ~ shortSessionId(sessionId) ~ "'.");
            } catch (Exception e)
                appendFailure(failures, "clear notice", e.msg);
        }
        finishHistoryCommand(command.requestId, failures);
    }

    void forceCompact(ForceCompact command) nothrow {
        try
            handleForceCompact(command);
        catch (Exception e)
            refuseDispatch("forceCompact", command.requestId, e.msg);
    }

    private void handleForceCompact(ForceCompact command) {
        if (!waitingWithResources) {
            rejectCommand(command.requestId, "compact is waiting-only");
            return;
        }
        string[] failures;
        bool attempted;
        bool changed;
        string notice;
        try {
            auto compressed = localResources.compressHistory(true, attempted, notice);
            changed = historyRewritten(compressed);
            if (changed) {
                sessions.markDirty();
                try {
                    projection.replaceCompressedHistory();
                    localResources.replaceCompressionProjection();
                } catch (Exception e)
                    appendFailure(failures, "compression projection", e.msg);
            }
        } catch (Exception e) {
            sessions.markDirty();
            changed = true;
            attempted = true;
            appendFailure(failures, "forced compression", e.msg);
        }

        // Compression changes history, never the boundary.
        if (changed) {
            auto persistence = commitActiveSession();
            if (persistence.kind == PersistenceKind.error)
                appendFailure(failures, "compression commit", persistence.error);
        }
        if (changed) {
            try {
                auto stats = localResources.currentStats();
                projection.updateRuntimeStatus(stats, TuiPhase.idle);
                emitStats(stats, false);
            } catch (Exception e)
                appendFailure(failures, "compression stats publication", e.msg);
        }
        if (attempted && notice.length != 0) {
            try {
                projection.publishNotice(notice);
                localResources.publishNotice(notice);
            } catch (Exception e)
                appendFailure(failures, "compression notice", e.msg);
        }
        finishHistoryCommand(command.requestId, failures);
    }

    void changeModel(ChangeModel command) nothrow {
        try
            handleChangeModel(command);
        catch (Exception e)
            refuseDispatch("changeModel", command.requestId, e.msg);
    }

    private void handleChangeModel(ChangeModel command) {
        if (!waitingWithResources || pipelineDisplayActive) {
            rejectCommand(command.requestId,
                    "model change requires waiting state without pipeline display");
            return;
        }

        ModelChangeOutcome outcome;
        ModelChanged changed;
        try {
            outcome = localResources.changeModel(command.selector, bootstrap.agentId);
            if (outcome.error.length != 0) {
                rejectCommand(command.requestId, outcome.error);
                return;
            }
            changed = ModelChanged(command.requestId, outcome.oldModel, ownedModelSelection(outcome.selection),
                    outcome.recomputingPrompt, ownedAgentStats(localResources.currentStats()));
        } catch (Exception e) {
            synchronizeModelChangeState();
            sendCommandResult(CommandResult(command.requestId, CommandResultKind.failed, e.msg));
            return;
        }
        synchronizeModelChangeState();
        try {
            if (supervisor.empty)
                throw new Exception("model result host is unavailable");
            dynSend(supervisor, "modelChanged", changed);
        } catch (Exception e)
            logger.errorf("agent %s model result publication failed: %s",
                    bootstrap.agentId, e.msg).collectException;
        sendCommandResult(CommandResult(command.requestId, CommandResultKind.succeeded, null));
    }

    void refreshPrompt(RefreshPrompt command) nothrow {
        try
            handleRefreshPrompt(command);
        catch (Exception e)
            refuseDispatch("refreshPrompt", command.requestId, e.msg);
    }

    private void handleRefreshPrompt(RefreshPrompt command) {
        if (!waitingWithResources || pipelineDisplayActive) {
            rejectCommand(command.requestId,
                    "prompt refresh requires waiting state without pipeline display");
            return;
        }
        try {
            localResources.rebuildPrompt(true);
            synchronizeAgentMetadata(true);
        } catch (Exception e) {
            sendCommandResult(CommandResult(command.requestId, CommandResultKind.failed, e.msg));
            return;
        }
        sendCommandResult(CommandResult(command.requestId, CommandResultKind.succeeded, null));
    }

    void continueRun(ContinueRun message) nothrow {
        try
            handleContinueRun(message);
        catch (Exception e)
            refuseRunStep("continueRun", e.msg);
    }

    private void handleContinueRun(ContinueRun message) {
        if ((state != AgentLifecycleState.running && state != AgentLifecycleState.stopping) || !continuationOutstanding
                || !runFinalizer.active || message.runId != activeRunId
                || message.continuationId != expectedContinuationId) {
            logger.tracef("agent %s ignored continuation %s/%s in state %s",
                    bootstrap.agentId, message.runId, message.continuationId, state);
            return;
        }

        sampleCommandMailbox();
        if (attachment !is null && attachment.deferContinuation()) {
            continuationSent = false;
            return;
        }
        continuationOutstanding = false;
        continuationSent = false;
        lastResultAvailable = false;
        advanceResult = ProcessResult.init;
        advancePhase = AdvancePhase.beforeResult;
        bool keepRunning;
        advanceInProgress = true;
        try {
            auto result = localResources.advance(keepRunning, &observeAdvanceResult);
            advanceResult = result;
            lastResultAvailable = true;
        } catch (Exception e) {
            advanceInProgress = false;
            if (lastResultAvailable && advanceResult.chat.length != 0)
                sessions.markDirty();
            failAdvance(e.msg);
            return;
        }
        advanceInProgress = false;
        sampleCommandMailbox();

        // A step whose batch is still open has not finished the turn: the answers arrive as messages, so the turn waits in `running` with no terminal and no next request until one resumes it.
        turnSuspended = localResources.hasOpenBatch();
        if (turnSuspended)
            return;

        if (keepRunning && !drainAfterAdvance && state == AgentLifecycleState.running
                && !stopRequested() && !shutdownRequested) {
            try
                scheduleNextContinuation();
            catch (Exception e) {
                advancePhase = AdvancePhase.decision;
                failAdvance(e.msg);
            }
            return;
        }
        finishStableRun();
    }

    /// One pending tool call's answer, as the bus hands it back.
    /// The handler never waits and never blocks: the answer either fills the batch's last slot - and the turn resumes through the same entry point a finished batch uses - or changes nothing at all.
    void toolResultDelivered(ulong callId, ExecuteFuncResult result) nothrow {
        try
            handleToolResultDelivered(callId, result);
        catch (Exception e)
            failToolDelivery("toolResultDelivered", e.msg);
    }

    private void handleToolResultDelivered(ulong callId, ExecuteFuncResult result) {
        if (localResources is null)
            return;
        // Only a completed batch is a resume signal: an answer for an id this agent never dispatched - a duplicate, or one whose batch is long written - writes nothing and wakes nothing.
        if (!localResources.toolResultArrived(callId, result))
            return;
        // The pairs landed outside the step that reports new chat, and the turn may end on this very delivery: the session is saved either way.
        if (sessions !is null)
            sessions.markDirty();
        resumeRun();
    }

    /// The bus's answer to the post-compression "what am I waiting for" query: appends the rendered block as a system message when it says anything and the stamp still names the session the resources run.
    /// Params:
    ///   text = the rendered block. Empty when nothing is open, and then nothing is appended.
    ///   sessionId = the session the query was fired under. An answer that names another session is dropped.
    /// The answer travels two mailbox hops, so it can land one model request late. The step that opens a batch is what it targets. The append is auxiliary: a failure logs and changes nothing else about the turn.
    void pendingSummary(string text, string sessionId) nothrow {
        try
            handlePendingSummary(text, sessionId);
        catch (Exception e)
            logDispatchFailure("pendingSummary", e.msg);
    }

    private void handlePendingSummary(string text, string sessionId) {
        if (localResources is null)
            return;
        localResources.injectPendingRequests(text, sessionId);
    }

    /// The bus's answer to the counters query: the emission the session switch and the shutdown path asked for.
    /// Published at once - the arrival is the event - so the metric file sees the counters without a timer polling the bus. Auxiliary like the pending summary: a failure logs and changes nothing else.
    void busCountersSnapshot(BusCounters counters) nothrow {
        try
            handleBusCountersSnapshot(counters);
        catch (Exception e)
            logDispatchFailure("busCountersSnapshot", e.msg);
    }

    private void handleBusCountersSnapshot(BusCounters counters) {
        if (localResources is null)
            return;
        localResources.publishBusCounters(counters);
    }

    /// A monitored callee died. Its death is resolution, not a failure of this actor: every call addressed to it gets the synthetic failure, because there is no timeout that could break the wait otherwise.
    /// An `Error` still ends this actor's thread - nothing here catches it.
    void onDownMessage(DownMsg message) nothrow {
        try
            handleDownMessage(message);
        catch (Exception e)
            failToolDelivery("onDownMessage", e.msg);
    }

    private void handleDownMessage(DownMsg message) {
        if (localResources is null || !isAsyncCallee(message.source))
            return;
        if (!localResources.abandonPendingToolCalls(calleeDiedReason))
            return;
        if (sessions !is null)
            sessions.markDirty();
        resumeRun();
    }

    void onExit(ExitMsg msg) nothrow {
        try
            handleExit(msg);
        catch (Exception e)
            abortDispatch("onExit", e.msg);
    }

    private void handleExit(ExitMsg msg) {
        // Tell the announcer this actor is gone before the resources are
        // dropped, so the subscription never outlives the agent.
        notifyAnnouncer(self, "unregister");
        if (shutdownController is null || shutdownController.state != AgentLifecycleState.stopped)
            telemetryOrCreate().recordAgentStopped(false);
        notifyPipelineAgentDied("agent terminated during pipeline control");
        localResources = null;
        sessions = null;
        attachment = null;
        projection = null;
        pipelineDisplay = null;
        deferredPipelineAttachment = AttachView.init;
        hasDeferredPipelineAttachment = false;
        pipelineDisplayActive = false;
        pipelineRestorationPending = false;
        viewSink = null;
        statsPublisher = null;
        closeOwnedRag();
        self.forceShutdown();
    }

    package final void captureSelf(ActorRef self) {
        this.self = self;
        spawned = true;
        telemetryOrCreate();
        if (runFinalizer is null)
            runFinalizer = new RunFinalizer;
        if (statsPublisher is null)
            statsPublisher = new AgentStatsPublisher;
        if (finalizationPort is null)
            finalizationPort = new ActorFinalizationPort(this);
        if (shutdownController is null)
            shutdownController = new AgentShutdownController(self.address,
                    new ActorShutdownHost(this));
        if (viewSink is null)
            viewSink = new ActorViewSink(this);
    }

    package final AgentInitialState initialStateSnapshot() {
        assert(localResources !is null);
        return localResources.initialStateSnapshot();
    }

    /// Handlers may run without a spawn (model probes drive them directly),
    /// so the collector is created on first use rather than only at spawn.
    private AgentTelemetry telemetryOrCreate() {
        if (telemetry is null)
            telemetry = new AgentTelemetry(bootstrap.agentId);
        return telemetry;
    }

    /// Value-only agent counters for a process-level reader; empty until the
    /// collector exists.
    package AgentTelemetrySnapshot telemetrySnapshot() {
        return telemetry is null ? AgentTelemetrySnapshot.init : telemetry.snapshot();
    }

    /// Sends the counters to the shell so the process snapshot and this actor
    /// describe the same measurements. Diagnostics never fail the caller.
    package void publishTelemetryValue() {
        if (telemetry is null || supervisor.empty)
            return;
        try
            dynSend(supervisor, "agentTelemetry", telemetry.snapshot());
        catch (Exception e)
            logger.errorf("agent %s telemetry publication failed: %s",
                    bootstrap.agentId, e.msg).collectException;
    }

    /// One value-only summary line at the stop boundary, so a production log
    /// still exposes degradation when no shell reader consumed the counters.
    package void publishTelemetrySummary() {
        if (telemetry is null)
            return;
        auto t = telemetry.snapshot();
        logger.infof("agent %s telemetry builds=%s bytes=%s ackTimeouts=%s resends=%s"
                ~ " exhaustions=%s saves=%s/%s terminals=%s drains=%s stopped=%s" ~ " depthHighWater=%s warnings=%s",
                t.agentId, t.snapshotBuilds,
                t.snapshotBytesTotal, t.snapshotAckTimeouts, t.snapshotResends,
                t.snapshotExhaustions, t.saveFailures, t.saveAttempts, t.terminals, t.drains,
                t.agentStoppedPublished, t.commandHighWater, t.highWaterWarnings).collectException;
        publishTelemetryValue();
    }

    package final LlmConfig invocationConfigSnapshot() {
        auto source = localResources.configurationSnapshot();
        auto copy = resourceFactory.copyConfigOnAgentThread(source);
        source = LlmConfig.init;
        return copy;
    }

    package final bool beginRun(string runId) {
        if (!canAcceptRun || !acceptRunIdentity(runId))
            return false;
        try {
            localResources.beginRun();
            scheduleNextContinuation();
            return true;
        } catch (Exception e) {
            failRunSetup(e.msg);
            return false;
        }
    }

    package final void drainAfterCurrentAdvance() {
        if ((state == AgentLifecycleState.running
                || state == AgentLifecycleState.stopping) && runFinalizer.active)
            drainAfterAdvance = true;
    }

    package final void beginDraining() {
        if (runFinalizer.active) {
            drainAfterAdvance = true;
            return;
        }
        closeCurrentRun(AgentLifecycleState.draining);
    }

    package final AgentActorStatus statusSnapshot() const {
        return AgentActorStatus(state, activeRunId, expectedContinuationId, continuationOutstanding, resumeAllowed,
                viewRecoveryRequired, sessions is null ? false : sessions.dirty, turnSuspended);
    }

    void requestStop() nothrow {
        stopAgent();
    }

    void clearStopRequest() nothrow {
        clearStopAgent();
    }

    bool stopRequested() nothrow {
        return isStopAgentTriggered();
    }

    void beforeContinuationSend() {
    }

    void publishStats(AgentStats stats) {
    }

    void publishTerminal(TurnTerminal terminal) {
        if (supervisor.empty)
            throw new Exception("terminal host is unavailable");
        dynSend(supervisor, "turnTerminal", terminal);
    }

    private bool sessionDeletionAllowed() const {
        return waitingWithResources && sessions.hasValidAssignment && !sessions.sessionBlocked
            && !pipelineDisplayActive && (attachment is null
                    || !attachment.requiredLifecyclePending);
    }

    private bool activeMetadataAllowed() const {
        return localResources !is null && sessions !is null && sessions.hasValidAssignment
            && !sessions.sessionBlocked && !pipelineDisplayActive
            && !shutdownRequested && (state == AgentLifecycleState.waiting
                    || state == AgentLifecycleState.running || state == AgentLifecycleState
                        .stopping);
    }

    /// The one activation-complete path. Every session activation ends here, so the
    /// permission is restored from the newly loaded session exactly once.
    private string completeAssignedActivation() {
        state = AgentLifecycleState.waiting;
        restoreResumeMarker();
        viewRecoveryRequired = false;
        string[] failures;
        try
            projection.replaceAssignedState();
        catch (Exception e)
            appendFailure(failures, "assigned-session projection", e.msg);
        try
            publishAssignedSessionStats();
        catch (Exception e)
            appendFailure(failures, "assigned-session stats", e.msg);
        try
            synchronizeAgentMetadata(true);
        catch (Exception e)
            appendFailure(failures, "assigned-session metadata", e.msg);
        import std.array : join;

        return failures.join("; ");
    }

    private bool shutdownRequested() const {
        return shutdownController !is null && shutdownController.requested;
    }

    private bool waitingWithResources() const {
        return state == AgentLifecycleState.waiting && localResources !is null
            && sessions !is null && runFinalizer !is null
            && !runFinalizer.active && !pipelineDisplayActive && !shutdownRequested;
    }

    private bool canAcceptRun() const {
        return waitingWithResources && sessions.hasValidAssignment
            && !sessions.sessionBlocked && !paused;
    }

    private bool acceptRunIdentity(string runId) {
        if (!runFinalizer.begin(runId))
            return false;
        clearStopRequest();
        activeRunId = runId;
        drainAfterAdvance = false;
        lastResultAvailable = false;
        // Before `compressForTurnStart` reads them: the new turn has no observable result yet,
        // so a throw during turn setup must not close it as completed.
        localResources.resetRunFacts();
        advanceResult = ProcessResult.init;
        advancePhase = AdvancePhase.beforeResult;
        resumeAllowed = false;
        state = AgentLifecycleState.running;
        return true;
    }

    private void compressForTurnStart() {
        bool attempted;
        string notice;
        auto compressed = localResources.compressHistory(false, attempted, notice);
        if (!attempted)
            return;
        if (historyRewritten(compressed)) {
            sessions.markDirty();
            projection.replaceCompressedHistory();
            localResources.replaceCompressionProjection();
        }
        if (notice.length != 0) {
            projection.publishNotice(notice);
            localResources.publishNotice(notice);
        }
    }

    private void observeAdvanceResult(ProcessResult result) {
        advanceResult = result;
        lastResultAvailable = true;
        advancePhase = AdvancePhase.observer;
        projection.observeResult(result);
        localResources.observeResult(result);
        if (result.chat.length != 0)
            sessions.markDirty();
        // The turn is unfinished until the decision below says otherwise. A failed write
        // must not abort the turn, but `/continue` after a restart depends on this marker, so
        // the failure has to be visible.
        auto persistence = commitActiveSession(resumeMarker(true));
        if (persistence.kind == PersistenceKind.error)
            logger.errorf("agent %s resume boundary commit failed: %s",
                    bootstrap.agentId, persistence.error).collectException;
        publishRunStats();
        advancePhase = AdvancePhase.decision;
    }

    private void failRunSetup(string error) {
        TurnTerminal terminal;
        terminal.runId = activeRunId;
        terminal.execution.kind = ExecutionKind.failed;
        terminal.execution.error = "turn setup failed after run acceptance: " ~ error;
        finishRun(terminal);
    }

    private void failAdvance(string error) {
        TurnTerminal terminal;
        terminal.runId = activeRunId;
        terminal.execution.kind = lastResultAvailable
            ? ExecutionKind.processResult : ExecutionKind.failed;
        terminal.execution.result = advanceResult;
        terminal.execution.error = advanceFailureLabel() ~ error;
        if (advancePhase == AdvancePhase.observer) {
            terminal.presentation.kind = PresentationKind.failure;
            terminal.presentation.error = "result observer failed: " ~ error;
        }
        finishRun(terminal);
    }

    private string advanceFailureLabel() const {
        final switch (advancePhase) {
        case AdvancePhase.beforeResult:
            return "advance failed before a stable process result: ";
        case AdvancePhase.observer:
            return "result observer failed: ";
        case AdvancePhase.decision:
            return "post-process decision failed: ";
        }
    }

    private void finishStableRun() {
        const stopped = state == AgentLifecycleState.stopping || stopRequested();
        bool completed;
        if (!stopped) {
            try
                completed = localResources.taskDone();
            catch (Exception e) {
                advancePhase = AdvancePhase.decision;
                failAdvance(e.msg);
                return;
            }
        }
        TurnTerminal terminal;
        terminal.runId = activeRunId;
        terminal.execution.kind = stopped ? ExecutionKind.stopped : completed
            ? ExecutionKind.completed : ExecutionKind.processResult;
        terminal.execution.result = advanceResult;
        finishRun(terminal);
    }

    /// The durable resume permission: the committed marker's `open` bit and nothing else.
    private bool durableResumeAllowed() const @safe nothrow {
        return sessions !is null && sessions.resumeBoundary().isOpen;
    }

    /// Re-derive the permission from the committed durable marker. No bootstrap field
    /// and no run fact is consulted.
    /// `nothrow` is a safety contract, not a style choice: the call at `handleStart` sits inside
    /// a `try` whose `catch` calls `recoverInitialSession()`, which blocks the session and stages
    /// a fresh one - a throw here would replace the user's session.
    private void restoreResumeMarker() nothrow {
        lastResultAvailable = false;
        resumeAllowed = durableResumeAllowed();
        logger.tracef("agent %s resume permission restored open:%s",
                bootstrap.agentId, resumeAllowed).collectException;
    }

    private void finishRun(TurnTerminal terminal) {
        // A run a pause stopped is not resumable through `ResumeTurn`: a resume starts a fresh turn over the queued work instead.
        // The latch keeps that true even when the resume lands before the run has finished stopping.
        if (paused || pauseStoppedRun)
            terminal.resumeAllowed = false;

        // `closeCurrentRun` clears `activeRunId`, so the run being closed is captured here.
        // The close commit names it, and nothing else reads it.
        closingRunId = terminal.runId;
        scope (exit)
            closingRunId = null;
        const nextState = drainAfterAdvance ? AgentLifecycleState.draining
            : AgentLifecycleState.waiting;
        closeCurrentRun(nextState);
        auto finalized = runFinalizer.finish(terminal, finalizationPort);
        telemetryOrCreate().recordTerminal(finalized.terminal);
        publishTelemetryValue();
        resumeAllowed = finalized.terminal.resumeAllowed;
        viewRecoveryRequired = viewRecoveryRequired || (attachment !is null && attachment.presentationRecoveryRequired)
            || finalized.terminal.presentation.kind == PresentationKind.recoveryRequired;
        if (finalized.statsError.length != 0)
            logger.errorf("agent %s finalized with stats errors: %s",
                    bootstrap.agentId, finalized.statsError).collectException;
        if (finalized.hostError.length != 0)
            logger.errorf("agent %s finalized with host errors: %s",
                    bootstrap.agentId, finalized.hostError).collectException;
        if (attachment !is null && !attachment.requiredLifecyclePending
                && finalized.terminal.presentation.kind == PresentationKind.success) {
            SessionSwitchFinalization settled;
            settled.runId = finalized.terminal.runId;
            settled.terminalId = finalized.terminal.terminalId;
            settled.successful = true;
            publishSessionSwitchFinalization(settled);
        }
        // The interrupted run has actually stopped: the sweep that paused it gets its one ack.
        if (pauseAckOwed) {
            pauseAckOwed = false;
            acknowledgePause(pauseSweepId);
            pauseSweepId = 0;
        }
        pauseStoppedRun = false;
        beginShutdownSafePoint();
    }

    private void beginShutdownSafePoint() {
        if (!shutdownRequested || advanceInProgress)
            return;
        if (runFinalizer !is null && runFinalizer.active) {
            drainAfterAdvance = true;
            return;
        }
        state = AgentLifecycleState.draining;
        shutdownController.beginSafePoint();
    }

    /// The marker to write for a turn being committed. `open` is always passed explicitly by
    /// the call site, and the run id only names the turn: nothing decides on it.
    private ResumeBoundary resumeMarker(bool open) @safe nothrow {
        if (!open)
            return resumeClosed();
        return resumeOpen(activeRunId.length != 0 ? activeRunId : closingRunId);
    }

    /// Whether the active turn is still unfinished. An uninspectable state counts as unfinished:
    /// retrying an open turn is safe, fabricating a completed one is not.
    /// A run a pause accepted a stop for is never resumable, so it counts as finished here.
    private bool turnStillOpen() nothrow {
        if (pauseStoppedRun)
            return false;
        try
            return !localResources.taskDone();
        catch (Exception e)
            logger.errorf("agent %s could not inspect the turn state, keeping it open: %s",
                    bootstrap.agentId, e.msg).collectException;
        return true;
    }

    /// Diagnostics only: the committed boundary, or the attempted one on error.
    private void logResumeTransition(Nullable!ResumeBoundary boundary, PersistenceOutcome outcome) {
        if (boundary.isNull || boundary.get.state == ResumeState.unknown
                || outcome.kind == PersistenceKind.noOp)
            return;
        const current = boundary.get;
        logger.tracef("agent %s session %s resume marker open:%s run:%s (%s)", bootstrap.agentId,
                shortSessionId(logSessionId()), current.isOpen, current.runId, outcome.kind)
            .collectException;
    }

    /// The assigned session id for a diagnostic line. It is total, and evaluated only when
    /// the line is actually logged (the logger arguments are lazy).
    private string logSessionId() nothrow {
        try
            return sessions is null ? null : sessions.snapshot().descriptor.sessionId;
        catch (Exception)
            return null;
    }

    /// An empty or `unknown` `boundary` preserves the committed marker.
    private PersistenceOutcome commitActiveSession(
            Nullable!ResumeBoundary boundary = Nullable!ResumeBoundary.init) {
        if (sessions is null) {
            telemetryOrCreate().recordSaveOutcome(PersistenceKind.error);
            return PersistenceOutcome(PersistenceKind.error,
                    "session controller is unavailable", true);
        }
        if (!sessions.needsCommit(boundary))
            return PersistenceOutcome(PersistenceKind.noOp, null, false);
        PersistenceOutcome outcome;
        try
            outcome = sessions.commit(localResources.sessionDocument(),
                    localResources.nextTurnId(), boundary);
        catch (Exception e)
            outcome = PersistenceOutcome(PersistenceKind.error, e.msg, true);
        telemetryOrCreate().recordSaveOutcome(outcome.kind);
        logResumeTransition(boundary, outcome);
        return outcome;
    }

    /// A known boundary is always an opinion, so it goes through the optional form.
    private PersistenceOutcome commitActiveSession(ResumeBoundary boundary) {
        return commitActiveSession(nullable(boundary));
    }

    private void synchronizeModelChangeState() {
        try
            publishRunStats(true);
        catch (Exception e)
            logger.errorf("agent %s model stats synchronization failed: %s",
                    bootstrap.agentId, e.msg).collectException;
        try
            synchronizeAgentMetadata(true);
        catch (Exception e)
            logger.errorf("agent %s model metadata synchronization failed: %s",
                    bootstrap.agentId, e.msg).collectException;
    }

    private void publishRunStats(bool containProjectionFailures = false) {
        auto stats = localResources.currentStats();
        const running = state == AgentLifecycleState.running || state == AgentLifecycleState
            .stopping;
        const phase = running ? TuiPhase.thinking : TuiPhase.idle;
        if (containProjectionFailures) {
            try
                projection.updateRuntimeStatus(stats, phase);
            catch (Exception e)
                logger.errorf("agent %s model view publication failed: %s",
                        bootstrap.agentId, e.msg).collectException;
        } else {
            projection.updateRuntimeStatus(stats, phase);
        }
        try
            emitStats(stats, false);
        catch (Exception e)
            logger.errorf("agent %s stats publication failed: %s",
                    bootstrap.agentId, e.msg).collectException;
    }

    private void publishAssignedSessionStats() {
        auto stats = localResources.currentStats();
        projection.updateRuntimeStatus(stats, TuiPhase.idle);
        emitStats(stats, false);
    }

    private void publishFinalRunStats(AgentStats stats) {
        emitStats(stats, true);
    }

    private void emitStats(AgentStats stats, bool terminal) {
        publishStats(stats);
        if (statsPublisher is null)
            return;
        if (terminal)
            statsPublisher.publishTerminal(stats);
        else
            statsPublisher.publish(stats);
    }

    private void synchronizeAgentMetadata(bool publishChanges) {
        auto nextManifest = localResources.skillManifest(bootstrap.agentId);
        const manifestChanged = !hasSkillManifest || publishedSkillManifest != nextManifest;
        publishedSkillManifest = nextManifest;
        hasSkillManifest = true;

        auto nextSelection = localResources.currentModelSelection(bootstrap.agentId);
        const selectionChanged = !hasModelSelection || publishedModelSelection != nextSelection;
        publishedModelSelection = ownedModelSelection(nextSelection);
        hasModelSelection = true;
        if (!publishChanges || statsPublisher is null)
            return;
        foreach (subscriber; statsPublisher.subscriberSnapshot()) {
            if (manifestChanged)
                publishCurrentSkillManifest(subscriber);
            if (selectionChanged)
                publishCurrentModelSelection(subscriber);
        }
    }

    private void publishCurrentMetadata(WeakAddress subscriber) {
        if (hasSkillManifest)
            publishCurrentSkillManifest(subscriber);
        if (hasModelSelection)
            publishCurrentModelSelection(subscriber);
    }

    private void publishCurrentSkillManifest(WeakAddress subscriber) {
        auto outgoing = publishedSkillManifest;
        scope (exit)
            outgoing = SkillManifestSnapshot.init;
        try
            dynSend(subscriber, "skillManifest", outgoing);
        catch (Exception e)
            logger.errorf("agent %s skill manifest delivery failed: %s",
                    bootstrap.agentId, e.msg).collectException;
    }

    private void publishCurrentModelSelection(WeakAddress subscriber) {
        auto outgoing = ownedModelSelection(publishedModelSelection);
        scope (exit)
            outgoing = ModelSelectionSnapshot.init;
        try
            dynSend(subscriber, "modelSelection", outgoing);
        catch (Exception e)
            logger.errorf("agent %s model selection delivery failed: %s",
                    bootstrap.agentId, e.msg).collectException;
    }

    private AgentProjectionHostState projectionHostState() {
        return AgentProjectionHostState(pipelineDisplayActive
                ? AgentLifecycleState.running : state, activeRunId);
    }

    private void pipelineDisplayFinished() {
        string runId;
        string terminalId;
        string restorationError;
        const displayId = pipelineDisplay.currentDisplayId();
        if (!viewRecoveryRequired && projection.finalRunBoundary(runId,
                terminalId) && attachment !is null && displayId.length != 0) {
            auto lifecycle = attachment.restoreRunLifecycle(runId, terminalId, displayId);
            if (!lifecycle.synchronousFailure && attachment.requiredLifecyclePending) {
                pipelineRestorationPending = true;
                resumeDueContinuation();
                return;
            }
            restorationError = lifecycle.error;
        }
        finishPipelineRestoration(restorationError);
    }

    private void finishPipelineRestoration(string error = null) {
        pipelineRestorationPending = false;
        pipelineDisplayActive = false;
        if (pipelineDisplay !is null)
            pipelineDisplay.restorationCompleted(error);
        resumeDueContinuation();
        if (!hasDeferredPipelineAttachment)
            return;
        auto deferred = deferredPipelineAttachment;
        deferredPipelineAttachment = AttachView.init;
        hasDeferredPipelineAttachment = false;
        attachView(deferred);
    }

    private void attachmentDidAttach(string requestId) {
        projection.enableLive(attachment.currentAgentId,
                attachment.currentAttachmentEpoch, attachment.currentDestination);
        viewRecoveryRequired = false;
        if (requestId.length != 0)
            sendCommandResult(CommandResult(requestId, CommandResultKind.succeeded, null));
    }

    private void publishSessionSwitchFinalization(SessionSwitchFinalization outcome) nothrow {
        try {
            if (supervisor.empty)
                throw new Exception("session finalization host is unavailable");
            dynSend(supervisor, "sessionSwitchFinalized", outcome);
        } catch (Exception e) {
            logger.errorf("agent %s session finalization publication failed: %s",
                    bootstrap.agentId, e.msg).collectException;
        }
    }

    private void publishAttachmentUnavailable(AttachmentUnavailable outcome) {
        projection.disableLive();
        viewRecoveryRequired = true;
        if (pipelineRestorationPending)
            finishPipelineRestoration(outcome.error);
        try {
            if (supervisor.empty)
                throw new Exception("attachment host is unavailable");
            dynSend(supervisor, "attachmentUnavailable", outcome);
        } catch (Exception e)
            logger.errorf("agent %s attachment failure publication failed: %s",
                    bootstrap.agentId, e.msg).collectException;
    }

    /// The one resume entry point. A batch that completed, a batch abandoned because its callee died and a batch abandoned by a stop all reach the next step through here, so a turn can never have two continuations.
    private void resumeRun() {
        if (!turnSuspended)
            return;
        turnSuspended = false;
        if (runFinalizer is null || !runFinalizer.active || activeRunId.length == 0)
            return;
        // A completion tool in the batch completed the batch first. It takes effect now, and no further model request is built for the turn.
        if (localResources.taskDone()) {
            finishStableRun();
            return;
        }
        // The same gate an ordinary step passes before it schedules the next one: a stop, a drain or a shutdown raised while the turn waited ends it here instead of building one more request that would be interrupted.
        if (drainAfterAdvance || state != AgentLifecycleState.running
                || stopRequested() || shutdownRequested) {
            finishStableRun();
            return;
        }
        try
            scheduleNextContinuation();
        catch (Exception e) {
            advancePhase = AdvancePhase.decision;
            failAdvance("resumed continuation send failed: " ~ e.msg);
        }
    }

    /// View-only: the tool the running step just dispatched, with the model's call id.
    /// Nothing of it reaches the transcript - the pair is written when the batch completes - so this is how the UI learns that work started while the turn waits.
    private void notifyToolStarted(string toolName, string callId) nothrow {
        try {
            if (supervisor.empty || toolName.length == 0)
                return;
            dynSend(supervisor, "toolStarted", toolName, callId);
        } catch (Exception e)
            logger.errorf("agent %s tool-started publication failed: %s",
                    bootstrap.agentId, e.msg).collectException;
    }

    /// v1 has exactly one async callee: the bus this agent's client attached to.
    /// Comparing addresses is the whole check - a set of monitored callees with per-call attribution would be untested generality.
    private bool isAsyncCallee(WeakAddress source) const nothrow {
        return !asyncCallee.empty && !source.empty && source == asyncCallee;
    }

    /// Records the async callee this agent answers to and starts monitoring it, so its death resolves the calls addressed to it.
    /// Params:
    ///   callee = the bus's weak address. The shell sends it from its transport hook, once, before any call can go pending: a monitor request to an address already gone cannot be honoured.
    /// The same address twice is a no-op. A different one replaces the record without removing the old monitor.
    public final void observeAsyncCallee(WeakAddress callee) nothrow {
        try {
            if (callee.empty || (!asyncCallee.empty && asyncCallee == callee))
                return;
            asyncCallee = callee;
            if (!spawned) {
                // No message can reach an unspawned actor, so the record is all there is - the callee's death would never arrive here.
                logger.tracef("agent %s recorded the async callee before spawn - not monitored",
                        bootstrap.agentId).collectException;
                return;
            }
            monitor(self.address, callee);
        } catch (Exception e)
            logger.errorf("agent %s async-callee registration failed: %s",
                    bootstrap.agentId, e.msg).collectException;
    }

    private void resumeDueContinuation() {
        try
            sendOutstandingContinuation();
        catch (Exception e) {
            if (activeRunId.length == 0 || runFinalizer is null || !runFinalizer.active) {
                logger.errorf("agent %s continuation resume failed without an active run: %s",
                        bootstrap.agentId, e.msg).collectException;
                return;
            }
            if (lastResultAvailable)
                advancePhase = AdvancePhase.decision;
            failAdvance("resumed continuation handoff failed: " ~ e.msg);
        }
    }

    private void sendOutstandingContinuation() {
        if (!continuationOutstanding || continuationSent || shutdownRequested)
            return;
        if (attachment !is null && attachment.deferContinuation())
            return;
        auto message = ContinueRun(activeRunId, expectedContinuationId);
        beforeContinuationSend();
        continuationSent = true;
        try
            dynSend(self.address, "continueRun", message);
        catch (Exception e) {
            continuationSent = false;
            throw e;
        }
    }

    private void scheduleNextContinuation() {
        assert(!continuationOutstanding);
        ++continuationSequence;
        expectedContinuationId = activeRunId ~ "-continuation-" ~ continuationSequence.to!string;
        continuationOutstanding = true;
        continuationSent = false;
        sendOutstandingContinuation();
    }

    private void closeCurrentRun(AgentLifecycleState nextState) {
        state = nextState;
        activeRunId = null;
        expectedContinuationId = null;
        continuationOutstanding = false;
        continuationSent = false;
        drainAfterAdvance = false;
        turnSuspended = false;
    }

    /// Diagnostics only: the sample never changes what the boundary does.
    private void sampleCommandMailbox() {
        auto address = self.address;
        if (address.empty)
            return;
        try {
            auto sample = address.mailboxSample;
            if (!sample.available)
                return;
            telemetryOrCreate().observeMailbox(sample.depth, sample.dropped);
        } catch (Exception e)
            logger.errorf("agent %s mailbox pressure sample failed: %s",
                    bootstrap.agentId, e.msg).collectException;
    }

    private static SnapshotResendReason snapshotResendReason(SnapshotAck ack,
            ulong offeredRevision, ulong builderRevision) {
        if (ack.projectionRevision != offeredRevision)
            return SnapshotResendReason.revisionMismatch;
        if (!ack.accepted)
            return SnapshotResendReason.viewRejected;
        if (builderRevision != offeredRevision)
            return SnapshotResendReason.projectionChanged;
        return SnapshotResendReason.none;
    }

    private void recordSnapshotExhaustion(bool pendingBefore) {
        if (!pendingBefore || attachment is null || attachment.state != AttachmentState.detached)
            return;
        if (attachment.presentationRecoveryRequired)
            telemetryOrCreate().recordSnapshotExhausted();
    }

    private void finishHistoryCommand(string requestId, string[] failures) {
        if (failures.length == 0) {
            sendCommandResult(CommandResult(requestId, CommandResultKind.succeeded, null));
            return;
        }
        import std.array : join;

        sendCommandResult(CommandResult(requestId, CommandResultKind.failed, failures.join("; ")));
    }

    private void rejectCommand(string requestId, string error) nothrow {
        sendCommandResult(CommandResult(requestId, CommandResultKind.rejected, error));
    }

    private void publishActiveSessionChanged(string operationId, string oldActiveId,
            string newActiveId, SessionMetaSnapshot session, CommandResultKind kind, string error) nothrow {
        ActiveSessionChanged changed;
        changed.operationId = operationId;
        changed.oldActiveId = oldActiveId;
        changed.newActiveId = newActiveId;
        changed.result = CommandResult(operationId, kind, error);
        try {
            changed.session = ownedSessionSnapshot(session);
            if (supervisor.empty)
                throw new Exception("session host is unavailable");
            dynSend(supervisor, "activeSessionChanged", changed);
        } catch (Exception e) {
            logger.errorf("agent %s session assignment publication failed: %s",
                    bootstrap.agentId, e.msg).collectException;
        }
    }

    private void publishActiveSessionChanged(ActiveSessionChanged changed) nothrow {
        try {
            changed = ownedActiveSessionChanged(changed);
            if (supervisor.empty)
                throw new Exception("session host is unavailable");
            dynSend(supervisor, "activeSessionChanged", changed);
        } catch (Exception e) {
            logger.errorf("agent %s session operation publication failed: %s",
                    bootstrap.agentId, e.msg).collectException;
        }
    }

    private void sendPipelineDisplayResult(CommandResult result) nothrow {
        if (pipelineReplies !is null) {
            try
                pipelineReplies.pipelineCommandResult(result);
            catch (Exception e)
                logger.errorf("agent %s pipeline command result publication failed: %s",
                        bootstrap.agentId, e.msg).collectException;
            return;
        }
        sendCommandResult(result);
    }

    private void sendCommandResult(CommandResult result) nothrow {
        try {
            if (supervisor.empty)
                throw new Exception("command host is unavailable");
            dynSend(supervisor, "commandResult", result);
        } catch (Exception e)
            logger.errorf("agent %s command result publication failed: %s",
                    bootstrap.agentId, e.msg).collectException;
    }

    private static void appendFailure(ref string[] failures, string operation, string error) {
        failures ~= operation ~ ": " ~ error;
    }

    private static bool historyRewritten(SummaryAgent.CompressResult result) {
        return result.originalLength != result.newLength || result.purgedCount > 0;
    }

    private static string shortSessionId(string sessionId) @safe pure {
        ptrdiff_t separator = -1;
        foreach (index, character; sessionId) {
            if (character == '-')
                separator = cast(ptrdiff_t) index;
        }
        return separator >= 0 && separator + 1 < sessionId.length
            ? sessionId[separator + 1 .. $] : sessionId;
    }

    private void publishReady() {
        auto ready = AgentBootstrapReady(bootstrap.agentId, state);
        ready.session = sessions.snapshot();
        ready.error = sessions.sessionBlocked ? sessions.blockedError : null;
        dynSend(supervisor, "agentBootstrapReady", ready);
    }

    private void failBootstrap(string error) nothrow {
        notifyPipelineAgentDied("agent bootstrap failed during pipeline control: " ~ error);
        state = AgentLifecycleState.stopped;
        localResources = null;
        sessions = null;
        attachment = null;
        projection = null;
        viewSink = null;
        statsPublisher = null;
        closeOwnedRag();
        auto failure = AgentBootstrapFailed(bootstrap.agentId, state, error);
        try
            dynSend(supervisor, "agentBootstrapFailed", failure);
        catch (Exception e)
            logger.errorf("agent %s bootstrap failure publication failed: %s",
                    bootstrap.agentId, e.msg).collectException;
        if (spawned)
            self.forceShutdown();
    }

    private void notifyPipelineAgentDied(string error) nothrow {
        if (pipelineReplies is null)
            return;
        try
            pipelineReplies.pipelineAgentDied(error);
        catch (Exception e)
            logger.errorf("agent %s pipeline death notification failed: %s",
                    bootstrap.agentId, e.msg).collectException;
        pipelineReplies = null;
    }

    private string closeOwnedRag() nothrow {
        if (ownedRag is null)
            return null;
        string error;
        try
            ownedRag.close();
        catch (Exception e) {
            error = e.msg;
            logger.errorf("agent %s RAG close failed: %s", bootstrap.agentId,
                    e.msg).collectException;
        }
        ownedRag = null;
        return error;
    }
}

version (unittest) {
    import std.datetime : dur;
    import std.json : JSONValue;

    import llm.msgbus.types : BusBatchItem, BusFrom, BusKind, BusRole;
    import llm.rag.access : RagAccess;
    import llm.skill : SkillManager;
    import my.actor : ActorShell, makeAddress, scopedActor;
    import my.actor.registration : implActor;
    import my.filter : ReFilter;

    /// The participant-side bus control handle a probe agent is given: it records the pause acks the actor sends through `msgbusControl`, the session-switch clears, the pending-summary requests and the counters requests the two emission moments make.
    private final class RecordingMsgbusControl : MsgbusControl {
        ulong[] acks;
        size_t clears;
        size_t summaries;
        string[] stamps;
        size_t counterAsks;

        override void attach(WeakAddress endpoint) @safe {
        }

        override void pauseAck(ulong sweepId) @safe {
            acks ~= sweepId;
        }

        override void clear() @safe {
            ++clears;
        }

        override void requestPendingSummary(string sessionId) @safe {
            ++summaries;
            stamps ~= sessionId;
        }

        override void requestCounters() @safe {
            ++counterAsks;
        }
    }

    private final class ModelProbeResources : StandardAgentLocalResources {
        size_t streamResets;
        size_t promptBuilds;
        bool lastForceRefresh;
        bool failSkillManifest;
        bool failCurrentStats;
        RecordingMsgbusControl busControl;
        size_t counterEvents;

        this(Agent agent, LlmConfig config, RagAccess ragAccess) {
            super(agent, config, ragAccess);
            busControl = new RecordingMsgbusControl;
        }

        override void publishBusCounters(BusCounters counters) {
            ++counterEvents;
            super.publishBusCounters(counters); // the production path: no-op for a null monitor
        }

        override void resetModelStream() {
            ++streamResets;
        }

        override void rebuildPrompt(bool forceRefresh) {
            ++promptBuilds;
            lastForceRefresh = forceRefresh;
        }

        override SkillManifestSnapshot skillManifest(string agentId) {
            if (failSkillManifest)
                throw new Exception("injected skill manifest failure");
            return super.skillManifest(agentId);
        }

        override AgentStats currentStats() {
            if (failCurrentStats)
                throw new Exception("injected stats failure");
            return super.currentStats();
        }

        void parkPromptRebuild() {
            agentMdRebuildPending = true;
        }
    }

    private ModelProbeResources makeModelProbeResources() {
        auto config = makeAgentTestConfig("llmfun/config/prompt");
        config.codeModels[0].display = "model-a";
        config.codeModels[0].modelName = "model-a";
        config.codeModels[0].contextSize = 100;
        auto second = config.codeModels[0];
        second.display = "model-b";
        second.modelName = "model-b";
        second.contextSize = 200;
        config.codeModels ~= second;
        config.activeCodeModelIndex = 0;
        auto agent = new Agent("model-probe", config, new SkillManager, null,
                RagAccess.init, ReFilter.init);
        auto resources = new ModelProbeResources(agent, config, RagAccess.init);
        agent.toolContext().setMsgbusControl(resources.busControl);
        return resources;
    }

    private final class ModelProbeFactory : AgentResourceFactory {
        override RagAccessFactory ragAccessFactory() {
            return null;
        }

        override LlmConfig copyConfigOnAgentThread(LlmConfig source) {
            throw new Exception("unexpected model-probe config copy");
        }

        override AgentLocalResources createOnAgentThread(AgentBootstrap bootstrap,
                RagAccess ragAccess, WeakAddress agentAddress) {
            throw new Exception("unexpected model-probe resource construction");
        }
    }

    private final class ModelProbeSessionPort : AgentSessionPort {
        override SessionLoadResult load(AgentSessionDescriptor descriptor) {
            SessionLoadResult result;
            result.requested = descriptor;
            result.meta.descriptor = descriptor;
            result.meta.extra = JSONValue.emptyObject;
            result.document = JSONValue.emptyObject;
            return result;
        }

        override SessionCommitResult save(AgentSessionDescriptor descriptor,
                SessionMetaSnapshot current, JSONValue document) {
            return SessionCommitResult.init;
        }

        override SessionCommitResult renameActive(AgentSessionDescriptor descriptor, string title) {
            if (title.length == 0)
                return SessionCommitResult.init;
            SessionCommitResult result;
            result.changed = true;
            result.meta.descriptor = descriptor;
            result.meta.title = title;
            result.meta.extra = JSONValue.emptyObject;
            return result;
        }

        override SessionLoadResult createFresh() {
            return SessionLoadResult.init;
        }
    }

    private final class ModelProbeViewSink : AgentViewProjectionSink {
        override void sendViewDelta(WeakAddress destination, AgentViewDelta delta) {
            assert(false, "a detached model-probe projection cannot send deltas");
        }
    }

    private final class ModelProbeAckScheduler : ViewAckScheduler {
        override void schedule(string operationId, string snapshotId, Duration delay) {
        }

        override void cancel(string operationId) {
        }
    }

    private final class ThrowingModelProbeViewSink : AgentViewProjectionSink {
        size_t attempts;

        override void sendViewDelta(WeakAddress destination, AgentViewDelta delta) {
            ++attempts;
            throw new Exception("injected view delivery failure");
        }
    }

    private AgentActor makeModelProbeActor(ModelProbeResources resources, WeakAddress supervisor) {
        AgentBootstrap bootstrap;
        bootstrap.agentId = "agent-a";
        auto sessions = new ModelProbeSessionPort;
        auto actor = new AgentActor(new ModelProbeFactory, sessions, bootstrap, supervisor);
        actor.localResources = resources;
        actor.sessions = new AgentSessionController(sessions);
        auto descriptor = AgentSessionDescriptor("probe-session", "/tmp/probe-session.json");
        assert(actor.sessions.stage(descriptor).ok());
        actor.sessions.activateStaged();
        actor.runFinalizer = new RunFinalizer;
        actor.statsPublisher = new AgentStatsPublisher;
        actor.state = AgentLifecycleState.waiting;
        actor.projection = new AgentViewProjection(resources,
                &actor.projectionHostState, new ModelProbeViewSink);
        return actor;
    }

    /// Records every pipeline reply and can throw once, so a handler body can
    /// be driven into the dispatch boundary from the reply port itself.
    private final class TestPipelineReplies : PipelineControlReplyPort {
        LaneFenceAck[] fences;
        PipelineMetricResult[] metrics;
        CommandResult[] commands;
        size_t throwOnFence;
        size_t throwOnMetric;

        void pipelineGrant(PipelineDisplayGrant grant) {
        }

        void pipelineFenceAck(LaneFenceAck ack) {
            fences ~= ack;
            if (throwOnFence == fences.length)
                throw new Exception("injected fence failure");
        }

        void pipelineMetricResult(PipelineMetricResult result) {
            metrics ~= result;
            if (throwOnMetric == metrics.length)
                throw new Exception("injected metric failure");
        }

        void pipelineCommandResult(CommandResult result) {
            commands ~= result;
        }

        void pipelineAgentDied(string error) {
        }
    }

    /// The agent actor as a mailbox-dispatch probe: the launch hook would build the agent (and the model-probe factory has none), so `start` is a no-op and only the message table matters here.
    private final class EndpointDispatchActor : AgentActor {
        this() {
            super(new ModelProbeFactory, new ModelProbeSessionPort,
                    AgentBootstrap.init, WeakAddress.init);
        }

        override void start() nothrow {
        }
    }
}

@(
        "model changes reset stream and prompt state on the agent path with exact stats and safe-point rebuilds")
unittest {
    auto resources = makeModelProbeResources();
    auto initial = resources.currentStats();
    assert(initial.contextMax == 100 && initial.compactAt == 90 && initial.model == "model-a");

    auto changed = resources.changeModel("1", "agent-a");
    assert(changed.error.length == 0);
    assert(changed.oldModel == "model-a");
    assert(changed.selection.activeCodeModelIndex == 1);
    assert(changed.selection.model == "model-b");
    assert(resources.streamResets == 1 && resources.promptBuilds == 1);
    auto stats = resources.currentStats();
    assert(stats.contextMax == 200 && stats.compactAt == 180 && stats.model == "model-b");

    auto invalidIndex = resources.changeModel("99", "agent-a");
    assert(invalidIndex.error.length != 0);
    auto invalidName = resources.changeModel("missing", "agent-a");
    assert(invalidName.error.length != 0);
    assert(resources.currentStats() == stats);
    assert(resources.streamResets == 1 && resources.promptBuilds == 1);

    resources.parkPromptRebuild();
    resources.afterRun();
    assert(resources.promptBuilds == 2 && !resources.lastForceRefresh);
    resources.rebuildPrompt(true);
    assert(resources.promptBuilds == 3 && resources.lastForceRefresh);

    auto manifest = resources.skillManifest("agent-a");
    assert(manifest.agentId == "agent-a" && manifest.entries.length == 0);
}

@("pendingSummary appends the rendered block as one system message; empty text and a stale session's answer add nothing")
unittest {
    import std.algorithm : canFind;
    import std.json : JSONType;
    import std.sumtype : match;

    import llm.chat : Message, Role, ToolMessage, ToolResponse, VisionMessage;

    auto resources = makeModelProbeResources();
    resources.sessionId = "session-1";
    auto host = scopedActor;
    auto actor = makeModelProbeActor(resources, host.address());
    auto agent = resources.agent;
    const before = agent.chat.length;

    // The bus's answer to the post-compression query: one block.
    actor.pendingSummary("[SYSTEM MESSAGE - NOT USER INPUT]\n" ~ "You are waiting for replies to 1 request:",
            "session-1");
    assert(agent.chat.length == before + 1,
            "the block is one appended message: " ~ (agent.chat.length - before).to!string);
    bool appended;
    agent.chat.getMessages[$ - 1].match!((Message m) {
        appended = m.role == Role.user && (m.saveData.type != JSONType.object
            || ("user" in m.saveData) is null)
            && m.content.canFind("[SYSTEM MESSAGE - NOT USER INPUT]");
    }, (ToolMessage _) {}, (ToolResponse _) {}, (VisionMessage _) {});
    assert(appended, "the appended message carries the block as a system message, not a query");

    // Nothing open renders "", and the injection adds nothing for it.
    actor.pendingSummary("", "session-1");
    assert(agent.chat.length == before + 1, "an empty summary adds no message");

    // An answer a session switch overtook in flight names a session the resources are not running: dropped before it can reach the new chat.
    actor.pendingSummary("[SYSTEM MESSAGE - NOT USER INPUT]\n" ~ "You still owe answers to 1 request:",
            "session-0");
    assert(agent.chat.length == before + 1, "a stale session's block adds no message");
}

@("busCountersSnapshot publishes the counters it arrives with")
unittest {
    auto resources = makeModelProbeResources();
    auto host = scopedActor;
    auto actor = makeModelProbeActor(resources, host.address());

    // The bus's answer to the counters query: the arrival is the event, published once per arrival through the resources' seam.
    actor.busCountersSnapshot(BusCounters());
    assert(resources.counterEvents == 1,
            "one arrival is one publish: " ~ resources.counterEvents.to!string);

    actor.busCountersSnapshot(BusCounters());
    assert(resources.counterEvents == 2,
            "each arrival publishes once: " ~ resources.counterEvents.to!string);
}

@("the two explicit moments ask for the counters: the session switch and the shutdown")
@system unittest {
    import std.datetime : dur;

    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());

    const current = actor.sessions.snapshot().descriptor;
    actor.assignSession(AssignSession("same-session-keep", current));
    ActiveSessionChanged same;
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            same = value;
        }));
    assert(same.result.kind == CommandResultKind.succeeded, same.result.error);
    assert(resources.busControl.clears == 0 && resources.busControl.counterAsks == 0,
            "re-assigning the same session asks for nothing");

    auto target = AgentSessionDescriptor("probe-session-2", "/tmp/probe-session-2.json");
    actor.assignSession(AssignSession("switch-session", target));
    ActiveSessionChanged changed;
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            changed = value;
        }));
    assert(changed.result.kind == CommandResultKind.succeeded, changed.result.error);
    assert(resources.busControl.clears == 1 && resources.busControl.counterAsks == 1,
            "the switch asks for the counters right after its clear: "
            ~ resources.busControl.counterAsks.to!string);

    // The shutdown's first decision asks for the final emission, before any drain machinery: an in-flight advance returns right after the ask, so the test stops the flow where the emission sits.
    actor.shutdownController = new AgentShutdownController(host.address(),
            new ActorShutdownHost(actor));
    actor.advanceInProgress = true;
    actor.shutdown(Shutdown("shutdown-request", "shutdown-1", "the test ends"));
    assert(resources.busControl.counterAsks == 2,
            "the shutdown asks for the counters once: "
            ~ resources.busControl.counterAsks.to!string);
}

@("actor-local model selection never writes shell-owned session or pin state")
unittest {
    import std.file : mkdirRecurse, readText, write;
    import std.path : buildPath;
    import llm.test_util : testArea;

    auto area = testArea("task16_model_state_ownership");
    scope (exit)
        area.cleanup;
    auto resources = makeModelProbeResources();
    resources.config.dataDir = Path(buildPath(area, "data"));
    mkdirRecurse(resources.config.dataDir.toString);
    resources.config.activeChatSessionId = "stale-agent-session";
    resources.config.pinnedChatSessions = ["stale-agent-pin"];
    const sentinel = `{"activeCodeModelIndex":0,"activeChatSessionId":"newer-shell-session","pinnedChatSessions":["newer-shell-pin"]}`;
    auto stateFile = resources.config.dataDir ~ "state.json";
    write(stateFile.toString, sentinel);

    auto byIndex = resources.changeModel("1", "agent-a");
    assert(byIndex.error.length == 0 && byIndex.selection.model == "model-b");
    assert(stateFile.readText == sentinel);

    auto byName = resources.changeModel("MODEL-A", "agent-a");
    assert(byName.error.length == 0 && byName.selection.model == "model-a");
    assert(stateFile.readText == sentinel);
}

@(
        "ChangeModel and RefreshPrompt reject running and pipeline-display states before touching agent state")
unittest {
    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());

    actor.state = AgentLifecycleState.running;
    actor.changeModel(ChangeModel("busy-model", "1"));
    actor.refreshPrompt(RefreshPrompt("busy-prompt"));
    actor.state = AgentLifecycleState.waiting;
    actor.pipelineDisplayActive = true;
    actor.changeModel(ChangeModel("display-model", "1"));
    actor.refreshPrompt(RefreshPrompt("display-prompt"));

    foreach (expected; [
        "busy-model", "busy-prompt", "display-model", "display-prompt"
    ]) {
        CommandResult result;
        assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
                result = value;
            }));
        assert(result.requestId == expected && result.kind == CommandResultKind.rejected);
    }
    assert(resources.streamResets == 0 && resources.promptBuilds == 0);
    assert(resources.currentStats().contextMax == 100);
}

@("pipeline display brackets reject main model-turn mutations before changing state")
unittest {
    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());
    actor.pipelineDisplayActive = true;
    const before = resources.agent.chat.toSaveJson().toString();

    actor.startTurn(StartTurn("display-start", "run-display", "query"));
    actor.resumeTurn(ResumeTurn("display-resume", "run-resume"));
    actor.clearChat(ClearChat("display-clear"));
    actor.forceCompact(ForceCompact("display-compact"));

    foreach (expected; [
        "display-start", "display-resume", "display-clear", "display-compact"
    ]) {
        CommandResult result;
        assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
                result = value;
            }));
        assert(result.requestId == expected && result.kind == CommandResultKind.rejected);
    }
    assert(actor.activeRunId.length == 0);
    assert(resources.agent.chat.toSaveJson().toString() == before);
}

@("pipeline close restoration replays main final and ready before releasing the display gate")
unittest {
    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());
    actor.viewSink = new ActorViewSink(actor);
    actor.projection = new AgentViewProjection(resources,
            &actor.projectionHostState, actor.viewSink);
    actor.attachment = new AgentAttachment(actor.projection, actor.viewSink,
            new ModelProbeAckScheduler, &actor.resumeDueContinuation);
    actor.projection.beginQuery("main query");
    actor.projection.closeRun(false, "run-main", "terminal-main");
    actor.attachment.attach(AttachView("attach", host.address(), "agent-a", 9), false);

    AgentViewSnapshot offered;
    assert(host.receiveTimeout(1.dur!"seconds", (AgentViewSnapshot value) {
            offered = value;
        }));
    actor.snapshotAck(SnapshotAck(offered.agentId, offered.attachmentEpoch,
            offered.operationId, offered.snapshotId, offered.projectionRevision, true, null));

    auto restored = actor.attachment.restoreRunLifecycle("run-main", "terminal-main", "display-1");
    assert(!restored.synchronousFailure && actor.attachment.requiredLifecyclePending);
    actor.pipelineDisplayActive = true;
    actor.pipelineRestorationPending = true;

    LifecycleControl finalControl;
    assert(host.receiveTimeout(1.dur!"seconds", (LifecycleControl value) {
            finalControl = value;
        }));
    assert(finalControl.kind == LifecycleControlKind.turnFinal);
    assert(finalControl.runId == "run-main" && finalControl.terminalId == "terminal-main");
    actor.readyAck(ReadyAck(finalControl.agentId, finalControl.attachmentEpoch,
            finalControl.operationId, finalControl.runId,
            finalControl.terminalId, finalControl.displayId,
            finalControl.projectionRevision, finalControl.kind, true, null));
    assert(actor.pipelineRestorationPending && actor.pipelineDisplayActive);

    LifecycleControl readyControl;
    assert(host.receiveTimeout(1.dur!"seconds", (LifecycleControl value) {
            readyControl = value;
        }));
    assert(readyControl.kind == LifecycleControlKind.ready);
    assert(readyControl.operationId != finalControl.operationId);
    actor.readyAck(ReadyAck(readyControl.agentId, readyControl.attachmentEpoch,
            readyControl.operationId, readyControl.runId,
            readyControl.terminalId, readyControl.displayId,
            readyControl.projectionRevision, readyControl.kind, true, null));
    assert(!actor.pipelineRestorationPending && !actor.pipelineDisplayActive);
}

@("a waiting ChangeModel publishes current selection, stats and correlated typed results")
unittest {
    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());
    actor.changeModel(ChangeModel("model-ok", "1"));

    ModelChanged changed;
    assert(host.receiveTimeout(1.dur!"seconds", (ModelChanged value) {
            changed = value;
        }));
    assert(changed.requestId == "model-ok" && changed.oldModel == "model-a");
    assert(changed.selection.activeCodeModelIndex == 1 && changed.selection.model == "model-b");
    assert(changed.stats.contextMax == 200 && changed.stats.compactAt == 180);

    CommandResult result;
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            result = value;
        }));
    assert(result.requestId == "model-ok" && result.kind == CommandResultKind.succeeded);
    assert(resources.streamResets == 1 && resources.promptBuilds == 1);

    actor.refreshPrompt(RefreshPrompt("prompt-ok"));
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            result = value;
        }));
    assert(result.requestId == "prompt-ok" && result.kind == CommandResultKind.succeeded);
    assert(resources.promptBuilds == 2 && resources.lastForceRefresh);
}

@("live view delivery failures do not change applied model command outcomes")
unittest {
    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());
    actor.synchronizeAgentMetadata(false);
    actor.emitStats(resources.currentStats(), false);
    assert(actor.statsPublisher.subscribe(host.address()));

    AgentStats initialStats;
    assert(host.receiveTimeout(1.dur!"seconds", (AgentStats value) {
            initialStats = value;
        }));
    assert(initialStats.model == "model-a" && initialStats.contextMax == 100);

    auto sink = new ThrowingModelProbeViewSink;
    actor.projection = new AgentViewProjection(resources, &actor.projectionHostState, sink);
    actor.projection.enableLive("agent-a", 1, WeakAddress.init);
    actor.changeModel(ChangeModel("view-failure", "1"));

    AgentStats changedStats;
    assert(host.receiveTimeout(1.dur!"seconds", (AgentStats value) {
            changedStats = value;
        }));
    assert(changedStats.model == "model-b" && changedStats.contextMax == 200
            && changedStats.compactAt == 180);
    ModelSelectionSnapshot selection;
    assert(host.receiveTimeout(1.dur!"seconds", (ModelSelectionSnapshot value) {
            selection = value;
        }));
    assert(selection.activeCodeModelIndex == 1 && selection.model == "model-b");
    ModelChanged changed;
    assert(host.receiveTimeout(1.dur!"seconds", (ModelChanged value) {
            changed = value;
        }));
    assert(changed.requestId == "view-failure" && changed.oldModel == "model-a");
    assert(changed.selection == selection && changed.stats == changedStats);
    CommandResult result;
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            result = value;
        }));
    assert(result.requestId == "view-failure" && result.kind == CommandResultKind.succeeded);
    assert(resources.streamResets == 1 && resources.promptBuilds == 1 && sink.attempts == 1);

    actor.changeModel(ChangeModel("repeat-view-failure", "1"));
    ModelChanged repeated;
    assert(host.receiveTimeout(1.dur!"seconds", (ModelChanged value) {
            repeated = value;
        }));
    assert(repeated.requestId == "repeat-view-failure" && repeated.oldModel == "model-b");
    assert(repeated.selection == selection && repeated.stats == changedStats);
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            result = value;
        }));
    assert(result.requestId == "repeat-view-failure" && result.kind == CommandResultKind.succeeded);
    assert(resources.streamResets == 2 && resources.promptBuilds == 2 && sink.attempts == 2);
    assert(!host.receiveTimeout(25.dur!"msecs", (AgentStats value) {
            assert(false, "a repeated model selection published duplicate steady-state stats");
        }));
    assert(!host.receiveTimeout(25.dur!"msecs", (ModelSelectionSnapshot value) {
            assert(false, "a repeated model selection published duplicate selection metadata");
        }));
}

@("same-session assignment correlates metadata failure without losing the active id")
@system unittest {
    import std.algorithm : canFind;

    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());
    auto descriptor = AgentSessionDescriptor("probe-session", "/tmp/probe-session.json");
    resources.failSkillManifest = true;
    actor.assignSession(AssignSession("reselect-failure", descriptor));

    ActiveSessionChanged changed;
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            changed = value;
        }));
    assert(changed.operationId == "reselect-failure");
    assert(changed.result.kind == CommandResultKind.failed);
    assert(changed.result.error.canFind("injected skill manifest failure"));
    assert(changed.newActiveId == descriptor.sessionId);
    assert(changed.session.descriptor == descriptor);

    resources.failSkillManifest = false;
    actor.assignSession(AssignSession("reselect-recovery", descriptor));
    ActiveSessionChanged recovered;
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            recovered = value;
        }));
    assert(recovered.operationId == "reselect-recovery");
    assert(recovered.result.kind == CommandResultKind.succeeded);
    assert(recovered.newActiveId == descriptor.sessionId);
}

@(
        "a session switch clears the bus once, the same session clears nothing, and a bus-less agent still assigns")
@system unittest {
    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());

    const current = actor.sessions.snapshot().descriptor;
    actor.assignSession(AssignSession("same-session-keep", current));
    ActiveSessionChanged same;
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            same = value;
        }));
    assert(same.result.kind == CommandResultKind.succeeded, same.result.error);
    assert(resources.busControl.clears == 0, "re-assigning the same session does not clear the bus");

    auto target = AgentSessionDescriptor("probe-session-2", "/tmp/probe-session-2.json");
    actor.assignSession(AssignSession("switch-session", target));
    ActiveSessionChanged changed;
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            changed = value;
        }));
    assert(changed.result.kind == CommandResultKind.succeeded, changed.result.error);
    assert(changed.oldActiveId == current.sessionId
            && changed.newActiveId == target.sessionId, "the switch moved the active session");
    assert(resources.busControl.clears == 1, "a session switch clears the bus exactly once");

    // With no bus control handle the assignment still succeeds: there is nothing to clear (one-shot mode, a test agent).
    resources.agent.toolContext().setMsgbusControl(null);
    auto third = AgentSessionDescriptor("probe-session-3", "/tmp/probe-session-3.json");
    actor.assignSession(AssignSession("switch-without-bus", third));
    ActiveSessionChanged noBus;
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            noBus = value;
        }));
    assert(noBus.result.kind == CommandResultKind.succeeded, noBus.result.error);
    assert(noBus.newActiveId == third.sessionId, "the bus-less assignment still switched");
    assert(resources.busControl.clears == 1, "no handle, no clear call");
}

@("active delete recovery republishes the actual assignment and returns fresh publication failures")
@system unittest {
    import std.algorithm : canFind;

    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());
    resources.failSkillManifest = true;
    RecoverActiveDelete request;
    request.requestId = "recover-publication-failure";
    request.operationId = "delete-operation";
    request.expectedActiveId = "deleted-session";
    request.successorId = actor.sessions.snapshot().descriptor.sessionId;
    actor.recoverActiveDelete(request);

    ActiveSessionChanged changed;
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            changed = value;
        }));
    assert(changed.result.requestId == request.requestId);
    assert(changed.operationId == request.operationId);
    assert(changed.oldActiveId == request.expectedActiveId);
    assert(changed.newActiveId == request.successorId);
    assert(changed.result.kind == CommandResultKind.failed);
    assert(changed.result.error.canFind("injected skill manifest failure"));

    resources.failSkillManifest = false;
    auto before = changed;
    request.requestId = "recover-publication-success";
    actor.recoverActiveDelete(request);
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            changed = value;
        }));
    assert(before.result.kind == CommandResultKind.failed);
    assert(changed.result.kind == CommandResultKind.succeeded);
    assert(changed.result.requestId == request.requestId);
    assert(changed.newActiveId == actor.sessions.snapshot().descriptor.sessionId);
    assert(changed.session.descriptor.sessionId == request.successorId);
    assert(actor.sessions.snapshot().descriptor.sessionId == request.successorId);

    resources.failSkillManifest = true;
    request.requestId = "recover-different-current";
    request.successorId = "staged-session-that-is-no-longer-current";
    actor.recoverActiveDelete(request);
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            changed = value;
        }));
    assert(changed.result.kind == CommandResultKind.failed);
    assert(changed.result.error.canFind("actual active session does not match"));
    assert(!changed.result.error.canFind("skill manifest failure"));
    assert(changed.newActiveId == actor.sessions.snapshot().descriptor.sessionId);
}

@(
        "active metadata crosses controls at running and stopping boundaries while deletion and display stay gated")
@system unittest {
    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());

    actor.state = AgentLifecycleState.running;
    actor.renameActive(RenameActive("rename-running", "between-step title"));
    ActiveSessionChanged changed;
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            changed = value;
        }));
    assert(changed.operationId == "rename-running");
    assert(changed.result.kind == CommandResultKind.succeeded);
    assert(changed.session.title == "between-step title");
    assert(changed.oldActiveId == changed.newActiveId);
    assert(actor.sessions.snapshot().title == "between-step title");

    actor.state = AgentLifecycleState.stopping;
    actor.setActivePin(SetActivePin("pin-stopping", true));
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            changed = value;
        }));
    assert(changed.operationId == "pin-stopping");
    assert(changed.result.kind == CommandResultKind.succeeded);
    assert(changed.session.title == "between-step title");

    actor.state = AgentLifecycleState.waiting;
    actor.pipelineDisplayActive = true;
    actor.renameActive(RenameActive("rename-display", "must not apply"));
    actor.setActivePin(SetActivePin("pin-display", false));
    foreach (expected; ["rename-display", "pin-display"]) {
        assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
                changed = value;
            }));
        assert(changed.operationId == expected);
        assert(changed.result.kind == CommandResultKind.rejected);
        assert(changed.session.title == "between-step title");
    }
    assert(actor.sessions.snapshot().title == "between-step title");

    StageSuccessor stage;
    stage.requestId = "delete-display";
    stage.operationId = "delete-operation";
    stage.expectedActiveId = "probe-session";
    stage.successor = AgentSessionDescriptor("successor", "/tmp/successor.json");
    actor.stageSuccessor(stage);
    actor.pipelineDisplayActive = false;
    actor.state = AgentLifecycleState.stopping;
    stage.requestId = "delete-stopping";
    actor.stageSuccessor(stage);
    foreach (expected; ["delete-display", "delete-stopping"]) {
        CommandResult rejected;
        assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
                rejected = value;
            }));
        assert(rejected.requestId == expected && rejected.kind == CommandResultKind.rejected);
    }
}

@("a handler failure reaches its protocol's refusal channel instead of ending the actor")
unittest {
    import std.algorithm : canFind;

    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());
    auto replies = new TestPipelineReplies;
    actor.pipelineReplies = replies;
    const currentId = actor.sessions.snapshot().descriptor.sessionId;

    // A metadata command whose stats publication fails: the host must see the
    // unchanged identity and the real error, not a "different session" guess.
    resources.failCurrentStats = true;
    actor.setActivePin(SetActivePin("pin-failure", true));
    actor.renameActive(RenameActive("rename-failure", "renamed"));
    foreach (expected; ["pin-failure", "rename-failure"]) {
        ActiveSessionChanged changed;
        assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
                changed = value;
            }), expected ~ ": no metadata refusal was published");
        assert(changed.operationId == expected && changed.result.requestId == expected);
        assert(changed.result.kind == CommandResultKind.failed);
        assert(changed.result.error.canFind("injected stats failure"), changed.result.error);
        assert(changed.oldActiveId == currentId && changed.newActiveId == currentId,
                "the refusal must report an unchanged identity");
        assert(changed.session.descriptor.sessionId == currentId);
    }
    resources.failCurrentStats = false;

    // A fence and a metric the display cannot apply are rejected on the port
    // the pipeline reads, so neither can be read as satisfied.
    replies.throwOnFence = 1;
    actor.laneFenceAck(LaneFenceAck("agent-a", 1, "display-1", 7, true, null));
    assert(replies.fences.length == 2, "the rejected fence was not published");
    assert(replies.fences[0].accepted && replies.fences[0].lastSequence == 7);
    assert(!replies.fences[1].accepted);
    assert(replies.fences[1].error.canFind("injected fence failure"), replies.fences[1].error);

    replies.throwOnMetric = replies.metrics.length + 1;
    actor.pipelineMetricDelta(PipelineMetricDelta("agent-a", 1, "display-1", "delta-1", null));
    assert(replies.metrics.length == 2, "the rejected metric was not published");
    assert(replies.metrics[1].deltaId == "delta-1" && !replies.metrics[1].accepted);
    assert(replies.metrics[1].error.canFind("injected metric failure"), replies.metrics[1].error);

    // The actor is still alive and still answers after four converted failures.
    actor.stopTurn(StopTurn("stop-after-failures", null));
    CommandResult stopped;
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            stopped = value;
        }));
    assert(stopped.requestId == "stop-after-failures" && stopped.kind == CommandResultKind
            .succeeded);
    actor.clearStopRequest();

    // The remaining conversions are driven directly: their bodies catch every
    // stage failure themselves - that is why the boundary is a backstop - so no
    // injected collaborator reaches it from the message.
    actor.refuseDispatch("attachView", "attach-failure", "injected attach failure");
    CommandResult rejected;
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            rejected = value;
        }));
    assert(rejected.requestId == "attach-failure" && rejected.kind == CommandResultKind.rejected);
    assert(rejected.error.canFind("injected attach failure"), rejected.error);

    actor.refusePipelineDispatch("endPipelineDisplay", "display-end", "injected display failure");
    assert(replies.commands.length == 1, "the pipeline refusal was not published");
    assert(replies.commands[0].requestId == "display-end"
            && replies.commands[0].kind == CommandResultKind.rejected);
    assert(replies.commands[0].error.canFind("injected display failure"));

    AttachmentUnavailable unavailable;
    unavailable.agentId = "agent-a";
    unavailable.attachmentEpoch = 3;
    unavailable.operationId = "op-1";
    unavailable.snapshotId = "snap-1";
    actor.refuseAttachment("viewAckTimeout", unavailable, "injected ack failure");
    AttachmentUnavailable reported;
    assert(host.receiveTimeout(1.dur!"seconds", (AttachmentUnavailable value) {
            reported = value;
        }));
    assert(reported.agentId == "agent-a" && reported.attachmentEpoch == 3);
    assert(reported.operationId == "op-1" && reported.snapshotId == "snap-1");
    assert(reported.error.canFind("injected ack failure"), reported.error);

    actor.refuseActivation("recoverActiveDelete", "delete-op",
            "delete-op-activate", "deleted-session", "injected activation failure");
    ActiveSessionChanged activation;
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            activation = value;
        }));
    assert(activation.operationId == "delete-op");
    assert(activation.result.requestId == "delete-op-activate",
            "the activation result must carry the activation request id");
    assert(activation.result.kind == CommandResultKind.failed);
    assert(activation.oldActiveId == "deleted-session" && activation.newActiveId.length == 0);
    assert(activation.result.error.canFind("injected activation failure"), activation.result.error);

    actor.refuseAssignment("assignSession", "assign-1", "injected assignment failure");
    ActiveSessionChanged assignment;
    assert(host.receiveTimeout(1.dur!"seconds", (ActiveSessionChanged value) {
            assignment = value;
        }));
    assert(assignment.operationId == "assign-1" && assignment.result.requestId == "assign-1");
    assert(assignment.result.kind == CommandResultKind.failed && assignment.newActiveId.length == 0);
    assert(assignment.result.error.canFind("injected assignment failure"));

    // No active run: the backstop answers the request instead of inventing a
    // terminal for a run that does not exist.
    actor.refuseRunStep("startTurn", "injected run failure", "run-request");
    CommandResult runRefusal;
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            runRefusal = value;
        }));
    assert(runRefusal.requestId == "run-request" && runRefusal.kind == CommandResultKind.rejected);
    assert(runRefusal.error.canFind("injected run failure"), runRefusal.error);
}

@(
        "the agent actor is the bus endpoint and a mailbox busDeliver records the batch without answering")
unittest {
    static assert(is(AgentActor : BusEndpoint),
            "AgentActor must implement the bus delivery contract");

    BusBatch batch;
    batch.items = [
        BusBatchItem(id: 1, kind: BusKind.notice, from: BusFrom("root",
                BusRole.supervisor), data: JSONValue(["op": JSONValue("timer")])),
        BusBatchItem(id: 2, kind: BusKind.notice, from: BusFrom("root", BusRole.supervisor))
    ];

    // Through the message table the bus actually uses: the endpoint is reached by a plain `dynSend(addr, "busDeliver", batch)`, whose unqualified types must match exactly.
    auto host = scopedActor;
    auto shell = ActorShell(makeAddress);
    auto actor = new EndpointDispatchActor;
    implActor(actor, &shell);
    dynSend(shell.address, "busDeliver", batch);
    shell.process(Clock.currTime);

    assert(actor.lastBusBatch().items.length == 2,
            "the delivered batch is recorded: " ~ actor.lastBusBatch().items.length.to!string);
    assert(actor.lastBusBatch().items[0].id == 1 && actor.lastBusBatch()
            .items[1].id == 2, "with the batch's own item ids, in order");
    assert(!host.receiveTimeout(Duration.zero, (CommandResult ignored) {
            assert(false, "busDeliver must answer nothing (v1 drops the batch)");
        }), "busDeliver sends no reply");
}

@("a pause of a waiting agent answers succeeded, acks at once and holds a new turn until resume")
unittest {
    import llm.test_util : lockGlobalStopTest, unlockGlobalStopTest;

    lockGlobalStopTest();
    scope (exit)
        unlockGlobalStopTest();
    clearStopAgent();
    scope (exit)
        clearStopAgent();

    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());

    actor.pauseTurn(PauseTurn("msgbus-pause-4", 4));

    CommandResult result;
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            result = value;
        }), "a waiting pause is answered");
    assert(result.requestId == "msgbus-pause-4" && result.kind == CommandResultKind.succeeded,
            "nothing was running: " ~ result.to!string);
    assert(actor.paused, "the delivery hold is set");
    assert(resources.busControl.acks == [4UL], "a pause with no run to stop acks at once");

    actor.startTurn(StartTurn("paused-start", "paused-run", "query"));
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            result = value;
        }));
    assert(result.requestId == "paused-start" && result.kind == CommandResultKind.rejected,
            "no run starts while the hold is set: " ~ result.to!string);
    assert(actor.state == AgentLifecycleState.waiting && actor.activeRunId.length == 0);
    assert(resources.busControl.acks == [4UL], "a refusal acks nothing and a pause acks once");

    actor.resumeFromPause();
    assert(!actor.paused, "the wake clears the hold");
    assert(resources.busControl.acks == [4UL], "a resume is not an ack");

    actor.startTurn(StartTurn("resumed-start", "resumed-run", "query"));
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            result = value;
        }));
    assert(result.requestId == "resumed-start" && result.kind == CommandResultKind.accepted,
            "a resumed agent accepts a new turn again: " ~ result.to!string);
    assert(actor.state == AgentLifecycleState.running && actor.activeRunId == "resumed-run");
}

@("a pause of a running agent takes the stop path and owes its ack until the run stops")
unittest {
    import llm.test_util : lockGlobalStopTest, unlockGlobalStopTest;

    lockGlobalStopTest();
    scope (exit)
        unlockGlobalStopTest();
    clearStopAgent();
    scope (exit)
        clearStopAgent();

    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());
    actor.state = AgentLifecycleState.running;
    actor.activeRunId = "run-live";

    actor.pauseTurn(PauseTurn("msgbus-pause-7", 7));

    CommandResult result;
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            result = value;
        }));
    assert(result.requestId == "msgbus-pause-7" && result.kind == CommandResultKind.accepted,
            "a running pause is accepted: " ~ result.to!string);
    assert(actor.paused, "the delivery hold is set");
    assert(actor.stopRequested(), "the pause took the same stop path as StopTurn");
    assert(actor.state == AgentLifecycleState.stopping);
    assert(resources.busControl.acks.length == 0,
            "the run is still in flight: the ack waits until it has stopped");
}

@("a pause of a stopped agent is rejected and acks nothing")
unittest {
    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());
    actor.state = AgentLifecycleState.stopped;

    actor.pauseTurn(PauseTurn("msgbus-pause-9", 9));

    CommandResult result;
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            result = value;
        }));
    assert(result.requestId == "msgbus-pause-9" && result.kind == CommandResultKind.rejected,
            "a dead agent refuses the pause: " ~ result.to!string);
    assert(!actor.paused, "a refused pause holds nothing");
    assert(resources.busControl.acks.length == 0, "a rejected pause acks nothing");
}

@("a pause sweep on a live agent actor takes the stop path and the release lifts the hold")
unittest {
    import llm.test_util : lockGlobalStopTest, unlockGlobalStopTest;

    lockGlobalStopTest();
    scope (exit)
        unlockGlobalStopTest();
    clearStopAgent();
    scope (exit)
        clearStopAgent();

    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());
    auto shell = ActorShell(makeAddress);
    implActor(actor, &shell); // onSpawn captures self; `start` is ignored outside construction

    // The bus reaches its endpoint by one mailbox put, `busPause(sweepId)`. The endpoint turns the sweep into the same PauseTurn the command client uses.
    dynSend(shell.address, "busPause", 3UL);
    shell.process(Clock.currTime);
    shell.process(Clock.currTime);

    assert(actor.stopRequested(), "the sweep took the same interrupt path as StopTurn");
    assert(actor.paused, "the delivery hold is set");
    assert(resources.busControl.acks == [3UL], "a waiting agent acks the sweep at once");
    CommandResult result;
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            result = value;
        }), "the pause is answered");
    assert(result.requestId == "msgbus-pause-3" && result.kind == CommandResultKind.succeeded,
            "the sweep arrived as PauseTurn: " ~ result.to!string);

    // The release travels the same way: `busResume()` clears the hold it set.
    dynSend(shell.address, "busResume");
    shell.process(Clock.currTime);
    shell.process(Clock.currTime);
    assert(!actor.paused, "busResume clears the pause hold");
}

@("a resume clears the pause hold without starting a turn, and repeated resumes start nothing")
unittest {
    import llm.test_util : lockGlobalStopTest, unlockGlobalStopTest;

    lockGlobalStopTest();
    scope (exit)
        unlockGlobalStopTest();
    clearStopAgent();
    scope (exit)
        clearStopAgent();

    auto host = scopedActor;
    auto resources = makeModelProbeResources();
    auto actor = makeModelProbeActor(resources, host.address());

    actor.pauseTurn(PauseTurn("msgbus-pause-5", 5));
    CommandResult result;
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            result = value;
        }));
    assert(actor.paused && actor.state == AgentLifecycleState.waiting);

    // Nothing is queued behind the pause: the lift starts no turn.
    actor.resumeFromPause();
    assert(!actor.paused, "the wake clears the hold");
    assert(actor.state == AgentLifecycleState.waiting
            && actor.activeRunId.length == 0, "a resume starts no turn by itself");

    // Two resumes in a row are one hold cleared, not two turns.
    actor.resumeFromPause();
    actor.resumeFromPause();
    assert(actor.state == AgentLifecycleState.waiting
            && actor.activeRunId.length == 0, "a second resume starts nothing more");
    assert(!host.receiveTimeout(Duration.zero, (TurnTerminal ignored) {
            assert(false, "a resume must not start a turn");
        }), "no turn ran");
    assert(resources.busControl.acks == [5UL], "a resume is not an ack");

    actor.startTurn(StartTurn("after-resume", "after-resume-run", "query"));
    assert(host.receiveTimeout(1.dur!"seconds", (CommandResult value) {
            result = value;
        }));
    assert(result.requestId == "after-resume" && result.kind == CommandResultKind.accepted,
            "a fresh turn is accepted once the hold is lifted: " ~ result.to!string);
    assert(actor.state == AgentLifecycleState.running);
}
