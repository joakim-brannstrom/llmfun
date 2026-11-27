/// Composition-root RAG startup, backend lifetime, and dependent ownership classification.
module llm.composition_services;

import std.sumtype : match;

import my.path : Path;

import llm.config : EmbedConfig, LlmConfig, LocalEmbedConfig, RagDatabaseConfig,
    RemoteEmbedConfig, ServerConfig;
import llm.rag.access : DependentRecord, DependentState, DependentStopPort,
    OwnedRagAccess, RagAccessFactory, ServiceLifetimeRegistry, ownedRagBootstrap;

alias RagOwnerOpener = OwnedRagAccess delegate(LlmConfig config, bool openSecondary);

struct BackendAdapters {
    void delegate() initialize;
    void delegate() finalize;
    bool alreadyInitialized;
}

enum DependentResourceClass {
    mainAgent,
    memoryTier,
    autoOptimize,
    pipelineInvocation,
    dialogueReasoningWorker,
    dropRagSync,
    localBackendUsers,
    remoteBackendUsers
}

struct DependentClassInfo {
    DependentResourceClass resourceClass;
    string userId;
    string owner;
    string concurrency;
    string finalDestroyer;
}

enum mainAgentDependentId = "agent.main";
enum schemaPreparationDependentId = "rag.schema.preparation";

private final class SchemaPreparationStopPort : DependentStopPort {
    override void requestStop(string shutdownId) {
        throw new Exception("schema preparation must already have a terminal outcome");
    }
}

enum memoryTierDependentId = "memory-tier";
enum autoOptimizeDependentId = "auto-optimize";
enum pipelineInvocationDependentPrefix = "pipeline.";
enum dialogueReasoningWorkerDependentId = "dialogue-reasoning-worker";
enum dropRagSyncDependentId = "drop-rag-sync";
enum localBackendUsersDependentId = "backend.local.users";
enum remoteBackendUsersDependentId = "backend.remote.users";

DependentClassInfo[] dependentClassifications() {
    return [
        DependentClassInfo(DependentResourceClass.mainAgent, mainAgentDependentId,
                "AgentActor execution path, including tools, prompt, session, monitor and index clients",
                "One owner-local RAG and active-session writer on the agent strand",
                "AgentActor drains indices, closes its RAG and acknowledges after the last operation"),
        DependentClassInfo(DependentResourceClass.memoryTier, memoryTierDependentId,
                "MemoryTierActor", "One independently opened RAG on its actor strand",
                "MemoryTierActor closes after its final pass, then acknowledges"),
        DependentClassInfo(DependentResourceClass.autoOptimize, autoOptimizeDependentId,
                "AutoOptimizeActor", "One primary-only RAG for one delayed check",
                "AutoOptimizeActor closes after the check, then acknowledges"),
        DependentClassInfo(DependentResourceClass.pipelineInvocation,
                pipelineInvocationDependentPrefix ~ "<invocation>",
                "One synchronous pipeline invocation",
                "Invocation-private RAG, DB connections, embedder and monitor",
                "The invocation closes after its graph and fence, then acknowledges"),
        DependentClassInfo(DependentResourceClass.dialogueReasoningWorker,
                dialogueReasoningWorkerDependentId, "DialogueWorkerActor and its summarization jobs",
                "Worker-private DB/embedder resources and existing shared reasoning worker channel",
                "The agent drains its client; worker terminal acknowledgment precedes backend finalization"),
        DependentClassInfo(DependentResourceClass.dropRagSync, dropRagSyncDependentId,
                "DropRagActor", "Independent destination RAG and embedder on its worker strand",
                "DropRagActor closes its independent resources after its final operation"),
        DependentClassInfo(DependentResourceClass.localBackendUsers, localBackendUsersDependentId,
                "Composition root process backend with owner-local contexts",
                "Cached base model is root-lifetime; every owner uses a separate llama context",
                "Each owner closes its context; root deinitializes llama only after all barriers"),
        DependentClassInfo(DependentResourceClass.remoteBackendUsers,
                remoteBackendUsersDependentId, "Each execution owner for remote client state",
                "Independent synchronous clients and configured remote concurrency",
                "Owners finish requests and close local resources before root finalization")
    ];
}

/// Root services retain configuration and adapters, never an operational primary RAG.
final class CompositionServices {
    private LlmConfig bootstrap_;
    private RagOwnerOpener opener_;
    private BackendAdapters backends_;
    private RagAccessFactory ragFactory_;
    private ServiceLifetimeRegistry dependents_;
    private bool backendInitialized_;
    private bool prepared_;
    private bool privateInMemory_;

