/// Common close, finalization, and host-deduplication boundary for accepted agent runs.
/// The active run is invalidated before any commit, view, stats, or terminal publication is attempted.
module llm.agent.run_finalizer;

import logger = std.logger;
import std.algorithm : map;
import std.array : array;
import std.json : JSONValue, parseJSON;
import std.sumtype : match;

import llm.agent.protocol;
import llm.agent.session_port : SessionMetaSnapshot;
import llm.chat : Chat, Message, Role, ToolMessage, ToolResponse, VisionMessage;
import llm.types : ProcessResult;

interface RunFinalizationPort {
    PersistenceOutcome commitClosedRun();
    bool durableResumeAllowed();
    PresentationOutcome closeFinalView(TurnTerminal terminal);
    AgentStats finalStats();
    SessionMetaSnapshot finalSession();
    void publishFinalStats(AgentStats stats);
    void publishTurnTerminal(TurnTerminal terminal);
}

struct RunFinalizationResult {
    TurnTerminal terminal;
    bool hostPublished;
    string hostError;
    string statsError;
    bool deferredSwitchAllowed;
}

final class RunFinalizer {
    private string activeRunId;
    private ulong terminalSequence;
    private bool hasLastResult;
    private RunFinalizationResult lastResult;

    bool begin(string runId) {
        if (activeRunId.length != 0 || runId.length == 0)
            return false;
        activeRunId = runId.idup;
        hasLastResult = false;
        lastResult = RunFinalizationResult.init;
        return true;
    }

    bool active() const @safe nothrow {
        return activeRunId.length != 0;
    }

    string runId() const @safe nothrow {
        return activeRunId;
    }

    string lastTerminalId() const @safe nothrow {
        return hasLastResult ? lastResult.terminal.terminalId : null;
    }

    RunFinalizationResult finish(TurnTerminal terminal, RunFinalizationPort port)
    in (port !is null) {
        if (!active && hasLastResult && terminal.runId == lastResult.terminal.runId)
            return ownedFinalizationResult(lastResult);
        if (!active || terminal.runId != activeRunId) {
            RunFinalizationResult rejected;
            rejected.hostError = "terminal does not identify the active run";
            return rejected;
        }

        ++terminalSequence;
        terminal.terminalId = terminal.runId ~ "-terminal-" ~ decimal(terminalSequence);
        activeRunId = null;

        try
            terminal.persistence = port.commitClosedRun();
        catch (Exception e) {
            terminal.persistence.kind = PersistenceKind.error;
            terminal.persistence.dirty = true;
            appendError(terminal.persistence.error, "closed-run commit", e.msg);
        }

        try
            terminal.resumeAllowed = port.durableResumeAllowed();
        catch (Exception e) {
            terminal.resumeAllowed = false;
            appendError(terminal.persistence.error, "durable resume permission", e.msg);
        }

        try {
            auto close = port.closeFinalView(terminal);
            mergePresentation(terminal.presentation, close);
        } catch (Exception e) {
            terminal.presentation.kind = PresentationKind.recoveryRequired;
            appendError(terminal.presentation.error, "final view close", e.msg);
        }

        RunFinalizationResult result;
        try
            terminal.finalStats = port.finalStats();
        catch (Exception e)
            appendError(result.statsError, "final stats snapshot", e.msg);
        try
            terminal.session = port.finalSession();
        catch (Exception e) {
            appendError(result.hostError, "final session snapshot", e.msg);
            logger.errorf("terminal %s session snapshot failed: %s", terminal.terminalId, e.msg);
        }

        result.terminal = terminal;
        try {
            auto stats = terminal.finalStats;
            stats.model = stats.model.idup;
            port.publishFinalStats(stats);
        } catch (Exception e) {
            appendError(result.statsError, "final stats publication", e.msg);
            logger.errorf("terminal %s stats publication failed: %s", terminal.terminalId, e.msg);
        }

        try {
            result.terminal = ownedTurnTerminal(terminal);
            auto outgoing = ownedTurnTerminal(terminal);
            scope (exit)
                outgoing = TurnTerminal.init;
            port.publishTurnTerminal(outgoing);
            result.hostPublished = true;
        } catch (Exception e) {
            result.hostPublished = false;
            appendError(result.hostError, "terminal publication", e.msg);
            logger.errorf("terminal %s host publication failed: %s", terminal.terminalId, e.msg);
        }

        result.deferredSwitchAllowed = result.terminal.persistence.kind != PersistenceKind.error
            && result.terminal.presentation.kind == PresentationKind.success;
        hasLastResult = true;
        lastResult = ownedFinalizationResult(result);
        return result;
    }

