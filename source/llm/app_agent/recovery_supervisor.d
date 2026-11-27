/// Supervises one no-replay replacement of the primary agent after unexpected death.
/// Replacement factories receive only live root services and acknowledged bootstrap state.
module llm.app_agent.recovery_supervisor;

import logger = std.logger;
import core.atomic : atomicFetchAdd;
import std.conv : text, to;
import std.exception : collectException;

import llm.agent.actor : AgentBootstrap, AgentBootstrapFailed, AgentBootstrapReady;
import llm.agent.protocol : AgentLifecycleState, AttachmentUnavailable;
import llm.agent.session_controller : ownedSessionSnapshot;
import llm.agent.session_port : SessionMetaSnapshot;
import llm.composition_services : CompositionServices;
import my.actor : DownMsg, WeakAddress, monitor;
import my.actor.common : SystemError;

enum RecoveryRole : ubyte {
    primaryAgent,
    tui,
    otherWorker
}

enum RecoveryAction : ubyte {
    unhandled,
    consumed,
    replacementStarted,
    tuiFailure,
    workerFailure,
    terminalFailure
}

struct RecoveryIncident {
    string agentId;
    WeakAddress source;
    size_t deathNumber;
    bool repeatedDeath;
    string reason;
}

struct RecoveryReplacementRequest {
    AgentBootstrap bootstrap;
    CompositionServices services;
    string previousAgentId;
    WeakAddress previousSource;
    size_t attempt;
}

struct RecoveryReplacement {
    WeakAddress address;
    string agentId;
    ulong attachmentEpoch;
    size_t attempt;
}

struct RecoveryReady {
    RecoveryReplacement replacement;
    AgentLifecycleState state;
    SessionMetaSnapshot session;
    string error;
}

struct RecoveryFailure {
    string agentId;
    WeakAddress source;
    string error;
    bool repeatedDeath;
    bool bootstrapFailed;
    /// Replacement attempt this failure belongs to; 0 when no attempt started.
    size_t attempt;
}

struct RecoveryStatus {
    string agentId;
    WeakAddress source;
    ulong attachmentEpoch;
    size_t replacementAttempts;
    bool exiting;
    bool inputBlocked;
    bool awaitingBootstrap;
    bool awaitingView;
    bool viewAccepted;
}

interface RecoveryReplacementFactory {
    RecoveryReplacement spawn(RecoveryReplacementRequest request);
}

interface RecoveryHost {
    AgentBootstrap acknowledgedRecoveryBootstrap(string newAgentId);
    void recoveryWorkLost(RecoveryIncident incident);
    void recoveryPipelineStop(RecoveryIncident incident);
    void recoveryDisplayInvalidated(RecoveryIncident incident);
    void recoveryOwnerUnconfirmed(RecoveryIncident incident);
    void recoveryUnavailable(RecoveryIncident incident);
    void recoveryInstall(RecoveryReplacement replacement);
    void recoveryPrepareView(RecoveryReady ready);
    void recoveryUnlock(RecoveryReady ready);
    void recoveryViewLost(AttachmentUnavailable outcome);
    void recoveryAbort(RecoveryFailure failure);
}

private struct MonitoredRecoveryActor {
    WeakAddress source;
    RecoveryRole role;
}

private shared ulong recoveryIdentitySequence;

final class RecoverySupervisor {
    private {
        CompositionServices services_;
        RecoveryReplacementFactory factory_;
        RecoveryHost host_;
        WeakAddress monitorOwner_;
        MonitoredRecoveryActor[] monitored;
        RecoveryReplacement current;
        RecoveryReady loaded;
        bool hasCurrent;
        bool hasLoaded;
        bool exiting_;
        bool inputBlocked_;
        bool awaitingBootstrap_;
        bool awaitingView_;
        bool viewAccepted_;
        size_t replacementAttempts_;
    }

    this(CompositionServices services, RecoveryReplacementFactory factory,
            RecoveryHost host, WeakAddress monitorOwner = WeakAddress.init)
    in (services !is null)
    in (host !is null) {
        services_ = services;
        factory_ = factory;
        host_ = host;
        monitorOwner_ = monitorOwner;
    }

    void watchPrimary(string agentId, WeakAddress source, ulong attachmentEpoch = 0)
    in (agentId.length > 0)
    in (!source.empty) {
        current.agentId = agentId;
        current.address = source;
        current.attachmentEpoch = attachmentEpoch;
        current.attempt = replacementAttempts_;
        hasCurrent = true;
        monitorRole(source, RecoveryRole.primaryAgent);
    }

    void watchTui(WeakAddress source)
    in (!source.empty) {
        monitorRole(source, RecoveryRole.tui);
    }

    void watchWorker(WeakAddress source)
    in (!source.empty) {
        monitorRole(source, RecoveryRole.otherWorker);
    }

    bool watches(WeakAddress source) {
        RecoveryRole role;
        return roleFor(source, role);
    }

