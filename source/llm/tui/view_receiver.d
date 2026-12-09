/// Exclusive selected-view projection receiver with idempotent revision and lifecycle handling.
/// Receiver state controls presentation only. It never owns agent execution or session state.
module llm.tui.view_receiver;

import std.algorithm : max;
import std.sumtype : match;

import llm.agent.protocol;
import llm.ui.types;

interface ViewProjectionTarget {
    void replaceSnapshot(AgentViewSnapshot snapshot);
    /// Replaces the recalled composer history. The receiver calls this only
    /// when the view starts tracking a different session: same-session
    /// projection replacements must not discard lines the user submitted
    /// locally (slash commands never enter the chat-derived history).
    void replaceInputHistory(string[] history);
    void upsertTurn(UiTurnUpsert update);
    void upsertBlock(UiBlockUpsert update);
    void removeTurn(UiTurnRemove update);
    void updateRuntimeStatus(UiRuntimeStatus status);
    void setReady(bool ready);
}

interface ViewAcknowledgments {
    void snapshotAck(SnapshotAck ack);
    void readyAck(ReadyAck ack);
}

interface PipelineLaneAcknowledgments {
    void laneFenceAck(LaneFenceAck ack);
}

interface PipelineViewTarget {
    void resetPipeline();
    void applyPipelineLane(PipelineLanePayload payload);
}

enum ViewDeltaDisposition : ubyte {
    applied,
    ignored,
    failed
}

struct ViewReceiverStatus {
    string agentId;
    ulong attachmentEpoch;
    string selectionOperationId;
    string operationId, snapshotId;
    ulong projectionRevision;
    string currentRunId, currentTerminalId;
    string displayId;
    ulong lastLaneSequence;
    bool fenceAccepted;
    bool selected;
    bool snapshotAccepted;
    bool ready;
    bool recoveryRequired;
    bool inputEnabled;
    size_t ignoredDeltas;
}

final class ViewReceiver {
    private {
        ViewProjectionTarget target;

        string selectedAgentId;
        ulong selectedAttachmentEpoch;
        string selectionOperationId;
        bool viewSelected;

        string pendingOperationId, pendingSnapshotId;
        ulong pendingRevision;
        string currentOperationId, currentSnapshotId;
        ulong appliedRevision;
        bool snapshotAccepted;
        // Composer history is seeded once per session: replacements caused by
        // compression, clear, pipeline brackets and snapshot retries must keep
        // the lines the user submitted locally.
        string historySessionId;
        bool historySeeded;

        string currentRunId, currentTerminalId;
        bool ready;
        bool recoveryRequired;
        string displayId;

        string finalOperationId, finalRunId, finalTerminalId;
        string finalDisplayId;
        ulong finalRevision;
        string readyOperationId, readyRunId, readyTerminalId;
        string readyDisplayId;
        ulong readyRevision;
        ulong displayLaneSequence;
        bool displayFenceAccepted;
        bool displayStartAccepted;
        LaneFenceAck[string] completedFences;
        string[] completedFenceOrder;
        string startedPipelineOperationId, startedDisplayId;
        string closedPipelineOperationId, closedDisplayId;

        size_t appliedDeltaCount;
        size_t ignoredDeltaCount;
        size_t failedDeltaCount;
        string lastError;
    }

    this(ViewProjectionTarget target)
    in (target !is null) {
        this.target = target;
    }

    ViewReceiverStatus status() const {
        ViewReceiverStatus result;
        result.agentId = selectedAgentId;
        result.attachmentEpoch = selectedAttachmentEpoch;
        result.selectionOperationId = selectionOperationId;
        result.operationId = currentOperationId;
        result.snapshotId = currentSnapshotId;
        result.projectionRevision = appliedRevision;
        result.currentRunId = currentRunId;
        result.currentTerminalId = currentTerminalId;
        result.displayId = displayId;
        result.lastLaneSequence = displayLaneSequence;
        result.fenceAccepted = displayFenceAccepted;
        result.selected = viewSelected;
        result.snapshotAccepted = snapshotAccepted;
        result.ready = ready;
        result.recoveryRequired = recoveryRequired;
        result.inputEnabled = inputEnabled();
        result.ignoredDeltas = ignoredDeltaCount;
        return result;
    }

