/// Shell-side selection coalescing and acknowledged active-session state.
/// Session bodies are loaded and committed only by the agent through its session port.
module llm.app_agent.actor_session_host;

import core.atomic : atomicFetchAdd;
import logger = std.logger;
import std.conv : text;
import std.datetime : Duration;
import std.json : parseJSON;

import my.actor : WeakAddress, dynSend;
import my.optional : hasValue, orElse;

import llm.agent.protocol;
import llm.agent.session_controller : ownedActiveSessionChanged, ownedSessionSnapshot;
import llm.agent.session_port;
import llm.session.store : SessionDeleteResult, SessionDeleteStatus, SessionStore;
import llm.session.types : SessionId, SessionMeta, isValidId;

interface ActorSessionRequestPort {
    void send(AssignSession request);
}

interface ActorActiveSessionRequestPort {
    void send(StageSuccessor request);
    void send(ActivateSuccessor request);
    void send(RecoverActiveDelete request);
    void send(RenameActive request);
    void send(SetActivePin request);
}

struct ActorSessionAckTimeout {
    uint attempt;
    string operationId;
    string requestId;
}

final class ActorAgentSessionRequestPort : ActorSessionRequestPort, ActorActiveSessionRequestPort {
    private WeakAddress destination;

    this(WeakAddress destination)
    in (!destination.empty) {
        this.destination = destination;
    }

    override void send(AssignSession request) {
        scope (exit)
            request = AssignSession.init;
        dynSend(destination, "assignSession", request);
    }

    override void send(StageSuccessor request) {
        scope (exit)
            request = StageSuccessor.init;
        dynSend(destination, "stageSuccessor", request);
    }

    override void send(ActivateSuccessor request) {
        scope (exit)
            request = ActivateSuccessor.init;
        dynSend(destination, "activateSuccessor", request);
    }

    override void send(RecoverActiveDelete request) {
        scope (exit)
            request = RecoverActiveDelete.init;
        dynSend(destination, "recoverActiveDelete", request);
    }

    override void send(RenameActive request) {
        scope (exit)
            request = RenameActive.init;
        dynSend(destination, "renameActive", request);
    }

    override void send(SetActivePin request) {
        scope (exit)
            request = SetActivePin.init;
        dynSend(destination, "setActivePin", request);
    }
}

enum ActiveDeleteOutcome {
    succeeded,
    failed,
    timedOut,
    partial
}

struct ActiveDeleteResult {
    string operationId;
    string oldActiveId;
    string newActiveId;
    ActiveDeleteOutcome outcome;
    string error;
    bool oldDeleted;
    SessionMetaSnapshot session;
}

struct ActiveMetadataResult {
    bool pinChange;
    bool pinned;
    string operationId;
    CommandResult result;
    SessionMetaSnapshot session;
    bool stateSaved;
}

struct ActorSessionHostCallbacks {
    void delegate(string) notice;
    string delegate(string) persistSelected;
    string delegate(SessionId, bool) persistPin;
    void delegate(SessionMetaSnapshot) metadata;
    void delegate() refreshSidebar;
    bool delegate() executionActive;
    bool delegate() displayActive;
    void delegate(ActiveDeleteResult) deleteResult;
    void delegate(ActiveMetadataResult) metadataResult;
    void delegate(ActorSessionAckTimeout, Duration) scheduleAck;
}

private enum DeletePhase {
    none,
    staging,
    activating,
    recovering
}

private struct ActiveDeleteOperation {
    string operationId;
    string oldActiveId;
    AgentSessionDescriptor successor;
    StageSuccessor stageRequest;
    ActivateSuccessor activateRequest;
    RecoverActiveDelete recoveryRequest;
    DeletePhase phase;
    uint attempts;
    bool activationAttempted;
    bool activationAcknowledged;
    bool selectedStateAcknowledged;
    bool oldDeleteConfirmed;
}

private struct CompletedDelete {
    ActiveDeleteResult result;
    StageSuccessor stageRequest;
    ActivateSuccessor activateRequest;
    RecoverActiveDelete recoveryRequest;
    bool activationAttempted;
    bool activationAcknowledged;
    bool selectedStateAcknowledged;
    bool oldDeleteConfirmed;
}

final class ActorSessionHost {
    ActorSessionHostCallbacks callbacks;

