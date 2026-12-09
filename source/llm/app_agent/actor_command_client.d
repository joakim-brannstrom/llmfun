/// Host-side correlation and value-only transport for main-agent commands.
/// Accepted run requests remain pending until their matching terminal. UI projection traffic is never a command result.
module llm.app_agent.actor_command_client;

import logger = std.logger;
import core.atomic : atomicFetchAdd;
import std.conv : text;
import std.exception : collectException;
import std.string : startsWith;
import std.sumtype : SumType, match;

import my.actor : WeakAddress, dynSend;

import llm.agent.protocol;
import llm.agent.run_finalizer : ownedTurnTerminal;
import llm.agent.stats : ModelChanged, ModelSelectionSnapshot,
    SkillManifestSnapshot, ownedAgentStats, ownedModelSelection;
import llm.types : ProcessResult;

alias AgentRequest = SumType!(StartTurn, ResumeTurn, StopTurn, PauseTurn,
        ClearChat, ForceCompact, ChangeModel, RefreshPrompt, SubscribeStats, Shutdown);

interface AgentRequestPort {
    void send(AgentRequest request);
}

struct ActorCommandCallbacks {
    void delegate(string) notice;
    void delegate(AgentStats) stats;
    void delegate(ModelSelectionSnapshot) modelSelection;
    void delegate(SkillManifestSnapshot) skillManifest;
    void delegate(ModelChanged) modelChanged;
    void delegate(TurnTerminal) terminal;
    void delegate(CommandResult) lostOperation;
    bool delegate() acceptsInput;
}

struct ActorCommandClientStatus {
    size_t pendingRequests;
    string activeRunId;
    string lastTerminalId;
    bool incarnationAbandoned;
}

final class ActorAgentRequestPort : AgentRequestPort {
    private WeakAddress destination;

    this(WeakAddress destination)
    in (!destination.empty) {
        this.destination = destination;
    }

    WeakAddress destinationAddress() @safe nothrow {
        return destination;
    }

    override void send(AgentRequest request) {
        request.match!((StartTurn command) => deliver("startTurn", command),
                (ResumeTurn command) => deliver("resumeTurn", command),
                (StopTurn command) => deliver("stopTurn", command),
                (PauseTurn command) => deliver("pauseTurn", command),
                (ClearChat command) => deliver("clearChat", command),
                (ForceCompact command) => deliver("forceCompact", command),
                (ChangeModel command) => deliver("changeModel", command),
                (RefreshPrompt command) => deliver("refreshPrompt", command),
                (SubscribeStats command) => deliver("subscribeStats",
                    command), (Shutdown command) => deliver("shutdown", command));
    }

    private void deliver(T)(string method, T command) {
        command.requestId = command.requestId.idup;
        static if (__traits(hasMember, T, "runId"))
            command.runId = command.runId.idup;
        static if (__traits(hasMember, T, "query"))
            command.query = command.query.idup;
        static if (__traits(hasMember, T, "selector"))
            command.selector = command.selector.idup;
        static if (__traits(hasMember, T, "shutdownId"))
            command.shutdownId = command.shutdownId.idup;
        static if (__traits(hasMember, T, "reason"))
            command.reason = command.reason.idup;
        scope (exit)
            command = T.init;
        dynSend(destination, method, command);
    }
}

private shared ulong commandClientInstanceSequence;

private enum PendingKind : ubyte {
    start,
    resume,
    stop,
    pause,
    clear,
    compact,
    model,
    refresh,
    subscribe,
    shutdown
}

private struct PendingCommand {
    PendingKind kind;
    string runId;
    bool runAccepted;
    bool succeeded;
}

final class ActorCommandClient {
    ActorCommandCallbacks callbacks;

    private {
        AgentRequestPort port;
        WeakAddress subscriptionAddress;
        string idPrefix;
        ulong sequence;
        PendingCommand[string] pending;
        string[string] requestByRun;
        ModelChanged[string] modelEvents;
        string latestSubmittedRunId;
        string acceptedRunId;
        string lastTerminalId;
        bool abandoned;
    }

    this(AgentRequestPort port, WeakAddress subscriptionAddress = WeakAddress.init,
            ActorCommandCallbacks callbacks = ActorCommandCallbacks.init, string idPrefix = null)
    in (port !is null) {
        this.port = port;
        this.subscriptionAddress = subscriptionAddress;
        this.callbacks = callbacks;
        this.idPrefix = idPrefix.length == 0
            ? i"host-$(atomicFetchAdd(commandClientInstanceSequence, 1))".text : idPrefix.idup;
    }

