/// Real actor tests for execution-path ownership and one-continuation scheduling.
module llm.agent.actor_tests;

version (unittest) {
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;
    import core.time : Duration, MonoTime;
    import std.algorithm : canFind, filter, map;
    import std.traits : Parameters;
    import std.array : array;
    import std.datetime : Clock, dur;
    import std.json : JSONValue, parseJSON;

    import llm.agent;
    import llm.agent.actor;
    import llm.agent.protocol;
    import llm.agent.session_port : AgentSessionDescriptor, AgentSessionPort,
        SessionCommitResult, SessionLoadResult, SessionMetaSnapshot;
    import llm.agent.stats : SkillManifestSnapshot;
    import llm.agent.telemetry : AgentTelemetry, AgentTelemetrySnapshot, SnapshotResendReason;
    import llm.app_agent.pipeline_invocation : ActorPipelineControlPort,
        PipelineInvocationResult, StandardPipelineInvocationFactory;
    import llm.chat : Chat, Message, Role, ToolMessage, ToolResponse;
    import llm.common.embedder : Embedder;
    import llm.config : EmbedConfig, LlmConfig, RagConfig, RagDatabaseConfig;
    import llm.metric.monitor : MetricMonitor;
    import llm.pipeline : PipelineResult;
    import llm.rag.access : OwnedRagAccess, RagAccess, RagAccessFactory, ServiceLifetimeRegistry;
    import llm.rag.dialogue_index : DialogueIndex;
    import llm.rag.rag : RAG;
    import llm.rag.reasoning_index : ReasoningIndex, loadReasoningPrompt;
    import llm.skill : SkillManager, makeSkillManager;
    import llm.summary_agent : SummaryAgent;
    import llm.test_util : TestEmbedder, testArea;
    import llm.tool_call : ParamDescription;
    import llm.tool_call.async_port : MsgbusControl;
    import llm.tui : PipelineLaneCommands;
    import llm.tui.view_receiver : PipelineLaneAcknowledgments;
    import llm.types : IStreamCallback, ProcessResult;
    import my.actor;
    import my.actor.channel : Channel;
    import my.actor.registration : isMessageMethod;
    import my.actor.system_msg : DownMsg;
    import my.filter : ReFilter;
    import my.path : AbsolutePath, Path;

    private struct ControlledSpawned {
        bool armed;
    }

    private struct ControlledInitialState {
        string marker;
        AgentInitialState state;
    }

    private struct ControlledRunAccepted {
        string runId;
        bool accepted;
    }

    private struct ControlledProcessEntered {
        size_t ordinal;
    }

    private struct ControlledStep {
        ProcessResult.Status status;
    }

    private struct ControlledStatus {
        string marker;
        AgentActorStatus status;
        size_t processCount;
    }

    /// One read of the agent's batch and transcript, taken on the actor thread.
    private struct ControlledBatchState {
        string marker;
        AgentActorStatus status;
        size_t processCount;
        size_t messageCount;
        size_t toolMessages;
        size_t toolResponses;
        int recoveryStrikes;
        string[] answers;
        bool open;
        bool complete;
    }

    private void sendTest(T)(WeakAddress target, string method, T message) nothrow {
        try
            dynSend(target, method, message);
        catch (Exception e)
            assert(false, e.msg);
    }

    private final class ConstructionLog {
        private Mutex mutex;
        private Thread actorThread;
        private string[] conflictedStages;
        private string[] stages_;
        private size_t configCopies;
        private bool configStorageDistinct = true;

        this() {
            mutex = new Mutex;
        }

        void record(string stage) {
            synchronized (mutex) {
                auto current = Thread.getThis;
                if (actorThread is null)
                    actorThread = current;
                else if (actorThread !is current)
                    conflictedStages ~= stage;
                stages_ ~= stage;
            }
        }

        void recordConfig(const void* source, const void* copy) {
            synchronized (mutex) {
                ++configCopies;
                if (source is copy)
                    configStorageDistinct = false;
            }
        }

        bool validOnOneNonCallerThread(Thread caller, string[] required) {
            synchronized (mutex) {
                if (actorThread is null || actorThread is caller || conflictedStages.length)
                    return false;
                foreach (stage; required) {
                    if (!stages_.canFind(stage))
                        return false;
                }
                return configCopies == 1 && configStorageDistinct;
            }
        }
    }

    private final class RunGate {
        private Mutex mutex;
        private Condition changed;
        private size_t entered;
        private bool firstRelease;

        this() {
            mutex = new Mutex;
            changed = new Condition(mutex);
        }

        size_t noteEntered() {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            ++entered;
            changed.notifyAll();
            return entered;
        }

        void holdFirstUntilReleased() {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            while (!firstRelease) {
                if (!changed.wait(10.dur!"seconds"))
                    assert(firstRelease, "timed out waiting to release the first process step");
            }
        }

        void rearm() {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            firstRelease = false;
        }

        void releaseFirst() {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            firstRelease = true;
            changed.notifyAll();
        }

        size_t count() {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            return entered;
        }
    }

    private final class OwnerLog {
        private Mutex mutex;
        private OwnedRagAccess[] owners;
        private Thread[] constructionThreads;

        this() {
            mutex = new Mutex;
        }

        void record(OwnedRagAccess owner) {
            synchronized (mutex) {
                owners ~= owner;
                constructionThreads ~= Thread.getThis;
            }
        }

        bool distinctOwnersConstructedOn(Thread first, Thread second) {
            synchronized (mutex) {
                return owners.length == 2 && owners[0]!is owners[1]
                    && constructionThreads[0] is first && constructionThreads[1] is second;
            }
        }
    }

    private final class ControlTrace {
        string[] events;
    }

    private final class FixtureSessionPort : AgentSessionPort {
        ConstructionLog log;
        ControlTrace trace;
        size_t saveCalls;
        size_t remainingSaveFailures;
        AgentSessionDescriptor lastSavedDescriptor;
        JSONValue lastSavedDocument;
        AgentSessionDescriptor[] savedDescriptors;
        JSONValue[] savedDocuments;
        SessionMetaSnapshot lastSavedMeta;
        /// Meta candidate of every `save`, in call order - one entry per commit attempt.
        SessionMetaSnapshot[] savedMetas;
        /// Meta candidate of every `save` that landed, in call order - failed attempts excluded.
        SessionMetaSnapshot[] landedMetas;
        string loadError;
        size_t loadCalls;
        size_t createFreshCalls;
        char[] titleStorage;
        char[] previewStorage;
        char[] sessionIdStorage;
        char[] absolutePathStorage;
        JSONValue extraStorage;
        /// Per-session marker seed. A missing entry falls back to `extraStorage`.
        JSONValue[string] extraBySessionId;
        JSONValue documentStorage;

        this() {
            titleStorage = "stored session".dup;
            previewStorage = "stored preview".dup;
            extraStorage = parseJSON(`{"next_turn_id":1,"nested":{"label":"original"}}`);
            documentStorage = parseJSON(`{"messages":[]}`);
        }

        override SessionLoadResult load(AgentSessionDescriptor descriptor) {
            if (log !is null)
                log.record("sessionLoad");
            ++loadCalls;
            sessionIdStorage = descriptor.sessionId.dup;
            absolutePathStorage = descriptor.absolutePath.dup;
            SessionLoadResult result;
            result.requested = descriptor;
            result.meta.descriptor = descriptor;
            result.meta.descriptor.sessionId = sessionIdStorage.idup;
            result.meta.descriptor.absolutePath = absolutePathStorage.idup;
            result.meta.title = titleStorage.idup;
            result.meta.preview = previewStorage.idup;
            result.meta.extra = extraStorage;
            if (auto seeded = descriptor.sessionId in extraBySessionId)
                result.meta.extra = *seeded;
            result.document = documentStorage;
            result.error = loadError;
            return result;
        }

        override SessionCommitResult save(AgentSessionDescriptor descriptor,
                SessionMetaSnapshot current, JSONValue document) {
            lastSavedMeta = current;
            savedMetas ~= current;
            if (trace !is null)
                trace.events ~= "save";
            ++saveCalls;
            lastSavedDescriptor = descriptor;
            lastSavedDocument = parseJSON(document.toString());
            savedDescriptors ~= descriptor;
            savedDocuments ~= parseJSON(document.toString());
            SessionCommitResult result;
            result.meta = current;
            if (remainingSaveFailures > 0) {
                --remainingSaveFailures;
                result.error = "injected save failure";
                return result;
            }
            result.changed = true;
            landedMetas ~= current;
            return result;
        }

        override SessionCommitResult renameActive(AgentSessionDescriptor descriptor, string title) {
            return SessionCommitResult.init;
        }

        override SessionLoadResult createFresh() {
            ++createFreshCalls;
            SessionLoadResult result;
            result.error = "unexpected createFresh call";
            return result;
        }
    }

    private final class ControlledActorAgent : Agent {
        /// One queued batch dispatch: the process ordinal it belongs to, and the single call it dispatches.
        /// The call goes pending with `callId`, which the test provides because the production source of ids is the port.
        struct PendingDispatch {
            size_t ordinal;
            string toolName;
            string toolCallId;
            ulong callId;
            bool finish;
            bool dispatched;
        }

        ProcessResult[] canned;
        PendingDispatch[] dispatches;
        RunGate runGate;
        WeakAddress supervisor;
        ControlTrace trace;
        size_t compressionCalls;
        bool hasNextCompression;
        bool recordResultChat;
        bool rewriteNextCompression;
        bool completeOnNextProcess;
        bool throwOnNextCompression;
        SummaryAgent.CompressResult nextCompression;

        this(LlmConfig conf, SkillManager skills, MetricMonitor monitor, RagAccess ragAccess) {
            super("main", conf, skills, monitor, ragAccess, ReFilter.init);
        }

        override ProcessResult process(bool delegate() interrupt) @trusted nothrow {
            assert(runGate !is null, "the controlled actor requires a run gate");
            try {
                auto ordinal = runGate.noteEntered();
                if (trace !is null)
                    trace.events ~= "process";
                sendTest(supervisor, "controlledProcessEntered",
                        ControlledProcessEntered(ordinal));
                if (ordinal == 1)
                    runGate.holdFirstUntilReleased();
                assert(canned.length >= ordinal,
                        "the actor requested an unconfigured process result");
                auto result = canned[ordinal - 1];
                if (completeOnNextProcess) {
                    completeOnNextProcess = false;
                    taskDone_ = true;
                }
                foreach (ref dispatch; dispatches) {
                    if (dispatch.ordinal == ordinal && !dispatch.dispatched)
                        dispatchPendingBatch(dispatch);
                }
                if (recordResultChat) {
                    import std.conv : text;

                    chat.add(Message(Role.assistant, false, "actor result " ~ ordinal.text, null));
                    result.chat = chat.lastResponses;
                    chat.resetResponseIndex();
                }
                return result;
            } catch (Exception e) {
                assert(false, e.msg);
            }
        }

        // Dispatches one call through the production path, so the batch a scenario suspends on is the batch the agent really builds.
        // `finish` is the completion tool's effect: the task is done while the batch is still open.
        private void dispatchPendingBatch(ref PendingDispatch dispatch) {
            import std.conv : to;

            StreamResponse.ToolCall[long] calls;
            calls[0] = StreamResponse.ToolCall(id: dispatch.toolCallId, name: dispatch.toolName,
                    arguments: `{"callId":` ~ dispatch.callId.to!string ~ `}`);
            if (dispatch.finish) {
                taskDone_ = true;
                taskDoneMessage_ = "the fixture finished";
            }
            handleToolCalls(null, calls);
            dispatch.dispatched = true;
            assert(hasOpenBatch(), "a queued fixture batch has to leave the turn suspended");
        }

        override SummaryAgent.CompressResult compress(double threshold = 0.9,
                bool force = false, SummaryAgent.ProgressCallback callback = null) {
            ++compressionCalls;
            if (throwOnNextCompression) {
                throwOnNextCompression = false;
                throw new Exception("injected compression failure");
            }
            if (trace !is null)
                trace.events ~= "compress";
            if (callback !is null)
                callback(1, 1, "controlled");
            if (!hasNextCompression)
                return SummaryAgent.CompressResult.init;
            auto result = nextCompression;
            hasNextCompression = false;
            if (rewriteNextCompression)
                chat.clear();
            rewriteNextCompression = false;
            return result;
        }
    }

    private final class RecordingPresentation : AgentPresentation {
        ControlTrace trace;
        string failStage;

        this(ControlTrace trace) {
            this.trace = trace;
        }

        private void record(string stage, string event = null) {
            trace.events ~= event.length == 0 ? stage : stage ~ ":" ~ event;
            if (failStage != stage)
                return;
            failStage = null;
            throw new Exception("injected " ~ stage ~ " failure");
        }

        override void beginQuery(string query) {
            record("query", query);
        }

        override void resumeTurn() {
            record("resume");
        }

        override void observeResult(ProcessResult result) {
            record("observer");
        }

        override void replaceCompressedHistory() {
            record("replace");
        }

        override void clearThread() {
            record("threadClear");
        }

        override void clearPipeline() {
            record("pipelineClear");
        }

        override void closeRun(bool stopped) {
            record("close", stopped ? "stopped" : "unfinished");
        }

        override void notice(string text) {
            record("notice", text);
        }

        override void afterRun() {
            record("afterRun");
        }

        void progress() {
            trace.events ~= "progress";
        }
    }

    private final class ControlledCancellation {
        bool requested;

        void request() nothrow {
            requested = true;
        }

        void clear() nothrow {
            requested = false;
        }

        bool isRequested() nothrow {
            return requested;
        }
    }

    /// The participant-side bus control handle the fixture agent is given: records the pause acks the actor sends through `msgbusControl().pauseAck(sweepId)`.
    private final class RecordingMsgbusControl : MsgbusControl {
        ulong[] acks;
        size_t summaries;
        size_t counterAsks;

        override void attach(WeakAddress endpoint) @safe {
        }

        override void pauseAck(ulong sweepId) @safe {
            acks ~= sweepId;
        }

        override void clear() @safe {
        }

        override void requestPendingSummary(string sessionId) @safe {
            ++summaries;
        }

        override void requestCounters() @safe {
            ++counterAsks;
        }
    }

    private final class ControlledLocalResources : StandardAgentLocalResources {
        string failureMode;
        size_t remainingAssignedLoadFailures;

        this(Agent agent, LlmConfig config,
                RagAccess ragAccess, void delegate(ProcessResult) resultObserver,
                SummaryAgent.ProgressCallback compressCallback,
                ControlledCancellation cancellation,
                DialogueIndex dialogueIndex, ReasoningIndex reasoningIndex,
                AgentPresentation presentation) {
            super(agent, config, ragAccess, resultObserver, compressCallback,
                    &cancellation.isRequested, dialogueIndex, reasoningIndex, presentation);
        }

        override void loadAssignedSession(JSONValue document, string sessionId) {
            if (remainingAssignedLoadFailures > 0) {
                --remainingAssignedLoadFailures;
                throw new Exception("injected assigned-session activation failure");
            }
            super.loadAssignedSession(document, sessionId);
        }

        override AgentInitialState initialStateSnapshot() {
            if (failureMode == "projection") {
                failureMode = null;
                throw new Exception("injected assigned-session projection failure");
            }
            return super.initialStateSnapshot();
        }

        override SkillManifestSnapshot skillManifest(string agentId) {
            if (failureMode == "metadata") {
                failureMode = null;
                throw new Exception("injected assigned-session metadata failure");
            }
            return super.skillManifest(agentId);
        }

        override void clearHistory() {
            if (failureMode == "clearHistory") {
                failureMode = null;
                throw new Exception("injected clear history failure");
            }
            super.clearHistory();
        }

        override void beginRun() {
            if (failureMode == "setup") {
                failureMode = null;
                throw new Exception("injected setup failure");
            }
            super.beginRun();
        }

        override ProcessResult advance(out bool keepRunning,
                void delegate(ProcessResult) resultObserver) {
            if (failureMode == "advance") {
                failureMode = null;
                throw new Exception("injected advance failure");
            }
            auto result = super.advance(keepRunning, resultObserver);
            if (failureMode == "decision") {
                failureMode = null;
                throw new Exception("injected decision failure");
            }
            return result;
        }

        override bool taskDone() {
            if (failureMode == "taskDone") {
                failureMode = null;
                throw new Exception("injected taskDone decision failure");
            }
            return super.taskDone();
        }
    }

    private final class FixtureResourceFactory : AgentResourceFactory {
        private System* sys;
        private RagAccessFactory ragFactory;
        private ConstructionLog log;
        private WeakAddress supervisor;
        private AbsolutePath area;
        private bool includeIndices;
        private bool failConstruction;
        ProcessResult[] canned;
        RunGate runGate;
        ControlTrace trace;
        RecordingPresentation presentation;
        ControlledLocalResources controlledResources;
        ControlledActorAgent controlledAgent;
        MetricMonitor mainMonitor;
        RunGate continuationGate;
        ControlledCancellation cancellation;
        RecordingMsgbusControl msgbusControl;

        this(System* sys, RagAccessFactory ragFactory, ConstructionLog log, WeakAddress supervisor,
                AbsolutePath area, bool includeIndices = false, bool failConstruction = false) {
            this.sys = sys;
            this.ragFactory = ragFactory;
            this.log = log;
            this.supervisor = supervisor;
            this.area = area;
            this.includeIndices = includeIndices;
            this.failConstruction = failConstruction;
            trace = new ControlTrace;
            presentation = new RecordingPresentation(trace);
            continuationGate = new RunGate;
            cancellation = new ControlledCancellation;
        }

        override RagAccessFactory ragAccessFactory() {
            return ragFactory;
        }

        override LlmConfig copyConfigOnAgentThread(LlmConfig source) {
            log.record("config");
            auto conf = makeAgentTestConfig("llmfun/config/prompt");
            conf.codeModels[0].display = "test-code-model";
            conf.dataDir = area;
            conf.dialogueDir = (area ~ "dialogue").AbsolutePath;
            log.recordConfig(source.codeModels.ptr, conf.codeModels.ptr);
            return conf;
        }

        override AgentLocalResources createOnAgentThread(AgentBootstrap bootstrap,
                RagAccess ragAccess, WeakAddress agentAddress) {
            log.record("resourceFactory");
            if (failConstruction)
                throw new Exception("injected resource construction failure");
            auto conf = bootstrap.config;
            log.record("skills");
            auto skills = makeSkillManager(conf);
            log.record("monitor");
            auto monitor = new MetricMonitor(conf.dataDir ~ "monitor.jsonl");
            mainMonitor = monitor;
            log.record("agent");
            auto agent = new ControlledActorAgent(conf, skills, monitor, ragAccess);
            agent.canned = canned;
            agent.runGate = runGate;
            agent.supervisor = supervisor;
            agent.trace = trace;
            controlledAgent = agent;
            log.record("prompt");
            agent.setSystemPrompt(conf.getPrompt(skillManager: skills,
                    promptName: conf.agentPrompt, addSkills: true));
            msgbusControl = new RecordingMsgbusControl;
            agent.toolContext().setMsgbusControl(msgbusControl);

            DialogueIndex dialogue;
            ReasoningIndex reasoning;
            if (includeIndices) {
                auto dialogueRagCfg = RagConfig(windowOverlapPercent: 10,
                        nBatch: 1, maxChunksPerTopic: 512);
                log.record("reasoningPrompt");
                auto reasoningPrompt = loadReasoningPrompt(conf);
                log.record("dialogue");
                dialogue = new DialogueIndex(conf.dialogueDir.AbsolutePath,
                        conf.embedConfig, dialogueRagCfg, sys, (EmbedConfig _) {
                    return cast(Embedder) new TestEmbedder;
                }, conf.summaryModel, reasoningPrompt, null, agentAddress);
                agent.addCompressionCheckpointListener(&dialogue.onCheckpoint);
                agent.toolContext().setDialogueIndex(dialogue);
                log.record("reasoning");
                reasoning = new ReasoningIndex(conf.dialogueDir.AbsolutePath,
                        conf.summaryModel, dialogue.worker.weakRef);
                agent.addCompressionCheckpointListener(&reasoning.onCheckpoint);
                agent.toolContext().setReasoningIndex(reasoning);
            }

            void delegate(ProcessResult) observer;
            if (!supervisor.empty) {
                observer = (ProcessResult result) {
                    sendTest(supervisor, "controlledStep", ControlledStep(result.status));
                };
            }
            log.record("runDriver");
            controlledResources = new ControlledLocalResources(agent, conf,
                    ragAccess, observer, (size_t current, size_t total, string status) {
                presentation.progress();
            }, cancellation, dialogue, reasoning, presentation);
            return controlledResources;
        }
    }

    /// A callee whose death is the trigger: one message method keeps it alive until the exit arrives.
    private final class DeathProbe {
        void ping() {
        }
    }

    private final class TerminationObserver {
        private WeakAddress supervisor;

        this(WeakAddress supervisor) {
            this.supervisor = supervisor;
        }

        void onDownMessage(DownMsg message) {
            sendTest(supervisor, "controlledDown", message);
        }
    }

    private struct ControlledSnapshotOffer {
        AgentViewSnapshot snapshot;
    }

    private final class ControlledViewActor : PipelineLaneCommands {
        private WeakAddress observer;
        private WeakAddress agent;
        private RunGate ackGate;

        this(WeakAddress observer, WeakAddress agent, RunGate ackGate) {
            this.observer = observer;
            this.agent = agent;
            this.ackGate = ackGate;
        }

        void bindAgent(WeakAddress address) {
            agent = address;
        }

        void pipelineLane(PipelineLaneEnvelope envelope) {
            sendTest(observer, "controlledPipelineLane", envelope);
        }

        void pipelineLaneFence(PipelineLaneFence fence, WeakAddress acknowledgmentDestination) {
            auto ack = LaneFenceAck(fence.agentId, fence.attachmentEpoch,
                    fence.displayId, fence.lastSequence, true);
            Channel!PipelineLaneAcknowledgments(acknowledgmentDestination, null).laneFenceAck(ack);
        }

        LaneFenceAck pipelineLaneFenceRequest(PipelineLaneFence fence) {
            return LaneFenceAck(fence.agentId, fence.attachmentEpoch,
                    fence.displayId, fence.lastSequence, true);
        }

        void snapshotOffer(AgentViewSnapshot snapshot) {
            sendTest(observer, "controlledSnapshotOffer", ControlledSnapshotOffer(snapshot));
            ackGate.holdFirstUntilReleased();
            auto ack = SnapshotAck(snapshot.agentId, snapshot.attachmentEpoch,
                    snapshot.operationId, snapshot.snapshotId,
                    snapshot.projectionRevision, true, null);
            sendTest(agent, "snapshotAck", ack);
        }

        void lifecycleControl(LifecycleControl control) {
            auto ack = ReadyAck(control.agentId, control.attachmentEpoch, control.operationId, control.runId,
                    control.terminalId, control.displayId,
                    control.projectionRevision, control.kind, true, null);
            sendTest(agent, "readyAck", ack);
        }
    }

    private struct ControlledScheduleArmed {
        ulong ordinal;
    }

    private struct ControlledSchedulePaused {
        ulong ordinal;
        AgentActorStatus status;
        bool stopTriggered;
    }

    private struct ControlledControlState {
        string marker;
        AgentActorStatus status;
        string[] events;
        JSONValue document;
        AgentSessionDescriptor lastSavedDescriptor;
        JSONValue lastSavedDocument;
        AgentSessionDescriptor[] savedDescriptors;
        JSONValue[] savedDocuments;
        SessionMetaSnapshot lastSavedMeta;
        /// Meta candidate of every `save` this agent made, in call order.
        SessionMetaSnapshot[] savedMetas;
        size_t processCount;
        size_t saveCount;
        size_t compressionCount;
        size_t terminalCount;
        size_t successfulTerminalCount;
        size_t statsPublicationCount;
        AgentStats lastStats;
        bool stopTriggered;
        ulong[] msgbusAcks;
    }

    private struct ControlledToolSnapshot {
        string marker;
        string[] poolNames;
        string[] toolNames;
    }

    /// Receives the constructed test actor, so a test can call its message
    /// methods directly after the actor has stopped.
    private final class ActorCapture {
        ControlledAgentActor actor;
    }

    private final class ControlledAgentActor : AgentActor {
        private WeakAddress observer;
        private RunGate observedRunGate;
        private FixtureResourceFactory observedFactory;
        private FixtureSessionPort observedSessions;
        private bool deferStart;
        private ulong pauseOrdinal;
        private ulong scheduleCount;
        private bool failContinuationSend;
        private bool failStats;
        private bool failHost;
        private size_t terminalCount;
        private size_t successfulTerminalCount;
        private size_t statsPublicationCount;
        private AgentStats lastStats;

        this(AgentResourceFactory resources, AgentSessionPort sessions,
                AgentBootstrap bootstrap, WeakAddress supervisor, bool deferStart = false,
                PipelineControlReplyPort pipelineReplies = null,
                AgentTelemetry telemetry = null, ActorCapture capture = null) {
            super(resources, sessions, bootstrap, supervisor, pipelineReplies, telemetry);
            observer = supervisor;
            observedFactory = cast(FixtureResourceFactory) resources;
            observedSessions = cast(FixtureSessionPort) sessions;
            if (observedFactory !is null)
                observedRunGate = observedFactory.runGate;
            this.deferStart = deferStart;
            if (capture !is null)
                capture.actor = this;
        }

        override void requestStop() nothrow {
            observedFactory.cancellation.request();
        }

        override void clearStopRequest() nothrow {
            observedFactory.cancellation.clear();
        }

        override bool stopRequested() nothrow {
            return observedFactory.cancellation.isRequested();
        }

        override void onSpawn(ActorRef self) nothrow {
            if (!deferStart) {
                super.onSpawn(self);
                return;
            }
            // A harness that cannot arm its own controlled spawn cannot run
            // the scenario, so the failure is fatal to this thread.
            try {
                captureSelf(self);
                sendTest(observer, "controlledSpawned", ControlledSpawned(true));
            } catch (Exception e)
                assert(false, "controlled spawn failed: " ~ e.msg);
        }

        void startAfterMonitor() {
            start();
        }

        /// Report the agent's live tool pool and model-facing tool names from
        /// the actor thread, ordered behind every earlier message.
        void reportTools(string marker) {
            ControlledToolSnapshot snapshot;
            snapshot.marker = marker;
            auto agent = observedFactory.controlledAgent;
            if (agent !is null) {
                foreach (f; agent.toolContext().pool)
                    snapshot.poolNames ~= f.name;
                foreach (t; agent.tools)
                    snapshot.toolNames ~= t["function"]["name"].str;
            }
            sendTest(observer, "controlledToolSnapshot", snapshot);
        }

        void reportInitialState(string marker) {
            sendTest(observer, "controlledInitialState",
                    ControlledInitialState(marker, initialStateSnapshot()));
        }

        void startControlledRun(string runId) {
            auto accepted = beginRun(runId);
            sendTest(observer, "controlledRunAccepted", ControlledRunAccepted(runId, accepted));
        }

        void drainAfterNextAdvance() {
            drainAfterCurrentAdvance();
        }

        void drain() {
            beginDraining();
        }

        void reportStatus(string marker) {
            auto processCount = observedRunGate is null ? 0 : observedRunGate.count();
            sendTest(observer, "controlledStatus", ControlledStatus(marker,
                    statusSnapshot(), processCount));
        }

        void armSchedulePause(ulong ordinal) {
            observedFactory.continuationGate.rearm();
            pauseOrdinal = ordinal;
            sendTest(observer, "controlledScheduleArmed", ControlledScheduleArmed(ordinal));
        }

        void failNextContinuationSend() {
            failContinuationSend = true;
            sendTest(observer, "controlledScheduleArmed", ControlledScheduleArmed(0));
        }

        override void beforeContinuationSend() {
            ++scheduleCount;
            if (failContinuationSend) {
                failContinuationSend = false;
                throw new Exception("injected resumed continuation send failure");
            }
            if (scheduleCount != pauseOrdinal)
                return;
            pauseOrdinal = 0;
            sendTest(observer, "controlledSchedulePaused",
                    ControlledSchedulePaused(scheduleCount, statusSnapshot(), stopRequested()));
            observedFactory.continuationGate.holdFirstUntilReleased();
        }

        void queueResult(ProcessResult.Status status) {
            observedFactory.controlledAgent.canned ~= ProcessResult(status: status);
        }

        /// Queue a result that ends the turn: the next process step reports the task as done.
        void completeResult(ProcessResult.Status status) {
            observedFactory.controlledAgent.canned ~= ProcessResult(status: status);
            observedFactory.controlledAgent.completeOnNextProcess = true;
        }

        /// Queues a one-call batch for `ordinal`: the call goes pending with `callId`, and `finish` makes the call complete the task first.
        void queuePendingBatch(size_t ordinal, string toolName, string toolCallId,
                ulong callId, bool finish) {
            auto agent = observedFactory.controlledAgent;
            agent.dispatches ~= ControlledActorAgent.PendingDispatch(ordinal,
                    toolName, toolCallId, callId, finish);
        }

        /// Latches the stop flag without ending the turn - what the shell's interrupt does while a shutdown is being prepared.
        void latchStop() {
            requestStop();
        }

        /// Reports the batch state and the transcript as they are now.
        void reportBatchState(string marker) {
            import std.sumtype : match;

            auto agent = observedFactory.controlledAgent;
            ControlledBatchState state;
            state.marker = marker;
            state.status = statusSnapshot();
            state.processCount = observedRunGate is null ? 0 : observedRunGate.count();
            state.open = agent.hasOpenBatch();
            state.complete = agent.batchComplete();
            state.recoveryStrikes = agent.continueStrikes;
            state.messageCount = agent.chat.getMessages.length;
            foreach (message; agent.chat.getMessages) {
                message.match!((ToolMessage tool) { ++state.toolMessages; }, (ToolResponse response) {
                    ++state.toolResponses;
                    state.answers ~= response.content;
                }, (_) {});
            }
            sendTest(observer, "controlledBatchState", state);
        }

        void seedHistory(string query) {
            observedFactory.controlledResources.appendQuery(query);
        }

        void injectFailure(string stage) {
            if (stage == "stats") {
                failStats = true;
            } else if (stage == "host") {
                failHost = true;
            } else if (stage == "observer" || stage == "close" || stage == "threadClear"
                    || stage == "replace" || stage == "notice" || stage == "afterRun") {
                observedFactory.presentation.failStage = stage;
            } else {
                observedFactory.controlledResources.failureMode = stage;
            }
        }

        void failSaves(size_t count) {
            observedSessions.remainingSaveFailures = count;
        }

        void failAssignedLoads(size_t count) {
            observedFactory.controlledResources.remainingAssignedLoadFailures = count;
        }

        void failCompression() {
            observedFactory.controlledAgent.throwOnNextCompression = true;
        }

        void queueCompression(bool rewrite) {
            auto agent = observedFactory.controlledAgent;
            agent.hasNextCompression = true;
            agent.rewriteNextCompression = rewrite;
            if (rewrite) {
                agent.nextCompression.compressed = true;
                agent.nextCompression.originalLength = 3;
                agent.nextCompression.newLength = 1;
                agent.nextCompression.newContextSize = 7;
            } else {
                agent.nextCompression = SummaryAgent.CompressResult.init;
            }
        }

        void clearControlTrace() {
            observedFactory.trace.events = null;
        }

        override void publishStats(AgentStats stats) {
            ++statsPublicationCount;
            lastStats = stats;
            if (failStats) {
                failStats = false;
                throw new Exception("injected stats publication failure");
            }
            super.publishStats(stats);
        }

        override void publishTerminal(TurnTerminal terminal) {
            ++terminalCount;
            if (failHost) {
                failHost = false;
                throw new Exception("injected terminal publication failure");
            }
            super.publishTerminal(terminal);
            ++successfulTerminalCount;
        }

        void reportControlState(string marker) {
            ControlledControlState state;
            state.marker = marker;
            state.status = statusSnapshot();
            state.events = observedFactory.trace.events.dup;
            state.document = initialStateSnapshot().document;
            state.lastSavedDescriptor = observedSessions.lastSavedDescriptor;
            state.lastSavedDocument = parseJSON(observedSessions.lastSavedDocument.toString());
            state.savedDescriptors = observedSessions.savedDescriptors.dup;
            state.savedDocuments = observedSessions.savedDocuments.dup;
            state.lastSavedMeta = observedSessions.lastSavedMeta;
            state.savedMetas = observedSessions.savedMetas.dup;
            state.processCount = observedRunGate is null ? 0 : observedRunGate.count();
            state.saveCount = observedSessions.saveCalls;
            state.compressionCount = observedFactory.controlledAgent.compressionCalls;
            state.terminalCount = terminalCount;
            state.successfulTerminalCount = successfulTerminalCount;
            state.statsPublicationCount = statsPublicationCount;
            state.lastStats = lastStats;
            state.stopTriggered = stopRequested();
            state.msgbusAcks = observedFactory.msgbusControl is null
                ? null : observedFactory.msgbusControl.acks.dup;
            sendTest(observer, "controlledControlState", state);
        }
    }

    private AgentBootstrap makeBootstrap(string agentId) {
        AgentBootstrap bootstrap;
        bootstrap.agentId = agentId;
        bootstrap.initialSession.sessionId = "20260101-000000-abcd";
        bootstrap.initialSession.absolutePath = "/tmp/" ~ agentId ~ ".json";
        bootstrap.config = makeAgentTestConfig("llmfun/config/prompt");
        return bootstrap;
    }

    private JSONValue makeStoredSessionDocument() {
        Chat chat;
        chat.addUserQuery("stored question");
        chat.add(Message(Role.assistant, false, "stored answer", null));
        JSONValue call;
        call["id"] = "call-1";
        call["type"] = "function";
        call["function"] = parseJSON(`{"name":"stored_tool","arguments":{"path":"a.d"}}`);
        chat.add(ToolMessage("", JSONValue([call])));
        chat.add(ToolResponse("stored tool result", "call-1", "stored_tool", true));
        return chat.toSaveJson();
    }

    private RagAccessFactory makeRagFactory(OwnerLog owners, AbsolutePath area) {
        return new RagAccessFactory({
            auto raw = new RAG(new TestEmbedder,
                RagDatabaseConfig(area ~ "owner.sqlite3", "actor test"), null);
            auto owner = new OwnedRagAccess(raw);
            owners.record(owner);
            return owner;
        });
    }

    private TypedAddress!ControlledAgentActor spawnControlActor(System* sys,
            WeakAddress supervisor, AbsolutePath area, string agentId,
            out FixtureResourceFactory resources, out FixtureSessionPort sessions,
            out RunGate gate, AgentTelemetry telemetry = null) {
        auto owners = new OwnerLog;
        auto construction = new ConstructionLog;
        sessions = new FixtureSessionPort;
        sessions.log = construction;
        resources = new FixtureResourceFactory(sys, makeRagFactory(owners,
                area), construction, supervisor, area);
        sessions.trace = resources.trace;
        gate = new RunGate;
        gate.releaseFirst();
        resources.runGate = gate;
        return sys.spawn!ControlledAgentActor(resources, sessions,
                makeBootstrap(agentId), supervisor, false, null, telemetry);
    }

    /// The pending-batch fixture's parameters, so the registered schema is real.
    private struct PendingBatchParams {
        @ParamDescription("the id to answer later with")
        long callId;
    }

    /// Registers a tool that goes pending with the call id the caller asked for - the id comes from the call's arguments because the production source of ids is the port, which is bound outside the agent.
    /// Registry names are global and append-only, so every scenario takes its own.
    private void registerPendingBatchFixture(string name) {
        import llm.tool_call : Context, ExecuteFuncResult, RegFunction,
            ToolOutcome, addFunction, toParams;
        import llm.utility : toSnakeCase;

        static ExecuteFuncResult answerLater(Context ctx, JSONValue args) {
            return ExecuteFuncResult("", true, ToolOutcome.pending,
                    cast(ulong) args["callId"].integer);
        }

        addFunction(RegFunction(name: name, nameSnakeCase: toSnakeCase(name), desc: "pending batch fixture tool",
                params: toParams!PendingBatchParams, callback: &answerLater));
    }

    private bool awaitValue(T)(ref ScopedActor supervisor, out T value,
            Duration timeout = 5.dur!"seconds") {
        return supervisor.receiveTimeout(timeout, (T received) {
            value = received;
        });
    }

    /// Wait until the actor behind `addr` has closed its address.
    private bool waitForActorDeath(WeakAddress addr, Duration timeout = 5.dur!"seconds") {
        auto deadline = MonoTime.currTime + timeout;
        while (addr.isAlive() && MonoTime.currTime < deadline)
            Thread.sleep(1.dur!"msecs");
        return !addr.isAlive();
    }

    /// The announcer's subscriber count, read through a request so the read
    /// orders behind every earlier send in the announcer's mailbox.
    private size_t announcerSubscriberCount(WeakAddress announcer) {
        size_t count;
        auto scoped = scopedActor;
        scoped.dynRequest(announcer, Clock.currTime + 5.dur!"seconds",
                "subscriberCount").then((size_t value) { count = value; });
        return count;
    }

    private void assertTerminalExecution(TurnTerminal actual,
            string expectedRunId, ExecutionKind expectedKind, string context) {
        import std.conv : text;

        assert(actual.runId == expectedRunId && actual.execution.kind == expectedKind, text(context, ": expected run=",
                expectedRunId, " kind=", expectedKind, "; actual run=",
                actual.runId, " kind=", actual.execution.kind, "; error=",
                actual.execution.error, "; process status=",
                actual.execution.result.status, "; terminal=", actual));
    }

    /// Start one turn whose single process step reports the task as done and return its terminal.
    private TurnTerminal runCompletedTurn(TypedAddress!ControlledAgentActor address,
            ref ScopedActor supervisor, string requestId, string runId, string query) {
        dynSend(address, "completeResult", ProcessResult.Status.ok);
        dynSend(address, "startTurn", StartTurn(requestId, runId, query));
        CommandResult command;
        assert(awaitValue(supervisor, command), "the completing turn was not accepted");
        assert(command == CommandResult(requestId, CommandResultKind.accepted), command.error);
        ControlledStep step;
        assert(awaitValue(supervisor, step), "the completing turn never reached the model");
        TurnTerminal terminal;
        assert(awaitValue(supervisor, terminal), "the completing turn produced no terminal");
        assertTerminalExecution(terminal, runId, ExecutionKind.completed,
                "turn that reports the task as done");
        return terminal;
    }
}

