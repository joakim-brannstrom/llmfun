/// Real actor shutdown supervision and composition-root teardown integration tests.
module llm.app_agent.shutdown_integration_tests;

version (unittest) {
    import core.atomic : atomicFetchAdd;
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;
    import core.time : Duration, dur;
    import std.algorithm : any, canFind;
    import std.conv : to;
    import std.exception : collectException;
    import std.parallelism : TaskPool;

    import llm.agent.protocol;
    import llm.agent.shutdown;
    import llm.app_agent.shutdown_supervisor;
    import llm.composition_services;
    import llm.config : LlmConfig, RagDatabaseConfig;
    import llm.rag.access;
    import llm.rag.dialogue_worker : CompletionGate, DiDrained;
    import llm.rag.rag : RAG;
    import llm.test_util : TestEmbedder, testArea;
    import my.actor;
    import my.path : AbsolutePath;

    private final class StopPort : DependentStopPort {
        string[] shutdownIds;
        string failure;

        override void requestStop(string shutdownId) {
            shutdownIds ~= shutdownId.idup;
            if (failure.length)
                throw new Exception(failure);
        }
    }

    private final class RecordingHost : ShutdownSupervisorHost {
        string[] events;
        ShutdownResult[] completions;
        string[] finalStates;
        WeakAddress agent;
        string requestedId = "shutdown-main";
        bool deliver = true;
        size_t backendFinalizations;
        size_t interrupts;
        Trace trace;

        private void record(string event) {
            events ~= event;
            if (trace !is null)
                trace.record(event);
        }

        override void cancelDeferredWork() {
            record("hostCancel");
        }

        override void interruptAgent() {
            ++interrupts;
            record("interrupt");
        }

        override string requestShutdown(string reason) {
            record("requestShutdown");
            if (deliver && !agent.empty) {
                dynSend(agent, "shutdown", Shutdown("shutdown-request", requestedId, reason.idup));
            }
            return requestedId;
        }

        override void writeFinalState(string shutdownId) {
            finalStates ~= shutdownId.idup;
            record("finalState");
        }

        override void complete(ShutdownResult result) {
            completions ~= result;
            record("complete");
        }
    }

    private AgentStopped stoppedOutcome(string shutdownId = "shutdown-main") {
        AgentStopped result;
        result.shutdownId = shutdownId;
        result.commitOutcome.kind = PersistenceKind.success;
        result.drainOutcome.kind = DrainKind.success;
        return result;
    }

    private CompositionServices makeServices(RecordingHost host) {
        return new CompositionServices(LlmConfig.init, (config,
                secondary) => null, BackendAdapters(null, () {
                ++host.backendFinalizations;
            }));
    }

    private StopPort registerMain(CompositionServices services) {
        auto port = new StopPort;
        services.dependents.register(mainAgentDependentId, port);
        return port;
    }

    private bool awaitValue(T)(ref ScopedActor supervisor, out T value,
            Duration timeout = 10.dur!"seconds") {
        return supervisor.receiveTimeout(timeout, (T received) {
            value = received;
        });
    }

    @(
            "host completion cannot release dependents or root teardown before agent and pipeline closure")
    unittest {
        auto host = new RecordingHost;
        auto services = makeServices(host);
        auto mainPort = registerMain(services);
        auto pipelinePort = new StopPort;
        services.dependents.register("pipeline.active", pipelinePort);
        auto supervisor = new ShutdownSupervisor(services, host);
        const shutdownId = supervisor.begin("interactive exit", 0);
        supervisor.hostDone(HostDone(shutdownId, CommandResult("host",
                CommandResultKind.succeeded)));
        supervisor.hostDone(HostDone(shutdownId, CommandResult("host",
                CommandResultKind.succeeded)));
        assert(mainPort.shutdownIds.length == 0 && pipelinePort.shutdownIds.length == 0);
        assert(host.finalStates.length == 0 && host.completions.length == 0);

        supervisor.agentStopped(stoppedOutcome(shutdownId));
        supervisor.agentStopped(stoppedOutcome(shutdownId));
        assert(mainPort.shutdownIds.length == 0);
        assert(pipelinePort.shutdownIds == [shutdownId]);
        assert(host.finalStates.length == 0 && host.backendFinalizations == 0);
        supervisor.hostDone(HostDone(shutdownId, CommandResult("host",
                CommandResultKind.succeeded)));
        supervisor.dependentsChanged();
        assert(host.completions.length == 0);

        supervisor.dependentStopped(DependentUserStopped(shutdownId,
                "pipeline.active", CommandResult("pipeline", CommandResultKind.succeeded)));
        supervisor.dependentStopped(DependentUserStopped(shutdownId,
                "pipeline.active", CommandResult("pipeline", CommandResultKind.succeeded)));
        supervisor.agentStopped(stoppedOutcome(shutdownId));
        assert(host.finalStates == [shutdownId] && host.completions.length == 1);
        assert(host.backendFinalizations == 1);
        auto result = host.completions[0];
        assert(result.cleanup == ShutdownCleanupKind.clean);
        assert(result.agentStopped && result.backendFinalized && result.finalStateWritten);
        assert(result.actorSystemTeardownPermitted && result.poolFinishPermitted);
        assert(host.events == [
            "hostCancel", "interrupt", "requestShutdown", "finalState", "complete"
        ]);
    }

    @("clean replacement shutdown retains historical old-incarnation unconfirmed state")
    unittest {
        auto host = new RecordingHost;
        auto services = makeServices(host);
        registerMain(services);
        auto oldSource = scopedActor;
        auto replacement = scopedActor;
        auto supervisor = new ShutdownSupervisor(services, host);
        supervisor.watchAgent(oldSource.address());
        supervisor.previousIncarnationUnconfirmed("main", oldSource.address(),
                "old AgentStopped was never observed");
        supervisor.previousIncarnationUnconfirmed("main", oldSource.address(),
                "old AgentStopped was never observed");
        supervisor.watchAgent(replacement.address());
        const shutdownId = supervisor.begin("replacement clean stop", 0);
        supervisor.agentStopped(stoppedOutcome(shutdownId));
        supervisor.hostDone(HostDone(shutdownId, CommandResult("host",
                CommandResultKind.succeeded)));
        assert(host.completions.length == 1);
        assert(host.backendFinalizations == 0);
        assert(services.outstandingOwnerClosures() == 0);
        auto result = host.completions[0];
        assert(result.agentStopped);
        assert(result.agent.commitOutcome.kind == PersistenceKind.success);
        assert(result.cleanup == ShutdownCleanupKind.unconfirmed);
        assert(result.unconfirmedIncarnations == 1);
        assert(result.unconfirmedOwners == 1);
        assert(result.previousIncarnationFailures.length == 1);
        assert(result.previousIncarnationFailures[0].canFind("old AgentStopped"));
        assert(result.errors.any!(error => error.canFind("previous agent incarnation")));
        assert(result.errors.any!(error => error.canFind("backend finalization was skipped")));
        assert(!result.backendFinalized && result.finalStateWritten);

        auto area = testArea("shutdown_historical_unconfirmed_owner");
        scope (exit)
            area.cleanup();
        auto unresolvedHost = new RecordingHost;
        auto unresolvedServices = new CompositionServices(LlmConfig.init, (config, secondary) {
            return new OwnedRagAccess(new RAG(new TestEmbedder,
                RagDatabaseConfig(area.workArea.AbsolutePath ~ "owner.sqlite3", "historical owner"),
                null));
        }, BackendAdapters(null, () { ++unresolvedHost.backendFinalizations; }));
        unresolvedServices.preparePersistentSchema();
        registerMain(unresolvedServices);
        auto owner = unresolvedServices.ragFactory.open();
        scope (exit)
            owner.close();
        auto unresolved = new ShutdownSupervisor(unresolvedServices, unresolvedHost);
        unresolved.watchAgent(replacement.address());
        unresolved.previousIncarnationUnconfirmed("main", oldSource.address(),
                "previous owner remains unresolved");
        const unresolvedId = unresolved.begin("replacement with live owner", 0);
        unresolved.agentStopped(stoppedOutcome(unresolvedId));
        assert(!unresolvedHost.finalStates.length);
        auto unresolvedState = unresolved.snapshot();
        assert(unresolvedState.unconfirmedOwners == 2);
        assert(unresolvedState.unconfirmedIncarnations == 1);
        unresolved.hostDone(HostDone(unresolvedId, CommandResult("host",
                CommandResultKind.succeeded)));
        unresolved.dependentsChanged();
        assert(unresolvedHost.completions.length == 1);
        assert(unresolvedHost.completions[0].cleanup == ShutdownCleanupKind.unconfirmed);
        assert(unresolvedHost.completions[0].unconfirmedOwners == 2);
        assert(unresolvedHost.completions[0].actorSystemTeardownPermitted
                && unresolvedHost.completions[0].poolFinishPermitted);
        assert(!unresolvedServices.backendFinalized && unresolvedHost.backendFinalizations == 0);
    }

    @("save drain and dependent stop failures resolve as visible degraded cleanup")
    unittest {
        auto host = new RecordingHost;
        auto services = makeServices(host);
        registerMain(services);
        auto workerPort = new StopPort;
        workerPort.failure = "injected dependent stop failure";
        services.dependents.register("worker", workerPort);
        auto supervisor = new ShutdownSupervisor(services, host);
        const shutdownId = supervisor.begin("one-shot end", 0);
        supervisor.hostDone(HostDone(shutdownId, CommandResult("host",
                CommandResultKind.succeeded)));
        auto stopped = stoppedOutcome(shutdownId);
        stopped.commitOutcome = PersistenceOutcome(PersistenceKind.error,
                "injected save failure", true);
        stopped.drainOutcome = DrainOutcome(DrainKind.degraded, "injected drain timeout");
        supervisor.agentStopped(stopped);
        assert(host.completions.length == 1);
        auto result = host.completions[0];
        assert(result.cleanup == ShutdownCleanupKind.degraded);
        assert(result.agent.commitOutcome.dirty);
        assert(result.agent.commitOutcome.error.canFind("save failure"));
        assert(result.agent.drainOutcome.error.canFind("drain timeout"));
        assert(result.backendFinalized && result.finalStateWritten);
        assert(host.backendFinalizations == 1);
        assert(result.errors.canFind(
                "dependent stop requests degraded: dependent stop requests failed: worker: injected dependent stop failure"));
    }

    @("missing initialization transport and narrow normal exits resolve without impossible waits")
    unittest {
        foreach (reason; ["idle shutdown", "one-shot end", "TUI death"]) {
            auto host = new RecordingHost;
            auto services = makeServices(host);
            registerMain(services);
            auto supervisor = new ShutdownSupervisor(services, host);
            const shutdownId = supervisor.begin(reason, 0);
            supervisor.agentStopped(stoppedOutcome(shutdownId));
            assert(host.completions.length == 0);
            supervisor.hostDone(HostDone(shutdownId, CommandResult("host",
                    CommandResultKind.succeeded)));
            assert(host.completions.length == 1);
            assert(host.completions[0].cleanup == ShutdownCleanupKind.clean);
            assert(host.completions[0].backendFinalized);
        }

        auto failedHost = new RecordingHost;
        failedHost.requestedId = null;
        auto failedServices = makeServices(failedHost);
        auto failedSupervisor = new ShutdownSupervisor(failedServices, failedHost);
        const failedId = failedSupervisor.begin("failed initialization", 1);
        assert(failedSupervisor.snapshot().agent.drainOutcome.kind == DrainKind.unconfirmed);
        failedSupervisor.hostDone(HostDone(failedId, CommandResult("host",
                CommandResultKind.succeeded)));
        assert(failedHost.completions.length == 1);
        assert(failedHost.completions[0].cleanup == ShutdownCleanupKind.unconfirmed);
        assert(!failedHost.completions[0].agentStopped);
        assert(failedHost.completions[0].agent.commitOutcome.dirty);
        assert(failedHost.completions[0].backendFinalized);
    }

    private final class Trace {
        private Mutex mutex;
        private string[] events;

        this() {
            mutex = new Mutex;
        }

        void record(string event) {
            synchronized (mutex)
                events ~= event.idup;
        }

        string[] snapshot() {
            synchronized (mutex)
                return events.dup;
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

        void enter() {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            ++entered;
            changed.notifyAll();
        }

        void hold() {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            while (!released) {
                if (!changed.wait(10.dur!"seconds"))
                    assert(released, "timed out waiting to release an integration step");
            }
        }

        void release() {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            released = true;
            changed.notifyAll();
        }
    }

    private struct StepStarted {
        string owner;
    }

    private struct StepReturned {
    }

    private struct DrainStarted {
    }

    private final class TracedRag : RAG {
        private Trace trace;

        this(AbsolutePath path, Trace trace) {
            super(new TestEmbedder, RagDatabaseConfig(path, "shutdown integration"), null);
            this.trace = trace;
            trace.record("ragOpen");
        }

        override void destroy() @trusted {
            trace.record("ragClose");
            super.destroy();
        }
    }

    private final class SupervisedAgent {
        private ActorRef self;
        private RagAccessFactory factory;
        private Trace trace;
        private StepGate gate;
        private WeakAddress supervisor;
        private OwnedRagAccess ownedRag;
        private AgentShutdownController controller;
        private AgentShutdownHost shutdownHost;
        private bool commitDirty = true;

        this(RagAccessFactory factory, Trace trace, StepGate gate, WeakAddress supervisor) {
            this.factory = factory;
            this.trace = trace;
            this.gate = gate;
            this.supervisor = supervisor;
        }

        void onSpawn(ActorRef self) {
            this.self = self;
            shutdownHost = new LocalShutdownHost(this);
            controller = new AgentShutdownController(self.address, shutdownHost);
            ownedRag = factory.open(mainAgentDependentId);
            dynSend(supervisor, "stepStarted", StepStarted("agent-ready"));
        }

        void startStep() {
            gate.enter();
            dynSend(supervisor, "stepStarted", StepStarted());
            gate.hold();
            trace.record("stepReturn");
            dynSend(supervisor, "stepReturned", StepReturned());
        }

        void shutdown(Shutdown command) {
            auto decision = controller.request(command, AgentLifecycleState.running);
            if (decision.first)
                controller.beginSafePoint();
        }

        void diDrained(DiDrained outcome) {
            controller.diDrained(outcome);
        }

        void agentShutdownTimeout(AgentShutdownTimeout timeout) {
            controller.deadline(timeout);
        }

        void die() {
            if (ownedRag !is null) {
                ownedRag.close();
                ownedRag = null;
            }
            self.forceShutdown();
        }
    }

    private final class LocalShutdownHost : AgentShutdownHost {
        private SupervisedAgent agent;

        this(SupervisedAgent agent) {
            this.agent = agent;
        }

        override PersistenceOutcome commitForShutdown() {
            assert(agent.commitDirty);
            agent.commitDirty = false;
            agent.trace.record("commit");
            return PersistenceOutcome(PersistenceKind.success, null, false);
        }

        override bool beginIndexDrain(WeakAddress replyTo, CompletionGate gate) {
            agent.trace.record("drain");
            dynSend(agent.supervisor, "drainStarted", DrainStarted());
            return true;
        }

        override void scheduleDrainTimeout(AgentShutdownTimeout timeout, Duration delay) {
            import std.datetime : Clock;
            import my.actor.channel : dynDelayedSend;

            dynDelayedSend(agent.self.address, Clock.currTime + delay,
                    "agentShutdownTimeout", timeout);
        }

        override void releaseForShutdown() {
            agent.trace.record("release");
        }

        override string closeRagForShutdown() {
            if (agent.ownedRag !is null) {
                agent.ownedRag.close();
                agent.ownedRag = null;
            }
            return null;
        }

        override void publishAgentStopped(AgentStopped stopped) {
            agent.trace.record("agentStopped");
            dynSend(agent.supervisor, "agentStopped", stopped);
        }

        override void terminateAfterShutdown() {
            agent.trace.record("agentTerminate");
            agent.self.forceShutdown();
        }
    }

    private final class PipelineActor {
        private ActorRef self;
        private RagAccessFactory factory;
        private Trace trace;
        private StepGate gate;
        private WeakAddress supervisor;
        private OwnedRagAccess ownedRag;
        private string dependentId;

        this(RagAccessFactory factory, Trace trace, StepGate gate,
                WeakAddress supervisor, string dependentId) {
            this.factory = factory;
            this.trace = trace;
            this.gate = gate;
            this.supervisor = supervisor;
            this.dependentId = dependentId.idup;
        }

        void onSpawn(ActorRef self) {
            this.self = self;
            ownedRag = factory.open(dependentId);
            dynSend(supervisor, "stepStarted", StepStarted("pipeline-ready"));
        }

        void run() {
            gate.enter();
            dynSend(supervisor, "stepStarted", StepStarted());
            gate.hold();
            trace.record("pipelineReturn");
        }

        void stop(string shutdownId) {
            if (ownedRag !is null) {
                ownedRag.close();
                ownedRag = null;
            }
            dynSend(supervisor, "dependentStopped", DependentUserStopped(shutdownId,
                    dependentId, CommandResult(dependentId, CommandResultKind.succeeded)));
            self.forceShutdown();
        }
    }

    private final class PipelineStopPort : DependentStopPort {
        private WeakAddress address;
        private Trace trace;
        size_t requests;

        this(WeakAddress address, Trace trace) {
            this.address = address;
            this.trace = trace;
        }

        override void requestStop(string shutdownId) {
            ++requests;
            trace.record("pipelineStopRequest");
            dynSend(address, "stop", shutdownId);
        }
    }

    private final class DownForwarder {
        private WeakAddress destination;
        private WeakAddress watched;

        this(WeakAddress destination, WeakAddress watched) {
            this.destination = destination;
            this.watched = watched;
        }

        void onSpawn(ActorRef self) {
            monitor(self.address, watched);
        }

        void onDownMessage(DownMsg message) {
            dynSend(destination, "down", message);
        }
    }

    @("actor-runtime final-state persistence reports write failures")
    unittest {
        import std.file : mkdirRecurse;

        import llm.app_agent : AgentApp;
        import llm.app_agent.actor_command_client : ActorCommandCallbacks,
            ActorCommandClient, RecordingAgentRequestPort;
        import llm.app_config : UserConfig;
        import my.path : Path;

        auto area = testArea("actor-final-state-write-failure");
        scope (exit)
            area.cleanup();
        auto app = AgentApp(UserConfig.AgentChatConfig.init);
        app.installActorCommandClient(new ActorCommandClient(new RecordingAgentRequestPort,
                WeakAddress.init, ActorCommandCallbacks.init, "final-state-test"));
        app.llmConf.dataDir = Path(area.AbsolutePath.toString);
        mkdirRecurse((app.llmConf.dataDir ~ "state.json.tmp").toString);
        auto error = collectException(app.finishDispose());
        assert(error !is null && error.msg.canFind("final global-state save failed"));
    }

    @("main-agent bootstrap failure before monitoring resolves supervised exit")
    unittest {
        import llm.agent.actor : AgentBootstrapFailed;
        import llm.app_agent : AppAgentActor;
        import llm.app_agent.actor_command_client : ActorCommandCallbacks,
            ActorCommandClient, RecordingAgentRequestPort;
        import llm.app_config : UserConfig;

        final class BootstrapFailureHost : AppAgentActor {
            ShutdownResult result;
            size_t interrupts;

            this() {
                super(UserConfig.init, UserConfig.AgentChatConfig.init, null, WeakAddress.init);
            }

            override void interruptAgent() {
                ++interrupts;
            }

            override void writeFinalState(string shutdownId) {
            }

            override void complete(ShutdownResult completed) {
                result = completed;
            }
        }

        auto actor = new BootstrapFailureHost;
        auto port = new RecordingAgentRequestPort;
        actor.app.installActorCommandClient(new ActorCommandClient(port,
                WeakAddress.init, ActorCommandCallbacks.init, "bootstrap-failure-test"));
        auto services = makeServices(new RecordingHost);
        registerMain(services);
        auto supervisor = actor.prepareTestShutdownSupervisor(services);
        actor.agentBootstrapFailed(AgentBootstrapFailed("agent",
                AgentLifecycleState.init, "injected bootstrap failure"));
        assert(port.sent.length == 0);
        assert(!supervisor.exiting);

        actor.startExit(1, ExitReason.userShutdown);
        assert(actor.interrupts == 1);
        assert(supervisor.completed);
        assert(actor.result.shutdownId.length != 0);
        assert(actor.result.cleanup == ShutdownCleanupKind.unconfirmed);
        assert(!actor.result.agentStopped);
        assert(actor.result.errors.length > 0
                && actor.result.errors[0].canFind("injected bootstrap failure"));
        assert(actor.result.finalStateWritten);
    }

    @("AppAgentActor ignores a normal completed dependent Down in either terminal-message order")
    unittest {
        import llm.app_agent : AppAgentActor;
        import llm.app_agent.actor_command_client : ActorCommandCallbacks,
            ActorCommandClient, RecordingAgentRequestPort;
        import llm.app_config : UserConfig;

        foreach (terminalMessageFirst; [true, false]) {
            auto actor = new AppAgentActor(UserConfig.init,
                    UserConfig.AgentChatConfig.init, null, WeakAddress.init);
            auto port = new RecordingAgentRequestPort;
            actor.app.installActorCommandClient(new ActorCommandClient(port,
                    WeakAddress.init, ActorCommandCallbacks.init, "optimize-down-test"));
            auto services = makeServices(new RecordingHost);
            auto supervisor = actor.prepareTestShutdownSupervisor(services);
            services.dependents.register(autoOptimizeDependentId, new StopPort);
            auto source = scopedActor;
            supervisor.watchDependent(autoOptimizeDependentId, source.address());
            services.dependents.recordStopped(autoOptimizeDependentId);
            if (terminalMessageFirst)
                actor.dependentRegistryStopped(
                        services.dependents.terminalOutcome(autoOptimizeDependentId));

            DownMsg down;
            down.source = source.address();
            actor.onDownMessage(down);
            assert(!supervisor.exiting);
            assert(port.sent.length == 0,
                    "normal optimize completion requested application Shutdown");
        }
    }

    @("committed registry outcomes progress shutdown without a synthetic dependent reply")
    unittest {
        auto host = new RecordingHost;
        auto services = makeServices(host);
        registerMain(services);
        services.dependents.register("pipeline.early", new StopPort);
        auto supervisor = new ShutdownSupervisor(services, host);
        const shutdownId = supervisor.begin("one-shot early pipeline close", 0);
        supervisor.hostDone(HostDone(shutdownId, CommandResult("host",
                CommandResultKind.succeeded)));
        supervisor.agentStopped(stoppedOutcome(shutdownId));
        assert(host.completions.length == 0);

        services.dependents.recordStopped("pipeline.early");
        supervisor.dependentRegistryStopped(services.dependents.terminalOutcome("pipeline.early"));
        supervisor.dependentRegistryStopped(services.dependents.terminalOutcome("pipeline.early"));
        assert(host.completions.length == 1);
        assert(host.completions[0].cleanup == ShutdownCleanupKind.clean);
        assert(host.backendFinalizations == 1);
    }

    @("dependent acknowledgment and Down arrival orders preserve the terminal outcome")
    unittest {
        foreach (acknowledgmentFirst; [true, false]) {
            auto host = new RecordingHost;
            auto services = makeServices(host);
            registerMain(services);
            services.dependents.register("worker", new StopPort);
            auto source = scopedActor;
            DownMsg down;
            down.source = source.address();
            auto supervisor = new ShutdownSupervisor(services, host);
            supervisor.watchDependent("worker", down.source);
            const shutdownId = supervisor.begin("dependent exit race", 0);
            supervisor.hostDone(HostDone(shutdownId, CommandResult("host",
                    CommandResultKind.succeeded)));
            supervisor.agentStopped(stoppedOutcome(shutdownId));

            void acknowledge() {
                supervisor.dependentStopped(DependentUserStopped(shutdownId,
                        "worker", CommandResult("worker", CommandResultKind.succeeded)));
            }

            if (acknowledgmentFirst) {
                acknowledge();
                supervisor.onDown(down);
            } else {
                supervisor.onDown(down);
                acknowledge();
            }
            assert(host.completions.length == 1);
            const result = host.completions[0];
            if (acknowledgmentFirst) {
                assert(result.cleanup == ShutdownCleanupKind.clean);
                assert(result.backendFinalized);
            } else {
                assert(result.cleanup == ShutdownCleanupKind.unconfirmed);
                assert(result.errors.canFind(
                        "dependent worker terminated without a final-operation acknowledgment"));
            }
            supervisor.dependentStopped(DependentUserStopped(shutdownId,
                    "worker", CommandResult("worker", CommandResultKind.succeeded)));
            supervisor.onDown(down);
            assert(host.completions.length == 1 && host.backendFinalizations <= 1);
        }
    }

    @(
            "an independent close failure with zero ordinary owners prevents real root backend finalization")
    @system unittest {
        auto area = testArea("shutdown_external_close_failure");
        scope (exit)
            area.cleanup();
        auto trace = new Trace;
        size_t openSequence;
        size_t backendFinalizations;
        auto services = new CompositionServices(LlmConfig.init, (config, secondary) {
            ++openSequence;
            return new OwnedRagAccess(new TracedRag((area.workArea ~ (
                "external-owner-" ~ openSequence.to!string ~ ".sqlite3")).AbsolutePath, trace));
        }, BackendAdapters(null, () { ++backendFinalizations; }));
        services.preparePersistentSchema();
        registerMain(services);
        services.dependents.register("custom-resource", new StopPort);
        auto owner = services.ragFactory.acquireExternal("custom-resource");
        owner.markOpen();
        assert(services.outstandingOwnerClosures == 1);
        const closeError = owner.close(() {
            throw new Exception("injected independent resource close failure");
        });
        assert(closeError.canFind("independent resource close failure"));

        auto host = new RecordingHost;
        auto supervisor = new ShutdownSupervisor(services, host);
        const shutdownId = supervisor.begin("independent close failure", 0);
        supervisor.hostDone(HostDone(shutdownId, CommandResult("host",
                CommandResultKind.succeeded)));
        supervisor.agentStopped(stoppedOutcome(shutdownId));
        assert(host.completions.length == 1);
        const result = host.completions[0];
        assert(result.cleanup == ShutdownCleanupKind.unconfirmed);
        assert(result.unconfirmedOwners == 1);
        assert(!result.backendFinalized && backendFinalizations == 0);
        assert(result.finalStateWritten && host.finalStates == [shutdownId]);
    }

    @("real actor barriers preserve in-flight agent and synchronous pipeline teardown order")
    @system unittest {
        auto area = testArea("shutdown_supervisor_real_order");
        auto pool = new TaskPool(4);
        pool.isDaemon = true;
        auto sys = makeSystem(pool);
        bool finished;
        auto agentGate = new StepGate;
        auto pipelineGate = new StepGate;
        scope (exit) {
            agentGate.release();
            pipelineGate.release();
            if (!finished) {
                sys.shutdown();
                pool.finish(true);
            }
            area.cleanup();
        }
        auto scoped = scopedActor;
        auto trace = new Trace;
        auto host = new RecordingHost;
        host.trace = trace;
        size_t openSequence;
        auto openMutex = new Mutex;
        auto services = new CompositionServices(LlmConfig.init, (config, secondary) {
            string path;
            synchronized (openMutex) {
                ++openSequence;
                path = area.workArea ~ ("owner-" ~ openSequence.to!string ~ ".sqlite3");
            }
            return new OwnedRagAccess(new TracedRag(path.AbsolutePath, trace));
        }, BackendAdapters(null, () { trace.record("backend"); }));
        services.preparePersistentSchema();
        registerMain(services);
        auto factory = services.ragFactory();
        auto agent = sys.spawn!SupervisedAgent(factory, trace, agentGate, scoped.address());
        host.agent = agent.weakRef;
        const pipelineId = "pipeline.active";
        auto pipeline = sys.spawn!PipelineActor(factory, trace, pipelineGate,
                scoped.address(), pipelineId);
        auto pipelineStop = new PipelineStopPort(pipeline.weakRef, trace);
        services.dependents.register(pipelineId, pipelineStop);

        size_t ready;
        while (ready < 2) {
            StepStarted started;
            assert(awaitValue(scoped, started));
            ++ready;
        }
        dynSend(agent, "startStep");
        dynSend(pipeline, "run");
        foreach (index; 0 .. 2) {
            StepStarted stepStarted;
            assert(awaitValue(scoped, stepStarted) && stepStarted.owner.length == 0);
        }
        auto supervisor = new ShutdownSupervisor(services, host);
        const shutdownId = supervisor.begin("interactive exit", 0);
        supervisor.hostDone(HostDone(shutdownId, CommandResult("host",
                CommandResultKind.succeeded)));
        assert(pipelineStop.requests == 0);
        assert(host.finalStates.length == 0 && !services.dependents.backendFinalized());

        agentGate.release();
        StepReturned returned;
        assert(awaitValue(scoped, returned));
        DrainStarted drain;
        assert(awaitValue(scoped, drain));
        dynSend(agent, "diDrained", DiDrained(false));
        AgentStopped stopped;
        assert(awaitValue(scoped, stopped));
        supervisor.agentStopped(stopped);
        assert(pipelineStop.requests == 1);
        assert(host.finalStates.length == 0 && host.completions.length == 0);
        assert(!services.dependents.backendFinalized());

        pipelineGate.release();
        DependentUserStopped pipelineStopped;
        assert(awaitValue(scoped, pipelineStopped));
        supervisor.dependentStopped(pipelineStopped);
        assert(host.completions.length == 1);
        auto result = host.completions[0];
        assert(result.cleanup == ShutdownCleanupKind.clean);
        assert(result.backendFinalized && result.finalStateWritten);
        assert(result.actorSystemTeardownPermitted && result.poolFinishPermitted);
        assert(result.unconfirmedOwners == 0);

        sys.shutdown();
        trace.record("system");
        pool.finish(true);
        finished = true;
        trace.record("pool");
        auto events = trace.snapshot();
        assert(events.canFind("hostCancel"), events.to!string);
        size_t start;
        while (events[start] != "hostCancel")
            ++start;
        assert(events[start .. $] == [
            "hostCancel", "interrupt", "requestShutdown", "stepReturn",
            "commit", "drain", "release", "ragClose", "agentStopped",
            "agentTerminate", "pipelineStopRequest", "pipelineReturn",
            "ragClose", "backend", "finalState", "complete", "system", "pool"
        ], events.to!string);
    }

    @(
            "real agent Down without stopped acknowledgment stays unconfirmed and skips backend destruction")
    @system unittest {
        auto area = testArea("shutdown_supervisor_down");
        auto pool = new TaskPool(4);
        pool.isDaemon = true;
        auto sys = makeSystem(pool);
        bool finished;
        auto gate = new StepGate;
        OwnedRagAccess independentOwner;
        scope (exit) {
            gate.release();
            if (independentOwner !is null)
                independentOwner.close();
            if (!finished) {
                sys.shutdown();
                pool.finish(true);
            }
            area.cleanup();
        }
        auto scoped = scopedActor;
        auto trace = new Trace;
        auto host = new RecordingHost;
        host.deliver = false;
        host.trace = trace;
        size_t openSequence;
        auto openMutex = new Mutex;
        size_t backendFinalizations;
        auto services = new CompositionServices(LlmConfig.init, (config, secondary) {
            string path;
            synchronized (openMutex) {
                ++openSequence;
                path = area.workArea ~ ("down-owner-" ~ openSequence.to!string ~ ".sqlite3");
            }
            return new OwnedRagAccess(new TracedRag(path.AbsolutePath, trace));
        }, BackendAdapters(null, () {
                ++backendFinalizations;
                trace.record("backend");
            }));
        services.preparePersistentSchema();
        registerMain(services);
        auto factory = services.ragFactory();
        independentOwner = factory.open(mainAgentDependentId);
        auto agent = sys.spawn!SupervisedAgent(factory, trace, gate, scoped.address());
        auto forwarder = sys.spawn!DownForwarder(scoped.address(), agent.weakRef);
        host.agent = agent.weakRef;
        StepStarted ready;
        assert(awaitValue(scoped, ready));

        auto supervisor = new ShutdownSupervisor(services, host);
        supervisor.watchAgent(agent.weakRef);
        const shutdownId = supervisor.begin("second death", 1);
        supervisor.hostDone(HostDone(shutdownId, CommandResult("host",
                CommandResultKind.succeeded)));
        dynSend(agent, "die");
        DownMsg down;
        assert(awaitValue(scoped, down));
        assert(supervisor.handlesDown(down));
        supervisor.onDown(down);
        assert(host.completions.length == 1);
        auto result = host.completions[0];
        assert(result.cleanup == ShutdownCleanupKind.unconfirmed);
        assert(!result.agentStopped && result.agent.commitOutcome.dirty);
        assert(result.agent.drainOutcome.kind == DrainKind.unconfirmed);
        assert(result.unconfirmedOwners > 0);
        assert(!result.backendFinalized && backendFinalizations == 0);
        assert(independentOwner.getDatabaseInfo().length > 0,
                "the root force-destroyed an independent owner's RAG");
        independentOwner.close();
        independentOwner = null;
        sys.shutdown();
        pool.finish(true);
        finished = true;
    }
}
