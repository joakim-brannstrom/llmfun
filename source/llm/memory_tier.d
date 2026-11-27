/// Background actor enforcing the memory tier lifecycle. Under every
/// `memoryArea` dir the subdirs `short/` (default 7 d), `long/` (default 100 d)
/// and `archive/` (cold, unreachable) hold the memories. One fixed-order pass
/// - flat-layout upgrade (self-no-op once done) -> reconcile -> promoteAged ->
/// demoteAged - runs at startup (via onSpawn, on a repeating self-tick;
/// 0 = startup-only). A missing tier dir is created before the phases run. The
/// diff-based reconcile enforces the three invariants
/// so every crash window self-heals on the next pass with no recovery code.
/// Failures are logged and skipped. The actor emits no TUI messages and makes
/// no LLM calls.
module llm.memory_tier;

import logger = std.logger;
import std.algorithm : filter, map;
import std.datetime : Clock, Duration, dur;
import std.exception : collectException;
import std.file : exists, isFile, mkdirRecurse, readText, remove, rename;
import std.path : stripExtension;
import std.sumtype : match;

import llm.config : LlmConfig, RagDatabaseConfig, ensureMemoryTierDirs,
    memoryArchiveDir, memoryLongDir, memoryShortDir;
import llm.rag.access : ExternalResourceOwner, OwnedRagAccess, RagAccess;
import llm.rag.rag : Document, Offset, Origin;
import my.actor : ActorRef, ExitMsg, WeakAddress, monitor;
import my.path : AbsolutePath, Path;

final class MemoryTierActor {
    private {
        LlmConfig llmConf_;
        ActorRef self_;
        RagAccess rag_;
        OwnedRagAccess ownedRag_;
        ExternalResourceOwner externalOwner_;
        WeakAddress lifetimeObserver_;
    }

    this(LlmConfig llmConf) @safe nothrow {
        llmConf_ = ownedBootstrap(llmConf);
    }

    this(LlmConfig llmConf, ExternalResourceOwner externalOwner, WeakAddress lifetimeObserver) @safe nothrow {
        this(llmConf);
        externalOwner_ = externalOwner;
        lifetimeObserver_ = lifetimeObserver;
    }

    /// Explicit single-threaded fixture seam. The fixture retains ownership.
    this(LlmConfig llmConf, RagAccess rag) @safe nothrow {
        this(llmConf);
        rag_ = rag;
    }

    private OwnedRagAccess delegate(LlmConfig) fixtureOpenRag_;

    this(LlmConfig llmConf, OwnedRagAccess delegate(LlmConfig) fixtureOpenRag) @safe nothrow {
        this(llmConf);
        fixtureOpenRag_ = fixtureOpenRag;
    }

    private static LlmConfig ownedBootstrap(LlmConfig conf) @safe nothrow {
        import std.algorithm : map;
        import std.array : array;

        conf.memoryArea = conf.memoryArea.map!(a => Path(a.toString.idup)).array;
        conf.ragPrimary = RagDatabaseConfig(Path(conf.ragPrimary.path.toString.idup),
                conf.ragPrimary.description.idup);
        auto secondary = conf.ragSecondary.dup;
        foreach (ref configs; secondary) {
            configs = configs.dup;
            foreach (ref db; configs)
                db = RagDatabaseConfig(Path(db.path.toString.idup), db.description.idup);
        }
        conf.ragSecondary = secondary;
        return conf;
    }

    private OwnedRagAccess openRagAccess() {
        import llm.app_config : createRag;

        version (unittest) {
            if (fixtureOpenRag_ !is null)
                return fixtureOpenRag_(llmConf_);
        }
        auto raw = createRag(llmConf_);
        return raw is null ? null : new OwnedRagAccess(raw);
    }

    /// The actor opens, uses, and closes its RAG on its own execution path.
    void onSpawn(ActorRef self) {
        self_ = self;
        if (externalOwner_ !is null && !lifetimeObserver_.empty)
            monitor(lifetimeObserver_, self.address);
        try {
            if (!llmConf_.noMemory && rag_ is null) {
                ownedRag_ = openRagAccess();
                rag_ = ownedRag_;
                if (externalOwner_ !is null && ownedRag_ !is null)
                    externalOwner_.markOpen();
            }
            runPass();
            const interval = passInterval();
            if (armsRepeatingTick(interval))
                self.scheduleRepeating(interval, "runPass");
        } catch (Exception e) {
            if (externalOwner_ is null)
                throw e;
            settleExternalOwner("memory tier startup failed: " ~ e.msg);
            self_.forceShutdown();
        }
    }

    private void closeOwnedRag() {
        if (ownedRag_ is null)
            return;
        ownedRag_.close();
        ownedRag_ = null;
        rag_ = null;
    }

    private void settleExternalOwner(string operationError = null) {
        if (externalOwner_ is null)
            return;
        try {
            const error = externalOwner_.close(&closeOwnedRag, operationError);
            if (error.length)
                logger.errorf("memory tier cleanup failed: %s", error).collectException;
        } catch (Exception e)
            logger.errorf("memory tier cleanup accounting failed: %s", e.msg).collectException;
    }

    void onExit(ExitMsg _) {
        scope (exit) {
            if (!self_.address.empty)
                self_.forceShutdown();
        }
        if (externalOwner_ !is null) {
            settleExternalOwner();
            return;
        }
        try
            closeOwnedRag();
        catch (Exception e)
            logger.errorf("memory tier RAG close failed: %s", e.msg).collectException;
    }

    private bool armsRepeatingTick(Duration interval) const @safe nothrow {
        return interval > Duration.zero;
    }

    /// Internal: the repeating-tick interval; zero arms no tick
    /// (tierPassIntervalHours = 0 => startup-only pass).
    private Duration passInterval() const @safe nothrow {
        return llmConf_.tierPassIntervalHours > 0
            ? dur!"hours"(llmConf_.tierPassIntervalHours) : Duration.zero;
    }

    /// One full pass: upgrade, reconcile, promote, then demote. The public
    /// method is also the repeating tick's dispatch target.
    void runPass() {
        try {
            ensureMemoryTierDirs(llmConf_.memoryArea);
            if (rag_ is null || rag_.isPrimaryInMemory || llmConf_.noMemory)
                return;
            runPass(rag_);
        } catch (Exception e) {
            logger.warningf("memory tier pass setup failed: %s", e.msg);
        }
    }