    WeakAddress requestAddress() {
        auto actorPort = cast(ActorAgentRequestPort) port;
        return actorPort is null ? WeakAddress.init : actorPort.destinationAddress;
    }

    ActorCommandClientStatus status() const {
        return ActorCommandClientStatus(pending.length, acceptedRunId.length == 0
                ? latestSubmittedRunId : acceptedRunId, lastTerminalId, abandoned);
    }

    bool hasPending(string requestId) const {
        return (requestId in pending) !is null;
    }

    bool hasOutstandingRun() const {
        foreach (command; pending) {
            if (command.kind == PendingKind.start || command.kind == PendingKind.resume)
                return true;
        }
        return false;
    }

    string startTurn(string query) {
        auto requestId = beginRequest(PendingKind.start);
        if (requestId.length == 0)
            return null;
        if (rejectOverlappingRun(requestId))
            return requestId;
        auto runId = requestId ~ "-run";
        pending[requestId].runId = runId.idup;
        latestSubmittedRunId = runId.idup;
        deliver(requestId, AgentRequest(StartTurn(requestId, runId, query.idup)));
        return requestId;
    }

    string resumeTurn() {
        auto requestId = beginRequest(PendingKind.resume);
        if (requestId.length == 0)
            return null;
        if (rejectOverlappingRun(requestId))
            return requestId;
        auto runId = requestId ~ "-run";
        pending[requestId].runId = runId.idup;
        latestSubmittedRunId = runId.idup;
        deliver(requestId, AgentRequest(ResumeTurn(requestId, runId)));
        return requestId;
    }

    string stopTurn() {
        auto requestId = beginRequest(PendingKind.stop, false);
        if (requestId.length == 0)
            return null;
        deliver(requestId, AgentRequest(StopTurn(requestId, currentRunId().idup)));
        return requestId;
    }

    string clearChat() {
        return submitSimple(PendingKind.clear,
                (string requestId) => AgentRequest(ClearChat(requestId)));
    }

    string forceCompact() {
        return submitSimple(PendingKind.compact,
                (string requestId) => AgentRequest(ForceCompact(requestId)));
    }

    string changeModel(string selector) {
        auto requestId = beginRequest(PendingKind.model);
        if (requestId.length == 0)
            return null;
        deliver(requestId, AgentRequest(ChangeModel(requestId, selector.idup)));
        return requestId;
    }

    string refreshPrompt() {
        return submitSimple(PendingKind.refresh,
                (string requestId) => AgentRequest(RefreshPrompt(requestId)));
    }

    string subscribeStats() {
        if (subscriptionAddress.empty) {
            logger.error("agent command subscription requires a host address");
            return null;
        }
        auto requestId = beginRequest(PendingKind.subscribe, false);
        if (requestId.length == 0)
            return null;
        deliver(requestId, AgentRequest(SubscribeStats(requestId, subscriptionAddress)));
        return requestId;
    }

    string shutdown(string reason) {
        auto requestId = beginRequest(PendingKind.shutdown, false);
        if (requestId.length == 0)
            return null;
        auto shutdownId = requestId ~ "-shutdown";
        deliver(requestId, AgentRequest(Shutdown(requestId, shutdownId, reason.idup)));
        return shutdownId;
    }

    size_t abandonIncarnation(string reason) {
        if (abandoned)
            return 0;
        abandoned = true;
        const error = "primary agent incarnation lost; operation outcome is unconfirmed; "
            ~ "no commit or replay is claimed" ~ (reason.length ? ": " ~ reason : null);
        auto outstanding = pending;
        const count = pending.length;
        pending = null;
        requestByRun = null;
        modelEvents = null;
        latestSubmittedRunId = null;
        acceptedRunId = null;

        foreach (requestId, command; outstanding) {
            auto lost = CommandResult(requestId.idup, CommandResultKind.failed,
                    text(operationName(command.kind), " lost: ", error));
            if (callbacks.lostOperation !is null) {
                try
                    callbacks.lostOperation(lost);
                catch (Exception e)
                    logger.errorf("lost-command acknowledgment failed: %s", e.msg).collectException;
            }
            if (command.kind == PendingKind.start || command.kind == PendingKind.resume) {
                if (!command.runAccepted) {
                    emitFailure(command.kind, lost);
                    continue;
                }
                TurnTerminal terminal;
                terminal.runId = command.runId.idup;
                terminal.terminalId = text(idPrefix, "-lost-", ++sequence);
                terminal.execution.kind = ExecutionKind.failed;
                terminal.execution.error = error.idup;
                terminal.persistence.kind = PersistenceKind.error;
                terminal.persistence.error
                    = "agent commit was not confirmed before the incarnation died";
                terminal.presentation.kind = PresentationKind.recoveryRequired;
                terminal.presentation.error
                    = "the dead incarnation cannot produce a final or ready acknowledgment";
                if (callbacks.terminal !is null) {
                    try
                        callbacks.terminal(ownedTurnTerminal(terminal));
                    catch (Exception e)
                        logger.errorf("lost-run terminal acknowledgment failed: %s",
                                e.msg).collectException;
                }
                continue;
            }
            emitFailure(command.kind, lost);
        }
        return count;
    }

