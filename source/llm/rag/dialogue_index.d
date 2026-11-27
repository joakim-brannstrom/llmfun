/// DialogueIndex: per-session dialogue database manager and async indexing coordinator.
///
/// The agent thread owns a single DialogueIndex instance for the process lifetime.
/// It spawns the dialogue worker actor on the app's System and coordinates:
///   - onCheckpoint: the CheckpointListener that fires on every compression
///     checkpoint, filtering evicted dialogue and enqueuing it for indexing.
///   - query: opens the session DB read-only, dispatches the appropriate search,
///     and post-filters results by episode metadata and turn-age window.
///   - maxTurn / hasHistory: cold-start queries that open the DB read-only.
///   - dispose: best-effort drain of the worker mailbox (idempotent, never throws).
///
/// There is no shared state between the agent thread and the worker.
/// All communication is via value messages (DiJob / DiDrain / DiDrained / DiDegraded).
module llm.rag.dialogue_index;

import core.time : dur, Duration;
import std.algorithm : max;
import std.conv : to, text;
import std.datetime : SysTime, Clock, DateTime;
import std.exception : collectException;
import std.file : mkdirRecurse;
import std.format : format;
import std.json : JSONType;
import std.range : empty;
import std.string : replace, indexOf, startsWith;
import std.sumtype : match;

import logger = std.logger;

import my.actor;
import my.path : AbsolutePath;
import my.optional;

import llm.chat : Chat, Message, ToolMessage, ToolResponse, Role, turnIdOf, dialogueOf;
import llm.common.config : EmbedConfig, RemoteEmbedConfig;
import llm.common.embedder : Embedder, EmbedError, EmbedderFactory;
import llm.config : RagConfig, ToolLimits, SummaryModelConfig;
import llm.rag.access : ExternalResourceOwner;
import llm.rag.database : Database, openDatabase, SourceMatch, Search;
import llm.rag.dialogue_worker : DiJob, DiEpisode, DiDrained, DiDrain, DiDegraded, SummarizerFn,
    ReasoningDrainBudget, CompletionGate, DialogueWorkerActor, DialogueWorkerAPI;
import llm.rag.rag : Origin, Topic;
import llm.session.types : SessionId, isValidId;
import llm.summary_agent : SummaryAgent;
import llm.tool_call : Context;

// Defined here (in llm.rag.dialogue_index) rather than in llm.tool_call to
// avoid a circular import: llm.agent.context imports this module for
// DialogueIndex, and the tool_call modules import llm.agent.context.

interface DialogueContext : Context {
    DialogueIndex getDialogueIndex();
    string currentSessionId();
    ToolLimits getToolLimits() @safe;
}

alias CompressionCheckpoint = SummaryAgent.CompressionCheckpoint;
alias CheckpointListener = SummaryAgent.CheckpointListener;

/// The kind of an indexed episode: a dialogue summary (`d_`) or a
/// reasoning record (`r_`).
enum Kind {
    dialogue,
    reasoning
}

/// Metadata parsed from an episode's topic name.
struct EpisodeMeta {
    string sessionId;
    long turnStart;
    long turnEnd;
    long epochMillis;
    Kind kind = Kind.dialogue; // appended last with a default value
}

/// A single dialogue match from a query.
struct DialogueMatch {
    EpisodeMeta episode;
    string text;
    double rank;
}

/// Result of a dialogue query.
///
/// Contract: when `hasHistory` is false, `message` is either a graceful
/// no-history notice (a success from the tool's perspective) or an
/// engine error whose message starts with "error:" (embed failure, missing
/// embedder). The tool maps the "error:" prefix to `success: false`; all
/// other messages are returned as `success: true`. Keep this prefix
/// convention when adding new failure paths.
// TODO: change the contract to an encoded boolean so "success: true" is not
// tied to what is in message. This reduces the implicit coupling of the text
// content and the status.
struct DialogueQueryResult {
    DialogueMatch[] matches;
    bool hasHistory;
    string message;
}

// Encode a topic name: <d_|r_>_<sess>__t<turnStart>_<turnEnd>__<epochMillis>
// Session hyphens are replaced with underscores. `Kind.dialogue` (the
// default) emits exactly the `d_` format, byte-identical. The
// `kind` param is LAST (not first) so existing positional
// call sites `encodeTopicName(sess, ts, te, epoch)` compile unchanged via
// the default; a leading defaulted param would break those callers in D.
string encodeTopicName(string sessionId, long turnStart, long turnEnd,
        long epochMillis, Kind kind = Kind.dialogue) @safe {
    string safeSess = replace(sessionId, "-", "_");
    string prefix = kind == Kind.reasoning ? "r_" : "d_";
    return prefix ~ safeSess ~ "__t" ~ turnStart.to!string ~ "_"
        ~ turnEnd.to!string ~ "__" ~ epochMillis.to!string;
}

/// Decode a topic name back into its components.
/// Returns none if the name does not match the expected format.
Optional!EpisodeMeta decodeTopicName(string topicName) @safe {
    Kind kind;
    if (topicName.startsWith("r_")) {
        kind = Kind.reasoning;
    } else if (topicName.startsWith("d_")) {
        kind = Kind.dialogue;
    } else {
        return none!EpisodeMeta();
    }

    auto rest = topicName[2 .. $]; // strip the 2-char kind prefix
    auto firstDq = indexOf(rest, "__");
    if (firstDq == -1)
        return none!EpisodeMeta();

    string safeSess = rest[0 .. firstDq];
    string sessionId = replace(safeSess, "_", "-");

    auto rest2 = rest[firstDq + 2 .. $];
    auto secondDq = indexOf(rest2, "__");
    if (secondDq == -1)
        return none!EpisodeMeta();

    string turnPart = rest2[0 .. secondDq];
    if (!turnPart.startsWith("t"))
        return none!EpisodeMeta();

    auto us = indexOf(turnPart, "_");
    if (us == -1)
        return none!EpisodeMeta();

    long turnStart;
    long turnEnd;
    try {
        turnStart = turnPart[1 .. us].to!long;
        turnEnd = turnPart[us + 1 .. $].to!long;
    } catch (Exception) {
        return none!EpisodeMeta();
    }

    string epochStr = rest2[secondDq + 2 .. $];
    long epochMillis;
    try {
        epochMillis = epochStr.to!long;
    } catch (Exception) {
        return none!EpisodeMeta();
    }

    return some(EpisodeMeta(sessionId, turnStart, turnEnd, epochMillis, kind));
}

/// Candidate headroom for DB-level queries: the maxTurnAge window, the
/// unparseable-topic filter, and the kind filter can drop candidates,
/// so the DB is asked for more than topK and the result is capped AFTER
/// post-filtering.
immutable long CandidateHeadroom = 100;

/// True if the entry is a merged compression summary marker.
/// Public: shared by DialogueIndex and ReasoningIndex (marker exclusion).
bool isSummaryMarker(const Chat.MessageT msg) @safe {
    return msg.match!((const Message m) {
        if (m.saveData.type != JSONType.object)
            return false;
        try {
            return ("summary_turn_start" in m.saveData) !is null;
        } catch (Exception) {
            logger.trace("isSummaryMarker: saveData lookup failed on Message");
        }
        return false;
    }, (const ToolMessage m) {
        if (m.saveData.type != JSONType.object)
            return false;
        try {
            return ("summary_turn_start" in m.saveData) !is null;
        } catch (Exception) {
            logger.trace("isSummaryMarker: saveData lookup failed on ToolMessage");
        }
        return false;
    }, (_) => false);
}

/// Extract the episode text piece from a single dialogue entry.
/// User queries → content, assistant → content, taskDone → final answer.
/// Thinking/reasoning text is excluded.
private string episodePiece(const Chat.MessageT entry) @safe {
    return entry.match!((const Message m) {
        if ((m.role == Role.user && m.isUserQuery) || (m.role == Role.assistant && !m.content.empty)) {
            return m.content;
        }
        return "";
    }, (const ToolMessage m) {
        if (m.isFinalAnswer()) {
            return m.getFinalAnswer();
        }
        return "";
    }, (_) => "");
}

/// Per-session dialogue database manager and async indexing coordinator.
///
/// The agent thread owns one instance for the process lifetime. It spawns the
/// dialogue worker actor on the app's System and coordinates checkpoint-driven
/// indexing and read-only queries. There is no shared state with the worker.
class DialogueIndex {
    /// Public: the shared dialogue worker; ReasoningIndex sends RiJob here too.
    TypedAddress!DialogueWorkerActor worker;
    private {
        AbsolutePath dialogueDir;
        EmbedConfig embedConfig;
        RagConfig dialogueRagCfg;
        bool disposed;
        Channel!DialogueWorkerAPI actorChannel_;
    }