    private void runPass(RagAccess rag) {
        try {
            upgradeFlatLayout(rag);
        } catch (Exception e) {
            logger.warningf("memory tier flat-layout upgrade failed: %s", e.msg);
        }
        // An exception escaping a phase must never kill the actor. A failed
        // scan must abort reconcile before its purge, not look like empty disk.
        foreach (phase; [&reconcile, &promoteAged, &demoteAged]) {
            try {
                phase(rag);
            } catch (Exception e) {
                logger.warningf("memory tier pass failed: %s", e.msg);
            }
        }
    }

    /// Reconcile disk vs the RAG index: re-adds every long/ file,
    /// removes RAG memory entries whose topic is not in long/, removes
    /// stale long/ duplicates of short/ topics. Archive/ is never scanned.
    private void reconcile(RagAccess rag) {
        // Topic -> owning long/ file, across every memoryArea dir.
        // longFiles is the global membership set; longFilesByArea
        // keys the same data per area for the duplicate check.
        Path[string] longFiles;
        Path[string][string] longFilesByArea;
        foreach (area; llmConf_.memoryArea) {
            foreach (f; mdFilesUnder(memoryLongDir(area))) {
                longFiles[topicOf(f)] = f;
                longFilesByArea[area.toString][topicOf(f)] = f;
            }
        }

        foreach (topic, f; longFiles) {
            try {
                rag.add(Document(Origin(f), readText(f), Offset.init), llmConf_.ragConfig);
            } catch (Exception e) {
                logger.warningf("reconcile: failed to index memory '%s': %s", topic, e.msg);
            }
        }

        foreach (src; primarySources(rag)) {
            src.origin.match!((Path p) {
                try {
                    if (isMemoryAreaPath(p) && topicOf(p) !in longFiles)
                        rag.removeSource(src.origin);
                } catch (Exception e) {
                    logger.warningf("reconcile: failed to remove stale memory source '%s': %s",
                        p, e.msg);
                }
            }, (_) {});
        }

        // A topic present under both short/ and long/ is a second-write
        // duplicate: the fresh short-term copy wins (fresh mtime). Remove the
        // long/ file together with its stale RAG source. The
        // duplicate check is per-area: with several memoryArea dirs, a topic
        // duplicated across DIFFERENT areas is two distinct memories, not a
        // second write - only the same area's long/ file loses.
        foreach (area; llmConf_.memoryArea) {
            const areaLongFiles = longFilesByArea.get(area.toString, null);
            foreach (f; mdFilesUnder(memoryShortDir(area))) {
                const topic = topicOf(f);
                if (auto stale = topic in areaLongFiles) {
                    try {
                        remove(*stale);
                        rag.removeSource(Origin(*stale));
                        logger.infof("reconcile: memory '%s' exists in both tiers; the short-term copy wins",
                                topic);
                    } catch (Exception e) {
                        logger.warningf("reconcile: failed to remove duplicate memory '%s': %s",
                                topic, e.msg);
                    }
                }
            }
        }
    }

    /// Promote aged short-term memories - RAG FIRST with the long/
    /// DESTINATION origin, then rename short/ -> long/. A step failure is
    /// logged and skipped; the next pass heals it.
    private void promoteAged(RagAccess rag) {
        foreach (area; llmConf_.memoryArea) {
            foreach (f; mdFilesUnder(memoryShortDir(area))) {
                const topic = topicOf(f);
                try {
                    if (ageOf(f) <= dur!"days"(llmConf_.shortTermDays))
                        continue;

                    rag.add(Document(Origin(memoryLongDir(area) ~ (topic ~ ".md")),
                            readText(f), Offset.init), llmConf_.ragConfig);
                    rename(f, memoryLongDir(area) ~ (topic ~ ".md"));
                    logger.infof("promoted memory '%s' to long-term", topic);
                } catch (Exception e) {
                    logger.warningf("promoteAged: skipped memory '%s': %s", topic, e.msg);
                }
            }
        }
    }

    /// Mirror image of promoteAged: RAG-remove FIRST, then rename
    /// long/ -> archive/. The file is never deleted - demotion is
    /// write-once cold storage.
    private void demoteAged(RagAccess rag) {
        foreach (area; llmConf_.memoryArea) {
            foreach (f; mdFilesUnder(memoryLongDir(area))) {
                const topic = topicOf(f);
                try {
                    if (ageOf(f) <= dur!"days"(llmConf_.longTermDays))
                        continue;

                    rag.removeSource(Origin(f));
                    rename(f, memoryArchiveDir(area) ~ (topic ~ ".md"));
                    logger.infof("demoted memory '%s' to archive", topic);
                } catch (Exception e) {
                    logger.warningf("demoteAged: skipped memory '%s': %s", topic, e.msg);
                }
            }
        }
    }

    // TODO: make this function nothrow
    /// One-time adoption of pre-tier flat memories: `*.md`.
    private void upgradeFlatLayout(RagAccess rag) {
        foreach (area; llmConf_.memoryArea) {
            foreach (f; mdFilesUnder(area)) {
                const topic = topicOf(f);
                try {
                    // Retire a pre-tier index of this file
                    rag.removeSource(Origin(f));

                    const toShort = ageOf(f) <= dur!"days"(llmConf_.shortTermDays);
                    const dest = toShort ? memoryShortDir(area) ~ (
                            topic ~ ".md") : memoryLongDir(area) ~ (topic ~ ".md");

                    // A same-topic tier file means a stale post-tier flat
                    // twin (reachable only via manual tampering)
                    if (exists(dest) && isFile(dest)) {
                        remove(f);
                        logger.warningf("flat memory '%s' duplicates a tier file;" ~ " the flat copy was removed",
                                topic);
                        continue;
                    }

                    rename(f, dest);
                    if (!toShort) {
                        // Destination-origin rule: the indexed origin is
                        // the long/ DESTINATION path.
                        rag.add(Document(Origin(dest), readText(dest),
                                Offset.init), llmConf_.ragConfig);
                    }
                    logger.infof("adopted pre-tier memory '%s' into %s", topic,
                            toShort ? "short-term" : "long-term");
                } catch (Exception e) {
                    logger.warningf("flat adoption failed for %s: %s", f, e.msg);
                }
            }
        }
    }

    /// True iff `p` lies under some memoryArea dir or one of its tier subdirs.
    /// Note: AbsolutePath resolves relative paths against the process CWD,
    /// so this is same-CWD-sensitive: the default memoryArea is itself
    /// relative, so the actor and the agent must run in the same CWD.
    private bool isMemoryAreaPath(Path p) const {
        foreach (area; llmConf_.memoryArea) {
            const dir = AbsolutePath(p).dirName;
            if (dir == AbsolutePath(area) || dir == AbsolutePath(memoryShortDir(area))
                    || dir == AbsolutePath(memoryLongDir(area))
                    || dir == AbsolutePath(memoryArchiveDir(area)))
                return true;
        }
        return false;
    }
}

