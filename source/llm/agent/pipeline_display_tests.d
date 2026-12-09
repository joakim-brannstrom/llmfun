/// Deterministic agent display bracket and selected-view lane barrier tests.
module llm.agent.pipeline_display_tests;

import core.time : Duration;
import std.conv : to;
import std.datetime : Clock;
import std.json : JSONValue;
import std.sumtype : match;

import llm.agent.attachment : AgentAttachment, AgentViewSink;
import llm.agent.pipeline_display;
import llm.agent.projection;
import llm.agent.protocol;
import llm.config : CodeModelConfig, LlmConfig;
import llm.metric.monitor : ToolCallEvent;
import llm.tui : PipelineLaneCommands;
import llm.tui.view_receiver;
import llm.ui.typed : ToolFlags;
import llm.ui.types;
import llmfun_tui;
import my.actor;
import my.actor.registration : implActor;

private final class DisplaySource : AgentProjectionSource {
    long turnId = 1;

    override AgentInitialState initialStateSnapshot() {
        AgentInitialState result;
        result.document = JSONValue.init;
        result.inputHistory = ["main-query"];
        result.stats.contextMax = 4096;
        result.stats.compactAt = 3686;
        result.stats.model = "model-a";
        return result;
    }

    override long currentTurnId() {
        return turnId;
    }

    override ToolFlags projectionToolFlags() {
        return ToolFlags((in string _) => false);
    }
}

private final class DisplayScheduler : ViewAckScheduler {
    static struct Call {
        string operationId;
        Duration delay;
    }

    Call[] calls;
    string[] cancellations;

    override void schedule(string operationId, string snapshotId, Duration delay) {
        calls ~= Call(operationId.idup, delay);
    }

    override void cancel(string operationId) {
        cancellations ~= operationId.idup;
    }
}

private final class DisplayHost : AgentPipelineDisplayHost, AgentPipelineMetricHost {
    DisplaySource source;
    AgentStats stats;
    LlmConfig configuration;
    PipelineDisplayGrant[] grants;
    CommandResult[] results;
    CommandResult[] resultAttempts;
    AttachmentUnavailable[] unavailable;
    size_t allocations;
    size_t finishes;
    string[]* transcript;
    ToolCallEvent[] ingestedEvents;
    size_t ingestCalls;
    void delegate() finishHandler;
    AgentPipelineDisplay display;
    bool deferCompletion;
    string completionError;
    string failResultRequestId;

    this(DisplaySource source) {
        this.source = source;
        stats.contextMax = 4096;
        stats.compactAt = 3686;
        stats.model = "model-a";
        configuration.codeModels = [CodeModelConfig(modelName: "model-a")];
    }

    override void allocateDisplayTurn() {
        ++allocations;
        ++source.turnId;
    }

    override AgentStats displayStats() {
        return stats;
    }

    override LlmConfig displayConfiguration() {
        return configuration;
    }

    override LlmConfig copyDisplayConfiguration(LlmConfig source) {
        auto copy = source;
        copy.codeModels = source.codeModels.dup;
        return copy;
    }

    override void publishDisplayGrant(PipelineDisplayGrant grant) {
        grants ~= grant;
    }

    override void publishDisplayResult(CommandResult result) {
        resultAttempts ~= result;
        if (failResultRequestId.length != 0 && result.requestId == failResultRequestId) {
            failResultRequestId = null;
            throw new Exception("injected display result publication failure");
        }
        results ~= result;
        if (transcript !is null)
            *transcript ~= "end-result";
    }

    override void publishDisplayUnavailable(AttachmentUnavailable outcome) {
        unavailable ~= outcome;
    }

    override void ingestPipelineEvents(ToolCallEvent[] events) {
        ++ingestCalls;
        ingestedEvents = events;
    }

    override void displayFinished() {
        ++finishes;
        if (deferCompletion)
            return;
        if (finishHandler !is null)
            finishHandler();
        else
            display.restorationCompleted(completionError);
    }
}

private final class PipelineTarget : ViewProjectionTarget, PipelineViewTarget {
    AgentViewSnapshot[] replacements;
    UiTurnData[] turns;
    UiBlockData[] blocks;
    bool[] readiness;
    string[] laneEvents;
    size_t resets;
    bool rejectReadinessChanges;
    string[]* transcript;

    override void replaceSnapshot(AgentViewSnapshot snapshot) {
        replacements ~= snapshot;
        if (transcript !is null)
            *transcript ~= "replacement";
    }

    override void replaceInputHistory(string[] history) {
    }

    override void upsertTurn(UiTurnUpsert update) {
        turns ~= update.turn;
    }

    override void upsertBlock(UiBlockUpsert update) {
        blocks ~= update.block;
    }

    override void removeTurn(UiTurnRemove update) {
    }

    override void updateRuntimeStatus(UiRuntimeStatus status) {
    }

    override void setReady(bool ready) {
        if (rejectReadinessChanges)
            throw new Exception("restored main target rejected readiness");
        readiness ~= ready;
        if (transcript !is null)
            *transcript ~= ready ? "input-enabled" : "input-disabled";
    }

    override void resetPipeline() {
        ++resets;
    }

    override void applyPipelineLane(PipelineLanePayload payload) {
        payload.match!((UiPipelineStreamChatMessage message) {
            laneEvents ~= "message:" ~ message.content;
        }, (UiPipelineAgentStart message) {
            laneEvents ~= "start:" ~ message.agentId;
        }, (_) { laneEvents ~= "other"; });
    }
}

private final class RecordingViewSink : AgentViewSink, AgentViewProjectionSink {
    ViewReceiver receiver;
    AgentAttachment attachment;
    AgentViewDelta[] deltas;
    ViewDeltaDisposition[] dispositions;
    bool pipelineCloseSent;
    bool deltaAfterPipelineClose;
    bool deferNextPipelineClose;
    LifecycleControl[] controls;
    ReadyAck[] acknowledgments;
    string[]* transcript;
    void delegate(ReadyAck) acknowledgmentObserver;
    void delegate(AttachmentUnavailable) unavailableObserver;
    AttachmentUnavailable[] unavailable;

    override void sendSnapshot(WeakAddress destination, AgentViewSnapshot snapshot) {
        if (receiver is null)
            return;
        auto ack = receiver.applySnapshot(snapshot);
        if (attachment !is null)
            attachment.acknowledge(ack);
    }