    /// Create a DialogueIndex, ensuring the directory exists and spawning a
    /// DialogueWorkerActor on the app's System (Config.pool, via sys.spawn);
    /// onCheckpoint then dispatches DiJob through the channel and dispose
    /// drains via the gate-carrying protocol. `embedderFactory` (default null)
    /// is passed to the worker, which uses it to create its own embedder
    /// instead of consulting the process-global factory registry; null means
    /// the worker resolves the embedder from the registry (createEmbedder) as
    /// before. Three params configure the worker's reasoning path: the
    /// summary model config, the reasoning prompt, and an optional summarizer
    /// DI override. `owner` is the WeakAddress that receives the worker's
    /// one-shot DiDegraded notice when its embedder is unavailable (an empty
    /// owner skips the notice).
    this(AbsolutePath dialogueDir, EmbedConfig embedConfig, RagConfig dialogueRagCfg,
            System* sys, EmbedderFactory embedderFactory = null,
            SummaryModelConfig summaryCfg = SummaryModelConfig.init,
            string reasoningPrompt = "", SummarizerFn summarizerFn = null,
            WeakAddress owner = WeakAddress.init, ExternalResourceOwner externalOwner = null) {
        import std.file : exists;

        if (!dialogueDir.toString.exists) {
            try {
                mkdirRecurse(dialogueDir.toString);
            } catch (Exception e) {
                logger.warningf("DialogueIndex: cannot create dir '%s': %s", dialogueDir, e.msg);
            }
        }
        this.dialogueDir = dialogueDir;
        this.embedConfig = embedConfig;
        this.dialogueRagCfg = dialogueRagCfg;
        this.worker = sys.spawn!DialogueWorkerActor(sys, owner, dialogueDir, embedConfig, dialogueRagCfg,
                embedderFactory, summaryCfg, reasoningPrompt, summarizerFn, externalOwner);
        this.actorChannel_ = Channel!DialogueWorkerAPI(worker, null);
        logger.tracef("DialogueIndex: spawned worker for dir '%s'", dialogueDir);
    }

    /// CheckpointListener: fires on every compression checkpoint.
    ///
    /// Refuses empty/invalid session ids (log only). Filters the evicted
    /// dialogue through the classifier (dialogueOf) and the marker exclusion
    /// (summary markers and turnId==0). Groups by turnId into episodes,
    /// encodes topic names, and sends a DiJob to the worker.
    ///
    /// Must never throw (fire-and-forget; errors are logged and the
    /// compression proceeds). Must return quickly (no I/O, no blocking).
    /// Emits exactly one trace per sent DiJob (the per-checkpoint
    /// counts and turn range are logged by the worker, not here).
    void onCheckpoint(const CompressionCheckpoint cp) nothrow {
        try {
            string sid = cp.sessionId;
            if (sid.empty || !isValidId(SessionId(sid))) {
                logger.warningf("DialogueIndex: refusing checkpoint for invalid session '%s'", sid);
                return;
            }

            // Combine evicted messages and apply the dialogue filter.
            auto combined = cp.evictedSummarized ~ cp.evictedInPlace;
            auto dialogue = dialogueOf(combined);

            // Drop summary markers and turnId==0 entries.
            Chat.MessageT[] filtered;
            foreach (entry; dialogue) {
                if (turnIdOf(entry) == 0)
                    continue;
                if (isSummaryMarker(entry))
                    continue;
                filtered ~= entry;
            }

            if (filtered.length == 0)
                return;

            // Group entries by turnId into episodes. Messages of the same turn
            // can be split across the evictedSummarized/evictedInPlace boundary,
            // so pieces are collected per turnId (first-occurrence order) and
            // merged - a split turn must not produce two episodes with the
            // same topic name (the second add would replace the first).
            // Epoch milliseconds (second precision is fine for metadata).
            // NOTE: epochMillis uses Clock.currTime (checkpoint-handling time) rather than
            // cp.timestamp (the stamped eviction time). The two differ by microseconds at
            // most. Known deviation; intentionally not worth fixing (user decision).
            long epochMillis = Clock.currTime.toUnixTime * 1000;
            long[] turnOrder;
            size_t[long] turnIndex; // turnId -> index in turnOrder
            string[] epTexts;
            foreach (entry; filtered) {
                long tid = turnIdOf(entry);
                string piece = episodePiece(entry);
                if (piece.empty)
                    continue;
                if (auto p = tid in turnIndex) {
                    epTexts[*p] ~= "\n" ~ piece;
                } else {
                    turnIndex[tid] = turnOrder.length;
                    turnOrder ~= tid;
                    epTexts ~= piece;
                }
            }
            DiEpisode[] episodes;
            foreach (i, tid; turnOrder) {
                string topicName = encodeTopicName(sid, tid, tid, epochMillis);
                episodes ~= DiEpisode(topicName.idup, epTexts[i].idup, tid);
            }

            if (episodes.length == 0)
                return;

            // Send to worker (fire-and-forget, non-blocking).
            try {
                actorChannel_.diJob(DiJob(sid, episodes));
            } catch (Throwable t) {
                logger.tracef("DialogueIndex: actor diJob send failed: %s", t.msg).collectException;
            }
            logger.tracef("DialogueIndex: sent %s episodes for session '%s'", episodes.length, sid);
        } catch (Exception e) {
            logger.errorf("checkpoint failure: %s", e.msg).collectException;
        }
    }

    /// Query the session's dialogue DB read-only.
    ///
    /// Dispatches: queryCombineSemanticText (both), queryTextSearch (text only),
    /// querySemantic (vector only). Post-filters: parses the Topic origin into
    /// EpisodeMeta, drops unparseable topics, applies the maxTurnAge window
    /// (0 or negative: no age filtering; a positive N keeps matches with
    /// turnEnd >= maxTurn - N, where maxTurn is the newest indexed turnEnd),
    /// and caps at topK.
    ///
    /// `qEmbedder` is the AGENT's RAG embedder (never the worker's): it supplies
    /// the model name/dimensions for the read-only DB open (matching the values
    /// the worker wrote) and embeds `vectorQuery`. On EmbedError the query
    /// falls back to text-only when `textQuery` is present, else returns a
    /// graceful error result. `topK` is clamped to >= 1 (never a crash source).
    ///
    /// Never throws: DB open failure → no-history result; parse failures →
    /// entry dropped. An invalid session id (path-traversal guard, defense in
    /// depth on top of the tool-level validation) is treated as no-history.
    DialogueQueryResult query(Embedder qEmbedder, SessionId sessionId,
            string textQuery, string vectorQuery, long topK = 10, long maxTurnAge = 0) {
        if (qEmbedder is null) {
            logger.warning("DialogueIndex: query without an embedder");
            return DialogueQueryResult(null, false, "error: dialogue query requires an embedder");
        }
        if (!isValidId(sessionId)) {
            logger.warningf("DialogueIndex: refusing query for invalid session '%s'",
                    sessionId.to!string);
            // Defense in depth: the tool validates first, so this is
            // unreachable from queryDialogueHistory. Returned as a no-history
            // notice (not an "error:" message) on purpose - an invalid id
            // must never leak into a DB path.
            return DialogueQueryResult(null, false,
                    "No dialogue history indexed for this session yet.");
        }
        if (topK < 1)
            topK = 1; // clamp: negative/zero topK must never slice with a bad bound
        auto dbOpt = openDatabase((dialogueDir ~ (sessionId.to!string ~ ".db"))
                .AbsolutePath, qEmbedder.modelName(), qEmbedder.dimensions(), readOnly: true);

        if (!hasValue(dbOpt)) {
            return DialogueQueryResult(null, false,
                    "No dialogue history indexed for this session yet.");
        }

        auto db = dbOpt.match!((Database d) => d, (None _) => Database.init);
        scope (exit)
            db.destroy();

        // Check if the DB has any DIALOGUE (d_) sources. No-history
        // detection is kind-specific - a session whose DB holds only r_
        // (reasoning) topics reports no dialogue history.
        size_t sourceCount;
        try {
            foreach (src; db.getSources) {
                src.origin.match!((Topic t) {
                    auto metaOpt = decodeTopicName(t.name);
                    if (hasValue(metaOpt)
                        && metaOpt.match!(m => m.kind == Kind.dialogue, (_) => false))
                        sourceCount++;
                }, (_) {});
            }
        } catch (Exception e) {
            logger.tracef("getSources failed: %s", e.msg);
            return DialogueQueryResult(null, false,
                    "No dialogue history indexed for this session yet.");
        }
        if (sourceCount == 0) {
            return DialogueQueryResult(null, false,
                    "No dialogue history indexed for this session yet.");
        }

        // Embed the vector query with the caller-supplied (agent) embedder.
        float[] embedded;
        bool embedFailed;
        string embedError;
        if (!vectorQuery.empty) {
            qEmbedder.embedQuery(vectorQuery).match!((float[] v) { embedded = v; }, (EmbedError e) {
                embedFailed = true;
                embedError = e.errorMsg;
                logger.tracef("DialogueIndex.query: embed failed: %s", e.errorMsg);
            });
        }

        // Query the DB with candidate headroom: the maxTurnAge window, the
        // unparseable-topic filter, and the kind filter can drop
        // candidates, so topK is applied AFTER post-filtering,
        // not by the DB LIMIT alone.
        const long dbLimit = max(topK * 10, CandidateHeadroom);

        // Dispatch the appropriate search
        SourceMatch[] raw;
        if (!textQuery.empty && !embedFailed && !vectorQuery.empty) {
            raw = db.queryCombineSemanticText(Search(embedded), textQuery, dbLimit);
        } else if (!textQuery.empty) {
            raw = db.queryTextSearch(textQuery, dbLimit);
        } else if (!embedFailed && !vectorQuery.empty) {
            raw = db.querySemantic(Search(embedded), dbLimit);
        } else if (!vectorQuery.empty) {
            return DialogueQueryResult(null, false,
                    "error: could not embed vectorQuery: " ~ embedError);
        } else {
            return DialogueQueryResult(null, false, "No query provided.");
        }

        // Compute maxTurn for the age window
        long maxTurn = 0;
        if (maxTurnAge > 0) {
            maxTurn = computeMaxTurn(db);
        }

        // Post-filter: parse topic, apply age window
        DialogueMatch[] matches;
        foreach (sm; raw) {
            auto metaOpt = sm.origin.match!((Topic t) => decodeTopicName(t.name),
                    (_) => none!EpisodeMeta());
            if (!hasValue(metaOpt))
                continue; // drop unparseable topics

            auto meta = metaOpt.match!((EpisodeMeta m) => m, (None _) => EpisodeMeta.init);

            if (meta.kind != Kind.dialogue)
                continue; // dialogue queries never surface reasoning records

            // Apply maxTurnAge window
            if (maxTurnAge > 0 && maxTurn > 0) {
                if (meta.turnEnd < maxTurn - maxTurnAge)
                    continue;
            }

            matches ~= DialogueMatch(meta, sm.text, sm.rank);
        }

        // Cap at topK (after filtering)
        if (matches.length > topK)
            matches = matches[0 .. topK];

        return DialogueQueryResult(matches, true, "");
    }