    void commandResult(CommandResult result) {
        auto current = result.requestId in pending;
        if (current is null)
            return;
        auto command = *current;

        if (command.kind == PendingKind.start || command.kind == PendingKind.resume) {
            if (result.kind == CommandResultKind.accepted) {
                if (command.runAccepted)
                    return;
                command.runAccepted = true;
                pending[result.requestId] = command;
                requestByRun[command.runId] = result.requestId.idup;
                acceptedRunId = command.runId.idup;
                if (command.kind == PendingKind.resume)
                    emitNotice("harness: Continue requested");
                return;
            }
            if (command.runAccepted)
                return;
            removePending(result.requestId);
            clearSubmittedRun(command.runId);
            emitFailure(command.kind, result);
            return;
        }

        if (result.kind == CommandResultKind.accepted && command.kind != PendingKind.stop
                && command.kind != PendingKind.shutdown && command.kind != PendingKind.pause)
            return;

        if (command.succeeded)
            return;
        const successful = result.kind == CommandResultKind.accepted
            || result.kind == CommandResultKind.succeeded;
        ModelChanged modelEvent;
        const hasModelEvent = takeModelEvent(result.requestId, modelEvent);
        if (successful && command.kind == PendingKind.model && !hasModelEvent) {
            command.succeeded = true;
            pending[result.requestId] = command;
            return;
        }
        removePending(result.requestId);
        if (!successful) {
            emitFailure(command.kind, result);
            return;
        }

        final switch (command.kind) {
        case PendingKind.start:
        case PendingKind.resume:
            assert(false,
                    "run commands are handled before ordinary completion");
        case PendingKind.stop:
            emitNotice("harness: Stop requested");
            break;
        case PendingKind.pause:
            break;
        case PendingKind.clear:
        case PendingKind.compact:
        case PendingKind.refresh:
        case PendingKind.subscribe:
        case PendingKind.shutdown:
            break;
        case PendingKind.model:
            if (hasModelEvent)
                emitModelChanged(modelEvent);
            break;
        }
    }

    bool modelChanged(ModelChanged changed) {
        auto current = changed.requestId in pending;
        if (current is null || current.kind != PendingKind.model
                || (changed.requestId in modelEvents) !is null)
            return false;
        const complete = current.succeeded;
        changed.requestId = changed.requestId.idup;
        changed.oldModel = changed.oldModel.idup;
        changed.selection = ownedModelSelection(changed.selection);
        changed.stats = ownedAgentStats(changed.stats);
        modelEvents[changed.requestId] = changed;
        if (callbacks.modelChanged !is null) {
            try
                callbacks.modelChanged(changed);
            catch (Exception e)
                logger.errorf("model change acknowledgment failed: %s", e.msg).collectException;
        }
        if (complete) {
            removePending(changed.requestId);
            emitModelChanged(changed);
        }
        return true;
    }

    void agentStats(AgentStats stats) {
        if (callbacks.stats is null)
            return;
        try
            callbacks.stats(ownedAgentStats(stats));
        catch (Exception e)
            logger.errorf("agent stats acknowledgment failed: %s", e.msg).collectException;
    }

    void modelSelection(ModelSelectionSnapshot selection) {
        if (callbacks.modelSelection is null)
            return;
        try
            callbacks.modelSelection(ownedModelSelection(selection));
        catch (Exception e)
            logger.errorf("model selection acknowledgment failed: %s", e.msg).collectException;
    }

    void skillManifest(SkillManifestSnapshot snapshot) {
        snapshot.agentId = snapshot.agentId.idup;
        if (callbacks.skillManifest is null)
            return;
        try
            callbacks.skillManifest(snapshot);
        catch (Exception e)
            logger.errorf("skill manifest acknowledgment failed: %s", e.msg).collectException;
    }

