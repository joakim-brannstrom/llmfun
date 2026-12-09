/// Deterministic receiver, host-selection, and bounded-mailbox tests.
module llm.tui.view_receiver_tests;

import core.sync : Condition, Mutex;
import core.thread : Thread;
import core.time : Duration;
import std.conv : to;
import std.datetime : Clock, dur;

import llm.agent.protocol;
import llm.app_agent.host_view;
import llm.session : SessionId;
import llm.tui;
import llm.tui.view_receiver;
import llm.ui.types;
import llmfun_tui;
import my.actor;
import my.actor.registration : implActor;
import my.path : Path;

private final class RecordingTarget : ViewProjectionTarget {
    AgentViewSnapshot[] replacements;
    string[][] histories;
    UiTurnData[] turns;
    UiBlockData[] blocks;
    long[] removals;
    UiRuntimeStatus[] statuses;
    bool[] readiness;

    override void replaceSnapshot(AgentViewSnapshot snapshot) {
        replacements ~= snapshot;
    }

    override void replaceInputHistory(string[] history) {
        histories ~= history;
    }

    override void upsertTurn(UiTurnUpsert update) {
        turns ~= update.turn;
    }

    override void upsertBlock(UiBlockUpsert update) {
        blocks ~= update.block;
    }

    override void removeTurn(UiTurnRemove update) {
        removals ~= update.turnId;
    }

    override void updateRuntimeStatus(UiRuntimeStatus status) {
        statuses ~= status;
    }

    override void setReady(bool ready) {
        readiness ~= ready;
    }
}

private AgentViewSnapshot testSnapshot(ulong revision, bool ready = true, string runId = "run-1",
        string terminalId = null, ulong epoch = 1, string agentId = "agent-1",
        string operationId = "attachment-1") {
    AgentViewSnapshot snapshot;
    snapshot.agentId = agentId;
    snapshot.attachmentEpoch = epoch;
    snapshot.operationId = operationId;
    snapshot.snapshotId = "snapshot-" ~ revision.to!string;
    snapshot.projectionRevision = revision;
    snapshot.turns = [UiTurnData(revision, TuiTurnState_Done, 1)];
    snapshot.inputHistory = ["query"];
    snapshot.sessionId = "session-1";
    snapshot.threadResetGeneration = revision + 10;
    snapshot.pipelineResetGeneration = revision + 20;
    snapshot.runtimeStatus.model = "test-model";
    snapshot.currentRunId = runId;
    snapshot.currentTerminalId = terminalId;
    snapshot.ready = ready;
    return snapshot;
}

private SelectView testSelection(ulong epoch = 1, string agentId = "agent-1",
        string operationId = "selection-1") {
    return SelectView("select-request", operationId, agentId, epoch);
}

private AgentViewDelta turnDelta(ulong revision, string runId = "run-1",
        string terminalId = null, ulong epoch = 1, string agentId = "agent-1") {
    AgentViewDelta delta;
    delta.agentId = agentId;
    delta.attachmentEpoch = epoch;
    delta.projectionRevision = revision;
    delta.runId = runId;
    delta.terminalId = terminalId;
    delta.payload = AgentViewDeltaPayload(UiTurnUpsert(UiTurnData(revision,
            TuiTurnState_Running, 0)));
    return delta;
}

private LifecycleControl lifecycle(LifecycleControlKind kind, ulong revision, string operationId, string runId = "run-1",
        string terminalId = "terminal-1", ulong epoch = 1,
        string agentId = "agent-1", string displayId = null) {
    LifecycleControl control;
    control.agentId = agentId;
    control.attachmentEpoch = epoch;
    control.operationId = operationId;
    control.runId = runId;
    control.terminalId = terminalId;
    control.displayId = displayId;
    control.projectionRevision = revision;
    control.kind = kind;
    return control;
}

private void selectReceiver(ViewReceiver receiver, ulong epoch = 1,
        string agentId = "agent-1", string operationId = "selection-1") {
    auto selected = receiver.selectView(testSelection(epoch, agentId, operationId));
    assert(selected.kind == CommandResultKind.succeeded, selected.error);
}

