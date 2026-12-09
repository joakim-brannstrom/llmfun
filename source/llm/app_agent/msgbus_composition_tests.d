/// Shell composition of the message bus: the session `startSetup` creates, the production sinks, and the dependent barrier the bus actor resolves when its stop-port exit arrives as a `DownMsg`.
module llm.app_agent.msgbus_composition_tests;

version (unittest) {
    import core.sync : Condition, Mutex;
    import core.time : Duration;
    import std.conv : to;
    import std.datetime : Clock, dur;
    import std.json : JSONValue, parseJSON;
    import std.sumtype : match;

    import llm.agent.actor : AgentActor, AgentBootstrap, AgentBootstrapReady;
    import llm.agent.production_resources : StandardAgentResourceFactory;
    import llm.agent.protocol : AgentLifecycleState, AgentStopped, DrainKind, PersistenceKind;
    import llm.agent.session_port : AgentSessionDescriptor, AgentSessionPort,
        SessionCommitResult, SessionLoadResult, SessionMetaSnapshot;
    import llm.app_agent : AgentApp, AppAgentActor, MessageBusSession, actorPauseSink, actorResumeSink,
        actorSink, composeMessageBus, messageBusActorDependentId, observeBusForAgent;
    import llm.app_agent.actor_command_client : ActorCommandCallbacks,
        ActorCommandClient, RecordingAgentRequestPort;
    import llm.app_agent.shutdown_supervisor : ShutdownCleanupKind,
        ShutdownResult, ShutdownSupervisor, ShutdownSupervisorHost;
    import llm.app_config : UserConfig;
    import llm.composition_services : BackendAdapters, CompositionServices, mainAgentDependentId;
    import llm.config : CodeModelConfig, LlmConfig, RagDatabaseConfig, SummaryModelConfig;
    import llm.msgbus.client : MessageBusClient;
    import llm.msgbus.core : MessageBus;
    import llm.msgbus.endpoint : BusEndpoint;
    import llm.msgbus.log : BusDiagnosticKind;
    import llm.msgbus.types : BusBatch, BusBatchItem, BusError, BusFrom, BusKind, BusOk, BusParticipantInfo,
        BusRefusal, BusRole, BusTopicKind, ClientToken, ParticipantId, formatRefusal;
    import llm.rag.access : DependentState, DependentStopPort, OwnedRagAccess,
        RagAccessFactory, ServiceLifetimeRegistry;
    import llm.rag.rag : RAG;
    import llm.test_util : TestArea, TestEmbedder, lockGlobalStopTest, testArea,
        unlockGlobalStopTest;
    import llm.tool_call : ExecuteFuncResult, ToolOutcome;
    import llm.utility : clearStopAgent;
    import my.actor : ActorShell, ExitReason, System, WeakAddress, dynSend,
        makeAddress, makeSystem, scopedActor, sendExit;
    import my.actor.registration : implActor;
    import my.actor.system_msg : DownMsg;
    import my.path : Path;
}

version (unittest) {
    /// The shell's composition host: records the shutdown result it is handed.
    private final class CompositionHost : ShutdownSupervisorHost {
        ShutdownResult[] completions;
        string requestedId = "shutdown-msgbus";

        override void cancelDeferredWork() {
        }

        override void interruptAgent() {
        }

        override string requestShutdown(string reason) {
            return requestedId;
        }

        override void writeFinalState(string shutdownId) {
        }

        override void complete(ShutdownResult result) {
            completions ~= result;
        }
    }

    private final class RecordingStopPort : DependentStopPort {
        string[] shutdownIds;

        override void requestStop(string shutdownId) {
            shutdownIds ~= shutdownId.idup;
        }
    }

    /// The shell end of the production monitor line: `composeMessageBus` monitors the bus actor from this actor's address, and `onDownMessage` forwards the Down as an ordinary payload a `ScopedActor`'s `receiveTimeout` can match (a `ScopedActor` drops system messages it has no `downHandler` for).
    private final class ShellDownProbe {
        private WeakAddress destination;

        this(WeakAddress destination) {
            this.destination = destination;
        }

        void onDownMessage(DownMsg message) {
            dynSend(destination, "down", message);
        }
    }

    private ServiceLifetimeRegistry newRegistry() {
        return new ServiceLifetimeRegistry(new RagAccessFactory(() => null,
                mainAgentDependentId), null);
    }

    /// A body-only signal the composition tests drive: `LlmConfig.init` with the bus switch at `enabled`.
    private LlmConfig configWithBus(bool enabled) {
        auto conf = LlmConfig.init;
        conf.messageBus.enabled = enabled;
        return conf;
    }

    private ClientToken registered(MessageBus bus) {
        return bus.register("w-1", BusRole.worker, WeakAddress.init, null,
                "worker").match!((ClientToken token) => token, (BusRefusal refusal) {
            assert(0, "the test registration must succeed: " ~ formatRefusal(refusal));
            return ClientToken.init;
        });
    }

    private BusBatch oneNoticeBatch() {
        BusBatch batch;
        batch.items = [
            BusBatchItem(id: 1, kind: BusKind.notice, from: BusFrom("root",
                    BusRole.supervisor), data: JSONValue.emptyObject)
        ];
        return batch;
    }

    /// The stub a sink call reaches: it keeps the batches and the pause/resume puts the production sinks send.
    private final class SinkStub {
        BusBatch[] batches;
        ulong[] pauses;
        size_t resumes;

        void busDeliver(BusBatch batch) @safe nothrow {
            batches ~= batch;
        }

        void busPause(ulong sweepId) @safe nothrow {
            pauses ~= sweepId;
        }

        void busResume() @safe nothrow {
            ++resumes;
        }
    }

    private AgentStopped stoppedOutcome(string shutdownId) {
        AgentStopped result;
        result.shutdownId = shutdownId;
        result.commitOutcome.kind = PersistenceKind.success;
        result.drainOutcome.kind = DrainKind.success;
        return result;
    }
}