    void turnTerminal(TurnTerminal terminal) {
        auto requestId = terminal.runId in requestByRun;
        if (requestId is null)
            return;
        auto current = *requestId in pending;
        if (current is null || !current.runAccepted || current.runId != terminal.runId)
            return;

        removePending(*requestId);
        requestByRun.remove(terminal.runId);
        clearSubmittedRun(terminal.runId);
        terminal = ownedTurnTerminal(terminal);
        lastTerminalId = terminal.terminalId;

        agentStats(terminal.finalStats);
        if (callbacks.terminal !is null) {
            try
                callbacks.terminal(terminal);
            catch (Exception e)
                logger.errorf("turn terminal acknowledgment failed: %s", e.msg).collectException;
        }
        if (terminal.execution.result.status == ProcessResult.Status.agentStuckInLoop) {
            emitNotice(agentStuckInLoopNotice());
        } else if (terminal.execution.error.length != 0) {
            emitNotice("error: " ~ terminal.execution.error);
        }
        if (terminal.persistence.kind == PersistenceKind.error
                && terminal.persistence.error.length != 0)
            emitNotice("error: session persistence failed: " ~ terminal.persistence.error);
        if (terminal.presentation.kind != PresentationKind.success
                && terminal.presentation.error.length != 0)
            emitNotice("error: presentation failed: " ~ terminal.presentation.error);
    }

    private string submitSimple(PendingKind kind, AgentRequest delegate(string) makeRequest) {
        auto requestId = beginRequest(kind);
        if (requestId.length == 0)
            return null;
        deliver(requestId, makeRequest(requestId));
        return requestId;
    }

    private string beginRequest(PendingKind kind, bool requireUsableView = true) {
        if (abandoned) {
            emitNotice(
                    "error: this agent incarnation is unavailable; a fresh replacement is required");
            return null;
        }
        auto requestId = i"$(idPrefix)-request-$(++sequence)".text;
        PendingCommand command;
        command.kind = kind;
        command.runId = null;
        pending[requestId] = command;
        if (requireUsableView && callbacks.acceptsInput !is null && !callbacks.acceptsInput()) {
            auto result = CommandResult(requestId, CommandResultKind.rejected,
                    "agent view recovery is required before submitting input");
            commandResult(result);
            return null;
        }
        return requestId;
    }

    private bool rejectOverlappingRun(string requestId) {
        foreach (otherId, command; pending) {
            if (otherId == requestId || (command.kind != PendingKind.start
                    && command.kind != PendingKind.resume))
                continue;
            commandResult(CommandResult(requestId, CommandResultKind.rejected,
                    "another turn request is already pending"));
            return true;
        }
        return false;
    }

    private void deliver(string requestId, AgentRequest request) {
        if (abandoned)
            return;
        try
            port.send(request);
        catch (Exception e) {
            auto current = requestId in pending;
            if (current is null)
                return;
            auto runId = current.runId;
            auto accepted = current.runAccepted;
            auto kind = current.kind;
            if (accepted) {
                logger.errorf("agent command transport failed after acceptance: %s",
                        e.msg).collectException;
                return;
            }
            removePending(requestId);
            clearSubmittedRun(runId);
            emitFailure(kind, CommandResult(requestId, CommandResultKind.failed, e.msg.idup));
        }
    }

    private void removePending(string requestId) {
        pending.remove(requestId);
        modelEvents.remove(requestId);
    }

    private bool takeModelEvent(string requestId, out ModelChanged changed) {
        auto event = requestId in modelEvents;
        if (event is null)
            return false;
        changed = *event;
        return true;
    }

    private string currentRunId() const {
        return acceptedRunId.length == 0 ? latestSubmittedRunId : acceptedRunId;
    }

    private void clearSubmittedRun(string runId) {
        if (latestSubmittedRunId == runId)
            latestSubmittedRunId = null;
        if (acceptedRunId == runId)
            acceptedRunId = null;
    }

    private void emitFailure(PendingKind kind, CommandResult result) {
        auto error = result.error.length == 0 ? operationName(kind)
            ~ " command failed" : result.error;
        if (kind == PendingKind.model && error.startsWith("Invalid model index"))
            error = "error: " ~ error;
        else if (!error.startsWith("error:") && !error.startsWith("failed "))
            error = "error: " ~ error;
        emitNotice(error);
    }

    private void emitModelChanged(ModelChanged changed) {
        if (changed.recomputingPrompt)
            emitNotice("recomputing system prompt\u2026");
        emitNotice(i"switched agent model: $(changed.oldModel) -> $(changed.selection.model) context: $(
                changed.stats.contextMax)".text);
    }

    private void emitNotice(string notice) {
        if (callbacks.notice is null)
            return;
        try
            callbacks.notice(notice.idup);
        catch (Exception e)
            logger.errorf("command notice publication failed: %s", e.msg).collectException;
    }