    this(LlmConfig conf, RagOwnerOpener opener, BackendAdapters backends = BackendAdapters.init)
    in (opener !is null) {
        bootstrap_ = ownedRagBootstrap(conf);
        opener_ = opener;
        backends_ = backends;
        backendInitialized_ = backends.alreadyInitialized;
        auto open = opener_;
        auto bootstrap = bootstrap_;
        ragFactory_ = new RagAccessFactory(() => open(bootstrap, true), mainAgentDependentId);
        dependents_ = new ServiceLifetimeRegistry(ragFactory_, backends.finalize);
    }

    /// Prepare the primary before any independently executing factory consumer is spawned.
    void preparePersistentSchema() {
        if (prepared_)
            return;
        if (dependents_.backendFinalized() || ragFactory_.finalDestructionStarted())
            throw new Exception("cannot prepare RAG schema after final destruction began");
        if (!backendInitialized_) {
            if (backends_.initialize !is null)
                backends_.initialize();
            backendInitialized_ = true;
        }

        const prior = dependents_.terminalOutcome(schemaPreparationDependentId);
        if (prior.userId.length) {
            if (prior.state == DependentState.stopped) {
                prepared_ = true;
                return;
            }
            throw new Exception("primary RAG schema preparation previously failed: " ~ prior.error);
        }
        dependents_.register(schemaPreparationDependentId, new SchemaPreparationStopPort);
        auto lease = ragFactory_.acquireExternal(schemaPreparationDependentId);
        OwnedRagAccess owner;
        string operationError;
        try {
            owner = opener_(bootstrap_, false);
            if (owner is null)
                throw new Exception("could not create the RAG schema-preparation owner");
            lease.markOpen();
            if (owner.getDatabaseInfo().length == 0)
                throw new Exception("primary RAG schema preparation produced no database");
            privateInMemory_ = owner.isPrimaryInMemory();
        } catch (Exception e) {
            operationError = e.msg.idup;
        }
        const closeError = lease.close(() {
            if (owner !is null)
                owner.close();
        }, operationError, operationError.length == 0);
        if (closeError.length)
            throw new Exception("primary RAG schema preparation failed: " ~ closeError);
        prepared_ = true;
    }

    RagAccessFactory ragFactory() {
        if (!prepared_)
            throw new Exception("persistent RAG schema preparation must precede factory consumers");
        return ragFactory_;
    }

    ServiceLifetimeRegistry dependents() {
        return dependents_;
    }

    LlmConfig ragBootstrap() {
        return ownedRagBootstrap(bootstrap_);
    }

    bool primaryIsPrivateInMemory() const @safe nothrow {
        return privateInMemory_;
    }

    void beginFinalDestruction(string shutdownId) {
        dependents_.beginFinalDestruction(shutdownId);
    }

    void destroyAfterBarriers() {
        dependents_.destroyAfterBarriers();
    }

    size_t outstandingOwnerClosures() {
        return ragFactory_.outstandingOwners();
    }

    bool dependentBarriersResolved() {
        return dependents_.allResolved();
    }

    bool dependentBarriersClean() {
        return dependents_.allStopped();
    }

    void allowDegradedFinalization(string reason) {
        dependents_.allowDegradedFinalization(reason);
    }

    bool backendFinalized() {
        return dependents_.backendFinalized();
    }

    DependentRecord[] snapshot() {
        return dependents_.snapshot();
    }
}