    void beginExit() @safe nothrow {
        exiting_ = true;
        inputBlocked_ = true;
    }

    RecoveryStatus status() {
        RecoveryStatus result;
        if (hasCurrent) {
            result.agentId = current.agentId;
            result.source = current.address;
            result.attachmentEpoch = current.attachmentEpoch;
        }
        result.replacementAttempts = replacementAttempts_;
        result.exiting = exiting_;
        result.inputBlocked = inputBlocked_;
        result.awaitingBootstrap = awaitingBootstrap_;
        result.awaitingView = awaitingView_;
        result.viewAccepted = viewAccepted_;
        return result;
    }

    RecoveryAction onDown(DownMsg message) {
        RecoveryRole role;
        if (!roleFor(message.source, role))
            return RecoveryAction.unhandled;
        if (exiting_)
            return RecoveryAction.consumed;
        final switch (role) {
        case RecoveryRole.tui:
            return RecoveryAction.tuiFailure;
        case RecoveryRole.otherWorker:
            return RecoveryAction.workerFailure;
        case RecoveryRole.primaryAgent:
            break;
        }
        if (!hasCurrent || message.source != current.address)
            return RecoveryAction.consumed;

        auto incident = RecoveryIncident(current.agentId, current.address,
                replacementAttempts_ + 1, replacementAttempts_ != 0,
                text("observed actor Down (", message.reason.to!string,
                    "); AgentStopped, commit and drain are unconfirmed"));
        inputBlocked_ = true;
        awaitingBootstrap_ = false;
        awaitingView_ = false;
        viewAccepted_ = false;
        hasLoaded = false;

        const safetyError = loseDeadIncarnation(incident);
        if (safetyError.length != 0) {
            abort(RecoveryFailure(incident.agentId, incident.source,
                    safetyError, incident.repeatedDeath, false, 0));
            return RecoveryAction.terminalFailure;
        }
        if (message.reason == SystemError.none) {
            abort(RecoveryFailure(incident.agentId, incident.source,
                    "primary agent exited without host shutdown; no replacement is permitted; "
                    ~ "commit, drain and old-owner closure are unconfirmed", false, false, 0));
            return RecoveryAction.terminalFailure;
        }
        if (incident.repeatedDeath) {
            abort(RecoveryFailure(incident.agentId, incident.source,
                    "second unexpected primary-agent death; no further replacement is permitted; "
                    ~ "commit, drain and old-owner closure are unconfirmed", true, false, 0));
            return RecoveryAction.terminalFailure;
        }

        ++replacementAttempts_;
        auto replacementId = nextIdentity(current.agentId, "recovery");
        auto failure = RecoveryFailure(current.agentId, current.address, null,
                false, true, replacementAttempts_);
        RecoveryReplacement replacement;
        try {
            if (factory_ is null)
                throw new Exception("no live primary-agent replacement factory is configured");
            RecoveryReplacementRequest request;
            request.bootstrap = host_.acknowledgedRecoveryBootstrap(replacementId);
            request.bootstrap.agentId = replacementId;
            request.services = services_;
            request.previousAgentId = current.agentId;
            request.previousSource = current.address;
            request.attempt = replacementAttempts_;
            replacement = factory_.spawn(request);
            replacement.agentId = replacementId;
            replacement.attachmentEpoch = nextEpoch();
            replacement.attempt = replacementAttempts_;
            if (replacement.address.empty || replacement.address == current.address)
                throw new Exception(
                        "replacement factory did not return a distinct live actor address");
        } catch (Exception e) {
            failure.error = "primary-agent replacement bootstrap failed: " ~ e.msg;
            abort(failure);
            return RecoveryAction.terminalFailure;
        }

        current = replacement;
        hasCurrent = true;
        monitorRole(replacement.address, RecoveryRole.primaryAgent);
        awaitingBootstrap_ = true;
        try
            host_.recoveryInstall(replacement);
        catch (Exception e) {
            failure.agentId = replacement.agentId;
            failure.source = replacement.address;
            failure.error = "replacement transport or subscription setup failed: " ~ e.msg;
            abort(failure);
            return RecoveryAction.terminalFailure;
        }
        return RecoveryAction.replacementStarted;
    }

    bool replacementReady(AgentBootstrapReady message) {
        if (!hasCurrent || !awaitingBootstrap_ || message.agentId != current.agentId)
            return false;
        awaitingBootstrap_ = false;
        auto ready = RecoveryReady(current, message.state,
                ownedSessionSnapshot(message.session), message.error);
        if ((message.state != AgentLifecycleState.waiting
                && message.state != AgentLifecycleState.blocked)
                || (message.error.length != 0 && message.state != AgentLifecycleState.blocked)) {
            abort(RecoveryFailure(current.agentId, current.address,
                    "replacement did not reach a stable stopped/resumable state: " ~ (message.error.length
                    ? message.error : message.state.to!string), false, true, current.attempt));
            return true;
        }
        loaded = ready;
        hasLoaded = true;
        awaitingView_ = true;
        try
            host_.recoveryPrepareView(ready);
        catch (Exception e) {
            abort(RecoveryFailure(current.agentId, current.address,
                    "replacement view preparation failed: " ~ e.msg, false, true, current.attempt));
        }
        return true;
    }