    private static string operationName(PendingKind kind) @safe pure {
        final switch (kind) {
        case PendingKind.start:
            return "start turn";
        case PendingKind.resume:
            return "resume turn";
        case PendingKind.stop:
            return "stop turn";
        case PendingKind.pause:
            return "pause turn";
        case PendingKind.clear:
            return "clear";
        case PendingKind.compact:
            return "compact";
        case PendingKind.model:
            return "model change";
        case PendingKind.refresh:
            return "prompt refresh";
        case PendingKind.subscribe:
            return "stats subscription";
        case PendingKind.shutdown:
            return "shutdown";
        }
    }
}

version (unittest) {
    package final class RecordingAgentRequestPort : AgentRequestPort {
        AgentRequest[] sent;
        size_t sendAttempts;
        bool failNext;
        void delegate(AgentRequest) beforeSend;

        override void send(AgentRequest request) {
            ++sendAttempts;
            if (beforeSend !is null)
                beforeSend(request);
            if (failNext) {
                failNext = false;
                throw new Exception("recorded send failure");
            }
            sent ~= request;
        }
    }

    /// The receiving end of a `pauseTurn` put: the agent's message method, named exactly as `ActorAgentRequestPort.send` dispatches it.
    package final class PauseTarget {
        PauseTurn received;
        size_t calls;

        void pauseTurn(PauseTurn command) {
            received = command;
            ++calls;
        }
    }
}

@("run commands correlate acceptance and terminal completion exactly once")
unittest {
    import llm.chat : Chat, Message, Role;
    import std.json : JSONValue, parseJSON;

    auto port = new RecordingAgentRequestPort;
    string[] notices;
    AgentStats[] stats;
    TurnTerminal retainedTerminal;
    size_t terminals;
    ActorCommandCallbacks callbacks;
    callbacks.notice = (string value) { notices ~= value; };
    callbacks.stats = (AgentStats value) { stats ~= value; };
    callbacks.terminal = (TurnTerminal value) {
        ++terminals;
        retainedTerminal = value;
    };
    auto client = new ActorCommandClient(port, WeakAddress.init, callbacks, "test");

    auto query = "original query".dup;
    auto requestId = client.startTurn(cast(string) query);
    query[] = 'X';
    assert(port.sent.length == 1);
    port.sent[0].match!((StartTurn command) {
        assert(command.requestId == requestId);
        assert(command.runId == requestId ~ "-run");
        assert(command.query == "original query");
    }, (_) => assert(false));

    auto accepted = CommandResult(requestId, CommandResultKind.accepted, null);
    client.commandResult(accepted);
    client.commandResult(accepted);
    assert(client.hasPending(requestId));
    assert(client.status.activeRunId == requestId ~ "-run");
    assert(notices.length == 0);

    TurnTerminal terminal;
    terminal.runId = requestId ~ "-run";
    terminal.terminalId = "terminal-1";
    terminal.finalStats = AgentStats(4, 40, 36, 2.0, "model-a");
    terminal.execution.result.status = ProcessResult.Status.agentStuckInLoop;
    auto chatContent = "chat-content".dup;
    auto sessionId = "session-id".dup;
    auto absolutePath = "/tmp/session.json".dup;
    auto title = "session-title".dup;
    auto preview = "session-preview".dup;
    terminal.execution.result.chat = [
        Chat.MessageT(Message(Role.user, false, cast(string) chatContent, null))
    ];
    terminal.session.descriptor.sessionId = cast(string) sessionId;
    terminal.session.descriptor.absolutePath = cast(string) absolutePath;
    terminal.session.title = cast(string) title;
    terminal.session.preview = cast(string) preview;
    terminal.session.extra = parseJSON(`{"nested":{"value":"original"}}`);
    client.turnTerminal(terminal);
    client.turnTerminal(terminal);
    client.commandResult(accepted);
    assert(!client.hasPending(requestId));
    assert(terminals == 1 && stats.length == 1);
    assert(notices.length == 1 && notices[0].startsWith("harness: Agent forcefully terminated"));

    chatContent[] = 'X';
    sessionId[] = 'X';
    absolutePath[] = 'X';
    title[] = 'X';
    preview[] = 'X';
    terminal.session.extra["nested"] = JSONValue(["value": JSONValue("mutated")]);
    retainedTerminal.execution.result.chat[0].match!((Message value) {
        assert(value.content == "chat-content");
    }, (_) => assert(false));
    assert(retainedTerminal.session.descriptor.sessionId == "session-id");
    assert(retainedTerminal.session.descriptor.absolutePath == "/tmp/session.json");
    assert(retainedTerminal.session.title == "session-title");
    assert(retainedTerminal.session.preview == "session-preview");
    assert(retainedTerminal.session.extra["nested"]["value"].str == "original");

    auto resumeId = client.resumeTurn();
    client.commandResult(CommandResult(resumeId, CommandResultKind.accepted, null));
    client.commandResult(CommandResult(resumeId, CommandResultKind.accepted, null));
    assert(notices.length == 2 && notices[$ - 1] == "harness: Continue requested");
    client.commandResult(CommandResult(resumeId, CommandResultKind.rejected, "late rejection"));
    assert(client.hasPending(resumeId));
    assert(notices.length == 2);
}

