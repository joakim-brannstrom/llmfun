/// Deterministic protocol models for identities, retries, outcomes, and lifetime barriers.
/// These tests deliberately use no actor scheduling or wall-clock waits.
module llm.agent.protocol_model_tests;

import core.time : Duration, msecs;

import std.json : JSONValue, parseJSON;
import std.sumtype : match;

import llm.agent.protocol;
import llm.agent.session_port : AgentSessionDescriptor, SessionMetaSnapshot;
import llm.chat : Chat, Message, ToolMessage, ToolResponse, VisionMessage;
import llm.config : CodeModelConfig, GroupConfig, LlmConfig, NudgeConfig;
import llm.metric.monitor : ToolCallEvent;
import llm.types : ProcessResult;
import llm.ui.types : UiBlockData, UiTurnData;
import my.actor : WeakAddress;

private enum FailureStage {
    none,
    setupAfterMutation,
    advance,
    postProcessDecision,
    observer
}

private struct FailureInput {
    FailureStage stage;
    bool resultAvailable;
    bool durableResumeAllowed;
    bool stopped;
    bool commitFailed;
    bool finalViewFailed;
    bool statsPublicationFailed;
    bool hostPublicationFailed;
}

private struct FailureDecision {
    TurnTerminal terminal;
    bool scheduleContinuation;
    bool deferredSwitchAllowed;
    bool hostNotified;
    bool statsPublished;
}

private FailureDecision decideFailure(string runId, FailureInput input) @safe pure {
    FailureDecision decision;
    decision.terminal.runId = runId;
    decision.terminal.terminalId = runId ~ "-terminal";
    decision.terminal.persistence.kind = PersistenceKind.success;
    decision.terminal.presentation.kind = PresentationKind.success;
    decision.terminal.finalStats.tokensPerSecond = 0.0;
    // The finalizer applies the port's durable answer to every terminal, whatever the stage.
    decision.terminal.resumeAllowed = input.durableResumeAllowed;
    decision.hostNotified = !input.hostPublicationFailed;
    decision.statsPublished = !input.statsPublicationFailed;

    final switch (input.stage) {
    case FailureStage.none:
        decision.terminal.execution.kind = input.stopped
            ? ExecutionKind.stopped : ExecutionKind.completed;
        break;
    case FailureStage.setupAfterMutation:
        decision.terminal.execution.kind = ExecutionKind.failed;
        decision.terminal.execution.error = "turn setup failed after history mutation";
        break;
    case FailureStage.advance:
        decision.terminal.execution.kind = ExecutionKind.failed;
        decision.terminal.execution.error = "advance failed before a stable process result";
        break;
    case FailureStage.postProcessDecision:
        decision.terminal.execution.kind = input.resultAvailable
            ? ExecutionKind.processResult : ExecutionKind.failed;
        decision.terminal.execution.error = "post-process decision failed";
        break;
    case FailureStage.observer:
        decision.terminal.execution.kind = input.resultAvailable
            ? ExecutionKind.processResult : ExecutionKind.failed;
        decision.terminal.execution.error = "result observer failed";
        decision.terminal.presentation.kind = PresentationKind.failure;
        decision.terminal.presentation.error = "result projection failed";
        break;
    }

    if (input.resultAvailable) {
        decision.terminal.execution.result.status = ProcessResult.Status.ok;
        decision.terminal.execution.result.hasToolCall = true;
    }
    if (input.commitFailed) {
        decision.terminal.persistence.kind = PersistenceKind.error;
        decision.terminal.persistence.error = "safety commit failed";
        decision.terminal.persistence.dirty = true;
    }
    if (input.finalViewFailed) {
        decision.terminal.presentation.kind = PresentationKind.recoveryRequired;
        decision.terminal.presentation.error
            = "final view control exhausted its acknowledgment budget";
    }

    decision.deferredSwitchAllowed = !input.commitFailed && !input.finalViewFailed
        && input.stage != FailureStage.observer && !input.hostPublicationFailed;
    return decision;
}

private final class RunProtocolModel {
    private bool running;
    private bool continuationOutstanding;
    private string activeRunId;
    private string expectedContinuationId;
    private string lastTerminalRunId;
    private ulong nextContinuation;
    private bool hasTerminal;
    private TurnTerminal terminal;
    private FailureDecision lastDecision;
    private bool[string] usedRunIds;

    CommandResult[] commandResults;
    TurnTerminal[] publishedTerminals;
    string[] events;
    size_t historyMutations;
    bool dirty;

    CommandResult start(StartTurn command) {
        CommandResult result;
        result.requestId = command.requestId;
        if (running || command.runId.length == 0 || command.runId in usedRunIds) {
            result.kind = CommandResultKind.rejected;
            result.error = running ? "a model-turn run is already active"
                : "invalid or reused run id";
            commandResults ~= result;
            return result;
        }

        running = true;
        activeRunId = command.runId;
        hasTerminal = false;
        terminal = TurnTerminal.init;
        lastDecision = FailureDecision.init;
        lastTerminalRunId = null;
        usedRunIds[command.runId] = true;
        nextContinuation = 1;
        expectedContinuationId = command.runId ~ "-continuation-1";
        continuationOutstanding = true;
        result.kind = CommandResultKind.accepted;
        commandResults ~= result;
        events ~= "accepted:" ~ command.runId;
        return result;
    }

    ContinueRun currentContinuation() const {
        return ContinueRun(activeRunId, expectedContinuationId);
    }

    bool advance(ContinueRun continuation) {
        if (!running || !continuationOutstanding || continuation.runId != activeRunId
                || continuation.continuationId != expectedContinuationId)
            return false;
        continuationOutstanding = false;
        events ~= "advance:" ~ continuation.continuationId;
        return true;
    }

    ContinueRun scheduleNext() {
        assert(running && !continuationOutstanding && !hasTerminal);
        ++nextContinuation;
        expectedContinuationId = activeRunId ~ "-continuation-" ~ decimal(nextContinuation);
        continuationOutstanding = true;
        return currentContinuation();
    }

    TurnTerminal finish(FailureInput input) {
        if (hasTerminal)
            return terminal;
        assert(running, "only an accepted active run can finish");
        auto decision = decideFailure(activeRunId, input);
        running = false;
        continuationOutstanding = false;
        lastTerminalRunId = activeRunId;
        events ~= "closed:" ~ activeRunId;

        terminal = decision.terminal;
        lastDecision = decision;
        hasTerminal = true;
        publishedTerminals ~= terminal;
        events ~= "published:" ~ terminal.terminalId;
        return terminal;
    }

    CommandResult clear(ClearChat command, bool saveFailed = false) {
        CommandResult result;
        result.requestId = command.requestId;
        if (running) {
            result.kind = CommandResultKind.rejected;
            result.error = "clear is waiting-only";
            commandResults ~= result;
            return result;
        }

        ++historyMutations;
        dirty = true;
        result.kind = saveFailed ? CommandResultKind.failed : CommandResultKind.succeeded;
        if (saveFailed)
            result.error = "clear commit failed";
        else
            dirty = false;
        commandResults ~= result;
        return result;
    }

    CommandResult compact(ForceCompact command, bool changed = true, bool saveFailed = false) {
        CommandResult result;
        result.requestId = command.requestId;
        if (running) {
            result.kind = CommandResultKind.rejected;
            result.error = "compact is waiting-only";
            commandResults ~= result;
            return result;
        }

        if (changed) {
            ++historyMutations;
            dirty = true;
        }
        result.kind = saveFailed ? CommandResultKind.failed : CommandResultKind.succeeded;
        if (saveFailed)
            result.error = "compression commit failed";
        else if (changed)
            dirty = false;
        commandResults ~= result;
        return result;
    }

    private static string decimal(ulong value) {
        import std.conv : to;

        return value.to!string;
    }
}

private final class TerminalHostModel {
    private string currentRunId;
    private string[string] terminalByRun;
    private bool[string] waiting;

    size_t waiterReleases;
    size_t sessionSideEffects;

    void expect(string runId) {
        currentRunId = runId;
        waiting[runId] = true;
    }

    CommandResult receive(TurnTerminal terminal) {
        CommandResult result;
        result.requestId = terminal.runId;
        if (auto prior = terminal.runId in terminalByRun) {
            result.kind = *prior == terminal.terminalId
                ? CommandResultKind.succeeded : CommandResultKind.rejected;
            if (*prior != terminal.terminalId)
                result.error = "a different terminal was already applied for this run";
            return result;
        }
        if (terminal.runId != currentRunId || !(terminal.runId in waiting)
                || !waiting[terminal.runId]) {
            result.kind = CommandResultKind.rejected;
            result.error = "stale or unknown run terminal";
            return result;
        }

        terminalByRun[terminal.runId] = terminal.terminalId;
        waiting[terminal.runId] = false;
        ++waiterReleases;
        ++sessionSideEffects;
        result.kind = CommandResultKind.succeeded;
        return result;
    }
}

private final class ControlledAckScheduler : ViewAckScheduler {
    static struct Call {
        string operationId, snapshotId;
        Duration delay;
    }

    Call[] calls;
    string[] cancellations;

    override void schedule(string operationId, string snapshotId, Duration delay) {
        calls ~= Call(operationId, snapshotId, delay);
    }

    override void cancel(string operationId) {
        cancellations ~= operationId;
    }
}

private final class ViewSelectionProtocolModel {
    private ControlledAckScheduler scheduler;

    SelectView control;
    uint attempts;
    size_t offers;
    size_t selectionApplications;
    size_t duplicateReplies;
    size_t staleReplies;
    bool completed;
    AttachmentUnavailable[] unavailable;

    this(ControlledAckScheduler scheduler, SelectView control) {
        this.scheduler = scheduler;
        this.control = control;
        offer();
    }

    bool attachAllowed() const {
        return completed;
    }

    CommandResult currentAck(CommandResultKind kind = CommandResultKind.succeeded,
            string error = null) const {
        return CommandResult(control.requestId, kind, error);
    }

    ViewAckTimeout currentTimeout() const {
        ViewAckTimeout timeout;
        timeout.agentId = control.agentId;
        timeout.attachmentEpoch = control.attachmentEpoch;
        timeout.operationId = control.operationId;
        timeout.attempt = attempts;
        return timeout;
    }

    void acknowledge(CommandResult ack) {
        if (completed || unavailable.length != 0) {
            ++duplicateReplies;
            return;
        }
        if (ack.requestId != control.requestId) {
            ++staleReplies;
            return;
        }
        if (ack.kind != CommandResultKind.succeeded) {
            retry(ack.error);
            return;
        }
        completed = true;
        ++selectionApplications;
        scheduler.cancel(control.operationId);
    }