    /// Returns the highest indexed turnEnd for a session (0 if none).
    ///
    /// Opens the session DB read-only (model/dimensions come from `qEmbedder`,
    /// the agent's RAG embedder - the values the worker wrote), parses the
    /// Topic names from the sources table, and returns the max turnEnd. Works
    /// after process restart (cold start) because it reads the DB, not memory.
    /// Never throws: missing DB or corrupt DB → 0.
    long maxTurn(Embedder qEmbedder, SessionId sessionId) {
        if (qEmbedder is null || !isValidId(sessionId))
            return 0;
        auto dbOpt = openDatabase((dialogueDir ~ (sessionId.to!string ~ ".db"))
                .AbsolutePath, qEmbedder.modelName(), qEmbedder.dimensions(), readOnly: true);
        if (!hasValue(dbOpt))
            return 0;
        auto db = dbOpt.match!((Database d) => d, (None _) => Database.init);
        scope (exit)
            db.destroy();
        return computeMaxTurn(db);
    }

    /// Returns whether the session's DB has at least one source.
    ///
    /// Never throws: missing DB or corrupt DB → false.
    bool hasHistory(Embedder qEmbedder, SessionId sessionId) {
        if (qEmbedder is null || !isValidId(sessionId))
            return false;
        auto dbOpt = openDatabase((dialogueDir ~ (sessionId.to!string ~ ".db"))
                .AbsolutePath, qEmbedder.modelName(), qEmbedder.dimensions(), readOnly: true);
        if (!hasValue(dbOpt))
            return false;
        auto db = dbOpt.match!((Database d) => d, (None _) => Database.init);
        scope (exit)
            db.destroy();
        try {
            return db.getSources.length > 0;
        } catch (Exception e) {
            logger.warningf("hasHistory failed: %s", e.msg);
            return false;
        }
    }

    /// Enqueue a non-blocking drain of the worker actor and return
    /// immediately. The caller supplies its reply address and a gate; the
    /// worker delivers DiDrained to the address once its mailbox and
    /// in-flight work are done (gate-guarded per waiter). Waiting is caller
    /// policy: a blocking caller pairs this with a scoped address and
    /// receiveTimeout.
    void beginDispose(WeakAddress replyTo, CompletionGate gate) {
        actorChannel_.diDrain(DiDrain(replyTo, gate, Duration.zero));
    }

    /// Best-effort drain of the worker mailbox. Idempotent (guarded by a
    /// flag). Never throws. Waits for the worker's bounded drain: queued
    /// jobs are flushed and in-flight reasoning summarizers are bounded
    /// before the worker replies, so the wait window is the drain deadline
    /// plus slack rather than a fixed short timeout that would let those
    /// jobs outlive a normal exit and lose their records. A late reply is
    /// skipped under the closed gate, never sent to a torn-down address. If
    /// the worker handle is dead (worker already gone), the drain message is
    /// dropped silently and the wait runs out its full budget.
    void dispose() {
        if (disposed)
            return;
        disposed = true;
        // Blocking contract for non-actor callers: a fresh scoped
        // address per call, so no stale-reply consume is needed.
        auto sup = scopedActor;
        auto gate = new CompletionGate;
        beginDispose(sup.address(), gate);
        sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        });
        // Close the gate before the scoped address is torn down at
        // scope exit: a late reply is skipped under the gate, never
        // sent to a torn-down address.
        gate.close();
    }

    /// Compute the max turnEnd from a database's sources. Never throws:
    /// a corrupt DB (getSources failure) yields 0.
    public static long computeMaxTurn(ref Database db) nothrow {
        try {
            long mt = 0;
            foreach (src; db.getSources) {
                src.origin.match!((Topic t) {
                    auto metaOpt = decodeTopicName(t.name);
                    if (hasValue(metaOpt)) {
                        auto m = metaOpt.match!((EpisodeMeta x) => x, (None _) => EpisodeMeta.init);
                        if (m.turnEnd > mt)
                            mt = m.turnEnd;
                    }
                }, (_) {});
            }
            return mt;
        } catch (Exception e) {
            logger.warningf("computeMaxTurn failed: %s", e.msg).collectException;
            return 0;
        }
    }
}

version (unittest) {
    import std.file : exists;
    import std.json : JSONValue;
    import std.path : buildPath;
    import core.thread : Thread;
    import llm.common.embedder : Embedder, EmbedResult, EmbedError;
    import llm.common.config : ServerConfig;
    import llm.test_util : TestArea, testArea;
    import llm.rag.rag : addToDatabase, Document; // test-only (seedTopicDb)

    /// Deterministic test embedder: returns an all-ones 8-dim vector.
    private class DiTestEmbedder : Embedder {
        override void destroy() {
        }

        override string modelName() {
            return "di-test";
        }

        override long dimensions() {
            return 8;
        }

        override bool supportsTokenization() {
            return false;
        }

        override EmbedResult embedQuery(string text) {
            return embed(text);
        }

        override EmbedResult embedDocument(string text) {
            return embed(text);
        }

        EmbedResult embed(string text) {
            auto v = new float[8];
            foreach (ref f; v)
                f = 1.0f;
            return EmbedResult(v);
        }

        override EmbedResult embedQuery(int[] tokens) {
            return embed(tokens);
        }

        override EmbedResult embedDocument(int[] tokens) {
            return embed(tokens);
        }

        EmbedResult embed(int[] tokens) {
            return EmbedResult(EmbedError("no tokens"));
        }

        override int[] tokenize(string text, bool addSpecial) {
            return null;
        }

        override string detokenize(int[] tokens) {
            return null;
        }

        override int batchSize() {
            // The dialogue topic prefix ("Topic: d_<sid>__t<s>_<e>__<epoch> | ")
            // is 53-55 chars and is reserved out of the batch budget before
            // chunking. 150 keeps the effective window >= 95 graphemes, above
            // the longest test episode (85 chars), so single-piece episodes
            // index as one verbatim chunk.
            return 150;
        }
    }

    /// Factory that injects the test embedder into the worker actor (instead
    /// of the process-global factory registry, which parallel tests race on).
    private Embedder diTestFactory(EmbedConfig config) {
        return new DiTestEmbedder();
    }

    private struct TestSetup {
        TestArea tmpDir;
        EmbedConfig cfg;
        RagConfig ragCfg;
    }

    private TestSetup setupTest(string testName, string file = __FILE__, uint line = __LINE__) {
        auto tmpDir = testArea(testName, file, line);

        auto cfg = EmbedConfig(RemoteEmbedConfig(server: ServerConfig(url: "http://127.0.0.1:0"),
                modelName: "di-test", dimensions: 8));
        auto ragCfg = RagConfig(windowOverlapPercent: 10);

        return TestSetup(tmpDir, cfg, ragCfg);
    }

    private void teardownTest(ref TestSetup s) {
        s.tmpDir.cleanup;
    }

    /// Query-path embedder: modelName/dimensions must match the worker's
    /// DiTestEmbedder so read-only DB opens succeed.
    private DiTestEmbedder qEmb() {
        return new DiTestEmbedder();
    }

    /// Seed a session's DB directly with one encoded topic (bypassing the
    /// worker), mirroring seedSessionDb in tool_call/dialogue.d: open the
    /// per-session DB with the query embedder's model/dimensions (so the
    /// read-only query open succeeds), index the episode text, rebuild the
    /// FTS index so text queries can find it, then checkpoint + close so a
    /// read-only open sees a clean, sidecar-free DB.
    private void seedTopicDb(TestSetup s, string sid, string topic, string text) {
        auto qe = qEmb();
        auto dbOpt = openDatabase((s.tmpDir ~ (sid ~ ".db")).AbsolutePath,
                qe.modelName(), qe.dimensions(), readOnly: false);
        assert(hasValue(dbOpt), "seed DB must open");
        auto db = dbOpt.match!((Database d) => d, (None _) => Database.init);
        size_t nBatch;
        auto doc = Document(origin: Origin(Topic(topic)), data: text);
        auto res = addToDatabase(db, qe, doc, s.ragCfg, nBatch, topic);
        assert(res.chunks > 0, "seeded episode must index at least one chunk");
        db.fts5Rebuild;
        db.run("PRAGMA wal_checkpoint(TRUNCATE);");
        db.destroy();
    }
}

@("encodeTopicName produces the d_ name and decodeTopicName restores the episode metadata")
unittest {
    // Round-trip: encode then decode
    auto encoded = encodeTopicName("20240101-120000-abcd", 5, 5, 1700000000000);
    assert(encoded == "d_20240101_120000_abcd__t5_5__1700000000000", "unexpected encode: " ~ encoded);

    auto decoded = decodeTopicName(encoded);
    assert(hasValue(decoded));
    auto decMeta = decoded.match!((EpisodeMeta m) => m, (None _) => EpisodeMeta.init);
    assert(decMeta.sessionId == "20240101-120000-abcd");
    assert(decMeta.turnStart == 5);
    assert(decMeta.turnEnd == 5);
    assert(decMeta.epochMillis == 1700000000000);
}