@("overlapping starts reject locally and stop targets the sole outstanding run")
unittest {
    auto port = new RecordingAgentRequestPort;
    string[] notices;
    size_t terminals;
    ActorCommandCallbacks callbacks;
    callbacks.notice = (string value) { notices ~= value; };
    callbacks.terminal = (TurnTerminal _) { ++terminals; };
    auto client = new ActorCommandClient(port, WeakAddress.init, callbacks, "test");

    auto firstId = client.startTurn("first");
    auto secondId = client.startTurn("second");
    assert(secondId.length != 0);
    assert(!client.hasPending(secondId));
    assert(client.hasPending(firstId));
    assert(port.sent.length == 1);
    assert(notices == ["error: another turn request is already pending"]);

    auto stopId = client.stopTurn();
    assert(port.sent.length == 2);
    port.sent[1].match!((StopTurn command) {
        assert(command.runId == firstId ~ "-run");
    }, (_) => assert(false));

    client.commandResult(CommandResult(firstId, CommandResultKind.accepted, null));
    client.commandResult(CommandResult(stopId, CommandResultKind.accepted, null));
    client.commandResult(CommandResult(secondId, CommandResultKind.rejected, "late duplicate"));
    TurnTerminal terminal;
    terminal.runId = firstId ~ "-run";
    terminal.terminalId = "first-terminal";
    client.turnTerminal(terminal);
    client.turnTerminal(terminal);
    assert(terminals == 1);
    assert(!client.hasPending(firstId));
    assert(notices == [
        "error: another turn request is already pending",
        "harness: Stop requested"
    ]);

    auto resumedId = client.resumeTurn();
    assert(client.hasPending(resumedId));
    assert(port.sent.length == 3);
}

@("ordinary command replies and model events complete only their matching request")
unittest {
    auto port = new RecordingAgentRequestPort;
    string[] notices;
    size_t modelAcknowledgments;
    ActorCommandCallbacks callbacks;
    callbacks.notice = (string value) { notices ~= value; };
    callbacks.modelChanged = (ModelChanged _) { ++modelAcknowledgments; };
    auto client = new ActorCommandClient(port, WeakAddress.init, callbacks, "test");

    auto modelId = client.changeModel("model-b");
    ModelChanged changed;
    changed.requestId = modelId;
    changed.oldModel = "model-a";
    changed.selection = ModelSelectionSnapshot("agent-a", 1, "model-b");
    changed.recomputingPrompt = true;
    changed.stats = AgentStats(5, 200, 180, 1.0, "model-b");
    assert(client.modelChanged(changed));
    assert(!client.modelChanged(changed));
    assert(modelAcknowledgments == 1 && notices.length == 0);

    auto success = CommandResult(modelId, CommandResultKind.succeeded, null);
    client.commandResult(success);
    client.commandResult(success);
    assert(notices == [
        "recomputing system prompt\u2026",
        "switched agent model: model-a -> model-b context: 200"
    ]);

    auto clearId = client.clearChat();
    client.commandResult(CommandResult(clearId, CommandResultKind.rejected,
            "clear is waiting-only"));
    client.commandResult(CommandResult(clearId, CommandResultKind.succeeded, null));
    auto compactId = client.forceCompact();
    client.commandResult(CommandResult(compactId, CommandResultKind.failed,
            "compression commit failed"));
    auto refreshId = client.refreshPrompt();
    client.commandResult(CommandResult(refreshId, CommandResultKind.succeeded, null));
    assert(notices.length == 4);
    assert(notices[$ - 2] == "error: clear is waiting-only");
    assert(notices[$ - 1] == "error: compression commit failed");
    assert(port.sent.length == 4);

    auto reorderedId = client.changeModel("model-c");
    client.commandResult(CommandResult(reorderedId, CommandResultKind.succeeded, null));
    client.commandResult(CommandResult(reorderedId, CommandResultKind.failed, "stale failure"));
    assert(client.hasPending(reorderedId));
    ModelChanged reordered;
    reordered.requestId = reorderedId;
    reordered.oldModel = "model-b";
    reordered.selection = ModelSelectionSnapshot("agent-a", 2, "model-c");
    reordered.stats = AgentStats(5, 300, 270, 1.0, "model-c");
    assert(client.modelChanged(reordered));
    assert(!client.hasPending(reorderedId));
    assert(notices[$ - 1] == "switched agent model: model-b -> model-c context: 300");
}

