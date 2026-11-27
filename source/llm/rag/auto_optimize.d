/// One-shot background auto-optimize check using an actor-owned RAG instance.
/// The actor arms one delayed check, opens its primary-only owner only for that
/// check, and exits after reporting the value result and closing the owner.
module llm.rag.auto_optimize;

import logger = std.logger;
import core.time : Duration, minutes;
import std.exception : collectException;
import std.sumtype : match;

import my.actor.behavior : ActorRef;
import my.actor.channel : dynDelayedSend;
import my.actor.common : ExitReason;
import my.actor.mailbox : WeakAddress;
import my.actor.msg : delay, monitor, sendExit;
import my.actor.system_msg : ExitMsg;
import my.path : Path;

import llm.common.config : EmbedConfig, LocalEmbedConfig, RemoteEmbedConfig, ServerConfig;
import llm.config : LlmConfig, RagConfig, RagDatabaseConfig;
import llm.rag.access : AutoOptimizeResult, ExternalResourceOwner,
    OwnedRagAccess, RagAccess, ownedRagBootstrap;
import llm.rag.database : timeout;

alias ownedBootstrap = ownedRagBootstrap;

class AutoOptimizeActor {
    private {
        LlmConfig llmConf_;
        long threshold_;
        long intervalMin_;
        Duration spinCeiling_;
        ActorRef self_;
        ExternalResourceOwner externalOwner_;
        WeakAddress lifetimeObserver_;
    }

    private OwnedRagAccess delegate(LlmConfig) fixtureOpenRag_;

    this(LlmConfig llmConf, long threshold, long intervalMin, Duration spinCeiling = timeout) @safe nothrow {
        llmConf_ = ownedBootstrap(llmConf);
        threshold_ = threshold;
        intervalMin_ = intervalMin;
        spinCeiling_ = spinCeiling;
    }

    this(LlmConfig llmConf, long threshold, long intervalMin, Duration spinCeiling,
            OwnedRagAccess delegate(LlmConfig) fixtureOpenRag) @safe nothrow {
        this(llmConf, threshold, intervalMin, spinCeiling);
        fixtureOpenRag_ = fixtureOpenRag;
    }

    this(LlmConfig llmConf, long threshold, long intervalMin, Duration spinCeiling,
            ExternalResourceOwner externalOwner, WeakAddress lifetimeObserver) @safe nothrow {
        this(llmConf, threshold, intervalMin, spinCeiling);
        externalOwner_ = externalOwner;
        lifetimeObserver_ = lifetimeObserver;
    }

    private OwnedRagAccess openRagAccess() {
        import llm.app_config : createRag;

        if (fixtureOpenRag_ !is null)
            return fixtureOpenRag_(llmConf_);
        auto raw = createRag(llmConf_, openSecondary: false);
        return raw is null ? null : new OwnedRagAccess(raw);
    }

    void onSpawn(ActorRef self) @safe {
        self_ = self;
        if (externalOwner_ !is null && !lifetimeObserver_.empty)
            monitor(lifetimeObserver_, self.address);
        logger.tracef("auto-optimize actor started (threshold=%s, interval=%s min)",
                threshold_, intervalMin_);
        dynDelayedSend(self_.address, delay(intervalMin_.minutes), "check");
    }

    void onExit(ExitMsg _) {
        scope (exit) {
            if (!self_.address.empty)
                self_.forceShutdown();
        }
        if (externalOwner_ is null)
            return;
        string error;
        closeExternalOwner(null, error);
        if (error.length)
            logger.errorf("auto-optimize cleanup failed: %s", error).collectException;
    }

    void check() {
        report(checkAndMaybeOptimize());
        sendExit(self_.address, ExitReason.userShutdown);
    }

    private AutoOptimizeResult checkAndMaybeOptimize(RagAccess access) {
        if (access is null)
            return AutoOptimizeResult(false, false, "auto-optimize failed: no RAG access");
        return access.autoOptimize(threshold_, spinCeiling_);
    }

    private AutoOptimizeResult checkAndMaybeOptimize() nothrow {
        AutoOptimizeResult result;
        OwnedRagAccess owned;
        try {
            owned = openRagAccess();
            if (externalOwner_ !is null && owned !is null)
                externalOwner_.markOpen();
            if (owned is null)
                result.error = "auto-optimize failed: could not create an owner-local RAG";
            else if (owned.getDatabaseInfo().length == 0)
                result.error = "auto-optimize failed: primary RAG database is unavailable";
            else if (owned.isPrimaryInMemory())
                result.error
                    = "auto-optimize skipped: persistent primary opened as private in-memory RAG";
            else
                result = checkAndMaybeOptimize(owned);
        } catch (Exception e) {
            result = AutoOptimizeResult(false, false, "auto-optimize check failed: " ~ e.msg);
        }

        if (externalOwner_ !is null) {
            closeExternalOwner(owned, result.error);
            if (result.error.length)
                result.optimized = false;
        } else if (owned !is null) {
            try
                owned.close();
            catch (Exception e) {
                result.optimized = false;
                const closeError = "RAG close failed: " ~ e.msg;
                result.error = result.error.length ? result.error ~ "; " ~ closeError : closeError;
            }
        }
        return result;
    }