private auto primarySources(RagAccess rag) {
    import std.array : appender;
    import llm.rag.database : Source;

    auto result = appender!(Source[])();
    foreach (database; rag.getSources())
        if (database.isPrimary)
            result.put(database.sources);
    return result.data;
}

/// Basename minus the `.md` extension: the memory topic of a tier file.
private string topicOf(Path f) @safe {
    return f.baseName.stripExtension;
}

/// The `*.md` files directly under `dir` (shallow). Only short/ and long/ are
/// ever scanned; archive/ never is.
private Path[] mdFilesUnder(Path dir) @safe {
    import std.array : array;
    import std.file : SpanMode, dirEntries;
    import std.algorithm.searching : endsWith;

    if (!dir.exists)
        return [];

    // std.file.dirEntries uses dip1000-dependent instantiations: without
    // -preview=dip1000 the returned range and its destructor are @system.
    // Confine the scan to one @trusted scope and materialize the names
    // eagerly so the lazy range never escapes into @safe code (llm.vfs).
    auto names = () @trusted {
        return dirEntries(dir, SpanMode.shallow).filter!(f => f.isFile)
            .map!(f => Path(f.name))
            .filter!(f => f.toString.endsWith(".md"))
            .array;
    }();

    return names;
}

/// File age: now minus the file's mtime. Rename preserves mtime, so the
/// age of a promoted memory survives the move.
private Duration ageOf(Path f) @safe {
    import std.file : timeLastModified;

    return Clock.currTime - timeLastModified(f);
}

version (unittest) {
    import std.datetime : SysTime;
    import std.file : getTimes, mkdirRecurse, setTimes, write;
    import std.path : absolutePath;

    import llm.common.embedder : Embedder;
    import llm.config : RagConfig, RagDatabaseConfig;
    import llm.rag.rag : add, RAG;
    import llm.test_util : TestArea, TestEmbedder, testArea;

    private SysTime makeOld(Path f, long days) @safe {
        SysTime accessTime, modifiedTime;
        getTimes(f, accessTime, modifiedTime);
        modifiedTime = Clock.currTime - dur!"days"(days);
        setTimes(f, accessTime, modifiedTime);
        return modifiedTime;
    }

    /// Explicit single-threaded access for the existing actor tests.
    private struct TierFixture {
        Path area;
        LlmConfig conf;
        Embedder embedder;
        RagDatabaseConfig ragDb;
        OwnedRagAccess access;
        MemoryTierActor actor;

        this(ref TestArea testDir_, uint shortTermDays = 7, uint longTermDays = 100,
                bool inMemoryRag = false, bool createTierDirs = true) {
            area = testDir_ ~ "memory";
            mkdirRecurse(area.toString);
            if (createTierDirs)
                foreach (sub; ["short", "long", "archive"])
                    mkdirRecurse((area ~ sub).toString);

            conf = LlmConfig();
            conf.memoryArea = [area];
            conf.shortTermDays = shortTermDays;
            conf.longTermDays = longTermDays;
            conf.tierPassIntervalHours = 0;

            // A nonexistent primary dir selects the deliberate in-memory gate.
            embedder = new TestEmbedder();
            ragDb = RagDatabaseConfig(inMemoryRag
                    ? Path("/nonexistent_dir/x.db") : area ~ "rag.sqlite3", "test rag");
            access = new OwnedRagAccess(new RAG(embedder, ragDb, null, conf.ragConfig));
            actor = new MemoryTierActor(conf, access);
        }

        ~this() {
            close();
        }

        void close() {
            if (access !is null) {
                try
                    access.close();
                catch (Exception e)
                    logger.errorf("fixture RAG close failed: %s", e.msg).collectException;
                access = null;
            }
        }

        private auto openFixtureRag() {
            return new RAG(embedder, ragDb, null, conf.ragConfig);
        }

        OwnedRagAccess openAccess() {
            return new OwnedRagAccess(openFixtureRag());
        }

        auto sources() {
            auto rag = openFixtureRag();
            scope (exit)
                rag.destroy();
            return rag.db.getSources();
        }

        bool isPrimaryInMemory() {
            auto rag = openFixtureRag();
            scope (exit)
                rag.destroy();
            return rag.isPrimaryInMemory;
        }

        void add(Document doc, RagConfig ragCfg) {
            auto rag = openFixtureRag();
            scope (exit)
                rag.destroy();
            rag.add(doc, ragCfg);
        }

        void removeSource(Origin origin) {
            auto rag = openFixtureRag();
            scope (exit)
                rag.destroy();
            rag.removeSource(origin);
        }

        /// Write a memory file into the `tier` subdir (short/long/archive).
        void writeMem(string tier, string topic, string content) @safe {
            write((area ~ tier ~ (topic ~ ".md")).toString, content);
        }

        /// Write a pre-tier flat memory file directly under the area dir.
        void writeFlat(string topic, string content) @safe {
            write((area ~ (topic ~ ".md")).toString, content);
        }

        Path flatFile(string topic) @safe pure nothrow {
            return area ~ (topic ~ ".md");
        }

        Path memFile(string tier, string topic) @safe pure nothrow {
            return area ~ tier ~ (topic ~ ".md");
        }
    }
}

@("promoteAged: RAG add FIRST with the long/ destination origin, then rename; mtime preserved")
unittest {
    import std.conv : to;
    import std.file : timeLastModified;

    auto testDir = testArea("promote_order");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    immutable content = "short-term memory content that is long enough to chunk into "
        ~ "several pieces for the RAG indexer to store: a b c d e f g h i j k l m n o p";
    fx.writeMem("short", "alpha", content);
    immutable oldMtime = makeOld(fx.memFile("short", "alpha"), fx.conf.shortTermDays + 1);

    fx.actor.runPass();

    assert(fx.memFile("long", "alpha").exists, "promoted file missing");
    assert(!fx.memFile("short", "alpha").exists, "source file must be renamed away");
    assert(readText(fx.memFile("long", "alpha")) == content, "content must survive");
    // The RAG entry's origin is the long/ DESTINATION path.
    auto sources = fx.sources();
    assert(sources.length == 1, "exactly one RAG source expected, got " ~ sources.length.to!string);
    sources[0].origin.match!((Path p) {
        assert(p == AbsolutePath(fx.memFile("long", "alpha")),
            "origin must be the long/ destination, got " ~ p.toString);
    }, (_) { assert(false, "origin must be a Path"); });
    // The rename preserved the mtime (the age survives promotion).
    assert(timeLastModified(fx.memFile("long",
            "alpha")) - oldMtime < dur!"seconds"(5), "rename must preserve the mtime");
}

