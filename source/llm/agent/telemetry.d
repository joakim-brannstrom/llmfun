/// Agent-local operational counters for mailbox pressure, snapshot handshakes,
/// persistence, run outcomes and cleanup. Diagnostics only: no prompt, tool
/// argument or model body is recorded, and no counter gates a control result.
module llm.agent.telemetry;

import logger = std.logger;
import std.datetime.stopwatch : AutoStart, StopWatch;
import std.exception : collectException;

import llm.agent.attachment : SnapshotBuildInstrumentation, SnapshotBuildReport;
import llm.agent.protocol : DrainKind, ExecutionKind, PersistenceKind,
    PresentationKind, TurnTerminal;

/// Runtime observed for the main agent. `unknown` means the actor never
/// announced itself, so a reader can never mistake an unobserved value for an
/// observed one.
enum AgentRuntimeMode : ubyte {
    unknown,
    actor
}

/// Why one recovery lifecycle event was observed: a replacement attempt
/// started, or a started replacement failed. A no-start abort is not an event.
enum AgentRestartReason : ubyte {
    none,
    replacementStarted,
    replacementFailure
}

/// Why a required snapshot offer was built again.
enum SnapshotResendReason : ubyte {
    none,
    viewRejected,
    revisionMismatch,
    projectionChanged,
    ackTimeout
}

/// Monotonic nanosecond source, injectable so measurements need no wall-clock sleeps.
alias TelemetryClock = long delegate();

/// Default monotonic source backed by one stopwatch.
TelemetryClock monotonicTelemetryClock() {
    auto watch = StopWatch(AutoStart.yes);
    return () => watch.peek.total!"nsecs";
}

/// The first depth that is worth a scheduling-pressure warning; higher
/// powers of two warn once each, never repeatedly.
enum InitialDepthWarningThreshold = 64;

struct AgentTelemetrySnapshot {
    string agentId;

    size_t commandDepth;
    size_t commandHighWater;
    size_t highWaterWarnings;
    ulong agentMailboxDropped;

    size_t snapshotBuilds;
    size_t snapshotAccepts;
    size_t snapshotResends;
    size_t snapshotAckTimeouts;
    size_t snapshotExhaustions;
    ulong lastSnapshotRevision;
    ulong lastAttachmentEpoch;
    size_t snapshotBytesLast;
    size_t snapshotBytesTotal;
    long snapshotBuildNanosLast;
    long snapshotBuildNanosMax;
    size_t[SnapshotResendReason.max + 1] resendReasons;

    size_t saveAttempts;
    size_t saveFailures;
    size_t saveRetries;
    size_t saveRecoveries;
    size_t loadFailures;
    size_t quarantineFailures;
    size_t deletePartialOutcomes;

    size_t terminals;
    size_t[ExecutionKind.max + 1] executionOutcomes;
    size_t persistenceFailures;
    size_t presentationFailures;
    size_t presentationRecoveryRequired;

    size_t drains;
    size_t drainTimeouts;
    size_t drainDegraded;
    long drainNanosLast;
    size_t agentStoppedPublished;
    size_t agentStoppedMissing;
}

/// Counters are diagnostics owned by one execution strand: the owner records
/// them on its own path, and a supervisor or test samples them only after an
/// acknowledgment from that owner (the mailbox synchronization orders the read).
final class AgentTelemetry : SnapshotBuildInstrumentation {
    private {
        AgentTelemetrySnapshot counters;
        TelemetryClock clock;
        size_t[] warnedThresholds;
        size_t nextWarningThreshold = InitialDepthWarningThreshold;
        bool warningLadderExhausted;
        bool pendingSaveFailure;
        bool drainStarted;
        long drainStartedNanos;
    }

    this(string agentId, TelemetryClock clock = null) {
        counters.agentId = agentId;
        this.clock = clock is null ? monotonicTelemetryClock() : clock;
    }

    AgentTelemetrySnapshot snapshot() const {
        return counters;
    }

