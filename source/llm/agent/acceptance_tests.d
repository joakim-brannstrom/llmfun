/// Cross-stage release-gate fixtures for terminal, projection and session invariants.
module llm.agent.acceptance_tests;

version (unittest) {
    import core.thread : Thread;
    import std.algorithm : canFind;
    import std.conv : text;
    import std.datetime : Clock, dur;
    import std.file : readText, write;
    import std.json : parseJSON;
    import std.parallelism : TaskPool;
    import std.path : buildPath;

    import llm.agent.actor_test_support;
    import llm.agent.protocol;
    import llm.agent.run_finalizer : RunFinalizer, RunTerminalTracker, TerminalReceptionKind;
    import llm.agent.session_controller : AgentSessionController;
    import llm.agent.session_port : AgentSessionDescriptor, SessionMetaSnapshot;
    import llm.app_agent.actor_session_host;
    import llm.app_agent.session_port_adapter : SessionPortAdapter;
    import llm.session.store : SessionStore;
    import llm.session.types : SessionId;
    import my.path : Path;
    import llm.test_util : testArea;
    import llm.tui : TUICommands;
    import llm.tui.view_receiver : ViewDeltaDisposition, ViewReceiver;
    import llm.ui.types : UiPipelineClear;
    import llm.types : ProcessResult;
    import my.actor;
    import my.actor.channel : Channel;
}

ReadyAck requestAcceptanceLifecycle(A)(A address, LifecycleControl control) {
    auto hostShell = ActorShell(makeAddress());
    auto channel = Channel!TUICommands(address, &hostShell);
    ReadyAck ack;
    channel.lifecycleControlRequest(control).then((ReadyAck result) {
        ack = result;
    });
    const deadline = Clock.currTime + 5.dur!"seconds";
    while (ack.operationId.length == 0 && Clock.currTime < deadline) {
        hostShell.process(Clock.currTime);
        Thread.yield();
    }
    assert(ack.operationId.length != 0, "lifecycle request timed out");
    return ack;
}

version (unittest) {
    final class DeferredSwitchRequests : ActorSessionRequestPort {
        AssignSession[] assigned;

        override void send(AssignSession request) {
            assigned ~= request;
        }
    }

    final class DeferredSwitchFinalizationPort : RecordingFinalizationPort {
        SessionPortAdapter port;
        bool failCommit;

        override PersistenceOutcome commitClosedRun() {
            ++commitCalls;
            trace ~= "commit";
            if (failCommit)
                return PersistenceOutcome(PersistenceKind.error,
                        "injected deferred-switch commit failure", true);
            auto saved = port.save(session.descriptor, session, parseJSON(`{"messages":[]}`));
            if (saved.error.length)
                return PersistenceOutcome(PersistenceKind.error, saved.error, true);
            session = saved.meta;
            return PersistenceOutcome(saved.changed ? PersistenceKind.success
                    : PersistenceKind.noOp, null, !saved.changed);
        }
    }
}

SnapshotAck requestAcceptanceSnapshot(A)(A address, AgentViewSnapshot snapshot) {
    auto hostShell = ActorShell(makeAddress());
    auto channel = Channel!TUICommands(address, &hostShell);
    SnapshotAck ack;
    channel.snapshotOfferRequest(snapshot).then((SnapshotAck result) {
        ack = result;
    });
    const deadline = Clock.currTime + 5.dur!"seconds";
    while (ack.snapshotId.length == 0 && Clock.currTime < deadline) {
        hostShell.process(Clock.currTime);
        Thread.yield();
    }
    assert(ack.snapshotId.length != 0, "snapshot request timed out");
    return ack;
}

@(
        "one accepted run keeps execution save and final-view failures independent and closes exactly once")