@("decodeTopicName rejects malformed topic names")
unittest {
    // Decode rejects malformed names
    assert(!hasValue(decodeTopicName("")));
    assert(!hasValue(decodeTopicName("no_prefix")));
    assert(!hasValue(decodeTopicName("d_")));
    assert(!hasValue(decodeTopicName("d_s__t__")));
    assert(!hasValue(decodeTopicName("d_s__t5_5__"))); // missing epoch
    assert(!hasValue(decodeTopicName("d_s__x5_5__123"))); // missing 't' prefix
}

@("multiple encode/decode round-trips with different values all succeed")
unittest {
    // Multiple round-trips with different values
    foreach (i; 1 .. 20) {
        auto sid = format("20240101-%06d-%04x", i, i * 7);
        auto ts = i * 10;
        auto te = i * 10;
        auto epoch = 1700000000000L + i;
        auto enc = encodeTopicName(sid, ts, te, epoch);
        auto dec = decodeTopicName(enc);
        assert(hasValue(dec), "decode failed for: " ~ enc);
        auto dm = dec.match!((EpisodeMeta m) => m, (None _) => EpisodeMeta.init);
        assert(dm.sessionId == sid);
        assert(dm.turnStart == ts);
        assert(dm.turnEnd == te);
        assert(dm.epochMillis == epoch);
    }
}

@("codec: r_ round-trip, kind decode, cross-prefix, unknown prefix")
unittest {
    // the existing d_ tests above stay UNMODIFIED and green
    auto r = encodeTopicName("20240101-120000-abcd", 5, 5, 1700000000000, Kind.reasoning);
    assert(r == "r_20240101_120000_abcd__t5_5__1700000000000");
    auto dr = decodeTopicName(r);
    assert(hasValue(dr));
    assert(dr.match!((EpisodeMeta m) => m.kind == Kind.reasoning
            && m.sessionId == "20240101-120000-abcd" && m.turnStart == 5
            && m.turnEnd == 5 && m.epochMillis == 1700000000000, (_) => false));
    // cross-prefix: default-arg encode unchanged & round-trips as dialogue
    auto d = encodeTopicName("20240101-120000-abcd", 5, 5, 1700000000000);
    assert(d == "d_20240101_120000_abcd__t5_5__1700000000000"); // byte-identical
    // unknown prefix -> none
    assert(!hasValue(decodeTopicName("x_20240101_120000_abcd__t5_5__1")));
    // d_ decode now carries kind == Kind.dialogue
    auto dd = decodeTopicName(d);
    assert(hasValue(dd));
    assert(dd.match!((EpisodeMeta m) => m.kind == Kind.dialogue, (_) => false));
}

@("onCheckpoint rejection tests")
unittest {
    auto s = setupTest("on_checkpoint_rejection_test");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    // Empty session ID → refused
    auto cp1 = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: "",
            evictedSummarized: [
                Chat.MessageT(Message(Role.user, true, "test", ""))
    ], evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 1,
            summaryText: "", originalLength: 1, newLength: 0, newContextSize: 0);
    di.onCheckpoint(cp1); // must not throw

    // Invalid session IDs → refused (path-traversal guard)
    foreach (bad; [
        "invalid", "../etc/passwd", "not-an-id", "20240101-120000-zzzz"
    ]) {
        auto cp2 = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: bad,
                evictedSummarized: [
                    Chat.MessageT(Message(Role.user, true, "test", ""))
        ], evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 1,
                summaryText: "", originalLength: 1, newLength: 0, newContextSize: 0);
        di.onCheckpoint(cp2); // must not throw
    }

    // Verify no DB was created for invalid sessions: hasHistory is false
    // for a never-indexed valid-format id, and no DB file exists for a
    // refused id (the path-traversal guard must prevent file creation).
    assert(!di.hasHistory(qEmb(), SessionId("20240101-120000-0000")),
            "invalid session should not have history");
    assert(!(s.tmpDir ~ "not-an-id.db").toString.exists,
            "refused session must not create a DB file");
    assert(!(s.tmpDir ~ "invalid.db").toString.exists, "refused session must not create a DB file");
}

@("Summary-marker filter test (synchronous: verify grouping logic)")
unittest {
    // Summary marker: assistant message with summary_turn_start in saveData
    JSONValue sd1;
    sd1["summary_turn_start"] = 3;
    auto summaryMsg = Message(Role.assistant, false, "Summary of turns 1-3",
            "", JSONValue.init, sd1);
    summaryMsg.turnId = 3;
    assert(isSummaryMarker(Chat.MessageT(summaryMsg)), "expected summary marker to be detected");

    // Normal assistant message: no summary marker
    auto normalMsg = Message(Role.assistant, false, "Hello!", "");
    normalMsg.turnId = 5;
    assert(!isSummaryMarker(Chat.MessageT(normalMsg)),
            "normal message should not be a summary marker");

    // ToolMessage with summary marker
    JSONValue sd2;
    sd2["summary_turn_start"] = 1;
    auto toolMsg = ToolMessage("", JSONValue(JSONType.array), JSONValue.init, sd2);
    toolMsg.turnId = 1;
    assert(isSummaryMarker(Chat.MessageT(toolMsg)),
            "tool message with summary marker should be detected");
}

@("End-to-end: onCheckpoint → worker indexes → query returns results")
unittest {
    auto s = setupTest("on_checkpoint_end_to_end_with_worker_indexes");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240101-120000-abcd";

    auto userMsg = Message(Role.user, true, "What is the capital of France?", "");
    userMsg.turnId = 1;
    auto asstMsg = Message(Role.assistant, false, "The capital of France is Paris.", "");
    asstMsg.turnId = 1;

    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid,
            evictedSummarized: [Chat.MessageT(userMsg), Chat.MessageT(asstMsg)],
            evictedPurged: null, evictedInPlace: null,
            turnStart: 1, turnEnd: 1, summaryText: "", originalLength: 2,
            newLength: 0, newContextSize: 0);

    di.onCheckpoint(cp);

    // Drain the worker to ensure the job is processed
    auto sup = scopedActor;
    auto gate = new CompletionGate;
    di.beginDispose(sup.address(), gate);
    assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        }), "worker did not drain");
    gate.close();

    assert(di.hasHistory(qEmb(), SessionId(sid)), "session should have history after indexing");

    assert(di.maxTurn(qEmb(), SessionId(sid)) == 1, "maxTurn should be 1");

    auto result = di.query(qEmb(), SessionId(sid), "capital France", "");
    assert(result.hasHistory, "query should find history");
    assert(result.matches.length > 0, "query should return matches");
    assert(result.matches[0].episode.turnEnd == 1, "match should have turnEnd 1");
    assert(result.matches[0].text.length > 0, "match should have text");
}

@("maxTurnAge window test")
unittest {
    auto s = setupTest("max_turn_age_window");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240101-120000-beef";

    auto u1 = Message(Role.user, true, "First question alpha", "");
    u1.turnId = 1;
    auto a1 = Message(Role.assistant, false, "First answer beta", "");
    a1.turnId = 1;

    auto cp1 = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid,
            evictedSummarized: [Chat.MessageT(u1), Chat.MessageT(a1)],
            evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 1,
            summaryText: "", originalLength: 2, newLength: 0, newContextSize: 0);
    di.onCheckpoint(cp1);

    auto u10 = Message(Role.user, true, "Second question gamma", "");
    u10.turnId = 10;
    auto a10 = Message(Role.assistant, false, "Second answer delta", "");
    a10.turnId = 10;

    auto cp10 = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid,
            evictedSummarized: [Chat.MessageT(u10), Chat.MessageT(a10)],
            evictedPurged: null, evictedInPlace: null, turnStart: 10, turnEnd: 10,
            summaryText: "", originalLength: 2, newLength: 0, newContextSize: 0);
    di.onCheckpoint(cp10);

    // Drain
    auto sup = scopedActor;
    auto gate = new CompletionGate;
    di.beginDispose(sup.address(), gate);
    assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        }), "worker did not drain");
    gate.close();

    assert(di.maxTurn(qEmb(), SessionId(sid)) == 10,
            "maxTurn should be 10, got " ~ di.maxTurn(qEmb(), SessionId(sid)).to!string);

    // Query with maxTurnAge=5: should only include turn 10 (10 >= 10-5=5),
    // exclude turn 1 (1 < 5)
    auto result = di.query(qEmb(), SessionId(sid), "question", "", topK: 10, maxTurnAge: 5);
    assert(result.hasHistory);
    foreach (m; result.matches) {
        assert(m.episode.turnEnd >= 5,
                "match turnEnd " ~ m.episode.turnEnd.to!string
                ~ " should be >= 5 with maxTurnAge=5");
    }

    // Query with maxTurnAge=20: should include both turns
    auto result2 = di.query(qEmb(), SessionId(sid), "question", "", topK: 10, maxTurnAge: 20);
    assert(result2.hasHistory);
    bool foundTurn10 = false;
    foreach (m; result2.matches) {
        if (m.episode.turnEnd == 10)
            foundTurn10 = true;
    }
    assert(foundTurn10, "should find turn 10");
}

@("No-history: query on a never-indexed session")
unittest {
    auto s = setupTest("no_history");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240615-083000-1234"; // valid format, never indexed

    assert(!di.hasHistory(qEmb(), SessionId(sid)), "never-indexed session should have no history");

    assert(di.maxTurn(qEmb(), SessionId(sid)) == 0, "never-indexed session should have maxTurn 0");

    auto result = di.query(qEmb(), SessionId(sid), "anything", "");
    assert(!result.hasHistory, "query on empty session should report no history");
    assert(result.message.length > 0, "should have an explanatory message");
    assert(result.matches.length == 0, "should have no matches");
}