@(
        "agent construction, assigned load and independent RAG owners stay on each actor execution thread")
@system unittest {
    auto area = testArea("agent_actor_thread_affinity");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto ownerLog = new OwnerLog;
    auto ragFactory = makeRagFactory(ownerLog, area.workArea);

    auto firstLog = new ConstructionLog;
    auto firstPort = new FixtureSessionPort;
    firstPort.log = firstLog;
    firstPort.documentStorage = makeStoredSessionDocument();
    auto firstResources = new FixtureResourceFactory(&sys, ragFactory,
            firstLog, supervisor.address(), area.workArea, true);
    auto firstAddress = sys.spawn!ControlledAgentActor(firstResources,
            firstPort, makeBootstrap("agent-first"), supervisor.address());
    AgentBootstrapReady firstReady;
    assert(awaitValue(supervisor, firstReady), "first actor did not publish ready");
    assert(firstReady.state == AgentLifecycleState.waiting);

    dynSend(firstAddress, "reportInitialState", "assigned-session");
    ControlledInitialState initial;
    assert(awaitValue(supervisor, initial) && initial.marker == "assigned-session");
    auto installedMessages = initial.state.document.object["messages"].array;
    assert(installedMessages.length == 5);
    assert(installedMessages[0].object["role"].str == "system");
    assert(installedMessages[1].object["role"].str == "user");
    assert(installedMessages[1].object["content"].str == "stored question");
    assert(installedMessages[2].object["role"].str == "assistant");
    assert(installedMessages[2].object["content"].str == "stored answer");
    assert(installedMessages[3].object["role"].str == "assistant");
    assert(installedMessages[4].object["role"].str == "tool");
    assert(installedMessages[4].object["content"].str == "stored tool result");
    assert(initial.state.projection.turns.length == 1);
    assert(initial.state.projection.turns[0].id == 1);
    assert(initial.state.projection.turns[0].messageCount == 3);
    assert(initial.state.projection.blocks.length == 4);
    string[] blockIds;
    foreach (block; initial.state.projection.blocks) {
        blockIds ~= block.id;
        if (block.id == "query")
            assert(block.body == "stored question");
        else if (block.id == "content#0")
            assert(block.body == "stored answer");
        else if (block.id == "call-1")
            assert(block.meta.canFind("stored tool result"));
    }
    assert(blockIds.canFind("query") && blockIds.canFind("content#0") && blockIds.canFind("call-1"));
    assert(initial.state.inputHistory == ["stored question"]);
    assert(initial.state.stats.contextUsed > 0);
    assert(initial.state.stats.contextMax == 8192);
    assert(initial.state.stats.compactAt == 7372);
    assert(initial.state.stats.model == "test-code-model");

    firstPort.titleStorage[0] = 'X';
    firstPort.previewStorage[0] = 'X';
    firstPort.sessionIdStorage[0] = 'X';
    firstPort.absolutePathStorage[0] = 'X';
    firstPort.extraStorage.object["next_turn_id"] = JSONValue(99);
    firstPort.extraStorage.object["nested"].object["label"] = JSONValue("changed");
    assert(firstReady.session.title == "stored session");
    assert(firstReady.session.preview == "stored preview");
    assert(firstReady.session.descriptor.sessionId == "20260101-000000-abcd");
    assert(firstReady.session.descriptor.absolutePath == "/tmp/agent-first.json");
    assert(firstReady.session.extra.object["next_turn_id"].integer == 1);
    assert(firstReady.session.extra.object["nested"].object["label"].str == "original");

    auto secondLog = new ConstructionLog;
    auto secondPort = new FixtureSessionPort;
    secondPort.log = secondLog;
    auto secondResources = new FixtureResourceFactory(&sys, ragFactory,
            secondLog, supervisor.address(), area.workArea);
    sys.spawn!ControlledAgentActor(secondResources, secondPort,
            makeBootstrap("agent-second"), supervisor.address());
    AgentBootstrapReady secondReady;
    assert(awaitValue(supervisor, secondReady), "second actor did not publish ready");

    enum required = [
        "config", "resourceFactory", "skills", "monitor", "agent", "prompt",
        "sessionLoad", "runDriver"
    ];
    assert(firstLog.validOnOneNonCallerThread(Thread.getThis,
            required ~ ["reasoningPrompt", "dialogue", "reasoning"]));
    assert(secondLog.validOnOneNonCallerThread(Thread.getThis, required));
    assert(firstPort.loadCalls == 1 && secondPort.loadCalls == 1);
    assert(firstPort.createFreshCalls == 0 && secondPort.createFreshCalls == 0);
    assert(ownerLog.distinctOwnersConstructedOn(firstLog.actorThread, secondLog.actorThread));
    assert(ragFactory.openedOwners() == 2);
    assert(ragFactory.outstandingOwners() == 2);
}

@("lifetime continuation identities reject stale duplicates across repeated run IDs and draining")
@system unittest {
    auto area = testArea("agent_actor_continuations");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto ownerLog = new OwnerLog;
    auto ragFactory = makeRagFactory(ownerLog, area.workArea);
    auto construction = new ConstructionLog;
    auto sessions = new FixtureSessionPort;
    sessions.log = construction;
    auto resources = new FixtureResourceFactory(&sys, ragFactory,
            construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    resources.runGate = gate;
    resources.canned = [
        ProcessResult(status: ProcessResult.Status.retryLater),
        ProcessResult(status: ProcessResult.Status.unknownFailure),
        ProcessResult(status: ProcessResult.Status.unknownFailure),
        ProcessResult(status: ProcessResult.Status.retryLater)
    ];
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            makeBootstrap("agent-run"), supervisor.address());
    scope (exit)
        gate.releaseFirst();

    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    dynSend(address, "startControlledRun", "run-1");
    ControlledRunAccepted accepted;
    assert(awaitValue(supervisor, accepted) && accepted.runId == "run-1" && accepted.accepted);
    ControlledProcessEntered entered;
    assert(awaitValue(supervisor, entered) && entered.ordinal == 1);

    enum firstContinuation = "run-1-continuation-1";
    dynSend(address, "continueRun", ContinueRun("run-1", firstContinuation));
    dynSend(address, "continueRun", ContinueRun("stale-run", firstContinuation));
    dynSend(address, "reportStatus", "between-steps");
    gate.releaseFirst();

    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.retryLater);
    ControlledStatus status;
    assert(awaitValue(supervisor, status) && status.marker == "between-steps");
    assert(status.status.state == AgentLifecycleState.running);
    assert(status.status.activeRunId == "run-1");
    assert(status.status.expectedContinuationId == "run-1-continuation-2");
    assert(status.status.continuationOutstanding);
    assert(status.processCount == 1);
    assert(awaitValue(supervisor, entered) && entered.ordinal == 2);
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);

    dynSend(address, "startControlledRun", "run-2");
    dynSend(address, "continueRun", ContinueRun("run-2", "run-1-continuation-2"));
    dynSend(address, "reportStatus", "before-third-step");
    assert(awaitValue(supervisor, accepted) && accepted.runId == "run-2" && accepted.accepted);
    assert(awaitValue(supervisor, status) && status.marker == "before-third-step");
    assert(status.status.state == AgentLifecycleState.running);
    assert(status.status.activeRunId == "run-2");
    assert(status.status.expectedContinuationId == "run-2-continuation-3");
    assert(status.status.continuationOutstanding);
    assert(status.processCount == 2, "an old continuation advanced the replacement run");
    assert(awaitValue(supervisor, entered) && entered.ordinal == 3);
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);

    dynSend(address, "startControlledRun", "run-1");
    dynSend(address, "continueRun", ContinueRun("run-1", "run-1-continuation-1"));
    dynSend(address, "continueRun", ContinueRun("run-1", "run-1-continuation-2"));
    dynSend(address, "reportStatus", "reused-run-id");
    dynSend(address, "drainAfterNextAdvance");
    assert(awaitValue(supervisor, accepted) && accepted.runId == "run-1" && accepted.accepted);
    assert(awaitValue(supervisor, status) && status.marker == "reused-run-id");
    assert(status.status.state == AgentLifecycleState.running);
    assert(status.status.activeRunId == "run-1");
    assert(status.status.expectedContinuationId == "run-1-continuation-4");
    assert(status.status.continuationOutstanding);
    assert(status.processCount == 3, "an ABA continuation advanced the reused run ID");
    assert(awaitValue(supervisor, entered) && entered.ordinal == 4);
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.retryLater);

    dynSend(address, "continueRun", ContinueRun("run-1", "run-1-continuation-2"));
    dynSend(address, "continueRun", ContinueRun("run-1", "run-1-continuation-3"));
    dynSend(address, "continueRun", ContinueRun("run-1", "run-1-continuation-4"));
    dynSend(address, "drain");
    dynSend(address, "reportStatus", "after-drain");
    assert(awaitValue(supervisor, status) && status.marker == "after-drain");
    assert(status.status.state == AgentLifecycleState.draining);
    assert(status.status.activeRunId.length == 0);
    assert(!status.status.continuationOutstanding);
    assert(gate.count() == 4,
            "stale, duplicate, unexpected or draining continuations advanced a run");
}

@("session assignment activates a staged target and retains the valid current on failures")
@system unittest {
    auto area = testArea("agent_actor_session_assignment");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "assign-control", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    dynSend(address, "reportInitialState", "before-assignment");
    ControlledInitialState initialState;
    assert(awaitValue(supervisor, initialState));

    auto target = AgentSessionDescriptor("20260101-000000-ffff", "/tmp/assigned-target.json");
    dynSend(address, "assignSession", AssignSession("assign-target", target));
    ActiveSessionChanged changed;
    assert(awaitValue(supervisor, changed));
    assert(changed.operationId == "assign-target");
    assert(changed.result.kind == CommandResultKind.succeeded);
    assert(changed.oldActiveId == ready.session.descriptor.sessionId);
    assert(changed.newActiveId == target.sessionId);
    assert(changed.session.descriptor == target);
    assert(sessions.loadCalls == 2 && sessions.saveCalls == 0);
    dynSend(address, "reportInitialState", "after-assignment");
    ControlledInitialState assignedState;
    assert(awaitValue(supervisor, assignedState));
    assert(assignedState.state.document == initialState.state.document,
            "assignment appended or duplicated the loaded history");
    dynSend(address, "reportStatus", "after-assignment");
    ControlledStatus status;
    assert(awaitValue(supervisor, status));
    assert(status.status.state == AgentLifecycleState.waiting && !status.status.dirty);

    sessions.remainingSaveFailures = 1;
    dynSend(address, "clearChat", ClearChat("clear-before-failed-switch"));
    CommandResult clearResult;
    assert(awaitValue(supervisor, clearResult));
    assert(clearResult.kind == CommandResultKind.failed);
    assert(sessions.saveCalls == 1 && sessions.lastSavedDescriptor == target);

    auto rejectedTarget = AgentSessionDescriptor("20260101-000000-eeee", "/tmp/not-loaded.json");
    const loadsBeforeCommitFailure = sessions.loadCalls;
    sessions.remainingSaveFailures = 1;
    dynSend(address, "assignSession", AssignSession("assign-commit-failure", rejectedTarget));
    ActiveSessionChanged commitFailure;
    assert(awaitValue(supervisor, commitFailure));
    assert(commitFailure.result.kind == CommandResultKind.failed);
    assert(commitFailure.newActiveId.length == 0);
    assert(commitFailure.session.descriptor == target);
    assert(commitFailure.result.error.canFind("current session commit failed"));
    assert(sessions.saveCalls == 2 && sessions.lastSavedDescriptor == target);
    assert(sessions.loadCalls == loadsBeforeCommitFailure);

    sessions.remainingSaveFailures = 0;
    sessions.loadError = "injected target load failure";
    dynSend(address, "assignSession", AssignSession("assign-load-failure", rejectedTarget));
    ActiveSessionChanged loadFailure;
    assert(awaitValue(supervisor, loadFailure));
    assert(loadFailure.result.kind == CommandResultKind.failed);
    assert(loadFailure.newActiveId.length == 0);
    assert(loadFailure.session.descriptor == target);
    assert(loadFailure.result.error.canFind("injected target load failure"));
    assert(sessions.saveCalls == 3 && sessions.lastSavedDescriptor == target);
}

