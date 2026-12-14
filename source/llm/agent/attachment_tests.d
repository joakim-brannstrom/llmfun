/// Deterministic tests for exclusive-view attachment and required lifecycle controls.
module llm.agent.attachment_tests;

version (unittest) {
    import core.time : Duration;
    import std.algorithm : canFind;

    import llm.agent.attachment;
    import llm.agent.protocol;
    import llm.agent.run_finalizer;
    import llm.agent.session_port : AgentSessionDescriptor, SessionMetaSnapshot;
    import llm.app_agent.actor_session_host;
    import llm.session.store : SessionStore;
    import llm.session.types : SessionId;
    import llm.test_util : testArea;
    import llm.ui.types : UiBlockData;
    import my.actor : WeakAddress;
    import my.path : Path;

    private struct ScheduledAck {
        string operationId;
        string snapshotId;
        Duration delay;
    }

    private final class ControlledViewScheduler : ViewAckScheduler {
        ScheduledAck[] scheduled;
        bool failNextSchedule;
        string[] cancelled;

        override void schedule(string operationId, string snapshotId, Duration delay) {
            if (failNextSchedule) {
                failNextSchedule = false;
                throw new Exception("injected first lifecycle schedule failure");
            }
            scheduled ~= ScheduledAck(operationId, snapshotId, delay);
        }

        override void cancel(string operationId) {
            cancelled ~= operationId;
        }
    }

    private final class FakeSnapshotBuilder : AgentSnapshotBuilder {
        ulong revision = 1;
        size_t builds;
        AgentViewSnapshot retained;
        bool failBuild;

        override AgentViewSnapshot build(string agentId, ulong attachmentEpoch,
                string operationId, string snapshotId) {
            if (failBuild)
                throw new Exception("injected snapshot build failure");
            ++builds;
            AgentViewSnapshot snapshot;
            snapshot.agentId = agentId;
            snapshot.attachmentEpoch = attachmentEpoch;
            snapshot.operationId = operationId;
            snapshot.snapshotId = snapshotId;
            snapshot.projectionRevision = revision;
            UiBlockData block;
            block.body = "original body";
            block.resultKeys = ["original key"];
            snapshot.blocks = [block];
            snapshot.inputHistory = ["original history"];
            // The offer path sends the value on unchanged, so the builder owns the
            // shells it hands out while keeping its own state for later builds.
            retained = snapshot;
            return ownedSnapshot(snapshot);
        }

        override ulong projectionRevision() {
            return revision;
        }
    }

    private class FakeViewSink : AgentViewSink {
        AgentViewSnapshot[] snapshots;
        LifecycleControl[] lifecycleControls;
        string[] acceptedRequests;
        AttachmentUnavailable[] unavailable;
        SessionSwitchFinalization[] switchFinalizations;
        bool failSnapshotSend;
        bool failLifecycleSend;

        override void sendSnapshot(WeakAddress destination, AgentViewSnapshot snapshot) {
            if (failSnapshotSend)
                throw new Exception("injected snapshot send failure");
            snapshots ~= snapshot;
        }

        override void sendLifecycleControl(WeakAddress destination, LifecycleControl control) {
            if (failLifecycleSend)
                throw new Exception("injected first lifecycle send failure");
            lifecycleControls ~= control;
        }

        override void attachmentAccepted(string requestId) {
            acceptedRequests ~= requestId;
        }

        override void attachmentUnavailable(AttachmentUnavailable outcome) {
            unavailable ~= outcome;
        }

        override void sessionSwitchFinalized(SessionSwitchFinalization outcome) {
            switchFinalizations ~= outcome;
        }
    }

    private final class AttachmentFixture {
        FakeSnapshotBuilder builder;
        FakeViewSink sink;
        ControlledViewScheduler scheduler;
        AgentAttachment attachment;
        size_t resumed;
        bool failResume;

        this(FakeViewSink sink = null) {
            builder = new FakeSnapshotBuilder;
            this.sink = sink is null ? new FakeViewSink : sink;
            scheduler = new ControlledViewScheduler;
            attachment = new AgentAttachment(builder, this.sink, scheduler, &resumeContinuation);
        }

        AttachView attachCommand(string requestId = "attach-1") {
            return AttachView(requestId, WeakAddress.init, "agent-1", 7);
        }

        SnapshotAck currentSnapshotAck(bool accepted = true) {
            assert(sink.snapshots.length != 0);
            const offered = sink.snapshots[$ - 1];
            return SnapshotAck(offered.agentId, offered.attachmentEpoch, offered.operationId,
                    offered.snapshotId, offered.projectionRevision, accepted, null);
        }

        ReadyAck lifecycleAck(LifecycleControl control, bool accepted = true) {
            return ReadyAck(control.agentId, control.attachmentEpoch, control.operationId, control.runId,
                    control.terminalId, control.displayId,
                    control.projectionRevision, control.kind, accepted, null);
        }

        ViewAckTimeout currentSnapshotTimeout() {
            auto timeout = attachment.timeoutFor(attachment.currentOperationId,
                    attachment.currentSnapshotId);
            assert(timeout.operationId.length != 0);
            return timeout;
        }

        ViewAckTimeout currentLifecycleTimeout() {
            auto timeout = attachment.timeoutFor(attachment.currentLifecycleControl.operationId,
                    null);
            assert(timeout.operationId.length != 0);
            return timeout;
        }

        void attachAndAccept(string requestId = "attach-1") {
            attachment.attach(attachCommand(requestId));
            attachment.acknowledge(currentSnapshotAck());
            assert(attachment.state == AttachmentState.attached);
        }

        private void resumeContinuation() {
            if (failResume)
                throw new Exception("injected continuation resume failure");
            ++resumed;
        }
    }

    private final class HostFinalizationSink : FakeViewSink {
        ActorSessionHost host;

        this(ActorSessionHost host) {
            this.host = host;
        }

        override void sessionSwitchFinalized(SessionSwitchFinalization outcome) {
            super.sessionSwitchFinalized(outcome);
            assert(outcome.successful && outcome.error.length == 0);
            assert(host.sessionSwitchFinalized(outcome),
                    "the cancellation must match the host's current terminal");
        }
    }

    private final class AttachmentSessionRequests : ActorSessionRequestPort {
        AssignSession[] sent;

        override void send(AssignSession request) {
            sent ~= request;
        }
    }

    private final class AttachmentFinalizationPort : RunFinalizationPort {
        AgentAttachment attachment;
        bool durable = true;
        size_t terminalPublications;
        size_t statsPublications;
        TurnTerminal[] terminals;

        override PersistenceOutcome commitClosedRun() {
            return PersistenceOutcome(PersistenceKind.success, null, false);
        }

        override bool durableResumeAllowed() {
            return durable;
        }

        override PresentationOutcome closeFinalView(TurnTerminal terminal) {
            PresentationOutcome outcome;
            auto lifecycle = attachment.closeRun(terminal.runId, terminal.terminalId);
            outcome.kind = lifecycle.synchronousFailure
                ? PresentationKind.recoveryRequired : PresentationKind.success;
            outcome.error = lifecycle.error;
            return outcome;
        }

        override AgentStats finalStats() {
            return AgentStats.init;
        }

        override SessionMetaSnapshot finalSession() {
            return SessionMetaSnapshot.init;
        }

        override void publishFinalStats(AgentStats stats) {
            ++statsPublications;
        }

        override void publishTurnTerminal(TurnTerminal terminal) {
            ++terminalPublications;
            terminals ~= ownedTurnTerminal(terminal);
        }
    }
}