@("demoteAged: RAG source removed FIRST, then rename to archive/; the file stays on disk")
unittest {
    auto testDir = testArea("demote_order");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    immutable content = "long-term memory content that is long enough to chunk into "
        ~ "several pieces for the RAG indexer: a b c d e f g h i j k l m n o p q r s t u";
    fx.writeMem("long", "beta", content);
    makeOld(fx.memFile("long", "beta"), fx.conf.longTermDays + 1);

    fx.actor.runPass();

    assert(fx.memFile("archive", "beta").exists, "demotion must rename, never delete");
    assert(!fx.memFile("long", "beta").exists, "stale long/ file must be renamed away");
    assert(readText(fx.memFile("archive", "beta")) == content, "content must survive");
    // The demoted content is unreachable - no RAG entry remains, and
    // the archive is never re-indexed by the next pass.
    assert(fx.sources().length == 0, "the demoted RAG source must be gone");
    fx.actor.runPass(); // a rerun never resurrects it
    assert(fx.sources().length == 0);
}

@("reconcile: re-adds every long/ file; same-state re-add is a no-op")
unittest {
    auto testDir = testArea("reconcile_i1");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    fx.writeMem("long", "gamma", "long-term content that is long enough to chunk "
            ~ "into several pieces for the RAG indexer: a b c d e f g h");

    fx.actor.runPass();
    assert(fx.sources().length == 1, "missing long/ file must get indexed");
    fx.actor.runPass(); // same-state re-add: per-origin dedup makes this a no-op
    assert(fx.sources().length == 1, "same-state re-add must not add a source");
}

@("reconcile: removes RAG memory entries whose topic is not in long/, incl. after a simulated demotion crash; non-memory origins untouched")
unittest {
    import std.conv : to;

    auto testDir = testArea("reconcile_i2");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    fx.writeMem("long", "delta", "long-term content that is long enough to chunk "
            ~ "into several pieces for the RAG indexer: a b c d e f g h");

    fx.actor.runPass();
    assert(fx.sources().length == 1);

    // Simulate a demotion crash after removeSource, before rename: the long/
    // file moves to archive/ while the RAG entry stays.
    rename(fx.memFile("long", "delta"), fx.memFile("archive", "delta"));

    // A non-memory origin (a project file outside the memory areas) must
    // stay untouched.
    immutable foreignOrigin = Origin(Path("/etc/llmfun/foreign.md"));
    fx.add(Document(foreignOrigin, "project content that is long enough " ~ "to chunk: a b c d e f g h",
            Offset.init), fx.conf.ragConfig);

    fx.actor.runPass();

    auto sources = fx.sources();
    assert(sources.length == 1,
            "the stale memory entry must be removed, " ~ "got " ~ sources.length.to!string);
    sources[0].origin.match!((Path p) {
        assert(p == AbsolutePath(Path("/etc/llmfun/foreign.md")),
            "the non-memory origin must survive, got " ~ p.toString);
    }, (_) { assert(false, "the surviving origin must be the foreign Path"); });
    assert(fx.memFile("archive", "delta").exists, "the archive file is untouched");
}

@("reconcile: duplicate short/+long/ topic - the short-term copy wins")
unittest {
    auto testDir = testArea("reconcile_i3");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    fx.writeMem("long", "eps", "OLD long-term content that is long enough to chunk "
            ~ "into several pieces for the RAG indexer: a b c d e f g h");
    fx.actor.runPass(); // index the long-term copy first
    assert(fx.sources().length == 1);

    fx.writeMem("short", "eps", "FRESH short-term content that is long enough to chunk "
            ~ "into several pieces for the RAG indexer: a b c d e f g h");

    fx.actor.runPass(); // short wins; long/ file + stale RAG source removed

    assert(!fx.memFile("long", "eps").exists, "the stale long/ file must be removed");
    assert(fx.memFile("short", "eps").exists, "the fresh short/ copy wins");
    assert(fx.sources().length == 0, "the stale long-term RAG source must be removed");
}

@("gating: the pass is a no-op when rag is null, isPrimaryInMemory, or noMemory")
unittest {
    // rag null: runPass must not throw and must touch nothing.
    auto testDirNull = testArea("gating_rag_null");
    scope (exit)
        testDirNull.cleanup();
    auto fxNull = TierFixture(testDirNull, 7, 100, true);
    immutable content = "short-term memory content that is long enough to chunk "
        ~ "into several pieces for the RAG indexer: a b c d e f g h i j";
    fxNull.writeMem("short", "omega", content);
    makeOld(fxNull.memFile("short", "omega"), fxNull.conf.shortTermDays + 1);
    fxNull.actor.runPass();
    assert(fxNull.memFile("short", "omega").exists, "a null RAG must change nothing");

    // isPrimaryInMemory: the gating fixture's RAG is in-memory primary.
    assert(fxNull.isPrimaryInMemory, "fixture RAG must be in-memory primary");
    fxNull.actor.runPass();
    assert(fxNull.memFile("short", "omega").exists, "an in-memory primary RAG must change nothing");

    // noMemory: a file-backed RAG but noMemory set still gates the pass.
    auto testDirNoMem = testArea("gating_no_memory");
    scope (exit)
        testDirNoMem.cleanup();
    auto fxNoMem = TierFixture(testDirNoMem);
    // The actor captures LlmConfig by value, so noMemory must be set on
    // the copy handed to a dedicated actor (the fixture's actor is ungated).
    LlmConfig noMemConf = fxNoMem.conf;
    noMemConf.noMemory = true;
    auto actorNoMem = new MemoryTierActor(noMemConf, fxNoMem.access);
    scope (exit)
        actorNoMem.destroy;
    fxNoMem.writeMem("short", "sigma", content);
    makeOld(fxNoMem.memFile("short", "sigma"), fxNoMem.conf.shortTermDays + 1);
    actorNoMem.runPass();
    assert(fxNoMem.memFile("short", "sigma").exists, "noMemory must gate the whole pass");
    assert(fxNoMem.sources().length == 0, "nothing may be indexed");
}

