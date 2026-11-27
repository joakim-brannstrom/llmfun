/// Agent-owned pipeline display brackets with acknowledged lifecycle controls.
/// The main projection remains parked while a temporary display projection owns only the display turn.
module llm.agent.pipeline_display;

import logger = std.logger;
import std.exception : collectException;

import llm.agent.attachment : AgentViewSink;
import llm.agent.projection : AgentProjectionHostState, AgentProjectionSource,
    AgentViewProjection, AgentViewProjectionSink;
import llm.agent.protocol;
import llm.config : LlmConfig;
import llm.metric.monitor : ToolCallEvent, ownedToolCallEvents;
import my.actor : WeakAddress;

interface AgentPipelineDisplayHost {
    void allocateDisplayTurn();
    AgentStats displayStats();
    LlmConfig displayConfiguration();
    LlmConfig copyDisplayConfiguration(LlmConfig source);
    void publishDisplayGrant(PipelineDisplayGrant grant);
    void publishDisplayResult(CommandResult result);
    void publishDisplayUnavailable(AttachmentUnavailable outcome);
    void displayFinished();
}

interface AgentPipelineMetricHost {
    void ingestPipelineEvents(ToolCallEvent[] events);
}

final class AgentPipelineDisplay {
    private {
        AgentViewProjection mainProjection;
        AgentViewProjection displayProjection;
        AgentProjectionSource source;
        AgentProjectionHostState delegate() hostState;
        AgentViewProjectionSink deltaSink;
        AgentViewSink lifecycleSink;
        ViewAckScheduler scheduler;
        AgentPipelineDisplayHost host;

        WeakAddress destination;
        string agentId;
        ulong attachmentEpoch;
        string displayId;
        PipelineAssociation association;
        ulong revisionOffset;
        ulong displayRevision;
        ulong latestRevision;

        bool activeDisplay;
        bool knownDisplay;
        bool startAcknowledged;
        bool closing;
        bool completedEnd;
        bool awaitingSettlement;
        bool lifecyclePending;
        bool processingBegin;
        bool grantAvailable;
        bool fenceAcknowledged;
        uint lifecycleAttempts;
        LifecycleControl lifecycleControl;
        PipelineLaneFence acknowledgedFence;
        CommandResult beginResult;
        CommandResult endResult;
        string[] pendingEndRequestIds;
        CommandResult synchronousBeginFailure;
        PipelineDisplayGrant grantTemplate;
        bool[string] usedDisplayIds;
        string[] usedDisplayIdOrder;
        PipelineMetricResult[string] completedMetricResults;
        string[] completedMetricResultOrder;
        PipelineMetricDelta[string] completedMetricDeltas;
        immutable MaxCompletedMetricResults = 8;
    }

    this(AgentViewProjection mainProjection, AgentProjectionSource source,
            AgentProjectionHostState delegate() hostState, AgentViewProjectionSink deltaSink,
            AgentViewSink lifecycleSink, ViewAckScheduler scheduler, AgentPipelineDisplayHost host)
    in (mainProjection !is null)
    in (source !is null)
    in (hostState !is null)
    in (deltaSink !is null)
    in (lifecycleSink !is null)
    in (scheduler !is null)
    in (host !is null) {
        this.mainProjection = mainProjection;
        this.source = source;
        this.hostState = hostState;
        this.deltaSink = deltaSink;
        this.lifecycleSink = lifecycleSink;
        this.scheduler = scheduler;
        this.host = host;
    }

    bool active() const @safe nothrow {
        return activeDisplay;
    }

    bool started() const @safe nothrow {
        return startAcknowledged;
    }

    bool isClosing() const @safe nothrow {
        return closing;
    }

    bool known(string candidateDisplayId) const @safe nothrow {
        return knownDisplay && displayId == candidateDisplayId;
    }

    ulong laneSequence() const @safe nothrow {
        return association.lastLaneSequence;
    }

    PipelineAssociation currentAssociation() {
        auto result = association;
        result.lastDisplayId = result.lastDisplayId.idup;
        return result;
    }