version (unittest) {
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;
    import std.algorithm : canFind;
    import std.exception : collectException;

    import llm.config : RagConfig;
    import llm.rag.rag : Document, Offset, Origin, RAG, Topic;
    import my.path : AbsolutePath;
    import llm.test_util : testArea;
    import llm.test_util : TestEmbedder;

    private final class TestStopPort : DependentStopPort {
        string[] shutdownIds;
        string failure;

        void requestStop(string shutdownId) {
            shutdownIds ~= shutdownId.idup;
            if (failure.length)
                throw new Exception(failure);
        }
    }

    private final class SchemaCloseTestRag : RAG {
        private bool failClose;

        this(AbsolutePath path, bool failClose) {
            super(new TestEmbedder, RagDatabaseConfig(path, "schema close test"), null);
            this.failClose = failClose;
        }

        override void destroy() @trusted {
            if (failClose)
                throw new Exception("injected schema close failure");
            super.destroy();
        }
    }

    private LlmConfig compositionTestConfig(string area) {
        LlmConfig conf;
        conf.embedConfig = EmbedConfig(RemoteEmbedConfig(server: ServerConfig(url: "http://127.0.0.1:0", promptUrl: "prompt-original",
                jsonFields: `{"original":true}`), modelName: "test-original", documentPrefix: "document-original",
                queryPrefix: "query-original", dimensions: 8));
        conf.ragPrimary = RagDatabaseConfig(Path(area ~ "/primary.sqlite3"), "original primary");
        conf.ragSecondary["first"] = [
            RagDatabaseConfig(Path(area ~ "/secondary.sqlite3"), "original secondary")
        ];
        conf.ragConfig = RagConfig(windowOverlapPercent: 10);
        conf.ragConfig.busyTimeoutMs = 2000;
        return conf;
    }

    private struct MutableIdentity {
        char[] storage;
        string view;
    }

    private MutableIdentity mutableIdentity(string value) @trusted {
        auto copy = value.idup;
        return MutableIdentity(cast(char[]) copy, copy);
    }

    private final class OpenPairGate {
        private Mutex mutex;
        private Condition changed;
        private int arrivals;
        private bool released;

        this() {
            mutex = new Mutex;
            changed = new Condition(mutex);
        }

        void awaitPair() {
            synchronized (mutex) {
                ++arrivals;
                changed.notifyAll();
                if (arrivals == 2)
                    released = true;
                while (!released)
                    changed.wait();
            }
        }

        void awaitFirst() {
            synchronized (mutex) {
                while (arrivals == 0)
                    changed.wait();
            }
        }
    }
}

@("root configuration and dependent snapshots are deeply owned values")
unittest {
    auto conf = compositionTestConfig("configuration-value-path");
    const originalPrimary = conf.ragPrimary.path.toString;
    const originalSecondary = conf.ragSecondary["first"][0].path.toString;
    auto services = new CompositionServices(conf, (config, secondary) => null);
    assert(collectException(services.ragFactory()) !is null);
    assert(collectException(services.preparePersistentSchema()) !is null);

    auto embeddedRemote = conf.embedConfig.match!((RemoteEmbedConfig value) => value,
            (LocalEmbedConfig _) => RemoteEmbedConfig.init);
    conf.ragPrimary.path = Path("changed-primary");
    conf.ragPrimary.description = "changed primary";
    conf.ragSecondary["first"][0].path = Path("changed-secondary");
    conf.ragSecondary["first"][0].description = "changed secondary";
    embeddedRemote.modelName = "changed-model";
    embeddedRemote.server.jsonFields = "changed-json";
    conf.embedConfig = EmbedConfig(embeddedRemote);

    auto first = services.ragBootstrap();
    assert(first.ragPrimary.path.toString == originalPrimary);
    assert(first.ragSecondary["first"][0].path.toString == originalSecondary);
    auto firstRemote = first.embedConfig.match!((RemoteEmbedConfig value) => value,
            (LocalEmbedConfig _) => RemoteEmbedConfig.init);
    assert(firstRemote.modelName == "test-original");
    assert(firstRemote.server.jsonFields == `{"original":true}`);
    first.ragPrimary.path = Path("client-primary");
    first.ragSecondary["first"][0].path = Path("client-secondary");
    firstRemote.modelName = "client-model";
    first.embedConfig = EmbedConfig(firstRemote);
    auto second = services.ragBootstrap();
    auto secondRemote = second.embedConfig.match!((RemoteEmbedConfig value) => value,
            (LocalEmbedConfig _) => RemoteEmbedConfig.init);
    assert(second.ragPrimary.path.toString == originalPrimary);
    assert(second.ragSecondary["first"][0].path.toString == originalSecondary);
    assert(secondRemote.modelName == "test-original");

    auto classifications = dependentClassifications();
    assert(classifications.length == DependentResourceClass.max + 1);
    classifications[0].userId = "client mutation";
    classifications[0].owner = "client mutation";
    auto fresh = dependentClassifications();
    assert(fresh[0].userId == mainAgentDependentId);
    assert(fresh[0].owner != "client mutation");
    foreach (classification; fresh) {
        assert(classification.userId.length && classification.owner.length);
        assert(classification.concurrency.length && classification.finalDestroyer.length);
    }
}

