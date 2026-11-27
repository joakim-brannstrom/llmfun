/// Value-owned RAG access without exposing database or embedder ownership.
module llm.rag.access;

import core.sync.mutex : Mutex;
import core.time : Duration;
import std.sumtype : match;

import miniorm : Miniorm;
import my.path : Path;

import llm.config : EmbedConfig, LlmConfig, LocalEmbedConfig, RagConfig,
    RagDatabaseConfig, RemoteEmbedConfig, ServerConfig;
import llm.rag.database : Source, optimize, timeout;
import llm.rag.dialogue_index : DialogueIndex, DialogueMatch, DialogueQueryResult, EpisodeMeta;
import llm.rag.rag : RAG, DatabaseInfo, Document, Offset, Origin, Topic, Url,
    RagAddResult, ragAdd = add;
import llm.rag.reasoning_index : ReasoningIndex, ReasoningMatch, ReasoningQueryResult;
import llm.session.types : SessionId;
import llm.test_util : retrySql;

private ServerConfig ownedCopy(ServerConfig value) @safe nothrow {
    value.url = value.url.idup;
    value.promptUrl = value.promptUrl.idup;
    value.chatUrl = value.chatUrl.idup;
    value.slotUrl = value.slotUrl.idup;
    value.embedUrl = value.embedUrl.idup;
    value.jsonFields = value.jsonFields.idup;
    value.apiKeyEnv = value.apiKeyEnv.idup;
    value.type = value.type.idup;
    return value;
}

private EmbedConfig ownedCopy(EmbedConfig config) @safe nothrow {
    return config.match!((RemoteEmbedConfig value) {
        value.server = ownedCopy(value.server);
        value.modelName = value.modelName.idup;
        value.documentPrefix = value.documentPrefix.idup;
        value.queryPrefix = value.queryPrefix.idup;
        return EmbedConfig(value);
    }, (LocalEmbedConfig value) {
        value.modelName = value.modelName.idup;
        value.modelPath = Path(value.modelPath.toString.idup);
        value.documentPrefix = value.documentPrefix.idup;
        value.queryPrefix = value.queryPrefix.idup;
        return EmbedConfig(value);
    });
}

LlmConfig ownedRagBootstrap(LlmConfig conf) @trusted nothrow {
    LlmConfig result;
    result.embedConfig = ownedCopy(conf.embedConfig);
    result.ragPrimary = RagDatabaseConfig(Path(conf.ragPrimary.path.toString.idup),
            conf.ragPrimary.description.idup, conf.ragPrimary.inMemory);
    result.ragConfig = conf.ragConfig;
    result.ragSecondary = conf.ragSecondary.dup;
    foreach (name, configs; conf.ragSecondary) {
        auto copies = configs.dup;
        foreach (ref config; copies)
            config = RagDatabaseConfig(Path(config.path.toString.idup),
                    config.description.idup, config.inMemory);
        result.ragSecondary[name] = copies;
    }
    return result;
}

struct AutoOptimizeResult {
    bool attempted;
    bool optimized;
    string error;
}

interface RagAccess {
    Document[] querySemantic(string query, long topK, string database);
    Document[] queryTextSearch(string query, long topK, string database);
    Document[] queryBestMatch(string text, string vector, long topK, string database);
    Document[] queryReadFile(Path file, long line, string database);
    DialogueQueryResult queryDialogue(DialogueIndex index, SessionId sessionId,
            string textQuery, string vectorQuery, long topK = 10, long maxTurnAge = 0);
    ReasoningQueryResult queryReasoning(ReasoningIndex index, SessionId sessionId,
            string textQuery, string vectorQuery, long topK = 10, long maxTurnAge = 0);
    bool hasFile(Path file, string database);
    bool databaseExists(string database);
    DatabaseInfo[] getDatabaseInfo();
    RAG.SourceListing[] listSources(string database);
    RAG.FullSource[] readSource(Path file, string database);
    RAG.DbSource[] getSources();
    RagAddResult add(Document doc, RagConfig config);
    RagAddResult addAndRebuild(Document doc, RagConfig config);
    long removeSource(Origin origin);
    long removeSourceCounted(Origin origin);
    long removeSourceAndRebuild(Origin origin);
    void fts5Rebuild();
    bool isPrimaryInMemory();
    AutoOptimizeResult autoOptimize(long threshold, Duration spinCeiling);
}

private long readRequiredOptimizeCounter(ref Miniorm db) {
    auto stmt = db.prepare("SELECT count FROM OptimizeCounterTbl");
    foreach (ref row; stmt.get.execute)
        return row.peek!long(0);
    return 0;
}

private AutoOptimizeResult performAutoOptimize(long threshold, Duration spinCeiling,
        long delegate() readCounter, void delegate(Duration) optimizePrimary,
        void delegate() resetCounter) {
    long count;
    try {
        count = readCounter();
    } catch (Exception e) {
        return AutoOptimizeResult(false, false, "counter read failed: " ~ e.msg);
    }
    if (count < threshold)
        return AutoOptimizeResult.init;

    try {
        optimizePrimary(spinCeiling);
    } catch (Exception e) {
        return AutoOptimizeResult(true, false, "optimize failed: " ~ e.msg);
    }
    try {
        resetCounter();
    } catch (Exception e) {
        return AutoOptimizeResult(true, false, "counter reset failed: " ~ e.msg);
    }
    return AutoOptimizeResult(true, true);
}

private Origin ownedCopy(Origin origin) {
    return origin.match!((Topic topic) => Origin(Topic(topic.name.idup)),
            (Url url) => Origin(Url(url.value.idup)), (Path path) => Origin(
                Path(path.toString.idup)));
}

private Document ownedCopy(Document doc) {
    return Document(ownedCopy(doc.origin), doc.data.idup, doc.offset, doc.line,
            doc.added, doc.databaseName.idup);
}

private Document[] ownedCopy(Document[] docs) {
    auto result = new Document[](docs.length);
    foreach (i, doc; docs)
        result[i] = ownedCopy(doc);
    return result;
}

private EpisodeMeta ownedCopy(EpisodeMeta episode) {
    return EpisodeMeta(episode.sessionId.idup, episode.turnStart,
            episode.turnEnd, episode.epochMillis, episode.kind);
}

private DialogueQueryResult ownedCopy(DialogueQueryResult result) {
    auto matches = new DialogueMatch[](result.matches.length);
    foreach (i, match; result.matches) {
        matches[i] = DialogueMatch(ownedCopy(match.episode), match.text.idup, match.rank);
    }
    return DialogueQueryResult(matches, result.hasHistory, result.message.idup);
}

private ReasoningQueryResult ownedCopy(ReasoningQueryResult result) {
    auto matches = new ReasoningMatch[](result.matches.length);
    foreach (i, match; result.matches) {
        matches[i] = ReasoningMatch(ownedCopy(match.episode), match.text.idup, match.rank);
    }
    return ReasoningQueryResult(matches, result.hasHistory, result.message.idup);
}

private DatabaseInfo[] ownedCopy(DatabaseInfo[] infos) {
    auto result = new DatabaseInfo[](infos.length);
    foreach (i, info; infos) {
        result[i] = DatabaseInfo(Path(info.path.toString.idup), info.name.idup,
                info.description.idup);
    }
    return result;
}

private RAG.SourceListing[] ownedCopy(RAG.SourceListing[] listings) {
    auto result = new RAG.SourceListing[](listings.length);
    foreach (i, listing; listings) {
        result[i] = RAG.SourceListing(listing.database.idup, listing.origin.idup, listing.chunks);
    }
    return result;
}

private RAG.FullSource[] ownedCopy(RAG.FullSource[] sources) {
    auto result = new RAG.FullSource[](sources.length);
    foreach (i, source; sources) {
        result[i] = RAG.FullSource(ownedCopy(source.origin), source.text.idup,
                source.chunks, source.added, source.databaseName.idup);
    }
    return result;
}