    void expire(ViewAckTimeout timeout) {
        if (completed || unavailable.length != 0)
            return;
        if (timeout.agentId != control.agentId || timeout.attachmentEpoch != control.attachmentEpoch
                || timeout.operationId != control.operationId || timeout.attempt != attempts) {
            ++staleReplies;
            return;
        }
        retry("view selection acknowledgment timed out");
    }

    private void offer() {
        ++attempts;
        ++offers;
        scheduler.schedule(control.operationId, null, RequiredAckTimeout);
    }

    private void retry(string error) {
        if (attempts >= RequiredAckAttempts) {
            AttachmentUnavailable failure;
            failure.requestId = control.requestId;
            failure.agentId = control.agentId;
            failure.attachmentEpoch = control.attachmentEpoch;
            failure.operationId = control.operationId;
            failure.presentation = PresentationKind.recoveryRequired;
            failure.error = error;
            unavailable ~= failure;
            scheduler.cancel(control.operationId);
            return;
        }
        offer();
    }
}

private final class AttachmentProtocolModel {
    private ControlledAckScheduler scheduler;
    private string agentId;
    private ulong attachmentEpoch;
    private string operationId;
    private string snapshotId;
    private string attachedOperationId;
    private string attachedSnapshotId;
    private ulong offeredRevision;
    private ulong offerSequence;
    private uint attempts;
    private bool stepDue;

    AttachmentState state;
    ulong projectionRevision;
    size_t offers;
    size_t resumedContinuations;
    size_t staleAcks;
    size_t staleTimers;
    size_t duplicateAcks;
    AttachmentUnavailable[] unavailable;

    this(ControlledAckScheduler scheduler) {
        this.scheduler = scheduler;
    }

    void attach(AttachView command) {
        if (state == AttachmentState.snapshotPending)
            scheduler.cancel(operationId);
        agentId = command.agentId;
        attachmentEpoch = command.attachmentEpoch;
        operationId = "operation-" ~ command.requestId;
        attachedOperationId = null;
        attachedSnapshotId = null;
        offerSequence = 0;
        attempts = 0;
        state = AttachmentState.snapshotPending;
        offer();
    }

    bool continuationArrives() {
        if (state == AttachmentState.snapshotPending) {
            stepDue = true;
            return false;
        }
        ++resumedContinuations;
        return true;
    }

    void detach(DetachView command) {
        if (command.agentId != agentId || command.attachmentEpoch != attachmentEpoch)
            return;
        if (state == AttachmentState.snapshotPending)
            scheduler.cancel(operationId);
        state = AttachmentState.detached;
        attachedOperationId = null;
        attachedSnapshotId = null;
        resumeDue();
    }

    void acknowledge(SnapshotAck ack) {
        if (state == AttachmentState.attached && ack.agentId == agentId && ack.attachmentEpoch == attachmentEpoch
                && ack.operationId == attachedOperationId && ack.snapshotId == attachedSnapshotId) {
            ++duplicateAcks;
            return;
        }
        if (state != AttachmentState.snapshotPending || !matches(ack.agentId,
                ack.attachmentEpoch, ack.operationId, ack.snapshotId)) {
            ++staleAcks;
            return;
        }
        if (ack.projectionRevision != offeredRevision) {
            retry("acknowledged revision differs from the offered snapshot");
            return;
        }
        if (!ack.accepted || projectionRevision != offeredRevision) {
            retry(ack.accepted ? "projection changed before snapshot acknowledgment" : ack.error);
            return;
        }

        scheduler.cancel(operationId);
        state = AttachmentState.attached;
        attachedOperationId = operationId;
        attachedSnapshotId = snapshotId;
        resumeDue();
    }

    void expire(ViewAckTimeout timeout) {
        if (state != AttachmentState.snapshotPending || timeout.attempt != attempts
                || !matches(timeout.agentId, timeout.attachmentEpoch,
                    timeout.operationId, timeout.snapshotId)) {
            ++staleTimers;
            return;
        }
        retry("snapshot acknowledgment timed out");
    }

    ViewAckTimeout currentTimeout() const {
        ViewAckTimeout timeout;
        timeout.agentId = agentId;
        timeout.attachmentEpoch = attachmentEpoch;
        timeout.operationId = operationId;
        timeout.snapshotId = snapshotId;
        timeout.attempt = attempts;
        return timeout;
    }

    SnapshotAck currentAck(bool accepted = true, string error = null) const {
        SnapshotAck ack;
        ack.agentId = agentId;
        ack.attachmentEpoch = attachmentEpoch;
        ack.operationId = operationId;
        ack.snapshotId = snapshotId;
        ack.projectionRevision = offeredRevision;
        ack.accepted = accepted;
        ack.error = error;
        return ack;
    }

    private bool matches(string candidateAgent, ulong candidateEpoch,
            string candidateOperation, string candidateSnapshot) const {
        return candidateAgent == agentId && candidateEpoch == attachmentEpoch
            && candidateOperation == operationId && candidateSnapshot == snapshotId;
    }

    private void offer() {
        ++offers;
        ++offerSequence;
        ++attempts;
        snapshotId = operationId ~ "-snapshot-" ~ decimal(offerSequence);
        offeredRevision = projectionRevision;
        scheduler.schedule(operationId, snapshotId, RequiredAckTimeout);
    }

    private void retry(string error) {
        if (attempts >= RequiredAckAttempts) {
            AttachmentUnavailable failure;
            failure.agentId = agentId;
            failure.attachmentEpoch = attachmentEpoch;
            failure.operationId = operationId;
            failure.snapshotId = snapshotId;
            failure.error = error;
            unavailable ~= failure;
            scheduler.cancel(operationId);
            state = AttachmentState.detached;
            attachedOperationId = null;
            attachedSnapshotId = null;
            resumeDue();
            return;
        }
        offer();
    }

    private void resumeDue() {
        if (!stepDue)
            return;
        stepDue = false;
        ++resumedContinuations;
    }

    private static string decimal(ulong value) {
        import std.conv : to;

        return value.to!string;
    }
}

private final class LifecycleControlProtocolModel {
    private ControlledAckScheduler scheduler;

    LifecycleControl control;
    uint attempts;
    size_t offers;
    size_t staleControls;
    bool completed;
    AttachmentUnavailable[] unavailable;

    this(ControlledAckScheduler scheduler, LifecycleControlKind kind) {
        this.scheduler = scheduler;
        control.agentId = "agent-1";
        control.attachmentEpoch = 11;
        control.operationId = "operation-" ~ decimal(cast(ulong) kind);
        control.runId = "run-1";
        control.terminalId = "terminal-1";
        control.displayId = "display-1";
        control.projectionRevision = 4;
        control.kind = kind;
        offer();
    }

    ReadyAck currentAck(bool accepted = true, string error = null) const {
        ReadyAck ack;
        ack.agentId = control.agentId;
        ack.attachmentEpoch = control.attachmentEpoch;
        ack.operationId = control.operationId;
        ack.runId = control.runId;
        ack.terminalId = control.terminalId;
        ack.displayId = control.displayId;
        ack.projectionRevision = control.projectionRevision;
        ack.kind = control.kind;
        ack.accepted = accepted;
        ack.error = error;
        return ack;
    }

    ViewAckTimeout currentTimeout() const {
        ViewAckTimeout timeout;
        timeout.agentId = control.agentId;
        timeout.attachmentEpoch = control.attachmentEpoch;
        timeout.operationId = control.operationId;
        timeout.runId = control.runId;
        timeout.terminalId = control.terminalId;
        timeout.displayId = control.displayId;
        timeout.attempt = attempts;
        return timeout;
    }

    void acknowledge(ReadyAck ack) {
        if (completed || unavailable.length != 0)
            return;
        if (ack.agentId != control.agentId || ack.attachmentEpoch != control.attachmentEpoch
                || ack.operationId != control.operationId || ack.runId != control.runId
                || ack.terminalId != control.terminalId || ack.displayId != control.displayId
                || ack.projectionRevision != control.projectionRevision || ack.kind != control.kind) {
            ++staleControls;
            return;
        }
        if (!ack.accepted) {
            retry(ack.error);
            return;
        }
        completed = true;
        scheduler.cancel(control.operationId);
    }

    void expire(ViewAckTimeout timeout) {
        if (completed || unavailable.length != 0)
            return;
        if (timeout.agentId != control.agentId || timeout.attachmentEpoch != control.attachmentEpoch
                || timeout.operationId != control.operationId || timeout.runId != control.runId
                || timeout.terminalId != control.terminalId
                || timeout.displayId != control.displayId || timeout.attempt != attempts) {
            ++staleControls;
            return;
        }
        retry("required lifecycle control timed out");
    }

    private void offer() {
        ++attempts;
        ++offers;
        scheduler.schedule(control.operationId, null, RequiredAckTimeout);
    }

    private void retry(string error) {
        if (attempts >= RequiredAckAttempts) {
            AttachmentUnavailable failure;
            failure.agentId = control.agentId;
            failure.attachmentEpoch = control.attachmentEpoch;
            failure.operationId = control.operationId;
            failure.runId = control.runId;
            failure.terminalId = control.terminalId;
            failure.displayId = control.displayId;
            failure.presentation = PresentationKind.recoveryRequired;
            failure.error = error;
            unavailable ~= failure;
            scheduler.cancel(control.operationId);
            return;
        }
        offer();
    }

    private static string decimal(ulong value) {
        import std.conv : to;

        return value.to!string;
    }
}

private final class PipelineProtocolModel {
    private ControlledAckScheduler scheduler;
    private bool active;
    private bool startAcknowledged;
    private bool fenced;
    private bool fencePending;
    private bool fenceFailed;
    private string agentId;
    private ulong attachmentEpoch;
    private string displayId;
    private PipelineLaneFence fenceControl;
    private LaneFenceAck completedFenceAck;
    private CommandResult[string] beginResults;
    private CommandResult[string] endResults;
    private PipelineMetricResult[string] metricResults;

    PipelineAssociation association;
    string[] events;
    size_t metricIngests;
    uint fenceAttempts;
    size_t fenceOffers;
    size_t staleFenceReplies;
    size_t duplicateFenceReplies;
    AttachmentUnavailable[] unavailable;

    this(ControlledAckScheduler scheduler = null) {
        this.scheduler = scheduler is null ? new ControlledAckScheduler : scheduler;
    }