    private {
        ActorSessionRequestPort requests;
        SessionStore store;
        SessionMetaSnapshot current;
        bool hasCurrent;
        AgentSessionDescriptor pending;
        bool hasPending;
        string pendingError;
        AssignSession inflight;
        bool hasInflight;
        bool stopped;
        string lastPersistedId;
        ulong sequence;
        string instanceId;
        string completionRunId;
        string completionTerminalId;
        bool hasCompletion;
        bool terminalCanSwitch;
        bool viewSettled;
        string viewError;
        ActiveDeleteOperation activeDelete;
        bool hasActiveDelete;
        CompletedDelete[string] completedDeletes;
        string metadataOperationId;
        bool hasMetadataOperation;
        RenameActive renameRequest;
        SetActivePin pinRequest;
        bool metadataIsPin;
        uint metadataAttempts;
        ActiveDeleteResult lastDeleteResult_;
        bool hasLastDeleteResult;
        ActiveMetadataResult lastMetadataResult_;
        bool hasLastMetadataResult;
    }

    this(ActorSessionRequestPort requests, SessionStore store,
            ActorSessionHostCallbacks callbacks = ActorSessionHostCallbacks.init)
    in (requests !is null)
    in (store !is null) {
        this.requests = requests;
        this.store = store;
        this.callbacks = callbacks;
        instanceId = (atomicFetchAdd(sessionHostInstanceSequence, 1) + 1).text;
    }

    bool select(SessionId id) {
        if (stopped || !isValidId(id))
            return rejected("Invalid session selection");
        if (hasActiveDelete || hasMetadataOperation)
            return rejected("A session operation is already in progress");
        AgentSessionDescriptor descriptor;
        descriptor.sessionId = id.get;
        descriptor.absolutePath = store.filePathFor(id).toString;
        queue(descriptor);
        return true;
    }

    bool create() {
        if (stopped)
            return false;
        if (hasActiveDelete || hasMetadataOperation)
            return rejected("A session operation is already in progress");
        try
            return select(store.create().id);
        catch (Exception e) {
            notify("Cannot create session: " ~ e.msg);
            return false;
        }
    }

    bool clone(SessionId source) {
        if (stopped)
            return false;
        if (hasActiveDelete || hasMetadataOperation)
            return rejected("A session operation is already in progress");
        try {
            auto created = store.clone(source);
            if (!hasValue(created)) {
                notify("Cannot clone the selected session");
                return false;
            }
            return select(orElse(created, SessionMeta.init).id);
        } catch (Exception e) {
            notify("Cannot clone session: " ~ e.msg);
            return false;
        }
    }

    bool deleteActive(SessionId id) {
        if (stopped || !isValidId(id) || !hasCurrent || current.descriptor.sessionId != id.get)
            return rejected("Invalid active session deletion");
        if (hasActiveDelete || hasMetadataOperation || hasInflight || hasPending)
            return rejected(
                    "Another session operation is in progress; active deletion was not started");
        if (sessionMutationBlocked) {
            notify(
                    "Active session deletion was ignored while execution or a pipeline display is active.");
            return false;
        }
        auto activeRequests = cast(ActorActiveSessionRequestPort) requests;
        if (activeRequests is null)
            return rejected("Active session request transport is unavailable");

        AgentSessionDescriptor successor;
        try {
            auto remaining = store.list();
            auto fallbackId = AgentAppSessionFallback.pick(remaining, id);
            SessionId fallback = fallbackId;
            if (fallbackId.length == 0)
                fallback = store.create().id;
            if (fallback == id || !isValidId(fallback))
                return rejected("Active deletion requires a distinct valid successor");
            successor.sessionId = fallback.get;
            successor.absolutePath = store.filePathFor(fallback).toString;
        } catch (Exception e) {
            notify("Active session deletion could not choose a successor: " ~ e.msg);
            return false;
        }

        activeDelete.operationId = nextRequestId("delete");
        activeDelete.oldActiveId = id.get;
        activeDelete.successor = successor;
        activeDelete.stageRequest.requestId = activeDelete.operationId ~ "-stage";
        activeDelete.stageRequest.operationId = activeDelete.operationId;
        activeDelete.stageRequest.expectedActiveId = activeDelete.oldActiveId;
        activeDelete.stageRequest.successor = successor;
        activeDelete.activateRequest.requestId = activeDelete.operationId ~ "-activate";
        activeDelete.activateRequest.operationId = activeDelete.operationId;
        activeDelete.activateRequest.expectedActiveId = activeDelete.oldActiveId;
        activeDelete.activateRequest.successorId = successor.sessionId;
        hasActiveDelete = true;
        sendStage();
        return true;
    }

    bool renameActive(string title) {
        if (stopped || !beginMetadataAllowed)
            return rejected("Active rename is unavailable during another session operation");
        if (title.length == 0)
            return rejected("Active rename requires a non-empty title");
        if (callbacks.displayActive !is null && callbacks.displayActive())
            return rejected("Active rename was ignored during a pipeline display");
        if (cast(ActorActiveSessionRequestPort) requests is null)
            return rejected("Active metadata request transport is unavailable");
        metadataOperationId = nextRequestId("rename");
        renameRequest = RenameActive(metadataOperationId, title);
        metadataIsPin = false;
        hasMetadataOperation = true;
        sendMetadata();
        return true;
    }

