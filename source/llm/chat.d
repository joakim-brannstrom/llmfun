/**
Turn-stamped chat history.

Every history entry carries a typed `turnId` (0 = no turn) mixed in via
`TurnIdMixin`. A turn is one user query plus everything produced while
answering it. The stamping policy lives in `Chat.add`: a user-query Message
opens a new turn (allocating from the per-Chat counter `nextTurnId_`), every
other insertion continues the current turn, and `setSystemPrompt` stamps 0
(the system prompt belongs to no turn).

Invariants:
- History is sorted by (turn_id, position); insertion, load
  reconstruction, and compression preserve it. setHistory is a raw
  replacement - the caller owns the ordering.
- Every non-system message added while a turn is active has turn_id > 0
  (temporary chats may stay turn 0).
- Tool traffic is balanced: every ToolResponse.toolCallId matches a kept
  ToolMessage call and every kept tool call has its ToolResponse. The agent
  loop keeps pairs strictly adjacent; compression must not split a pair,
  and repairToolBalance erases any violation to a plain Message (load()
  heals files written by a pre-fix compression).
- currentTurnId_ <= nextTurnId_ always; the per-session counter never
  decreases.
- TurnIDs are strictly increasing across user queries and never re-used
  within a session across process lifetimes; cross-session identity is the
  composite (session_id, turn_id).

TurnID lifecycle: allocate (add/beginNewTurn), stamp (add), persist
(toSaveJson writes save_data["turn_id"]; the session header next_turn_id
holds the counter high-water mark), load (fromJson/fromUser extract the
stamp; reconstructTurnIds heals legacy and partially stamped files), clear
(resets the current turn, never the counter), compress (the merged summary
carries the summarized slice's turnEnd; kept X/Y messages keep their
stamps). The Facts/Trace projections getDialogueHistory/getReasoningTrace
expose the dialogue and reasoning views; the indexers reuse the same classifiers.
 */
module llm.chat;

import core.time : Duration;
import logger = std.logger;
import std.algorithm : filter, map, sum, min, canFind, startsWith;
import std.array : array, replace, appender;
import std.conv : to, text;
import std.datetime : dur;
import std.exception : collectException;
import std.json : JSONValue, JSONOptions, parseJSON, JSONType;
import std.range : enumerate, isOutputRange, empty;
import std.sumtype : SumType, has, match;
import std.typecons : Tuple, tuple;
import std.utf : byUTF, toUTF8, validate, UTFException;

import llm.common.config : ApproxTokenSize, ApproxImageTokens;
import llm.utility : getValue, summarizeToolCalls, summarizeToolResponse;

struct Chat {
    alias MessageT = SumType!(Message, ToolMessage, ToolResponse, VisionMessage);

    private {
        MessageT[] history;
        size_t prevIndex;
        long nextTurnId_; // counter high-water mark; persisted as session header next_turn_id
        long currentTurnId_; // turn stamped on insertion (0 = no active turn)
    }

    // Allocates the next TurnID. Per-instance state only: each Chat is owned
    // by one thread and each session is one file with one Chat, so no
    // static/shared/atomic synchronization is needed. Internal: external
    // turn starts go through beginNewTurn()/add().
    private long allocateTurnId() @safe pure nothrow @nogc {
        return ++nextTurnId_;
    }

    // Explicitly opens a new turn for non-Message turn starts (e.g. vision chats).
    long beginNewTurn() @safe pure nothrow @nogc {
        currentTurnId_ = allocateTurnId();
        return currentTurnId_;
    }

    long currentTurnId() @safe pure nothrow const @nogc {
        return currentTurnId_;
    }

    long nextTurnId() @safe pure nothrow const @nogc {
        return nextTurnId_;
    }

    void setSystemPrompt(string x) {
        auto m = Message(Role.system, userQuery: false, content: x, thinking: null);
        m.turnId = 0; // the system prompt belongs to no turn
        if (history.empty)
            history ~= MessageT(m);
        else
            history[0] = m;
    }

    void clear() @safe pure nothrow @nogc {
        currentTurnId_ = 0; // no-reuse: the next user query gets a strictly larger ID
        if (history.empty)
            return;
        history = history[0 .. 1];
        prevIndex = 1;
    }

    // A user query always opens a new turn; call sites cannot violate it.
    void add(Message m) @safe pure nothrow {
        if (m.isUserQuery) {
            currentTurnId_ = allocateTurnId();
        }
        m.turnId = currentTurnId_;
        history ~= MessageT(m);
    }

    void add(ToolMessage m) @safe pure nothrow {
        m.turnId = currentTurnId_;
        history ~= MessageT(m);
    }

    void add(ToolResponse m) @safe pure nothrow {
        m.turnId = currentTurnId_;
        history ~= MessageT(m);
    }

    void add(VisionMessage m) @safe pure nothrow {
        m.turnId = currentTurnId_;
        history ~= MessageT(m);
    }

    /// Adds a user query as a Message: opens a new turn.
    void addUserQuery(string query) @safe nothrow {
        add(Message(Role.user, userQuery: true, content: query, thinking: null));
    }

    void resetResponseIndex() @safe nothrow {
        prevIndex = history.length;
    }

    MessageT[] lastResponse() @safe nothrow {
        if (history.empty)
            return null;
        return history[history.length - 1 .. $];
    }

    MessageT[] lastResponses() @safe nothrow {
        // nothing has happend in the history
        if (history.length <= 1 || prevIndex == history.length)
            return null;
        // after a compression
        if (prevIndex >= history.length)
            prevIndex = 1;
        return history[prevIndex .. $];
    }

    MessageT[] getMessages() @safe nothrow {
        return history;
    }

    Message[] getUserQueries() @safe nothrow {
        auto app = appender!(Message[])();

        foreach (msg; history) {
            msg.match!((Message m) {
                if (m.role == Role.user && m.isUserQuery) {
                    app.put(m);
                }
            }, (_) {});
        }
        return app[];
    }

    // Facts projection: the live history's dialogue entries in canonical
    // order. Delegates to the pure, Chat-free classifier dialogueOf, which
    // the dialogue indexer reuses on a checkpoint's evicted slices once
    // setHistory has replaced the live history.
    MessageT[] getDialogueHistory() @safe nothrow const {
        return dialogueOf(history);
    }

    // Trace projection: the live history's reasoning entries in canonical
    // order. Delegates to the Chat-free classifier traceOf, which the
    // reasoning indexer reuses on a checkpoint's evicted slices once
    // setHistory has replaced the live history.
    MessageT[] getReasoningTrace() @safe nothrow const {
        return traceOf(history);
    }

    long approxContextSize() @safe nothrow {
        return history.map!(a => approxMessageSize(a)).sum;
    }

    // Raw history replacement - compression's only path to rewrite history.
    // Contract: the caller must pass an array sorted by (turn_id, position)
    // and must not reorder inside a turn; setHistory neither sorts nor stamps.
    // compress() satisfies this: its merged summary carries the summarized
    // slice's turnEnd and sits before the kept X/Y tail whose ids are
    // >= turnEnd, and it leaves the replacement tool-balanced (orphan tool
    // traffic is erased to plain Messages before the call). prevIndex is
    // left untouched; after a shrink lastResponses() re-anchors it to 1 when
    // it exceeds the new length.
    void setHistory(MessageT[] x) @safe nothrow {
        history = x;
    }

    void load(JSONValue json) @trusted nothrow {
        try {
            if (history.empty) {
                setSystemPrompt(null);
            }

            const startLen = history.length;
            foreach (entry; json["messages"].array) {
                const role = entry["role"].str.to!Role;

                final switch (role) {
                case Role.system:
                    break;
                case Role.assistant:
                    if ("tool_calls" in entry) {
                        ToolMessage m;
                        m.fromJson(entry);
                        history ~= MessageT(m);
                    } else {
                        Message m;
                        m.fromJson(entry);
                        history ~= MessageT(m);
                    }
                    break;
                case Role.tool: {
                        ToolResponse m;
                        m.fromJson(entry);
                        history ~= MessageT(m);
                    }
                    break;
                case Role.user:
                    history ~= fromUser(entry);
                    break;
                }
            }
            reconstructTurnIds(history[startLen .. $], getValue!long(json,
                    (v) => v["next_turn_id"].integer, 0L));

            logger.tracef("Loaded previous chat history. Size %s->%s", startLen, history.length);
            // Heals tool traffic left unbalanced by a pre-fix compression
            // (an orphan ToolResponse, or a ToolMessage whose response was
            // summarized away): the model APIs reject such requests, so the
            // first request of a resumed session would otherwise fail.
            // Idempotent and a no-op on balanced history.
            if (auto n = repairToolBalance()) {
                logger.warningf("Repaired %s unbalanced tool message(s) in loaded history", n);
            }

            logger.tracef("Loaded previous chat history. Size %s->%s", startLen, history.length);
        } catch (Exception e) {
            logger.trace(e).collectException;
            logger.trace(e.msg).collectException;
        }
    }

    /// Replaces invalid UTF-8 sequences in all messages with U+FFFD (Unicode
    /// replacement character). Never discards a message; valid content is left
    /// untouched (no copy).
    /// JSONValue fields (metadata, saveData, toolCalls) are intentionally NOT
    /// sanitized here; they are covered by body-level sanitization when the
    /// history is serialized for a request.
    /// Returns: number of messages that were modified.
    size_t sanitizeHistory() @safe {
        size_t modified;
        foreach (ref msg; history) {
            bool changed = false;
            msg.match!((ref Message a) {
                changed = sanitizeField(a.content);
                if (sanitizeField(a.thinking))
                    changed = true;
            }, (ref ToolMessage a) { changed = sanitizeField(a.thinking); }, (ref ToolResponse a) {
                changed = sanitizeField(a.content);
                if (sanitizeField(a.toolCallId))
                    changed = true;
                if (sanitizeField(a.toolName))
                    changed = true;
            }, (ref VisionMessage a) {
                changed = sanitizeField(a.content);
                if (sanitizeField(a.imageDataUrl))
                    changed = true;
            });
            if (changed)
                modified++;
        }
        return modified;
    }

    /// Erases tool traffic in the live history that no longer balances:
    /// a ToolResponse whose call id appears in no kept ToolMessage (orphan
    /// response) and a ToolMessage carrying a call id with no kept
    /// ToolResponse (dangling call) are replaced in place by plain Messages.
    /// Returns: number of messages replaced (0 = already balanced).
    /// See repairToolBalance for the erasure semantics.
    size_t repairToolBalance() {
        return llm.chat.repairToolBalance(history).length;
    }