    bool inputEnabled() const @safe nothrow {
        return viewSelected && snapshotAccepted && ready && !recoveryRequired
            && displayId.length == 0;
    }

    size_t appliedDeltas() const @safe nothrow {
        return appliedDeltaCount;
    }

    size_t ignoredDeltas() const @safe nothrow {
        return ignoredDeltaCount;
    }

    size_t failedDeltas() const @safe nothrow {
        return failedDeltaCount;
    }

    string lastFailure() const @safe nothrow {
        return lastError;
    }

    CommandResult selectView(SelectView selection) {
        if (selection.operationId.length == 0)
            return CommandResult(selection.requestId.idup, CommandResultKind.rejected,
                    "view selection requires an operation id".idup);
        if (selectionOperationId == selection.operationId && selectedAgentId == selection.agentId
                && selectedAttachmentEpoch == selection.attachmentEpoch)
            return CommandResult(selection.requestId.idup, CommandResultKind.succeeded);
        if (selection.agentId.length == 0 && selection.attachmentEpoch != 0)
            return CommandResult(selection.requestId.idup, CommandResultKind.rejected,
                    "detached selection cannot carry an attachment epoch".idup);
        if (selection.agentId.length != 0 && selection.attachmentEpoch == 0)
            return CommandResult(selection.requestId.idup, CommandResultKind.rejected,
                    "selected view requires a non-zero attachment epoch".idup);
        if (selection.agentId == selectedAgentId
                && selection.attachmentEpoch == selectedAttachmentEpoch)
            return CommandResult(selection.requestId.idup, CommandResultKind.rejected,
                    "attachment identity cannot be reused with another operation".idup);

        try
            target.setReady(false);
        catch (Exception e)
            return CommandResult(selection.requestId.idup, CommandResultKind.failed, e.msg.idup);

        clearSelectedProjection();
        selectionOperationId = selection.operationId.idup;
        selectedAgentId = selection.agentId.idup;
        selectedAttachmentEpoch = selection.attachmentEpoch;
        viewSelected = selection.agentId.length != 0;
        return CommandResult(selection.requestId.idup, CommandResultKind.succeeded);
    }

    SnapshotAck applySnapshot(AgentViewSnapshot snapshot) {
        if (!matchesSelection(snapshot.agentId, snapshot.attachmentEpoch))
            return snapshotAck(snapshot, false, "snapshot does not identify the selected view");
        if (snapshot.operationId.length == 0 || snapshot.snapshotId.length == 0)
            return snapshotAck(snapshot, false,
                    "snapshot requires operation and snapshot identities");
        if (currentOperationId.length != 0 && currentOperationId != snapshot.operationId)
            return snapshotAck(snapshot, false,
                    "snapshot operation does not match the selected attachment");

        pendingOperationId = snapshot.operationId.idup;
        pendingSnapshotId = snapshot.snapshotId.idup;
        pendingRevision = snapshot.projectionRevision;
        if (snapshotAccepted && snapshot.projectionRevision < appliedRevision)
            return snapshotAck(snapshot, false,
                    "stale snapshot revision cannot replace newer live state");
        if (snapshotAccepted && snapshot.projectionRevision == appliedRevision) {
            currentSnapshotId = snapshot.snapshotId.idup;
            return snapshotAck(snapshot, true, null);
        }

        auto visibleSnapshot = snapshot;
        if (snapshot.pipeline.status == PipelineAssociationStatus.active)
            visibleSnapshot.ready = false;
        try {
            target.replaceSnapshot(visibleSnapshot);
            seedInputHistory(visibleSnapshot);
        } catch (Exception e) {
            lastError = e.msg.idup;
            return snapshotAck(snapshot, false, e.msg);
        }

        const hadSelectionSnapshot = snapshotAccepted;
        currentOperationId = snapshot.operationId.idup;
        currentSnapshotId = snapshot.snapshotId.idup;
        appliedRevision = snapshot.projectionRevision;
        snapshotAccepted = true;
        adoptSnapshotLifecycle(snapshot, hadSelectionSnapshot);
        lastError = null;
        return snapshotAck(snapshot, true, null);
    }