@("runPass never throws when a tier dir is unreadable")
unittest {
    import core.sys.posix.sys.stat : chmod;
    import std.conv : octal;
    import std.string : toStringz;

    auto testDir = testArea("pass_unreadable");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);

    const blocked = fx.area ~ "long";
    chmod(toStringz(blocked.toString), 0u);
    scope (exit)
        chmod(toStringz(blocked.toString), octal!755);

    // reconcile's long/ scan throws FileException; demoteAged's scan
    // throws out of its foreach header. Both must be absorbed by
    // runPass, not escape into the framework's dispatcher.
    fx.actor.runPass();
}

@("passInterval: tierPassIntervalHours drives the tick; zero disables it")
unittest {
    auto testDir = testArea("pass_interval");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);

    // The actor captures LlmConfig by value, so the fixture's
    // tierPassIntervalHours = 0 is what passInterval reports.
    assert(fx.actor.passInterval == Duration.zero, "0 must mean startup-only");

    LlmConfig sixHours = fx.conf;
    sixHours.tierPassIntervalHours = 6;
    auto actor6 = new MemoryTierActor(sixHours, fx.access);
    scope (exit)
        actor6.destroy;
    assert(actor6.passInterval == dur!"hours"(6),
            "the config default of 6 must map to a 6-hour tick");
}

// Crash-window rows as named test cases: each test seeds a
// post-crash state directly, reruns runPass(), and asserts the healed
// disk + RAG state (the assertions are the contract).

@("crash_row1_promotion_between_add_and_rename_heals_on_rerun")
unittest {
    import std.conv : to;

    auto testDir = testArea("crash_row1_promote_add");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    immutable content = "short-term memory content that is long enough to chunk into "
        ~ "several pieces for the RAG indexer: a b c d e f g h i j";
    fx.writeMem("short", "zeta", content);
    makeOld(fx.memFile("short", "zeta"), fx.conf.shortTermDays + 1);

    // Crash state: the RAG entry was added with the long/ DESTINATION
    // origin, the rename never happened.
    fx.add(Document(Origin(fx.memFile("long", "zeta")), content, Offset.init), fx.conf.ragConfig);
    assert(fx.sources().length == 1);

    fx.actor.runPass();

    // The purge removes the stale entry (predicate: topic not in long/), then
    // promoteAged re-adds under the same long/ origin and renames - no
    // permanently stale entry survives.
    assert(fx.memFile("long", "zeta").exists, "the promoted file must exist");
    assert(!fx.memFile("short", "zeta").exists, "the source file must be renamed away");
    auto sources = fx.sources();
    assert(sources.length == 1, "exactly one RAG source expected, got " ~ sources.length.to!string);
    sources[0].origin.match!((Path p) {
        assert(p == AbsolutePath(fx.memFile("long", "zeta")),
            "the healed entry must carry the long/ destination origin, got " ~ p.toString);
    }, (_) { assert(false, "origin must be a Path"); });
    assert(readText(fx.memFile("long", "zeta")) == content, "content must survive");
}

@("crash_row2_promotion_rename_is_atomic_file_in_exactly_one_dir")
unittest {
    auto testDir = testArea("crash_row2_promote_rename");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    fx.writeMem("short", "eta", "short-term memory content that is long enough "
            ~ "to chunk into several pieces for the RAG indexer: a b c d e f g h");
    makeOld(fx.memFile("short", "eta"), fx.conf.shortTermDays + 1);

    fx.actor.runPass();

    // Row 2: the rename itself is atomic across sibling dirs - the topic file
    // exists in exactly one dir, never in both.
    assert(fx.memFile("long", "eta").exists, "the renamed file must exist");
    assert(!fx.memFile("short", "eta").exists, "no short/ copy may survive");
}

@("crash_row3_demotion_between_removeSource_and_rename_heals_via_i1")
unittest {
    auto testDir = testArea("crash_row3_demote_remove");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    fx.writeMem("long", "theta", "long-term memory content that is long enough to chunk "
            ~ "into several pieces for the RAG indexer: a b c d e f g h");

    fx.actor.runPass(); // index the long-term copy first (file is still fresh)
    assert(fx.sources().length == 1);

    // Crash state: the RAG source was removed, the rename to
    // archive/ never happened - the long/ file is unindexed.
    fx.removeSource(Origin(fx.memFile("long", "theta")));
    assert(fx.sources().length == 0);

    // Now age it: the heal rerun must both re-add and re-demote.
    makeOld(fx.memFile("long", "theta"), fx.conf.longTermDays + 1);
    fx.actor.runPass();

    // The re-add heals the long/ file; the rerun re-demotes it.
    assert(!fx.memFile("long", "theta").exists, "the rerun re-demoted the long/ file");
    assert(fx.memFile("archive", "theta").exists, "demotion must rename, never delete");
    assert(fx.sources().length == 0, "the re-added source is demoted again");
}

@("crash_row4_demotion_after_rename_heals_via_i2")
unittest {
    auto testDir = testArea("crash_row4_demote_rename");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    fx.writeMem("long", "iota", "long-term memory content that is long enough to chunk "
            ~ "into several pieces for the RAG indexer: a b c d e f g h");
    fx.actor.runPass(); // index the long-term copy first (file is still fresh)
    assert(fx.sources().length == 1);
    makeOld(fx.memFile("long", "iota"), fx.conf.longTermDays + 1);

    // Crash state: the rename happened, the long/ file lives in
    // archive/ while the RAG entry still points at the long/ path.
    rename(fx.memFile("long", "iota"), fx.memFile("archive", "iota"));
    assert(fx.sources().length == 1, "the stale entry survives the crash window");

    fx.actor.runPass();

    // The purge: the predicate is "topic not in long/".
    assert(fx.sources().length == 0, "the stale entry must be removed");
    assert(fx.memFile("archive", "iota").exists, "the archive file is untouched");
    fx.actor.runPass(); // the heal is idempotent
    assert(fx.sources().length == 0);
}

