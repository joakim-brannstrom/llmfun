/// Agent-side exclusive-view attachment and required-control handshakes.
/// Snapshot acceptance gates live deltas and pauses one logical continuation without creating a work queue.
module llm.agent.attachment;

import logger = std.logger;
import std.algorithm : map;
import std.array : array;
import std.conv : to;
import std.exception : collectException;

import llm.agent.protocol;
import llm.ui.types : UiBlockData;
import my.actor : WeakAddress;

interface AgentSnapshotBuilder {
    AgentViewSnapshot build(string agentId, ulong attachmentEpoch,
            string operationId, string snapshotId);
    ulong projectionRevision();
}

struct SnapshotBuildReport {
    string agentId;
    ulong attachmentEpoch;
    string operationId, snapshotId;
    ulong projectionRevision;
    long buildNanos;
    size_t projectedBytes;
    size_t turnCount, blockCount, inputHistoryCount;
}

interface SnapshotBuildInstrumentation {
    void observeSnapshotBuild(SnapshotBuildReport report);
}

interface AgentViewSink {
    void sendSnapshot(WeakAddress destination, AgentViewSnapshot snapshot);
    void sendLifecycleControl(WeakAddress destination, LifecycleControl control);
    void attachmentAccepted(string requestId);
    void attachmentUnavailable(AttachmentUnavailable outcome);
    void sessionSwitchFinalized(SessionSwitchFinalization outcome);
}

struct LifecycleStartResult {
    bool synchronousFailure;
    string error;
}

final class AgentAttachment {
    private {
        AgentSnapshotBuilder builder;
        AgentViewSink sink;
        ViewAckScheduler scheduler;
        SnapshotBuildInstrumentation instrumentation;
        void delegate() resumeContinuation;

        WeakAddress destination;
        string agentId;
        ulong attachmentEpoch;
        string requestId;
        string operationId;
        string snapshotId;
        string attachedOperationId;
        string attachedSnapshotId;
        ulong offeredRevision;
        ulong operationSequence;
        ulong snapshotSequence;
        uint attempts;
        bool stepDue;
        AttachmentState attachmentState = AttachmentState.detached;
        bool recoveryRequired;
        size_t staleAcks;
        size_t duplicateAcks;
        size_t staleTimers;
        size_t continuationResumptions;

        bool lifecyclePending;
        LifecycleControl lifecycleControl;
        uint lifecycleAttempts;
        bool readyAfterFinal;
        size_t staleLifecycleAcks;
    }

    this(AgentSnapshotBuilder builder, AgentViewSink sink, ViewAckScheduler scheduler,
            void delegate() resumeContinuation, SnapshotBuildInstrumentation instrumentation = null)
    in (builder !is null)
    in (sink !is null)
    in (scheduler !is null)
    in (resumeContinuation !is null) {
        this.builder = builder;
        this.sink = sink;
        this.scheduler = scheduler;
        this.resumeContinuation = resumeContinuation;
        this.instrumentation = instrumentation;
    }

    AttachmentState state() const @safe nothrow {
        return attachmentState;
    }

    bool liveDeltasEnabled() const @safe nothrow {
        return attachmentState == AttachmentState.attached && !recoveryRequired;
    }

    bool continuationPaused() const @safe nothrow {
        return attachmentState == AttachmentState.snapshotPending;
    }

    bool hasDueContinuation() const @safe nothrow {
        return stepDue;
    }

    bool presentationRecoveryRequired() const @safe nothrow {
        return recoveryRequired;
    }

    bool requiredLifecyclePending() const @safe nothrow {
        return lifecyclePending;
    }

    uint snapshotAttempts() const @safe nothrow {
        return attempts;
    }

    size_t staleAckCount() const @safe nothrow {
        return staleAcks;
    }

    size_t duplicateAckCount() const @safe nothrow {
        return duplicateAcks;
    }

    size_t staleTimerCount() const @safe nothrow {
        return staleTimers;
    }

    size_t staleLifecycleAckCount() const @safe nothrow {
        return staleLifecycleAcks;
    }

    size_t resumedContinuationCount() const @safe nothrow {
        return continuationResumptions;
    }

    string currentOperationId() const @safe nothrow {
        return operationId;
    }

    string currentSnapshotId() const @safe nothrow {
        return snapshotId;
    }

    ulong currentOfferedRevision() const @safe nothrow {
        return offeredRevision;
    }

    string currentAgentId() const @safe nothrow {
        return agentId;
    }

    ulong currentAttachmentEpoch() const @safe nothrow {
        return attachmentEpoch;
    }