    string currentDisplayId() const @safe nothrow {
        return displayId;
    }

    CommandResult begin(BeginPipelineDisplay command,
            WeakAddress viewDestination, string viewAgentId, ulong viewEpoch) {
        if (known(command.displayId)) {
            if (activeDisplay && startAcknowledged && grantAvailable && !closing) {
                try
                    publishGrant();
                catch (Exception e)
                    return CommandResult(command.requestId.idup, CommandResultKind.failed,
                            "display grant publication failed: " ~ e.msg.idup);
            }
            auto duplicate = beginResult;
            duplicate.requestId = command.requestId.idup;
            return duplicate;
        }
        if (activeDisplay)
            return CommandResult(command.requestId.idup,
                    CommandResultKind.rejected, "another pipeline display is active");
        if (command.displayId in usedDisplayIds)
            return CommandResult(command.requestId.idup, CommandResultKind.rejected,
                    "pipeline display identities cannot be reused");
        if (command.requestId.length == 0 || command.displayId.length == 0
                || command.query.length == 0 || viewDestination.empty
                || viewAgentId.length == 0 || viewEpoch == 0)
            return CommandResult(command.requestId.idup, CommandResultKind.rejected,
                    "pipeline display requires request, display and attached-view identities");

        processingBegin = true;
        scope (exit)
            processingBegin = false;
        knownDisplay = true;
        activeDisplay = true;
        startAcknowledged = false;
        closing = false;
        completedEnd = false;
        awaitingSettlement = false;
        grantAvailable = false;
        fenceAcknowledged = false;
        completedMetricResults = null;
        completedMetricResultOrder = null;
        completedMetricDeltas = null;
        endResult = CommandResult.init;
        pendingEndRequestIds = null;
        synchronousBeginFailure = CommandResult.init;
        acknowledgedFence = PipelineLaneFence.init;
        lifecycleControl = LifecycleControl.init;
        lifecyclePending = false;
        lifecycleAttempts = 0;
        destination = viewDestination;
        agentId = viewAgentId.idup;
        attachmentEpoch = viewEpoch;
        displayId = command.displayId.idup;
        association = PipelineAssociation(displayId, PipelineAssociationStatus.active, 0);
        usedDisplayIds[displayId.idup] = true;
        usedDisplayIdOrder ~= displayId.idup;
        if (usedDisplayIdOrder.length > 8) {
            const evicted = usedDisplayIdOrder[0];
            usedDisplayIdOrder = usedDisplayIdOrder[1 .. $];
            usedDisplayIds.remove(evicted);
        }
        beginResult = CommandResult(command.requestId.idup, CommandResultKind.accepted, null);

        try {
            host.allocateDisplayTurn();
            mainProjection.closePipeline(currentAssociation());
            latestRevision = mainProjection.projectionRevision();
            revisionOffset = latestRevision;
            displayRevision = 0;
            auto offsetSink = new PipelineDisplayProjectionSink(this);
            displayProjection = new AgentViewProjection(source, hostState, offsetSink);
            displayProjection.enableLive(agentId, attachmentEpoch, destination);
            displayProjection.beginQuery(command.query);
            offerLifecycle(LifecycleControlKind.pipelineStarted);
        } catch (Exception e)
            failBegin(e.msg, true);
        if (synchronousBeginFailure.kind == CommandResultKind.failed)
            return synchronousBeginFailure;
        return beginResult;
    }