    bool setActivePin(bool pinned) {
        if (stopped || !beginMetadataAllowed)
            return rejected("Active pin is unavailable during another session operation");
        if (callbacks.displayActive !is null && callbacks.displayActive())
            return rejected("Active pin was ignored during a pipeline display");
        if (cast(ActorActiveSessionRequestPort) requests is null)
            return rejected("Active metadata request transport is unavailable");
        metadataOperationId = nextRequestId("pin");
        pinRequest = SetActivePin(metadataOperationId, pinned);
        metadataIsPin = true;
        hasMetadataOperation = true;
        sendMetadata();
        return true;
    }

    bool commandResult(CommandResult result) {
        if (stopped || !hasActiveDelete || activeDelete.phase != DeletePhase.staging
                || result.requestId != activeDelete.stageRequest.requestId)
            return false;
        cancelAck(activeDelete.stageRequest.requestId);
        if (result.kind != CommandResultKind.succeeded) {
            finishDelete(ActiveDeleteOutcome.failed,
                    "successor was not staged; the current session was not deleted: " ~ result
                        .error);
            return true;
        }
        sendActivate();
        return true;
    }

    bool activeSessionChanged(ActiveSessionChanged changed) {
        changed = ownedActiveSessionChanged(changed);
        if (stopped)
            return false;
        if (hasMetadataOperation && changed.operationId == metadataOperationId) {
            completeMetadata(changed);
            return true;
        }
        if (hasActiveDelete && changed.operationId == activeDelete.operationId
                && (activeDelete.phase == DeletePhase.activating
                    || activeDelete.phase == DeletePhase.recovering))
            return activationChanged(changed);
        if (hasInflight && changed.operationId == inflight.requestId)
            return assignmentChanged(changed);
        return false;
    }

    bool ackTimeout(ActorSessionAckTimeout timeout) {
        if (stopped)
            return false;
        if (hasMetadataOperation && timeout.operationId == metadataOperationId
                && timeout.requestId == metadataOperationId && timeout.attempt == metadataAttempts) {
            if (metadataAttempts >= RequiredAckAttempts) {
                finishMetadata(CommandResultKind.timedOut,
                        "active metadata acknowledgment timed out; no global pin change was acknowledged");
            } else {
                sendMetadata();
            }
            return true;
        }
        if (!hasActiveDelete || timeout.operationId != activeDelete.operationId)
            return false;
        if (activeDelete.phase == DeletePhase.staging
                && timeout.requestId == activeDelete.stageRequest.requestId
                && timeout.attempt == activeDelete.attempts) {
            if (activeDelete.attempts >= RequiredAckAttempts)
                finishDelete(ActiveDeleteOutcome.timedOut,
                        "successor staging acknowledgment timed out; the old file was not deleted");
            else
                sendStage();
            return true;
        }
        if ((activeDelete.phase == DeletePhase.activating || activeDelete.phase == DeletePhase.recovering)
                && timeout.requestId == (activeDelete.phase == DeletePhase.activating
                    ? activeDelete.activateRequest.requestId
                    : activeDelete.recoveryRequest.requestId)
                && timeout.attempt == activeDelete.attempts) {
            if (activeDelete.attempts >= RequiredAckAttempts) {
                finishDelete(ActiveDeleteOutcome.timedOut, "activation or recovery outcome is unknown after acknowledgment retries; the old file was not deleted");
            } else if (activeDelete.phase == DeletePhase.activating) {
                sendActivationAttempt();
            } else {
                sendRecoveryAttempt();
            }
            return true;
        }
        return false;
    }

    bool resumeActiveDeletion(SessionId oldId) {
        foreach (operationId, completed; completedDeletes) {
            if (completed.result.oldActiveId == oldId.get
                    && (completed.activationAttempted || completed.oldDeleteConfirmed))
                return resynchronizeActiveDeletion(operationId);
        }
        return false;
    }