@("onCheckpoint with evictedInPlace (combined with evictedSummarized)")
unittest {
    auto s = setupTest("on_checkpoint_eviced_in_place");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240301-090000-cafe";

    // Turn 1 in evictedSummarized, turn 2 in evictedInPlace
    auto u1 = Message(Role.user, true, "Question one", "");
    u1.turnId = 1;
    auto a1 = Message(Role.assistant, false, "Answer one", "");
    a1.turnId = 1;

    auto u2 = Message(Role.user, true, "Question two", "");
    u2.turnId = 2;
    auto a2 = Message(Role.assistant, false, "Answer two", "");
    a2.turnId = 2;

    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid,
            evictedSummarized: [Chat.MessageT(u1), Chat.MessageT(a1)], evictedPurged: null, evictedInPlace: [
                Chat.MessageT(u2), Chat.MessageT(a2)
    ], turnStart: 1, turnEnd: 2, summaryText: "", originalLength: 4, newLength: 0,
            newContextSize: 0);

    di.onCheckpoint(cp);

    // Drain
    auto sup = scopedActor;
    auto gate = new CompletionGate;
    di.beginDispose(sup.address(), gate);
    assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        }), "worker did not drain");
    gate.close();

    // Both turns should be indexed
    assert(di.maxTurn(qEmb(), SessionId(sid)) == 2, "maxTurn should be 2");

    auto result = di.query(qEmb(), SessionId(sid), "question", "", topK: 10);
    assert(result.hasHistory);
    assert(result.matches.length >= 1, "should find at least one match");
}

@("onCheckpoint excludes harness traffic (non-userQuery user messages)")
unittest {
    auto s = setupTest("on_checkpoint_excludes_harness_traffic");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240401-100000-dead";

    // A harness nudge (user role but NOT userQuery) should be excluded
    auto nudge = Message(Role.user, false, "System nudge continue", "");
    nudge.turnId = 1;

    // A real user query
    auto uq = Message(Role.user, true, "Real question here", "");
    uq.turnId = 1;

    auto ar = Message(Role.assistant, false, "Real answer here", "");
    ar.turnId = 1;

    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid,
            evictedSummarized: [
                Chat.MessageT(nudge), Chat.MessageT(uq), Chat.MessageT(ar)
    ], evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 1,
            summaryText: "", originalLength: 3, newLength: 0, newContextSize: 0);

    di.onCheckpoint(cp);

    // Drain
    auto sup = scopedActor;
    auto gate = new CompletionGate;
    di.beginDispose(sup.address(), gate);
    assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        }));
    gate.close();

    // The nudge text should NOT appear in the indexed content
    auto result = di.query(qEmb(), SessionId(sid), "nudge", "");
    // The nudge was excluded, so "nudge" should not be found
    if (result.hasHistory && result.matches.length > 0) {
        foreach (m; result.matches) {
            assert(indexOf(m.text, "System nudge") == size_t.max,
                    "harness nudge should not be indexed");
        }
    }
}

@("episode grouping: taskDone is included, thinking excluded, empty episodes skipped, non-final ToolMessage and harness nudge excluded")
unittest {
    auto s = setupTest("episode_grouping");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240501-110000-face";

    // Turn 1: user query + assistant answer (with thinking) + taskDone.
    auto u1 = Message(Role.user, true, "Question one alpha", "");
    u1.turnId = 1;
    auto a1 = Message(Role.assistant, false, "Answer one beta", "HIDDEN REASONING gamma");
    a1.turnId = 1;
    JSONValue sd;
    sd["taskDoneAnswer"] = "FINAL ANSWER delta 777";
    auto td = ToolMessage("", JSONValue(JSONType.array), JSONValue.init, sd);
    td.turnId = 1;
    // Non-final ToolMessage (tool call, no taskDoneAnswer) - excluded by the dialogue filter.
    auto tool = ToolMessage("", JSONValue(JSONType.array));
    tool.turnId = 1;
    // Harness nudge (user role, NOT userQuery) - excluded by the dialogue filter.
    auto nudge = Message(Role.user, false, "NUDGE TEXT epsilon", "");
    nudge.turnId = 1;
    // Turn 2: user query with EMPTY content - episode text empty, skipped.
    auto u2 = Message(Role.user, true, "", "");
    u2.turnId = 2;

    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid,
            evictedSummarized: [
                Chat.MessageT(nudge), Chat.MessageT(u1), Chat.MessageT(a1),
                Chat.MessageT(tool), Chat.MessageT(td), Chat.MessageT(u2)
    ], evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 2,
            summaryText: "", originalLength: 6, newLength: 0, newContextSize: 0);
    di.onCheckpoint(cp);

    auto sup = scopedActor;
    auto gate = new CompletionGate;
    di.beginDispose(sup.address(), gate);
    assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        }), "worker did not drain");
    gate.close();

    // Turn 1's episode carries user query + assistant answer + taskDone
    // final answer in one verbatim chunk.
    auto res = di.query(qEmb(), SessionId(sid), "delta", "", topK: 10);
    assert(res.hasHistory);
    assert(res.matches.length > 0, "taskDone final answer must be indexed");
    assert(indexOf(res.matches[0].text, "Question one alpha") != size_t.max,
            "user query must be in the episode");
    assert(indexOf(res.matches[0].text, "Answer one beta") != size_t.max,
            "assistant answer must be in the episode");
    assert(indexOf(res.matches[0].text, "FINAL ANSWER delta 777") != size_t.max,
            "taskDone final answer must be in the episode");

    // Thinking text is never verbatim-searchable.
    auto think = di.query(qEmb(), SessionId(sid), "gamma", "");
    assert(think.matches.length == 0, i"thinking text must not be indexed (got $(
            think.matches.length) matches)".text);

    // Harness nudge is not indexed (dialogue filter).
    auto nud = di.query(qEmb(), SessionId(sid), "epsilon", "");
    assert(nud.matches.length == 0, i"harness nudge must not be indexed (got $(nud.matches.length) matches)"
            .text);

    // The empty turn-2 episode was skipped: only turn 1 is indexed.
    assert(di.maxTurn(qEmb(), SessionId(sid)) == 1,
            "empty episode must be skipped, maxTurn should be 1");
}

@(
        "summary markers and turnId==0 entries are not indexed, while adjacent turns in the same checkpoint are indexed")
unittest {
    auto s = setupTest("end_to_end_summary_markers");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240502-120000-beef";

    // (a) merged-summary-shaped entry: assistant Message with content and
    //     summary_turn_start/end markers (the buildMergedSummary shape).
    JSONValue sd;
    sd["summary_turn_start"] = 1;
    sd["summary_turn_end"] = 3;
    auto summaryMsg = Message(Role.assistant, false,
            "Summary zebra marker text", "", JSONValue.init, sd);
    summaryMsg.turnId = 3;

    // (b) legacy unstamped entry: userQuery true but turnId == 0.
    auto legacyMsg = Message(Role.user, true, "Legacy quokka unstamped text", "");
    legacyMsg.turnId = 0;

    // (c) genuine adjacent turn.
    auto u5 = Message(Role.user, true, "Genuine alpha turn text", "");
    u5.turnId = 5;
    auto a5 = Message(Role.assistant, false, "Genuine beta answer", "");
    a5.turnId = 5;

    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid,
            evictedSummarized: [
                Chat.MessageT(summaryMsg), Chat.MessageT(legacyMsg),
                Chat.MessageT(u5), Chat.MessageT(a5)
    ], evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 5,
            summaryText: "", originalLength: 4, newLength: 0, newContextSize: 0);
    di.onCheckpoint(cp);

    auto sup = scopedActor;
    auto gate = new CompletionGate;
    di.beginDispose(sup.address(), gate);
    assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        }), "worker did not drain");
    gate.close();

    // The summary marker text must not be queryable.
    auto sm = di.query(qEmb(), SessionId(sid), "zebra", "");
    assert(sm.matches.length == 0, i"merged summary must not be indexed, got $(sm.matches.length) matches"
            .text);
    // The legacy unstamped text must not be queryable.
    auto lg = di.query(qEmb(), SessionId(sid), "quokka", "");
    assert(lg.matches.length == 0, i"legacy turnId==0 entry must not be indexed, got $(
            lg.matches.length) matches".text);
    // The genuine adjacent turn IS indexed.
    auto g = di.query(qEmb(), SessionId(sid), "alpha", "");
    assert(g.hasHistory && g.matches.length > 0, "genuine adjacent turn must be indexed");
    assert(g.matches[0].episode.turnEnd == 5, "genuine turn must carry turnEnd 5");
    assert(di.maxTurn(qEmb(), SessionId(sid)) == 5, "maxTurn must reflect only the genuine turn");
}