    CommandResult end(EndPipelineDisplay command) {
        if (known(command.displayId) && (closing || awaitingSettlement)) {
            registerPendingEnd(command.requestId);
            return CommandResult(command.requestId.idup, CommandResultKind.accepted, null);
        }
        if (known(command.displayId) && completedEnd) {
            auto duplicate = endResult;
            duplicate.requestId = command.requestId;
            return duplicate;
        }
        if (!activeDisplay || !known(command.displayId))
            return CommandResult(command.requestId.idup,
                    CommandResultKind.rejected, "unknown pipeline display close");
        const detachedClose = destination.empty;
        const fenceMatches = (fenceAcknowledged || detachedClose) && (!fenceAcknowledged
                || acknowledgedFence.lastSequence == command.lastLaneSequence)
            && (detachedClose || association.lastLaneSequence == command.lastLaneSequence);
        if (!startAcknowledged || !fenceMatches || command.status == PipelineAssociationStatus.none
                || command.status == PipelineAssociationStatus.active)
            return CommandResult(command.requestId.idup, CommandResultKind.failed,
                    "a matching acknowledged lane fence and terminal status must precede display close");

        closing = true;
        endResult = CommandResult(command.requestId.idup, CommandResultKind.accepted, null);
        registerPendingEnd(command.requestId);
        association.status = command.status;
        association.lastLaneSequence = command.lastLaneSequence;
        const projectionError = restoreMainProjection(command.status);
        if (projectionError.length != 0) {
            finishEnd(CommandResult(command.requestId.idup,
                    CommandResultKind.failed, projectionError), true);
            return CommandResult(command.requestId.idup, CommandResultKind.accepted, null);
        }
        if (destination.empty) {
            finishEnd(CommandResult(command.requestId.idup,
                    CommandResultKind.succeeded, null), false);
            return CommandResult(command.requestId.idup, CommandResultKind.accepted, null);
        }
        offerLifecycle(LifecycleControlKind.pipelineClosed, command.error);
        return CommandResult(command.requestId.idup, CommandResultKind.accepted, null);
    }

    void acknowledge(ReadyAck ack) {
        if (!lifecyclePending || !matchesLifecycle(ack)) {
            logger.tracef("pipeline display %s ignored stale lifecycle acknowledgment", displayId);
            return;
        }
        if (!ack.accepted) {
            retryLifecycle(ack.error.length == 0
                    ? "the selected view rejected the pipeline lifecycle control" : ack.error);
            return;
        }

        const completed = lifecycleControl;
        lifecyclePending = false;
        cancelOperation(completed.operationId);
        if (completed.kind == LifecycleControlKind.pipelineStarted) {
            startAcknowledged = true;
            try
                acknowledgeStart();
            catch (Exception e)
                failBegin("display grant publication failed: " ~ e.msg, true);
            return;
        }
        finishEnd(CommandResult(endResult.requestId, CommandResultKind.succeeded, null), false);
    }

    void acknowledgeFence(LaneFenceAck ack) {
        if (known(ack.displayId) && fenceAcknowledged && sameFence(ack, acknowledgedFence))
            return;
        if (!activeDisplay || closing || !startAcknowledged || !ack.accepted || ack.agentId != agentId
                || ack.attachmentEpoch != attachmentEpoch || ack.displayId != displayId
                || ack.lastSequence < association.lastLaneSequence) {
            logger.tracef("pipeline display %s ignored stale lane fence acknowledgment", displayId);
            return;
        }
        acknowledgedFence.agentId = ack.agentId.idup;
        acknowledgedFence.attachmentEpoch = ack.attachmentEpoch;
        acknowledgedFence.displayId = ack.displayId.idup;
        acknowledgedFence.lastSequence = ack.lastSequence;
        association.lastLaneSequence = ack.lastSequence;
        fenceAcknowledged = true;
    }

    void expire(ViewAckTimeout timeout) {
        if (!lifecyclePending || timeout.attempt != lifecycleAttempts || timeout.agentId != lifecycleControl.agentId
                || timeout.attachmentEpoch != lifecycleControl.attachmentEpoch
                || timeout.operationId != lifecycleControl.operationId
                || timeout.displayId != lifecycleControl.displayId || timeout.snapshotId.length != 0) {
            logger.tracef("pipeline display %s ignored stale lifecycle timeout", displayId);
            return;
        }
        retryLifecycle("pipeline lifecycle acknowledgment timed out");
    }