@("messageBus.enabled: false creates no session, no bus actor and no dependent") unittest {
    auto system = makeSystem();
    scope (exit)
        system.shutdown();
    auto conf = configWithBus(false);
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf = conf;
    auto dependents = newRegistry();
    auto supervisor = new ShutdownSupervisor(null, new CompositionHost);

    composeMessageBus(app, &system, dependents, supervisor, WeakAddress.init);

    assert(app.msgbus_.bus is null, "messageBus.enabled: false must create no body");
    assert(app.msgbus_.busActorAddress.empty, "and spawn no bus actor");
    assert(!app.msgbus_.rootToken.valid(), "and mint no client token");
    assert(!dependents.contains(messageBusActorDependentId),
            "and must not register a dependent barrier it never fills");
}

@("enabled composes the root as an unattached supervisor subscribed to agents") unittest {
    auto system = makeSystem();
    scope (exit)
        system.shutdown();
    auto conf = configWithBus(true);
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf = conf;
    auto dependents = newRegistry();
    auto supervisor = new ShutdownSupervisor(null, new CompositionHost);

    composeMessageBus(app, &system, dependents, supervisor, WeakAddress.init);

    auto bus = app.msgbus_.bus;
    assert(bus !is null, "enabled must compose the body");
    assert(!app.msgbus_.busActorAddress.empty, "and spawn the bus actor");
    assert(app.msgbus_.rootToken.valid(),
            "and mint the root's client token for the agent's own client");

    // Reading the body from this thread is safe here: the live actor only writes `self_` in onSpawn, and with every endpoint empty nothing these calls run reads it.
    auto snapshot = bus.query();
    assert(snapshot.participants.length == 1,
            "exactly one participant, got " ~ snapshot.participants.length.to!string);
    auto root = snapshot.participants[0];
    assert(root.id == conf.messageBus.rootId, "the root id comes from the config: " ~ root.id);
    assert(root.role == BusRole.supervisor, "the root registers as the one privileged role");
    assert(root.state == "starting", "registered with no endpoint: " ~ root.state);
    assert(root.queueDepth == 0, "an empty attachment buffer on a fresh registration");

    auto topics = bus.topics();
    assert(topics.length == 1, "the grant created exactly one topic: " ~ topics.length.to!string);
    assert(topics[0].name == "agents", "the configured subscription: " ~ topics[0].name);
    assert(topics[0].kind == BusTopicKind.shared_, "a granted name becomes a shared topic");
    assert(topics[0].subscriberCount == 1, "the root is its one subscriber");

    assert(dependents.contains(messageBusActorDependentId),
            "the bus actor is a dependent with a stop port");
    assert(supervisor.watches(app.msgbus_.busActorAddress),
            "and the shutdown supervisor watches the actor it stops");
}

@("a notice to the unattached root is accepted, buffered and never handed to a sink") unittest {
    auto system = makeSystem();
    scope (exit)
        system.shutdown();
    auto conf = configWithBus(true);
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf = conf;
    auto dependents = newRegistry();
    auto supervisor = new ShutdownSupervisor(null, new CompositionHost);
    composeMessageBus(app, &system, dependents, supervisor, WeakAddress.init);

    auto bus = app.msgbus_.bus;
    const worker = registered(bus);
    auto accepted = bus.send(worker, "root", JSONValue([
        "text": JSONValue("hello")
    ]));
    assert(accepted.match!((ulong id) => id == 1, _ => false),
            "the notice to the registered-but-unattached root is accepted");

    // No endpoint means no hand-over: the item waits in the attachment buffer and the delivery sink was never called.
    assert(!bus.log().delivered(1), "nothing was handed over, so no sink call was made");
    auto snapshot = bus.query();
    assert(snapshot.participants.length == 2, "the worker joined the root");
    bool sawRoot;
    foreach (row; snapshot.participants) {
        if (row.id != "root")
            continue;
        sawRoot = true;
        assert(row.state == "starting", "still unattached: " ~ row.state);
        assert(row.queueDepth == 1,
                "the notice waits in the attachment buffer: " ~ row.queueDepth.to!string);
    }
    assert(sawRoot, "the root row is listed");
    assert(snapshot.topics.length == 1 && snapshot.topics[0].subscriberCount == 1,
            "the notice changed no topic");
}