@("stop completion is independent from the active run waiter and stale replies are ignored")
unittest {
    auto port = new RecordingAgentRequestPort;
    string[] notices;
    ActorCommandCallbacks callbacks;
    callbacks.notice = (string value) { notices ~= value; };
    auto client = new ActorCommandClient(port, WeakAddress.init, callbacks, "test");

    auto startId = client.startTurn("query");
    client.commandResult(CommandResult(startId, CommandResultKind.accepted, null));
    auto stopId = client.stopTurn();
    port.sent[1].match!((StopTurn command) {
        assert(command.runId == startId ~ "-run");
    }, (_) => assert(false));
    client.commandResult(CommandResult(stopId, CommandResultKind.accepted, null));
    client.commandResult(CommandResult(stopId, CommandResultKind.accepted, null));
    client.commandResult(CommandResult("unknown", CommandResultKind.failed, "ignored"));
    assert(notices == ["harness: Stop requested"]);
    assert(client.hasPending(startId) && !client.hasPending(stopId));
}

@("view recovery and transport failure do not queue deferred input")
unittest {
    auto port = new RecordingAgentRequestPort;
    string[] notices;
    bool inputEnabled;
    ActorCommandCallbacks callbacks;
    callbacks.notice = (string value) { notices ~= value; };
    callbacks.acceptsInput = () => inputEnabled;
    auto client = new ActorCommandClient(port, WeakAddress.init, callbacks, "test");

    assert(client.startTurn("blocked") is null);
    assert(client.resumeTurn() is null);
    assert(client.clearChat() is null);
    assert(client.forceCompact() is null);
    assert(client.changeModel("one") is null);
    assert(client.refreshPrompt() is null);
    assert(port.sendAttempts == 0 && client.status.pendingRequests == 0);
    assert(notices.length == 6);

    auto stopId = client.stopTurn();
    assert(stopId.length != 0 && port.sent.length == 1);
    inputEnabled = true;
    port.failNext = true;
    auto failedId = client.startTurn("not queued");
    assert(!client.hasPending(failedId));
    assert(port.sendAttempts == 2 && port.sent.length == 1);
    assert(notices[$ - 1] == "error: recorded send failure");

    const noticeCount = notices.length;
    port.beforeSend = (AgentRequest request) {
        request.match!((StartTurn command) {
            client.commandResult(CommandResult(command.requestId,
                CommandResultKind.accepted, null));
        }, (_) => assert(false));
    };
    port.failNext = true;
    auto acceptedId = client.startTurn("accepted before transport failure");
    assert(client.hasPending(acceptedId));
    assert(notices.length == noticeCount);
    port.beforeSend = null;
    TurnTerminal terminal;
    terminal.runId = acceptedId ~ "-run";
    terminal.terminalId = "accepted-after-error";
    client.turnTerminal(terminal);
    assert(!client.hasPending(acceptedId));
    assert(client.status.activeRunId.length == 0);
    assert(client.status.lastTerminalId == terminal.terminalId);
}

@("stats subscription and immutable metadata events flow independently of command completion")
unittest {
    import my.actor : scopedActor;

    auto host = scopedActor;
    auto port = new RecordingAgentRequestPort;
    AgentStats[] stats;
    ModelSelectionSnapshot[] selections;
    SkillManifestSnapshot[] manifests;
    ActorCommandCallbacks callbacks;
    callbacks.stats = (AgentStats value) { stats ~= value; };
    callbacks.modelSelection = (ModelSelectionSnapshot value) {
        selections ~= value;
    };
    callbacks.skillManifest = (SkillManifestSnapshot value) { manifests ~= value; };
    auto client = new ActorCommandClient(port, host.address(), callbacks, "test");

    auto requestId = client.subscribeStats();
    assert(client.hasPending(requestId));
    port.sent[0].match!((SubscribeStats command) {
        assert(command.requestId == requestId && command.subscriber == host.address());
    }, (_) => assert(false));
    client.agentStats(AgentStats(1, 10, 9, 1.0, "model-a"));
    client.modelSelection(ModelSelectionSnapshot("agent-a", 0, "model-a"));
    client.skillManifest(SkillManifestSnapshot("agent-a", null));
    client.commandResult(CommandResult(requestId, CommandResultKind.succeeded, null));
    client.commandResult(CommandResult(requestId, CommandResultKind.failed, "late failure"));
    assert(stats.length == 1 && selections.length == 1 && manifests.length == 1);
    assert(!client.hasPending(requestId));
}

