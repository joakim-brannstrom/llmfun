/// Actor application entries: the interactive shell host on the shared worker
/// pool, the entry-level view gate and the synchronous one-shot invocation.
module llm.app_agent.entrypoint_tests;

version (unittest) {
    import core.thread : Thread;
    import std.array : join;
    import std.algorithm.searching : canFind;
    import std.datetime : Clock, Duration, dur;
    import std.json : JSONValue;
    import std.parallelism : TaskPool;

    import llm.agent.protocol : AgentStopped, AttachView, CommandResult,
        CommandResultKind, DetachView, ExecutionKind, PersistenceKind,
        PresentationKind, SelectView, Shutdown, StartTurn, TurnTerminal, ViewAckScheduler;
    import llm.agent.actor : AgentBootstrapFailed;
    import llm.agent.telemetry : AgentRuntimeMode, AgentTelemetrySnapshot;
    import llm.app_agent : AgentDone, AppAgentActor;
    import llm.app_agent.actor_command_client : ActorAgentRequestPort;
    import llm.app_agent.actor_entry : awaitAgentDone;
    import llm.app_agent.actor_one_shot : awaitAgentStopped, driveOneShotTurn,
        resolveOneShotSession;
    import llm.app_agent.host_view : HostView;
    import llm.app_agent.operational_metrics : OperationalSnapshot;
    import llm.app_agent.runtime_config : runtimePoolSize;
    import llm.app_agent.shutdown_supervisor;
    import llm.app_agent.ui : TuiRecordingSink, UiMessenger;
    import llm.app_config : UserConfig;
    import llm.chat : Chat, Message, Role;
    import llm.composition_services : BackendAdapters, CompositionServices, mainAgentDependentId;
    import llm.config : LlmConfig;
    import llm.rag.access : DependentStopPort;
    import llm.session : SessionStore;
    import llm.test_util : lockGlobalStopTest, testArea, unlockGlobalStopTest;
    import llm.tui : TUICommands;
    import llm.ui.types : UiBlockUpsert, UiDropReport, UiInitHistory, UiLogFile,
        UiPipelineAgentStart, UiPipelineStreamChatMessage,
        UiPipelineStreamDone, UiPipelineToolCall, UiPipelineToolResult,
        UiRuntimeStatus, UiSessionList, UiTurnRemove, UiTurnUpsert;
    import llm.agent.protocol : AgentViewDelta, AgentViewSnapshot,
        AttachmentUnavailable, LifecycleControl, ReadyAck, SnapshotAck;
    import llm.types : ProcessResult;
    import llm.utility : clearStopAgent;
    import my.actor : ActorRef, ActorShell, Channel, ExitReason, System,
        WeakAddress, dynSend, makeAddress, makeSystem, scopedActor, sendExit;

    /// Mimics the agent's bootstrap-failure sequence: publish the typed failure,
    /// then die without an `AgentStopped` (the reason of the resulting `Down` is
    /// `SystemError.none`, so the typed failure is the only real cause).
    private final class FailingBootstrapAgent {
        private ActorRef self_;
        private WeakAddress supervisor;

        this(WeakAddress supervisor) {
            this.supervisor = supervisor;
        }

        void onSpawn(ActorRef self) @safe {
            self_ = self;
        }

        void failBootstrap(string error) {
            AgentBootstrapFailed failure;
            failure.agentId = "main";
            failure.error = error.idup;
            dynSend(supervisor, "agentBootstrapFailed", failure);
            self_.forceShutdown();
        }
    }

    /// Agent-side probe that publishes the execution owner's own telemetry.
    private final class EntryProbeAgent {
        private ActorRef self_;
        WeakAddress shell;
        AgentTelemetrySnapshot telemetry;

        this(WeakAddress shell, AgentTelemetrySnapshot telemetry) {
            this.shell = shell;
            this.telemetry = telemetry;
        }

        void onSpawn(ActorRef self) @safe {
            self_ = self;
        }

        void publishTelemetry() {
            auto snapshot = telemetry;
            snapshot.agentId = snapshot.agentId.idup;
            dynSend(shell, "agentTelemetry", snapshot);
        }
    }

    /// Reads the shell's report through its request handler, pumping the
    /// requesting shell until the probe's telemetry has been applied.
    private bool awaitShellTelemetry(WeakAddress shellActor) {
        foreach (attempt; 0 .. 50) {
            auto requesting = ActorShell(makeAddress());
            auto channel = Channel!AppAgentActor(shellActor, &requesting,
                    Clock.currTime + 1.dur!"seconds");
            OperationalSnapshot requested;
            bool got;
            try {
                channel.operationalSnapshot().then((OperationalSnapshot value) {
                    requested = value;
                    got = true;
                });
            } catch (Exception e) {
                got = false;
            }
            const deadline = Clock.currTime + 1.dur!"seconds";
            while (!got && Clock.currTime < deadline) {
                requesting.process(Clock.currTime);
                Thread.sleep(1.dur!"msecs");
            }
            if (got && requested.hasAgentSnapshot) {
                assert(requested.agent.terminals == 3 && requested.agent.snapshotBuilds == 4);
                assert(requested.agent.agentId == "main");
                return true;
            }
        }
        return false;
    }

    @("the shell adopts the execution owner's telemetry over a real actor message")
    unittest {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto root = scopedActor;

        AgentTelemetrySnapshot telemetry;
        telemetry.agentId = "main";
        telemetry.terminals = 3;
        telemetry.snapshotBuilds = 4;

        // A typed null keeps the spawn payload a System*, as the production
        // entry passes it.
        System* noSystem;
        auto shellActor = sys.spawn!AppAgentActor(UserConfig.init,
                UserConfig.AgentChatConfig.init, noSystem, root.address());
        auto probe = sys.spawn!EntryProbeAgent(shellActor.weakRef, telemetry);
        dynSend(probe, "publishTelemetry");

        assert(awaitShellTelemetry(shellActor.weakRef),
                "the shell never adopted the execution owner's telemetry");
    }

    @("the interactive shell announces the actor composition and completes typed")
    unittest {
        // uiTerminated interrupts the agent, which sets the process-global stop
        // flag: serialize against the other tests that use it and leave it clear.
        lockGlobalStopTest();
        scope (exit)
            unlockGlobalStopTest();
        clearStopAgent();
        scope (exit)
            clearStopAgent();

        // The entry runs its shell host on a TaskPool sized by the shared
        // constant; the same pool carries the entry's other owners.
        auto pool = new TaskPool(runtimePoolSize);
        pool.isDaemon = true;
        auto sys = makeSystem(pool);
        scope (exit) {
            sys.shutdown();
            pool.finish(true);
        }
        auto supervisor = scopedActor;

        auto shell = sys.spawn!AppAgentActor(UserConfig.init,
                UserConfig.AgentChatConfig.init, &sys, supervisor.address());

        OperationalSnapshot initial;
        assert(awaitFresh!OperationalSnapshot(
                (OperationalSnapshot value) => value.runtimeMode == AgentRuntimeMode.unknown,
                (ActorShell* requesting, void delegate(OperationalSnapshot) deliver) {
                Channel!AppAgentActor(shell, requesting, Clock.currTime + 5.dur!"seconds").operationalSnapshot()
                .then(deliver);
            }, initial), "the shell reports an unannounced runtime as unknown");

        // Exercise the real start() entry, not a probe that calls the same
        // announcement directly. Setup is skipped so the test does not need a
        // composed runtime; the announcement still runs first.
        dynSend(shell, "setSkipStartSetupForTest");
        dynSend(shell, "start");

        OperationalSnapshot reported;
        assert(awaitFresh!OperationalSnapshot((OperationalSnapshot value) => value.runtimeMode == AgentRuntimeMode.actor,
                (ActorShell* requesting, void delegate(OperationalSnapshot) deliver) {
                Channel!AppAgentActor(shell, requesting, Clock.currTime + 5.dur!"seconds").operationalSnapshot()
                .then(deliver);
            }, reported), "start() announced the actor runtime mode");

        // The shell ends here; the entry function itself is not under test in
        // this shell-only fixture.
        dynSend(shell, "uiTerminated");
        bool backendsFinalized;
        assert(awaitAgentDone(supervisor, backendsFinalized) == 1,
                "a shell without a composed owner reports its unconfirmed closure");
        assert(backendsFinalized,
                "the shell finalized the backend it never handed to a composed root");
    }

    @("a shell without a composed root reports host backend finalization")
    unittest {
        // uiTerminated interrupts the agent, which sets the process-global stop
        // flag: serialize against the other tests that use it and leave it clear.
        lockGlobalStopTest();
        scope (exit)
            unlockGlobalStopTest();
        clearStopAgent();
        scope (exit)
            clearStopAgent();

        auto pool = new TaskPool(runtimePoolSize);
        pool.isDaemon = true;
        auto sys = makeSystem(pool);
        scope (exit) {
            sys.shutdown();
            pool.finish(true);
        }
        auto supervisor = scopedActor;
        auto shell = sys.spawn!AppAgentActor(UserConfig.init,
                UserConfig.AgentChatConfig.init, &sys, supervisor.address());

        dynSend(shell, "setSkipStartSetupForTest");
        dynSend(shell, "start");
        dynSend(shell, "uiTerminated");

        AgentDone done;
        bool received;
        assert(supervisor.receiveTimeout(5.dur!"seconds", (AgentDone value) {
                done = value;
                received = true;
            }), "the uncomposed shell did not complete");
        assert(received);
        assert(done.code == 0, "the uncomposed shell's own exit code stays zero");
        assert(done.shutdown.cleanup == ShutdownCleanupKind.unconfirmed,
                "the missing owner leaves cleanup unconfirmed");
        assert(done.shutdown.hostFinalizedBackend,
                "the shell reports that the host finalized the backend");
        assert(!done.shutdown.backendFinalized,
                "the composed-root fact stays false without a composed root");
        assert(!done.shutdown.agentStopped, "no agent existed to publish AgentStopped");
    }

    /// Scripted execution owner used by the one-shot driver probes.
    private struct ScriptedAgentSettings {
        string rejection;
        string foreignRunId;
        string stoppedShutdownId;
        ExecutionKind executionKind = ExecutionKind.completed;
        string executionError;
    }

    private final class ScriptedOneShotAgent {
        private ActorRef self_;
        WeakAddress supervisor;
        ScriptedAgentSettings settings;

        this(WeakAddress supervisor, ScriptedAgentSettings settings = ScriptedAgentSettings.init) {
            this.supervisor = supervisor;
            this.settings = settings;
        }

        void onSpawn(ActorRef self) @safe {
            self_ = self;
        }

        void startTurn(StartTurn command) {
            if (settings.rejection.length != 0) {
                dynSend(supervisor, "commandResult", CommandResult(command.requestId.idup,
                        CommandResultKind.rejected, settings.rejection.idup));
                return;
            }
            dynSend(supervisor, "commandResult",
                    CommandResult(command.requestId.idup, CommandResultKind.accepted));
            TurnTerminal terminal;
            terminal.runId = settings.foreignRunId.length
                ? settings.foreignRunId.idup : command.runId.idup;
            terminal.terminalId = terminal.runId ~ "-terminal-1";
            ProcessResult result;
            result.status = ProcessResult.Status.ok;
            result.chat = [
                Chat.MessageT(Message(Role.assistant, false, "scripted answer", ""))
            ];
            terminal.execution.kind = settings.executionKind;
            terminal.execution.result = result;
            terminal.execution.error = settings.executionError.idup;
            terminal.persistence.kind = PersistenceKind.success;
            terminal.presentation.kind = PresentationKind.success;
            dynSend(supervisor, "turnTerminal", terminal);
        }

        void shutdown(Shutdown command) {
            AgentStopped stopped;
            stopped.shutdownId = settings.stoppedShutdownId.length
                ? settings.stoppedShutdownId.idup : command.shutdownId.idup;
            dynSend(supervisor, "agentStopped", stopped);
        }
    }

    @("actor one-shot is synchronous, correlated and never replays session history")
    unittest {
        auto area = testArea("entrypoint_actor_one_shot");
        scope (exit)
            area.cleanup();

        auto store = new SessionStore(area.workArea.value);
        auto created = store.create();
        JSONValue document = JSONValue.emptyObject;
        document["messages"] = JSONValue([JSONValue(JSONValue.emptyObject)]);
        document["messages"].array[0]["role"] = JSONValue("user");
        document["messages"].array[0]["content"] = JSONValue("stored history question");
        auto ignored = store.save(created.id, created, document);
        auto descriptor = resolveOneShotSession(area.workArea.value, created.id.get);
        assert(descriptor.sessionId == created.id.get,
                "the one-shot is assigned the existing session, not a fresh one");

        auto root = scopedActor;
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();

        auto agentAddress = sys.spawn!ScriptedOneShotAgent(root.address());
        auto port = new ActorAgentRequestPort(agentAddress.weakRef);
        auto outcome = driveOneShotTurn(root, port, "hello", 5.dur!"seconds");
        assert(outcome.code == 0, "a completed terminal is a zero-status one-shot: " ~ outcome
                .error);
        assert(outcome.requestId.length != 0 && outcome.runId.length != 0);
        assert(outcome.runId == outcome.requestId ~ "-run",
                "the terminal run identity is correlated to the accepted request");
        assert(outcome.terminalId == outcome.runId ~ "-terminal-1");
        assert(outcome.stdoutLines == ["assistant: scripted answer"],
                "only the closed run's own console line: " ~ outcome.stdoutLines.join(" | "));
        assert(!outcome.stdoutLines.join("\n").canFind("stored history"),
                "no recalled session history reaches stdout");
        assert(awaitAgentStopped(root, port, "entry-probe-shutdown"),
                "the one-shot requests and awaits the typed AgentStopped barrier");
    }

    @("a rejected start and a foreign terminal both fail the one-shot without replay")
    unittest {
        auto root = scopedActor;
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();

        ScriptedAgentSettings rejectedSettings;
        rejectedSettings.rejection = "busy";
        auto rejectedAddress = sys.spawn!ScriptedOneShotAgent(root.address(), rejectedSettings);
        auto rejected = driveOneShotTurn(root,
                new ActorAgentRequestPort(rejectedAddress.weakRef), "hello", 5.dur!"seconds");
        assert(rejected.code == 1);
        assert(rejected.error.canFind("busy") || rejected.stderrLines.join(" ").canFind("busy"));

        auto foreignRoot = scopedActor;
        ScriptedAgentSettings foreignSettings;
        foreignSettings.foreignRunId = "some-other-run";
        auto foreignAddress = sys.spawn!ScriptedOneShotAgent(foreignRoot.address(),
                foreignSettings);
        auto foreign = driveOneShotTurn(foreignRoot,
                new ActorAgentRequestPort(foreignAddress.weakRef), "hello", 200.dur!"msecs");
        assert(foreign.code == 1, "a terminal for another run cannot complete this one-shot");
        assert(!foreign.terminalSeen);
        assert(foreign.error.length != 0);
    }

    @("a failed actor one-shot reports the control outcome once, on stderr only")
    unittest {
        auto root = scopedActor;
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();

        ScriptedAgentSettings failedSettings;
        failedSettings.executionKind = ExecutionKind.failed;
        failedSettings.executionError = "network down";
        auto address = sys.spawn!ScriptedOneShotAgent(root.address(), failedSettings);
        auto outcome = driveOneShotTurn(root,
                new ActorAgentRequestPort(address.weakRef), "hello", 5.dur!"seconds");
        assert(outcome.code == 1);
        assert(outcome.stdoutLines == ["assistant: scripted answer"],
                "stdout carries only the run's own rendering: " ~ outcome.stdoutLines.join(" | "));
        assert(outcome.stderrLines == ["error: network down"],
                "one control error from the terminal, never duplicated UI delivery: " ~ outcome.stderrLines.join(
                    " | "));
    }

    @("a stopped result for another shutdown never satisfies the own shutdown barrier")
    unittest {
        auto root = scopedActor;
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();

        ScriptedAgentSettings settings;
        settings.stoppedShutdownId = "someone-else";
        auto address = sys.spawn!ScriptedOneShotAgent(root.address(), settings);
        auto port = new ActorAgentRequestPort(address.weakRef);
        assert(!awaitAgentStopped(root, port, "mine", 200.dur!"msecs"),
                "a foreign shutdown id is not this owner's close acknowledgment");
    }

    /// TUICommands stand-in for the initial attachment handshake.
    private final class ViewProbeActor : TUICommands {
        private ActorRef self_;

        void onSpawn(ActorRef self) @safe {
            self_ = self;
        }

        override CommandResult selectView(SelectView selection, WeakAddress acknowledgments) {
            if (selection.agentId.length == 0 || selection.attachmentEpoch == 0)
                return CommandResult(selection.requestId.idup, CommandResultKind.rejected,
                        "selection requires an agent and an epoch".idup);
            return CommandResult(selection.requestId.idup, CommandResultKind.succeeded);
        }

        override void snapshotOffer(AgentViewSnapshot snapshot) {
        }

        override SnapshotAck snapshotOfferRequest(AgentViewSnapshot snapshot) {
            return SnapshotAck.init;
        }

        override void lifecycleControl(LifecycleControl control) {
        }

        override ReadyAck lifecycleControlRequest(LifecycleControl control) {
            return ReadyAck.init;
        }

        override void viewDelta(AgentViewDelta delta) {
        }

        override void uiMsg(UiRuntimeStatus m) {
        }

        override void uiMsg(UiSessionList m) {
        }

        override void uiMsg(UiLogFile m) {
        }

        override void uiMsg(UiDropReport m) {
        }

        override void uiMsg(UiBlockUpsert m) {
        }

        override void uiAgentBusy() {
        }

        override void uiAgentReady() {
        }

        override void uiTerminate() {
        }
    }

    private final class ProbeAckScheduler : ViewAckScheduler {
        override void schedule(string operationId, string snapshotId, Duration delay) {
        }

        override void cancel(string operationId) {
        }
    }

    @("the initial actor view gates input until the complete snapshot is acknowledged")
    unittest {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto agent = scopedActor;
        auto tuiActor = sys.spawn!ViewProbeActor();
        auto requesting = ActorShell(makeAddress());

        AttachView[] attachRequests;
        DetachView[] detachRequests;
        AttachmentUnavailable[] unavailable;
        auto view = new HostView(Channel!TUICommands(tuiActor, &requesting), (AttachView command) {
            attachRequests ~= command;
        }, (DetachView command) { detachRequests ~= command; },
                new ProbeAckScheduler, (AttachmentUnavailable outcome) {
            unavailable ~= outcome;
        });

        auto actor = new AppAgentActor(UserConfig.init,
                UserConfig.AgentChatConfig.init, null, WeakAddress.init);
        auto sink = new TuiRecordingSink;
        actor.app.uiMsg = new UiMessenger(sink);
        actor.setInitialViewPreparation((WeakAddress target) => view);

        actor.startInitialAgentView(agent.address());
        assert(!actor.acceptsActorInput(), "input stays closed before the snapshot ack");
        assert(sink.calls.length != 0, "the shell reports the pending view as busy");

        // The selection request/reply runs through the requesting shell.
        const selectionDeadline = Clock.currTime + 5.dur!"seconds";
        while (attachRequests.length == 0 && Clock.currTime < selectionDeadline) {
            requesting.process(Clock.currTime);
            Thread.sleep(1.dur!"msecs");
        }
        assert(attachRequests.length == 1, "the shell selected and attached the fresh view");
        assert(attachRequests[0].agentId == "main" && attachRequests[0].attachmentEpoch == 1);
        assert(!attachRequests[0].destination.empty);

        actor.commandResult(CommandResult(attachRequests[0].requestId,
                CommandResultKind.succeeded));
        assert(actor.acceptsActorInput(), "the acknowledged complete snapshot opens input");

        AttachmentUnavailable lost;
        lost.agentId = "main";
        lost.attachmentEpoch = 1;
        actor.attachmentUnavailable(lost);
        assert(!actor.acceptsActorInput(), "a lost view closes the typed command gate again");
        assert(detachRequests.length == 0, "the failing view was not replaced");
    }

    /// Issues one shell request with a fresh requesting shell (a shell reused
    /// across requests does not reliably resolve a second reply) and retries
    /// until the predicate accepts the answer.
    private bool awaitFresh(R)(bool delegate(R) accept,
            scope void delegate(ActorShell* requesting, void delegate(R) deliver) call, out R value) {
        foreach (attempt; 0 .. 30) {
            auto requesting = ActorShell(makeAddress());
            bool got;
            R result;
            call(&requesting, (R delivered) { result = delivered; got = true; });
            const deadline = Clock.currTime + 2.dur!"seconds";
            while (!got && Clock.currTime < deadline) {
                requesting.process(Clock.currTime);
                Thread.sleep(1.dur!"msecs");
            }
            if (got && accept(result)) {
                value = result;
                return true;
            }
        }
        return false;
    }

    private final class ProbeMainStopPort : DependentStopPort {
        void requestStop(string shutdownId) {
        }
    }

    private CompositionServices makeProbeServices() {
        auto services = new CompositionServices(LlmConfig.init, (config,
                secondary) => null, BackendAdapters.init);
        // The probe registers the main owner like the production shell, so the
        // supervisor's owner-closure accounting is complete.
        services.dependents.register(mainAgentDependentId, new ProbeMainStopPort);
        return services;
    }

    @("an installed transport is adopted and agentStopped is adopted")
    unittest {
        // beginTestShutdown interrupts the agent, which sets the process-global
        // stop flag: serialize against the other tests that use it and leave it
        // clear for them.
        lockGlobalStopTest();
        scope (exit)
            unlockGlobalStopTest();
        clearStopAgent();
        scope (exit)
            clearStopAgent();

        auto sys = makeSystem();
        scope (exit)
            sys.shutdown();
        auto root = scopedActor;
        auto first = scopedActor;

        System* noSystem;
        auto shell = sys.spawn!AppAgentActor(UserConfig.init,
                UserConfig.AgentChatConfig.init, noSystem, root.address());

        bool firstInstalled;
        assert(awaitFresh!bool((bool installed) => installed,
                (ActorShell* requesting, void delegate(bool) deliver) {
                Channel!AppAgentActor(shell, requesting, Clock.currTime + 2.dur!"seconds").probeInstallTransport(
                first.address()).then(deliver);
            }, firstInstalled), "the first transport was installed");

        AgentTelemetrySnapshot telemetry;
        telemetry.agentId = "first";
        telemetry.terminals = 5;
        dynSend(shell, "agentTelemetry", telemetry);
        OperationalSnapshot adoptedSnapshot;
        assert(awaitFresh!OperationalSnapshot((OperationalSnapshot value) => value.hasAgentSnapshot
                && value.agent.terminals == 5, (ActorShell* requesting,
                void delegate(OperationalSnapshot) deliver) {
                Channel!AppAgentActor(shell, requesting, Clock.currTime + 2.dur!"seconds").operationalSnapshot()
                .then(deliver);
            }, adoptedSnapshot), "the first incarnation's telemetry was adopted");

        auto services = makeProbeServices();
        string shutdownId;
        assert(awaitFresh!string((string value) => value.length != 0,
                (ActorShell* requesting, void delegate(string) deliver) {
                Channel!AppAgentActor(shell, requesting, Clock.currTime + 2.dur!"seconds").beginTestShutdown(services,
                "probe").then(deliver);
            }, shutdownId), "the shell started a shutdown for the stopped probe");

        AgentStopped stopped;
        stopped.shutdownId = shutdownId;
        dynSend(shell, "agentStopped", stopped);
        bool adopted;
        assert(awaitFresh!bool((bool value) => value, (ActorShell* requesting,
                void delegate(bool) deliver) {
                Channel!AppAgentActor(shell, requesting, Clock.currTime + 2.dur!"seconds").testAgentStoppedAdopted()
                .then(deliver);
            }, adopted), "the shell adopted the execution owner's AgentStopped");
    }

    @("a dead main agent is terminal: one unavailable shutdown and no replacement")
    unittest {
        // Serialize this shutdown window against the other tests that use the
        // process-global stop flag, and leave the flag clear for them.
        lockGlobalStopTest();
        scope (exit)
            unlockGlobalStopTest();
        clearStopAgent();
        scope (exit)
            clearStopAgent();

        auto pool = new TaskPool(runtimePoolSize);
        pool.isDaemon = true;
        auto sys = makeSystem(pool);
        scope (exit) {
            sys.shutdown();
            pool.finish(true);
        }
        auto supervisor = scopedActor;

        // Setup is skipped so the fixture needs no composed runtime; the shell
        // still receives the live system the production entry passes it.
        auto shell = sys.spawn!AppAgentActor(UserConfig.init,
                UserConfig.AgentChatConfig.init, &sys, supervisor.address());
        dynSend(shell, "setSkipStartSetupForTest");
        dynSend(shell, "start");

        auto agent = sys.spawn!EntryProbeAgent(shell.weakRef, AgentTelemetrySnapshot.init);
        bool installed;
        assert(awaitFresh!bool((bool value) => value, (ActorShell* requesting,
                void delegate(bool) deliver) {
                Channel!AppAgentActor(shell, requesting, Clock.currTime + 5.dur!"seconds").probeInstallTransport(
                agent.weakRef).then(deliver);
            }, installed), "the shell adopted the transport it is about to lose");

        sendExit(agent.weakRef, ExitReason.kill);

        AgentDone done;
        assert(supervisor.receiveTimeout(5.dur!"seconds", (AgentDone value) {
                done = value;
            }), "a dead main agent must stop the shell, not be replaced");
        assert(done.code == 1, "an unexpected agent death is a failure exit");
        assert(done.shutdown.cleanup == ShutdownCleanupKind.unconfirmed,
                "the dead agent's closure is reported as unconfirmed");
        assert(!done.shutdown.agentStopped, "no AgentStopped can arrive from a dead agent");
        bool namesDeath;
        foreach (error; done.shutdown.errors)
            namesDeath = namesDeath || error.canFind("main agent terminated unexpectedly");
        assert(namesDeath,
                "the shutdown result records the death as the shell's agent-unavailable reason");

        assert(!supervisor.receiveTimeout(300.dur!"msecs", (AgentDone second) {
                assert(false, "the shell must report the death once");
            }), "the death produces exactly one shutdown event");
    }

    @("an agent's last typed failure survives its death and names the shutdown reason")
    unittest {
        // One worker makes the ordering deterministic: the probe publishes the
        // typed failure and dies inside one tick, so the shell's next tick sees
        // the Down (a system message) ahead of the queued publication.
        auto pool = new TaskPool(1);
        pool.isDaemon = true;
        auto sys = makeSystem(pool);
        scope (exit) {
            sys.shutdown();
            pool.finish(true);
        }
        auto supervisor = scopedActor;

        auto shell = sys.spawn!AppAgentActor(UserConfig.init,
                UserConfig.AgentChatConfig.init, &sys, supervisor.address());
        dynSend(shell, "setSkipStartSetupForTest");
        dynSend(shell, "start");

        auto agent = sys.spawn!FailingBootstrapAgent(shell.weakRef);
        bool installed;
        assert(awaitFresh!bool((bool value) => value, (ActorShell* requesting,
                void delegate(bool) deliver) {
                Channel!AppAgentActor(shell, requesting, Clock.currTime + 5.dur!"seconds").probeInstallTransport(
                agent.weakRef).then(deliver);
            }, installed), "the shell adopted the failing agent's transport");

        // Serialize this shutdown window against the other tests that use the
        // process-global stop flag (see the sibling scenario), and leave it clear.
        lockGlobalStopTest();
        scope (exit)
            unlockGlobalStopTest();
        clearStopAgent();
        scope (exit)
            clearStopAgent();

        dynSend(agent, "failBootstrap", "injected bootstrap failure");

        AgentDone done;
        assert(supervisor.receiveTimeout(5.dur!"seconds", (AgentDone value) {
                done = value;
            }), "a dead main agent must stop the shell, not be replaced");

        bool namesBootstrap;
        bool namesGenericDeath;
        foreach (error; done.shutdown.errors) {
            namesBootstrap = namesBootstrap || error.canFind("injected bootstrap failure");
            namesGenericDeath = namesGenericDeath || error.canFind("terminated unexpectedly");
        }
        assert(namesBootstrap,
                "the agent's queued typed failure must survive the death: " ~ join(
                    done.shutdown.errors, " | "));
        assert(!namesGenericDeath,
                "the reason-less Down must not replace the agent's own failure: " ~ join(
                    done.shutdown.errors, " | "));
    }
}