    ViewAckTimeout timeoutFor(string operationId, string snapshotId) const {
        ViewAckTimeout timeout;
        if (!lifecyclePending || snapshotId.length != 0
                || lifecycleControl.operationId != operationId)
            return timeout;
        timeout.agentId = lifecycleControl.agentId;
        timeout.attachmentEpoch = lifecycleControl.attachmentEpoch;
        timeout.operationId = lifecycleControl.operationId;
        timeout.displayId = lifecycleControl.displayId;
        timeout.attempt = lifecycleAttempts;
        return timeout;
    }

    void detach() {
        if (!activeDisplay)
            return;
        destination = WeakAddress.init;
        attachmentEpoch = 0;
        mainProjection.disableLive();
        if (displayProjection !is null)
            displayProjection.disableLive();
        cancelLifecycle();
        if (!startAcknowledged) {
            failBegin("pipeline display view detached before start acknowledgment", false);
            return;
        }
        if (closing)
            finishEnd(CommandResult(endResult.requestId, CommandResultKind.succeeded, null), false);
    }

    void restorationCompleted(string error = null) {
        if (!awaitingSettlement)
            return;
        awaitingSettlement = false;
        if (error.length != 0 && endResult.kind == CommandResultKind.succeeded)
            endResult = CommandResult(endResult.requestId, CommandResultKind.failed, error.idup);
        completedEnd = true;
        auto requestIds = pendingEndRequestIds;
        pendingEndRequestIds = null;
        foreach (requestId; requestIds) {
            auto result = endResult;
            result.requestId = requestId;
            publishResult(result);
        }
    }

    PipelineMetricResult ingestMetricDelta(PipelineMetricDelta delta) {
        if (delta.deltaId.length == 0 || delta.displayId.length == 0) {
            return PipelineMetricResult(delta.deltaId.idup, false,
                    "pipeline metric delta requires display and delta identities");
        }
        if (auto prior = delta.deltaId in completedMetricResults) {
            auto previous = completedMetricDeltas[delta.deltaId];
            auto cached = *prior;
            if (delta.agentId != previous.agentId || delta.attachmentEpoch != previous.attachmentEpoch
                    || delta.displayId != previous.displayId) {
                cached.accepted = false;
                cached.error = "pipeline metric delta identity does not match its original delivery";
            }
            cached.deltaId = cached.deltaId.idup;
            cached.error = cached.error.idup;
            return cached;
        }

        auto result = PipelineMetricResult(delta.deltaId.idup);
        if (delta.deltaId.length == 0 || !activeDisplay || !startAcknowledged || closing
                || fenceAcknowledged || !known(delta.displayId)
                || delta.agentId != agentId || delta.attachmentEpoch != attachmentEpoch) {
            result.error = "stale or unknown pipeline metric delta";
            return result;
        }

        auto metricHost = cast(AgentPipelineMetricHost) host;
        if (metricHost is null) {
            result.error = "pipeline metric ingestion is unavailable";
        } else {
            try {
                auto events = ownedToolCallEvents(delta.events);
                scope (exit)
                    events = null;
                metricHost.ingestPipelineEvents(events);
                result.accepted = true;
            } catch (Exception e) {
                result.error = "pipeline metric ingestion failed: " ~ e.msg.idup;
            }
        }
        cacheMetricResult(result, delta);
        return result;
    }

    private void cacheMetricResult(PipelineMetricResult result, PipelineMetricDelta delta) {
        auto cached = PipelineMetricResult(result.deltaId.idup, result.accepted, result.error.idup);
        completedMetricResults[cached.deltaId] = cached;
        completedMetricDeltas[cached.deltaId] = PipelineMetricDelta(delta.agentId.idup,
                delta.attachmentEpoch, delta.displayId.idup, delta.deltaId.idup);
        completedMetricResultOrder ~= cached.deltaId;
        if (completedMetricResultOrder.length > MaxCompletedMetricResults) {
            const evicted = completedMetricResultOrder[0];
            completedMetricResultOrder = completedMetricResultOrder[1 .. $];
            completedMetricResults.remove(evicted);
            completedMetricDeltas.remove(evicted);
        }
    }

