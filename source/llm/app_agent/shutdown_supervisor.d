/// Correlates application shutdown barriers before process backend and actor-system teardown.
/// Unconfirmed owners are reported without granting the root authority to destroy them.
/// Cooperative external work can delay resolution, and no watchdog claims graceful cleanup.
module llm.app_agent.shutdown_supervisor;

import logger = std.logger;
import core.atomic : atomicFetchAdd;
import std.conv : text;
import std.exception : collectException;

import llm.agent.protocol : AgentStopped, CommandResult, CommandResultKind,
    DependentUserStopped, DrainKind, HostDone, PersistenceKind;
import llm.composition_services : CompositionServices, mainAgentDependentId;
import llm.rag.access : DependentRecord, DependentState;
import my.actor : DownMsg, WeakAddress;

enum ShutdownCleanupKind : ubyte {
    clean,
    degraded,
    unconfirmed
}

struct ShutdownResult {
    string shutdownId;
    int exitCode;
    ShutdownCleanupKind cleanup;
    AgentStopped agent;
    bool hostDone;
    bool agentStopped;
    /// True when the host finalized the process backend because it never
    /// composed a root that could own that finalization.
    bool hostFinalizedBackend;
    /// True when the composed root's dependent barriers finalized the backend.
    bool backendFinalized;
    bool finalStateWritten;
    bool actorSystemTeardownPermitted;
    bool poolFinishPermitted;
    size_t unconfirmedOwners;
    size_t unconfirmedIncarnations;
    string[] previousIncarnationFailures;
    DependentRecord[] dependents;
    string[] errors;
}

interface ShutdownSupervisorHost {
    void cancelDeferredWork();
    void interruptAgent();
    string requestShutdown(string reason);
    void writeFinalState(string shutdownId);
    void complete(ShutdownResult result);
}

private struct WatchedDependent {
    string userId;
    WeakAddress source;
}

private struct UnconfirmedIncarnation {
    string agentId;
    WeakAddress source;
    string error;
}

private shared ulong unavailableShutdownSequence;

final class ShutdownSupervisor {
    private {
        CompositionServices services;
        ShutdownSupervisorHost host;
        string shutdownId_;
        string reason;
        int exitCode;
        string[] errors;
        bool[string] dependentReplies;
        WatchedDependent[] watchedDependents;
        WeakAddress agentSource;
        AgentStopped agentOutcome;
        UnconfirmedIncarnation[] previousIncarnations;
        bool exiting_;
        bool hostDone_;
        bool agentResolved;
        bool agentStopped_;
        bool unconfirmed_;
        bool dependentStopsRequested;
        bool rootAttempted;
        bool finalStateWritten;
        bool completed_;
    }

    this(CompositionServices services, ShutdownSupervisorHost host)
    in (host !is null) {
        this.services = services;
        this.host = host;
    }

    string begin(string reason, int exitCode) {
        if (exiting_)
            return shutdownId_;
        exiting_ = true;
        this.reason = reason.idup;
        this.exitCode = exitCode;
        shutdownId_ = text("unavailable-shutdown-",
                atomicFetchAdd(unavailableShutdownSequence, 1) + 1);
        if (services is null)
            recordError("composition services are unavailable; resource closure is unconfirmed");

        try
            host.cancelDeferredWork();
        catch (Exception e)
            recordError("host deferred-work cancellation failed: " ~ e.msg);
        try
            host.interruptAgent();
        catch (Exception e)
            recordError("immediate agent interrupt failed: " ~ e.msg);

        string requestedId;
        try
            requestedId = host.requestShutdown(reason);
        catch (Exception e)
            recordError("agent Shutdown delivery failed: " ~ e.msg);
        if (requestedId.length) {
            shutdownId_ = requestedId.idup;
        } else {
            recordError("agent Shutdown could not be submitted; commit and drain are unconfirmed");
            resolveAgentUnconfirmed("agent is unavailable for Shutdown");
        }
        return shutdownId_;
    }

    string shutdownId() const @safe nothrow {
        return shutdownId_;
    }

    bool exiting() const @safe nothrow {
        return exiting_;
    }

    bool completed() const @safe nothrow {
        return completed_;
    }

    void watchAgent(WeakAddress source)
    in (!source.empty) {
        agentSource = source;
    }

    void watchDependent(string userId, WeakAddress source)
    in (userId.length > 0)
    in (!source.empty) {
        foreach (ref watched; watchedDependents) {
            if (watched.userId == userId || watched.source == source) {
                watched = WatchedDependent(userId.idup, source);
                return;
            }
        }
        watchedDependents ~= WatchedDependent(userId.idup, source);
    }

    bool watches(WeakAddress source) {
        if (source.empty)
            return false;
        if (!agentSource.empty && source == agentSource)
            return true;
        foreach (watched; watchedDependents) {
            if (source == watched.source)
                return true;
        }
        return false;
    }

    bool handlesDown(DownMsg message) {
        return exiting_ && watches(message.source);
    }