unittest {
    DeterministicIdGenerator ids;
    const runId = ids.nextRun();
    auto finalizer = new RunFinalizer;
    assert(finalizer.begin(runId));
    auto port = new RecordingFinalizationPort;
    port.throwOnCommit = true;
    port.throwOnClose = true;
    port.throwOnStatsPublication = true;
    port.stats.model = "stable-model";

    TurnTerminal request;
    request.runId = runId;
    request.execution.kind = ExecutionKind.processResult;
    request.execution.result.status = ProcessResult.Status.unknownFailure;
    request.resumeAllowed = true;
    auto result = finalizer.finish(request, port);

    assert(!finalizer.active(), "terminal publication left the run eligible for continuation");
    assert(result.hostPublished, result.hostError);
    assert(result.statsError.canFind("stats publication"));
    assert(result.terminal.runId == runId);
    assert(result.terminal.terminalId == ids.nextTerminal(runId));
    assert(result.terminal.execution.kind == ExecutionKind.processResult);
    assert(result.terminal.execution.result.status == ProcessResult.Status.unknownFailure);
    assert(result.terminal.persistence.kind == PersistenceKind.error);
    assert(result.terminal.persistence.dirty);
    assert(result.terminal.persistence.error.canFind("injected commit failure"));
    assert(result.terminal.presentation.kind == PresentationKind.recoveryRequired);
    assert(result.terminal.presentation.error.canFind("injected final-view failure"));
    assert(result.terminal.resumeAllowed,
            "a stable returned result remains resumable despite independent finalization failures");
    assert(!result.deferredSwitchAllowed);
    assert(port.terminals.length == 1);
    assert(port.trace == [
        "commit", "view", "stats", "publish-stats", "terminal"
    ]);

    auto tracker = new RunTerminalTracker;
    tracker.expect(runId);
    auto first = tracker.receive(result.terminal);
    assert(first.kind == TerminalReceptionKind.accepted && first.releaseWaiter
            && first.applySideEffects);
    auto duplicate = tracker.receive(result.terminal);
    assert(duplicate.kind == TerminalReceptionKind.duplicate && duplicate.acknowledged
            && !duplicate.releaseWaiter && !duplicate.applySideEffects);

    auto repeated = finalizer.finish(request, port);
    assert(repeated.terminal.terminalId == result.terminal.terminalId);
    assert(port.terminals.length == 1 && port.commitCalls == 1 && port.closeCalls == 1 && port.statsPublicationCalls == 1,
            "a duplicate close repeated persistence, presentation or waiter side effects");
}

@("deferred session switch uses real persistence and final/ready settlement with explicit recovery")
unittest {
    auto area = testArea("acceptance_real_deferred_switch");
    scope (exit)
        area.cleanup();
    auto store = new SessionStore(area.Path);
    auto sessionPort = new SessionPortAdapter(area.Path);
    auto current = store.create();
    auto target = store.create();
    auto currentDescriptor = AgentSessionDescriptor(current.id.get,
            store.filePathFor(current.id).toString);
    auto loaded = sessionPort.load(currentDescriptor);
    assert(loaded.ok(), loaded.error);

    auto requests = new DeferredSwitchRequests;
    string[] notices;
    bool running = true;
    ActorSessionHostCallbacks callbacks;
    callbacks.executionActive = () => running;
    callbacks.notice = (string notice) { notices ~= notice; };
    callbacks.persistSelected = (string id) => null;
    auto host = new ActorSessionHost(requests, store, callbacks);
    host.initialize(loaded.meta, AgentLifecycleState.running);
    assert(host.select(target.id));
    assert(host.pendingSelection().sessionId == target.id.get);

    auto finalizationPort = new DeferredSwitchFinalizationPort;
    finalizationPort.port = sessionPort;
    finalizationPort.session = loaded.meta;
    finalizationPort.failCommit = true;
    auto finalizer = new RunFinalizer;
    const firstRun = "deferred-switch-run";
    assert(finalizer.begin(firstRun));
    TurnTerminal request;
    request.runId = firstRun;
    request.execution.kind = ExecutionKind.stopped;
    request.resumeAllowed = true;
    auto failed = finalizer.finish(request, finalizationPort);
    assert(failed.terminal.resumeAllowed);
    assert(!failed.deferredSwitchAllowed);
    host.turnTerminal(failed.terminal);
    assert(host.sessionSwitchFinalized(SessionSwitchFinalization(failed.terminal.runId,
            failed.terminal.terminalId, true)));
    running = false;
    host.pump();
    assert(requests.assigned.length == 0, "failed terminal/READY never assigns the queued target");
    assert(host.selectionError().canFind("valid committed view"));
    assert(host.currentSnapshot().descriptor.sessionId == current.id.get);
    assert(notices.canFind(host.selectionError()));

    assert(finalizer.begin("deferred-switch-retry"));
    finalizationPort.failCommit = false;
    request.runId = "deferred-switch-retry";
    auto recovered = finalizer.finish(request, finalizationPort);
    assert(recovered.terminal.persistence.kind == PersistenceKind.success);
    assert(recovered.terminal.session.descriptor.sessionId == current.id.get);
    assert(recovered.deferredSwitchAllowed);
    host.turnTerminal(recovered.terminal);
    assert(host.sessionSwitchFinalized(SessionSwitchFinalization(recovered.terminal.runId,
            recovered.terminal.terminalId, true)));
    host.pump();
    assert(requests.assigned.length == 0,
            "terminal/READY closed persistence but explicit recovery is still required");
    assert(host.currentSnapshot().descriptor.sessionId == current.id.get);
    assert(host.select(target.id));
    assert(requests.assigned.length == 1);
    assert(requests.assigned[0].descriptor.sessionId == target.id.get);
    assert(!requests.assigned[0].descriptor.writeBlocked);
    auto targetDescriptor = AgentSessionDescriptor(target.id.get,
            store.filePathFor(target.id).toString);
    auto targetLoaded = sessionPort.load(targetDescriptor);
    assert(targetLoaded.ok(), targetLoaded.error);
    ActiveSessionChanged activated;
    activated.operationId = requests.assigned[0].requestId;
    activated.oldActiveId = current.id.get;
    activated.newActiveId = target.id.get;
    activated.result = CommandResult(requests.assigned[0].requestId, CommandResultKind.succeeded);
    activated.session = targetLoaded.meta;
    assert(host.activeSessionChanged(activated));
    assert(host.currentSnapshot().descriptor.sessionId == target.id.get);
    assert(!host.selectionPending());
    assert(!host.activeSessionChanged(activated));
    assert(requests.assigned.length == 1, "a duplicate ack resent assignment");
}