private Source ownedCopy(Source source) {
    return Source(ownedCopy(source.origin), source.checksum, source.added);
}

private RAG.DbSource[] ownedCopy(RAG.DbSource[] databases) {
    auto result = new RAG.DbSource[](databases.length);
    foreach (i, database; databases) {
        auto sources = new Source[](database.sources.length);
        foreach (j, source; database.sources)
            sources[j] = ownedCopy(source);
        result[i] = RAG.DbSource(Path(database.name.toString.idup), sources, database.isPrimary);
    }
    return result;
}

/// The execution owner must call close after its final operation.
final class OwnedRagAccess : RagAccess {
    private RAG rag;
    private void delegate() nothrow closeObserver;

    this(RAG rag)
    in (rag !is null) {
        this.rag = rag;
    }

    private RAG requireRag() {
        if (rag is null)
            throw new Exception("RAG access is closed");
        return rag;
    }

    void close() @trusted {
        if (rag !is null) {
            rag.destroy();
            rag = null;
            if (closeObserver !is null) {
                auto observer = closeObserver;
                closeObserver = null;
                observer();
            }
        }
    }

    Document[] querySemantic(string query, long topK, string database) {
        return ownedCopy(requireRag().querySemantic(query, topK, database));
    }

    Document[] queryTextSearch(string query, long topK, string database) {
        return ownedCopy(requireRag().queryTextSearch(query, topK, database));
    }

    Document[] queryBestMatch(string text, string vector, long topK, string database) {
        return ownedCopy(requireRag().queryBestMatch(text, vector, topK, database));
    }

    Document[] queryReadFile(Path file, long line, string database) {
        return ownedCopy(requireRag().queryReadFile(file, line, database));
    }

    DialogueQueryResult queryDialogue(DialogueIndex index, SessionId sessionId,
            string textQuery, string vectorQuery, long topK = 10, long maxTurnAge = 0) {
        auto raw = requireRag();
        return ownedCopy(index.query(raw.embedder, sessionId, textQuery,
                vectorQuery, topK, maxTurnAge));
    }

    ReasoningQueryResult queryReasoning(ReasoningIndex index, SessionId sessionId,
            string textQuery, string vectorQuery, long topK = 10, long maxTurnAge = 0) {
        auto raw = requireRag();
        return ownedCopy(index.query(raw.embedder, sessionId, textQuery,
                vectorQuery, topK, maxTurnAge));
    }

    bool hasFile(Path file, string database) {
        return requireRag().hasFile(file, database);
    }

    bool databaseExists(string database) {
        return requireRag().databaseExists(database);
    }

    DatabaseInfo[] getDatabaseInfo() {
        return ownedCopy(requireRag().getDatabaseInfo());
    }

    RAG.SourceListing[] listSources(string database) {
        return ownedCopy(requireRag().listSources(database));
    }

    RAG.FullSource[] readSource(Path file, string database) {
        return ownedCopy(requireRag().readSource(file, database));
    }

    RAG.DbSource[] getSources() {
        return ownedCopy(requireRag().getSources());
    }

    RagAddResult add(Document doc, RagConfig config) {
        return ragAdd(requireRag(), ownedCopy(doc), config);
    }

    RagAddResult addAndRebuild(Document doc, RagConfig config) {
        auto result = add(doc, config);
        fts5Rebuild();
        return result;
    }

    /// Maintenance removal bypasses the optimize counter.
    long removeSource(Origin origin) {
        auto raw = requireRag();
        return raw.db.removeSource(ownedCopy(origin));
    }

    /// Counts like top-level RAG removal without changing the FTS rebuild cadence.
    long removeSourceCounted(Origin origin) {
        return requireRag().removeSource(ownedCopy(origin));
    }

    long removeSourceAndRebuild(Origin origin) {
        auto raw = requireRag();
        auto ownedOrigin = ownedCopy(origin);
        auto result = retrySql!(() => raw.removeSource(ownedOrigin));
        fts5Rebuild();
        return result;
    }

    void fts5Rebuild() {
        auto raw = requireRag();
        retrySql!(() => raw.fts5Rebuild());
    }

    AutoOptimizeResult autoOptimize(long threshold, Duration spinCeiling) {
        import miniorm : spinSql;

        auto raw = requireRag();
        if (raw.dbs.length == 0) {
            return AutoOptimizeResult(false, false,
                    "auto-optimize failed: primary RAG database is unavailable");
        }
        return performAutoOptimize(threshold, spinCeiling,
                () => spinSql!(() => readRequiredOptimizeCounter(raw.db.db))(timeout),
                (Duration ceiling) {
            spinSql!(() => optimize(raw.db.db))(ceiling);
        }, () { raw.db.db.run("UPDATE OptimizeCounterTbl SET count = 0"); });
    }

    bool isPrimaryInMemory() {
        return requireRag().isPrimaryInMemory();
    }
}

alias RagAccessOpener = OwnedRagAccess delegate();

/// Opens independent owners without serializing their RAG operations.
final class RagAccessFactory {
    private {
        RagAccessOpener opener_;
        Mutex mutex;
        string primaryDependent_;
        size_t pendingOpens_;
        size_t liveOwners_;
        size_t openedOwners_;
        size_t closedOwners_;
        size_t[string] pendingDependents_;
        size_t[string] liveDependents_;
        bool[string] terminalDependents_;
        bool finalDestructionStarted_;
        ServiceLifetimeRegistry ownerRegistry_;
    }

    this(RagAccessOpener opener, string primaryDependent = null)
    in (opener !is null) {
        opener_ = opener;
        primaryDependent_ = primaryDependent.idup;
        mutex = new Mutex;
    }

    OwnedRagAccess open(string dependentId = null) {
        const ownedId = (dependentId.length == 0 ? primaryDependent_ : dependentId).idup;
        synchronized (mutex) {
            if (finalDestructionStarted_)
                throw new Exception("cannot open RAG access after final destruction began");
            if (ownedId in terminalDependents_)
                throw new Exception("dependent identity requires explicit reopen: " ~ ownedId);
            ++pendingOpens_;
            ++pendingDependents_[ownedId];
        }

        OwnedRagAccess owner;
        try {
            owner = opener_();
        } catch (Exception e) {
            synchronized (mutex) {
                --pendingOpens_;
                removePendingDependent(ownedId);
            }
            throw e;
        }
        if (owner is null) {
            synchronized (mutex) {
                --pendingOpens_;
                removePendingDependent(ownedId);
            }
            return null;
        }

        owner.closeObserver = () { releaseOwner(ownedId); };
        synchronized (mutex) {
            --pendingOpens_;
            removePendingDependent(ownedId);
            ++liveOwners_;
            ++liveDependents_[ownedId];
            ++openedOwners_;
        }
        return owner;
    }

    ExternalResourceOwner acquireExternal(string dependentId) {
        if (dependentId.length == 0)
            throw new Exception("external owner requires a dependent id");
        if (ownerRegistry_ is null || !ownerRegistry_.contains(dependentId))
            throw new Exception(
                    "external owner requires prior dependent registration: " ~ dependentId);
        auto owner = new ExternalResourceOwner(this, dependentId);
        synchronized (mutex) {
            if (finalDestructionStarted_)
                throw new Exception(
                        "cannot acquire an external owner after final destruction began");
            if (dependentId in terminalDependents_)
                throw new Exception("dependent identity requires explicit reopen: " ~ dependentId);
            ++pendingOpens_;
            ++pendingDependents_[dependentId.idup];
        }
        return owner;
    }

    private void openExternal(string dependentId) {
        synchronized (mutex) {
            removePendingDependent(dependentId);
            --pendingOpens_;
            ++liveOwners_;
            ++liveDependents_[dependentId];
            ++openedOwners_;
        }
    }

