/// Typed chat projections and live-emission state independent of an application shell or UI sink.
module llm.ui.typed;

import core.time : Duration;
import std.array : empty;
import std.conv : text, to;
import std.json : JSONType, JSONValue;
import std.sumtype : match;

import llm.chat : Chat, MessageTime, NoProcessingTime, Message, ToolMessage,
    ToolResponse, VisionMessage, Role;
import llm.ui.types : UiBlockData, UiTurnData;
import llm.utility : ToolResultPairs, summarizeToolCallBodies,
    summarizeToolResponse, unpackToolResultPairs;
import llmfun_tui;

/// Milliseconds of a message's processing time (0 when none was recorded).
long durationMsOf(MessageTime t) {
    long ms;
    t.match!((Duration d) { ms = d.total!"msecs"; }, (NoProcessingTime _) {});
    return ms;
}

enum int kToolBlockFlags = TuiBlockFlag_Collapsible | TuiBlockFlag_DefaultOpen
    | TuiBlockFlag_Selectable;

/// The config's displayability, resolved once per turn: `isHidden` is the
/// config's dual-axis predicate (`LlmConfig.isHiddenTool`), null when the
/// config hides nothing. `of` folds it into the block's wire flags - a hidden
/// tool's block carries TuiBlockFlag_Hidden, and the receiver (C++ store,
/// console) decides displayability from the flag alone, never the name.
struct ToolFlags {
    bool delegate(in string) isHidden;

    int of(string name) const {
        return kToolBlockFlags | (isHidden !is null && isHidden(name) ? TuiBlockFlag_Hidden : 0);
    }
}

// Stable block ids / batch ids. Batch ids are "<turnId>#<batchIndex>" (0-based
// per-response index within the turn, recomputed deterministically on replay);
// query/vision/notice blocks are not response batches and use "<turnId>#q".
string responseBatchId(long turnId, int batchIndex) {
    return text(turnId) ~ "#" ~ text(batchIndex);
}

string queryBatchId(long turnId) {
    return text(turnId) ~ "#q";
}

string contentBlockId(int batchIndex) {
    return "content#" ~ text(batchIndex);
}

string reasoningBlockId(int batchIndex) {
    return "reasoning#" ~ text(batchIndex);
}

// Build a wire-shaped block from D values. The body crosses uncut: folding
// bounds what renders, so an unbounded body costs copies, not display. The
// id/batchId/title are exact - truncating the id would break the store's
// upsert-merge. Meta arrives pre-summarized, tool bodies pre-capped.
UiBlockData makeBlockData(long turnId, string id, string batchId, int kind,
        int status, int flags, string title, string meta, string body, long durationMs) {
    return UiBlockData(turnId, id, batchId, title, meta, body, durationMs, 0,
            0, kind, status, flags);
}

UiBlockData withResultPairs(UiBlockData block, ToolResultPairs pairs) @safe {
    block.resultKeys = pairs.keys;
    block.resultValues = pairs.values;
    block.resultRaw = pairs.raw;
    block.resultCount = cast(uint) pairs.keys.length;
    block.resultMore = pairs.more;
    return block;
}

/// One replay walk's output: the turns and their already-merged blocks.
struct TypedTurnProjection {
    UiTurnData[] turns;
    UiBlockData[] blocks;
}

// TODO: use getValue instead
/// Read `obj[key]` if it is a JSON string, null otherwise
private string jsonStringAt(const JSONValue obj, string key) {
    if (obj.type != JSONType.object)
        return null;
    auto v = key in obj;
    if (v is null || v.type != JSONType.string)
        return null;
    return v.str;
}