@("bootstrap closes on resource failure and blocks non-destructively on corrupt history")
@system unittest {
    auto area = testArea("agent_actor_bootstrap_failure");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto observer = sys.spawn!TerminationObserver(supervisor.address());

    foreach (sessionFailure; [false, true]) {
        auto ownerLog = new OwnerLog;
        auto ragFactory = makeRagFactory(ownerLog, area.workArea);
        auto construction = new ConstructionLog;
        auto sessions = new FixtureSessionPort;
        sessions.log = construction;
        if (sessionFailure)
            sessions.loadError = "corrupt assigned history";
        auto resources = new FixtureResourceFactory(&sys, ragFactory, construction,
                supervisor.address(), area.workArea, false, !sessionFailure);
        auto gate = new RunGate;
        gate.releaseFirst();
        resources.runGate = gate;
        resources.canned = [
            ProcessResult(status: ProcessResult.Status.unknownFailure)
        ];
        auto address = sys.spawn!ControlledAgentActor(resources, sessions, makeBootstrap(sessionFailure
                ? "agent-load-failure" : "agent-construction-failure"), supervisor.address(), true);

        ControlledSpawned spawned;
        assert(awaitValue(supervisor, spawned) && spawned.armed);
        assert(ragFactory.openedOwners() == 0);
        monitor(observer.weakRef, address.weakRef);
        dynSend(address, "startAfterMonitor");

        if (sessionFailure) {
            AgentBootstrapReady blocked;
            assert(awaitValue(supervisor, blocked), "blocked bootstrap was not published");
            assert(blocked.state == AgentLifecycleState.blocked);
            assert(blocked.error.canFind("corrupt assigned history"));
            assert(blocked.error.canFind("unexpected createFresh call"));
            assert(blocked.session.descriptor.writeBlocked);
            assert(sessions.createFreshCalls == 1);
            assert(sessions.loadCalls == 1 && sessions.saveCalls == 0);
            assert(ragFactory.outstandingOwners() == 1);
            dynSend(address, "startTurn", StartTurn("blocked-turn", "blocked-run", "query"));
            CommandResult rejected;
            assert(awaitValue(supervisor, rejected));
            assert(rejected.kind == CommandResultKind.rejected);
            assert(gate.count() == 0, "session-blocked actor advanced the agent");
            continue;
        }

        AgentBootstrapFailed failure;
        assert(awaitValue(supervisor, failure), "bootstrap failure was not published");
        assert(failure.state == AgentLifecycleState.stopped);
        assert(failure.error.canFind("injected resource construction failure"));
        DownMsg down;
        assert(awaitValue(supervisor, down), "failed actor did not terminate");
        assert(down.source == address.weakRef);
        assert(sessions.createFreshCalls == 0 && sessions.loadCalls == 0);
        assert(ragFactory.closedOwners() == 1);
        assert(ragFactory.outstandingOwners() == 0);
        assert(gate.count() == 0, "failed bootstrap advanced the agent");
        dynSend(address, "startControlledRun", "after-failure");
        dynSend(address, "continueRun", ContinueRun("after-failure",
                "after-failure-continuation-1"));
        assert(gate.count() == 0, "terminated actor accepted post-failure work");
    }
}