    /// Thresholds that produced a high-water warning, in the order crossed.
    size_t[] highWaterWarningThresholds() const {
        return warnedThresholds.dup;
    }

    override void observeSnapshotBuild(SnapshotBuildReport report) {
        counters.agentId = report.agentId;
        ++counters.snapshotBuilds;
        counters.lastSnapshotRevision = report.projectionRevision;
        counters.lastAttachmentEpoch = report.attachmentEpoch;
        counters.snapshotBytesLast = report.projectedBytes;
        counters.snapshotBytesTotal += report.projectedBytes;
        counters.snapshotBuildNanosLast = report.buildNanos;
        if (report.buildNanos > counters.snapshotBuildNanosMax)
            counters.snapshotBuildNanosMax = report.buildNanos;
    }

    void recordSnapshotAccepted() {
        ++counters.snapshotAccepts;
    }

    void recordSnapshotResend(SnapshotResendReason reason) {
        ++counters.snapshotResends;
        ++counters.resendReasons[reason];
    }

    void recordSnapshotAckTimeout() {
        ++counters.snapshotAckTimeouts;
    }

    void recordSnapshotExhausted() {
        ++counters.snapshotExhaustions;
    }

    /// Sample the agent's own command queue at a handler or step boundary.
    void observeMailbox(size_t depth, ulong dropped) {
        counters.commandDepth = depth;
        counters.agentMailboxDropped = dropped;
        if (depth > counters.commandHighWater)
            counters.commandHighWater = depth;
        while (!warningLadderExhausted && depth >= nextWarningThreshold) {
            const threshold = nextWarningThreshold;
            warnedThresholds ~= threshold;
            ++counters.highWaterWarnings;
            logger.warningf("agent %s command mailbox depth %s crossed %s;"
                    ~ " the control mailbox is unbounded, so this is scheduling pressure, not a drop policy",
                    counters.agentId, depth, threshold).collectException;
            if (threshold > size_t.max / 2) {
                warningLadderExhausted = true;
                break;
            }
            nextWarningThreshold = threshold * 2;
        }
    }

    void recordSaveOutcome(PersistenceKind kind) {
        if (kind == PersistenceKind.noOp)
            return;
        ++counters.saveAttempts;
        if (pendingSaveFailure)
            ++counters.saveRetries;
        if (kind == PersistenceKind.error) {
            ++counters.saveFailures;
            pendingSaveFailure = true;
            return;
        }
        if (pendingSaveFailure)
            ++counters.saveRecoveries;
        pendingSaveFailure = false;
    }

    void recordLoadFailure() {
        ++counters.loadFailures;
    }

    /// A corrupt session was left at its original path and a fresh one opened.
    void recordQuarantineFailure() {
        ++counters.quarantineFailures;
    }

    /// The activated successor stands while old-file deletion stayed unconfirmed.
    void recordDeletePartialOutcome() {
        ++counters.deletePartialOutcomes;
    }

    void recordTerminal(TurnTerminal terminal) {
        ++counters.terminals;
        ++counters.executionOutcomes[terminal.execution.kind];
        if (terminal.persistence.kind == PersistenceKind.error)
            ++counters.persistenceFailures;
        if (terminal.presentation.kind == PresentationKind.failure)
            ++counters.presentationFailures;
        if (terminal.presentation.kind == PresentationKind.recoveryRequired)
            ++counters.presentationRecoveryRequired;
    }

    void beginDrain() {
        drainStarted = true;
        drainStartedNanos = clock();
    }

    void recordDrain(DrainKind kind) {
        ++counters.drains;
        if (kind != DrainKind.success)
            ++counters.drainDegraded;
        if (drainStarted) {
            counters.drainNanosLast = clock() - drainStartedNanos;
            drainStarted = false;
        }
    }

    void recordDrainTimeout() {
        ++counters.drainTimeouts;
    }

    void recordAgentStopped(bool published) {
        if (published)
            ++counters.agentStoppedPublished;
        else
            ++counters.agentStoppedMissing;
    }
}
