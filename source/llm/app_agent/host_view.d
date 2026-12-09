/// Shell-side ordered selection, attachment, and recovery state for the exclusive main view.
/// Input becomes usable only after the selected view accepts the agent's complete snapshot.
module llm.app_agent.host_view;

import std.conv : text, to;
import std.datetime : Clock;

import llm.agent.protocol;
import llm.tui;
import my.actor;

struct HostViewStatus {
    string agentId;
    ulong attachmentEpoch;
    string operationId;
    bool selectionPending;
    bool selected;
    bool snapshotAccepted;
    bool recoveryRequired;
    bool inputEnabled;
}

final class HostView {
    private {
        Channel!TUICommands tui;
        void delegate(AttachView) attachAgent;
        void delegate(DetachView) detachAgent;
        ViewAckScheduler scheduler;
        void delegate(AttachmentUnavailable) unavailableSink;

        ulong epochSequence;
        ulong selectionSequence;
        uint attempts;
        bool selectionPending;
        bool selected;
        bool snapshotAccepted;
        bool recoveryRequired;

        SelectView pendingSelection;
        WeakAddress pendingAgent;
        bool detachAfterSelection;
        string pendingDetachAgentId;
        ulong pendingDetachEpoch;
        WeakAddress pendingDetachAgent;

        string currentAgentId;
        ulong currentAttachmentEpoch;
        WeakAddress currentAgent;
        string currentOperationId;
        string attachRequestId;
        AttachmentUnavailable lastUnavailable;
    }

    this(Channel!TUICommands tui, void delegate(AttachView) attachAgent, void delegate(DetachView) detachAgent,
            ViewAckScheduler scheduler, void delegate(AttachmentUnavailable) unavailableSink = null)
    in (!tui.target.empty)
    in (attachAgent !is null)
    in (detachAgent !is null)
    in (scheduler !is null) {
        this.tui = tui;
        this.attachAgent = attachAgent;
        this.detachAgent = detachAgent;
        this.scheduler = scheduler;
        this.unavailableSink = unavailableSink;
    }

    HostViewStatus status() const {
        HostViewStatus result;
        result.agentId = currentAgentId;
        result.attachmentEpoch = currentAttachmentEpoch;
        result.operationId = currentOperationId;
        result.selectionPending = selectionPending;
        result.selected = selected;
        result.snapshotAccepted = snapshotAccepted;
        result.recoveryRequired = recoveryRequired;
        result.inputEnabled = inputEnabled();
        return result;
    }

    bool inputEnabled() const @safe nothrow {
        return selected && snapshotAccepted && !selectionPending && !recoveryRequired;
    }

    bool acceptsInput() const @safe nothrow {
        return inputEnabled();
    }

    ulong attach(string agentId, WeakAddress agent)
    in (agentId.length != 0)
    in (!agent.empty) {
        return attachAtEpoch(agentId, agent, epochSequence + 1);
    }

    /// Attaches with a caller-supplied, never-reused attachment identity; the
    /// identity must be higher than every epoch this view already issued.
    ulong attachAtEpoch(string agentId, WeakAddress agent, ulong epoch)
    in (agentId.length != 0)
    in (!agent.empty)
    in (epoch > epochSequence) {
        const detachCurrent = prepareDetach(agentId, agent);
        epochSequence = epoch;
        beginSelection(agentId, epoch, agent, detachCurrent);
        return epoch;
    }

    void detach() {
        const detachCurrent = prepareDetach(null, WeakAddress.init);
        beginSelection(null, 0, WeakAddress.init, detachCurrent);
    }

    void recover() {
        if (pendingSelection.agentId.length != 0)
            attach(pendingSelection.agentId, pendingAgent);
        else if (currentAgentId.length != 0)
            attach(currentAgentId, currentAgent);
    }

