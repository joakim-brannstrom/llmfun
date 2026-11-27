module llm.agent.projection_tests;

import core.time : Duration;
import std.algorithm : all, any, count, find;
import std.array : empty;
import std.json : parseJSON;
import std.sumtype : match;

import llm.agent.attachment;
import llm.agent.projection;
import llm.agent.protocol;
import llm.chat : Chat, Message, Role, VisionMessage;
import llm.types : ProcessResult, ServerStat, StreamMessage, StreamToolCall;
import llm.ui.typed : ToolFlags, queryBatchId, responseBatchId, makeBlockData;
import llm.ui.types;
import llmfun_tui;
import my.actor : WeakAddress;

private AgentInitialState sourceState(string marker, long turnId) {
    AgentInitialState state;
    state.document = parseJSON(`{"messages":[],"marker":"` ~ marker ~ `"}`);
    state.projection.turns = [UiTurnData(turnId, TuiTurnState_Done, 2)];
    state.projection.blocks = [
        makeBlockData(turnId, "query", queryBatchId(turnId), TuiBlockKind_Prose,
                TuiBlockStatus_None, 0, null, "user", marker ~ " question", 0),
        makeBlockData(turnId, "answer", responseBatchId(turnId, 1), TuiBlockKind_Answer,
                TuiBlockStatus_None, 0, null, null, marker ~ " answer", 12)
    ];
    state.inputHistory = [marker ~ " question"];
    state.stats.contextUsed = 111;
    state.stats.contextMax = 4096;
    state.stats.compactAt = 3686;
    state.stats.tokensPerSecond = 12.5;
    state.stats.model = marker ~ " model";
    return state;
}

private final class RetainedProjectionSource : AgentProjectionSource {
    AgentInitialState current;
    long turnId;
    size_t buildCount;

    override AgentInitialState initialStateSnapshot() {
        ++buildCount;
        return current;
    }

    override long currentTurnId() {
        return turnId;
    }

    override ToolFlags projectionToolFlags() {
        return ToolFlags((in string name) => name == "hidden");
    }
}

private final class RecordingProjectionSink : AgentViewProjectionSink {
    AgentViewDelta[] deltas;

    override void sendViewDelta(WeakAddress destination, AgentViewDelta delta) {
        deltas ~= delta;
    }
}

private T payloadAs(T)(AgentViewDelta delta) {
    T result;
    bool found;
    delta.payload.match!((T value) { result = value; found = true; }, (_) {});
    assert(found, "unexpected agent view delta payload");
    return result;
}

private size_t turnCount(AgentViewSnapshot snapshot, long turnId) {
    return snapshot.turns.count!(turn => turn.id == turnId);
}

@(
        "cold and active snapshots hydrate current history, live output and runtime without detached sends")