    ViewDeltaDisposition applyDelta(AgentViewDelta delta) {
        if (!liveApplicability(delta.agentId, delta.attachmentEpoch)
                || delta.projectionRevision <= appliedRevision) {
            ++ignoredDeltaCount;
            return ViewDeltaDisposition.ignored;
        }

        const startsRun = delta.runId.length != 0 && delta.runId != currentRunId;
        try {
            delta.payload.match!((UiTurnUpsert update) {
                target.upsertTurn(update);
            }, (UiBlockUpsert update) { target.upsertBlock(update); }, (UiTurnRemove update) {
                target.removeTurn(update);
            }, (UiRuntimeStatus status) { target.updateRuntimeStatus(status); },
                    (AgentViewReplacement replacement) {
                auto snapshot = replacementSnapshot(delta, replacement);
                if (snapshot.pipeline.status == PipelineAssociationStatus.active)
                    snapshot.ready = false;
                target.replaceSnapshot(snapshot);
                seedInputHistory(snapshot);
            });
            if (startsRun)
                target.setReady(false);
        } catch (Exception e) {
            ++failedDeltaCount;
            lastError = e.msg.idup;
            return ViewDeltaDisposition.failed;
        }

        appliedRevision = delta.projectionRevision;
        ++appliedDeltaCount;
        lastError = null;
        if (startsRun) {
            currentRunId = delta.runId.idup;
            currentTerminalId = null;
            finalOperationId = null;
            finalRunId = null;
            finalTerminalId = null;
            finalDisplayId = null;
            readyOperationId = null;
            readyRunId = null;
            readyTerminalId = null;
            readyDisplayId = null;
            ready = false;
        }
        if (delta.terminalId.length != 0 && delta.terminalId != currentTerminalId) {
            currentTerminalId = delta.terminalId.idup;
            finalOperationId = null;
            finalRunId = null;
            finalTerminalId = null;
            finalDisplayId = null;
            readyOperationId = null;
            readyRunId = null;
            readyTerminalId = null;
            readyDisplayId = null;
        }
        delta.payload.match!((AgentViewReplacement replacement) {
            auto snapshot = replacementSnapshot(delta, replacement);
            adoptSnapshotLifecycle(snapshot, true);
        }, (_) {});
        return ViewDeltaDisposition.applied;
    }

    ReadyAck applyLifecycle(LifecycleControl control) {
        if (!liveApplicability(control.agentId, control.attachmentEpoch))
            return lifecycleAck(control, false,
                    "lifecycle control does not identify an attached view");
        if (duplicateLifecycle(control))
            return lifecycleAck(control, true, null);
        if (control.projectionRevision < appliedRevision)
            return lifecycleAck(control, false,
                    "stale lifecycle control cannot replace newer view state");

        final switch (control.kind) {
        case LifecycleControlKind.turnFinal:
            return applyFinal(control);
        case LifecycleControlKind.ready:
            return applyReady(control);
        case LifecycleControlKind.pipelineStarted:
            return applyPipelineStarted(control);
        case LifecycleControlKind.pipelineClosed:
            return applyPipelineClosed(control);
        }
    }