    private string completeExternal(ExternalResourceOwner owner, bool closedConfirmed, string error) {
        if (ownerRegistry_ is null || !ownerRegistry_.contains(owner.dependentId_))
            throw new Exception(
                    "external owner completion has no registered dependent: " ~ owner.dependentId_);
        if (closedConfirmed) {
            synchronized (mutex) {
                if (owner.opened_)
                    releaseOwnerLocked(owner.dependentId_);
                else {
                    removePendingDependent(owner.dependentId_);
                    --pendingOpens_;
                }
            }
        }
        if (error.length)
            ownerRegistry_.recordFailure(owner.dependentId_, error);
        else
            ownerRegistry_.recordStopped(owner.dependentId_);
        return error.idup;
    }

    private void removePendingDependent(string dependentId) {
        auto pending = dependentId in pendingDependents_;
        assert(pending !is null && *pending > 0);
        if (*pending == 1)
            pendingDependents_.remove(dependentId);
        else
            --*pending;
    }

    private void releaseOwner(string dependentId) nothrow {
        mutex.lock_nothrow();
        scope (exit)
            mutex.unlock_nothrow();
        releaseOwnerLocked(dependentId);
    }

    private void releaseOwnerLocked(string dependentId) nothrow {
        auto live = dependentId in liveDependents_;
        assert(liveOwners_ > 0 && live !is null && *live > 0);
        if (*live == 1)
            liveDependents_.remove(dependentId);
        else
            --*live;
        --liveOwners_;
        ++closedOwners_;
    }

    private void beginFinalDestruction() {
        synchronized (mutex)
            finalDestructionStarted_ = true;
    }

    private size_t outstandingOwnersLocked(string userId) {
        return pendingDependents_.get(userId, 0) + liveDependents_.get(userId, 0);
    }

    private void acknowledgeDependent(string userId) {
        synchronized (mutex) {
            if (outstandingOwnersLocked(userId) != 0)
                throw new Exception("dependent acknowledged before owner closure: " ~ userId);
            terminalDependents_[userId.idup] = true;
        }
    }

    private void failDependent(string userId) {
        synchronized (mutex)
            terminalDependents_[userId.idup] = true;
    }

    private void reopenDependent(string userId) {
        synchronized (mutex) {
            if (finalDestructionStarted_)
                throw new Exception("cannot reopen a dependent after final destruction began");
            if (userId !in terminalDependents_)
                throw new Exception("dependent identity is not terminal: " ~ userId);
            if (outstandingOwnersLocked(userId) != 0)
                throw new Exception("dependent reopened with outstanding owners: " ~ userId);
            terminalDependents_.remove(userId);
        }
    }

    size_t outstandingOwners() {
        synchronized (mutex)
            return pendingOpens_ + liveOwners_;
    }

    size_t openedOwners() {
        synchronized (mutex)
            return openedOwners_;
    }

    size_t closedOwners() {
        synchronized (mutex)
            return closedOwners_;
    }

    bool finalDestructionStarted() {
        synchronized (mutex)
            return finalDestructionStarted_;
    }
}

/// Counts an independently owned resource without transferring its ownership to the factory.
final class ExternalResourceOwner {
    private RagAccessFactory factory_;
    private string dependentId_;
    private bool opened_;
    private bool completed_;
    private string completionError_;

    private this(RagAccessFactory factory, string dependentId) {
        factory_ = factory;
        dependentId_ = dependentId.idup;
    }

    void markOpen() {
        if (completed_)
            throw new Exception("cannot open an external owner after completion");
        if (opened_)
            return;
        factory_.openExternal(dependentId_);
        opened_ = true;
    }

    /// The close callback succeeds only after all independently owned resources are released.
    string close(void delegate() closeResource, string operationError = null,
            bool finalOperationsConfirmed = true) {
        if (completed_)
            return completionError_.idup;
        if (closeResource is null)
            throw new Exception("external owner cleanup callback must not be null");
        completed_ = true;
        auto confirmedClosed = finalOperationsConfirmed;
        auto error = operationError.idup;
        if (!confirmedClosed && error.length == 0)
            error = "external owner final operations are unconfirmed";
        try {
            closeResource();
        } catch (Exception e) {
            confirmedClosed = false;
            const closeError = "resource close failed: " ~ e.msg;
            error = error.length ? error ~ "; " ~ closeError : closeError;
        }
        completionError_ = factory_.completeExternal(this, confirmedClosed, error);
        return completionError_.idup;
    }
}

enum DependentState {
    registered,
    stopRequested,
    stopped,
    failed
}

struct DependentRecord {
    string userId;
    DependentState state;
    string error;
}

interface DependentStopPort {
    void requestStop(string shutdownId);
}

/// Tracks final-operation acknowledgments separately from stop requests and host death.
final class ServiceLifetimeRegistry {
    private {
        DependentRecord[string] records_;
        DependentStopPort[string] ports_;
        RagAccessFactory ragFactory_;
        void delegate() finalizeBackends_;
        Mutex mutex;
        string shutdownId_;
        string degradedReason_;
        string destructiveReason_;
        string finalizationError_;
        bool finalDestructionStarted_;
        bool finalizationAttempted_;
        bool finalized_;
        void delegate(DependentRecord) terminalObserver_;
    }

    this(RagAccessFactory ragFactory, void delegate() finalizeBackends)
    in (ragFactory !is null) {
        ragFactory_ = ragFactory;
        finalizeBackends_ = finalizeBackends;
        mutex = new Mutex;
        ragFactory_.ownerRegistry_ = this;
    }

    bool contains(string userId) {
        synchronized (mutex)
            return (userId in records_) !is null;
    }

    DependentRecord terminalOutcome(string userId) {
        synchronized (mutex) {
            auto record = userId in records_;
            if (record is null || (record.state != DependentState.stopped
                    && record.state != DependentState.failed))
                return DependentRecord.init;
            return DependentRecord(record.userId.idup, record.state, record.error.idup);
        }
    }

    void register(string userId, DependentStopPort port) {
        if (userId.length == 0)
            throw new Exception("dependent user id must not be empty");
        if (port is null)
            throw new Exception("dependent stop port must not be null");
        auto ownedId = userId.idup;
        synchronized (mutex) {
            if (finalDestructionStarted_)
                throw new Exception("cannot register a dependent after final destruction began");
            if (ownedId in records_)
                throw new Exception("duplicate dependent user: " ~ ownedId);
            records_[ownedId] = DependentRecord(ownedId, DependentState.registered);
            ports_[ownedId] = port;
        }
    }

    private bool commitTerminal(string userId, string error, out DependentRecord outcome) {
        synchronized (mutex) {
            auto record = userId in records_;
            if (record is null)
                throw new Exception("unknown dependent user: " ~ userId);
            if (record.state == DependentState.stopped || record.state == DependentState.failed)
                return false;
            if (error.length) {
                ragFactory_.failDependent(userId);
                record.state = DependentState.failed;
                record.error = error.idup;
            } else {
                ragFactory_.acknowledgeDependent(userId);
                record.state = DependentState.stopped;
                record.error = null;
            }
            outcome = DependentRecord(record.userId.idup, record.state, record.error.idup);
        }
        return true;
    }

    private void notifyTerminal(DependentRecord outcome, bool changed) {
        import logger = std.logger;
        import std.exception : collectException;

        if (!changed)
            return;
        void delegate(DependentRecord) observer;
        synchronized (mutex)
            observer = terminalObserver_;
        if (observer is null)
            return;
        try {
            observer(outcome);
        } catch (Exception e) {
            logger.errorf("dependent terminal observer failed for %s: %s",
                    outcome.userId, e.msg).collectException;
        }
    }

    void observeTerminal(void delegate(DependentRecord) observer) {
        if (observer is null)
            throw new Exception("dependent terminal observer must not be null");
        DependentRecord[] replay;
        synchronized (mutex) {
            if (terminalObserver_ !is null)
                throw new Exception("dependent terminal observer is already installed");
            terminalObserver_ = observer;
            foreach (record; records_) {
                if (record.state == DependentState.stopped || record.state == DependentState.failed)
                    replay ~= DependentRecord(record.userId.idup, record.state, record.error.idup);
            }
        }
        foreach (outcome; replay)
            notifyTerminal(outcome, true);
    }