version (unittest) {
    // onCheckpoint is asynchronous: it enqueues and returns immediately even
    // when the worker's embedder is slow (no inline embedding).

    /// Embedder that sleeps per embed; proves onCheckpoint never embeds inline.
    private class SlowDiEmbedder : Embedder {
        override void destroy() {
        }

        override string modelName() {
            // Must match the query-path embedder (qEmb) values so the
            // read-only DB open succeeds - in production the worker and the
            // agent embedder come from the same EmbedConfig/factory.
            return "di-test";
        }

        override long dimensions() {
            return 8;
        }

        override bool supportsTokenization() {
            return false;
        }

        override EmbedResult embedQuery(string text) {
            return embed(text);
        }

        override EmbedResult embedDocument(string text) {
            return embed(text);
        }

        EmbedResult embed(string text) {
            Thread.sleep(200.dur!"msecs");
            auto v = new float[8];
            foreach (ref f; v)
                f = 1.0f;
            return EmbedResult(v);
        }

        override EmbedResult embedQuery(int[] tokens) {
            return embed(tokens);
        }

        override EmbedResult embedDocument(int[] tokens) {
            return embed(tokens);
        }

        EmbedResult embed(int[] tokens) {
            return EmbedResult(EmbedError("no tokens"));
        }

        override int[] tokenize(string text, bool addSpecial) {
            return null;
        }

        override string detokenize(int[] tokens) {
            return null;
        }

        override int batchSize() {
            return 64;
        }
    }

    /// Factory that injects the slow embedder into the worker actor (instead
    /// of the process-global factory registry).
    private Embedder slowDiFactory(EmbedConfig config) {
        return new SlowDiEmbedder();
    }

    /// Embedder whose embed(string) always fails; used to verify the graceful
    /// embed-error path and the text-only fallback.
    private class FailEmbedder : Embedder {
        override void destroy() {
        }

        override string modelName() {
            return "di-test"; // must match the worker's DB values
        }

        override long dimensions() {
            return 8;
        }

        override bool supportsTokenization() {
            return false;
        }

        override EmbedResult embedQuery(string text) {
            return embed(text);
        }

        override EmbedResult embedDocument(string text) {
            return embed(text);
        }

        EmbedResult embed(string text) {
            return EmbedResult(EmbedError("test embed failure"));
        }

        override EmbedResult embedQuery(int[] tokens) {
            return embed(tokens);
        }

        override EmbedResult embedDocument(int[] tokens) {
            return embed(tokens);
        }

        EmbedResult embed(int[] tokens) {
            return EmbedResult(EmbedError("test embed failure"));
        }

        override int[] tokenize(string text, bool addSpecial) {
            return null;
        }

        override string detokenize(int[] tokens) {
            return null;
        }

        override int batchSize() {
            return 64;
        }
    }
}

@("onCheckpoint with a slow embedder enqueues and returns immediately, and the episode is indexed asynchronously after drain")
unittest {
    import std.datetime.stopwatch : StopWatch;

    auto tmpDir = testArea("dialogue_slow");
    scope (exit)
        tmpDir.cleanup();

    auto cfg = EmbedConfig(RemoteEmbedConfig(server: ServerConfig(url: "http://127.0.0.1:0"),
            modelName: "di-test", dimensions: 8));
    auto ragCfg = RagConfig(windowOverlapPercent: 10);
    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(tmpDir, cfg, ragCfg, &sys, &slowDiFactory);
    scope (exit)
        di.dispose;

    string sid = "20240503-130000-dead";
    auto u = Message(Role.user, true, "Slow embedder async question", "");
    u.turnId = 1;
    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid, evictedSummarized: [
        Chat.MessageT(u)
    ], evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 1,
        summaryText: "", originalLength: 1, newLength: 0, newContextSize: 0);

    StopWatch sw;
    sw.start();
    di.onCheckpoint(cp);
    sw.stop();
    auto elapsed = sw.peek.total!"msecs";
    assert(elapsed < 100, i"onCheckpoint must enqueue and return, not embed inline (took $(elapsed) ms)"
            .text);

    // The job is still processed asynchronously: drain and verify.
    auto sup = scopedActor;
    auto gate = new CompletionGate;
    di.beginDispose(sup.address(), gate);
    assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        }), "worker did not drain");
    gate.close();
    auto res = di.query(qEmb(), SessionId(sid), "async", "");
    assert(res.hasHistory && res.matches.length > 0,
            "async-enqueued episode must be indexed after drain");
}

@("maxTurn cold start: a second DialogueIndex instance on the same dir (simulated restart) derives maxTurn from the DB, not from memory")
unittest {
    auto s = setupTest("cold_start_max_turn");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    string sid = "20240504-140000-1234";

    // Instance A: index turns 1 and 2, then drain and dispose.
    {
        auto diA = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
        scope (exit)
            diA.dispose;

        auto u1 = Message(Role.user, true, "Cold question one", "");
        u1.turnId = 1;
        auto u2 = Message(Role.user, true, "Cold question two", "");
        u2.turnId = 2;
        auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid,
                evictedSummarized: [Chat.MessageT(u1), Chat.MessageT(u2)],
                evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 2,
                summaryText: "", originalLength: 2, newLength: 0, newContextSize: 0);
        diA.onCheckpoint(cp);

        auto sup = scopedActor;
        auto gate = new CompletionGate;
        diA.beginDispose(sup.address(), gate);
        assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
            }), "worker A did not drain");
        gate.close();
    }

    // Instance B on the same dir: simulated restart.
    auto diB = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        diB.dispose;

    assert(diB.maxTurn(qEmb(), SessionId(sid)) == 2, i"cold-start maxTurn must be DB-derived (got $(
            diB.maxTurn(qEmb(), SessionId(sid))))".text);
    assert(diB.hasHistory(qEmb(), SessionId(sid)), "cold-start hasHistory must be true");
    auto res = diB.query(qEmb(), SessionId(sid), "two", "");
    assert(res.hasHistory && res.matches.length > 0, "cold-start query must find indexed dialogue");
}

@("All three dispatch paths: text-only, vector-only, combined.")
unittest {
    auto s = setupTest("all_three_dispatch_paths");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240505-150000-7777";
    auto u = Message(Role.user, true, "The quick brown fox jumps over the lazy dog", "");
    u.turnId = 1;
    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid, evictedSummarized: [
        Chat.MessageT(u)
    ], evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 1,
        summaryText: "", originalLength: 1, newLength: 0, newContextSize: 0);
    di.onCheckpoint(cp);

    auto sup = scopedActor;
    auto gate = new CompletionGate;
    di.beginDispose(sup.address(), gate);
    assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        }), "worker did not drain");
    gate.close();

    // Vector-only dispatch (querySemantic): the component embeds the
    // vectorQuery with the caller-supplied query-path embedder.
    auto v = di.query(qEmb(), SessionId(sid), "", "lazy dog", topK: 10);
    assert(v.hasHistory && v.matches.length > 0, "vector-only query must return matches");
    assert(indexOf(v.matches[0].text, "quick") != size_t.max,
            "vector-only match must carry the verbatim text");

    // Combined dispatch (queryCombineSemanticText).
    auto c = di.query(qEmb(), SessionId(sid), "lazy", "quick brown fox", topK: 10);
    assert(c.hasHistory && c.matches.length > 0, "combined query must return matches");
    assert(c.matches[0].episode.turnEnd == 1, "combined match must carry turnEnd 1");
}

@("Robustness: topK clamp, embed-failure fallback")
unittest {
    auto s = setupTest("robustness_topk_clamp");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240506-160000-0001";
    auto u = Message(Role.user, true, "Clamp test unique phrase", "");
    u.turnId = 1;
    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid, evictedSummarized: [
        Chat.MessageT(u)
    ], evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 1,
        summaryText: "", originalLength: 1, newLength: 0, newContextSize: 0);
    di.onCheckpoint(cp);

    auto sup = scopedActor;
    auto gate = new CompletionGate;
    di.beginDispose(sup.address(), gate);
    assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        }), "worker did not drain");
    gate.close();

    // topK <= 0 must never crash the query (clamped to 1).
    auto r0 = di.query(qEmb(), SessionId(sid), "clamp", "", topK: 0);
    assert(r0.hasHistory, "topK=0 must still return a history result");
    auto rneg = di.query(qEmb(), SessionId(sid), "clamp", "", topK: -5);
    assert(rneg.hasHistory, "negative topK must still return a history result");
    assert(rneg.matches.length <= 1, "topK clamp must cap matches at 1");

    // Vector-only with a failing embedder -> graceful error, no throw.
    auto failEmb = new FailEmbedder();
    auto rf = di.query(failEmb, SessionId(sid), "", "anything", topK: 5);
    assert(!rf.hasHistory);
    assert(indexOf(rf.message, "error") != -1,
            "embed failure must be reported as an error, got: " ~ rf.message);

    // Text+vector with a failing embedder falls back to text-only.
    auto rt = di.query(failEmb, SessionId(sid), "clamp", "anything", topK: 5);
    assert(rt.hasHistory && rt.matches.length > 0,
            "text+vector with embed failure must fall back to text search");
}

@("dispose(): idempotent and safe before any checkpoint")
unittest {
    auto s = setupTest("dispose_idempotent");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);

    // Dispose before any checkpoint: must not throw or hang.
    di.dispose();
    // Double dispose: guarded by the `disposed` flag, so the second call
    // is a no-op (no re-send, no re-wait).
    di.dispose();
}

@("Corrupted session DB: the query path degrades to no-history")
unittest {
    import std.stdio : File;

    auto s = setupTest("corrupted_session_db");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose();

    string sid = "20240101-120000-cafe"; // valid id, never indexed
    // A file that exists but is not a valid SQLite database.
    File((s.tmpDir ~ (sid ~ ".db")).AbsolutePath.toString, "w").write(
            "this is not a valid sqlite database file");

    auto e = qEmb();
    assert(!di.hasHistory(e, SessionId(sid)), "corrupt DB must report no history");
    assert(di.maxTurn(e, SessionId(sid)) == 0, "corrupt DB must report maxTurn 0");
    auto res = di.query(e, SessionId(sid), "anything", "");
    assert(!res.hasHistory, "corrupt DB query must degrade to no-history");
    assert(res.matches.length == 0, "corrupt DB query must have no matches");
    assert(!res.message.startsWith("error:"),
            "corrupt DB must degrade to no-history, not an engine error: " ~ res.message);
}