@("snapshot races duplicate finals and bounded mailbox loss recover without contiguous revisions")
@system unittest {
    auto pool = new TaskPool(3);
    auto sys = makeSystem(pool);
    scope (exit) {
        sys.shutdown();
        pool.finish(true);
    }
    auto deltaGate = new ControlledLatch;
    scope (exit)
        deltaGate.release();
    auto receiverAddress = sys.spawnBounded!AcceptanceViewActor(1000, deltaGate);
    auto receiver = Channel!TUICommands(receiverAddress, null);
    receiver.viewDelta(acceptanceDelta(4, "run-current"));
    assert(deltaGate.awaitEntries(1), "the controlled first delta was not entered");

    auto floodSent = new ControlledLatch;
    auto senderAddress = sys.spawn!AcceptanceFloodActor(receiverAddress.weakRef, floodSent);
    dynSend(senderAddress, "flood");
    assert(floodSent.awaitFire(), "the real actor-worker producer blocked on a full mailbox");
    assert(deltaGate.count() == 1, "the gated receiver advanced before its release");
    deltaGate.release();
    assert(deltaGate.awaitEntries(1001), "the accepted bounded prefix did not drain");

    auto finalAck = requestAcceptanceLifecycle(receiverAddress, acceptanceLifecycle(
            LifecycleControlKind.turnFinal, 5, "current-final", "run-current", "terminal-current"));
    assert(finalAck.accepted, finalAck.error);
    auto duplicateAck = requestAcceptanceLifecycle(receiverAddress,
            acceptanceLifecycle(LifecycleControlKind.turnFinal, 5,
                "current-final", "run-current", "terminal-current"));
    assert(duplicateAck.accepted, duplicateAck.error);

    auto recoveryAck = requestAcceptanceSnapshot(receiverAddress,
            acceptanceSnapshot(9, true, "run-current", "terminal-current"));
    assert(recoveryAck.accepted, recoveryAck.error);
    auto staleFinalAck = requestAcceptanceLifecycle(receiverAddress,
            acceptanceLifecycle(LifecycleControlKind.turnFinal, 6, "old-final",
                "run-old", "terminal-old"));
    assert(!staleFinalAck.accepted, "an older final overwrote the recovered current run");
    assert(deltaGate.count() == 1001, text("processed deltas: ", deltaGate.count(),
            "the bounded mailbox did not drop exactly the excess ordinary deltas"));
}

@(
        "corrupt history recovery preserves original bytes and commits only to a distinct fresh descriptor")