    void recordStopped(string userId, string error = null) {
        DependentRecord outcome;
        const changed = commitTerminal(userId, error, outcome);
        notifyTerminal(outcome, changed);
    }

    void reopen(string userId) {
        synchronized (mutex) {
            auto record = userId in records_;
            if (record is null)
                throw new Exception("unknown dependent user: " ~ userId);
            if (record.state != DependentState.stopped && record.state != DependentState.failed)
                throw new Exception("dependent has no terminal state to reopen: " ~ userId);
            if (finalDestructionStarted_)
                throw new Exception("cannot reopen a dependent after final destruction began");
            ragFactory_.reopenDependent(userId);
            record.state = DependentState.registered;
            record.error = null;
        }
    }

    void recordFailure(string userId, string error) {
        DependentRecord outcome;
        const changed = commitTerminal(userId, error.length ? error
                : "unspecified dependent failure", outcome);
        notifyTerminal(outcome, changed);
    }

    void recordRegistrationFailure(string userId, string error) {
        import logger = std.logger;

        if (!contains(userId)) {
            logger.errorf("dependent registration missing for %s: %s", userId, error);
            return;
        }
        recordFailure(userId, error.length ? error : "dependent registration failed");
    }

    DependentRecord[] snapshot() {
        synchronized (mutex) {
            auto result = new DependentRecord[](records_.length);
            size_t index;
            foreach (record; records_) {
                result[index++] = DependentRecord(record.userId.idup,
                        record.state, record.error.idup);
            }
            foreach (i; 1 .. result.length) {
                auto item = result[i];
                auto j = i;
                while (j > 0 && result[j - 1].userId > item.userId) {
                    result[j] = result[j - 1];
                    --j;
                }
                result[j] = item;
            }
            return result;
        }
    }

    bool allStopped() {
        synchronized (mutex) {
            foreach (record; records_) {
                if (record.state != DependentState.stopped)
                    return false;
            }
            return true;
        }
    }

    bool allResolved() {
        synchronized (mutex) {
            foreach (record; records_) {
                if (record.state != DependentState.stopped && record.state != DependentState.failed)
                    return false;
            }
            return true;
        }
    }

    void beginFinalDestruction(string shutdownId) {
        import std.array : join;

        if (shutdownId.length == 0)
            throw new Exception("shutdown id must not be empty");
        string[] users;
        DependentStopPort[] stops;
        synchronized (mutex) {
            if (finalDestructionStarted_) {
                if (shutdownId_ != shutdownId)
                    throw new Exception(
                            "final destruction already began with a different shutdown id");
                return;
            }
            finalDestructionStarted_ = true;
            shutdownId_ = shutdownId.idup;
            ragFactory_.beginFinalDestruction();
            foreach (userId, ref record; records_) {
                if (record.state == DependentState.registered) {
                    record.state = DependentState.stopRequested;
                    users ~= userId;
                    stops ~= ports_[userId];
                }
            }
        }

        string[] failures;
        foreach (index, stop; stops) {
            try {
                stop.requestStop(shutdownId);
            } catch (Exception e) {
                recordFailure(users[index], e.msg);
                failures ~= users[index] ~ ": " ~ e.msg;
            }
        }
        if (failures.length)
            throw new Exception("dependent stop requests failed: " ~ failures.join("; "));
    }

    void allowDegradedFinalization(string reason) {
        if (reason.length == 0)
            throw new Exception("degraded finalization requires a reason");
        synchronized (mutex) {
            if (!finalDestructionStarted_)
                throw new Exception("final destruction has not begun");
            if (finalized_)
                throw new Exception("backend finalization already completed");
            degradedReason_ = reason.idup;
        }
    }

    /// Destructive finalization is explicit and never inferred from a failed stop or host exit.
    void allowDestructiveFinalization(string reason) {
        if (reason.length == 0)
            throw new Exception("destructive finalization requires a reason");
        synchronized (mutex) {
            if (!finalDestructionStarted_)
                throw new Exception("final destruction has not begun");
            if (finalized_)
                throw new Exception("backend finalization already completed");
            destructiveReason_ = reason.idup;
        }
    }

    void destroyAfterBarriers() {
        synchronized (mutex) {
            if (finalized_)
                return;
            if (finalizationAttempted_)
                throw new Exception("backend finalization already failed: " ~ finalizationError_);
            if (!finalDestructionStarted_)
                throw new Exception("final destruction has not begun");
            const destructive = destructiveReason_.length > 0;
            const degraded = degradedReason_.length > 0;
            bool terminal = true;
            foreach (record; records_) {
                const stopped = record.state == DependentState.stopped;
                if (!stopped)
                    terminal = false;
                if (!destructive && !degraded && !stopped)
                    throw new Exception("dependent final-operation barriers are incomplete");
                if ((destructive || degraded) && record.state != DependentState.stopped
                        && record.state != DependentState.failed)
                    throw new Exception("dependent terminal outcomes are unconfirmed");
            }
            if (!terminal && !destructive && !degraded)
                throw new Exception("dependent final-operation barriers are incomplete");
            if (!destructive && ragFactory_.outstandingOwners() != 0)
                throw new Exception("RAG owner-close barriers are incomplete");
            finalizationAttempted_ = true;
        }

        try {
            if (finalizeBackends_ !is null)
                finalizeBackends_();
        } catch (Exception e) {
            synchronized (mutex)
                finalizationError_ = e.msg.idup;
            throw new Exception("backend finalization failed: " ~ e.msg);
        }
        synchronized (mutex)
            finalized_ = true;
    }

    bool backendFinalized() {
        synchronized (mutex)
            return finalized_;
    }

    string destructiveReason() {
        synchronized (mutex)
            return destructiveReason_.idup;
    }
}

static assert(!__traits(hasMember, RagAccess, "db"));
static assert(!__traits(hasMember, RagAccess, "dbs"));
static assert(!__traits(hasMember, RagAccess, "embedder"));
static assert(!__traits(hasMember, RagAccess, "nBatchCache"));
static assert(!__traits(hasMember, RagAccess, "close"));
static assert(!__traits(hasMember, RagAccess, "destroy"));