    // Reconstruction for loaded entries: seed the counter from the header
    // high-water mark, then fill missing stamps in file order. Entries that
    // already carry a turn_id are never re-stamped.
    private void reconstructTurnIds(MessageT[] entries, long headerNextTurnId) @safe nothrow {
        long maxStamped = 0;
        foreach (entry; entries) {
            const id = turnIdOf(entry);
            if (id > maxStamped)
                maxStamped = id;
        }

        // Prefix allocation: the stored value is the last allocated ID, not
        // the next (no +1). The max with the current value keeps the counter
        // non-decreasing.
        if (headerNextTurnId > nextTurnId_)
            nextTurnId_ = headerNextTurnId;
        if (maxStamped > nextTurnId_)
            nextTurnId_ = maxStamped;

        if (entries.length == 0) {
            // load() is expected to run on a cleared chat (activateSession
            // clears first), so a messages-less file legitimately resets the
            // current turn.
            currentTurnId_ = 0;
            return;
        }

        if (maxStamped > 0) {
            // Mixed file: a gap inherits the previous entry's ID. An unstamped
            // prefix takes the file's first stamped ID, so the walk stays
            // monotonic and no counter ID is burned. This shape is live
            // today: /compact persists an unstamped merged summary before the
            // stamped X/Y tail (summary_agent newHistory) and the next commit
            // writes it back.
            long firstStamped = 0;
            foreach (entry; entries) {
                const id = turnIdOf(entry);
                if (id != 0) {
                    firstStamped = id;
                    break;
                }
            }

            long prevId = 0;
            foreach (ref entry; entries) {
                const id = turnIdOf(entry);
                if (id != 0) {
                    prevId = id;
                } else if (prevId != 0) {
                    stampEntry(entry, prevId);
                } else {
                    // maxStamped > 0 guarantees firstStamped != 0.
                    prevId = firstStamped;
                    stampEntry(entry, prevId);
                }
            }
        } else {
            // Pure legacy file: a user query opens a new turn; everything
            // after it continues that turn until the next query. Messages
            // before the first query stay 0.
            long current = 0;
            foreach (ref entry; entries) {
                if (isUserQueryEntry(entry))
                    current = allocateTurnId();
                stampEntry(entry, current);
            }
        }

        long maxId = 0;
        foreach (entry; entries) {
            const id = turnIdOf(entry);
            if (id > maxId)
                maxId = id;
        }
        currentTurnId_ = maxId;
    }

    JSONValue toJson() @safe {
        JSONValue root;
        root["messages"] = history.map!(a => a.match!((a) => a.toJson)).array;
        return root;
    }

    JSONValue toSaveJson() @safe {
        JSONValue root;
        root["messages"] = history.map!(a => a.match!((a) => a.toSaveJson)).array;
        return root;
    }

    size_t length() @safe pure nothrow const @nogc {
        return history.length;
    }

    string toString() @safe const {
        auto buf = appender!string;
        toString(buf);
        return buf.data;
    }

    void toString(Writer)(ref Writer w) const if (isOutputRange!(Writer, char)) {
        import std.format : formattedWrite;
        import std.range : put;

        put(w, "Chat(");
        foreach (a; history) {
            a.match!((Message a) => formattedWrite(w, `[%s, "%s"]`, a.role,
                    a.content), (ToolMessage a) => formattedWrite(w, `[%s, "%s"]`, a.role,
                    a.toolCalls.toString(JSONOptions.doNotEscapeSlashes)),
                    (ToolResponse a) => formattedWrite(w, `[%s, \"%s\", id:%s, name:%s]`,
                        a.role, a.content, a.toolCallId, a.toolName),
                    (VisionMessage a) => formattedWrite(w, `[%s, "%s", image]`, "user", a.content));
        }
        put(w, ")");
    }
}

/// Returns: the approximate tokens a message consist of including the thinking part.
long approxMessageSize(T)(T msg) @safe nothrow {
    try {
        // dfmt off
        return msg.match!(
        (Message a) {
            return (a.content.length + a.thinking.length) / ApproxTokenSize;
        }, (ToolMessage a) {
            return (a.toolCalls.toString(JSONOptions.doNotEscapeSlashes).length + a.thinking.length) / ApproxTokenSize;
        }, (ToolResponse a) {
            return a.content.length / ApproxTokenSize;
        }, (VisionMessage a) {
            // the vision encoder emits a bounded token count per image
            return a.content.length / ApproxTokenSize + ApproxImageTokens;
        });
        // dfmt on
    } catch (Exception e) {
    }
    return 0;
}

// Typed TurnID on every message type: 0 = unstamped (system prompt, temporary
// chat padding). In memory the field is the single source of truth; on disk it
// is persisted inside save_data["turn_id"].
mixin template TurnIdMixin() {
    long turnId = 0;
}

// Reads a message's typed TurnID field. 0 = no turn. Pure field read, no JSON.
long turnIdOf(Chat.MessageT msg) @safe pure nothrow @nogc {
    return msg.match!((Message m) => m.turnId, (ToolMessage m) => m.turnId,
            (ToolResponse m) => m.turnId, (VisionMessage m) => m.turnId);
}

// (min, max) TurnID over a slice. The dialogue indexer uses this directly as
// chunk metadata {turn_start, turn_end}. An empty slice yields (0, 0).
// Unstamped entries (turnId == 0) participate in the range: a slice containing
// any of them yields turnStart == 0. Consumers must filter turnId != 0 or
// treat 0 as "before the first stamped turn".
Tuple!(long, "turnStart", long, "turnEnd") turnRangeOf(const(Chat.MessageT)[] msgs) @safe pure nothrow @nogc {
    if (msgs.length == 0)
        return tuple!("turnStart", "turnEnd")(0L, 0L);
    long lo = long.max;
    long hi = long.min;
    foreach (m; msgs) {
        const id = turnIdOf(m);
        if (id < lo)
            lo = id;
        if (id > hi)
            hi = id;
    }
    return tuple!("turnStart", "turnEnd")(lo, hi);
}

// Facts classifier (pure, Chat-free): dialogue entries in canonical order -
// user queries (user role with isUserQuery), assistant final text Messages
// (non-empty content), and ToolMessages carrying taskDoneAnswer
// (isFinalAnswer). Harness control traffic (userQuery:false nudges) is
// excluded. VisionMessage is not classified and appears in neither
// projection. Entries are returned whole, keeping their typed TurnIDs.
//
// A merged compression summary (an assistant Message with non-empty content)
// classifies as dialogue here - excluding such entries (and turnId == 0
// legacy entries) is the job of the dialogue indexer, NOT this predicate; do
// not "fix" it by adding a summary-marker check here.
Chat.MessageT[] dialogueOf(const(Chat.MessageT)[] msgs) @safe nothrow pure {
    static bool isDialogue(Chat.MessageT msg) @safe nothrow pure {
        return msg.match!((Message m) {
            return (m.role == Role.user && m.isUserQuery)
                || (m.role == Role.assistant && !m.content.empty);
        }, (ToolMessage m) { return m.isFinalAnswer(); }, (_) { return false; });
    }

    Chat.MessageT[] result;
    foreach (a; msgs.filter!(a => isDialogue(a))) {
        result ~= a;
    }
    return result;
}

// Trace classifier (pure, Chat-free): reasoning entries in canonical order -
// non-final ToolMessages (tool calls), every ToolResponse (tool outputs), and
// all thinking strings (Message.thinking).
Chat.MessageT[] traceOf(const(Chat.MessageT)[] msgs) @safe nothrow {
    Chat.MessageT[] result;
    foreach (msg; msgs) {
        const bool isTrace = msg.match!((Message m) {
            if (m.role == Role.user && !m.isUserQuery)
                return false; // harness control traffic
            return !m.thinking.empty;
        }, (ToolMessage m) { return !m.isFinalAnswer(); }, (ToolResponse m) {
            return true;
        }, (_) { return false; });
        if (isTrace)
            result ~= msg;
    }
    return result;
}

// Writes the typed field onto the message. Plain field store; cannot fail.
private void stampEntry(ref Chat.MessageT entry, long id) @safe nothrow {
    entry.match!((ref Message m) => m.turnId = id,
            (ref ToolMessage m) => m.turnId = id, (ref ToolResponse m) => m.turnId = id,
            (ref VisionMessage m) => m.turnId = id);
}

bool isUserQuerySaveData(const JSONValue saveData) @safe pure nothrow {
    if (saveData.type != JSONType.object)
        return false;
    try {
        if (auto e = "user" in saveData) {
            return e !is null && e.type == JSONType.true_;
        }
    } catch (Exception e) {
    }
    return false;
}

// Turn-boundary use of the same test: a legacy {"user": false} entry must
// not open a spurious turn on load.
private bool isUserQueryEntry(const Chat.MessageT entry) @safe nothrow {
    bool result = false;
    entry.match!((Message m) { result = m.isUserQuery; }, (_) {});
    return result;
}

// Reads save_data["turn_id"] into the typed field. 0 when absent/corrupt.
private long turnIdFromSaveData(JSONValue saveData) @trusted {
    return getValue!long(saveData, (v) => v["turn_id"].integer, 0L);
}

// Rebuilds saveData as a fresh object carrying turn_id: the in-memory
// saveData AA is never mutated (JSONValue copies share the underlying AA, so
// the object is copied entry by entry). Non-object saveData is returned
// as-is and never hosts turn_id (never produced today).
private JSONValue saveDataWithTurnId(JSONValue saveData, long turnId) @trusted {
    if (saveData.type != JSONType.object && saveData.type != JSONType.null_) {
        return saveData;
    }
    JSONValue outData;
    if (saveData.type == JSONType.object) {
        foreach (key, val; saveData.object) {
            outData[key] = val;
        }
    }
    if (turnId != 0) {
        outData["turn_id"] = turnId;
    }
    return outData;
}

// In-memory processing time: a measured duration, or "no processing time was
// measured" (legacy, unmeasured, or explicitly removed).
struct NoProcessingTime {
}

alias MessageTime = SumType!(Duration, NoProcessingTime);

private JSONValue remove(JSONValue data, string key) @trusted {
    if (data.type != JSONType.object || (key !in data))
        return data;
    JSONValue outData;
    foreach (k, val; data.object) {
        if (k != key) {
            outData[k] = val;
        }
    }
    return outData;
}

struct VisionMessage {
    mixin TurnIdMixin;
    string content;
    string imageDataUrl;
    JSONValue metadata;

    this(string content, string imageDataUrl, JSONValue metadata = JSONValue.init) @safe nothrow {
        this.content = content;
        this.imageDataUrl = imageDataUrl;
        this.metadata = metadata;
    }

    JSONValue toJson() @safe {
        auto contentArr = [
            JSONValue(["type": JSONValue("text"), "text": JSONValue(content)]),
            JSONValue([
                "type": JSONValue("image_url"),
                "image_url": JSONValue.emptyObject
            ])
        ];
        contentArr[1]["image_url"] = JSONValue(["url": JSONValue(imageDataUrl)]);

        auto root = JSONValue();
        root["role"] = JSONValue("user");
        root["content"] = contentArr;

        return root;
    }

    JSONValue toSaveJson() @safe {
        auto j = toJson();
        if (metadata != JSONValue.init) {
            j["metadata"] = metadata;
        }
        if (turnId != 0) {
            JSONValue sd;
            sd["turn_id"] = turnId;
            j["save_data"] = sd;
        }
        return j;
    }

    void fromJson(JSONValue entry) @trusted nothrow {
        try {
            string text;
            string imageDataUrl;
            foreach (item; entry["content"].array) {
                if (item["type"].str == "text") {
                    text = item["text"].str;
                } else if (item["type"].str == "image_url") {
                    if (item["image_url"].type == JSONType.object) {
                        imageDataUrl = item["image_url"]["url"].str;
                    } else {
                        imageDataUrl = item["image_url"].str;
                    }
                }
            }

            if (auto s = "save_data" in entry) {
                this.turnId = turnIdFromSaveData(*s);
            }
        } catch (Exception e) {
            logger.trace(e.msg).collectException;
        }
    }