// Walk a persisted history once and build the typed turns/blocks. A turn opens at a user
// query and blocks go to their message's turn. Tool calls and their stored responses
// merge by call id in one pre-pass, so replay never depends on adjacency. Batch ids are
// recomputed deterministically ("<turnId>#<response index>"). An interrupted turn replays
// its in-flight calls as Cancelled, never as a fabricated Ok.
TypedTurnProjection buildTypedTurns(const Chat.MessageT[] messages, ToolFlags flags) {
    auto history = messages.dup;

    // Pass 1: pair every stored response with its call id (last write wins -
    // the store's upsert-merge semantics for a duplicate call id).
    ToolResponse[string] responseByCallId;
    foreach (ref msg; history) {
        msg.match!((ToolResponse a) { responseByCallId[a.toolCallId] = a; }, (_) {
        });
    }

    // Pass 2: per-turn informational message counts (assistant response +1;
    // each generated tool call +1; each tool result +1). The C-side stepCount
    // computed over the blocks (with displayability) is the rendered number.
    int[long] messageCount;
    foreach (ref msg; history) {
        msg.match!((Message a) {
            if (a.turnId != 0 && a.role != Role.user)
                messageCount[a.turnId]++;
        }, (ToolMessage a) {
            if (a.turnId != 0)
                messageCount[a.turnId] += a.toolCalls.type == JSONType.array
                    ? cast(int) a.toolCalls.array.length : 0;
        }, (ToolResponse a) {
            if (a.turnId != 0)
                messageCount[a.turnId]++;
        }, (VisionMessage a) {});
    }

    TypedTurnProjection out_;
    int[long] batchIndex; // per turn
    int visionSeq; // vision block ids: unique across the rebuilt snapshot

    foreach (ref msg; history) {
        msg.match!((Message a) {
            if (a.turnId == 0)
                return; // the system prompt belongs to no turn
            if (a.role == Role.user) {
                if (!a.isUserQuery())
                    return; // hidden nudge/system-style entries emit nothing
                out_.turns ~= UiTurnData(a.turnId, TuiTurnState_Done,
                    messageCount.get(a.turnId, 0));
                out_.blocks ~= makeBlockData(a.turnId, "query", queryBatchId(a.turnId),
                    TuiBlockKind_Prose, TuiBlockStatus_None, 0, null, "user", a.content, 0);
                return;
            }
            if (a.role == Role.system)
                return; // hidden today
            // A model response: the batch's reasoning + content blocks.
            const bi = batchIndex[a.turnId]++;
            const bid = responseBatchId(a.turnId, bi);
            const durMs = durationMsOf(a.processTime());
            if (!a.thinking.empty)
                out_.blocks ~= makeBlockData(a.turnId, reasoningBlockId(bi), bid, TuiBlockKind_Reasoning,
                    TuiBlockStatus_None, TuiBlockFlag_Collapsible, null, null, a.thinking, durMs);
            out_.blocks ~= makeBlockData(a.turnId, contentBlockId(bi), bid,
                TuiBlockKind_Prose, TuiBlockStatus_None, 0, null,
                a.role.to!string, a.content, durMs);
        }, (ToolMessage a) {
            if (a.turnId == 0)
                return;
            const bi = batchIndex[a.turnId]++;
            const bid = responseBatchId(a.turnId, bi);
            const calls = summarizeToolCallBodies(a.toolCalls, 1000);
            const durMs = durationMsOf(a.processTime());
            if (!a.thinking.empty)
                out_.blocks ~= makeBlockData(a.turnId, reasoningBlockId(bi), bid, TuiBlockKind_Reasoning,
                    TuiBlockStatus_None, TuiBlockFlag_Collapsible, null, null, a.thinking, durMs);
            // A tooling response's streamed prose is not persisted in the
            // ToolMessage, so the block is body-less, and the projection drops
            // a body-less content child after reading the batch's duration
            // from it.
            out_.blocks ~= makeBlockData(a.turnId, contentBlockId(bi), bid,
                TuiBlockKind_Prose, TuiBlockStatus_None, 0, null, a.role.to!string, null, durMs);
            const arr = a.toolCalls.type == JSONType.array ? a.toolCalls.array : [
            ];
            size_t idx;
            foreach (call; arr) {
                const callId = jsonStringAt(call, "id");
                auto fn = "function" in call;
                const name = fn !is null ? jsonStringAt(*fn, "name") : null;
                idx++;
                if (callId.empty || name.empty)
                    continue; // same skip rule as the call emitter's entries
                string meta;
                int status = TuiBlockStatus_Cancelled;
                long callDur;
                ToolResultPairs pairs;
                if (auto resp = callId in responseByCallId) {
                    meta = summarizeToolResponse(*resp, 1000);
                    status = resp.success() ? TuiBlockStatus_Ok : TuiBlockStatus_Failed;
                    callDur = durationMsOf(resp.processTime());
                    pairs = unpackToolResultPairs(*resp);
                }
                // idx is 1-based over arr, and the body entries align with arr.
                const body_ = idx <= calls.length ? calls[idx - 1] : null;
                out_.blocks ~= withResultPairs(makeBlockData(a.turnId, callId, bid,
                    TuiBlockKind_Tool, status, flags.of(name), name, meta, body_, callDur), pairs);
            }
            if (a.isFinalAnswer())
                out_.blocks ~= makeBlockData(a.turnId, "answer", bid, TuiBlockKind_Answer,
                    TuiBlockStatus_None, 0, null, null, a.getFinalAnswer(), durMs);
        }, (ToolResponse a) {
            // Every response in this history was merged into its call's block
            // by the pre-pass; a response without a call in the same history
            // cannot exist here, so nothing is emitted from this arm.
        }, (VisionMessage a) {
            if (a.turnId == 0)
                return;
            out_.blocks ~= makeBlockData(a.turnId, "vision#" ~ to!string(++visionSeq),
                queryBatchId(a.turnId), TuiBlockKind_Prose, TuiBlockStatus_None,
                0, null, "user", a.content ~ " (with image)", 0);
        });
    }
    return out_;
}

