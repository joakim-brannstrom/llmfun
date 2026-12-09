/// Externally synchronous, internally actor-driven one-shot invocation (`agent -p`). The root
/// resolves the same startup/service/session rules as the interactive entry, attaches no view,
/// starts one run through the typed command port and waits for the correlated `TurnTerminal`.
/// Console output comes from the execution/control results, never from a view snapshot, so no
/// recalled session history reaches stdout.
module llm.app_agent.actor_one_shot;

import logger = std.logger;
import std.algorithm : canFind;
import std.array : appender, empty, join;
import std.datetime : Clock, Duration, dur;
import std.parallelism : TaskPool;
import std.string : strip;

import llm.agent.actor : AgentActor, AgentBootstrap, AgentResourceFactory;
import llm.agent.production_resources : StandardAgentResourceFactory;
import llm.agent.protocol : AgentStopped, CommandResult, ExecutionKind,
    PersistenceKind, PresentationKind, Shutdown, TurnTerminal, agentStuckInLoopNotice;
import llm.agent.session_port : AgentSessionDescriptor;
import llm.agent.telemetry : AgentTelemetrySnapshot;
import llm.types : ProcessResult;
import llm.app_agent.actor_command_client : ActorAgentRequestPort,
    ActorCommandCallbacks, ActorCommandClient, AgentRequest, AgentRequestPort;
import llm.app_agent.actor_entry : installMcpInFlightCap, ignoreSigpipe,
    spawnToolRegistryAnnouncer;
import llm.app_agent.runtime_config : runtimePoolSize;
import llm.app_agent.session_port_adapter : SessionPortAdapter;
import llm.app_agent.ui : ConsoleFormatter;
import llm.app_config : UserConfig, openRagOwner, userToLlmConfig;
import llm.composition_services : BackendAdapters, CompositionServices;
import llm.config : LlmConfig, inheritCentralUiProfile,
    makeDefaultFileStructure, makeLocalSetupFileStructure, readConfig;
import llm.mcp_client : spawnMcpClients, stopMcpClients;
import llm.session : SessionId, SessionMeta, SessionStore, isValidId;
import llm.start_location : checkStartLocation;
import llm.subsystem : deinitLlmfunLocalModel, initLlmfunLocalModel;
import llm.telemetry : sendSyslog;
import llmfun_tui : TuiTurnState_Done, TuiTurnState_Running;
import llm.ui.types : UiTurnData;
import llm.ui.typed : ToolFlags, buildTypedTurns;
import my.actor : ExitReason, WeakAddress, makeSystem, scopedActor, sendExit;
import my.optional : hasValue, orElse;
import my.path : Path;

/// Upper bound for one one-shot turn and for its shutdown handshake. The bound
/// only covers a silently wedged peer; it is not a latency promise.
enum OneShotTurnBudget = 3600.dur!"seconds";
enum OneShotShutdownBudget = 120.dur!"seconds";

/// Externally observable one-shot result: process status plus the exact console
/// lines. Control truth comes from the typed terminal, never from a view.
struct OneShotOutcome {
    int code;
    string[] stdoutLines;
    string[] stderrLines;
    string requestId;
    string runId;
    string terminalId;
    string sessionId;
    string error;
    bool terminalSeen;
}

/// Resolves the session the single run is assigned to, using the same rules as
/// the interactive startup: the configured id when it still exists, otherwise
/// the newest session, otherwise a fresh one.
AgentSessionDescriptor resolveOneShotSession(Path chatDir, string configuredSessionId) {
    auto store = new SessionStore(chatDir);
    SessionMeta selected;
    auto sessions = store.list();
    auto configured = SessionId(configuredSessionId);
    if (isValidId(configured)) {
        selected.id = configured;
        foreach (candidate; sessions)
            if (candidate.id == configured) {
                selected = candidate;
                break;
            }
    }
    if (selected.id.length == 0 && sessions.length != 0)
        selected = sessions[0];
    if (selected.id.length == 0)
        selected = store.create();

    AgentSessionDescriptor descriptor;
    descriptor.sessionId = selected.id.get;
    descriptor.absolutePath = store.filePathFor(selected.id).toString;
    descriptor.writeBlocked = false;
    return descriptor;
}