    private static string decimal(ulong value) {
        import std.conv : to;

        return value.to!string;
    }

    private static void appendError(ref string target, string operation, string error) {
        if (target.length != 0)
            target ~= "; ";
        target ~= operation ~ ": " ~ error;
    }

    private static void mergePresentation(ref PresentationOutcome current, PresentationOutcome close) {
        if (close.kind == PresentationKind.success)
            return;
        if (close.kind == PresentationKind.recoveryRequired
                || current.kind == PresentationKind.success)
            current.kind = close.kind;
        if (current.error.length != 0 && close.error.length != 0)
            current.error ~= "; ";
        current.error ~= close.error;
    }
}

TurnTerminal ownedTurnTerminal(TurnTerminal source) {
    source.runId = source.runId.idup;
    source.terminalId = source.terminalId.idup;
    source.execution.error = source.execution.error.idup;
    source.execution.result = ownedProcessResult(source.execution.result);
    source.persistence.error = source.persistence.error.idup;
    source.presentation.error = source.presentation.error.idup;
    source.finalStats.model = source.finalStats.model.idup;
    source.session.descriptor.sessionId = source.session.descriptor.sessionId.idup;
    source.session.descriptor.absolutePath = source.session.descriptor.absolutePath.idup;
    source.session.title = source.session.title.idup;
    source.session.preview = source.session.preview.idup;
    source.session.extra = ownedJson(source.session.extra);
    return source;
}

private RunFinalizationResult ownedFinalizationResult(RunFinalizationResult source) {
    source.terminal = ownedTurnTerminal(source.terminal);
    source.hostError = source.hostError.idup;
    source.statsError = source.statsError.idup;
    return source;
}

private ProcessResult ownedProcessResult(ProcessResult source) {
    source.chat = source.chat.map!(message => message.match!(
            (Message value) => Chat.MessageT(ownedMessage(value)),
            (ToolMessage value) => Chat.MessageT(ownedMessage(value)),
            (ToolResponse value) => Chat.MessageT(ownedMessage(value)),
            (VisionMessage value) => Chat.MessageT(ownedMessage(value)))).array;
    return source;
}

private JSONValue ownedJson(JSONValue source) {
    return parseJSON(source.toString());
}

private Message ownedMessage(Message source) {
    source.content = source.content.idup;
    source.thinking = source.thinking.idup;
    source.metadata = ownedJson(source.metadata);
    source.saveData = ownedJson(source.saveData);
    return source;
}

private ToolMessage ownedMessage(ToolMessage source) {
    source.thinking = source.thinking.idup;
    source.toolCalls = ownedJson(source.toolCalls);
    source.metadata = ownedJson(source.metadata);
    source.saveData = ownedJson(source.saveData);
    return source;
}

private ToolResponse ownedMessage(ToolResponse source) {
    source.content = source.content.idup;
    source.toolCallId = source.toolCallId.idup;
    source.toolName = source.toolName.idup;
    source.metadata = ownedJson(source.metadata);
    source.saveData = ownedJson(source.saveData);
    return source;
}

private VisionMessage ownedMessage(VisionMessage source) {
    source.content = source.content.idup;
    source.imageDataUrl = source.imageDataUrl.idup;
    source.metadata = ownedJson(source.metadata);
    return source;
}

enum TerminalReceptionKind : ubyte {
    accepted,
    duplicate,
    stale
}

struct TerminalReception {
    TerminalReceptionKind kind;
    bool acknowledged;
    bool releaseWaiter;
    bool applySideEffects;
}

/// Host-side identity gate for one outstanding model-turn waiter and its most recent terminal.
final class RunTerminalTracker {
    private string expectedRunId;
    private string lastRunId;
    private string lastTerminalId;
    private bool waiterPending;

    void expect(string runId) {
        expectedRunId = runId.idup;
        waiterPending = true;
    }

    TerminalReception receive(TurnTerminal terminal) {
        TerminalReception reception;
        if (terminal.runId == lastRunId && terminal.terminalId == lastTerminalId) {
            reception.kind = TerminalReceptionKind.duplicate;
            reception.acknowledged = true;
            logger.tracef("duplicate terminal %s/%s acknowledged without replay",
                    terminal.runId, terminal.terminalId);
            return reception;
        }
        if (terminal.runId != expectedRunId) {
            reception.kind = TerminalReceptionKind.stale;
            return reception;
        }

        reception.kind = TerminalReceptionKind.accepted;
        reception.acknowledged = true;
        reception.releaseWaiter = waiterPending;
        reception.applySideEffects = true;
        waiterPending = false;
        expectedRunId = null;
        lastRunId = terminal.runId.idup;
        lastTerminalId = terminal.terminalId.idup;
        return reception;
    }
}