@("due continuation and terminal before snapshot acceptance resume once")
@system unittest {
    auto fixture = new AttachmentFixture;
    fixture.attachment.attach(fixture.attachCommand(), true);
    assert(fixture.attachment.state == AttachmentState.snapshotPending);
    assert(fixture.attachment.hasDueContinuation);
    assert(!fixture.attachment.liveDeltasEnabled);
    assert(fixture.attachment.deferContinuation());
    assert(fixture.attachment.deferContinuation());
    assert(fixture.resumed == 0);

    assert(!fixture.attachment.closeRun("run-before-ack",
            "terminal-before-ack").synchronousFailure);
    assert(fixture.sink.lifecycleControls.length == 0);
    fixture.attachment.acknowledge(fixture.currentSnapshotAck());
    assert(fixture.attachment.state == AttachmentState.attached);
    assert(fixture.attachment.liveDeltasEnabled);
    assert(!fixture.attachment.hasDueContinuation);
    assert(fixture.resumed == 1);
    assert(fixture.attachment.resumedContinuationCount == 1);
    assert(fixture.sink.acceptedRequests == ["attach-1"]);

    const builds = fixture.builder.builds;
    fixture.attachment.acknowledge(fixture.currentSnapshotAck());
    fixture.attachment.acknowledge(fixture.currentSnapshotAck());
    assert(fixture.attachment.duplicateAckCount == 2);
    assert(fixture.resumed == 1);
    assert(fixture.builder.builds == builds);
    assert(fixture.sink.lifecycleControls.length == 0);
}