@system unittest {
    auto source = new RetainedProjectionSource;
    auto sink = new RecordingProjectionSink;
    AgentProjectionHostState host;
    host.lifecycle = AgentLifecycleState.running;
    host.activeRunId = "run-current";
    source.current = sourceState("history", 1);
    source.turnId = 2;
    source.current.inputHistory ~= "current question";
    source.current.projection.turns ~= UiTurnData(2, TuiTurnState_Running, 1);
    source.current.projection.blocks ~= makeBlockData(2, "query", queryBatchId(2),
            TuiBlockKind_Prose, TuiBlockStatus_None, 0, null, "user", "stale current query", 0);
    auto projection = new AgentViewProjection(source, () => host, sink);

    host.lifecycle = AgentLifecycleState.waiting;
    host.activeRunId = null;
    auto cold = projection.build("main", 3, "cold-op", "cold-snapshot");
    assert(cold.agentId == "main" && cold.attachmentEpoch == 3);
    assert(cold.operationId == "cold-op" && cold.snapshotId == "cold-snapshot");
    assert(cold.projectionRevision == 1);
    assert(cold.ready && cold.currentRunId.empty && cold.currentTerminalId.empty);
    assert(cold.threadResetGeneration == 1 && cold.pipelineResetGeneration == 1);
    assert(cold.runtimeStatus.phase == TuiPhase.idle);
    assert(cold.runtimeStatus.model == "history model");
    assert(cold.inputHistory == ["history question", "current question"]);
    assert(cold.pipeline.status == PipelineAssociationStatus.none);
    assert(sink.deltas.empty);

    host.lifecycle = AgentLifecycleState.running;
    host.activeRunId = "run-current";
    projection.beginQuery("current question");
    auto streaming = projection.makeStreamCallback(9000, "stream-model");
    StreamMessage partial;
    partial.content = "current answer";
    partial.reasoning = "current reasoning";
    ServerStat stats;
    stats.startContext = 100;
    stats.tokenCount = 20;
    stats.predictedPerSecond = 15.0;
    streaming.messageUpdate(partial, null, stats);
    assert(sink.deltas.empty, "detached projection leaked an ordinary stream event");
    assert(projection.projectionRevision > cold.projectionRevision);

    auto active = projection.build("main", 4, "active-op", "active-snapshot");
    assert(source.buildCount == 2, "every snapshot must rebuild from the agent source");
    assert(active.attachmentEpoch == 4);
    assert(active.currentRunId == "run-current" && active.currentTerminalId.empty);
    assert(!active.ready);
    assert(turnCount(active, 1) == 1 && turnCount(active, 2) == 1);
    assert(active.blocks.count!(block => block.turnId == 1) == 2);
    assert(active.blocks.count!(block => block.turnId == 2 && block.id == "query") == 1);
    assert(active.blocks.all!(block => block.body != "stale current query"));
    assert(active.blocks.any!(block => block.turnId == 2 && block.body == "current question"));
    assert(active.blocks.any!(block => block.turnId == 2 && block.body == "current answer"));
    assert(active.blocks.any!(block => block.turnId == 2 && block.body == "current reasoning"));
    assert(active.runtimeStatus.phase == TuiPhase.writing);
    assert(active.runtimeStatus.contextUsed == 120 && active.runtimeStatus.contextMax == 9000);
    assert(active.runtimeStatus.compactAt == 8100 && active.runtimeStatus.tokensPerSecond == 15.0);
    assert(active.runtimeStatus.model == "stream-model");
    assert(active.inputHistory == ["history question", "current question"]);
    assert(active.threadResetGeneration == 1 && active.pipelineResetGeneration == 1);
    assert(active.noticeGeneration == 0);
    assert(active.pipeline == PipelineAssociation.init);

    auto retry = projection.build("main", 4, "active-op", "retry-snapshot");
    assert(retry.projectionRevision == active.projectionRevision);
    assert(retry.snapshotId != active.snapshotId);
    assert(retry.operationId == active.operationId);
    assert(retry.turns == active.turns && retry.blocks == active.blocks);
    assert(source.buildCount == 3);
    assert(sink.deltas.empty);
}

