/// Cooperative agent shutdown and owner-local cleanup tests.
module llm.agent.shutdown_tests;

version (unittest) {
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;
    import core.time : Duration;
    import std.algorithm : canFind;
    import std.conv : to;
    import std.datetime : dur;
    import std.json : JSONValue, parseJSON;

    import llm.agent;
    import llm.agent.actor;
    import llm.agent.protocol;
    import llm.agent.session_port : AgentSessionDescriptor, AgentSessionPort,
        SessionCommitResult, SessionLoadResult, SessionMetaSnapshot;
    import llm.agent.shutdown;
    import llm.config : LlmConfig, RagDatabaseConfig;
    import llm.metric.monitor : MetricMonitor;
    import llm.rag.access : OwnedRagAccess, RagAccess, RagAccessFactory;
    import llm.rag.dialogue_worker : CompletionGate, DiDrained;
    import llm.rag.rag : RAG;
    import llm.skill : SkillManager, makeSkillManager;
    import llm.summary_agent : SummaryAgent;
    import llm.test_util : TestEmbedder, testArea;
    import llm.types : ProcessResult;
    import llm.test_util : lockGlobalStopTest, unlockGlobalStopTest;
    import llm.utility : clearStopAgent, stopAgent;
    import my.actor;
    import my.actor.system_msg : DownMsg;
    import my.filter : ReFilter;
    import my.path : AbsolutePath, Path;

    private final class ControllerHost : AgentShutdownHost {
        string[] events;
        PersistenceOutcome commitResult = PersistenceOutcome(PersistenceKind.noOp, null, false);
        bool drainPending;
        bool failCommit;
        bool failDrain;
        bool failRelease;
        bool failPublish;
        bool failTerminate;
        string closeError;
        bool failClose;
        WeakAddress replyTo;
        CompletionGate gate;
        AgentShutdownTimeout timeout;
        Duration delay;
        AgentStopped[] stopped;

        override PersistenceOutcome commitForShutdown() {
            events ~= "commit";
            if (failCommit)
                throw new Exception("injected save error");
            return commitResult;
        }

        override bool beginIndexDrain(WeakAddress replyTo, CompletionGate gate) {
            events ~= "drain";
            this.replyTo = replyTo;
            this.gate = gate;
            if (failDrain)
                throw new Exception("injected drain error");
            return drainPending;
        }

        override void scheduleDrainTimeout(AgentShutdownTimeout timeout, Duration delay) {
            events ~= "deadline";
            this.timeout = timeout;
            this.delay = delay;
        }

        override void releaseForShutdown() {
            events ~= "release";
            if (failRelease)
                throw new Exception("injected local release error");
        }

        override string closeRagForShutdown() {
            events ~= "close";
            if (failClose)
                throw new Exception("injected close exception");
            return closeError;
        }

        override void publishAgentStopped(AgentStopped stopped) {
            events ~= "stopped";
            this.stopped ~= stopped;
            if (failPublish)
                throw new Exception("injected host-gone error");
        }

        override void terminateAfterShutdown() {
            events ~= "terminate";
            if (failTerminate)
                throw new Exception("injected termination error");
        }
    }

    private Shutdown shutdownCommand(string requestId = "shutdown-request",
            string shutdownId = "shutdown-id") {
        return Shutdown(requestId, shutdownId, "test exit");
    }

    @("shutdown controller performs idle cleanup once and accepts idempotent replies")
    @system unittest {
        auto host = new ControllerHost;
        auto controller = new AgentShutdownController(WeakAddress.init, host);
        auto first = controller.request(shutdownCommand(), AgentLifecycleState.waiting);
        assert(first.first && first.reply.kind == CommandResultKind.accepted);
        assert(controller.state == AgentLifecycleState.stopping);
        assert(controller.request(shutdownCommand("duplicate", "other-id"),
                AgentLifecycleState.waiting).reply.kind == CommandResultKind.accepted);

        controller.beginSafePoint();
        controller.beginSafePoint();
        controller.diDrained(DiDrained(false));
        controller.deadline(AgentShutdownTimeout("shutdown-id"));
        assert(host.events == [
            "commit", "drain", "release", "close", "stopped", "terminate"
        ]);
        assert(host.stopped.length == 1);
        assert(host.stopped[0].shutdownId == "shutdown-id");
        assert(host.stopped[0].commitOutcome.kind == PersistenceKind.noOp);
        assert(host.stopped[0].drainOutcome.kind == DrainKind.success);
        assert(controller.state == AgentLifecycleState.stopped);

        auto late = controller.request(shutdownCommand("late"), AgentLifecycleState.stopped);
        assert(!late.first && late.reply.kind == CommandResultKind.accepted);
        assert(host.stopped.length == 1 && host.events.length == 6);
    }

    @("shutdown controller correlates bounded drain deadlines and late replies")
    @system unittest {
        auto host = new ControllerHost;
        host.drainPending = true;
        auto controller = new AgentShutdownController(WeakAddress.init, host, 25.dur!"msecs");
        assert(controller.request(shutdownCommand(), AgentLifecycleState.running).first);
        controller.beginSafePoint();
        assert(host.events == ["commit", "drain", "deadline"]);
        assert(host.replyTo == WeakAddress.init && host.gate !is null);
        assert(host.timeout.shutdownId == "shutdown-id" && host.delay == 25.dur!"msecs");

        controller.deadline(AgentShutdownTimeout("stale-id"));
        assert(host.events.length == 3 && host.stopped.length == 0);
        controller.deadline(host.timeout);
        controller.diDrained(DiDrained(false));
        controller.deadline(host.timeout);
        assert(host.events == [
            "commit", "drain", "deadline", "release", "close", "stopped",
            "terminate"
        ]);
        assert(host.stopped.length == 1);
        assert(host.stopped[0].drainOutcome.kind == DrainKind.degraded);
        assert(host.stopped[0].drainOutcome.error.canFind("bounded reply deadline"));
    }

    @("shutdown controller reports worker deadline and drain-start failures")
    @system unittest {
        auto deadlineHost = new ControllerHost;
        deadlineHost.drainPending = true;
        auto deadlineController = new AgentShutdownController(WeakAddress.init, deadlineHost);
        deadlineController.request(shutdownCommand(), AgentLifecycleState.waiting);
        deadlineController.beginSafePoint();
        deadlineController.diDrained(DiDrained(true));
        assert(deadlineHost.stopped.length == 1);
        assert(deadlineHost.stopped[0].drainOutcome.kind == DrainKind.degraded);
        assert(deadlineHost.stopped[0].drainOutcome.error.canFind("worker deadline"));

        auto failureHost = new ControllerHost;
        failureHost.failDrain = true;
        auto failureController = new AgentShutdownController(WeakAddress.init, failureHost);
        failureController.request(shutdownCommand(), AgentLifecycleState.waiting);
        failureController.beginSafePoint();
        assert(failureHost.stopped.length == 1);
        assert(failureHost.stopped[0].drainOutcome.kind == DrainKind.degraded);
        assert(failureHost.stopped[0].drainOutcome.error.canFind("injected drain error"));
        assert(failureHost.events == [
            "commit", "drain", "release", "close", "stopped", "terminate"
        ]);
    }

    @("shutdown controller exposes commit, release, close and host-gone degradation")
    @system unittest {
        auto host = new ControllerHost;
        host.failCommit = true;
        host.failRelease = true;
        host.closeError = "injected close error";
        host.failPublish = true;
        auto controller = new AgentShutdownController(WeakAddress.init, host);
        controller.request(shutdownCommand(), AgentLifecycleState.waiting);
        controller.beginSafePoint();
        assert(host.events == [
            "commit", "drain", "release", "close", "stopped", "terminate"
        ]);
        assert(host.stopped.length == 1);
        assert(host.stopped[0].commitOutcome.kind == PersistenceKind.error);
        assert(host.stopped[0].commitOutcome.dirty);
        assert(host.stopped[0].commitOutcome.error.canFind("injected save error"));
        assert(host.stopped[0].drainOutcome.kind == DrainKind.degraded);
        assert(host.stopped[0].drainOutcome.error.canFind("injected local release error"));
        assert(host.stopped[0].drainOutcome.error.canFind("injected close error"));

        auto returnedHost = new ControllerHost;
        returnedHost.commitResult = PersistenceOutcome(PersistenceKind.error,
                "returned save error", true);
        auto returnedController = new AgentShutdownController(WeakAddress.init, returnedHost);
        returnedController.request(shutdownCommand(), AgentLifecycleState.blocked);
        returnedController.beginSafePoint();
        assert(returnedHost.stopped.length == 1);
        assert(returnedHost.stopped[0].commitOutcome.kind == PersistenceKind.error);
        assert(returnedHost.stopped[0].commitOutcome.dirty);
        assert(returnedHost.stopped[0].commitOutcome.error == "returned save error");
        assert(returnedHost.stopped[0].drainOutcome.kind == DrainKind.success);

        auto closeHost = new ControllerHost;
        closeHost.failClose = true;
        closeHost.failTerminate = true;
        auto closeController = new AgentShutdownController(WeakAddress.init, closeHost);
        closeController.request(shutdownCommand(), AgentLifecycleState.waiting);
        closeController.beginSafePoint();
        assert(closeHost.stopped.length == 1);
        assert(closeHost.stopped[0].drainOutcome.error.canFind("injected close exception"));
    }

    private final class EventTrace {
        private Mutex mutex;
        private string[] events;
        private Thread caller;
        private bool conflicts;
        private string[] conflictedStages;

        this(Thread caller) {
            mutex = new Mutex;
            this.caller = caller;
        }

        void record(string event) {
            synchronized (mutex) {
                if ((event == "process" || event == "save" || event == "terminal" || event == "drain"
                        || event == "release" || event == "ragClose") && Thread.getThis is caller) {
                    conflicts = true;
                    conflictedStages ~= event;
                }
                events ~= event;
            }
        }

        string[] snapshot() {
            synchronized (mutex)
                return events.dup;
        }

        /// The stage events only: "stopRequest" is the bookkeeping marker the
        /// "did this actor ask to stop" assertions read, not a stage, so the
        /// ordering expectations below stay about the cleanup sequence.
        string[] stages() {
            synchronized (mutex) {
                string[] staged;
                foreach (event; events)
                    if (event != "stopRequest")
                        staged ~= event;
                return staged;
            }
        }

        bool offCallerThread() {
            synchronized (mutex)
                return !conflicts;
        }

        string conflictReport() {
            synchronized (mutex)
                return conflictedStages.to!string;
        }
    }

    private final class StepGate {
        private Mutex mutex;
        private Condition changed;
        private bool released;
        private size_t entered;

        this() {
            mutex = new Mutex;
            changed = new Condition(mutex);
        }

        size_t enter() {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            ++entered;
            changed.notifyAll();
            return entered;
        }

        void hold() {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            while (!released) {
                if (!changed.wait(10.dur!"seconds"))
                    assert(released, "timed out waiting to release the model step");
            }
        }

        void release() {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            released = true;
            changed.notifyAll();
        }

        size_t count() {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            return entered;
        }
    }

    private void sendTest(T)(WeakAddress target, string method, T message) nothrow {
        try
            dynSend(target, method, message);
        catch (Exception e)
            assert(false, e.msg);
    }

    private struct ProcessEntered {
        size_t ordinal;
    }

    private struct DrainStarted {
        string shutdownId;
    }

    private final class ProbeAgent : Agent {
        StepGate gate;
        WeakAddress supervisor;
        EventTrace trace;
        ProcessResult[] canned;

        this(LlmConfig config, SkillManager skills, MetricMonitor monitor, RagAccess rag) {
            super("main", config, skills, monitor, rag, ReFilter.init);
        }

        override ProcessResult process(bool delegate() interrupt) @trusted nothrow {
            try {
                auto ordinal = gate.enter();
                trace.record("process");
                sendTest(supervisor, "processEntered", ProcessEntered(ordinal));
                if (ordinal == 1)
                    gate.hold();
                assert(canned.length >= ordinal, "shutdown started an unconfigured model step");
                return canned[ordinal - 1];
            } catch (Exception e) {
                assert(false, e.msg);
            }
        }

        override SummaryAgent.CompressResult compress(double threshold = 0.9,
                bool force = false, SummaryAgent.ProgressCallback callback = null) {
            return SummaryAgent.CompressResult.init;
        }
    }

    private final class ProbeResources : StandardAgentLocalResources {
        bool drainPending = true;
        WeakAddress supervisor;
        EventTrace trace;

        this(Agent agent, LlmConfig config, RagAccess rag) {
            super(agent, config, rag, null, null, null, null, null, null);
        }

        override bool beginShutdownDrain(WeakAddress replyTo, CompletionGate gate) {
            trace.record("drain");
            sendTest(supervisor, "drainStarted", DrainStarted("shutdown-main"));
            return drainPending;
        }

        override void releaseForShutdown() {
            trace.record("release");
            super.releaseForShutdown();
        }
    }

    private final class ProbeSessions : AgentSessionPort {
        size_t remainingSaveFailures;
        size_t saveCalls;
        EventTrace trace;
        private JSONValue extra;
        private JSONValue document;

        this() {
            extra = parseJSON(`{"next_turn_id":1}`);
            document = parseJSON(`{"messages":[]}`);
        }

        override SessionLoadResult load(AgentSessionDescriptor descriptor) {
            SessionLoadResult result;
            result.requested = descriptor;
            result.meta.descriptor = descriptor;
            result.meta.title = "shutdown test";
            result.meta.preview = "shutdown test";
            result.meta.extra = extra;
            result.document = document;
            return result;
        }

        override SessionCommitResult save(AgentSessionDescriptor descriptor,
                SessionMetaSnapshot current, JSONValue document) {
            trace.record("save");
            ++saveCalls;
            SessionCommitResult result;
            result.meta = current;
            if (remainingSaveFailures > 0) {
                --remainingSaveFailures;
                result.error = "injected save failure " ~ saveCalls.to!string;
                return result;
            }
            result.changed = true;
            return result;
        }

        override SessionCommitResult renameActive(AgentSessionDescriptor descriptor, string title) {
            return SessionCommitResult.init;
        }

        override SessionLoadResult createFresh() {
            SessionLoadResult result;
            result.error = "unexpected fresh session";
            return result;
        }
    }

    private final class TracedRag : RAG {
        private EventTrace trace;

        this(AbsolutePath path, EventTrace trace) {
            super(new TestEmbedder, RagDatabaseConfig(path, "shutdown test"), null);
            this.trace = trace;
            trace.record("ragOpen");
        }

        override void destroy() @trusted {
            trace.record("ragClose");
            super.destroy();
        }
    }

    private final class ProbeFactory : AgentResourceFactory {
        private RagAccessFactory rags;
        private EventTrace trace;
        private WeakAddress supervisor;
        private AbsolutePath area;
        private size_t ragSequence;
        ProbeResources resources;
        ProbeAgent agent;
        StepGate gate;
        ProcessResult[] canned;
        bool drainPending = true;

        this(RagAccessFactory rags, EventTrace trace, WeakAddress supervisor, AbsolutePath area) {
            this.rags = rags;
            this.trace = trace;
            this.supervisor = supervisor;
            this.area = area;
            gate = new StepGate;
        }

        override RagAccessFactory ragAccessFactory() {
            return rags;
        }

        override LlmConfig copyConfigOnAgentThread(LlmConfig source) {
            auto config = makeAgentTestConfig("llmfun/config/prompt");
            config.dataDir = area;
            config.dialogueDir = (area ~ "dialogue").AbsolutePath;
            return config;
        }

        override AgentLocalResources createOnAgentThread(AgentBootstrap bootstrap,
                RagAccess rag, WeakAddress agentAddress) {
            auto config = bootstrap.config;
            auto skills = makeSkillManager(config);
            auto monitor = new MetricMonitor(config.dataDir ~ "monitor.jsonl");
            agent = new ProbeAgent(config, skills, monitor, rag);
            agent.gate = gate;
            agent.supervisor = supervisor;
            agent.trace = trace;
            agent.canned = canned;
            agent.setSystemPrompt(config.getPrompt(skillManager: skills,
                    promptName: config.agentPrompt, addSkills: true));
            resources = new ProbeResources(agent, config, rag);
            resources.supervisor = supervisor;
            resources.trace = trace;
            resources.drainPending = drainPending;
            return resources;
        }
    }

    private final class ProbeActor : AgentActor {
        private EventTrace trace;

        this(AgentResourceFactory resources, AgentSessionPort sessions,
                AgentBootstrap bootstrap, WeakAddress supervisor, EventTrace trace) {
            super(resources, sessions, bootstrap, supervisor);
            this.trace = trace;
        }

        override void publishTerminal(TurnTerminal terminal) {
            trace.record("terminal");
            super.publishTerminal(terminal);
        }

        // The global stop flag is process-wide; recording the request on this
        // actor's trace keeps an assertion about "did THIS actor ask to stop"
        // deterministic while other tests drive the same flag.
        override void requestStop() nothrow {
            try
                trace.record("stopRequest");
            catch (Exception e)
                assert(false, "stop-request trace failed: " ~ e.msg);
            super.requestStop();
        }
    }

    private final class DownObserver {
        private WeakAddress supervisor;
        private EventTrace trace;

        this(WeakAddress supervisor, EventTrace trace) {
            this.supervisor = supervisor;
            this.trace = trace;
        }

        void onDownMessage(DownMsg message) {
            sendTest(supervisor, "down", message);
        }
    }

    private RagAccessFactory makeRagFactory(AbsolutePath area, EventTrace trace, ref size_t sequence) {
        return new RagAccessFactory({
            auto path = area ~ ("shutdown-owner-" ~ (++sequence).to!string ~ ".sqlite3");
            return new OwnedRagAccess(new TracedRag(path.AbsolutePath, trace));
        });
    }

    private AgentBootstrap makeBootstrap(string agentId) {
        AgentBootstrap bootstrap;
        bootstrap.agentId = agentId;
        bootstrap.initialSession = AgentSessionDescriptor("20260101-000000-abcd",
                "/tmp/agent-shutdown.json");
        bootstrap.config = makeAgentTestConfig("llmfun/config/prompt");
        return bootstrap;
    }

    private bool awaitValue(T)(ref ScopedActor supervisor, out T value,
            Duration timeout = 10.dur!"seconds") {
        return supervisor.receiveTimeout(timeout, (T received) {
            value = received;
        });
    }

    @("real actor mid-step shutdown commits, drains, releases only its RAG, then stops")
    @system unittest {
        lockGlobalStopTest();
        scope (exit)
            unlockGlobalStopTest();
        clearStopAgent();
        auto area = testArea("agent_actor_shutdown_midstep");
        auto sys = makeSystem();
        StepGate gate;
        OwnedRagAccess otherOwner;
        scope (exit) {
            clearStopAgent();
            if (gate !is null)
                gate.release();
            if (otherOwner !is null)
                otherOwner.close();
            sys.shutdown();
            area.cleanup();
        }
        auto supervisor = scopedActor;
        auto trace = new EventTrace(Thread.getThis);
        size_t ragSequence;
        auto rags = makeRagFactory(area.workArea, trace, ragSequence);
        auto factory = new ProbeFactory(rags, trace, supervisor.address(), area.workArea);
        factory.canned = [
            ProcessResult(status: ProcessResult.Status.retryLater)
        ];
        gate = factory.gate;
        auto sessions = new ProbeSessions;
        sessions.trace = trace;
        // Turn start is a commit of its own, so the three commits before the shutdown safe
        // point (turn start, result observer, close) must all fail for the close to report the
        // persistence error.
        sessions.remainingSaveFailures = 3;
        auto address = sys.spawn!ProbeActor(factory, sessions,
                makeBootstrap("agent-shutdown"), supervisor.address(), trace);
        auto downObserver = sys.spawn!DownObserver(supervisor.address(), trace);
        monitor(downObserver.weakRef, address.weakRef);

        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready));
        assert(ready.state == AgentLifecycleState.waiting);
        otherOwner = rags.open();
        assert(rags.openedOwners() == 2 && rags.outstandingOwners() == 2);

        dynSend(address, "startTurn", StartTurn("start", "run-shutdown", "query"));
        CommandResult startResult;
        assert(awaitValue(supervisor, startResult) && startResult.requestId == "start");
        assert(startResult.kind == CommandResultKind.accepted);
        ProcessEntered entered;
        assert(awaitValue(supervisor, entered) && entered.ordinal == 1);
        assert(!trace.snapshot().canFind("stopRequest"),
                "the actor requested a stop before the host did");

        stopAgent();
        dynSend(address, "shutdown", shutdownCommand("shutdown-request", "shutdown-main"));
        dynSend(address, "shutdown", shutdownCommand("duplicate", "shutdown-main"));
        dynSend(address, "startTurn", StartTurn("new-work", "run-rejected", "must not run"));
        dynSend(address, "continueRun", ContinueRun("run-shutdown",
                "run-shutdown-continuation-2"));
        gate.release();

        TurnTerminal terminal;
        assert(awaitValue(supervisor, terminal), "the current run did not reach its terminal");
        assert(terminal.runId == "run-shutdown");
        assert(terminal.execution.kind == ExecutionKind.stopped);
        assert(terminal.persistence.kind == PersistenceKind.error);
        CommandResult shutdownResult;
        assert(awaitValue(supervisor, shutdownResult)
                && shutdownResult.requestId == "shutdown-request");
        assert(shutdownResult.kind == CommandResultKind.accepted);
        DrainStarted drainStarted;
        assert(awaitValue(supervisor, drainStarted));
        assert(drainStarted.shutdownId == "shutdown-main");
        assert(sessions.saveCalls == 4, "shutdown did not commit before beginning its drain");

        CommandResult duplicateResult;
        assert(awaitValue(supervisor, duplicateResult) && duplicateResult.requestId == "duplicate");
        assert(duplicateResult.kind == CommandResultKind.accepted);
        CommandResult rejectedWork;
        assert(awaitValue(supervisor, rejectedWork) && rejectedWork.requestId == "new-work");
        assert(rejectedWork.kind == CommandResultKind.rejected);
        assert(gate.count() == 1, "shutdown started a new continuation");
        assert(sessions.saveCalls == 4, "duplicate shutdown repeated the safe-point commit");

        dynSend(address, "diDrained", DiDrained(false));
        dynSend(address, "diDrained", DiDrained(true));
        dynSend(address, "agentShutdownTimeout", AgentShutdownTimeout("shutdown-main"));
        AgentStopped stopped;
        assert(awaitValue(supervisor, stopped), "AgentStopped was not published");
        trace.record("stopped");
        assert(stopped.shutdownId == "shutdown-main");
        assert(stopped.commitOutcome.kind == PersistenceKind.success);
        assert(!stopped.commitOutcome.dirty);
        assert(stopped.drainOutcome.kind == DrainKind.success);
        assert(sessions.saveCalls == 4, "shutdown did not perform its distinct dirty commit");
        DownMsg down;
        assert(awaitValue(supervisor, down), "actor terminated before or without AgentStopped");
        trace.record("down");
        assert(down.source == address.weakRef);
        assert(trace.stages() == [
            "ragOpen", "ragOpen", "save", "process", "save", "save", "terminal",
            "save", "drain", "release", "ragClose", "stopped", "down"
        ], trace.stages().to!string);
        assert(trace.offCallerThread(),
                "agent-local cleanup escaped the actor path: " ~ trace.conflictReport());
        assert(rags.closedOwners() == 1 && rags.outstandingOwners() == 1);
        assert(!rags.finalDestructionStarted());
        assert(otherOwner !is null);
        assert(gate.count() == 1, "late drain, deadline or duplicate Shutdown repeated work");
    }

    @("real actor idle shutdown skips model work and index wait but completes cleanup")
    @system unittest {
        auto area = testArea("agent_actor_shutdown_idle");
        auto sys = makeSystem();
        scope (exit) {
            sys.shutdown();
            area.cleanup();
        }
        auto supervisor = scopedActor;
        auto trace = new EventTrace(Thread.getThis);
        size_t ragSequence;
        auto rags = makeRagFactory(area.workArea, trace, ragSequence);
        auto factory = new ProbeFactory(rags, trace, supervisor.address(), area.workArea);
        factory.drainPending = false;
        factory.gate.release();
        auto sessions = new ProbeSessions;
        sessions.trace = trace;
        auto address = sys.spawn!ProbeActor(factory, sessions,
                makeBootstrap("agent-idle-shutdown"), supervisor.address(), trace);
        auto downObserver = sys.spawn!DownObserver(supervisor.address(), trace);
        monitor(downObserver.weakRef, address.weakRef);
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready));

        dynSend(address, "shutdown", Shutdown(null, "missing-request", "invalid"));
        dynSend(address, "shutdown", Shutdown("missing-shutdown", null, "invalid"));
        CommandResult missingRequest;
        assert(awaitValue(supervisor, missingRequest));
        assert(missingRequest.kind == CommandResultKind.rejected);
        assert(missingRequest.error.canFind("request and shutdown identities"));
        CommandResult missingShutdown;
        assert(awaitValue(supervisor, missingShutdown));
        assert(missingShutdown.kind == CommandResultKind.rejected);
        assert(missingShutdown.error.canFind("request and shutdown identities"));
        assert(!trace.snapshot().canFind("stopRequest"), "rejected shutdown requested a stop");
        assert(trace.stages() == ["ragOpen"], "rejected idle shutdown started cleanup");
        assert(rags.closedOwners() == 0 && rags.outstandingOwners() == 1);

        dynSend(address, "shutdown", shutdownCommand("idle", "shutdown-main"));
        CommandResult accepted;
        assert(awaitValue(supervisor, accepted) && accepted.kind == CommandResultKind.accepted);
        AgentStopped stopped;
        assert(awaitValue(supervisor, stopped));
        trace.record("stopped");
        assert(stopped.commitOutcome.kind == PersistenceKind.noOp);
        assert(stopped.drainOutcome.kind == DrainKind.success);
        DownMsg down;
        assert(awaitValue(supervisor, down));
        trace.record("down");
        assert(factory.gate.count() == 0 && sessions.saveCalls == 0);
        assert(trace.stages() == [
            "ragOpen", "drain", "release", "ragClose", "stopped", "down"
        ]);
        assert(trace.offCallerThread(), trace.conflictReport());
        assert(rags.closedOwners() == 1 && rags.outstandingOwners() == 0);
    }

    @("real actor rejected shutdown leaves an active run and cleanup untouched")
    @system unittest {
        auto area = testArea("agent_actor_shutdown_rejected_active");
        auto sys = makeSystem();
        StepGate gate;
        scope (exit) {
            if (gate !is null)
                gate.release();
            sys.shutdown();
            area.cleanup();
        }
        auto supervisor = scopedActor;
        auto trace = new EventTrace(Thread.getThis);
        size_t ragSequence;
        auto rags = makeRagFactory(area.workArea, trace, ragSequence);
        auto factory = new ProbeFactory(rags, trace, supervisor.address(), area.workArea);
        factory.drainPending = false;
        factory.canned = [
            ProcessResult(status: ProcessResult.Status.retryLater),
            ProcessResult(status: ProcessResult.Status.unknownFailure)
        ];
        gate = factory.gate;
        auto sessions = new ProbeSessions;
        sessions.trace = trace;
        auto address = sys.spawn!ProbeActor(factory, sessions,
                makeBootstrap("agent-rejected-shutdown"), supervisor.address(), trace);
        auto downObserver = sys.spawn!DownObserver(supervisor.address(), trace);
        monitor(downObserver.weakRef, address.weakRef);
        AgentBootstrapReady ready;
        assert(awaitValue(supervisor, ready));

        dynSend(address, "startTurn", StartTurn("start-rejected", "run-active", "query"));
        CommandResult startResult;
        assert(awaitValue(supervisor, startResult) && startResult.kind == CommandResultKind
                .accepted);
        ProcessEntered firstEntered;
        assert(awaitValue(supervisor, firstEntered) && firstEntered.ordinal == 1);

        dynSend(address, "shutdown", Shutdown(null, "active-missing-request", "invalid"));
        dynSend(address, "shutdown", Shutdown("active-missing-shutdown", null, "invalid"));
        gate.release();

        CommandResult rejectedRequest;
        assert(awaitValue(supervisor, rejectedRequest));
        assert(rejectedRequest.kind == CommandResultKind.rejected);
        assert(rejectedRequest.error.canFind("request and shutdown identities"));
        CommandResult rejectedShutdown;
        assert(awaitValue(supervisor, rejectedShutdown));
        assert(rejectedShutdown.kind == CommandResultKind.rejected);
        assert(rejectedShutdown.error.canFind("request and shutdown identities"));
        assert(!trace.snapshot().canFind("stopRequest"),
                "rejected active shutdown interrupted the run");

        ProcessEntered secondEntered;
        assert(awaitValue(supervisor, secondEntered) && secondEntered.ordinal == 2);
        TurnTerminal terminal;
        assert(awaitValue(supervisor, terminal));
        assert(terminal.runId == "run-active");
        assert(terminal.execution.kind == ExecutionKind.processResult);
        assert(terminal.execution.kind != ExecutionKind.stopped,
                "rejected shutdown manufactured a stopped terminal");
        assert(gate.count() == 2);
        auto eventsBeforeValid = trace.stages();
        assert(eventsBeforeValid.canFind("terminal"));
        assert(!eventsBeforeValid.canFind("drain")
                && !eventsBeforeValid.canFind("release") && !eventsBeforeValid.canFind("ragClose"),
                "rejected active shutdown started cleanup: " ~ eventsBeforeValid.to!string);
        assert(rags.closedOwners() == 0 && rags.outstandingOwners() == 1);

        dynSend(address, "shutdown", shutdownCommand("valid-after-rejection", "shutdown-main"));
        CommandResult accepted;
        assert(awaitValue(supervisor, accepted) && accepted.kind == CommandResultKind.accepted);
        assert(trace.snapshot().canFind("stopRequest"), "valid shutdown did not request stop");
        AgentStopped stopped;
        assert(awaitValue(supervisor, stopped));
        trace.record("stopped");
        assert(stopped.shutdownId == "shutdown-main");
        assert(stopped.commitOutcome.kind == PersistenceKind.noOp);
        assert(stopped.drainOutcome.kind == DrainKind.success);
        DownMsg down;
        assert(awaitValue(supervisor, down));
        trace.record("down");
        auto finalEvents = trace.stages();
        assert(finalEvents.length == eventsBeforeValid.length + 5
                && finalEvents[eventsBeforeValid.length .. $] == [
                    "drain", "release", "ragClose", "stopped", "down"
        ], finalEvents.to!string);
        assert(rags.closedOwners() == 1 && rags.outstandingOwners() == 0);
    }
}
