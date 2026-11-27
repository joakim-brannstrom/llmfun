/// Core agent-control slash commands: /quit /q /exit, /stop, /continue /c /cont, /compact, /help, /debug.
module llm.app_agent.slash_core;

import logger = std.logger;

import std.functional : toDelegate;

import llm.app_agent; // AgentApp (cyclic package import, same pattern as slash.d)
import llm.app_agent.slash;
import llm.utility : clearStopAgent, stopAgent;

package void registerCoreCommands(ref SlashCommandRegistry registry) {
    auto ignore = registry.register(SlashCommand("help", [],
            ["   /help              Show this help message"],
            SlashArgMode.none, 10, toDelegate(&helpHandler)));
    ignore = registry.register(SlashCommand("quit", ["q", "exit"],
            ["   /quit, /q, /exit   Exit the agent"], SlashArgMode.none, 20,
            (ref AgentApp app, string arg) => AgentStatus.terminate));
    ignore = registry.register(SlashCommand("stop", [],
            ["   /stop              Stop processing the currently active query"],
            SlashArgMode.none, 30, toDelegate(&stopHandler)));
    ignore = registry.register(SlashCommand("continue", ["c", "cont"],
            ["   /continue, /c      Continue processing the last query"],
            SlashArgMode.none, 30, toDelegate(&continueHandler)));
    ignore = registry.register(SlashCommand("compact", [], [
        "   /compact           Force compress the chat history"
    ], SlashArgMode.none, 40, toDelegate(&compactHandler)));
    ignore = registry.register(SlashCommand("debug", [], [
        "   /debug             Toggle verbose debug output"
    ], SlashArgMode.none, 140, toDelegate(&debugHandler)));
}

/// `/compact`: force-compress the active session through the agent's correlated ForceCompact command.
private AgentStatus compactHandler(ref AgentApp app, string arg) {
    app.forceCompactActor();
    return AgentStatus.active;
}

/// `/help`: print the registry's command list into the thread.
private AgentStatus helpHandler(ref AgentApp app, string arg) {
    app.sendChatMessage(app.printHelp());
    return AgentStatus.active;
}

/// `/debug`: toggle verbose debug output.
private AgentStatus debugHandler(ref AgentApp app, string arg) {
    app.debugMode = !app.debugMode;
    app.uiMsg.logFile(app.debugMode);
    logger.globalLogLevel = app.debugMode ? logger.LogLevel.trace : logger.LogLevel.info;
    app.sendChatMessage("Debug output: %s", app.debugMode ? "ON" : "OFF");
    return AgentStatus.active;
}

/// `/stop` also covers trailing-space dispatch after TUI interception.
/// The process-global stop crosses before the typed request, and the actor's correlated result carries the notice.
private AgentStatus stopHandler(ref AgentApp app, string arg) {
    stopAgent();
    app.stopActorTurn();
    return AgentStatus.active;
}

/// `/continue`: resume the interrupted run through the main agent.
private AgentStatus continueHandler(ref AgentApp app, string arg) {
    app.resumeActorTurn();
    return AgentStatus.active;
}