    string toString() @safe const {
        string imgPreview;
        if (imageDataUrl.length > 60) {
            imgPreview = "[" ~ imageDataUrl[0 .. 57] ~ "...]";
        } else {
            imgPreview = "[" ~ imageDataUrl ~ "]";
        }
        return i"VisionMessage(content:$(content) image:$(imgPreview))".text;
    }
}

mixin template SaveDataProcessTime() {
    // Processing time in milliseconds, stored under save_data["processMs"].
    // NoProcessingTime when the key is absent, saveData is not an object, or the
    // value is not a number. An explicit 0 stays Duration(0).
    MessageTime processTime() @safe const {
        if (saveData.type != JSONType.object) {
            return MessageTime(NoProcessingTime());
        }
        auto v = "processMs" in saveData;
        if (v is null) {
            return MessageTime(NoProcessingTime());
        }
        try {
            long ms = v.integer; // throws for non-numeric JSON
            return MessageTime(ms.dur!"msecs");
        } catch (Exception e) {
            logger.trace(e.msg).collectException;
        }
        return MessageTime(NoProcessingTime());
    }

    // Sets the processing time. Duration stores its milliseconds under the key
    // (initializing saveData if it is not an object); NoProcessingTime removes the
    // key when present so unmeasured messages keep the minimal file shape.
    void setProcessTime(MessageTime t) @safe {
        t.match!((Duration d) {
            if (saveData.type != JSONType.object) {
                saveData = JSONValue();
            }
            saveData["processMs"] = d.total!"msecs";
        }, (NoProcessingTime nt) { saveData = saveData.remove("processMs"); });
    }

}

struct Message {
@safe:
    mixin TurnIdMixin;
    Role role;
    string content;
    string thinking;
    JSONValue metadata; // for external tools only
    JSONValue saveData; // for llmfun internal use

    this(Role role, bool userQuery, string content, string thinking,
            JSONValue metaData = JSONValue.init, JSONValue saveData = JSONValue.init) @safe nothrow {
        this.role = role;
        this.content = content;
        this.thinking = thinking;
        this.metadata = metaData;
        this.saveData = saveData;

        try {
            if (userQuery) {
                this.saveData["user"] = true;
            }
        } catch (Exception e) {
        }
    }

    mixin SaveDataProcessTime;

    size_t length() @safe const nothrow {
        return content.length;
    }

    string toString() @safe const {
        return i"Message(role:$(role) user:$(isUserQuery) content:$(content) thinking:$(
                thinking[0 .. min(thinking.length, 80)]) saveData:$(saveData))".text;
    }

    bool isUserQuery() @safe pure const nothrow {
        return isUserQuerySaveData(saveData);
    }

    // toJson - REST API: does NOT include thinking (no change needed)
    JSONValue toJson() @safe {
        auto j = JSONValue(["role": role.to!string, "content": content]);
        if (!thinking.empty)
            j["reasoning_content"] = thinking;
        return j;
    }

    JSONValue toSaveJson() @safe {
        auto j = toJson();
        if (metadata != JSONValue.init) {
            j["metadata"] = metadata;
        }
        if (saveData != JSONValue.init || turnId != 0) {
            j["save_data"] = saveDataWithTurnId(saveData, turnId);
        }
        return j;
    }

    void fromJson(JSONValue j) @trusted nothrow {
        this.thinking = null;
        try {
            this.role = j["role"].str.to!Role;
            this.content = j["content"].str;
            if (auto r = "reasoning_content" in j) {
                this.thinking = r.str;
            }
            if (auto m = "metadata" in j) {
                this.metadata = *m;
            }
            if (auto s = "save_data" in j) {
                this.saveData = *s;
                this.turnId = turnIdFromSaveData(this.saveData);
            }
        } catch (Exception e) {
            logger.trace(e.msg).collectException;
        }
    }
}

// Convert a JSON object to VisionMessage or Message
Chat.MessageT fromUser(JSONValue entry) {
    Chat.MessageT rval;
    if (entry["content"].type == JSONType.array) {
        // Multi-modal content (VisionMessage)
        string text;
        string imageDataUrl;
        foreach (item; entry["content"].array) {
            if (item["type"].str == "text") {
                text = item["text"].str;
            } else if (item["type"].str == "image_url") {
                if (item["image_url"].type == JSONType.object) {
                    imageDataUrl = item["image_url"]["url"].str;
                } else {
                    imageDataUrl = item["image_url"].str;
                }
            }
        }
        if (imageDataUrl) {
            auto metadata = getValue(entry, (v) => v["metadata"], JSONValue.init);
            auto saveData = getValue(entry, (v) => v["save_data"], JSONValue.init);
            auto vm = VisionMessage(text, imageDataUrl, metadata);
            vm.turnId = turnIdFromSaveData(saveData); // load() routes all user entries here
            rval = vm;
        } else {
            string thinking = getValue(entry, (v) => v["reasoning_content"].str, null);
            auto metadata = getValue(entry, (v) => v["metadata"], JSONValue.init);
            auto saveData = getValue(entry, (v) => v["save_data"], JSONValue.init);
            auto m = Message(Role.user, userQuery: false, content: text,
                    thinking: thinking, metaData: metadata, saveData: saveData);
            m.turnId = turnIdFromSaveData(saveData);
            rval = m;
        }
    } else {
        Message m;
        m.fromJson(entry);
        rval = m;
    }
    return rval;
}

struct ToolMessage {
@safe:
    mixin TurnIdMixin;
    Role role;
    string thinking;
    JSONValue toolCalls;
    JSONValue metadata; // for external tools only
    JSONValue saveData; // for llmfun internal use

    this(string thinking, JSONValue toolCalls, JSONValue metadata = JSONValue.init,
            JSONValue saveData = JSONValue.init) @safe nothrow {
        this.thinking = thinking;
        this.role = Role.assistant;
        this.toolCalls = toolCalls;
        this.metadata = metadata;
        this.saveData = saveData;
    }

    mixin SaveDataProcessTime;

    size_t length() @safe const {
        return toolCalls.toString(JSONOptions.doNotEscapeSlashes).length;
    }

    string toString() @safe const {
        return i"Message(role:$(role) toolCalls:$(
                toolCalls.toString(JSONOptions.doNotEscapeSlashes)) saveData:$(
                saveData.toString(JSONOptions.doNotEscapeSlashes)))".text;
    }

    JSONValue toJson() @safe {
        return JSONValue([
            "role": JSONValue(role.to!string),
            // vLLM can reject null assistant content when replaying tool calls.
            "content": JSONValue(""),
            "tool_calls": toolCalls,
            "reasoning_content": JSONValue(thinking)
        ]);
    }

    JSONValue toSaveJson() @safe {
        auto j = toJson();
        if (metadata != JSONValue.init) {
            j["metadata"] = metadata;
        }
        if (saveData != JSONValue.init || turnId != 0) {
            j["save_data"] = saveDataWithTurnId(saveData, turnId);
        }
        return j;
    }

    void fromJson(JSONValue j) @trusted nothrow {
        try {
            this.role = j["role"].str.to!Role;
            this.toolCalls = j["tool_calls"];
            if (auto r = "reasoning_content" in j) {
                this.thinking = r.str;
            }
            if (auto m = "metadata" in j) {
                this.metadata = *m;
            }
            if (auto s = "save_data" in j) {
                this.saveData = *s;
                this.turnId = turnIdFromSaveData(this.saveData);
            }
        } catch (Exception e) {
            logger.trace(e.msg).collectException;
        }
    }

    /// Returns true if this ToolMessage represents a final answer.
    bool isFinalAnswer() const @safe pure nothrow {
        if (saveData.type != JSONType.object)
            return false;
        try {
            return ("taskDoneAnswer" in saveData) !is null;
        } catch (Exception e) {
        }
        return false;
    }

    /// Returns: the final answer text or empty string.
    string getFinalAnswer() const @safe {
        return getValue(saveData, (v) => v["taskDoneAnswer"].str, null);
    }

    /// Returns all tool call names and call IDs in this message
    Tuple!(string, "name", string, "callId")[] getFunctions() @system {
        if (toolCalls.type != JSONType.array)
            return [];
        auto arr = toolCalls.array;
        Tuple!(string, "name", string, "callId")[] result;
        result.length = arr.length;
        size_t idx = 0;
        foreach (call; arr) {
            auto name = "";
            auto callId = "";
            if ("function" in call && "name" in call["function"])
                name = call["function"]["name"].str;
            if ("id" in call)
                callId = call["id"].str;
            result[idx++] = tuple!("name", "callId")(name, callId);
        }
        return result;
    }

    /// Removes all tool calls matching the given name. Returns count removed.
    size_t removeTool(string toolName) @trusted {
        if (toolCalls.type != JSONType.array)
            return 0;

        const len = toolCalls.array.length;
        auto tools = toolCalls.array.filter!(a => getValue(a,
                (a) => a["function"]["name"].str, null) != toolName).array;
        toolCalls = JSONValue(tools);
        return len - tools.length;
    }

    /// Returns true if any tool call matches the given name.
    bool hasTool(string toolName) @trusted const {
        if (toolCalls.type != JSONType.array)
            return false;
        foreach (call; toolCalls.array
                .map!(a => getValue(a, (a) => a["function"]["name"].str, null))
                .filter!(a => a == toolName)) {
            return true;
        }
        return false;
    }
}

struct ToolResponse {
@safe:
    mixin TurnIdMixin;
    Role role;
    string content;
    string toolCallId;
    string toolName;
    JSONValue metadata; // for external tools only
    JSONValue saveData; // for llmfun internal use

    this(string content, string toolCallId, string toolName, bool success,
            JSONValue metadata = JSONValue.init, JSONValue saveData = JSONValue.init) @safe nothrow {
        this.role = Role.tool;
        this.content = content;
        this.toolCallId = toolCallId;
        this.toolName = toolName;
        this.metadata = metadata;
        this.saveData = saveData;
        try {
            this.saveData["success"] = success;
        } catch (Exception e) {
            try {
                logger.tracef("ToolResponse: failed to store success in saveData: %s", e.msg);
            } catch (Exception) {
            }
        }
    }

    mixin SaveDataProcessTime;

    size_t length() @safe const nothrow {
        return content.length;
    }

    string toString() @safe const {
        return i"Message(role:$(role) toolName:$(toolName) content:$(content))".text;
    }

    /// if the tool succeeded or not.
    bool success() @safe {
        return getValue(saveData, (v) => v["success"].boolean, false);
    }

    JSONValue toJson() @safe {
        return JSONValue([
            "role": role.to!string,
            "content": content,
            "tool_call_id": toolCallId,
            "name": toolName
        ]);
    }

    JSONValue toSaveJson() @safe {
        auto j = toJson();
        if (metadata != JSONValue.init) {
            j["metadata"] = metadata;
        }
        if (saveData != JSONValue.init || turnId != 0) {
            j["save_data"] = saveDataWithTurnId(saveData, turnId);
        }
        return j;
    }