/// Console lines for the terminal's own execution result. Only the closed run's
/// payload is rendered: the session history the run started from is never
/// replayed to stdout.
string[] oneShotExecutionLines(TurnTerminal terminal) {
    import std.algorithm : max;
    import std.sumtype : match;

    import llm.chat : Chat, Message, ToolMessage, ToolResponse, VisionMessage, turnIdOf;

    auto result = terminal.execution.result;
    if (result.chat.length == 0)
        return null;
    auto stamped = appender!(Chat.MessageT[])();
    long highest;
    foreach (msg; result.chat)
        highest = max(highest, turnIdOf(msg));
    const syntheticTurnId = highest + 1;
    foreach (msg; result.chat) {
        const existing = turnIdOf(msg);
        const turnId = existing != 0 ? existing : syntheticTurnId;
        stamped.put(msg.match!((Message value) {
                value.turnId = turnId;
                return Chat.MessageT(value);
            }, (ToolMessage value) {
                value.turnId = turnId;
                return Chat.MessageT(value);
            }, (ToolResponse value) {
                value.turnId = turnId;
                return Chat.MessageT(value);
            }, (VisionMessage value) {
                value.turnId = turnId;
                return Chat.MessageT(value);
            }));
    }
    auto built = buildTypedTurns(stamped.data, ToolFlags.init);
    auto formatter = new ConsoleFormatter;
    auto lines = appender!(string[]);
    foreach (turn; built.turns)
        lines.put(formatter.onTurnUpsert(UiTurnData(turn.id, TuiTurnState_Running, 0)));
    foreach (block; built.blocks)
        lines.put(formatter.onBlockUpsert(block));
    // The closed run's batch tail: the Done edge flushes the pending content.
    lines.put(formatter.onTurnUpsert(UiTurnData(0, TuiTurnState_Done, 0)));
    return lines.data;
}

/// Maps the typed terminal to process status and console streams.
OneShotOutcome oneShotOutcome(TurnTerminal terminal) {
    OneShotOutcome outcome;
    outcome.runId = terminal.runId;
    outcome.terminalId = terminal.terminalId;
    outcome.sessionId = terminal.session.descriptor.sessionId;
    outcome.terminalSeen = true;
    auto stdoutLines = appender!(string[]);
    foreach (line; oneShotExecutionLines(terminal))
        stdoutLines.put(line);
    auto stderrLines = appender!(string[]);
    if (terminal.execution.error.length != 0)
        stderrLines.put("error: " ~ terminal.execution.error);
    if (terminal.persistence.kind == PersistenceKind.error) {
        const detail = terminal.persistence.error.length
            ? terminal.persistence.error : "session persistence failed";
        stderrLines.put("error: " ~ detail);
    }
    if (terminal.presentation.kind != PresentationKind.success
            && terminal.presentation.error.length != 0)
        stderrLines.put("error: presentation: " ~ terminal.presentation.error);
    if (terminal.execution.result.status == ProcessResult.Status.agentStuckInLoop) {
        const notice = agentStuckInLoopNotice();
        if (!stderrLines.data.canFind(notice))
            stderrLines.put(notice);
    }
    outcome.stdoutLines = stdoutLines.data;
    outcome.stderrLines = stderrLines.data;
    final switch (terminal.execution.kind) {
    case ExecutionKind.completed:
        outcome.code = terminal.persistence.kind != PersistenceKind.error
            && terminal.presentation.kind != PresentationKind.recoveryRequired ? 0 : 1;
        break;
    case ExecutionKind.stopped:
        outcome.code = 0;
        break;
    case ExecutionKind.processResult:
        outcome.code = 1;
        break;
    case ExecutionKind.failed:
        outcome.code = 1;
        break;
    }
    if (outcome.code != 0) {
        if (terminal.execution.error.length)
            outcome.error = terminal.execution.error;
        else if (outcome.stderrLines.length)
            outcome.error = outcome.stderrLines[0];
        else
            outcome.error = "one-shot run did not complete";
    }
    return outcome;
}

private OneShotOutcome failedOutcome(string error, string requestId = null) {
    OneShotOutcome outcome;
    outcome.code = 1;
    outcome.error = error;
    outcome.requestId = requestId;
    outcome.stderrLines = [error];
    return outcome;
}

