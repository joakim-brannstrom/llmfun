/// `SessionStore`: persistent storage for chat sessions, one JSON file per
/// session under a directory. The store keeps no in-memory cache; all
/// operations read from or write to the filesystem.
module llm.session.store;

import logger = std.logger;
import std.algorithm : canFind, map, sort;
import std.conv : text;
import std.datetime : Clock;
import std.digest : toHexString;
import std.digest.sha : sha256Of;
import std.file : dirEntries, exists, isFile, readText, stdRemove = remove,
    stdRename = rename, SpanMode, mkdirRecurse;
import std.json : JSONValue, parseJSON, JSONType, JSONOptions;
import std.path : buildPath, baseName;
import std.range : take;
import std.stdio : File;
import std.string : representation, strip;
import std.uni : byCodePoint, byGrapheme, isControl;

import my.optional : Optional, none, some, hasValue, orElse;
import my.path : AbsolutePath, Path;

import llm.session.types : KnownHeaderKeys, PreviewMaxChars, SessionFile,
    SessionId, SessionMeta, Sha256, generateDateTitle, generateId, isValidId;
import llm.utility : getValue;

/** Log a warning safely: the nested catch keeps `@safe nothrow` logging
 * from aborting the surrounding operation (AGENTS.md error-handling rule). */
private void safeWarn(Args...)(string fmt, Args args) @safe nothrow {
    try {
        logger.warningf(fmt, args);
    } catch (Exception) {
    }
}

enum SessionDeleteStatus {
    deleted,
    notFound,
    failed
}

struct SessionDeleteResult {
    SessionDeleteStatus status;
    string error;
}

private struct StoredDocument {
    JSONValue document;
    Sha256 documentRevision;
}

/** Persistent store for chat session files.
 *
 * The store keeps no in-memory cache; all operations read from or write
 * to the filesystem. Each session is one JSON file under `chatDir`.
 *
 * Thread safety: single writer (the agent thread); no locking needed.
 */
class SessionStore {
    private AbsolutePath chatDir;

    /** Create a session store for the given directory.
     *
     * Creates the directory if it does not exist. Sweeps stale `.tmp` files
     * left by previous crashes. The directory is resolved to an
     * absolute path so all operations stay independent of the CWD.
     *
     * Params:
     *   chatDir = path to the chat sessions directory
     *
     * Throws: `Exception` if the directory cannot be created or is unusable
     */
    this(Path chatDir) {
        this.chatDir = chatDir.AbsolutePath;

        if (!this.chatDir.exists) {
            mkdirRecurse(chatDir.toString);
        }

        // Verify the directory is usable
        if (!this.chatDir.exists) {
            throw new Exception(i"Cannot create session directory: $(chatDir)".text);
        }

        sweepStaleTmpFiles();
    }

    /** Absolute path of the session file for an id (no format check - callers
     * validate). The active-session adapter uses this canonical mapping when
     * constructing trusted descriptors. */
    AbsolutePath filePathFor(SessionId id) @safe {
        return AbsolutePath(buildPath(chatDir.toString, id.get ~ ".json"));
    }

    /** Sweep stale `.tmp` files from the chat directory. */
    private void sweepStaleTmpFiles() {
        foreach (entry; dirEntries(chatDir, "*.json.tmp", SpanMode.shallow)) {
            auto name = entry.name.baseName;
            try {
                stdRemove(entry.name);
                logger.tracef("Removed stale tmp file: %s", name);
            } catch (Exception e) {
                safeWarn("Failed to remove stale tmp file '%s': %s", name, e.msg);
            }
        }
    }

    /** Get the messages array from a JSON document, defaulting to empty array. */
    private JSONValue getMessagesArray(JSONValue doc) @trusted {
        if (doc.type == JSONType.object && "messages" in doc.object) {
            auto msgs = doc["messages"];
            if (msgs.type == JSONType.array) {
                return msgs;
            }
        }
        // Return an explicit empty array JSONValue
        JSONValue emptyArr;
        emptyArr.array = [];
        return emptyArr;
    }