version (unittest) {
    private final class FakeFinalizationPort : RunFinalizationPort {
        RunFinalizer finalizer;
        string[] events;
        bool commitThrows;
        bool viewThrows;
        bool statsThrows;
        bool hostThrows;
        bool durable = true;
        bool durableThrows;
        PersistenceOutcome commit;
        PresentationOutcome view;
        AgentStats stats;
        SessionMetaSnapshot session;
        TurnTerminal terminal;

        override PersistenceOutcome commitClosedRun() {
            assert(!finalizer.active, "the run was still active during its safety commit");
            events ~= "commit";
            if (commitThrows)
                throw new Exception("injected commit failure");
            return commit;
        }

        override bool durableResumeAllowed() {
            if (durableThrows)
                throw new Exception("injected durable resume permission failure");
            return durable;
        }

        override PresentationOutcome closeFinalView(TurnTerminal terminal) {
            assert(!finalizer.active, "the run was still active during final view close");
            events ~= "view";
            if (viewThrows)
                throw new Exception("injected view failure");
            return view;
        }

        override AgentStats finalStats() {
            if (statsThrows)
                throw new Exception("injected stats snapshot failure");
            return stats;
        }

        override SessionMetaSnapshot finalSession() {
            return session;
        }

        override void publishFinalStats(AgentStats stats) {
            events ~= "stats";
            if (statsThrows)
                throw new Exception("injected stats publication failure");
        }

        override void publishTurnTerminal(TurnTerminal terminal) {
            assert(!finalizer.active, "the run was still active during terminal publication");
            events ~= "terminal";
            if (hostThrows)
                throw new Exception("injected host failure");
            this.terminal = terminal;
        }
    }
}

@("run finalization closes identity once before independent cleanup and publication")
@system unittest {
    auto finalizer = new RunFinalizer;
    auto port = new FakeFinalizationPort;
    port.finalizer = finalizer;
    port.commit = PersistenceOutcome(PersistenceKind.success, null, false);
    port.view = PresentationOutcome(PresentationKind.success, null);
    port.stats.model = "model";
    port.session.descriptor.sessionId = "session";
    assert(finalizer.begin("run-1"));

    TurnTerminal input;
    input.runId = "run-1";
    input.execution.kind = ExecutionKind.stopped;
    input.resumeAllowed = true;
    auto result = finalizer.finish(input, port);
    assert(result.hostPublished);
    assert(port.events == ["commit", "view", "stats", "terminal"]);
    assert(result.terminal.execution.kind == ExecutionKind.stopped);
    assert(result.terminal.persistence.kind == PersistenceKind.success);
    assert(result.terminal.presentation.kind == PresentationKind.success);
    assert(result.terminal.resumeAllowed);
    assert(result.deferredSwitchAllowed);
    assert(result.terminal.terminalId != result.terminal.runId);
    assert(port.terminal.terminalId == result.terminal.terminalId);

    auto duplicate = finalizer.finish(input, port);
    assert(duplicate.terminal.terminalId == result.terminal.terminalId);
    assert(port.events.length == 4);
}

@("commit view stats and host failures preserve the available execution truth")
@system unittest {
    auto finalizer = new RunFinalizer;
    auto port = new FakeFinalizationPort;
    port.finalizer = finalizer;
    port.commitThrows = true;
    port.viewThrows = true;
    port.statsThrows = true;
    port.hostThrows = true;
    assert(finalizer.begin("run-errors"));

    TurnTerminal input;
    input.runId = "run-errors";
    input.execution.kind = ExecutionKind.processResult;
    input.execution.result.status = ProcessResult.Status.unknownFailure;
    input.presentation.kind = PresentationKind.failure;
    input.presentation.error = "result projection failed";
    input.resumeAllowed = true;
    auto result = finalizer.finish(input, port);
    assert(result.terminal.execution.kind == ExecutionKind.processResult);
    assert(result.terminal.execution.result.status == ProcessResult.Status.unknownFailure);
    assert(result.terminal.persistence.kind == PersistenceKind.error);
    assert(result.terminal.persistence.dirty);
    assert(result.terminal.presentation.kind == PresentationKind.recoveryRequired);
    assert(result.terminal.presentation.error.length > input.presentation.error.length);
    assert(result.terminal.resumeAllowed);
    assert(result.statsError.length != 0);
    assert(!result.hostPublished);
    assert(result.hostError.length != 0);
    assert(port.terminal.terminalId.length == 0, "abandoned delivery reported false host receipt");
    assert(!result.deferredSwitchAllowed);
    assert(port.events == ["commit", "view", "stats", "terminal"]);
}