@("core commands: /quit and its aliases terminate, the control commands submit one correlated request each, and the help text renders in order")
unittest {
    import llm.agent.protocol : CommandResult, CommandResultKind, ForceCompact,
        ResumeTurn, StopTurn;
    import llm.app_agent.actor_command_client : ActorCommandCallbacks,
        ActorCommandClient, AgentRequest, RecordingAgentRequestPort;
    import llm.app_config : UserConfig;
    import llm.test_util : lockGlobalStopTest, unlockGlobalStopTest;
    import llm.utility : isStopAgentTriggered;
    import my.actor : WeakAddress;
    import std.algorithm.searching : canFind;
    import std.string : indexOf;
    import std.sumtype : match;

    // The stop flag is process-wide: serialize against the other tests that
    // use it while this test's window is open.
    lockGlobalStopTest();
    scope (exit)
        unlockGlobalStopTest();

    clearStopAgent();
    scope (exit) {
        clearStopAgent();
        logger.globalLogLevel = logger.LogLevel.info;
    }

    // Every control command must reach the main agent as one typed request.
    auto port = new RecordingAgentRequestPort;
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    auto client = new ActorCommandClient(port, WeakAddress.init,
            ActorCommandCallbacks.init, "core-test");
    app.installActorCommandClient(client);
    SlashCommandRegistry reg;
    registerCoreCommands(reg);

    // /quit and its aliases terminate
    assert(reg.execute(app, "/quit") == AgentStatus.terminate);
    assert(reg.execute(app, "/q") == AgentStatus.terminate);
    assert(reg.execute(app, "/exit") == AgentStatus.terminate);
    assert(port.sent.length == 0, "exiting never submits an agent command");

    // SlashArgMode.none: exact match only - any arg takes the unknown path
    assert(reg.execute(app, "/quit now") == AgentStatus.active);
    assert(reg.execute(app, "/compact please") == AgentStatus.active);
    assert(port.sent.length == 0, "an arg-mode violation must not submit a command");

    // /stop signals the global stop before its typed request
    bool stopObserved;
    port.beforeSend = (AgentRequest _) { stopObserved = isStopAgentTriggered(); };
    assert(reg.execute(app, "/stop") == AgentStatus.active);
    assert(stopObserved, "the global stop must cross before the StopTurn send");
    port.sent[$ - 1].match!((StopTurn _) {}, (_) => assert(false));
    clearStopAgent();

    // /compact and /continue each submit their own typed request
    assert(reg.execute(app, "/compact") == AgentStatus.active);
    port.sent[$ - 1].match!((ForceCompact _) {}, (_) => assert(false));
    assert(reg.execute(app, "/continue") == AgentStatus.active);
    string resumeId;
    port.sent[$ - 1].match!((ResumeTurn command) { resumeId = command.requestId; },
            (_) => assert(false));
    assert(port.sent.length == 3, "one request per accepted control command");

    // A second resume while the first is pending is rejected, not sent.
    assert(reg.execute(app, "/c") == AgentStatus.active);
    assert(port.sent.length == 3, "an overlapping resume must not reach the agent");
    client.commandResult(CommandResult(resumeId, CommandResultKind.rejected,
            "another turn request is already pending"));
    assert(reg.execute(app, "/c") == AgentStatus.active);
    port.sent[$ - 1].match!((ResumeTurn _) {}, (_) => assert(false));
    assert(port.sent.length == 4, "the released resume submits again");

    // /help and /debug keep their shell behavior
    assert(reg.execute(app, "/help") == AgentStatus.active);
    assert(reg.execute(app, "/debug") == AgentStatus.active);
    assert(app.debugMode, "/debug toggles the verbose flag on");
    assert(port.sent.length == 4, "neither /help nor /debug submits a command");

    // Help lines are the verbatim strings
    auto help = reg.helpText();
    assert(help.canFind("   /help              Show this help message"));
    assert(help.canFind("   /quit, /q, /exit   Exit the agent"));
    assert(help.canFind("   /stop              Stop processing the currently active query"));
    assert(help.canFind("   /compact           Force compress the chat history"));
    assert(help.canFind("   /debug             Toggle verbose debug output"));
    assert(help.canFind("   /continue, /c      Continue processing the last query"));

    // Help ordering is (order asc, registration index asc): 10, 20, 30, 40, 140
    assert(help.indexOf("   /help") < help.indexOf("   /quit"));
    assert(help.indexOf("   /quit") < help.indexOf("   /stop"));
    assert(help.indexOf("   /stop") < help.indexOf("   /compact"));
    assert(help.indexOf("   /compact") < help.indexOf("   /debug"));
}

@("query controls use typed requests and stop precedes StopTurn and Shutdown")
unittest {
    import llm.agent.protocol : CommandResult, CommandResultKind, Shutdown,
        StartTurn, StopTurn, TurnTerminal;
    import llm.app_agent.actor_command_client : ActorCommandCallbacks,
        ActorCommandClient, AgentRequest, RecordingAgentRequestPort;
    import llm.app_config : UserConfig;
    import llm.test_util : lockGlobalStopTest, unlockGlobalStopTest;
    import llm.utility : isStopAgentTriggered;
    import my.actor : ExitReason, WeakAddress;
    import std.sumtype : match;

    // The stop flag is process-wide: serialize against the other tests that
    // use it while this test's window is open.
    lockGlobalStopTest();
    scope (exit)
        unlockGlobalStopTest();

    clearStopAgent();
    scope (exit)
        clearStopAgent();
    auto port = new RecordingAgentRequestPort;
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    auto client = new ActorCommandClient(port, WeakAddress.init,
            ActorCommandCallbacks.init, "host-test");
    app.installActorCommandClient(client);

    assert(app.runAgent("actor query") == AgentStatus.active);
    assert(app.runAgent("/compact") == AgentStatus.active);
    port.sent[0].match!((StartTurn command) {
        client.commandResult(CommandResult(command.requestId, CommandResultKind.accepted));
        TurnTerminal terminal;
        terminal.runId = command.runId;
        client.turnTerminal(terminal);
    }, (_) => assert(false));
    assert(app.runAgent("/c") == AgentStatus.active);
    assert(app.runAgent("/model model-b") == AgentStatus.active);
    app.rebuildSystemPrompt();
    assert(app.runAgent("/clear") == AgentStatus.active);
    assert(port.sent.length == 6 && !app.runInFlight);

    bool requireStop;
    port.beforeSend = (AgentRequest _) {
        if (requireStop)
            assert(isStopAgentTriggered());
    };
    requireStop = true;
    assert(app.runAgent("/stop") == AgentStatus.active);
    requireStop = false;
    port.sent[$ - 1].match!((StopTurn _) {}, (_) => assert(false));

    clearStopAgent();
    auto exitPort = new RecordingAgentRequestPort;
    exitPort.beforeSend = (AgentRequest _) { assert(isStopAgentTriggered()); };
    auto actor = new AppAgentActor(UserConfig.init,
            UserConfig.AgentChatConfig.init, null, WeakAddress.init);
    actor.app.installActorCommandClient(new ActorCommandClient(exitPort,
            WeakAddress.init, ActorCommandCallbacks.init, "exit-test"));
    actor.startExit(0, ExitReason.userShutdown);
    assert(exitPort.sent.length == 1);
    exitPort.sent[0].match!((Shutdown _) {}, (_) => assert(false));
}