@("incarnation abandonment settles accepted and unaccepted operations exactly once without replay")
unittest {
    import std.algorithm : any, canFind;

    auto port = new RecordingAgentRequestPort;
    CommandResult[] losses;
    TurnTerminal[] terminals;
    ActorCommandCallbacks callbacks;
    callbacks.lostOperation = (CommandResult result) { losses ~= result; };
    callbacks.terminal = (TurnTerminal result) { terminals ~= result; };
    auto client = new ActorCommandClient(port, WeakAddress.init, callbacks, "lost-run");
    auto startId = client.startTurn("accepted work");
    client.commandResult(CommandResult(startId, CommandResultKind.accepted));
    auto clearId = client.clearChat();
    auto stopId = client.stopTurn();
    assert(client.status.pendingRequests == 3);

    assert(client.abandonIncarnation("injected primary death") == 3);
    assert(losses.length == 3 && terminals.length == 1);
    assert(losses.any!(r => r.requestId == startId && r.error.canFind("unconfirmed")));
    assert(losses.any!(r => r.requestId == clearId));
    assert(losses.any!(r => r.requestId == stopId));
    assert(terminals[0].runId == startId ~ "-run");
    assert(terminals[0].terminalId.canFind("lost"));
    assert(terminals[0].execution.kind == ExecutionKind.failed);
    assert(terminals[0].persistence.kind == PersistenceKind.error);
    assert(terminals[0].presentation.kind == PresentationKind.recoveryRequired);
    assert(!terminals[0].resumeAllowed);
    assert(client.status.pendingRequests == 0 && client.status.activeRunId.length == 0);
    assert(client.status.incarnationAbandoned && client.status.lastTerminalId.length == 0);
    assert(client.abandonIncarnation("duplicate death") == 0);

    const sent = port.sent.length;
    assert(client.startTurn("must not reach dead actor") is null);
    assert(client.resumeTurn() is null);
    assert(port.sent.length == sent);
    client.commandResult(CommandResult(startId, CommandResultKind.failed, "late dead-agent reply"));
    client.commandResult(CommandResult(clearId, CommandResultKind.succeeded));
    TurnTerminal late;
    late.runId = startId ~ "-run";
    late.terminalId = "late-dead-terminal";
    client.turnTerminal(late);
    assert(losses.length == 3 && terminals.length == 1);
    assert(client.status.lastTerminalId.length == 0);

    auto preacceptPort = new RecordingAgentRequestPort;
    losses = null;
    terminals = null;
    auto preaccept = new ActorCommandClient(preacceptPort, WeakAddress.init,
            callbacks, "preaccept-run");
    auto pendingId = preaccept.startTurn("acceptance not observed");
    assert(preaccept.abandonIncarnation("injected death before acceptance") == 1);
    assert(losses.length == 1 && losses[0].requestId == pendingId);
    assert(terminals.length == 0 && preaccept.status.pendingRequests == 0);
    assert(preaccept.status.incarnationAbandoned);
}

@("shutdown submits correlated request and operation identities")
unittest {
    auto port = new RecordingAgentRequestPort;
    auto client = new ActorCommandClient(port, WeakAddress.init,
            ActorCommandCallbacks.init, "test");
    auto shutdownId = client.shutdown("user shutdown");
    assert(port.sent.length == 1);
    port.sent[0].match!((Shutdown command) {
        assert(command.shutdownId == shutdownId);
        assert(command.requestId.length != 0 && command.reason == "user shutdown");
    }, (_) => assert(false));
}

@("a PauseTurn sent through ActorAgentRequestPort reaches the agent's pauseTurn handler")
unittest {
    import std.datetime : Clock;
    import my.actor : ActorShell, makeAddress;
    import my.actor.registration : implActor;

    auto shell = ActorShell(makeAddress);
    auto target = new PauseTarget;
    implActor(target, &shell);
    auto port = new ActorAgentRequestPort(shell.address);

    port.send(AgentRequest(PauseTurn("id-1", 7)));
    shell.process(Clock.currTime);

    assert(target.calls == 1, "the pause command reached the agent's handler once");
    assert(target.received.requestId == "id-1", target.received.requestId);
    assert(target.received.sweepId == 7, text(target.received.sweepId));
}