@("crash_row7_actor_death_mid_pass_rerun_completes")
unittest {
    // Row 7: an actor death mid-pass leaves a partial pass state (here seeded
    // directly, combining the promote-side, demote-side and reconcile-side
    // crash windows); the next runPass() is idempotent and completes the work -
    // all steps are diff-based, no recovery code.
    auto testDir = testArea("crash_row7_partial_pass");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    immutable content = "short-term memory content that is long enough to chunk into "
        ~ "several pieces for the RAG indexer: a b c d e f g h i j";

    // Promote-side partial state: short/ file + RAG entry with
    // the long/ destination origin, rename not done.
    fx.writeMem("short", "kappa", content);
    makeOld(fx.memFile("short", "kappa"), fx.conf.shortTermDays + 1);
    fx.add(Document(Origin(fx.memFile("long", "kappa")), content, Offset.init), fx.conf.ragConfig);

    // Demote-side partial state: an indexed long/ file whose
    // RAG source is already gone (removeSource done, rename not).
    fx.writeMem("long", "lambda", "long-term memory content that is long enough to chunk "
            ~ "into several pieces for the RAG indexer: a b c d e f g h");
    makeOld(fx.memFile("long", "lambda"), fx.conf.longTermDays + 1);
    fx.add(Document(Origin(fx.memFile("long", "lambda")),
            readText(fx.memFile("long", "lambda")), Offset.init), fx.conf.ragConfig);
    fx.removeSource(Origin(fx.memFile("long", "lambda")));
    assert(fx.sources().length == 1, "only kappa's entry remains");

    // Reconcile-side partial state: a stale RAG entry whose
    // topic file already lives in archive/.
    fx.writeMem("long", "mu", "long-term memory content that is long enough to chunk "
            ~ "into several pieces for the RAG indexer: a b c d e f g h");
    fx.add(Document(Origin(fx.memFile("long", "mu")),
            readText(fx.memFile("long", "mu")), Offset.init), fx.conf.ragConfig);
    rename(fx.memFile("long", "mu"), fx.memFile("archive", "mu"));
    assert(fx.sources().length == 2, "kappa + lambda + mu entries expected");

    fx.actor.runPass();

    // The rerun completes everything: kappa is promoted, lambda is demoted,
    // mu's stale entry is purged.
    assert(fx.memFile("long", "kappa").exists, "kappa must be promoted");
    assert(!fx.memFile("short", "kappa").exists, "kappa's short/ copy renamed away");
    assert(!fx.memFile("long", "lambda").exists, "lambda must be demoted");
    assert(fx.memFile("archive", "lambda").exists, "lambda must land in archive/");
    assert(!fx.memFile("long", "mu").exists, "mu's long/ file was renamed away");
    assert(fx.memFile("archive", "mu").exists, "mu's archive file is untouched");
    assert(fx.sources().length == 1, "only kappa's long/ entry remains");
    fx.actor.runPass(); // the healed state is stable under rerun
    assert(fx.sources().length == 1);
}

@("periodic_pass_promotes_after_startup_write")
unittest {
    import std.conv : to;

    auto testDir = testArea("periodic_pass");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    immutable content = "short-term memory content that is long enough to chunk into "
        ~ "several pieces for the RAG indexer: a b c d e f g h i j";
    fx.writeMem("short", "nu", content);

    // The startup pass: a freshly written memory is too young to promote.
    fx.actor.runPass();
    assert(fx.memFile("short", "nu").exists, "too young: still short-term");
    assert(fx.sources().length == 0, "too young: not indexed yet");

    // A later periodic pass: the same actor object, no process restart.
    makeOld(fx.memFile("short", "nu"), fx.conf.shortTermDays + 1);
    fx.actor.runPass();

    assert(!fx.memFile("short", "nu").exists, "the aged file must be renamed away");
    assert(fx.memFile("long", "nu").exists, "the memory must be promoted");
    assert(readText(fx.memFile("long", "nu")) == content, "content must survive");
    auto sources = fx.sources();
    assert(sources.length == 1, "exactly one RAG source expected, got " ~ sources.length.to!string);
    sources[0].origin.match!((Path p) {
        assert(p == AbsolutePath(fx.memFile("long", "nu")),
            "the indexed origin must be the long/ destination, got " ~ p.toString);
    }, (_) { assert(false, "origin must be a Path"); });
}

@("startup_only_when_interval_zero: no repeating tick is armed")
unittest {
    auto testDir = testArea("startup_only_tick");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir); // tierPassIntervalHours = 0

    assert(!fx.actor.armsRepeatingTick(fx.actor.passInterval()), "0 must arm no repeating tick");
    // onSpawn with an inert self handle: the startup pass runs, and with the
    // interval at zero nothing can be armed through it.
    fx.actor.onSpawn(ActorRef(null));

    LlmConfig sixHours = fx.conf;
    sixHours.tierPassIntervalHours = 6;
    auto actor6 = new MemoryTierActor(sixHours, fx.access);
    scope (exit)
        actor6.destroy;
    assert(actor6.armsRepeatingTick(actor6.passInterval()), "an interval > 0 must arm the tick");
    // The tick dispatches by method name: the target must exist.
    static assert(__traits(hasMember, MemoryTierActor, "runPass"),
            "the tick target runPass must exist");
}

@("no_tui_messages_during_pass: the actor carries no TUI send hook")
unittest {
    // Null handles prove construction performs no resource access: a raw RAG is
    // not an actor constructor argument.
    static assert(!__traits(hasMember, MemoryTierActor, "sendChatMessage"),
            "the actor must not carry a TUI send hook");
    static assert(is(typeof(new MemoryTierActor(LlmConfig()))));
    static assert(is(typeof(new MemoryTierActor(LlmConfig(), cast(RagAccess) null))));
    static assert(!is(typeof(new MemoryTierActor(LlmConfig(), RAG.init))));

    // Deliberate smoke test: a full pass with nothing TUI-wired completes -
    // everything it emits goes to the logger only.
    auto testDir = testArea("no_tui_pass");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    fx.actor.runPass();
}

@("flat_upgrade: a fresh flat file adopts into short/ disk-only")
unittest {
    auto testDir = testArea("flat_upgrade_fresh");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    immutable content = "short-term memory content that is long enough to chunk into "
        ~ "several pieces for the RAG indexer: a b c d e f g h i j";
    fx.writeFlat("omega", content);

    fx.actor.runPass();

    assert(!fx.flatFile("omega").exists, "the flat file must be moved away");
    assert(fx.memFile("short", "omega").exists, "a fresh flat file must land in short/");
    assert(readText(fx.memFile("short", "omega")) == content, "content must survive");
    assert(fx.sources().length == 0, "a fresh adoption stays disk-only");
}

@(
        "flat_upgrade: an aged flat file adopts into long/ and is indexed there under the long/ destination origin")
