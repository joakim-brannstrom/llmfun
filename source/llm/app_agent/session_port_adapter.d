/// Adapts canonical `SessionStore` files to the agent-owned session port.
/// The supplied path remains descriptive, and store-validated ids select all file operations.
module llm.app_agent.session_port_adapter;

import std.algorithm : filter;
import std.array : array;
import std.conv : text;
import std.json : JSONType, JSONValue, parseJSON;

import my.optional : hasValue, orElse;
import my.path : Path;

import llm.agent.session_port : AgentSessionDescriptor, AgentSessionPort,
    SessionCommitResult, SessionLoadResult, SessionMetaSnapshot;
import llm.session.store : SessionStore;
import llm.session.types : SessionFile, SessionId, SessionMeta, isValidId;

/// Owns the store used for assigned active-session operations on one execution path.
final class SessionPortAdapter : AgentSessionPort {
    private SessionStore store_;

    this(Path chatDir) {
        store_ = new SessionStore(chatDir);
    }

    override SessionLoadResult load(AgentSessionDescriptor descriptor) @safe {
        SessionLoadResult result;
        result.requested = descriptor;

        auto id = SessionId(descriptor.sessionId);
        if (!isValidId(id)) {
            result.error = i"Invalid session id: $(descriptor.sessionId)".text;
            return result;
        }

        try {
            auto loaded = store_.load(id);
            if (!hasValue(loaded)) {
                result.error = loadError(id);
                return result;
            }

            auto session = orElse(loaded, SessionFile.init);
            result.meta = toSnapshot(session.meta, descriptor);
            result.document = ownedJson(session.doc);
        } catch (Exception e) {
            result.meta = SessionMetaSnapshot.init;
            result.document = JSONValue.init;
            result.error = e.msg;
        }
        return result;
    }

    override SessionCommitResult save(AgentSessionDescriptor descriptor,
            SessionMetaSnapshot current, JSONValue document) @safe {
        SessionCommitResult result;
        try {
            result.meta = ownedSnapshot(current);

            if (descriptor.writeBlocked) {
                result.error = i"Session is write-blocked: $(descriptor.sessionId)".text;
                return result;
            }

            auto id = SessionId(descriptor.sessionId);
            if (!isValidId(id)) {
                result.error = i"Invalid session id: $(descriptor.sessionId)".text;
                return result;
            }

            auto doc = ownedJson(document);
            stripSystemMessages(doc);
            auto saved = store_.save(id, toStoreMeta(current, id), doc);
            result.meta = toSnapshot(saved, descriptor);
            result.changed = true;
        } catch (Exception e) {
            result.changed = false;
            result.error = e.msg;
        }
        return result;
    }

    override SessionCommitResult renameActive(AgentSessionDescriptor descriptor, string title) @safe {
        SessionCommitResult result;

        if (descriptor.writeBlocked) {
            result.error = i"Session is write-blocked: $(descriptor.sessionId)".text;
            return result;
        }

        auto id = SessionId(descriptor.sessionId);
        if (!isValidId(id)) {
            result.error = i"Invalid session id: $(descriptor.sessionId)".text;
            return result;
        }

        try {
            auto renamed = store_.rename(id, title);
            if (!hasValue(renamed)) {
                result.error = i"Cannot rename session: $(descriptor.sessionId)".text;
                return result;
            }
            result.meta = toSnapshot(orElse(renamed, SessionMeta.init), descriptor);
            result.changed = true;
        } catch (Exception e) {
            result.changed = false;
            result.error = e.msg;
        }
        return result;
    }

    override SessionLoadResult createFresh() @safe {
        SessionLoadResult result;
        try {
            auto created = store_.create();
            return load(descriptorFor(created.id));
        } catch (Exception e) {
            result.error = e.msg;
            return result;
        }
    }

    private AgentSessionDescriptor descriptorFor(SessionId id) @safe {
        AgentSessionDescriptor descriptor;
        descriptor.sessionId = id.get;
        descriptor.absolutePath = store_.filePathFor(id).toString;
        return descriptor;
    }

    private static string loadError(SessionId id) @safe {
        return i"Cannot load session '$(id.get)' (not found or corrupt)".text;
    }

    private static JSONValue ownedJson(JSONValue value) @safe {
        return parseJSON(value.toString());
    }

    private static SessionMetaSnapshot ownedSnapshot(SessionMetaSnapshot value) @safe {
        value.extra = ownedJson(value.extra);
        return value;
    }

    private static void stripSystemMessages(ref JSONValue document) @trusted {
        if (document.type != JSONType.object || "messages" !in document.object
                || document["messages"].type != JSONType.array) {
            return;
        }

        auto messages = document["messages"].array.filter!(entry => entry.type != JSONType.object
                || "role" !in entry.object || entry["role"].str != "system").array;
        document["messages"] = messages;
    }

    private static SessionMeta toStoreMeta(SessionMetaSnapshot current, SessionId id) @safe {
        SessionMeta meta;
        meta.id = id;
        meta.title = current.title;
        meta.createdAt = current.createdAt;
        meta.updatedAt = current.updatedAt;
        meta.messageCount = current.messageCount;
        meta.userMessageCount = current.userMessageCount;
        meta.preview = current.preview;
        meta.extra = ownedJson(current.extra);
        return meta;
    }

    private static SessionMetaSnapshot toSnapshot(SessionMeta meta,
            AgentSessionDescriptor descriptor) @safe {
        SessionMetaSnapshot snapshot;
        snapshot.descriptor = descriptor;
        snapshot.documentRevision = meta.documentRevision;
        snapshot.title = meta.title;
        snapshot.createdAt = meta.createdAt;
        snapshot.updatedAt = meta.updatedAt;
        snapshot.messageCount = meta.messageCount;
        snapshot.userMessageCount = meta.userMessageCount;
        snapshot.preview = meta.preview;
        snapshot.extra = ownedJson(meta.extra);
        return snapshot;
    }
}