version (unittest) {
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;
    import std.algorithm : canFind;
    import std.exception : collectException;

    import my.actor : System, makeSystem;
    import my.optional : None, hasValue;
    import my.path : AbsolutePath;

    import llm.common.config : EmbedConfig, RemoteEmbedConfig, ServerConfig;
    import llm.common.embedder : Embedder, EmbedError, EmbedResult;
    import llm.config : RagDatabaseConfig, SummaryModelConfig;
    import llm.rag.database : Database, openDatabase;
    import llm.rag.dialogue_index : Kind, encodeTopicName;
    import llm.rag.rag : addToDatabase;
    import llm.test_util : TestEmbedder, testArea;

    private class AccessTestEmbedder : TestEmbedder {
        size_t documentCalls;
        size_t queryCalls;
        size_t batchCalls;
        size_t destroyCalls;
        bool concurrentCall;

        private bool inCall;
        private bool failQueries_;
        private OwnerStartGate queryGate;

        this(bool failQueries = false, OwnerStartGate queryGate = null) {
            failQueries_ = failQueries;
            this.queryGate = queryGate;
        }

        private void enter() {
            if (inCall)
                concurrentCall = true;
            inCall = true;
        }

        override EmbedResult embedDocument(string text) {
            enter();
            scope (exit)
                inCall = false;
            ++documentCalls;
            return super.embedDocument(text);
        }

        override EmbedResult embedQuery(string text) {
            enter();
            scope (exit)
                inCall = false;
            ++queryCalls;
            if (queryGate !is null)
                queryGate.awaitRelease();
            if (failQueries_)
                return EmbedResult(EmbedError("deliberate query failure"));
            return super.embedQuery(text);
        }

        override EmbedResult embedDocument(int[] tokens) {
            return super.embedDocument(tokens);
        }

        override EmbedResult embedQuery(int[] tokens) {
            ++queryCalls;
            if (failQueries_)
                return EmbedResult(EmbedError("deliberate query failure"));
            return super.embedQuery(tokens);
        }

        override int batchSize() {
            ++batchCalls;
            return super.batchSize();
        }

        override void destroy() {
            ++destroyCalls;
        }
    }

    private final class OwnerStartGate {
        private Mutex mutex;
        private Condition changed;
        private int arrivals;
        private bool released;

        this() {
            mutex = new Mutex;
            changed = new Condition(mutex);
        }

        void awaitRelease() {
            synchronized (mutex) {
                ++arrivals;
                if (arrivals == 2) {
                    released = true;
                    changed.notifyAll();
                }
                while (!released)
                    changed.wait();
            }
        }
    }

    private void runOwnerPair(OwnedRagAccess first, OwnedRagAccess second,
            void delegate(OwnedRagAccess) firstOperation,
            void delegate(OwnedRagAccess) secondOperation) {
        auto gate = new OwnerStartGate;
        Exception firstFailure;
        Exception secondFailure;
        auto firstThread = new Thread({
            try {
                gate.awaitRelease();
                firstOperation(first);
            } catch (Exception e) {
                firstFailure = e;
            }
        });
        auto secondThread = new Thread({
            try {
                gate.awaitRelease();
                secondOperation(second);
            } catch (Exception e) {
                secondFailure = e;
            }
        });
        firstThread.start();
        secondThread.start();
        firstThread.join();
        secondThread.join();
        if (firstFailure !is null)
            throw new Exception("first owner failed: " ~ firstFailure.msg);
        if (secondFailure !is null)
            throw new Exception("second owner failed: " ~ secondFailure.msg);
    }

    private size_t sourceCount(RagAccess access) {
        size_t result;
        foreach (database; access.getSources())
            result += database.sources.length;
        return result;
    }

    private bool hasTopic(RagAccess access, string topic) {
        foreach (database; access.getSources()) {
            foreach (source; database.sources) {
                if (source.origin.match!((Topic value) => value.name == topic, (_) => false))
                    return true;
            }
        }
        return false;
    }

    private Embedder accessHistoryFactory(EmbedConfig config) {
        return new AccessTestEmbedder;
    }

    private DialogueIndex makeHistoryDialogueIndex(AbsolutePath dir, System* sys) {
        auto config = EmbedConfig(RemoteEmbedConfig(server: ServerConfig(url: "http://127.0.0.1:0"),
                modelName: "test", dimensions: 8));
        return new DialogueIndex(dir, config, RagConfig(windowOverlapPercent: 10),
                sys, &accessHistoryFactory);
    }

    private ReasoningIndex makeHistoryReasoningIndex(AbsolutePath dir, DialogueIndex dialogue) {
        return new ReasoningIndex(dir, SummaryModelConfig(contextSize: 16384),
                dialogue.worker.weakRef);
    }

    private void seedHistory(AbsolutePath dir, string sid, long[] turns, string[] texts, Kind kind) {
        assert(turns.length == texts.length);
        auto embedder = new TestEmbedder(150);
        scope (exit)
            embedder.destroy();
        auto dbOpt = openDatabase((dir ~ (sid ~ ".db")).AbsolutePath,
                embedder.modelName(), embedder.dimensions(), readOnly: false);
        assert(hasValue(dbOpt), "history seed DB must open");
        auto db = dbOpt.match!((Database value) => value, (None _) => Database.init);
        scope (exit)
            db.destroy();
        size_t nBatch;
        foreach (i, turn; turns) {
            auto topic = encodeTopicName(sid, turn, turn, 1700000000000L + i * 1000L, kind);
            auto added = addToDatabase(db, embedder, Document(Origin(Topic(topic)),
                    texts[i]), RagConfig(windowOverlapPercent: 10), nBatch, topic);
            assert(added.chunks > 0, "history seed must index at least one chunk");
        }
        db.fts5Rebuild();
        db.run("PRAGMA wal_checkpoint(TRUNCATE);");
    }
}

@("private in-memory owners do not share content and every returned DTO is independent")
unittest {
    auto area = testArea("access_private_memory");
    scope (exit)
        area.cleanup();
    auto primary = RagDatabaseConfig(area ~ "missing" ~ "rag.sqlite3", "memory primary");
    auto firstEmbedder = new AccessTestEmbedder;
    auto secondEmbedder = new AccessTestEmbedder;
    auto first = new OwnedRagAccess(new RAG(firstEmbedder, primary, null));
    auto second = new OwnedRagAccess(new RAG(secondEmbedder, primary, null));
    scope (exit) {
        first.close();
        second.close();
    }

    assert(first.isPrimaryInMemory());
    assert(second.isPrimaryInMemory());
    auto file = Path("notes/alpha.md");
    auto text = "alpha one\nbeta two\nomega";
    auto added = first.addAndRebuild(Document(Origin(file), text, Offset.init), RagConfig.init);
    assert(added.chunks > 0);
    assert(first.hasFile(file, "*"));
    assert(!second.hasFile(file, "*"));
    assert(sourceCount(first) == 1);
    assert(sourceCount(second) == 0);

    auto documents = first.queryReadFile(file, 2, "*");
    assert(documents.length > 0);
    assert(documents[0].data.canFind("beta two"), documents[0].data);
    documents[0].data = "changed by client";
    documents[0].databaseName = "changed";
    documents[0].origin = Origin(Topic("changed"));
    auto freshDocuments = first.queryReadFile(file, 2, "*");
    assert(freshDocuments[0].data.canFind("beta two"));
    assert(freshDocuments[0].databaseName != "changed");
    assert(freshDocuments[0].origin.match!((Path path) => path == file, (_) => false));

    auto semantic = first.querySemantic("alpha", 5, "*");
    auto combined = first.queryBestMatch("alpha", "alpha", 5, "*");
    assert(semantic.length == 1);
    assert(combined.length == 1);
    semantic[0].data = "changed";
    combined[0].data = "changed again";
    assert(first.querySemantic("alpha", 5, "*")[0].data != "changed");
    assert(first.queryBestMatch("alpha", "alpha", 5, "*")[0].data != "changed again");

    auto infos = first.getDatabaseInfo();
    assert(infos.length == 1);
    infos[0].name = "changed";
    infos[0].description = "changed";
    infos[0].path = Path("changed");
    auto freshInfos = first.getDatabaseInfo();
    assert(freshInfos[0].name != "changed");
    assert(freshInfos[0].description == "memory primary");
    assert(freshInfos[0].path.toString == ":memory:");

    auto listings = first.listSources("*");
    assert(listings.length == 1);
    listings[0].database = "changed";
    listings[0].origin = "changed";
    listings[0].chunks = 99;
    auto freshListings = first.listSources("*");
    assert(freshListings[0].database != "changed");
    assert(freshListings[0].origin == file.toString);
    assert(freshListings[0].chunks != 99);

    auto full = first.readSource(Path("alpha.md"), "*");
    assert(full.length == 1);
    full[0].text = "changed";
    full[0].databaseName = "changed";
    full[0].origin = Origin(Topic("changed"));
    full[0].chunks = 99;
    auto freshFull = first.readSource(Path("alpha.md"), "*");
    assert(freshFull[0].text == text);
    assert(freshFull[0].databaseName != "changed");
    assert(freshFull[0].origin.match!((Path path) => path == file, (_) => false));
    assert(freshFull[0].chunks != 99);

    auto sources = first.getSources();
    assert(sources.length == 1 && sources[0].sources.length == 1);
    sources[0].name = Path("changed");
    sources[0].sources[0].origin = Origin(Topic("changed"));
    auto freshSources = first.getSources();
    assert(freshSources[0].name.toString == ":memory:");
    assert(freshSources[0].sources[0].origin.match!((Path path) => path == file, (_) => false));

    first.close();
    first.close();
    assert(firstEmbedder.destroyCalls == 1);
    assert(secondEmbedder.destroyCalls == 0);
    assert(collectException(first.getSources()) !is null);
    assert(sourceCount(second) == 0);
}