    CommandResult begin(BeginPipelineDisplay command) {
        if (auto prior = command.displayId in beginResults)
            return *prior;
        CommandResult result;
        result.requestId = command.requestId;
        if (active) {
            result.kind = CommandResultKind.rejected;
            result.error = "another pipeline display is active";
            return result;
        }

        active = true;
        startAcknowledged = false;
        fenced = false;
        fencePending = false;
        fenceFailed = false;
        fenceControl = PipelineLaneFence.init;
        completedFenceAck = LaneFenceAck.init;
        fenceAttempts = 0;
        fenceOffers = 0;
        staleFenceReplies = 0;
        duplicateFenceReplies = 0;
        agentId = "main";
        attachmentEpoch = 7;
        displayId = command.displayId;
        association.status = PipelineAssociationStatus.active;
        association.lastDisplayId = displayId;
        association.lastLaneSequence = 0;
        result.kind = CommandResultKind.accepted;
        beginResults[displayId] = result;
        events ~= "typedStart:" ~ displayId;
        return result;
    }

    PipelineDisplayGrant acknowledgeStart(string candidateDisplayId) {
        assert(active && candidateDisplayId == displayId && !startAcknowledged);
        startAcknowledged = true;
        events ~= "startAck:" ~ displayId;
        PipelineDisplayGrant grant;
        grant.agentId = agentId;
        grant.attachmentEpoch = attachmentEpoch;
        grant.displayId = displayId;
        return grant;
    }

    bool lane(PipelineLaneEnvelope envelope) {
        if (!active || !startAcknowledged || fenced || envelope.agentId != agentId
                || envelope.attachmentEpoch != attachmentEpoch
                || envelope.displayId != displayId
                || envelope.sequence <= association.lastLaneSequence)
            return false;
        association.lastLaneSequence = envelope.sequence;
        return true;
    }

    PipelineMetricResult ingest(PipelineMetricDelta delta) {
        if (auto prior = delta.deltaId in metricResults)
            return *prior;
        PipelineMetricResult result;
        result.deltaId = delta.deltaId;
        if (!active || !startAcknowledged || fenced || delta.agentId != agentId
                || delta.attachmentEpoch != attachmentEpoch || delta.displayId != displayId) {
            result.error = "stale or unknown metric delta";
            return result;
        }

        result.accepted = true;
        metricResults[delta.deltaId] = result;
        ++metricIngests;
        events ~= "metric:" ~ delta.deltaId;
        return result;
    }

    CommandResult offerFence(PipelineLaneFence command) {
        CommandResult result;
        result.requestId = command.displayId;
        if (fenced && sameFence(command, fenceControl)) {
            result.kind = CommandResultKind.succeeded;
            return result;
        }
        if (fencePending || fenceFailed) {
            if (sameFence(command, fenceControl)) {
                result.kind = fenceFailed ? CommandResultKind.failed : CommandResultKind.accepted;
                if (fenceFailed)
                    result.error = "the current lane fence exhausted its acknowledgment budget";
            } else {
                result.kind = CommandResultKind.rejected;
                result.error = "another lane fence is pending or requires recovery";
            }
            return result;
        }
        if (!active || !startAcknowledged || command.agentId != agentId || command.attachmentEpoch != attachmentEpoch
                || command.displayId != displayId
                || command.lastSequence != association.lastLaneSequence) {
            result.kind = CommandResultKind.failed;
            result.error = "stale display or lane sequence";
            return result;
        }

        fenceControl = command;
        fencePending = true;
        fenceAttempts = 0;
        fenceOffers = 0;
        offerCurrentFence();
        result.kind = CommandResultKind.accepted;
        return result;
    }

    LaneFenceAck currentFenceAck(bool accepted = true, string error = null) const {
        LaneFenceAck ack;
        ack.agentId = fenceControl.agentId;
        ack.attachmentEpoch = fenceControl.attachmentEpoch;
        ack.displayId = fenceControl.displayId;
        ack.lastSequence = fenceControl.lastSequence;
        ack.accepted = accepted;
        ack.error = error;
        return ack;
    }

    ViewAckTimeout currentFenceTimeout() const {
        ViewAckTimeout timeout;
        timeout.agentId = fenceControl.agentId;
        timeout.attachmentEpoch = fenceControl.attachmentEpoch;
        timeout.operationId = fenceControl.displayId;
        timeout.displayId = fenceControl.displayId;
        timeout.attempt = fenceAttempts;
        return timeout;
    }

    void acknowledgeFence(LaneFenceAck ack) {
        if (fenced && sameFence(ack, completedFenceAck)) {
            ++duplicateFenceReplies;
            return;
        }
        if (!fencePending || fenceFailed)
            return;
        if (ack.agentId != fenceControl.agentId || ack.attachmentEpoch != fenceControl.attachmentEpoch
                || ack.displayId != fenceControl.displayId
                || ack.lastSequence != fenceControl.lastSequence) {
            ++staleFenceReplies;
            return;
        }
        if (!ack.accepted) {
            retryFence(ack.error);
            return;
        }
        fencePending = false;
        fenced = true;
        completedFenceAck = ack;
        events ~= "fence:" ~ displayId;
        scheduler.cancel(displayId);
    }

    void expireFence(ViewAckTimeout timeout) {
        if (!fencePending || fenceFailed)
            return;
        if (timeout.agentId != fenceControl.agentId || timeout.attachmentEpoch != fenceControl.attachmentEpoch
                || timeout.operationId != fenceControl.displayId
                || timeout.displayId != fenceControl.displayId || timeout.attempt != fenceAttempts) {
            ++staleFenceReplies;
            return;
        }
        retryFence("pipeline lane fence acknowledgment timed out");
    }

    private void offerCurrentFence() {
        ++fenceAttempts;
        ++fenceOffers;
        scheduler.schedule(displayId, null, RequiredAckTimeout);
    }

    private void retryFence(string error) {
        if (fenceAttempts >= RequiredAckAttempts) {
            fencePending = false;
            fenceFailed = true;
            AttachmentUnavailable failure;
            failure.agentId = fenceControl.agentId;
            failure.attachmentEpoch = fenceControl.attachmentEpoch;
            failure.operationId = fenceControl.displayId;
            failure.displayId = fenceControl.displayId;
            failure.presentation = PresentationKind.recoveryRequired;
            failure.error = error;
            unavailable ~= failure;
            scheduler.cancel(displayId);
            return;
        }
        offerCurrentFence();
    }

    private static bool sameFence(PipelineLaneFence left, PipelineLaneFence right) {
        return left.agentId == right.agentId && left.attachmentEpoch == right.attachmentEpoch
            && left.displayId == right.displayId && left.lastSequence == right.lastSequence;
    }

    private static bool sameFence(LaneFenceAck left, LaneFenceAck right) {
        return left.agentId == right.agentId && left.attachmentEpoch == right.attachmentEpoch
            && left.displayId == right.displayId && left.lastSequence == right.lastSequence;
    }

    CommandResult end(EndPipelineDisplay command) {
        if (auto prior = command.displayId in endResults)
            return *prior;
        CommandResult result;
        result.requestId = command.requestId;
        if (!active || command.displayId != displayId) {
            result.kind = CommandResultKind.rejected;
            result.error = "unknown display close";
            return result;
        }
        if (!fenced || command.lastLaneSequence != association.lastLaneSequence
                || command.status == PipelineAssociationStatus.none
                || command.status == PipelineAssociationStatus.active) {
            result.kind = CommandResultKind.failed;
            result.error = "a matching lane fence must precede a terminal display close";
            return result;
        }

        active = false;
        association.status = command.status;
        result.kind = CommandResultKind.succeeded;
        endResults[displayId] = result;
        events ~= "end:" ~ displayId;
        return result;
    }
}

private enum ModelDeleteStatus {
    deleted,
    notFound,
    failed
}

private final class SessionProtocolModel {
    private StageSuccessor staged;
    private bool hasStaged;
    private CommandResult[string] stageResults;
    private ActiveSessionChanged[string] activations;
    private string[string] hostOldActiveByOperation;
    private bool[string] activationAcknowledgedByOperation;
    private string[string] hostNewActiveByOperation;
    private bool[string] globalStatePersistedByOperation;
    private CommandResult[string] completedOldDeletions;

    string activeId = "old";
    bool waiting = true;
    size_t stageLoads;
    size_t activationSwaps;
    size_t globalStateWrites;

    CommandResult stage(StageSuccessor command) {
        if (auto prior = command.operationId in stageResults)
            return *prior;
        CommandResult result;
        result.requestId = command.requestId;
        if (!waiting) {
            result.kind = CommandResultKind.rejected;
            result.error = "active deletion is ignored while running or stopping";
            return result;
        }
        if (command.expectedActiveId != activeId || command.successor.sessionId.length == 0
                || command.successor.sessionId == activeId) {
            result.kind = CommandResultKind.failed;
            result.error = "staged successor is stale, missing, or not distinct";
            stageResults[command.operationId] = result;
            return result;
        }

        staged = command;
        hasStaged = true;
        hostOldActiveByOperation[command.operationId] = activeId;
        ++stageLoads;
        result.kind = CommandResultKind.succeeded;
        stageResults[command.operationId] = result;
        return result;
    }

    ActiveSessionChanged activate(ActivateSuccessor command) {
        if (auto prior = command.operationId in activations)
            return *prior;
        ActiveSessionChanged changed;
        changed.operationId = command.operationId;
        changed.oldActiveId = activeId;
        changed.newActiveId = command.successorId;
        changed.result.requestId = command.requestId;
        if (!hasStaged || staged.operationId != command.operationId || command.expectedActiveId != activeId
                || staged.expectedActiveId != command.expectedActiveId
                || staged.successor.sessionId != command.successorId) {
            changed.result.kind = CommandResultKind.failed;
            changed.result.error = "no matching fully staged successor";
            return changed;
        }

        changed.oldActiveId = activeId;
        activeId = command.successorId;
        changed.newActiveId = activeId;
        changed.session.descriptor.sessionId = activeId;
        changed.result.kind = CommandResultKind.succeeded;
        activations[command.operationId] = changed;
        hasStaged = false;
        ++activationSwaps;
        return changed;
    }

    ActiveSessionChanged resync(string operationId) {
        if (auto prior = operationId in activations)
            return *prior;
        return ActiveSessionChanged.init;
    }

    void acknowledge(ActiveSessionChanged changed, bool stateSaveSucceeded) {
        auto expectedOld = changed.operationId in hostOldActiveByOperation;
        auto activation = changed.operationId in activations;
        if (changed.result.kind != CommandResultKind.succeeded || expectedOld is null || activation is null
                || changed.oldActiveId != *expectedOld || activation.oldActiveId != changed.oldActiveId
                || activation.newActiveId != changed.newActiveId || changed.newActiveId != activeId)
            return;
        auto acknowledged = changed.operationId in activationAcknowledgedByOperation;
        auto persisted = changed.operationId in globalStatePersistedByOperation;
        if (acknowledged !is null && *acknowledged && persisted !is null && *persisted)
            return;
        hostNewActiveByOperation[changed.operationId] = changed.newActiveId;
        activationAcknowledgedByOperation[changed.operationId] = true;
        ++globalStateWrites;
        globalStatePersistedByOperation[changed.operationId] = stateSaveSucceeded;
    }