    WeakAddress currentDestination() {
        return destination;
    }

    LifecycleControl currentLifecycleControl() const {
        return ownedLifecycleControl(lifecycleControl);
    }

    void attach(AttachView command, bool continuationDue = false) {
        cancelCurrentControls();
        agentId = command.agentId;
        attachmentEpoch = command.attachmentEpoch;
        destination = command.destination;
        requestId = command.requestId;
        operationId = nextOperation("attachment");
        snapshotId = null;
        attachedOperationId = null;
        attachedSnapshotId = null;
        offeredRevision = 0;
        snapshotSequence = 0;
        attempts = 0;
        attachmentState = AttachmentState.snapshotPending;
        stepDue = stepDue || continuationDue;
        offerSnapshot();
    }

    bool detach(DetachView command) {
        if (command.agentId != agentId || command.attachmentEpoch != attachmentEpoch)
            return false;
        cancelCurrentControls();
        attachmentState = AttachmentState.detached;
        destination = WeakAddress.init;
        requestId = null;
        operationId = null;
        snapshotId = null;
        attachedOperationId = null;
        attachedSnapshotId = null;
        resumeDueContinuation();
        return true;
    }

    /// Returns true only when the current continuation was retained for a later resume.
    bool deferContinuation() {
        if (attachmentState != AttachmentState.snapshotPending)
            return false;
        stepDue = true;
        return true;
    }

    void acknowledge(SnapshotAck ack) {
        if (attachmentState == AttachmentState.attached
                && ack.agentId == agentId && ack.attachmentEpoch == attachmentEpoch
                && ack.operationId == attachedOperationId && ack.snapshotId == attachedSnapshotId) {
            ++duplicateAcks;
            return;
        }
        if (attachmentState != AttachmentState.snapshotPending || !matchesSnapshot(ack.agentId,
                ack.attachmentEpoch, ack.operationId, ack.snapshotId)) {
            ++staleAcks;
            return;
        }
        if (ack.projectionRevision != offeredRevision) {
            retrySnapshot("acknowledged revision differs from the offered snapshot");
            return;
        }
        if (!ack.accepted) {
            retrySnapshot(ack.error.length == 0
                    ? "the selected view rejected the snapshot" : ack.error);
            return;
        }
        if (builder.projectionRevision() != offeredRevision) {
            retrySnapshot("projection changed before snapshot acknowledgment");
            return;
        }

        cancelOperation(operationId);
        attachmentState = AttachmentState.attached;
        attachedOperationId = operationId;
        attachedSnapshotId = snapshotId;
        recoveryRequired = false;
        auto acceptedRequest = requestId;
        requestId = null;
        try
            sink.attachmentAccepted(acceptedRequest);
        catch (Exception e)
            logger.errorf("attachment %s host acknowledgment failed: %s",
                    operationId, e.msg).collectException;
        resumeDueContinuation();
    }

    LifecycleStartResult closeRun(string runId, string terminalId) {
        if (runId.length == 0 || terminalId.length == 0 || recoveryRequired
                || attachmentState != AttachmentState.attached)
            return LifecycleStartResult.init;
        if (lifecyclePending)
            return LifecycleStartResult(true, "a previous required view control is still pending");
        return startLifecycleOperation(LifecycleControlKind.turnFinal, runId,
                terminalId, true, runId ~ ":" ~ terminalId ~ ":");
    }

    LifecycleStartResult restoreRunLifecycle(string runId, string terminalId, string displayId) {
        if (runId.length == 0 || terminalId.length == 0 || displayId.length == 0
                || recoveryRequired || attachmentState != AttachmentState.attached)
            return LifecycleStartResult.init;
        if (lifecyclePending)
            return LifecycleStartResult(true, "a previous required view control is still pending");
        return startLifecycleOperation(LifecycleControlKind.turnFinal, runId, terminalId,
                true, runId ~ ":" ~ terminalId ~ ":pipeline-" ~ displayId ~ ":", displayId);
    }

    void acknowledge(ReadyAck ack) {
        if (!lifecyclePending || !matchesLifecycle(ack)) {
            ++staleLifecycleAcks;
            return;
        }
        if (!ack.accepted) {
            retryLifecycle(ack.error.length == 0
                    ? "the selected view rejected the lifecycle control" : ack.error);
            return;
        }

        const completed = lifecycleControl;
        const sendReady = readyAfterFinal && completed.kind == LifecycleControlKind.turnFinal;
        lifecyclePending = false;
        readyAfterFinal = false;
        cancelOperation(completed.operationId);
        if (sendReady && attachmentState == AttachmentState.attached && !recoveryRequired) {
            startLifecycle(LifecycleControlKind.ready, completed.runId,
                    completed.terminalId, false, completed.displayId);
            return;
        }
        if (completed.kind == LifecycleControlKind.ready || sendReady)
            publishSwitchFinalized(completed, null);
    }