    void fromJson(JSONValue j) @trusted nothrow {
        try {
            this.role = j["role"].str.to!Role;
            this.content = j["content"].str;
            this.toolCallId = j["tool_call_id"].str;
            this.toolName = j["name"].str;
            if (auto m = "metadata" in j) {
                this.metadata = *m;
            }
            if (auto s = "save_data" in j) {
                this.saveData = *s;
                this.turnId = turnIdFromSaveData(this.saveData);
            }
        } catch (Exception e) {
            logger.trace(e.msg).collectException;
        }
    }

    /// Returns tool name and call ID as a Tuple
    Tuple!(string, "name", string, "callId") getFunction() @safe const {
        return tuple!("name", "callId")(toolName, toolCallId);
    }
}

enum Role {
    user,
    assistant,
    system,
    tool
}

private:

/// Replaces invalid UTF-8 sequences in s with U+FFFD (in place).
/// Fast path: if s is already valid UTF-8 it is left untouched (no copy).
/// Returns: true if s was modified.
bool sanitizeField(ref string s) @safe {
    if (s.empty)
        return false;
    try {
        validate(s); // O(n) scan; throws UTFException on the first bad byte
        return false;
    } catch (UTFException) {
        // byUTF!char on char[] is a byte pass-through (no validation);
        // decoding to dchar replaces invalid sequences with U+FFFD.
        s = s.byUTF!dchar.toUTF8;
        return true;
    }
}

size_t[Role] RoleLength;

shared static this() {
    import std.traits : EnumMembers;

    {
        size_t[Role] tmp;
        foreach (a; [EnumMembers!Role]) {
            tmp[a] = a.to!string.length;
        }
        RoleLength = tmp;
    }
}

// Text-payload caps for erasure Messages (see repairToolBalance): long
// enough to keep the tool traffic's meaning, short enough that the erased
// history stays light.
private enum {
    ErasureCallLength = 200,
    ErasureResponseLength = 4096
}

/// Erases tool traffic in the history that no longer balances: a
/// ToolResponse whose toolCallId matches no kept ToolMessage call (orphan
/// response) and a ToolMessage with a call id that has no kept ToolResponse
/// (dangling call) are replaced in place by plain Messages carrying the
/// payload in text form. Model APIs reject histories with unpaired tool
/// traffic, so this is the last line of defence: compress() applies it
/// before setHistory, load() with it heals session files written by a
/// pre-fix compression. The fixpoint loop covers partially paired multi-call
/// ToolMessages (erasing the call also orphans the still-paired responses).
/// Returns: the erased originals in order (empty = history was balanced).
public Chat.MessageT[] repairToolBalance(ref Chat.MessageT[] history) {
    import std.string : join;

    Chat.MessageT[] replaced;
    while (true) {
        bool[string] hasCall;
        bool[string] hasResponse;
        foreach (msg; history) {
            msg.match!((Message m) {}, (ToolMessage m) {
                foreach (f; m.getFunctions()) {
                    if (!f.callId.empty)
                        hasCall[f.callId] = true;
                }
            }, (ToolResponse m) {
                if (!m.toolCallId.empty)
                    hasResponse[m.toolCallId] = true;
            }, (VisionMessage m) {});
        }

        bool found;
        foreach (i, ref msg; history) {
            msg.match!((Message m) {}, (ToolMessage m) {
                bool dangling;
                foreach (f; m.getFunctions()) {
                    if (!f.callId.empty && !(f.callId in hasResponse))
                        dangling = true;
                }
                if (dangling) {
                    replaced ~= msg;
                    msg = toolErasureFor(msg, Role.assistant,
                        "[tool call without a response after context compression: " ~ summarizeToolCalls(m.toolCalls,
                        ErasureCallLength).join("\n") ~ "]");
                    found = true;
                }
            }, (ToolResponse m) {
                if (!m.toolCallId.empty && !(m.toolCallId in hasCall)) {
                    replaced ~= msg;
                    msg = toolErasureFor(msg, Role.user,
                        "[orphan tool response after context compression: " ~ summarizeToolResponse(m,
                        ErasureResponseLength) ~ "]");
                    found = true;
                }
            }, (VisionMessage m) {});
        }
        if (!found)
            break;
    }
    return replaced;
}

// Builds the plain Message replacement for an erased tool message: text
// payload in content, the original's turnId (keeps the (turn_id, position)
// ordering) and a fresh copy of saveData (a JSONValue copy would alias the
// caller's AA, and the caller keeps its own copy for the checkpoint).
private Chat.MessageT toolErasureFor(Chat.MessageT original, Role role, string content) {
    JSONValue saveData;
    original.match!((Message m) { saveData = m.saveData; }, (ToolMessage m) {
        saveData = m.saveData;
    }, (ToolResponse m) { saveData = m.saveData; }, (VisionMessage m) {
        saveData = JSONValue.init;
    });
    if (saveData.type == JSONType.object) {
        JSONValue fresh;
        foreach (key, val; saveData.object) {
            fresh[key] = val;
        }
        saveData = fresh;
    }
    auto replacement = Message(role, userQuery: false, content: content,
            thinking: null, saveData: saveData);
    replacement.turnId = turnIdOf(original);
    return Chat.MessageT(replacement);
}

@("TurnIDs are unique and strictly increasing within one Chat")
unittest {
    auto chat = Chat();
    assert(chat.currentTurnId() == 0);
    assert(chat.nextTurnId() == 0);

    long prev = chat.allocateTurnId();
    assert(prev == 1);
    foreach (i; 0 .. 10) {
        const id = chat.allocateTurnId();
        assert(id == prev + 1);
        prev = id;
    }
    assert(chat.nextTurnId() == 11);
}

@("beginNewTurn allocates a fresh ID and opens the turn")
unittest {
    auto chat = Chat();
    assert(chat.beginNewTurn() == 1);
    assert(chat.currentTurnId() == 1);
    assert(chat.nextTurnId() == 1);
    // Pin the prefix-allocation semantics: the counter is prefix-allocated
    // (++nextTurnId_), so nextTurnId() equals currentTurnId() right after an
    // allocation and the next allocation is strictly greater. Load seeds
    // from max(header, max stamp) with no +1.
    assert(chat.nextTurnId() == chat.currentTurnId());
    assert(chat.beginNewTurn() == 2);
    assert(chat.currentTurnId() == 2);
    assert(chat.nextTurnId() == 2);
}

@("clear() resets currentTurnId_ to 0 but never moves nextTurnId_")
unittest {
    auto chat = Chat();
    chat.setSystemPrompt("system");
    chat.beginNewTurn();
    assert(chat.currentTurnId() == 1);

    chat.clear();
    assert(chat.currentTurnId() == 0);
    assert(chat.nextTurnId() == 1); // untouched: the no-reuse guarantee

    // The next turn gets a strictly larger ID than everything ever used.
    assert(chat.beginNewTurn() == 2);
}

@("two Chat instances run independent counter sequences")
unittest {
    auto a = Chat();
    auto b = Chat();
    assert(a.allocateTurnId() == 1);
    assert(a.allocateTurnId() == 2);
    assert(b.allocateTurnId() == 1); // overlap across chats is allowed
    assert(b.allocateTurnId() == 2);
    assert(a.allocateTurnId() == 3); // allocations in b never affect a
    assert(a.nextTurnId() == 3);
    assert(b.nextTurnId() == 2);
}

@("turnIdOf reads the typed field (0 = unstamped, no JSON involved)")
unittest {
    auto m = Message(Role.user, userQuery: true, content: "q", thinking: null);
    assert(turnIdOf(Chat.MessageT(m)) == 0); // default-constructed: unstamped
    m.turnId = 7;
    assert(turnIdOf(Chat.MessageT(m)) == 7);

    auto t = ToolMessage(null, JSONValue([JSONValue("call1")]));
    t.turnId = 3;
    assert(turnIdOf(Chat.MessageT(t)) == 3);

    auto r = ToolResponse("out", "call1", "tool", true);
    r.turnId = 4;
    assert(turnIdOf(Chat.MessageT(r)) == 4);

    auto v = VisionMessage("look", "data:image/png;base64,abc");
    v.turnId = 5;
    assert(turnIdOf(Chat.MessageT(v)) == 5);
}

@("approxMessageSize estimates a vision message from its text")
unittest {
    import std.array : replicate;
    import llm.common.config : ApproxImageTokens;

    auto hugePayload = "A".replicate(1_800_000); // a realistic base64 image body
    auto v = Chat.MessageT(VisionMessage("describe this screenshot", hugePayload));
    auto expected = "describe this screenshot".length / ApproxTokenSize + ApproxImageTokens;
    assert(approxMessageSize(v) == expected, i"the base64 body must not be counted as tokens".text);

    auto chat = Chat();
    chat.add(VisionMessage("describe this screenshot", hugePayload));
    assert(chat.approxContextSize == expected,
            "approxContextSize must not blow up on image payloads");
}

@("turnRangeOf returns (min, max) over a slice")
unittest {
    auto m1 = Message(Role.user, userQuery: true, content: "a", thinking: null);
    m1.turnId = 5;
    auto m2 = Message(Role.assistant, userQuery: false, content: "b", thinking: null);
    m2.turnId = 9;
    auto t = ToolMessage(null, JSONValue([JSONValue("call1")]));
    t.turnId = 2;

    Chat.MessageT[] slice = [
        Chat.MessageT(m1), Chat.MessageT(t), Chat.MessageT(m2)
    ];
    const range = turnRangeOf(slice);
    assert(range.turnStart == 2);
    assert(range.turnEnd == 9);

    Chat.MessageT[] none;
    const emptyRange = turnRangeOf(none);
    assert(emptyRange.turnStart == 0);
    assert(emptyRange.turnEnd == 0);
}

@("add() stamps turns per the stamping policy")
unittest {
    auto chat = Chat();
    chat.setSystemPrompt("sys");
    assert(turnIdOf(chat.getMessages[0]) == 0); // system prompt: no turn

    chat.addUserQuery("question one");
    const q1 = turnIdOf(chat.getMessages[1]);
    assert(q1 == 1);
    assert(chat.currentTurnId() == 1);

    // Everything produced while answering continues the current turn.
    chat.add(ToolMessage("thinking", JSONValue([JSONValue("call")])));
    chat.add(ToolResponse("output", "call-1", "tool", true));
    chat.add(VisionMessage("look", "data:image/png;base64,x"));
    chat.add(Message(Role.user, userQuery: false, content: "nudge", thinking: null));
    chat.add(Message(Role.assistant, userQuery: false, content: "answer", thinking: null));
    foreach (i; 1 .. 7) {
        assert(turnIdOf(chat.getMessages[i]) == q1);
    }

    // The next user query opens a new turn.
    chat.addUserQuery("question two");
    const q2 = turnIdOf(chat.getMessages[7]);
    assert(q2 == q1 + 1);
    assert(chat.currentTurnId() == q2);
    assert(chat.nextTurnId() == q2); // prefix counter: last allocated == current
}