@("best-match embedding failure retains nested text fallback and value ownership")
unittest {
    auto area = testArea("access_best_match_fallback");
    scope (exit)
        area.cleanup();
    auto embedder = new AccessTestEmbedder(true);
    auto access = new OwnedRagAccess(new RAG(embedder,
            RagDatabaseConfig(area ~ "missing" ~ "best.db", "fallback primary"), null));
    scope (exit)
        access.close();

    access.addAndRebuild(Document(Origin(Topic("fallback")),
            "alpha searchable content owned by the fallback source", Offset.init), RagConfig.init);
    auto docs = access.queryBestMatch("alpha", "semantic request", 5, "*");
    assert(docs.length == 1);
    assert(embedder.queryCalls == 1);
    docs[0].data = "client mutation";
    auto fresh = access.queryBestMatch("alpha", "semantic request", 5, "*");
    assert(fresh.length == 1);
    assert(fresh[0].data.canFind("alpha searchable content"));
    assert(fresh[0].data != "client mutation");
}

@(
        "independent persistent owners concurrently add, query, remove and rebuild with private resources")
unittest {
    auto area = testArea("access_concurrent_owners");
    scope (exit)
        area.cleanup();
    auto config = RagConfig.init;
    config.busyTimeoutMs = 2000;
    auto primary = RagDatabaseConfig(area ~ "shared.sqlite3", "persistent primary");
    auto firstEmbedder = new AccessTestEmbedder;
    auto secondEmbedder = new AccessTestEmbedder;
    auto first = new OwnedRagAccess(new RAG(firstEmbedder, primary, null, config));
    auto second = new OwnedRagAccess(new RAG(secondEmbedder, primary, null, config));
    scope (exit) {
        first.close();
        second.close();
    }

    RagAddResult firstAdd;
    RagAddResult secondAdd;
    runOwnerPair(first, second, (owner) {
        firstAdd = owner.addAndRebuild(Document(Origin(Topic("owner_a")),
            "alpha content committed by the first owner", Offset.init), config);
    }, (owner) {
        secondAdd = owner.addAndRebuild(Document(Origin(Topic("owner_b")),
            "beta content committed by the second owner", Offset.init), config);
    });
    assert(firstAdd.chunks > 0 && secondAdd.chunks > 0);
    assert(sourceCount(first) == 2 && sourceCount(second) == 2);
    assert(hasTopic(first, "owner_a") && hasTopic(first, "owner_b"));
    assert(hasTopic(second, "owner_a") && hasTopic(second, "owner_b"));

    Document[] firstMatches;
    Document[] secondMatches;
    runOwnerPair(first, second, (owner) {
        firstMatches = owner.querySemantic("beta", 5, "*");
    }, (owner) { secondMatches = owner.querySemantic("alpha", 5, "*"); });
    assert(firstMatches.length > 0 && secondMatches.length > 0);
    assert(first.queryTextSearch("beta", 5, "*").length > 0);
    assert(second.queryTextSearch("alpha", 5, "*").length > 0);

    long firstRemoved;
    long secondRemoved;
    runOwnerPair(first, second, (owner) {
        firstRemoved = owner.removeSourceAndRebuild(Origin(Topic("owner_a")));
    }, (owner) {
        secondRemoved = owner.removeSourceAndRebuild(Origin(Topic("owner_b")));
    });
    assert(firstRemoved > 0 && secondRemoved > 0);
    assert(sourceCount(first) == 0 && sourceCount(second) == 0);
    assert(first.queryTextSearch("alpha", 5, "*").length == 0);
    assert(second.queryTextSearch("beta", 5, "*").length == 0);

    assert(!firstEmbedder.concurrentCall && !secondEmbedder.concurrentCall);
    assert(firstEmbedder.documentCalls > 0 && secondEmbedder.documentCalls > 0);
    assert(firstEmbedder.queryCalls > 0 && secondEmbedder.queryCalls > 0);
    assert(firstEmbedder.batchCalls > 0 && secondEmbedder.batchCalls > 0);
}

@("direct maintenance removal does not count an optimize write while remove-and-rebuild does")
unittest {
    import llm.rag.optimize_counter : readOptimizeCounter;

    auto area = testArea("access_remove_counter_semantics");
    scope (exit)
        area.cleanup();
    auto raw = new RAG(new AccessTestEmbedder,
            RagDatabaseConfig(area ~ "counter.sqlite3", "counter primary"), null);
    auto access = new OwnedRagAccess(raw);
    scope (exit)
        access.close();
    auto origin = Origin(Topic("counter_topic"));
    auto document = Document(origin, "counter source content", Offset.init);

    access.addAndRebuild(document, RagConfig.init);
    const beforeDirect = readOptimizeCounter(raw.db.db);
    assert(access.removeSource(origin) > 0);
    assert(sourceCount(access) == 0);
    assert(readOptimizeCounter(raw.db.db) == beforeDirect);

    access.addAndRebuild(document, RagConfig.init);
    const beforeCompound = readOptimizeCounter(raw.db.db);
    assert(access.removeSourceAndRebuild(origin) > 0);
    assert(sourceCount(access) == 0);
    assert(readOptimizeCounter(raw.db.db) == beforeCompound + 1);
}

@(
        "history access preserves text fallback, no-history errors, age and limit filtering, and result ownership")