    /** Compute messageCount, userMessageCount, and preview from messages array.
     *
     * The preview is the LATEST real user query with non-empty string content
     * (a later real query with empty content keeps the earlier preview - an
     * empty query contributes nothing to display). `userMessageCount` counts
     * every `role == "user"` entry, harness nudges included.
     */
    private void computeCountsAndPreview(JSONValue doc, ref SessionMeta meta) @trusted {
        import llm.chat : isUserQuerySaveData;

        size_t msgCount = 0;
        size_t userMsgCount = 0;
        string previewStr;

        auto msgs = getMessagesArray(doc);
        foreach (entry; msgs.array) {
            msgCount++;

            if (entry.type != JSONType.object)
                continue;

            auto role = getValue!(string)(entry, v => v["role"].str, "");
            if (role != "user")
                continue;

            userMsgCount++;

            auto content = getValue!(string)(entry, v => v["content"].str, "");
            if (content.length == 0)
                continue;
            auto saveData = getValue!JSONValue(entry, v => v["save_data"], JSONValue.init);
            if (!isUserQuerySaveData(saveData))
                continue;

            previewStr = truncatePreview(content);
        }

        meta.messageCount = msgCount;
        meta.userMessageCount = userMsgCount;
        meta.preview = previewStr;
    }

    // First PreviewMaxChars graphemes; newlines, tabs, and control bytes
    // normalized to spaces so the preview is always a single line.
    private string truncatePreview(string content) @safe {
        return content.byGrapheme.take(PreviewMaxChars)
            .byCodePoint.map!(c => isControl(c) ? ' ' : c).text;
    }

    /** Parse the header fields and compute counts/preview from a JSON document.
     *
     * Extracts known header keys (title, createdAt, updatedAt), preserves
     * unknown keys in `extra`, and computes messageCount/
     * userMessageCount/preview from the messages array.
     */
    private SessionMeta parseHeader(SessionId sessionId, JSONValue doc) @trusted {
        auto meta = SessionMeta();
        meta.id = sessionId;

        meta.title = getValue!(string)(doc, v => v["title"].str, "");
        if (meta.title.strip.length == 0) {
            meta.title = generateDateTitle();
        }
        meta.createdAt = getValue!long(doc, v => v["createdAt"].integer, 0L);
        meta.updatedAt = getValue!long(doc, v => v["updatedAt"].integer, meta.createdAt);

        computeCountsAndPreview(doc, meta);

        if (doc.type == JSONType.object) {
            JSONValue extraObj;
            foreach (key, val; doc.object) {
                if (!canFind(KnownHeaderKeys, key)) {
                    extraObj[key] = val;
                }
            }
            if (extraObj.type == JSONType.object && extraObj.object.length > 0) {
                meta.extra = extraObj;
            }
        }

        return meta;
    }

    /** Read the persisted text and parsed document as one revision pair. */
    private Optional!StoredDocument readFile(SessionId id) @safe {
        auto filePath = filePathFor(id);
        try {
            if (!exists(filePath)) {
                return none!StoredDocument();
            }
            auto content = readText(filePath);
            return some(StoredDocument(parseJSON(content), revisionOf(content)));
        } catch (Exception e) {
            safeWarn("Corrupt session file '%s': %s", id.get, e.msg);
            return none!StoredDocument();
        }
    }

    private static Sha256 revisionOf(string content) @safe {
        return Sha256(content.representation.sha256Of.toHexString.idup);
    }

    /** Atomic write: write to tmp file then rename (same pattern as Agent.saveHistory). */
    private void atomicWrite(SessionId id, string content) @safe {
        auto filePath = filePathFor(id);
        auto tmpPath = filePath.toString ~ ".tmp";
        {
            auto f = File(tmpPath, "w");
            f.write(content);
        }
        stdRename(tmpPath, filePath.toString);
    }

    /** Build the session file document: meta.extra + header + messages. */
    private JSONValue buildSessionDoc(SessionMeta meta, long updatedAt, JSONValue messages) @trusted {
        JSONValue outDoc;

        if (meta.extra.type == JSONType.object) {
            foreach (key, val; meta.extra.object) {
                outDoc[key] = val;
            }
        }

        outDoc["title"] = meta.title;
        outDoc["createdAt"] = meta.createdAt;
        outDoc["updatedAt"] = updatedAt;
        outDoc["messages"] = messages;
        return outDoc;
    }

    /** Serialize a session document to the canonical pretty-printed form. */
    private static string serializeDoc(JSONValue doc) @safe {
        return doc.toPrettyString(JSONOptions.doNotEscapeSlashes);
    }

    /** Create a new session with a generated id and date title.
     *
     * Generates an id in the standard format, sets title to local date, creates with
     * createdAt == updatedAt == now, and writes the file immediately with
     * messages: [].
     *
     * Returns: the metadata of the newly created session
     */
    SessionMeta create() @trusted {
        auto now = Clock.currTime().toUnixTime();

        auto id = generateId((SessionId candidate) {
            return exists(filePathFor(candidate));
        });

        auto meta = SessionMeta();
        meta.id = id;
        meta.title = generateDateTitle();
        meta.createdAt = now;
        meta.updatedAt = now;

        JSONValue messages;
        messages.array = [];
        auto doc = buildSessionDoc(meta, now, messages);
        auto content = serializeDoc(doc);
        atomicWrite(id, content);
        meta.documentRevision = revisionOf(content);

        return meta;
    }