    private void registerPendingEnd(string requestId) {
        foreach (pendingRequestId; pendingEndRequestIds)
            if (pendingRequestId == requestId)
                return;
        pendingEndRequestIds ~= requestId;
    }

    private void forwardDisplayDelta(WeakAddress ignoredDestination, AgentViewDelta delta) {
        delta.projectionRevision = revisionOffset + delta.projectionRevision;
        displayRevision = maxRevision(displayRevision, delta.projectionRevision);
        latestRevision = maxRevision(latestRevision, delta.projectionRevision);
        deltaSink.sendViewDelta(destination, delta);
    }

    private void acknowledgeStart() {
        auto stats = host.displayStats();
        auto configuration = host.displayConfiguration();
        scope (exit)
            configuration = LlmConfig.init;
        grantTemplate = PipelineDisplayGrant.init;
        grantTemplate.agentId = agentId.idup;
        grantTemplate.attachmentEpoch = attachmentEpoch;
        grantTemplate.displayId = displayId.idup;
        grantTemplate.contextMax = stats.contextMax;
        grantTemplate.invocationConfig = host.copyDisplayConfiguration(configuration);
        grantTemplate.modelDisplay = stats.model.idup;
        grantAvailable = true;
        publishGrant();
    }

    private void publishGrant() {
        auto outgoing = grantTemplate;
        outgoing.agentId = outgoing.agentId.idup;
        outgoing.displayId = outgoing.displayId.idup;
        outgoing.modelDisplay = outgoing.modelDisplay.idup;
        outgoing.invocationConfig = host.copyDisplayConfiguration(grantTemplate.invocationConfig);
        scope (exit)
            outgoing = PipelineDisplayGrant.init;
        host.publishDisplayGrant(outgoing);
    }

    private void offerLifecycle(LifecycleControlKind kind, string detail = null) {
        lifecycleControl = LifecycleControl.init;
        lifecycleControl.agentId = agentId;
        lifecycleControl.attachmentEpoch = attachmentEpoch;
        lifecycleControl.operationId = displayId ~ (kind == LifecycleControlKind.pipelineStarted
                ? "-pipeline-start" : "-pipeline-close");
        lifecycleControl.displayId = displayId;
        lifecycleControl.projectionRevision = latestRevision;
        lifecycleControl.kind = kind;
        if (kind == LifecycleControlKind.pipelineClosed)
            mainProjection.finalRunBoundary(lifecycleControl.runId, lifecycleControl.terminalId);
        lifecycleAttempts = 1;
        lifecyclePending = true;
        if (kind == LifecycleControlKind.pipelineClosed)
            endResult.error = detail.idup;
        sendLifecycle();
    }

    private void sendLifecycle() {
        try {
            lifecycleSink.sendLifecycleControl(destination, lifecycleControl);
            scheduler.schedule(lifecycleControl.operationId, null, RequiredAckTimeout);
        } catch (Exception e)
            retryLifecycle(e.msg);
    }

    private void retryLifecycle(string error) {
        if (!lifecyclePending)
            return;
        if (lifecycleAttempts >= RequiredAckAttempts) {
            const failed = lifecycleControl;
            lifecyclePending = false;
            cancelOperation(failed.operationId);
            if (failed.kind == LifecycleControlKind.pipelineStarted) {
                failBegin(error, true);
            } else {
                finishEnd(CommandResult(endResult.requestId,
                        CommandResultKind.failed, error.idup), true);
            }
            return;
        }
        ++lifecycleAttempts;
        sendLifecycle();
    }

    private bool matchesLifecycle(ReadyAck ack) const {
        return ack.agentId == lifecycleControl.agentId && ack.attachmentEpoch == lifecycleControl.attachmentEpoch
            && ack.operationId == lifecycleControl.operationId && ack.runId == lifecycleControl.runId
            && ack.terminalId == lifecycleControl.terminalId && ack.displayId == lifecycleControl.displayId
            && ack.projectionRevision == lifecycleControl.projectionRevision
            && ack.kind == lifecycleControl.kind;
    }