@("clear() resets the current turn but never the counter")
unittest {
    auto chat = Chat();
    chat.addUserQuery("q");
    assert(chat.currentTurnId() == 1);

    chat.clear();
    assert(chat.currentTurnId() == 0);
    assert(chat.nextTurnId() == 1); // counter untouched

    chat.addUserQuery("q2");
    assert(chat.currentTurnId() == 2); // strictly larger: no reuse
}

@("toSaveJson/fromJson round-trip preserves turn_id in save_data")
unittest {
    auto m = Message(Role.user, userQuery: true, content: "q", thinking: null);
    m.turnId = 3;
    auto j = m.toSaveJson;
    assert(j["save_data"]["turn_id"].integer == 3);
    assert(("turn_id" in j) is null); // no new top-level keys
    Message m2;
    m2.fromJson(j);
    assert(m2.turnId == 3);

    auto tm = ToolMessage("think", JSONValue([JSONValue("call")]));
    tm.turnId = 5;
    auto tj = tm.toSaveJson;
    assert(tj["save_data"]["turn_id"].integer == 5);
    assert(("turn_id" in tj) is null);
    ToolMessage tm2;
    tm2.fromJson(tj);
    assert(tm2.turnId == 5);

    auto tr = ToolResponse("out", "call-1", "tool", true);
    tr.turnId = 7;
    auto rj = tr.toSaveJson;
    assert(rj["save_data"]["turn_id"].integer == 7);
    assert(("turn_id" in rj) is null);
    ToolResponse tr2;
    tr2.fromJson(rj);
    assert(tr2.turnId == 7);

    auto v = VisionMessage("look", "data:image/png;base64,abc");
    v.turnId = 9;
    auto vj = v.toSaveJson;
    assert(vj["save_data"]["turn_id"].integer == 9);
    assert(("turn_id" in vj) is null);
    VisionMessage v2;
    v2.fromJson(vj);
    assert(v2.turnId == 9);
}

@("the in-memory saveData AA is never mutated by toSaveJson")
unittest {
    auto m = Message(Role.user, userQuery: true, content: "q", thinking: null);
    assert(m.saveData.type == JSONType.object); // ctor stored save_data["user"]
    m.turnId = 4;

    const before = m.saveData.toString;
    auto j = m.toSaveJson;
    assert(j["save_data"]["turn_id"].integer == 4);
    assert(m.saveData.toString == before); // in-memory AA untouched
    assert(("turn_id" in m.saveData) is null);
}

@("unstamped message gains save_data with turn_id on save")
unittest {
    auto m = Message(Role.assistant, userQuery: false, content: "ans", thinking: null);
    m.turnId = 2;
    assert(m.saveData == JSONValue.init); // no saveData at all

    auto j = m.toSaveJson;
    assert(j["save_data"]["turn_id"].integer == 2);

    auto m2 = Message(Role.assistant, userQuery: false, content: "ans", thinking: null);
    m2.fromJson(j);
    assert(m2.turnId == 2);
}

@("processTime round-trips through save_data") unittest {
    auto m = Message(Role.assistant, userQuery: false, content: "hi", thinking: null);
    m.setProcessTime(MessageTime(1234.dur!"msecs"));
    auto loaded = Message();
    loaded.fromJson(m.toSaveJson());
    assert(loaded.processTime() == MessageTime(1234.dur!"msecs"));
    // explicit 0 round-trips as 0, NOT "absent"
    auto zero = Message(Role.assistant, userQuery: false, content: "z", thinking: null);
    zero.setProcessTime(MessageTime(0.dur!"msecs"));
    auto zeroLoaded = Message();
    zeroLoaded.fromJson(zero.toSaveJson());
    assert(zeroLoaded.processTime() == MessageTime(0.dur!"msecs"));
    // absent key / no save_data / legacy doc / corrupt value -> NoProcessingTime
    assert(Message(Role.assistant, userQuery: false, content: "x", thinking: null).processTime()
            .has!NoProcessingTime);
    auto legacy = Message();
    legacy.fromJson(parseJSON(`{"role": "assistant", "content": "old"}`));
    assert(legacy.processTime().has!NoProcessingTime);
    auto corrupt = Message();
    corrupt.fromJson(parseJSON(
            `{"role": "assistant", "content": "c", "save_data": {"processMs": "fast"}}`));
    assert(corrupt.processTime().has!NoProcessingTime);
    // negative stored -> negative Duration
    auto neg = Message();
    neg.fromJson(parseJSON(
            `{"role": "assistant", "content": "n", "save_data": {"processMs": -1200}}`));
    assert(neg.processTime() == MessageTime(-1200.dur!"msecs"));
    // removal keeps the other saveData keys; fresh message stays key-free
    auto kept = Message(Role.assistant, userQuery: false, content: "k", thinking: null);
    kept.saveData["other"] = "v";
    kept.setProcessTime(MessageTime(5.dur!"msecs"));
    kept.setProcessTime(MessageTime(NoProcessingTime()));
    assert(("other" in kept.saveData) !is null);
    assert(("processMs" in kept.saveData) is null);
    assert(Message(Role.assistant, userQuery: false, content: "f", thinking: null).saveData
            == JSONValue.init);
    // REST toJson never emits the key
    auto rest = Message(Role.assistant, userQuery: false, content: "r", thinking: null);
    rest.setProcessTime(MessageTime(7.dur!"msecs"));
    assert(("processMs" in rest.toJson()) is null);
}

@("tool-call history serializes empty assistant content as a string")
unittest {
    auto chat = Chat();
    chat.addUserQuery("inspect memory");
    chat.add(ToolMessage("check the available topics",
            parseJSON(
            `[{"id":"call-1","type":"function","function":{"name":"get_memory_topics","arguments":"{}"}}]`)));

    auto messages = chat.toJson()["messages"].array;
    assert(messages.length == 2);
    const message = messages[1];
    assert(message["role"].str == "assistant");
    assert(message["content"].type == JSONType.string);
    assert(message["content"].str.length == 0);
    assert(message["reasoning_content"].str == "check the available topics");
    assert(message["tool_calls"].array[0]["id"].str == "call-1");
    assert(message["tool_calls"].array[0]["function"]["name"].str == "get_memory_topics");
}

@("ToolMessage processTime round-trips through save_data") unittest {
    auto t = ToolMessage(null, JSONValue.emptyArray);
    t.setProcessTime(MessageTime(42.dur!"msecs"));
    auto loaded = ToolMessage();
    loaded.fromJson(t.toSaveJson());
    assert(loaded.processTime() == MessageTime(42.dur!"msecs"));
}

@("ToolResponse processTime round-trips through save_data") unittest {
    auto t = ToolResponse(content: "r", toolCallId: "1", toolName: "t", success: true);
    t.setProcessTime(MessageTime(42.dur!"msecs"));
    auto loaded = ToolResponse();
    loaded.fromJson(t.toSaveJson());
    assert(loaded.processTime() == MessageTime(42.dur!"msecs"));
}

@("pure-legacy file gains boundaries at user-query positions")
unittest {
    auto chat = Chat();
    auto doc = parseJSON(`{
        "messages": [
            {"role": "assistant", "content": "hello"},
            {"role": "user", "content": "first", "save_data": {"user": true}},
            {"role": "assistant", "content": "ans1"},
            {"role": "tool", "content": "out", "tool_call_id": "c1", "name": "t"},
            {"role": "user", "content": "second", "save_data": {"user": true}},
            {"role": "assistant", "content": "ans2"}
        ]
    }`);
    chat.load(doc);

    auto msgs = chat.getMessages; // [system, hello, first, ans1, tool, second, ans2]
    assert(msgs.length == 7);
    assert(turnIdOf(msgs[0]) == 0); // system prompt
    assert(turnIdOf(msgs[1]) == 0); // before the first user query
    assert(turnIdOf(msgs[2]) == 1); // first query opens turn 1
    assert(turnIdOf(msgs[3]) == 1);
    assert(turnIdOf(msgs[4]) == 1);
    assert(turnIdOf(msgs[5]) == 2);
    assert(turnIdOf(msgs[6]) == 2);
    assert(chat.currentTurnId() == 2);
    assert(chat.nextTurnId() == 2);

    // Post-load continuation: the next turn gets a strictly greater ID.
    chat.addUserQuery("third");
    assert(turnIdOf(chat.getMessages[7]) == 3);
    assert(chat.currentTurnId() == 3);
}

@("partially stamped file — gaps inherit the previous turn")
unittest {
    auto chat = Chat();
    auto doc = parseJSON(`{
        "messages": [
            {"role": "user", "content": "q1", "save_data": {"user": true, "turn_id": 4}},
            {"role": "assistant", "content": "ans1"},
            {"role": "tool", "content": "out", "tool_call_id": "c1", "name": "t"},
            {"role": "user", "content": "q2", "save_data": {"user": true, "turn_id": 9}},
            {"role": "assistant", "content": "ans2"}
        ]
    }`);
    chat.load(doc);

    auto msgs = chat.getMessages; // [system, q1, ans1, tool, q2, ans2]
    assert(msgs.length == 6);
    assert(turnIdOf(msgs[1]) == 4); // existing stamps kept, never re-stamped
    assert(turnIdOf(msgs[2]) == 4); // gap inherits the previous turn
    assert(turnIdOf(msgs[3]) == 4);
    assert(turnIdOf(msgs[4]) == 9);
    assert(turnIdOf(msgs[5]) == 9);
    assert(chat.nextTurnId() == 9);
    assert(chat.currentTurnId() == 9);

    // The walk is monotonic: IDs never decrease in file order.
    long prev = 0;
    foreach (m; msgs) {
        const id = turnIdOf(m);
        assert(id >= prev);
        prev = id;
    }

    // Post-load continuation continues above the high-water mark.
    chat.addUserQuery("q3");
    assert(turnIdOf(chat.getMessages[6]) == 10);
}

@("unstamped prefix in a mixed file takes the first stamped ID")
unittest {
    // Live shape: /compact persists an unstamped merged summary before the
    // stamped X/Y tail (summary_agent newHistory) and the next commit writes
    // it back.
    auto chat = Chat();
    auto doc = parseJSON(`{
        "messages": [
            {"role": "assistant", "content": "summary"},
            {"role": "user", "content": "q9", "save_data": {"user": true, "turn_id": 9}},
            {"role": "assistant", "content": "ans9"},
            {"role": "user", "content": "q10", "save_data": {"user": true, "turn_id": 10}}
        ]
    }`);
    chat.load(doc);

    auto msgs = chat.getMessages; // [system, summary, q9, ans9, q10]
    assert(msgs.length == 5);
    assert(turnIdOf(msgs[1]) == 9); // prefix joins the first stamped turn
    assert(turnIdOf(msgs[2]) == 9);
    assert(turnIdOf(msgs[3]) == 9); // mid-file gap inherits
    assert(turnIdOf(msgs[4]) == 10);
    assert(chat.nextTurnId() == 10); // no counter ID burned
    assert(chat.currentTurnId() == 10);

    // Monotonic in file order.
    long prev = 0;
    foreach (m; msgs) {
        const id = turnIdOf(m);
        assert(id >= prev);
        prev = id;
    }

    // Post-load continuation continues above the high-water mark.
    chat.addUserQuery("next");
    assert(chat.currentTurnId() == 11);
}