/// Drives one correlated run over `port` and waits on `root` for the common
/// terminal. Control notices are diagnostics (stderr); the run's own console
/// rendering comes from the terminal (stdout).
OneShotOutcome driveOneShotTurn(T)(ref T root, AgentRequestPort port,
        string prompt, Duration budget = OneShotTurnBudget) {
    if (prompt.strip.length == 0)
        return failedOutcome("one-shot requires a non-empty prompt");

    TurnTerminal terminal;
    bool hasTerminal;
    string rejection;
    string lastNotice;
    ActorCommandCallbacks callbacks;
    callbacks.notice = (string notice) {
        // Notices are UI delivery, never a control result: they are kept only
        // as a rejection explanation, never printed as stdout/stderr.
        lastNotice = notice.idup;
    };
    callbacks.terminal = (TurnTerminal value) {
        terminal = value;
        hasTerminal = true;
    };
    callbacks.lostOperation = (CommandResult result) {
        rejection = result.error.length ? result.error.idup : "one-shot request was rejected".idup;
    };
    auto client = new ActorCommandClient(port, root.address(), callbacks, "one-shot");
    const requestId = client.startTurn(prompt);
    if (requestId is null || requestId.length == 0)
        return failedOutcome("one-shot command transport rejected the run");

    auto deadline = Clock.currTime + budget;
    while (!hasTerminal) {
        const remaining = deadline - Clock.currTime;
        if (remaining.total!"msecs" <= 0)
            return failedOutcome("one-shot run did not reach a terminal within the budget",
                    requestId);
        root.receiveTimeout(remaining, (CommandResult result) {
            client.commandResult(result);
        }, (TurnTerminal value) { client.turnTerminal(value); }, (AgentStopped stopped) {
        }, (AgentTelemetrySnapshot snapshot) {});
        if (hasTerminal)
            break;
        if (rejection.length != 0)
            return failedOutcome("one-shot run was not accepted: " ~ rejection, requestId);
        // The client drops a rejected start from its pending set without a
        // terminal: that is a typed control failure, not a silent wait.
        if (!client.hasPending(requestId))
            return failedOutcome("one-shot run was not accepted" ~ (lastNotice.length
                    ? ": " ~ lastNotice : ""), requestId);
    }

    auto outcome = oneShotOutcome(terminal);
    outcome.requestId = requestId;
    return outcome;
}

/// Requests the agent shutdown and waits for the typed AgentStopped barrier
/// that acknowledges this exact shutdown id.
bool awaitAgentStopped(T)(ref T root, AgentRequestPort port, string shutdownId,
        Duration budget = OneShotShutdownBudget) {
    Shutdown shutdown;
    shutdown.requestId = shutdownId ~ "-request";
    shutdown.shutdownId = shutdownId;
    shutdown.reason = "one-shot end";
    port.send(AgentRequest(shutdown));

    bool stopped;
    auto deadline = Clock.currTime + budget;
    while (!stopped) {
        const remaining = deadline - Clock.currTime;
        if (remaining.total!"msecs" <= 0)
            return false;
        root.receiveTimeout(remaining, (AgentStopped value) {
            if (value.shutdownId == shutdownId)
                stopped = true;
        }, (CommandResult result) {}, (AgentTelemetrySnapshot snapshot) {});
    }
    return true;
}

private enum OneShotTeardownKind {
    completedClean,
    completedFailed,
    ownerUnconfirmed,
    startupFailure
}

private bool finalizeOneShotRoot(CompositionServices composition, OneShotTeardownKind kind) {
    if (composition is null || kind == OneShotTeardownKind.ownerUnconfirmed
            || kind == OneShotTeardownKind.startupFailure)
        return false;
    try {
        if (!composition.dependentBarriersResolved()) {
            logger.error("one-shot root reached finalization with unresolved owner barriers");
            return false;
        }
        composition.beginFinalDestruction("one-shot");
        composition.destroyAfterBarriers();
        return true;
    } catch (Exception e) {
        logger.error("one-shot root backend finalization failed: ", e.msg);
        return false;
    }
}

private void writeConsoleLines(string[] stdoutLines, string[] stderrLines) {
    import std.stdio : stderr, writeln;

    foreach (line; stdoutLines)
        writeln(line);
    foreach (line; stderrLines)
        stderr.writeln(line);
}

