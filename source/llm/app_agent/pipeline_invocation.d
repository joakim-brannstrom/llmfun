/// One synchronous graph invocation with correlated display, metrics and cleanup controls.
module llm.app_agent.pipeline_invocation;

import core.atomic : atomicFetchAdd;
import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.time : Duration;
import logger = std.logger;
import std.conv : to;
import std.datetime : Clock, dur;

import llm.agent.protocol;
import llm.app_agent.pipeline_resources;
import llm.app_agent.ui : PipelineMessageSink;
import llm.metric.monitor : MetricMonitor, ToolCallEvent;
import llm.pipeline : PipelineResult;
import llm.rag.access : RagAccess, RagAccessFactory, ServiceLifetimeRegistry;
import llm.tui : PipelineLaneCommands;
import my.actor : WeakAddress, dynSend;
import my.actor.channel : Channel;
import llm.types : IStreamCallback;
import llm.ui.types;
import llm.config : LlmConfig;
import my.filter : ReFilter;

alias PipelineGraph = PipelineResult function(string query, LlmConfig llmConf, RagAccess rag,
        MetricMonitor monitor, bool delegate() interrupt, ReFilter toolFilter,
        IStreamCallback callback);

struct PipelineGrantOutcome {
    PipelineDisplayGrant grant;
    string error;
    bool alreadySettled;
}

/// Start acceptance, grant arrival, end acceptance and final restoration are independent barriers.
interface PipelineControlPort {
    CommandResult begin(BeginPipelineDisplay command);
    PipelineGrantOutcome awaitGrant(string displayId);
    void lane(PipelineLaneEnvelope envelope);
    PipelineMetricResult ingest(PipelineMetricDelta delta);
    LaneFenceAck fence(PipelineLaneFence fence);
    CommandResult end(EndPipelineDisplay command);
    CommandResult awaitClose(string requestId);
}

/// Direct value replies let the blocked shell wait without pumping unrelated host commands.
final class ActorPipelineControlPort : PipelineControlPort, PipelineControlReplyPort {
    private {
        WeakAddress agent;
        WeakAddress tui;
        void delegate() stop;
        Duration replyTimeout;
        Mutex mutex;
        Condition changed;
        string currentDisplayId;
        string beginRequestId;
        PipelineDisplayGrant currentGrant;
        bool grantReceived;
        string expectedMetricId;
        string deadError;
        CommandResult[string] commandResults;
        CommandResult[string] terminalCommandResults;
        PipelineMetricResult[string] metricResults;
        PipelineLaneFence expectedFence;
        bool fencePending;
        LaneFenceAck fenceAck;
        bool fenceReceived;
    }

    this(WeakAddress tui, void delegate() stop, Duration replyTimeout = 10.dur!"seconds")
    in (!tui.empty)
    in (stop !is null)
    in (replyTimeout > Duration.zero) {
        this.tui = tui;
        this.stop = stop;
        this.replyTimeout = replyTimeout;
        mutex = new Mutex;
        changed = new Condition(mutex);
    }

    this(WeakAddress agent, WeakAddress tui, void delegate() stop,
            Duration replyTimeout = 10.dur!"seconds") {
        this(tui, stop, replyTimeout);
        attachAgent(agent);
    }

    void attachAgent(WeakAddress attachedAgent)
    in (!attachedAgent.empty) {
        synchronized (mutex) {
            if (!agent.empty || deadError.length != 0 || currentDisplayId.length != 0)
                throw new Exception("pipeline control transport is already bound");
            agent = attachedAgent;
        }
    }

    override CommandResult begin(BeginPipelineDisplay command) {
        synchronized (mutex) {
            if (agent.empty)
                return failedControl(command.requestId, "pipeline agent transport is not attached");
            if (deadError.length != 0)
                return failedControl(command.requestId, deadError);
            if (currentDisplayId.length != 0)
                return failedControl(command.requestId,
                        "a pipeline display is already associated with this control port");
            currentDisplayId = command.displayId.idup;
            beginRequestId = command.requestId.idup;
            currentGrant = PipelineDisplayGrant.init;
            grantReceived = false;
            expectedMetricId = null;
            commandResults = null;
            terminalCommandResults = null;
            metricResults = null;
            expectedFence = PipelineLaneFence.init;
            fencePending = false;
            fenceAck = LaneFenceAck.init;
            fenceReceived = false;
        }
        try
            dynSend(agent, "beginPipelineDisplay", command);
        catch (Exception e) {
            abandonAssociation(command.displayId);
            return failedControl(command.requestId, e.msg);
        }
        auto result = takeCommandResult(command.requestId, "pipeline display begin", false);
        if (result.kind != CommandResultKind.accepted)
            abandonAssociation(command.displayId);
        return result;
    }