@("legacy {\"user\": false} does not open a turn") unittest {
    auto chat = Chat();
    auto doc = parseJSON(`{
        "messages": [
            {"role": "user", "content": "nudge", "save_data": {"user": false}},
            {"role": "assistant", "content": "ans"},
            {"role": "user", "content": "real", "save_data": {"user": true}},
            {"role": "assistant", "content": "ans2"}
        ]
    }`);
    chat.load(doc);

    auto msgs = chat.getMessages; // [system, nudge, ans, real, ans2]
    assert(msgs.length == 5);
    assert(turnIdOf(msgs[1]) == 0); // {"user": false}: no boundary, stays 0
    assert(turnIdOf(msgs[2]) == 0);
    assert(turnIdOf(msgs[3]) == 1); // {"user": true}: opens turn 1
    assert(turnIdOf(msgs[4]) == 1);
    assert(chat.currentTurnId() == 1);

    // The strict flag test: the false-flagged entry is harness traffic in the
    // dialogue projection too, not only at the turn boundary.
    assert(!dialogueOf(chat.getMessages)
            .canFind!(e => e.match!((Message m) => m.content == "nudge", (_) => false)));
    assert(dialogueOf(chat.getMessages)
            .canFind!(e => e.match!((Message m) => m.content == "real", (_) => false)));
}

@("isUserQuery is the strict flag test: only save_data {\"user\": true}")
unittest {
    assert(Message(Role.user, userQuery: true, content: "q", thinking: null).isUserQuery);
    assert(!Message(Role.user, userQuery: false, content: "n", thinking: null).isUserQuery);
    assert(!Message(Role.assistant, userQuery: false, content: "a", thinking: null).isUserQuery);

    // A hand-edited or legacy false flag is not a query.
    auto lie = Message(Role.user, userQuery: false, content: "n", thinking: null);
    lie.saveData = parseJSON(`{"user": false}`);
    assert(!lie.isUserQuery);

    // Nor a truthy value of the wrong JSON type.
    auto coerce = Message(Role.user, userQuery: false, content: "n", thinking: null);
    coerce.saveData = parseJSON(`{"user": "true"}`);
    assert(!coerce.isUserQuery);
}

@("vision message round-tripped through fromUser keeps turn_id")
unittest {
    auto entry = parseJSON(`{
        "role": "user",
        "content": [
            {"type": "text", "text": "look at this"},
            {"type": "image_url", "image_url": {"url": "data:image/png;base64,abc"}}
        ],
        "save_data": {"turn_id": 12}
    }`);
    auto loaded = fromUser(entry);
    assert(turnIdOf(loaded) == 12);
    auto j = loaded.match!((VisionMessage v) => v.toSaveJson, (_) => JSONValue.init);
    assert(j["save_data"]["turn_id"].integer == 12);
}

@("corrupt entries are skipped without a crash")
unittest {
    auto chat = Chat();
    auto doc = parseJSON(`{
        "messages": [
            {"role": "user", "content": "q1", "save_data": {"user": true}},
            {"role": "user", "content": 42},
            {"role": "user", "content": "q2", "save_data": "not-an-object"},
            {"role": "assistant", "content": "ans"}
        ]
    }`);
    chat.load(doc); // must not throw

    auto msgs = chat.getMessages; // [system, q1, corrupt, q2, ans]
    assert(msgs.length == 5);
    assert(turnIdOf(msgs[1]) == 1);
    assert(turnIdOf(msgs[2]) == 1);
    assert(turnIdOf(msgs[3]) == 1); // non-object save_data: no turn_id, no crash
    assert(turnIdOf(msgs[4]) == 1);
}

@("header next_turn_id exceeds message stamps (evicted-turn continuity)")
unittest {
    auto chat = Chat();
    auto doc = parseJSON(`{
        "next_turn_id": 42,
        "messages": [
            {"role": "user", "content": "q1", "save_data": {"user": true, "turn_id": 5}},
            {"role": "assistant", "content": "ans"}
        ]
    }`);
    chat.load(doc);

    assert(chat.nextTurnId() == 42); // seeded from the header high-water mark
    assert(turnIdOf(chat.getMessages[1]) == 5);
    assert(turnIdOf(chat.getMessages[2]) == 5);
    chat.addUserQuery("q2");
    assert(chat.currentTurnId() == 43); // continues above the header
}

@("load() without messages keeps a clean counter")
unittest {
    auto chat = Chat();
    auto doc = parseJSON(`{"messages": []}`);
    chat.load(doc);
    assert(chat.currentTurnId() == 0);
    assert(chat.nextTurnId() == 0);
    chat.addUserQuery("first");
    assert(chat.currentTurnId() == 1);
}

@("header seed never moves the counter backwards")
unittest {
    auto chat = Chat();
    chat.addUserQuery("warm-up");
    chat.addUserQuery("warm-up 2");
    assert(chat.nextTurnId() == 2);

    // Loading an older/other file must never decrease the counter.
    auto doc = parseJSON(`{
        "next_turn_id": 1,
        "messages": [
            {"role": "user", "content": "q1", "save_data": {"user": true, "turn_id": 1}}
        ]
    }`);
    chat.load(doc);
    assert(chat.nextTurnId() == 2); // unchanged: the counter never decreases

    chat.addUserQuery("next");
    assert(chat.currentTurnId() == 3);
}

@("projections split synthetic turns into dialogue and trace")
unittest {
    auto chat = Chat();
    chat.setSystemPrompt("sys"); // system prompt: neither projection

    // Turn 1: query -> tool call -> tool response -> final answer (taskDone).
    chat.addUserQuery("what is 2+2?");
    chat.add(ToolMessage("computing", JSONValue([JSONValue("call-math")])));
    chat.add(ToolResponse("4", "call-math", "math", true));
    JSONValue sd;
    sd["taskDoneAnswer"] = JSONValue("The answer is 4.");
    chat.add(ToolMessage("final reasoning",
            JSONValue([JSONValue("call-done")]), JSONValue.init, sd));
    chat.add(ToolResponse("done", "call-done", "taskDone", true));

    // Turn 2: query -> direct assistant final with content + thinking.
    chat.addUserQuery("explain it");
    chat.add(Message(Role.assistant, userQuery: false, content: "Because 2 and 2 make 4.",
            thinking: "walk the user through the addition"));

    auto dialogue = chat.getDialogueHistory;
    auto trace = chat.getReasoningTrace;

    // Dialogue: query1, final-answer ToolMessage, query2, assistant final.
    assert(dialogue.length == 4);
    assert(dialogue[0].match!((Message m) => m.isUserQuery
            && m.content == "what is 2+2?", (_) => false));
    assert(dialogue[1].match!((ToolMessage m) => m.isFinalAnswer(), (_) => false));
    assert(dialogue[2].match!((Message m) => m.isUserQuery && m.content == "explain it",
            (_) => false));
    assert(dialogue[3].match!((Message m) => m.content == "Because 2 and 2 make 4.", (_) => false));

    // Trace: non-final tool call, both tool responses, and the assistant final
    // that carries thinking (dual classification).
    assert(trace.length == 4);
    assert(trace[0].match!((ToolMessage m) => !m.isFinalAnswer(), (_) => false));
    assert(trace[1].match!((ToolResponse m) => m.toolName == "math", (_) => false));
    assert(trace[2].match!((ToolResponse m) => m.toolName == "taskDone", (_) => false));
    assert(trace[3].match!((Message m) => m.thinking == "walk the user through the addition",
            (_) => false));

    // Canonical order and TurnIDs preserved in both projections.
    assert(turnIdOf(dialogue[0]) == 1);
    assert(turnIdOf(dialogue[1]) == 1);
    assert(turnIdOf(dialogue[2]) == 2);
    assert(turnIdOf(dialogue[3]) == 2);
    assert(turnIdOf(trace[0]) == 1);
    assert(turnIdOf(trace[1]) == 1);
    assert(turnIdOf(trace[2]) == 1);
    assert(turnIdOf(trace[3]) == 2);
    assert(turnRangeOf(dialogue).turnStart == 1 && turnRangeOf(dialogue).turnEnd == 2);
    assert(turnRangeOf(trace).turnStart == 1 && turnRangeOf(trace).turnEnd == 2);
}

@("content+thinking assistant Message appears in both projections")
unittest {
    auto chat = Chat();
    chat.addUserQuery("q");
    chat.add(Message(Role.assistant, userQuery: false, content: "final text",
            thinking: "the reasoning behind it"));

    auto dialogue = chat.getDialogueHistory;
    auto trace = chat.getReasoningTrace;

    // Dual classification: the whole entry appears in both projections -
    // the dialogue indexer indexes the content (and strips thinking), the
    // reasoning indexer uses the thinking. One message cannot be split
    // across projections.
    assert(dialogue.length == 2); // query + assistant final
    assert(dialogue[1].match!((Message m) => m.content == "final text"
            && m.thinking == "the reasoning behind it", (_) => false));
    assert(trace.length == 1);
    assert(trace[0].match!((Message m) => m.content == "final text"
            && m.thinking == "the reasoning behind it", (_) => false));
}

@("harness control traffic appears in neither projection")
unittest {
    auto chat = Chat();
    chat.addUserQuery("q");
    // addContinue / addKeepReasoning nudges and feedback warnings (in
    // llm.agent) are user-role Messages with userQuery == false.
    chat.add(Message(Role.user, userQuery: false, content: "SYSTEM NUDGE", thinking: null));
    chat.add(Message(Role.user, userQuery: false, content: "feedback warning", thinking: null));
    // Categorical: even a harness nudge that carried thinking stays out.
    chat.add(Message(Role.user, userQuery: false, content: "nudge with thinking",
            thinking: "harness traffic must never leak into the trace"));
    chat.add(Message(Role.assistant, userQuery: false, content: "ans", thinking: null));

    auto dialogue = chat.getDialogueHistory;
    auto trace = chat.getReasoningTrace;

    assert(dialogue.length == 2); // query + assistant final only
    assert(dialogue[0].match!((Message m) => m.isUserQuery, (_) => false));
    assert(dialogue[1].match!((Message m) => m.content == "ans", (_) => false));
    assert(trace.length == 0); // no tools, no thinking strings
}

@("thinking-only assistant Message lands in the trace only")
unittest {
    auto chat = Chat();
    chat.addUserQuery("q");
    // A stream can yield reasoning without text: the agent adds the
    // Message when content or reasoning is non-empty, so this shape is live.
    chat.add(Message(Role.assistant, userQuery: false, content: null, thinking: "reasoning without a text response"));

    auto dialogue = chat.getDialogueHistory;
    auto trace = chat.getReasoningTrace;

    assert(dialogue.length == 1); // only the query - no final text response
    assert(dialogue[0].match!((Message m) => m.isUserQuery, (_) => false));
    assert(trace.length == 1); // the thinking string is reasoning material
    assert(trace[0].match!((Message m) => m.thinking == "reasoning without a text response",
            (_) => false));
}