    override void sendLifecycleControl(WeakAddress destination, LifecycleControl control) {
        controls ~= control;
        if (control.kind == LifecycleControlKind.pipelineClosed)
            pipelineCloseSent = true;
        else if (control.kind == LifecycleControlKind.pipelineStarted)
            pipelineCloseSent = false;
        if (transcript !is null) {
            final switch (control.kind) {
            case LifecycleControlKind.turnFinal:
                *transcript ~= "main-final";
                break;
            case LifecycleControlKind.ready:
                *transcript ~= "main-ready";
                break;
            case LifecycleControlKind.pipelineStarted:
                *transcript ~= "display-start";
                break;
            case LifecycleControlKind.pipelineClosed:
                *transcript ~= "display-close";
                break;
            }
        }
        if (deferNextPipelineClose && control.kind == LifecycleControlKind.pipelineClosed) {
            deferNextPipelineClose = false;
            return;
        }
        ReadyAck ack;
        if (receiver !is null)
            ack = receiver.applyLifecycle(control);
        else
            ack = acceptedLifecycle(control);
        acknowledgments ~= ack;
        if (acknowledgmentObserver !is null)
            acknowledgmentObserver(ack);
    }

    void deliverLifecycleAck(ReadyAck ack) {
        acknowledgments ~= ack;
        if (acknowledgmentObserver !is null)
            acknowledgmentObserver(ack);
    }

    override void sendViewDelta(WeakAddress destination, AgentViewDelta delta) {
        deltas ~= delta;
        if (pipelineCloseSent)
            deltaAfterPipelineClose = true;
        if (receiver !is null)
            dispositions ~= receiver.applyDelta(delta);
    }

    override void attachmentAccepted(string requestId) {
    }

    override void attachmentUnavailable(AttachmentUnavailable outcome) {
        unavailable ~= outcome;
        if (unavailableObserver !is null)
            unavailableObserver(outcome);
    }

    override void sessionSwitchFinalized(SessionSwitchFinalization outcome) {
    }
}

private ReadyAck acceptedLifecycle(LifecycleControl control) {
    return ReadyAck(control.agentId, control.attachmentEpoch, control.operationId, control.runId,
            control.terminalId, control.displayId, control.projectionRevision,
            control.kind, true, null);
}

private final class DisplayFixture {
    StrongAddress address;
    DisplaySource source;
    DisplayScheduler scheduler;
    DisplayHost host;
    RecordingViewSink sink;
    AgentViewProjection projection;
    AgentPipelineDisplay display;
    AgentAttachment attachment;
    PipelineTarget replayTarget;
    bool expectCloseAck;
    bool failRestorationReadiness;
    bool restorationPending;
    string[] transcript;
    AgentLifecycleState lifecycle = AgentLifecycleState.waiting;
    string activeRunId;

    this() {
        address = makeAddress();
        source = new DisplaySource;
        scheduler = new DisplayScheduler;
        host = new DisplayHost(source);
        sink = new RecordingViewSink;
        projection = new AgentViewProjection(source, &projectionState, sink);
        projection.enableLive("main", 9, address.weakRef);
        display = new AgentPipelineDisplay(projection, source,
                &projectionState, sink, sink, scheduler, host);
        host.display = display;
        host.transcript = &transcript;
        sink.transcript = &transcript;
    }

    AgentProjectionHostState projectionState() {
        return AgentProjectionHostState(display !is null && display.active
                ? AgentLifecycleState.running : lifecycle, activeRunId);
    }

    CommandResult begin(string id = "display-1", string query = "pipeline query") {
        return display.begin(BeginPipelineDisplay("begin-" ~ id, id, query),
                address.weakRef, "main", 9);
    }

    void acknowledgeLastLifecycle() {
        display.acknowledge(sink.acknowledgments[$ - 1]);
    }

    void acknowledgeFence(ulong sequence, string id = "display-1") {
        display.acknowledgeFence(LaneFenceAck("main", 9, id, sequence, true, null));
    }

    void attachReceiver(PipelineTarget target) {
        target.transcript = &transcript;
        auto receiver = new ViewReceiver(target);
        assert(receiver.selectView(SelectView("select", "attachment", "main",
                9)).kind == CommandResultKind.succeeded);
        auto snapshot = projection.build("main", 9, "attachment", "snapshot-initial");
        assert(receiver.applySnapshot(snapshot).accepted);
        sink.receiver = receiver;
    }

    void attachRestoringReceiver(PipelineTarget target) {
        replayTarget = target;
        target.transcript = &transcript;
        auto receiver = new ViewReceiver(target);
        assert(receiver.selectView(SelectView("select", "select-initial",
                "main", 9)).kind == CommandResultKind.succeeded);
        sink.receiver = receiver;
        attachment = new AgentAttachment(projection, sink, scheduler, {});
        sink.attachment = attachment;
        sink.acknowledgmentObserver = &receiveRestorationAck;
        sink.unavailableObserver = &receiveRestorationUnavailable;
        host.finishHandler = &finishRestoration;
        expectCloseAck = true;
        attachment.attach(AttachView("attach", address.weakRef, "main", 9));
        assert(attachment.state == AttachmentState.attached);
    }

    private void receiveRestorationAck(ReadyAck ack) {
        if (expectCloseAck && ack.kind == LifecycleControlKind.pipelineClosed) {
            expectCloseAck = false;
            display.acknowledge(ack);
        }
        if (!restorationPending)
            return;
        if (ack.kind == LifecycleControlKind.turnFinal || ack.kind == LifecycleControlKind.ready)
            attachment.acknowledge(ack);
        if (restorationPending && ack.kind == LifecycleControlKind.ready) {
            restorationPending = false;
            display.restorationCompleted(ack.accepted ? null : ack.error);
        }
    }

    private void receiveRestorationUnavailable(AttachmentUnavailable outcome) {
        if (!restorationPending)
            return;
        restorationPending = false;
        display.restorationCompleted(outcome.error);
    }

    private void finishRestoration() {
        string runId;
        string terminalId;
        const displayId = display.currentDisplayId;
        if (projection.finalRunBoundary(runId, terminalId)) {
            restorationPending = true;
            if (failRestorationReadiness)
                replayTarget.rejectReadinessChanges = true;
            auto lifecycle = attachment.restoreRunLifecycle(runId, terminalId, displayId);
            if (!lifecycle.synchronousFailure && attachment.requiredLifecyclePending)
                return;
            restorationPending = false;
            display.restorationCompleted(lifecycle.error);
            return;
        }
        display.restorationCompleted();
    }
}