    void acknowledgeTimeout(string operationId) {
        auto acknowledged = operationId in activationAcknowledgedByOperation;
        auto persisted = operationId in globalStatePersistedByOperation;
        if (acknowledged !is null && *acknowledged && persisted !is null && *persisted)
            return;
        activationAcknowledgedByOperation[operationId] = false;
        globalStatePersistedByOperation[operationId] = false;
    }

    bool mayDeleteOld(string operationId) const {
        auto expectedOld = operationId in hostOldActiveByOperation;
        auto activation = operationId in activations;
        auto acknowledged = operationId in activationAcknowledgedByOperation;
        auto persisted = operationId in globalStatePersistedByOperation;
        auto newActive = operationId in hostNewActiveByOperation;
        if (expectedOld is null || activation is null || acknowledged is null
                || persisted is null || newActive is null)
            return false;
        return *acknowledged && *persisted && *newActive == activeId
            && activation.oldActiveId == *expectedOld && activation.newActiveId == *newActive;
    }

    CommandResult finishOldDelete(string operationId, ModelDeleteStatus status) {
        if (auto prior = operationId in completedOldDeletions)
            return *prior;
        CommandResult result;
        result.requestId = operationId;
        if (!mayDeleteOld(operationId)) {
            result.kind = CommandResultKind.rejected;
            result.error
                = "old-file deletion lacks an acknowledged active successor and saved state";
            return result;
        }

        final switch (status) {
        case ModelDeleteStatus.deleted:
            result.kind = CommandResultKind.succeeded;
            completedOldDeletions[operationId] = result;
            break;
        case ModelDeleteStatus.notFound:
            result.kind = CommandResultKind.failed;
            result.error = "not found does not prove an unknown earlier deletion for this operation";
            break;
        case ModelDeleteStatus.failed:
            result.kind = CommandResultKind.failed;
            result.error = "successor remains active; old non-active file deletion failed";
            break;
        }
        return result;
    }
}

private final class CleanupBarrierModel {
    private string shutdownId;
    private bool hostComplete;
    private bool agentResolved;
    private bool stoppedAcknowledged;
    private bool unconfirmed;
    private bool rootComplete;
    private bool[string] requiredUsers;
    private bool[string] stoppedUsers;
    private AgentStopped agentOutcome;
    private size_t staleMessages;
    private size_t earlyDependentStops;
    private size_t rejectedDestructions;

    string[] events;
    size_t destructions;

    this(string shutdownId, const(string)[] users) {
        this.shutdownId = shutdownId;
        foreach (user; users)
            requiredUsers[user] = true;
    }

    void hostDone(HostDone message) {
        if (message.shutdownId != shutdownId) {
            ++staleMessages;
            return;
        }
        hostComplete = true;
    }

    void agentStopped(AgentStopped message) {
        if (message.shutdownId != shutdownId || stoppedAcknowledged)
            return;
        agentOutcome = message;
        agentResolved = true;
        stoppedAcknowledged = true;
        unconfirmed = false;
        events ~= "agentStopped";
    }

    void agentDown(string candidateShutdownId) {
        if (candidateShutdownId != shutdownId || stoppedAcknowledged || agentResolved)
            return;
        agentResolved = true;
        unconfirmed = true;
        agentOutcome.shutdownId = candidateShutdownId;
        agentOutcome.commitOutcome.kind = PersistenceKind.error;
        agentOutcome.commitOutcome.error = "commit was not confirmed";
        agentOutcome.commitOutcome.dirty = true;
        agentOutcome.drainOutcome.kind = DrainKind.unconfirmed;
        agentOutcome.drainOutcome.error = "drain was not confirmed";
        events ~= "agentDownUnconfirmed";
    }

    void dependentStopped(DependentUserStopped message) {
        if (message.shutdownId != shutdownId || !(message.userId in requiredUsers))
            return;
        if (!agentResolved) {
            ++earlyDependentStops;
            return;
        }
        if (message.userId in stoppedUsers)
            return;
        stoppedUsers[message.userId] = true;
        events ~= "dependent:" ~ message.userId;
    }

    bool completeRoot() {
        if (rootComplete)
            return true;
        if (!hostComplete || !agentResolved || stoppedUsers.length != requiredUsers.length) {
            ++rejectedDestructions;
            return false;
        }
        rootComplete = true;
        ++destructions;
        events ~= "servicesDestroyed";
        events ~= "finalStateWritten";
        events ~= "actorSystemTeardown";
        events ~= "poolFinished";
        return true;
    }
}

private JSONValue cloneJson(JSONValue value) {
    return parseJSON(value.toString());
}

private Chat.MessageT cloneChatMessage(Chat.MessageT value) {
    return value.match!((Message message) {
        message.metadata = cloneJson(message.metadata);
        message.saveData = cloneJson(message.saveData);
        return Chat.MessageT(message);
    }, (ToolMessage message) {
        message.toolCalls = cloneJson(message.toolCalls);
        message.metadata = cloneJson(message.metadata);
        message.saveData = cloneJson(message.saveData);
        return Chat.MessageT(message);
    }, (ToolResponse message) {
        message.metadata = cloneJson(message.metadata);
        message.saveData = cloneJson(message.saveData);
        return Chat.MessageT(message);
    }, (VisionMessage message) {
        message.metadata = cloneJson(message.metadata);
        return Chat.MessageT(message);
    });
}

private ProcessResult cloneProcessResult(ProcessResult value) {
    ProcessResult copy = value;
    copy.chat = null;
    copy.chat.length = value.chat.length;
    foreach (index, message; value.chat)
        copy.chat[index] = cloneChatMessage(message);
    return copy;
}

private SessionMetaSnapshot cloneSessionMeta(SessionMetaSnapshot value) {
    SessionMetaSnapshot copy = value;
    copy.extra = cloneJson(value.extra);
    return copy;
}

private TurnTerminal cloneTerminal(TurnTerminal value) {
    TurnTerminal copy = value;
    copy.execution.result = cloneProcessResult(value.execution.result);
    copy.session = cloneSessionMeta(value.session);
    return copy;
}

private UiBlockData cloneBlock(UiBlockData value) {
    UiBlockData copy = value;
    copy.resultKeys = value.resultKeys.dup;
    copy.resultValues = value.resultValues.dup;
    return copy;
}

private AgentViewSnapshot cloneSnapshot(AgentViewSnapshot value) {
    AgentViewSnapshot copy = value;
    copy.turns = value.turns.dup;
    copy.blocks = null;
    copy.blocks.length = value.blocks.length;
    foreach (index, block; value.blocks)
        copy.blocks[index] = cloneBlock(block);
    copy.inputHistory = value.inputHistory.dup;
    copy.sessionId = value.sessionId;
    return copy;
}

private PipelineMetricDelta cloneMetricDelta(PipelineMetricDelta value) {
    PipelineMetricDelta copy = value;
    copy.events = value.events.dup;
    foreach (ref event; copy.events)
        event.arguments = cloneJson(event.arguments);
    return copy;
}

private NudgeConfig cloneNudges(NudgeConfig value) {
    NudgeConfig copy = value;
    copy.keepReasoning.softNudges = value.keepReasoning.softNudges.dup;
    copy.keepReasoning.hardNudges = value.keepReasoning.hardNudges.dup;
    copy.recovery.softNudges = value.recovery.softNudges.dup;
    copy.recovery.hardNudges = value.recovery.hardNudges.dup;
    return copy;
}

private CodeModelConfig cloneCodeModel(CodeModelConfig value) {
    CodeModelConfig copy = value;
    if (!copy.nudges.isNull)
        copy.nudges = typeof(copy.nudges)(cloneNudges(copy.nudges.get));
    if (!copy.toolBroker.hiddenTags.isNull)
        copy.toolBroker.hiddenTags = typeof(copy.toolBroker.hiddenTags)(
                copy.toolBroker.hiddenTags.get.dup);
    if (!copy.toolBroker.alwaysOn.isNull)
        copy.toolBroker.alwaysOn = typeof(copy.toolBroker.alwaysOn)(
                copy.toolBroker.alwaysOn.get.dup);
    if (!copy.toolBroker.groups.isNull) {
        auto groups = copy.toolBroker.groups.get.dup;
        foreach (ref group; groups)
            group.tools = group.tools.dup;
        copy.toolBroker.groups = typeof(copy.toolBroker.groups)(groups);
    }
    return copy;
}

private LlmConfig cloneInvocationConfig(ref LlmConfig value) {
    LlmConfig copy;
    copy.codeModels = [cloneCodeModel(value.activeCodeModel())];
    copy.activeCodeModelIndex = 0;
    return copy;
}

private PipelineDisplayGrant cloneGrant(PipelineDisplayGrant value) {
    PipelineDisplayGrant copy = value;
    copy.invocationConfig = cloneInvocationConfig(value.invocationConfig);
    return copy;
}

private void sendValue(T)(ref T value, ref T[] outbox) {
    static if (is(T == AgentViewSnapshot))
        outbox ~= cloneSnapshot(value);
    else static if (is(T == TurnTerminal))
        outbox ~= cloneTerminal(value);
    else static if (is(T == PipelineMetricDelta))
        outbox ~= cloneMetricDelta(value);
    else static if (is(T == PipelineDisplayGrant))
        outbox ~= cloneGrant(value);
    else
        static assert(false, "missing explicit nested ownership policy for " ~ T.stringof);
    value = T.init;
}

@("pre-accepted runs reject busy work while history commands return one result without a run")
unittest {
    auto model = new RunProtocolModel;
    auto accepted = model.start(StartTurn("request-1", "run-1", "query"));
    assert(accepted.kind == CommandResultKind.accepted);
    auto rejected = model.start(StartTurn("request-2", "run-2", "busy query"));
    assert(rejected.kind == CommandResultKind.rejected);
    assert(model.publishedTerminals.length == 0);
    assert(model.historyMutations == 0);

    auto busyClear = model.clear(ClearChat("clear-busy"));
    auto busyCompact = model.compact(ForceCompact("compact-busy"));
    assert(busyClear.kind == CommandResultKind.rejected);
    assert(busyCompact.kind == CommandResultKind.rejected);
    assert(model.commandResults.length == 4);
    assert(model.publishedTerminals.length == 0);

    auto historyOnly = new RunProtocolModel;
    auto clear = historyOnly.clear(ClearChat("clear-1"), saveFailed: true);
    auto compact = historyOnly.compact(ForceCompact("compact-1"), changed: false);
    assert(clear.kind == CommandResultKind.failed && historyOnly.dirty);
    assert(compact.kind == CommandResultKind.succeeded);
    assert(historyOnly.commandResults.length == 2);
    assert(historyOnly.historyMutations == 1);
    assert(historyOnly.publishedTerminals.length == 0);
    assert(historyOnly.currentContinuation.runId.length == 0);
}