    override PipelineGrantOutcome awaitGrant(string displayId) {
        if (!matchesAssociation(displayId)) {
            string failure;
            synchronized (mutex)
                failure = deadError.length != 0 ? "pipeline display grant failed: " ~ deadError
                    : "pipeline grant does not identify the associated display";
            return PipelineGrantOutcome(PipelineDisplayGrant.init, failure);
        }
        string waitError;
        auto failureKind = CommandResultKind.failed;
        bool timedOut;
        CommandResult beginFailure;
        synchronized (mutex) {
            waitError = waitFor(() => grantReceived || definitiveBeginResult(beginFailure),
                    "pipeline display grant", failureKind, timedOut);
            if (waitError.length != 0)
                return PipelineGrantOutcome(PipelineDisplayGrant.init, waitError.idup);
            if (definitiveBeginResult(beginFailure)) {
                resetAssociation(displayId);
                return PipelineGrantOutcome(PipelineDisplayGrant.init,
                        beginFailure.error.idup, true);
            }
            return PipelineGrantOutcome(ownedGrant(currentGrant));
        }
    }

    override void lane(PipelineLaneEnvelope envelope) {
        synchronized (mutex) {
            if (deadError.length != 0 || envelope.displayId != currentDisplayId)
                throw new Exception("pipeline lane delivery is unavailable for this display");
        }
        Channel!PipelineLaneCommands(tui, null).pipelineLane(envelope);
    }

    override PipelineMetricResult ingest(PipelineMetricDelta delta) {
        synchronized (mutex) {
            if (deadError.length != 0 || delta.displayId != currentDisplayId)
                return PipelineMetricResult(delta.deltaId.idup, false,
                        "pipeline metric ingestion is not associated with a live display");
            expectedMetricId = delta.deltaId.idup;
        }
        try
            dynSend(agent, "pipelineMetricDelta", delta);
        catch (Exception e)
            return PipelineMetricResult(delta.deltaId.idup, false, e.msg.idup);
        string waitError;
        auto failureKind = CommandResultKind.failed;
        bool timedOut;
        synchronized (mutex) {
            waitError = waitFor(() => (delta.deltaId in metricResults) !is null,
                    "pipeline metric delta", failureKind, timedOut);
            if (waitError.length != 0)
                return PipelineMetricResult(delta.deltaId.idup, false, waitError.idup);
            return ownedMetricResult(metricResults[delta.deltaId]);
        }
    }

    override LaneFenceAck fence(PipelineLaneFence fence) {
        synchronized (mutex) {
            if (deadError.length != 0 || fence.displayId != currentDisplayId)
                return failedFence(fence,
                        "pipeline lane fence is not associated with a live display");
            expectedFence = ownedFenceRequest(fence);
        }
        foreach (attempt; 0 .. RequiredAckAttempts) {
            synchronized (mutex) {
                if (deadError.length != 0 || fence.displayId != currentDisplayId) {
                    clearFenceExpectation();
                    return failedFence(fence,
                            "pipeline lane fence is not associated with a live display");
                }
                expectedFence = ownedFenceRequest(fence);
                fenceAck = LaneFenceAck.init;
                fenceReceived = false;
                fencePending = true;
            }
            auto offered = ownedFenceRequest(expectedFence);
            try
                Channel!PipelineLaneCommands(tui, null).pipelineLaneFence(offered, agent);
            catch (Exception e) {
                synchronized (mutex)
                    clearFenceExpectation();
                return failedFence(fence, e.msg);
            }
            string waitError;
            auto failureKind = CommandResultKind.failed;
            bool timedOut;
            synchronized (mutex) {
                waitError = waitFor(() => fenceReceived, "pipeline lane fence",
                        failureKind, timedOut, RequiredAckTimeout);
                if (waitError.length == 0) {
                    auto result = ownedFence(fenceAck);
                    clearFenceExpectation();
                    if (result.accepted || attempt + 1 == RequiredAckAttempts)
                        return result;
                    continue;
                }
                clearFenceExpectation();
                if (!timedOut || attempt + 1 == RequiredAckAttempts)
                    return failedFence(fence, waitError);
            }
        }
        assert(0);
    }