@("changed revision and stale acknowledgments only consume current retry budgets")
@system unittest {
    auto fixture = new AttachmentFixture;
    fixture.attachment.attach(fixture.attachCommand());
    const first = fixture.currentSnapshotAck();
    fixture.builder.revision = 2;
    fixture.attachment.acknowledge(first);
    assert(fixture.attachment.state == AttachmentState.snapshotPending);
    assert(fixture.attachment.snapshotAttempts == 2);
    assert(fixture.sink.snapshots.length == 2);
    assert(fixture.sink.snapshots[0].operationId == fixture.sink.snapshots[1].operationId);
    assert(fixture.sink.snapshots[0].snapshotId != fixture.sink.snapshots[1].snapshotId);
    assert(fixture.sink.snapshots[1].projectionRevision == 2);

    const second = fixture.currentSnapshotAck();
    fixture.attachment.acknowledge(first);
    assert(fixture.attachment.staleAckCount == 1);
    assert(fixture.attachment.snapshotAttempts == 2);
    assert(fixture.sink.snapshots.length == 2);
    assert(!fixture.attachment.liveDeltasEnabled);

    fixture.attachment.acknowledge(second);
    assert(fixture.attachment.state == AttachmentState.attached);
    assert(fixture.resumed == 0);
}

@("negative and wrong-revision replies rebuild same-revision offers with fresh snapshot ids")
@system unittest {
    auto fixture = new AttachmentFixture;
    fixture.attachment.attach(fixture.attachCommand());
    const first = fixture.currentSnapshotAck();
    SnapshotAck negative = first;
    negative.accepted = false;
    negative.error = "selected view changed";
    fixture.attachment.acknowledge(negative);
    assert(fixture.attachment.snapshotAttempts == 2);
    assert(fixture.sink.snapshots[0].snapshotId != fixture.sink.snapshots[1].snapshotId);
    assert(
            fixture.sink.snapshots[0].projectionRevision
            == fixture.sink.snapshots[1].projectionRevision);

    const second = fixture.currentSnapshotAck();
    fixture.attachment.acknowledge(first);
    assert(fixture.attachment.staleAckCount == 1);
    SnapshotAck wrongRevision = second;
    ++wrongRevision.projectionRevision;
    fixture.attachment.acknowledge(wrongRevision);
    assert(fixture.attachment.snapshotAttempts == 3);
    assert(fixture.sink.snapshots.length == 3);
    assert(!fixture.attachment.liveDeltasEnabled);

    fixture.attachment.acknowledge(fixture.currentSnapshotAck());
    assert(fixture.attachment.state == AttachmentState.attached);
    assert(fixture.sink.unavailable.length == 0);
}

@("three controlled snapshot attempts fail detached and resume once")
@system unittest {
    auto fixture = new AttachmentFixture;
    fixture.attachment.attach(fixture.attachCommand(), true);
    const firstTimeout = fixture.currentSnapshotTimeout();
    fixture.attachment.expire(firstTimeout);
    assert(fixture.attachment.snapshotAttempts == 2);
    fixture.attachment.expire(firstTimeout);
    assert(fixture.attachment.staleTimerCount == 1);
    assert(fixture.attachment.snapshotAttempts == 2);

    const secondTimeout = fixture.currentSnapshotTimeout();
    fixture.attachment.expire(secondTimeout);
    assert(fixture.attachment.snapshotAttempts == 3);
    const thirdTimeout = fixture.currentSnapshotTimeout();
    fixture.attachment.expire(thirdTimeout);
    assert(fixture.attachment.state == AttachmentState.detached);
    assert(!fixture.attachment.liveDeltasEnabled);
    assert(fixture.attachment.presentationRecoveryRequired);
    assert(fixture.resumed == 1);
    assert(fixture.sink.unavailable.length == 1);
    assert(fixture.sink.unavailable[0].snapshotId == thirdTimeout.snapshotId);
    assert(fixture.sink.unavailable[0].presentation == PresentationKind.recoveryRequired);
    assert(fixture.scheduler.scheduled.length == 3);
    foreach (scheduled; fixture.scheduler.scheduled)
        assert(scheduled.delay == RequiredAckTimeout);

    fixture.attachment.expire(thirdTimeout);
    fixture.attachment.acknowledge(fixture.currentSnapshotAck());
    assert(fixture.sink.unavailable.length == 1);
    assert(fixture.resumed == 1);

    fixture.attachAndAccept("repair");
    assert(fixture.attachment.state == AttachmentState.attached);
    assert(fixture.attachment.liveDeltasEnabled);
    assert(!fixture.attachment.presentationRecoveryRequired);
    assert(fixture.sink.acceptedRequests[$ - 1] == "repair");
}