@("duplicate and stale continuations cannot advance a replacement or a closed run")
unittest {
    auto model = new RunProtocolModel;
    model.start(StartTurn("request-1", "run-1", "query"));
    const first = model.currentContinuation;
    assert(model.advance(first));
    assert(!model.advance(first), "a consumed continuation cannot be replayed");

    const second = model.scheduleNext();
    assert(!model.advance(first), "an earlier continuation in the same run is stale");
    assert(model.advance(second));
    auto terminal = model.finish(FailureInput(resultAvailable: true, durableResumeAllowed: true));
    assert(model.publishedTerminals.length == 1);
    assert(!model.advance(second));
    assert(model.finish(FailureInput.init).terminalId == terminal.terminalId);
    assert(model.publishedTerminals.length == 1, "duplicate finalization cannot publish twice");

    model.start(StartTurn("request-2", "run-2", "replacement"));
    assert(!model.advance(first));
    assert(model.currentContinuation.runId == "run-2");
}

@("sequential accepted runs reset terminal state without losing publication history")
unittest {
    auto model = new RunProtocolModel;
    assert(model.start(StartTurn("request-1", "run-1", "query")).kind == CommandResultKind.accepted);
    const first = model.currentContinuation;
    assert(model.advance(first));
    const next = model.scheduleNext();
    assert(model.advance(next));
    const firstTerminal = model.finish(FailureInput(resultAvailable: true,
            durableResumeAllowed: true));

    assert(model.start(StartTurn("request-2", "run-2", "replacement"))
            .kind == CommandResultKind.accepted);
    assert(!model.advance(first), "the previous run continuation remains stale");
    const replacementFirst = model.currentContinuation;
    assert(model.advance(replacementFirst));
    const replacementNext = model.scheduleNext();
    assert(model.advance(replacementNext));
    const secondTerminal = model.finish(FailureInput(stopped: true, durableResumeAllowed: true));

    assert(firstTerminal.runId == "run-1" && firstTerminal.terminalId == "run-1-terminal");
    assert(secondTerminal.runId == "run-2" && secondTerminal.terminalId == "run-2-terminal");
    assert(secondTerminal.execution.kind == ExecutionKind.stopped);
    assert(secondTerminal.resumeAllowed);
    assert(model.publishedTerminals.length == 2);
    assert(model.publishedTerminals[0] == firstTerminal);
    assert(model.publishedTerminals[1] == secondTerminal);
    assert(model.events == [
        "accepted:run-1", "advance:run-1-continuation-1",
        "advance:run-1-continuation-2", "closed:run-1", "published:run-1-terminal",
        "accepted:run-2", "advance:run-2-continuation-1",
        "advance:run-2-continuation-2", "closed:run-2", "published:run-2-terminal"
    ]);
}

@("terminal closure precedes publication and duplicate host delivery releases one waiter")
unittest {
    auto model = new RunProtocolModel;
    model.start(StartTurn("request-1", "run-1", "query"));
    auto terminal = model.finish(FailureInput(resultAvailable: true, durableResumeAllowed: true));
    assert(model.events == [
        "accepted:run-1", "closed:run-1", "published:run-1-terminal"
    ]);

    auto host = new TerminalHostModel;
    host.expect("run-1");
    assert(host.receive(terminal).kind == CommandResultKind.succeeded);
    assert(host.receive(terminal).kind == CommandResultKind.succeeded);
    assert(host.waiterReleases == 1 && host.sessionSideEffects == 1);

    host.expect("run-2");
    assert(host.receive(terminal).kind == CommandResultKind.succeeded);
    assert(host.waiterReleases == 1 && host.sessionSideEffects == 1);
    auto conflicting = terminal;
    conflicting.terminalId = "different-old-terminal";
    assert(host.receive(conflicting).kind == CommandResultKind.rejected);
    assert(host.waiterReleases == 1 && host.sessionSideEffects == 1);
}

@("view selection uses bounded acknowledgments before authorizing attachment")
unittest {
    auto scheduler = new ControlledAckScheduler;
    auto selection = new ViewSelectionProtocolModel(scheduler,
            SelectView("select-request", "select-operation", "agent-1", 11));
    assert(!selection.attachAllowed);
    assert(selection.offers == 1);
    assert(scheduler.calls[0].operationId == "select-operation");
    assert(scheduler.calls[0].delay == 250.msecs);

    selection.acknowledge(CommandResult("stale-request", CommandResultKind.succeeded));
    assert(selection.staleReplies == 1 && selection.offers == 1);
    const firstTimeout = selection.currentTimeout;
    selection.expire(firstTimeout);
    assert(selection.offers == 2);
    selection.expire(firstTimeout);
    assert(selection.staleReplies == 2 && selection.offers == 2);
    selection.acknowledge(selection.currentAck(CommandResultKind.failed,
            "selected view rejected this identity"));
    assert(selection.offers == 3);
    selection.expire(selection.currentTimeout);
    assert(selection.unavailable.length == 1);
    assert(selection.unavailable[0].requestId == "select-request");
    assert(selection.unavailable[0].presentation == PresentationKind.recoveryRequired);
    assert(selection.unavailable[0].snapshotId.length == 0);
    assert(!selection.attachAllowed && selection.selectionApplications == 0);
    selection.acknowledge(selection.currentAck);
    assert(selection.duplicateReplies == 1 && selection.selectionApplications == 0);
    assert(scheduler.calls.length == RequiredAckAttempts);
    foreach (call; scheduler.calls)
        assert(call.delay == 250.msecs && call.snapshotId.length == 0);

    auto successScheduler = new ControlledAckScheduler;
    auto success = new ViewSelectionProtocolModel(successScheduler,
            SelectView("select-success", "select-success-operation", "agent-2", 12));
    const current = success.currentAck;
    success.acknowledge(current);
    success.acknowledge(current);
    success.expire(success.currentTimeout);
    assert(success.attachAllowed && success.selectionApplications == 1);
    assert(success.duplicateReplies == 1 && success.offers == 1);
    assert(success.unavailable.length == 0);
    assert(successScheduler.cancellations == ["select-success-operation"]);
}

@("snapshot retries use three 250 ms attempts and stale timers cannot consume the budget")
unittest {
    auto scheduler = new ControlledAckScheduler;
    auto model = new AttachmentProtocolModel(scheduler);
    model.attach(AttachView("attach-1", WeakAddress.init, "agent-1", 11));
    assert(!model.continuationArrives());
    assert(model.state == AttachmentState.snapshotPending);
    assert(model.offers == 1 && model.resumedContinuations == 0);
    assert(scheduler.calls[0].delay == 250.msecs);

    const firstTimeout = model.currentTimeout;
    model.expire(firstTimeout);
    assert(model.offers == 2 && model.state == AttachmentState.snapshotPending);
    model.expire(firstTimeout);
    assert(model.staleTimers == 1 && model.offers == 2);

    model.expire(model.currentTimeout);
    assert(model.offers == 3);
    assert(scheduler.calls.length == RequiredAckAttempts);
    model.expire(model.currentTimeout);
    assert(model.state == AttachmentState.detached);
    assert(model.unavailable.length == 1);
    assert(model.unavailable[0].presentation == PresentationKind.recoveryRequired);
    assert(model.unavailable[0].error.length != 0);
    assert(model.resumedContinuations == 1);
    model.expire(model.currentTimeout);
    assert(model.offers == 3 && model.resumedContinuations == 1);
}

@("changed revisions trigger a fresh snapshot and duplicate current acknowledgments resume once")
unittest {
    auto scheduler = new ControlledAckScheduler;
    auto model = new AttachmentProtocolModel(scheduler);
    model.projectionRevision = 4;
    model.attach(AttachView("attach-1", WeakAddress.init, "agent-1", 11));
    model.continuationArrives();
    const staleOffer = model.currentAck;

    model.projectionRevision = 5;
    model.acknowledge(model.currentAck);
    assert(model.state == AttachmentState.snapshotPending);
    assert(model.offers == 2 && model.resumedContinuations == 0);
    assert(model.currentAck.projectionRevision == 5);
    assert(model.currentAck.snapshotId != staleOffer.snapshotId);

    model.acknowledge(staleOffer);
    assert(model.staleAcks == 1 && model.offers == 2);
    const current = model.currentAck;
    model.acknowledge(current);
    assert(model.state == AttachmentState.attached);
    assert(model.resumedContinuations == 1);
    model.acknowledge(current);
    assert(model.duplicateAcks == 1 && model.resumedContinuations == 1);
    assert(scheduler.cancellations.length != 0);
}

@("detach invalidates pending retries and releases a due continuation without a view")
unittest {
    auto scheduler = new ControlledAckScheduler;
    auto model = new AttachmentProtocolModel(scheduler);
    model.attach(AttachView("attach-1", WeakAddress.init, "agent-1", 11));
    model.continuationArrives();
    const staleTimer = model.currentTimeout;
    model.detach(DetachView("detach-1", "agent-1", 11));
    assert(model.state == AttachmentState.detached);
    assert(model.resumedContinuations == 1);
    model.expire(staleTimer);
    assert(model.staleTimers == 1 && model.offers == 1);
}

@("final ready and pipeline lifecycle controls share the bounded retry and typed-error policy")
unittest {
    LifecycleControlKind[] kinds = [
        LifecycleControlKind.turnFinal, LifecycleControlKind.ready,
        LifecycleControlKind.pipelineStarted, LifecycleControlKind.pipelineClosed
    ];
    foreach (kind; kinds) {
        auto scheduler = new ControlledAckScheduler;
        auto model = new LifecycleControlProtocolModel(scheduler, kind);
        const firstTimeout = model.currentTimeout;
        model.expire(firstTimeout);
        model.expire(firstTimeout);
        assert(model.offers == 2 && model.staleControls == 1);
        model.acknowledge(model.currentAck(false, "view rejected the control"));
        assert(model.offers == 3);
        model.expire(model.currentTimeout);
        assert(model.offers == RequiredAckAttempts);
        assert(model.unavailable.length == 1);
        assert(model.unavailable[0].presentation == PresentationKind.recoveryRequired);
        assert(model.unavailable[0].snapshotId.length == 0);
        assert(model.unavailable[0].error.length != 0);
        assert(!model.completed);
        foreach (call; scheduler.calls)
            assert(call.delay == 250.msecs && call.snapshotId.length == 0);
    }

    auto scheduler = new ControlledAckScheduler;
    auto success = new LifecycleControlProtocolModel(scheduler, LifecycleControlKind.turnFinal);
    const ack = success.currentAck;
    success.acknowledge(ack);
    success.acknowledge(ack);
    success.expire(success.currentTimeout);
    assert(success.completed && success.offers == 1);
    assert(success.unavailable.length == 0);
}