/// Shared per-turn state for the typed live emissions: the agent's emitters (llm.app_agent)
/// create one per live turn and the typed stream updater mutates it per tick.
final class TypedEmitContext {
    /// The turn the emissions attach to (chat's currentTurnId at turn start).
    long turnId;
    /// 0-based per-response index within the turn (the batch counter).
    int batchIndex;
    /// Vision block ids: unique across the live turn (two vision entries in
    /// one turn must not upsert-merge into one block).
    int visionSeq;
    /// Informational count of the LLM messages the turn covers so far (the
    /// C-side stepCount over the blocks is the rendered number).
    int messageCount;
    /// The step walk already upserted `Done` with the Answer: runAgent's
    /// exit path must not close the turn a second time.
    bool closedByAnswer;
    /// The role the streamed content blocks carry.
    string role = "assistant";
    /// The config's displayability for this turn's tool blocks (see ToolFlags).
    ToolFlags toolFlags;

    /// One in-flight tool call of the live batch: what the Pending upsert
    /// carried, kept so stream-done can flip the whole batch to Running and a
    /// stop can flip it to Cancelled without rebuilding the blocks.
    struct LiveCall {
        long turnId;
        string id;
        string batchId;
        string title;
        string body;
    }

    LiveCall[] liveCalls;

    string batchId() const {
        return text(turnId) ~ "#" ~ text(batchIndex);
    }

    void recordLiveCall(string callId, string title, string body) {
        foreach (ref c; liveCalls)
            if (c.id == callId)
                return; // re-upsert of a known call: the record stays as-is
        liveCalls ~= LiveCall(turnId, callId, batchId, title, body);
    }

    void clearLiveCall(string callId) {
        foreach (i, ref c; liveCalls)
            if (c.id == callId) {
                liveCalls = liveCalls[0 .. i] ~ liveCalls[i + 1 .. $];
                return;
            }
    }
}

@("makeBlockData crosses an oversized body verbatim, uncut")
unittest {
    // Folding bounds the render, so the body must arrive whole. A 1000-byte
    // wire cap truncates a long answer.
    string long_body;
    foreach (_; 0 .. 1500)
        long_body ~= "x";
    long_body ~= "\nfinal line";
    const r = makeBlockData(7, "answer", "7#0", TuiBlockKind_Answer,
            TuiBlockStatus_None, 0, null, null, long_body, 0);
    assert(r.body == long_body, "body must cross uncut");
    assert(r.body[$ - "final line".length .. $] == "final line", "a byte cut would mangle the tail");
}