private final class LaneTuiActor : PipelineLaneCommands {
    ViewReceiver receiver;

    this(ViewProjectionTarget target) {
        receiver = new ViewReceiver(target);
    }

    override void pipelineLane(PipelineLaneEnvelope envelope) {
        receiver.applyPipelineLane(envelope);
    }

    override void pipelineLaneFence(PipelineLaneFence fence, WeakAddress destination) {
        auto ack = receiver.applyPipelineLaneFence(fence);
        if (!destination.empty)
            Channel!PipelineLaneAcknowledgments(destination, null).laneFenceAck(ack);
    }

    override LaneFenceAck pipelineLaneFenceRequest(PipelineLaneFence fence) {
        return receiver.applyPipelineLaneFence(fence);
    }
}

private final class FenceAckRecorder : PipelineLaneAcknowledgments {
    LaneFenceAck[] acknowledgments;

    override void laneFenceAck(LaneFenceAck ack) {
        acknowledgments ~= ack;
    }
}

@("selected-view channels preserve lane and fence FIFO and fence before close")
unittest {
    auto address = makeAddress();
    auto acknowledgingAddress = makeAddress();
    auto shell = ActorShell(address);
    auto acknowledgingShell = ActorShell(acknowledgingAddress);
    auto target = new PipelineTarget;
    auto tui = new LaneTuiActor(target);
    auto acknowledgments = new FenceAckRecorder;
    implActor(tui, &shell);
    implActor(acknowledgments, &acknowledgingShell);

    assert(tui.receiver.selectView(SelectView("select", "attachment", "main",
            9)).kind == CommandResultKind.succeeded);
    AgentViewSnapshot snapshot;
    snapshot.agentId = "main";
    snapshot.attachmentEpoch = 9;
    snapshot.operationId = "attachment";
    snapshot.snapshotId = "snapshot";
    snapshot.projectionRevision = 1;
    assert(tui.receiver.applySnapshot(snapshot).accepted);
    LifecycleControl start;
    start.agentId = "main";
    start.attachmentEpoch = 9;
    start.operationId = "start";
    start.displayId = "display-1";
    start.kind = LifecycleControlKind.pipelineStarted;
    start.projectionRevision = 1;
    assert(tui.receiver.applyLifecycle(start).accepted);

    auto commands = Channel!PipelineLaneCommands(
            TypedAddress!LaneTuiActor(shell.address.lock), null);
    commands.pipelineLane(lane(1, "one"));
    commands.pipelineLane(lane(2, "two"));
    commands.pipelineLaneFence(PipelineLaneFence("main", 9, "display-1", 2),
            acknowledgingAddress.weakRef);
    foreach (_; 0 .. 4) {
        shell.process(Clock.currTime);
        acknowledgingShell.process(Clock.currTime);
    }

    assert(target.laneEvents == ["message:one", "message:two"]);
    assert(target.resets == 1);
    assert(acknowledgments.acknowledgments.length == 1);
    assert(acknowledgments.acknowledgments[0].accepted);
    assert(acknowledgments.acknowledgments[0].lastSequence == 2);

    commands.pipelineLane(lane(3, "late"));
    commands.pipelineLaneFence(PipelineLaneFence("main", 9, "display-1", 2),
            acknowledgingAddress.weakRef);
    foreach (_; 0 .. 4) {
        shell.process(Clock.currTime);
        acknowledgingShell.process(Clock.currTime);
    }
    assert(target.laneEvents == ["message:one", "message:two"]);
    assert(acknowledgments.acknowledgments.length == 2);
    assert(acknowledgments.acknowledgments[1].accepted);
    assert(acknowledgments.acknowledgments[1].lastSequence == 2);

    auto close = start;
    close.operationId = "close";
    close.kind = LifecycleControlKind.pipelineClosed;
    close.projectionRevision = 2;
    assert(tui.receiver.applyLifecycle(close).accepted);
    assert(target.resets == 2);
}

@("metric deltas ingest once at the owner and stale identities cannot reuse a completed result")
unittest {
    auto fixture = new DisplayFixture;
    assert(fixture.begin().kind == CommandResultKind.accepted);
    fixture.acknowledgeLastLifecycle();

    auto delta = PipelineMetricDelta("main", 9, "display-1", "delta-1",
            [
                ToolCallEvent("local", "write_file",
                    JSONValue(["nested": JSONValue(1)]), 1, true, "ok", 2)
    ]);
    assert(fixture.display.ingestMetricDelta(delta).accepted);
    assert(fixture.host.ingestCalls == 1);
    delta.events[0].arguments["nested"] = JSONValue(9);
    assert(fixture.host.ingestedEvents[0].arguments["nested"].integer == 1);

    assert(fixture.display.ingestMetricDelta(delta).accepted);
    assert(fixture.host.ingestCalls == 1, "a duplicate delta cannot append events twice");
    delta.attachmentEpoch = 10;
    auto stale = fixture.display.ingestMetricDelta(delta);
    assert(!stale.accepted);
    assert(fixture.host.ingestCalls == 1);

    fixture.acknowledgeFence(0);
    auto afterFence = fixture.display.ingestMetricDelta(PipelineMetricDelta("main",
            9, "display-1", "delta-after-fence"));
    assert(!afterFence.accepted);
    assert(fixture.host.ingestCalls == 1);
}

private PipelineLaneEnvelope lane(ulong sequence, string content = "lane", string id = "display-1") {
    PipelineLaneEnvelope result;
    result.agentId = "main";
    result.attachmentEpoch = 9;
    result.displayId = id;
    result.sequence = sequence;
    result.payload = PipelineLanePayload(UiPipelineStreamChatMessage(content: content));
    return result;
}

private PipelineLaneFence fence(ulong sequence, string id = "display-1") {
    return PipelineLaneFence("main", 9, id, sequence);
}

private LifecycleControl lifecycleControl(LifecycleControlKind kind,
        ulong revision, string operationId, string id = "display-1") {
    LifecycleControl result;
    result.agentId = "main";
    result.attachmentEpoch = 9;
    result.operationId = operationId;
    result.displayId = id;
    result.projectionRevision = revision;
    result.kind = kind;
    return result;
}