@("selected snapshots are idempotent and live revisions may have gaps")
unittest {
    auto target = new RecordingTarget;
    auto receiver = new ViewReceiver(target);

    auto unselected = receiver.applySnapshot(testSnapshot(1));
    assert(!unselected.accepted);
    assert(target.replacements.length == 0);
    selectReceiver(receiver);
    assert(receiver.applySnapshot(testSnapshot(1)).accepted);
    assert(target.replacements.length == 1);
    assert(receiver.status.inputEnabled);

    auto live = turnDelta(5);
    assert(receiver.applyDelta(live) == ViewDeltaDisposition.applied);
    assert(receiver.status.projectionRevision == 5);
    assert(receiver.applyDelta(turnDelta(4)) == ViewDeltaDisposition.ignored);
    assert(target.turns.length == 1);

    auto stale = testSnapshot(4);
    stale.snapshotId = "stale-after-live";
    assert(!receiver.applySnapshot(stale).accepted);
    assert(target.replacements.length == 1);
    assert(target.turns[0].id == 5);

    auto sameRevision = testSnapshot(5);
    sameRevision.snapshotId = "same-revision-retry";
    assert(receiver.applySnapshot(sameRevision).accepted);
    assert(receiver.status.snapshotId == "same-revision-retry");
    assert(target.replacements.length == 1);
    assert(receiver.applySnapshot(sameRevision).accepted);
    assert(target.replacements.length == 1);

    auto newer = testSnapshot(8);
    assert(receiver.applySnapshot(newer).accepted);
    assert(target.replacements.length == 2);
    assert(receiver.status.projectionRevision == 8);
    auto supersededRetry = testSnapshot(9);
    supersededRetry.operationId = "superseded-attachment";
    assert(!receiver.applySnapshot(supersededRetry).accepted);
    assert(receiver.status.projectionRevision == 8);
    assert(target.replacements.length == 2);
}

@("composer history is reseeded only when the session changes")
unittest {
    auto target = new RecordingTarget;
    auto receiver = new ViewReceiver(target);
    selectReceiver(receiver);

    auto first = testSnapshot(1);
    first.sessionId = "session-a";
    first.inputHistory = ["first query"];
    assert(receiver.applySnapshot(first).accepted);
    assert(target.histories.length == 1);
    assert(target.histories[0] == ["first query"]);

    // Compression, /clear and pipeline brackets replace the whole projection
    // with a chat-derived history. Same session: the composer history (which
    // holds locally typed slash commands) must survive.
    AgentViewReplacement replacement;
    replacement.turns = [UiTurnData(2, TuiTurnState_Done, 1)];
    replacement.inputHistory = ["first query", "second query"];
    replacement.sessionId = "session-a";
    replacement.threadResetGeneration = 3;
    replacement.ready = true;
    AgentViewDelta delta;
    delta.agentId = "agent-1";
    delta.attachmentEpoch = 1;
    delta.projectionRevision = 2;
    delta.runId = "run-1";
    delta.payload = AgentViewDeltaPayload(replacement);
    assert(receiver.applyDelta(delta) == ViewDeltaDisposition.applied);
    assert(target.histories.length == 1, "a same-session replacement keeps the local history");

    // A session assignment re-seeds the recalled history from the target
    // session's chat.
    replacement.sessionId = "session-b";
    replacement.inputHistory = ["other session query"];
    replacement.threadResetGeneration = 4;
    delta.projectionRevision = 3;
    delta.payload = AgentViewDeltaPayload(replacement);
    assert(receiver.applyDelta(delta) == ViewDeltaDisposition.applied);
    assert(target.histories.length == 2);
    assert(target.histories[$ - 1] == ["other session query"]);
}