@("detach and superseding attach invalidate old work without stranding a due continuation")
@system unittest {
    auto fixture = new AttachmentFixture;
    fixture.attachment.attach(fixture.attachCommand("first"), true);
    const firstAck = fixture.currentSnapshotAck();
    const firstTimeout = fixture.currentSnapshotTimeout();
    auto wrongDetach = DetachView("wrong", "agent-1", 8);
    assert(!fixture.attachment.detach(wrongDetach));
    assert(fixture.resumed == 0);

    fixture.attachment.attach(fixture.attachCommand("second"));
    const secondAck = fixture.currentSnapshotAck();
    assert(secondAck.operationId != firstAck.operationId);
    assert(fixture.attachment.hasDueContinuation);
    fixture.attachment.acknowledge(firstAck);
    fixture.attachment.expire(firstTimeout);
    assert(fixture.attachment.snapshotAttempts == 1);
    assert(fixture.resumed == 0);

    assert(fixture.attachment.detach(DetachView("detach", "agent-1", 7)));
    assert(fixture.attachment.state == AttachmentState.detached);
    assert(fixture.resumed == 1);
    fixture.attachment.acknowledge(secondAck);
    fixture.attachment.acknowledge(firstAck);
    assert(fixture.resumed == 1);
    assert(fixture.sink.acceptedRequests.length == 0);
}

@("session switch settles only after both final and ready are accepted")
@system unittest {
    auto fixture = new AttachmentFixture;
    fixture.attachAndAccept();
    auto started = fixture.attachment.closeRun("run-ready", "terminal-ready");
    assert(!started.synchronousFailure);
    assert(fixture.attachment.requiredLifecyclePending);
    assert(fixture.sink.switchFinalizations.length == 0);
    const finalControl = fixture.sink.lifecycleControls[0];
    fixture.attachment.acknowledge(fixture.lifecycleAck(finalControl));
    assert(fixture.sink.lifecycleControls.length == 2);
    assert(fixture.sink.switchFinalizations.length == 0);
    const readyControl = fixture.sink.lifecycleControls[1];
    assert(readyControl.kind == LifecycleControlKind.ready);
    fixture.attachment.acknowledge(fixture.lifecycleAck(readyControl));
    assert(!fixture.attachment.requiredLifecyclePending);
    assert(fixture.sink.switchFinalizations.length == 1);
    const settled = fixture.sink.switchFinalizations[0];
    assert(settled.successful && settled.runId == "run-ready");
    assert(settled.terminalId == "terminal-ready");
    fixture.attachment.acknowledge(fixture.lifecycleAck(readyControl));
    assert(fixture.sink.switchFinalizations.length == 1);
}