@("actorSink answers false for a released address and delivers one busDeliver to a live stub") unittest {
    auto stubShell = ActorShell(makeAddress);
    auto stub = new SinkStub;
    implActor(stub, &stubShell);

    auto batch = oneNoticeBatch();
    assert(actorSink(stubShell.address, batch), "a live address accepts the batch");
    stubShell.process(Clock.currTime);
    assert(stub.batches.length == 1, "exactly one busDeliver reached the stub");
    assert(stub.batches[0].items.length == 1 && stub.batches[0].items[0].id == 1,
            "with the batch it was handed");

    actorPauseSink(stubShell.address, 7);
    actorResumeSink(stubShell.address);
    stubShell.process(Clock.currTime);
    stubShell.process(Clock.currTime);
    assert(stub.pauses == [7], "the pause sink puts the sweep id through busPause");
    assert(stub.resumes == 1, "the resume sink puts busResume once");

    WeakAddress released = stubShell.address;
    released.release();
    assert(!actorSink(released, batch), "a released address is refused");
    assert(!actorSink(WeakAddress.init, batch), "the empty address is refused");
}

@("composeMessageBus monitors the bus actor from the shell's address") unittest {
    auto system = makeSystem();
    scope (exit)
        system.shutdown();
    auto conf = configWithBus(true);
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf = conf;
    auto dependents = newRegistry();
    auto supervisor = new ShutdownSupervisor(null, new CompositionHost);
    auto observer = scopedActor;
    auto shell = system.spawn!ShellDownProbe(observer.address());
    composeMessageBus(app, &system, dependents, supervisor, shell.weakRef);

    // The only monitor on the bus actor is the one the composition issued from the shell address: the probe names nothing itself, so a dropped `monitor(shellAddress, busActor.weakRef)` fails this test.
    sendExit(app.msgbus_.busActorAddress, ExitReason.userShutdown);
    DownMsg down;
    assert(observer.receiveTimeout(10.dur!"seconds", (DownMsg received) {
            down = received;
        }), "the production monitor did not deliver the bus actor's Down to the shell address");
    assert(down.source == app.msgbus_.busActorAddress, "the Down names the bus actor");
}

@("shutdown with the bus enabled completes when the bus actor's Down resolves its dependent") unittest {
    // The stop path sets the process-global stop flag: serialize with the other tests that use it and leave it clear.
    lockGlobalStopTest();
    scope (exit)
        unlockGlobalStopTest();
    clearStopAgent();
    scope (exit)
        clearStopAgent();

    auto system = makeSystem();
    scope (exit)
        system.shutdown();
    auto conf = configWithBus(true);

    auto actor = new AppAgentActor(UserConfig.init,
            UserConfig.AgentChatConfig.init, &system, WeakAddress.init);
    auto port = new RecordingAgentRequestPort;
    actor.app.installActorCommandClient(new ActorCommandClient(port,
            WeakAddress.init, ActorCommandCallbacks.init, "msgbus-shutdown-test"));
    auto services = new CompositionServices(LlmConfig.init, (config,
            secondary) => null, BackendAdapters.init);
    auto mainStop = new RecordingStopPort;
    services.dependents.register(mainAgentDependentId, mainStop);
    auto supervisor = actor.prepareTestShutdownSupervisor(services);

    actor.app.llmConf = conf;
    auto observer = scopedActor;
    auto shell = system.spawn!ShellDownProbe(observer.address());
    composeMessageBus(actor.app, &system, services.dependents, supervisor, shell.weakRef);

    actor.startExit(0, ExitReason.userShutdown);
    assert(supervisor.exiting, "the shutdown began");
    const shutdownId = supervisor.shutdownId();
    actor.agentStopped(stoppedOutcome(shutdownId));
    assert(!supervisor.completed, "the bus actor still owes its stop");

    DownMsg down;
    assert(observer.receiveTimeout(10.dur!"seconds", (DownMsg received) {
            down = received;
        }), "the shell address never received the bus actor's Down");
    assert(down.source == actor.app.msgbus_.busActorAddress, "the Down names the bus actor");

    actor.onDownMessage(down);
    assert(supervisor.completed, "the bus actor's Down resolved the last dependent barrier");
    auto result = supervisor.snapshot();
    assert(result.cleanup == ShutdownCleanupKind.clean,
            "a requested exit is a final operation, " ~ "not a failure: " ~ result
                .errors.to!string);
    assert(result.dependents.length == 2, "the main agent and the bus actor are both recorded");
    foreach (record; result.dependents)
        assert(record.state == DependentState.stopped, record.userId ~ " must be stopped");
}