    override CommandResult end(EndPipelineDisplay command) {
        if (!matchesAssociation(command.displayId))
            return failedControl(command.requestId,
                    "pipeline close does not identify the associated display");
        try
            dynSend(agent, "endPipelineDisplay", command);
        catch (Exception e)
            return failedControl(command.requestId, e.msg);
        auto result = takeCommandResult(command.requestId, "pipeline display end", false);
        if (result.kind == CommandResultKind.succeeded)
            abandonAssociation(command.displayId);
        return result;
    }

    override CommandResult awaitClose(string requestId) {
        auto result = takeCommandResult(requestId, "pipeline display close", true);
        if (result.kind == CommandResultKind.succeeded) {
            string displayId;
            synchronized (mutex)
                displayId = currentDisplayId.idup;
            abandonAssociation(displayId);
        }
        return result;
    }

    override void pipelineGrant(PipelineDisplayGrant grant) {
        synchronized (mutex) {
            if (deadError.length != 0 || grant.displayId != currentDisplayId)
                return;
            currentGrant = ownedGrant(grant);
            grantReceived = true;
            changed.notifyAll();
        }
    }

    override void pipelineFenceAck(LaneFenceAck ack) {
        synchronized (mutex) {
            if (deadError.length != 0 || !fencePending || fenceReceived || ack.agentId != expectedFence.agentId
                    || ack.attachmentEpoch != expectedFence.attachmentEpoch
                    || ack.displayId != expectedFence.displayId
                    || ack.lastSequence != expectedFence.lastSequence)
                return;
            fenceAck = ownedFence(ack);
            fenceReceived = true;
            changed.notifyAll();
        }
    }

    override void pipelineMetricResult(PipelineMetricResult result) {
        synchronized (mutex) {
            if (deadError.length != 0 || result.deltaId.length == 0
                    || result.deltaId != expectedMetricId)
                return;
            metricResults[result.deltaId.idup] = ownedMetricResult(result);
            changed.notifyAll();
        }
    }

    override void pipelineCommandResult(CommandResult result) {
        synchronized (mutex) {
            if (deadError.length != 0 || currentDisplayId.length == 0)
                return;
            auto owned = ownedCommandResult(result);
            commandResults[owned.requestId] = owned;
            if (owned.kind != CommandResultKind.accepted) {
                terminalCommandResults[owned.requestId] = owned;
            } else if (auto terminal = owned.requestId in terminalCommandResults) {
                commandResults[owned.requestId] = *terminal;
            }
            changed.notifyAll();
        }
    }

    override void pipelineAgentDied(string error) {
        bool associated;
        synchronized (mutex) {
            associated = currentDisplayId.length != 0;
            deadError = (error.length == 0 ? "pipeline agent terminated" : error).idup;
            changed.notifyAll();
        }
        if (associated)
            stop();
    }

    private CommandResult takeCommandResult(string requestId, string operation, bool terminal) {
        string waitError;
        auto failureKind = CommandResultKind.failed;
        bool timedOut;
        synchronized (mutex) {
            waitError = waitFor(() {
                if (terminal)
                    return (requestId in terminalCommandResults) !is null;
                return (requestId in commandResults) !is null;
            }, operation, failureKind, timedOut);
            if (waitError.length != 0)
                return CommandResult(requestId.idup, failureKind, waitError.idup);
            return ownedCommandResult(terminal
                    ? terminalCommandResults[requestId] : commandResults[requestId]);
        }
    }

    private string waitFor(scope bool delegate() available, string operation,
            out CommandResultKind failureKind, out bool timedOut, Duration timeout = Duration.zero) {
        failureKind = CommandResultKind.failed;
        timedOut = false;
        const deadline = Clock.currTime + (timeout > Duration.zero ? timeout : replyTimeout);
        while (!available()) {
            if (deadError.length != 0)
                return operation ~ " failed: " ~ deadError;
            const remaining = deadline - Clock.currTime;
            if (remaining <= Duration.zero) {
                failureKind = CommandResultKind.timedOut;
                timedOut = true;
                return operation ~ " timed out";
            }
            changed.wait(remaining);
        }
        return null;
    }