@("every projected mutation advances revisions and replacements discard superseded history")
@system unittest {
    auto source = new RetainedProjectionSource;
    source.current = sourceState("history", 1);
    source.turnId = 7;
    auto sink = new RecordingProjectionSink;
    AgentProjectionHostState host;
    host.lifecycle = AgentLifecycleState.running;
    host.activeRunId = "run-one";
    auto projection = new AgentViewProjection(source, () => host, sink);
    projection.enableLive("main", 11, WeakAddress.init);

    ulong previousRevision = projection.projectionRevision;
    size_t consumed;
    void mutate(void delegate() action) {
        action();
        assert(projection.projectionRevision > previousRevision);
        assert(sink.deltas.length > consumed);
        auto deltaRevision = previousRevision;
        foreach (delta; sink.deltas[consumed .. $]) {
            assert(delta.projectionRevision > deltaRevision);
            assert(delta.agentId == "main" && delta.attachmentEpoch == 11);
            deltaRevision = delta.projectionRevision;
        }
        previousRevision = projection.projectionRevision;
        consumed = sink.deltas.length;
    }

    mutate(() { projection.beginQuery("turn seven"); });
    auto first = payloadAs!UiBlockUpsert(sink.deltas[1]);
    assert(first.block.body == "turn seven");
    StreamToolCall tool;
    tool.toolName = "read_file";
    tool.arguments = `{"path":"."}`;
    tool.id = "call-one";
    StreamMessage update;
    update.content = "an answer";
    update.reasoning = "some reasoning";
    ServerStat stats;
    stats.tokenCount = 8;
    mutate(() {
        projection.makeStreamCallback(2000, "model-one").messageUpdate(update, [
            tool
        ], stats);
    });
    assert(sink.deltas[consumed - 1].runId == "run-one");
    mutate(() {
        projection.makeStreamCallback(2000, "model-one").streamMessageDone();
    });
    auto runningTool = payloadAs!UiBlockUpsert(sink.deltas[$ - 1]);
    assert(runningTool.block.id == "call-one" && runningTool.block.status == TuiBlockStatus_Running);

    Message answer;
    answer.role = Role.assistant;
    answer.content = "completed step";
    answer.turnId = 7;
    ProcessResult result;
    result.chat = [Chat.MessageT(answer)];
    mutate(() { projection.observeResult(result); });
    const beforeClose = consumed;
    mutate(() { projection.closeRun(true, "run-one", "terminal-one"); });
    foreach (delta; sink.deltas[beforeClose .. $]) {
        assert(delta.runId == "run-one");
        assert(delta.terminalId == "terminal-one");
    }

    host.activeRunId = "run-two";
    mutate(() { projection.resumeTurn(); });
    assert(payloadAs!UiTurnUpsert(sink.deltas[$ - 1]).turn.state == TuiTurnState_Running);
    mutate(() { projection.removeTurn(7); });
    payloadAs!UiTurnRemove(sink.deltas[$ - 1]);
    auto removed = projection.build("main", 11, "removed-op", "removed-snapshot");
    assert(turnCount(removed, 7) == 0);
    assert(removed.currentRunId == "run-two" && removed.currentTerminalId.empty);

    source.current = sourceState("compressed", 8);
    source.turnId = 8;
    const oldThreadGeneration = removed.threadResetGeneration;
    mutate(() { projection.replaceCompressedHistory(); });
    auto compressed = payloadAs!AgentViewReplacement(sink.deltas[$ - 1]);
    assert(compressed.threadResetGeneration > oldThreadGeneration);
    assert(compressed.turns.length == 1 && compressed.turns[0].id == 8);
    assert(compressed.inputHistory == ["compressed question"]);
    assert(compressed.blocks.all!(block => block.body != "history answer"));

    host.lifecycle = AgentLifecycleState.waiting;
    host.activeRunId = null;
    source.current = sourceState("assigned", 12);
    source.turnId = 12;
    const compressedPipelineGeneration = compressed.pipelineResetGeneration;
    mutate(() { projection.replaceAssignedState(); });
    auto assigned = payloadAs!AgentViewReplacement(sink.deltas[$ - 1]);
    assert(assigned.threadResetGeneration == compressed.threadResetGeneration + 1);
    assert(assigned.pipelineResetGeneration == compressedPipelineGeneration + 1);
    assert(assigned.turns.length == 1 && assigned.turns[0].id == 12);
    assert(assigned.inputHistory == ["assigned question"]);
    assert(assigned.ready && assigned.blocks.all!(block => block.body != "compressed answer"));

    mutate(() {
        projection.closePipeline(PipelineAssociation("lane-seven",
            PipelineAssociationStatus.completed, 9));
    });
    auto closedLane = payloadAs!AgentViewReplacement(sink.deltas[$ - 1]);
    assert(closedLane.pipeline.lastDisplayId == "lane-seven");
    assert(closedLane.pipeline.status == PipelineAssociationStatus.completed);
    assert(closedLane.pipeline.lastLaneSequence == 9);
    mutate(() { projection.clearPipeline(); });
    auto clearedLane = payloadAs!AgentViewReplacement(sink.deltas[$ - 1]);
    assert(clearedLane.pipelineResetGeneration > closedLane.pipelineResetGeneration);
    assert(clearedLane.pipeline == PipelineAssociation.init);

    source.current = sourceState("empty", 12);
    source.current.projection.turns = null;
    source.current.projection.blocks = null;
    source.current.inputHistory = null;
    source.turnId = 0;
    mutate(() { projection.clearThread(); });
    auto cleared = payloadAs!AgentViewReplacement(sink.deltas[$ - 1]);
    assert(cleared.threadResetGeneration == assigned.threadResetGeneration + 1);
    assert(cleared.turns.empty && cleared.blocks.empty && cleared.inputHistory.empty);
    assert(cleared.ready && cleared.noticeGeneration == 0);
    mutate(() { projection.publishNotice("clear notice"); });
    assert(payloadAs!UiBlockUpsert(sink.deltas[$ - 1]).block.body == "clear notice");
    mutate(() {
        projection.updateRuntimeStatus(AgentStats(3, 30, 27, 4, "idle-model"), TuiPhase.idle);
    });
    auto withNotice = projection.build("main", 12, "notice-op", "notice-snapshot");
    assert(withNotice.turns.empty && withNotice.blocks.length == 1);
    assert(withNotice.blocks[0].kind == TuiBlockKind_Notice);
    assert(withNotice.noticeGeneration == 1);
    assert(withNotice.attachmentEpoch == 12);
    const beforeClosedWithoutContext = projection.projectionRevision;
    const eventCount = sink.deltas.length;
    projection.closeRun(false, "closed-without-context", "terminal-without-context");
    assert(projection.projectionRevision > beforeClosedWithoutContext);
    assert(sink.deltas.length == eventCount, "closing without a turn must not invent a turn");
    auto closed = projection.build("main", 12, "final-op", "final-snapshot");
    assert(closed.currentRunId == "closed-without-context");
    assert(closed.currentTerminalId == "terminal-without-context");
}