@("host terminal duplicates release one waiter and never repeat session effects")
@system unittest {
    auto tracker = new RunTerminalTracker;
    tracker.expect("run-1");
    TurnTerminal terminal;
    terminal.runId = "run-1";
    terminal.terminalId = "terminal-1";

    size_t waiterReleases;
    size_t sessionEffects;
    foreach (_; 0 .. 2) {
        auto reception = tracker.receive(terminal);
        assert(reception.acknowledged);
        if (reception.releaseWaiter)
            ++waiterReleases;
        if (reception.applySideEffects)
            ++sessionEffects;
    }
    assert(waiterReleases == 1);
    assert(sessionEffects == 1);

    TurnTerminal stale;
    stale.runId = "run-0";
    stale.terminalId = "terminal-0";
    auto ignored = tracker.receive(stale);
    assert(ignored.kind == TerminalReceptionKind.stale);
    assert(!ignored.acknowledged);
    assert(!ignored.releaseWaiter);
    assert(!ignored.applySideEffects);
}

@("all terminal chat variants are faithfully owned across host return and cached copies")
@system unittest {
    static void assertVariants(TurnTerminal terminal, string context) {
        assert(terminal.execution.result.chat.length == 4, context);
        terminal.execution.result.chat[0].match!((Message value) {
            assert(value.content == "message-original", context);
            assert(value.thinking == "message-thinking", context);
            assert(value.metadata["nested"]["value"].str == "message-meta", context);
            assert(value.saveData["tag"].str == "message-save", context);
            assert(value.turnId == 11, context);
        }, (_) { assert(false, context); });
        terminal.execution.result.chat[1].match!((ToolMessage value) {
            assert(value.thinking == "tool-thinking", context);
            assert(value.toolCalls.array[0]["id"].str == "call-original", context);
            assert(value.metadata["nested"]["value"].str == "tool-meta", context);
            assert(value.saveData["tag"].str == "tool-save", context);
            assert(value.turnId == 12, context);
        }, (_) { assert(false, context); });
        terminal.execution.result.chat[2].match!((ToolResponse value) {
            assert(value.content == "response-original", context);
            assert(value.toolCallId == "call-original", context);
            assert(value.toolName == "tool-original", context);
            assert(value.metadata["nested"]["value"].str == "response-meta", context);
            assert(value.saveData["tag"].str == "response-save", context);
            assert(value.turnId == 13, context);
        }, (_) { assert(false, context); });
        terminal.execution.result.chat[3].match!((VisionMessage value) {
            assert(value.content == "vision-original", context);
            assert(value.imageDataUrl == "data:image/png;base64,original", context);
            assert(value.metadata["nested"]["value"].str == "vision-meta", context);
            assert(value.turnId == 14, context);
        }, (_) { assert(false, context); });
    }

    auto messageContent = "message-original".dup;
    auto messageMetadata = parseJSON(`{"nested":{"value":"message-meta"}}`);
    auto message = Message(Role.assistant, false, cast(string) messageContent,
            "message-thinking", messageMetadata, parseJSON(`{"tag":"message-save"}`));
    message.turnId = 11;
    auto toolThinking = "tool-thinking".dup;
    auto toolMetadata = parseJSON(`{"nested":{"value":"tool-meta"}}`);
    auto toolCalls = parseJSON(`[{"id":"call-original","type":"function",`
            ~ `"function":{"name":"tool-original","arguments":"{}"}}]`);
    auto toolCall = ToolMessage(cast(string) toolThinking, toolCalls,
            toolMetadata, parseJSON(`{"tag":"tool-save"}`));
    toolCall.turnId = 12;
    auto responseContent = "response-original".dup;
    auto responseMetadata = parseJSON(`{"nested":{"value":"response-meta"}}`);
    auto response = ToolResponse(cast(string) responseContent, "call-original",
            "tool-original", true, responseMetadata, parseJSON(`{"tag":"response-save"}`));
    response.turnId = 13;
    auto visionContent = "vision-original".dup;
    auto visionImageData = "data:image/png;base64,original".dup;
    auto visionMetadata = parseJSON(`{"nested":{"value":"vision-meta"}}`);
    auto vision = VisionMessage(cast(string) visionContent,
            cast(string) visionImageData, visionMetadata);
    vision.turnId = 14;

    TurnTerminal input;
    input.runId = "owned-run";
    input.execution.kind = ExecutionKind.processResult;
    input.execution.result.chat = [
        Chat.MessageT(message), Chat.MessageT(toolCall),
        Chat.MessageT(response), Chat.MessageT(vision)
    ];
    auto finalizer = new RunFinalizer;
    auto port = new FakeFinalizationPort;
    port.finalizer = finalizer;
    port.commit = PersistenceOutcome(PersistenceKind.success, null, false);
    port.view = PresentationOutcome(PresentationKind.success, null);
    assert(finalizer.begin(input.runId));
    auto returned = finalizer.finish(input, port);
    assert(returned.hostPublished);
    assertVariants(returned.terminal, "returned terminal lost a chat variant");
    assertVariants(port.terminal, "host terminal lost a chat variant");

    messageContent[0] = 'X';
    messageMetadata["nested"]["value"] = "source-mutated";
    toolThinking[0] = 'X';
    toolCalls.array[0]["id"] = "source-mutated";
    toolMetadata["nested"]["value"] = "source-mutated";
    responseContent[0] = 'X';
    responseMetadata["nested"]["value"] = "source-mutated";
    visionContent[0] = 'X';
    visionImageData[0] = 'X';
    visionMetadata["nested"]["value"] = "source-mutated";
    assertVariants(returned.terminal, "source mutation reached returned terminal");
    assertVariants(port.terminal, "source mutation reached host terminal");

    port.terminal.execution.result.chat[0] = Chat.MessageT(Message(Role.assistant,
            false, "host-mutated", "host-thinking"));
    port.terminal.execution.result.chat[3].match!((VisionMessage value) {
        value.metadata["nested"]["value"] = "host-mutated";
    }, (_) { assert(false, "host vision variant was not preserved"); });
    assertVariants(returned.terminal, "host mutation reached returned terminal");
    auto duplicate = finalizer.finish(input, port);
    assertVariants(duplicate.terminal, "host mutation reached cached terminal");

    returned.terminal.execution.result.chat[2] = Chat.MessageT(
            ToolResponse("returned-mutated", "changed-id", "changed-tool", false));
    returned.terminal.execution.result.chat[3].match!((VisionMessage value) {
        value.metadata["nested"]["value"] = "returned-mutated";
    }, (_) { assert(false, "returned vision variant was not preserved"); });
    assertVariants(duplicate.terminal, "returned mutation reached cached terminal");
    port.terminal.execution.result.chat[2].match!((ToolResponse value) {
        assert(value.content == "response-original", "returned mutation reached host terminal");
    }, (_) { assert(false, "host tool-response variant was not preserved"); });

    duplicate.terminal.execution.result.chat[1] = Chat.MessageT(
            ToolMessage("duplicate-mutated", parseJSON(`[]`)));
    auto cachedAgain = finalizer.finish(input, port);
    assertVariants(cachedAgain.terminal, "duplicate mutation reached retained terminal");
    returned.terminal.execution.result.chat[1].match!((ToolMessage value) {
        assert(value.thinking == "tool-thinking", "duplicate mutation reached returned terminal");
    }, (_) { assert(false, "returned tool-call variant was not preserved"); });
}