@("typed start grants lanes and a correlated fence gates close across dropped and duplicate lanes")
unittest {
    auto fixture = new DisplayFixture;
    auto target = new PipelineTarget;
    fixture.attachReceiver(target);
    auto receiver = fixture.sink.receiver;
    auto initialControls = fixture.sink.controls.length;

    assert(receiver.applyPipelineLane(lane(1, "early")) == ViewDeltaDisposition.ignored);
    assert(target.laneEvents.length == 0);
    assert(fixture.begin().kind == CommandResultKind.accepted);
    assert(fixture.sink.controls.length == initialControls + 1);
    assert(fixture.host.grants.length == 0);

    fixture.acknowledgeLastLifecycle();
    assert(fixture.host.grants.length == 1);
    auto grant = fixture.host.grants[0];
    assert(grant.contextMax == 4096 && grant.modelDisplay == "model-a");
    assert(grant.invocationConfig.codeModels[0].modelName == "model-a");
    grant.invocationConfig.codeModels[0].modelName = "external-mutation";
    assert(fixture.host.configuration.codeModels[0].modelName == "model-a");

    assert(receiver.applyPipelineLane(lane(1, "first")) == ViewDeltaDisposition.applied);
    assert(receiver.applyPipelineLane(lane(1, "duplicate")) == ViewDeltaDisposition.ignored);
    auto firstFence = receiver.applyPipelineLaneFence(fence(3));
    assert(firstFence.accepted);
    assert(receiver.applyPipelineLane(lane(2, "after-fence")) == ViewDeltaDisposition.ignored);
    assert(receiver.applyPipelineLane(lane(4, "after-fence-newer")) == ViewDeltaDisposition.ignored);
    fixture.display.acknowledgeFence(firstFence);
    assert(!fixture.display.isClosing);
    const resetsAfterFence = target.resets;
    auto duplicateFence = receiver.applyPipelineLaneFence(fence(3));
    assert(duplicateFence.accepted && target.resets == resetsAfterFence);

    auto ended = fixture.display.end(EndPipelineDisplay("end-display-1",
            "display-1", PipelineAssociationStatus.completed, 3));
    assert(ended.kind == CommandResultKind.accepted);
    assert(fixture.display.isClosing && fixture.host.results.length == 0);
    fixture.acknowledgeLastLifecycle();
    assert(fixture.host.results.length == 1
            && fixture.host.results[0].kind == CommandResultKind.succeeded);
    assert(!fixture.display.active && receiver.status.inputEnabled);
    assert(receiver.status.displayId.length == 0);
    assert(target.laneEvents == ["message:first"]);

    fixture.host.configuration.codeModels[0].modelName = "host-mutation";
    auto duplicateBegin = fixture.begin();
    assert(duplicateBegin.kind == CommandResultKind.failed
            || duplicateBegin.kind == CommandResultKind.accepted);
    assert(fixture.host.allocations == 1);
    auto duplicateEnd = fixture.display.end(EndPipelineDisplay("end-retry",
            "display-1", PipelineAssociationStatus.completed, 3));
    assert(duplicateEnd.kind == CommandResultKind.succeeded && fixture.host.finishes == 1);
}

@(
        "completed stopped and failed display exits close the display turn without closing the parked main turn")
unittest {
    foreach (status; [
        PipelineAssociationStatus.completed,
        PipelineAssociationStatus.interrupted, PipelineAssociationStatus.failed
    ]) {
        auto fixture = new DisplayFixture;
        fixture.activeRunId = "main-run";
        fixture.projection.beginQuery("main-query");
        fixture.projection.closeRun(true, "main-run", "main-terminal");
        fixture.activeRunId = null;
        fixture.begin();
        fixture.acknowledgeLastLifecycle();
        fixture.acknowledgeFence(0);
        assert(fixture.display.end(EndPipelineDisplay("end", "display-1",
                status, 0)).kind == CommandResultKind.accepted);
        fixture.acknowledgeLastLifecycle();

        assert(fixture.host.results.length == 1
                && fixture.host.results[0].kind == CommandResultKind.succeeded);
        assert(fixture.host.finishes == 1 && fixture.host.allocations == 1);
        const finalState = status == PipelineAssociationStatus.completed
            ? TuiTurnState_Done : TuiTurnState_Interrupted;
        bool displayClosed;
        foreach (delta; fixture.sink.deltas) {
            delta.payload.match!((UiTurnUpsert update) {
                if (update.turn.id == 2 && update.turn.state == finalState)
                    displayClosed = true;
                assert(update.turn.id != 1 || update.turn.state != TuiTurnState_Done);
            }, (_) {});
        }
        assert(displayClosed);

        fixture.activeRunId = "resume-run";
        const mainResumeEvents = fixture.sink.deltas.length;
        fixture.projection.resumeTurn();
        auto runningMains = 0;
        foreach (delta; fixture.sink.deltas[mainResumeEvents .. $]) {
            delta.payload.match!((UiTurnUpsert update) {
                if (update.turn.id == 1 && update.turn.state == TuiTurnState_Running)
                    ++runningMains;
            }, (_) {});
        }
        assert(runningMains == 1);
        fixture.activeRunId = null;
    }
}

@(
        "a parked final main view accepts current terminal restoration before correlated final ready and End settlement")