unittest {
    auto area = testArea("access_history_operations");
    scope (exit)
        area.cleanup();
    auto historyDir = (area ~ "history").AbsolutePath;
    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();
    auto dialogue = makeHistoryDialogueIndex(historyDir, &sys);
    scope (exit)
        dialogue.dispose();
    auto reasoning = makeHistoryReasoningIndex(historyDir, dialogue);
    auto sid = SessionId("20240101-120000-abcd");
    auto missingSid = SessionId("20240101-120000-beef");
    seedHistory(historyDir, sid.toString, [1L, 10L],
            ["history alpha old detail", "history alpha new detail"], Kind.dialogue);
    seedHistory(historyDir, sid.toString, [1L, 10L],
            ["decision alpha old detail", "decision alpha new detail"], Kind.reasoning);

    auto embedder = new AccessTestEmbedder;
    auto access = new OwnedRagAccess(new RAG(embedder,
            RagDatabaseConfig(area ~ "missing" ~ "history.db", "history primary"), null));
    auto failingEmbedder = new AccessTestEmbedder(true);
    auto failing = new OwnedRagAccess(new RAG(failingEmbedder,
            RagDatabaseConfig(area ~ "missing" ~ "failing.db", "failing primary"), null));
    scope (exit) {
        access.close();
        failing.close();
    }

    auto recentDialogue = access.queryDialogue(dialogue, sid, "history", "", 10, 5);
    assert(recentDialogue.hasHistory && recentDialogue.matches.length == 1);
    assert(recentDialogue.matches[0].episode.turnEnd == 10);
    auto limitedDialogue = access.queryDialogue(dialogue, sid, "history", "", 1, 0);
    assert(limitedDialogue.hasHistory && limitedDialogue.matches.length == 1);
    auto recentReasoning = access.queryReasoning(reasoning, sid, "decision", "", 10, 5);
    assert(recentReasoning.hasHistory && recentReasoning.matches.length == 1);
    assert(recentReasoning.matches[0].episode.turnEnd == 10);

    const callsBeforeMissing = embedder.queryCalls;
    auto noDialogue = access.queryDialogue(dialogue, missingSid, "", "unused vector", 10, 0);
    auto noReasoning = access.queryReasoning(reasoning, missingSid, "", "unused vector", 10, 0);
    assert(!noDialogue.hasHistory);
    assert(noDialogue.message == "No dialogue history indexed for this session yet.");
    assert(!noReasoning.hasHistory);
    assert(noReasoning.message == "No reasoning history indexed for this session yet.");
    assert(embedder.queryCalls == callsBeforeMissing);

    auto dialogueFallback = failing.queryDialogue(dialogue, sid, "history",
            "semantic request", 10, 0);
    assert(dialogueFallback.hasHistory && dialogueFallback.matches.length == 2);
    auto reasoningFallback = failing.queryReasoning(reasoning, sid, "decision",
            "semantic request", 10, 0);
    assert(reasoningFallback.hasHistory && reasoningFallback.matches.length == 2);
    auto dialogueError = failing.queryDialogue(dialogue, sid, "", "semantic request", 10, 0);
    assert(!dialogueError.hasHistory);
    assert(dialogueError.message == "error: could not embed vectorQuery: deliberate query failure");
    auto reasoningError = failing.queryReasoning(reasoning, sid, "", "semantic request", 10, 0);
    assert(!reasoningError.hasHistory);
    assert(reasoningError.message == dialogueError.message);

    auto ownedDialogue = access.queryDialogue(dialogue, sid, "history", "", 1, 0);
    const originalDialogueText = ownedDialogue.matches[0].text;
    ownedDialogue.matches[0].text = "client dialogue mutation";
    ownedDialogue.matches[0].episode.sessionId = "client mutation";
    auto freshDialogue = access.queryDialogue(dialogue, sid, "history", "", 1, 0);
    assert(freshDialogue.matches[0].text == originalDialogueText);
    assert(freshDialogue.matches[0].episode.sessionId == sid.toString);
    assert(freshDialogue.matches.ptr !is ownedDialogue.matches.ptr);

    auto ownedReasoning = access.queryReasoning(reasoning, sid, "decision", "", 1, 0);
    const originalReasoningText = ownedReasoning.matches[0].text;
    ownedReasoning.matches[0].text = "client reasoning mutation";
    auto freshReasoning = access.queryReasoning(reasoning, sid, "decision", "", 1, 0);
    assert(freshReasoning.matches[0].text == originalReasoningText);
    assert(freshReasoning.matches.ptr !is ownedReasoning.matches.ptr);

    noDialogue.message = "client message mutation";
    auto freshMissing = access.queryDialogue(dialogue, missingSid, "", "unused vector", 10, 0);
    assert(freshMissing.message == "No dialogue history indexed for this session yet.");
}

@("independent owners concurrently query distinct history indices with gated private embedders")
unittest {
    auto area = testArea("access_concurrent_history");
    scope (exit)
        area.cleanup();
    auto firstDir = (area ~ "first").AbsolutePath;
    auto secondDir = (area ~ "second").AbsolutePath;
    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();
    auto firstIndex = makeHistoryDialogueIndex(firstDir, &sys);
    auto secondIndex = makeHistoryDialogueIndex(secondDir, &sys);
    scope (exit) {
        firstIndex.dispose();
        secondIndex.dispose();
    }
    auto firstReasoningIndex = makeHistoryReasoningIndex(firstDir, firstIndex);
    auto secondReasoningIndex = makeHistoryReasoningIndex(secondDir, secondIndex);
    auto sid = SessionId("20240101-120000-abcd");
    seedHistory(firstDir, sid.toString, [1L], ["first owner dialogue shared"], Kind.dialogue);
    seedHistory(secondDir, sid.toString, [1L], ["second owner dialogue shared"], Kind.dialogue);
    seedHistory(firstDir, sid.toString, [1L], ["first owner reasoning shared"], Kind.reasoning);
    seedHistory(secondDir, sid.toString, [1L], ["second owner reasoning shared"], Kind.reasoning);

    auto embeddingGate = new OwnerStartGate;
    auto firstEmbedder = new AccessTestEmbedder(false, embeddingGate);
    auto secondEmbedder = new AccessTestEmbedder(false, embeddingGate);
    auto first = new OwnedRagAccess(new RAG(firstEmbedder,
            RagDatabaseConfig(area ~ "missing" ~ "first.db", "first primary"), null));
    auto second = new OwnedRagAccess(new RAG(secondEmbedder,
            RagDatabaseConfig(area ~ "missing" ~ "second.db", "second primary"), null));
    scope (exit) {
        first.close();
        second.close();
    }

    DialogueQueryResult firstDialogue;
    DialogueQueryResult secondDialogue;
    ReasoningQueryResult firstReasoning;
    ReasoningQueryResult secondReasoning;
    runOwnerPair(first, second, (owner) {
        firstDialogue = owner.queryDialogue(firstIndex, sid, "", "shared semantic", 10, 0);
        firstReasoning = owner.queryReasoning(firstReasoningIndex, sid, "",
            "shared semantic", 10, 0);
    }, (owner) {
        secondDialogue = owner.queryDialogue(secondIndex, sid, "", "shared semantic", 10, 0);
        secondReasoning = owner.queryReasoning(secondReasoningIndex, sid, "",
            "shared semantic", 10, 0);
    });

    assert(firstDialogue.hasHistory && firstDialogue.matches.length == 1);
    assert(secondDialogue.hasHistory && secondDialogue.matches.length == 1);
    assert(firstDialogue.matches[0].text.canFind("first owner dialogue"));
    assert(secondDialogue.matches[0].text.canFind("second owner dialogue"));
    assert(firstReasoning.hasHistory && firstReasoning.matches.length == 1);
    assert(secondReasoning.hasHistory && secondReasoning.matches.length == 1);
    assert(firstReasoning.matches[0].text.canFind("first owner reasoning"));
    assert(secondReasoning.matches[0].text.canFind("second owner reasoning"));
    assert(firstEmbedder.queryCalls == 2 && secondEmbedder.queryCalls == 2);
    assert(!firstEmbedder.concurrentCall && !secondEmbedder.concurrentCall);
    assert(firstDialogue.matches.ptr !is secondDialogue.matches.ptr);
    assert(firstReasoning.matches.ptr !is secondReasoning.matches.ptr);

    firstDialogue.matches[0].text = "client mutation";
    auto freshFirst = first.queryDialogue(firstIndex, sid, "first", "", 10, 0);
    assert(freshFirst.matches[0].text.canFind("first owner dialogue"));
    assert(secondDialogue.matches[0].text.canFind("second owner dialogue"));
}

@("history DTO copies never alias retained result storage")
unittest {
    void assertDetached(R)(R raw) {
        auto copy = ownedCopy(raw);
        assert(copy.hasHistory == raw.hasHistory);
        assert(copy.message == raw.message);
        assert(copy.message.ptr !is raw.message.ptr);
        auto expectedMessage = raw.message;

        if (raw.matches.length > 0) {
            assert(copy.matches.length == raw.matches.length);
            assert(copy.matches.ptr !is raw.matches.ptr);
            assert(copy.matches[0].text.ptr !is raw.matches[0].text.ptr);
            assert(copy.matches[0].episode.sessionId.ptr !is raw.matches[0].episode.sessionId.ptr);
            assert(copy.matches[0].episode == raw.matches[0].episode);
            auto expectedText = raw.matches[0].text;
            auto expectedSessionId = raw.matches[0].episode.sessionId;
            raw.matches[0].text = "source mutation";
            raw.matches[0].episode.sessionId = "source mutation";
            assert(copy.matches[0].text == expectedText);
            assert(copy.matches[0].episode.sessionId == expectedSessionId);
        } else {
            assert(copy.matches.length == 0);
        }

        raw.message = "source mutation";
        assert(copy.message == expectedMessage);
    }

    assertDetached(DialogueQueryResult([
        DialogueMatch(EpisodeMeta("dialogue-session", 1, 2, 3, Kind.dialogue),
                "dialogue text", 0.5)
    ], true, "dialogue message"));
    assertDetached(DialogueQueryResult(null, false, "No dialogue history indexed."));
    assertDetached(DialogueQueryResult(null, false, "error: dialogue query failed"));

    assertDetached(ReasoningQueryResult([
        ReasoningMatch(EpisodeMeta("reasoning-session", 4, 5, 6,
                Kind.reasoning), "reasoning text", 0.75)
    ], true, "reasoning message"));
    assertDetached(ReasoningQueryResult(null, false, "No reasoning history indexed."));
    assertDetached(ReasoningQueryResult(null, false, "error: reasoning query failed"));
}