@(
        "every recoverable failure row closes once with independent outcomes and the durable resume permission")
unittest {
    FailureInput[] rows = [
        FailureInput(FailureStage.setupAfterMutation, durableResumeAllowed: true),
        FailureInput(FailureStage.advance, resultAvailable: false, durableResumeAllowed: true),
        FailureInput(FailureStage.postProcessDecision, resultAvailable: true,
                durableResumeAllowed: true),
        FailureInput(FailureStage.postProcessDecision, resultAvailable: true, durableResumeAllowed: false),
        FailureInput(FailureStage.observer, resultAvailable: true, durableResumeAllowed: true),
        FailureInput(FailureStage.none, resultAvailable: true, durableResumeAllowed: true, stopped: true,
                commitFailed: true),
        FailureInput(FailureStage.advance, commitFailed: true,
                durableResumeAllowed: true),
        FailureInput(FailureStage.none, resultAvailable: true, durableResumeAllowed: true, finalViewFailed: true),
        FailureInput(FailureStage.none, resultAvailable: true,
                durableResumeAllowed: true, statsPublicationFailed: true),
        FailureInput(FailureStage.none, resultAvailable: true,
                durableResumeAllowed: true, hostPublicationFailed: true)
    ];

    foreach (index, row; rows) {
        auto model = new RunProtocolModel;
        model.start(StartTurn("request", "run-" ~ decimalForTest(index), "query"));
        auto terminal = model.finish(row);
        auto decision = model.lastDecision;
        assert(model.publishedTerminals.length == 1);
        assert(!decision.scheduleContinuation);
        assert(!model.continuationOutstanding);
        assert(decision.hostNotified != row.hostPublicationFailed);
        assert(decision.statsPublished != row.statsPublicationFailed);
        // The durable marker is the only permission source: like the finalizer, the model
        // applies the port's answer to every stage.
        assert(terminal.resumeAllowed == row.durableResumeAllowed,
                "the durable permission is independent of the failure stage");

        auto host = new TerminalHostModel;
        host.expect(terminal.runId);
        if (decision.hostNotified) {
            assert(host.receive(terminal).kind == CommandResultKind.succeeded);
            assert(host.receive(terminal).kind == CommandResultKind.succeeded);
            assert(host.waiterReleases == 1);
        } else {
            assert(host.waiterReleases == 0, "a failed host send cannot falsely release its waiter");
        }

        if (row.stage == FailureStage.setupAfterMutation || row.stage == FailureStage.advance) {
            assert(terminal.execution.kind == ExecutionKind.failed);
            assert(terminal.resumeAllowed,
                    "the turn-start open marker survives a setup or advance failure");
            assert(terminal.execution.result.chat.length == 0);
            assert(decision.deferredSwitchAllowed == !row.commitFailed);
        }
        if (row.stage == FailureStage.postProcessDecision) {
            assert(terminal.execution.kind == ExecutionKind.processResult);
            assert(decision.deferredSwitchAllowed);
        }
        if (row.stage == FailureStage.observer) {
            assert(terminal.execution.kind == ExecutionKind.processResult);
            assert(terminal.presentation.kind == PresentationKind.failure);
            assert(!decision.deferredSwitchAllowed);
        }
        if (row.commitFailed) {
            assert(terminal.persistence.kind == PersistenceKind.error);
            assert(terminal.persistence.dirty);
            assert(!decision.deferredSwitchAllowed);
            if (row.stopped)
                assert(terminal.execution.kind == ExecutionKind.stopped);
        }
        if (row.finalViewFailed) {
            assert(terminal.execution.kind == ExecutionKind.completed);
            assert(terminal.presentation.kind == PresentationKind.recoveryRequired);
            assert(terminal.resumeAllowed);
            assert(!decision.deferredSwitchAllowed);
        }
        if (row.statsPublicationFailed) {
            assert(terminal.execution.kind == ExecutionKind.completed);
            assert(terminal.persistence.kind == PersistenceKind.success);
            assert(decision.deferredSwitchAllowed);
        }
        if (row.hostPublicationFailed) {
            assert(terminal.execution.kind == ExecutionKind.completed);
            assert(terminal.resumeAllowed);
            assert(!decision.deferredSwitchAllowed);
        }
    }
}

@("pipeline controls reject stale identities and preserve start lane fence close ordering")
unittest {
    auto scheduler = new ControlledAckScheduler;
    auto model = new PipelineProtocolModel(scheduler);
    const begin = BeginPipelineDisplay("begin-request", "display-1", "query");
    assert(model.begin(begin).kind == CommandResultKind.accepted);
    assert(model.begin(begin).kind == CommandResultKind.accepted);
    assert(model.events == ["typedStart:display-1"]);
    auto grant = model.acknowledgeStart("display-1");
    assert(grant.agentId == "main" && grant.attachmentEpoch == 7);

    PipelineLaneEnvelope lane;
    lane.agentId = grant.agentId;
    lane.attachmentEpoch = grant.attachmentEpoch;
    lane.displayId = grant.displayId;
    lane.sequence = 1;
    assert(model.lane(lane));
    assert(!model.lane(lane), "duplicate lanes do not advance the fence sequence");

    PipelineMetricDelta delta;
    delta.agentId = grant.agentId;
    delta.attachmentEpoch = grant.attachmentEpoch;
    delta.displayId = grant.displayId;
    delta.deltaId = "delta-1";
    assert(model.ingest(delta).accepted);
    assert(model.ingest(delta).accepted);
    assert(model.metricIngests == 1);

    auto prematureEnd = EndPipelineDisplay("end-early", "display-1",
            PipelineAssociationStatus.completed, 1);
    assert(model.end(prematureEnd).kind == CommandResultKind.failed);
    assert(model.offerFence(PipelineLaneFence(grant.agentId,
            grant.attachmentEpoch, grant.displayId, 0)).kind == CommandResultKind.failed);
    assert(model.fenceOffers == 0);
    const fence = PipelineLaneFence(grant.agentId, grant.attachmentEpoch, grant.displayId, 1);
    assert(model.offerFence(fence).kind == CommandResultKind.accepted);
    assert(model.offerFence(fence).kind == CommandResultKind.accepted);
    assert(model.fenceOffers == 1);
    assert(model.end(prematureEnd).kind == CommandResultKind.failed,
            "offering a fence cannot authorize close before its acknowledgment");

    auto staleAck = model.currentFenceAck;
    staleAck.displayId = "old-display";
    model.acknowledgeFence(staleAck);
    assert(model.staleFenceReplies == 1 && model.fenceOffers == 1);
    const firstTimeout = model.currentFenceTimeout;
    model.expireFence(firstTimeout);
    model.expireFence(firstTimeout);
    assert(model.fenceOffers == 2 && model.staleFenceReplies == 2);
    model.acknowledgeFence(model.currentFenceAck(false, "view rejected the lane fence"));
    assert(model.fenceOffers == 3);
    model.acknowledgeFence(model.currentFenceAck);
    model.acknowledgeFence(model.currentFenceAck);
    model.expireFence(model.currentFenceTimeout);
    assert(model.duplicateFenceReplies == 1 && model.fenceOffers == 3);
    assert(model.offerFence(fence).kind == CommandResultKind.succeeded);
    assert(model.fenceOffers == 3 && !model.lane(lane));

    auto end = EndPipelineDisplay("end-request", "display-1",
            PipelineAssociationStatus.completed, 1);
    assert(model.end(end).kind == CommandResultKind.succeeded);
    assert(model.end(end).kind == CommandResultKind.succeeded);
    assert(model.events == [
        "typedStart:display-1", "startAck:display-1", "metric:delta-1",
        "fence:display-1", "end:display-1"
    ]);
    assert(scheduler.calls.length == RequiredAckAttempts);
    foreach (call; scheduler.calls)
        assert(call.operationId == "display-1" && call.delay == 250.msecs);

    auto stale = delta;
    stale.deltaId = "delta-after-close";
    assert(!model.ingest(stale).accepted);
    assert(model.metricIngests == 1);
}

@("pipeline lane fence exhaustion is typed and cannot authorize terminal close")
unittest {
    auto scheduler = new ControlledAckScheduler;
    auto model = new PipelineProtocolModel(scheduler);
    model.begin(BeginPipelineDisplay("begin-request", "display-1", "query"));
    const premature = PipelineLaneFence("main", 7, "display-1", 0);
    assert(model.offerFence(premature).kind == CommandResultKind.failed);
    assert(model.fenceOffers == 0, "start acknowledgement gates lane fencing");
    const grant = model.acknowledgeStart("display-1");
    const fence = PipelineLaneFence(grant.agentId, grant.attachmentEpoch, grant.displayId, 0);
    assert(model.offerFence(fence).kind == CommandResultKind.accepted);
    model.expireFence(model.currentFenceTimeout);
    model.expireFence(model.currentFenceTimeout);
    model.expireFence(model.currentFenceTimeout);
    assert(model.fenceAttempts == RequiredAckAttempts);
    assert(model.fenceOffers == RequiredAckAttempts);
    assert(model.unavailable.length == 1);
    assert(model.unavailable[0].displayId == "display-1");
    assert(model.unavailable[0].presentation == PresentationKind.recoveryRequired);
    assert(model.unavailable[0].snapshotId.length == 0);
    assert(model.unavailable[0].error.length != 0);
    assert(model.end(EndPipelineDisplay("end-request", "display-1",
            PipelineAssociationStatus.failed, 0, "fence failed")).kind == CommandResultKind.failed);
    model.acknowledgeFence(model.currentFenceAck);
    assert(model.end(EndPipelineDisplay("end-retry", "display-1",
            PipelineAssociationStatus.completed, 0)).kind == CommandResultKind.failed);
    assert(model.offerFence(fence).kind == CommandResultKind.failed);
    foreach (call; scheduler.calls)
        assert(call.delay == 250.msecs && call.snapshotId.length == 0);
}