unittest {
    auto fixture = new DisplayFixture;
    fixture.activeRunId = "main-run";
    fixture.projection.beginQuery("main query");
    fixture.projection.closeRun(true, "main-run", "main-terminal");
    fixture.activeRunId = null;
    auto target = new PipelineTarget;
    fixture.attachRestoringReceiver(target);
    auto receiver = fixture.sink.receiver;
    assert(target.replacements.length == 1);
    assert(receiver.status.inputEnabled);

    assert(fixture.begin("display-final", "pipeline only query").kind == CommandResultKind.accepted);
    fixture.acknowledgeLastLifecycle();
    assert(fixture.host.grants.length == 1);
    fixture.sink.deferNextPipelineClose = true;
    auto fenceAck = receiver.applyPipelineLaneFence(fence(0, "display-final"));
    const deltasBeforeClose = fixture.sink.deltas.length;
    assert(fenceAck.accepted);
    fixture.display.acknowledgeFence(fenceAck);
    auto invalidFence = fixture.display.end(EndPipelineDisplay("invalid-fence",
            "display-final", PipelineAssociationStatus.interrupted, 1));
    assert(invalidFence.kind == CommandResultKind.failed);
    auto activeStatus = fixture.display.end(EndPipelineDisplay("invalid-active-status",
            "display-final", PipelineAssociationStatus.active, 0));
    assert(activeStatus.kind == CommandResultKind.failed);
    auto missingStatus = fixture.display.end(EndPipelineDisplay("invalid-none-status",
            "display-final", PipelineAssociationStatus.none, 0));
    assert(missingStatus.kind == CommandResultKind.failed);
    assert(fixture.host.results.length == 0 && fixture.host.finishes == 0);
    fixture.host.deferCompletion = true;
    assert(fixture.display.end(EndPipelineDisplay("end-final", "display-final",
            PipelineAssociationStatus.interrupted, 0)).kind == CommandResultKind.accepted);
    auto pendingRetry = EndPipelineDisplay("end-before-close", "display-final",
            PipelineAssociationStatus.interrupted, 0);
    assert(fixture.display.end(pendingRetry).kind == CommandResultKind.accepted);
    assert(fixture.display.end(pendingRetry).kind == CommandResultKind.accepted);
    auto unrelatedEnd = EndPipelineDisplay("unrelated-close", "other-display",
            PipelineAssociationStatus.interrupted, 0);
    assert(fixture.display.end(unrelatedEnd).kind == CommandResultKind.rejected);
    assert(fixture.host.results.length == 0);
    assert(fixture.sink.controls.length == 2 && fixture.host.finishes == 0);
    assert(receiver.status.displayId == "display-final" && !receiver.status.inputEnabled);
    auto close = fixture.sink.controls[$ - 1];
    assert(close.kind == LifecycleControlKind.pipelineClosed
            && close.runId == "main-run" && close.terminalId == "main-terminal");
    auto terminalReplacementSnapshot = target.replacements[$ - 1];
    assert(close.projectionRevision == terminalReplacementSnapshot.projectionRevision);
    auto closeAck = receiver.applyLifecycle(close);
    assert(closeAck.accepted && !receiver.status.inputEnabled);
    assert(fixture.sink.controls.length == 2 && fixture.host.results.length == 0);
    fixture.sink.deliverLifecycleAck(closeAck);
    assert(fixture.sink.controls.length == 2 && fixture.host.results.length == 0);
    assert(fixture.host.finishes == 1 && !receiver.status.inputEnabled);
    pendingRetry.requestId = "end-before-ready";
    assert(fixture.display.end(pendingRetry).kind == CommandResultKind.accepted);
    assert(fixture.display.end(pendingRetry).kind == CommandResultKind.accepted);
    assert(fixture.display.end(unrelatedEnd).kind == CommandResultKind.rejected);
    assert(fixture.host.results.length == 0 && fixture.sink.controls.length == 2);
    assert(fixture.host.finishes == 1 && !receiver.status.inputEnabled);
    fixture.host.deferCompletion = false;
    fixture.finishRestoration();
    assert(fixture.sink.controls.length == 4);

    assert(target.replacements.length == 3);
    auto restored = target.replacements[$ - 1];
    assert(restored.pipeline.status == PipelineAssociationStatus.interrupted);
    assert(restored.currentRunId == "main-run" && restored.currentTerminalId == "main-terminal");
    assert(restored.projectionRevision == fixture.projection.projectionRevision);
    assert(restored.projectionRevision == receiver.status.projectionRevision);
    assert(receiver.ignoredDeltas == 0 && fixture.sink.deltaAfterPipelineClose == false);
    assert(fixture.sink.deltas.length == deltasBeforeClose + 2);
    const dispositionStart = fixture.sink.dispositions.length - 1;
    assert(fixture.sink.dispositions[dispositionStart] == ViewDeltaDisposition.applied);
    assert(fixture.host.results.length == 3);
    assert(fixture.host.results[0].requestId == "end-final"
            && fixture.host.results[1].requestId == "end-before-close"
            && fixture.host.results[2].requestId == "end-before-ready");
    foreach (result; fixture.host.results)
        assert(result.kind == CommandResultKind.succeeded && result.error.length == 0);
    assert(receiver.status.inputEnabled && receiver.status.ready);
    auto terminal = fixture.sink.deltas[$ - 1];
    bool terminalReplacement;
    terminal.payload.match!((AgentViewReplacement _) {
        terminalReplacement = true;
    }, (_) {});
    assert(terminalReplacement);
    assert(terminal.runId == "main-run" && terminal.terminalId == "main-terminal");

    LifecycleControl restoredFinal;
    LifecycleControl restoredReady;
    size_t closeControls;
    size_t finalControls;
    size_t readyControls;
    foreach (control; fixture.sink.controls) {
        if (control.kind == LifecycleControlKind.pipelineClosed)
            ++closeControls;
        if (control.kind == LifecycleControlKind.turnFinal) {
            ++finalControls;
            restoredFinal = control;
        }
        if (control.kind == LifecycleControlKind.ready) {
            ++readyControls;
            restoredReady = control;
        }
    }
    assert(closeControls == 1);
    assert(finalControls == 1);
    assert(readyControls == 1);
    assert(restoredFinal.displayId == "display-final"
            && restoredFinal.displayId == restoredReady.displayId);
    assert(restoredFinal.runId == "main-run" && restoredFinal.terminalId == "main-terminal");
    assert(restoredFinal.projectionRevision == restored.projectionRevision);
    assert(restoredReady.projectionRevision == restored.projectionRevision);

    const readinessEvents = target.readiness.length;
    auto duplicateFinal = receiver.applyLifecycle(restoredFinal);
    auto duplicateReady = receiver.applyLifecycle(restoredReady);
    assert(duplicateFinal.accepted && duplicateReady.accepted);
    assert(target.readiness.length == readinessEvents && fixture.host.results.length == 3);
    fixture.display.restorationCompleted();
    assert(fixture.host.results.length == 3 && fixture.host.finishes == 1);
    auto duplicateEnd = fixture.display.end(EndPipelineDisplay("end-after-settlement",
            "display-final", PipelineAssociationStatus.interrupted, 0));
    assert(duplicateEnd.kind == CommandResultKind.succeeded
            && duplicateEnd.requestId == "end-after-settlement");
    assert(fixture.host.results.length == 3 && fixture.host.finishes == 1);
    assert(fixture.sink.controls.length == 4 && fixture.host.allocations == 1);
    auto unrelated = restoredFinal;
    unrelated.displayId = null;
    unrelated.operationId = "unrelated-main-final";
    assert(!receiver.applyLifecycle(unrelated).accepted);

    const order = fixture.transcript;
    assert(order[$ - 10 .. $] == [
        "replacement", "display-close", "input-disabled", "main-final",
        "input-disabled", "main-ready", "input-enabled", "end-result",
        "end-result", "end-result"
    ]);
}