    private void closeExternalOwner(OwnedRagAccess owned, ref string error) nothrow {
        try
            error = externalOwner_.close(() {
                if (owned !is null)
                    owned.close();
            }, error);
        catch (Exception e) {
            const accountingError = "RAG close accounting failed: " ~ e.msg;
            error = error.length ? error ~ "; " ~ accountingError : accountingError;
        }
    }

    private void report(AutoOptimizeResult result) nothrow {
        if (result.error.length) {
            logger.errorf("auto-optimize check failed: %s", result.error).collectException;
        } else if (result.optimized) {
            logger.info("auto-optimize completed and reset the write counter").collectException;
        } else {
            logger.trace("auto-optimize check below threshold").collectException;
        }
    }
}

version (unittest) {
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import std.algorithm : canFind;
    import std.conv : to;
    import std.file : exists;

    import miniorm : Miniorm;
    import my.actor : makeSystem, monitor;
    import my.actor.channel : dynSend;
    import my.actor.system_msg : DownMsg;
    import my.optional : None, hasValue;
    import my.path : AbsolutePath;

    import llm.rag.database : Database, openDatabase;
    import llm.rag.optimize_counter : readOptimizeCounter;
    import llm.rag.rag : RAG, Document, Origin, Topic, addToDatabase;
    import llm.test_util : TestEmbedder, testArea;

    private LlmConfig testConfig(AbsolutePath path, long busyTimeoutMs = 100) {
        LlmConfig conf;
        conf.embedConfig = EmbedConfig(RemoteEmbedConfig(server: ServerConfig(url: "http://127.0.0.1:0"),
                modelName: "test", dimensions: 8));
        conf.ragPrimary = RagDatabaseConfig(Path(path.toString), "auto-optimize test primary");
        conf.ragConfig = RagConfig(windowOverlapPercent: 10);
        conf.ragConfig.busyTimeoutMs = busyTimeoutMs;
        return conf;
    }

    private OwnedRagAccess openTestOwner(LlmConfig conf) {
        return new OwnedRagAccess(new RAG(new TestEmbedder, conf.ragPrimary, null, conf.ragConfig));
    }

    private Database buildDb(AbsolutePath path, long writes) {
        auto dbOpt = openDatabase(path, "test", 8, readOnly: false);
        assert(dbOpt.hasValue, "test primary must open");
        auto db = dbOpt.match!((Database value) => value, (None _) => Database.init);
        auto embedder = new TestEmbedder;
        scope (exit)
            embedder.destroy();
        size_t nBatch;
        foreach (i; 0 .. writes) {
            auto doc = Document(Origin(Topic("t" ~ i.to!string)),
                    "sample text " ~ i.to!string ~ " for the auto-optimize test");
            auto added = addToDatabase(db, embedder, doc,
                    RagConfig(windowOverlapPercent: 10), nBatch);
            assert(added.chunks > 0);
        }
        db.fts5Rebuild();
        return db;
    }

    private Database openScratch(AbsolutePath path) {
        auto dbOpt = openDatabase(path, "test", 8, readOnly: false);
        assert(dbOpt.hasValue, "verification connection must open");
        return dbOpt.match!((Database value) => value, (None _) => Database.init);
    }

    private long readBusyTimeout(ref Database db) {
        auto stmt = db.prepare("PRAGMA busy_timeout");
        foreach (ref row; stmt.get.execute)
            return row.peek!long(0);
        return -1;
    }

    private long counterStrict(ref Miniorm db) {
        auto stmt = db.prepare("SELECT count FROM OptimizeCounterTbl");
        foreach (ref row; stmt.get.execute)
            return row.peek!long(0);
        assert(0, "OptimizeCounterTbl must contain one row");
    }

    private final class AutoLifecycleGate {
        private enum Stage {
            none = 0,
            opened = 1,
            closed = 2,
            terminated = 3
        }

        private Mutex mutex;
        private Condition changed;
        private Stage stage;

        this() {
            mutex = new Mutex;
            changed = new Condition(mutex);
        }

        private void mark(Stage target) {
            synchronized (mutex) {
                assert(stage < target, "lifecycle events must arrive in order");
                stage = target;
                changed.notifyAll();
            }
        }

        private bool await(Stage target) {
            synchronized (mutex) {
                while (stage < target) {
                    if (!changed.wait(5.seconds))
                        return stage >= target;
                }
                return true;
            }
        }

        void markOpened() {
            mark(Stage.opened);
        }

        void markClosed() {
            mark(Stage.closed);
        }

        void markTerminated() {
            mark(Stage.terminated);
        }

        bool awaitOpened() {
            return await(Stage.opened);
        }

        bool awaitClosed() {
            return await(Stage.closed);
        }

        bool awaitTerminated() {
            return await(Stage.terminated);
        }
    }

    private final class AutoTerminationObserver {
        private AutoLifecycleGate gate_;

        this(AutoLifecycleGate gate) {
            gate_ = gate;
        }

        void onDownMessage(DownMsg _) {
            gate_.markTerminated();
        }

        void ping() {
        }
    }

    private final class AutoObservedRag : RAG {
        private AutoLifecycleGate gate_;
        private bool closed_;

        this(LlmConfig conf, AutoLifecycleGate gate) {
            super(new TestEmbedder, conf.ragPrimary, null, conf.ragConfig);
            gate_ = gate;
        }

        override void destroy() @trusted {
            if (closed_)
                return;
            super.destroy();
            closed_ = true;
            gate_.markClosed();
        }
    }

    private final class AutoOwnerFactory {
        private AutoLifecycleGate gate_;
        size_t openCount;
        Thread openThread;

        this(AutoLifecycleGate gate) {
            gate_ = gate;
        }

        OwnedRagAccess open(LlmConfig conf) {
            ++openCount;
            openThread = Thread.getThis;
            gate_.markOpened();
            return new OwnedRagAccess(new AutoObservedRag(conf, gate_));
        }
    }

}