    void expire(ViewAckTimeout timeout) {
        if (attachmentState == AttachmentState.snapshotPending && timeout.attempt == attempts
                && matchesSnapshot(timeout.agentId, timeout.attachmentEpoch,
                    timeout.operationId, timeout.snapshotId)) {
            retrySnapshot("snapshot acknowledgment timed out");
            return;
        }
        if (lifecyclePending && timeout.attempt == lifecycleAttempts && timeout.snapshotId.length == 0
                && matchesLifecycle(timeout.agentId, timeout.attachmentEpoch,
                    timeout.operationId, timeout.runId, timeout.terminalId, timeout.displayId)) {
            retryLifecycle("required lifecycle control timed out");
            return;
        }
        ++staleTimers;
    }

    ViewAckTimeout timeoutFor(string candidateOperation, string candidateSnapshot) const {
        ViewAckTimeout timeout;
        if (attachmentState == AttachmentState.snapshotPending
                && operationId == candidateOperation && snapshotId == candidateSnapshot) {
            timeout.agentId = agentId;
            timeout.attachmentEpoch = attachmentEpoch;
            timeout.operationId = operationId;
            timeout.snapshotId = snapshotId;
            timeout.attempt = attempts;
            return timeout;
        }
        if (lifecyclePending && lifecycleControl.operationId == candidateOperation
                && candidateSnapshot.length == 0) {
            timeout.agentId = lifecycleControl.agentId;
            timeout.attachmentEpoch = lifecycleControl.attachmentEpoch;
            timeout.operationId = lifecycleControl.operationId;
            timeout.runId = lifecycleControl.runId;
            timeout.terminalId = lifecycleControl.terminalId;
            timeout.displayId = lifecycleControl.displayId;
            timeout.attempt = lifecycleAttempts;
        }
        return timeout;
    }

    private void offerSnapshot() {
        import std.datetime.stopwatch : AutoStart, StopWatch;

        ++attempts;
        ++snapshotSequence;
        snapshotId = operationId ~ "-snapshot-" ~ snapshotSequence.to!string;
        try {
            auto watch = StopWatch(AutoStart.yes);
            auto outgoing = builder.build(agentId, attachmentEpoch, operationId, snapshotId);
            scope (exit)
                outgoing = AgentViewSnapshot.init;
            watch.stop();
            outgoing.agentId = agentId;
            outgoing.attachmentEpoch = attachmentEpoch;
            outgoing.operationId = operationId;
            outgoing.snapshotId = snapshotId;
            offeredRevision = outgoing.projectionRevision;
            reportSnapshotBuild(outgoing, watch.peek.total!"nsecs");
            sink.sendSnapshot(destination, ownedSnapshot(outgoing));
            scheduler.schedule(operationId, snapshotId, RequiredAckTimeout);
        } catch (Exception e)
            failSnapshot(e.msg);
    }

    private void retrySnapshot(string error) {
        if (attempts >= RequiredAckAttempts) {
            failSnapshot(error);
            return;
        }
        offerSnapshot();
    }

    private void failSnapshot(string error) {
        AttachmentUnavailable outcome;
        outcome.requestId = requestId;
        outcome.agentId = agentId;
        outcome.attachmentEpoch = attachmentEpoch;
        outcome.operationId = operationId;
        outcome.snapshotId = snapshotId;
        outcome.presentation = PresentationKind.recoveryRequired;
        outcome.error = error;
        cancelCurrentControls();
        attachmentState = AttachmentState.detached;
        destination = WeakAddress.init;
        requestId = null;
        operationId = null;
        snapshotId = null;
        attachedOperationId = null;
        attachedSnapshotId = null;
        recoveryRequired = true;
        publishUnavailable(outcome);
        resumeDueContinuation();
    }

    private LifecycleStartResult startLifecycle(LifecycleControlKind kind, string runId,
            string terminalId, bool chainReady, string restorationDisplayId = null) {
        return startLifecycleOperation(kind, runId, terminalId, chainReady,
                null, restorationDisplayId);
    }