@("one display-result publication failure does not skip later pending IDs")
unittest {
    auto fixture = new DisplayFixture;
    assert(fixture.begin().kind == CommandResultKind.accepted);
    fixture.acknowledgeLastLifecycle();
    fixture.acknowledgeFence(0);
    fixture.host.deferCompletion = true;
    fixture.sink.deferNextPipelineClose = true;
    assert(fixture.display.end(EndPipelineDisplay("publication-original", "display-1",
            PipelineAssociationStatus.completed, 0)).kind == CommandResultKind.accepted);
    auto retry = EndPipelineDisplay("publication-before-close", "display-1",
            PipelineAssociationStatus.completed, 0);
    assert(fixture.display.end(retry).kind == CommandResultKind.accepted);
    assert(fixture.display.end(retry).kind == CommandResultKind.accepted);
    auto close = fixture.sink.controls[$ - 1];
    fixture.display.acknowledge(acceptedLifecycle(close));
    retry.requestId = "publication-before-ready";
    assert(fixture.display.end(retry).kind == CommandResultKind.accepted);
    assert(fixture.host.finishes == 1 && fixture.host.results.length == 0);

    fixture.host.failResultRequestId = "publication-before-close";
    fixture.display.restorationCompleted();
    assert(fixture.host.resultAttempts.length == 3);
    assert(fixture.host.resultAttempts[0].requestId == "publication-original"
            && fixture.host.resultAttempts[1].requestId == "publication-before-close"
            && fixture.host.resultAttempts[2].requestId == "publication-before-ready");
    assert(fixture.host.results.length == 2
            && fixture.host.results[0].requestId == "publication-original"
            && fixture.host.results[1].requestId == "publication-before-ready");
    foreach (result; fixture.host.results)
        assert(result.kind == CommandResultKind.succeeded);

    auto replay = fixture.display.end(EndPipelineDisplay("publication-after-settlement",
            "display-1", PipelineAssociationStatus.completed, 0));
    assert(replay.kind == CommandResultKind.succeeded
            && replay.requestId == "publication-after-settlement");
    fixture.display.restorationCompleted();
    assert(fixture.host.resultAttempts.length == 3 && fixture.host.results.length == 2);
    assert(fixture.host.finishes == 1);
}

@("close failure is preserved when deferred restoration reports a different error")
unittest {
    auto fixture = new DisplayFixture;
    assert(fixture.begin().kind == CommandResultKind.accepted);
    fixture.acknowledgeLastLifecycle();
    fixture.acknowledgeFence(0);
    fixture.host.deferCompletion = true;
    assert(fixture.display.end(EndPipelineDisplay("close-failure-original", "display-1",
            PipelineAssociationStatus.completed, 0)).kind == CommandResultKind.accepted);
    auto retry = EndPipelineDisplay("close-failure-before-exhaustion",
            "display-1", PipelineAssociationStatus.completed, 0);
    assert(fixture.display.end(retry).kind == CommandResultKind.accepted);

    const closeOperation = fixture.sink.controls[$ - 1].operationId;
    foreach (attempt; 1 .. RequiredAckAttempts + 1) {
        auto timeout = fixture.display.timeoutFor(closeOperation, null);
        assert(timeout.attempt == attempt);
        fixture.display.expire(timeout);
    }
    const closeError = "pipeline lifecycle acknowledgment timed out";
    assert(fixture.host.finishes == 1 && fixture.host.results.length == 0);
    assert(fixture.host.unavailable.length == 1 && fixture.host.unavailable[0].error == closeError);
    retry.requestId = "close-failure-before-restoration";
    assert(fixture.display.end(retry).kind == CommandResultKind.accepted);
    assert(fixture.display.end(retry).kind == CommandResultKind.accepted);
    assert(fixture.host.results.length == 0);

    fixture.display.restorationCompleted("different deferred restoration failure");
    assert(fixture.host.results.length == 3);
    assert(fixture.host.results[0].requestId == "close-failure-original"
            && fixture.host.results[1].requestId == "close-failure-before-exhaustion"
            && fixture.host.results[2].requestId == "close-failure-before-restoration");
    foreach (result; fixture.host.results)
        assert(result.kind == CommandResultKind.failed && result.error == closeError);

    const resultAttempts = fixture.host.resultAttempts.length;
    const controls = fixture.sink.controls.length;
    fixture.display.restorationCompleted("another late restoration failure");
    auto replay = fixture.display.end(EndPipelineDisplay("close-failure-replay",
            "display-1", PipelineAssociationStatus.completed, 0));
    assert(replay.kind == CommandResultKind.failed
            && replay.requestId == "close-failure-replay" && replay.error == closeError);
    assert(fixture.host.resultAttempts.length == resultAttempts
            && fixture.sink.controls.length == controls && fixture.host.finishes == 1);
}