@(
        "typed replay merges non-adjacent calls and results while orphan results and hidden tools retain their conventions")
unittest {
    import std.datetime : dur;

    JSONValue toolCall(string id, string name, string arguments) {
        JSONValue fn;
        fn["name"] = name;
        fn["arguments"] = arguments;
        JSONValue call;
        call["id"] = id;
        call["type"] = "function";
        call["function"] = fn;
        return call;
    }

    Chat chat;
    chat.addUserQuery("q");
    auto tools = ToolMessage("thinking", JSONValue([
        toolCall("c1", "read_file", `{"path":"a.d"}`),
        toolCall("c2", "write_file", `{}`)
    ]));
    chat.add(tools);
    chat.add(Message(Role.assistant, false, "between", null));
    auto visibleResult = ToolResponse("visible result", "c1", "read_file", true);
    visibleResult.setProcessTime(MessageTime(42.dur!"msecs"));
    chat.add(visibleResult);
    chat.add(ToolResponse("hidden result", "c2", "write_file", false));
    chat.add(ToolResponse("orphan", "missing", "read_file", true));

    auto built = buildTypedTurns(chat.getMessages(),
            ToolFlags((in string name) => name == "write_file"));
    assert(built.turns.length == 1 && built.turns[0].id == 1
            && built.turns[0].state == TuiTurnState_Done);

    UiBlockData visible;
    UiBlockData hidden;
    foreach (block; built.blocks) {
        assert(block.id != "missing", "an orphan response has no standalone replay block");
        if (block.id == "c1")
            visible = block;
        else if (block.id == "c2")
            hidden = block;
    }
    assert(visible.id == "c1" && visible.status == TuiBlockStatus_Ok
            && visible.meta == "visible result" && visible.batchId == "1#0"
            && visible.durationMs == 42 && visible.flags == kToolBlockFlags);
    assert(visible.body == `path="a.d"`);
    assert(hidden.id == "c2" && hidden.status == TuiBlockStatus_Failed
            && hidden.meta == "hidden result" && (hidden.flags & TuiBlockFlag_Hidden) != 0);
}

@("typed replay gives vision blocks snapshot-wide unique ids and query batch conventions")
unittest {
    Chat chat;
    chat.addUserQuery("first");
    chat.add(VisionMessage("one", "image-one"));
    chat.addUserQuery("second");
    chat.add(VisionMessage("two", "image-two"));
    chat.add(VisionMessage("three", "image-three"));

    auto built = buildTypedTurns(chat.getMessages(), ToolFlags.init);
    assert(built.blocks.length == 5);
    assert(built.blocks[1].id == "vision#1" && built.blocks[1].turnId == 1
            && built.blocks[1].batchId == "1#q" && built.blocks[1].meta == "user"
            && built.blocks[1].body == "one (with image)");
    assert(built.blocks[3].id == "vision#2" && built.blocks[3].turnId == 2
            && built.blocks[3].batchId == "2#q");
    assert(built.blocks[4].id == "vision#3" && built.blocks[4].turnId == 2
            && built.blocks[4].batchId == "2#q");
}

@("input history carries user queries in chat order and excludes hidden user entries")
unittest {
    import std.algorithm : map;
    import std.array : array;
    import llm.ui.types : UiInitHistory;

    Chat chat;
    chat.setSystemPrompt("system");
    chat.add(Message(Role.user, false, "hidden prefix", null));
    chat.addUserQuery("first");
    chat.add(Message(Role.user, false, "hidden nudge", null));
    chat.addUserQuery("second");

    auto history = UiInitHistory(chat.getUserQueries.map!(a => a.content).array);
    assert(history.queries == ["first", "second"]);
}