@("compressed continuation merges retained history and restores response and vision cursors")
@system unittest {
    auto source = new RetainedProjectionSource;
    source.current = sourceState("retained", 7);
    source.turnId = 7;
    source.current.projection.blocks[1] = makeBlockData(7, "content#0", responseBatchId(7,
            0), TuiBlockKind_Prose, TuiBlockStatus_None, 0, null, "assistant", "prior zero", 3);
    source.current.projection.blocks ~= [
        makeBlockData(7, "content#1", responseBatchId(7, 1), TuiBlockKind_Prose,
                TuiBlockStatus_None, 0, null, "assistant", "prior one", 4),
        makeBlockData(7, "vision#1", queryBatchId(7), TuiBlockKind_Prose,
                TuiBlockStatus_None, 0, null, "user", "prior image", 0)
    ];
    auto sink = new RecordingProjectionSink;
    AgentProjectionHostState host;
    host.lifecycle = AgentLifecycleState.running;
    host.activeRunId = "resumed-run";
    auto projection = new AgentViewProjection(source, () => host, sink);
    projection.enableLive("main", 31, WeakAddress.init);
    projection.resumeTurn();
    projection.replaceCompressedHistory();

    Message response;
    response.role = Role.assistant;
    response.content = "continued response";
    response.turnId = 7;
    ProcessResult result;
    result.chat = [
        Chat.MessageT(response),
        Chat.MessageT(VisionMessage("continued image", "data:image/png;base64,AAAA"))
    ];
    projection.observeResult(result);
    projection.closeRun(true, "resumed-run", "resumed-terminal");

    auto snapshot = projection.build("main", 31, "resumed-op", "resumed-snapshot");
    assert(turnCount(snapshot, 7) == 1);
    assert(snapshot.turns[0].messageCount == 3);
    assert(snapshot.blocks.count!(block => block.id == "query"
            && block.body == "retained question") == 1);
    assert(snapshot.blocks.count!(block => block.id == "content#0" && block.body == "prior zero") == 1);
    assert(snapshot.blocks.count!(block => block.id == "content#1" && block.body == "prior one") == 1);
    assert(snapshot.blocks.count!(block => block.id == "vision#1" && block.body == "prior image") == 1);
    auto continued = snapshot.blocks.find!(block => block.body == "continued response");
    assert(!continued.empty);
    assert(continued[0].id == "content#2" && continued[0].batchId == "7#2");
    assert(snapshot.blocks.any!(block => block.id == "vision#2"
            && block.body == "continued image (with image)"));
}