@("canceled terminal exchanges settle once after detachment or replacement in both ACK windows")
@system unittest {
    foreach (replacement; [false, true]) {
        foreach (acknowledgeFinal; [false, true]) {
            auto scenario = (replacement ? "replacement" : "detach") ~ (acknowledgeFinal
                    ? " after final ACK" : " before final ACK");
            auto fixture = new AttachmentFixture;
            fixture.attachAndAccept("first");
            auto started = fixture.attachment.closeRun("run-cancel", "terminal-cancel");
            assert(!started.synchronousFailure, scenario);
            assert(!fixture.sink.switchFinalizations.length, scenario);
            if (acknowledgeFinal) {
                fixture.attachment.acknowledge(
                        fixture.lifecycleAck(fixture.sink.lifecycleControls[0]));
                assert(fixture.sink.lifecycleControls.length == 2, scenario);
                assert(!fixture.sink.switchFinalizations.length, scenario);
            }
            const canceled = fixture.sink.lifecycleControls[$ - 1];
            const lateTimeout = fixture.currentLifecycleTimeout();

            if (replacement) {
                fixture.attachment.attach(AttachView("second", WeakAddress.init, "agent-1", 8));
            } else {
                auto command = DetachView("detach", "agent-1", 7);
                assert(fixture.attachment.detach(command), scenario);
                assert(fixture.attachment.detach(command), scenario);
            }
            assert(!fixture.attachment.requiredLifecyclePending, scenario);
            assert(fixture.sink.switchFinalizations.length == 1, scenario);
            const settled = fixture.sink.switchFinalizations[0];
            assert(settled.successful && settled.error.length == 0, scenario);
            assert(settled.runId == "run-cancel" && settled.terminalId == "terminal-cancel",
                    scenario);

            fixture.attachment.acknowledge(fixture.lifecycleAck(canceled));
            fixture.attachment.expire(lateTimeout);
            assert(fixture.sink.switchFinalizations.length == 1, scenario);
            if (replacement) {
                fixture.attachment.acknowledge(fixture.currentSnapshotAck());
                assert(fixture.attachment.state == AttachmentState.attached, scenario);
                assert(fixture.sink.switchFinalizations.length == 1, scenario);
            }
        }
    }
}

@("ready failure preserves one closed-run terminal and requires fresh snapshot repair")
@system unittest {
    auto fixture = new AttachmentFixture;
    fixture.attachAndAccept();
    auto finalizer = new RunFinalizer;
    auto port = new AttachmentFinalizationPort;
    port.attachment = fixture.attachment;
    assert(finalizer.begin("run-1"));
    TurnTerminal input;
    input.runId = "run-1";
    input.execution.kind = ExecutionKind.completed;

    auto result = finalizer.finish(input, port);
    assert(result.hostPublished);
    assert(result.terminal.presentation.kind == PresentationKind.success);
    assert(port.terminalPublications == 1);
    assert(port.statsPublications == 1);
    assert(fixture.sink.lifecycleControls.length == 1);
    const finalControl = fixture.sink.lifecycleControls[0];
    assert(finalControl.kind == LifecycleControlKind.turnFinal);
    assert(finalControl.runId == "run-1");
    assert(finalControl.terminalId == result.terminal.terminalId);
    assert(fixture.sink.switchFinalizations.length == 0);

    auto duplicateResult = finalizer.finish(input, port);
    assert(duplicateResult.terminal.terminalId == result.terminal.terminalId);
    assert(port.terminalPublications == 1);
    assert(fixture.sink.lifecycleControls.length == 1);

    const finalAck = fixture.lifecycleAck(finalControl);
    fixture.attachment.acknowledge(finalAck);
    assert(fixture.sink.lifecycleControls.length == 2);
    const readyControl = fixture.sink.lifecycleControls[1];
    assert(readyControl.kind == LifecycleControlKind.ready);
    fixture.attachment.acknowledge(finalAck);
    assert(fixture.attachment.staleLifecycleAckCount == 1);
    assert(fixture.sink.lifecycleControls.length == 2);

    auto negativeReady = fixture.lifecycleAck(readyControl, false);
    negativeReady.error = "receiver reset failed";
    fixture.attachment.acknowledge(negativeReady);
    assert(fixture.sink.lifecycleControls.length == 3);
    const staleReadyTimeout = fixture.currentLifecycleTimeout();
    assert(staleReadyTimeout.attempt == 2);
    fixture.attachment.expire(staleReadyTimeout);
    assert(fixture.sink.lifecycleControls.length == 4);
    assert(fixture.currentLifecycleTimeout.attempt == 3);
    fixture.attachment.expire(fixture.currentLifecycleTimeout());
    assert(fixture.sink.lifecycleControls.length == 4);
    assert(fixture.attachment.presentationRecoveryRequired);
    assert(!fixture.attachment.liveDeltasEnabled);
    assert(!fixture.attachment.requiredLifecyclePending);
    assert(fixture.sink.unavailable.length == 1);
    assert(fixture.sink.unavailable[0].snapshotId.length == 0);
    assert(fixture.sink.unavailable[0].operationId == readyControl.operationId);
    assert(fixture.sink.unavailable[0].terminalId == result.terminal.terminalId);
    assert(fixture.sink.switchFinalizations.length == 1);
    assert(!fixture.sink.switchFinalizations[0].successful);
    assert(fixture.sink.switchFinalizations[0].terminalId == result.terminal.terminalId);
    assert(port.terminalPublications == 1);

    finalizer.finish(input, port);
    fixture.attachment.acknowledge(finalAck);
    assert(port.terminalPublications == 1);
    assert(fixture.sink.lifecycleControls.length == 4);

    fixture.attachAndAccept("repair-ready");
    assert(fixture.attachment.liveDeltasEnabled);
    assert(!fixture.attachment.presentationRecoveryRequired);
}