@("the durable resume permission reaches the returned and published terminals")
@system unittest {
    import std.algorithm : canFind;

    auto finalizer = new RunFinalizer;
    auto port = new FakeFinalizationPort;
    port.finalizer = finalizer;
    port.commit = PersistenceOutcome(PersistenceKind.success, null, false);
    port.view = PresentationOutcome(PresentationKind.success, null);
    port.durable = false;
    assert(finalizer.begin("run-closed-marker"));

    TurnTerminal input;
    input.runId = "run-closed-marker";
    input.execution.kind = ExecutionKind.completed;
    input.resumeAllowed = true;
    auto result = finalizer.finish(input, port);
    assert(!result.terminal.resumeAllowed, "the durable marker decides, not the request");
    assert(result.hostPublished && !port.terminal.resumeAllowed,
            "the published copy carries the same durable value");

    assert(finalizer.begin("run-durable-failure"));
    port.durableThrows = true;
    TurnTerminal throwing;
    throwing.runId = "run-durable-failure";
    throwing.execution.kind = ExecutionKind.completed;
    throwing.resumeAllowed = true;
    auto degraded = finalizer.finish(throwing, port);
    assert(!degraded.terminal.resumeAllowed, "a failing durable accessor closes the permission");
    assert(degraded.terminal.persistence.kind == PersistenceKind.success,
            "the commit outcome is not overwritten by the accessor failure");
    assert(degraded.terminal.persistence.error.canFind("durable resume permission"),
            degraded.terminal.persistence.error);
    assert(degraded.hostPublished && !port.terminal.resumeAllowed,
            "the published copy degrades with the returned terminal");
}