    private void failBegin(string error, bool reportUnavailable) {
        if (!activeDisplay)
            return;
        cancelLifecycle();
        association.status = PipelineAssociationStatus.failed;
        const projectionError = restoreMainProjection(PipelineAssociationStatus.failed);
        const message = projectionError.length == 0 ? error : error ~ "; " ~ projectionError;
        beginResult = CommandResult(beginResult.requestId, CommandResultKind.failed, message.idup);
        if (processingBegin)
            synchronousBeginFailure = beginResult;
        else
            publishResult(beginResult);
        if (reportUnavailable)
            publishUnavailable(message);
        activeDisplay = false;
        closing = false;
        completedEnd = true;
        endResult = CommandResult(beginResult.requestId, CommandResultKind.failed, message.idup);
        host.displayFinished();
    }

    private string restoreMainProjection(PipelineAssociationStatus status) {
        string error;
        if (displayProjection !is null) {
            try
                displayProjection.closeDisplayTurn(status != PipelineAssociationStatus.completed);
            catch (Exception e)
                error = e.msg.idup;
            displayProjection.disableLive();
        }
        association.status = status;
        try {
            mainProjection.rebaseRevision(latestRevision);
            mainProjection.closePipeline(currentAssociation());
            latestRevision = maxRevision(latestRevision, mainProjection.projectionRevision());
        } catch (Exception e) {
            if (error.length != 0)
                error ~= "; ";
            error ~= e.msg.idup;
        }
        displayProjection = null;
        return error;
    }

    private void finishEnd(CommandResult result, bool reportUnavailable) {
        if (completedEnd)
            return;
        completedEnd = true;
        activeDisplay = false;
        closing = false;
        lifecyclePending = false;
        cancelLifecycle();
        endResult = result;
        awaitingSettlement = true;
        if (reportUnavailable)
            publishUnavailable(result.error.length == 0
                    ? "pipeline display close failed" : result.error);
        host.displayFinished();
    }

    private void cancelLifecycle() {
        if (lifecycleControl.operationId.length != 0)
            cancelOperation(lifecycleControl.operationId);
        lifecyclePending = false;
        lifecycleControl = LifecycleControl.init;
        lifecycleAttempts = 0;
    }

    private void cancelOperation(string operationId) {
        try
            scheduler.cancel(operationId);
        catch (Exception e)
            logger.errorf("pipeline display %s timer cancellation failed: %s",
                    displayId, e.msg).collectException;
    }

    private void publishResult(CommandResult result) {
        try
            host.publishDisplayResult(result);
        catch (Exception e)
            logger.errorf("pipeline display %s result publication failed: %s",
                    displayId, e.msg).collectException;
    }

    private void publishUnavailable(string error) {
        AttachmentUnavailable outcome;
        outcome.agentId = agentId;
        outcome.attachmentEpoch = attachmentEpoch;
        outcome.operationId = displayId ~ "-pipeline-presentation";
        outcome.displayId = displayId;
        outcome.presentation = PresentationKind.recoveryRequired;
        outcome.error = error.idup;
        try
            host.publishDisplayUnavailable(outcome);
        catch (Exception e)
            logger.errorf("pipeline display %s unavailable publication failed: %s",
                    displayId, e.msg).collectException;
    }

    private static ulong maxRevision(ulong left, ulong right) @safe pure nothrow {
        return left > right ? left : right;
    }

    private static bool sameFence(LaneFenceAck ack, PipelineLaneFence fence) @safe pure nothrow {
        return ack.agentId == fence.agentId && ack.attachmentEpoch == fence.attachmentEpoch
            && ack.displayId == fence.displayId && ack.lastSequence == fence.lastSequence;
    }
}

private final class PipelineDisplayProjectionSink : AgentViewProjectionSink {
    private AgentPipelineDisplay owner;

    this(AgentPipelineDisplay owner) {
        this.owner = owner;
    }

    override void sendViewDelta(WeakAddress destination, AgentViewDelta delta) {
        owner.forwardDisplayDelta(destination, delta);
    }
}