@("detach and reselection immediately invalidate queued content")
unittest {
    auto target = new RecordingTarget;
    auto receiver = new ViewReceiver(target);
    selectReceiver(receiver);
    receiver.applySnapshot(testSnapshot(1));
    auto oldFinal = lifecycle(LifecycleControlKind.turnFinal, 2, "old-final");
    assert(receiver.applyLifecycle(oldFinal).accepted);
    selectReceiver(receiver, 0, null, "detach-operation");
    assert(!receiver.status.selected);
    assert(!receiver.status.inputEnabled);
    assert(receiver.applyDelta(turnDelta(2)) == ViewDeltaDisposition.ignored);
    assert(!receiver.applySnapshot(testSnapshot(2)).accepted);
    assert(!receiver.applyLifecycle(oldFinal).accepted);
    assert(target.turns.length == 0);

    selectReceiver(receiver, 2, "agent-1", "selection-2");
    auto replacement = testSnapshot(2, true, "run-1", null, 2);
    assert(receiver.applySnapshot(replacement).accepted);
    assert(receiver.applyDelta(turnDelta(1, "run-1", null, 1)) == ViewDeltaDisposition.ignored);
    assert(receiver.status.attachmentEpoch == 2);
    assert(target.replacements.length == 2);
}

@("final and ready controls are idempotent and delayed old ready stays gated")
unittest {
    auto target = new RecordingTarget;
    auto receiver = new ViewReceiver(target);
    selectReceiver(receiver);
    receiver.applySnapshot(testSnapshot(1, false));
    receiver.applyDelta(turnDelta(2));

    auto finalControl = lifecycle(LifecycleControlKind.turnFinal, 3, "final-operation");
    assert(receiver.applyLifecycle(finalControl).accepted);
    assert(receiver.status.currentTerminalId == "terminal-1");
    assert(receiver.status.recoveryRequired);
    assert(!receiver.status.inputEnabled);
    const readyCalls = target.readiness.length;
    assert(receiver.applyLifecycle(finalControl).accepted);
    assert(target.readiness.length == readyCalls);

    auto readyControl = lifecycle(LifecycleControlKind.ready, 3, "ready-operation");
    assert(receiver.applyLifecycle(readyControl).accepted);
    assert(receiver.status.inputEnabled);
    assert(!receiver.status.recoveryRequired);
    assert(receiver.applyLifecycle(readyControl).accepted);
    assert(target.readiness.length == readyCalls + 1);

    receiver.applyDelta(turnDelta(4, "run-2"));
    assert(!receiver.status.inputEnabled);
    auto oldReady = lifecycle(LifecycleControlKind.ready, 3, "ready-operation",
            "run-1", "terminal-1");
    assert(!receiver.applyLifecycle(oldReady).accepted);
    assert(!receiver.status.ready);
    assert(receiver.status.currentRunId == "run-2");
}

@("a complete current ready snapshot wins final races and repairs lost ready")
unittest {
    auto target = new RecordingTarget;
    auto receiver = new ViewReceiver(target);
    selectReceiver(receiver);
    receiver.applySnapshot(testSnapshot(1, false));
    receiver.applyDelta(turnDelta(2));
    receiver.applyLifecycle(lifecycle(LifecycleControlKind.turnFinal, 3, "final-operation"));
    assert(receiver.status.recoveryRequired);

    auto recovered = testSnapshot(4, true, "run-1", "terminal-1");
    recovered.snapshotId = "recovery-snapshot";
    assert(receiver.applySnapshot(recovered).accepted);
    assert(receiver.status.inputEnabled);
    assert(!receiver.status.recoveryRequired);
    const replacements = target.replacements.length;

    auto oldFinal = lifecycle(LifecycleControlKind.turnFinal, 3, "older-final");
    assert(!receiver.applyLifecycle(oldFinal).accepted);
    assert(receiver.status.inputEnabled);
    assert(target.replacements.length == replacements);

    auto newerRun = testSnapshot(6, false, "run-2", null);
    assert(receiver.applySnapshot(newerRun).accepted);
    auto oldReady = lifecycle(LifecycleControlKind.ready, 4, "older-ready", "run-1", "terminal-1");
    assert(!receiver.applyLifecycle(oldReady).accepted);
    assert(!receiver.status.inputEnabled);
}