    bool isResolvedDependent(WeakAddress source) {
        if (services is null || source.empty)
            return false;
        foreach (watched; watchedDependents) {
            if (source == watched.source)
                return services.dependents.terminalOutcome(watched.userId).userId.length > 0;
        }
        return false;
    }

    void hostDone(HostDone message) {
        if (!current(message.shutdownId) || hostDone_)
            return;
        hostDone_ = true;
        if (message.result.kind != CommandResultKind.succeeded)
            recordError("host completion failed: " ~ message.result.error);
        progress();
    }

    void agentStopped(AgentStopped message) {
        if (!current(message.shutdownId) || agentResolved)
            return;
        agentResolved = true;
        agentStopped_ = true;
        agentOutcome = ownedAgentOutcome(message);
        if (agentOutcome.commitOutcome.kind == PersistenceKind.error)
            recordError("agent shutdown commit failed: " ~ agentOutcome.commitOutcome.error);
        if (agentOutcome.drainOutcome.kind != DrainKind.success)
            recordError("agent shutdown drain degraded: " ~ agentOutcome.drainOutcome.error);
        recordMainStopped();
        requestRemainingStops();
        progress();
    }

    void dependentStopped(DependentUserStopped message) {
        if (!current(message.shutdownId) || services is null)
            return;
        if (message.result.kind == CommandResultKind.accepted || message.userId in dependentReplies)
            return;
        try {
            if (message.result.kind == CommandResultKind.succeeded)
                services.dependents.recordStopped(message.userId);
            else
                services.dependents.recordFailure(message.userId, message.result.error.length
                        ? message.result.error : "dependent stop failed");
        } catch (Exception e) {
            recordError("dependent completion rejected for " ~ message.userId ~ ": " ~ e.msg);
            try
                services.dependents.recordFailure(message.userId,
                        "dependent completion was rejected: " ~ e.msg);
            catch (Exception failure)
                recordError(
                        "dependent rejection could not be recorded for "
                        ~ message.userId ~ ": " ~ failure.msg);
        }
        acceptDependentOutcome(services.dependents.terminalOutcome(message.userId));
        progress();
    }

    void dependentRegistryStopped(DependentRecord outcome) {
        acceptDependentOutcome(outcome);
        progress();
    }

    void dependentsChanged() {
        progress();
    }

    private void acceptDependentOutcome(DependentRecord outcome) {
        if (services is null || outcome.userId.length == 0)
            return;
        const currentOutcome = services.dependents.terminalOutcome(outcome.userId);
        if (currentOutcome.userId != outcome.userId
                || currentOutcome.state != outcome.state || currentOutcome.error != outcome.error)
            return;
        dependentReplies[outcome.userId] = true;
        if (outcome.state == DependentState.failed)
            recordError("dependent " ~ outcome.userId ~ " stopped with failure: " ~ outcome.error);
    }

    void onDown(DownMsg message) {
        if (!handlesDown(message))
            return;
        if (!agentSource.empty && message.source == agentSource) {
            if (!agentResolved)
                resolveAgentUnconfirmed("agent Down arrived without AgentStopped");
            return;
        }
        foreach (watched; watchedDependents) {
            if (message.source != watched.source || watched.userId in dependentReplies)
                continue;
            auto outcome = services is null ? DependentRecord.init
                : services.dependents.terminalOutcome(watched.userId);
            if (outcome.userId.length == 0) {
                unconfirmed_ = true;
                recordError(
                        "dependent " ~ watched.userId
                        ~ " terminated without a final-operation acknowledgment");
                if (services !is null) {
                    try
                        services.dependents.recordFailure(watched.userId,
                                "dependent Down arrived without a terminal owner outcome");
                    catch (Exception e)
                        recordError("dependent Down could not be recorded: " ~ e.msg);
                    outcome = services.dependents.terminalOutcome(watched.userId);
                }
            }
            acceptDependentOutcome(outcome);
            break;
        }
        progress();
    }

    void previousIncarnationUnconfirmed(string agentId, WeakAddress source, string error) {
        foreach (ref previous; previousIncarnations) {
            if (previous.source != source)
                continue;
            if (previous.error != error) {
                previous.error = error.idup;
                recordError(text("previous agent incarnation ", previous.agentId,
                        " closure is unconfirmed: ", previous.error));
            }
            return;
        }
        auto previous = UnconfirmedIncarnation(agentId.idup, source, error.idup);
        previousIncarnations ~= previous;
        unconfirmed_ = true;
        recordError(text("previous agent incarnation ", previous.agentId,
                " commit, drain and owner closure are unconfirmed: ", previous.error));
    }

    void agentUnavailable(string error) {
        if (exiting_ && !agentResolved)
            resolveAgentUnconfirmed(error);
    }

    ShutdownResult snapshot() {
        return makeResult();
    }

    private bool current(string candidate) const {
        return exiting_ && !completed_ && candidate == shutdownId_;
    }