    /** Load a session by id.
     *
     * Returns none if id fails validation, file is missing, or corrupt.
     */
    Optional!SessionFile load(SessionId id) @safe {
        if (!isValidId(id)) {
            safeWarn("Invalid session id format: '%s'", id.get);
            return none!SessionFile();
        }

        auto docOpt = readFile(id);
        if (!hasValue(docOpt)) {
            return none!SessionFile();
        }

        auto stored = orElse(docOpt, StoredDocument());
        auto meta = parseHeader(id, stored.document);
        meta.documentRevision = stored.documentRevision;

        auto sf = SessionFile();
        sf.meta = meta;
        sf.doc = stored.document;
        return some(sf);
    }

    /** Whether the store holds a session file for the id (no format check -
     * callers validate). */
    bool has(SessionId id) @safe {
        return filePathFor(id).exists;
    }

    /** Save a session, bumping updatedAt and recomputing counts/preview.
     *
     * `doc` contributes only `messages[]`; the header is rebuilt from
     * `meta.extra` + title/createdAt + updatedAt: now. Returns the updated
     * meta with recomputed counts/preview. If `doc["messages"]` is missing,
     * treats it as []. An invalid id returns meta unchanged with a warning.
     */
    SessionMeta save(SessionId id, SessionMeta meta, JSONValue doc) @safe {
        if (!isValidId(id)) {
            safeWarn("Invalid session id format, skipping save: '%s'", id.get);
            return meta;
        }

        auto now = Clock.currTime().toUnixTime();

        // Copy messages from doc (only doc["messages"])
        auto outDoc = buildSessionDoc(meta, now, getMessagesArray(doc));

        // Recompute counts/preview
        meta = parseHeader(id, outDoc);
        meta.updatedAt = now;

        auto content = serializeDoc(outDoc);
        atomicWrite(id, content);
        meta.documentRevision = revisionOf(content);

        return meta;
    }

    SessionDeleteResult removeChecked(SessionId id) @safe {
        SessionDeleteResult result;
        if (!isValidId(id)) {
            result.status = SessionDeleteStatus.failed;
            result.error = "invalid session id";
            return result;
        }
        auto filePath = filePathFor(id);
        if (!exists(filePath)) {
            result.status = SessionDeleteStatus.notFound;
            return result;
        }
        if (!isFile(filePath.toString())) {
            result.status = SessionDeleteStatus.failed;
            result.error = "session path is not a regular file";
            return result;
        }
        try {
            stdRemove(filePath);
            result.status = SessionDeleteStatus.deleted;
        } catch (Exception e) {
            result.status = SessionDeleteStatus.failed;
            result.error = e.msg;
        }
        return result;
    }

    /** Remove a session file by id.
     *
     * No-op (silent) if the file does not exist. An invalid id is ignored
     * with a warning.
     */
    void remove(SessionId id) @safe {
        if (!isValidId(id)) {
            safeWarn("Invalid session id format for remove: '%s'", id.get);
            return;
        }
        auto result = removeChecked(id);
        if (result.status == SessionDeleteStatus.failed)
            safeWarn("Failed to remove session '%s': %s", id.get, result.error);
    }

    /** Remove every listed session with no user messages, except `keep`.
     *
     * Built on `list()`: corrupt/invalid files are never candidates.
     * Per-file best effort - `remove` already swallows errors with
     * `safeWarn`. The active session is never removed, even when empty
     * A session with assistant/tool messages but no user messages
     * IS swept (it matches "no user messages").
     *
     * Params:
     *   keep = id of the session to exempt (the active session)
     *
     * Returns: the ids whose files were actually removed (for logging/tests)
     */
    SessionId[] sweepEmptySessions(SessionId keep) @safe {
        SessionId[] removed;

        foreach (s; list()) {
            if (s.userMessageCount == 0 && s.id != keep) {
                remove(s.id);
                // Only report ids whose file is really gone: remove() can
                // swallow a delete failure (safeWarn), and the return value
                // feeds the exit log - listing a still-existing file would
                // overstate the sweep.
                if (!exists(filePathFor(s.id))) {
                    removed ~= s.id;
                }
            }
        }

        return removed;
    }