@("attachment forwards builder-owned view value arrays and fail closed on handoff errors")
unittest {
    auto fixture = new AttachmentFixture;
    fixture.attachment.attach(fixture.attachCommand(), true);
    fixture.builder.retained.blocks[0].body = "mutated body";
    fixture.builder.retained.blocks[0].resultKeys[0] = "mutated key";
    fixture.builder.retained.inputHistory[0] = "mutated history";
    assert(fixture.sink.snapshots[0].blocks[0].body == "original body");
    assert(fixture.sink.snapshots[0].blocks[0].resultKeys == ["original key"]);
    assert(fixture.sink.snapshots[0].inputHistory == ["original history"]);

    auto detached = new AttachmentFixture;
    detached.sink.failSnapshotSend = true;
    detached.attachment.attach(detached.attachCommand("send-failure"), true);
    assert(detached.attachment.state == AttachmentState.detached);
    assert(detached.resumed == 1);
    assert(detached.sink.unavailable.length == 1);
    assert(detached.sink.unavailable[0].requestId == "send-failure");
    assert(detached.scheduler.scheduled.length == 0);

    auto failedBuild = new AttachmentFixture;
    failedBuild.builder.failBuild = true;
    failedBuild.attachment.attach(failedBuild.attachCommand("build-failure"), true);
    assert(failedBuild.attachment.state == AttachmentState.detached);
    assert(failedBuild.resumed == 1);
    assert(failedBuild.sink.unavailable.length == 1);
}

@("unresolved resume failure retains due work until a later detach resolves it")
@system unittest {
    auto fixture = new AttachmentFixture;
    fixture.attachment.attach(fixture.attachCommand(), true);
    fixture.failResume = true;
    bool threw;
    try
        fixture.attachment.acknowledge(fixture.currentSnapshotAck());
    catch (Exception e) {
        threw = true;
        assert(e.msg == "injected continuation resume failure");
    }
    assert(threw);
    assert(fixture.attachment.state == AttachmentState.attached);
    assert(fixture.attachment.hasDueContinuation);
    assert(fixture.attachment.resumedContinuationCount == 0);
    assert(fixture.resumed == 0);

    fixture.failResume = false;
    assert(fixture.attachment.detach(DetachView("recover", "agent-1", 7)));
    assert(!fixture.attachment.hasDueContinuation);
    assert(fixture.attachment.resumedContinuationCount == 1);
    assert(fixture.resumed == 1);
}

@("first final control send failure is a synchronous recovery-required terminal")
@system unittest {
    auto fixture = new AttachmentFixture;
    fixture.attachAndAccept();
    auto finalizer = new RunFinalizer;
    auto port = new AttachmentFinalizationPort;
    port.attachment = fixture.attachment;
    fixture.sink.failLifecycleSend = true;
    assert(finalizer.begin("run-send-failure"));
    TurnTerminal input;
    input.runId = "run-send-failure";
    input.execution.kind = ExecutionKind.completed;

    auto result = finalizer.finish(input, port);
    assert(result.hostPublished);
    assert(result.terminal.presentation.kind == PresentationKind.recoveryRequired);
    assert(result.terminal.presentation.error.canFind("injected first lifecycle send failure"));
    assert(port.terminalPublications == 1);
    assert(fixture.sink.unavailable.length == 1);
    assert(fixture.sink.lifecycleControls.length == 0);
    assert(fixture.attachment.presentationRecoveryRequired);
    assert(!fixture.attachment.liveDeltasEnabled);

    auto duplicate = finalizer.finish(input, port);
    assert(duplicate.terminal.terminalId == result.terminal.terminalId);
    assert(duplicate.terminal.presentation.kind == PresentationKind.recoveryRequired);
    assert(port.terminalPublications == 1);
    assert(fixture.sink.unavailable.length == 1);
    fixture.attachAndAccept("repair-final-send");
    assert(fixture.attachment.liveDeltasEnabled);
    assert(!fixture.attachment.presentationRecoveryRequired);
    assert(fixture.sink.lifecycleControls.length == 0);
}