@("a restart's resume permission is read from the committed marker and nothing else")
@system unittest {
    auto area = testArea("agent_actor_resume_restore");
    scope (exit)
        area.cleanup();
    // One system per case: the first agent's RAG must be closed before the second one opens the
    // same fixture database.
    foreach (open; [true, false]) {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto supervisor = scopedActor;
        auto construction = new ConstructionLog;
        auto sessions = new FixtureSessionPort;
        sessions.log = construction;
        if (open)
            sessions.extraStorage = parseJSON(
                    `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
        auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
                area.workArea), construction, supervisor.address(), area.workArea);
        auto gate = new RunGate;
        gate.releaseFirst();
        resources.runGate = gate;
        auto address = sys.spawn!ControlledAgentActor(resources, sessions, makeBootstrap(open
                ? "agent-resume-open" : "agent-resume-closed"), supervisor.address());
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready), "bootstrap did not publish ready");
        assert(ready.state == AgentLifecycleState.waiting);
        assert(decodeResumeBoundary(ready.session.extra).isOpen == open,
                "the bootstrap snapshot must carry exactly the committed marker");
        dynSend(address, "reportStatus", "after-bootstrap");
        ControlledStatus status;
        assert(awaitValue(supervisor, status) && status.marker == "after-bootstrap");
        assert(status.status.resumeAllowed == open,
                "the permission is the durable marker, not a bootstrap checkpoint");
    }
}

@("a turn-setup throw after a completed turn keeps the durable turn open")
@system unittest {
    auto area = testArea("agent_actor_setup_throw_resume");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "setup-throw", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    runCompletedTurn(address, supervisor, "complete-request", "complete-run", "answered");
    ControlledControlState state;
    dynSend(address, "reportControlState", "completed");
    assert(awaitValue(supervisor, state) && state.marker == "completed");
    assert(!decodeResumeBoundary(state.lastSavedMeta.extra).isOpen,
            "a completed turn commits the closed marker");

    dynSend(address, "injectFailure", "setup");
    dynSend(address, "startTurn", StartTurn("thrown-request", "thrown-run", "unanswered"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("thrown-request", CommandResultKind.accepted));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "thrown-run", ExecutionKind.failed,
            "injected turn-setup failure");
    dynSend(address, "reportControlState", "setup-throw");
    assert(awaitValue(supervisor, state) && state.marker == "setup-throw");
    assert(state.terminalCount == 2 && state.successfulTerminalCount == 2,
            "the setup failure must be finalized on the host path");
    const boundary = decodeResumeBoundary(state.lastSavedMeta.extra);
    assert(boundary.isOpen, "a durable but unanswered turn must stay open");
    assert(boundary.runId == "thrown-run", "the marker names the turn it opened");
    auto users = state.lastSavedDocument["messages"].array
        .filter!(message => message["role"].str == "user")
        .map!(message => message["content"].str)
        .array;
    assert(users == ["answered", "unanswered"],
            "the close commit carries the query it could not answer");
}

@("a session load forgets the completion fact of the previous turn")
@system unittest {
    auto area = testArea("agent_actor_session_load_run_facts");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "load-reset", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    runCompletedTurn(address, supervisor, "done-request", "done-run", "answered");
    assert(resources.controlledResources.taskDone(),
            "the completed turn leaves the completion fact set");

    const target = AgentSessionDescriptor("20260101-000000-zzzz", "/tmp/load-reset-target.json");
    sessions.extraStorage = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
    dynSend(address, "assignSession", AssignSession("switch-request", target));
    ActiveSessionChanged changed;
    assert(awaitValue(supervisor, changed));
    assert(changed.result.kind == CommandResultKind.succeeded, changed.result.error);
    assert(changed.newActiveId == target.sessionId);
    assert(!resources.controlledResources.taskDone(), "a loaded session has no completed turn");

    dynSend(address, "reportControlState", "after-switch");
    ControlledControlState state;
    assert(awaitValue(supervisor, state) && state.marker == "after-switch");
    assert(state.status.state == AgentLifecycleState.waiting && !state.status.dirty);
    assert(state.lastSavedMeta.descriptor.sessionId == "20260101-000000-abcd",
            "the last recorded meta still belongs to the session the switch left");
    assert(!decodeResumeBoundary(state.lastSavedMeta.extra).isOpen,
            "the switch must not invent a marker for the old session");
    assert(!state.savedMetas.map!(meta => meta.descriptor.sessionId).array.canFind(target.sessionId),
            "a switch must not write the target session before its first commit");
}

@("start, busy rejection, between-step stop, and new-run stop ownership are deterministic")
@system unittest {
    auto area = testArea("agent_actor_turn_control");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "turn-control", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    dynSend(address, "armSchedulePause", 2UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 2);

    dynSend(address, "queueResult", ProcessResult.Status.retryLater);
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "startTurn", StartTurn("start-1", "run-1", "first"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-1", CommandResultKind.accepted));
    ControlledStep step;
    assert(awaitValue(supervisor, step));
    assert(step.status == ProcessResult.Status.retryLater);
    ControlledSchedulePaused paused;
    assert(awaitValue(supervisor, paused));
    assert(paused.ordinal == 2);
    assert(paused.status.activeRunId == "run-1");
    assert(paused.status.expectedContinuationId == "run-1-continuation-2");

    dynSend(address, "startTurn", StartTurn("busy-start", "busy-run", "must-not-append"));
    dynSend(address, "resumeTurn", ResumeTurn("busy-resume", "busy-resume-run"));
    dynSend(address, "clearChat", ClearChat("busy-clear"));
    dynSend(address, "forceCompact", ForceCompact("busy-compact"));
    dynSend(address, "stopTurn", StopTurn("stop-1", "run-1"));
    dynSend(address, "reportStatus", "after-stop");
    resources.continuationGate.releaseFirst();

    foreach (requestId; [
        "busy-start", "busy-resume", "busy-clear", "busy-compact"
    ]) {
        assert(awaitValue(supervisor, command));
        assert(command.requestId == requestId);
        assert(command.kind == CommandResultKind.rejected);
    }
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("stop-1", CommandResultKind.accepted));
    ControlledStatus status;
    assert(awaitValue(supervisor, status) && status.marker == "after-stop");
    assert(status.status.state == AgentLifecycleState.stopping);
    assert(status.status.activeRunId == "run-1");
    assert(status.status.expectedContinuationId == "run-1-continuation-2");
    assert(status.processCount == 1);
    assert(awaitValue(supervisor, step));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "run-1");
    assert(terminal.execution.kind == ExecutionKind.stopped);
    assert(terminal.persistence.kind == PersistenceKind.noOp);
    assert(terminal.presentation.kind == PresentationKind.success);
    assert(terminal.resumeAllowed);
    dynSend(address, "reportControlState", "stopped-view");
    ControlledControlState stoppedState;
    assert(awaitValue(supervisor, stoppedState) && stoppedState.marker == "stopped-view");
    assert(stoppedState.events[$ - 2 .. $] == ["close:stopped", "afterRun"]);
    assert(stoppedState.events.canFind("save"));
    assert(stoppedState.stopTriggered);

    dynSend(address, "continueRun", ContinueRun("run-1", "run-1-continuation-2"));
    dynSend(address, "reportStatus", "after-stale-continuation");
    assert(awaitValue(supervisor, status) && status.marker == "after-stale-continuation");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(status.status.activeRunId.length == 0);
    assert(status.status.continuationOutstanding == false);
    assert(status.processCount == 2);

    dynSend(address, "armSchedulePause", 3UL);
    assert(awaitValue(supervisor, armed) && armed.ordinal == 3);
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "startTurn", StartTurn("start-2", "run-2", "next"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-2", CommandResultKind.accepted));
    assert(awaitValue(supervisor, paused));
    assert(paused.ordinal == 3);
    assert(paused.status.state == AgentLifecycleState.running);
    assert(paused.status.activeRunId == "run-2");
    assert(paused.status.expectedContinuationId == "run-2-continuation-3");
    assert(!paused.stopTriggered, "new valid start did not clear the old stop");
    resources.continuationGate.releaseFirst();
    assert(awaitValue(supervisor, step));
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "run-2", ExecutionKind.processResult,
            "new run after local stop");
    assert(terminal.resumeAllowed);

    dynSend(address, "reportControlState", "final");
    ControlledControlState state;
    assert(awaitValue(supervisor, state) && state.marker == "final");
    assert(state.status.state == AgentLifecycleState.waiting);
    assert(state.processCount == 3);
    assert(state.terminalCount == 2);
    assert(state.successfulTerminalCount == 2);
    assert(state.status.continuationOutstanding == false);
    auto users = state.document["messages"].array
        .filter!(message => message["role"].str == "user")
        .map!(message => message["content"].str)
        .array;
    assert(users == ["first", "next"], "busy commands mutated input or restart state");
}

@(
        "a pause interrupts the in-flight run through the stop path, acks once and holds the session until the resume")
@system unittest {
    import std.conv : to;

    auto area = testArea("agent_actor_turn_pause");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "turn-pause", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    dynSend(address, "armSchedulePause", 2UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 2);

    dynSend(address, "queueResult", ProcessResult.Status.retryLater);
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "startTurn", StartTurn("start-1", "run-1", "first"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-1", CommandResultKind.accepted));
    ControlledStep step;
    assert(awaitValue(supervisor, step));
    assert(step.status == ProcessResult.Status.retryLater);
    ControlledSchedulePaused schedule;
    assert(awaitValue(supervisor, schedule));
    assert(schedule.ordinal == 2 && schedule.status.activeRunId == "run-1");
    assert(!schedule.stopTriggered);

    // The pause arrives while the continuation is held in flight, and a new query queues behind it: the hold has to refuse that turn too.
    dynSend(address, "pauseTurn", PauseTurn("msgbus-pause-2", 2));
    dynSend(address, "startTurn", StartTurn("paused-start", "paused-run", "second"));
    resources.continuationGate.releaseFirst();

    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("msgbus-pause-2", CommandResultKind.accepted),
            "a running pause is accepted: " ~ command.to!string);
    assert(awaitValue(supervisor, command));
    assert(command.requestId == "paused-start" && command.kind == CommandResultKind.rejected,
            "no run starts while the pause hold is set: " ~ command.to!string);

    assert(awaitValue(supervisor, step));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "run-1", ExecutionKind.stopped, "pause");
    assert(!terminal.resumeAllowed, "a run stopped by a pause is not resumable through ResumeTurn");

    dynSend(address, "reportControlState", "paused");
    ControlledControlState controlState;
    assert(awaitValue(supervisor, controlState) && controlState.marker == "paused");
    assert(controlState.stopTriggered, "the pause took the same stop path as StopTurn");
    assert(controlState.status.state == AgentLifecycleState.waiting);
    assert(controlState.status.activeRunId.length == 0, "the stopped run is closed");
    assert(controlState.status.resumeAllowed == false, "and is not resumable");
    assert(controlState.msgbusAcks == [2UL],
            "the sweep is acked once, when the run has actually stopped");

    // The lift: a resume clears the hold and starts no turn by itself.
    dynSend(address, "resumeFromPause");
    dynSend(address, "reportStatus", "after-resume");
    ControlledStatus status;
    assert(awaitValue(supervisor, status) && status.marker == "after-resume");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(status.status.activeRunId.length == 0, "a resume starts no turn by itself");

    // A fresh turn is accepted again and runs to its own terminal.
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "startTurn", StartTurn("resumed-start", "resumed-run", "second"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("resumed-start", CommandResultKind.accepted),
            "a fresh turn starts after the resume: " ~ command.to!string);
    assert(awaitValue(supervisor, step));
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "resumed-run",
            ExecutionKind.processResult, "fresh turn after resume");

    dynSend(address, "reportControlState", "resumed");
    assert(awaitValue(supervisor, controlState) && controlState.marker == "resumed");
    assert(controlState.msgbusAcks == [2UL], "a resume is not an ack");
}

@("a resume that lands before the run has stopped still leaves the paused run unresumable")
@system unittest {
    auto area = testArea("agent_actor_turn_pause_resume_race");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "turn-pause-race", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    dynSend(address, "armSchedulePause", 2UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 2);

    dynSend(address, "queueResult", ProcessResult.Status.retryLater);
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "startTurn", StartTurn("start-1", "run-1", "first"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-1", CommandResultKind.accepted));
    ControlledStep step;
    assert(awaitValue(supervisor, step));
    ControlledSchedulePaused schedule;
    assert(awaitValue(supervisor, schedule));

    // The bus allows a release of a sweep that never completed its barrier, so the lift can cross the pause's stop. The run is still the pause's stop.
    dynSend(address, "pauseTurn", PauseTurn("msgbus-pause-3", 3));
    dynSend(address, "resumeFromPause");
    resources.continuationGate.releaseFirst();

    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("msgbus-pause-3", CommandResultKind.accepted));
    assert(awaitValue(supervisor, step));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "run-1", ExecutionKind.stopped,
            "pause with a crossing resume");
    assert(!terminal.resumeAllowed,
            "a resume that crossed the stop does not make the paused run resumable");

    dynSend(address, "reportControlState", "pause-acked");
    ControlledControlState controlState;
    assert(awaitValue(supervisor, controlState) && controlState.marker == "pause-acked");
    assert(controlState.msgbusAcks == [3UL], "the sweep is acked once");
}

@("a pause accepted while a stop is already in flight also leaves the stopped run unresumable")
@system unittest {
    auto area = testArea("agent_actor_turn_pause_while_stopping");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "turn-pause-stopping", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    dynSend(address, "armSchedulePause", 2UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 2);

    dynSend(address, "queueResult", ProcessResult.Status.retryLater);
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "startTurn", StartTurn("start-1", "run-1", "first"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-1", CommandResultKind.accepted));
    ControlledStep step;
    assert(awaitValue(supervisor, step));
    ControlledSchedulePaused schedule;
    assert(awaitValue(supervisor, schedule));

    // The Stop control is already stopping this run when the sweep arrives: the pause is accepted for it, acks at once, and the lift crosses the stop.
    dynSend(address, "stopTurn", StopTurn("stop-1", "run-1"));
    dynSend(address, "pauseTurn", PauseTurn("msgbus-pause-4", 4));
    dynSend(address, "resumeFromPause");
    resources.continuationGate.releaseFirst();

    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("stop-1", CommandResultKind.accepted));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("msgbus-pause-4", CommandResultKind.accepted));
    assert(awaitValue(supervisor, step));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "run-1", ExecutionKind.stopped, "pause while stopping");
    assert(!terminal.resumeAllowed,
            "a run a pause accepted while stopping is not resumable through ResumeTurn");

    dynSend(address, "reportControlState", "pause-acked");
    ControlledControlState controlState;
    assert(awaitValue(supervisor, controlState) && controlState.marker == "pause-acked");
    assert(controlState.msgbusAcks == [4UL],
            "a pause that finds the agent stopping acks at once and only once");
}

@("one actor's stop request cannot change another actor's stable terminal")
@system unittest {
    auto area = testArea("agent_actor_cancellation_isolation");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;

    FixtureResourceFactory victimResources;
    FixtureSessionPort victimSessions;
    RunGate victimGate;
    auto victim = spawnControlActor(&sys, supervisor.address(), area.workArea,
            "cancellation-victim", victimResources, victimSessions, victimGate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    FixtureResourceFactory writerResources;
    FixtureSessionPort writerSessions;
    RunGate writerGate;
    auto writer = spawnControlActor(&sys, supervisor.address(), area.workArea,
            "cancellation-writer", writerResources, writerSessions, writerGate);
    assert(awaitValue(supervisor, ready));
    scope (exit) {
        victimGate.releaseFirst();
        writerGate.releaseFirst();
    }
    victimGate.rearm();

    dynSend(victim, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(victim, "startTurn", StartTurn("victim-start", "victim-run", "query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("victim-start", CommandResultKind.accepted));
    ControlledProcessEntered entered;
    assert(awaitValue(supervisor, entered) && entered.ordinal == 1);

    dynSend(writer, "stopTurn", StopTurn("writer-stop", ""));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("writer-stop", CommandResultKind.succeeded));
    dynSend(writer, "reportControlState", "writer-stopped");
    ControlledControlState state;
    assert(awaitValue(supervisor, state) && state.marker == "writer-stopped");
    assert(state.stopTriggered);
    assert(state.status.state == AgentLifecycleState.waiting);
    assert(state.terminalCount == 0 && state.successfulTerminalCount == 0);

    victimGate.releaseFirst();
    ControlledStep step;
    assert(awaitValue(supervisor, step));
    assert(step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "victim-run",
            ExecutionKind.processResult, "foreign actor stop request");
    assert(terminal.execution.result.status == ProcessResult.Status.unknownFailure);

    dynSend(victim, "reportControlState", "victim-finished");
    assert(awaitValue(supervisor, state) && state.marker == "victim-finished");
    assert(!state.stopTriggered);
    assert(state.status.state == AgentLifecycleState.waiting);
    assert(state.terminalCount == 1 && state.successfulTerminalCount == 1);
    assert(state.events.canFind("close:unfinished") && state.events.canFind("afterRun"));
}

@(
        "clear and forced compact preserve rewritten state across independent projection and commit failures")
@system unittest {
    auto area = testArea("agent_actor_history_commands");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "history-commands", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    CommandResult command;
    ControlledControlState state;

    dynSend(address, "seedHistory", "clear me");
    dynSend(address, "clearControlTrace");
    dynSend(address, "clearChat", ClearChat("clear-1"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("clear-1", CommandResultKind.succeeded));
    dynSend(address, "reportControlState", "clear-1");
    assert(awaitValue(supervisor, state) && state.marker == "clear-1");
    assert(state.events == [
        "threadClear", "pipelineClear", "save",
        "notice:Cleared chat history in session 'abcd'."
    ]);
    assert(state.lastSavedDescriptor.sessionId == "20260101-000000-abcd");
    assert(state.lastSavedDescriptor.absolutePath == "/tmp/history-commands.json");
    assert(!state.lastSavedDocument.toString().canFind("clear me"));
    assert(state.lastStats.contextUsed == 0);
    assert(state.lastStats.tokensPerSecond == 0);
    assert(!state.status.dirty);
    assert(state.processCount == 0 && state.terminalCount == 0);

    const savesAfterClear = state.saveCount;
    dynSend(address, "clearControlTrace");
    dynSend(address, "forceCompact", ForceCompact("compact-noop"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("compact-noop", CommandResultKind.succeeded));
    dynSend(address, "reportControlState", "compact-noop");
    assert(awaitValue(supervisor, state) && state.marker == "compact-noop");
    assert(state.events == ["compress", "progress"]);
    assert(state.compressionCount == 1);
    assert(state.saveCount == savesAfterClear);
    assert(state.processCount == 0 && state.terminalCount == 0);

    dynSend(address, "seedHistory", "compress me");
    dynSend(address, "queueCompression", true);
    dynSend(address, "clearControlTrace");
    dynSend(address, "forceCompact", ForceCompact("compact-rewrite"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("compact-rewrite", CommandResultKind.succeeded));
    dynSend(address, "reportControlState", "compact-rewrite");
    assert(awaitValue(supervisor, state) && state.marker == "compact-rewrite");
    assert(state.events.length == 5);
    assert(state.events[0 .. 4] == ["compress", "progress", "replace", "save"]);
    assert(state.events[4][0 .. 7] == "notice:");
    assert(!state.lastSavedDocument.toString().canFind("compress me"));
    assert(state.saveCount == savesAfterClear + 1);
    assert(!state.status.dirty);
    assert(state.processCount == 0 && state.terminalCount == 0);

    dynSend(address, "seedHistory", "clear history failure");
    dynSend(address, "injectFailure", "clearHistory");
    dynSend(address, "clearControlTrace");
    dynSend(address, "clearChat", ClearChat("clear-history-failure"));
    assert(awaitValue(supervisor, command));
    assert(command.requestId == "clear-history-failure" && command.kind == CommandResultKind.failed);
    assert(command.error.canFind("clear history"));
    dynSend(address, "reportControlState", "clear-history-failure");
    assert(awaitValue(supervisor, state) && state.marker == "clear-history-failure");
    assert(state.events == ["threadClear", "pipelineClear", "save"]);
    assert(state.document.toString().canFind("clear history failure"));
    assert(!state.status.dirty);
    assert(state.terminalCount == 0);
    dynSend(address, "seedHistory", "clear failure");
    dynSend(address, "injectFailure", "threadClear");
    dynSend(address, "failSaves", 1UL);
    dynSend(address, "clearControlTrace");
    dynSend(address, "clearChat", ClearChat("clear-failure"));
    assert(awaitValue(supervisor, command));
    assert(command.requestId == "clear-failure" && command.kind == CommandResultKind.failed);
    assert(command.error.canFind("thread clear"));
    assert(command.error.canFind("clear commit"));
    dynSend(address, "reportControlState", "clear-failure");
    assert(awaitValue(supervisor, state) && state.marker == "clear-failure");
    assert(state.events == ["threadClear", "pipelineClear", "save"]);
    assert(!state.document.toString().canFind("clear failure"));
    assert(state.status.dirty, "failed clear commit discarded dirty state");
    assert(state.terminalCount == 0);

    dynSend(address, "clearChat", ClearChat("clear-retry"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("clear-retry", CommandResultKind.succeeded));
    dynSend(address, "reportControlState", "clear-retry");
    assert(awaitValue(supervisor, state) && state.marker == "clear-retry");
    assert(!state.status.dirty);
    assert(state.lastSavedDescriptor.sessionId == "20260101-000000-abcd");

    dynSend(address, "seedHistory", "compact failure");
    dynSend(address, "queueCompression", true);
    dynSend(address, "injectFailure", "replace");
    dynSend(address, "failSaves", 1UL);
    dynSend(address, "clearControlTrace");
    dynSend(address, "forceCompact", ForceCompact("compact-failure"));
    assert(awaitValue(supervisor, command));
    assert(command.requestId == "compact-failure" && command.kind == CommandResultKind.failed);
    assert(command.error.canFind("compression projection"));
    assert(command.error.canFind("compression commit"));
    dynSend(address, "reportControlState", "compact-failure");
    assert(awaitValue(supervisor, state) && state.marker == "compact-failure");
    assert(state.events.length == 5);
    assert(state.events[0 .. 4] == ["compress", "progress", "replace", "save"]);
    assert(state.events[4][0 .. 7] == "notice:");
    assert(!state.document.toString().canFind("compact failure"));
    assert(state.status.dirty, "failed compact commit discarded dirty state");
    const savesAfterFailedCompact = state.saveCount;

    dynSend(address, "clearControlTrace");
    dynSend(address, "forceCompact", ForceCompact("compact-noop-after-failure"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("compact-noop-after-failure", CommandResultKind.succeeded));
    dynSend(address, "reportControlState", "compact-noop-after-failure");
    assert(awaitValue(supervisor, state) && state.marker == "compact-noop-after-failure");
    assert(state.events == ["compress", "progress"]);
    assert(state.saveCount == savesAfterFailedCompact);
    assert(state.status.dirty, "a no-op compact performed hidden retry work");

    dynSend(address, "queueCompression", true);
    dynSend(address, "clearControlTrace");
    dynSend(address, "forceCompact", ForceCompact("compact-commit-retry"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("compact-commit-retry", CommandResultKind.succeeded));
    dynSend(address, "reportControlState", "compact-commit-retry");
    assert(awaitValue(supervisor, state) && state.marker == "compact-commit-retry");
    assert(state.events.length == 5);
    assert(state.events[0 .. 4] == ["compress", "progress", "replace", "save"]);
    assert(state.events[4][0 .. 7] == "notice:");
    assert(state.saveCount == savesAfterFailedCompact + 1);
    assert(!state.status.dirty);
    assert(state.processCount == 0 && state.terminalCount == 0);
}

@("turn failure phases preserve execution truth and never schedule an implicit continuation")
@system unittest {
    auto area = testArea("agent_actor_failure_matrix");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "failure-matrix", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    CommandResult command;
    ControlledStep step;
    TurnTerminal terminal;
    ControlledControlState state;
    size_t expectedProcesses;
    size_t expectedTerminals;

    foreach (mode; ["setup", "advance", "observer", "decision"]) {
        const runId = "failure-" ~ mode;
        dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
        dynSend(address, "injectFailure", mode);
        dynSend(address, "startTurn", StartTurn("request-" ~ mode, runId, "query-" ~ mode));
        assert(awaitValue(supervisor, command));
        assert(command == CommandResult("request-" ~ mode, CommandResultKind.accepted));
        if (mode == "observer" || mode == "decision") {
            ++expectedProcesses;
            if (mode == "decision")
                assert(awaitValue(supervisor, step),
                        "decision failure lost its available process result");
        }
        assert(awaitValue(supervisor, terminal));
        ++expectedTerminals;
        assert(terminal.runId == runId);
        if (mode == "setup" || mode == "advance")
            assert(terminal.execution.kind == ExecutionKind.failed);
        else
            assert(terminal.execution.kind == ExecutionKind.processResult);
        // The durable boundary is the only permission source: the turn-start
        // commit left this turn open and the close commit preserves it.
        assert(terminal.resumeAllowed);
        if (mode == "observer")
            assert(terminal.presentation.kind == PresentationKind.failure,
                    terminal.presentation.error);
        else if (mode == "decision")
            assert(terminal.presentation.kind == PresentationKind.success);

        dynSend(address, "continueRun", ContinueRun(runId, runId ~ "-continuation-1"));
        dynSend(address, "reportControlState", mode);
        assert(awaitValue(supervisor, state) && state.marker == mode);
        assert(state.status.state == AgentLifecycleState.waiting);
        assert(state.status.activeRunId.length == 0);
        assert(!state.status.continuationOutstanding);
        assert(state.processCount == expectedProcesses);
        assert(state.terminalCount == expectedTerminals);
        assert(state.successfulTerminalCount == expectedTerminals);
    }

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "injectFailure", "close");
    dynSend(address, "startTurn", StartTurn("close-request", "close-run", "close query"));
    assert(awaitValue(supervisor, command));
    assert(command.kind == CommandResultKind.accepted);
    assert(awaitValue(supervisor, step));
    assert(awaitValue(supervisor, terminal));
    ++expectedProcesses;
    ++expectedTerminals;
    assert(terminal.runId == "close-run");
    assert(terminal.execution.kind == ExecutionKind.processResult);
    assert(terminal.presentation.kind == PresentationKind.recoveryRequired);
    assert(terminal.resumeAllowed);
    dynSend(address, "reportControlState", "close-recovery");
    assert(awaitValue(supervisor, state) && state.marker == "close-recovery");
    assert(state.status.viewRecoveryRequired);
    assert(state.processCount == expectedProcesses);

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    // Turn start is a commit of its own, so the run performs three commits (turn start,
    // advance, close): all three must fail for the close to report the persistence error.
    dynSend(address, "failSaves", 3UL);
    dynSend(address, "startTurn", StartTurn("save-request", "save-run", "save query"));
    assert(awaitValue(supervisor, command));
    assert(command.kind == CommandResultKind.accepted);
    assert(awaitValue(supervisor, step));
    assert(awaitValue(supervisor, terminal));
    ++expectedProcesses;
    ++expectedTerminals;
    assert(terminal.runId == "save-run");
    assert(terminal.execution.kind == ExecutionKind.processResult);
    assert(terminal.persistence.kind == PersistenceKind.error);
    assert(terminal.persistence.dirty);
    assert(terminal.persistence.error.canFind("injected save failure"));
    assert(terminal.resumeAllowed);
    dynSend(address, "reportControlState", "save-failure");
    assert(awaitValue(supervisor, state) && state.marker == "save-failure");
    assert(state.status.dirty);
    assert(state.processCount == expectedProcesses);

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "injectFailure", "stats");
    dynSend(address, "startTurn", StartTurn("stats-request", "stats-run", "stats query"));
    assert(awaitValue(supervisor, command));
    assert(command.kind == CommandResultKind.accepted);
    assert(awaitValue(supervisor, step));
    assert(awaitValue(supervisor, terminal));
    ++expectedProcesses;
    ++expectedTerminals;
    assert(terminal.runId == "stats-run");
    assert(terminal.execution.kind == ExecutionKind.processResult);
    assert(terminal.persistence.kind == PersistenceKind.noOp,
            "final no-op must not erase the successful per-result durable retry");
    dynSend(address, "reportControlState", "stats-recovery");
    assert(awaitValue(supervisor, state) && state.marker == "stats-recovery");
    assert(!state.status.dirty);

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "injectFailure", "host");
    dynSend(address, "startTurn", StartTurn("host-request", "host-run", "host query"));
    assert(awaitValue(supervisor, command));
    assert(command.kind == CommandResultKind.accepted);
    assert(awaitValue(supervisor, step));
    ++expectedProcesses;
    dynSend(address, "continueRun", ContinueRun("host-run", "host-run-continuation-2"));
    dynSend(address, "reportControlState", "host-failure");
    assert(awaitValue(supervisor, state) && state.marker == "host-failure");
    assert(state.status.state == AgentLifecycleState.waiting);
    assert(state.status.resumeAllowed);
    assert(state.processCount == expectedProcesses);
    assert(state.terminalCount == expectedTerminals + 1);
    assert(state.successfulTerminalCount == expectedTerminals);
    assert(state.status.activeRunId.length == 0);

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "resumeTurn", ResumeTurn("resume-request", "resume-run"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("resume-request", CommandResultKind.accepted));
    assert(awaitValue(supervisor, step));
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "resume-run");
    assert(terminal.execution.kind == ExecutionKind.processResult);
    dynSend(address, "reportControlState", "resumed");
    assert(awaitValue(supervisor, state) && state.marker == "resumed");
    assert(state.processCount == expectedProcesses + 1);
    assert(state.successfulTerminalCount == expectedTerminals + 1);
    assert(state.events.canFind("resume"));
}

@("final taskDone decision exceptions finalize the stable result without implicit continuation")
@system unittest {
    auto area = testArea("agent_actor_task_done_decision_failure");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "task-done-decision", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "injectFailure", "taskDone");
    dynSend(address, "startTurn", StartTurn("task-done-request",
            "task-done-run", "task-done query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("task-done-request", CommandResultKind.accepted));
    ControlledStep step;
    assert(awaitValue(supervisor, step));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal),
            "taskDone decision exception escaped the terminal boundary");
    assert(terminal.runId == "task-done-run");
    assert(terminal.execution.kind == ExecutionKind.processResult);
    assert(terminal.execution.result.status == ProcessResult.Status.unknownFailure);
    assert(terminal.execution.error.canFind("post-process decision failed"));
    assert(terminal.execution.error.canFind("injected taskDone decision failure"));
    assert(terminal.persistence.kind == PersistenceKind.noOp);
    assert(terminal.presentation.kind == PresentationKind.success);
    assert(terminal.resumeAllowed);

    dynSend(address, "continueRun", ContinueRun("task-done-run", "task-done-run-continuation-1"));
    dynSend(address, "reportControlState", "task-done-final");
    ControlledControlState state;
    assert(awaitValue(supervisor, state) && state.marker == "task-done-final");
    assert(state.status.state == AgentLifecycleState.waiting);
    assert(state.status.activeRunId.length == 0);
    assert(!state.status.continuationOutstanding);
    assert(state.status.resumeAllowed);
    assert(state.processCount == 1);
    assert(state.terminalCount == 1 && state.successfulTerminalCount == 1);
}

@("real actor result observations save current documents before the next decision")
@system unittest {
    import std.conv : text;

    auto area = testArea("agent_actor_real_result_commit_order");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "real-result-commit-order", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    resources.controlledAgent.recordResultChat = true;
    dynSend(address, "queueResult", ProcessResult.Status.ok);
    dynSend(address, "queueResult", ProcessResult.Status.needCompression);
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "startTurn", StartTurn("commit-order-request",
            "commit-order-run", "commit order query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("commit-order-request", CommandResultKind.accepted));
    foreach (expected; [
        ProcessResult.Status.ok, ProcessResult.Status.needCompression,
        ProcessResult.Status.unknownFailure
    ]) {
        ControlledStep step;
        assert(awaitValue(supervisor, step));
        assert(step.status == expected);
    }
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "commit-order-run");
    assert(terminal.execution.result.status == ProcessResult.Status.unknownFailure);

    dynSend(address, "reportControlState", "commit-order-final");
    ControlledControlState state;
    assert(awaitValue(supervisor, state) && state.marker == "commit-order-final");
    assert(state.processCount == 3 && state.saveCount == 4, text("processes: ",
            state.processCount, ", saves: ", state.saveCount, ", trace: ", state.events));
    // The first save is the turn-start commit: the query is durable before the first model call.
    assert(state.savedDocuments.length == 4 && state.savedDescriptors.length == 4);
    assert(state.compressionCount == 1);
    assert(state.terminalCount == 1 && state.successfulTerminalCount == 1);
    auto persistedOrder = state.events.filter!(event => event == "process"
            || event == "observer" || event == "save").array;
    assert(persistedOrder == [
        "save", "process", "observer", "save", "process", "observer", "save",
        "process", "observer", "save"
    ], "the turn start and each real result observer must save before the next model decision");
    foreach (index, descriptor; state.savedDescriptors) {
        assert(descriptor == ready.session.descriptor);
        auto savedMessages = state.savedDocuments[index]["messages"].array;
        if (index == 0) {
            assert(savedMessages.length == 2 && savedMessages[1]["content"].str == "commit order query",
                    "the turn-start commit carries the appended query and no model result yet");
            continue;
        }
        assert(savedMessages.map!(entry => entry["content"].str).array.canFind("actor result " ~ index.text),
                "the save port did not receive the current model result");
        if (index == 1) {
            assert(savedMessages[1]["content"].str == "commit order query");
            assert(savedMessages[2]["content"].str == "actor result 1");
        }
    }
    assert(state.lastSavedDocument == state.document);
}

@("an unfinished turn is committed as continuable under its run id")
@system unittest {
    auto area = testArea("agent_actor_resume_marker");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "resume-marker", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    // Whatever the agent committed before the turn must not count as this turn's commit.
    dynSend(address, "reportControlState", "resume-marker-before");
    ControlledControlState before;
    assert(awaitValue(supervisor, before) && before.marker == "resume-marker-before");
    const baseline = before.savedMetas.length;

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "startTurn", StartTurn("marker-request", "marker-run", "marker query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("marker-request", CommandResultKind.accepted));
    ControlledStep step;
    assert(awaitValue(supervisor, step));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "marker-run");

    dynSend(address, "reportControlState", "resume-marker");
    ControlledControlState state;
    assert(awaitValue(supervisor, state) && state.marker == "resume-marker");
    assert(state.savedMetas.length > baseline, "an unfinished turn must be committed");
    // The fixture never completes a turn, so every commit of this turn names the same open run.
    foreach (committed; state.savedMetas[baseline .. $]) {
        assert("resume" in committed.extra, "every commit of a live turn carries the marker");
        auto marker = committed.extra["resume"];
        assert(marker["v"].integer == 1, "the marker carries the version this build reads");
        assert(marker["open"].boolean, "an unfinished turn is durably open");
        assert(marker["runId"].str == "marker-run", "the marker names the run that opened the turn");
    }
    // The close commit only had nothing to write because a commit of this turn had already
    // stored the open marker. Otherwise it would have written it itself.
    assert(terminal.persistence.kind == PersistenceKind.noOp,
            "closing an unfinished turn must not rewrite the marker already stored");
}

@("close and stuck-loop notice failures still reach afterRun and afterRun failures merge errors")
@system unittest {
    auto area = testArea("agent_actor_final_view_safe_point");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "final-view-safe-point", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    CommandResult command;
    ControlledStep step;
    TurnTerminal terminal;
    ControlledControlState state;

    foreach (index, stage; ["close", "notice", "afterRun"]) {
        const runId = "view-" ~ stage;
        const status = stage == "notice" ? ProcessResult.Status.agentStuckInLoop
            : ProcessResult.Status.unknownFailure;
        dynSend(address, "queueResult", status);
        dynSend(address, "injectFailure", stage);
        dynSend(address, "clearControlTrace");
        dynSend(address, "startTurn", StartTurn("request-" ~ stage, runId, "query-" ~ stage));
        assert(awaitValue(supervisor, command));
        assert(command.kind == CommandResultKind.accepted);
        assert(awaitValue(supervisor, step));
        assert(awaitValue(supervisor, terminal));
        assertTerminalExecution(terminal, runId, ExecutionKind.processResult,
                "final-view-safe-point stage " ~ stage);
        assert(terminal.persistence.kind == PersistenceKind.noOp);
        assert(terminal.presentation.kind == PresentationKind.recoveryRequired);
        assert(terminal.presentation.error.canFind("injected " ~ stage ~ " failure"));
        assert(terminal.resumeAllowed);
        if (stage == "afterRun")
            assert(terminal.presentation.error.canFind("afterRun: "));
        else
            assert(!terminal.presentation.error.canFind("afterRun: "));

        dynSend(address, "reportControlState", stage);
        assert(awaitValue(supervisor, state) && state.marker == stage);
        assert(state.events[$ - 1] == "afterRun", "post-run safe point was skipped");
        assert(state.status.viewRecoveryRequired);
        assert(state.processCount == index + 1);
        assert(state.terminalCount == index + 1);
        assert(state.successfulTerminalCount == index + 1);
        assert(!state.status.continuationOutstanding);
        if (stage == "notice")
            assert(state.events[$ - 2][0 .. 7] == "notice:");
    }
}

@("resumed continuation send failure finalizes the active run without losing its observed result")
@system unittest {
    auto area = testArea("agent_actor_resumed_send_failure");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "resume-handoff", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    dynSend(address, "armSchedulePause", 2UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 2);
    dynSend(address, "queueResult", ProcessResult.Status.retryLater);
    dynSend(address, "startTurn", StartTurn("start-resume-failure",
            "run-resume-failure", "query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-resume-failure", CommandResultKind.accepted, null));
    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.retryLater);
    ControlledSchedulePaused paused;
    assert(awaitValue(supervisor, paused) && paused.ordinal == 2);
    assert(paused.status.continuationOutstanding);

    auto viewAckGate = new RunGate;
    auto view = sys.spawn!ControlledViewActor(supervisor.address(), address.weakRef, viewAckGate);
    auto attach = AttachView(null, view.weakRef, "resume-handoff", 0);
    dynSend(address, "attachView", attach);
    resources.continuationGate.releaseFirst();
    ControlledSnapshotOffer offered;
    assert(awaitValue(supervisor, offered), "the current view did not receive a snapshot");

    dynSend(address, "reportControlState", "before-resume");
    ControlledControlState before;
    assert(awaitValue(supervisor, before) && before.marker == "before-resume");
    assert(before.processCount == 1);
    assert(before.status.state == AgentLifecycleState.running);
    assert(before.status.continuationOutstanding);

    dynSend(address, "failNextContinuationSend");
    assert(awaitValue(supervisor, armed) && armed.ordinal == 0);
    viewAckGate.releaseFirst();
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal), "resumed send failure produced no terminal");
    assert(terminal.runId == "run-resume-failure");
    assert(terminal.execution.kind == ExecutionKind.processResult);
    assert(terminal.execution.result.status == ProcessResult.Status.retryLater);
    assert(terminal.execution.error.canFind("resumed continuation handoff failed"));
    assert(terminal.execution.error.canFind("injected resumed continuation send failure"));
    assert(terminal.presentation.kind == PresentationKind.success);

    auto duplicate = SnapshotAck(offered.snapshot.agentId, offered.snapshot.attachmentEpoch,
            offered.snapshot.operationId, offered.snapshot.snapshotId,
            offered.snapshot.projectionRevision, true, null);
    dynSend(address, "snapshotAck", duplicate);
    dynSend(address, "reportControlState", "after-resume-failure");
    ControlledControlState after;
    assert(awaitValue(supervisor, after) && after.marker == "after-resume-failure");
    assert(after.status.state == AgentLifecycleState.waiting);
    assert(after.status.activeRunId.length == 0);
    assert(!after.status.continuationOutstanding);
    assert(after.processCount == 1, "duplicate ACK caused an extra advance");
    assert(after.terminalCount == 1);
    assert(after.successfulTerminalCount == 1);
}

@("assignment activation restores the exact prior document or blocks after rollback failure")
@system unittest {
    auto area = testArea("agent_actor_assignment_activation_rollback");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "assignment-activation", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    dynSend(address, "seedHistory", "rollback sentinel");
    dynSend(address, "reportInitialState", "before-activation-failure");
    ControlledInitialState before;
    assert(awaitValue(supervisor, before));
    assert(before.state.document.toString().canFind("rollback sentinel"));

    dynSend(address, "failAssignedLoads", 1UL);
    auto failedTarget = AgentSessionDescriptor("20260101-000000-aaa1",
            "/tmp/activation-failure.json");
    dynSend(address, "assignSession", AssignSession("activation-failure", failedTarget));
    ActiveSessionChanged activationFailure;
    assert(awaitValue(supervisor, activationFailure));
    assert(activationFailure.oldActiveId == ready.session.descriptor.sessionId);
    assert(activationFailure.newActiveId.length == 0);
    assert(activationFailure.session.descriptor == ready.session.descriptor);
    assert(activationFailure.result.kind == CommandResultKind.failed);
    assert(activationFailure.result.error.canFind("staged session activation failed"));
    assert(activationFailure.result.error.canFind("injected assigned-session activation failure"));
    dynSend(address, "reportInitialState", "after-rollback");
    ControlledInitialState restored;
    assert(awaitValue(supervisor, restored));
    assert(restored.state.document == before.state.document);
    dynSend(address, "reportStatus", "after-rollback");
    ControlledStatus restoredStatus;
    assert(awaitValue(supervisor, restoredStatus));
    assert(restoredStatus.status.state == AgentLifecycleState.waiting);
    assert(sessions.lastSavedDescriptor.sessionId.length == 0);

    dynSend(address, "failAssignedLoads", 2UL);
    auto rollbackTarget = AgentSessionDescriptor("20260101-000000-bbb2",
            "/tmp/rollback-failure.json");
    dynSend(address, "assignSession", AssignSession("rollback-failure", rollbackTarget));
    ActiveSessionChanged rollbackFailure;
    assert(awaitValue(supervisor, rollbackFailure));
    assert(rollbackFailure.newActiveId.length == 0);
    assert(rollbackFailure.session.descriptor.sessionId == ready.session.descriptor.sessionId);
    assert(rollbackFailure.session.descriptor.writeBlocked);
    assert(rollbackFailure.result.kind == CommandResultKind.failed);
    assert(rollbackFailure.result.error.canFind("staged session activation failed"));
    dynSend(address, "reportStatus", "after-rollback-failure");
    ControlledStatus blocked;
    assert(awaitValue(supervisor, blocked));
    assert(blocked.status.state == AgentLifecycleState.blocked);
    dynSend(address, "startTurn", StartTurn("blocked-rollback",
            "blocked-rollback-run", "must not run"));
    CommandResult rejected;
    assert(awaitValue(supervisor, rejected));
    assert(rejected.kind == CommandResultKind.rejected);
    assert(gate.count() == 0);
    assert(sessions.lastSavedDescriptor.sessionId.length == 0);
}

@("same-current metadata and post-activation assignment failures preserve the active identity")
@system unittest {
    auto area = testArea("agent_actor_post_activation_failures");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "post-activation", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    const current = ready.session.descriptor;
    dynSend(address, "reportInitialState", "before-same-current");
    ControlledInitialState before;
    assert(awaitValue(supervisor, before));
    dynSend(address, "injectFailure", "metadata");
    dynSend(address, "assignSession", AssignSession("same-current-metadata", current));
    ActiveSessionChanged sameCurrent;
    assert(awaitValue(supervisor, sameCurrent));
    assert(sameCurrent.operationId == "same-current-metadata");
    assert(sameCurrent.result.kind == CommandResultKind.failed, sameCurrent.result.error);
    assert(sameCurrent.result.error.canFind("same-session metadata synchronization failed"));
    assert(current.sessionId.length != 0 && !current.writeBlocked);
    assert(sameCurrent.oldActiveId == current.sessionId);
    assert(sameCurrent.newActiveId == current.sessionId);
    assert(sameCurrent.session.descriptor == current);

    ActiveSessionChanged duplicate;
    assert(!awaitValue(supervisor, duplicate, 20.dur!"msecs"),
            "one failed assignment must produce exactly one correlated result");
    dynSend(address, "reportInitialState", "after-same-current");
    ControlledInitialState after;
    assert(awaitValue(supervisor, after));
    assert(after.state.document == before.state.document);
    dynSend(address, "reportStatus", "same-current-usable");
    ControlledStatus sameCurrentStatus;
    assert(awaitValue(supervisor, sameCurrentStatus));
    assert(sameCurrentStatus.marker == "same-current-usable");
    assert(sameCurrentStatus.status.state == AgentLifecycleState.waiting);
    assert(!sameCurrentStatus.status.dirty);

    const stages = ["projection", "stats", "metadata"];
    const targetIds = [
        "20260101-000000-ccc3", "20260101-000000-ddd4", "20260101-000000-eee5"
    ];
    string previousId = ready.session.descriptor.sessionId;
    foreach (index, stage; stages) {
        auto target = AgentSessionDescriptor(targetIds[index], "/tmp/post-" ~ stage ~ ".json");
        dynSend(address, "injectFailure", stage);
        dynSend(address, "assignSession", AssignSession("post-" ~ stage, target));
        ActiveSessionChanged changed;
        assert(awaitValue(supervisor, changed));
        assert(changed.operationId == "post-" ~ stage, stage);
        assert(changed.result.kind == CommandResultKind.failed, stage);
        assert(changed.oldActiveId == previousId, stage);
        assert(changed.newActiveId == target.sessionId, stage);
        assert(changed.session.descriptor == target, stage);
        assert(changed.result.error.canFind("assigned-session " ~ stage), changed.result.error);
        dynSend(address, "reportStatus", "post-" ~ stage);
        ControlledStatus status;
        assert(awaitValue(supervisor, status));
        assert(status.marker == "post-" ~ stage);
        assert(status.status.state == AgentLifecycleState.waiting, stage);
        assert(!status.status.dirty, stage);
        previousId = target.sessionId;
    }
}

@("real corrupt bootstrap commits a query only to the distinct recovered session file")
@system unittest {
    import std.file : read, write;

    import llm.app_agent.session_port_adapter : SessionPortAdapter;
    import llm.session.store : SessionStore;

    auto area = testArea("agent_actor_real_corrupt_recovery");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto chatDir = area.workArea ~ "real-chat";
    auto store = new SessionStore(chatDir);
    auto corrupt = store.create();
    auto corruptPath = store.filePathFor(corrupt.id).toString();
    enum corruptContents = "{ deliberately corrupt session\n";
    write(corruptPath, corruptContents);
    auto original = AgentSessionDescriptor(corrupt.id.get, corruptPath);

    auto sessions = new SessionPortAdapter(chatDir);
    auto owners = new OwnerLog;
    auto construction = new ConstructionLog;
    auto resources = new FixtureResourceFactory(&sys, makeRagFactory(owners,
            area.workArea), construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    gate.releaseFirst();
    resources.runGate = gate;
    resources.canned = [
        ProcessResult(status: ProcessResult.Status.unknownFailure)
    ];
    auto bootstrap = makeBootstrap("real-corrupt-recovery");
    bootstrap.initialSession = original;
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            bootstrap, supervisor.address());

    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    assert(ready.state == AgentLifecycleState.waiting);
    auto recovered = ready.session.descriptor;
    assert(recovered.sessionId != original.sessionId);
    assert(recovered.absolutePath != original.absolutePath);
    assert(!recovered.writeBlocked);
    assert(cast(string) read(corruptPath) == corruptContents);

    enum query = "persist only this fresh recovery query";
    dynSend(address, "startTurn", StartTurn("fresh-start", "fresh-run", query));
    CommandResult accepted;
    assert(awaitValue(supervisor, accepted));
    assert(accepted == CommandResult("fresh-start", CommandResultKind.accepted));
    ControlledStep step;
    assert(awaitValue(supervisor, step));
    assert(step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "fresh-run");
    assert(terminal.execution.kind == ExecutionKind.processResult);
    assert(terminal.persistence.kind != PersistenceKind.error, terminal.persistence.error);
    assert(terminal.presentation.kind == PresentationKind.success, terminal.presentation.error);

    auto freshContents = cast(string) read(recovered.absolutePath);
    assert(freshContents.canFind(query));
    assert(cast(string) read(corruptPath) == corruptContents);
}

version (unittest) {
    private PipelineResult actorInvocationGraph(string query, LlmConfig llmConf, RagAccess rag,
            MetricMonitor monitor, bool delegate() interrupt, ReFilter toolFilter,
            IStreamCallback callback) {
        assert(query == "real actor invocation");
        assert(llmConf.codeModels.length == 1 && llmConf.codeModels[0].display == "test-code-model");
        assert(rag !is null && monitor !is null && callback !is null);
        assert(!interrupt());
        monitor.record("invocation", "invocation_tool",
                JSONValue(["local": JSONValue(true)]), "local output", true, 1);
        return PipelineResult(finalOutput: "actual actor graph result", allSuccess: true);
    }

    @("real AgentActor executes a local-resource graph and returns only the invocation metric delta to its main monitor")
    @system unittest {
        bool invocationStopRequested;
        auto stopInvocation = () { invocationStopRequested = true; };
        auto area = testArea("agent_actor_pipeline_invocation");
        auto sys = makeSystem();
        scope (exit) {
            sys.shutdown();
            area.cleanup();
        }
        auto supervisor = scopedActor;
        auto owners = new OwnerLog;
        auto construction = new ConstructionLog;
        auto ragFactory = makeRagFactory(owners, area.workArea);
        auto resources = new FixtureResourceFactory(&sys, ragFactory,
                construction, supervisor.address(), area.workArea);
        auto sessions = new FixtureSessionPort;
        sessions.log = construction;
        sessions.trace = resources.trace;
        sessions.documentStorage = makeStoredSessionDocument();
        auto gate = new RunGate;
        gate.releaseFirst();
        resources.runGate = gate;
        auto view = sys.spawn!ControlledViewActor(supervisor.address(), WeakAddress.init, gate);
        auto control = new ActorPipelineControlPort(view.weakRef, stopInvocation);
        auto address = sys.spawn!ControlledAgentActor(resources, sessions,
                makeBootstrap("pipeline-observed"), supervisor.address(), false, control);
        control.attachAgent(address.weakRef);
        dynSend(view.weakRef, "bindAgent", address.weakRef);
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready) && ready.state == AgentLifecycleState.waiting);

        auto attach = AttachView("attach-pipeline", view.weakRef, "pipeline-observed", 9);
        dynSend(address, "attachView", attach);
        ControlledSnapshotOffer attached;
        assert(awaitValue(supervisor, attached));
        CommandResult attachAccepted;
        assert(awaitValue(supervisor, attachAccepted));
        assert(attachAccepted == CommandResult("attach-pipeline", CommandResultKind.succeeded));
        assert(resources.mainMonitor.getRecentEvents(1).length == 0);
        assert(ragFactory.openedOwners == 1 && ragFactory.outstandingOwners == 1);

        auto dependents = new ServiceLifetimeRegistry(ragFactory, null);
        auto invocation = new StandardPipelineInvocationFactory(control, ragFactory, dependents).create(
                "real actor invocation", &actorInvocationGraph, stopInvocation);
        PipelineResult delivered;
        auto outcome = invocation.run(() => false, null, (PipelineResult result) {
            delivered = result;
        });
        assert(outcome.graphStarted && outcome.graphReturned && outcome.closed, outcome.error);
        assert(!outcome.wasInterrupted && outcome.error.length == 0);
        assert(outcome.result.finalOutput == delivered.finalOutput
                && delivered.finalOutput == "actual actor graph result");
        assert(!invocationStopRequested);
        assert(ragFactory.openedOwners == 2 && ragFactory.closedOwners == 1
                && ragFactory.outstandingOwners == 1);
        assert(dependents.snapshot.length == 1 && dependents.allStopped());
        auto recent = resources.mainMonitor.getRecentEvents(1);
        assert(recent.length == 1 && recent[0].agentName == "invocation"
                && recent[0].toolName == "invocation_tool");
        PipelineLaneEnvelope clear;
        assert(awaitValue(supervisor, clear));
        assert(clear.agentId == "pipeline-observed" && clear.sequence == 1);

        import std.file : exists, readText;

        assert(!(area ~ "monitor.jsonl").exists);
        auto invocationMetric = area ~ ("pipeline-" ~ clear.displayId ~ ".jsonl");
        assert(invocationMetric.exists && invocationMetric.readText.canFind("invocation_tool"));
    }

    private struct TelemetrySnapshotOffer {
        AgentViewSnapshot snapshot;
    }

    private final class TelemetryViewActor {
        private WeakAddress observer;

        this(WeakAddress observer) {
            this.observer = observer;
        }

        void snapshotOffer(AgentViewSnapshot snapshot) {
            sendTest(observer, "telemetrySnapshotOffer", TelemetrySnapshotOffer(snapshot));
        }
    }

    @("real actor telemetry records mailbox pressure, snapshot retries and terminal outcomes")
    @system unittest {
        auto area = testArea("agent_actor_telemetry");
        auto sys = makeSystem();
        scope (exit) {
            sys.shutdown();
            area.cleanup();
        }
        auto supervisor = scopedActor;
        FixtureResourceFactory resources;
        FixtureSessionPort sessions;
        RunGate gate;
        long now;
        auto telemetry = new AgentTelemetry("telemetry-agent", () {
            now += 3;
            return now;
        });
        auto address = spawnControlActor(&sys, supervisor.address(),
                area.workArea, "telemetry-agent", resources, sessions, gate, telemetry);
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready));

        auto view = sys.spawn!TelemetryViewActor(supervisor.address());
        auto attach = AttachView("telemetry-attach-request", view.weakRef, "telemetry-agent", 1);
        dynSend(address, "attachView", attach);
        TelemetrySnapshotOffer first;
        assert(awaitValue(supervisor, first), "the real builder produced no snapshot offer");
        assert(telemetry.snapshot().snapshotBuilds == 1);
        assert(telemetry.snapshot().lastSnapshotRevision == first.snapshot.projectionRevision);
        assert(telemetry.snapshot().lastAttachmentEpoch == 1);
        assert(telemetry.snapshot().snapshotBytesLast > 0);

        auto rejected = SnapshotAck(first.snapshot.agentId, first.snapshot.attachmentEpoch,
                first.snapshot.operationId, first.snapshot.snapshotId,
                first.snapshot.projectionRevision, false, "test view rejected the snapshot");
        dynSend(address, "snapshotAck", rejected);
        TelemetrySnapshotOffer second;
        assert(awaitValue(supervisor, second), "a rejected snapshot was not offered again");
        assert(telemetry.snapshot().snapshotResends == 1);
        assert(telemetry.snapshot().resendReasons[SnapshotResendReason.viewRejected] == 1);
        assert(telemetry.snapshot().snapshotBuilds == 2);

        ViewAckTimeout timeout;
        timeout.agentId = second.snapshot.agentId;
        timeout.attachmentEpoch = second.snapshot.attachmentEpoch;
        timeout.operationId = second.snapshot.operationId;
        timeout.snapshotId = second.snapshot.snapshotId;
        timeout.attempt = 2;
        dynSend(address, "viewAckTimeout", timeout);
        TelemetrySnapshotOffer third;
        assert(awaitValue(supervisor, third), "an ack timeout did not resend the snapshot");
        assert(telemetry.snapshot().snapshotAckTimeouts == 1);
        assert(telemetry.snapshot().resendReasons[SnapshotResendReason.ackTimeout] == 1);
        assert(telemetry.snapshot().snapshotResends == 2);

        auto accepted = SnapshotAck(third.snapshot.agentId, third.snapshot.attachmentEpoch,
                third.snapshot.operationId, third.snapshot.snapshotId,
                third.snapshot.projectionRevision, true, null);
        dynSend(address, "snapshotAck", accepted);
        dynSend(address, "reportControlState", "attached");
        ControlledControlState attached;
        assert(awaitValue(supervisor, attached) && attached.marker == "attached");
        assert(telemetry.snapshot().snapshotAccepts == 1);
        assert(!attached.status.viewRecoveryRequired);

        dynSend(address, "queueResult", ProcessResult.Status.networkFailure);
        dynSend(address, "startTurn", StartTurn("telemetry-start-request",
                "telemetry-run", "telemetry query"));
        dynSend(address, "reportStatus", "queued-behind-step");
        TurnTerminal terminal;
        assert(awaitValue(supervisor, terminal), "the telemetry run produced no terminal");
        assert(terminal.runId == "telemetry-run");
        auto report = telemetry.snapshot();
        assert(report.terminals == 1);
        assert(report.executionOutcomes[terminal.execution.kind] == 1);
        assert(report.saveAttempts >= 1 && report.saveFailures == 0);
        assert(report.commandHighWater >= 1 && report.commandDepth <= report.commandHighWater,
                "the queued control messages must be sampled as a real mailbox depth");
        assert(report.agentMailboxDropped == 0, "an AgentActor mailbox is never a drop policy");
        assert(report.agentId == "telemetry-agent");

        AgentTelemetrySnapshot published;
        assert(awaitValue(supervisor, published),
                "the actor did not publish its counters to the process reader");
        assert(published.agentId == "telemetry-agent" && published.terminals == 1);
        assert(published.saveAttempts == report.saveAttempts);
        assert(published.snapshotBuilds == report.snapshotBuilds);
    }
}

@("the agent-owned prompt build composes each AGENTS.md payload row")
@system unittest {
    import std.file : mkdirRecurse, remove, write;
    import std.path : buildPath;
    import std.string : format, indexOf;
    import std.sumtype : match;

    import std.datetime : Clock;

    import llm.agent_md : AgentMdState, saveAgentMdCache;
    import llm.config : CompressionMode;
    import llm.utility : computeContentHash;
    import my.filter : ReFilter;

    auto area = testArea("agent_prompt_rows");
    scope (exit)
        area.cleanup;

    // A hermetic prompt dir: the base agent prompt, the summary prompt and the
    // nudge templates the Agent loads eagerly.
    auto promptDir = buildPath(area.workArea.toString, "prompt");
    mkdirRecurse(promptDir);
    write(buildPath(promptDir, "SUMMARY.md"), "test summary prompt");
    write(buildPath(promptDir, "AGENT.md"), "test agent prompt");
    writeDefaultNudgeFiles(promptDir);

    auto config = makeAgentTestConfig(promptDir);
    config.dataDir = area.workArea;
    config.dialogueDir = (area.workArea ~ "dialogue").AbsolutePath;

    immutable agentsMdText = "# Fixture agents.md rules\n\n- keep the prompt rows hermetic\n";
    auto agentsMdPath = area.workArea ~ "AGENTS.md";
    write(agentsMdPath.toString, agentsMdText);

    auto rag = new RAG(new TestEmbedder(),
            RagDatabaseConfig(Path("/nonexistent_dir/prompt_rows.db"), "prompt rows"), null);
    auto owned = new OwnedRagAccess(rag);
    scope (exit)
        owned.close();
    auto skills = makeSkillManager(config);
    auto agent = new Agent("prompt-rows", config, skills, null, owned, ReFilter.init);

    // The resources copy the config at construction, so every row builds a
    // fresh owner over the current config: this is the agent's own prompt
    // build, not a shell helper.
    StandardAgentLocalResources makeResources() {
        return new StandardAgentLocalResources(agent, config, owned, null,
                null, null, null, null, null, false, agentsMdPath);
    }

    string systemPromptOf() {
        auto messages = agent.chat.getMessages();
        assert(messages.length > 0, "the prompt build must leave a system message");
        string content;
        messages[0].match!((Message message) { content = message.content; }, (_) {
        });
        return content;
    }

    const rawChecksum = computeContentHash(agentsMdText);
    const topicName = format!"agent_md_%08x"(rawChecksum);
    // No trailing newline: getPrompt strips the composed prompt, and row B
    // (no pointer instruction) has the payload as the last part.
    const generatedSummary = "- stubbed AGENTS.md summary for the prompt rows";
    auto cachePath = area.workArea ~ "agent_md_cache.json";

    // Row A: summary treatment + ragIndex=true -> the cached payload plus the
    // RAG pointer instruction naming the raw checksum topic.
    config.agentsMd.compression.mode = CompressionMode.summary;
    AgentMdState seeded;
    seeded.checksum = rawChecksum;
    seeded.summary = generatedSummary;
    seeded.timestamp = Clock.currTime();
    assert(saveAgentMdCache(cachePath, seeded), "setup: the cache file must be seeded");
    makeResources().rebuildPrompt(false);
    auto rowA = systemPromptOf();
    assert(rowA.canFind(generatedSummary),
            "row A: the summary treatment injects the cached summary");
    assert(rowA.canFind("For detailed explanations, architecture justifications"),
            "row A: the RAG pointer instruction rides along");
    assert(rowA.canFind("query your RAG knowledge base for topic `" ~ topicName ~ "`"),
            "row A: the pointer names the raw checksum topic");
    assert(rowA.indexOf(generatedSummary) < rowA.indexOf("For detailed explanations, architecture justifications"),
            "row A: the payload precedes the pointer instruction");

    // Row B: summary treatment + ragIndex=false -> payload without the pointer.
    config.agentsMd.ragIndex = false;
    makeResources().rebuildPrompt(false);
    auto rowB = systemPromptOf();
    assert(rowB.canFind(generatedSummary), "row B: the cached summary is still the payload");
    assert(!rowB.canFind("For detailed explanations, architecture justifications"),
            "row B: no RAG pointer under ragIndex=false");

    // Row C: summarization fails with no valid cache -> empty payload, base
    // prompt still composed. A missing SUMMARY.md makes the failure
    // deterministic without contacting a model endpoint.
    remove(cachePath.toString);
    remove(buildPath(promptDir, "SUMMARY.md"));
    makeResources().rebuildPrompt(false);
    auto rowC = systemPromptOf();
    assert(rowC.canFind("test agent prompt"), "row C: the base prompt file is still composed");
    assert(!rowC.canFind(generatedSummary), "row C: no payload after the summarization failure");
    assert(!rowC.canFind("For detailed explanations, architecture justifications"),
            "row C: no pointer without a payload");
}

@("turn start commits the appended query with an open marker before the first model call")
@system unittest {
    auto area = testArea("agent_actor_turn_start_commit");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "turn-start-commit", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    // Pause before the first continuation send: the turn-start commit has happened and no
    // model call has run yet.
    dynSend(address, "armSchedulePause", 1UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 1);
    scope (exit)
        resources.continuationGate.releaseFirst();

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "startTurn", StartTurn("start-request", "start-run", "durable query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-request", CommandResultKind.accepted));
    ControlledSchedulePaused paused;
    assert(awaitValue(supervisor, paused) && paused.ordinal == 1);

    assert(paused.status.state == AgentLifecycleState.running);
    assert(!paused.status.dirty, "a successful turn-start commit leaves nothing pending");
    assert(resources.controlledAgent.compressionCalls == 0,
            "the turn-start commit runs without attempting compression");
    const boundary = decodeResumeBoundary(sessions.lastSavedMeta.extra);
    assert(boundary.isOpen, "the turn is durably open before the first model call");
    assert(boundary.runId == "start-run", "the turn-start marker names the accepted run");
    auto users = sessions.lastSavedDocument["messages"].array
        .filter!(message => message["role"].str == "user")
        .map!(message => message["content"].str)
        .array;
    assert(users == ["durable query"], "the turn-start commit carries the appended query");
    assert(sessions.saveCalls == 1, "no advance commit has happened yet");

    resources.continuationGate.releaseFirst();
    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "start-run", ExecutionKind.processResult,
            "turn started by a durable turn-start commit");
}

@("a failed turn-start commit still runs the turn and the next commit rewrites the document")
@system unittest {
    auto area = testArea("agent_actor_turn_start_commit_failure");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "turn-start-commit-failure", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    dynSend(address, "armSchedulePause", 1UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 1);
    scope (exit)
        resources.continuationGate.releaseFirst();

    dynSend(address, "failSaves", 1UL);
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "startTurn", StartTurn("failed-start", "failed-start-run", "retried query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("failed-start", CommandResultKind.accepted));
    ControlledSchedulePaused paused;
    assert(awaitValue(supervisor, paused) && paused.ordinal == 1);

    assert(paused.status.state == AgentLifecycleState.running);
    assert(paused.status.dirty, "the failed turn-start commit leaves the document pending");
    assert(sessions.saveCalls == 1, "the turn-start commit was attempted once");

    resources.continuationGate.releaseFirst();
    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "failed-start-run",
            ExecutionKind.processResult, "turn whose turn-start commit failed");

    dynSend(address, "reportControlState", "after-advance");
    ControlledControlState state;
    assert(awaitValue(supervisor, state) && state.marker == "after-advance");
    assert(state.saveCount == 2, "the advance commit retried the failed turn-start write");
    assert(!state.status.dirty);
    const boundary = decodeResumeBoundary(state.lastSavedMeta.extra);
    assert(boundary.isOpen && boundary.runId == "failed-start-run",
            "the retried commit writes the whole document with the open marker");
    assert(state.lastSavedDocument["messages"].array.map!(message => message["content"].str)
            .array.canFind("retried query"), "the retried commit carries the query");
    assert(terminal.persistence.kind == PersistenceKind.noOp,
            "the close commit found the retried open marker already stored");
}

@("session assignment derives the resume permission from the activated marker")
@system unittest {
    auto area = testArea("agent_actor_assign_resume");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "assign-resume", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    foreach (open; [true, false]) {
        const label = open ? "open" : "closed";
        if (open)
            sessions.extraStorage = parseJSON(
                    `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
        else
            sessions.extraStorage = parseJSON(`{"next_turn_id":1}`);
        const target = AgentSessionDescriptor("20260101-000000-" ~ (open
                ? "aaaa" : "bbbb"), "/tmp/assign-" ~ label ~ ".json");
        dynSend(address, "assignSession", AssignSession("assign-" ~ label, target));
        ActiveSessionChanged changed;
        assert(awaitValue(supervisor, changed));
        assert(changed.result.kind == CommandResultKind.succeeded, changed.result.error);
        assert(changed.newActiveId == target.sessionId);
        dynSend(address, "reportStatus", "assign-" ~ label);
        ControlledStatus status;
        assert(awaitValue(supervisor, status) && status.marker == "assign-" ~ label);
        assert(status.status.state == AgentLifecycleState.waiting);
        assert(status.status.resumeAllowed == open,
                "the activated marker alone decides the resume permission");
    }
}

@("a resumed turn commits its own open marker before the first model call")
@system unittest {
    auto area = testArea("agent_actor_resumed_turn_commit");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto construction = new ConstructionLog;
    auto sessions = new FixtureSessionPort;
    sessions.log = construction;
    // The bootstrapped session was left open by an earlier run.
    sessions.extraStorage = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
    auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
            area.workArea), construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    gate.releaseFirst();
    resources.runGate = gate;
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            makeBootstrap("agent-resumed-turn-commit"), supervisor.address());
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    assert(ready.state == AgentLifecycleState.waiting);
    dynSend(address, "reportStatus", "seeded-open");
    ControlledStatus seeded;
    assert(awaitValue(supervisor, seeded) && seeded.marker == "seeded-open");
    assert(seeded.status.resumeAllowed, "the seeded open marker is the resume permission");

    // Pause before the first continuation send: the resumed turn-start commit has happened
    // and no model call has run yet.
    dynSend(address, "armSchedulePause", 1UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 1);
    scope (exit)
        resources.continuationGate.releaseFirst();

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "resumeTurn", ResumeTurn("resume-request", "resume-run"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("resume-request", CommandResultKind.accepted), command.error);
    ControlledSchedulePaused paused;
    assert(awaitValue(supervisor, paused) && paused.ordinal == 1);

    assert(paused.status.state == AgentLifecycleState.running);
    assert(!paused.status.dirty, "a successful turn-start commit leaves nothing pending");
    assert(sessions.saveCalls == 1, "the resumed turn start is the only commit so far");
    const boundary = decodeResumeBoundary(sessions.lastSavedMeta.extra);
    assert(boundary.isOpen, "the resumed turn is durably open before the first model call");
    assert(boundary.runId == "resume-run", "the marker names the resumed run, not the seed");

    resources.continuationGate.releaseFirst();
    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "resume-run", ExecutionKind.processResult,
            "turn resumed by a durable turn-start commit");
}