@("threshold sequence optimizes only the private primary and preserves the corpus")
unittest {
    auto area = testArea("auto_optimize_threshold");
    scope (exit)
        area.cleanup();
    auto path = (area ~ "p.db").AbsolutePath;
    auto secondaryPath = (area ~ "secondary.db").AbsolutePath;
    auto primary = buildDb(path, 1);
    primary.destroy();
    auto secondary = buildDb(secondaryPath, 1);
    secondary.destroy();

    auto conf = testConfig(path);
    auto originalDescription = conf.ragPrimary.description.idup;
    conf.ragPrimary.description = originalDescription;
    conf.ragSecondary = [
        "secondary": [
            RagDatabaseConfig(Path(secondaryPath.toString), "untouched secondary")
        ]
    ];
    OwnedRagAccess delegate(LlmConfig) openOwner = (ownedConf) => openTestOwner(ownedConf);
    auto actor = new AutoOptimizeActor(conf, 2, 1, 200.msecs, openOwner);
    assert(actor.llmConf_.ragPrimary.description.ptr != originalDescription.ptr);

    const below = actor.checkAndMaybeOptimize();
    assert(!below.attempted && !below.optimized && below.error.length == 0);
    auto verification = openScratch(path);
    assert(readOptimizeCounter(verification.db) == 1);
    verification.db.run("UPDATE OptimizeCounterTbl SET count = 2");
    verification.destroy();

    const completed = actor.checkAndMaybeOptimize();
    assert(completed.attempted && completed.optimized && completed.error.length == 0,
            completed.error);
    verification = openScratch(path);
    scope (exit)
        verification.destroy();
    auto secondaryVerification = openScratch(secondaryPath);
    scope (exit)
        secondaryVerification.destroy();
    assert(readOptimizeCounter(verification.db) == 0);
    assert(readOptimizeCounter(secondaryVerification.db) == 1);
    assert(verification.queryTextSearch("sample", 5).length > 0);
    assert(secondaryVerification.queryTextSearch("sample", 5).length > 0);
}