@("an unexpected bus actor death is not recorded as a stop") unittest {
    // `startExit` reaches the process-global stop flag: serialize with the other tests that use it and leave it clear.
    lockGlobalStopTest();
    scope (exit)
        unlockGlobalStopTest();
    clearStopAgent();
    scope (exit)
        clearStopAgent();

    auto system = makeSystem();
    scope (exit)
        system.shutdown();

    auto actor = new AppAgentActor(UserConfig.init,
            UserConfig.AgentChatConfig.init, &system, WeakAddress.init);
    auto port = new RecordingAgentRequestPort;
    actor.app.installActorCommandClient(new ActorCommandClient(port, WeakAddress.init,
            ActorCommandCallbacks.init, "msgbus-unexpected-death-test"));
    auto services = new CompositionServices(LlmConfig.init, (config,
            secondary) => null, BackendAdapters.init);
    // The main agent is registered as in production; it is not what this test drives.
    services.dependents.register(mainAgentDependentId, new RecordingStopPort);
    auto supervisor = actor.prepareTestShutdownSupervisor(services);
    actor.app.llmConf = configWithBus(true);
    composeMessageBus(actor.app, &system, services.dependents, supervisor, WeakAddress.init);

    assert(!supervisor.exiting, "no shutdown is in flight");
    DownMsg down;
    down.source = actor.app.msgbus_.busActorAddress;
    actor.onDownMessage(down);

    assert(supervisor.exiting, "an unexpected bus death starts the shell's exit");
    const outcome = services.dependents.terminalOutcome(messageBusActorDependentId);
    assert(outcome.userId == messageBusActorDependentId && outcome.state == DependentState.failed,
            "an unrequested death is not a final-operation acknowledgment: "
            ~ outcome.state.to!string);
}