    private LifecycleStartResult startLifecycleOperation(LifecycleControlKind kind, string runId,
            string terminalId, bool chainReady, string operationPrefix,
            string restorationDisplayId = null) {
        lifecycleControl = LifecycleControl.init;
        lifecycleControl.agentId = agentId;
        lifecycleControl.attachmentEpoch = attachmentEpoch;
        lifecycleControl.operationId = operationPrefix.length == 0
            ? nextOperation("lifecycle") : nextOperation(operationPrefix);
        lifecycleControl.runId = runId;
        lifecycleControl.terminalId = terminalId;
        lifecycleControl.displayId = restorationDisplayId.idup;
        lifecycleControl.projectionRevision = builder.projectionRevision();
        lifecycleControl.kind = kind;
        lifecycleAttempts = 1;
        lifecyclePending = true;
        readyAfterFinal = chainReady;
        LifecycleStartResult result;
        try {
            sink.sendLifecycleControl(destination, ownedLifecycleControl(lifecycleControl));
            scheduler.schedule(lifecycleControl.operationId, null, RequiredAckTimeout);
        } catch (Exception e) {
            failLifecycle(e.msg);
            result.synchronousFailure = true;
            result.error = e.msg;
        }
        return result;
    }

    private void retryLifecycle(string error) {
        if (lifecycleAttempts >= RequiredAckAttempts) {
            failLifecycle(error);
            return;
        }
        ++lifecycleAttempts;
        try {
            sink.sendLifecycleControl(destination, ownedLifecycleControl(lifecycleControl));
            scheduler.schedule(lifecycleControl.operationId, null, RequiredAckTimeout);
        } catch (Exception e)
            failLifecycle(e.msg);
    }

    private void failLifecycle(string error) {
        if (!lifecyclePending)
            return;
        AttachmentUnavailable outcome;
        outcome.agentId = lifecycleControl.agentId;
        outcome.attachmentEpoch = lifecycleControl.attachmentEpoch;
        outcome.operationId = lifecycleControl.operationId;
        outcome.runId = lifecycleControl.runId;
        outcome.terminalId = lifecycleControl.terminalId;
        outcome.displayId = lifecycleControl.displayId;
        outcome.presentation = PresentationKind.recoveryRequired;
        outcome.error = error;
        lifecyclePending = false;
        readyAfterFinal = false;
        recoveryRequired = true;
        cancelOperation(outcome.operationId);
        publishUnavailable(outcome);
        publishSwitchFinalized(lifecycleControl, error);
        resumeDueContinuation();
    }

    private void reportSnapshotBuild(AgentViewSnapshot snapshot, long buildNanos) {
        if (instrumentation is null)
            return;
        SnapshotBuildReport report;
        report.agentId = snapshot.agentId;
        report.attachmentEpoch = snapshot.attachmentEpoch;
        report.operationId = snapshot.operationId;
        report.snapshotId = snapshot.snapshotId;
        report.projectionRevision = snapshot.projectionRevision;
        report.buildNanos = buildNanos;
        report.projectedBytes = agentViewSnapshotUtf8Bytes(snapshot);
        report.turnCount = snapshot.turns.length;
        report.blockCount = snapshot.blocks.length;
        report.inputHistoryCount = snapshot.inputHistory.length;
        scope (exit)
            report = SnapshotBuildReport.init;
        try
            instrumentation.observeSnapshotBuild(report);
        catch (Exception e)
            logger.errorf("attachment %s snapshot instrumentation failed: %s",
                    snapshot.operationId, e.msg).collectException;
    }

    private void publishSwitchFinalized(LifecycleControl completed, string error) {
        SessionSwitchFinalization outcome;
        outcome.runId = completed.runId;
        outcome.terminalId = completed.terminalId;
        outcome.successful = error.length == 0;
        outcome.error = error;
        try
            sink.sessionSwitchFinalized(outcome);
        catch (Exception e)
            logger.errorf("attachment %s switch-finalization publication failed: %s",
                    completed.operationId, e.msg).collectException;
    }

    private void publishUnavailable(AttachmentUnavailable outcome) {
        try
            sink.attachmentUnavailable(outcome);
        catch (Exception e)
            logger.errorf("attachment %s unavailable publication failed: %s",
                    outcome.operationId, e.msg).collectException;
    }

    private bool matchesSnapshot(string candidateAgent, ulong candidateEpoch,
            string candidateOperation, string candidateSnapshot) const {
        return candidateAgent == agentId && candidateEpoch == attachmentEpoch
            && candidateOperation == operationId && candidateSnapshot == snapshotId;
    }

