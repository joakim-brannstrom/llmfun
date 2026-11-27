/// Cooperative agent cleanup with correlated, idempotent shutdown outcomes.
/// Owner-local resources are released before AgentStopped and actor termination.
module llm.agent.shutdown;

import logger = std.logger;
import core.time : Duration, dur;
import std.exception : collectException;

import llm.agent.protocol;
import llm.rag.dialogue_worker : CompletionGate, DiDrained, ReasoningDrainBudget;
import my.actor : WeakAddress;

struct AgentShutdownTimeout {
    string shutdownId;
}

struct AgentShutdownDecision {
    bool first;
    CommandResult reply;
}

interface AgentShutdownHost {
    PersistenceOutcome commitForShutdown();
    bool beginIndexDrain(WeakAddress replyTo, CompletionGate gate);
    void scheduleDrainTimeout(AgentShutdownTimeout timeout, Duration delay);
    void releaseForShutdown();
    string closeRagForShutdown();
    void publishAgentStopped(AgentStopped stopped);
    void terminateAfterShutdown();
}

final class AgentShutdownController {
    private {
        AgentShutdownHost host;
        WeakAddress agentAddress;
        Duration drainTimeout;
        CompletionGate drainGate;
        string shutdownId;
        string reason;
        AgentLifecycleState state_ = AgentLifecycleState.waiting;
        PersistenceOutcome commitOutcome;
        DrainOutcome drainOutcome;
        bool requested_;
        bool cleanupStarted;
        bool stoppedPublished;
    }

    this(WeakAddress agentAddress, AgentShutdownHost host,
            Duration drainTimeout = ReasoningDrainBudget + 10.dur!"seconds")
    in (host !is null) {
        this.agentAddress = agentAddress;
        this.host = host;
        this.drainTimeout = drainTimeout;
    }

    bool requested() const @safe nothrow {
        return requested_;
    }

    AgentLifecycleState state() const @safe nothrow {
        return state_;
    }

    AgentShutdownDecision request(Shutdown command, AgentLifecycleState agentState) {
        AgentShutdownDecision decision;
        decision.reply.requestId = command.requestId.idup;
        if (command.requestId.length == 0 || command.shutdownId.length == 0) {
            decision.reply.kind = CommandResultKind.rejected;
            decision.reply.error = "shutdown requires request and shutdown identities";
            return decision;
        }

        decision.reply.kind = CommandResultKind.accepted;
        if (requested_)
            return decision;

        requested_ = true;
        decision.first = true;
        shutdownId = command.shutdownId.idup;
        reason = command.reason.idup;
        state_ = AgentLifecycleState.stopping;
        return decision;
    }

    void beginSafePoint() {
        if (!requested_ || cleanupStarted || stoppedPublished)
            return;
        cleanupStarted = true;
        state_ = AgentLifecycleState.draining;
        try {
            commitOutcome = host.commitForShutdown();
            if (commitOutcome.kind == PersistenceKind.error)
                logger.errorf("agent shutdown %s commit degraded: %s",
                        shutdownId, commitOutcome.error).collectException;
        } catch (Exception e) {
            commitOutcome = PersistenceOutcome(PersistenceKind.error, e.msg.idup, true);
            logger.errorf("agent shutdown %s commit failed: %s", shutdownId,
                    e.msg).collectException;
        }

        drainGate = new CompletionGate;
        bool pending;
        try
            pending = host.beginIndexDrain(agentAddress, drainGate);
        catch (Exception e) {
            degradeDrain("index drain start", e.msg);
            finishCleanup();
            return;
        }
        if (!pending) {
            finishCleanup();
            return;
        }
        try
            host.scheduleDrainTimeout(AgentShutdownTimeout(shutdownId.idup), drainTimeout);
        catch (Exception e) {
            degradeDrain("index drain deadline scheduling", e.msg);
            finishCleanup();
        }
    }

    void diDrained(DiDrained outcome) {
        if (!requested_ || state_ != AgentLifecycleState.draining)
            return;
        if (outcome.deadlineHit)
            degradeDrain("index drain", "the bounded worker deadline expired");
        finishCleanup();
    }

    void deadline(AgentShutdownTimeout timeout) {
        if (!requested_ || state_ != AgentLifecycleState.draining || timeout.shutdownId
                != shutdownId)
            return;
        degradeDrain("index drain", "the bounded reply deadline expired");
        finishCleanup();
    }

    private void degradeDrain(string stage, string error) {
        drainOutcome.kind = DrainKind.degraded;
        if (drainOutcome.error.length != 0)
            drainOutcome.error ~= "; ";
        drainOutcome.error ~= stage ~ ": " ~ error.idup;
        logger.errorf("agent shutdown %s %s failed: %s", shutdownId, stage, error).collectException;
    }

    private void finishCleanup() {
        if (stoppedPublished)
            return;
        if (drainGate !is null) {
            drainGate.close();
            drainGate = null;
        }

        try
            host.releaseForShutdown();
        catch (Exception e)
            degradeDrain("local resource release", e.msg);
        try {
            auto error = host.closeRagForShutdown();
            if (error.length != 0)
                degradeDrain("local RAG close", error);
        } catch (Exception e)
            degradeDrain("local RAG close", e.msg);

        state_ = AgentLifecycleState.stopped;
        stoppedPublished = true;
        auto stopped = AgentStopped(shutdownId.idup, commitOutcome, drainOutcome);
        stopped.commitOutcome.error = stopped.commitOutcome.error.idup;
        stopped.drainOutcome.error = stopped.drainOutcome.error.idup;
        try
            host.publishAgentStopped(stopped);
        catch (Exception e)
            logger.errorf("agent shutdown %s AgentStopped publication failed: %s",
                    shutdownId, e.msg).collectException;
        try
            host.terminateAfterShutdown();
        catch (Exception e)
            logger.errorf("agent shutdown %s termination failed: %s",
                    shutdownId, e.msg).collectException;
    }
}