    bool resynchronizeActiveDeletion(string operationId) {
        if (stopped || hasActiveDelete || hasMetadataOperation || hasInflight
                || hasPending || sessionMutationBlocked)
            return false;
        auto completed = operationId in completedDeletes;
        if (completed is null || (!completed.activationAttempted && !completed.oldDeleteConfirmed))
            return false;
        activeDelete.operationId = completed.result.operationId;
        activeDelete.oldActiveId = completed.result.oldActiveId;
        activeDelete.stageRequest = completed.stageRequest;
        activeDelete.activateRequest = completed.activateRequest;
        activeDelete.recoveryRequest = completed.recoveryRequest;
        activeDelete.successor.sessionId = completed.activateRequest.successorId;
        activeDelete.successor.absolutePath = store.filePathFor(
                SessionId(activeDelete.successor.sessionId)).toString;
        activeDelete.activationAttempted = completed.activationAttempted;
        activeDelete.activationAcknowledged = completed.activationAcknowledged;
        activeDelete.selectedStateAcknowledged = completed.selectedStateAcknowledged;
        activeDelete.oldDeleteConfirmed = completed.oldDeleteConfirmed;
        hasActiveDelete = true;
        if (completed.oldDeleteConfirmed) {
            deleteOldFile();
        } else if (completed.activationAcknowledged && hasCurrent
                && current.descriptor.sessionId == activeDelete.successor.sessionId) {
            auto error = persistActivated(current);
            if (error.length != 0) {
                finishDelete(ActiveDeleteOutcome.failed,
                        "selected-session state still could not be saved; the old file was not deleted: "
                        ~ error);
            } else {
                activeDelete.selectedStateAcknowledged = true;
                deleteOldFile();
            }
        } else {
            sendRecovery();
        }
        return true;
    }

    void initialize(SessionMetaSnapshot snapshot, AgentLifecycleState state, string error = null) {
        if (stopped)
            return;
        if (state == AgentLifecycleState.blocked || snapshot.descriptor.writeBlocked) {
            current = ownedSessionSnapshot(snapshot);
            hasCurrent = true;
            if (error.length != 0)
                notify(error);
            refresh();
            return;
        }
        acknowledge(snapshot, true);
        if (error.length != 0)
            notify(error);
    }

    void turnTerminal(TurnTerminal terminal) {
        if (stopped)
            return;
        if (terminal.session.descriptor.sessionId.length != 0)
            mergeCurrent(terminal.session);
        completionRunId = terminal.runId;
        completionTerminalId = terminal.terminalId;
        hasCompletion = true;
        viewSettled = false;
        viewError = null;
        terminalCanSwitch = terminal.runId.length != 0 && terminal.terminalId.length != 0
            && terminal.persistence.kind != PersistenceKind.error
            && terminal.presentation.kind == PresentationKind.success
            && terminal.session.descriptor.sessionId.length != 0
            && !terminal.session.descriptor.writeBlocked;
        if (!terminalCanSwitch && hasPending) {
            pendingError = "Session switch remains pending because run finalization did not produce a valid committed view";
            notify(pendingError);
        }
        pump();
    }

    bool sessionSwitchFinalized(SessionSwitchFinalization outcome) {
        if (stopped || !hasCompletion || viewSettled
                || outcome.runId != completionRunId || outcome.terminalId != completionTerminalId)
            return false;
        viewSettled = true;
        viewError = outcome.successful ? null : outcome.error;
        if (!outcome.successful && hasPending) {
            pendingError = (viewError.length != 0 ? viewError
                    : "The final view lifecycle could not be settled");
            notify("Session switch remains pending: " ~ pendingError);
        }
        pump();
        return true;
    }

    void pump() {
        if (stopped || !hasPending || hasInflight || pendingError.length != 0
                || hasActiveDelete || hasMetadataOperation)
            return;
        if (hasCompletion && (!terminalCanSwitch || !viewSettled || viewError.length != 0))
            return;
        if (sessionMutationBlocked)
            return;
        inflight.requestId = nextRequestId("session");
        inflight.descriptor = pending;
        hasInflight = true;
        try
            requests.send(inflight);
        catch (Exception e) {
            hasInflight = false;
            inflight = AssignSession.init;
            pendingError = ("Session assignment could not be sent: " ~ e.msg);
            notify(pendingError);
        }
    }

    SessionMeta[] mergeSidebar(SessionMeta[] listed) {
        SessionMeta[] result;
        result.reserve(listed.length + 1);
        bool merged;
        foreach (meta; listed) {
            if (hasCurrent && meta.id.get == current.descriptor.sessionId) {
                result ~= toStoreMeta(current);
                merged = true;
            } else {
                result ~= meta;
            }
        }
        if (hasCurrent && !merged && !current.descriptor.writeBlocked)
            result ~= toStoreMeta(current);
        return result;
    }

    SessionMetaSnapshot currentSnapshot() {
        return ownedSessionSnapshot(current);
    }

    AgentSessionDescriptor pendingSelection() {
        return pending;
    }