version (unittest) {
    /// The participant endpoint of the shell tests: a real actor the bus's delivery contract reaches, plus the answer path a pending tool call comes back on.
    /// The actor's thread writes and the test's thread reads.
    private final class BusEndpointProbe : BusEndpoint {
        private Mutex mutex;
        private Condition changed;
        private BusBatch[] batches_;
        private ulong[] pauses_;
        private size_t resumes_;
        private ExecuteFuncResult[ulong] answers_;

        this(ProbeHandle handle) {
            handle.probe = this;
            mutex = new Mutex;
            changed = new Condition(mutex);
        }

        override void busDeliver(BusBatch batch) {
            auto copy = BusBatch(batch.items.dup); // the sender's items are borrowed
            mutex.lock();
            batches_ ~= copy;
            mutex.unlock();
            changed.notifyAll();
        }

        override void busPause(ulong sweepId) {
            mutex.lock();
            pauses_ ~= sweepId;
            mutex.unlock();
        }

        override void busResume() {
            mutex.lock();
            ++resumes_;
            mutex.unlock();
        }

        /// The bus's answer to a pending call, at the participant's endpoint.
        void toolResultDelivered(ulong callId, ExecuteFuncResult result) {
            mutex.lock();
            answers_[callId] = result;
            mutex.unlock();
            changed.notifyAll();
        }

        bool awaitDeliveries(size_t count, Duration timeout) {
            mutex.lock();
            scope (exit)
                mutex.unlock();
            auto deadline = Clock.currTime + timeout;
            while (batches_.length < count) {
                auto remaining = deadline - Clock.currTime;
                if (remaining <= Duration.zero)
                    return batches_.length >= count;
                changed.wait(remaining);
            }
            return true;
        }

        bool awaitAnswer(ulong callId, Duration timeout) {
            mutex.lock();
            scope (exit)
                mutex.unlock();
            auto deadline = Clock.currTime + timeout;
            while ((callId in answers_) is null) {
                auto remaining = deadline - Clock.currTime;
                if (remaining <= Duration.zero)
                    return (callId in answers_) !is null;
                changed.wait(remaining);
            }
            return true;
        }

        BusBatch[] batches() {
            mutex.lock();
            scope (exit)
                mutex.unlock();
            return batches_.dup;
        }

        size_t deliveryCount() {
            mutex.lock();
            scope (exit)
                mutex.unlock();
            return batches_.length;
        }
    }

    /// The object behind a probe actor: `spawn` hands back an address, not the instance, and the constructor runs on the spawning thread before the actor starts, so this is set by the time `spawn` returns.
    private final class ProbeHandle {
        BusEndpointProbe probe;
    }

    private struct SpawnedProbe {
        WeakAddress address;
        BusEndpointProbe probe;
    }

    private SpawnedProbe spawnProbe(System* system) {
        auto handle = new ProbeHandle;
        auto address = system.spawn!BusEndpointProbe(handle).weakRef;
        return SpawnedProbe(address, handle.probe);
    }

    /// The agent's side of the root capability: a client built, the way the agent's factory builds its own, from the bus actor's address and the root token on the thread that uses it.
    /// The probe endpoint stands in for the agent actor, so the probe's `attach` is the one endpoint call - through the real client protocol, exactly what the agent does itself.
    private MessageBusClient rootProbeClient(MessageBusSession session) {
        return new MessageBusClient(session.busActorAddress, session.rootToken);
    }

    private BusParticipantInfo participantRow(MessageBus bus, string id) {
        foreach (row; bus.query().participants)
            if (row.id == id)
                return row;
        assert(0, "no participant row for '" ~ id ~ "'");
        return BusParticipantInfo.init;
    }

    private ClientToken registerSubscriber(MessageBus bus, string id, WeakAddress endpoint) {
        return bus.register(id, BusRole.worker, endpoint, ["agents"], id)
            .match!((ClientToken token) => token, (BusRefusal refusal) {
                assert(0, "the test registration must succeed: " ~ formatRefusal(refusal));
                return ClientToken.init;
            });
    }

    /// One call through the probe's client queued behind whatever is in the bus mailbox.
    /// When its answer lands the actor has finished every earlier handler, so the test thread may read the body directly (`query()`, `log()`): the body has one owner - the actor - and it is between messages.
    private void awaitBusQuiet(MessageBusClient client, SpawnedProbe endpoint) {
        auto call = client.send("w-1", JSONValue(["quiet": JSONValue(true)]));
        assert(call.outcome == ToolOutcome.pending, "the barrier call must go pending: " ~ call.msg);
        assert(endpoint.probe.awaitAnswer(call.callId, 6.dur!"seconds"),
                "the barrier call must be answered");
    }

    /// The session port the self-attach test's agent starts on: one assigned session, served from memory, with an empty message list.
    private final class SelfAttachSessionPort : AgentSessionPort {
        override SessionLoadResult load(AgentSessionDescriptor descriptor) {
            SessionLoadResult result;
            result.requested = descriptor;
            result.meta.descriptor = descriptor;
            result.meta.extra = JSONValue.emptyObject;
            result.document = parseJSON(`{"messages": []}`);
            return result;
        }

        override SessionCommitResult save(AgentSessionDescriptor descriptor,
                SessionMetaSnapshot current, JSONValue document) {
            return SessionCommitResult.init;
        }

        override SessionCommitResult renameActive(AgentSessionDescriptor descriptor, string title) {
            return SessionCommitResult.init;
        }

        override SessionLoadResult createFresh() {
            return SessionLoadResult.init;
        }
    }

    /// The minimal LlmConfig the production factory builds an agent from (`makeAgentTestConfig` in llm.agent): one never-contacted model, no skills, the shipped prompt dir, and a per-test data dir for the monitor.
    private LlmConfig agentConfig(TestArea area) {
        LlmConfig conf;
        conf.disableSkills = true;
        conf.promptDir = ["llmfun/config/prompt".Path];
        conf.workArea = "llmfun/config/prompt".Path;
        CodeModelConfig codeCfg;
        codeCfg.modelName = "test-code-model";
        codeCfg.contextSize = 8192;
        conf.codeModels ~= codeCfg;
        SummaryModelConfig summaryCfg;
        summaryCfg.modelName = "test-summary-model";
        summaryCfg.contextSize = 8192;
        summaryCfg.contextChunkSize = 8192;
        conf.summaryModel = summaryCfg;
        conf.dataDir = Path(area.workArea.toString);
        return conf;
    }

    /// An owned RAG the factory can open for the spawned agent: the same throwaway probe the production-resource tests use.
    private RagAccessFactory probeRagFactory(TestArea area) {
        return new RagAccessFactory({
            return new OwnedRagAccess(new RAG(new TestEmbedder,
                RagDatabaseConfig(Path(area.workArea.toString) ~ "self-attach-probe.sqlite3",
                "self-attach probe"), null));
        });
    }

    /// What `AsyncCalleeProbe` hands its observer: the callee the shell named.
    private struct ObservedCallee {
        WeakAddress callee;
    }

    /// The agent's side of the shell's async-callee hook: forwards the callee the shell names to the test's observer actor.
    private final class AsyncCalleeProbe {
        private WeakAddress observer;

        this(WeakAddress observer) {
            this.observer = observer;
        }

        void observeAsyncCallee(WeakAddress callee) {
            dynSend(observer, "observedCallee", ObservedCallee(callee));
        }
    }
}