@("pipeline controls retain only the selected display grant")
unittest {
    auto target = new RecordingTarget;
    auto receiver = new ViewReceiver(target);
    selectReceiver(receiver);
    receiver.applySnapshot(testSnapshot(1));

    auto started = lifecycle(LifecycleControlKind.pipelineStarted, 2,
            "pipeline-start", null, null, 1, "agent-1", "display-1");
    assert(receiver.applyLifecycle(started).accepted);
    assert(receiver.status.displayId == "display-1");
    assert(!receiver.status.inputEnabled);
    assert(receiver.applyLifecycle(started).accepted);

    auto wrongClose = lifecycle(LifecycleControlKind.pipelineClosed, 3,
            "wrong-close", null, null, 1, "agent-1", "display-2");
    assert(!receiver.applyLifecycle(wrongClose).accepted);
    assert(receiver.status.displayId == "display-1");
    auto closed = lifecycle(LifecycleControlKind.pipelineClosed, 3,
            "pipeline-close", null, null, 1, "agent-1", "display-1");
    assert(receiver.applyLifecycle(closed).accepted);
    assert(receiver.status.displayId.length == 0);
    assert(receiver.applyLifecycle(closed).accepted);
}

private final class ControlledScheduler : ViewAckScheduler {
    static struct Call {
        string operationId, snapshotId;
        Duration delay;
    }

    Call[] calls;
    string[] cancellations;

    override void schedule(string operationId, string snapshotId, Duration delay) {
        calls ~= Call(operationId.idup, snapshotId.idup, delay);
    }

    override void cancel(string operationId) {
        cancellations ~= operationId.idup;
    }
}

private class TestTuiActor : TUICommands {
    ViewReceiver receiver;
    WeakAddress acknowledgmentDestination;
    RecordingTarget target;
    bool rejectSelections;
    size_t selectionCount;

    this(RecordingTarget target) {
        this.target = target;
        receiver = new ViewReceiver(target);
    }

    override CommandResult selectView(SelectView selection, WeakAddress acknowledgments) {
        ++selectionCount;
        if (rejectSelections)
            return CommandResult(selection.requestId,
                    CommandResultKind.rejected, "injected selection rejection");
        auto result = receiver.selectView(selection);
        if (result.kind == CommandResultKind.succeeded)
            acknowledgmentDestination = selection.agentId.length == 0
                ? WeakAddress.init : acknowledgments;
        return result;
    }

    override void snapshotOffer(AgentViewSnapshot snapshot) {
        auto ack = receiver.applySnapshot(snapshot);
        if (!acknowledgmentDestination.empty)
            Channel!ViewAcknowledgments(acknowledgmentDestination, null).snapshotAck(ack);
    }

    override SnapshotAck snapshotOfferRequest(AgentViewSnapshot snapshot) {
        return receiver.applySnapshot(snapshot);
    }

    override void lifecycleControl(LifecycleControl control) {
        auto ack = receiver.applyLifecycle(control);
        if (!acknowledgmentDestination.empty)
            Channel!ViewAcknowledgments(acknowledgmentDestination, null).readyAck(ack);
    }

    override ReadyAck lifecycleControlRequest(LifecycleControl control) {
        return receiver.applyLifecycle(control);
    }

    override void viewDelta(AgentViewDelta delta) {
        receiver.applyDelta(delta);
    }

    override void uiMsg(UiRuntimeStatus m) {
    }

    override void uiMsg(UiSessionList m) {
    }

    override void uiMsg(UiLogFile m) {
    }

    override void uiMsg(UiDropReport m) {
    }

    override void uiAgentBusy() {
    }

    override void uiAgentReady() {
    }

    override void uiTerminate() {
    }

    override void uiMsg(UiBlockUpsert m) {
    }

}

private final class RecordingAgent : ViewAcknowledgments {
    void delegate(SnapshotAck) onSnapshot;
    SnapshotAck[] snapshots;
    ReadyAck[] readies;

    override void snapshotAck(SnapshotAck ack) {
        snapshots ~= ack;
        if (onSnapshot !is null)
            onSnapshot(ack);
    }

    override void readyAck(ReadyAck ack) {
        readies ~= ack;
    }
}