    /** Rename a session title.
     *
     * Updates the header title only, resaves, preserves updatedAt.
     * Returns none on empty title, unknown id, or invalid id.
     */
    Optional!SessionMeta rename(SessionId id, string newTitle) @safe {
        if (newTitle.strip.length == 0) {
            safeWarn("Rename rejected: empty title");
            return none!SessionMeta();
        }
        if (!isValidId(id)) {
            safeWarn("Invalid session id format for rename: '%s'", id.get);
            return none!SessionMeta();
        }

        auto loadOpt = load(id);
        if (!hasValue(loadOpt)) {
            safeWarn("Rename failed: session '%s' not found", id.get);
            return none!SessionMeta();
        }

        auto sf = orElse(loadOpt, SessionFile());
        sf.meta.title = newTitle.strip;

        auto outDoc = buildSessionDoc(sf.meta, sf.meta.updatedAt, getMessagesArray(sf.doc));
        auto content = serializeDoc(outDoc);
        try {
            atomicWrite(id, content);
        } catch (Exception e) {
            safeWarn("Rename save failed for '%s': %s", id.get, e.msg);
            return none!SessionMeta();
        }
        sf.meta.documentRevision = revisionOf(content);

        return some(sf.meta);
    }

    /** Clone a session: one JSON read, one JSON write under a freshly generated id.
     *
     * Returns: none on invalid/unknown id or a failed write; the original file
     * is untouched in every case.
     */
    Optional!SessionMeta clone(SessionId id) @trusted {
        if (!isValidId(id)) {
            safeWarn("Invalid session id format for clone: '%s'", id.get);
            return none!SessionMeta();
        }

        auto loadOpt = load(id);
        if (!hasValue(loadOpt)) {
            safeWarn("Clone failed: session '%s' not found", id.get);
            return none!SessionMeta();
        }

        auto sf = orElse(loadOpt, SessionFile());

        auto now = Clock.currTime().toUnixTime();
        auto cloneId = generateId((SessionId candidate) {
            return exists(filePathFor(candidate));
        });

        auto meta = SessionMeta();
        meta.id = cloneId;
        meta.title = sf.meta.title;
        meta.createdAt = sf.meta.createdAt;
        meta.updatedAt = now;
        // Unknown header keys must survive the clone like they survive
        // rename()/save() round-trips (parseHeader parked them in extra).
        meta.extra = sf.meta.extra;

        auto outDoc = buildSessionDoc(meta, now, getMessagesArray(sf.doc));
        auto content = serializeDoc(outDoc);
        try {
            atomicWrite(cloneId, content);
        } catch (Exception e) {
            safeWarn("Clone save failed for '%s': %s", cloneId.get, e.msg);
            return none!SessionMeta();
        }

        // Recompute counts/preview from the written document (the save path).
        auto cloneMeta = parseHeader(cloneId, outDoc);
        cloneMeta.documentRevision = revisionOf(content);
        return some(cloneMeta);
    }

    /** List all sessions, sorted by updatedAt descending (ties: id descending).
     *
     * Scans *.json files in chatDir, parses header keys and computes
     * messageCount/userMessageCount/preview from the messages array.
     * Corrupt files are skipped with a warning, never thrown.
     */
    SessionMeta[] list() @trusted {
        SessionMeta[] result;

        foreach (entry; dirEntries(chatDir, "*.json", SpanMode.shallow)) {
            auto fileName = baseName(entry.name); // e.g. "20250101-120000-abcd.json"

            // Guard against filenames too short to contain ".json" extension
            if (fileName.length < 6) {
                safeWarn("Skipping file with suspiciously short name: '%s'", fileName);
                continue;
            }
            auto idStr = fileName[0 .. $ - 5]; // strip ".json"
            auto id = SessionId(idStr);

            if (!isValidId(id)) {
                safeWarn("Skipping file with invalid id: '%s'", fileName);
                continue;
            }

            auto docOpt = readFile(id);
            if (!hasValue(docOpt)) {
                continue; // already warned in readFile
            }

            auto stored = orElse(docOpt, StoredDocument());
            auto meta = parseHeader(id, stored.document);
            meta.documentRevision = stored.documentRevision;
            result ~= meta;
        }

        // Sort by updatedAt descending; break ties by id descending so the
        // order (and /sessions numbering) is deterministic across runs.
        result.sort!((a, b) => a.updatedAt > b.updatedAt || (a.updatedAt == b.updatedAt
                && a.id > b.id));

        return result;
    }
}