    ViewDeltaDisposition applyPipelineLane(PipelineLaneEnvelope envelope) {
        if (!liveApplicability(envelope.agentId, envelope.attachmentEpoch) || displayId.length == 0
                || !displayStartAccepted || envelope.displayId != displayId
                || displayFenceAccepted || envelope.sequence <= displayLaneSequence) {
            ++ignoredDeltaCount;
            return ViewDeltaDisposition.ignored;
        }
        auto pipelineTarget = cast(PipelineViewTarget) target;
        if (pipelineTarget is null) {
            ++failedDeltaCount;
            lastError = "the selected view target cannot receive pipeline lanes".idup;
            return ViewDeltaDisposition.failed;
        }
        try {
            pipelineTarget.applyPipelineLane(envelope.payload);
            ++appliedDeltaCount;
        } catch (Exception e) {
            ++failedDeltaCount;
            lastError = e.msg.idup;
            return ViewDeltaDisposition.failed;
        }
        displayLaneSequence = envelope.sequence;
        lastError = null;
        return ViewDeltaDisposition.applied;
    }

    LaneFenceAck applyPipelineLaneFence(PipelineLaneFence fence) {
        if (auto completed = fence.displayId in completedFences) {
            if (completed.agentId == fence.agentId && completed.attachmentEpoch == fence.attachmentEpoch
                    && completed.lastSequence == fence.lastSequence)
                return ownedLaneFenceAck(*completed);
        }
        if (!liveApplicability(fence.agentId, fence.attachmentEpoch) || displayId.length == 0
                || !displayStartAccepted || fence.displayId != displayId
                || displayFenceAccepted || fence.lastSequence < displayLaneSequence)
            return laneFenceAck(fence, false,
                    "lane fence does not match the current display sequence");

        displayFenceAccepted = true;
        displayLaneSequence = fence.lastSequence;
        auto ack = laneFenceAck(fence, true, null);
        rememberCompletedFence(ack);
        return ack;
    }

    private static LaneFenceAck laneFenceAck(PipelineLaneFence fence, bool accepted, string error) {
        LaneFenceAck ack;
        ack.agentId = fence.agentId.idup;
        ack.attachmentEpoch = fence.attachmentEpoch;
        ack.displayId = fence.displayId.idup;
        ack.lastSequence = fence.lastSequence;
        ack.accepted = accepted;
        ack.error = error.idup;
        return ack;
    }

    private static LaneFenceAck ownedLaneFenceAck(LaneFenceAck ack) {
        ack.agentId = ack.agentId.idup;
        ack.displayId = ack.displayId.idup;
        ack.error = ack.error.idup;
        return ack;
    }

    private void rememberCompletedFence(LaneFenceAck ack) {
        completedFenceOrder ~= ack.displayId.idup;
        completedFences[ack.displayId.idup] = ownedLaneFenceAck(ack);
        if (completedFenceOrder.length <= 8)
            return;
        const evicted = completedFenceOrder[0];
        completedFenceOrder = completedFenceOrder[1 .. $];
        completedFences.remove(evicted);
    }

    private SnapshotAck snapshotAck(AgentViewSnapshot snapshot, bool accepted, string error) {
        SnapshotAck ack;
        ack.agentId = snapshot.agentId.idup;
        ack.attachmentEpoch = snapshot.attachmentEpoch;
        ack.operationId = snapshot.operationId.idup;
        ack.snapshotId = snapshot.snapshotId.idup;
        ack.projectionRevision = snapshot.projectionRevision;
        ack.accepted = accepted;
        ack.error = error.idup;
        return ack;
    }

    private ReadyAck lifecycleAck(LifecycleControl control, bool accepted, string error) {
        ReadyAck ack;
        ack.agentId = control.agentId.idup;
        ack.attachmentEpoch = control.attachmentEpoch;
        ack.operationId = control.operationId.idup;
        ack.runId = control.runId.idup;
        ack.terminalId = control.terminalId.idup;
        ack.displayId = control.displayId.idup;
        ack.projectionRevision = control.projectionRevision;
        ack.kind = control.kind;
        ack.accepted = accepted;
        ack.error = error.idup;
        return ack;
    }