    private bool matchesLifecycle(ReadyAck ack) const {
        return matchesLifecycle(ack.agentId, ack.attachmentEpoch,
                ack.operationId, ack.runId, ack.terminalId, ack.displayId)
            && ack.projectionRevision == lifecycleControl.projectionRevision
            && ack.kind == lifecycleControl.kind;
    }

    private bool matchesLifecycle(string candidateAgent, ulong candidateEpoch,
            string candidateOperation, string candidateRun,
            string candidateTerminal, string candidateDisplay) const {
        return candidateAgent == lifecycleControl.agentId && candidateEpoch == lifecycleControl.attachmentEpoch
            && candidateOperation == lifecycleControl.operationId
            && candidateRun == lifecycleControl.runId
            && candidateTerminal == lifecycleControl.terminalId
            && candidateDisplay == lifecycleControl.displayId;
    }

    private string nextOperation(string kind) {
        ++operationSequence;
        return agentId ~ "-" ~ kind ~ "-" ~ operationSequence.to!string;
    }

    private void cancelCurrentControls() {
        const canceledLifecycle = ownedLifecycleControl(lifecycleControl);
        const settleSwitch = lifecyclePending;
        if (operationId.length != 0)
            cancelOperation(operationId);
        if (settleSwitch)
            cancelOperation(canceledLifecycle.operationId);
        lifecyclePending = false;
        lifecycleControl = LifecycleControl.init;
        lifecycleAttempts = 0;
        readyAfterFinal = false;
        // Canceling the receiver ends its remaining presentation obligation.
        // Settle as detached to release a deferred session switch that cannot receive a later ACK.
        if (settleSwitch)
            publishSwitchFinalized(canceledLifecycle, null);
    }

    private void cancelOperation(string candidateOperation) {
        try
            scheduler.cancel(candidateOperation);
        catch (Exception e)
            logger.errorf("attachment %s timer cancellation failed: %s",
                    candidateOperation, e.msg).collectException;
    }

    private void resumeDueContinuation() {
        if (!stepDue)
            return;
        resumeContinuation();
        if (!stepDue)
            return;
        stepDue = false;
        ++continuationResumptions;
    }
}

/// Counts projected string payload, excluding container capacity and receiver-owned overhead.
size_t agentViewSnapshotUtf8Bytes(AgentViewSnapshot snapshot) @safe pure nothrow {
    size_t result = snapshot.agentId.length + snapshot.operationId.length + snapshot.snapshotId.length
        + snapshot.runtimeStatus.detail.length + snapshot.runtimeStatus.model.length
        + snapshot.currentRunId.length + snapshot.currentTerminalId.length
        + snapshot.pipeline.lastDisplayId.length;
    foreach (block; snapshot.blocks) {
        result += block.id.length + block.batchId.length + block.title.length
            + block.meta.length + block.body.length + block.resultRaw.length;
        foreach (key; block.resultKeys)
            result += key.length;
        foreach (value; block.resultValues)
            result += value.length;
    }
    foreach (entry; snapshot.inputHistory)
        result += entry.length;
    return result;
}

AgentViewSnapshot ownedSnapshot(AgentViewSnapshot source) {
    source.agentId = source.agentId.idup;
    source.operationId = source.operationId.idup;
    source.snapshotId = source.snapshotId.idup;
    source.turns = source.turns.dup;
    source.blocks = source.blocks.map!(ownedBlock).array;
    source.inputHistory = source.inputHistory.map!(value => value.idup).array;
    source.sessionId = source.sessionId;
    source.runtimeStatus.detail = source.runtimeStatus.detail.idup;
    source.runtimeStatus.model = source.runtimeStatus.model.idup;
    source.currentRunId = source.currentRunId.idup;
    source.currentTerminalId = source.currentTerminalId.idup;
    source.pipeline.lastDisplayId = source.pipeline.lastDisplayId.idup;
    return source;
}

private UiBlockData ownedBlock(UiBlockData source) {
    source.id = source.id.idup;
    source.batchId = source.batchId.idup;
    source.title = source.title.idup;
    source.meta = source.meta.idup;
    source.body = source.body.idup;
    source.resultKeys = source.resultKeys.map!(value => value.idup).array;
    source.resultValues = source.resultValues.map!(value => value.idup).array;
    source.resultRaw = source.resultRaw.idup;
    return source;
}

private LifecycleControl ownedLifecycleControl(LifecycleControl source) {
    source.agentId = source.agentId.idup;
    source.operationId = source.operationId.idup;
    source.runId = source.runId.idup;
    source.terminalId = source.terminalId.idup;
    source.displayId = source.displayId.idup;
    return source;
}
