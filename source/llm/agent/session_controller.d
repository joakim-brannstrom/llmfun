/// Staged active-session ownership for the main agent execution path.
/// Loading and recovery never replace a valid assignment before activation succeeds.
module llm.agent.session_controller;

import std.json : JSONType, JSONValue, parseJSON;
import std.typecons : Nullable;

import llm.agent.protocol;
import llm.agent.session_port;

SessionMetaSnapshot ownedSessionSnapshot(SessionMetaSnapshot source) {
    source.extra = parseJSON(source.extra.toString());
    return source;
}

SessionLoadResult ownedSessionLoad(SessionLoadResult source) {
    source.meta = ownedSessionSnapshot(source.meta);
    source.document = parseJSON(source.document.toString());
    return source;
}

ActiveSessionChanged ownedActiveSessionChanged(ActiveSessionChanged source) {
    source.session = ownedSessionSnapshot(source.session);
    return source;
}

final class AgentSessionController {
    private {
        AgentSessionPort port;
        SessionMetaSnapshot meta;
        SessionLoadResult staged;
        bool hasStaged;
        StageSuccessor stagedSuccessor;
        bool hasStagedSuccessor;
        CommandResult[string] successorStages;
        ActiveSessionChanged[string] successorActivations;
        bool dirty_;
        bool blocked_;
        string blockedError_;
        ResumeBoundary committedResume_;
    }

    this(AgentSessionPort port)
    in (port !is null) {
        this.port = port;
    }

    bool dirty() const @safe nothrow {
        return dirty_;
    }

    bool sessionBlocked() const @safe nothrow {
        return blocked_;
    }

    string blockedError() const {
        return blockedError_;
    }

    bool hasValidAssignment() const @safe nothrow {
        return !blocked_ && meta.descriptor.sessionId.length != 0
            && meta.descriptor.absolutePath.length != 0 && !meta.descriptor.writeBlocked;
    }

    SessionMetaSnapshot snapshot() {
        return ownedSessionSnapshot(meta);
    }

    SessionLoadResult stage(AgentSessionDescriptor descriptor) {
        hasStaged = false;
        staged = SessionLoadResult.init;
        hasStagedSuccessor = false;
        stagedSuccessor = StageSuccessor.init;
        if (descriptor.writeBlocked) {
            SessionLoadResult rejected;
            rejected.requested = descriptor;
            rejected.error = "session descriptor is write-blocked";
            return ownedSessionLoad(rejected);
        }
        SessionLoadResult loaded;
        try
            loaded = port.load(descriptor);
        catch (Exception e) {
            loaded = SessionLoadResult.init;
            loaded.requested = descriptor;
            loaded.error = e.msg;
        }
        return stageLoaded(loaded, descriptor);
    }

    SessionLoadResult stageFresh(AgentSessionDescriptor original) {
        hasStaged = false;
        staged = SessionLoadResult.init;
        hasStagedSuccessor = false;
        stagedSuccessor = StageSuccessor.init;
        SessionLoadResult loaded;
        try
            loaded = port.createFresh();
        catch (Exception e) {
            loaded = SessionLoadResult.init;
            loaded.requested = original;
            loaded.error = e.msg;
        }
        if (!loaded.ok())
            return ownedSessionLoad(loaded);

        auto descriptor = loaded.meta.descriptor;
        if (descriptor.sessionId.length == 0 || descriptor.absolutePath.length == 0
                || (descriptor.sessionId == original.sessionId
                    && descriptor.absolutePath == original.absolutePath)) {
            SessionLoadResult rejected;
            rejected.requested = original;
            rejected.error = "fresh session creation did not return a distinct valid descriptor";
            return ownedSessionLoad(rejected);
        }
        if (descriptor.sessionId == original.sessionId
                || descriptor.absolutePath == original.absolutePath) {
            SessionLoadResult rejected;
            rejected.requested = original;
            rejected.error = "fresh session recovery must use a distinct id and path";
            return ownedSessionLoad(rejected);
        }
        return stageLoaded(loaded, descriptor);
    }

    bool cachedSuccessorActivation(string operationId, out ActiveSessionChanged changed) {
        if (auto prior = operationId in successorActivations) {
            changed = ownedActiveSessionChanged(*prior);
            return true;
        }
        return false;
    }

    CommandResult stageSuccessor(StageSuccessor command) {
        if (command.operationId.length != 0) {
            if (auto prior = command.operationId in successorStages)
                return *prior;
        }
        CommandResult result;
        result.requestId = command.requestId;
        result.kind = CommandResultKind.failed;
        if (command.requestId.length == 0 || command.operationId.length == 0
                || !hasValidAssignment || command.expectedActiveId != meta.descriptor.sessionId
                || command.successor.sessionId.length == 0 || command.successor.absolutePath.length == 0
                || command.successor.sessionId == meta.descriptor.sessionId
                || command.successor.absolutePath == meta.descriptor.absolutePath) {
            result.error
                = "staged successor requires a valid assignment, distinct descriptor and matching active id";
            return cacheStageResult(result, command.operationId);
        }
        auto loaded = stage(command.successor);
        if (!loaded.ok()) {
            result.error = loaded.error;
            return cacheStageResult(result, command.operationId);
        }
        stagedSuccessor = command;
        stagedSuccessor.successor.sessionId = command.successor.sessionId;
        stagedSuccessor.successor.absolutePath = command.successor.absolutePath;
        hasStagedSuccessor = true;
        result.kind = CommandResultKind.succeeded;
        return cacheStageResult(result, command.operationId);
    }