@("restored main presentation failure settles every deferred End retry once without enabling input")
unittest {
    auto fixture = new DisplayFixture;
    fixture.activeRunId = "failed-run";
    fixture.projection.beginQuery("main query");
    fixture.projection.closeRun(true, "failed-run", "failed-terminal");
    fixture.activeRunId = null;
    auto target = new PipelineTarget;
    fixture.attachRestoringReceiver(target);
    fixture.failRestorationReadiness = true;
    auto receiver = fixture.sink.receiver;
    assert(fixture.begin().kind == CommandResultKind.accepted);
    fixture.acknowledgeLastLifecycle();
    auto fenceAck = receiver.applyPipelineLaneFence(fence(0));
    assert(fenceAck.accepted);
    fixture.display.acknowledgeFence(fenceAck);

    fixture.host.deferCompletion = true;
    fixture.sink.deferNextPipelineClose = true;
    assert(fixture.display.end(EndPipelineDisplay("failed-end", "display-1",
            PipelineAssociationStatus.failed, 0, "pipeline failed")).kind
            == CommandResultKind.accepted);
    auto pendingRetry = EndPipelineDisplay("failed-before-close", "display-1",
            PipelineAssociationStatus.failed, 0, "pipeline failed");
    assert(fixture.display.end(pendingRetry).kind == CommandResultKind.accepted);
    assert(fixture.display.end(pendingRetry).kind == CommandResultKind.accepted);
    auto unrelatedEnd = EndPipelineDisplay("unrelated-failed-close",
            "other-display", PipelineAssociationStatus.failed, 0);
    assert(fixture.display.end(unrelatedEnd).kind == CommandResultKind.rejected);
    assert(fixture.host.finishes == 0 && fixture.host.results.length == 0);
    assert(fixture.sink.controls.length == 2 && !receiver.status.inputEnabled);

    auto close = fixture.sink.controls[$ - 1];
    auto closeAck = receiver.applyLifecycle(close);
    assert(closeAck.accepted && !receiver.status.inputEnabled);
    fixture.sink.deliverLifecycleAck(closeAck);
    assert(fixture.host.finishes == 1 && fixture.host.results.length == 0);
    assert(fixture.sink.controls.length == 2 && !receiver.status.inputEnabled);
    pendingRetry.requestId = "failed-before-ready";
    assert(fixture.display.end(pendingRetry).kind == CommandResultKind.accepted);
    assert(fixture.display.end(pendingRetry).kind == CommandResultKind.accepted);
    assert(fixture.display.end(unrelatedEnd).kind == CommandResultKind.rejected);
    assert(fixture.host.results.length == 0 && fixture.sink.controls.length == 2);
    assert(!receiver.status.inputEnabled);

    fixture.host.deferCompletion = false;
    fixture.finishRestoration();
    const restorationError = "restored main target rejected readiness";
    assert(fixture.host.results.length == 3);
    assert(fixture.host.results[0].requestId == "failed-end"
            && fixture.host.results[1].requestId == "failed-before-close"
            && fixture.host.results[2].requestId == "failed-before-ready");
    foreach (result; fixture.host.results)
        assert(result.kind == CommandResultKind.failed && result.error == restorationError);
    assert(fixture.sink.unavailable.length == 1);
    assert(receiver.status.recoveryRequired && !receiver.status.inputEnabled);

    size_t closeControls;
    foreach (control; fixture.sink.controls)
        if (control.kind == LifecycleControlKind.pipelineClosed)
            ++closeControls;
    assert(closeControls == 1);
    const controlsAfterSettlement = fixture.sink.controls.length;
    fixture.display.restorationCompleted("late failure");
    assert(fixture.host.results.length == 3 && fixture.host.finishes == 1);
    assert(fixture.sink.controls.length == controlsAfterSettlement
            && fixture.sink.unavailable.length == 1);
    auto duplicate = fixture.display.end(EndPipelineDisplay("failed-after-settlement",
            "display-1", PipelineAssociationStatus.failed, 0));
    assert(duplicate.kind == CommandResultKind.failed
            && duplicate.requestId == "failed-after-settlement"
            && duplicate.error == restorationError);
    assert(fixture.host.results.length == 3
            && fixture.sink.controls.length == controlsAfterSettlement);
    assert(fixture.host.finishes == 1 && fixture.sink.unavailable.length == 1);
}

@("post-close replacements reject delayed starts from the finalized display")
unittest {
    auto fixture = new DisplayFixture;
    auto target = new PipelineTarget;
    fixture.attachReceiver(target);
    assert(fixture.begin().kind == CommandResultKind.accepted);
    auto start = fixture.sink.controls[$ - 1];
    fixture.acknowledgeLastLifecycle();
    assert(fixture.sink.receiver.applyPipelineLaneFence(fence(0)).accepted);
    fixture.display.acknowledgeFence(LaneFenceAck("main", 9, "display-1", 0, true, null));
    assert(fixture.display.end(EndPipelineDisplay("end", "display-1",
            PipelineAssociationStatus.completed, 0, null)).kind == CommandResultKind.accepted);
    fixture.acknowledgeLastLifecycle();

    fixture.projection.replaceCompressedHistory();
    auto delayedStart = start;
    delayedStart.operationId = "delayed-old-start";
    assert(!fixture.sink.receiver.applyLifecycle(delayedStart).accepted);
    assert(target.laneEvents.length == 0);
    assert(fixture.sink.receiver.status.displayId.length == 0);
    assert(fixture.sink.receiver.status.inputEnabled);
    assert(target.resets == 2);
}

@(
        "start retries use the shared acknowledgment budget and stale replies cannot revive a failed display")
unittest {
    auto fixture = new DisplayFixture;
    assert(fixture.begin().kind == CommandResultKind.accepted);
    const operation = fixture.sink.controls[0].operationId;
    foreach (attempt; 1 .. 4) {
        assert(fixture.scheduler.calls[$ - 1].delay == RequiredAckTimeout);
        auto timeout = fixture.display.timeoutFor(operation, null);
        assert(timeout.attempt == attempt);
        fixture.display.expire(timeout);
    }
    assert(fixture.sink.controls.length == RequiredAckAttempts);
    assert(fixture.host.results.length == 1
            && fixture.host.results[0].kind == CommandResultKind.failed);
    assert(fixture.host.grants.length == 0 && fixture.host.finishes == 1);
    assert(fixture.host.unavailable.length == 1);
    const controls = fixture.sink.controls.length;
    fixture.display.acknowledge(acceptedLifecycle(fixture.sink.controls[$ - 1]));
    fixture.display.expire(ViewAckTimeout("main", 9, operation, null, null,
            null, "display-1", RequiredAckAttempts));
    assert(fixture.sink.controls.length == controls && fixture.host.grants.length == 0);
    assert(fixture.display.end(EndPipelineDisplay("late-end", "display-1",
            PipelineAssociationStatus.failed, 0)).kind == CommandResultKind.failed);
}

@("detached immediate restoration failure publishes the initial End once and caches failure")
unittest {
    auto fixture = new DisplayFixture;
    assert(fixture.begin().kind == CommandResultKind.accepted);
    fixture.acknowledgeLastLifecycle();
    applyFence(fixture);
    fixture.host.completionError = "detached restoration failed";
    fixture.display.detach();
    const controls = fixture.sink.controls.length;

    auto result = fixture.display.end(EndPipelineDisplay("detached-failure-original",
            "display-1", PipelineAssociationStatus.interrupted, 7));
    assert(result.kind == CommandResultKind.accepted);
    assert(fixture.host.results.length == 1 && fixture.host.resultAttempts.length == 1);
    assert(fixture.host.results[0].requestId == "detached-failure-original"
            && fixture.host.results[0].kind == CommandResultKind.failed
            && fixture.host.results[0].error == fixture.host.completionError);
    assert(fixture.host.finishes == 1 && fixture.host.unavailable.length == 0);

    fixture.display.restorationCompleted("different late restoration failure");
    auto replay = fixture.display.end(EndPipelineDisplay("detached-failure-replay",
            "display-1", PipelineAssociationStatus.interrupted, 7));
    assert(replay.kind == CommandResultKind.failed
            && replay.requestId == "detached-failure-replay"
            && replay.error == fixture.host.completionError);
    assert(fixture.host.results.length == 1 && fixture.host.resultAttempts.length == 1);
    assert(fixture.sink.controls.length == controls && fixture.host.finishes == 1);
}