    bool assignmentTargets(string sessionId) const @safe nothrow {
        if ((hasInflight && inflight.descriptor.sessionId == sessionId)
                || (hasPending && pending.sessionId == sessionId))
            return true;
        if (hasActiveDelete && (activeDelete.oldActiveId == sessionId
                || activeDelete.successor.sessionId == sessionId))
            return true;
        foreach (completed; completedDeletes) {
            if (completed.result.outcome != ActiveDeleteOutcome.succeeded && (completed.activationAttempted
                    || completed.oldDeleteConfirmed) && (completed.result.oldActiveId == sessionId
                    || completed.activateRequest.successorId == sessionId))
                return true;
        }
        return false;
    }

    bool selectionPending() const @safe nothrow {
        return hasPending || hasInflight;
    }

    string selectionError() const {
        return pendingError;
    }

    bool activeOperationPending() const @safe nothrow {
        return hasActiveDelete || hasMetadataOperation;
    }

    bool hasDeleteCompletion() const @safe nothrow {
        return hasLastDeleteResult;
    }

    bool hasMetadataCompletion() const @safe nothrow {
        return hasLastMetadataResult;
    }

    ActiveDeleteResult lastDeleteResult() {
        return copyDeleteResult(lastDeleteResult_);
    }

    ActiveMetadataResult lastMetadataResult() {
        auto result = lastMetadataResult_;
        result.session = ownedSessionSnapshot(result.session);
        return result;
    }

    void ready() {
        pump();
    }

    void shutdown() {
        if (hasActiveDelete)
            finishDelete(ActiveDeleteOutcome.failed,
                    "session host stopped before deletion was acknowledged; the old file was not deleted");
        if (hasMetadataOperation)
            finishMetadata(CommandResultKind.failed,
                    "session host stopped before metadata was acknowledged");
        stopped = true;
        hasPending = false;
        hasInflight = false;
        pendingError = null;
        pending = AgentSessionDescriptor.init;
        inflight = AssignSession.init;
    }

    private bool assignmentChanged(ActiveSessionChanged changed) {
        auto completed = inflight;
        hasInflight = false;
        inflight = AssignSession.init;
        const activated = changed.newActiveId.length != 0;
        if (activated) {
            current = ownedSessionSnapshot(changed.session);
            hasCurrent = true;
            const activationError = persistActivated(changed.session);
            if (callbacks.metadata !is null)
                callbacks.metadata(ownedSessionSnapshot(changed.session));
            refresh();
            if (changed.result.kind != CommandResultKind.succeeded)
                notify("Session activated with errors: " ~ changed.result.error);
            if (activationError.length != 0)
                notify("Selected-session state was not saved: " ~ activationError);
            if (!hasPending || pending.sessionId == changed.newActiveId)
                clearPending();
        } else {
            if (!hasPending) {
                pending = completed.descriptor;
                hasPending = true;
            }
            pendingError = (changed.result.error.length != 0
                    ? changed.result.error : "Session assignment was rejected");
            notify("Session was not changed; the current session remains active: " ~ pendingError);
        }
        pump();
        return true;
    }

    private bool activationChanged(ActiveSessionChanged changed) {
        const recovering = activeDelete.phase == DeletePhase.recovering;
        const expectedRequestId = recovering ? activeDelete.recoveryRequest.requestId
            : activeDelete.activateRequest.requestId;
        const successorId = activeDelete.successor.sessionId;
        if (changed.result.requestId != expectedRequestId)
            return false;
        cancelAck(expectedRequestId);
        if (changed.result.kind != CommandResultKind.succeeded || changed.newActiveId.length == 0) {
            activeDelete.activationAcknowledged = false;
            if (changed.newActiveId.length != 0 && changed.newActiveId != successorId)
                activeDelete.activationAttempted = false;
            if (changed.newActiveId.length != 0 && changed.session.descriptor.sessionId == changed.newActiveId
                    && !changed.session.descriptor.writeBlocked) {
                observeActivated(changed);
            } else if (changed.session.descriptor.sessionId.length != 0) {
                mergeCurrent(changed.session);
            }
            const prefix = changed.newActiveId == successorId ? "successor activation or recovery completed with errors; the old file was not deleted: " : "successor activation or recovery did not establish the required assignment; the old file was not deleted: ";
            finishDelete(ActiveDeleteOutcome.failed, prefix ~ changed.result.error);
            return true;
        }
        if (changed.oldActiveId != activeDelete.oldActiveId || changed.newActiveId != successorId
                || changed.session.descriptor.sessionId != changed.newActiveId
                || changed.session.descriptor.writeBlocked) {
            if (changed.newActiveId.length != 0 && changed.newActiveId != successorId)
                activeDelete.activationAttempted = false;
            finishDelete(ActiveDeleteOutcome.failed,
                    "activation or recovery returned an inconsistent current state; the old file was not deleted");
            return true;
        }
        activeDelete.activationAcknowledged = true;
        observeActivated(changed);
        auto error = persistActivated(changed.session);
        if (error.length != 0) {
            finishDelete(ActiveDeleteOutcome.failed,
                    "selected-session state was not saved; the old file was not deleted: " ~ error);
            return true;
        }
        activeDelete.selectedStateAcknowledged = true;
        deleteOldFile();
        return true;
    }