    void discardStaged() @safe nothrow {
        hasStaged = false;
        staged = SessionLoadResult.init;
        hasStagedSuccessor = false;
        stagedSuccessor = StageSuccessor.init;
    }

    SessionMetaSnapshot activateStaged()
    in (hasStaged) {
        meta = ownedSessionSnapshot(staged.meta);
        reseedCommittedResume();
        dirty_ = false;
        blocked_ = false;
        blockedError_ = null;
        discardStaged();
        return snapshot();
    }

    ActiveSessionChanged activateSuccessor(ActivateSuccessor command, JSONValue delegate() currentDocument,
            void delegate(JSONValue, string) loadSession, string delegate() publishActivation)
    in (currentDocument !is null)
    in (loadSession !is null)
    in (publishActivation !is null) {
        if (command.operationId.length != 0) {
            if (auto prior = command.operationId in successorActivations)
                return ownedActiveSessionChanged(*prior);
        }
        const current = snapshot();
        if (command.requestId.length == 0 || command.operationId.length == 0 || !hasValidAssignment
                || !hasStaged || !hasStagedSuccessor || stagedSuccessor.operationId != command.operationId
                || stagedSuccessor.expectedActiveId != command.expectedActiveId
                || stagedSuccessor.successor.sessionId != command.successorId
                || command.expectedActiveId != current.descriptor.sessionId)
            return failActivation(command, current, "no matching fully staged successor");

        JSONValue rollbackDocument;
        const hadValidAssignment = hasValidAssignment;
        if (hadValidAssignment) {
            try
                rollbackDocument = currentDocument();
            catch (Exception e) {
                discardStaged();
                return failActivation(command, current,
                        "could not preserve the current session before activation: " ~ e.msg);
            }
        }

        try {
            loadSession(staged.document, staged.meta.descriptor.sessionId);
            activateStaged();
        } catch (Exception e) {
            auto activationError = e.msg;
            discardStaged();
            if (hadValidAssignment) {
                try
                    loadSession(rollbackDocument, current.descriptor.sessionId);
                catch (Exception rollbackFailure) {
                    block(current.descriptor,
                            "successor activation failed and the previous session could not be restored: "
                            ~ rollbackFailure.msg);
                    return failActivation(command, snapshot(),
                            "staged successor activation failed: " ~ activationError);
                }
            }
            return failActivation(command, current,
                    "staged successor activation failed: " ~ activationError);
        }

        ActiveSessionChanged changed;
        changed.operationId = command.operationId;
        changed.oldActiveId = current.descriptor.sessionId;
        changed.newActiveId = snapshot().descriptor.sessionId;
        changed.result.requestId = command.requestId;
        changed.result.kind = CommandResultKind.succeeded;
        changed.session = snapshot();
        try {
            auto publicationError = publishActivation();
            if (publicationError.length != 0) {
                changed.result.kind = CommandResultKind.failed;
                changed.result.error = publicationError;
            }
        } catch (Exception e) {
            changed.result.kind = CommandResultKind.failed;
            changed.result.error = e.msg;
        }
        return cacheActivationResult(changed);
    }

    SessionCommitResult renameActive(string title) {
        SessionCommitResult result;
        result.meta = snapshot();
        if (!hasValidAssignment) {
            result.error = "active rename requires a valid writable assignment";
            return result;
        }
        try {
            result = port.renameActive(meta.descriptor, title);
            if (!result.ok() || !result.changed
                    || result.meta.descriptor.sessionId != meta.descriptor.sessionId
                    || result.meta.descriptor.absolutePath != meta.descriptor.absolutePath
                    || result.meta.descriptor.writeBlocked) {
                if (result.error.length == 0)
                    result.error = "active rename returned inconsistent or unchanged metadata";
                result.changed = false;
                result.meta = snapshot();
                return result;
            }
            meta = ownedSessionSnapshot(result.meta);
            reseedCommittedResume();
            result.meta = snapshot();
        } catch (Exception e) {
            result.changed = false;
            result.error = e.msg;
            result.meta = snapshot();
        }
        return result;
    }

    void block(AgentSessionDescriptor descriptor, string error) {
        discardStaged();
        meta = SessionMetaSnapshot.init;
        meta.descriptor = descriptor;
        meta.descriptor.writeBlocked = true;
        // Seeded from the empty snapshot on purpose: a blocked assignment answers `unknown`,
        // never this value. The call keeps "every meta replacement re-seeds" unconditional.
        reseedCommittedResume();
        dirty_ = false;
        blocked_ = true;
        blockedError_ = error;
    }

    void markDirty() @safe nothrow {
        dirty_ = true;
    }