@("boundary: no-history and engine-error messages are disjoint")
unittest {
    auto s = setupTest("no_history_and_engine_error");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose();

    // (a) Never-indexed session: graceful no-history, NO "error:" prefix.
    string noHistSid = "20240101-120000-b001";
    auto noHist = di.query(qEmb(), SessionId(noHistSid), "", "vector query");
    assert(!noHist.hasHistory, "never-indexed session must have no history");
    assert(!noHist.message.startsWith("error:"),
            "no-history must not be error-prefixed: " ~ noHist.message);

    // Index a session so it has history.
    string histSid = "20240101-120000-b002";
    auto u = Message(Role.user, true, "boundary question", "");
    u.turnId = 1;
    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: histSid, evictedSummarized: [
        Chat.MessageT(u)
    ], evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 1,
        summaryText: "", originalLength: 1, newLength: 0, newContextSize: 0);
    di.onCheckpoint(cp);
    auto sup = scopedActor;
    auto gate = new CompletionGate;
    di.beginDispose(sup.address(), gate);
    assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        }), "worker did not drain");
    gate.close();
    assert(di.hasHistory(qEmb(), SessionId(histSid)), "session must have history");

    // (b) Embed failure on a session WITH history: "error:"-prefixed.
    auto embFail = di.query(new FailEmbedder(), SessionId(histSid), "", "vector query");
    assert(!embFail.hasHistory, "embed failure must have no history");
    assert(embFail.message.startsWith("error:"),
            "embed failure must be error-prefixed: " ~ embFail.message);

    // Non-overlap: the two message forms cannot be confused at the tool boundary.
    assert(noHist.message != embFail.message, "boundary messages must be distinct");
}

// feedback-loop guard: a ToolResponse (trace) in a checkpoint's evicted
// slice must never reach the session DB. The dialogue classifier inside
// onCheckpoint (dialogueOf) drops it, so a distinctive sentinel string is
// provably absent from every indexed topic - even if a future change fed
// the raw (unfiltered) evicted slice through. Pinned at the INDEXING
// boundary (complementing the projection-level pin in tool_call/dialogue).
@("feedback-loop guard")
unittest {
    auto s = setupTest("feedback_loop_guard");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240601-010203-f6a1";

    // A prior queryDialogueHistory result: a ToolResponse whose content is
    // a distinctive sentinel. It is classified as trace, never dialogue.
    immutable SENTINEL = "SENTINEL-TOOLRESULT-7f3a9c";
    auto toolResp = ToolResponse(SENTINEL, "call-sentinel", "queryDialogueHistory", true);
    toolResp.turnId = 1;

    // One genuine user query and one genuine assistant answer,
    // same turn as the ToolResponse.
    auto u1 = Message(Role.user, true, "guard genuine question zebra", "");
    u1.turnId = 1;
    auto a1 = Message(Role.assistant, false, "guard genuine answer quokka", "");
    a1.turnId = 1;

    // The evicted slice mixes the trace ToolResponse with the genuine
    // dialogue. onCheckpoint must index only the dialogue.
    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid,
            evictedSummarized: [
                Chat.MessageT(toolResp), Chat.MessageT(u1), Chat.MessageT(a1)
    ], evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 1,
            summaryText: "", originalLength: 3, newLength: 0, newContextSize: 0);
    di.onCheckpoint(cp);

    auto sup = scopedActor;
    auto gate = new CompletionGate;
    di.beginDispose(sup.address(), gate);
    assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        }), "worker did not drain");
    gate.close();

    // Open the session DB read-only (model/dimensions from the query-path
    // embedder, which matches the values the worker wrote).
    auto qe = qEmb();
    auto dbOpt = openDatabase((s.tmpDir ~ (sid ~ ".db")).AbsolutePath,
            qe.modelName(), qe.dimensions(), readOnly: true);
    assert(hasValue(dbOpt), "session DB must exist after checkpoint indexing");
    auto db = dbOpt.match!((Database d) => d, (None _) => Database.init);
    scope (exit)
        db.destroy();

    // Count invariant: exactly one episode (turn 1) is indexed. The trace
    // ToolResponse must not have produced a hidden extra topic.
    assert(db.getSources().length == 1, i"expected exactly one indexed episode, got $(
            db.getSources().length)".text);

    // The genuine dialogue IS present and verbatim (both pieces, one chunk).
    auto good = db.queryTextSearch("zebra", 100);
    bool foundGood = false;
    foreach (m; good) {
        if (indexOf(m.text, "guard genuine question zebra") != size_t.max
                && indexOf(m.text, "guard genuine answer quokka") != size_t.max)
            foundGood = true;
    }
    assert(foundGood, "genuine dialogue must be indexed");

    // THE GUARD (a): an FTS5 phrase search for the sentinel finds
    // nothing. If a future change indexed the ToolResponse content, this
    // phrase would match and the guard would trip.
    auto sent = db.queryTextSearch(SENTINEL, 100);
    assert(sent.length == 0, i"sentinel ToolResponse content must not be text-searchable, got $(
            sent.length) matches".text);
    foreach (m; sent) {
        assert(indexOf(m.text, SENTINEL) == size_t.max, "no topic may contain ToolResponse content");
    }

    // THE GUARD (b): a wide-k semantic scan surfaces every indexed
    // chunk (TestEmbedder returns all-ones vectors, so all chunks are
    // within k). None may contain the sentinel; exactly one chunk exists.
    float[] scanEmb;
    qe.embed("scan").match!((float[] v) { scanEmb = v; }, (EmbedError _) {
        scanEmb = null;
    });
    auto all = db.querySemantic(Search(scanEmb), 100);
    assert(all.length == 1, i"exactly one indexed chunk expected, got $(all.length)".text);
    foreach (m; all) {
        assert(indexOf(m.text, SENTINEL) == size_t.max,
                "no topic may contain ToolResponse content: " ~ m.text);
    }
}