private final class HostDriver {
    HostView view;

    void commandResult(CommandResult result) {
        view.commandResult(result);
    }

    void attachmentUnavailable(AttachmentUnavailable outcome) {
        view.attachmentUnavailable(outcome);
    }
}

private final class HostHarness {
    ActorShell tuiShell;
    ActorShell agentShell;
    ActorShell hostShell;
    RecordingTarget target;
    TestTuiActor tui;
    RecordingAgent agent;
    HostDriver driver;
    ControlledScheduler scheduler;
    HostView host;
    AttachView[] attachments;
    DetachView[] detachments;
    AttachmentUnavailable[] unavailable;
    string[] events;

    this() {
        tuiShell = ActorShell(makeAddress());
        agentShell = ActorShell(makeAddress());
        hostShell = ActorShell(makeAddress());
        target = new RecordingTarget;
        tui = new TestTuiActor(target);
        agent = new RecordingAgent;
        driver = new HostDriver;
        implActor(tui, &tuiShell);
        implActor(agent, &agentShell);
        implActor(driver, &hostShell);
        scheduler = new ControlledScheduler;
        auto tuiAddress = TypedAddress!TestTuiActor(tuiShell.address.lock);
        host = new HostView(Channel!TUICommands(tuiAddress, &hostShell), (AttachView command) {
            attachments ~= command;
            events ~= "attach";
            auto snapshot = testSnapshot(1, true, null, null, command.attachmentEpoch,
                command.agentId, "attachment-" ~ attachments.length.to!string);
            dynSend(tuiShell.address, "snapshotOffer", snapshot);
        }, (DetachView command) { detachments ~= command; events ~= "detach"; },
                scheduler, (AttachmentUnavailable outcome) {
            unavailable ~= outcome;
        });
        driver.view = host;
        agent.onSnapshot = (SnapshotAck ack) {
            events ~= "snapshot-ack";
            if (ack.accepted && attachments.length != 0)
                dynSend(hostShell.address, "commandResult",
                        CommandResult(attachments[$ - 1].requestId, CommandResultKind.succeeded));
        };
    }

    void pump(size_t rounds = 20) {
        foreach (_; 0 .. rounds) {
            tuiShell.process(Clock.currTime);
            agentShell.process(Clock.currTime);
            hostShell.process(Clock.currTime);
        }
    }
}

@("host selects before attach and recovers from exhausted selection replies")
unittest {
    auto harness = new HostHarness;
    assert(harness.tui.selectionCount == 0);
    harness.pump(2);
    assert(harness.tui.selectionCount == 0);

    harness.tui.rejectSelections = true;
    harness.host.attach("agent-1", harness.agentShell.address);
    assert(harness.attachments.length == 0);
    harness.pump();
    assert(harness.tui.selectionCount == RequiredAckAttempts);
    assert(harness.attachments.length == 0);
    assert(harness.unavailable.length == 1);
    assert(!harness.host.inputEnabled);

    harness.tui.rejectSelections = false;
    harness.host.recover();
    harness.pump();
    assert(harness.attachments.length == 1);
    assert(harness.agent.snapshots.length == 1);
    assert(harness.events == ["attach", "snapshot-ack"]);
    assert(harness.host.inputEnabled);
    assert(harness.host.status.attachmentEpoch == 2);
}

@("superseded and detached pending selections cannot attach an old view")
unittest {
    auto harness = new HostHarness;
    harness.host.attach("agent-1", harness.agentShell.address);
    harness.tuiShell.process(Clock.currTime);
    const staleTimeout = harness.host.timeoutFor("select-operation-1", null);
    harness.host.attach("agent-2", harness.agentShell.address);
    harness.host.expire(staleTimeout);
    harness.pump();
    assert(harness.attachments.length == 1);
    assert(harness.attachments[0].agentId == "agent-2");
    assert(harness.host.inputEnabled);
    assert(harness.scheduler.cancellations == [
        "select-operation-1", "select-operation-2"
    ]);

    harness.host.attach("agent-3", harness.agentShell.address);
    harness.tuiShell.process(Clock.currTime);
    harness.host.detach();
    harness.pump();
    assert(harness.attachments.length == 1);
    assert(!harness.host.status.selected);
    assert(!harness.host.inputEnabled);
    assert(harness.scheduler.cancellations == [
        "select-operation-1", "select-operation-2", "select-operation-3",
        "select-operation-4"
    ]);
}

