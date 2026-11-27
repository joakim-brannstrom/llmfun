/// Recovery policy, actual monitor death, and fresh-owner resource tests.
module llm.app_agent.recovery_tests;

version (unittest) {
    import core.atomic : atomicFetchAdd, atomicLoad, atomicStore;
    import core.time : Duration, dur;
    import std.algorithm : all, any, canFind, count;
    import std.conv : to;
    import std.parallelism : TaskPool;

    import llm.agent : Agent, ProcessResult;
    import llm.agent.actor : AgentBootstrap, AgentBootstrapFailed, AgentBootstrapReady,
        AgentLocalResources, AgentResourceFactory, StandardAgentLocalResources;
    import llm.agent.production_resources : StandardAgentResourceFactory, cloneLlmConfig;
    import llm.agent.protocol;
    import llm.agent.telemetry : AgentRestartReason, AgentTelemetrySnapshot;
    import llm.agent.session_port : AgentSessionDescriptor, SessionMetaSnapshot;
    import llm.app_agent : AppAgentActor;
    import llm.app_agent.host_view : HostView, HostViewStatus;
    import llm.app_agent.ui : TuiRecordingSink;
    import llm.app_agent.recovery_supervisor;
    import llm.app_agent.pipeline_invocation : ActorPipelineControlPort,
        PipelineInvocationResult, StandardPipelineInvocationFactory;
    import llm.pipeline : PipelineResult;
    import llm.types : IStreamCallback;
    import my.filter : ReFilter;
    import llm.composition_services : BackendAdapters, CompositionServices, mainAgentDependentId;
    import llm.config : LlmConfig, RagDatabaseConfig;
    import llm.metric.monitor : MetricMonitor;
    import llm.rag.access : DependentStopPort, OwnedRagAccess, RagAccess, RagAccessFactory;
    import llm.rag.rag : RAG;
    import llm.rag.dialogue_worker : CompletionGate;
    import llm.session.store : SessionStore;
    import llm.session.types : Sha256;
    import llm.skill : SkillManager, makeSkillManager;
    import llm.test_util : TestEmbedder, testArea;
    import llm.tui : PipelineLaneCommands, TUICommands;
    import llm.tui.view_receiver : ViewAcknowledgments, ViewProjectionTarget;
    import llm.ui.types : UiBlockData, UiBlockUpsert, UiDropReport, UiInitHistory,
        UiLogFile, UiPipelineAgentStart, UiPipelineStreamChatMessage,
        UiPipelineStreamDone, UiPipelineToolCall, UiPipelineToolResult,
        UiRuntimeStatus, UiSessionList, UiTurnData, UiTurnRemove, UiTurnUpsert;
    import llmfun_tui : TuiTurnState_Done;
    import my.actor;
    import my.actor.common : SystemError;
    import my.path : AbsolutePath, Path;

    private SessionMetaSnapshot recoverySession(string id = "session-one") {
        SessionMetaSnapshot snapshot;
        snapshot.descriptor.sessionId = id.idup;
        snapshot.descriptor.absolutePath = ("/" ~ id ~ ".json").idup;
        snapshot.title = "Acknowledged session";
        return snapshot;
    }

    private CompositionServices recoveryServices() {
        return new CompositionServices(LlmConfig.init, (config, secondary) => null);
    }

    private DownMsg recoveryDeath(WeakAddress source, SystemError reason = SystemError.runtimeError) {
        return DownMsg(source, reason);
    }

    private final class RecordingRecoveryHost : RecoveryHost {
        AgentSessionDescriptor acknowledged;
        string[] events;
        RecoveryIncident[] incidents;
        RecoveryReplacement[] installs;
        RecoveryReady[] prepared;
        RecoveryReady[] unlocked;
        RecoveryFailure[] failures;
        bool failPrepare;
        bool failUnlock;
        LlmConfig bootstrapConfig;

        this() {
            acknowledged = recoverySession().descriptor;
        }

        override AgentBootstrap acknowledgedRecoveryBootstrap(string newAgentId) {
            import llm.agent.production_resources : cloneLlmConfig;

            AgentBootstrap bootstrap;
            bootstrap.agentId = newAgentId.idup;
            bootstrap.initialSession = acknowledged;
            bootstrap.config = cloneLlmConfig(bootstrapConfig);
            return bootstrap;
        }

        override void recoveryWorkLost(RecoveryIncident incident) {
            events ~= "workLost";
            incidents ~= incident;
        }

        override void recoveryPipelineStop(RecoveryIncident incident) {
            events ~= "pipelineStop";
        }

        override void recoveryDisplayInvalidated(RecoveryIncident incident) {
            events ~= "displayInvalidated";
        }

        override void recoveryOwnerUnconfirmed(RecoveryIncident incident) {
            events ~= "ownerUnconfirmed";
        }

        override void recoveryUnavailable(RecoveryIncident incident) {
            events ~= "unavailable";
        }

        override void recoveryInstall(RecoveryReplacement replacement) {
            events ~= "install";
            installs ~= replacement;
        }

        override void recoveryPrepareView(RecoveryReady ready) {
            events ~= "prepareView";
            prepared ~= ready;
            if (failPrepare)
                throw new Exception("injected view preparation failure");
        }

        override void recoveryUnlock(RecoveryReady ready) {
            if (failUnlock)
                throw new Exception("injected unlock failure");
            events ~= "unlock";
            unlocked ~= ready;
        }

        override void recoveryViewLost(AttachmentUnavailable outcome) {
            events ~= "currentViewLost";
        }

        override void recoveryAbort(RecoveryFailure failure) {
            events ~= "abort";
            failures ~= failure;
        }
    }

    private final class StubRecoveryFactory : RecoveryReplacementFactory {
        WeakAddress next;
        RecoveryReplacementRequest[] requests;
        bool failSpawn;

        override RecoveryReplacement spawn(RecoveryReplacementRequest request) {
            requests ~= request;
            if (failSpawn)
                throw new Exception("injected spawn failure");
            return RecoveryReplacement(next);
        }
    }

    @("one unexpected death replaces once without replay and requires the fresh snapshot")
    unittest {
        auto primary = scopedActor;
        auto replacement = scopedActor;
        auto host = new RecordingRecoveryHost;
        auto factory = new StubRecoveryFactory;
        factory.next = replacement.address();
        auto services = recoveryServices();
        auto supervisor = new RecoverySupervisor(services, factory, host);
        supervisor.watchPrimary("main", primary.address());

        assert(supervisor.onDown(
                recoveryDeath(primary.address())) == RecoveryAction.replacementStarted);
        assert(factory.requests.length == 1);
        assert(factory.requests[0].services is services);
        assert(factory.requests[0].attempt == 1);
        assert(factory.requests[0].previousSource == primary.address());
        assert(factory.requests[0].bootstrap.agentId.length > 0);
        assert(factory.requests[0].bootstrap.agentId != "main");
        assert(factory.requests[0].bootstrap.initialSession.sessionId == "session-one");
        assert(host.installs.length == 1);
        assert(host.events == [
            "workLost", "pipelineStop", "displayInvalidated",
            "ownerUnconfirmed", "unavailable", "install"
        ]);
        assert(supervisor.status.inputBlocked && supervisor.status.awaitingBootstrap);
        assert(host.prepared.length == 0 && host.unlocked.length == 0);

        auto stale = AgentBootstrapReady("main", AgentLifecycleState.waiting,
                recoverySession("stale-session"), null);
        assert(!supervisor.replacementReady(stale));
        assert(!supervisor.replacementFailed(AgentBootstrapFailed("main",
                AgentLifecycleState.stopped, "late old bootstrap")));
        auto currentId = supervisor.status.agentId;
        auto ready = AgentBootstrapReady(currentId,
                AgentLifecycleState.waiting, recoverySession(), null);
        assert(supervisor.replacementReady(ready));
        assert(supervisor.status.awaitingView && supervisor.status.inputBlocked);
        assert(host.prepared.length == 1 && host.unlocked.length == 0);
        const epoch = supervisor.status.attachmentEpoch;
        assert(epoch != 0);
        assert(!supervisor.acceptRecoveredSnapshot("main", epoch));
        assert(!supervisor.acceptRecoveredSnapshot(currentId, epoch + 1));
        assert(supervisor.status.inputBlocked && host.unlocked.length == 0);
        assert(supervisor.acceptRecoveredSnapshot(currentId, epoch));
        assert(!supervisor.status.inputBlocked && supervisor.status.viewAccepted);
        assert(host.unlocked.length == 1);
        assert(!supervisor.acceptRecoveredSnapshot(currentId, epoch));

        assert(supervisor.onDown(
                recoveryDeath(replacement.address())) == RecoveryAction.terminalFailure);
        assert(factory.requests.length == 1, "a second primary death replayed recovery");
        assert(host.failures.length == 1 && host.failures[0].repeatedDeath);
        assert(host.failures[0].error.canFind("unconfirmed"));
        assert(supervisor.status.inputBlocked);
    }

    @("only the accepted agent and epoch close work after view loss")
    unittest {
        auto primary = scopedActor;
        auto replacement = scopedActor;
        auto host = new RecordingRecoveryHost;
        auto factory = new StubRecoveryFactory;
        factory.next = replacement.address();
        auto supervisor = new RecoverySupervisor(recoveryServices(), factory, host);
        supervisor.watchPrimary("main", primary.address());
        assert(supervisor.onDown(
                recoveryDeath(primary.address())) == RecoveryAction.replacementStarted);
        const current = supervisor.status;
        assert(supervisor.replacementReady(AgentBootstrapReady(current.agentId,
                AgentLifecycleState.waiting, recoverySession(), null)));
        assert(supervisor.acceptRecoveredSnapshot(current.agentId, current.attachmentEpoch));

        AttachmentUnavailable outcome;
        outcome.agentId = current.agentId;
        outcome.attachmentEpoch = current.attachmentEpoch;
        outcome.error = "current view failed";
        auto stale = outcome;
        stale.agentId = "stale";
        assert(!supervisor.currentViewLost(stale));
        stale = outcome;
        stale.attachmentEpoch++;
        assert(!supervisor.currentViewLost(stale));
        assert(!supervisor.status.inputBlocked);
        assert(supervisor.currentViewLost(outcome));
        assert(supervisor.status.inputBlocked && !supervisor.status.viewAccepted);
        assert(host.events.canFind("currentViewLost"));
        assert(factory.requests.length == 1 && host.failures.length == 0);
        assert(!supervisor.currentViewLost(outcome));
        assert(host.events.count!(event => event == "currentViewLost") == 1);
    }

    @("failed replacement bootstrap and rejected or failed view stay blocked without another spawn")
    unittest {
        auto primary = scopedActor;
        auto replacement = scopedActor;
        auto host = new RecordingRecoveryHost;
        auto factory = new StubRecoveryFactory;
        factory.failSpawn = true;
        auto supervisor = new RecoverySupervisor(recoveryServices(), factory, host);
        supervisor.watchPrimary("main", primary.address());
        assert(supervisor.onDown(recoveryDeath(primary.address())) == RecoveryAction
                .terminalFailure);
        assert(factory.requests.length == 1);
        assert(host.failures.length == 1 && host.failures[0].bootstrapFailed);
        assert(host.failures[0].error.canFind("injected spawn failure"));
        assert(supervisor.status.inputBlocked);

        host = new RecordingRecoveryHost;
        host.failPrepare = true;
        factory = new StubRecoveryFactory;
        factory.next = replacement.address();
        supervisor = new RecoverySupervisor(recoveryServices(), factory, host);
        supervisor.watchPrimary("main", primary.address());
        assert(supervisor.onDown(
                recoveryDeath(primary.address())) == RecoveryAction.replacementStarted);
        const id = supervisor.status.agentId;
        assert(supervisor.replacementReady(AgentBootstrapReady(id,
                AgentLifecycleState.waiting, recoverySession(), null)));
        assert(factory.requests.length == 1 && host.failures.length == 1);
        assert(host.failures[0].error.canFind("injected view preparation failure"));
        assert(supervisor.status.inputBlocked && !supervisor.status.awaitingView);
        assert(host.unlocked.length == 0);
    }

    @("null and throwing replacement pipeline preparation fail visibly without another attempt")
    @system unittest {
        import llm.app_agent.production_recovery : ProductionRecoveryReplacementFactory;

        auto area = testArea("recovery_pipeline_preparation");
        scope (exit)
            area.cleanup();
        auto config = LlmConfig.init;
        config.ragPrimary = RagDatabaseConfig((area.workArea ~ "pipeline-preparation.sqlite3")
                .AbsolutePath, "pipeline preparation owner");
        auto services = new CompositionServices(config, (root, secondary) {
            return new OwnedRagAccess(new RAG(new TestEmbedder, root.ragPrimary, null));
        });
        services.preparePersistentSchema();
        auto pool = new TaskPool(2);
        pool.isDaemon = true;
        auto sys = makeSystem(pool);
        bool finished;
        scope (exit) {
            if (!finished) {
                sys.shutdown();
                pool.finish(true);
            }
        }
        auto primary = scopedActor;
        auto modelFault = new ControlledModelFailure;
        auto resources = new ControlledResumeResourceFactory(services.ragFactory(), modelFault);
        foreach (mode; 0 .. 2) {
            size_t preparations;
            ActorPipelineControlPort prepare() {
                ++preparations;
                if (mode == 1)
                    throw new Exception("injected pipeline preparation failure");
                return null;
            }

            auto factory = new ProductionRecoveryReplacementFactory(&sys,
                    WeakAddress.init, services.ragFactory(), &prepare, null, null, resources);
            auto host = new RecordingRecoveryHost;
            auto supervisor = new RecoverySupervisor(services, factory, host);
            supervisor.watchPrimary("main", primary.address());
            assert(supervisor.onDown(
                    recoveryDeath(primary.address())) == RecoveryAction.terminalFailure);
            assert(preparations == 1);
            assert(host.failures.length == 1);
            assert(host.failures[0].error.canFind(mode == 0
                    ? "no control port" : "injected pipeline preparation failure"));
            assert(supervisor.status.inputBlocked && host.events[$ - 1] == "abort",
                    "a failed preparation must irrevocably block the replacement attempt");
            // The real Root's recoveryAbort enters exit; model that latch before the duplicate Down.
            supervisor.beginExit();
            assert(supervisor.onDown(recoveryDeath(primary.address())) == RecoveryAction.consumed);
            assert(preparations == 1 && host.failures.length == 1);
            assert(modelFault.reachedConstruction() == 0);
        }
        sys.shutdown();
        pool.finish(true);
        finished = true;
    }

    @("recovery unlock publication failure consumes the attempt and invokes terminal cleanup once")
    unittest {
        auto primary = scopedActor;
        auto replacement = scopedActor;
        auto host = new RecordingRecoveryHost;
        host.failUnlock = true;
        auto factory = new StubRecoveryFactory;
        factory.next = replacement.address();
        auto supervisor = new RecoverySupervisor(recoveryServices(), factory, host);
        supervisor.watchPrimary("main", primary.address());
        assert(supervisor.onDown(
                recoveryDeath(primary.address())) == RecoveryAction.replacementStarted);
        auto current = supervisor.status;
        assert(supervisor.replacementReady(AgentBootstrapReady(current.agentId,
                AgentLifecycleState.waiting, recoverySession(), null)));
        assert(!supervisor.acceptRecoveredSnapshot(current.agentId, current.attachmentEpoch));
        assert(factory.requests.length == 1);
        assert(host.failures.length == 1 && host.events.canFind("abort"));
        assert(host.failures[0].error.canFind("injected unlock failure"));
        assert(supervisor.status.inputBlocked && !supervisor.status.awaitingView);
        assert(!supervisor.acceptRecoveredSnapshot(current.agentId, current.attachmentEpoch));
        assert(host.failures.length == 1);
    }

    @("abort with a failing UI still requests the nonzero terminal transition")
    unittest {
        import llm.app_agent : AppAgentActor;
        import llm.app_agent.ui : TuiRecordingSink, UiMessenger;
        import llm.app_config : UserConfig;

        final class ThrowingNoticeSink : TuiRecordingSink {
            override void blockUpsert(UiBlockData block) {
                throw new Exception("injected UI failure");
            }
        }

        final class AbortApp : AppAgentActor {
            int[] exitRequests;

            this() {
                super(UserConfig.init, UserConfig.AgentChatConfig.init, null, WeakAddress.init);
            }

            override void startExit(int code, ExitReason reason) {
                exitRequests ~= code;
            }
        }

        auto app = new AbortApp;
        app.app.uiMsg = new UiMessenger(new ThrowingNoticeSink);
        assert(app.operationalSnapshot().restarts == 0);
        app.recoveryAbort(RecoveryFailure("primary-recovery", WeakAddress.init,
                "injected no-replacement abort", false, false, 0));
        assert(app.operationalSnapshot().restarts == 0,
                "an abort without a started replacement is not a restart");
        app.recoveryAbort(RecoveryFailure("primary-recovery", WeakAddress.init,
                "injected terminal failure", false, true, 1));
        assert(app.operationalSnapshot().restarts == 1);
        assert(app.operationalSnapshot().lastRestartReason == AgentRestartReason.replacementFailure,
                "a started replacement that failed keeps its own reason");
        assert(app.exitRequests == [1, 1]);
        AgentTelemetrySnapshot agentTelemetry;
        agentTelemetry.agentId = "primary-recovery";
        agentTelemetry.terminals = 4;
        app.agentTelemetry(agentTelemetry);
        assert(app.operationalSnapshot().hasAgentSnapshot);
        assert(app.operationalSnapshot().agent.terminals == 4);
    }

    @(
            "AppAgentActor loss settles command and session operations without deleting or replaying them")
    unittest {
        import llm.app_agent : AgentApp, AppAgentActor;
        import llm.app_agent.actor_command_client : ActorCommandCallbacks,
            ActorCommandClient, RecordingAgentRequestPort;
        import llm.app_agent.actor_session_host;
        import llm.app_agent.ui : TuiRecordingSink, UiMessenger;
        import llm.app_config : UserConfig;
        import llm.session.store : SessionStore;
        import llm.session.types : SessionId;

        auto area = testArea("recovery_host_work_lost");
        scope (exit)
            area.cleanup();
        auto agent = scopedActor;
        auto actor = new AppAgentActor(UserConfig.init,
                UserConfig.AgentChatConfig.init, null, WeakAddress.init);
        auto sink = new TuiRecordingSink;
        actor.app.uiMsg = new UiMessenger(sink);
        actor.app.llmConf.dataDir = area.workArea;
        actor.app.llmConf.chatDir = area.workArea;
        actor.app.sessionStore = new SessionStore(area.workArea.value);
        CommandResult[] lost;
        TurnTerminal[] terminals;
        ActorCommandCallbacks callbacks;
        callbacks.lostOperation = (CommandResult result) { lost ~= result; };
        callbacks.terminal = (TurnTerminal terminal) { terminals ~= terminal; };
        auto commands = new ActorCommandClient(new RecordingAgentRequestPort,
                WeakAddress.init, callbacks, "loss-facade");
        actor.app.installActorCommandClient(commands);
        auto sessions = new ActorSessionHost(new ActorAgentSessionRequestPort(agent.address()),
                new SessionStore(area.workArea.value));
        actor.app.installActorSessionHost(sessions);
        sessions.initialize(recoverySession(), AgentLifecycleState.waiting);
        commands.callbacks.terminal = (TurnTerminal terminal) {
            terminals ~= terminal;
            sessions.turnTerminal(terminal);
        };
        assert(sessions.renameActive("unacknowledged title"));
        const run = commands.startTurn("work that was never accepted");
        auto acceptedRun = run ~ "-run";
        commands.commandResult(CommandResult(run, CommandResultKind.accepted));
        const stopRequest = commands.stopTurn();
        commands.clearChat();

        actor.recoveryWorkLost(RecoveryIncident("main", agent.address(), 1,
                false, "injected unexpected death"));
        assert(lost.length == 3);
        assert(lost.any!(entry => entry.requestId == stopRequest));
        assert(lost.all!(entry => entry.kind == CommandResultKind.failed));
        assert(terminals.length == 1);
        assert(terminals[0].runId == acceptedRun);
        assert(terminals[0].execution.kind == ExecutionKind.failed);
        assert(terminals[0].persistence.kind == PersistenceKind.error);
        assert(terminals[0].presentation.kind == PresentationKind.recoveryRequired);
        const status = commands.status();
        assert(status.incarnationAbandoned && status.pendingRequests == 0);
        assert(commands.startTurn("must never be replayed") is null);
        assert(lost.length == 3);
        assert(!sessions.activeOperationPending);
        assert(sessions.hasMetadataCompletion);
        assert(sessions.lastMetadataResult().result.kind == CommandResultKind.failed);
        assert(actor.app.actorCommands_ is null);
        const acceptedCount = terminals.length;
        actor.recoveryWorkLost(RecoveryIncident("main", agent.address(), 1,
                false, "duplicate loss notification"));
        assert(terminals.length == acceptedCount);

        actor = new AppAgentActor(UserConfig.init,
                UserConfig.AgentChatConfig.init, null, WeakAddress.init);
        actor.app.uiMsg = new UiMessenger(sink);
        auto deletionStore = new SessionStore(area.workArea.value);
        auto oldSession = deletionStore.create();
        auto active = recoverySession(oldSession.id.get);
        active.descriptor.absolutePath = deletionStore.filePathFor(oldSession.id).toString();
        sessions = new ActorSessionHost(new ActorAgentSessionRequestPort(agent.address()),
                deletionStore);
        sessions.initialize(active, AgentLifecycleState.waiting);
        assert(sessions.deleteActive(oldSession.id));
        sessions.shutdown();
        assert(!sessions.activeOperationPending);
        assert(sessions.hasDeleteCompletion);
        assert(sessions.lastDeleteResult().outcome == ActiveDeleteOutcome.failed);
        assert(!sessions.lastDeleteResult().oldDeleted);
    }

    @("normal deaths and explicit role failures never create a primary replacement")
    unittest {
        auto primary = scopedActor;
        auto tui = scopedActor;
        foreach (exiting; [false, true]) {
            auto host = new RecordingRecoveryHost;
            auto factory = new StubRecoveryFactory;
            auto supervisor = new RecoverySupervisor(recoveryServices(), factory, host);
            supervisor.watchPrimary("main", primary.address());
            supervisor.watchTui(tui.address());
            if (exiting)
                supervisor.beginExit();
            assert(supervisor.onDown(recoveryDeath(tui.address())) == (exiting
                    ? RecoveryAction.consumed : RecoveryAction.tuiFailure));
            assert(supervisor.onDown(recoveryDeath(primary.address(), SystemError.none)) == (exiting
                    ? RecoveryAction.consumed : RecoveryAction.terminalFailure));
            if (!exiting) {
                assert(host.failures.length == 1);
                assert(host.failures[0].error.canFind("no replacement"));
                assert(host.incidents.length == 1);
            }
            supervisor.watchWorker(tui.address());
            assert(supervisor.onDown(recoveryDeath(tui.address())) == (exiting
                    ? RecoveryAction.consumed : RecoveryAction.workerFailure));
            assert(factory.requests.length == 0);
        }
    }

    @(
            "AppAgentActor routes a consumed normal death without restart and failed replacement through shutdown")
    unittest {
        import llm.app_agent : AppAgentActor;
        import llm.app_agent.actor_command_client : ActorCommandCallbacks,
            ActorCommandClient, RecordingAgentRequestPort;
        import llm.app_agent.shutdown_supervisor : ShutdownResult;
        import llm.app_config : UserConfig;

        final class RecoveryApp : AppAgentActor {
            ShutdownResult result;
            size_t completions;
            int[] exitRequests;

            this() {
                super(UserConfig.init, UserConfig.AgentChatConfig.init, null, WeakAddress.init);
            }

            override void startExit(int code, ExitReason reason) {
                exitRequests ~= code;
                super.startExit(code, reason);
            }

            override void writeFinalState(string shutdownId) {
            }

            override void complete(ShutdownResult completed) {
                result = completed;
                ++completions;
            }
        }

        auto primary = scopedActor;
        auto actor = new RecoveryApp;
        actor.app.installActorCommandClient(new ActorCommandClient(new RecordingAgentRequestPort,
                WeakAddress.init, ActorCommandCallbacks.init, "normal-recovery-down"));
        auto normalFactory = new StubRecoveryFactory;
        auto normal = actor.prepareTestRecoverySupervisor(recoveryServices(), normalFactory);
        normal.watchPrimary("main", primary.address());
        actor.onDownMessage(recoveryDeath(primary.address(), SystemError.none));
        assert(actor.exitRequests == [1]);
        assert(normalFactory.requests.length == 0);
        assert(actor.operationalSnapshot().restarts == 0,
                "a normal exit without a replacement attempt is not a restart");
        normal.beginExit();
        actor.onDownMessage(recoveryDeath(primary.address()));
        assert(normalFactory.requests.length == 0);

        actor = new RecoveryApp;
        actor.app.installActorCommandClient(new ActorCommandClient(new RecordingAgentRequestPort,
                WeakAddress.init, ActorCommandCallbacks.init, "failed-recovery-down"));
        actor.app.actorInitialSession_ = recoverySession().descriptor;
        auto failingFactory = new StubRecoveryFactory;
        failingFactory.failSpawn = true;
        auto failed = actor.prepareTestRecoverySupervisor(recoveryServices(), failingFactory);
        failed.watchPrimary("main", primary.address());
        actor.onDownMessage(recoveryDeath(primary.address()));
        assert(failingFactory.requests.length == 1);
        assert(actor.exitRequests == [1]);
        assert(actor.operationalSnapshot().restarts == 1,
                "a failed replacement counts once, not once per trailing status read");
        assert(actor.operationalSnapshot().lastRestartReason == AgentRestartReason.replacementFailure,
                "the trailing status read must not overwrite the failure reason");
        assert(failed.status.exiting && failed.status.inputBlocked);
    }

    @("Root transfers only a validated stable terminal and invalidates a later submitted run")
    unittest {
        import std.json : JSONValue;

        import llm.app_agent : AppAgentActor;
        import llm.app_agent.actor_command_client : ActorCommandCallbacks,
            ActorCommandClient, RecordingAgentRequestPort;
        import llm.app_agent.actor_session_host : ActorAgentSessionRequestPort, ActorSessionHost;
        import llm.app_config : UserConfig;
        import llm.session.store : SessionStore;

        auto area = testArea("recovery_stable_resume_boundary");
        scope (exit)
            area.cleanup();
        auto transport = scopedActor;
        SessionMetaSnapshot stable = recoverySession();
        stable.documentRevision = Sha256(
                "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef");
        stable.extra = JSONValue(["nested": JSONValue(["value": JSONValue(4)])]);

        AppAgentActor makeRoot(ref ActorCommandClient commands, string prefix,
                PresentationKind presentation = PresentationKind.success) {
            auto actor = new AppAgentActor(UserConfig.init,
                    UserConfig.AgentChatConfig.init, null, WeakAddress.init);
            actor.app.sessionStore = new SessionStore(area.workArea.value);
            commands = new ActorCommandClient(new RecordingAgentRequestPort,
                    WeakAddress.init, ActorCommandCallbacks.init, prefix);
            actor.app.installActorCommandClient(commands);
            actor.app.installActorSessionHost(new ActorSessionHost(
                    new ActorAgentSessionRequestPort(transport.address()), actor.app.sessionStore));
            actor.agentBootstrapReady(AgentBootstrapReady("main",
                    AgentLifecycleState.waiting, stable, null));
            const request = commands.startTurn("unfinished committed prefix");
            actor.commandResult(CommandResult(request, CommandResultKind.accepted));
            TurnTerminal terminal;
            terminal.runId = request ~ "-run";
            terminal.terminalId = request ~ "-terminal";
            terminal.session = stable;
            terminal.presentation.kind = presentation;
            terminal.resumeAllowed = true;
            actor.turnTerminal(terminal);
            return actor;
        }

        ActorCommandClient commands;
        auto actor = makeRoot(commands, "stable-resume-accepted");
        actor.recoveryWorkLost(RecoveryIncident("main", transport.address(), 1,
                false, "injected abnormal death"));
        auto bootstrap = actor.acknowledgedRecoveryBootstrap("main-recovery-1");
        assert(bootstrap.stableResume.resumeAllowed);
        assert(bootstrap.stableResume.session.documentRevision == stable.documentRevision);
        assert(bootstrap.stableResume.session.extra["nested"]["value"].integer == 4);
        stable.extra["nested"]["value"] = JSONValue(7);
        bootstrap.stableResume.session.extra["nested"]["value"] = JSONValue(9);
        auto independent = actor.acknowledgedRecoveryBootstrap("main-recovery-1");
        assert(independent.stableResume.session.extra["nested"]["value"].integer == 4);

        auto originalRevision = stable.documentRevision;
        stable.documentRevision = Sha256(stable.documentRevision.get[1 .. $]);
        assert(independent.stableResume.session.documentRevision == originalRevision);
        stable.documentRevision = originalRevision;

        foreach (presentation; [
            PresentationKind.failure, PresentationKind.recoveryRequired
        ]) {
            ActorCommandClient presentationCommands;
            auto presented = makeRoot(presentationCommands,
                    "stable-resume-presentation", presentation);
            presented.recoveryWorkLost(RecoveryIncident("main",
                    transport.address(), 1, false, "injected abnormal death"));
            assert(presented.acknowledgedRecoveryBootstrap("fresh").stableResume.resumeAllowed);

        }

        ActorCommandClient laterCommands;
        auto laterStart = makeRoot(laterCommands, "stable-resume-later-start");
        laterCommands.startTurn("submitted but never terminally committed");
        laterStart.recoveryWorkLost(RecoveryIncident("main",
                transport.address(), 1, false, "injected abnormal death"));
        assert(!laterStart.acknowledgedRecoveryBootstrap("denied").stableResume.resumeAllowed);
    }

    private struct ResourceReady {
        string agentId;
        string database;
    }

    private struct ResourceClosed {
        string agentId;
    }

    private final class ResourceActor {
        private ActorRef self;
        private CompositionServices services;
        private WeakAddress observer;
        private string agentId;
        private OwnedRagAccess owner;

        this(CompositionServices services, WeakAddress observer, string agentId) {
            this.services = services;
            this.observer = observer;
            this.agentId = agentId.idup;
        }

        void onSpawn(ActorRef self) {
            this.self = self;
            owner = services.ragFactory.open(mainAgentDependentId);
            dynSend(observer, "resourceReady", ResourceReady(agentId.idup,
                    owner.getDatabaseInfo().to!string));
        }

        void die() {
            // Keep fixture shutdown memory-safe without publishing AgentStopped:
            // the supervisor cannot mistake these deaths for a clean terminal barrier.
            if (owner !is null) {
                owner.close();
                owner = null;
            }
            throw new Exception("injected abnormal monitored death");
        }

        void close() {
            if (owner !is null) {
                owner.close();
                owner = null;
            }
            dynSend(observer, "resourceClosed", ResourceClosed(agentId.idup));
            self.forceShutdown();
        }
    }

    private final class MonitorForwarder {
        private WeakAddress destination;

        this(WeakAddress destination) {
            this.destination = destination;
        }

        void onDownMessage(DownMsg message) {
            dynSend(destination, "down", message);
        }
    }

    private final class ResourceReplacementFactory : RecoveryReplacementFactory {
        private System* system;
        private WeakAddress observer;
        RecoveryReplacementRequest[] requests;
        TypedAddress!ResourceActor latest;

        override RecoveryReplacement spawn(RecoveryReplacementRequest request) {
            requests ~= request;
            latest = system.spawn!ResourceActor(request.services, observer,
                    request.bootstrap.agentId);
            return RecoveryReplacement(latest.weakRef);
        }
    }

    private bool receiveRecoveryValue(T)(ref ScopedActor observer, out T value,
            Duration timeout = 10.dur!"seconds") {
        return observer.receiveTimeout(timeout, (T received) { value = received; });
    }

    @("actual monitored death opens one distinct live-root owner and a second real death aborts")
    @system unittest {
        auto area = testArea("recovery_monitored_owner");
        scope (exit)
            area.cleanup();
        auto pool = new TaskPool(3);
        pool.isDaemon = true;
        auto sys = makeSystem(pool);
        bool finished;
        scope (exit) {
            if (!finished) {
                sys.shutdown();
                pool.finish(true);
            }
        }
        auto observer = scopedActor;
        shared size_t openSequence;
        size_t backendInitializations;
        size_t backendFinalizations;
        auto services = new CompositionServices(LlmConfig.init, (config, secondary) {
            const serial = atomicFetchAdd(openSequence, 1) + 1;
            auto path = area.workArea ~ ("recovery-owner-" ~ serial.to!string ~ ".sqlite3");
            return new OwnedRagAccess(new RAG(new TestEmbedder,
                RagDatabaseConfig(path.AbsolutePath, "recovery fresh owner"), null));
        }, BackendAdapters({ ++backendInitializations; }, {
                ++backendFinalizations;
            }));
        services.preparePersistentSchema();
        assert(backendInitializations == 1);

        auto forwarder = sys.spawn!MonitorForwarder(observer.address());
        auto primary = sys.spawn!ResourceActor(services, observer.address(), "main");
        ResourceReady ready;
        assert(receiveRecoveryValue(observer, ready));
        assert(ready.agentId == "main" && ready.database.length > 0);
        auto factory = new ResourceReplacementFactory;
        factory.system = &sys;
        factory.observer = observer.address();
        auto host = new RecordingRecoveryHost;
        auto supervisor = new RecoverySupervisor(services, factory, host, forwarder.weakRef);
        supervisor.watchPrimary("main", primary.weakRef);

        dynSend(primary, "die");
        DownMsg down;
        assert(receiveRecoveryValue(observer, down));
        assert(down.source == primary.weakRef && down.reason != SystemError.none);
        assert(supervisor.onDown(down) == RecoveryAction.replacementStarted);
        assert(receiveRecoveryValue(observer, ready));
        assert(ready.agentId == supervisor.status.agentId && ready.database.length > 0);
        assert(factory.requests.length == 1);
        assert(factory.requests[0].services is services);
        assert(factory.latest.weakRef != primary.weakRef);
        assert(host.incidents.length == 1 && host.incidents[0].reason.canFind("unconfirmed"));
        assert(!services.backendFinalized && backendFinalizations == 0);

        assert(supervisor.replacementReady(AgentBootstrapReady(ready.agentId,
                AgentLifecycleState.waiting, recoverySession(), null)));
        const epoch = supervisor.status.attachmentEpoch;
        assert(!supervisor.acceptRecoveredSnapshot(ready.agentId, epoch + 1));
        assert(supervisor.status.inputBlocked);
        assert(supervisor.acceptRecoveredSnapshot(ready.agentId, epoch));
        assert(!supervisor.status.inputBlocked && factory.requests.length == 1);

        dynSend(factory.latest, "die");
        assert(receiveRecoveryValue(observer, down));
        assert(down.source == factory.latest.weakRef);
        assert(supervisor.onDown(down) == RecoveryAction.terminalFailure);
        assert(factory.requests.length == 1);
        assert(host.failures.length == 1 && host.failures[0].repeatedDeath);
        assert(!services.backendFinalized && backendFinalizations == 0);
        sys.shutdown();
        pool.finish(true);
        finished = true;
    }

    private bool receiveRecoveryBootstrap(ref ScopedActor observer,
            out AgentBootstrapReady ready, out AgentBootstrapFailed failed) {
        bool received;
        const accepted = observer.receiveTimeout(10.dur!"seconds", (AgentBootstrapReady value) {
            ready = value;
            received = true;
        }, (AgentBootstrapFailed value) { failed = value; received = true; });
        return accepted && received;
    }

    private final class ControlledModelFailure {
        private shared size_t target;
        private shared size_t reached;
        private shared size_t presentationTarget;
        private shared int presentationMode;
        private shared size_t doneTarget;

        void crashAtConstruction(size_t ordinal) {
            atomicStore(target, ordinal);
        }

        bool matches(size_t ordinal) @trusted nothrow {
            return ordinal != 0 && atomicLoad(target) == ordinal;
        }

        void record(size_t ordinal) @trusted nothrow {
            atomicStore(reached, ordinal);
        }

        void failPresentationAt(size_t ordinal, PresentationKind kind) {
            atomicStore(presentationTarget, ordinal);
            atomicStore(presentationMode, kind == PresentationKind.failure ? 1 : 2);
        }

        PresentationKind presentationAt(size_t ordinal) @trusted nothrow {
            if (ordinal == 0 || atomicLoad(presentationTarget) != ordinal)
                return PresentationKind.success;
            return atomicLoad(presentationMode) == 1 ? PresentationKind.failure
                : PresentationKind.recoveryRequired;
        }

        void completeAt(size_t ordinal) {
            atomicStore(doneTarget, ordinal);
        }

        bool completedAt(size_t ordinal) @trusted nothrow {
            return ordinal != 0 && atomicLoad(doneTarget) == ordinal;
        }

        size_t reachedConstruction() @trusted {
            return atomicLoad(reached);
        }
    }

    private struct ControlledProcessEntered {
        string agentId;
        size_t ordinal;
    }

    private struct ControlledModelStage {
        string agentId;
        string stage;
    }

    private final class ControlledRunGate {
        private import core.sync.condition : Condition;
        private import core.sync.mutex : Mutex;

        private Mutex mutex;
        private Condition changed;
        private WeakAddress observer;
        private bool released;
        private size_t entered;

        this(WeakAddress observer) {
            this.observer = observer;
            mutex = new Mutex;
            changed = new Condition(mutex);
        }

        void mark(string agentId, string stage) {
            dynSend(observer, "modelStage", ControlledModelStage(agentId.idup, stage.idup));
        }

        void awaitTurn(string agentId) {
            mutex.lock_nothrow();
            scope (exit)
                mutex.unlock_nothrow();
            ++entered;
            dynSend(observer, "processEntered", ControlledProcessEntered(agentId.idup, entered));
            changed.notifyAll();
            while (!released) {
                if (!changed.wait(10.dur!"seconds"))
                    assert(released, "timed out waiting to release the pending model step");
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

    private final class ControlledResumeAgent : Agent {
        private shared size_t* attempts;
        private ControlledRunGate runGate;
        private string controlledAgentId;

        this(string agentId, LlmConfig config, SkillManager skills, MetricMonitor monitor,
                RagAccess rag, shared size_t* attempts, ControlledRunGate runGate = null) {
            super(agentId, config, skills, monitor, rag, config.toolFilter.to());
            this.attempts = attempts;
            this.runGate = runGate;
            controlledAgentId = agentId.idup;
        }

        override ProcessResult process(bool delegate() interrupt) @trusted nothrow {
            try {
                atomicFetchAdd(*attempts, 1);
                if (runGate !is null) {
                    runGate.awaitTurn(controlledAgentId);
                    runGate.mark(controlledAgentId, "process returned");
                }
                return ProcessResult(status: ProcessResult.Status.unknownFailure);
            } catch (Exception e) {
                assert(false, e.msg);
            }
        }
    }

    private final class ControlledModelResources : StandardAgentLocalResources {
        import llm.agent.stats : ModelSelectionSnapshot;

        private ControlledModelFailure fault;
        private ControlledRunGate runGate;
        private string controlledAgentId;
        private size_t construction;

        this(Agent agent, LlmConfig config, RagAccess rag, ControlledModelFailure fault,
                size_t construction, ControlledRunGate runGate = null, string agentId = null) {
            super(agent, config, rag);
            this.fault = fault;
            this.construction = construction;
            this.runGate = runGate;
            this.controlledAgentId = agentId.idup;
        }

        override ModelSelectionSnapshot currentModelSelection(string agentId) {
            if (fault !is null && fault.matches(construction)) {
                fault.record(construction);
                throw new Exception("injected external model metadata failure");
            }
            return super.currentModelSelection(agentId);
        }

        override AgentStats currentStats() {
            if (fault !is null && fault.matches(construction)) {
                fault.record(construction);
                throw new Exception("injected external model stats failure");
            }
            return super.currentStats();
        }

        override void observeResult(ProcessResult result) {
            super.observeResult(result);
            if (runGate !is null)
                runGate.mark(controlledAgentId, "result observed");
            if (fault !is null && fault.presentationAt(construction) == PresentationKind.failure)
                throw new Exception("injected result-observer presentation failure");
        }

        override void closeRunProjection(bool stopped) {
            if (runGate !is null)
                runGate.mark(controlledAgentId, "run projection closing");
            super.closeRunProjection(stopped);
        }

        override void afterRun() {
            if (runGate !is null)
                runGate.mark(controlledAgentId, "afterRun entered");
            super.afterRun();
            if (fault !is null
                    && fault.presentationAt(construction) == PresentationKind.recoveryRequired)
                throw new Exception("injected after-run presentation failure");
        }

        override bool beginShutdownDrain(WeakAddress replyTo, CompletionGate gate) {
            import llm.rag.dialogue_worker : CompletionGate;

            if (runGate !is null)
                runGate.mark(controlledAgentId, "shutdown drain entered");
            return super.beginShutdownDrain(replyTo, gate);
        }

        override void releaseForShutdown() {
            if (runGate !is null)
                runGate.mark(controlledAgentId, "shutdown resources releasing");
            super.releaseForShutdown();
        }

        override bool taskDone() {
            if (fault !is null && fault.completedAt(construction))
                return true;
            return super.taskDone();
        }
    }

    private final class ControlledResumeResourceFactory : AgentResourceFactory {
        private import core.sync.mutex : Mutex;

        shared size_t attempts;
        private StandardAgentResourceFactory standard;
        private ControlledModelFailure fault;
        private ControlledRunGate runGate;
        private size_t constructions;
        private Mutex ownersMutex;
        private OwnedRagAccess[] owners;

        this(RagAccessFactory ragFactory, ControlledModelFailure fault = null,
                ControlledRunGate runGate = null) {
            standard = new StandardAgentResourceFactory(ragFactory);
            this.fault = fault;
            this.runGate = runGate;
            ownersMutex = new Mutex;
        }

        override RagAccessFactory ragAccessFactory() {
            return standard.ragAccessFactory();
        }

        override LlmConfig copyConfigOnAgentThread(LlmConfig source) {
            return cloneLlmConfig(source);
        }

        string closeOwnerForTest(size_t ordinal) {
            OwnedRagAccess owner;
            synchronized (ownersMutex) {
                if (ordinal > 0 && ordinal <= owners.length)
                    owner = owners[ordinal - 1];
            }
            if (owner is null)
                return "requested owner was not constructed";
            try
                owner.close();
            catch (Exception e)
                return e.msg.idup;
            return "owner close unexpectedly succeeded";
        }

        override AgentLocalResources createOnAgentThread(AgentBootstrap bootstrap,
                RagAccess rag, WeakAddress agentAddress) {
            auto config = cloneLlmConfig(bootstrap.config);
            auto skills = makeSkillManager(config);
            auto monitor = new MetricMonitor(config.dataDir ~ "controlled-monitor.jsonl");
            ++constructions;
            if (fault !is null)
                fault.record(constructions);
            auto owner = cast(OwnedRagAccess) rag;
            assert(owner !is null);
            synchronized (ownersMutex)
                owners ~= owner;
            auto agent = new ControlledResumeAgent(bootstrap.agentId, config,
                    skills, monitor, rag, &attempts, runGate);
            agent.setSystemPrompt(config.getPrompt(skillManager: skills,
                    promptName: config.agentPrompt, addSkills: true));
            return new ControlledModelResources(agent, config, rag, fault,
                    constructions, runGate, bootstrap.agentId);
        }
    }

    private final class ResumeViewBinding {
        private WeakAddress observer;
        private WeakAddress viewAddress;
        private WeakAddress currentAgent;
        private HostView view;

        this(WeakAddress observer, WeakAddress viewAddress) {
            this.observer = observer;
            this.viewAddress = viewAddress;
        }

        void attach(RecoveryReplacement replacement, ulong epoch) {
            currentAgent = replacement.address;
            view.attachAtEpoch(replacement.agentId, currentAgent, epoch);
        }

        void onSpawn(ActorRef self) {
            view = new HostView(Channel!TUICommands(viewAddress, self), (AttachView command) {
                dynSend(currentAgent, "attachView", command);
            }, (DetachView command) {}, new NoopRecoveryViewScheduler);
        }

        void commandResult(CommandResult result) {
            view.commandResult(result);
            if (view.status.inputEnabled)
                dynSend(observer, "viewAttached", view.status);
        }
    }

    @(
            "production factory creates fresh real resources after monitored death and preserves corrupt sessions")
    @system unittest {
        import llm.agent.production_resources : cloneLlmConfig;
        import llm.app_agent.production_recovery : ProductionRecoveryReplacementFactory;
        import llm.config : CodeModelConfig, SummaryModelConfig;
        import llm.session.store : SessionStore;
        import std.file : read, write;

        auto area = testArea("recovery_production_resources");
        scope (exit)
            area.cleanup();
        LlmConfig config;
        config.disableSkills = true;
        config.promptDir = ["llmfun/config/prompt".Path];
        config.workArea = area.workArea.value;
        CodeModelConfig codeModel;
        codeModel.modelName = "test-code-model";
        codeModel.contextSize = 8192;
        config.codeModels = [codeModel];
        config.summaryModel.modelName = "test-summary-model";
        config.summaryModel.contextSize = 8192;
        config.summaryModel.contextChunkSize = 8192;
        config.chatDir = area.workArea;
        config.dataDir = area.workArea;
        config.dialogueDir = (area.workArea ~ "dialogue").AbsolutePath;
        config.ragPrimary = RagDatabaseConfig((area.workArea ~ "resources.sqlite3")
                .AbsolutePath, "resource owner");
        config.disableSkills = true;
        auto store = new SessionStore(config.chatDir);
        const original = store.create();
        AgentSessionDescriptor descriptor;
        descriptor.sessionId = original.id.get;
        descriptor.absolutePath = store.filePathFor(original.id).toString;
        auto services = new CompositionServices(config, (root, secondary) {
            return new OwnedRagAccess(new RAG(new TestEmbedder, config.ragPrimary, null));
        });
        services.preparePersistentSchema();
        auto pool = new TaskPool(3);
        pool.isDaemon = true;
        auto sys = makeSystem(pool);
        bool finished;
        scope (exit) {
            if (!finished) {
                sys.shutdown();
                pool.finish(true);
            }
        }
        auto observer = scopedActor;
        auto forwarder = sys.spawn!MonitorForwarder(observer.address());
        auto host = new RecordingRecoveryHost;
        host.acknowledged = descriptor;
        host.bootstrapConfig = config;
        config.codeModels[0].display = "source configuration before mutation";
        auto factory = new ProductionRecoveryReplacementFactory(&sys,
                observer.address(), services.ragFactory());
        auto primary = sys.spawn!ResourceActor(services, observer.address(), "main");
        ResourceReady initialOwner;
        assert(receiveRecoveryValue(observer, initialOwner));
        auto supervisor = new RecoverySupervisor(services, factory, host, forwarder.weakRef);
        supervisor.watchPrimary("main", primary.weakRef);
        dynSend(primary, "die");
        DownMsg down;
        assert(receiveRecoveryValue(observer, down));
        assert(down.source == primary.weakRef);
        assert(supervisor.onDown(down) == RecoveryAction.replacementStarted);
        AgentBootstrapReady ready;
        AgentBootstrapFailed failed;
        assert(receiveRecoveryBootstrap(observer, ready, failed));
        assert(failed.error.length == 0, failed.error);
        assert(ready.state == AgentLifecycleState.waiting, ready.error);
        assert(ready.session.descriptor == descriptor);
        assert(services.outstandingOwnerClosures() == 1);
        assert(supervisor.replacementReady(ready));
        assert(supervisor.acceptRecoveredSnapshot(ready.agentId, supervisor.status.attachmentEpoch));

        auto corrupt = cloneLlmConfig(config);
        const second = store.create();
        AgentSessionDescriptor corruptDescriptor;
        corruptDescriptor.sessionId = second.id.get;
        corruptDescriptor.absolutePath = store.filePathFor(second.id).toString;
        const corruptPath = store.filePathFor(second.id);
        write(corruptPath, "{ definitely not valid session JSON");
        const originalBytes = read(corruptPath);
        auto corruptRequest = RecoveryReplacementRequest(AgentBootstrap("corrupt-recovery", corruptDescriptor,
                corrupt, true), services, ready.agentId, supervisor.status.source, 2);
        auto corruptReplacement = factory.spawn(corruptRequest);
        ready = AgentBootstrapReady.init;
        failed = AgentBootstrapFailed.init;
        assert(receiveRecoveryBootstrap(observer, ready, failed));
        assert(failed.error.length == 0, failed.error);
        assert(ready.state == AgentLifecycleState.waiting, ready.to!string);
        assert(ready.session.descriptor.sessionId != second.id.get);
        assert(ready.session.descriptor.absolutePath != corruptPath.toString);
        assert(read(corruptPath) == originalBytes);
        assert(services.outstandingOwnerClosures() == 2);
        assert(corruptReplacement.address != supervisor.status.source);
        assert(services.backendFinalized == false);
        sys.shutdown();
        pool.finish(true);
        finished = true;
    }

    @(
            "a committed checkpoint restores continuation only after matching persisted state and a complete fresh view")
    @system unittest {
        import llm.app_agent.production_recovery : ProductionRecoveryReplacementFactory;
        import llm.app_agent.session_port_adapter : SessionPortAdapter;
        import llm.config : CodeModelConfig, SummaryModelConfig;

        auto area = testArea("production_stable_resume");
        scope (exit)
            area.cleanup();
        LlmConfig config;
        config.disableSkills = true;
        config.promptDir = ["llmfun/config/prompt".Path];
        config.workArea = area.workArea.value;
        CodeModelConfig codeModel;
        codeModel.modelName = "controlled-code-model";
        codeModel.contextSize = 8192;
        config.codeModels = [codeModel];
        config.summaryModel.modelName = "controlled-summary-model";
        config.summaryModel.contextSize = 8192;
        config.summaryModel.contextChunkSize = 8192;
        config.chatDir = area.workArea;
        config.dataDir = area.workArea;
        config.dialogueDir = (area.workArea ~ "resume-dialogue").AbsolutePath;
        config.ragPrimary = RagDatabaseConfig((area.workArea ~ "resume-owner.sqlite3")
                .AbsolutePath, "resume owner");

        auto sessions = new SessionPortAdapter(config.chatDir);
        auto fresh = sessions.createFresh();
        assert(fresh.ok, fresh.error);
        assert(fresh.meta.documentRevision.length != 0);
        auto services = new CompositionServices(config, (root, secondary) {
            return new OwnedRagAccess(new RAG(new TestEmbedder, config.ragPrimary, null));
        });
        services.preparePersistentSchema();
        auto pool = new TaskPool(6);
        pool.isDaemon = true;
        auto sys = makeSystem(pool);
        bool finished;
        scope (exit) {
            if (!finished) {
                sys.shutdown();
                pool.finish(true);
            }
        }
        auto observer = scopedActor;
        auto tui = sys.spawn!RecoveryViewActor(observer.address());
        auto binding = sys.spawn!ResumeViewBinding(observer.address(), tui.weakRef);
        auto modelFault = new ControlledModelFailure;
        auto resources = new ControlledResumeResourceFactory(services.ragFactory(), modelFault);
        auto factory = new ProductionRecoveryReplacementFactory(&sys,
                observer.address(), services.ragFactory(), null, null, null, resources);

        RecoveryReplacement spawn(string agentId, StableResumeCheckpoint checkpoint) {
            AgentBootstrap bootstrap;
            bootstrap.agentId = agentId;
            bootstrap.initialSession = fresh.meta.descriptor;
            bootstrap.config = cloneLlmConfig(config);
            bootstrap.stableResume = checkpoint;
            RecoveryReplacementRequest request;
            request.bootstrap = bootstrap;
            request.services = services;
            auto replacement = factory.spawn(request);
            AgentBootstrapReady ready;
            AgentBootstrapFailed failed;
            assert(receiveRecoveryBootstrap(observer, ready, failed));
            assert(failed.error.length == 0, failed.error);
            assert(ready.state == AgentLifecycleState.waiting, ready.error);
            assert(ready.session.documentRevision.length != 0);
            return replacement;
        }

        void attach(RecoveryReplacement replacement, ulong epoch) {
            dynSend(binding, "attach", replacement, epoch);
            CommandResult accepted;
            assert(receiveRecoveryValue(observer, accepted));
            assert(accepted.kind == CommandResultKind.succeeded,
                    accepted.to!string ~ ": " ~ accepted.error);
            dynSend(binding, "commandResult", accepted);
            HostViewStatus attached;
            assert(receiveRecoveryValue(observer, attached));
            assert(attached.inputEnabled && attached.agentId == replacement.agentId);
            assert(attached.attachmentEpoch == epoch);
        }

        void stop(WeakAddress agent, string id) {
            dynSend(agent, "shutdown", Shutdown(id, id ~ "-shutdown", "test owner cleanup"));
            CommandResult accepted;
            assert(receiveRecoveryValue(observer, accepted));
            assert(accepted.requestId == id
                    && accepted.kind == CommandResultKind.accepted, accepted.to!string);
            AgentStopped stopped;
            assert(receiveRecoveryValue(observer, stopped));
            assert(stopped.shutdownId == id ~ "-shutdown");
            assert(stopped.commitOutcome.kind == PersistenceKind.success
                    || stopped.commitOutcome.kind == PersistenceKind.noOp);
        }

        TurnTerminal terminal;
        CommandResult command;
        auto original = spawn("resume-source", StableResumeCheckpoint.init);
        attach(original, 1);
        dynSend(original.address, "startTurn", StartTurn("source-request",
                "source-run", "unfinished committed prefix"));
        assert(receiveRecoveryValue(observer, command));
        assert(command.kind == CommandResultKind.accepted, command.error);
        assert(receiveRecoveryValue(observer, terminal));
        assert(terminal.runId == "source-run");
        assert(terminal.resumeAllowed, terminal.to!string);
        assert(!terminal.persistence.dirty);
        assert(terminal.session.documentRevision.length != 0);
        assert(atomicLoad(resources.attempts) == 1);
        auto committed = StableResumeCheckpoint(terminal.session, terminal.resumeAllowed);
        stop(original.address, "source-stop");

        auto replacement = spawn("resume-fresh", committed);
        attach(replacement, 2);
        dynSend(replacement.address, "resumeTurn", ResumeTurn("fresh-request", "fresh-run"));
        assert(receiveRecoveryValue(observer, command));
        assert(command.kind == CommandResultKind.accepted, command.error);
        TurnTerminal continued;
        assert(receiveRecoveryValue(observer, continued));
        assert(continued.runId == "fresh-run" && continued.runId != terminal.runId);
        assert(atomicLoad(resources.attempts) == 2);
        stop(replacement.address, "fresh-stop");

        ulong nextEpoch = 3;
        foreach (presentation; [
            PresentationKind.failure, PresentationKind.recoveryRequired
        ]) {
            modelFault.failPresentationAt(modelFault.reachedConstruction() + 1, presentation);
            const attemptsBefore = atomicLoad(resources.attempts);
            original = spawn("resume-presentation-source-" ~ nextEpoch.to!string,
                    StableResumeCheckpoint.init);
            attach(original, nextEpoch++);
            dynSend(original.address, "startTurn", StartTurn("source-request-" ~ nextEpoch.to!string,
                    "source-run-" ~ nextEpoch.to!string, "unfinished committed prefix"));
            assert(receiveRecoveryValue(observer, command));
            assert(command.kind == CommandResultKind.accepted, command.error);
            assert(receiveRecoveryValue(observer, terminal));
            assert(terminal.presentation.kind == presentation, terminal.to!string);
            assert(terminal.resumeAllowed, terminal.to!string);
            assert(!terminal.persistence.dirty, terminal.to!string);
            assert(terminal.session.documentRevision.length != 0);
            assert(atomicLoad(resources.attempts) == attemptsBefore + 1);
            committed = StableResumeCheckpoint(terminal.session, terminal.resumeAllowed);
            stop(original.address, "presentation-source-stop-" ~ nextEpoch.to!string);

            replacement = spawn("resume-presentation-fresh-" ~ nextEpoch.to!string, committed);
            attach(replacement, nextEpoch++);
            dynSend(replacement.address, "resumeTurn", ResumeTurn("fresh-presentation-request-" ~ nextEpoch.to!string,
                    "fresh-presentation-run-" ~ nextEpoch.to!string));
            assert(receiveRecoveryValue(observer, command));
            assert(command.kind == CommandResultKind.accepted, command.error);
            assert(receiveRecoveryValue(observer, continued));
            assert(continued.runId == "fresh-presentation-run-" ~ nextEpoch.to!string,
                    continued.to!string);
            assert(continued.runId != terminal.runId);
            assert(atomicLoad(resources.attempts) == attemptsBefore + 2);
            stop(replacement.address, "presentation-fresh-stop-" ~ nextEpoch.to!string);
        }

        modelFault.completeAt(modelFault.reachedConstruction() + 1);
        auto done = spawn("resume-fresh-task-done", committed);
        attach(done, nextEpoch++);
        auto attemptsBefore = atomicLoad(resources.attempts);
        dynSend(done.address, "resumeTurn", ResumeTurn("done-request", "done-run"));
        assert(receiveRecoveryValue(observer, command));
        assert(command.kind == CommandResultKind.rejected, command.kind.to!string);
        assert(atomicLoad(resources.attempts) == attemptsBefore);

        auto changedMetadata = committed;
        changedMetadata.session.title = "not the acknowledged title";
        auto metadataMismatch = spawn("resume-metadata-mismatch", changedMetadata);
        attach(metadataMismatch, nextEpoch++);
        dynSend(metadataMismatch.address, "resumeTurn",
                ResumeTurn("metadata-request", "metadata-run"));
        assert(receiveRecoveryValue(observer, command));
        assert(command.kind == CommandResultKind.rejected, command.kind.to!string);
        assert(atomicLoad(resources.attempts) == attemptsBefore);

        committed.session.documentRevision = Sha256("not-the-persisted-revision");
        auto mismatch = spawn("resume-mismatch", committed);
        attach(mismatch, nextEpoch++);
        dynSend(mismatch.address, "resumeTurn", ResumeTurn("mismatch-request", "mismatch-run"));
        assert(receiveRecoveryValue(observer, command));
        assert(command.kind == CommandResultKind.rejected, command.kind.to!string);
        assert(command.error.canFind("resume"));
        assert(atomicLoad(resources.attempts) == attemptsBefore);
        auto unchanged = sessions.load(fresh.meta.descriptor);
        assert(unchanged.ok && unchanged.meta.documentRevision == continued
                .session.documentRevision);

        auto diskCheckpoint = StableResumeCheckpoint(unchanged.meta, true);
        auto renamed = sessions.renameActive(fresh.meta.descriptor, "changed after the checkpoint");
        assert(renamed.changed && renamed.error.length == 0, renamed.error);
        auto diskMismatch = spawn("resume-disk-metadata-mismatch", diskCheckpoint);
        attach(diskMismatch, nextEpoch++);
        dynSend(diskMismatch.address, "resumeTurn",
                ResumeTurn("disk-mismatch-request", "disk-mismatch-run"));
        assert(receiveRecoveryValue(observer, command));
        assert(command.kind == CommandResultKind.rejected, command.kind.to!string);
        assert(atomicLoad(resources.attempts) == attemptsBefore);

        auto changedOnDisk = sessions.load(fresh.meta.descriptor);
        assert(changedOnDisk.ok
                && changedOnDisk.meta.documentRevision != diskCheckpoint.session.documentRevision);
        diskCheckpoint = StableResumeCheckpoint(changedOnDisk.meta, true);
        import std.file : read, write;

        const sessionPath = fresh.meta.descriptor.absolutePath;
        write(sessionPath, "{ invalid persisted session");
        const corruptBytes = read(sessionPath);
        auto failedLoad = spawn("resume-failed-load", diskCheckpoint);
        attach(failedLoad, nextEpoch++);
        dynSend(failedLoad.address, "resumeTurn",
                ResumeTurn("failed-load-request", "failed-load-run"));
        assert(receiveRecoveryValue(observer, command));
        assert(command.kind == CommandResultKind.rejected, command.kind.to!string);
        assert(atomicLoad(resources.attempts) == attemptsBefore);
        assert(read(sessionPath) == corruptBytes);

        assert(!services.backendFinalized);
        sys.shutdown();
        pool.finish(true);
        finished = true;
    }

    private final class RecoveryViewTarget : ViewProjectionTarget {
        override void replaceSnapshot(AgentViewSnapshot snapshot) {
        }

        override void upsertTurn(UiTurnUpsert update) {
        }

        override void upsertBlock(UiBlockUpsert update) {
        }

        override void removeTurn(UiTurnRemove update) {
        }

        override void updateRuntimeStatus(UiRuntimeStatus status) {
        }

        override void setReady(bool ready) {
        }
    }

    private final class RecoveryViewActor : TUICommands, PipelineLaneCommands {
        import llm.tui.view_receiver : ViewReceiver;

        private ViewReceiver receiver;
        private WeakAddress agentAcknowledgments;

        this(WeakAddress observer) {
            receiver = new ViewReceiver(new RecoveryViewTarget);
        }

        override CommandResult selectView(SelectView selection, WeakAddress acknowledgments) {
            auto result = receiver.selectView(selection);
            if (result.kind == CommandResultKind.succeeded && selection.agentId.length)
                agentAcknowledgments = acknowledgments;
            return result;
        }

        override void snapshotOffer(AgentViewSnapshot snapshot) {
            auto ack = receiver.applySnapshot(snapshot);
            if (!agentAcknowledgments.empty)
                Channel!ViewAcknowledgments(agentAcknowledgments, null).snapshotAck(ack);
        }

        override SnapshotAck snapshotOfferRequest(AgentViewSnapshot snapshot) {
            return receiver.applySnapshot(snapshot);
        }

        override void lifecycleControl(LifecycleControl control) {
            auto ack = receiver.applyLifecycle(control);
            if (!agentAcknowledgments.empty)
                Channel!ViewAcknowledgments(agentAcknowledgments, null).readyAck(ack);
        }

        override ReadyAck lifecycleControlRequest(LifecycleControl control) {
            return receiver.applyLifecycle(control);
        }

        override void viewDelta(AgentViewDelta delta) {
            receiver.applyDelta(delta);
        }

        override void pipelineLane(PipelineLaneEnvelope envelope) {
        }

        override void pipelineLaneFence(PipelineLaneFence fence, WeakAddress replyDestination) {
            dynSend(replyDestination, "laneFenceAck", laneFenceAck(fence));
        }

        override LaneFenceAck pipelineLaneFenceRequest(PipelineLaneFence fence) {
            return laneFenceAck(fence);
        }

        private LaneFenceAck laneFenceAck(PipelineLaneFence fence) {
            return LaneFenceAck(fence.agentId.idup, fence.attachmentEpoch,
                    fence.displayId.idup, fence.lastSequence, true, null);
        }

        override void uiMsg(UiRuntimeStatus m) {
        }

        override void uiMsg(UiSessionList m) {
        }

        override void uiMsg(UiLogFile m) {
        }

        override void uiMsg(UiDropReport m) {
        }

        override void uiAgentBusy() {
        }

        override void uiAgentReady() {
        }

        override void uiTerminate() {
        }

        override void uiMsg(UiBlockUpsert m) {
        }

    }

    private final class SnapshotRecoveryActor {
        private ActorRef self;
        private WeakAddress host;
        private string agentId;
        private AttachView attached;

        this(WeakAddress host, string agentId) {
            this.host = host;
            this.agentId = agentId.idup;
        }

        void onSpawn(ActorRef self) {
            this.self = self;
        }

        void attachView(AttachView command) {
            attached = command;
            AgentViewSnapshot snapshot;
            snapshot.agentId = command.agentId;
            snapshot.attachmentEpoch = command.attachmentEpoch;
            snapshot.operationId = "recovery-snapshot-operation";
            snapshot.snapshotId = "recovery-complete-snapshot";
            snapshot.projectionRevision = 1;
            snapshot.turns = [UiTurnData(1, TuiTurnState_Done, 1)];
            snapshot.threadResetGeneration = 11;
            snapshot.pipelineResetGeneration = 21;
            snapshot.ready = true;
            Channel!TUICommands(command.destination, null).snapshotOffer(snapshot);
        }

        void snapshotAck(SnapshotAck ack) {
            dynSend(host, "beforeAttachmentAccepted", ack);
            dynSend(host, "commandResult", CommandResult(attached.requestId.idup, ack.accepted
                    ? CommandResultKind.succeeded : CommandResultKind.failed, ack.error.idup));
        }
    }

    private final class SnapshotRecoveryFactory : RecoveryReplacementFactory {
        System* system;
        WeakAddress observer;
        RecoveryReplacementRequest[] requests;
        TypedAddress!SnapshotRecoveryActor agent;

        override RecoveryReplacement spawn(RecoveryReplacementRequest request) {
            requests ~= request;
            agent = system.spawn!SnapshotRecoveryActor(observer, request.bootstrap.agentId);
            return RecoveryReplacement(agent.weakRef);
        }
    }

    private final class NoopRecoveryViewScheduler : ViewAckScheduler {
        void schedule(string operationId, string snapshotId, Duration delay) {
        }

        void cancel(string operationId) {
        }
    }

    private struct RecoveryViewProbe {
        HostViewStatus status;
        bool inputBlocked;
        bool staleAccepted;
        size_t unlocks;
    }

    private final class RecoveryViewHarness {
        private RecoverySupervisor supervisor;
        private SnapshotRecoveryFactory factory;
        private WeakAddress view;
        private WeakAddress observer;
        private RecordingRecoveryHost host;
        private HostView hostView;

        this(RecoverySupervisor supervisor, SnapshotRecoveryFactory factory,
                WeakAddress view, WeakAddress observer, RecordingRecoveryHost host) {
            this.supervisor = supervisor;
            this.factory = factory;
            this.view = view;
            this.observer = observer;
            this.host = host;
        }

        void onSpawn(ActorRef self) {
            hostView = new HostView(Channel!TUICommands(view, self), (AttachView command) {
                dynSend(factory.agent, "attachView", command);
            }, (DetachView command) {}, new NoopRecoveryViewScheduler,
                    (AttachmentUnavailable outcome) {
                supervisor.rejectReplacementView(outcome);
            });
        }

        void begin(RecoveryReady ready) {
            hostView.attachAtEpoch(ready.replacement.agentId,
                    ready.replacement.address, ready.replacement.attachmentEpoch);
        }

        void beforeAttachmentAccepted(SnapshotAck ack) {
            probe(supervisor.acceptRecoveredSnapshot(ack.agentId, ack.attachmentEpoch + 1));
        }

        void commandResult(CommandResult result) {
            hostView.commandResult(result);
            auto status = hostView.status;
            if (status.inputEnabled && supervisor.status.awaitingView)
                supervisor.acceptRecoveredSnapshot(status.agentId, status.attachmentEpoch);
            probe(false);
        }

        private void probe(bool staleAccepted) {
            RecoveryViewProbe state;
            state.status = hostView.status;
            state.inputBlocked = supervisor.status.inputBlocked;
            state.staleAccepted = staleAccepted;
            state.unlocks = host.unlocked.length;
            dynSend(observer, "probe", state);
        }
    }

    @("SelectView and a complete fresh snapshot are acknowledged before host input can unlock")
    @system unittest {
        import llm.app_agent.host_view : HostView;
        import llm.ui.types : UiBlockData, UiBlockUpsert, UiRuntimeStatus,
            UiTurnData, UiTurnRemove, UiTurnUpsert;
        import llm.tui : TUICommands;
        import llm.tui.view_receiver : ViewProjectionTarget;
        import llmfun_tui : TuiTurnState_Done;

        auto pool = new TaskPool(2);
        pool.isDaemon = true;
        auto sys = makeSystem(pool);
        bool finished;
        scope (exit) {
            if (!finished) {
                sys.shutdown();
                pool.finish(true);
            }
        }
        auto observer = scopedActor;
        auto view = sys.spawn!RecoveryViewActor(observer.address());
        auto primary = scopedActor;
        auto host = new RecordingRecoveryHost;
        auto factory = new SnapshotRecoveryFactory;
        factory.system = &sys;
        auto supervisor = new RecoverySupervisor(recoveryServices(), factory, host);
        supervisor.watchPrimary("main", primary.address());
        auto harness = sys.spawn!RecoveryViewHarness(supervisor, factory,
                view.weakRef, observer.address(), host);
        factory.observer = harness.weakRef;
        assert(supervisor.onDown(
                recoveryDeath(primary.address())) == RecoveryAction.replacementStarted);
        auto current = supervisor.status;
        auto recoveryReady = RecoveryReady(RecoveryReplacement(current.source, current.agentId,
                current.attachmentEpoch, 1), AgentLifecycleState.waiting, recoverySession(), null);
        assert(supervisor.replacementReady(AgentBootstrapReady(current.agentId,
                AgentLifecycleState.waiting, recoverySession(), null)));
        dynSend(harness, "begin", recoveryReady);

        RecoveryViewProbe beforeUnlock;
        assert(receiveRecoveryValue(observer, beforeUnlock));
        assert(beforeUnlock.status.selected && !beforeUnlock.status.snapshotAccepted);
        assert(!beforeUnlock.status.inputEnabled && beforeUnlock.inputBlocked);
        assert(!beforeUnlock.staleAccepted && beforeUnlock.unlocks == 0);
        assert(beforeUnlock.status.agentId == current.agentId);
        assert(beforeUnlock.status.attachmentEpoch == current.attachmentEpoch);

        RecoveryViewProbe afterUnlock;
        assert(receiveRecoveryValue(observer, afterUnlock));
        assert(afterUnlock.status.snapshotAccepted && afterUnlock.status.inputEnabled);
        assert(!afterUnlock.inputBlocked && afterUnlock.unlocks == 1);
        supervisor.beginExit();
        sys.shutdown();
        pool.finish(true);
        finished = true;
    }

    private struct RecoveryInstallProbe {
        string agentId;
        size_t replacements;
    }

    private struct RecoveryUnlockProbe {
        string agentId;
    }

    private struct RecoveryWorkAccepted {
        string agentId;
        string requestId;
    }

    private final class PipelineRuntimeProbe {
        private import core.sync.mutex : Mutex;

        private Mutex mutex;
        private ActorPipelineControlPort[] controls;
        private StandardPipelineInvocationFactory[] factories;

        this() {
            mutex = new Mutex;
        }

        void record(ActorPipelineControlPort control, StandardPipelineInvocationFactory factory) {
            synchronized (mutex) {
                controls ~= control;
                factories ~= factory;
            }
        }

        size_t count() {
            synchronized (mutex)
                return controls.length;
        }

        ActorPipelineControlPort controlAt(size_t index) {
            synchronized (mutex)
                return controls[index];
        }

        StandardPipelineInvocationFactory factoryAt(size_t index) {
            synchronized (mutex)
                return factories[index];
        }
    }

    private PipelineResult recoveryPipelineGraph(string query, LlmConfig config, RagAccess rag,
            MetricMonitor monitor, bool delegate() interrupt, ReFilter toolFilter,
            IStreamCallback callback) {
        assert(rag !is null && monitor !is null && callback !is null);
        return PipelineResult(finalOutput: query, allSuccess: true);
    }
    /// Refuses actual owner closes until the completed Root result has been observed.
    private final class RefusingOwnerCloseGate {
        private import core.atomic : atomicFetchSub, atomicLoad, atomicStore;
        private import core.sync.mutex : Mutex;

        private shared int release;
        private shared int permitNextClose;
        private Mutex mutex;
        private OwnedRagAccess[] owners;
        private size_t attempts;
        private size_t refusals;

        this() {
            mutex = new Mutex;
            atomicStore(release, 1);
        }

        void refuseOwners() {
            atomicStore(release, 0);
        }

        void permitPipelineOwnerClose() {
            atomicStore(permitNextClose, 1);
        }

        OwnedRagAccess open(LlmConfig config) {
            auto owner = new OwnedRagAccess(new RefusingCloseRag(new TestEmbedder,
                    config.ragPrimary, null, this));
            synchronized (mutex)
                owners ~= owner;
            return owner;
        }

        bool shouldRefuse() {
            if (atomicLoad(release) != 0)
                return false;
            if (atomicLoad(permitNextClose) != 0) {
                atomicFetchSub(permitNextClose, 1);
                return false;
            }
            return true;
        }

        void attempted() {
            synchronized (mutex)
                ++attempts;
        }

        size_t closeAttempts() {
            synchronized (mutex)
                return attempts;
        }

        void refused() {
            synchronized (mutex)
                ++refusals;
        }

        size_t refusedCloses() {
            synchronized (mutex)
                return refusals;
        }

        void releaseOwners() {
            atomicStore(release, 1);
            OwnedRagAccess[] owned;
            synchronized (mutex)
                owned = owners.dup;
            foreach (owner; owned)
                owner.close();
        }
    }

    private final class RefusingCloseRag : RAG {
        private RefusingOwnerCloseGate gate;

        this(TestEmbedder embedder, RagDatabaseConfig primary,
                RagDatabaseConfig[] secondary, RefusingOwnerCloseGate gate) {
            super(embedder, primary, secondary);
            this.gate = gate;
        }

        override void destroy() @trusted {
            gate.attempted();
            if (gate.shouldRefuse()) {
                gate.refused();
                throw new Exception("injected unresolved RAG owner close");
            }
            super.destroy();
        }
    }

    private final class ProductionAgentStopPort : DependentStopPort {
        void requestStop(string shutdownId) {
        }
    }

    private final class ControlledRecoveryNoticeSink : TuiRecordingSink {
        private bool armed;
        private size_t thrown;

        size_t thrownNotices() {
            return thrown;
        }

        void throwOnNotice() {
            armed = true;
        }

        override void blockUpsert(UiBlockData block) {
            if (armed) {
                armed = false;
                ++thrown;
                throw new Exception("injected accepted-view-loss UI failure");
            }
            super.blockUpsert(block);
        }
    }

    private struct LateViewLossProbe {
        string agentId;
        bool requestTransportLive;
        bool recoveryExiting;
        bool inputBlocked;
        bool lateInputRejected;
        bool throwingUiObserved;
        size_t shutdownRequests;
    }
    /// Composition-only fixture: the base Root keeps all recovery/death decisions.
    private final class ProductionLifecycleRoot : AppAgentActor {
        import llm.app_agent : AppAgentActor;
        import llm.agent.actor : AgentActor;
        import llm.agent.session_controller : ownedSessionSnapshot;
        import llm.app_agent.actor_command_client : ActorAgentRequestPort, ActorCommandClient;
        import llm.app_agent.actor_session_host : ActorAgentSessionRequestPort, ActorSessionHost;
        import llm.app_agent.pipeline_invocation : ActorPipelineControlPort,
            StandardPipelineInvocationFactory;
        import llm.app_agent.production_recovery : ProductionRecoveryReplacementFactory;
        import llm.app_agent.session_port_adapter : SessionPortAdapter;

        private CompositionServices services;
        private AgentResourceFactory resources;
        private WeakAddress observer;
        private WeakAddress viewAddress;
        private SessionStore store;
        private LlmConfig initialConfig;
        private SessionMetaSnapshot initialSession;
        private RecoverySupervisor recovery;
        private ActorPipelineControlPort pipeline;
        private PipelineRuntimeProbe pipelineProbe;
        private ControlledRecoveryNoticeSink noticeSink;
        private AttachmentUnavailable injectedViewLoss;
        private bool commandViewLossPending;
        private HostView recoveredView;
        private string currentWorkAgent;
        private System* system;
        private ActorRef rootSelf;
        private WeakAddress selfAddress;
        private WeakAddress primaryAgent;
        private WeakAddress replacementAgent;

        size_t replacementInstalls;
        size_t ownerUnconfirmed;
        size_t shutdownRequests;

        this(CompositionServices services, AgentResourceFactory resources, System* sys,
                WeakAddress observer, WeakAddress supervisor, WeakAddress viewAddress,
                SessionStore store, LlmConfig config, SessionMetaSnapshot initialSession,
                PipelineRuntimeProbe pipelineProbe = null) {
            import llm.agent.production_resources : cloneLlmConfig;
            import llm.app_config : UserConfig;
            import llm.app_agent.ui : TuiRecordingSink, UiMessenger;

            super(UserConfig.init, UserConfig.AgentChatConfig.init, sys, supervisor);
            this.services = services;
            this.system = sys;
            this.resources = resources;
            this.observer = observer;
            this.viewAddress = viewAddress;
            this.store = store;
            this.initialConfig = cloneLlmConfig(config);
            this.initialSession = ownedSessionSnapshot(initialSession);
            this.pipelineProbe = pipelineProbe;
            noticeSink = new ControlledRecoveryNoticeSink;
            app.uiMsg = new UiMessenger(noticeSink);
        }

        override void onSpawn(ActorRef self) {
            import llm.agent.production_resources : cloneLlmConfig;

            super.onSpawn(self);
            rootSelf = self;
            selfAddress = self.address;
            setRecoveryViewPreparation(&attachRecoveredView);
            app.llmConf = cloneLlmConfig(initialConfig);
            app.sessionStore = store;
            app.actorInitialSession_ = initialSession.descriptor;
            initialConfig = LlmConfig.init;
            AgentBootstrap bootstrap;
            bootstrap.agentId = "main";
            bootstrap.initialSession = initialSession.descriptor;
            bootstrap.config = cloneLlmConfig(app.llmConf);
            auto primary = system.spawn!AgentActor(resources,
                    new SessionPortAdapter(app.llmConf.chatDir), bootstrap, self.address);
            primaryAgent = primary.weakRef;
            app.installActorCommandClient(new ActorCommandClient(
                    new ActorAgentRequestPort(primary.weakRef), self.address));
            app.installActorSessionHost(new ActorSessionHost(
                    new ActorAgentSessionRequestPort(primary.weakRef), store));
            recovery = prepareTestRecoverySupervisor(services, createRecoveryReplacementFactory());
            services.dependents.register(mainAgentDependentId, new ProductionAgentStopPort);
            auto initialPipeline = prepareFixturePipelineRuntime();
            initialPipeline.attachAgent(primary.weakRef);
        }

        void killPrimary() {
            dynSend(primaryAgent, "setActivePin", SetActivePin("injected-primary-failure", true));
        }

        void killReplacement() {
            dynSend(replacementAgent, "setActivePin",
                    SetActivePin("injected-replacement-failure", true));
        }

        void loseViewSynchronously() {
            noticeSink.throwOnNotice();
            injectedViewLoss = currentViewFailure();
            commandViewLossPending = true;
            commandResult(CommandResult("injected-accepted-view-command-result",
                    CommandResultKind.failed, "injected synchronous accepted-view command failure"));
            reportLateViewLoss();
        }

        void loseViewQueued() {
            noticeSink.throwOnNotice();
            attachmentUnavailable(currentViewFailure());
            reportLateViewLoss();
        }

        private AttachmentUnavailable currentViewFailure() {
            const status = recovery.status;
            assert(status.viewAccepted && !status.exiting && status.agentId.length != 0,
                    "accepted-view loss was injected before replacement unlock");
            AttachmentUnavailable outcome;
            outcome.requestId = "injected-late-view-request";
            outcome.agentId = status.agentId.idup;
            outcome.attachmentEpoch = status.attachmentEpoch;
            outcome.operationId = "injected-late-view-operation";
            outcome.error = "injected accepted-view loss";
            return outcome;
        }

        private void reportLateViewLoss() {
            const status = recovery.status;
            const live = app.actorCommands_ !is null;
            string lateRequest = live ? app.actorCommands_.startTurn(
                    "input after accepted-view loss") : "missing transport";
            LateViewLossProbe probe;
            probe.agentId = status.agentId.idup;
            probe.requestTransportLive = live;
            probe.recoveryExiting = status.exiting;
            probe.inputBlocked = status.inputBlocked;
            probe.lateInputRejected = live && lateRequest.length == 0;
            probe.throwingUiObserved = noticeSink.thrownNotices() == 1;
            probe.shutdownRequests = shutdownRequests;
            dynSend(observer, "lateViewLost", probe);
        }

        override protected RecoveryReplacementFactory createRecoveryReplacementFactory() {
            if (system is null)
                return null;
            return new ProductionRecoveryReplacementFactory(system, selfAddress,
                    services.ragFactory(), &prepareFixturePipelineRuntime, null, null, resources);
        }

        private ActorPipelineControlPort prepareFixturePipelineRuntime() {
            pipeline = new ActorPipelineControlPort(viewAddress, () {});
            auto factory = new StandardPipelineInvocationFactory(pipeline,
                    services.ragFactory(), services.dependents);
            app.pipelineInvocations_ = factory;
            if (pipelineProbe !is null)
                pipelineProbe.record(pipeline, factory);
            return pipeline;
        }

        override void recoveryInstall(RecoveryReplacement replacement) {
            ++replacementInstalls;
            super.recoveryInstall(replacement);
            pipeline.attachAgent(replacement.address);
            replacementAgent = replacement.address;
            currentWorkAgent = replacement.agentId.idup;
            dynSend(observer, "recoveryInstall",
                    RecoveryInstallProbe(replacement.agentId.idup, replacementInstalls));
        }

        override void recoveryDisplayInvalidated(RecoveryIncident incident) {
            recoveredView = null;
            super.recoveryDisplayInvalidated(incident);
        }

        override void recoveryOwnerUnconfirmed(RecoveryIncident incident) {
            ++ownerUnconfirmed;
            super.recoveryOwnerUnconfirmed(incident);
            dynSend(observer, "ownerUnconfirmed", incident);
        }

        override void recoveryAbort(RecoveryFailure failure) {
            super.recoveryAbort(failure);
            dynSend(observer, "recoveryAbort", failure);
        }

        override void recoveryUnlock(RecoveryReady ready) {
            super.recoveryUnlock(ready);
            dynSend(observer, "recoveryUnlock",
                    RecoveryUnlockProbe(ready.replacement.agentId.idup));
        }

        override void interruptAgent() {
        }

        override string requestShutdown(string reason) {
            ++shutdownRequests;
            return super.requestShutdown(reason);
        }

        override void onDownMessage(DownMsg death) {
            dynSend(observer, "monitoredDown", death);
            super.onDownMessage(death);
        }

        override void userQuery(string query) {
            currentWorkAgent = recovery.status.agentId.idup;
            super.userQuery(query);
        }

        override void agentBootstrapReady(AgentBootstrapReady ready) {
            super.agentBootstrapReady(ready);
            dynSend(observer, "agentBootstrapReady", ready);
        }

        override void agentBootstrapFailed(AgentBootstrapFailed failed) {
            super.agentBootstrapFailed(failed);
            dynSend(observer, "agentBootstrapFailed", failed);
        }

        override void commandResult(CommandResult result) {
            if (commandViewLossPending) {
                commandViewLossPending = false;
                attachmentUnavailable(injectedViewLoss);
                injectedViewLoss = AttachmentUnavailable.init;
                return;
            }
            bool acceptedRecoveryView;
            if (recoveredView !is null) {
                recoveredView.commandResult(result);
                const status = recoveredView.status;
                acceptedRecoveryView = status.inputEnabled && recovery !is null
                    && recovery.status.awaitingView;
            }
            super.commandResult(result);
            if (acceptedRecoveryView)
                recovery.acceptRecoveredSnapshot(recoveredView.status.agentId,
                        recoveredView.status.attachmentEpoch);
            if (result.kind == CommandResultKind.accepted && currentWorkAgent.length) {
                dynSend(observer, "workAccepted",
                        RecoveryWorkAccepted(currentWorkAgent.idup, result.requestId.idup));
            }
        }

        override void attachmentUnavailable(AttachmentUnavailable outcome) {
            if (recoveredView !is null)
                recoveredView.attachmentUnavailable(outcome);
            super.attachmentUnavailable(outcome);
        }

        override void turnTerminal(TurnTerminal terminal) {
            dynSend(observer, "turnTerminal", terminal);
            super.turnTerminal(terminal);
        }

        override void agentStopped(AgentStopped stopped) {
            dynSend(observer, "agentStopped", stopped);
            super.agentStopped(stopped);
        }

        private void attachRecoveredView(RecoveryReady ready) {
            recoveredView = new HostView(Channel!TUICommands(viewAddress,
                    rootSelf), (AttachView command) {
                if (command.agentId != ready.replacement.agentId)
                    throw new Exception("test replacement identity changed during view attachment");
                dynSend(ready.replacement.address, "attachView", command);
            }, (DetachView command) {}, new NoopRecoveryViewScheduler);
            recoveredView.attachAtEpoch(ready.replacement.agentId,
                    ready.replacement.address, ready.replacement.attachmentEpoch);
        }
    }

    @("accepted-view loss keeps the live stop transport through synchronous and queued UI failures")
    @system unittest {
        import core.atomic : atomicFetchAdd;
        import core.time : dur;
        import std.datetime : Clock;

        import llm.app_agent : AgentDone;
        import llm.app_agent.session_port_adapter : SessionPortAdapter;
        import llm.app_agent.shutdown_supervisor : ShutdownCleanupKind;
        import llm.config : CodeModelConfig, SummaryModelConfig;

        foreach (synchronous; [false, true]) {
            auto area = testArea("production_root_late_view_" ~ (synchronous ? "command" : "queued"));
            scope (exit)
                area.cleanup();
            LlmConfig config;
            config.disableSkills = true;
            config.promptDir = ["llmfun/config/prompt".Path];
            config.workArea = area.workArea.value;
            CodeModelConfig codeModel;
            codeModel.modelName = "late-view-controlled-code-model";
            codeModel.contextSize = 8192;
            config.codeModels = [codeModel];
            config.summaryModel = SummaryModelConfig.init;
            config.summaryModel.modelName = "late-view-controlled-summary-model";
            config.summaryModel.contextSize = 8192;
            config.summaryModel.contextChunkSize = 8192;
            config.chatDir = area.workArea;
            config.dataDir = area.workArea;
            config.dialogueDir = (area.workArea ~ "late-view-dialogue").AbsolutePath;
            config.ragPrimary = RagDatabaseConfig((area.workArea ~ "late-view-owner.sqlite3")
                    .AbsolutePath, "late view owner");

            auto sessionPort = new SessionPortAdapter(config.chatDir);
            auto fresh = sessionPort.createFresh();
            assert(fresh.ok, fresh.error);
            auto store = new SessionStore(config.chatDir);
            auto closeGate = new RefusingOwnerCloseGate;
            shared size_t backendFinalizations;
            auto services = new CompositionServices(config, (bootstrap,
                    secondary) => closeGate.open(bootstrap), BackendAdapters(null, () {
                    atomicFetchAdd(backendFinalizations, 1);
                }));
            services.preparePersistentSchema();

            auto pool = new TaskPool(6);
            pool.isDaemon = true;
            auto sys = makeSystem(pool);
            auto observer = scopedActor;
            auto runGate = new ControlledRunGate(observer.address());
            bool finished;
            scope (exit) {
                if (!finished) {
                    runGate.release();
                    closeGate.releaseOwners();
                    sys.shutdown();
                    pool.finish(true);
                }
            }
            auto view = sys.spawn!RecoveryViewActor(observer.address());
            auto modelFault = new ControlledModelFailure;
            auto resources = new ControlledResumeResourceFactory(services.ragFactory(),
                    modelFault, runGate);
            auto root = sys.spawn!ProductionLifecycleRoot(services, resources, &sys,
                    observer.address(), observer.address(), view.weakRef,
                    store, config, fresh.meta);
            auto rootDownForwarder = sys.spawn!MonitorForwarder(observer.address());
            monitor(rootDownForwarder.weakRef, root.weakRef);

            AgentBootstrapReady initialReady;
            AgentBootstrapFailed bootstrapFailed;
            assert(receiveRecoveryBootstrap(observer, initialReady,
                    bootstrapFailed), "the initial real AgentActor did not bootstrap");
            assert(initialReady.state == AgentLifecycleState.waiting, initialReady.error);
            assert(bootstrapFailed.error.length == 0, bootstrapFailed.error);
            modelFault.crashAtConstruction(1);
            dynSend(root, "killPrimary");

            RecoveryInstallProbe installed;
            RecoveryUnlockProbe unlocked;
            RecoveryWorkAccepted accepted;
            ControlledProcessEntered processEntered;
            ControlledModelStage[] modelStages;
            LateViewLossProbe lateView;
            RecoveryFailure[] terminalFailures;
            TurnTerminal[] terminals;
            AgentStopped[] stopped;
            DownMsg[] agentDeaths;
            AgentDone finishedRoot;
            size_t closeAttemptsBeforeLoss;
            bool receivedDone;
            bool rootDown;
            const deadline = Clock.currTime + 45.dur!"seconds";
            while ((!receivedDone || !rootDown) && Clock.currTime < deadline) {
                auto remaining = deadline - Clock.currTime;
                if (remaining <= Duration.zero)
                    break;
                observer.receiveTimeout(remaining, (RecoveryInstallProbe value) {
                    installed = value;
                }, (RecoveryUnlockProbe value) {
                    unlocked = value;
                    dynSend(root, "userQuery", "pending work across accepted-view loss");
                }, (RecoveryWorkAccepted value) {
                    if (accepted.requestId.length == 0)
                        accepted = value;
                }, (ControlledProcessEntered value) {
                    processEntered = value;
                    closeAttemptsBeforeLoss = closeGate.closeAttempts();
                    dynSend(root, synchronous ? "loseViewSynchronously" : "loseViewQueued");
                }, (ControlledModelStage value) { modelStages ~= value; }, (LateViewLossProbe value) {
                    lateView = value;
                    runGate.release();
                }, (RecoveryFailure value) { terminalFailures ~= value; }, (TurnTerminal value) {
                    terminals ~= value;
                }, (AgentBootstrapFailed value) {
                    assert(false,
                        "unexpected production AgentActor bootstrap failure: " ~ value.error);
                }, (AgentStopped value) { stopped ~= value; }, (DownMsg value) {
                    if (value.source == root.weakRef)
                        rootDown = true;
                    else
                        agentDeaths ~= value;
                }, (AgentDone value) { finishedRoot = value; receivedDone = true; });
            }

            assert(installed.replacements == 1 && unlocked.agentId == installed.agentId,
                    "the production replacement and accepted view did not complete");
            assert(accepted.agentId == installed.agentId && processEntered.agentId == installed.agentId
                    && processEntered.ordinal == 1,
                    "the correlated fresh run never entered its pending model step");
            assert(lateView.agentId == installed.agentId && lateView.requestTransportLive
                    && lateView.recoveryExiting && lateView.inputBlocked
                    && lateView.lateInputRejected && lateView.throwingUiObserved && lateView.shutdownRequests >= 1,
                    "late-view loss did not preserve the live stop path or reject new input");
            assert(terminalFailures.length == 0,
                    "the UI failure was incorrectly converted into terminal recovery abort");
            assert(receivedDone && rootDown, "real Root did not complete after late-view loss");
            assert(terminals.length == 1 && terminals[0].runId == (accepted.requestId ~ "-run")
                    && terminals[0].terminalId.length != 0 && (terminals[0].persistence.kind == PersistenceKind.success
                        || terminals[0].persistence.kind == PersistenceKind.noOp)
                    && terminals[0].persistence.error.length == 0,
                    "the pending accepted turn was not committed exactly once; accepted="
                    ~ accepted.to!string ~ " terminals=" ~ terminals.to!string ~ " stopped=" ~ stopped.to!string
                    ~ " deaths=" ~ agentDeaths.to!string ~ " stages="
                    ~ modelStages.to!string ~ " root=" ~ finishedRoot.to!string);
            assert(atomicLoad(resources.attempts) == 1,
                    "late input was executed instead of being rejected");
            assert(stopped.length == 1 && (stopped[0].commitOutcome.kind == PersistenceKind.success
                    || stopped[0].commitOutcome.kind == PersistenceKind.noOp)
                    && stopped[0].commitOutcome.error.length == 0
                    && stopped[0].drainOutcome.kind == DrainKind.success,
                    "Task 23 did not report successful replacement commit and drain");
            assert(finishedRoot.shutdown.agentStopped && closeGate.closeAttempts() > closeAttemptsBeforeLoss,
                    "Root completed without real AgentStopped and replacement owner closure");
            assert(finishedRoot.code != 0 && finishedRoot.shutdown.exitCode != 0
                    && finishedRoot.shutdown.cleanup == ShutdownCleanupKind.unconfirmed,
                    "the late-view shutdown did not retain the previous unconfirmed incarnation");
            assert(!finishedRoot.shutdown.backendFinalized && !services.backendFinalized && backendFinalizations == 0,
                    "backend finalization escaped the previous unresolved incarnation gate");

            runGate.release();
            closeGate.releaseOwners();
            sys.shutdown();
            pool.finish(true);
            finished = true;
        }
    }

    @(
            "real Root bounds the second replacement death while both committed owner closes remain unresolved")
    @system unittest {
        import core.atomic : atomicFetchAdd;
        import core.time : dur;
        import std.algorithm : canFind;
        import std.conv : to;
        import std.datetime : Clock;

        import llm.app_agent : AgentDone;
        import llm.app_agent.session_port_adapter : SessionPortAdapter;
        import llm.app_agent.shutdown_supervisor : ShutdownCleanupKind;
        import llm.config : CodeModelConfig, SummaryModelConfig;

        auto area = testArea("production_root_two_deaths");
        scope (exit)
            area.cleanup();
        LlmConfig config;
        config.disableSkills = true;
        config.promptDir = ["llmfun/config/prompt".Path];
        config.workArea = area.workArea.value;
        CodeModelConfig codeModel;
        codeModel.modelName = "root-controlled-code-model";
        codeModel.contextSize = 8192;
        config.codeModels = [codeModel];
        config.summaryModel = SummaryModelConfig.init;
        config.summaryModel.modelName = "root-controlled-summary-model";
        config.summaryModel.contextSize = 8192;
        config.summaryModel.contextChunkSize = 8192;
        config.chatDir = area.workArea;
        config.dataDir = area.workArea;
        config.dialogueDir = (area.workArea ~ "root-dialogue").AbsolutePath;
        config.ragPrimary = RagDatabaseConfig((area.workArea ~ "root-owner.sqlite3")
                .AbsolutePath, "root owner");

        auto sessionPort = new SessionPortAdapter(config.chatDir);
        auto fresh = sessionPort.createFresh();
        assert(fresh.ok, fresh.error);
        auto store = new SessionStore(config.chatDir);
        auto closeGate = new RefusingOwnerCloseGate;
        shared size_t backendFinalizations;
        auto services = new CompositionServices(config, (bootstrap,
                secondary) => closeGate.open(bootstrap), BackendAdapters(null, () {
                atomicFetchAdd(backendFinalizations, 1);
            }));
        services.preparePersistentSchema();
        closeGate.refuseOwners();

        auto pool = new TaskPool(6);
        pool.isDaemon = true;
        auto sys = makeSystem(pool);
        bool finished;
        scope (exit) {
            if (!finished) {
                closeGate.releaseOwners();
                sys.shutdown();
                pool.finish(true);
            }
        }
        auto observer = scopedActor;
        auto view = sys.spawn!RecoveryViewActor(observer.address());
        auto modelFault = new ControlledModelFailure;
        auto resources = new ControlledResumeResourceFactory(services.ragFactory(), modelFault);
        auto pipelineProbe = new PipelineRuntimeProbe;
        auto root = sys.spawn!ProductionLifecycleRoot(services, resources, &sys,
                observer.address(), observer.address(), view.weakRef, store,
                config, fresh.meta, pipelineProbe);
        auto rootDownForwarder = sys.spawn!MonitorForwarder(observer.address());
        monitor(rootDownForwarder.weakRef, root.weakRef);

        AgentBootstrapReady initialReady;
        AgentBootstrapFailed bootstrapFailed;
        assert(receiveRecoveryBootstrap(observer, initialReady,
                bootstrapFailed), "the initial real AgentActor did not bootstrap");
        assert(initialReady.agentId == "main", initialReady.to!string);
        assert(initialReady.state == AgentLifecycleState.waiting, initialReady.error);
        assert(bootstrapFailed.error.length == 0, bootstrapFailed.error);
        modelFault.crashAtConstruction(1);
        assert(resources.closeOwnerForTest(1) == "injected unresolved RAG owner close");
        dynSend(root, "killPrimary");

        RecoveryInstallProbe installed;
        RecoveryUnlockProbe unlocked;
        RecoveryWorkAccepted accepted;
        RecoveryIncident[] unconfirmed;
        RecoveryFailure terminalFailure;
        AgentStopped[] stopped;
        DownMsg[] agentDeaths;
        AgentDone finishedRoot;
        bool receivedDone;
        bool querySent;
        bool pipelineRan;
        PipelineInvocationResult pipelineOutcome;
        bool secondDeathSent;
        bool rootDown;
        const deadline = Clock.currTime + 45.dur!"seconds";
        while ((!receivedDone || !rootDown) && Clock.currTime < deadline) {
            auto remaining = deadline - Clock.currTime;
            if (remaining <= Duration.zero)
                break;
            observer.receiveTimeout(remaining, (RecoveryInstallProbe value) {
                assert(installed.replacements == 0,
                    "Root created a second replacement after replacement death");
                installed = value;
            }, (RecoveryUnlockProbe value) {
                unlocked = value;
                assert(!querySent, "Root unlocked a second fresh view");
                assert(pipelineProbe.count == 2,
                    "primary and replacement must have distinct pipeline runtimes");
                auto previousControl = pipelineProbe.controlAt(0);
                auto currentControl = pipelineProbe.controlAt(1);
                assert(previousControl !is currentControl
                    && pipelineProbe.factoryAt(0) !is pipelineProbe.factoryAt(1));
                currentControl.pipelineGrant(PipelineDisplayGrant("main", 1,
                    "stale-old-display", 0, LlmConfig.init, "stale"));
                currentControl.pipelineMetricResult(PipelineMetricResult("stale-old-delta",
                    true, null));
                currentControl.pipelineFenceAck(LaneFenceAck("main", 1,
                    "stale-old-display", 999, true, null));
                currentControl.pipelineCommandResult(CommandResult("stale-old-display-end",
                    CommandResultKind.succeeded, null));
                auto invocation = pipelineProbe.factoryAt(1)
                    .create("fresh pipeline correlation", &recoveryPipelineGraph, () {
                    });
                closeGate.permitPipelineOwnerClose();
                pipelineOutcome = invocation.run(() => false);
                pipelineRan = true;
                assert(pipelineOutcome.graphStarted && pipelineOutcome.graphReturned
                    && pipelineOutcome.closed && pipelineOutcome.error.length == 0,
                    "fresh pipeline failed after ignoring stale replies: " ~ pipelineOutcome.error);
                modelFault.crashAtConstruction(2);
                dynSend(root, "userQuery", "work accepted only after the full fresh view");
                querySent = true;
            }, (RecoveryWorkAccepted value) {
                accepted = value;
                if (value.agentId == installed.agentId && querySent && !secondDeathSent) {
                    assert(resources.closeOwnerForTest(2) == "injected unresolved RAG owner close");
                    dynSend(root, "killReplacement");
                    secondDeathSent = true;
                }
            }, (RecoveryIncident value) { unconfirmed ~= value; }, (RecoveryFailure value) {
                terminalFailure = value;
            }, (AgentBootstrapFailed value) {
                assert(false, "unexpected production AgentActor bootstrap failure: " ~ value.error);
            }, (AgentStopped value) { stopped ~= value; }, (DownMsg value) {
                if (value.source == root.weakRef) {
                    rootDown = true;
                } else {
                    agentDeaths ~= value;
                }
            }, (AgentDone value) { finishedRoot = value; receivedDone = true; });
        }

        import std.format : format;

        assert(installed.replacements == 1, format(
                "production factory did not make exactly one replacement; reached=%s deaths=%s failure=%s stopped=%s",
                modelFault.reachedConstruction(), agentDeaths, terminalFailure.error, stopped));
        assert(unlocked.agentId == installed.agentId, "fresh replacement view was never accepted");
        assert(querySent && accepted.agentId == installed.agentId,
                "no fresh user work was accepted through the live Root request transport");
        assert(pipelineRan && pipelineOutcome.graphStarted && pipelineOutcome.graphReturned
                && pipelineOutcome.closed && pipelineOutcome.error.length == 0,
                "real fresh pipeline invocation did not complete: " ~ pipelineOutcome.error);
        assert(modelFault.reachedConstruction() == 2,
                "the replacement external model did not raise its injected fatal fault");
        assert(agentDeaths.length == 2 && agentDeaths.all!(death => death.reason != SystemError.none),
                "the two AgentActor deaths were not abnormal monitor outcomes");
        assert(unconfirmed.length >= 1, "the previous dead owner was not reported unconfirmed");
        assert(terminalFailure.repeatedDeath
                && terminalFailure.agentId == installed.agentId, terminalFailure.error);
        assert(receivedDone, "Root did not complete within the shutdown bound");
        assert(rootDown, "the observed result did not come from a real completed Root actor");
        assert(finishedRoot.code != 0 && finishedRoot.shutdown.exitCode != 0,
                finishedRoot.to!string);
        assert(finishedRoot.shutdown.cleanup == ShutdownCleanupKind.unconfirmed,
                finishedRoot.to!string);
        assert(finishedRoot.shutdown.unconfirmedIncarnations > 0
                || finishedRoot.shutdown.previousIncarnationFailures.length > 0,
                finishedRoot.to!string);
        assert(!finishedRoot.shutdown.agentStopped,
                "Root completed only after a fabricated AgentStopped");
        assert(stopped.length == 0, "a forced abnormal death unexpectedly produced AgentStopped");
        assert(!finishedRoot.shutdown.backendFinalized && !services.backendFinalized
                && backendFinalizations == 0,
                "backends finalized while owner closure was unresolved");
        assert(services.outstandingOwnerClosures() >= 2);
        assert(closeGate.refusedCloses() >= 2,
                "both incarnations did not attempt their real failing owner close");
        closeGate.releaseOwners();
        sys.shutdown();
        pool.finish(true);
        finished = true;
    }
}