@("stop failures stay failed until an explicitly degraded destructive finalization")
unittest {
    int openCalls;
    auto factory = new RagAccessFactory(() { ++openCalls; return null; });
    size_t finalizations;
    auto registry = new ServiceLifetimeRegistry(factory, () { ++finalizations; });
    auto stoppedPort = new TestStopPort;
    auto failingPort = new TestStopPort;
    failingPort.failure = "injected stop failure";
    registry.register("a-stopped", stoppedPort);
    registry.register("b-failed", failingPort);
    assert(collectException(registry.register("a-stopped", new TestStopPort)) !is null);
    registry.recordStopped("a-stopped");
    assert(collectException(registry.destroyAfterBarriers()) !is null);
    assert(collectException(registry.beginFinalDestruction("shutdown-failure")) !is null);
    assert(stoppedPort.shutdownIds.length == 0);
    assert(failingPort.shutdownIds == ["shutdown-failure"]);
    assert(factory.finalDestructionStarted());
    assert(collectException(factory.open()) !is null && openCalls == 0);
    auto state = registry.snapshot();
    assert(state.length == 2);
    assert(state[0].userId == "a-stopped" && state[0].state == DependentState.stopped);
    assert(state[1].userId == "b-failed" && state[1].state == DependentState.failed);
    assert(state[1].error.canFind("injected stop failure"));
    assert(!registry.allStopped());
    assert(collectException(registry.destroyAfterBarriers()) !is null);
    assert(finalizations == 0);
    registry.allowDestructiveFinalization("operator-approved hard kill with unconfirmed cleanup");
    registry.destroyAfterBarriers();
    assert(finalizations == 1 && registry.backendFinalized());
    assert(registry.destructiveReason().canFind("hard kill"));
    state[1].error = "client mutation";
    assert(registry.snapshot()[1].error.canFind("injected stop failure"));
}

@("caller-pending RAG creation blocks stopped acknowledgment until the open attempt completes")
unittest {
    auto gate = new OpenPairGate;
    auto factory = new RagAccessFactory(() { gate.awaitPair(); return null; }, mainAgentDependentId);
    size_t finalizations;
    auto registry = new ServiceLifetimeRegistry(factory, () { ++finalizations; });
    auto port = new TestStopPort;
    registry.register(mainAgentDependentId, port);
    auto opener = new Thread({ factory.open(); });
    opener.start();
    scope (exit) {
        gate.awaitPair();
        opener.join();
    }
    gate.awaitFirst();
    assert(factory.outstandingOwners() == 1);
    assert(collectException(registry.recordStopped(mainAgentDependentId)) !is null);
    registry.beginFinalDestruction("shutdown-owner-barrier");
    assert(port.shutdownIds == ["shutdown-owner-barrier"]);
    assert(collectException(registry.recordStopped(mainAgentDependentId)) !is null);
    assert(collectException(registry.destroyAfterBarriers()) !is null);
    assert(finalizations == 0);
    gate.awaitPair();
    opener.join();
    assert(factory.openedOwners() == 0 && factory.outstandingOwners() == 0);
    assert(factory.closedOwners() == 0);
    registry.recordStopped(mainAgentDependentId);
    registry.recordStopped(mainAgentDependentId);
    assert(registry.snapshot()[0].state == DependentState.stopped);
    assert(collectException(factory.open(mainAgentDependentId)) !is null);
    registry.destroyAfterBarriers();
    registry.destroyAfterBarriers();
    assert(finalizations == 1);
}