@("busy failure preserves the counter for retry while an independent owner keeps querying")
unittest {
    auto area = testArea("auto_optimize_busy");
    scope (exit)
        area.cleanup();
    auto path = (area ~ "p.db").AbsolutePath;
    auto blocker = buildDb(path, 2);
    scope (exit)
        blocker.destroy();
    blocker.run("BEGIN IMMEDIATE");

    auto conf = testConfig(path, 10);
    auto gate = new AutoLifecycleGate;
    AutoOptimizeResult result;
    Exception workerFailure;
    long observedBusyTimeout = -1;
    OwnedRagAccess openBusyOwner(LlmConfig ownedConf) {
        auto raw = new RAG(new TestEmbedder, ownedConf.ragPrimary, null, ownedConf.ragConfig);
        observedBusyTimeout = readBusyTimeout(raw.db);
        gate.markOpened();
        return new OwnedRagAccess(raw);
    }

    auto actor = new AutoOptimizeActor(conf, 2, 1, 40.msecs, &openBusyOwner);
    auto worker = new Thread({
        try
            result = actor.checkAndMaybeOptimize();
        catch (Exception e)
            workerFailure = e;
    });
    worker.start();
    bool workerJoined;
    scope (exit)
        if (!workerJoined)
            worker.join();
    assert(gate.awaitOpened(), "the auto-optimize owner must open on its worker");

    auto independent = openTestOwner(conf);
    assert(independent.queryTextSearch("sample", 5, "*").length > 0);
    independent.close();
    worker.join();
    workerJoined = true;
    if (workerFailure !is null)
        throw new Exception("auto-optimize worker failed: " ~ workerFailure.msg);

    assert(observedBusyTimeout == 10);
    assert(result.attempted && !result.optimized
            && result.error.canFind("optimize failed"), result.error);
    assert(counterStrict(blocker.db) == 2);
    blocker.run("ROLLBACK");

    OwnedRagAccess delegate(LlmConfig) openOwner = (ownedConf) => openTestOwner(ownedConf);
    auto retry = new AutoOptimizeActor(conf, 2, 1, 40.msecs, openOwner);
    const recovered = retry.checkAndMaybeOptimize();
    assert(recovered.attempted && recovered.optimized && recovered.error.length == 0,
            recovered.error);

    auto verification = openScratch(path);
    scope (exit)
        verification.destroy();
    assert(readOptimizeCounter(verification.db) == 0);
    assert(verification.queryTextSearch("sample", 5).length > 0);
}

@("primary-open failures return value errors and close empty owners")
unittest {
    auto area = testArea("auto_optimize_open_failure");
    scope (exit)
        area.cleanup();
    auto privatePath = (area ~ "missing" ~ "p.db").AbsolutePath;
    auto privateActor = new AutoOptimizeActor(testConfig(privatePath), 2, 1,
            200.msecs, (LlmConfig conf) => openTestOwner(conf));

    const privateResult = privateActor.checkAndMaybeOptimize();
    assert(!privateResult.attempted && !privateResult.optimized);
    assert(privateResult.error.canFind("private in-memory"), privateResult.error);
    assert(!privatePath.toString.exists);

    auto conf = testConfig((area ~ "empty.db").AbsolutePath);
    auto gate = new AutoLifecycleGate;
    AutoObservedRag emptyRaw;
    OwnedRagAccess openEmptyOwner(LlmConfig ownedConf) {
        emptyRaw = new AutoObservedRag(ownedConf, gate);
        foreach (ref db; emptyRaw.dbs)
            db.destroy();
        emptyRaw.dbs.clear();
        emptyRaw.databases.length = 0;
        return new OwnedRagAccess(emptyRaw);
    }

    auto emptyActor = new AutoOptimizeActor(conf, 2, 1, 200.msecs, &openEmptyOwner);

    const emptyResult = emptyActor.checkAndMaybeOptimize();
    assert(!emptyResult.attempted && !emptyResult.optimized);
    assert(emptyResult.error.canFind("primary RAG database is unavailable"), emptyResult.error);
    assert(emptyRaw.closed_, "the empty primary owner must still be closed");
    assert(gate.awaitClosed());

    auto nullActor = new AutoOptimizeActor(conf, 2, 1, 200.msecs,
            (LlmConfig _) => OwnedRagAccess.init);
    const nullResult = nullActor.checkAndMaybeOptimize();
    assert(!nullResult.attempted && !nullResult.optimized);
    assert(nullResult.error.canFind("could not create an owner-local RAG"), nullResult.error);
}

@("real actor delays ownership, closes it before termination, and leaves other owners open")
unittest {
    auto area = testArea("auto_optimize_actor_lifecycle");
    scope (exit)
        area.cleanup();
    auto path = (area ~ "p.db").AbsolutePath;
    auto db = buildDb(path, 2);
    db.destroy();
    auto conf = testConfig(path);
    auto mainOwner = openTestOwner(conf);
    scope (exit)
        mainOwner.close();

    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();
    auto gate = new AutoLifecycleGate;
    auto factory = new AutoOwnerFactory(gate);
    auto actor = sys.spawn!AutoOptimizeActor(conf, 2, 1, 200.msecs, &factory.open);
    auto observer = sys.spawn!AutoTerminationObserver(gate);
    monitor(observer.weakRef, actor.weakRef);

    assert(factory.openCount == 0, "spawning must only arm the delayed check");

    dynSend(actor.weakRef, "check");
    assert(gate.awaitClosed(), "the owner must close before actor termination");
    assert(factory.openThread !is Thread.getThis, "the owner must open on the actor path");
    assert(gate.awaitTerminated(), "the actor must stop after its one check");
    assert(factory.openCount == 1, "the actor must complete exactly one check");

    assert(mainOwner.queryTextSearch("sample", 5, "*").length > 0,
            "closing the auto-optimize owner must not close another owner's RAG");
    auto verification = openScratch(path);
    scope (exit)
        verification.destroy();
    assert(readOptimizeCounter(verification.db) == 0);
}