    private ReadyAck applyFinal(LifecycleControl control) {
        if (control.runId.length == 0 || control.terminalId.length == 0
                || control.runId != currentRunId)
            return lifecycleAck(control, false, "final control does not match the current run");
        if (control.displayId.length != 0) {
            if (control.displayId != closedDisplayId
                    || finalRunId != control.runId || finalTerminalId != control.terminalId)
                return lifecycleAck(control, false,
                        "restoration final does not match the closed display and main terminal");
        } else if (finalTerminalId == control.terminalId) {
            return lifecycleAck(control, false, "final terminal identity was already applied");
        }
        try
            target.setReady(false);
        catch (Exception e) {
            recoveryRequired = true;
            ready = false;
            lastError = e.msg.idup;
            return lifecycleAck(control, false, e.msg);
        }
        currentTerminalId = control.terminalId.idup;
        finalOperationId = control.operationId.idup;
        finalRunId = control.runId.idup;
        finalTerminalId = control.terminalId.idup;
        finalDisplayId = control.displayId.idup;
        finalRevision = control.projectionRevision;
        readyOperationId = null;
        readyRunId = null;
        readyTerminalId = null;
        readyDisplayId = null;
        ready = false;
        recoveryRequired = true;
        appliedRevision = max(appliedRevision, control.projectionRevision);
        lastError = null;
        return lifecycleAck(control, true, null);
    }

    private ReadyAck applyReady(LifecycleControl control) {
        if (control.runId != currentRunId || control.terminalId != currentTerminalId
                || finalRunId != control.runId || finalTerminalId != control.terminalId)
            return lifecycleAck(control, false,
                    "ready control does not match the current final terminal");
        if (control.displayId != finalDisplayId
                || (control.displayId.length != 0 && control.displayId != closedDisplayId))
            return lifecycleAck(control, false,
                    "ready control does not match the restoration final");
        if (readyTerminalId == control.terminalId)
            return lifecycleAck(control, false, "ready terminal identity was already applied");
        try
            target.setReady(true);
        catch (Exception e) {
            ready = false;
            recoveryRequired = true;
            lastError = e.msg.idup;
            return lifecycleAck(control, false, e.msg);
        }
        readyOperationId = control.operationId.idup;
        readyRunId = control.runId.idup;
        readyTerminalId = control.terminalId.idup;
        readyDisplayId = control.displayId.idup;
        readyRevision = control.projectionRevision;
        ready = true;
        recoveryRequired = false;
        appliedRevision = max(appliedRevision, control.projectionRevision);
        lastError = null;
        return lifecycleAck(control, true, null);
    }

    private ReadyAck applyPipelineStarted(LifecycleControl control) {
        if (control.displayId.length == 0 || (displayId.length != 0
                && displayId != control.displayId) || closedDisplayId == control.displayId)
            return lifecycleAck(control, false,
                    "pipeline start does not match an available display grant");
        try {
            if (auto pipelineTarget = cast(PipelineViewTarget) target)
                pipelineTarget.resetPipeline();
            target.setReady(false);
        } catch (Exception e) {
            lastError = e.msg.idup;
            return lifecycleAck(control, false, e.msg);
        }
        displayId = control.displayId.idup;
        displayStartAccepted = true;
        displayLaneSequence = 0;
        displayFenceAccepted = false;
        startedPipelineOperationId = control.operationId.idup;
        startedDisplayId = control.displayId.idup;
        closedPipelineOperationId = null;
        closedDisplayId = null;
        ready = false;
        appliedRevision = max(appliedRevision, control.projectionRevision);
        lastError = null;
        return lifecycleAck(control, true, null);
    }