    void commandResult(CommandResult result) {
        if (result.requestId != attachRequestId || attachRequestId.length == 0)
            return;
        attachRequestId = null;
        if (result.kind != CommandResultKind.succeeded) {
            snapshotAccepted = false;
            recoveryRequired = true;
            reportUnavailable(makeUnavailable(pendingSelection.requestId, pendingSelection.agentId,
                    pendingSelection.attachmentEpoch,
                    pendingSelection.operationId, null, result.error));
            return;
        }
        snapshotAccepted = true;
        recoveryRequired = false;
        lastUnavailable = AttachmentUnavailable.init;
    }

    void attachmentUnavailable(AttachmentUnavailable outcome) {
        if (outcome.agentId != currentAgentId || outcome.attachmentEpoch != currentAttachmentEpoch)
            return;
        snapshotAccepted = outcome.snapshotId.length == 0 && snapshotAccepted;
        recoveryRequired = true;
        lastUnavailable = outcome;
    }

    void expire(ViewAckTimeout timeout) {
        if (!selectionPending || timeout.attempt != attempts || timeout.agentId != pendingSelection.agentId
                || timeout.attachmentEpoch != pendingSelection.attachmentEpoch
                || timeout.operationId != pendingSelection.operationId
                || timeout.snapshotId.length != 0)
            return;
        retrySelection(selectionSequence, "view selection acknowledgment timed out".idup);
    }

    ViewAckTimeout timeoutFor(string operationId, string snapshotId) const {
        ViewAckTimeout timeout;
        if (!selectionPending || snapshotId.length != 0
                || operationId != pendingSelection.operationId)
            return timeout;
        timeout.agentId = pendingSelection.agentId;
        timeout.attachmentEpoch = pendingSelection.attachmentEpoch;
        timeout.operationId = pendingSelection.operationId;
        timeout.attempt = attempts;
        return timeout;
    }

    AttachmentUnavailable unavailable() const {
        return lastUnavailable;
    }

    private void beginSelection(string agentId, ulong attachmentEpoch,
            WeakAddress agent, bool detachCurrent) {
        const cancelPrevious = selectionPending;
        auto previousSelection = pendingSelection;
        inputDisable();
        recoveryRequired = false;
        if (cancelPrevious)
            cancelSelection(previousSelection);
        ++selectionSequence;
        pendingSelection = SelectView.init;
        pendingSelection.requestId = text(agentId, "-", attachmentEpoch,
                "-select-request-", selectionSequence);
        pendingSelection.operationId = "select-operation-" ~ selectionSequence.to!string;
        pendingSelection.agentId = agentId.idup;
        pendingSelection.attachmentEpoch = attachmentEpoch;
        pendingAgent = agent;
        detachAfterSelection = detachCurrent;
        attempts = 0;
        selectionPending = true;
        selected = false;
        snapshotAccepted = false;
        attachRequestId = null;
        currentOperationId = pendingSelection.operationId;
        sendSelection(selectionSequence);
    }

    private void sendSelection(ulong serial) {
        if (serial != selectionSequence || !selectionPending)
            return;
        ++attempts;
        auto offered = pendingSelection;
        auto agent = pendingAgent;
        try {
            tui.timeout = Clock.currTime + RequiredAckTimeout;
            tui.selectView(offered, agent).then((CommandResult result) {
                selectionReply(serial, result);
            });
            scheduler.schedule(offered.operationId, null, RequiredAckTimeout);
        } catch (Exception e) {
            retrySelection(serial, e.msg.idup);
        }
    }

    private void selectionReply(ulong serial, CommandResult result) {
        if (serial != selectionSequence || !selectionPending
                || result.requestId != pendingSelection.requestId)
            return;
        if (result.kind != CommandResultKind.succeeded) {
            retrySelection(serial, result.error.length == 0
                    ? "selected view rejected the selection".idup : result.error.idup);
            return;
        }
        selectionPending = false;
        cancelSelection(pendingSelection);
        if (detachAfterSelection)
            finishDetach();
        detachAfterSelection = false;
        clearPendingDetach();
        selected = pendingSelection.agentId.length != 0;
        currentAgentId = pendingSelection.agentId.idup;
        currentAttachmentEpoch = pendingSelection.attachmentEpoch;
        currentAgent = pendingAgent;
        if (selected)
            sendAttach();
    }