    private static AgentStopped ownedAgentOutcome(AgentStopped value) {
        value.shutdownId = value.shutdownId.idup;
        value.commitOutcome.error = value.commitOutcome.error.idup;
        value.drainOutcome.error = value.drainOutcome.error.idup;
        return value;
    }

    private void resolveAgentUnconfirmed(string error) {
        if (agentResolved || completed_)
            return;
        agentResolved = true;
        unconfirmed_ = true;
        agentOutcome.shutdownId = shutdownId_.idup;
        agentOutcome.commitOutcome.kind = PersistenceKind.error;
        agentOutcome.commitOutcome.error = "commit was not confirmed";
        agentOutcome.commitOutcome.dirty = true;
        agentOutcome.drainOutcome.kind = DrainKind.unconfirmed;
        agentOutcome.drainOutcome.error = "drain was not confirmed";
        recordError(error);
        if (services !is null) {
            try
                services.dependents.recordFailure(mainAgentDependentId, error);
            catch (Exception e)
                recordError("unconfirmed main-agent closure could not be recorded: " ~ e.msg);
        }
        requestRemainingStops();
        progress();
    }

    private void recordMainStopped() {
        if (services is null)
            return;
        try
            services.dependents.recordStopped(mainAgentDependentId);
        catch (Exception e) {
            unconfirmed_ = true;
            recordError("main-agent owner closure is unconfirmed: " ~ e.msg);
            try
                services.dependents.recordFailure(mainAgentDependentId, e.msg);
            catch (Exception failure)
                recordError("main-agent closure failure could not be recorded: " ~ failure.msg);
        }
    }

    private void requestRemainingStops() {
        if (!agentResolved || dependentStopsRequested || services is null)
            return;
        dependentStopsRequested = true;
        try
            services.beginFinalDestruction(shutdownId_);
        catch (Exception e)
            recordError("dependent stop requests degraded: " ~ e.msg);
    }

    private void progress() {
        if (!exiting_ || completed_ || !hostDone_ || !agentResolved || rootAttempted)
            return;
        if (services !is null && !services.dependentBarriersResolved())
            return;
        rootAttempted = true;

        size_t outstanding;
        if (services is null) {
            unconfirmed_ = true;
        } else {
            outstanding = services.outstandingOwnerClosures();
            if (outstanding != 0 || previousIncarnations.length != 0) {
                unconfirmed_ = true;
                if (outstanding != 0)
                    recordError(text(outstanding,
                            " RAG owner-close acknowledgments remain unresolved; backend finalization was skipped"));
                if (previousIncarnations.length != 0)
                    recordError(text(previousIncarnations.length,
                            " previous agent incarnation owners remain unresolved; backend finalization was skipped"));
            } else {
                try {
                    if (!services.dependentBarriersClean())
                        services.allowDegradedFinalization(
                                "one or more dependent final-operation outcomes failed or were unconfirmed");
                    services.destroyAfterBarriers();
                } catch (Exception e)
                    recordError("composition-root finalization failed: " ~ e.msg);
            }
        }

        try {
            host.writeFinalState(shutdownId_);
            finalStateWritten = true;
        } catch (Exception e)
            recordError("final global-state write failed: " ~ e.msg);

        completed_ = true;
        auto result = makeResult();
        try
            host.complete(result);
        catch (Exception e)
            logger.errorf("shutdown %s completion delivery failed: %s",
                    shutdownId_, e.msg).collectException;
    }

    private ShutdownResult makeResult() {
        ShutdownResult result;
        result.shutdownId = shutdownId_.idup;
        result.exitCode = exitCode;
        result.cleanup = unconfirmed_ ? ShutdownCleanupKind.unconfirmed
            : (errors.length ? ShutdownCleanupKind.degraded : ShutdownCleanupKind.clean);
        result.agent = ownedAgentOutcome(agentOutcome);
        result.hostDone = hostDone_;
        result.agentStopped = agentStopped_;
        result.backendFinalized = services !is null && services.backendFinalized();
        result.finalStateWritten = finalStateWritten;
        result.actorSystemTeardownPermitted = completed_;
        result.poolFinishPermitted = completed_;
        result.unconfirmedOwners = (services is null
                ? 0 : services.outstandingOwnerClosures()) + previousIncarnations.length;
        result.unconfirmedIncarnations = previousIncarnations.length;
        foreach (previous; previousIncarnations)
            result.previousIncarnationFailures ~= text(previous.agentId.idup,
                    ": ", previous.error.idup);
        result.dependents = services is null ? null : services.snapshot();
        foreach (error; errors)
            result.errors ~= error.idup;
        return result;
    }

    private void recordError(string error) {
        if (error.length == 0)
            error = "unspecified shutdown failure";
        foreach (existing; errors) {
            if (existing == error)
                return;
        }
        errors ~= error.idup;
        logger.errorf("shutdown %s degraded: %s", shutdownId_, error).collectException;
    }
}