@(
        "a notice buffered before the root's attach reaches the probe endpoint as one batch through the client")
unittest {
    auto system = makeSystem();
    scope (exit)
        system.shutdown();
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf = configWithBus(true);
    auto dependents = newRegistry();
    auto supervisor = new ShutdownSupervisor(null, new CompositionHost);
    composeMessageBus(app, &system, dependents, supervisor, WeakAddress.init);

    auto bus = app.msgbus_.bus;
    const worker = registered(bus);
    auto endpoint = spawnProbe(&system);
    auto client = rootProbeClient(app.msgbus_);

    const sent = bus.send(worker, "root", JSONValue(["text": JSONValue("hello")]))
        .match!((ulong id) => id, (BusRefusal refusal) {
            assert(0,
                "the notice to the unattached root must be accepted: " ~ formatRefusal(refusal));
            return 0UL;
        });
    assert(endpoint.probe.deliveryCount() == 0, "nothing reaches the endpoint before the attach");
    assert(participantRow(bus, "root").state == "starting",
            "the root is unattached before the attach");

    // The probe's client stands in for the agent's own client: the one endpoint call is `client.attach`, the same message the agent sends from handleStart.
    client.attach(endpoint.address);

    assert(endpoint.probe.awaitDeliveries(1, 6.dur!"seconds"),
            "the attach must flush the buffered notice");
    auto batches = endpoint.probe.batches();
    assert(batches.length == 1, "the buffer is one hand-over: " ~ batches.length.to!string);
    assert(batches[0].items.length == 1 && batches[0].items[0].id == sent,
            "the buffered envelope arrives with its own message id");
    awaitBusQuiet(client, endpoint);
    assert(participantRow(bus, "root").state == "idle",
            "query() shows the participant attached: " ~ participantRow(bus, "root").state);
}

@("bus.wake fires through the delayed queue and the timer notice reaches the attached endpoint")
unittest {
    auto system = makeSystem();
    scope (exit)
        system.shutdown();
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf = configWithBus(true);
    auto dependents = newRegistry();
    auto supervisor = new ShutdownSupervisor(null, new CompositionHost);
    composeMessageBus(app, &system, dependents, supervisor, WeakAddress.init);

    auto bus = app.msgbus_.bus;
    const worker = registered(bus);
    auto endpoint = spawnProbe(&system);
    auto client = rootProbeClient(app.msgbus_);

    // One buffered notice is the attach's own marker: its arrival proves the attach (and the monitor it issued) was processed before the wake below.
    bus.send(worker, "root", JSONValue(["text": JSONValue("marker")]))
        .match!((ulong _) => true, (BusRefusal refusal) {
            assert(0, "the buffered marker notice must be accepted: " ~ formatRefusal(refusal));
            return false;
        });
    client.attach(endpoint.address);
    assert(endpoint.probe.awaitDeliveries(1, 6.dur!"seconds"),
            "the attach must flush the buffered notice");
    awaitBusQuiet(client, endpoint); // the attach handler has finished before the wake below

    const timerId = bus.wake(app.msgbus_.rootToken, 1, "tick")
        .match!((ulong id) => id, (BusRefusal refusal) {
            assert(0, "the wake must be accepted: " ~ formatRefusal(refusal));
            return 0UL;
        });
    assert(timerId == 1, "the first timer is id 1: " ~ timerId.to!string);

    assert(endpoint.probe.awaitDeliveries(2, 6.dur!"seconds"),
            "the timer notice must reach the attached endpoint within 6 s");
    auto batches = endpoint.probe.batches();
    assert(batches.length == 2, "the timer is a second hand-over: " ~ batches.length.to!string);
    assert(batches[1].items.length == 1, "as one notice item");
    auto item = batches[1].items[0];
    assert(item.kind == BusKind.notice && item.from.id == "root"
            && item.from.role == BusRole.supervisor, "a notice from the owner itself");
    assert(item.data["op"].str == "timer"
            && item.data["timerId"].uinteger == timerId && item.data["note"].str == "tick",
            "with the timer payload: " ~ item.data.toString);
}