    private void sendAttach() {
        attachRequestId = text(currentAgentId, "-", currentAttachmentEpoch,
                "-attach-request-", selectionSequence);
        AttachView command;
        command.requestId = attachRequestId.idup;
        command.destination = tui.target;
        command.agentId = currentAgentId.idup;
        command.attachmentEpoch = currentAttachmentEpoch;
        try
            attachAgent(command);
        catch (Exception e) {
            attachRequestId = null;
            recoveryRequired = true;
            reportUnavailable(makeUnavailable(command.requestId, command.agentId,
                    command.attachmentEpoch, currentOperationId, null, e.msg));
        }
    }

    private void finishDetach() {
        if (pendingDetachAgentId.length == 0 || pendingDetachAgent.empty)
            return;
        DetachView command;
        command.requestId = "detach-request-" ~ selectionSequence.to!string;
        command.agentId = pendingDetachAgentId.idup;
        command.attachmentEpoch = pendingDetachEpoch;
        try
            detachAgent(command);
        catch (Exception e)
            reportUnavailable(makeUnavailable(command.requestId, command.agentId,
                    command.attachmentEpoch, currentOperationId, null, e.msg));
        currentAgentId = null;
        currentAttachmentEpoch = 0;
        currentAgent = WeakAddress.init;
    }

    private bool prepareDetach(string nextAgentId, WeakAddress nextAgent) {
        const hasCurrent = currentAgentId.length != 0 && !currentAgent.empty;
        if (hasCurrent && (currentAgentId != nextAgentId || currentAgent != nextAgent)) {
            pendingDetachAgentId = currentAgentId.idup;
            pendingDetachEpoch = currentAttachmentEpoch;
            pendingDetachAgent = currentAgent;
            return true;
        }
        clearPendingDetach();
        return false;
    }

    private void clearPendingDetach() {
        pendingDetachAgentId = null;
        pendingDetachEpoch = 0;
        pendingDetachAgent = WeakAddress.init;
    }

    private void cancelSelection(SelectView selection) {
        if (selection.operationId.length == 0)
            return;
        try
            scheduler.cancel(selection.operationId);
        catch (Exception e) {
            recoveryRequired = true;
            reportUnavailable(makeUnavailable(selection.requestId, selection.agentId, selection.attachmentEpoch,
                    selection.operationId, null, "selection timer cancellation failed: " ~ e.msg));
        }
    }

    private void retrySelection(ulong serial, string error) {
        if (serial != selectionSequence || !selectionPending)
            return;
        if (attempts >= RequiredAckAttempts) {
            selectionPending = false;
            selected = false;
            snapshotAccepted = false;
            recoveryRequired = true;
            cancelSelection(pendingSelection);
            auto outcome = makeUnavailable(pendingSelection.requestId, pendingSelection.agentId,
                    pendingSelection.attachmentEpoch, pendingSelection.operationId, null, error);
            reportUnavailable(outcome);
            return;
        }
        sendSelection(serial);
    }

    private AttachmentUnavailable makeUnavailable(string requestId, string agentId,
            ulong attachmentEpoch, string operationId, string snapshotId, string error) {
        AttachmentUnavailable outcome;
        outcome.requestId = requestId.idup;
        outcome.agentId = agentId.idup;
        outcome.attachmentEpoch = attachmentEpoch;
        outcome.operationId = operationId.idup;
        outcome.snapshotId = snapshotId.idup;
        outcome.presentation = PresentationKind.recoveryRequired;
        outcome.error = error.idup;
        return outcome;
    }

    private void inputDisable() {
        selected = false;
        snapshotAccepted = false;
    }

    private void reportUnavailable(AttachmentUnavailable outcome) {
        lastUnavailable = outcome;
        if (unavailableSink !is null)
            unavailableSink(outcome);
    }
}