@("detached and synchronous close settle once and a later display starts without old waiters")
unittest {
    auto fixture = new DisplayFixture;
    fixture.begin();
    fixture.acknowledgeLastLifecycle();
    applyFence(fixture);
    const invalidDuplicate = fixture.display.end(EndPipelineDisplay("invalid-before-detach",
            "other-display", PipelineAssociationStatus.interrupted, 7));
    assert(invalidDuplicate.kind == CommandResultKind.rejected);
    fixture.display.detach();
    const controls = fixture.sink.controls.length;
    const result = fixture.display.end(EndPipelineDisplay("detached-end",
            "display-1", PipelineAssociationStatus.interrupted, 7));
    assert(result.kind == CommandResultKind.accepted);
    assert(fixture.host.results.length == 1
            && fixture.host.results[0].kind == CommandResultKind.succeeded);
    assert(fixture.sink.controls.length == controls && fixture.host.finishes == 1);
    auto duplicate = fixture.display.end(EndPipelineDisplay("detached-after-settlement",
            "display-1", PipelineAssociationStatus.interrupted, 7));
    assert(duplicate.kind == CommandResultKind.succeeded);
    assert(fixture.host.results.length == 1 && fixture.host.finishes == 1);
    fixture.acknowledgeLastLifecycle();
    assert(fixture.host.results.length == 1 && fixture.sink.controls.length == controls);

    assert(fixture.begin("display-2").kind == CommandResultKind.accepted);
    fixture.acknowledgeLastLifecycle();
    fixture.acknowledgeFence(7, "display-2");
    fixture.host.deferCompletion = true;
    assert(fixture.display.end(EndPipelineDisplay("synchronous-close", "display-2",
            PipelineAssociationStatus.completed, 7)).kind == CommandResultKind.accepted);
    fixture.acknowledgeLastLifecycle();
    assert(fixture.host.results.length == 1 && fixture.host.finishes == 2);
    fixture.host.deferCompletion = false;
    fixture.finishRestoration();
    assert(fixture.host.results.length == 2
            && fixture.host.results[1].requestId == "synchronous-close"
            && fixture.host.results[1].kind == CommandResultKind.succeeded);
    auto synchronousDuplicate = fixture.display.end(EndPipelineDisplay("synchronous-after-settlement",
            "display-2", PipelineAssociationStatus.completed, 7));
    assert(synchronousDuplicate.kind == CommandResultKind.succeeded);
    assert(fixture.host.results.length == 2 && fixture.host.finishes == 2);
}

private void applyFence(DisplayFixture fixture) {
    fixture.display.acknowledgeFence(LaneFenceAck("main", 9, "display-1", 7, true, null));
}

@("detach and a new epoch reject old lanes while duplicate fences remain side-effect free")
unittest {
    auto target = new PipelineTarget;
    auto receiver = new ViewReceiver(target);
    assert(receiver.selectView(SelectView("select", "attachment", "main", 9))
            .kind == CommandResultKind.succeeded);
    AgentViewSnapshot snapshot;
    snapshot.agentId = "main";
    snapshot.attachmentEpoch = 9;
    snapshot.operationId = "attachment";
    snapshot.snapshotId = "snapshot";
    snapshot.projectionRevision = 1;
    snapshot.ready = true;
    assert(receiver.applySnapshot(snapshot).accepted);
    assert(receiver.applyLifecycle(lifecycleControl(LifecycleControlKind.pipelineStarted,
            2, "start")).accepted);
    assert(receiver.applyPipelineLane(lane(4)) == ViewDeltaDisposition.applied);
    assert(receiver.applyPipelineLane(lane(4)) == ViewDeltaDisposition.ignored);
    auto accepted = receiver.applyPipelineLaneFence(fence(6));
    assert(accepted.accepted);
    const resets = target.resets;
    assert(receiver.applyPipelineLaneFence(fence(6)).accepted);
    assert(target.resets == resets);

    assert(receiver.selectView(SelectView("detach", "detach-operation", null,
            0)).kind == CommandResultKind.succeeded);
    assert(receiver.applyPipelineLane(lane(5)) == ViewDeltaDisposition.ignored);
    auto stale = lane(7);
    stale.attachmentEpoch = 10;
    assert(receiver.applyPipelineLane(stale) == ViewDeltaDisposition.ignored);
    assert(!receiver.applyPipelineLaneFence(fence(6)).accepted);
    assert(target.resets == resets);
}

@(
        "a fresh invocation receives newly acknowledged stats and configuration without replaying display lanes")
unittest {
    auto fixture = new DisplayFixture;
    fixture.begin();
    fixture.acknowledgeLastLifecycle();
    fixture.acknowledgeFence(0);
    fixture.display.end(EndPipelineDisplay("end-1", "display-1",
            PipelineAssociationStatus.completed, 0));
    fixture.acknowledgeLastLifecycle();
    auto closedSnapshot = fixture.projection.build("main", 10,
            "closed-attachment", "closed-snapshot");
    assert(closedSnapshot.pipeline.status == PipelineAssociationStatus.completed);
    assert(closedSnapshot.pipeline.lastDisplayId == "display-1"
            && closedSnapshot.pipeline.lastLaneSequence == 0);
    foreach (block; closedSnapshot.blocks)
        assert(block.body != "first" && block.body != "lane");

    fixture.host.stats.model = "model-b";
    fixture.host.stats.contextMax = 8192;
    fixture.host.configuration.codeModels[0].modelName = "model-b";
    assert(fixture.begin("display-2").kind == CommandResultKind.accepted);
    fixture.acknowledgeLastLifecycle();
    assert(fixture.host.allocations == 2 && fixture.host.grants.length == 2);
    assert(fixture.host.grants[1].modelDisplay == "model-b"
            && fixture.host.grants[1].contextMax == 8192);
    assert(fixture.host.grants[1].invocationConfig.codeModels[0].modelName == "model-b");
}