// summary-marker regression: a merged compression summary
// entry (buildMergedSummary shape) in a checkpoint's evicted slice must
// never reach the session DB, and a legacy unstamped entry (turnId == 0,
// as loaded for legacy sessions) is excluded the same way - while
// genuine evicted dialogue in the same checkpoint is still indexed
// (positive control: the filter is not over-broad). Pinned at the DB
// level: the sentinel must be absent from every topic's content AND the
// summary's turn range absent from the decoded topic names.
//
// Scenario: an earlier compression summarized turns 1-3 into a merged
// summary (stamped turnId 3, saveData summary_turn_start/end markers);
// a later compression evicts a slice containing that summary entry, one
// legacy unstamped entry, and genuine turn 5.
@("summary-marker regression")
unittest {
    auto s = setupTest("summary_marker_regression");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240615-090807-f105";

    // (a) Merged summary entry: shape copied from SummaryAgent's
    //     buildMergedSummary (assistant Message, turnId = the summarized
    //     slice's turnEnd, saveData markers for the summarized range).
    immutable SENTINEL_SUMMARY = "SENTINEL-SUMMARY-4d8b21";
    long SUM_TURN_START = 1;
    long SUM_TURN_END = 3;
    auto summaryMsg = Message(Role.assistant, userQuery: false, content: SENTINEL_SUMMARY,
            thinking: null);
    summaryMsg.turnId = SUM_TURN_END;
    summaryMsg.saveData["summary_turn_start"] = SUM_TURN_START;
    summaryMsg.saveData["summary_turn_end"] = SUM_TURN_END;

    // (b) Legacy entry: genuine user-query shape but
    //     unstamped (turnId 0, as loaded by session/store.d).
    immutable SENTINEL_LEGACY = "LEGACY-UNSTAMPED-9e2c57";
    auto legacyMsg = Message(Role.user, true, SENTINEL_LEGACY, "");
    legacyMsg.turnId = 0;

    // (c) Genuine user query + assistant answer from the
    //     same checkpoint turn range (turn 5).
    auto u5 = Message(Role.user, true, "regression genuine question", "");
    u5.turnId = 5;
    auto a5 = Message(Role.assistant, false, "regression genuine answer", "");
    a5.turnId = 5;

    // Checkpoint for the evicted range: turnRangeOf counts the unstamped
    // legacy entry, so the min is 0 and the max is 5.
    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid,
            evictedSummarized: [
                Chat.MessageT(summaryMsg), Chat.MessageT(legacyMsg),
                Chat.MessageT(u5), Chat.MessageT(a5)
    ], evictedPurged: null, evictedInPlace: null, turnStart: 0, turnEnd: 5,
            summaryText: "", originalLength: 4, newLength: 0, newContextSize: 0);
    di.onCheckpoint(cp);

    // Dispose drains the worker mailbox (DiDrain -> DiDrained via the gate
    // protocol); the drain handler checkpoints + closes the WAL write
    // connection, leaving a clean DB for the read-only open below.
    di.dispose();

    // Open the session DB read-only (model/dimensions from the
    // query-path embedder, which matches the values the worker wrote).
    auto qe = qEmb();
    auto dbOpt = openDatabase((s.tmpDir ~ (sid ~ ".db")).AbsolutePath,
            qe.modelName(), qe.dimensions(), readOnly: true);
    assert(hasValue(dbOpt), "session DB must exist after checkpoint indexing");
    auto db = dbOpt.match!((Database d) => d, (None _) => Database.init);
    scope (exit)
        db.destroy();

    // Count invariant: exactly one episode (the genuine turn 5) is
    // indexed. The summary and legacy entries must not have produced a
    // hidden extra topic.
    assert(db.getSources().length == 1, i"expected exactly one indexed episode, got $(
            db.getSources().length)".text);

    // The single topic decodes to the genuine turn 5's range.
    auto meta = db.getSources()[0].origin.match!((Topic t) {
        auto m = decodeTopicName(t.name);
        assert(hasValue(m), "indexed topic must decode: " ~ t.name);
        return m.match!((EpisodeMeta x) => x, (None _) => EpisodeMeta.init);
    }, (_) => EpisodeMeta.init);
    assert(meta.turnStart == 5 && meta.turnEnd == 5, i"the only indexed episode must be genuine turn 5, got t$(
            meta.turnStart)-t$(meta.turnEnd)".text);

    // THE GUARD (a): no indexed topic covers the summary's turn
    // range (1-3). If the marker exclusion regressed, the summary would
    // be indexed as a t3_3 episode inside this range.
    bool rangeLeaks = false;
    foreach (src; db.getSources()) {
        src.origin.match!((Topic t) {
            auto m = decodeTopicName(t.name);
            if (hasValue(m)) {
                auto mm = m.match!((EpisodeMeta x) => x, (None _) => EpisodeMeta.init);
                if (mm.turnStart <= SUM_TURN_END && mm.turnEnd >= SUM_TURN_START)
                    rangeLeaks = true;
            }
        }, (_) {});
    }
    assert(!rangeLeaks, "no indexed topic may cover the summary turn range 1-3");

    // THE GUARD (b): an FTS5 phrase search for the full sentinel
    // finds nothing (cleanFts5 quotes the hyphenated token into a
    // phrase, so this is a sound "is this string indexed?" probe).
    auto sent = db.queryTextSearch(SENTINEL_SUMMARY, 100);
    assert(sent.length == 0, i"merged summary content must not be text-searchable, got $(
            sent.length) matches".text);

    // The legacy unstamped entry is excluded the same way.
    auto leg = db.queryTextSearch(SENTINEL_LEGACY, 100);
    assert(leg.length == 0, i"legacy turnId==0 content must not be text-searchable, got $(
            leg.length) matches".text);

    // Positive control: the genuine dialogue IS present and verbatim
    // (both pieces in one chunk) - the marker filter is not over-broad, and
    // the FTS probes above are not vacuous.
    auto good = db.queryTextSearch("genuine", 100);
    bool foundGood = false;
    foreach (m; good) {
        if (indexOf(m.text, "regression genuine question") != size_t.max
                && indexOf(m.text, "regression genuine answer") != size_t.max)
            foundGood = true;
    }
    assert(foundGood, "genuine dialogue must be indexed (positive control)");

    // THE GUARD (c): a wide-k semantic scan surfaces every indexed
    // chunk (TestEmbedder returns all-ones vectors, so all chunks are
    // within k). Neither sentinel may appear in any of them; exactly one
    // chunk exists.
    float[] scanEmb;
    qe.embed("scan").match!((float[] v) { scanEmb = v; }, (EmbedError _) {
        scanEmb = null;
    });
    auto all = db.querySemantic(Search(scanEmb), 100);
    assert(all.length == 1, i"exactly one indexed chunk expected, got $(all.length)".text);
    foreach (m; all) {
        assert(indexOf(m.text, SENTINEL_SUMMARY) == size_t.max,
                "no topic may contain merged summary content: " ~ m.text);
        assert(indexOf(m.text, SENTINEL_LEGACY) == size_t.max,
                "no topic may contain legacy turnId==0 content: " ~ m.text);
    }
}

@("an r_-only session DB reports no dialogue history")
unittest {
    auto s = setupTest("p2d1_r_only_no_history");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240101-120000-aaaa";

    // Seed ONLY an r_ (reasoning) topic - no d_ (dialogue) episodes.
    auto rTopic = encodeTopicName(sid, 5, 5, 1700000000000L, Kind.reasoning);
    seedTopicDb(s, sid, rTopic, "abandoned hypothesis: the root cause was a race");

    // The r_ topic is physically in the DB (getSources sees it)...
    {
        auto qe = qEmb();
        auto dbOpt = openDatabase((s.tmpDir ~ (sid ~ ".db")).AbsolutePath,
                qe.modelName(), qe.dimensions(), readOnly: true);
        assert(hasValue(dbOpt), "session DB must exist after seeding");
        auto db = dbOpt.match!((Database d) => d, (None _) => Database.init);
        assert(db.getSources().length == 1, "the r_ topic must be physically present in the DB");
        db.destroy();
    }

    // ...but the dialogue query reports NO history (kind-specific detection).
    auto result = di.query(qEmb(), SessionId(sid), "root cause", "");
    assert(!result.hasHistory, "r_-only session must report no dialogue history");
    assert(result.message == "No dialogue history indexed for this session yet.",
            "unexpected no-history message: " ~ result.message);
    assert(result.matches.length == 0, "r_-only session must return no matches");
}

@("a mixed session returns only d_ matches and r_ entries never surface")
unittest {
    auto s = setupTest("p2d1_mixed_only_d");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);
    scope (exit)
        di.dispose;

    string sid = "20240101-120000-bbbb";

    // (1) Worker-index a genuine d_ (dialogue) episode for turn 1.
    auto u1 = Message(Role.user, true, "First question about the capital", "");
    u1.turnId = 1;
    auto a1 = Message(Role.assistant, false, "The answer to the capital question.", "");
    a1.turnId = 1;
    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid,
            evictedSummarized: [Chat.MessageT(u1), Chat.MessageT(a1)],
            evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 1,
            summaryText: "", originalLength: 2, newLength: 0, newContextSize: 0);
    di.onCheckpoint(cp);
    auto sup = scopedActor;
    auto gate = new CompletionGate;
    di.beginDispose(sup.address(), gate);
    assert(sup.receiveTimeout(ReasoningDrainBudget + 10.dur!"seconds", (DiDrained _) {
        }), "worker did not drain");
    gate.close();

    // (2) Directly seed an r_ (reasoning) episode for turn 5, with a
    //     distinctive sentinel word the d_ text does not contain.
    immutable R_SENTINEL = "REASONINGGAMMAMARKER";
    auto rTopic = encodeTopicName(sid, 5, 5, 1700000000000L, Kind.reasoning);
    seedTopicDb(s, sid, rTopic, "abandoned hypothesis under " ~ R_SENTINEL ~ " review");

    // Non-vacuity: the r_ episode IS text-searchable at the DB level
    // (the FTS index covers it) - so an unfiltered query WOULD surface it.
    {
        auto qe = qEmb();
        auto dbOpt = openDatabase((s.tmpDir ~ (sid ~ ".db")).AbsolutePath,
                qe.modelName(), qe.dimensions(), readOnly: true);
        assert(hasValue(dbOpt), "session DB must exist");
        auto db = dbOpt.match!((Database d) => d, (None _) => Database.init);
        auto raw = db.queryTextSearch(R_SENTINEL, 10);
        assert(raw.length >= 1, "r_ episode must be text-searchable at the DB level (non-vacuous)");
        db.destroy();
    }

    // (3) The dialogue query for the r_-only sentinel returns ZERO matches:
    //     the kind post-filter drops the reasoning record.
    auto rQuery = di.query(qEmb(), SessionId(sid), R_SENTINEL, "");
    assert(rQuery.hasHistory, "mixed session must report dialogue history");
    assert(rQuery.matches.length == 0, "dialogue query must never surface reasoning records");

    // (4) The dialogue query for the d_-only word returns ONLY d_ matches.
    auto dQuery = di.query(qEmb(), SessionId(sid), "capital", "");
    assert(dQuery.hasHistory);
    assert(dQuery.matches.length >= 1, "genuine d_ dialogue must be found");
    foreach (m; dQuery.matches) {
        assert(m.episode.kind == Kind.dialogue,
                "no reasoning record may surface in a dialogue query");
        assert(indexOf(m.text, R_SENTINEL) == size_t.max,
                "no match may contain the reasoning sentinel");
    }
}

// Actor path: the new constructor spawns the worker actor, onCheckpoint
// routes DiJob through the channel, and dispose drains via the
// gate-carrying protocol (scoped wait). A round trip proves the whole
// actor path works end to end.
@("DialogueIndex: actor path round-trip + dispose")
unittest {
    auto s = setupTest("actor_path_round_trip");
    scope (exit)
        teardownTest(s);

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto di = new DialogueIndex(s.tmpDir, s.cfg, s.ragCfg, &sys, &diTestFactory);

    // One exchange, turn 1 (valid session id).
    string sid = "20240101-120000-abcd";
    auto u1 = Message(Role.user, true, "Actor path smoke question", "");
    u1.turnId = 1;
    auto a1 = Message(Role.assistant, false, "Actor path smoke answer", "");
    a1.turnId = 1;
    auto cp = CompressionCheckpoint(timestamp: Clock.currTime, sessionId: sid,
            evictedSummarized: [Chat.MessageT(u1), Chat.MessageT(a1)],
            evictedPurged: null, evictedInPlace: null, turnStart: 1, turnEnd: 1,
            summaryText: "", originalLength: 2, newLength: 0, newContextSize: 0);
    di.onCheckpoint(cp); // nothrow; sends DiJob through the channel

    // Dispose drains the actor (scoped wait); the gate is closed on return.
    di.dispose();

    // The worker handle is still held (production reads worker.weakRef).
    assert(!di.worker.empty, "actor path must hold the worker handle");
}