    private void sendStage() {
        if (!hasActiveDelete || stopped)
            return;
        activeDelete.phase = DeletePhase.staging;
        activeDelete.attempts++;
        armAck(activeDelete.stageRequest.requestId, activeDelete.operationId,
                activeDelete.attempts);
        try
            (cast(ActorActiveSessionRequestPort) requests).send(activeDelete.stageRequest);
        catch (Exception e) {
            cancelAck(activeDelete.stageRequest.requestId);
            finishDelete(ActiveDeleteOutcome.failed,
                    "successor staging could not be sent; the old file was not deleted: " ~ e.msg);
        }
    }

    private void sendActivate() {
        if (!hasActiveDelete || stopped)
            return;
        activeDelete.phase = DeletePhase.activating;
        activeDelete.attempts = 0;
        sendActivationAttempt();
    }

    private void sendActivationAttempt() {
        if (!hasActiveDelete || stopped)
            return;
        activeDelete.phase = DeletePhase.activating;
        activeDelete.activationAttempted = true;
        activeDelete.attempts++;
        armAck(activeDelete.activateRequest.requestId,
                activeDelete.operationId, activeDelete.attempts);
        try
            (cast(ActorActiveSessionRequestPort) requests).send(activeDelete.activateRequest);
        catch (Exception e) {
            cancelAck(activeDelete.activateRequest.requestId);
            finishDelete(ActiveDeleteOutcome.failed,
                    "activation could not be sent; the old file was not deleted: " ~ e.msg);
        }
    }

    private void sendRecovery() {
        activeDelete.recoveryRequest.requestId = nextRequestId("recover");
        activeDelete.recoveryRequest.operationId = activeDelete.operationId;
        activeDelete.recoveryRequest.expectedActiveId = activeDelete.oldActiveId;
        activeDelete.recoveryRequest.successorId = activeDelete.successor.sessionId;
        activeDelete.phase = DeletePhase.recovering;
        activeDelete.attempts = 0;
        sendRecoveryAttempt();
    }

    private void sendRecoveryAttempt() {
        if (!hasActiveDelete || stopped)
            return;
        activeDelete.phase = DeletePhase.recovering;
        activeDelete.attempts++;
        armAck(activeDelete.recoveryRequest.requestId,
                activeDelete.operationId, activeDelete.attempts);
        try
            (cast(ActorActiveSessionRequestPort) requests).send(activeDelete.recoveryRequest);
        catch (Exception e) {
            cancelAck(activeDelete.recoveryRequest.requestId);
            finishDelete(ActiveDeleteOutcome.failed,
                    "active deletion recovery could not be sent; the old file was not deleted: "
                    ~ e.msg);
        }
    }

    private void deleteOldFile() {
        if (!hasActiveDelete || !activeDelete.selectedStateAcknowledged
                && !activeDelete.oldDeleteConfirmed) {
            finishDelete(ActiveDeleteOutcome.failed,
                    "old-file deletion was refused before activation and selected-state acknowledgment");
            return;
        }
        if (!hasCurrent || current.descriptor.sessionId == activeDelete.oldActiveId) {
            finishDelete(ActiveDeleteOutcome.failed,
                    "old-file deletion was refused because the old session is still current");
            return;
        }
        SessionDeleteResult removed;
        try
            removed = store.removeChecked(SessionId(activeDelete.oldActiveId));
        catch (Exception e) {
            removed.status = SessionDeleteStatus.failed;
            removed.error = e.msg;
        }
        final switch (removed.status) {
        case SessionDeleteStatus.deleted:
            activeDelete.oldDeleteConfirmed = true;
            finishDelete(ActiveDeleteOutcome.succeeded, null);
            return;
        case SessionDeleteStatus.notFound:
            if (activeDelete.oldDeleteConfirmed) {
                finishDelete(ActiveDeleteOutcome.succeeded, null);
            } else {
                finishDelete(ActiveDeleteOutcome.partial, "successor activation and selected-state persistence succeeded, but old-file deletion is unconfirmed: " ~ "notFound cannot prove an unknown prior deletion");
            }
            return;
        case SessionDeleteStatus.failed:
            finishDelete(ActiveDeleteOutcome.partial,
                    "successor activation and selected-state persistence succeeded, but old-file deletion failed: "
                    ~ removed.error);
            return;
        }
    }

