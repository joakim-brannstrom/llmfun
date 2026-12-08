/// Real actor tests for execution-path ownership and one-continuation scheduling.
module llm.agent.actor_tests;

version (unittest) {
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;
    import core.time : Duration;
    import std.algorithm : canFind, filter, map;
    import std.traits : Parameters;
    import std.array : array;
    import std.datetime : dur;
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
        string loadError;
        size_t loadCalls;
        size_t createFreshCalls;
        char[] titleStorage;
        char[] previewStorage;
        char[] sessionIdStorage;
        char[] absolutePathStorage;
        JSONValue extraStorage;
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
            result.document = documentStorage;
            result.error = loadError;
            return result;
        }

        override SessionCommitResult save(AgentSessionDescriptor descriptor,
                SessionMetaSnapshot current, JSONValue document) {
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
        ProcessResult[] canned;
        RunGate runGate;
        WeakAddress supervisor;
        ControlTrace trace;
        size_t compressionCalls;
        bool hasNextCompression;
        bool recordResultChat;
        bool rewriteNextCompression;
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

        override SummaryAgent.CompressResult compress(double threshold = 0.9,
                bool force = false, SummaryAgent.ProgressCallback callback = null) {
            ++compressionCalls;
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
        size_t processCount;
        size_t saveCount;
        size_t compressionCount;
        size_t terminalCount;
        size_t successfulTerminalCount;
        size_t statsPublicationCount;
        AgentStats lastStats;
        bool stopTriggered;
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
                PipelineControlReplyPort pipelineReplies = null, AgentTelemetry telemetry = null) {
            super(resources, sessions, bootstrap, supervisor, pipelineReplies, telemetry);
            observer = supervisor;
            observedFactory = cast(FixtureResourceFactory) resources;
            observedSessions = cast(FixtureSessionPort) sessions;
            if (observedFactory !is null)
                observedRunGate = observedFactory.runGate;
            this.deferStart = deferStart;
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
            state.processCount = observedRunGate is null ? 0 : observedRunGate.count();
            state.saveCount = observedSessions.saveCalls;
            state.compressionCount = observedFactory.controlledAgent.compressionCalls;
            state.terminalCount = terminalCount;
            state.successfulTerminalCount = successfulTerminalCount;
            state.statsPublicationCount = statsPublicationCount;
            state.lastStats = lastStats;
            state.stopTriggered = stopRequested();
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

    private bool awaitValue(T)(ref ScopedActor supervisor, out T value,
            Duration timeout = 5.dur!"seconds") {
        return supervisor.receiveTimeout(timeout, (T received) {
            value = received;
        });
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
        if (mode == "setup" || mode == "advance") {
            assert(terminal.execution.kind == ExecutionKind.failed);
            assert(!terminal.resumeAllowed);
        } else {
            assert(terminal.execution.kind == ExecutionKind.processResult);
            assert(terminal.resumeAllowed);
        }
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
    dynSend(address, "failSaves", 2UL);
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
    assert(state.processCount == 3 && state.saveCount == 3, text("processes: ",
            state.processCount, ", saves: ", state.saveCount, ", trace: ", state.events));
    assert(state.savedDocuments.length == 3 && state.savedDescriptors.length == 3);
    assert(state.compressionCount == 1);
    assert(state.terminalCount == 1 && state.successfulTerminalCount == 1);
    auto persistedOrder = state.events.filter!(event => event == "process"
            || event == "observer" || event == "save").array;
    assert(persistedOrder == [
        "process", "observer", "save", "process", "observer", "save",
        "process", "observer", "save"
    ], "each real result observer must save before the next model decision");
    foreach (index, descriptor; state.savedDescriptors) {
        assert(descriptor == ready.session.descriptor);
        auto savedMessages = state.savedDocuments[index]["messages"].array;
        assert(savedMessages.map!(entry => entry["content"].str).array.canFind("actor result " ~ (index + 1)
                .text), "the save port did not receive the current model result");
        if (index == 0) {
            assert(savedMessages[1]["content"].str == "commit order query");
            assert(savedMessages[2]["content"].str == "actor result 1");
        }
    }
    assert(state.lastSavedDocument == state.document);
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