    private ReadyAck applyPipelineClosed(LifecycleControl control) {
        if (control.displayId.length == 0 || control.displayId != displayId
                || closedDisplayId == control.displayId)
            return lifecycleAck(control, false,
                    "pipeline close does not match the current display grant");
        const restorationExpected = control.runId.length != 0 || control.terminalId.length != 0;
        if ((control.runId.length == 0 && control.terminalId.length != 0)
                || (control.runId.length != 0 && control.terminalId.length == 0) || (restorationExpected
                    && (control.runId != currentRunId || control.terminalId != currentTerminalId)))
            return lifecycleAck(control, false,
                    "pipeline close does not identify the restored main terminal");
        auto pipelineTarget = cast(PipelineViewTarget) target;
        if (pipelineTarget !is null && !displayFenceAccepted)
            return lifecycleAck(control, false,
                    "a current lane fence must precede pipeline close");
        try {
            if (pipelineTarget !is null)
                pipelineTarget.resetPipeline();
            target.setReady(!restorationExpected);
        } catch (Exception e) {
            ready = false;
            recoveryRequired = true;
            lastError = e.msg.idup;
            return lifecycleAck(control, false, e.msg);
        }
        displayId = null;
        displayStartAccepted = false;
        closedPipelineOperationId = control.operationId.idup;
        closedDisplayId = control.displayId.idup;
        ready = !restorationExpected;
        if (!restorationExpected)
            recoveryRequired = false;
        appliedRevision = max(appliedRevision, control.projectionRevision);
        lastError = null;
        return lifecycleAck(control, true, null);
    }

    private bool duplicateLifecycle(LifecycleControl control) const {
        final switch (control.kind) {
        case LifecycleControlKind.turnFinal:
            return finalOperationId.length != 0
                && finalOperationId == control.operationId
                && finalRunId == control.runId && finalTerminalId == control.terminalId
                && finalDisplayId == control.displayId && finalRevision == control
                    .projectionRevision;
        case LifecycleControlKind.ready:
            return readyOperationId.length != 0 && readyOperationId == control.operationId
                && readyRunId == control.runId && readyTerminalId == control.terminalId
                && readyDisplayId == control.displayId && readyRevision == control
                    .projectionRevision;
        case LifecycleControlKind.pipelineStarted:
            return startedPipelineOperationId.length != 0
                && startedPipelineOperationId == control.operationId
                && startedDisplayId == control.displayId;
        case LifecycleControlKind.pipelineClosed:
            return closedPipelineOperationId.length != 0
                && closedPipelineOperationId == control.operationId
                && closedDisplayId == control.displayId;
        }
    }

    private bool matchesSelection(string candidateAgent, ulong candidateEpoch) const {
        return viewSelected && candidateAgent == selectedAgentId
            && candidateEpoch == selectedAttachmentEpoch;
    }

    private bool liveApplicability(string candidateAgent, ulong candidateEpoch) const {
        return matchesSelection(candidateAgent, candidateEpoch) && snapshotAccepted;
    }

    /// Seeds the recalled composer history when the selected view starts
    /// tracking another session. A snapshot without a session identity keeps
    /// the legacy always-replace behavior.
    private void seedInputHistory(AgentViewSnapshot snapshot) {
        const sameSession = historySeeded && snapshot.sessionId.length != 0
            && snapshot.sessionId == historySessionId;
        if (sameSession)
            return;
        target.replaceInputHistory(snapshot.inputHistory);
        historySessionId = snapshot.sessionId.idup;
        historySeeded = true;
    }

