/// Operational telemetry, mailbox sampling and repeated snapshot cost measurements.
module llm.app_agent.operational_metrics_tests;

version (unittest) {
    import core.thread : Thread;
    import core.time : dur;
    import std.array : array;
    import std.conv : text, to;
    import std.datetime : Clock;
    import std.format : format;
    import std.stdio : writeln;

    import llm.agent.attachment : SnapshotBuildReport;
    import llm.agent.protocol;
    import llm.agent.snapshot_benchmark;
    import llm.agent.telemetry;
    import llm.app_agent.operational_metrics;
    import llm.app_agent.recovery_supervisor : RecoveryStatus;
    import llm.app_agent.shutdown_supervisor : ShutdownCleanupKind, ShutdownResult;
    import llm.rag.access : DependentRecord, DependentState;
    import my.actor;
    import my.gc.refc : RefCounted, refCounted;

    private enum TestTimeout = 5.dur!"seconds";

    private void waitUntil(bool delegate() condition) {
        const deadline = Clock.currTime + TestTimeout;
        while (!condition() && Clock.currTime < deadline)
            Thread.sleep(1.dur!"msecs");
        assert(condition(), "the controlled actor state was not reached");
    }

    private final class GatedMailboxProbe {
        private RefCounted!bool gate;
        private RefCounted!bool started;
        private RefCounted!int processed;

        this(RefCounted!bool gate, RefCounted!bool started, RefCounted!int processed) {
            this.gate = gate;
            this.started = started;
            this.processed = processed;
        }

        void busy() {
            started.get = true;
            while (!gate.get)
                Thread.sleep(1.dur!"msecs");
        }

        void tick() {
            processed.get++;
        }
    }

    private final class BurstSender {
        private WeakAddress target;
        private RefCounted!bool done;

        this(WeakAddress target, RefCounted!bool done) {
            this.target = target;
            this.done = done;
        }

        void send(int count) {
            foreach (_; 0 .. count)
                dynSend(target, "tick");
            done.get = true;
        }
    }

    private final class SnapshotSinkProbe {
        void snapshotOffer(AgentViewSnapshot snapshot) {
        }
    }

    private SnapshotBuildReport buildReport(ulong revision, ulong epoch, long nanos, size_t bytes) {
        SnapshotBuildReport report;
        report.agentId = "agent-telemetry";
        report.attachmentEpoch = epoch;
        report.operationId = "operation-" ~ text(revision);
        report.snapshotId = report.operationId ~ "-snapshot";
        report.projectionRevision = revision;
        report.buildNanos = nanos;
        report.projectedBytes = bytes;
        return report;
    }

    private TurnTerminal terminal(ExecutionKind execution,
            PersistenceKind persistence, PresentationKind presentation) {
        TurnTerminal result;
        result.runId = "run-telemetry";
        result.terminalId = "terminal-telemetry";
        result.execution.kind = execution;
        result.persistence.kind = persistence;
        result.presentation.kind = presentation;
        return result;
    }

    @("telemetry records typed lifecycle counters without any message or model content")
    @system unittest {
        long now;
        auto telemetry = new AgentTelemetry("agent-telemetry", () {
            now += 7;
            return now;
        });

        telemetry.observeSnapshotBuild(buildReport(4, 2, 900, 4096));
        telemetry.recordSnapshotResend(SnapshotResendReason.viewRejected);
        telemetry.recordSnapshotResend(SnapshotResendReason.revisionMismatch);
        telemetry.recordSnapshotAckTimeout();
        telemetry.recordSnapshotResend(SnapshotResendReason.ackTimeout);
        telemetry.recordSnapshotExhausted();
        telemetry.recordSnapshotAccepted();
        telemetry.recordSaveOutcome(PersistenceKind.success);
        telemetry.recordSaveOutcome(PersistenceKind.error);
        telemetry.recordSaveOutcome(PersistenceKind.error);
        telemetry.recordSaveOutcome(PersistenceKind.success);
        telemetry.recordSaveOutcome(PersistenceKind.noOp);
        telemetry.recordLoadFailure();
        telemetry.recordQuarantineFailure();
        telemetry.recordDeletePartialOutcome();
        telemetry.recordTerminal(terminal(ExecutionKind.completed,
                PersistenceKind.success, PresentationKind.success));
        telemetry.recordTerminal(terminal(ExecutionKind.failed,
                PersistenceKind.error, PresentationKind.recoveryRequired));
        telemetry.beginDrain();
        telemetry.recordDrainTimeout();
        telemetry.recordDrain(DrainKind.degraded);
        telemetry.recordAgentStopped(true);
        telemetry.recordAgentStopped(false);

        auto report = telemetry.snapshot();
        assert(report.agentId == "agent-telemetry");
        assert(report.snapshotBuilds == 1 && report.snapshotAccepts == 1);
        assert(report.snapshotResends == 3 && report.snapshotAckTimeouts == 1);
        assert(report.snapshotExhaustions == 1);
        assert(report.resendReasons[SnapshotResendReason.viewRejected] == 1);
        assert(report.resendReasons[SnapshotResendReason.revisionMismatch] == 1);
        assert(report.resendReasons[SnapshotResendReason.ackTimeout] == 1);
        assert(report.lastSnapshotRevision == 4 && report.lastAttachmentEpoch == 2);
        assert(report.snapshotBytesLast == 4096 && report.snapshotBytesTotal == 4096);
        assert(report.snapshotBuildNanosLast == 900 && report.snapshotBuildNanosMax == 900);
        assert(report.saveAttempts == 4 && report.saveFailures == 2);
        assert(report.saveRetries == 2 && report.saveRecoveries == 1,
                "a noOp outcome is not an attempt and must not clear or create a failure");
        assert(report.loadFailures == 1 && report.quarantineFailures == 1);
        assert(report.deletePartialOutcomes == 1);
        assert(report.terminals == 2);
        assert(report.executionOutcomes[ExecutionKind.completed] == 1);
        assert(report.executionOutcomes[ExecutionKind.failed] == 1);
        assert(report.persistenceFailures == 1 && report.presentationRecoveryRequired == 1);
        assert(report.drains == 1 && report.drainTimeouts == 1 && report.drainDegraded == 1);
        assert(report.drainNanosLast == 7);
        assert(report.agentStoppedPublished == 1 && report.agentStoppedMissing == 1);
    }

    @("command depth high-water warns once at each new power of two")
    @system unittest {
        auto telemetry = new AgentTelemetry("agent-mailbox");
        telemetry.observeMailbox(63, 0);
        assert(telemetry.highWaterWarningThresholds().length == 0);
        telemetry.observeMailbox(64, 0);
        assert(telemetry.highWaterWarningThresholds() == [64]);
        telemetry.observeMailbox(100, 4);
        assert(telemetry.highWaterWarningThresholds() == [64]);
        assert(telemetry.snapshot().agentMailboxDropped == 4);
        telemetry.observeMailbox(128, 4);
        assert(telemetry.highWaterWarningThresholds() == [64, 128]);
        telemetry.observeMailbox(500, 4);
        assert(telemetry.highWaterWarningThresholds() == [64, 128, 256]);
        telemetry.observeMailbox(64, 4);
        assert(telemetry.highWaterWarningThresholds() == [64, 128, 256]);
        auto report = telemetry.snapshot();
        assert(report.commandDepth == 64 && report.commandHighWater == 500);
        assert(report.highWaterWarnings == 3);
    }

    @("real agent depth and bounded view drops are sampled at the mailbox, not from sends")
    @system unittest {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown;

        auto gate = refCounted(false);
        auto started = refCounted(false);
        auto processed = refCounted(0);
        auto agentMailbox = sys.spawn!GatedMailboxProbe(gate, started, processed);
        auto viewGate = refCounted(false);
        auto viewStarted = refCounted(false);
        auto viewProcessed = refCounted(0);
        auto viewMailbox = sys.spawnBounded!GatedMailboxProbe(4, viewGate,
                viewStarted, viewProcessed);
        scope (exit) {
            gate.get = true;
            viewGate.get = true;
        }

        auto metrics = new OperationalMetrics;
        metrics.recordRuntimeMode(AgentRuntimeMode.actor);

        dynSend(agentMailbox.weakRef, "busy");
        waitUntil(() => started.get);
        foreach (_; 0 .. 40)
            dynSend(agentMailbox.weakRef, "tick");
        metrics.sample(agentMailbox.weakRef, WeakAddress.init);
        auto sampled = metrics.snapshot();
        assert(sampled.agentMailbox.depth == 40);
        assert(sampled.agentMailbox.highWater == 40);
        assert(sampled.agentMailbox.dropped == 0, "an unbounded control mailbox must not drop");
        assert(!sampled.hasAgentSnapshot,
                "the process report must not invent agent counters before the agent publishes them");
        assert(sampled.runtimeMode == AgentRuntimeMode.actor);

        foreach (_; 0 .. 30)
            dynSend(agentMailbox.weakRef, "tick");
        metrics.sample(agentMailbox.weakRef, WeakAddress.init);
        assert(metrics.snapshot().agentMailbox.depth == 70);

        foreach (_; 0 .. 60)
            dynSend(agentMailbox.weakRef, "tick");
        metrics.sample(agentMailbox.weakRef, WeakAddress.init);
        sampled = metrics.snapshot();
        assert(sampled.agentMailbox.depth == 130);
        assert(sampled.agentMailbox.highWater == 130,
                "the gauge must keep the high-water of every real sample");

        gate.get = true;
        waitUntil(() => processed.get == 130);
        metrics.sample(agentMailbox.weakRef, WeakAddress.init);
        assert(metrics.snapshot().agentMailbox.depth == 0);

        dynSend(viewMailbox.weakRef, "busy");
        waitUntil(() => viewStarted.get);
        auto senderDone = refCounted(false);
        auto sender = sys.spawn!BurstSender(viewMailbox.weakRef, senderDone);
        dynSend(sender.weakRef, "send", 10);
        waitUntil(() => senderDone.get);

        metrics.sample(agentMailbox.weakRef, viewMailbox.weakRef);
        auto snapshot = metrics.snapshot();
        assert(snapshot.tuiMailbox.available && snapshot.tuiMailbox.bounded);
        assert(snapshot.tuiMailbox.bound == 4);
        assert(snapshot.tuiMailbox.depth == 4);
        assert(snapshot.tuiMailbox.dropped == 6,
                "a full bounded view mailbox must count the sends it could not queue");
        assert(snapshot.tuiMailbox.depth + snapshot.tuiMailbox.dropped == 10,
                "a send call is not a delivery: queued plus dropped must equal the burst");

        viewGate.get = true;
        waitUntil(() => viewProcessed.get == 4);
        metrics.sample(agentMailbox.weakRef, viewMailbox.weakRef);
        assert(metrics.snapshot().tuiMailbox.depth == 0);
        assert(metrics.snapshot().tuiMailbox.dropped == 6);

        auto released = viewMailbox.weakRef;
        released.release;
        auto releasedMetrics = new OperationalMetrics;
        releasedMetrics.sample(released, WeakAddress.init);
        auto neverSampled = releasedMetrics.snapshot();
        assert(!neverSampled.agentMailbox.available && !neverSampled.agentMailbox.stale
                && neverSampled.agentMailbox.samples == 0,
                "an address that was never read stays visibly unsampled");

        auto liveCopy = agentMailbox.weakRef;
        releasedMetrics.sample(liveCopy, WeakAddress.init);
        assert(releasedMetrics.snapshot().agentMailbox.available
                && !releasedMetrics.snapshot().agentMailbox.stale);
        liveCopy.release;
        releasedMetrics.sample(liveCopy, WeakAddress.init);
        auto keptAfterRelease = releasedMetrics.snapshot();
        assert(keptAfterRelease.agentMailbox.available && keptAfterRelease.agentMailbox.stale
                && keptAfterRelease.agentMailbox.samples == 1,
                "a released address keeps its last real reading and marks it stale");

        metrics.sample(WeakAddress.init, WeakAddress.init);
        snapshot = metrics.snapshot();
        assert(snapshot.agentMailbox.samples == 6 && snapshot.tuiMailbox.samples == 2,
                "a closed or released address must keep the last real sample instead of inventing one");
        assert(snapshot.agentMailbox.stale && snapshot.tuiMailbox.stale,
                "a stale gauge must be marked instead of reading as a fresh empty sample");
        assert(snapshot.agentMailbox.highWater == 130 && snapshot.tuiMailbox.dropped == 6);
    }

    private string formatReport(in SnapshotBenchmarkReport report) {
        string stage(string name, in SnapshotStageSummary summary) {
            if (!summary.measured)
                return format("%s=absent(%s) ", name, summary.absentReason);
            return format("%s p50/p95/max us=%s/%s/%s alloc=%s bytes=%s copies=%s samples=%s ",
                    name, summary.p50Nanos / 1000, summary.p95Nanos / 1000,
                    summary.maxNanos / 1000, summary.allocatedBytesPerIteration,
                    summary.payloadBytesPerIteration,
                    summary.ownershipCopiesDeclared, summary.samples);
        }

        return format(
                "SNAPSHOT_NEW profile=%s warmup=%s samples=%s turns=%s blocks=%s inputHistory=%s snapshotBytes=%s\n",
                report.profile, report.warmupIterations, report.measuredIterations,
                report.turns, report.blocks, report.inputHistoryEntries, report.snapshotBytes) ~ stage("source",
                report.sourceSnapshot) ~ stage("build",
                report.build) ~ stage("copy", report.copy) ~ stage("serialization",
                report.serialization) ~ stage("handoff", report.handoff) ~ stage("receiver",
                report.receiver) ~ stage("build+handoff",
                report.buildPlusHandoff) ~ format(
                "\nretryWindowMs=%s measuredBuildHandoffP95Ms=%s pauseUpperBoundMs=%s",
                report.retryWindowNanos / 1_000_000,
                report.buildPlusHandoff.p95Nanos / 1_000_000,
                report.pauseUpperBoundNanos / 1_000_000);
    }

    @("the snapshot benchmark times the real builder, copy, handoff and receiver stages")
    @system unittest {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown;
        auto sink = sys.spawn!SnapshotSinkProbe;

        long now;
        auto benchmark = new SnapshotBenchmark(normalSnapshotProfile(), () {
            now += 10;
            return now;
        }, (AgentViewSnapshot snapshot) {
            dynSend(sink.weakRef, "snapshotOffer", snapshot);
        });
        auto report = benchmark.measure(normalSnapshotProfile, 0, 1);

        assert(report.turns == normalSnapshotProfile.turns);
        assert(report.blocks > 0 && report.snapshotBytes > 0);
        assert(report.sourceSnapshot.measured && report.sourceSnapshot.p50Nanos == 10);
        assert(report.build.measured && report.build.p50Nanos == 30);
        assert(report.build.p95Nanos == 30 && report.build.maxNanos == 30);
        assert(report.copy.measured && report.copy.p50Nanos == 10);
        assert(report.receiver.measured && report.receiver.p50Nanos == 10);
        assert(report.handoff.measured && report.handoff.p50Nanos == 10);
        assert(report.buildPlusHandoff.p50Nanos == 40);
        assert(!report.serialization.measured);
        assert(report.serialization.absentReason.length != 0);
        assert(report.build.payloadBytesPerIteration == report.snapshotBytes);
        assert(report.copy.ownershipCopiesDeclared == 1);
        assert(report.handoff.ownershipCopiesDeclared == 0);
        assert(report.retryWindowNanos == 750_000_000);
        assert(report.pauseUpperBoundNanos == report.retryWindowNanos + 40);
    }

    @("normal and stress workloads report measured stages and honest absent stages")
    @system unittest {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown;
        auto sink = sys.spawn!SnapshotSinkProbe;
        SnapshotHandoff handoff = (AgentViewSnapshot snapshot) {
            dynSend(sink.weakRef, "snapshotOffer", snapshot);
        };

        auto normal = new SnapshotBenchmark(normalSnapshotProfile(), null, handoff).measure(
                normalSnapshotProfile, 3, 21);
        writeln(formatReport(normal));
        assert(normal.measuredIterations == 21);
        assert(normal.turns == normalSnapshotProfile.turns);
        assert(normal.sourceSnapshot.samples == 21 && normal.build.samples == 21);
        assert(normal.build.p50Nanos <= normal.build.p95Nanos);
        assert(normal.build.p95Nanos <= normal.build.maxNanos);
        assert(normal.receiver.measured && normal.handoff.measured);
        assert(normal.buildPlusHandoff.p95Nanos >= normal.build.p95Nanos);
        auto normalVerdict = snapshotRolloutVerdict(normal);
        assert(!normalVerdict.defaultRolloutReady && normalVerdict.blockers == [
            SnapshotRolloutBlocker.wrongProfile
        ], "a rollout gate must reject a non-stress profile instead of accepting it");

        auto stress = new SnapshotBenchmark(stressSnapshotProfile(), null, handoff).measure(
                stressSnapshotProfile, 2, 15);
        writeln(formatReport(stress));
        assert(stress.turns == stressSnapshotProfile.turns);
        assert(stress.blocks > normal.blocks);
        assert(stress.snapshotBytes > normal.snapshotBytes);
        assert(stress.buildPlusHandoff.measured);
        auto verdict = snapshotRolloutVerdict(stress);
        if (!verdict.defaultRolloutReady)
            assert(verdict.blockers == [
            SnapshotRolloutBlocker.stressBuildPlusHandoffExceedsAttemptWindow
        ], "an over-window stress cost must surface as a failed rollout criterion");
    }

    @("stress cost verdict blocks rollout when measurements are missing or over the window")
    @system unittest {
        SnapshotBenchmarkReport empty;
        empty.profile = stressSnapshotProfile.name;
        assert(snapshotRolloutVerdict(empty).blockers == [
            SnapshotRolloutBlocker.noMeasuredSamples
        ]);
        assert(!snapshotRolloutVerdict(empty).defaultRolloutReady);

        SnapshotBenchmarkReport ignored;
        ignored.measuredIterations = 5;
        ignored.buildPlusHandoff.measured = true;
        ignored.buildPlusHandoff.p95Nanos = 1_000;
        auto wrong = snapshotRolloutVerdict(ignored);
        assert(!wrong.defaultRolloutReady && wrong.blockers == [
            SnapshotRolloutBlocker.wrongProfile
        ], "an unset or non-stress profile cannot satisfy the rollout gate");

        SnapshotBenchmarkReport overWindow;
        overWindow.profile = stressSnapshotProfile.name;
        overWindow.measuredIterations = 5;
        overWindow.buildPlusHandoff.measured = true;
        overWindow.buildPlusHandoff.p95Nanos = RequiredAckTimeout.total!"nsecs";
        auto blocked = snapshotRolloutVerdict(overWindow);
        assert(!blocked.defaultRolloutReady);
        assert(
                blocked.blockers
                == [
                    SnapshotRolloutBlocker.stressBuildPlusHandoffExceedsAttemptWindow
        ]);

        overWindow.buildPlusHandoff.p95Nanos = RequiredAckTimeout.total!"nsecs" - 1;
        assert(snapshotRolloutVerdict(overWindow).defaultRolloutReady);
    }

    @("repeated injected-clock measurements repeat exactly without wall-clock sleeps")
    @system unittest {
        SnapshotBenchmark makeBenchmark() {
            long now;
            return new SnapshotBenchmark(normalSnapshotProfile(), () {
                now += 5;
                return now;
            });
        }

        auto first = makeBenchmark().measure(normalSnapshotProfile, 0, 2);
        auto second = makeBenchmark().measure(normalSnapshotProfile, 0, 2);
        assert(first.build.p50Nanos == second.build.p50Nanos);
        assert(first.build.p95Nanos == second.build.p95Nanos);
        assert(first.copy.maxNanos == second.copy.maxNanos);
        assert(first.receiver.p50Nanos == second.receiver.p50Nanos);
        assert(first.snapshotBytes == second.snapshotBytes);
    }

    @("shared-user stop and destruction ordering are recorded from the shutdown result")
    @system unittest {
        auto metrics = new OperationalMetrics;
        assert(!metrics.snapshot().hasAgentSnapshot,
                "no agent counters exist before the agent publishes a value snapshot");
        assert(metrics.snapshot().runtimeMode == AgentRuntimeMode.unknown,
                "an unobserved runtime mode keeps the unknown default");

        ShutdownResult clean;
        clean.shutdownId = "shutdown-clean";
        clean.cleanup = ShutdownCleanupKind.clean;
        clean.agentStopped = true;
        clean.backendFinalized = true;
        clean.dependents = [
            DependentRecord("main", DependentState.stopped, null),
            DependentRecord("memory-tier", DependentState.stopped, null)
        ];
        metrics.recordShutdown(clean);
        auto snapshot = metrics.snapshot();
        assert(snapshot.sharedUserStops == 1);
        assert(snapshot.agentStoppedBeforeFinalization);
        assert(snapshot.backendFinalized);
        assert(snapshot.cleanup == ShutdownCleanupKind.clean);
        assert(snapshot.dependentBarriersResolved == 2 && snapshot.dependentBarriersFailed == 0,
                "every dependent barrier must be counted, not one boolean per shutdown");
        assert(snapshot.destructionOrderViolations == 0);

        ShutdownResult unconfirmed;
        unconfirmed.shutdownId = "shutdown-unconfirmed";
        unconfirmed.cleanup = ShutdownCleanupKind.unconfirmed;
        unconfirmed.agentStopped = false;
        unconfirmed.backendFinalized = true;
        unconfirmed.exitCode = 1;
        unconfirmed.unconfirmedOwners = 2;
        unconfirmed.dependents = [
            DependentRecord("main", DependentState.failed, "lost"),
            DependentRecord("memory-tier", DependentState.stopRequested, null)
        ];
        metrics.recordShutdown(unconfirmed);
        snapshot = metrics.snapshot();
        assert(snapshot.sharedUserStops == 1, "an unresolved agent stop is not a shared-user stop");
        assert(!snapshot.agentStoppedBeforeFinalization);
        assert(snapshot.destructionOrderViolations == 1,
                "finalizing the backend without AgentStopped must be visible as a violation");
        assert(snapshot.dependentBarriersResolved == 2 && snapshot.dependentBarriersFailed == 2,
                "an unresolved and a failed dependent both count as failed barriers");
        assert(snapshot.unconfirmedOwners == 2 && snapshot.exitCode == 1);

        AgentTelemetrySnapshot agent;
        agent.agentId = "agent-shutdown";
        agent.terminals = 3;
        agent.snapshotBuilds = 2;
        metrics.recordAgentSnapshot(agent);
        snapshot = metrics.snapshot();
        assert(snapshot.hasAgentSnapshot && snapshot.agent.agentId == "agent-shutdown");
        assert(snapshot.agent.terminals == 3 && snapshot.agent.snapshotBuilds == 2,
                "the process report must expose the agent's own counters, not a parallel zero set");
        agent.terminals = 4;
        metrics.recordAgentSnapshot(agent);
        assert(metrics.snapshot().agent.terminals == 4, "the latest agent snapshot wins");
        metrics.clearAgentSnapshot();
        assert(!metrics.snapshot().hasAgentSnapshot,
                "a replacement transport must not inherit the dead incarnation's counters");

        metrics.recordRuntimeMode(AgentRuntimeMode.actor);
        metrics.observeRecovery(RecoveryStatus(agentId: "agent-shutdown", replacementAttempts: 1));
        metrics.observeRecovery(RecoveryStatus(agentId: "agent-shutdown", replacementAttempts: 1));
        metrics.observeRecovery(RecoveryStatus(agentId: "agent-shutdown", replacementAttempts: 2));
        metrics.recordReplacementFailure(2);
        snapshot = metrics.snapshot();
        assert(snapshot.restarts == 3);
        assert(snapshot.lastRestartReason == AgentRestartReason.replacementFailure);
        assert(snapshot.runtimeMode == AgentRuntimeMode.actor);

        auto realOrder = new OperationalMetrics;
        realOrder.recordReplacementFailure(1);
        realOrder.observeRecovery(RecoveryStatus(agentId: "agent-real", replacementAttempts: 1));
        snapshot = realOrder.snapshot();
        assert(snapshot.restarts == 1,
                "the host's trailing status read must not count the failed attempt again");
        assert(snapshot.lastRestartReason == AgentRestartReason.replacementFailure,
                "the trailing read must not overwrite the failure with a start");

        realOrder.observeRecovery(RecoveryStatus(agentId: "agent-real", replacementAttempts: 2));
        realOrder.recordReplacementFailure(2);
        realOrder.observeRecovery(RecoveryStatus(agentId: "agent-real", replacementAttempts: 2));
        snapshot = realOrder.snapshot();
        assert(snapshot.restarts == 3,
                "a started replacement and its failure are two events, one per attempt");
    }
}

@("host backend finalization without an owner is not a destruction-order violation")
@system unittest {
    auto metrics = new OperationalMetrics;

    ShutdownResult hostOnly;
    hostOnly.shutdownId = "shutdown-host-only";
    hostOnly.cleanup = ShutdownCleanupKind.unconfirmed;
    hostOnly.agentStopped = false;
    hostOnly.backendFinalized = false;
    hostOnly.hostFinalizedBackend = true;
    metrics.recordShutdown(hostOnly);

    auto snapshot = metrics.snapshot();
    assert(snapshot.backendFinalized,
            "a host-finalized backend is still a finalized process backend");
    assert(!snapshot.agentStoppedBeforeFinalization);
    assert(snapshot.destructionOrderViolations == 0,
            "there was no owner to violate the destruction order");
}