@("second-run compression deltas use new run identity and clear the old terminal")
@system unittest {
    auto source = new RetainedProjectionSource;
    source.current = sourceState("first", 1);
    source.turnId = 1;
    auto sink = new RecordingProjectionSink;
    AgentProjectionHostState host;
    host.lifecycle = AgentLifecycleState.running;
    host.activeRunId = "run-one";
    auto projection = new AgentViewProjection(source, () => host, sink);
    projection.enableLive("main", 33, WeakAddress.init);
    projection.beginQuery("first query");
    projection.closeRun(true, "run-one", "terminal-one");
    assert(sink.deltas[$ - 1].runId == "run-one");
    assert(sink.deltas[$ - 1].terminalId == "terminal-one");

    host.activeRunId = "run-two";
    source.current = sourceState("second", 2);
    source.turnId = 2;
    projection.activateRun();
    const firstNewRunDelta = sink.deltas.length;
    projection.replaceCompressedHistory();
    projection.publishNotice("new-run compression");
    projection.beginQuery("second query");
    foreach (delta; sink.deltas[firstNewRunDelta .. $]) {
        assert(delta.runId == "run-two");
        assert(delta.terminalId.empty);
    }
    auto replacement = payloadAs!AgentViewReplacement(sink.deltas[firstNewRunDelta]);
    assert(replacement.inputHistory == ["second question"]);
    auto notice = payloadAs!UiBlockUpsert(sink.deltas[firstNewRunDelta + 1]);
    assert(notice.block.body == "new-run compression");
    auto query = payloadAs!UiBlockUpsert(sink.deltas[$ - 1]);
    assert(query.block.body == "second query");
}

@("requestless snapshot acceptance enables live projection without a host command result")
@system unittest {
    auto source = new RetainedProjectionSource;
    source.current = sourceState("requestless", 1);
    source.turnId = 1;
    auto projectionSink = new RecordingProjectionSink;
    AgentProjectionHostState host;
    host.lifecycle = AgentLifecycleState.running;
    host.activeRunId = "requestless-run";
    auto projection = new AgentViewProjection(source, () => host, projectionSink);

    projection.activateRun();
    final class LiveAttachmentSink : AgentViewSink {
        AgentViewSnapshot[] snapshots;
        string[] commandResults;

        override void sendSnapshot(WeakAddress destination, AgentViewSnapshot snapshot) {
            snapshots ~= snapshot;
        }

        override void sendLifecycleControl(WeakAddress destination, LifecycleControl control) {
        }

        override void attachmentAccepted(string requestId) {
            projection.enableLive("main", 34, WeakAddress.init);
            if (requestId.length != 0)
                commandResults ~= requestId;
        }

        override void attachmentUnavailable(AttachmentUnavailable outcome) {
        }

        override void sessionSwitchFinalized(SessionSwitchFinalization outcome) {
        }
    }

    final class RecordingScheduler : ViewAckScheduler {
        override void schedule(string operationId, string snapshotId, Duration timeout) {
        }

        override void cancel(string operationId) {
        }
    }

    auto attachmentSink = new LiveAttachmentSink;
    size_t resumed;
    auto attachment = new AgentAttachment(projection, attachmentSink, new RecordingScheduler, () {
        ++resumed;
    });
    attachment.attach(AttachView(null, WeakAddress.init, "main", 34));
    assert(attachmentSink.snapshots.length == 1);
    const offered = attachmentSink.snapshots[0];
    attachment.acknowledge(SnapshotAck(offered.agentId, offered.attachmentEpoch,
            offered.operationId, offered.snapshotId, offered.projectionRevision, true, null));
    assert(attachment.state == AttachmentState.attached);
    assert(projection.liveDeltasEnabled);
    assert(attachmentSink.commandResults.empty);
    projection.updateRuntimeStatus(AgentStats(5, 50, 45, 7, "requestless-model"), TuiPhase.writing);
    assert(projectionSink.deltas.length == 1);
    assert(projectionSink.deltas[0].agentId == "main");
    assert(projectionSink.deltas[0].attachmentEpoch == 34);
    assert(projectionSink.deltas[0].runId == "requestless-run");
    assert(payloadAs!UiRuntimeStatus(projectionSink.deltas[0]).model == "requestless-model");
}

@(
        "attachment retries rebuild current state at the same revision and report structural measurements")