@("taskDoneAnswer ToolMessage is dialogue; non-final ToolMessage is trace")
unittest {
    auto chat = Chat();
    chat.addUserQuery("q");
    chat.add(ToolMessage("call reasoning", JSONValue([JSONValue("call-1")]))); // non-final
    JSONValue sd;
    sd["taskDoneAnswer"] = JSONValue("final answer text");
    chat.add(ToolMessage("done reasoning", JSONValue([JSONValue("call-done")]),
            JSONValue.init, sd)); // final

    auto dialogue = chat.getDialogueHistory;
    auto trace = chat.getReasoningTrace;

    assert(dialogue.length == 2); // query + final ToolMessage
    assert(dialogue[1].match!((ToolMessage m) => m.isFinalAnswer(), (_) => false));
    assert(trace.length == 1); // the non-final ToolMessage only
    assert(trace[0].match!((ToolMessage m) => !m.isFinalAnswer(), (_) => false));
}

@("VisionMessage is not classified (neither projection)")
unittest {
    auto chat = Chat();
    chat.beginNewTurn(); // vision turns open explicitly
    chat.add(VisionMessage("what is in this image?", "data:image/png;base64,abc"));

    assert(chat.getDialogueHistory.length == 0);
    assert(chat.getReasoningTrace.length == 0);
}

@("empty and system-only chats project to nothing")
unittest {
    auto chat = Chat();
    assert(chat.getDialogueHistory.length == 0);
    assert(chat.getReasoningTrace.length == 0);

    chat.setSystemPrompt("sys");
    assert(chat.getDialogueHistory.length == 0);
    assert(chat.getReasoningTrace.length == 0);
}

@("dialogueOf classifies a mixed slice identically to the projection")
unittest {
    auto chat = Chat();
    chat.setSystemPrompt("sys"); // system prompt: neither projection

    // Turn 1: query + empty assistant + non-final tool + tool response +
    // taskDone final + harness nudge.
    chat.addUserQuery("what is 2+2?");
    chat.add(Message(Role.assistant, userQuery: false, content: null, thinking: null));
    chat.add(ToolMessage("computing", JSONValue([JSONValue("call-math")])));
    chat.add(ToolResponse("4", "call-math", "math", true));
    JSONValue sd;
    sd["taskDoneAnswer"] = JSONValue("The answer is 4.");
    chat.add(ToolMessage("final reasoning",
            JSONValue([JSONValue("call-done")]), JSONValue.init, sd));
    chat.add(Message(Role.user, userQuery: false, content: "SYSTEM NUDGE", thinking: null));

    // Turn 2: query + assistant final.
    chat.addUserQuery("explain it");
    chat.add(Message(Role.assistant, userQuery: false, content: "Because 2 and 2 make 4.",
            thinking: null));

    // Turn 3: vision (classified by neither projection).
    chat.beginNewTurn();
    chat.add(VisionMessage("what is in this image?", "data:image/png;base64,abc"));

    // The Chat-free classifier and the projection agree on membership/order.
    auto viaChat = chat.getDialogueHistory();
    auto viaFree = dialogueOf(chat.getMessages());
    assert(viaFree.length == 4);
    assert(viaFree.length == viaChat.length);

    // Query 1, taskDone final, query 2, assistant final (canonical order).
    assert(viaFree[0].match!((Message m) => m.role == Role.user && m.isUserQuery
            && m.content == "what is 2+2?" && m.turnId == 1, (_) => false));
    assert(viaFree[1].match!((ToolMessage m) => m.isFinalAnswer()
            && m.getFinalAnswer() == "The answer is 4." && m.turnId == 1, (_) => false));
    assert(viaFree[2].match!((Message m) => m.role == Role.user && m.isUserQuery
            && m.content == "explain it" && m.turnId == 2, (_) => false));
    assert(viaFree[3].match!((Message m) => m.role == Role.assistant
            && m.content == "Because 2 and 2 make 4." && m.turnId == 2, (_) => false));

    // Element-for-element agreement (same typed TurnID at each position).
    foreach (i, m; viaFree) {
        assert(turnIdOf(m) == turnIdOf(viaChat[i]));
    }
}

@("dialogueOf is pure nothrow and works on an arbitrary copy")
unittest {
    auto chat = Chat();
    chat.addUserQuery("q1");
    chat.add(Message(Role.assistant, userQuery: false, content: "a1", thinking: null));
    chat.add(ToolResponse("r", "c", "t", true)); // trace: not dialogue

    // A copy out of the Chat: the classifier never sees a Chat instance.
    auto copy = chat.getMessages().dup;

    // Calling dialogueOf from a pure nothrow body is the compile-time proof of
    // its `pure nothrow` contract (a non-pure/nothrow callee would not build).
    pure nothrow long countOf(Chat.MessageT[] m) {
        return dialogueOf(m).length;
    }

    assert(countOf(copy) == 2);
    assert(countOf(chat.getMessages()) == 2);

    // Membership: the query and the assistant final, in order.
    auto viaCopy = dialogueOf(copy);
    assert(viaCopy.length == 2);
    assert(viaCopy[0].match!((Message m) => m.isUserQuery && m.content == "q1", (_) => false));
    assert(viaCopy[1].match!((Message m) => m.content == "a1", (_) => false));
}

@("traceOf projects a mixed slice identically to the projection")
unittest {
    auto chat = Chat();

    // Corpus (canonical order), built via add/addUserQuery:
    //  (1) assistant Message with content + thinking -> in the trace
    //  (2) non-final ToolMessage (toolCalls set)     -> in the trace
    //  (3) final taskDone ToolMessage WITH thinking  -> EXCLUDED (both)
    //  (4) ToolResponse (any)                        -> in the trace
    //  (5) VisionMessage                             -> EXCLUDED (both)
    //  (6) harness-control Message (user role, userQuery:false) WITH thinking
    //                                            -> EXCLUDED (both)
    //  (7) user query Message (userQuery:true)       -> EXCLUDED (both; it has
    //      no thinking and is user role)
    chat.add(Message(Role.assistant, userQuery: false, content: "answer text",
            thinking: "reasoning behind the answer"));
    chat.add(ToolMessage("call reasoning", JSONValue([JSONValue("call-1")])));
    JSONValue sd;
    sd["taskDoneAnswer"] = JSONValue("final answer text");
    chat.add(ToolMessage("done reasoning", JSONValue([JSONValue("call-done")]),
            JSONValue.init, sd));
    chat.add(ToolResponse("result", "call-1", "math", true));
    chat.add(VisionMessage("what is in this image?", "data:image/png;base64,abc"));
    chat.add(Message(Role.user, userQuery: false, content: "nudge with thinking",
            thinking: "harness traffic must never leak into the trace"));
    chat.addUserQuery("q");

    // A copy out of the Chat: traceOf never sees a Chat instance.
    auto copy = chat.getMessages().dup;

    // The Chat-free classifier and the projection agree value-for-value.
    auto viaFree = traceOf(copy);
    auto viaChat = chat.getReasoningTrace();
    assert(viaFree == viaChat); // value equality
    assert(viaFree.length == 3); // entries (1), (2), (4) in canonical order

    // Explicit membership per corpus entry locks the semantics, not just
    // old-vs-new parity.
    // (1) assistant Message with content + thinking (dual classification).
    assert(viaFree[0].match!((Message m) => m.content == "answer text"
            && m.thinking == "reasoning behind the answer", (_) => false));
    // (2) non-final ToolMessage.
    assert(viaFree[1].match!((ToolMessage m) => !m.isFinalAnswer()
            && m.thinking == "call reasoning", (_) => false));
    // (3) final taskDone ToolMessage is excluded even though it has thinking.
    assert(!viaFree.canFind!(m => m.match!((ToolMessage m2) => m2.isFinalAnswer(), (_) => false))());
    // (4) ToolResponse.
    assert(viaFree[2].match!((ToolResponse m) => m.content == "result"
            && m.toolName == "math", (_) => false));
    // (5) VisionMessage is excluded (the catch-all returns false).
    assert(!viaFree.canFind!(m => m.match!((VisionMessage m2) => true, (_) => false))());
    // (6) harness-control user Message is excluded even though it has thinking.
    assert(!viaFree.canFind!(m => m.match!((Message m2) => m2.role == Role.user
            && !m2.isUserQuery, (_) => false))());
    // (7) user query is excluded (no thinking, user role).
    assert(!viaFree.canFind!(m => m.match!((Message m2) => m2.isUserQuery, (_) => false))());
}

@("header next_turn_id lagging the message stamps self-heals")
unittest {
    // Crash between chat mutation and commit: the messages carry stamps up
    // to 9 but the header still holds the previous commit's 3. Seeding from
    // max(header, max stamp) keeps the sequence above everything persisted,
    // so IDs never regress or get re-used.
    auto chat = Chat();
    auto doc = parseJSON(`{
        "next_turn_id": 3,
        "messages": [
            {"role": "user", "content": "q7", "save_data": {"user": true, "turn_id": 7}},
            {"role": "assistant", "content": "a7"},
            {"role": "user", "content": "q9", "save_data": {"user": true, "turn_id": 9}},
            {"role": "assistant", "content": "a9"}
        ]
    }`);
    chat.load(doc);

    assert(chat.nextTurnId() == 9); // max stamp wins over the stale header
    assert(chat.currentTurnId() == 9);
    chat.addUserQuery("q10");
    assert(chat.currentTurnId() == 10); // strictly above the max persisted stamp
}

@("stamping does not disturb lastResponses/prevIndex tracking")
unittest {
    auto chat = Chat();
    chat.setSystemPrompt("sys");
    chat.addUserQuery("q1"); // opens turn 1
    chat.resetResponseIndex(); // prevIndex = 2: the response window starts here

    // The response to q1: two assistant messages, both stamped turn 1.
    chat.add(Message(Role.assistant, userQuery: false, content: "a1", thinking: null));
    chat.add(Message(Role.assistant, userQuery: false, content: "a1b", thinking: null));

    auto slice = chat.lastResponses;
    assert(slice.length == 2);
    assert(turnIdOf(slice[0]) == 1);
    assert(turnIdOf(slice[1]) == 1);

    // q2 opens turn 2. The window still starts at prevIndex; the slice keeps
    // each message's own stamp and stays monotonic.
    chat.addUserQuery("q2");
    chat.add(Message(Role.assistant, userQuery: false, content: "a2", thinking: null));
    slice = chat.lastResponses;
    assert(slice.length == 4); // a1, a1b, q2, a2
    long prev = 0;
    foreach (m; slice) {
        const id = turnIdOf(m);
        assert(id >= prev);
        prev = id;
    }
    assert(turnIdOf(slice[2]) == 2);
    assert(turnIdOf(slice[3]) == 2);

    // resetResponseIndex empties the window: stamping never moved prevIndex.
    chat.resetResponseIndex();
    assert(chat.lastResponses is null);
}