@("remote owners make independent concurrent HTTP requests and close independently")
unittest {
    import std.conv : text, to;
    import std.format : format;
    import std.socket : InternetAddress, Socket, TcpSocket;
    import std.string : indexOf, strip;

    import llm.app_config : openRagOwner;

    auto listener = new TcpSocket;
    listener.bind(new InternetAddress("127.0.0.1", 0));
    listener.listen(2);
    scope (exit)
        listener.close();
    const port = (cast(InternetAddress) listener.localAddress).port;
    auto responseGate = new OpenPairGate;
    string[2] requests;
    Exception[2] serverFailures;

    void serve(Socket connection, size_t index, string body_) {
        try {
            scope (exit)
                connection.close();
            char[4096] chunk;
            char[] request;
            size_t expectedLength = size_t.max;
            while (expectedLength == size_t.max || request.length < expectedLength) {
                const received = connection.receive(chunk);
                if (received <= 0)
                    break;
                request ~= chunk[0 .. received];
                if (expectedLength == size_t.max) {
                    auto requestText = cast(string) request;
                    const headerEnd = requestText.indexOf("\r\n\r\n");
                    if (headerEnd < 0)
                        continue;
                    const lengthMarker = "Content-Length:";
                    const lengthStart = requestText.indexOf(lengthMarker);
                    assert(lengthStart >= 0);
                    const lengthEnd = requestText.indexOf("\r\n", lengthStart);
                    expectedLength = headerEnd + 4
                        + requestText[lengthStart + lengthMarker.length .. lengthEnd]
                            .strip.to!size_t;
                }
            }
            requests[index] = cast(string) request.idup;
            responseGate.awaitPair();
            const response = format("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                    ~ "Content-Length: %s\r\nConnection: close\r\n\r\n%s", body_.length, body_);
            for (size_t sent; sent < response.length;) {
                const written = connection.send(response[sent .. $]);
                assert(written > 0);
                sent += written;
            }
        } catch (Exception e) {
            serverFailures[index] = e;
        }
    }

    const body_ = `{"data":[{"embedding":[0.125,0.25,0.375,0.5,0.625,0.75,0.875,1.0]}]}`;
    Thread spawnConnection(Socket connection, size_t index) {
        const responseBody = body_;
        return new Thread({ serve(connection, index, responseBody); });
    }

    Thread[2] connections;
    auto server = new Thread({
        foreach (index; 0 .. 2) {
            connections[index] = spawnConnection(listener.accept(), index);
            connections[index].start();
        }
        foreach (connection; connections)
            connection.join();
    });
    server.start();

    auto area = testArea("composition_remote_owners");
    scope (exit)
        area.cleanup();
    auto config = compositionTestConfig(area);
    config.embedConfig.match!((RemoteEmbedConfig value) {
        value.server.url = text("http://127.0.0.1:", port);
        value.server.embedUrl = "embed";
        value.server.maxRetries = 0;
        value.server.timeoutSeconds = 10;
        config.embedConfig = EmbedConfig(value);
    }, (LocalEmbedConfig _) { assert(false); });
    size_t initializations;
    size_t finalizations;
    auto services = new CompositionServices(config, (conf,
            secondary) => openRagOwner(conf, secondary), BackendAdapters(() {
            ++initializations;
        }, () { ++finalizations; }));
    services.preparePersistentSchema();
    services.preparePersistentSchema();
    assert(initializations == 1 && finalizations == 0);
    const firstId = "pipeline.remote.first";
    const secondId = "pipeline.remote.second";
    auto firstInput = mutableIdentity(firstId);
    auto factory = services.ragFactory();
    const schemaOpenedOwners = factory.openedOwners();
    const schemaClosedOwners = factory.closedOwners();
    assert(schemaOpenedOwners == 1 && schemaClosedOwners == 1);
    auto firstPort = new TestStopPort;
    auto secondPort = new TestStopPort;
    services.dependents.register(firstInput.view, firstPort);
    services.dependents.register(secondId, secondPort);
    OwnedRagAccess[2] owners;
    scope (exit) {
        foreach (owner; owners)
            if (owner !is null)
                owner.close();
    }
    Thread[2] openerThreads;
    Exception[2] failures;
    void addAt(size_t index, string dependentId, string topic, string content) {
        try {
            openerThreads[index] = Thread.getThis;
            owners[index] = factory.open(dependentId);
            assert(owners[index]!is null);
            const added = owners[index].addAndRebuild(Document(Origin(Topic(topic)),
                    content, Offset.init), config.ragConfig);
            assert(added.chunks > 0);
        } catch (Exception e) {
            failures[index] = e;
        }
    }

    auto firstClient = new Thread({
        addAt(0, firstInput.view, "remote-alpha", "alpha remote text");
    });
    auto secondClient = new Thread({
        addAt(1, secondId, "remote-beta", "beta remote text");
    });
    firstClient.start();
    secondClient.start();
    firstClient.join();
    secondClient.join();
    server.join();
    auto first = owners[0];
    auto second = owners[1];
    assert(first !is null && second !is null && first !is second);
    assert(openerThreads[0]!is Thread.getThis && openerThreads[1]!is Thread.getThis);
    assert(openerThreads[0]!is openerThreads[1]);
    assert(factory.openedOwners() == schemaOpenedOwners + 2 && factory.outstandingOwners() == 2);
    foreach (failure; failures ~ serverFailures)
        assert(failure is null, failure is null ? "" : failure.msg);
    assert(requests[0].canFind("alpha") || requests[0].canFind("beta"));
    assert(requests[1].canFind("alpha") || requests[1].canFind("beta"));
    assert(requests[0] != requests[1]);
    assert(second.listSources("*").length == 2);
    assert(second.queryTextSearch("alpha", 2, "*").length > 0);

    assert(collectException(services.dependents.recordStopped(firstId)) !is null);
    firstInput.storage[] = 'X';
    assert(firstInput.view != firstId);
    auto retainedSnapshot = services.dependents.snapshot();
    assert(retainedSnapshot.length == 3 && retainedSnapshot[0].userId == firstId);
    assert(collectException(services.dependents.register(firstId, new TestStopPort)) !is null);
    assert(collectException(services.dependents.recordStopped(firstId)) !is null);
    first.close();
    first.close();
    services.dependents.recordStopped(firstId);
    services.dependents.recordStopped(firstId);
    assert(factory.closedOwners() == schemaClosedOwners + 1 && factory.outstandingOwners() == 1);
    assert(second.queryTextSearch("beta", 2, "*").length > 0);
    assert(collectException(services.dependents.recordStopped(secondId)) !is null);
    second.close();
    services.dependents.recordStopped(secondId);
    assert(services.dependents.allStopped());
    assert(factory.openedOwners() == schemaOpenedOwners + 2
            && factory.closedOwners() == schemaClosedOwners + 2);

    auto blockedReopen = collectException(factory.open(firstId));
    assert(blockedReopen !is null && blockedReopen.msg.canFind("explicit reopen"));
    assert(factory.openedOwners() == schemaOpenedOwners + 2 && factory.outstandingOwners() == 0);
    services.dependents.recordStopped(firstId);
    services.dependents.reopen(firstId);
    assert(!services.dependents.allStopped());
    auto replacement = factory.open(firstId);
    assert(replacement !is null && replacement !is first && replacement !is second);
    assert(replacement.listSources("*").length == 2);
    scope (exit)
        replacement.close();
    assert(factory.openedOwners() == schemaOpenedOwners + 3 && factory.outstandingOwners() == 1);
    assert(collectException(services.dependents.recordStopped(firstId)) !is null);
    assert(firstPort.shutdownIds.length == 0 && secondPort.shutdownIds.length == 0);
    services.beginFinalDestruction("shutdown-remote");
    assert(firstPort.shutdownIds == ["shutdown-remote"]);
    assert(secondPort.shutdownIds.length == 0);
    assert(collectException(services.destroyAfterBarriers()) !is null);
    assert(finalizations == 0);
    replacement.close();
    services.dependents.recordStopped(firstId);
    assert(factory.closedOwners() == schemaClosedOwners + 3 && factory.outstandingOwners() == 0);
    services.destroyAfterBarriers();
    services.destroyAfterBarriers();
    assert(services.dependents.backendFinalized());
    assert(initializations == 1 && finalizations == 1);
    assert(collectException(factory.open(firstId)) !is null);
}

@("schema preparation close outcomes participate in final owner barriers")
unittest {
    auto successPath = testArea("schema-close-success");
    auto successRaw = new SchemaCloseTestRag(successPath.AbsolutePath, false);
    auto success = new CompositionServices(LlmConfig.init, (config,
            secondary) => new OwnedRagAccess(successRaw));
    success.preparePersistentSchema();
    auto stopped = success.dependents.terminalOutcome(schemaPreparationDependentId);
    assert(stopped.state == DependentState.stopped);
    assert(success.outstandingOwnerClosures() == 0);
    assert(success.ragFactory.openedOwners() == 1);
    assert(success.ragFactory.closedOwners() == 1);

    auto failurePath = testArea("schema-close-failure");
    auto failureRaw = new SchemaCloseTestRag(failurePath.AbsolutePath, true);
    scope (exit) {
        failureRaw.failClose = false;
        failureRaw.destroy();
    }
    size_t finalizations;
    auto failure = new CompositionServices(LlmConfig.init, (config,
            secondary) => new OwnedRagAccess(failureRaw), BackendAdapters(null, () {
            ++finalizations;
        }));
    auto error = collectException(failure.preparePersistentSchema());
    assert(error !is null && error.msg.canFind("injected schema close failure"));
    auto failed = failure.dependents.terminalOutcome(schemaPreparationDependentId);
    assert(failed.state == DependentState.failed);
    assert(failure.dependentBarriersResolved());
    assert(failure.outstandingOwnerClosures() == 1);
    failure.beginFinalDestruction("shutdown-schema-close");
    failure.allowDegradedFinalization("schema close outcome is degraded");
    assert(collectException(failure.destroyAfterBarriers()) !is null);
    assert(finalizations == 0);
}