@("a second attach with the root token is refused and the participant keeps its first endpoint")
unittest {
    auto system = makeSystem();
    scope (exit)
        system.shutdown();
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf = configWithBus(true);
    auto dependents = newRegistry();
    auto supervisor = new ShutdownSupervisor(null, new CompositionHost);
    composeMessageBus(app, &system, dependents, supervisor, WeakAddress.init);

    auto bus = app.msgbus_.bus;
    const worker = registered(bus);
    auto first = spawnProbe(&system);
    auto second = spawnProbe(&system);
    auto client = rootProbeClient(app.msgbus_);

    bus.send(worker, "root", JSONValue(["text": JSONValue("marker")]))
        .match!((ulong _) => true, (BusRefusal refusal) {
            assert(0, "the buffered marker notice must be accepted: " ~ formatRefusal(refusal));
            return false;
        });
    client.attach(first.address);
    assert(first.probe.awaitDeliveries(1, 6.dur!"seconds"),
            "the first attach must flush the buffer");

    // A call through the probe's client is queued behind the first `busAttach` in the bus mailbox: when its answer lands the actor is between messages and the body may be called and read directly below.
    awaitBusQuiet(client, first);

    // The body's own answer to a second attach with the same token: one refusal, no state change.
    bool refused;
    auto again = bus.attach(app.msgbus_.rootToken, second.address);
    again.match!((BusRefusal refusal) {
        refused = refusal.code == BusError.not_permitted;
        assert(refused, "the refusal is not_permitted: " ~ formatRefusal(refusal));
    }, (BusOk _) { assert(false, "a second attach must be refused"); });
    assert(refused, "a second attach is refused and the first endpoint survives");

    assert(bus.participantForAddress(first.address).match!((ParticipantId id) => id == "root",
            (BusRefusal _) => false), "the participant keeps its first endpoint");
    assert(bus.participantForAddress(second.address).match!((BusRefusal _) => true,
            (ParticipantId _) => false), "the refused endpoint is attached to nobody");

    // The first endpoint keeps receiving: a notice sent after the refusal reaches the first probe and never the second.
    bus.send(worker, "root", JSONValue(["text": JSONValue("after")]))
        .match!((ulong _) => true, (BusRefusal refusal) {
            assert(0,
                "the notice to the still-attached root must be accepted: " ~ formatRefusal(refusal));
            return false;
        });
    assert(first.probe.awaitDeliveries(2, 6.dur!"seconds"),
            "the first endpoint keeps receiving after the refused attach");
    assert(second.probe.deliveryCount() == 0, "the second endpoint received nothing");

    size_t attachments;
    foreach (diagnostic; bus.log().diagnostics())
        if (diagnostic.kind == BusDiagnosticKind.endpointAttached)
            ++attachments;
    assert(attachments == 1, "the refused attach recorded nothing: " ~ attachments.to!string);
}

@("observeBusForAgent with messageBus.enabled: false is a no-op") unittest {
    auto system = makeSystem();
    scope (exit)
        system.shutdown();
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf = configWithBus(false);
    auto dependents = newRegistry();
    auto supervisor = new ShutdownSupervisor(null, new CompositionHost);
    composeMessageBus(app, &system, dependents, supervisor, WeakAddress.init);
    assert(app.msgbus_.bus is null && !app.msgbus_.rootToken.valid());

    auto endpoint = spawnProbe(&system);
    observeBusForAgent(app, endpoint.address);

    assert(app.msgbus_.busActorAddress.empty, "no bus actor exists to observe");
    assert(endpoint.probe.deliveryCount() == 0,
            "a disabled bus observes nothing and delivers nothing");
}

@("observeBusForAgent names the session's bus actor as the agent's async callee") unittest {
    auto system = makeSystem();
    scope (exit)
        system.shutdown();
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf = configWithBus(true);
    auto dependents = newRegistry();
    auto supervisor = new ShutdownSupervisor(null, new CompositionHost);
    composeMessageBus(app, &system, dependents, supervisor, WeakAddress.init);

    auto observer = scopedActor;
    auto probe = system.spawn!AsyncCalleeProbe(observer.address());
    observeBusForAgent(app, probe.weakRef);

    WeakAddress seen;
    assert(observer.receiveTimeout(6.dur!"seconds", (ObservedCallee observed) {
            seen = observed.callee;
        }), "the agent must receive observeAsyncCallee");
    assert(seen == app.msgbus_.busActorAddress, "the async callee named is the session's bus actor");
}