@("delete staging is idempotent and unknown activation or state outcomes forbid deletion")
unittest {
    auto model = new SessionProtocolModel;
    auto stage = StageSuccessor("stage-request", "delete-1", "old",
            AgentSessionDescriptor("new", "/trusted/new.json"));
    assert(model.stage(stage).kind == CommandResultKind.succeeded);
    assert(model.stage(stage).kind == CommandResultKind.succeeded);
    assert(model.stageLoads == 1);

    model.acknowledgeTimeout("delete-1");
    assert(!model.mayDeleteOld("delete-1"));
    assert(model.finishOldDelete("delete-1", ModelDeleteStatus.deleted)
            .kind == CommandResultKind.rejected);

    auto activate = ActivateSuccessor("activate-request", "delete-1", "old", "new");
    auto changed = model.activate(activate);
    assert(changed.result.kind == CommandResultKind.succeeded);
    assert(model.activate(activate) == changed);
    assert(model.activationSwaps == 1 && model.activeId == "new");

    model.acknowledge(changed, false);
    assert(!model.mayDeleteOld("delete-1"));
    assert(model.finishOldDelete("delete-1", ModelDeleteStatus.deleted)
            .kind == CommandResultKind.rejected);
    auto resynced = model.resync("delete-1");
    assert(resynced == changed);
    model.acknowledge(resynced, true);
    const writes = model.globalStateWrites;
    model.acknowledge(resynced, true);
    assert(model.globalStateWrites == writes);
    assert(model.mayDeleteOld("delete-1"));

    assert(model.finishOldDelete("delete-1", ModelDeleteStatus.notFound)
            .kind == CommandResultKind.failed);
    auto deleteFailed = model.finishOldDelete("delete-1", ModelDeleteStatus.failed);
    assert(deleteFailed.kind == CommandResultKind.failed);
    assert(model.activeId == "new", "old-file failure never rolls back the active successor");
    assert(model.finishOldDelete("delete-1", ModelDeleteStatus.deleted)
            .kind == CommandResultKind.succeeded);
    assert(model.finishOldDelete("delete-1", ModelDeleteStatus.notFound)
            .kind == CommandResultKind.succeeded);
}

@("deletion confirmation is scoped to its operation and preserved old-session identity")
unittest {
    auto model = new SessionProtocolModel;
    const firstStage = StageSuccessor("stage-1", "delete-1", "old",
            AgentSessionDescriptor("successor-1", "/trusted/successor-1.json"));
    assert(model.stage(firstStage).kind == CommandResultKind.succeeded);
    const firstChange = model.activate(ActivateSuccessor("activate-1",
            "delete-1", "old", "successor-1"));
    assert(firstChange.result.kind == CommandResultKind.succeeded);
    model.acknowledge(firstChange, true);
    assert(model.mayDeleteOld("delete-1"));
    assert(model.finishOldDelete("delete-1", ModelDeleteStatus.deleted)
            .kind == CommandResultKind.succeeded);

    const secondStage = StageSuccessor("stage-2", "delete-2", "successor-1",
            AgentSessionDescriptor("successor-2", "/trusted/successor-2.json"));
    assert(model.stage(secondStage).kind == CommandResultKind.succeeded);
    const secondChange = model.activate(ActivateSuccessor("activate-2",
            "delete-2", "successor-1", "successor-2"));
    assert(secondChange.result.kind == CommandResultKind.succeeded);
    assert(secondChange.oldActiveId == "successor-1");
    model.acknowledge(secondChange, true);
    assert(model.activeId == "successor-2" && model.activationSwaps == 2);
    assert(model.mayDeleteOld("delete-2"));
    assert(!model.mayDeleteOld("delete-1"), "an old operation cannot delete under a new successor");
    assert(model.finishOldDelete("delete-2", ModelDeleteStatus.notFound)
            .kind == CommandResultKind.failed,
            "delete-1 confirmation cannot make delete-2 NotFound successful");
    assert(model.activeId == "successor-2");
    assert(model.finishOldDelete("delete-2", ModelDeleteStatus.failed)
            .kind == CommandResultKind.failed);
    assert(model.finishOldDelete("delete-2", ModelDeleteStatus.deleted)
            .kind == CommandResultKind.succeeded);
    assert(model.finishOldDelete("delete-2", ModelDeleteStatus.notFound)
            .kind == CommandResultKind.succeeded);
    assert(model.activeId == "successor-2");
}

@("staging failures preserve the old assignment and cannot activate later")
unittest {
    auto model = new SessionProtocolModel;
    auto same = StageSuccessor("stage-request", "delete-1", "old",
            AgentSessionDescriptor("old", "/trusted/old.json"));
    assert(model.stage(same).kind == CommandResultKind.failed);
    auto changed = model.activate(ActivateSuccessor("activate-request", "delete-1", "old", "new"));
    assert(changed.result.kind == CommandResultKind.failed);
    assert(model.activeId == "old" && model.activationSwaps == 0);
    assert(!model.mayDeleteOld("delete-1"));

    model.waiting = false;
    auto distinct = StageSuccessor("stage-request-2", "delete-2", "old",
            AgentSessionDescriptor("new", "/trusted/new.json"));
    assert(model.stage(distinct).kind == CommandResultKind.rejected);
    assert(model.stageLoads == 0 && model.activeId == "old");
}

@("root cleanup waits for host agent and dependent barriers regardless of host completion order")
unittest {
    auto model = new CleanupBarrierModel("shutdown-1", ["pipeline", "memory"]);
    model.hostDone(HostDone("shutdown-1", CommandResult("host", CommandResultKind.succeeded)));
    assert(!model.completeRoot());
    model.dependentStopped(DependentUserStopped("shutdown-1", "pipeline",
            CommandResult("pipeline", CommandResultKind.succeeded)));
    assert(model.earlyDependentStops == 1);

    AgentStopped stopped;
    stopped.shutdownId = "shutdown-1";
    stopped.commitOutcome.kind = PersistenceKind.success;
    stopped.drainOutcome.kind = DrainKind.degraded;
    stopped.drainOutcome.error = "index drain reached its bound";
    model.agentStopped(stopped);
    model.agentStopped(stopped);
    model.hostDone(HostDone("shutdown-1", CommandResult("host", CommandResultKind.succeeded)));
    assert(!model.completeRoot());

    model.dependentStopped(DependentUserStopped("shutdown-1", "pipeline",
            CommandResult("pipeline", CommandResultKind.succeeded)));
    model.dependentStopped(DependentUserStopped("shutdown-1", "pipeline",
            CommandResult("pipeline", CommandResultKind.succeeded)));
    model.dependentStopped(DependentUserStopped("shutdown-1", "memory",
            CommandResult("memory", CommandResultKind.failed, "stop failed")));
    assert(model.completeRoot());
    assert(model.completeRoot());
    assert(model.destructions == 1);
    assert(model.agentOutcome.drainOutcome.kind == DrainKind.degraded);
    assert(model.events == [
        "agentStopped", "dependent:pipeline", "dependent:memory",
        "servicesDestroyed", "finalStateWritten", "actorSystemTeardown",
        "poolFinished"
    ]);
}

@("actor down without AgentStopped remains unconfirmed and cannot masquerade as a graceful barrier")
unittest {
    auto model = new CleanupBarrierModel("shutdown-1", ["worker"]);
    model.hostDone(HostDone("shutdown-1", CommandResult("host", CommandResultKind.succeeded)));
    assert(!model.completeRoot());
    model.agentDown("shutdown-1");
    assert(model.unconfirmed);
    assert(model.agentOutcome.commitOutcome.dirty);
    assert(model.agentOutcome.drainOutcome.kind == DrainKind.unconfirmed);
    model.dependentStopped(DependentUserStopped("shutdown-1", "worker",
            CommandResult("worker", CommandResultKind.succeeded)));
    assert(model.completeRoot());
    assert(!model.stoppedAcknowledged);
    assert(model.destructions == 1);
}

private JSONValue ownershipJson() {
    return parseJSON(`{"nested":{"value":1}}`);
}

private void setOwnershipValue(ref JSONValue value, long replacement) {
    value["nested"]["value"] = replacement;
}

private void assertOwnershipValue(JSONValue value, long expected = 1) {
    assert(value["nested"]["value"].integer == expected);
}

private AgentViewSnapshot ownershipSnapshot() {
    AgentViewSnapshot snapshot;
    snapshot.agentId = "agent-1";
    snapshot.attachmentEpoch = 9;
    snapshot.operationId = "operation-1";
    snapshot.snapshotId = "snapshot-1";
    snapshot.turns = [UiTurnData(1, 2, 3)];
    snapshot.blocks = [
        UiBlockData(turnId: 1, id: "answer", body: "body-original", resultKeys: [
            "key-original"
        ], resultValues: ["value-original"])
    ];
    snapshot.inputHistory = ["query-original"];
    return snapshot;
}

private void assertSnapshotPayload(AgentViewSnapshot snapshot) {
    assert(snapshot.agentId == "agent-1" && snapshot.attachmentEpoch == 9);
    assert(snapshot.operationId == "operation-1" && snapshot.snapshotId == "snapshot-1");
    assert(snapshot.turns.length == 1);
    assert(snapshot.turns[0].id == 1 && snapshot.turns[0].state == 2);
    assert(snapshot.turns[0].messageCount == 3);
    assert(snapshot.blocks.length == 1);
    assert(snapshot.blocks[0].id == "answer" && snapshot.blocks[0].body == "body-original");
    assert(snapshot.blocks[0].resultKeys == ["key-original"]);
    assert(snapshot.blocks[0].resultValues == ["value-original"]);
    assert(snapshot.inputHistory == ["query-original"]);
}

private void mutateSnapshotPayload(ref AgentViewSnapshot snapshot, string marker) {
    snapshot.turns[0].messageCount = 99;
    snapshot.blocks[0].id = marker;
    snapshot.blocks[0].body = marker;
    snapshot.blocks[0].resultKeys[0] = marker;
    snapshot.blocks[0].resultValues[0] = marker;
    snapshot.inputHistory[0] = marker;
}

private Chat.MessageT[] ownershipChat() {
    Message plain;
    plain.content = "plain-original";
    plain.metadata = ownershipJson();
    plain.saveData = ownershipJson();

    ToolMessage tool;
    tool.thinking = "tool-original";
    tool.toolCalls = ownershipJson();
    tool.metadata = ownershipJson();
    tool.saveData = ownershipJson();

    ToolResponse response;
    response.content = "response-original";
    response.metadata = ownershipJson();
    response.saveData = ownershipJson();

    VisionMessage vision;
    vision.content = "vision-original";
    vision.metadata = ownershipJson();

    return [
        Chat.MessageT(plain), Chat.MessageT(tool), Chat.MessageT(response),
        Chat.MessageT(vision)
    ];
}