    private AgentViewSnapshot replacementSnapshot(AgentViewDelta delta,
            AgentViewReplacement replacement) const {
        AgentViewSnapshot snapshot;
        snapshot.agentId = delta.agentId;
        snapshot.attachmentEpoch = delta.attachmentEpoch;
        snapshot.operationId = currentOperationId;
        snapshot.snapshotId = currentSnapshotId;
        snapshot.projectionRevision = delta.projectionRevision;
        snapshot.turns = replacement.turns;
        snapshot.blocks = replacement.blocks;
        snapshot.inputHistory = replacement.inputHistory;
        snapshot.sessionId = replacement.sessionId;
        snapshot.threadResetGeneration = replacement.threadResetGeneration;
        snapshot.pipelineResetGeneration = replacement.pipelineResetGeneration;
        snapshot.runtimeStatus = replacement.runtimeStatus;
        snapshot.currentRunId = delta.runId;
        snapshot.currentTerminalId = delta.terminalId;
        snapshot.ready = replacement.ready && !recoveryRequired
            && replacement.pipeline.status != PipelineAssociationStatus.active;
        snapshot.noticeGeneration = replacement.noticeGeneration;
        snapshot.pipeline = replacement.pipeline;
        return snapshot;
    }

    private void adoptSnapshotLifecycle(AgentViewSnapshot snapshot, bool preserveRecovery) {
        currentRunId = snapshot.currentRunId.idup;
        currentTerminalId = snapshot.currentTerminalId.idup;
        ready = snapshot.ready && snapshot.pipeline.status != PipelineAssociationStatus.active;
        finalOperationId = null;
        finalRunId = currentRunId;
        finalTerminalId = currentTerminalId;
        finalDisplayId = null;
        finalRevision = snapshot.projectionRevision;
        readyOperationId = null;
        readyRunId = ready ? currentRunId : null;
        readyTerminalId = ready ? currentTerminalId : null;
        readyDisplayId = null;
        readyRevision = snapshot.projectionRevision;
        if (ready)
            recoveryRequired = false;
        else if (snapshot.pipeline.status == PipelineAssociationStatus.active) {
            if (!preserveRecovery)
                recoveryRequired = false;
        } else if (snapshot.currentTerminalId.length != 0)
            recoveryRequired = true;
        else if (!preserveRecovery)
            recoveryRequired = false;

        const retainsPendingClose = displayId.length != 0
            && snapshot.pipeline.status != PipelineAssociationStatus.active
            && snapshot.pipeline.lastDisplayId == displayId;
        if (retainsPendingClose)
            return;
        displayStartAccepted = false;
        const replacingDisplay = displayId != snapshot.pipeline.lastDisplayId
            || snapshot.pipeline.status != PipelineAssociationStatus.active;
        displayId = snapshot.pipeline.status == PipelineAssociationStatus.active
            ? snapshot.pipeline.lastDisplayId.idup : null;
        if (replacingDisplay) {
            displayLaneSequence = snapshot.pipeline.lastLaneSequence;
            displayFenceAccepted = false;
        }
        startedPipelineOperationId = null;
        startedDisplayId = displayId;
        closedPipelineOperationId = null;
        closedDisplayId = snapshot.pipeline.status == PipelineAssociationStatus.active
            ? null : snapshot.pipeline.lastDisplayId.idup;
    }

    private void clearSelectedProjection() {
        selectedAgentId = null;
        selectedAttachmentEpoch = 0;
        selectionOperationId = null;
        viewSelected = false;
        pendingOperationId = null;
        pendingSnapshotId = null;
        pendingRevision = 0;
        currentOperationId = null;
        currentSnapshotId = null;
        appliedRevision = 0;
        snapshotAccepted = false;
        currentRunId = null;
        currentTerminalId = null;
        ready = false;
        recoveryRequired = false;
        displayId = null;
        finalOperationId = null;
        finalRunId = null;
        finalTerminalId = null;
        finalDisplayId = null;
        finalRevision = 0;
        readyOperationId = null;
        readyRunId = null;
        readyTerminalId = null;
        readyDisplayId = null;
        readyRevision = 0;
        displayLaneSequence = 0;
        displayFenceAccepted = false;
        completedFences = null;
        completedFenceOrder = null;
        displayStartAccepted = false;
        startedPipelineOperationId = null;
        startedDisplayId = null;
        closedPipelineOperationId = null;
        closedDisplayId = null;
        lastError = null;
    }
}