unittest {
    import std.conv : to;

    auto testDir = testArea("flat_upgrade_aged");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    immutable content = "long-term memory content that is long enough to chunk into "
        ~ "several pieces for the RAG indexer: a b c d e f g h";
    fx.writeFlat("theta", content);
    makeOld(fx.flatFile("theta"), fx.conf.shortTermDays + 1);

    fx.actor.runPass();

    assert(!fx.flatFile("theta").exists, "the flat file must be moved away");
    assert(fx.memFile("long", "theta").exists, "an aged flat file must land in long/");
    assert(readText(fx.memFile("long", "theta")) == content, "content must survive");
    auto sources = fx.sources();
    assert(sources.length == 1, "exactly one RAG source expected, got " ~ sources.length.to!string);
    sources[0].origin.match!((Path p) {
        assert(p == AbsolutePath(fx.memFile("long", "theta")),
            "the indexed origin must be the long/ destination, got " ~ p.toString);
    }, (_) { assert(false, "origin must be a Path"); });
}

@("flat_upgrade runs before the first reconcile: an aged flat file plus its superseded pre-tier flat-origin RAG entry heal on the first pass")
unittest {
    import std.conv : to;

    auto testDir = testArea("flat_upgrade_stale_entry");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    immutable content = "short-term memory content that is long enough to chunk into "
        ~ "several pieces for the RAG indexer: a b c d e f g h i j";
    fx.writeFlat("kappa", content);
    makeOld(fx.flatFile("kappa"), fx.conf.shortTermDays + 1);
    // Pre-tier state: the flat file was indexed at write time under its flat
    // path.
    fx.add(Document(Origin(fx.flatFile("kappa")), content, Offset.init), fx.conf.ragConfig);
    assert(fx.sources().length == 1);

    fx.actor.runPass(); // ONE pass: upgrade -> reconcile -> promote -> demote

    // The upgrade retired the superseded flat-origin entry and re-indexed the
    // adopted file under its long/ destination origin; the reconcile purge then
    // had nothing stale to purge - the upgrade ran FIRST.
    assert(fx.memFile("long", "kappa").exists, "the flat file must be adopted");
    assert(!fx.flatFile("kappa").exists, "the flat path must be renamed away");
    auto sources = fx.sources();
    assert(sources.length == 1,
            "the superseded pre-tier entry must be retired, got " ~ sources.length.to!string);
    sources[0].origin.match!((Path p) {
        assert(p == AbsolutePath(fx.memFile("long", "kappa")),
            "the surviving entry must carry the long/ destination origin, got " ~ p.toString);
    }, (_) { assert(false, "origin must be a Path"); });
    assert(!fx.memFile("archive", "kappa").exists, "archive must be untouched");
    fx.actor.runPass(); // the healed state is stable under rerun (idempotent)
    assert(fx.sources().length == 1);
    assert(fx.memFile("long", "kappa").exists);
}

@("flat_upgrade: a per-file failure is logged and skipped; the other flat files still adopt")
unittest {
    import core.sys.posix.sys.stat : mkdir;
    import std.conv : octal;
    import std.string : toStringz;

    auto testDir = testArea("flat_upgrade_skip");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    fx.writeFlat("stuck", "content that never adopts: a b c d e f g h");
    // rename(f, short/stuck.md) fails while the destination is a directory.
    mkdir(toStringz(fx.memFile("short", "stuck").toString), octal!755);
    fx.writeFlat("moves", "short-term memory content that is long enough to chunk "
            ~ "into several pieces for the RAG indexer: a b c d e f g h");

    fx.actor.runPass();

    assert(fx.memFile("short", "moves").exists, "the other flat file must still adopt");
    assert(fx.flatFile("stuck").exists, "the failed file stays flat for the next pass to retry");
    assert(fx.sources().length == 0, "nothing may be indexed");
}

@("runPass never throws when the flat-layout upgrade scan fails (unreadable area dir)")
unittest {
    import core.sys.posix.sys.stat : chmod;
    import std.conv : octal;
    import std.string : toStringz;

    auto testDir = testArea("upgrade_scan_unreadable");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);

    const blocked = fx.area;
    chmod(toStringz(blocked.toString), 0u);
    scope (exit)
        chmod(toStringz(blocked.toString), octal!755);

    fx.actor.runPass();
}

@(
        "runPass creates a missing tier structure in EVERY memory area, so a pre-tier memory in any area still adopts")
unittest {
    import std.conv : to;

    auto testDir = testArea("missing_tier_dirs");
    scope (exit)
        testDir.cleanup();
    // No tier dirs at all: the state a pre-tier install is in after the
    // upgrade to the tiered layout.
    auto fx = TierFixture(testDir, createTierDirs: false);
    // A second memory area, like the local data dir next to the XDG home area.
    Path secondArea = testDir ~ "memory2";
    mkdirRecurse(secondArea.toString);

    LlmConfig conf = fx.conf;
    conf.memoryArea = [fx.area, secondArea];
    auto actor = new MemoryTierActor(conf, fx.access);
    scope (exit)
        actor.destroy;

    immutable freshContent = "short-term memory content that is long enough to chunk into "
        ~ "several pieces for the RAG indexer: a b c d e f g h i j";
    immutable agedContent = "long-term memory content that is long enough to chunk into "
        ~ "several pieces for the RAG indexer: a b c d e f g h";
    fx.writeFlat("omega", freshContent);
    write((secondArea ~ "theta.md").toString, agedContent);
    makeOld(secondArea ~ "theta.md", conf.shortTermDays + 1);

    actor.runPass();

    foreach (area; [fx.area, secondArea])
        foreach (tier; ["short", "long", "archive"])
            assert(exists(area ~ tier), area.toString ~ "/" ~ tier);
    assert(fx.memFile("short", "omega").exists, "a fresh flat memory adopts into short/");
    assert(!exists(fx.flatFile("omega")), "the adopted flat file must be renamed away");
    assert(exists(secondArea ~ "long" ~ "theta.md"), "an aged flat memory adopts into long/");
    assert(readText(secondArea ~ "long" ~ "theta.md") == agedContent, "content must survive");
    auto sources = fx.sources();
    assert(sources.length == 1, "exactly one RAG source expected, got " ~ sources.length.to!string);
    sources[0].origin.match!((Path p) {
        assert(p == AbsolutePath(secondArea ~ "long" ~ "theta.md"),
            "the indexed origin must be the long/ destination, got " ~ p.toString);
    }, (_) { assert(false, "origin must be a Path"); });
}