@("auto-optimize reads the counter before bounded optimization and reset")
unittest {
    import core.time : msecs;

    string[] calls;
    Duration observedCeiling;
    auto below = performAutoOptimize(3, 35.msecs, () {
        calls ~= "counter";
        return 2L;
    }, (Duration ceiling) { calls ~= "optimize"; }, () { calls ~= "reset"; });
    assert(!below.attempted && !below.optimized && below.error.length == 0);
    assert(calls == ["counter"]);

    calls.length = 0;
    auto completed = performAutoOptimize(2, 35.msecs, () {
        calls ~= "counter";
        return 2L;
    }, (Duration ceiling) { calls ~= "optimize"; observedCeiling = ceiling; }, () {
        calls ~= "reset";
    });
    assert(completed.attempted && completed.optimized && completed.error.length == 0);
    assert(calls == ["counter", "optimize", "reset"]);
    assert(observedCeiling == 35.msecs);
}

@("auto-optimize failures report their stage and never skip ahead")
unittest {
    import core.time : msecs;

    string[] calls;
    long readCounter() {
        calls ~= "counter";
        throw new Exception("injected read failure");
    }

    auto readFailure = performAutoOptimize(1, 5.msecs, &readCounter, (Duration _) {
        calls ~= "optimize";
    }, () { calls ~= "reset"; });
    assert(!readFailure.attempted && !readFailure.optimized);
    assert(readFailure.error.canFind("counter read failed: injected read failure"));
    assert(calls == ["counter"]);

    calls.length = 0;
    auto optimizeFailure = performAutoOptimize(1, 5.msecs, () {
        calls ~= "counter";
        return 1L;
    }, (Duration _) {
        calls ~= "optimize";
        throw new Exception("injected optimize failure");
    }, () { calls ~= "reset"; });
    assert(optimizeFailure.attempted && !optimizeFailure.optimized);
    assert(optimizeFailure.error.canFind("optimize failed: injected optimize failure"));
    assert(calls == ["counter", "optimize"]);

    calls.length = 0;
    auto resetFailure = performAutoOptimize(1, 5.msecs, () {
        calls ~= "counter";
        return 1L;
    }, (Duration _) { calls ~= "optimize"; }, () {
        calls ~= "reset";
        throw new Exception("injected reset failure");
    });
    assert(resetFailure.attempted && !resetFailure.optimized);
    assert(resetFailure.error.canFind("counter reset failed: injected reset failure"));
    assert(calls == ["counter", "optimize", "reset"]);
}

version (unittest) {
    private final class ExternalOwnerTestStop : DependentStopPort {
        override void requestStop(string shutdownId) {
        }
    }

    @("external owner close failure preserves its barrier and first failed outcome")
    unittest {
        import std.algorithm : canFind;
        import std.exception : collectException;

        size_t backendFinalizations;
        size_t closeCalls;
        size_t ordinaryOpenCalls;
        auto factory = new RagAccessFactory(() {
            ++ordinaryOpenCalls;
            return null;
        });
        auto registry = new ServiceLifetimeRegistry(factory, () {
            ++backendFinalizations;
        });
        registry.register("custom-resource", new ExternalOwnerTestStop);
        auto owner = factory.acquireExternal("custom-resource");
        owner.markOpen();
        assert(ordinaryOpenCalls == 0 && factory.openedOwners == 1);
        assert(factory.outstandingOwners == 1);

        const error = owner.close(() {
            ++closeCalls;
            throw new Exception("injected custom close failure");
        });
        assert(error.canFind("injected custom close failure"));
        assert(closeCalls == 1 && factory.outstandingOwners == 1);
        assert(registry.terminalOutcome("custom-resource").state == DependentState.failed);

        const repeated = owner.close(() { ++closeCalls; });
        assert(repeated == error && closeCalls == 1);
        assert(factory.outstandingOwners == 1);
        registry.recordStopped("custom-resource");
        assert(registry.terminalOutcome("custom-resource").error == error);

        registry.beginFinalDestruction("shutdown-external-failure");
        registry.allowDegradedFinalization("custom close failed");
        assert(collectException(registry.destroyAfterBarriers()) !is null);
        assert(backendFinalizations == 0);
    }

    @(
            "external owner successful close settles pending accounting and failed operation remains terminal")
    unittest {
        size_t backendFinalizations;
        size_t notifications;
        auto factory = new RagAccessFactory(() => null);
        auto registry = new ServiceLifetimeRegistry(factory, () {
            ++backendFinalizations;
        });
        registry.register("custom-resource", new ExternalOwnerTestStop);
        auto owner = factory.acquireExternal("custom-resource");
        registry.observeTerminal((DependentRecord outcome) {
            ++notifications;
            assert(registry.snapshot().length == 1);
            assert(registry.terminalOutcome(outcome.userId) == outcome);
        });

        const error = owner.close(() {}, "injected final operation failure");
        assert(error == "injected final operation failure");
        assert(factory.outstandingOwners == 0);
        assert(notifications == 1);
        registry.recordStopped("custom-resource");
        assert(notifications == 1);
        assert(registry.terminalOutcome("custom-resource").state == DependentState.failed);
        assert(registry.terminalOutcome("custom-resource").error == error);

        registry.beginFinalDestruction("shutdown-operation-failure");
        registry.allowDegradedFinalization("final operation failed");
        registry.destroyAfterBarriers();
        assert(backendFinalizations == 1 && notifications == 1);
    }

    @("terminal observer replays committed closure and unconfirmed work keeps its owner barrier")
    unittest {
        import std.exception : collectException;

        size_t backendFinalizations;
        size_t notifications;
        auto factory = new RagAccessFactory(() => null);
        auto registry = new ServiceLifetimeRegistry(factory, () {
            ++backendFinalizations;
        });
        registry.register("closed-resource", new ExternalOwnerTestStop);
        auto closed = factory.acquireExternal("closed-resource");
        closed.markOpen();
        assert(closed.close(() {}).length == 0);
        assert(factory.outstandingOwners == 0);

        registry.observeTerminal((DependentRecord outcome) {
            ++notifications;
            assert(registry.terminalOutcome(outcome.userId) == outcome);
            if (outcome.userId == "closed-resource")
                assert(outcome.state == DependentState.stopped);
            else
                assert(outcome.state == DependentState.failed);
        });
        assert(notifications == 1);
        registry.recordFailure("closed-resource", "late failure cannot replace success");
        assert(notifications == 1);
        assert(registry.terminalOutcome("closed-resource").state == DependentState.stopped);

        registry.register("unconfirmed-resource", new ExternalOwnerTestStop);
        auto unconfirmed = factory.acquireExternal("unconfirmed-resource");
        bool callbackRan;
        const error = unconfirmed.close(() { callbackRan = true; }, null, false);
        assert(callbackRan && error.length && factory.outstandingOwners == 1);
        assert(notifications == 2);
        assert(registry.terminalOutcome("unconfirmed-resource").state == DependentState.failed);
        registry.beginFinalDestruction("shutdown-unconfirmed-work");
        registry.allowDegradedFinalization("unconfirmed final operations");
        assert(collectException(registry.destroyAfterBarriers()) !is null);
        assert(backendFinalizations == 0);
    }
}