/// Production one-shot entry: same root/service/session initialization as the
/// interactive actor entry, one actor run, then the owner-close barrier.
int appMainOneShot(UserConfig uconf, UserConfig.AgentChatConfig conf) {
    ignoreSigpipe();
    auto pool = new TaskPool(runtimePoolSize());
    pool.isDaemon = true;
    auto sys = makeSystem(pool);
    auto announcer = spawnToolRegistryAnnouncer(sys);
    installMcpInFlightCap();
    WeakAddress[] mcpClients;
    auto root = scopedActor;
    scope (exit) {
        stopMcpClients(mcpClients);
        sendExit(announcer, ExitReason.userShutdown);
        sys.shutdown();
        pool.finish(true);
    }

    initLlmfunLocalModel();
    bool backendsFinalized;
    bool ownerMayBeLive;
    bool finalizationAttempted;
    scope (exit) {
        // The process backend is destroyed only when no execution owner can
        // still use it: a spawn that never happened, or a root that finalized
        // its own backends. An unconfirmed owner keeps its backends.
        if (!backendsFinalized && !ownerMayBeLive && !finalizationAttempted)
            deinitLlmfunLocalModel();
    }

    CompositionServices composition;
    try {
        makeDefaultFileStructure();
        if (conf.setupDirs)
            makeLocalSetupFileStructure(LlmConfig.init);
        auto config = readConfig(uconf.config, !conf.prompt.empty,
                uconf.noCwdConfig, uconf.trustedConfig, conf.workArea).userToLlmConfig(conf);
        mcpClients = spawnMcpClients(sys, config);
        // The preflight sees the merged config, so `-w` is already folded in.
        auto startRefusal = checkStartLocation(config);
        if (startRefusal.hasValue)
            throw new Exception(startRefusal.orElse(""));
        if (conf.setupDirs)
            inheritCentralUiProfile(config);
        if (config.telemetry.syslog.enabled)
            sendSyslog(&sys, config.telemetry.syslog);
        composition = new CompositionServices(config, (ownerConf,
                secondary) => openRagOwner(ownerConf, secondary), BackendAdapters(null, () {
                deinitLlmfunLocalModel();
            }, true));
        composition.preparePersistentSchema();

        AgentBootstrap bootstrap;
        bootstrap.agentId = "main";
        bootstrap.initialSession = resolveOneShotSession(config.chatDir, config.activeChatSessionId);
        bootstrap.config = config;
        bootstrap.noCwdConfig = uconf.noCwdConfig;
        recordOneShotSession(config, bootstrap.initialSession.sessionId);

        // One-shot has no bus: no address and no token, so the factory excludes the ten msgbus tools for the agent it builds.
        AgentResourceFactory resources = new StandardAgentResourceFactory(composition.ragFactory());
        auto sessions = new SessionPortAdapter(config.chatDir);
        auto address = sys.spawn!AgentActor(resources, sessions, bootstrap,
                root.address()).weakRef;
        ownerMayBeLive = true;
        auto port = new ActorAgentRequestPort(address);
        auto outcome = driveOneShotTurn(root, port, conf.prompt);
        writeConsoleLines(outcome.stdoutLines, outcome.stderrLines);
        if (outcome.code != 0 && outcome.error.length)
            logger.error("one-shot failed: ", outcome.error);
        recordOneShotSession(config, outcome.sessionId.length
                ? outcome.sessionId : bootstrap.initialSession.sessionId);

        OneShotTeardownKind teardown;
        const shutdownId = "one-shot-" ~ (outcome.terminalId.length ? outcome.terminalId : "run");
        if (awaitAgentStopped(root, port, shutdownId, outcome.terminalSeen
                ? OneShotShutdownBudget : 5.dur!"seconds")) {
            ownerMayBeLive = false;
            teardown = outcome.code == 0 ? OneShotTeardownKind.completedClean
                : OneShotTeardownKind.completedFailed;
        } else {
            logger.error("one-shot agent did not publish AgentStopped");
            teardown = outcome.terminalSeen ? OneShotTeardownKind.ownerUnconfirmed
                : OneShotTeardownKind.startupFailure;
        }
        finalizationAttempted = true;
        backendsFinalized = finalizeOneShotRoot(composition, teardown);
        if (!backendsFinalized)
            logger.error("one-shot root did not finalize shared backends after the owner barrier");
        return outcome.code != 0 ? outcome.code : (backendsFinalized ? 0 : 1);
    } catch (Exception e) {
        logger.error("one-shot startup/completion failed: ", e.msg);
    }
    return 1;
}