@("clear closes the durable resume boundary and a restarted actor reads it as closed")
@system unittest {
    auto area = testArea("agent_actor_clear_resume_boundary");
    scope (exit)
        area.cleanup();
    JSONValue committedDocument;
    JSONValue committedExtra;
    {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto supervisor = scopedActor;
        auto construction = new ConstructionLog;
        auto sessions = new FixtureSessionPort;
        sessions.log = construction;
        sessions.extraStorage = parseJSON(
                `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
        auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
                area.workArea), construction, supervisor.address(), area.workArea);
        auto gate = new RunGate;
        gate.releaseFirst();
        resources.runGate = gate;
        auto address = sys.spawn!ControlledAgentActor(resources, sessions,
                makeBootstrap("agent-clear-boundary"), supervisor.address());
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready), "bootstrap did not publish ready");
        assert(ready.state == AgentLifecycleState.waiting);
        dynSend(address, "reportStatus", "seeded-open");
        ControlledStatus seeded;
        assert(awaitValue(supervisor, seeded) && seeded.marker == "seeded-open");
        assert(seeded.status.resumeAllowed, "the seeded open marker is the resume permission");

        dynSend(address, "clearChat", ClearChat("clear-open"));
        CommandResult command;
        assert(awaitValue(supervisor, command));
        assert(command == CommandResult("clear-open", CommandResultKind.succeeded), command.error);
        dynSend(address, "reportStatus", "after-clear");
        ControlledStatus cleared;
        assert(awaitValue(supervisor, cleared) && cleared.marker == "after-clear");
        assert(!cleared.status.resumeAllowed, "clear publishes the closed durable permission");
        assert(sessions.lastSavedMeta.extra["resume"]["open"].boolean == false,
                "clear commits the closed marker into the saved meta");
        const boundary = decodeResumeBoundary(sessions.lastSavedMeta.extra);
        assert(boundary.state == ResumeState.closed,
                "clear writes the canonical closed marker, never a removed key");
        committedDocument = parseJSON(sessions.lastSavedDocument.toString());
        committedExtra = parseJSON(sessions.lastSavedMeta.extra.toString());
    }
    {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto supervisor = scopedActor;
        auto construction = new ConstructionLog;
        auto sessions = new FixtureSessionPort;
        sessions.log = construction;
        sessions.extraStorage = committedExtra;
        sessions.documentStorage = committedDocument;
        auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
                area.workArea), construction, supervisor.address(), area.workArea);
        auto gate = new RunGate;
        gate.releaseFirst();
        resources.runGate = gate;
        auto address = sys.spawn!ControlledAgentActor(resources, sessions,
                makeBootstrap("agent-after-clear"), supervisor.address());
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready), "restarted bootstrap did not publish ready");
        assert(ready.state == AgentLifecycleState.waiting);
        dynSend(address, "reportStatus", "after-restart");
        ControlledStatus status;
        assert(awaitValue(supervisor, status) && status.marker == "after-restart");
        assert(!status.status.resumeAllowed,
                "an actor bootstrapped over the committed clear result cannot resume");
    }
}

@("forced compression preserves the committed resume marker")
@system unittest {
    auto area = testArea("agent_actor_compact_resume_boundary");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto construction = new ConstructionLog;
    auto sessions = new FixtureSessionPort;
    sessions.log = construction;
    sessions.extraStorage = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
    auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
            area.workArea), construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    gate.releaseFirst();
    resources.runGate = gate;
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            makeBootstrap("agent-compact-boundary"), supervisor.address());
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready), "bootstrap did not publish ready");
    assert(ready.state == AgentLifecycleState.waiting);

    dynSend(address, "seedHistory", "compress me");
    dynSend(address, "queueCompression", true);
    dynSend(address, "forceCompact", ForceCompact("compact-preserve"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("compact-preserve", CommandResultKind.succeeded), command.error);
    assert(sessions.saveCalls == 1, "the rewriting compression committed the rewritten history");
    const boundary = decodeResumeBoundary(sessions.lastSavedMeta.extra);
    assert(boundary.isOpen, "compression must not close the resume boundary");
    assert(boundary.runId == "seed-run", "compression must not rewrite the marker run id");
    assert(sessions.lastSavedMeta.extra["resume"]["open"].boolean,
            "the committed marker keeps open:true");
}

@("session assignment preserves the outgoing open marker and reads the incoming one")
@system unittest {
    auto area = testArea("agent_actor_assign_preserve_resume");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto construction = new ConstructionLog;
    auto sessions = new FixtureSessionPort;
    sessions.log = construction;
    sessions.extraStorage = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"outgoing-run"}}`);
    auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
            area.workArea), construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    gate.releaseFirst();
    resources.runGate = gate;
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            makeBootstrap("agent-assign-preserve"), supervisor.address());
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready), "bootstrap did not publish ready");
    assert(ready.state == AgentLifecycleState.waiting);
    dynSend(address, "reportStatus", "seeded-open");
    ControlledStatus seeded;
    assert(awaitValue(supervisor, seeded) && seeded.marker == "seeded-open");
    assert(seeded.status.resumeAllowed, "the seeded open marker is the resume permission");

    // Leave the outgoing session dirty with a failed clear commit: the pre-switch commit then
    // has something to write and exercises the preserve policy instead of a no-op.
    dynSend(address, "failSaves", 1UL);
    dynSend(address, "clearChat", ClearChat("failed-clear"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command.requestId == "failed-clear" && command.kind == CommandResultKind.failed);
    assert(command.error.canFind("clear commit"));
    dynSend(address, "reportStatus", "dirty-outgoing");
    ControlledStatus dirty;
    assert(awaitValue(supervisor, dirty) && dirty.marker == "dirty-outgoing");
    assert(dirty.status.dirty, "the failed clear left the outgoing session pending");
    assert(dirty.status.resumeAllowed, "a failed clear commit keeps the last durable permission");

    sessions.extraStorage = parseJSON(`{"next_turn_id":1}`);
    const target = AgentSessionDescriptor("20260101-000000-cccc", "/tmp/assign-preserve.json");
    dynSend(address, "assignSession", AssignSession("assign-preserve", target));
    ActiveSessionChanged changed;
    assert(awaitValue(supervisor, changed));
    assert(changed.result.kind == CommandResultKind.succeeded, changed.result.error);
    assert(changed.newActiveId == target.sessionId);
    assert(sessions.lastSavedMeta.descriptor.sessionId == "20260101-000000-abcd",
            "the pre-switch commit belongs to the outgoing session");
    assert(sessions.lastSavedMeta.descriptor.absolutePath == "/tmp/agent-assign-preserve.json",
            "the pre-switch commit targets the outgoing session file");
    const outgoing = decodeResumeBoundary(sessions.lastSavedMeta.extra);
    assert(outgoing.isOpen, "switching away must not close the outgoing session's open turn");
    assert(outgoing.runId == "outgoing-run", "the pre-switch commit preserves the marker verbatim");
    dynSend(address, "reportStatus", "after-switch");
    ControlledStatus after;
    assert(awaitValue(supervisor, after) && after.marker == "after-switch");
    assert(after.status.state == AgentLifecycleState.waiting);
    assert(!after.status.resumeAllowed,
            "the activated session's own closed marker decides its permission");

    sessions.extraStorage = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"incoming-run"}}`);
    const openTarget = AgentSessionDescriptor("20260101-000000-dddd",
            "/tmp/assign-preserve-open.json");
    dynSend(address, "assignSession", AssignSession("assign-preserve-open", openTarget));
    assert(awaitValue(supervisor, changed));
    assert(changed.result.kind == CommandResultKind.succeeded, changed.result.error);
    assert(changed.newActiveId == openTarget.sessionId);
    dynSend(address, "reportStatus", "after-open-switch");
    ControlledStatus afterOpen;
    assert(awaitValue(supervisor, afterOpen) && afterOpen.marker == "after-open-switch");
    assert(afterOpen.status.resumeAllowed,
            "the activated session's own open marker grants the permission");
}

@("a failed close commit keeps the last durable open resume permission")
@system unittest {
    auto area = testArea("agent_actor_failed_close_durable_permission");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "failed-close-durable", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    // Pause before the second continuation: the turn-start commit already stored the open
    // marker, and the first process step has run.
    dynSend(address, "armSchedulePause", 2UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 2);
    scope (exit)
        resources.continuationGate.releaseFirst();

    dynSend(address, "queueResult", ProcessResult.Status.retryLater);
    dynSend(address, "startTurn", StartTurn("close-fail-request",
            "close-fail-run", "close query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("close-fail-request", CommandResultKind.accepted),
            command.error);
    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.retryLater);
    ControlledSchedulePaused paused;
    assert(awaitValue(supervisor, paused) && paused.ordinal == 2);
    const durable = decodeResumeBoundary(sessions.lastSavedMeta.extra);
    assert(durable.isOpen && durable.runId == "close-fail-run",
            "the open marker is durable before the close");

    // The second step completes the turn, and the close commit is the next write. It fails.
    dynSend(address, "completeResult", ProcessResult.Status.ok);
    dynSend(address, "failSaves", 1UL);
    resources.continuationGate.releaseFirst();
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.ok);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "close-fail-run");
    assert(terminal.execution.kind == ExecutionKind.completed, terminal.execution.error);
    assert(terminal.persistence.kind == PersistenceKind.error,
            "the failed close commit is reported");
    assert(terminal.persistence.error.canFind("injected save failure"));
    assert(terminal.resumeAllowed,
            "the failed close keeps the last durable open marker as the permission");

    dynSend(address, "reportStatus", "after-close-failure");
    ControlledStatus status;
    assert(awaitValue(supervisor, status) && status.marker == "after-close-failure");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(status.status.resumeAllowed,
            "the live permission agrees with the terminal and the committed marker");
}

@("a cold restart over an open marker grants the resume permission and accepts /c")
@system unittest {
    auto area = testArea("agent_actor_resume_open_restart");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto construction = new ConstructionLog;
    auto sessions = new FixtureSessionPort;
    sessions.log = construction;
    sessions.extraStorage = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
    sessions.documentStorage = parseJSON(
            `{"messages":[{"role":"user","content":"interrupted query"}]}`);
    auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
            area.workArea), construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    gate.releaseFirst();
    resources.runGate = gate;
    resources.canned = [
        ProcessResult(status: ProcessResult.Status.unknownFailure)
    ];
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            makeBootstrap("resume-restart"), supervisor.address(), /*deferStart*/ true);
    ControlledSpawned spawned;
    assert(awaitValue(supervisor, spawned) && spawned.armed);
    dynSend(address, "startAfterMonitor");
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    assert(ready.state == AgentLifecycleState.waiting);
    dynSend(address, "reportStatus", "after-restart");
    ControlledStatus status;
    assert(awaitValue(supervisor, status) && status.marker == "after-restart");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(status.status.resumeAllowed, "the durable open marker grants the permission");

    dynSend(address, "resumeTurn", ResumeTurn("r1", "run-1"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("r1", CommandResultKind.accepted), command.error);
    ControlledStep step;
    assert(awaitValue(supervisor, step));
    assert(step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "run-1", ExecutionKind.processResult,
            "resumed turn after restart");
    assert(terminal.resumeAllowed, "the stepped turn still has a durable open marker");
    const committed = decodeResumeBoundary(sessions.lastSavedMeta.extra);
    assert(committed.isOpen && committed.runId == "run-1",
            "the committed marker names the resumed turn, not the seed");
}

@("a cold restart over a closed or absent marker refuses /c as a completed turn")
@system unittest {
    auto area = testArea("agent_actor_resume_closed_restart");
    scope (exit)
        area.cleanup();
    // One system per case: the first agent's RAG must be closed before the second one opens the
    // same fixture database.
    foreach (extra; [
        parseJSON(`{"next_turn_id":1,"resume":{"v":1,"open":false}}`),
        parseJSON(`{"next_turn_id":1}`)
    ]) {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto supervisor = scopedActor;
        auto construction = new ConstructionLog;
        auto sessions = new FixtureSessionPort;
        sessions.log = construction;
        sessions.extraStorage = extra;
        auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
                area.workArea), construction, supervisor.address(), area.workArea);
        auto gate = new RunGate;
        gate.releaseFirst();
        resources.runGate = gate;
        auto address = sys.spawn!ControlledAgentActor(resources, sessions,
                makeBootstrap("resume-closed"), supervisor.address(), /*deferStart*/ true);
        ControlledSpawned spawned;
        assert(awaitValue(supervisor, spawned) && spawned.armed);
        dynSend(address, "startAfterMonitor");
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready));
        assert(ready.state == AgentLifecycleState.waiting);
        dynSend(address, "reportStatus", "after-restart");
        ControlledStatus status;
        assert(awaitValue(supervisor, status) && status.marker == "after-restart");
        assert(status.status.state == AgentLifecycleState.waiting);
        assert(!status.status.resumeAllowed, "a closed or absent marker is not resumable");

        dynSend(address, "resumeTurn", ResumeTurn("r1", "run-1"));
        CommandResult command;
        assert(awaitValue(supervisor, command));
        assert(command == CommandResult("r1", CommandResultKind.rejected,
                "resume requires an open turn: the last durable turn is complete"), command.error);
    }
}

@("an unreadable resume marker bootstraps without recovery and refuses /c as unreadable")
@system unittest {
    auto area = testArea("agent_actor_resume_marker_unreadable");
    scope (exit)
        area.cleanup();
    // One system per case: the first agent's RAG must be closed before the second one opens the
    // same fixture database.
    foreach (extra; [
        parseJSON(`{"resume":"not-an-object"}`),
        parseJSON(`{"resume":{"v":2,"open":true}}`)
    ]) {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto supervisor = scopedActor;
        auto construction = new ConstructionLog;
        auto sessions = new FixtureSessionPort;
        sessions.log = construction;
        sessions.extraStorage = extra;
        auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
                area.workArea), construction, supervisor.address(), area.workArea);
        auto gate = new RunGate;
        gate.releaseFirst();
        resources.runGate = gate;
        auto bootstrap = makeBootstrap("resume-unreadable");
        auto address = sys.spawn!ControlledAgentActor(resources, sessions,
                bootstrap, supervisor.address(), /*deferStart*/ true);
        ControlledSpawned spawned;
        assert(awaitValue(supervisor, spawned) && spawned.armed);
        dynSend(address, "startAfterMonitor");
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready));
        assert(ready.state == AgentLifecycleState.waiting);
        AgentBootstrapFailed failed;
        assert(!awaitValue(supervisor, failed, 20.dur!"msecs"),
                "an unreadable marker must not fail the bootstrap");
        assert(sessions.createFreshCalls == 0, "an unreadable marker must not cause recovery");
        assert(ready.session.descriptor.sessionId == bootstrap.initialSession.sessionId,
                "the selected session stays assigned, not replaced by a fresh one");
        dynSend(address, "reportStatus", "after-unreadable");
        ControlledStatus status;
        assert(awaitValue(supervisor, status) && status.marker == "after-unreadable");
        assert(status.status.state == AgentLifecycleState.waiting);
        assert(!status.status.resumeAllowed, "an unreadable marker is not an open turn");

        dynSend(address, "resumeTurn", ResumeTurn("r1", "run-1"));
        CommandResult command;
        assert(awaitValue(supervisor, command));
        assert(command == CommandResult("r1", CommandResultKind.rejected,
                "resume requires an open turn: the session resume marker is unreadable"),
                command.error);
    }
}

@("a blocked session refuses /c with the idle-agent reason before the boundary check")
@system unittest {
    auto area = testArea("agent_actor_resume_blocked");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto construction = new ConstructionLog;
    auto sessions = new FixtureSessionPort;
    sessions.log = construction;
    sessions.extraStorage = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
    sessions.loadError = "corrupt assigned history";
    auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
            area.workArea), construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    gate.releaseFirst();
    resources.runGate = gate;
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            makeBootstrap("resume-blocked"), supervisor.address(), /*deferStart*/ true);
    ControlledSpawned spawned;
    assert(awaitValue(supervisor, spawned) && spawned.armed);
    dynSend(address, "startAfterMonitor");
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    assert(ready.state == AgentLifecycleState.blocked);
    assert(ready.error.canFind("corrupt assigned history"));

    dynSend(address, "resumeTurn", ResumeTurn("r1", "run-1"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("r1", CommandResultKind.rejected,
            "resume requires an idle agent (state: blocked)"), command.error);
}

@("resume requires a run id on an open marker and reports the busy lifecycle for a second /c")
@system unittest {
    auto area = testArea("agent_actor_resume_run_id_and_busy");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto construction = new ConstructionLog;
    auto sessions = new FixtureSessionPort;
    sessions.log = construction;
    sessions.extraStorage = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
    auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
            area.workArea), construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    gate.releaseFirst();
    resources.runGate = gate;
    resources.canned = [
        ProcessResult(status: ProcessResult.Status.unknownFailure)
    ];
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            makeBootstrap("resume-run-id"), supervisor.address(), /*deferStart*/ true);
    ControlledSpawned spawned;
    assert(awaitValue(supervisor, spawned) && spawned.armed);
    dynSend(address, "startAfterMonitor");
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    dynSend(address, "resumeTurn", ResumeTurn("empty-run-id", ""));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("empty-run-id", CommandResultKind.rejected,
            "resume requires a run id"), command.error);

    // Pause before the first continuation so the resumed run stays active while the
    // second /c is evaluated.
    dynSend(address, "armSchedulePause", 1UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 1);
    scope (exit)
        resources.continuationGate.releaseFirst();

    dynSend(address, "resumeTurn", ResumeTurn("first-resume", "run-1"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("first-resume", CommandResultKind.accepted), command.error);
    ControlledSchedulePaused paused;
    assert(awaitValue(supervisor, paused) && paused.ordinal == 1);
    assert(paused.status.state == AgentLifecycleState.running);

    // The paused continuation holds the actor thread until the gate is released, so the
    // second /c is only evaluated after the release. It queues ahead of the continuation.
    dynSend(address, "resumeTurn", ResumeTurn("second-resume", "run-2"));
    resources.continuationGate.releaseFirst();
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("second-resume", CommandResultKind.rejected,
            "resume requires an idle agent (state: running)"), command.error);

    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "run-1", ExecutionKind.processResult,
            "resumed turn after an empty run id and a busy second resume");
}

@("a busy agent with a closed boundary reports the idle-agent reason, never a boundary text")
@system unittest {
    auto area = testArea("agent_actor_resume_busy_closed");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto construction = new ConstructionLog;
    auto sessions = new FixtureSessionPort;
    sessions.log = construction;
    auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
            area.workArea), construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    gate.releaseFirst();
    resources.runGate = gate;
    resources.canned = [
        ProcessResult(status: ProcessResult.Status.unknownFailure)
    ];
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            makeBootstrap("resume-busy-closed"), supervisor.address(), /*deferStart*/ true);
    ControlledSpawned spawned;
    assert(awaitValue(supervisor, spawned) && spawned.armed);
    dynSend(address, "startAfterMonitor");
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    assert(!decodeResumeBoundary(sessions.extraStorage).isOpen,
            "the fixture starts with a closed boundary");

    // Fail the turn-start commit so the turn runs while the committed boundary stays closed.
    dynSend(address, "armSchedulePause", 1UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 1);
    scope (exit)
        resources.continuationGate.releaseFirst();
    dynSend(address, "failSaves", 1UL);
    dynSend(address, "startTurn", StartTurn("busy-closed-start", "busy-closed-run", "query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("busy-closed-start", CommandResultKind.accepted), command.error);
    ControlledSchedulePaused paused;
    assert(awaitValue(supervisor, paused) && paused.ordinal == 1);
    assert(paused.status.state == AgentLifecycleState.running);
    assert(sessions.saveCalls == 1 && sessions.lastSavedMeta.extra["resume"]["open"].boolean,
            "the failed turn-start commit attempted to open the boundary");
    assert(!decodeResumeBoundary(sessions.extraStorage).isOpen,
            "the failed commit leaves the stored boundary closed");

    // The paused continuation holds the actor thread, and the released /c queues ahead of it.
    dynSend(address, "resumeTurn", ResumeTurn("busy-closed-resume", "busy-closed-again"));
    resources.continuationGate.releaseFirst();
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("busy-closed-resume", CommandResultKind.rejected,
            "resume requires an idle agent (state: running)"), command.error);

    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "busy-closed-run",
            ExecutionKind.processResult, "turn whose turn-start commit failed");
    const committed = decodeResumeBoundary(sessions.lastSavedMeta.extra);
    assert(committed.isOpen && committed.runId == "busy-closed-run",
            "the next successful commit opens the boundary under the running turn");
}

@("a kill after the turn-start commit is resumable from the durable pair")
@system unittest {
    auto area = testArea("agent_actor_resume_kill_after_turn_start");
    scope (exit)
        area.cleanup();
    JSONValue killedExtra;
    JSONValue killedDocument;
    {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto supervisor = scopedActor;
        FixtureResourceFactory resources;
        FixtureSessionPort sessions;
        RunGate gate;
        auto address = spawnControlActor(&sys, supervisor.address(),
                area.workArea, "kill-mid-turn", resources, sessions, gate);
        scope (exit)
            gate.releaseFirst();
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready));

        gate.rearm();
        dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
        dynSend(address, "startTurn", StartTurn("kill-request", "run-1", "interrupted query"));
        CommandResult command;
        assert(awaitValue(supervisor, command));
        assert(command == CommandResult("kill-request", CommandResultKind.accepted), command.error);
        ControlledProcessEntered entered;
        assert(awaitValue(supervisor, entered) && entered.ordinal == 1);

        // The actor thread is parked inside the first model call, so the durable state a kill
        // here would leave is exactly what the turn-start commit wrote: no advance save yet.
        assert(sessions.saveCalls == 1, "only the turn-start commit has been written");
        assert(sessions.savedMetas.length == 1 && sessions.savedDocuments.length == 1);
        const boundary = decodeResumeBoundary(sessions.lastSavedMeta.extra);
        assert(boundary.isOpen && boundary.runId == "run-1",
                "the turn-start commit opens the boundary under the accepted run");
        assert(sessions.lastSavedMeta.extra["resume"]["open"].boolean);
        assert(sessions.lastSavedMeta.extra["resume"]["runId"].str == "run-1");
        auto killedUsers = sessions.lastSavedDocument["messages"].array
            .filter!(message => message["role"].str == "user")
            .map!(message => message["content"].str)
            .array;
        assert(killedUsers == ["interrupted query"],
                "the turn-start commit carries the query before the first model call");

        gate.releaseFirst();
        ControlledStep step;
        assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
        TurnTerminal terminal;
        assert(awaitValue(supervisor, terminal));
        assertTerminalExecution(terminal, "run-1", ExecutionKind.processResult,
                "turn killed after its committed turn start");
        assert(terminal.resumeAllowed, "the answered-not-completed turn stays resumable");

        dynSend(address, "reportControlState", "after-kill");
        ControlledControlState state;
        assert(awaitValue(supervisor, state) && state.marker == "after-kill");
        assert(state.saveCount == 1, "no advance save was written after the turn start");
        assert(state.lastSavedMeta.extra["resume"]["open"].boolean);
        assert(state.lastSavedMeta.extra["resume"]["runId"].str == "run-1");
        auto durableUsers = state.lastSavedDocument["messages"].array
            .filter!(message => message["role"].str == "user")
            .map!(message => message["content"].str)
            .array;
        assert(durableUsers == ["interrupted query"]);
        assert(state.status.state == AgentLifecycleState.waiting);
        assert(state.status.resumeAllowed);
        killedExtra = parseJSON(state.lastSavedMeta.extra.toString());
        killedDocument = parseJSON(state.lastSavedDocument.toString());
    }
    {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto supervisor = scopedActor;
        auto construction = new ConstructionLog;
        auto sessions = new FixtureSessionPort;
        sessions.log = construction;
        sessions.extraStorage = killedExtra;
        sessions.documentStorage = killedDocument;
        auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
                area.workArea), construction, supervisor.address(), area.workArea);
        auto gate = new RunGate;
        gate.releaseFirst();
        resources.runGate = gate;
        resources.canned = [
            ProcessResult(status: ProcessResult.Status.unknownFailure)
        ];
        auto address = sys.spawn!ControlledAgentActor(resources, sessions,
                makeBootstrap("kill-mid-turn-restart"), supervisor.address(), /*deferStart*/ true);
        ControlledSpawned spawned;
        assert(awaitValue(supervisor, spawned) && spawned.armed);
        dynSend(address, "startAfterMonitor");
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready));
        assert(ready.state == AgentLifecycleState.waiting);
        dynSend(address, "reportStatus", "after-restart");
        ControlledStatus status;
        assert(awaitValue(supervisor, status) && status.marker == "after-restart");
        assert(status.status.state == AgentLifecycleState.waiting);
        assert(status.status.resumeAllowed, "the killed turn's durable marker is resumable");

        dynSend(address, "resumeTurn", ResumeTurn("resume-killed", "resume-killed-run"));
        CommandResult command;
        assert(awaitValue(supervisor, command));
        assert(command == CommandResult("resume-killed", CommandResultKind.accepted), command.error);
        ControlledStep step;
        assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
        TurnTerminal terminal;
        assert(awaitValue(supervisor, terminal));
        assertTerminalExecution(terminal, "resume-killed-run",
                ExecutionKind.processResult, "resumed turn after the killed turn start");
    }
}

@("a compression throw at turn start keeps the durable turn open and /c legal")
@system unittest {
    import std.array : replicate;

    auto area = testArea("agent_actor_turn_start_compression_throw");
    scope (exit)
        area.cleanup();
    JSONValue thrownExtra;
    JSONValue thrownDocument;
    {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto supervisor = scopedActor;
        auto construction = new ConstructionLog;
        auto sessions = new FixtureSessionPort;
        sessions.log = construction;
        // A history past the 90% threshold makes the next turn start compress.
        JSONValue seededMessage;
        seededMessage["role"] = "user";
        seededMessage["content"] = "x".replicate(16000);
        JSONValue seededDocument;
        seededDocument["messages"] = JSONValue([seededMessage]);
        sessions.documentStorage = seededDocument;
        auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
                area.workArea), construction, supervisor.address(), area.workArea);
        auto gate = new RunGate;
        gate.releaseFirst();
        resources.runGate = gate;
        auto address = sys.spawn!ControlledAgentActor(resources, sessions,
                makeBootstrap("compression-throw"), supervisor.address());
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready));

        runCompletedTurn(address, supervisor, "complete-request", "complete-run", "answered");
        dynSend(address, "reportControlState", "completed");
        ControlledControlState state;
        assert(awaitValue(supervisor, state) && state.marker == "completed");
        assert(!decodeResumeBoundary(state.lastSavedMeta.extra).isOpen,
                "the completed turn closed the boundary");
        const processesBefore = state.processCount;

        dynSend(address, "failCompression");
        dynSend(address, "startTurn", StartTurn("thrown-request", "thrown-run", "unanswered"));
        CommandResult command;
        assert(awaitValue(supervisor, command));
        assert(command == CommandResult("thrown-request", CommandResultKind.accepted),
                command.error);
        TurnTerminal terminal;
        assert(awaitValue(supervisor, terminal));
        assertTerminalExecution(terminal, "thrown-run", ExecutionKind.failed,
                "turn-start compression failure");
        assert(terminal.execution.error.canFind("injected compression failure"),
                terminal.execution.error);
        assert(terminal.resumeAllowed, "the failed turn start keeps the durable turn open");

        dynSend(address, "reportControlState", "compression-throw");
        assert(awaitValue(supervisor, state) && state.marker == "compression-throw");
        assert(state.processCount == processesBefore,
                "a turn-start compression throw must not reach the model");
        assert(state.status.state == AgentLifecycleState.waiting);
        assert(state.status.resumeAllowed, "the live status agrees with the durable open marker");
        const boundary = decodeResumeBoundary(state.lastSavedMeta.extra);
        assert(boundary.isOpen && boundary.runId == "thrown-run",
                "the close commit opens the boundary under the failed run");
        assert(state.lastSavedMeta.extra["resume"]["open"].boolean);
        thrownExtra = parseJSON(state.lastSavedMeta.extra.toString());
        thrownDocument = parseJSON(state.lastSavedDocument.toString());

        dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
        dynSend(address, "resumeTurn", ResumeTurn("resume-after-throw", "resume-after-throw-run"));
        assert(awaitValue(supervisor, command));
        assert(command == CommandResult("resume-after-throw",
                CommandResultKind.accepted), command.error);
        ControlledStep step;
        assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
        assert(awaitValue(supervisor, terminal));
        assertTerminalExecution(terminal, "resume-after-throw-run",
                ExecutionKind.processResult, "turn resumed after a compression throw");
    }
    {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto supervisor = scopedActor;
        auto construction = new ConstructionLog;
        auto sessions = new FixtureSessionPort;
        sessions.log = construction;
        sessions.extraStorage = thrownExtra;
        sessions.documentStorage = thrownDocument;
        auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
                area.workArea), construction, supervisor.address(), area.workArea);
        auto gate = new RunGate;
        gate.releaseFirst();
        resources.runGate = gate;
        resources.canned = [
            ProcessResult(status: ProcessResult.Status.unknownFailure)
        ];
        auto address = sys.spawn!ControlledAgentActor(resources, sessions,
                makeBootstrap("compression-throw-restart"), supervisor.address(), /*deferStart*/
                true);
        ControlledSpawned spawned;
        assert(awaitValue(supervisor, spawned) && spawned.armed);
        dynSend(address, "startAfterMonitor");
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready));
        assert(ready.state == AgentLifecycleState.waiting);
        dynSend(address, "reportStatus", "after-restart");
        ControlledStatus status;
        assert(awaitValue(supervisor, status) && status.marker == "after-restart");
        assert(status.status.state == AgentLifecycleState.waiting);
        assert(status.status.resumeAllowed, "the failed turn start is resumable after a restart");

        dynSend(address, "resumeTurn", ResumeTurn("restart-resume", "restart-resume-run"));
        CommandResult command;
        assert(awaitValue(supervisor, command));
        assert(command == CommandResult("restart-resume", CommandResultKind.accepted),
                command.error);
        ControlledStep step;
        assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
        TurnTerminal terminal;
        assert(awaitValue(supervisor, terminal));
        assertTerminalExecution(terminal, "restart-resume-run", ExecutionKind.processResult,
                "resumed turn after a restart over the compression-throw pair");
    }
}

@("a completed turn with a clean history writes the closed marker in one extra save")
@system unittest {
    auto area = testArea("agent_actor_resume_marker_only_close");
    scope (exit)
        area.cleanup();
    JSONValue closedExtra;
    JSONValue closedDocument;
    {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto supervisor = scopedActor;
        FixtureResourceFactory resources;
        FixtureSessionPort sessions;
        RunGate gate;
        auto address = spawnControlActor(&sys, supervisor.address(),
                area.workArea, "marker-only-close", resources, sessions, gate);
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready));

        const terminal = runCompletedTurn(address, supervisor,
                "completed-request", "completed-run", "answered");
        assert(terminal.execution.kind == ExecutionKind.completed);
        dynSend(address, "reportControlState", "completed");
        ControlledControlState state;
        assert(awaitValue(supervisor, state) && state.marker == "completed");
        assert(state.status.state == AgentLifecycleState.waiting);
        assert(state.lastSavedMeta.extra["resume"]["open"].boolean == false,
                "the completed turn commits the closed marker");
        assert(state.lastSavedDocument == state.document,
                "the close is marker-only: the saved document equals the live document");
        // A marker change is itself a pending commit. A clean history leaves the advance
        // nothing to write (the open marker is unchanged and the result carries no chat), so
        // the two saves are the turn start and exactly one marker-only close.
        assert(state.saveCount == 2,
                "turn-start commit + no advance commit + one marker-only close");
        assert(state.savedMetas.length == 2 && state.savedDocuments.length == 2);
        assert(state.savedDocuments[0] == state.savedDocuments[1],
                "the marker-only close writes the same document again");
        closedExtra = parseJSON(state.lastSavedMeta.extra.toString());
        closedDocument = parseJSON(state.lastSavedDocument.toString());
    }
    {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto supervisor = scopedActor;
        auto construction = new ConstructionLog;
        auto sessions = new FixtureSessionPort;
        sessions.log = construction;
        sessions.extraStorage = closedExtra;
        sessions.documentStorage = closedDocument;
        auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
                area.workArea), construction, supervisor.address(), area.workArea);
        auto gate = new RunGate;
        gate.releaseFirst();
        resources.runGate = gate;
        auto address = sys.spawn!ControlledAgentActor(resources, sessions,
                makeBootstrap("marker-only-close-restart"), supervisor.address(), /*deferStart*/
                true);
        ControlledSpawned spawned;
        assert(awaitValue(supervisor, spawned) && spawned.armed);
        dynSend(address, "startAfterMonitor");
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready));
        assert(ready.state == AgentLifecycleState.waiting);
        dynSend(address, "reportStatus", "after-restart");
        ControlledStatus status;
        assert(awaitValue(supervisor, status) && status.marker == "after-restart");
        assert(!status.status.resumeAllowed, "a closed marker is not resumable");

        dynSend(address, "resumeTurn", ResumeTurn("r1", "run-1"));
        CommandResult command;
        assert(awaitValue(supervisor, command));
        assert(command == CommandResult("r1", CommandResultKind.rejected,
                "resume requires an open turn: the last durable turn is complete"), command.error);
    }
}

@("session assignment activates a per-session open marker and accepts /c")
@system unittest {
    auto area = testArea("agent_actor_assign_per_session_open");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "assign-open-marker", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    const target = AgentSessionDescriptor("20260101-000000-a101",
            "/tmp/assign-open-marker-target.json");
    sessions.extraBySessionId[target.sessionId] = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
    dynSend(address, "assignSession", AssignSession("assign-open", target));
    ActiveSessionChanged changed;
    assert(awaitValue(supervisor, changed));
    assert(changed.result.kind == CommandResultKind.succeeded, changed.result.error);
    assert(changed.newActiveId == target.sessionId);
    assert(sessions.saveCalls == 0, "assignment must not write the session file");
    dynSend(address, "reportStatus", "assigned-open");
    ControlledStatus status;
    assert(awaitValue(supervisor, status) && status.marker == "assigned-open");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(status.status.resumeAllowed, "the target's own open marker grants the permission");

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "resumeTurn", ResumeTurn("resume-open-target", "resume-open-run"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("resume-open-target", CommandResultKind.accepted),
            command.error);
    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "resume-open-run",
            ExecutionKind.processResult, "resumed turn on the assigned open target");
}

@("session assignment to a closed or unmarked session refuses /c as a completed turn")
@system unittest {
    auto area = testArea("agent_actor_assign_per_session_closed");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "assign-closed-marker", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    foreach (seeded; [true, false]) {
        const label = seeded ? "marker" : "absent";
        const target = AgentSessionDescriptor("20260101-000000-b10" ~ (seeded
                ? "1" : "2"), "/tmp/assign-closed-" ~ label ~ ".json");
        if (seeded)
            sessions.extraBySessionId[target.sessionId] = parseJSON(
                    `{"next_turn_id":1,"resume":{"v":1,"open":false}}`);
        // The absent case has no per-session seed: the fixture's default extra has no resume key.
        dynSend(address, "assignSession", AssignSession("assign-closed-" ~ label, target));
        ActiveSessionChanged changed;
        assert(awaitValue(supervisor, changed));
        assert(changed.result.kind == CommandResultKind.succeeded, changed.result.error);
        assert(changed.newActiveId == target.sessionId);
        dynSend(address, "reportStatus", "assigned-" ~ label);
        ControlledStatus status;
        assert(awaitValue(supervisor, status) && status.marker == "assigned-" ~ label);
        assert(status.status.state == AgentLifecycleState.waiting);
        assert(!status.status.resumeAllowed, "a closed or absent marker is not resumable");

        dynSend(address, "resumeTurn", ResumeTurn("resume-closed-" ~ label, "resume-closed-run"));
        CommandResult command;
        assert(awaitValue(supervisor, command));
        assert(command == CommandResult("resume-closed-" ~ label, CommandResultKind.rejected,
                "resume requires an open turn: the last durable turn is complete"), command.error);
    }
}

@("successor activation and delete recovery restore the activated marker's permission")
@system unittest {
    auto area = testArea("agent_actor_successor_resume_marker");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "successor-marker", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    string activeId = ready.session.descriptor.sessionId;

    foreach (index, open; [true, false]) {
        const label = open ? "open" : "closed";
        const successor = AgentSessionDescriptor("20260101-000000-c20" ~ (index == 0
                ? "1" : "2"), "/tmp/successor-" ~ label ~ ".json");
        sessions.extraBySessionId[successor.sessionId] = open
            ? parseJSON(`{"resume":{"v":1,"open":true,"runId":"seed-run"}}`) : parseJSON(
                    `{"resume":{"v":1,"open":false}}`);

        dynSend(address, "stageSuccessor", StageSuccessor("stage-" ~ label,
                "op-" ~ label, activeId, successor));
        CommandResult staged;
        assert(awaitValue(supervisor, staged));
        assert(staged == CommandResult("stage-" ~ label, CommandResultKind.succeeded), staged.error);

        dynSend(address, "activateSuccessor", ActivateSuccessor("activate-" ~ label,
                "op-" ~ label, activeId, successor.sessionId));
        ActiveSessionChanged changed;
        assert(awaitValue(supervisor, changed));
        assert(changed.operationId == "op-" ~ label);
        assert(changed.result.requestId == "activate-" ~ label);
        assert(changed.result.kind == CommandResultKind.succeeded, changed.result.error);
        assert(changed.oldActiveId == activeId && changed.newActiveId == successor.sessionId);
        assert(sessions.saveCalls == 0, "successor activation must not write the session file");
        dynSend(address, "reportControlState", "after-activate-" ~ label);
        ControlledControlState observed;
        assert(awaitValue(supervisor, observed) && observed.marker == "after-activate-" ~ label);
        assert(observed.status.state == AgentLifecycleState.waiting);
        assert(observed.status.resumeAllowed == open,
                "the activated session's own marker decides the permission");
        const publicationsBeforeRecovery = observed.statsPublicationCount;

        dynSend(address, "recoverActiveDelete", RecoverActiveDelete("recover-" ~ label,
                "op-" ~ label, activeId, successor.sessionId));
        ActiveSessionChanged recovered;
        assert(awaitValue(supervisor, recovered));
        assert(recovered.operationId == "op-" ~ label);
        assert(recovered.result.requestId == "recover-" ~ label);
        assert(recovered.result.kind == CommandResultKind.succeeded, recovered.result.error);
        assert(recovered.newActiveId == successor.sessionId);
        assert(sessions.saveCalls == 0, "delete recovery must not write the session file");
        dynSend(address, "reportControlState", "after-recover-" ~ label);
        assert(awaitValue(supervisor, observed) && observed.marker == "after-recover-" ~ label);
        assert(observed.status.state == AgentLifecycleState.waiting);
        assert(observed.status.resumeAllowed == open,
                "delete recovery must keep the activated marker's permission");
        assert(observed.statsPublicationCount == publicationsBeforeRecovery + 1,
                "delete recovery must re-run the activation-complete path");
        activeId = successor.sessionId;
    }
}

@("a switch from a completed turn into an open target ignores the process completion fact")
@system unittest {
    auto area = testArea("agent_actor_switch_after_completed_turn");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "switch-after-completed", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    const completed = runCompletedTurn(address, supervisor,
            "completed-request", "completed-run", "answered");
    assert(completed.execution.kind == ExecutionKind.completed);
    assert(resources.controlledResources.taskDone(),
            "the completed turn leaves the completion fact set in this process");
    dynSend(address, "reportStatus", "completed");
    ControlledStatus status;
    assert(awaitValue(supervisor, status) && status.marker == "completed");
    assert(!status.status.resumeAllowed, "the completed turn closed its boundary");

    const target = AgentSessionDescriptor("20260101-000000-d301",
            "/tmp/switch-completed-target.json");
    sessions.extraBySessionId[target.sessionId] = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
    dynSend(address, "assignSession", AssignSession("switch-to-open", target));
    ActiveSessionChanged changed;
    assert(awaitValue(supervisor, changed));
    assert(changed.result.kind == CommandResultKind.succeeded, changed.result.error);
    assert(changed.newActiveId == target.sessionId);
    dynSend(address, "reportStatus", "after-switch");
    assert(awaitValue(supervisor, status) && status.marker == "after-switch");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(!resources.controlledResources.taskDone(),
            "the switched-in session load resets the previous turn's completion fact");
    assert(status.status.resumeAllowed,
            "the target's open marker, not the process's completed-turn fact, decides");

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "resumeTurn", ResumeTurn("resume-after-switch", "resume-after-switch-run"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("resume-after-switch",
            CommandResultKind.accepted), command.error);
    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "resume-after-switch-run",
            ExecutionKind.processResult, "resumed turn after switching from a completed turn");
}

@("forced compression with an open turn preserves the marker and keeps /c accepted")
@system unittest {
    auto area = testArea("agent_actor_compact_preserves_open_turn");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto construction = new ConstructionLog;
    auto sessions = new FixtureSessionPort;
    sessions.log = construction;
    sessions.extraStorage = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
    auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
            area.workArea), construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    gate.releaseFirst();
    resources.runGate = gate;
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            makeBootstrap("compact-open-turn"), supervisor.address());
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    assert(ready.state == AgentLifecycleState.waiting);

    dynSend(address, "seedHistory", "compress me");
    dynSend(address, "queueCompression", true);
    dynSend(address, "forceCompact", ForceCompact("compact-open-turn"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("compact-open-turn", CommandResultKind.succeeded),
            command.error);
    assert(sessions.saveCalls == 1, "the rewriting compression committed the rewritten history");
    assert(sessions.lastSavedMeta.extra["resume"]["open"].boolean);
    assert(sessions.lastSavedMeta.extra["resume"]["runId"].str == "seed-run");
    const preserved = decodeResumeBoundary(sessions.lastSavedMeta.extra);
    assert(preserved.isOpen && preserved.runId == "seed-run",
            "compression must preserve the marker verbatim");

    dynSend(address, "reportStatus", "after-compact");
    ControlledStatus status;
    assert(awaitValue(supervisor, status) && status.marker == "after-compact");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(status.status.resumeAllowed, "compression must not close the open turn");

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "resumeTurn", ResumeTurn("resume-after-compact", "resume-after-compact-run"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("resume-after-compact",
            CommandResultKind.accepted), command.error);
    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "resume-after-compact-run",
            ExecutionKind.processResult, "resumed turn after compressing an open session");
}

@("clear closes a live open turn and refuses /c as a completed turn")
@system unittest {
    auto area = testArea("agent_actor_clear_live_open_turn");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "clear-live-open", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    // Turn 1 stops on an incomplete result: the closed-run commit keeps the turn open.
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "startTurn", StartTurn("open-request", "open-run", "open query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("open-request", CommandResultKind.accepted), command.error);
    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "open-run", ExecutionKind.processResult, "incomplete turn");
    assert(terminal.resumeAllowed, "the incomplete turn leaves the durable boundary open");
    dynSend(address, "reportStatus", "open-turn");
    ControlledStatus status;
    assert(awaitValue(supervisor, status) && status.marker == "open-turn");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(status.status.resumeAllowed);
    assert(sessions.lastSavedMeta.extra["resume"]["open"].boolean,
            "the incomplete turn kept the durable marker open");

    dynSend(address, "clearChat", ClearChat("clear-live-open-turn"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("clear-live-open-turn",
            CommandResultKind.succeeded), command.error);
    dynSend(address, "reportStatus", "after-clear");
    assert(awaitValue(supervisor, status) && status.marker == "after-clear");
    assert(!status.status.resumeAllowed, "clear publishes the closed durable permission");
    assert(sessions.lastSavedMeta.extra["resume"]["open"].boolean == false,
            "clear commits the closed marker");
    assert(decodeResumeBoundary(sessions.lastSavedMeta.extra).state == ResumeState.closed);

    dynSend(address, "resumeTurn", ResumeTurn("resume-after-clear", "resume-after-clear-run"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("resume-after-clear", CommandResultKind.rejected,
            "resume requires an open turn: the last durable turn is complete"), command.error);
}

@("a failed close commit lands nothing, keeps the seeded durable permission "
        ~ "and /c rewrites the document")
@system unittest {
    auto area = testArea("agent_actor_failed_close_seeded_permission");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto construction = new ConstructionLog;
    auto sessions = new FixtureSessionPort;
    sessions.log = construction;
    sessions.extraStorage = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
    auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
            area.workArea), construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    gate.releaseFirst();
    resources.runGate = gate;
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            makeBootstrap("failed-close-seeded"), supervisor.address());
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    assert(ready.state == AgentLifecycleState.waiting);
    resources.controlledAgent.recordResultChat = true;

    // One queued result and no completeResult per run: the run commits at turn start, at the
    // advance and at the close, and all three writes fail.
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "failSaves", 3UL);
    dynSend(address, "startTurn", StartTurn("failed-close-request",
            "failed-close-run", "failed query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("failed-close-request",
            CommandResultKind.accepted), command.error);
    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "failed-close-run");
    assert(terminal.execution.kind == ExecutionKind.processResult, terminal.execution.error);
    assert(terminal.persistence.kind == PersistenceKind.error,
            "the failed close commit is reported");
    assert(terminal.persistence.error.canFind("injected save failure"));
    // The terminal, the status snapshot and the close candidate all report the seeded
    // durable marker, never a fabricated permission.
    assert(terminal.resumeAllowed,
            "the failed close keeps the last durable value, not a fabricated permission");
    assert(decodeResumeBoundary(sessions.lastSavedMeta.extra).isOpen,
            "the close candidate agrees with the terminal");
    assert(sessions.saveCalls == 3, "turn start, advance and close each attempted one write");
    // `savedMetas` records one candidate per save attempt, so "nothing landed at all" is
    // asserted on `landedMetas`, which only records writes that did not hit the injected
    // failure.
    assert(sessions.savedMetas.length == 3,
            "the fixture records one meta per save attempt, not per landing");
    assert(sessions.landedMetas.length == 0, "nothing landed at all");
    assert(sessions.remainingSaveFailures == 0, "every attempted write hit the injected failure");

    dynSend(address, "reportStatus", "after-failed-close");
    ControlledStatus status;
    assert(awaitValue(supervisor, status) && status.marker == "after-failed-close");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(status.status.resumeAllowed, "the status projection reports the seeded durable value");
    assert(status.status.dirty, "the failed commits stay pending");

    // The first /c after the failed close is accepted and its turn-start commit rewrites the
    // whole document: the query and the model result the failed commits could not write.
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    const savesBeforeResume = sessions.saveCalls;
    dynSend(address, "resumeTurn", ResumeTurn("resume-after-failed-close", "resume-run"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("resume-after-failed-close",
            CommandResultKind.accepted), command.error);
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "resume-run");
    assert(terminal.execution.kind == ExecutionKind.processResult, terminal.execution.error);

    dynSend(address, "reportControlState", "after-resume");
    ControlledControlState state;
    assert(awaitValue(supervisor, state) && state.marker == "after-resume");
    assert(state.saveCount > savesBeforeResume, "the /c turn-start commit is a save of its own");
    assert(sessions.landedMetas.length == 2,
            "the repaired turn-start commit and the resumed advance landed");
    auto rewritten = state.savedDocuments[savesBeforeResume]["messages"].array.map!(
            message => message["content"].str).array;
    assert(rewritten.canFind("failed query"),
            "the failed turn's query lands with the repaired commit");
    assert(rewritten.canFind("actor result 1"),
            "the model result the failed commits could not write lands with the repaired commit");
}

@("a completed close publishes the closed durable permission on the terminal, "
        ~ "the status and the marker")
@system unittest {
    auto area = testArea("agent_actor_terminal_completed_closed");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "terminal-completed", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    const terminal = runCompletedTurn(address, supervisor,
            "terminal-completed-request", "terminal-completed-run", "answered query");
    assert(terminal.execution.kind == ExecutionKind.completed);
    assert(!terminal.resumeAllowed, "the completed turn publishes the closed durable permission");

    dynSend(address, "reportStatus", "after-completed");
    ControlledStatus status;
    assert(awaitValue(supervisor, status) && status.marker == "after-completed");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(!status.status.resumeAllowed, "the status projection reports the closed marker");
    assert(sessions.lastSavedMeta.extra["resume"]["open"].boolean == false,
            "the close commit wrote the closed marker");
    assert(decodeResumeBoundary(sessions.lastSavedMeta.extra).state == ResumeState.closed);
}

@("a stopped close publishes the open durable permission on the terminal, "
        ~ "the status and the marker")
@system unittest {
    auto area = testArea("agent_actor_terminal_stopped_open");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "terminal-stopped", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    // The paused continuation holds the run active so the stop lands mid-turn.
    dynSend(address, "armSchedulePause", 1UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 1);
    scope (exit)
        resources.continuationGate.releaseFirst();

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "startTurn", StartTurn("terminal-stopped-request",
            "terminal-stopped-run", "stopped query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("terminal-stopped-request",
            CommandResultKind.accepted), command.error);
    ControlledSchedulePaused paused;
    assert(awaitValue(supervisor, paused) && paused.ordinal == 1);
    assert(paused.status.state == AgentLifecycleState.running);

    dynSend(address, "stopTurn", StopTurn("terminal-stopped-stop", "terminal-stopped-run"));
    resources.continuationGate.releaseFirst();
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("terminal-stopped-stop",
            CommandResultKind.accepted), command.error);
    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "terminal-stopped-run");
    assert(terminal.execution.kind == ExecutionKind.stopped, terminal.execution.error);
    assert(terminal.resumeAllowed, "a stopped turn publishes the open durable permission");

    dynSend(address, "reportStatus", "after-stopped");
    ControlledStatus status;
    assert(awaitValue(supervisor, status) && status.marker == "after-stopped");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(status.status.resumeAllowed, "the status projection reports the open marker");
    assert(sessions.lastSavedMeta.extra["resume"]["open"].boolean,
            "the last committed marker agrees with the terminal and the status");
    assert(decodeResumeBoundary(sessions.lastSavedMeta.extra).isOpen);
}

@("a failed run and a stuck-loop run stay open on terminal, status and marker and /c retries")
@system unittest {
    auto area = testArea("agent_actor_terminal_failed_and_stuck_open");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "terminal-failed", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    CommandResult command;
    TurnTerminal terminal;
    ControlledStep step;
    ControlledStatus status;

    // A failed advance: failAdvance closes with ExecutionKind.failed before any result exists.
    dynSend(address, "injectFailure", "advance");
    dynSend(address, "startTurn", StartTurn("failed-run-request", "failed-run", "failed query"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("failed-run-request", CommandResultKind.accepted),
            command.error);
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "failed-run");
    assert(terminal.execution.kind == ExecutionKind.failed, terminal.execution.error);
    assert(terminal.resumeAllowed, "the failed run keeps the durable turn open");

    dynSend(address, "reportStatus", "after-failed-run");
    assert(awaitValue(supervisor, status) && status.marker == "after-failed-run");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(status.status.resumeAllowed, "the status projection reports the open marker");
    assert(decodeResumeBoundary(sessions.lastSavedMeta.extra).isOpen,
            "terminal, status and marker agree on the open turn");
    assert(sessions.lastSavedMeta.extra["resume"]["open"].boolean);

    // /c is accepted afterwards and retries the failed step.
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "resumeTurn", ResumeTurn("retry-after-failed", "retry-after-failed-run"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("retry-after-failed", CommandResultKind.accepted),
            command.error);
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "retry-after-failed-run");
    assert(terminal.execution.kind == ExecutionKind.processResult, terminal.execution.error);

    // A stuck-loop run: taskDone_ stays false, so the close marker stays open.
    dynSend(address, "queueResult", ProcessResult.Status.agentStuckInLoop);
    dynSend(address, "startTurn", StartTurn("stuck-run-request", "stuck-run", "stuck query"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("stuck-run-request", CommandResultKind.accepted), command.error);
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.agentStuckInLoop);
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "stuck-run");
    assert(terminal.execution.kind == ExecutionKind.processResult, terminal.execution.error);
    assert(terminal.resumeAllowed, "a stuck-loop run leaves the turn retryable");

    dynSend(address, "reportStatus", "after-stuck-run");
    assert(awaitValue(supervisor, status) && status.marker == "after-stuck-run");
    assert(status.status.state == AgentLifecycleState.waiting);
    assert(status.status.resumeAllowed, "the status projection reports the open marker");
    assert(decodeResumeBoundary(sessions.lastSavedMeta.extra).isOpen,
            "terminal, status and marker agree on the open turn");
    assert(sessions.lastSavedMeta.extra["resume"]["open"].boolean);

    // /c is accepted afterwards and retries the stuck step.
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "resumeTurn", ResumeTurn("retry-after-stuck", "retry-after-stuck-run"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("retry-after-stuck", CommandResultKind.accepted), command.error);
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "retry-after-stuck-run");
    assert(terminal.execution.kind == ExecutionKind.processResult, terminal.execution.error);
}

@("a double /c while the resumed run is active reports only the idle-agent reason")
@system unittest {
    auto area = testArea("agent_actor_double_continue_open");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto construction = new ConstructionLog;
    auto sessions = new FixtureSessionPort;
    sessions.log = construction;
    sessions.extraStorage = parseJSON(
            `{"next_turn_id":1,"resume":{"v":1,"open":true,"runId":"seed-run"}}`);
    auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
            area.workArea), construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    gate.releaseFirst();
    resources.runGate = gate;
    resources.canned = [
        ProcessResult(status: ProcessResult.Status.unknownFailure)
    ];
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            makeBootstrap("double-continue-open"), supervisor.address());
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));
    assert(ready.state == AgentLifecycleState.waiting);

    // Pause before the first continuation so the resumed run stays active while the second
    // /c is evaluated.
    dynSend(address, "armSchedulePause", 1UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 1);
    scope (exit)
        resources.continuationGate.releaseFirst();

    dynSend(address, "resumeTurn", ResumeTurn("r1", "run-1"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("r1", CommandResultKind.accepted), command.error);
    ControlledSchedulePaused paused;
    assert(awaitValue(supervisor, paused) && paused.ordinal == 1);
    assert(paused.status.state == AgentLifecycleState.running);

    dynSend(address, "resumeTurn", ResumeTurn("r2", "run-2"));
    resources.continuationGate.releaseFirst();
    assert(awaitValue(supervisor, command));
    assert(command.requestId == "r2" && command.kind == CommandResultKind.rejected, command.error);
    assert(command.error.canFind("resume requires an idle agent"), command.error);
    assert(!command.error.canFind("open turn") && !command.error.canFind("resume marker"),
            "a busy second /c must not report a boundary reason: " ~ command.error);

    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "run-1", ExecutionKind.processResult,
            "first resumed run after a rejected double /c");
}

@("a double /c against a closed marker after a completed turn still reports the idle-agent text")
@system unittest {
    auto area = testArea("agent_actor_double_continue_closed");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "double-continue-closed", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    const completed = runCompletedTurn(address, supervisor,
            "completed-request", "completed-run", "answered query");
    assert(completed.execution.kind == ExecutionKind.completed);
    assert(!decodeResumeBoundary(sessions.lastSavedMeta.extra).isOpen,
            "the completed turn closed the durable marker");
    const savesAfterCompletion = sessions.saveCalls;

    // The next turn runs while its turn-start commit fails, so the committed boundary stays
    // closed while a run is active: the lifecycle check must win over the boundary check.
    // The completed turn scheduled exactly one continuation, so this turn's first schedule is
    // ordinal 2.
    dynSend(address, "armSchedulePause", 2UL);
    ControlledScheduleArmed armed;
    assert(awaitValue(supervisor, armed) && armed.ordinal == 2);
    scope (exit)
        resources.continuationGate.releaseFirst();

    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "failSaves", 1UL);
    dynSend(address, "startTurn", StartTurn("closed-start", "closed-run", "closed query"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("closed-start", CommandResultKind.accepted), command.error);
    ControlledSchedulePaused paused;
    assert(awaitValue(supervisor, paused) && paused.ordinal == 2);
    assert(paused.status.state == AgentLifecycleState.running);
    assert(sessions.saveCalls == savesAfterCompletion + 1,
            "the failed turn-start commit is the only write of the running turn");

    dynSend(address, "resumeTurn", ResumeTurn("r2", "run-2"));
    resources.continuationGate.releaseFirst();
    assert(awaitValue(supervisor, command));
    assert(command.requestId == "r2" && command.kind == CommandResultKind.rejected, command.error);
    assert(command.error.canFind("resume requires an idle agent"), command.error);
    assert(!command.error.canFind("open turn") && !command.error.canFind("resume marker"),
            "a busy /c must report the lifecycle, not the closed boundary: " ~ command.error);

    ControlledStep step;
    assert(awaitValue(supervisor, step) && step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assert(terminal.runId == "closed-run");
    assert(terminal.execution.kind == ExecutionKind.processResult, terminal.execution.error);
    assert(decodeResumeBoundary(sessions.lastSavedMeta.extra).isOpen,
            "the advance commit repairs the failed turn-start marker");
}

@("announcer: the agent registers at spawn, an announce adds a runtime-registered tool to its pool and model-facing tools array, and exit unregisters it")
@system unittest {
    import llm.mcp_server.registration : registerMcpTool;
    import llm.tool_call : ExecuteFuncResult, removeFunction;
    import llm.tool_call.announcer : ToolRegistryAnnouncer;

    enum toolName = "mcpc_t12_announced_tool";

    auto area = testArea("agent_actor_announce");
    auto sys = makeSystem();
    scope (exit) {
        removeFunction(toolName);
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto announcer = sys.spawn!ToolRegistryAnnouncer;
    sys.register(ToolRegistryAnnouncer.registryKey, announcer.weakRef);

    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "announce", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready), "the agent did not publish ready");
    assert(announcerSubscriberCount(announcer.weakRef) == 1,
            "spawn must register the actor with the System's announcer");

    dynSend(address, "reportTools", "before");
    ControlledToolSnapshot before;
    assert(awaitValue(supervisor, before) && before.marker == "before");
    assert(!before.poolNames.canFind(toolName),
            "the tool must not be in the pool before it is registered");
    assert(!before.toolNames.canFind(toolName),
            "the tool must not be visible to the model before it is registered");

    registerMcpTool(toolName, "runtime MCP tool announced by the announcer",
            [], (ctx, args) => ExecuteFuncResult("ok", true), []);

    dynSend(announcer, "announce");
    // The announcer handles announce before this request replies, so the
    // notice is queued on the actor before the snapshot request below.
    assert(announcerSubscriberCount(announcer.weakRef) == 1,
            "the subscriber must stay registered across an announce");

    dynSend(address, "reportTools", "after");
    ControlledToolSnapshot after;
    assert(awaitValue(supervisor, after) && after.marker == "after");
    assert(after.poolNames.canFind(toolName),
            "the notice must recompute the pool from the live registry");
    assert(after.toolNames.canFind(toolName),
            "the notice must rebuild the model-facing tools array");

    sendExit(address.weakRef, ExitReason.userShutdown);
    assert(waitForActorDeath(address.weakRef), "the agent did not exit");
    assert(announcerSubscriberCount(announcer.weakRef) == 0,
            "exit must unregister the actor from the announcer");
    dynSend(announcer, "announce");
    assert(announcerSubscriberCount(announcer.weakRef) == 0,
            "an announce after exit must not reach the exited agent");
    assert(!address.weakRef.isAlive(), "the exited agent must stay stopped");
}

@(
        "announcer: a System without an announcer spawns the agent normally and skips the registration quietly")
@system unittest {
    auto area = testArea("agent_actor_announce_missing");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "announce-missing", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready), "a missing announcer must not fail the spawn");
    assert(ready.state == AgentLifecycleState.waiting);
    assert(address.weakRef.isAlive(), "the agent stays alive without an announcer");
}

@("announcer: a toolRegistryChanged notice is harmless before the agent exists and after exit")
@system unittest {
    import llm.tool_call.announcer : ToolRegistryAnnouncer;

    auto area = testArea("agent_actor_announce_noop");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    auto announcer = sys.spawn!ToolRegistryAnnouncer;
    sys.register(ToolRegistryAnnouncer.registryKey, announcer.weakRef);

    auto construction = new ConstructionLog;
    auto sessions = new FixtureSessionPort;
    sessions.log = construction;
    auto resources = new FixtureResourceFactory(&sys, makeRagFactory(new OwnerLog,
            area.workArea), construction, supervisor.address(), area.workArea);
    auto gate = new RunGate;
    gate.releaseFirst();
    resources.runGate = gate;

    // Before the agent exists: the deferred actor has no localResources yet
    // when the notice is dispatched; the actor must keep running and start.
    auto capture = new ActorCapture;
    auto address = sys.spawn!ControlledAgentActor(resources, sessions,
            makeBootstrap("announce-noop"), supervisor.address(), /*deferStart*/ true,
            null, null, capture);
    ControlledSpawned spawned;
    assert(awaitValue(supervisor, spawned) && spawned.armed);
    dynSend(address, "toolRegistryChanged");
    dynSend(address, "startAfterMonitor");
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready), "the actor must start after an early notice");
    assert(ready.state == AgentLifecycleState.waiting);

    // The handler is a no-op when no agent exists behind the actor either.
    auto unstarted = new ControlledAgentActor(resources, sessions,
            makeBootstrap("announce-noop"), supervisor.address());
    unstarted.toolRegistryChanged();

    // After exit the exit path dropped localResources: a direct handler call
    // stays a no-op, and a notice sent to the closed address is dropped.
    sendExit(address.weakRef, ExitReason.userShutdown);
    assert(waitForActorDeath(address.weakRef), "the actor did not exit");
    assert(capture.actor !is null, "the spawned actor instance must be captured");
    capture.actor.toolRegistryChanged();
    dynSend(address, "toolRegistryChanged");
    dynSend(announcer, "announce");
    Thread.sleep(20.dur!"msecs");
    assert(!address.weakRef.isAlive(), "the exited actor must stay stopped");
}

@("a pending tool batch suspends the turn: no terminal, no next request, one view-only started event per dispatch, and the answer resumes it")
@system unittest {
    import std.typecons : Tuple;

    import llm.tool_call : ExecuteFuncResult;

    auto area = testArea("agent_actor_batch_suspension");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "batch-suspension", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    // The transcript before the turn: what a suspended step must not grow.
    ControlledBatchState state;
    dynSend(address, "reportBatchState", "before");
    assert(awaitValue(supervisor, state) && state.marker == "before");
    assert(state.toolResponses == 0 && state.recoveryStrikes == 0);

    registerPendingBatchFixture("agent_actor_suspension_fixture");
    dynSend(address, "queueResult", ProcessResult.Status.ok);
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "queuePendingBatch", 1UL,
            "agent_actor_suspension_fixture", "call-1", 7UL, false);
    dynSend(address, "startTurn", StartTurn("start-1", "run-1", "first"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-1", CommandResultKind.accepted));

    ControlledStep step;
    assert(awaitValue(supervisor, step));
    assert(step.status == ProcessResult.Status.ok);

    // The dispatched tool reaches the view and nothing else: the batch's pair is written when the batch completes.
    Tuple!(string, string) started;
    assert(awaitValue(supervisor, started), "the started tool must reach the view");
    assert(started[0] == "agent_actor_suspension_fixture" && started[1] == "call-1",
            "the view event carries the tool name and the model's call id");
    Tuple!(string, string) duplicate;
    assert(!awaitValue(supervisor, duplicate, Duration.zero),
            "one dispatch must publish exactly one started event; a zero wait is "
            ~ "enough because every event of the step is published before the step "
            ~ "signal this test already consumed");

    dynSend(address, "reportBatchState", "suspended");
    assert(awaitValue(supervisor, state) && state.marker == "suspended");
    assert(state.status.turnSuspended, "the turn waits for the answer");
    assert(state.status.state == AgentLifecycleState.running, "a suspended turn is not finished");
    assert(!state.status.continuationOutstanding, "a suspended turn scheduled another step");
    assert(state.processCount == 1, "a suspended turn built another model request");
    assert(state.toolMessages == 0 && state.toolResponses == 0,
            "a started call must not reach the transcript");
    assert(state.recoveryStrikes == 0,
            "a suspended step ran the recovery ladder (it is not a step without a tool call)");
    assert(state.open && !state.complete);
    const suspendedMessages = state.messageCount;

    // A delivery for an id this agent never dispatched changes nothing at all.
    dynSend(address, "toolResultDelivered", 999UL, ExecuteFuncResult("unknown", true));
    dynSend(address, "reportBatchState", "unknown-id");
    assert(awaitValue(supervisor, state) && state.marker == "unknown-id");
    assert(state.status.turnSuspended && state.toolResponses == 0 && !state.complete,
            "a delivery for an unknown call id resumed, wrote or completed something");

    // The real answer completes the batch and the turn resumes through the same continuation a finished batch uses.
    dynSend(address, "toolResultDelivered", 7UL, ExecuteFuncResult("the later answer", true));
    assert(awaitValue(supervisor, step));
    assert(step.status == ProcessResult.Status.unknownFailure);
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "run-1", ExecutionKind.processResult, "resumed turn");

    dynSend(address, "reportBatchState", "resumed");
    assert(awaitValue(supervisor, state) && state.marker == "resumed");
    assert(!state.status.turnSuspended);
    assert(!state.open && state.complete);
    assert(state.processCount == 2, "the resume has to be exactly one further step");
    assert(state.toolMessages == 1 && state.toolResponses == 1,
            "the pair is written once, when the batch completes");
    assert(state.answers == ["the later answer"]);
    assert(state.messageCount == suspendedMessages + 2,
            "the completed batch is the only thing the resumed turn wrote");
    assert(state.status.state == AgentLifecycleState.waiting);
}

@("a query that arrives while a batch is suspended is queued, never interleaved into the turn")
@system unittest {
    import llm.tool_call : ExecuteFuncResult;

    auto area = testArea("agent_actor_batch_input_queue");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "batch-input", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    registerPendingBatchFixture("agent_actor_input_fixture");
    dynSend(address, "queueResult", ProcessResult.Status.ok);
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "queuePendingBatch", 1UL, "agent_actor_input_fixture", "call-1", 3UL, false);
    dynSend(address, "startTurn", StartTurn("start-1", "run-1", "first"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-1", CommandResultKind.accepted));

    ControlledStep step;
    assert(awaitValue(supervisor, step));
    ControlledBatchState state;
    dynSend(address, "reportBatchState", "suspended");
    assert(awaitValue(supervisor, state) && state.marker == "suspended");
    assert(state.status.turnSuspended);

    // The suspended turn still owns the agent, so a new query is refused rather than appended between the call and its answer.
    dynSend(address, "startTurn", StartTurn("busy-1", "busy-run", "must-not-append"));
    assert(awaitValue(supervisor, command));
    assert(command.requestId == "busy-1" && command.kind == CommandResultKind.rejected);

    dynSend(address, "toolResultDelivered", 3UL, ExecuteFuncResult("the answer", true));
    assert(awaitValue(supervisor, step));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "run-1", ExecutionKind.processResult, "queued input");

    dynSend(address, "reportBatchState", "resumed");
    assert(awaitValue(supervisor, state) && state.marker == "resumed");
    assert(state.status.state == AgentLifecycleState.waiting);
    assert(state.answers == ["the answer"], "only the answered pair reached the transcript");
}

@("a dead async callee resolves the pending calls with the synthetic failure instead of hanging")
@system unittest {
    auto area = testArea("agent_actor_batch_dead_callee");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "batch-dead", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    auto callee = sys.spawn!DeathProbe();
    dynSend(address, "observeAsyncCallee", callee.weakRef);

    registerPendingBatchFixture("agent_actor_dead_fixture");
    dynSend(address, "queueResult", ProcessResult.Status.ok);
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "queuePendingBatch", 1UL, "agent_actor_dead_fixture", "call-1", 11UL, false);
    dynSend(address, "startTurn", StartTurn("start-1", "run-1", "first"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-1", CommandResultKind.accepted));

    ControlledStep step;
    assert(awaitValue(supervisor, step));
    ControlledBatchState state;
    dynSend(address, "reportBatchState", "suspended");
    assert(awaitValue(supervisor, state) && state.marker == "suspended");
    assert(state.status.turnSuspended && state.toolResponses == 0);

    // A death that is not the async callee's leaves the batch alone: only the recorded callee resolves waiting calls.
    // Two round trips, so an implementation that reacted to any DownMsg has every chance to show it - the property itself is time-independent.
    auto unrelated = sys.spawn!DeathProbe();
    monitor(address, unrelated.weakRef);
    sendExit(unrelated.weakRef, ExitReason.userShutdown);
    dynSend(address, "reportBatchState", "after-unrelated-death");
    assert(awaitValue(supervisor, state) && state.marker == "after-unrelated-death");
    dynSend(address, "reportBatchState", "after-unrelated-death-2");
    assert(awaitValue(supervisor, state) && state.marker == "after-unrelated-death-2");
    assert(state.status.turnSuspended && state.toolResponses == 0,
            "a death that is not the async callee's resolved the batch");

    // The monitor request reached the callee before this exit: the agent saw the suspension, which it can only report after registering the monitor.
    sendExit(callee.weakRef, ExitReason.userShutdown);

    assert(awaitValue(supervisor, step), "the dead callee must resolve the batch");
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal));
    assertTerminalExecution(terminal, "run-1", ExecutionKind.processResult, "dead callee");

    dynSend(address, "reportBatchState", "resolved");
    assert(awaitValue(supervisor, state) && state.marker == "resolved");
    assert(state.answers == [neverFinishedToolCall],
            "the callee's death has to reach the transcript as the synthetic failure");
    assert(state.processCount == 2 && state.toolResponses == 1);
}

@(
        "a batch that carries the completion tool finishes when it completes, and builds no further request")
@system unittest {
    import llm.tool_call : ExecuteFuncResult;

    auto area = testArea("agent_actor_batch_completion");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "batch-done", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    registerPendingBatchFixture("agent_actor_completion_fixture");
    dynSend(address, "queueResult", ProcessResult.Status.ok);
    // A result nobody may ever request: a further step would consume it instead of leaving the fixture without one.
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "queuePendingBatch", 1UL,
            "agent_actor_completion_fixture", "call-1", 5UL, true);
    dynSend(address, "startTurn", StartTurn("start-1", "run-1", "first"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-1", CommandResultKind.accepted));

    ControlledStep step;
    assert(awaitValue(supervisor, step));
    ControlledBatchState state;
    dynSend(address, "reportBatchState", "suspended");
    assert(awaitValue(supervisor, state) && state.marker == "suspended");
    assert(state.status.turnSuspended,
            "the completion tool must not end the turn while the batch is open");
    assert(state.toolMessages == 0 && state.toolResponses == 0);

    dynSend(address, "toolResultDelivered", 5UL, ExecuteFuncResult("the last answer", true));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal),
            "the completed batch has to finish the turn without another step");
    assertTerminalExecution(terminal, "run-1", ExecutionKind.completed, "completion in a batch");

    dynSend(address, "reportBatchState", "finished");
    assert(awaitValue(supervisor, state) && state.marker == "finished");
    assert(state.processCount == 1, "a completed task built a further model request");
    assert(state.answers == ["the last answer"]);
    assert(!state.status.turnSuspended);
    assert(state.status.state == AgentLifecycleState.waiting);
}

@("a stop while the batch is suspended resolves the calls and ends the turn as stopped")
@system unittest {
    auto area = testArea("agent_actor_batch_stop");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "batch-stop", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    registerPendingBatchFixture("agent_actor_stop_fixture");
    dynSend(address, "queueResult", ProcessResult.Status.ok);
    dynSend(address, "queuePendingBatch", 1UL, "agent_actor_stop_fixture", "call-1", 13UL, false);
    dynSend(address, "startTurn", StartTurn("start-1", "run-1", "first"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-1", CommandResultKind.accepted));

    ControlledStep step;
    assert(awaitValue(supervisor, step));
    ControlledBatchState state;
    dynSend(address, "reportBatchState", "suspended");
    assert(awaitValue(supervisor, state) && state.marker == "suspended");
    assert(state.status.turnSuspended);

    // A stop that names a different run cannot touch this turn's batch.
    dynSend(address, "stopTurn", StopTurn("stop-0", "another-run"));
    assert(awaitValue(supervisor, command));
    assert(command.requestId == "stop-0" && command.kind == CommandResultKind.rejected);
    dynSend(address, "reportBatchState", "wrong-run-stop");
    assert(awaitValue(supervisor, state) && state.marker == "wrong-run-stop");
    assert(state.status.turnSuspended && state.toolResponses == 0,
            "a stop for another run abandoned this turn's batch");

    dynSend(address, "stopTurn", StopTurn("stop-1", "run-1"));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("stop-1", CommandResultKind.accepted));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal),
            "a stop must not leave a suspended turn waiting for an answer");
    assertTerminalExecution(terminal, "run-1", ExecutionKind.stopped, "stop while suspended");

    dynSend(address, "reportBatchState", "stopped");
    assert(awaitValue(supervisor, state) && state.marker == "stopped");
    assert(state.answers == [neverFinishedToolCall]);
    assert(state.processCount == 1, "a stopped turn built a further model request");
    assert(!state.status.turnSuspended);
    assert(state.status.state == AgentLifecycleState.waiting);
}

@("a pause while the batch is suspended resolves the calls and ends the turn as stopped")
@system unittest {
    auto area = testArea("agent_actor_batch_pause");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "batch-pause", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    registerPendingBatchFixture("agent_actor_pause_batch_fixture");
    dynSend(address, "queueResult", ProcessResult.Status.ok);
    dynSend(address, "queuePendingBatch", 1UL,
            "agent_actor_pause_batch_fixture", "call-1", 23UL, false);
    dynSend(address, "startTurn", StartTurn("start-1", "run-1", "first"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-1", CommandResultKind.accepted));

    ControlledStep step;
    assert(awaitValue(supervisor, step));
    ControlledBatchState state;
    dynSend(address, "reportBatchState", "suspended");
    assert(awaitValue(supervisor, state) && state.marker == "suspended");
    assert(state.status.turnSuspended);

    dynSend(address, "pauseTurn", PauseTurn("msgbus-pause-11", 11));
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("msgbus-pause-11", CommandResultKind.accepted));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal),
            "a pause must not leave a suspended turn waiting for an answer");
    assertTerminalExecution(terminal, "run-1", ExecutionKind.stopped, "pause while suspended");
    assert(!terminal.resumeAllowed, "a paused run is not resumable through ResumeTurn");

    dynSend(address, "reportBatchState", "paused");
    assert(awaitValue(supervisor, state) && state.marker == "paused");
    assert(state.answers == [neverFinishedToolCall]);
    assert(state.processCount == 1, "a paused turn built a further model request");
    assert(!state.status.turnSuspended);
    assert(state.status.state == AgentLifecycleState.waiting);

    dynSend(address, "reportControlState", "pause-acked");
    ControlledControlState controlState;
    assert(awaitValue(supervisor, controlState) && controlState.marker == "pause-acked");
    assert(controlState.msgbusAcks == [11UL],
            "the sweep is acked once, when the suspended turn has stopped");
}

@("a stop latched while the batch is suspended ends the turn instead of building another request")
@system unittest {
    import llm.tool_call : ExecuteFuncResult;

    auto area = testArea("agent_actor_batch_latched_stop");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "batch-latch", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    registerPendingBatchFixture("agent_actor_latch_fixture");
    dynSend(address, "queueResult", ProcessResult.Status.ok);
    // A result nobody may ever request: a further step would consume it instead of leaving the fixture without one.
    dynSend(address, "queueResult", ProcessResult.Status.unknownFailure);
    dynSend(address, "queuePendingBatch", 1UL, "agent_actor_latch_fixture", "call-1", 17UL, false);
    dynSend(address, "startTurn", StartTurn("start-1", "run-1", "first"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-1", CommandResultKind.accepted));

    ControlledStep step;
    assert(awaitValue(supervisor, step));
    ControlledBatchState state;
    dynSend(address, "reportBatchState", "suspended");
    assert(awaitValue(supervisor, state) && state.marker == "suspended");
    assert(state.status.turnSuspended);

    // The latch alone ends nothing - the turn is suspended, so there is no advance for it to interrupt.
    // The delivery has to end the turn rather than build the request the latch was raised against.
    dynSend(address, "latchStop");
    dynSend(address, "toolResultDelivered", 17UL, ExecuteFuncResult("the answer", true));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal), "a latched stop left the suspended turn running");
    assertTerminalExecution(terminal, "run-1", ExecutionKind.stopped, "latched stop");

    dynSend(address, "reportBatchState", "latched");
    assert(awaitValue(supervisor, state) && state.marker == "latched");
    assert(state.processCount == 1, "a latched stop built another model request");
    assert(state.answers == ["the answer"]);
    assert(state.status.state == AgentLifecycleState.waiting);
}

@("a failure while a delivered answer is resolved fails the turn, never the agent")
@system unittest {
    import llm.tool_call : ExecuteFuncResult;

    auto area = testArea("agent_actor_batch_delivery_failure");
    auto sys = makeSystem();
    scope (exit) {
        sys.shutdown();
        area.cleanup();
    }
    auto supervisor = scopedActor;
    FixtureResourceFactory resources;
    FixtureSessionPort sessions;
    RunGate gate;
    auto address = spawnControlActor(&sys, supervisor.address(),
            area.workArea, "batch-failure", resources, sessions, gate);
    AgentBootstrapReady ready;
    assert(awaitValue(supervisor, ready));

    registerPendingBatchFixture("agent_actor_failure_fixture");
    dynSend(address, "queueResult", ProcessResult.Status.ok);
    dynSend(address, "queuePendingBatch", 1UL, "agent_actor_failure_fixture",
            "call-1", 19UL, false);
    dynSend(address, "startTurn", StartTurn("start-1", "run-1", "first"));
    CommandResult command;
    assert(awaitValue(supervisor, command));
    assert(command == CommandResult("start-1", CommandResultKind.accepted));

    ControlledStep step;
    assert(awaitValue(supervisor, step));
    ControlledBatchState state;
    dynSend(address, "reportBatchState", "suspended");
    assert(awaitValue(supervisor, state) && state.marker == "suspended");
    assert(state.status.turnSuspended);

    // The answer is written, then the resume decision fails: the turn reports it and the agent keeps running, because a delivery is the hottest path there is.
    dynSend(address, "injectFailure", "taskDone");
    dynSend(address, "toolResultDelivered", 19UL, ExecuteFuncResult("the answer", true));
    TurnTerminal terminal;
    assert(awaitValue(supervisor, terminal), "the failure has to reach the turn");
    assert(terminal.execution.error.canFind("injected taskDone decision failure"));

    dynSend(address, "reportBatchState", "after-failure");
    assert(awaitValue(supervisor, state) && state.marker == "after-failure",
            "the agent stopped answering after a delivery failure");
    assert(state.status.state == AgentLifecycleState.waiting);
    assert(state.answers == ["the answer"], "the written pair has to survive the failure");
}