    private bool matchesAssociation(string displayId) {
        synchronized (mutex) {
            return deadError.length == 0 && displayId == currentDisplayId;
        }
    }

    private void clearFenceExpectation() {
        expectedFence = PipelineLaneFence.init;
        fencePending = false;
        fenceAck = LaneFenceAck.init;
        fenceReceived = false;
    }

    private bool definitiveBeginResult(out CommandResult result) {
        auto pending = beginRequestId in terminalCommandResults;
        if (pending is null || (pending.kind != CommandResultKind.failed
                && pending.kind != CommandResultKind.rejected))
            return false;
        result = ownedCommandResult(*pending);
        return true;
    }

    private void abandonAssociation(string displayId) {
        synchronized (mutex)
            resetAssociation(displayId);
    }

    private void resetAssociation(string displayId) {
        if (currentDisplayId != displayId)
            return;
        currentDisplayId = null;
        beginRequestId = null;
        currentGrant = PipelineDisplayGrant.init;
        grantReceived = false;
        expectedMetricId = null;
        metricResults = null;
        clearFenceExpectation();
    }
}

private PipelineDisplayGrant ownedGrant(PipelineDisplayGrant source) {
    source.agentId = source.agentId.idup;
    source.displayId = source.displayId.idup;
    source.modelDisplay = source.modelDisplay.idup;
    return source;
}

private CommandResult ownedCommandResult(CommandResult source) {
    source.requestId = source.requestId.idup;
    source.error = source.error.idup;
    return source;
}

private PipelineMetricResult ownedMetricResult(PipelineMetricResult source) {
    source.deltaId = source.deltaId.idup;
    source.error = source.error.idup;
    return source;
}

private PipelineLaneFence ownedFenceRequest(PipelineLaneFence source) {
    source.agentId = source.agentId.idup;
    source.displayId = source.displayId.idup;
    return source;
}

private LaneFenceAck ownedFence(LaneFenceAck source) {
    source.agentId = source.agentId.idup;
    source.displayId = source.displayId.idup;
    source.error = source.error.idup;
    return source;
}

private LaneFenceAck failedFence(PipelineLaneFence fence, string error) {
    return LaneFenceAck(fence.agentId.idup, fence.attachmentEpoch,
            fence.displayId.idup, fence.lastSequence, false, error.idup);
}

private CommandResult failedControl(string requestId, string error) {
    return CommandResult(requestId.idup, CommandResultKind.failed, error.idup);
}

interface PipelineInvocationFactory {
    PipelineInvocation create(string query, PipelineGraph graph, void delegate() stop);
}

final class StandardPipelineInvocationFactory : PipelineInvocationFactory {
    private {
        PipelineControlPort control;
        RagAccessFactory ragFactory;
        ServiceLifetimeRegistry dependents;
    }

    this(PipelineControlPort control, RagAccessFactory ragFactory,
            ServiceLifetimeRegistry dependents)
    in (control !is null)
    in (ragFactory !is null)
    in (dependents !is null) {
        this.control = control;
        this.ragFactory = ragFactory;
        this.dependents = dependents;
    }

    override PipelineInvocation create(string query, PipelineGraph graph, void delegate() stop) {
        return new PipelineInvocation(control, ragFactory, dependents, query, graph, stop);
    }
}

struct PipelineInvocationResult {
    PipelineResult result;
    bool graphStarted;
    bool graphReturned;
    bool closed;
    bool interrupted;
    string error;

    bool wasInterrupted() const @safe nothrow {
        return interrupted;
    }
}

final class PipelineInvocation {
    private {
        PipelineControlPort control;
        RagAccessFactory ragFactory;
        ServiceLifetimeRegistry dependents;
        string query;
        PipelineGraph graph;
        void delegate() stop;
        string displayId;
        PipelineDisplayGrant grant;
        PipelineLaneMessageSink laneSink;
        PipelineResources resources;
        bool completed;
        PipelineInvocationResult outcome;
    }