    bool replacementFailed(AgentBootstrapFailed message) {
        if (!hasCurrent || viewAccepted_ || message.agentId != current.agentId)
            return false;
        awaitingBootstrap_ = false;
        awaitingView_ = false;
        abort(RecoveryFailure(current.agentId, current.address,
                "replacement bootstrap failed: " ~ message.error, false, true, current.attempt));
        return true;
    }

    bool rejectReplacementView(AttachmentUnavailable outcome) {
        if (!hasCurrent || !awaitingView_ || viewAccepted_ || exiting_
                || outcome.agentId != current.agentId
                || outcome.attachmentEpoch != current.attachmentEpoch)
            return false;
        abort(RecoveryFailure(current.agentId, current.address, (outcome.error.length ? outcome.error
                : "replacement complete snapshot was not accepted"), false, true, current.attempt));
        return true;
    }

    bool currentViewLost(AttachmentUnavailable outcome) {
        if (!hasCurrent || !viewAccepted_ || exiting_ || outcome.agentId != current.agentId
                || outcome.attachmentEpoch != current.attachmentEpoch)
            return false;
        inputBlocked_ = true;
        viewAccepted_ = false;
        hasLoaded = false;
        try
            host_.recoveryViewLost(outcome);
        catch (Exception e) {
            if (!exiting_)
                abort(RecoveryFailure(current.agentId, current.address,
                        "current replacement view loss could not start termination: " ~ e.msg,
                        false, false, current.attempt));
        }
        return true;
    }

    bool acceptRecoveredSnapshot(string agentId, ulong attachmentEpoch) {
        if (!hasCurrent || !hasLoaded || !awaitingView_ || viewAccepted_ || agentId != current.agentId
                || attachmentEpoch == 0 || attachmentEpoch != current.attachmentEpoch || exiting_)
            return false;
        auto accepted = loaded;
        try
            host_.recoveryUnlock(accepted);
        catch (Exception e) {
            inputBlocked_ = true;
            abort(RecoveryFailure(current.agentId, current.address,
                    "fresh replacement snapshot was accepted but input unlock failed: " ~ e.msg,
                    false, true, current.attempt));
            return false;
        }
        awaitingView_ = false;
        viewAccepted_ = true;
        inputBlocked_ = false;
        return true;
    }

    private void monitorRole(WeakAddress source, RecoveryRole role) {
        foreach (ref entry; monitored) {
            if (entry.source == source) {
                entry.role = role;
                return;
            }
        }
        monitored ~= MonitoredRecoveryActor(source, role);
        if (!monitorOwner_.empty)
            monitor(monitorOwner_, source);
    }

    private bool roleFor(WeakAddress source, out RecoveryRole role) const {
        foreach (entry; monitored) {
            if (entry.source == source) {
                role = entry.role;
                return true;
            }
        }
        return false;
    }

    private string loseDeadIncarnation(RecoveryIncident incident) {
        string[] errors;
        invoke((RecoveryHost host) { host.recoveryWorkLost(incident); },
                "pending-work invalidation failed", errors);
        invoke((RecoveryHost host) { host.recoveryPipelineStop(incident); },
                "associated pipeline interruption failed", errors);
        invoke((RecoveryHost host) { host.recoveryDisplayInvalidated(incident); },
                "old display invalidation failed", errors);
        invoke((RecoveryHost host) { host.recoveryOwnerUnconfirmed(incident); },
                "old-owner unconfirmed accounting failed", errors);
        invoke((RecoveryHost host) { host.recoveryUnavailable(incident); },
                "unavailable-state publication failed", errors);
        return errors.length ? text(errors) : null;
    }

    private void invoke(void delegate(RecoveryHost) operation, string description,
            ref string[] errors) {
        try
            operation(host_);
        catch (Exception e) {
            const error = description ~ ": " ~ e.msg;
            errors ~= error;
            logRecoveryError(description, e.msg);
        }
    }

    private void abort(RecoveryFailure failure) {
        inputBlocked_ = true;
        awaitingBootstrap_ = false;
        awaitingView_ = false;
        viewAccepted_ = false;
        hasLoaded = false;
        try
            host_.recoveryAbort(failure);
        catch (Exception e)
            logRecoveryError("terminal recovery failure delivery failed", e.msg);
    }

    private static string nextIdentity(string previous, string purpose) {
        const serial = atomicFetchAdd(recoveryIdentitySequence, 1) + 1;
        return text(previous, "-", purpose, "-", serial);
    }

    private static ulong nextEpoch() {
        return atomicFetchAdd(recoveryIdentitySequence, 1) + 1;
    }

    private static void logRecoveryError(string operation, string error) {
        logger.errorf("agent recovery: %s: %s", operation, error).collectException;
    }
}