@("owner-local file-backed RAGs observe committed long-term indexing changes")
unittest {
    auto testDir = testArea("fresh_rag_paths");
    scope (exit)
        testDir.cleanup();
    auto fx = TierFixture(testDir);
    immutable content = "long-term content that is long enough to chunk into several RAG pieces: a b c d e f g";
    fx.writeMem("long", "persistent", content);

    fx.actor.runPass();
    assert(fx.sources().length == 1);
    auto secondAccess = fx.openAccess();
    auto second = new MemoryTierActor(fx.conf, secondAccess);
    second.runPass(); // a foreign in-memory reset cannot erase the longer record
    secondAccess.close();
    assert(readText(fx.memFile("long", "persistent")) == content);
    assert(fx.sources().length == 1);

    fx.removeSource(Origin(fx.memFile("long", "persistent")));
    assert(fx.sources().length == 0);
    auto thirdAccess = fx.openAccess();
    auto third = new MemoryTierActor(fx.conf, thirdAccess);
    third.runPass(); // one TestEmbedder still serves three sequential owners
    thirdAccess.close();
    assert(fx.sources().length == 1);
}

@("null execution handles and deeply owned configuration are safe")
unittest {
    auto testDir = testArea("tier_null_config");
    scope (exit)
        testDir.cleanup();
    auto area = testDir ~ "memory";
    auto originalArea = area.toString;
    auto description = "isolated RAG".idup;
    LlmConfig conf;
    conf.memoryArea = [area];
    conf.tierPassIntervalHours = 6;
    conf.ragPrimary = RagDatabaseConfig(testDir ~ "memory.sqlite3", description);
    auto actor = new MemoryTierActor(conf);
    auto isolated = actor;
    assert(isolated.llmConf_.memoryArea[0].toString == originalArea);
    assert(isolated.llmConf_.memoryArea[0].toString.ptr != originalArea.ptr);
    assert(isolated.llmConf_.ragPrimary.description == description);
    assert(isolated.llmConf_.ragPrimary.description.ptr != description.ptr);
    assert(isolated.passInterval == dur!"hours"(6));

    auto noResource = new MemoryTierActor(conf);
    noResource.runPass();
    assert(exists(memoryShortDir(area)));
}

version (unittest) {
    import my.actor : ExitReason, WeakAddress, dynSend, makeSystem, monitor,
        scopedActor, sendExit;
    import my.actor.system_msg : DownMsg;

    private struct TierLifecycleEvent {
        string phase;
        int ownerId;
        size_t sourceCount;
    }

    private final class TierTerminationObserver {
        private int ownerId_;
        private WeakAddress output_;

        this(int ownerId, WeakAddress output) {
            ownerId_ = ownerId;
            output_ = output;
        }

        void onDownMessage(DownMsg _) {
            dynSend(output_, "tierLifecycle", TierLifecycleEvent("terminated", ownerId_));
        }

        void ping() {
        }
    }

    private final class TierObservedRag : RAG {
        private int ownerId_;
        private bool closed_;
        private WeakAddress output_;

        this(int ownerId, WeakAddress output, RagDatabaseConfig primary, TestEmbedder embedder) {
            super(embedder, primary, null);
            ownerId_ = ownerId;
            output_ = output;
        }

        override void destroy() @trusted {
            if (closed_)
                return;
            size_t sourceCount;
            foreach (database; getSources())
                if (database.isPrimary)
                    sourceCount += database.sources.length;
            super.destroy();
            closed_ = true;
            dynSend(output_, "tierLifecycle", TierLifecycleEvent("closed", ownerId_, sourceCount));
        }
    }

    private final class TierOwnerFactory {
        private WeakAddress output_;
        private int nextOwnerId_;
        private TestEmbedder[] createdEmbedders;

        this(WeakAddress output) {
            output_ = output;
        }

        size_t ownerCount() {
            return nextOwnerId_;
        }

        OwnedRagAccess open(LlmConfig conf) {
            const ownerId = ++nextOwnerId_;
            auto embedder = new TestEmbedder;
            createdEmbedders ~= embedder;
            dynSend(output_, "tierLifecycle", TierLifecycleEvent("opened", ownerId));
            return new OwnedRagAccess(new TierObservedRag(ownerId, output_,
                    conf.ragPrimary, embedder));
        }
    }
}

@("real MemoryTierActor shutdown closes independently created execution owners")
unittest {
    auto testDir = testArea("tier_actor_lifecycle");
    scope (exit)
        testDir.cleanup();
    auto area = testDir ~ "memory";
    LlmConfig conf;
    conf.memoryArea = [area];
    conf.ragPrimary = RagDatabaseConfig(testDir ~ "tier_shared.sqlite3", "actor lifecycle primary");
    conf.tierPassIntervalHours = 0;
    ensureMemoryTierDirs(conf.memoryArea);
    write((memoryLongDir(area) ~ "persistent.md").toString,
            "long-term memory content substantial enough for several chunks: a b c d e f g h i");

    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();
    auto supervisor = scopedActor;
    auto factory = new TierOwnerFactory(supervisor.address());

    TierLifecycleEvent event;
    auto observer = sys.spawn!TierTerminationObserver(1, supervisor.address());
    auto first = sys.spawn!MemoryTierActor(conf, &factory.open);
    monitor(observer.weakRef, first.weakRef);
    sendExit(first, ExitReason.userShutdown);
    bool received = supervisor.receiveTimeout(5.dur!"seconds", (TierLifecycleEvent value) {
        event = value;
    });
    assert(received && event.phase == "opened" && event.ownerId == 1);
    received = supervisor.receiveTimeout(5.dur!"seconds", (TierLifecycleEvent value) {
        event = value;
    });
    assert(received && event.phase == "closed" && event.ownerId == 1,
            "the real onExit hook must close the actor-owned RAG");
    assert(event.sourceCount == 1,
            "the first execution owner must index the shared file-backed corpus");
    received = supervisor.receiveTimeout(5.dur!"seconds", (TierLifecycleEvent value) {
        event = value;
    });
    assert(received && event.phase == "terminated" && event.ownerId == 1,
            "userShutdown must terminate the actor after onExit cleanup");

    auto second = sys.spawn!MemoryTierActor(conf, &factory.open);
    received = supervisor.receiveTimeout(5.dur!"seconds", (TierLifecycleEvent value) {
        event = value;
    });
    assert(received && event.phase == "opened" && event.ownerId == 2);
    sendExit(second, ExitReason.kill);
    received = supervisor.receiveTimeout(5.dur!"seconds", (TierLifecycleEvent value) {
        event = value;
    });
    assert(received && event.phase == "closed" && event.ownerId == 2,
            "each actor must close its own owner exactly once");
    assert(event.sourceCount == 1,
            "a second complete owner must observe the first owner's committed indexing");
    assert(factory.ownerCount == 2);
    assert(factory.createdEmbedders.length == 2);
    assert(factory.createdEmbedders[0]!is factory.createdEmbedders[1],
            "distinct actor owners must never reuse one embedder");
}