@("completed supersession detaches its predecessor but same-agent recovery does not")
unittest {
    auto harness = new HostHarness;
    harness.host.attach("agent-A", harness.agentShell.address);
    harness.pump();
    assert(harness.host.inputEnabled);
    const predecessorEpoch = harness.host.status.attachmentEpoch;

    harness.host.attach("agent-B", harness.agentShell.address);
    harness.pump();
    assert(harness.detachments.length == 1);
    assert(harness.detachments[0].agentId == "agent-A");
    assert(harness.detachments[0].attachmentEpoch == predecessorEpoch);
    assert(harness.events == [
        "attach", "snapshot-ack", "detach", "attach", "snapshot-ack"
    ]);
    assert(harness.attachments.length == 2);
    assert(harness.attachments[1].agentId == "agent-B");
    assert(harness.host.status.agentId == "agent-B");
    assert(harness.host.status.attachmentEpoch == 2);
    assert(harness.host.inputEnabled);

    const projectedTurns = harness.target.turns.length;
    assert(harness.tui.receiver.applyDelta(turnDelta(9, "run-A", null,
            predecessorEpoch, "agent-A")) == ViewDeltaDisposition.ignored);
    assert(!harness.tui.receiver.applyLifecycle(lifecycle(LifecycleControlKind.turnFinal, 10,
            "old-A-final", "run-A", "terminal-A", predecessorEpoch, "agent-A")).accepted);
    assert(harness.target.turns.length == projectedTurns);

    harness.host.recover();
    harness.pump();
    assert(harness.detachments.length == 1);
    assert(harness.attachments.length == 3);
    assert(harness.host.status.agentId == "agent-B");
    assert(harness.host.status.attachmentEpoch == 3);
    assert(harness.host.inputEnabled);
}

@("external attachment outcomes do not loop through the host unavailable sink")
unittest {
    auto harness = new HostHarness;
    harness.host.attach("agent-A", harness.agentShell.address);
    harness.tuiShell.process(Clock.currTime);
    harness.hostShell.process(Clock.currTime);
    assert(harness.host.status.selected && !harness.host.status.snapshotAccepted);
    AttachmentUnavailable outcome;
    outcome.agentId = "agent-A";
    outcome.attachmentEpoch = harness.host.status.attachmentEpoch;
    outcome.snapshotId = "pending-recovery-snapshot";
    outcome.error = "snapshot rejected during handoff";
    harness.host.attachmentUnavailable(outcome);
    assert(harness.host.status.recoveryRequired);
    assert(harness.unavailable.length == 0);
    assert(harness.host.unavailable.error == "snapshot rejected during handoff");
    harness.pump();
    assert(harness.unavailable.length == 0);

    harness = new HostHarness;
    harness.host.attach("agent-A", harness.agentShell.address);
    harness.pump();
    assert(harness.host.inputEnabled);
    const before = harness.unavailable.length;
    outcome.agentId = harness.host.status.agentId;
    outcome.attachmentEpoch = harness.host.status.attachmentEpoch;
    outcome.error = "snapshot rejected after unlock";
    harness.host.attachmentUnavailable(outcome);
    assert(harness.host.status.recoveryRequired && !harness.host.inputEnabled);
    assert(harness.unavailable.length == before);
    harness.pump();
    assert(harness.unavailable.length == before);
    assert(harness.host.unavailable.error == "snapshot rejected after unlock");
}

private final class TestLatch {
    private {
        Mutex mutex;
        Condition condition;
        bool fired;
    }

    this() {
        mutex = new Mutex;
        condition = new Condition(mutex);
    }

    void fire() {
        mutex.lock();
        fired = true;
        mutex.unlock();
        condition.notify();
    }

