/// Process-level operational sampling for the real agent and view mailboxes,
/// the shared-user stop and destruction order, the observed runtime mode and
/// the replacement count.
/// Values are diagnostics: a sampled send is never treated as a delivered one.
module llm.app_agent.operational_metrics;

import logger = std.logger;
import std.exception : collectException;

import llm.agent.telemetry : AgentRestartReason, AgentRuntimeMode, AgentTelemetrySnapshot;
import llm.app_agent.recovery_supervisor : RecoveryStatus;
import llm.app_agent.shutdown_supervisor : ShutdownCleanupKind, ShutdownResult;
import llm.rag.access : DependentState;
import my.actor : MailboxSample, WeakAddress;

/// Accumulated pressure of one real mailbox. Three states are visible without
/// guessing: `!available && samples == 0` was never sampled, `available &&
/// !stale` is a current reading, and `stale` keeps the last real reading after
/// the address closed, was released or could not be read.
struct MailboxPressureSample {
    /// True once a reading was taken from a live address.
    bool available;
    /// True when the last real reading could not be refreshed; never set
    /// before the first reading.
    bool stale;
    size_t samples;
    size_t depth;
    size_t highWater;
    size_t bound;
    ulong dropped;

    /// True when the sampled mailbox enforced a bounded queue, so a drop
    /// counter of zero actually means "nothing was dropped".
    bool bounded() const @safe pure nothrow @nogc {
        return bound != 0;
    }
}

struct OperationalSnapshot {
    /// Last value snapshot published by the current agent incarnation; false
    /// until it reports one and false again when a replacement transport
    /// installs, so no counter is reported as an observed zero or stale
    /// incarnation data.
    AgentTelemetrySnapshot agent;
    bool hasAgentSnapshot;
    MailboxPressureSample agentMailbox;
    MailboxPressureSample tuiMailbox;
    AgentRuntimeMode runtimeMode;
    size_t restarts;
    AgentRestartReason lastRestartReason;
    size_t sharedUserStops;
    bool agentStoppedBeforeFinalization;
    size_t dependentBarriersResolved;
    size_t dependentBarriersFailed;
    size_t destructionOrderViolations;
    /// True when the composed owner or the no-owner host finalized the process backend.
    bool backendFinalized;
    ShutdownCleanupKind cleanup;
    int exitCode;
    size_t unconfirmedOwners;
}

/// Samples addresses without sending to them, adopts the agent's own value
/// snapshots, and records process facts the agent cannot observe from its own
/// execution strand.
final class OperationalMetrics {
    private {
        AgentTelemetrySnapshot agent_;
        bool hasAgentSnapshot_;
        MailboxPressureSample agentMailbox;
        MailboxPressureSample tuiMailbox;
        AgentRuntimeMode runtimeMode;
        size_t restarts;
        AgentRestartReason lastRestartReason;
        size_t sharedUserStops;
        bool agentStoppedBeforeFinalization;
        size_t dependentBarriersResolved;
        size_t dependentBarriersFailed;
        size_t destructionOrderViolations;
        bool backendFinalized;
        ShutdownCleanupKind cleanup;
        int exitCode;
        size_t unconfirmedOwners;
        size_t observedReplacementAttempts;
    }

    /// Adopts the agent's own counters so the process report and the agent
    /// report describe the same measurements.
    void recordAgentSnapshot(AgentTelemetrySnapshot snapshot) {
        agent_ = snapshot;
        hasAgentSnapshot_ = true;
    }

    void recordRuntimeMode(AgentRuntimeMode mode) {
        runtimeMode = mode;
    }

    /// Records one recovery lifecycle event. A started replacement and a
    /// failure after it started are distinct events; an abort with no started
    /// replacement is not a restart.
    void recordRestart(AgentRestartReason reason) {
        ++restarts;
        lastRestartReason = reason;
    }

    /// Records each newly started replacement attempt once, whatever the
    /// caller samples the supervisor status at.
    void observeRecovery(in RecoveryStatus status) {
        if (status.replacementAttempts <= observedReplacementAttempts)
            return;
        observedReplacementAttempts = status.replacementAttempts;
        recordRestart(AgentRestartReason.replacementStarted);
    }