    this(PipelineControlPort control, RagAccessFactory ragFactory,
            ServiceLifetimeRegistry dependents, string query,
            PipelineGraph graph, void delegate() stop)
    in (control !is null)
    in (ragFactory !is null)
    in (dependents !is null)
    in (graph !is null)
    in (stop !is null) {
        this.control = control;
        this.ragFactory = ragFactory;
        this.dependents = dependents;
        this.query = query.idup;
        this.graph = graph;
        this.stop = stop;
        displayId = "pipeline-" ~ nextInvocationSequence().to!string;
    }

    PipelineInvocationResult run(bool delegate() interrupt,
            void delegate() started = null, void delegate(PipelineResult) resultSink = null)
    in (interrupt !is null) {
        if (completed)
            return ownedOutcome(outcome);
        completed = true;
        invoke(interrupt, started, resultSink);
        return ownedOutcome(outcome);
    }

    private void invoke(bool delegate() interrupt, void delegate() started,
            void delegate(PipelineResult) resultSink) {
        bool displayBegun;
        bool interruptRequested;
        bool invocationUnavailable;
        bool alreadySettled;
        auto pipelineInterrupt = () {
            if (interruptRequested)
                return true;
            interruptRequested = interrupt();
            return interruptRequested;
        };
        scope (exit)
            finish(displayBegun, interruptRequested, invocationUnavailable, alreadySettled);

        CommandResult begin;
        try
            begin = control.begin(BeginPipelineDisplay(displayId ~ "-begin", displayId, query));
        catch (Exception e) {
            outcome.error = "pipeline display begin failed: " ~ e.msg.idup;
            outcome.closed = true;
            return;
        }
        outcome.error = begin.error.idup;
        if (begin.kind != CommandResultKind.accepted) {
            outcome.closed = true;
            return;
        }
        displayBegun = true;
        auto granted = control.awaitGrant(displayId);
        alreadySettled = granted.alreadySettled;
        if (granted.error.length != 0) {
            outcome.error = granted.error.idup;
            return;
        }
        grant = granted.grant;
        if (grant.agentId.length == 0 || grant.attachmentEpoch == 0 || grant.displayId != displayId) {
            outcome.error = "pipeline display grant does not match the invocation";
            return;
        }

        laneSink = new PipelineLaneMessageSink(control, grant);
        resources = new PipelineResources(grant, ragFactory, dependents, stop, laneSink);
        try {
            if (!resources.open()) {
                invocationUnavailable = true;
                outcome.error = "Could not initialize the pipeline-local RAG. "
                    ~ "The pipeline was not started; check the embedder and RAG configuration.";
                return;
            }
            laneSink.pipelineClear();
            if (started !is null)
                started();
            auto arguments = resources.graphArguments();
            outcome.graphStarted = true;
            outcome.result = graph(query.idup, arguments.config, arguments.rag,
                    arguments.monitor, pipelineInterrupt,
                    arguments.toolFilter, arguments.callback);
            outcome.graphReturned = true;
            if (resultSink !is null)
                resultSink(outcome.result);
        } catch (Exception e)
            appendError(outcome.error, e.msg);
    }