unittest {
    auto area = testArea("acceptance_corrupt_one_shot_session");
    scope (exit)
        area.cleanup();
    const originalBytes = "{ definitely corrupt";
    const originalPath = buildPath(area, "corrupt.json");
    write(originalPath, originalBytes);
    auto port = new ProbeSessionPort;
    port.remainingLoadFailures = 1;
    port.freshDescriptor = AgentSessionDescriptor("fresh-session", buildPath(area, "fresh.json"));
    auto sessions = new AgentSessionController(port);
    const original = AgentSessionDescriptor("corrupt-session", originalPath);

    assert(!sessions.stage(original).ok());
    sessions.block(original, "corrupt active history");
    assert(sessions.sessionBlocked());
    auto fresh = sessions.stageFresh(original);
    assert(fresh.ok());
    sessions.activateStaged();
    assert(sessions.snapshot().descriptor == port.freshDescriptor);
    sessions.markDirty();
    auto committed = sessions.commit(parseJSON(`{"messages":[]}`), 1);
    assert(committed.kind == PersistenceKind.success, committed.error);
    assert(port.savedDescriptors == [port.freshDescriptor]);
    assert(originalPath.readText() == originalBytes,
            "recovery rewrote or quarantined the original unreadable file");
}

@(
        "pipeline lane loss duplicate fence and end preserve a parked main until current final restoration")
unittest {
    auto target = new RecordingPipelineTarget;
    auto receiver = new ViewReceiver(target);
    assert(receiver.selectView(acceptanceSelection()).kind == CommandResultKind.succeeded);
    assert(receiver.applySnapshot(acceptanceSnapshot(1, true, "main-run",
            "main-terminal")).accepted);
    auto started = acceptanceLifecycle(LifecycleControlKind.pipelineStarted, 2,
            "pipeline-start", null, null);
    started.displayId = "display-1";
    assert(receiver.applyLifecycle(started).accepted);

    PipelineLaneEnvelope lane;
    lane.agentId = "acceptance-agent";
    lane.attachmentEpoch = 1;
    lane.displayId = "display-1";
    lane.payload = PipelineLanePayload(UiPipelineClear());
    lane.sequence = 1;
    assert(receiver.applyPipelineLane(lane) == ViewDeltaDisposition.applied);
    assert(receiver.applyPipelineLane(lane) == ViewDeltaDisposition.ignored);
    // Sequence 2 models an ordinary-lane loss, so gaps are legal and sequence 3 is current.
    lane.sequence = 3;
    assert(receiver.applyPipelineLane(lane) == ViewDeltaDisposition.applied);
    assert(target.lanes.length == 2);
    auto stale = lane;
    stale.sequence = 2;
    assert(receiver.applyPipelineLane(stale) == ViewDeltaDisposition.ignored);

    auto fence = PipelineLaneFence("acceptance-agent", 1, "display-1", 3);
    assert(receiver.applyPipelineLaneFence(fence).accepted);
    const readinessAfterFence = target.readiness.length;
    assert(receiver.applyPipelineLaneFence(fence).accepted);
    assert(target.readiness.length == readinessAfterFence,
            "a duplicate lane fence repeated a presentation side effect");
    auto closed = acceptanceLifecycle(LifecycleControlKind.pipelineClosed, 5,
            "display-close", "main-run", "main-terminal");
    closed.displayId = "display-1";
    assert(receiver.applyLifecycle(closed).accepted);
    const resetsAfterClose = target.pipelineResetCalls;
    assert(receiver.applyLifecycle(closed).accepted);
    assert(target.pipelineResetCalls == resetsAfterClose);
    assert(target.lanes.length == 0, "the closed display lane was not reset");

    auto parkedMain = acceptanceLifecycle(LifecycleControlKind.turnFinal, 6,
            "parked-main-final", "main-run", "main-terminal");
    parkedMain.displayId = "display-1";
    auto mainFinalAck = receiver.applyLifecycle(parkedMain);
    assert(mainFinalAck.accepted, mainFinalAck.error);
    assert(receiver.status.currentRunId == "main-run");
    assert(receiver.status.currentTerminalId == "main-terminal");
    assert(!receiver.status.inputEnabled && receiver.status.recoveryRequired);
    // A matching current Ready, not a lane or End, resumes the parked main exactly once.
    auto ready = acceptanceLifecycle(LifecycleControlKind.ready, 7,
            "parked-main-ready", "main-run", "main-terminal");
    ready.displayId = "display-1";
    const readinessBeforeReady = target.readiness.length;
    assert(receiver.applyLifecycle(ready).accepted);
    assert(receiver.status.inputEnabled && !receiver.status.recoveryRequired);
    assert(receiver.applyLifecycle(ready).accepted);
    assert(target.readiness.length == readinessBeforeReady + 1);
    assert(receiver.applyPipelineLane(lane) == ViewDeltaDisposition.ignored);
    assert(target.lanes.length == 0);
}