    /// The boundary as it stands on disk. `unknown` when no valid assignment is loaded.
    ResumeBoundary resumeBoundary() const @safe nothrow {
        return hasValidAssignment ? committedResume_ : ResumeBoundary.init;
    }

    /// Whether this commit would change anything: pending history, or a boundary that
    /// differs from the committed one.
    bool needsCommit(Nullable!ResumeBoundary boundary) const @safe {
        // Pending history is reported even without a writable assignment, so `commit` explains
        // the refusal instead of the caller reporting "nothing to do".
        if (dirty_)
            return true;
        if (!hasValidAssignment)
            return false;
        return knownBoundary(boundary) && boundary.get != committedResume_;
    }

    /// Empty or `unknown` `boundary` preserves the stored marker.
    PersistenceOutcome commit(JSONValue document, long nextTurn, Nullable!ResumeBoundary boundary) {
        if (!hasValidAssignment()) {
            return PersistenceOutcome(PersistenceKind.error,
                    "session is blocked or has no valid assignment", dirty_);
        }
        // An `unknown` boundary carries no opinion. The commit preserves the stored marker and
        // cannot close an open turn.
        const known = knownBoundary(boundary);
        const candidateResume = known ? boundary.get : committedResume_;
        if (!dirty_ && candidateResume == committedResume_)
            return PersistenceOutcome(PersistenceKind.noOp, null, false);
        try {
            // `meta` is adopted only on success, so a failed save leaves the committed view intact.
            auto candidate = ownedSessionSnapshot(meta);
            if (candidate.extra.type == JSONType.null_)
                candidate.extra = JSONValue.emptyObject;
            candidate.extra["next_turn_id"] = nextTurn;
            if (known)
                candidate.extra["resume"] = encodeResumeBoundary(candidateResume);
            auto saved = port.save(meta.descriptor, candidate, parseJSON(document.toString()));
            if (!saved.ok())
                return PersistenceOutcome(PersistenceKind.error, saved.error, true);
            // These two failures come after the write, so the file can already carry the new
            // marker while the committed view keeps the previous value until a later commit.
            if (!saved.changed)
                return PersistenceOutcome(PersistenceKind.error,
                        "session commit reported no write for a pending commit", true);
            if (saved.meta.descriptor.sessionId != meta.descriptor.sessionId
                    || saved.meta.descriptor.absolutePath != meta.descriptor.absolutePath
                    || saved.meta.descriptor.writeBlocked)
                return PersistenceOutcome(PersistenceKind.error,
                        "session commit changed the assigned session identity", true);
            meta = ownedSessionSnapshot(saved.meta);
            reseedCommittedResume();
            dirty_ = false;
            return PersistenceOutcome(PersistenceKind.success, null, false);
        } catch (Exception e) {
            return PersistenceOutcome(PersistenceKind.error, e.msg, true);
        }
    }

    /// Preserve-marker convenience for call sites that do not know the boundary.
    PersistenceOutcome commit(JSONValue document, long nextTurn) {
        return commit(document, nextTurn, Nullable!ResumeBoundary.init);
    }

    /// Last COMMITTED boundary. Re-seeded from `meta.extra` whenever `meta` is replaced.
    private void reseedCommittedResume() nothrow {
        committedResume_ = decodeResumeBoundary(meta.extra);
    }

    /// An empty or `unknown` boundary expresses no opinion about the marker.
    private static bool knownBoundary(Nullable!ResumeBoundary boundary) @safe {
        return !boundary.isNull && boundary.get.state != ResumeState.unknown;
    }

    private CommandResult cacheStageResult(CommandResult result, string operationId) {
        if (operationId.length != 0)
            successorStages[operationId] = result;
        return result;
    }

    private ActiveSessionChanged cacheActivationResult(ActiveSessionChanged changed) {
        auto stored = ownedActiveSessionChanged(changed);
        if (stored.operationId.length != 0)
            successorActivations[stored.operationId] = stored;
        return ownedActiveSessionChanged(stored);
    }

    private ActiveSessionChanged failActivation(ActivateSuccessor command,
            SessionMetaSnapshot current, string error) {
        ActiveSessionChanged changed;
        changed.operationId = command.operationId;
        changed.oldActiveId = current.descriptor.sessionId;
        changed.result = CommandResult(command.requestId, CommandResultKind.failed, error);
        changed.session = current;
        return cacheActivationResult(changed);
    }

    private SessionLoadResult stageLoaded(SessionLoadResult loaded,
            AgentSessionDescriptor descriptor) {
        if (!loaded.ok())
            return ownedSessionLoad(loaded);
        if (loaded.meta.descriptor.sessionId != descriptor.sessionId
                || loaded.meta.descriptor.absolutePath != descriptor.absolutePath
                || loaded.meta.descriptor.writeBlocked) {
            SessionLoadResult rejected;
            rejected.requested = descriptor;
            rejected.error = "session load returned an inconsistent or write-blocked descriptor";
            return ownedSessionLoad(rejected);
        }
        loaded = ownedSessionLoad(loaded);
        staged = loaded;
        hasStaged = true;
        return ownedSessionLoad(loaded);
    }
}