@("first final control schedule failure is a synchronous recovery-required terminal")
@system unittest {
    auto fixture = new AttachmentFixture;
    fixture.attachAndAccept();
    auto finalizer = new RunFinalizer;
    auto port = new AttachmentFinalizationPort;
    port.attachment = fixture.attachment;
    fixture.scheduler.failNextSchedule = true;
    assert(finalizer.begin("run-schedule-failure"));
    TurnTerminal input;
    input.runId = "run-schedule-failure";
    input.execution.kind = ExecutionKind.completed;

    auto result = finalizer.finish(input, port);
    assert(result.hostPublished);
    assert(result.terminal.presentation.kind == PresentationKind.recoveryRequired);
    assert(result.terminal.presentation.error.canFind("injected first lifecycle schedule failure"));
    assert(port.terminalPublications == 1);
    assert(fixture.sink.unavailable.length == 1);
    assert(fixture.sink.lifecycleControls.length == 1);
    assert(fixture.sink.lifecycleControls[0].kind == LifecycleControlKind.turnFinal);
    assert(fixture.sink.unavailable[0].operationId == fixture.sink.lifecycleControls[0].operationId);
    assert(fixture.attachment.presentationRecoveryRequired);
    assert(!fixture.attachment.requiredLifecyclePending);

    auto duplicate = finalizer.finish(input, port);
    assert(duplicate.terminal.terminalId == result.terminal.terminalId);
    assert(duplicate.terminal.presentation.kind == PresentationKind.recoveryRequired);
    assert(port.terminalPublications == 1);
    assert(fixture.sink.unavailable.length == 1);
    assert(fixture.sink.lifecycleControls.length == 1);
    fixture.attachAndAccept("repair-final-schedule");
    assert(fixture.attachment.liveDeltasEnabled);
    assert(!fixture.attachment.presentationRecoveryRequired);
    assert(fixture.sink.lifecycleControls.length == 1);
}

@("terminal view cancellation releases the newest queued session target through the real host")
@system unittest {
    auto area = testArea("attachment_canceled_session_switch");
    scope (exit)
        area.cleanup();
    auto store = new SessionStore(area.workArea.Path);

    foreach (replacement; [false, true]) {
        auto requests = new AttachmentSessionRequests;
        auto host = new ActorSessionHost(requests, store);
        SessionMetaSnapshot current;
        current.descriptor = AgentSessionDescriptor("20260101-000000-aaa1",
                store.filePathFor(SessionId("20260101-000000-aaa1")).toString);
        host.initialize(current, AgentLifecycleState.waiting);

        auto fixture = new AttachmentFixture(new HostFinalizationSink(host));
        fixture.attachAndAccept();
        TurnTerminal terminal;
        terminal.runId = "run-cancel-host";
        terminal.terminalId = "terminal-cancel-host";
        terminal.persistence.kind = PersistenceKind.success;
        terminal.presentation.kind = PresentationKind.success;
        terminal.session = current;
        host.turnTerminal(terminal);
        assert(host.select(SessionId("20260101-000000-bbb2")));
        assert(host.select(SessionId("20260101-000000-ccc3")));
        assert(requests.sent.length == 0 && host.selectionPending);
        assert(host.selectionError.length == 0);

        auto started = fixture.attachment.closeRun(terminal.runId, terminal.terminalId);
        assert(!started.synchronousFailure);
        if (replacement) {
            fixture.attachment.attach(AttachView("replacement", WeakAddress.init, "agent-1", 8));
        } else {
            assert(fixture.attachment.detach(DetachView("detach", "agent-1", 7)));
        }
        assert(fixture.sink.switchFinalizations.length == 1);
        assert(requests.sent.length == 1, "cancellation must release the host terminal fence");
        assert(requests.sent[0].descriptor.sessionId == "20260101-000000-ccc3");
        assert(host.assignmentTargets("20260101-000000-ccc3"));
        assert(host.selectionError.length == 0);
        assert(!host.sessionSwitchFinalized(fixture.sink.switchFinalizations[0]),
                "duplicate cancellation settlement must not change the host gate");
    }
}