/// Records the assigned session in the global state file so the next
/// interactive start opens it. Failures are logged, never silent.
private void recordOneShotSession(LlmConfig config, string sessionId) {
    if (sessionId.length == 0 || config.activeChatSessionId == sessionId)
        return;
    config.activeChatSessionId = sessionId;
    const error = config.trySaveState();
    if (error.length != 0)
        logger.error("one-shot global-state save failed: ", error);
}

@("one-shot renders only the closed run result and derives status from the terminal")
unittest {
    import llm.chat : Chat, Message, Role;
    import llm.types : ProcessResult;

    TurnTerminal terminal;
    terminal.runId = "request-1-run";
    terminal.terminalId = "request-1-run-terminal-1";
    ProcessResult result;
    result.status = ProcessResult.Status.ok;
    result.chat = [
        Chat.MessageT(Message(Role.assistant, false, "4", "hello")),
    ];
    terminal.execution.kind = ExecutionKind.completed;
    terminal.execution.result = result;
    terminal.persistence.kind = PersistenceKind.success;
    terminal.presentation.kind = PresentationKind.success;

    auto outcome = oneShotOutcome(terminal);
    assert(outcome.code == 0);
    assert(outcome.terminalSeen);
    assert(outcome.stdoutLines == ["Thinking: hello", "assistant: 4"],
            "the closed run renders exactly its own console lines: " ~ outcome.stdoutLines.join(
                " | "));

    auto failed = terminal;
    failed.execution.kind = ExecutionKind.failed;
    failed.execution.error = "network down";
    auto failedOutcome = oneShotOutcome(failed);
    assert(failedOutcome.code == 1);
    assert(failedOutcome.error == "network down");
    assert(failedOutcome.stderrLines.length == 1);
    assert(failedOutcome.stdoutLines == ["Thinking: hello", "assistant: 4"],
            "the partial output still renders");

    auto persistence = terminal;
    persistence.persistence.kind = PersistenceKind.error;
    persistence.persistence.error = "disk full";
    auto persistenceOutcome = oneShotOutcome(persistence);
    assert(persistenceOutcome.code == 1);
    bool hasDiskError;
    foreach (line; persistenceOutcome.stderrLines)
        if (line == "error: disk full")
            hasDiskError = true;
    assert(hasDiskError, "a persistence error is reported on stderr");

    auto stopped = terminal;
    stopped.execution.kind = ExecutionKind.stopped;
    assert(oneShotOutcome(stopped).code == 0, "a stopped run keeps the historical exit status");

    auto stuck = terminal;
    stuck.execution.kind = ExecutionKind.processResult;
    stuck.execution.result.status = ProcessResult.Status.agentStuckInLoop;
    auto stuckOutcome = oneShotOutcome(stuck);
    assert(stuckOutcome.code == 1);
    assert(stuckOutcome.stderrLines.canFind(agentStuckInLoopNotice()),
            "a stuck-loop terminal explains itself on stderr");
}

@("one-shot session resolution keeps the configured, newest and fresh-session rules")
unittest {
    import llm.test_util : testArea;

    auto area = testArea("one_shot_session_resolution");
    scope (exit)
        area.cleanup();
    auto store = new SessionStore(area.workArea.value);
    auto created = store.create();

    auto descriptor = resolveOneShotSession(area.workArea.value, created.id.get);
    assert(descriptor.sessionId == created.id.get);
    assert(descriptor.absolutePath == store.filePathFor(created.id).toString);
    assert(!descriptor.writeBlocked);

    auto fallback = resolveOneShotSession(area.workArea.value, "not-an-id");
    assert(fallback.sessionId == created.id.get, "an unknown id falls back to the newest session");

    auto fresh = resolveOneShotSession(area.workArea.value, "");
    assert(fresh.sessionId == created.id.get, "no configuration still resolves a session");
}