@system unittest {
    auto source = new RetainedProjectionSource;
    source.current = sourceState("initial", 1);
    source.turnId = 1;
    auto sink = new RecordingProjectionSink;
    AgentProjectionHostState host;
    host.lifecycle = AgentLifecycleState.waiting;
    auto projection = new AgentViewProjection(source, () => host, sink);

    final class RecordingAttachmentSink : AgentViewSink, SnapshotBuildInstrumentation {
        AgentViewSnapshot[] snapshots;
        SnapshotBuildReport[] reports;

        override void sendSnapshot(WeakAddress destination, AgentViewSnapshot snapshot) {
            snapshots ~= snapshot;
        }

        override void sendLifecycleControl(WeakAddress destination, LifecycleControl control) {
        }

        override void attachmentAccepted(string requestId) {
        }

        override void attachmentUnavailable(AttachmentUnavailable outcome) {
        }

        override void sessionSwitchFinalized(SessionSwitchFinalization outcome) {
        }

        override void observeSnapshotBuild(SnapshotBuildReport report) {
            reports ~= report;
        }
    }

    final class RecordingScheduler : ViewAckScheduler {
        string[] operations;

        override void schedule(string operationId, string snapshotId, Duration timeout) {
            assert(timeout == RequiredAckTimeout);
            operations ~= operationId;
        }

        override void cancel(string operationId) {
        }
    }

    auto attachmentSink = new RecordingAttachmentSink;
    auto scheduler = new RecordingScheduler;
    size_t resumed;
    auto attachment = new AgentAttachment(projection, attachmentSink, scheduler, () {
        ++resumed;
    }, attachmentSink);
    attachment.attach(AttachView("request", WeakAddress.init, "main", 21));
    assert(attachmentSink.snapshots.length == 1);
    auto first = attachmentSink.snapshots[0];
    auto timeout = attachment.timeoutFor(attachment.currentOperationId,
            attachment.currentSnapshotId);
    attachment.expire(timeout);
    assert(attachmentSink.snapshots.length == 2);
    auto second = attachmentSink.snapshots[1];
    assert(first.projectionRevision == second.projectionRevision);
    assert(first.operationId == second.operationId && first.snapshotId != second.snapshotId);
    assert(first.agentId == second.agentId && first.attachmentEpoch == second.attachmentEpoch);
    assert(first.turns == second.turns && first.blocks == second.blocks);
    assert(first.inputHistory == second.inputHistory);
    assert(first.runtimeStatus == second.runtimeStatus && first.ready == second.ready);
    assert(first.threadResetGeneration == second.threadResetGeneration);
    assert(first.pipelineResetGeneration == second.pipelineResetGeneration);
    assert(first.currentRunId == second.currentRunId);
    assert(first.currentTerminalId == second.currentTerminalId);
    assert(first.noticeGeneration == second.noticeGeneration && first.pipeline == second.pipeline);

    source.current = sourceState("fresh-after-retry", 5);
    source.turnId = 5;
    timeout = attachment.timeoutFor(attachment.currentOperationId, attachment.currentSnapshotId);
    attachment.expire(timeout);
    assert(attachmentSink.snapshots.length == 3);
    auto third = attachmentSink.snapshots[2];
    assert(third.projectionRevision == first.projectionRevision);
    assert(third.snapshotId != second.snapshotId && third.operationId == second.operationId);
    assert(third.turns.length == 1 && third.turns[0].id == 5);
    assert(third.blocks.all!(block => block.body != "initial answer"));
    assert(third.inputHistory == ["fresh-after-retry question"]);
    assert(source.buildCount == 3);
    assert(attachmentSink.reports.length == 3);
    foreach (index, report; attachmentSink.reports) {
        assert(report.agentId == "main" && report.attachmentEpoch == 21);
        assert(report.operationId == third.operationId);
        assert(report.snapshotId == attachmentSink.snapshots[index].snapshotId);
        assert(report.projectionRevision == first.projectionRevision);
        assert(report.buildNanos >= 0 && report.projectedBytes > 0);
        assert(report.turnCount == 1 && report.blockCount == 2 && report.inputHistoryCount == 1);
    }
    assert(scheduler.operations.length == 3);
    assert(sink.deltas.empty);
}