    private void finish(bool displayBegun, bool interrupted,
            bool invocationUnavailable, bool alreadySettled) {
        if (alreadySettled) {
            outcome.closed = true;
            return;
        }
        if (resources !is null) {
            try {
                auto delta = resources.closeMetricDelta();
                auto result = control.ingest(PipelineMetricDelta(grant.agentId.idup,
                        grant.attachmentEpoch, grant.displayId.idup,
                        (displayId ~ "-metrics").idup, delta));
                if (!result.accepted)
                    appendError(outcome.error, result.error.length == 0
                            ? "pipeline metric delta was rejected" : result.error);
            } catch (Exception e)
                appendError(outcome.error, "pipeline metric ingestion failed: " ~ e.msg);
        }
        if (!displayBegun) {
            outcome.closed = true;
            return;
        }

        const lastSequence = laneSink is null ? 0UL : laneSink.sequence;
        if (laneSink !is null)
            laneSink.seal();
        try {
            auto ack = control.fence(PipelineLaneFence(grant.agentId.idup,
                    grant.attachmentEpoch, displayId, lastSequence));
            if (!ack.accepted || ack.agentId != grant.agentId || ack.attachmentEpoch != grant.attachmentEpoch
                    || ack.displayId != displayId || ack.lastSequence != lastSequence) {
                appendError(outcome.error, ack.error.length != 0 ? ack.error
                        : "pipeline lane fence acknowledgment does not match the invocation");
            }
        } catch (Exception e)
            appendError(outcome.error, "pipeline lane fence failed: " ~ e.msg);

        outcome.interrupted = interrupted || (outcome.graphReturned && outcome
                .result.wasInterrupted);
        auto status = outcome.interrupted ? PipelineAssociationStatus.interrupted
            : invocationUnavailable ? PipelineAssociationStatus.completed
            : outcome.error.length == 0 && outcome.graphReturned
            ? PipelineAssociationStatus.completed : PipelineAssociationStatus.failed;
        bool endConfirmed;
        const endRequestId = displayId ~ "-end";
        try {
            auto result = control.end(EndPipelineDisplay(endRequestId,
                    displayId, status, lastSequence, outcome.error.idup));
            if (result.kind == CommandResultKind.accepted)
                result = control.awaitClose(endRequestId);
            endConfirmed = result.kind == CommandResultKind.succeeded;
            if (!endConfirmed)
                appendError(outcome.error, result.error.length == 0
                        ? "pipeline display close was not confirmed" : result.error);
        } catch (Exception e) {
            appendError(outcome.error, "pipeline display close failed: " ~ e.msg);
        }
        bool resourcesCompleted = true;
        if (resources !is null) {
            const errorBeforeClose = outcome.error.idup;
            const dependentError = invocationUnavailable ? null : errorBeforeClose;
            const closeError = resources.close(dependentError);
            resourcesCompleted = closeError == dependentError && resources.closed;
            if (closeError.length != 0 && closeError != outcome.error)
                outcome.error = closeError;
        }
        outcome.closed = endConfirmed && resourcesCompleted;
    }
}

private shared ulong invocationSequence;

private ulong nextInvocationSequence() {
    return atomicFetchAdd(invocationSequence, 1) + 1;
}

private PipelineInvocationResult ownedOutcome(PipelineInvocationResult source) {
    source.error = source.error.idup;
    return source;
}

private void appendError(ref string error, string addition)
in (addition.length != 0) {
    if (error.length != 0)
        error ~= "; ";
    error ~= addition.idup;
}

private T ownedLanePayload(T)(T message) {
    T copy = message;
    static foreach (index; 0 .. T.tupleof.length) {
        static if (is(typeof(T.tupleof[index]) == string))
            copy.tupleof[index] = message.tupleof[index].idup;
    }
    return copy;
}

private final class PipelineLaneMessageSink : PipelineMessageSink {
    private {
        PipelineControlPort control;
        PipelineDisplayGrant grant;
        ulong lastSequence;
        bool sealed;
    }

    this(PipelineControlPort control, PipelineDisplayGrant grant) {
        this.control = control;
        this.grant = grant;
    }

    ulong sequence() const @safe nothrow {
        return lastSequence;
    }

    void seal() {
        sealed = true;
    }

    override void pipelineStreamChatMessage(string agentId, string content, string thinking, string role,
            double tokensPerSecond, string currentTool, long contextUsed,
            long contextMax, long batch) {
        emit(UiPipelineStreamChatMessage(agentId, content, thinking, role,
                tokensPerSecond, currentTool, contextUsed, contextMax, batch));
    }

    override void pipelineStreamDone(string agentId) {
        emit(UiPipelineStreamDone(agentId));
    }

    override void pipelineAgentStart(string agentId, string task) {
        emit(UiPipelineAgentStart(agentId, task));
    }

    override void pipelineClear() {
        emit(UiPipelineClear());
    }

    override void pipelineToolCall(string agentId, string name,
            string arguments, string id, long batch) {
        emit(UiPipelineToolCall(agentId, name, arguments, id, batch));
    }

    override void pipelineToolResult(string agentId, string name, int ok, string text, long batch) {
        emit(UiPipelineToolResult(agentId, name, ok, text, batch));
    }

    private void emit(T)(T message) {
        if (sealed)
            throw new Exception("pipeline lane is sealed");
        auto envelope = PipelineLaneEnvelope(grant.agentId.idup, grant.attachmentEpoch,
                grant.displayId.idup, lastSequence + 1,
                PipelineLanePayload(ownedLanePayload(message)));
        control.lane(envelope);
        lastSequence = envelope.sequence;
        envelope = PipelineLaneEnvelope.init;
    }
}