    /// A replacement attempt failed: either spawn/install never produced a
    /// live actor, or a started replacement later failed. The attempt is
    /// marked observed so the host's trailing status read cannot count the
    /// same attempt again or overwrite the failure reason.
    void recordReplacementFailure(size_t attempt) {
        recordRestart(AgentRestartReason.replacementFailure);
        if (attempt > observedReplacementAttempts)
            observedReplacementAttempts = attempt;
    }

    /// Drops the adopted agent snapshot when a new incarnation's transport is
    /// installed, so a replacement cannot report the dead incarnation's
    /// counters as current.
    void clearAgentSnapshot() {
        agent_ = AgentTelemetrySnapshot.init;
        hasAgentSnapshot_ = false;
    }

    /// Samples the main agent and view mailboxes; a closed, released or
    /// unreadable address keeps the last real reading and is marked stale
    /// instead of being reported as a fresh empty measurement.
    void sample(WeakAddress agentAddress, WeakAddress tuiAddress) {
        agentMailbox = sampleMailbox(agentAddress, agentMailbox);
        tuiMailbox = sampleMailbox(tuiAddress, tuiMailbox);
    }

    /// Records the shutdown outcome and checks the required destruction order:
    /// composed-root backend finalization only after the agent reported
    /// AgentStopped. A no-owner host finalization is a different process fact.
    void recordShutdown(in ShutdownResult result) {
        if (result.agentStopped)
            ++sharedUserStops;
        agentStoppedBeforeFinalization = result.agentStopped;
        backendFinalized = result.backendFinalized || result.hostFinalizedBackend;
        cleanup = result.cleanup;
        exitCode = result.exitCode;
        unconfirmedOwners = result.unconfirmedOwners;
        foreach (dependent; result.dependents) {
            if (dependent.state == DependentState.stopped)
                ++dependentBarriersResolved;
            else
                ++dependentBarriersFailed;
        }
        if (result.backendFinalized && !result.agentStopped)
            ++destructionOrderViolations;
    }

    OperationalSnapshot snapshot() const {
        OperationalSnapshot result;
        result.agent = agent_;
        result.hasAgentSnapshot = hasAgentSnapshot_;
        result.agentMailbox = agentMailbox;
        result.tuiMailbox = tuiMailbox;
        result.runtimeMode = runtimeMode;
        result.restarts = restarts;
        result.lastRestartReason = lastRestartReason;
        result.sharedUserStops = sharedUserStops;
        result.agentStoppedBeforeFinalization = agentStoppedBeforeFinalization;
        result.dependentBarriersResolved = dependentBarriersResolved;
        result.dependentBarriersFailed = dependentBarriersFailed;
        result.destructionOrderViolations = destructionOrderViolations;
        result.backendFinalized = backendFinalized;
        result.cleanup = cleanup;
        result.exitCode = exitCode;
        result.unconfirmedOwners = unconfirmedOwners;
        return result;
    }

    private static MailboxPressureSample sampleMailbox(WeakAddress address,
            MailboxPressureSample previous) {
        if (address.empty) {
            markStale(previous);
            return previous;
        }
        MailboxSample sample;
        try
            sample = address.mailboxSample;
        catch (Exception e) {
            logger.errorf("mailbox pressure sample failed: %s", e.msg).collectException;
            markStale(previous);
            return previous;
        }
        if (!sample.available) {
            markStale(previous);
            return previous;
        }
        previous.available = true;
        previous.stale = false;
        ++previous.samples;
        previous.depth = sample.depth;
        previous.bound = sample.bound;
        previous.dropped = sample.dropped;
        if (sample.depth > previous.highWater)
            previous.highWater = sample.depth;
        return previous;
    }

    /// A kept reading is stale only when one exists: an address that was never
    /// sampled stays visibly unsampled instead of reading as out of date.
    private static void markStale(ref MailboxPressureSample previous) {
        if (previous.samples != 0)
            previous.stale = true;
    }
}