@("setHistory preserves a sorted replacement (compression shape)")
unittest {
    // The shape compress() hands to setHistory: the system prompt (0), a
    // merged summary stamped with the summarized slice's turnEnd, then the
    // kept X/Y tail whose ids are >= turnEnd. setHistory is a raw
    // replacement - it neither sorts nor stamps, so sorted order is the
    // caller's contract.
    auto chat = Chat();
    chat.setSystemPrompt("sys");
    chat.addUserQuery("q1"); // turn 1
    chat.add(Message(Role.assistant, userQuery: false, content: "a1", thinking: null));
    chat.addUserQuery("q2"); // turn 2
    chat.add(Message(Role.assistant, userQuery: false, content: "a2", thinking: null));

    auto summary = Message(Role.assistant, userQuery: false, content: "merged summary of turn 1",
            thinking: null);
    summary.turnId = 1; // turnEnd of the summarized slice
    Chat.MessageT[] replacement = [
        chat.getMessages[0], // system prompt, turn 0
        Chat.MessageT(summary), chat.getMessages[3], // q2, turn 2
        chat.getMessages[4], // a2, turn 2
    ];
    chat.setHistory(replacement);

    assert(chat.length == 4);
    long prev = 0;
    foreach (m; chat.getMessages) {
        const id = turnIdOf(m);
        assert(id >= prev, "history must stay (turn_id, position)-sorted");
        prev = id;
    }
    assert(turnIdOf(chat.getMessages[1]) == 1);
    assert(turnIdOf(chat.getMessages[2]) == 2);
    assert(turnIdOf(chat.getMessages[3]) == 2);
}

@("sanitizeHistory on an empty chat returns 0")
unittest {
    Chat chat;
    assert(chat.sanitizeHistory() == 0);
}

@("sanitizeHistory returns 0 for a clean chat and leaves valid multibyte UTF-8 untouched (no copy)")
unittest {
    Chat chat;
    chat.add(Message(Role.system, userQuery: false, content: "sys", thinking: null));
    chat.add(Message(Role.user, userQuery: true, content: "héllo 🚀", thinking: "über dacht"));
    chat.add(Message(Role.assistant, userQuery: false, content: "ok", thinking: "nope"));
    chat.add(ToolMessage("dacht", parseJSON(
            "[{\"id\": \"c1\", \"type\": \"function\", "
            ~ "\"function\": {\"name\": \"t\", \"arguments\": \"{}\"}}]")));
    chat.add(ToolResponse("result", "c1", "t", true));
    chat.add(VisionMessage("caption", "data:image/png;base64,AAAA"));

    assert(chat.sanitizeHistory() == 0);
    assert(chat.length == 6);
    chat.getMessages[1].match!((Message a) {
        assert(a.content == "héllo 🚀");
        assert(a.thinking == "über dacht");
    }, (ToolMessage _) {}, (ToolResponse _) {}, (VisionMessage _) {});
}

@("the original crash scenario — a poisoned ToolResponse (raw bytes from command output) is healed in place; no message is discarded")
unittest {
    Chat chat;
    chat.add(Message(Role.system, userQuery: false, content: "sys", thinking: null));
    chat.add(Message(Role.user, userQuery: true, content: "run printf", thinking: null));
    chat.add(ToolResponse("\x80\x81", "call_42", "executeCommand", true));
    auto len = chat.length;

    auto n = chat.sanitizeHistory();

    assert(n == 1);
    assert(chat.length == len);
    chat.getMessages[2].match!((Message _) {}, (ToolMessage _) {}, (ToolResponse a) {
        assert(a.content == "\uFFFD\uFFFD");
        assert(a.toolCallId == "call_42"); // valid fields untouched
        assert(a.toolName == "executeCommand");
    }, (VisionMessage _) {});
}

@("sanitizeHistory heals every message type and counts each modified message; result is idempotent")
unittest {
    Chat chat;
    chat.add(Message(Role.system, userQuery: false, content: "sys", thinking: null));
    chat.add(Message(Role.user, userQuery: true, content: "a\x80b", thinking: "t\xFFx"));
    chat.add(ToolMessage("think\x80", parseJSON(
            "[{\"id\": \"c1\", \"type\": \"function\", "
            ~ "\"function\": {\"name\": \"t\", \"arguments\": \"{}\"}}]")));
    chat.add(ToolResponse("out\x80\x81", "id\xFF", "name\x80", true));
    chat.add(VisionMessage("cap\x80", "data:img\xFF"));

    auto n = chat.sanitizeHistory();

    assert(n == 4); // system message clean; the other four modified
    assert(chat.length == 5); // no messages discarded

    auto msgs = chat.getMessages;
    msgs[1].match!((Message a) {
        assert(a.content == "a\uFFFDb");
        // 0xFF is an invalid lead byte; the decoder consumes the following
        // byte ('x') as part of the malformed sequence (see utility.d tests).
        assert(a.thinking == "t\uFFFD");
    }, (ToolMessage _) {}, (ToolResponse _) {}, (VisionMessage _) {});
    msgs[2].match!((Message _) {}, (ToolMessage a) {
        assert(a.thinking == "think\uFFFD");
    }, (ToolResponse _) {}, (VisionMessage _) {});
    msgs[3].match!((Message _) {}, (ToolMessage _) {}, (ToolResponse a) {
        assert(a.content == "out\uFFFD\uFFFD");
        assert(a.toolCallId == "id\uFFFD");
        assert(a.toolName == "name\uFFFD");
    }, (VisionMessage _) {});
    msgs[4].match!((Message _) {}, (ToolMessage _) {}, (ToolResponse _) {}, (VisionMessage a) {
        assert(a.content == "cap\uFFFD");
        assert(a.imageDataUrl == "data:img\uFFFD");
    });

    assert(chat.sanitizeHistory() == 0); // idempotent: healed history is valid
}

@("repairToolBalance leaves a balanced tool history untouched")
unittest {
    Chat chat;
    chat.add(Message(Role.system, userQuery: false, content: "sys", thinking: null));
    chat.add(Message(Role.user, userQuery: true, content: "q1", thinking: null));
    chat.add(ToolMessage("think", parseJSON(
            "[{\"id\": \"c1\", \"type\": \"function\", "
            ~ "\"function\": {\"name\": \"t\", \"arguments\": \"{}\"}}]")));
    chat.add(ToolResponse("out", "c1", "t", true));
    chat.add(Message(Role.assistant, userQuery: false, content: "a1", thinking: null));

    assert(chat.repairToolBalance() == 0); // balanced: nothing to repair

    chat.getMessages[2].match!((Message _) {
        assert(false, "TM must keep its type");
    }, (ToolMessage m) { assert(m.getFunctions.length == 1); }, (ToolResponse _) {
        assert(false, "TM must keep its type");
    }, (VisionMessage _) {});
    chat.getMessages[3].match!((Message _) {
        assert(false, "TR must keep its type");
    }, (ToolMessage _) {}, (ToolResponse m) { assert(m.toolCallId == "c1"); }, (VisionMessage _) {
    });
}

@("repairToolBalance erases an orphan ToolResponse to a plain user Message")
unittest {
    Chat chat;
    chat.add(Message(Role.system, userQuery: false, content: "sys", thinking: null));
    chat.add(Message(Role.user, userQuery: true, content: "q1", thinking: null));
    chat.add(ToolResponse("out", "c1", "t", true)); // no ToolMessage carries c1
    chat.add(Message(Role.assistant, userQuery: false, content: "a1", thinking: null));

    assert(chat.repairToolBalance() == 1);
    assert(chat.length == 4); // nothing discarded, erased in place

    chat.getMessages[2].match!((Message m) {
        assert(m.role == Role.user);
        assert(m.content.startsWith("[orphan tool response after context compression: "));
        assert(m.content.canFind("out"));
        assert(m.turnId == 1); // the turn stamp survives the erasure
    }, (ToolMessage _) { assert(false, "the orphan must be erased"); }, (ToolResponse _) {
        assert(false, "the orphan must be erased");
    }, (VisionMessage _) {});
}

@("repairToolBalance erases a dangling ToolMessage to a plain assistant Message")
unittest {
    Chat chat;
    chat.add(Message(Role.system, userQuery: false, content: "sys", thinking: null));
    chat.add(Message(Role.user, userQuery: true, content: "q1", thinking: null));
    chat.add(ToolMessage("think", parseJSON(
            "[{\"id\": \"c1\", \"type\": \"function\", "
            ~ "\"function\": {\"name\": \"t\", \"arguments\": \"{}\"}}]"))); // no response for c1
    chat.add(Message(Role.assistant, userQuery: false, content: "a1", thinking: null));

    assert(chat.repairToolBalance() == 1);

    chat.getMessages[2].match!((Message m) {
        assert(m.role == Role.assistant);
        assert(m.content.startsWith("[tool call without a response after context compression: "));
        assert(m.content.canFind("t()"));
        assert(m.turnId == 1);
    }, (ToolMessage _) { assert(false, "the dangling call must be erased"); }, (ToolResponse _) {
    }, (VisionMessage _) {});
}

@("repairToolBalance fixpoint: erasing a partially paired call orphans the still-paired response")
unittest {
    Chat chat;
    chat.add(Message(Role.system, userQuery: false, content: "sys", thinking: null));
    chat.add(Message(Role.user, userQuery: true, content: "q1", thinking: null));
    chat.add(ToolMessage("think", parseJSON(
            "[{\"id\": \"c1\", \"type\": \"function\", " ~ "\"function\": {\"name\": \"t\", \"arguments\": \"{}\"}}, "
            ~ "{\"id\": \"c2\", \"type\": \"function\", "
            ~ "\"function\": {\"name\": \"u\", \"arguments\": \"{}\"}}]")));
    chat.add(ToolResponse("out1", "c1", "t", true)); // c2 has no response

    assert(chat.repairToolBalance() == 2); // the call (c2 dangling) and the response it orphans
    assert(chat.length == 4);

    chat.getMessages[2].match!((Message m) {
        assert(m.role == Role.assistant);
        assert(m.content.startsWith("[tool call without a response after context compression: "));
    }, (_) { assert(false, "the call must be erased"); });
    chat.getMessages[3].match!((Message m) {
        assert(m.role == Role.user);
        assert(m.content.startsWith("[orphan tool response after context compression: "));
        assert(m.content.canFind("out1"));
    }, (_) { assert(false, "the orphaned response must be erased"); });
}

@("load heals a legacy file whose tool traffic is unbalanced (pre-fix compression artifact)")
unittest {
    auto chat = Chat();
    auto doc = parseJSON(`{
        "messages": [
            {"role": "assistant", "content": "hello"},
            {"role": "user", "content": "first", "save_data": {"user": true}},
            {"role": "tool", "content": "out", "tool_call_id": "c1", "name": "t"},
            {"role": "assistant", "content": "ans1"}
        ]
    }`);
    chat.load(doc);

    auto msgs = chat.getMessages; // [system, hello, first, out-erased, ans1]
    assert(msgs.length == 5);
    msgs[3].match!((Message m) {
        assert(m.role == Role.user);
        assert(m.content.startsWith("[orphan tool response after context compression: "));
        assert(m.content.canFind("out"));
    }, (ToolMessage _) { assert(false, "the orphan must be erased"); }, (ToolResponse _) {
        assert(false, "the orphan must be erased");
    }, (VisionMessage _) {});
    assert(turnIdOf(msgs[3]) == 1); // the erasure keeps the turn stamp
    // Balanced entries stay untouched.
    msgs[4].match!((Message m) { assert(m.content == "ans1"); }, (ToolMessage _) {
    }, (ToolResponse _) {}, (VisionMessage _) {});
}