    bool await(Duration timeout) {
        mutex.lock();
        const result = fired || condition.wait(timeout);
        mutex.unlock();
        return result;
    }
}

private final class TestCounter {
    private Mutex mutex;
    private size_t count;

    this() {
        mutex = new Mutex;
    }

    void increment() {
        mutex.lock();
        ++count;
        mutex.unlock();
    }

    size_t value() {
        mutex.lock();
        const result = count;
        mutex.unlock();
        return result;
    }
}

private final class TestGate {
    private Mutex mutex;
    private Condition condition;
    private bool entered;
    private bool released;

    this() {
        mutex = new Mutex;
        condition = new Condition(mutex);
    }

    void block() {
        mutex.lock();
        entered = true;
        condition.notify();
        while (!released)
            condition.wait();
        mutex.unlock();
    }

    bool awaitEntry(Duration timeout) {
        mutex.lock();
        const result = entered || condition.wait(timeout);
        mutex.unlock();
        return result;
    }

    void release() {
        mutex.lock();
        released = true;
        mutex.unlock();
        condition.notifyAll();
    }
}

private final class GatedTuiActor : TestTuiActor {
    TestGate gate;
    TestCounter processed;
    bool gateNextDelta = true;

    this(RecordingTarget target, TestGate gate, TestCounter processed) {
        super(target);
        this.gate = gate;
        this.processed = processed;
        receiver.selectView(testSelection());
        receiver.applySnapshot(testSnapshot(1));
        receiver.applyLifecycle(lifecycle(LifecycleControlKind.turnFinal, 2, "final-operation"));
        assert(receiver.status.recoveryRequired);
    }

    override void viewDelta(AgentViewDelta delta) {
        processed.increment();
        if (gateNextDelta) {
            gateNextDelta = false;
            gate.block();
        }
        super.viewDelta(delta);
    }
}

private final class FloodProducer {
    WeakAddress destination;
    TestLatch completed;

    this(WeakAddress destination, TestLatch completed) {
        this.destination = destination;
        this.completed = completed;
    }

    void flood(AgentViewDelta delta, size_t count) {
        auto channel = Channel!TUICommands(destination, null);
        foreach (_; 0 .. count)
            channel.viewDelta(delta);
        completed.fire();
    }
}

@("bounded receiver drops ordinary bursts and a fresh snapshot restores readiness")
unittest {
    import std.parallelism : TaskPool;

    auto pool = new TaskPool(2);
    auto sys = makeSystem(pool);
    scope (exit) {
        sys.shutdown();
        pool.finish(true);
    }
    auto target = new RecordingTarget;
    auto gate = new TestGate;
    auto processed = new TestCounter;
    auto completed = new TestLatch;
    auto receiverAddress = sys.spawnBounded!GatedTuiActor(1000, target, gate, processed);
    auto producer = sys.spawn!FloodProducer(receiverAddress.weakRef, completed);
    Channel!TUICommands(receiverAddress, null).viewDelta(turnDelta(2));
    assert(gate.awaitEntry(5.dur!"seconds"));

    Channel!FloodProducer(producer, null).flood(turnDelta(2), cast(size_t) 1005);
    assert(completed.await(5.dur!"seconds"));
    gate.release();

    auto hostShell = ActorShell(makeAddress());
    auto channel = Channel!GatedTuiActor(receiverAddress, &hostShell);
    SnapshotAck snapshotAck;
    channel.snapshotOfferRequest(testSnapshot(3, true, "run-1", "terminal-1"))
        .then((SnapshotAck ack) { snapshotAck = ack; });
    const deadline = Clock.currTime + 5.dur!"seconds";
    while (snapshotAck.snapshotId.length == 0 && Clock.currTime < deadline) {
        hostShell.process(Clock.currTime);
        Thread.yield();
    }
    assert(snapshotAck.accepted, snapshotAck.error);

    assert(processed.value == 1001);
    assert(target.replacements.length == 2);
    assert(target.replacements[$ - 1].projectionRevision == 3);
    assert(target.replacements[$ - 1].ready);
}