    private void observeActivated(ActiveSessionChanged changed) {
        current = ownedSessionSnapshot(changed.session);
        hasCurrent = true;
        if (callbacks.metadata !is null)
            callbacks.metadata(ownedSessionSnapshot(changed.session));
        refresh();
    }

    private void finishDelete(ActiveDeleteOutcome outcome, string error) {
        if (!hasActiveDelete)
            return;
        ActiveDeleteResult result;
        result.operationId = activeDelete.operationId;
        result.oldActiveId = activeDelete.oldActiveId;
        if (current.descriptor.sessionId != activeDelete.oldActiveId)
            result.newActiveId = current.descriptor.sessionId;
        result.outcome = outcome;
        result.error = error;
        result.oldDeleted = activeDelete.oldDeleteConfirmed
            && outcome == ActiveDeleteOutcome.succeeded;
        result.session = currentSnapshot();
        CompletedDelete completed;
        completed.result = copyDeleteResult(result);
        completed.stageRequest = activeDelete.stageRequest;
        completed.activateRequest = activeDelete.activateRequest;
        completed.recoveryRequest = activeDelete.recoveryRequest;
        completed.activationAttempted = activeDelete.activationAttempted;
        completed.activationAcknowledged = activeDelete.activationAcknowledged;
        completed.selectedStateAcknowledged = activeDelete.selectedStateAcknowledged;
        completed.oldDeleteConfirmed = activeDelete.oldDeleteConfirmed;
        completedDeletes[result.operationId] = completed;
        lastDeleteResult_ = copyDeleteResult(result);
        hasLastDeleteResult = true;
        hasActiveDelete = false;
        activeDelete = ActiveDeleteOperation.init;
        if (callbacks.deleteResult !is null)
            callbacks.deleteResult(copyDeleteResult(result));
        final switch (outcome) {
        case ActiveDeleteOutcome.succeeded:
            notify("Active session was switched and the old session was deleted.");
            break;
        case ActiveDeleteOutcome.partial:
            notify("Session deletion partially succeeded: " ~ error);
            break;
        case ActiveDeleteOutcome.failed:
            notify("Active session deletion failed: " ~ error);
            break;
        case ActiveDeleteOutcome.timedOut:
            notify("Active session deletion timed out: " ~ error);
            break;
        }
        pump();
    }

    private void sendMetadata() {
        if (!hasMetadataOperation || stopped)
            return;
        metadataAttempts++;
        armAck(metadataOperationId, metadataOperationId, metadataAttempts);
        try {
            auto activeRequests = cast(ActorActiveSessionRequestPort) requests;
            if (metadataIsPin)
                activeRequests.send(pinRequest);
            else
                activeRequests.send(renameRequest);
        } catch (Exception e) {
            cancelAck(metadataOperationId);
            finishMetadata(CommandResultKind.failed,
                    "active metadata request could not be sent: " ~ e.msg);
        }
    }

    private void completeMetadata(ActiveSessionChanged changed) {
        if (changed.oldActiveId != current.descriptor.sessionId
                || changed.newActiveId != current.descriptor.sessionId) {
            finishMetadata(CommandResultKind.failed,
                    "active metadata returned a different session identity");
            return;
        }
        cancelAck(metadataOperationId);
        bool stateSaved;
        if (changed.result.kind == CommandResultKind.succeeded) {
            if (metadataIsPin && callbacks.persistPin !is null) {
                string pinError;
                try
                    pinError = callbacks.persistPin(SessionId(current.descriptor.sessionId),
                            pinRequest.pinned);
                catch (Exception e)
                    pinError = e.msg;
                if (pinError.length != 0) {
                    finishMetadata(CommandResultKind.failed,
                            "agent acknowledged the pin, but state.json was not saved: " ~ pinError);
                    return;
                }
                stateSaved = true;
            }
            mergeCurrent(changed.session);
        }
        finishMetadata(changed.result.kind, changed.result.error, stateSaved);
    }

    private void finishMetadata(CommandResultKind kind, string error, bool stateSaved = false) {
        if (!hasMetadataOperation)
            return;
        ActiveMetadataResult result;
        result.operationId = metadataOperationId;
        result.result = CommandResult(metadataOperationId, kind, error);
        result.session = currentSnapshot();
        result.stateSaved = stateSaved;
        result.pinChange = metadataIsPin;
        result.pinned = metadataIsPin && pinRequest.pinned;
        lastMetadataResult_ = result;
        lastMetadataResult_.session = ownedSessionSnapshot(result.session);
        hasLastMetadataResult = true;
        hasMetadataOperation = false;
        metadataOperationId = null;
        metadataAttempts = 0;
        if (callbacks.metadataResult !is null) {
            auto delivered = result;
            delivered.session = ownedSessionSnapshot(result.session);
            callbacks.metadataResult(delivered);
        } else if (kind == CommandResultKind.succeeded)
            notify("Active session metadata was updated.");
        else
            notify("Active session metadata was not updated: " ~ error);
        pump();
    }