@("killing the attached agent actor publishes one agent_exited and leaves no replacement")
unittest {
    auto system = makeSystem();
    scope (exit)
        system.shutdown();
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf = configWithBus(true);
    auto dependents = newRegistry();
    auto supervisor = new ShutdownSupervisor(null, new CompositionHost);
    composeMessageBus(app, &system, dependents, supervisor, WeakAddress.init);

    auto bus = app.msgbus_.bus;
    const worker = registered(bus);
    auto endpoint = spawnProbe(&system);
    auto client = rootProbeClient(app.msgbus_);
    auto witness = spawnProbe(&system);
    const witnessToken = registerSubscriber(bus, "witness", witness.address);

    bus.send(worker, "root", JSONValue(["text": JSONValue("marker")]))
        .match!((ulong _) => true, (BusRefusal refusal) {
            assert(0, "the buffered marker notice must be accepted: " ~ formatRefusal(refusal));
            return false;
        });
    client.attach(endpoint.address);
    assert(endpoint.probe.awaitDeliveries(1, 6.dur!"seconds"), "the attach must flush the buffer");

    sendExit(endpoint.address, ExitReason.kill);

    assert(witness.probe.awaitDeliveries(1, 6.dur!"seconds"),
            "the bus must publish agent_exited to the agents-topic subscriber");
    auto events = witness.probe.batches();
    assert(events.length == 1, "one hand-over: " ~ events.length.to!string);
    assert(events[0].items.length == 1
            && events[0].items[0].data["op"].str == "agent_exited", "the exit event names the op");
    assert(events[0].items[0].data["agentId"].str == "root", "and the agent that exited");

    // The witness's own call is queued behind the death handler: its answer proves the bus finished the death before this thread reads the body.
    auto witnessClient = new MessageBusClient(app.msgbus_.busActorAddress, witnessToken);
    witnessClient.attach(witness.address);
    auto after = witnessClient.send("w-1", JSONValue(["n": JSONValue(1)]));
    assert(after.outcome == ToolOutcome.pending, "the witness's call goes pending");
    assert(witness.probe.awaitAnswer(after.callId, 6.dur!"seconds"),
            "the death handler ran to completion");

    auto snapshot = bus.query();
    foreach (row; snapshot.participants)
        assert(row.id != "root", "the dead participant is not re-registered");
    assert(snapshot.participants.length == 2,
            "no replacement participant appeared: " ~ snapshot.participants.length.to!string);
    size_t exits;
    foreach (diagnostic; bus.log().diagnostics())
        if (diagnostic.kind == BusDiagnosticKind.agentExited)
            ++exits;
    assert(exits == 1, "exactly one agent_exited: " ~ exits.to!string);
}

@(
        "a spawned AgentActor attaches the root to its own address in handleStart, with no shell-side attach")
unittest {
    auto area = testArea("msgbus_agent_self_attach");
    scope (exit)
        area.cleanup();
    auto system = makeSystem();
    scope (exit)
        system.shutdown();
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf = configWithBus(true);
    auto dependents = newRegistry();
    auto supervisor = new ShutdownSupervisor(null, new CompositionHost);
    composeMessageBus(app, &system, dependents, supervisor, WeakAddress.init);

    auto bus = app.msgbus_.bus;
    const worker = registered(bus);
    auto witness = spawnProbe(&system);

    // A notice to root sent before the agent exists waits in the attachment buffer. The agent's own attach is what flushes it.
    const buffered = bus.send(worker, "root",
            JSONValue(["text": JSONValue("buffered")])).match!((ulong id) => id,
            (BusRefusal refusal) {
        assert(0, "the notice to the unattached root must be accepted: " ~ formatRefusal(refusal));
        return 0UL;
    });
    assert(!bus.log().delivered(buffered), "nothing is handed over before the agent attaches");

    // The production factory the shell builds from the session: the bus actor's address and the root's token, nothing else about the bus. It builds the agent's one client on the agent's thread.
    auto factory = new StandardAgentResourceFactory(probeRagFactory(area),
            null, null, app.msgbus_.busActorAddress, app.msgbus_.rootToken);
    auto sessions = new SelfAttachSessionPort;
    AgentBootstrap bootstrap;
    bootstrap.agentId = "main";
    bootstrap.initialSession = AgentSessionDescriptor("self-attach-session",
            "/tmp/self-attach-session.json");
    bootstrap.config = agentConfig(area);
    auto host = scopedActor;
    auto agent = system.spawn!AgentActor(factory, sessions, bootstrap, host.address()).weakRef;

    AgentBootstrapReady ready;
    assert(host.receiveTimeout(6.dur!"seconds", (AgentBootstrapReady value) {
            ready = value;
        }), "the spawned agent must start and publish ready");
    assert(ready.state == AgentLifecycleState.waiting, "the agent started: " ~ ready.error);

    // The witness's call is queued behind the agent's own `busAttach` in the bus mailbox: when its answer lands the bus has processed that attach, so the body may be read directly below. No shell-side attach was called anywhere.
    auto witnessClient = new MessageBusClient(app.msgbus_.busActorAddress, worker);
    witnessClient.attach(witness.address);
    auto barrier = witnessClient.send("root", JSONValue([
        "quiet": JSONValue(true)
    ]));
    assert(barrier.outcome == ToolOutcome.pending, "the witness call goes pending: " ~ barrier.msg);
    assert(witness.probe.awaitAnswer(barrier.callId, 6.dur!"seconds"),
            "the witness answer proves the agent's attach was processed");

    assert(participantRow(bus, "root").state == "idle",
            "query() shows the root attached: " ~ participantRow(bus, "root").state);
    assert(bus.participantForAddress(agent).match!((ParticipantId id) => id == "root",
            (BusRefusal _) => false), "the root's endpoint is the agent's own address");
    assert(bus.log().delivered(buffered),
            "the buffered notice was flushed by the agent's own attach");
}