private void mutateChatPayload(ref Chat.MessageT message, long replacement) {
    message.match!((ref Message value) {
        setOwnershipValue(value.metadata, replacement);
        setOwnershipValue(value.saveData, replacement);
    }, (ref ToolMessage value) {
        setOwnershipValue(value.toolCalls, replacement);
        setOwnershipValue(value.metadata, replacement);
        setOwnershipValue(value.saveData, replacement);
    }, (ref ToolResponse value) {
        setOwnershipValue(value.metadata, replacement);
        setOwnershipValue(value.saveData, replacement);
    }, (ref VisionMessage value) {
        setOwnershipValue(value.metadata, replacement);
    });
}

private void assertChatPayload(Chat.MessageT message, long expected = 1) {
    message.match!((Message value) {
        assert(value.content == "plain-original");
        assertOwnershipValue(value.metadata, expected);
        assertOwnershipValue(value.saveData, expected);
    }, (ToolMessage value) {
        assert(value.thinking == "tool-original");
        assertOwnershipValue(value.toolCalls, expected);
        assertOwnershipValue(value.metadata, expected);
        assertOwnershipValue(value.saveData, expected);
    }, (ToolResponse value) {
        assert(value.content == "response-original");
        assertOwnershipValue(value.metadata, expected);
        assertOwnershipValue(value.saveData, expected);
    }, (VisionMessage value) {
        assert(value.content == "vision-original");
        assertOwnershipValue(value.metadata, expected);
    });
}

private TurnTerminal ownershipTerminal() {
    TurnTerminal terminal;
    terminal.runId = "run-1";
    terminal.terminalId = "terminal-1";
    terminal.execution.kind = ExecutionKind.processResult;
    terminal.execution.result.status = ProcessResult.Status.ok;
    terminal.execution.result.chat = ownershipChat();
    terminal.session.descriptor = AgentSessionDescriptor("session-1", "/trusted/session-1.json");
    terminal.session.title = "title-original";
    terminal.session.extra = ownershipJson();
    terminal.resumeAllowed = true;
    return terminal;
}

private void assertTerminalPayload(TurnTerminal terminal, long expected = 1) {
    assert(terminal.runId == "run-1" && terminal.terminalId == "terminal-1");
    assert(terminal.execution.kind == ExecutionKind.processResult);
    assert(terminal.session.descriptor.sessionId == "session-1");
    assert(terminal.session.title == "title-original" && terminal.resumeAllowed);
    assert(terminal.execution.result.chat.length == 4);
    foreach (message; terminal.execution.result.chat)
        assertChatPayload(message, expected);
    assertOwnershipValue(terminal.session.extra, expected);
}

private void mutateTerminalPayload(ref TurnTerminal terminal, long replacement) {
    foreach (ref message; terminal.execution.result.chat)
        mutateChatPayload(message, replacement);
    setOwnershipValue(terminal.session.extra, replacement);
}

private PipelineMetricDelta ownershipDelta() {
    PipelineMetricDelta delta;
    delta.agentId = "agent-1";
    delta.attachmentEpoch = 9;
    delta.displayId = "display-1";
    delta.deltaId = "delta-1";
    delta.events = [
        ToolCallEvent(agentName: "agent-1", toolName: "tool-original", arguments: ownershipJson(),
                timestamp: 123, success: true, result: "result-original", responseTimeMs: 45)
    ];
    return delta;
}

private void assertDeltaPayload(PipelineMetricDelta delta, long expected = 1) {
    assert(delta.agentId == "agent-1" && delta.attachmentEpoch == 9);
    assert(delta.displayId == "display-1" && delta.deltaId == "delta-1");
    assert(delta.events.length == 1);
    assert(delta.events[0].toolName == "tool-original");
    assert(delta.events[0].result == "result-original" && delta.events[0].success);
    assert(delta.events[0].timestamp == 123 && delta.events[0].responseTimeMs == 45);
    assertOwnershipValue(delta.events[0].arguments, expected);
}

private LlmConfig ownershipInvocationConfig() {
    NudgeConfig nudges;
    nudges.keepReasoning.softNudges = ["keep-soft-original"];
    nudges.keepReasoning.hardNudges = ["keep-hard-original"];
    nudges.recovery.softNudges = ["recovery-soft-original"];
    nudges.recovery.hardNudges = ["recovery-hard-original"];

    CodeModelConfig selected;
    selected.display = "selected-display";
    selected.modelName = "selected-model";
    selected.nudges = typeof(selected.nudges)(nudges);
    selected.toolBroker.hiddenTags = typeof(selected.toolBroker.hiddenTags)([
        "hidden-original"
    ]);
    selected.toolBroker.alwaysOn = typeof(selected.toolBroker.alwaysOn)([
        "always-original"
    ]);
    selected.toolBroker.groups = typeof(selected.toolBroker.groups)(
            ["research": GroupConfig("group-original", ["tool-original"])]);

    LlmConfig authoritative;
    authoritative.codeModels = [CodeModelConfig.init, selected];
    authoritative.activeCodeModelIndex = 1;
    return cloneInvocationConfig(authoritative);
}

private void assertInvocationConfigPayload(LlmConfig config) {
    assert(config.codeModels.length == 1 && config.activeCodeModelIndex == 0);
    auto model = config.activeCodeModel();
    assert(model.display == "selected-display" && model.modelName == "selected-model");
    assert(!model.nudges.isNull);
    auto nudges = model.nudges.get;
    assert(nudges.keepReasoning.softNudges == ["keep-soft-original"]);
    assert(nudges.keepReasoning.hardNudges == ["keep-hard-original"]);
    assert(nudges.recovery.softNudges == ["recovery-soft-original"]);
    assert(nudges.recovery.hardNudges == ["recovery-hard-original"]);
    assert(!model.toolBroker.hiddenTags.isNull);
    assert(model.toolBroker.hiddenTags.get == ["hidden-original"]);
    assert(!model.toolBroker.alwaysOn.isNull);
    assert(model.toolBroker.alwaysOn.get == ["always-original"]);
    assert(!model.toolBroker.groups.isNull);
    auto groups = model.toolBroker.groups.get;
    assert(groups.length == 1 && ("research" in groups));
    assert(groups["research"].description == "group-original");
    assert(groups["research"].tools == ["tool-original"]);
}

private void mutateInvocationConfigPayload(ref LlmConfig config, string marker) {
    config.codeModels[0].display = marker;
    auto nudges = config.codeModels[0].nudges.get;
    nudges.keepReasoning.softNudges[0] = marker;
    nudges.keepReasoning.hardNudges[0] = marker;
    nudges.recovery.softNudges[0] = marker;
    nudges.recovery.hardNudges[0] = marker;
    config.codeModels[0].toolBroker.hiddenTags.get[0] = marker;
    config.codeModels[0].toolBroker.alwaysOn.get[0] = marker;
    config.codeModels[0].toolBroker.groups.get["research"].description = marker;
    config.codeModels[0].toolBroker.groups.get["research"].tools[0] = marker;
}

@("snapshot outboxes detach nested view data on send and retry")
unittest {
    auto snapshot = ownershipSnapshot();
    assertSnapshotPayload(snapshot);
    auto retainedSource = snapshot;
    auto retry = snapshot;
    AgentViewSnapshot[] outbox;
    sendValue(snapshot, outbox);
    sendValue(retry, outbox);
    assert(snapshot.turns is null && snapshot.blocks is null && snapshot.inputHistory is null);
    assert(retry.turns is null && retry.blocks is null && retry.inputHistory is null);
    assert(snapshot.agentId.length == 0 && retry.agentId.length == 0);
    assert(outbox.length == 2);
    mutateSnapshotPayload(retainedSource, "source-mutated");
    foreach (received; outbox)
        assertSnapshotPayload(received);
    mutateSnapshotPayload(outbox[0], "first-copy-mutated");
    assertSnapshotPayload(outbox[1]);
}

@("terminal outboxes detach all chat variants and session JSON on send and retry")
unittest {
    auto terminal = ownershipTerminal();
    assertTerminalPayload(terminal);
    auto retainedSource = terminal;
    auto retry = terminal;
    TurnTerminal[] outbox;
    sendValue(terminal, outbox);
    sendValue(retry, outbox);
    assert(terminal.execution.result.chat is null && retry.execution.result.chat is null);
    assert(terminal.session.extra == JSONValue.init && retry.session.extra == JSONValue.init);
    assert(terminal.runId.length == 0 && retry.runId.length == 0);
    assert(outbox.length == 2);
    mutateTerminalPayload(retainedSource, 9);
    foreach (received; outbox)
        assertTerminalPayload(received);
    mutateTerminalPayload(outbox[0], 7);
    assertTerminalPayload(outbox[1]);
}

@("metric outboxes detach tool event arrays and argument JSON on send and retry")
unittest {
    auto delta = ownershipDelta();
    assertDeltaPayload(delta);
    auto retainedSource = delta;
    auto retry = delta;
    PipelineMetricDelta[] outbox;
    sendValue(delta, outbox);
    sendValue(retry, outbox);
    assert(delta.events is null && retry.events is null);
    assert(delta.deltaId.length == 0 && retry.deltaId.length == 0);
    assert(outbox.length == 2);
    retainedSource.events[0].toolName = "source-mutated";
    setOwnershipValue(retainedSource.events[0].arguments, 9);
    foreach (received; outbox)
        assertDeltaPayload(received);
    outbox[0].events[0].toolName = "first-copy-mutated";
    setOwnershipValue(outbox[0].events[0].arguments, 7);
    assertDeltaPayload(outbox[1]);
}

@("grant outboxes detach selected invocation configuration on send and retry")
unittest {
    PipelineDisplayGrant grant;
    grant.agentId = "main";
    grant.attachmentEpoch = 9;
    grant.displayId = "display-1";
    grant.contextMax = 4096;
    grant.invocationConfig = ownershipInvocationConfig();
    grant.modelDisplay = "selected-display";
    assertInvocationConfigPayload(grant.invocationConfig);
    auto retainedSource = grant;
    auto retry = grant;
    PipelineDisplayGrant[] outbox;
    sendValue(grant, outbox);
    sendValue(retry, outbox);
    assert(grant.invocationConfig.codeModels is null);
    assert(retry.invocationConfig.codeModels is null);
    assert(grant.displayId.length == 0 && retry.displayId.length == 0);
    assert(outbox.length == 2);
    mutateInvocationConfigPayload(retainedSource.invocationConfig, "source-mutated");
    foreach (received; outbox) {
        assert(received.agentId == "main" && received.attachmentEpoch == 9);
        assert(received.displayId == "display-1" && received.contextMax == 4096);
        assert(received.modelDisplay == "selected-display");
        assertInvocationConfigPayload(received.invocationConfig);
    }
    mutateInvocationConfigPayload(outbox[0].invocationConfig, "first-copy-mutated");
    assertInvocationConfigPayload(outbox[1].invocationConfig);
}

private string decimalForTest(size_t value) {
    import std.conv : to;

    return value.to!string;
}