    private bool beginMetadataAllowed() const {
        return hasCurrent && current.descriptor.sessionId.length != 0 && !current.descriptor.writeBlocked
            && !hasActiveDelete && !hasMetadataOperation && !hasInflight && !hasPending;
    }

    private bool sessionMutationBlocked() {
        return (callbacks.executionActive !is null && callbacks.executionActive())
            || (callbacks.displayActive !is null && callbacks.displayActive());
    }

    private string nextRequestId(string prefix) {
        return prefix ~ "-" ~ instanceId ~ "-" ~ (++sequence).text;
    }

    private void armAck(string requestId, string operationId, uint attempt) {
        if (callbacks.scheduleAck !is null) {
            ActorSessionAckTimeout timeout;
            timeout.operationId = operationId;
            timeout.requestId = requestId;
            timeout.attempt = attempt;
            callbacks.scheduleAck(timeout, RequiredAckTimeout);
        }
    }

    private void cancelAck(string requestId) {
        // Delayed messages also carry the operation and current request ids.
    }

    private void queue(AgentSessionDescriptor descriptor) {
        const deferred = hasInflight || sessionMutationBlocked();
        pending = descriptor;
        hasPending = true;
        pendingError = null;
        pump();
        if (deferred)
            notify(
                    "Session selection '" ~ descriptor.sessionId
                    ~ "' is pending; the current session remains active.");
    }

    private void clearPending() {
        hasPending = false;
        pending = AgentSessionDescriptor.init;
        pendingError = null;
    }

    private void acknowledge(SessionMetaSnapshot snapshot, bool persist) {
        current = ownedSessionSnapshot(snapshot);
        hasCurrent = true;
        if (persist) {
            auto error = persistActivated(snapshot);
            if (error.length != 0)
                notify("Selected-session state was not saved: " ~ error);
        }
        if (callbacks.metadata !is null)
            callbacks.metadata(ownedSessionSnapshot(snapshot));
        refresh();
    }

    private string persistActivated(SessionMetaSnapshot snapshot) {
        if (snapshot.descriptor.writeBlocked || snapshot.descriptor.sessionId.length == 0)
            return "activated session has no writable identity";
        if (lastPersistedId == snapshot.descriptor.sessionId)
            return null;
        string error;
        try {
            if (callbacks.persistSelected !is null)
                error = callbacks.persistSelected(snapshot.descriptor.sessionId);
        } catch (Exception e) {
            error = e.msg;
        }
        if (error.length == 0)
            lastPersistedId = snapshot.descriptor.sessionId;
        return error;
    }

    private void mergeCurrent(SessionMetaSnapshot snapshot) {
        if (hasCurrent && current.descriptor.sessionId != snapshot.descriptor.sessionId)
            return;
        current = ownedSessionSnapshot(snapshot);
        hasCurrent = true;
        if (callbacks.metadata !is null)
            callbacks.metadata(ownedSessionSnapshot(snapshot));
        refresh();
    }

    private bool rejected(string error) {
        notify(error);
        return false;
    }

    private void notify(string message) {
        if (callbacks.notice !is null)
            callbacks.notice(message);
    }

    private void refresh() {
        if (callbacks.refreshSidebar !is null)
            callbacks.refreshSidebar();
    }

    private static ActiveDeleteResult copyDeleteResult(ActiveDeleteResult source) {
        source.session = ownedSessionSnapshot(source.session);
        return source;
    }

    private static SessionMeta toStoreMeta(SessionMetaSnapshot snapshot) {
        SessionMeta result;
        result.id = SessionId(snapshot.descriptor.sessionId);
        result.title = snapshot.title;
        result.createdAt = snapshot.createdAt;
        result.updatedAt = snapshot.updatedAt;
        result.messageCount = snapshot.messageCount;
        result.userMessageCount = snapshot.userMessageCount;
        result.preview = snapshot.preview;
        result.extra = parseJSON(snapshot.extra.toString());
        return result;
    }
}

private struct AgentAppSessionFallback {
    static SessionId pick(const SessionMeta[] remaining, SessionId excluded) @safe {
        SessionId best;
        long bestUpdated;
        bool found;
        foreach (meta; remaining) {
            if (meta.id == excluded || !isValidId(meta.id))
                continue;
            if (!found || meta.updatedAt > bestUpdated) {
                best = SessionId(meta.id.get);
                bestUpdated = meta.updatedAt;
                found = true;
            }
        }
        return best;
    }
}

private shared ulong sessionHostInstanceSequence;
