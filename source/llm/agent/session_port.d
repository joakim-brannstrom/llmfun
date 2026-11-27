/// Synchronous active-session storage contract used by an agent execution owner.
/// Trusted descriptors identify files without exposing concrete application stores.
module llm.agent.session_port;

import std.json : JSONValue;
import llm.session.types : Sha256;

/// Trusted application-owned identity and location of one session file.
struct AgentSessionDescriptor {
    string sessionId;
    string absolutePath;
    bool writeBlocked;
}

/// Value-owned session metadata exchanged across the agent boundary.
struct SessionMetaSnapshot {
    AgentSessionDescriptor descriptor;
    Sha256 documentRevision;
    string title;
    long createdAt;
    long updatedAt;
    size_t messageCount;
    size_t userMessageCount;
    string preview;
    JSONValue extra;
}

/// A staged session load, where a failure never authorizes replacing the current assignment.
struct SessionLoadResult {
    AgentSessionDescriptor requested;
    SessionMetaSnapshot meta;
    JSONValue document;
    string error;

    bool ok() const @safe pure nothrow @nogc {
        return error.length == 0;
    }
}

/// The result of one attempted metadata or document commit.
struct SessionCommitResult {
    SessionMetaSnapshot meta;
    bool changed;
    string error;

    bool ok() const @safe pure nothrow @nogc {
        return error.length == 0;
    }
}

/// Session operations execute synchronously on the owning agent's execution path.
interface AgentSessionPort {
    SessionLoadResult load(AgentSessionDescriptor descriptor);
    SessionCommitResult save(AgentSessionDescriptor descriptor,
            SessionMetaSnapshot current, JSONValue document);
    SessionCommitResult renameActive(AgentSessionDescriptor descriptor, string title);
    SessionLoadResult createFresh();
}