@("owned view values survive retained source mutation and inactive projection stays synchronous")
@system unittest {
    auto source = new RetainedProjectionSource;
    source.current = sourceState("owned", 1);
    source.turnId = 1;
    auto body = "retained response body".dup;
    auto history = "retained history".dup;
    auto model = "retained model".dup;
    source.current.projection.blocks[1].body = cast(string)
    body;
    source.current.inputHistory[0] = cast(string) history;
    source.current.stats.model = cast(string) model;
    auto sink = new RecordingProjectionSink;
    AgentProjectionHostState host;
    host.lifecycle = AgentLifecycleState.waiting;
    auto projection = new AgentViewProjection(source, () => host, sink);
    auto snapshot = projection.build("main", 1, "ownership-op", "ownership-snapshot");
    auto sourceBlockCount = source.buildCount;
    body[0] = 'X';
    history[0] = 'X';
    model[0] = 'X';
    assert(snapshot.blocks[1].body == "retained response body");
    assert(snapshot.blocks[1].body.ptr != body.ptr);
    assert(snapshot.inputHistory == ["retained history"]);
    assert(snapshot.inputHistory[0].ptr != history.ptr);
    assert(snapshot.runtimeStatus.model == "retained model");
    assert(snapshot.runtimeStatus.model.ptr != model.ptr);

    host.lifecycle = AgentLifecycleState.running;
    host.activeRunId = "one-shot-run";
    projection.beginQuery("one-shot query");
    auto callback = projection.makeStreamCallback(100, "one-shot-model");
    StreamMessage message;
    message.content = "one-shot output";
    callback.messageUpdate(message, null, ServerStat.init);
    callback.streamMessageDone();
    projection.closeRun(false, "one-shot-run", "one-shot-terminal");
    assert(sink.deltas.empty);
    assert(source.buildCount == sourceBlockCount,
            "inactive/one-shot execution did not create history snapshots");
}

@("disabled live delivery consumes revisions and a new epoch resumes only new deltas")
@system unittest {
    auto source = new RetainedProjectionSource;
    source.current = sourceState("history", 1);
    source.turnId = 2;
    auto sink = new RecordingProjectionSink;
    AgentProjectionHostState host;
    host.lifecycle = AgentLifecycleState.running;
    host.activeRunId = "epoch-run";
    auto projection = new AgentViewProjection(source, () => host, sink);
    projection.enableLive("main", 40, WeakAddress.init);
    projection.beginQuery("before detach");
    assert(!sink.deltas.empty);
    const delivered = sink.deltas.length;
    const beforeDisable = projection.projectionRevision;
    projection.disableLive();
    projection.updateRuntimeStatus(AgentStats(10, 100, 90, 2, "hidden-model"), TuiPhase.writing);
    projection.publishNotice("hidden notice");
    assert(sink.deltas.length == delivered, "detached delivery continued synchronously");
    assert(projection.projectionRevision > beforeDisable + 1);
    auto detached = projection.build("main", 41, "detached-op", "detached-snapshot");
    assert(detached.projectionRevision == projection.projectionRevision);
    assert(detached.noticeGeneration == 1);
    assert(detached.blocks.any!(block => block.body == "hidden notice"));

    projection.enableLive("main", 41, WeakAddress.init);
    projection.updateRuntimeStatus(AgentStats(11, 100, 90, 3, "current-model"), TuiPhase.idle);
    assert(sink.deltas.length == delivered + 1);
    assert(sink.deltas[$ - 1].attachmentEpoch == 41);
    assert(sink.deltas[$ - 1].projectionRevision > beforeDisable + 1,
            "ordinary loss must not require contiguous receiver revisions");
    assert(payloadAs!UiRuntimeStatus(sink.deltas[$ - 1]).model == "current-model");
}

@("live delta ownership includes nested replacement and block arrays")
@system unittest {
    auto id = "block-id".dup;
    auto key = "result-key".dup;
    auto value = "result-value".dup;
    auto input = "query-input".dup;
    UiBlockData block;
    block.turnId = 1;
    block.id = cast(string) id;
    block.resultKeys = [cast(string) key];
    block.resultValues = [cast(string) value];
    AgentViewReplacement replacement;
    replacement.turns = [UiTurnData(1, TuiTurnState_Done, 0)];
    replacement.blocks = [block];
    replacement.inputHistory = [cast(string) input];
    AgentViewDelta source;
    source.payload = AgentViewDeltaPayload(replacement);
    auto owned = ownedViewDelta(source);
    id[0] = 'X';
    key[0] = 'X';
    value[0] = 'X';
    input[0] = 'X';
    auto retained = payloadAs!AgentViewReplacement(owned);
    assert(retained.blocks[0].id == "block-id");
    assert(retained.blocks[0].resultKeys == ["result-key"]);
    assert(retained.blocks[0].resultValues == ["result-value"]);
    assert(retained.inputHistory == ["query-input"]);
    assert(retained.blocks[0].id.ptr != id.ptr);
    assert(retained.blocks[0].resultKeys[0].ptr != key.ptr);
    assert(retained.blocks[0].resultValues[0].ptr != value.ptr);
    assert(retained.inputHistory[0].ptr != input.ptr);
}
