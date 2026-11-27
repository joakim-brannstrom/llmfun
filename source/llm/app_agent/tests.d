/// Integration tests for AgentApp: slash dispatch, session persistence, and sidebar actions.
module llm.app_agent.tests;

import logger = std.logger;
import std.algorithm;
import std.array : empty, array, appender;
import std.conv : to, text;
import std.datetime : Clock, dur;
import std.exception : collectException;
import std.json : JSONType, JSONValue;
import std.string : startsWith, strip, join;
import std.sumtype : match;

import my.actor;
import my.path : Path, AbsolutePath;
import my.optional : Optional, hasValue, orElse;

import llm.agent;
import llm.agent.telemetry : AgentTelemetrySnapshot;
import llm.app_agent.operational_metrics : OperationalSnapshot;
import llm.agent_md;
import llm.app_agent.slash;
import llm.app_agent.ui;
import llm.app_agent;
import llm.app_config : UserConfig, userToLlmConfig;
import llm.chat;
import llm.config;
import llm.query;
import llm.session : SessionId, SessionMeta, SessionFile, SessionStore, isValidId;
import llm.skill;
import llm.types : ServerStat, StreamMessage, StreamToolCall, ProcessResult;
import llm.utility;
import llmfun_tui;

version (unittest) {
    import llm.test_util : testArea;

    // Minimal headless LlmConfig for the prompt/config tests: one code model
    // (never contacted) plus a temp summary prompt file. dataDir is
    // intentionally NOT created so a final global-state save is a no-op - the
    // tests never write a state.json.
    package LlmConfig testLlmConfig(string tmpDir) {
        import std.file : mkdirRecurse, write;
        import std.path : buildPath;
        import llm.common.config : ServerConfig;

        auto promptDir = buildPath(tmpDir, "prompt");
        mkdirRecurse(promptDir);
        write(buildPath(promptDir, "SUMMARY.md"), "test summary prompt");
        writeDefaultNudgeFiles(promptDir);

        LlmConfig cfg;
        cfg.codeModels = [
            CodeModelConfig(server: ServerConfig.init, modelName: "test-model")
        ];
        cfg.activeCodeModelIndex = 0;
        cfg.promptDir = [promptDir.Path];
        cfg.dataDir = buildPath(tmpDir, "no-state").Path;
        return cfg;
    }

    /// Recording lane sink: the pipeline lane's producer side, asserting the
    /// payload fields without a live TUI.
    private final class RecordingLaneSink : PipelineMessageSink {
        struct LaneUpdate {
            string agentId;
            string content;
            string role;
            double tokensPerSecond;
            string currentTool;
            long contextUsed;
            long contextMax;
            long batch;
        }

        struct ToolCallEvent {
            string agentId;
            string name;
            string arguments;
            string id;
            long batch;
        }

        struct ToolResultEvent {
            string agentId;
            string name;
            int ok;
            string text;
            long batch;
        }

        struct AgentStartEvent {
            string agentId;
            string task;
        }

        LaneUpdate[] laneUpdates;
        ToolCallEvent[] toolCalls;
        ToolResultEvent[] toolResults;
        AgentStartEvent[] agentStarts;
        int ticks;
        int doneCount;

        int countOf(string kind) const {
            if (kind == "pipelineStreamChatMessage")
                return ticks;
            if (kind == "pipelineStreamDone")
                return doneCount;
            return 0;
        }

        override void pipelineStreamChatMessage(string agentId, string content, string thinking, string role,
                double tokensPerSecond, string currentTool, long contextUsed,
                long contextMax, long batch) {
            laneUpdates ~= LaneUpdate(agentId, content, role, tokensPerSecond,
                    currentTool, contextUsed, contextMax, batch);
            ++ticks;
        }

        override void pipelineStreamDone(string agentId) {
            ++doneCount;
        }

        override void pipelineAgentStart(string agentId, string task) {
            agentStarts ~= AgentStartEvent(agentId, task);
        }

        override void pipelineClear() {
        }

        override void pipelineToolCall(string agentId, string name,
                string arguments, string id, long batch) {
            toolCalls ~= ToolCallEvent(agentId, name, arguments, id, batch);
        }

        override void pipelineToolResult(string agentId, string name, int ok,
                string text, long batch) {
            toolResults ~= ToolResultEvent(agentId, name, ok, text, batch);
        }
    }
}

@("registerBuiltinCommands registers the full built-in set with the expected arg modes")
unittest {
    SlashCommandRegistry reg;
    registerBuiltinCommands(reg);

    assert(reg.argModeOf("help") == SlashArgMode.none);
    assert(reg.argModeOf("quit") == SlashArgMode.none);
    assert(reg.argModeOf("stop") == SlashArgMode.none);
    assert(reg.argModeOf("compact") == SlashArgMode.none);
    assert(reg.argModeOf("debug") == SlashArgMode.none);
    assert(reg.argModeOf("sessions") == SlashArgMode.none);
    assert(reg.argModeOf("switch") == SlashArgMode.required);
    assert(reg.argModeOf("new") == SlashArgMode.none);
    assert(reg.argModeOf("rename") == SlashArgMode.required);
    assert(reg.argModeOf("delete") == SlashArgMode.optional);
    assert(reg.argModeOf("clear") == SlashArgMode.none);
    assert(reg.argModeOf("model") == SlashArgMode.optional);
    assert(reg.argModeOf("plan") == SlashArgMode.required);
    assert(reg.argModeOf("code") == SlashArgMode.required);
    assert(reg.argModeOf("skills") == SlashArgMode.none);
}

// Real built-ins dispatch through the registry.
// - aliases terminate, unknown commands take the unknown path,
// - optional `/model` dispatches with an empty arg (lists models - default config has an empty codeModels list, no agent_ dereference),
// - bare `/plan`/`/code` take the unknown path.
//
// Constructs a real AgentApp for the blocked UiMessenger.
@(
        "built-in dispatch: aliases terminate, unknown commands are safe, bare /plan and /code take the unknown path")
unittest {
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    SlashCommandRegistry reg;
    registerBuiltinCommands(reg);

    assert(reg.execute(app, "/quit") == AgentStatus.terminate);
    assert(reg.execute(app, "/q") == AgentStatus.terminate);
    assert(reg.execute(app, "/exit") == AgentStatus.terminate);
    assert(reg.execute(app, "/nope") == AgentStatus.active);
    assert(reg.execute(app, "/model") == AgentStatus.active);
    assert(reg.execute(app, "/plan") == AgentStatus.active);
    assert(reg.execute(app, "/code") == AgentStatus.active);
}

// TurnID header round-trip: the high-water mark the agent's session commit
// writes survives a `SessionStore.save` and seeds the counter on reload.
// Exercises that chain (`extra["next_turn_id"]` -> save -> load ->
// `Chat.load`) directly: `Chat` and `SessionStore` cover the whole seam.
@("TurnID header round-trip: high-water mark")
unittest {
    import std.datetime : Clock;
    import std.format : format;
    import std.json : JSONValue, JSONType;

    import my.optional : hasValue, orElse;
    import my.path;
    import llm.chat : Chat, turnIdOf;
    import llm.session : SessionStore, SessionFile;

    // stdTime (100ns resolution) keeps two runs in the same second from colliding on the temp dir.
    auto now = Clock.currTime();
    auto tmpDir = testArea("turnid_commit");
    ;
    scope (exit)
        tmpDir.cleanup();

    auto store = new SessionStore(tmpDir.Path);
    auto meta = store.create();

    auto chat = Chat();
    chat.setSystemPrompt("sys");
    chat.addUserQuery("first question");
    chat.addUserQuery("second question");
    assert(chat.nextTurnId() == 2);

    // The session commit's persistence seam: header high-water mark -> save,
    // with the same null_ guard as the agent's session controller.
    if (meta.extra.type == JSONType.null_) {
        meta.extra = JSONValue.emptyObject;
    }
    meta.extra["next_turn_id"] = chat.nextTurnId();
    meta = store.save(meta.id, meta, chat.toSaveJson());

    auto sfOpt = store.load(meta.id);
    assert(hasValue(sfOpt));
    auto sf = orElse(sfOpt, SessionFile());
    assert(sf.doc["next_turn_id"].integer == 2, "header must persist the counter");

    // Reload continues the session's own sequence.
    Chat reloaded;
    reloaded.load(sf.doc);
    assert(reloaded.nextTurnId() == 2);
    reloaded.addUserQuery("third question");
    assert(reloaded.currentTurnId() == 3);
    foreach (i; 1 .. reloaded.getMessages.length) {
        assert(turnIdOf(reloaded.getMessages[i]) > 0, "loaded messages must be stamped");
    }
}

// Regression: every agent turn that appends persisted content (tool traffic,
// the final taskDone answer) must be committed by processResult's per-step
// commit - a turn after the first commit of a run is otherwise silently
// dropped on session switch / app restart
@("dispatcher-level pending-delete parity")
unittest {
    // The most safety-critical behavior of the dispatcher: a stale
    // `pendingDeleteId` must never make the next `/delete <n>` confirm-delete
    // without re-prompting. runAgent's parity guard
    // (`query.startsWith("/delete") && !slashCommands_.isRegistered(query)`)
    // clears /delete-prefixed NON-commands; the top rule clears everything
    // else; registered /delete-prefixed commands are left to their handlers.
    // The registry's unknown path does NOT clear pending state.
    import llm.app_config : UserConfig;

    // Blocked UiMessenger - the unknown path writes via writeln, never a null uiMsg dereference.
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    auto stale = SessionId("stale-id");

    // Registered /delete-prefixed command: the dispatcher must NOT clear - the
    // handler owns the delete state machine. deleteprobe's handler does not
    // touch pendingDeleteId, so any dispatcher clear would be visible.
    app.registerSlashCommand(SlashCommand("deleteprobe", [], [],
            SlashArgMode.none, 900, (ref AgentApp a, string arg) => AgentStatus.active));
    app.pendingDeleteId = stale;
    assert(app.runAgent("/deleteprobe") == AgentStatus.active);
    assert(app.pendingDeleteId == stale,
            "dispatcher must not clear pending for registered /delete-prefixed commands");

    // `/deletefoo` (unregistered /delete-prefixed typo): the registry's
    // unknown path does not clear pending, so runAgent's guard is the ONLY
    // clearing path. Without it the next `/delete 3` would confirm-delete
    // immediately instead of re-prompting.
    app.pendingDeleteId = stale;
    assert(app.runAgent("/deletefoo") == AgentStatus.active);
    assert(app.pendingDeleteId == SessionId.init,
            "/delete-prefixed non-commands must clear a stale confirmation");

    // Non-/delete unknown: cleared by the top rule, not the registry.
    app.pendingDeleteId = stale;
    assert(app.runAgent("/nope") == AgentStatus.active);
    assert(app.pendingDeleteId == SessionId.init, "non-/delete inputs clear via the top rule");

    // `/delete` (registered, handler-owned): dispatch still reaches the
    // handler; the empty-arg error path clears pending.
    app.pendingDeleteId = stale;
    assert(app.runAgent("/delete") == AgentStatus.active);
    assert(app.pendingDeleteId == SessionId.init);
}

@("sidebar snapshot mapping (SessionMeta[] -> UiSessionItem[])")
unittest {
    SessionMeta a, b;
    a.id = SessionId("20260618-153045-a1b2");
    a.title = "Alpha";
    a.preview = "prev a";
    a.messageCount = 3;
    a.userMessageCount = 2;
    a.updatedAt = 1_781_000_000; // unix seconds
    b.id = SessionId("20260618-153045-b3c4");
    b.title = "Beta";
    b.preview = "prev b";
    b.messageCount = 5;
    b.userMessageCount = 1;
    b.updatedAt = 1_781_086_400;

    // Active marker follows the activeId argument; order is preserved.
    auto items = AgentApp.mapSessionItems([a, b], b.id);
    assert(items.length == 2);
    assert(items[0].id == a.id);
    assert(items[0].title == "Alpha");
    assert(items[0].preview == "prev a");
    assert(items[0].messageCount == 3);
    assert(!items[0].isActive);
    assert(items[1].id == b.id);
    assert(items[1].title == "Beta");
    assert(items[1].messageCount == 5);
    assert(items[1].isActive);

    // v5 (task 24): updatedAt crosses as milliseconds, the one conversion, and
    // no row is running unless the active one is.
    assert(items[0].updatedAtMs == 1_781_000_000_000);
    assert(items[1].updatedAtMs == 1_781_086_400_000);
    assert(items[0].flags == 0 && items[1].flags == 0);

    // A zero timestamp stays zero: the rail reads it as "unknown" and draws a
    // flat list instead of a fabricated date.
    SessionMeta undated;
    undated.id = SessionId("20260618-153045-c5d6");
    undated.title = "Undated";
    assert(AgentApp.mapSessionItems([undated], SessionId.init)[0].updatedAtMs == 0);

    // Running is a property of the *active* row only, and only when the caller
    // says a run is in flight (the actor's busy state is the only source).
    auto running = AgentApp.mapSessionItems([a, b], b.id, true);
    assert(running[0].flags == 0);
    assert(running[1].flags == 1);
    auto idle = AgentApp.mapSessionItems([a, b], b.id, false);
    assert(idle[0].flags == 0 && idle[1].flags == 0);

    // Empty input -> empty snapshot; no active session -> no active row.
    assert(AgentApp.mapSessionItems([], SessionId.init).length == 0);
    auto noActive = AgentApp.mapSessionItems([a], SessionId.init);
    assert(noActive.length == 1 && !noActive[0].isActive);
    // ...and with no active session there is no row a run could belong to.
    assert(AgentApp.mapSessionItems([a], SessionId.init, true)[0].flags == 0);
}

@("sidebar invalid-id rejection for each action type")
unittest {
    import llm.app_config : UserConfig;

    // No store is configured: reaching the store would crash the test, so a green run proves rejection happens BEFORE any store access.
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    auto bad = SessionId("bad-id");

    app.doSidebarSelect(bad);
    assert(app.pendingDeleteId == SessionId.init, "Select clears pending delete");

    app.doSidebarRename(bad, "x");
    assert(app.pendingDeleteId == SessionId.init, "Rename clears pending delete");

    app.doSidebarDelete(bad);
    assert(app.pendingDeleteId == SessionId.init, "Delete clears pending delete");
}

@("actor sidebar delete preserves in-flight and newer pending assignment targets")
@system unittest {
    import std.json : parseJSON;
    import llm.agent.protocol;
    import llm.agent.session_controller;
    import llm.agent.session_port;
    import llm.agent.session_controller;
    import llm.app_agent.actor_session_host;
    import llm.app_agent.session_port_adapter;

    final class Requests : ActorSessionRequestPort {
        AssignSession[] sent;
        override void send(AssignSession request) {
            sent ~= request;
        }
    }

    auto area = testArea("app_agent_actor_pending_delete");
    scope (exit)
        area.cleanup();
    auto store = new SessionStore(area.Path);
    auto active = store.create();
    auto inflight = store.create();
    auto pending = store.create();
    auto unrelated = store.create();
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.sessionStore = store;
    app.activeSession = active;
    app.llmConf.dataDir = (area.workArea ~ "no-state").Path;
    auto transport = new Requests;
    auto host = new ActorSessionHost(transport, store);
    app.installActorSessionHost(host);

    assert(host.select(inflight.id));
    assert(transport.sent.length == 1);
    assert(host.select(pending.id));
    assert(transport.sent.length == 1);
    assert(host.assignmentTargets(inflight.id.get));
    assert(host.assignmentTargets(pending.id.get));

    app.doSidebarDelete(inflight.id);
    app.doSidebarDelete(pending.id);
    assert(store.has(inflight.id) && store.has(pending.id));
    app.doSidebarDelete(unrelated.id);
    assert(!store.has(unrelated.id));

    auto port = new SessionPortAdapter(area.Path);
    AgentSessionDescriptor descriptor;
    descriptor.sessionId = inflight.id.get;
    descriptor.absolutePath = store.filePathFor(inflight.id).toString;
    auto staged = port.load(descriptor);
    assert(staged.ok());
    auto request = transport.sent[0];
    ActiveSessionChanged changed;
    changed.operationId = request.requestId;
    changed.newActiveId = inflight.id.get;
    changed.result = CommandResult(request.requestId, CommandResultKind.succeeded, null);
    changed.session = staged.meta;
    assert(host.activeSessionChanged(changed));
    host.shutdown();
    auto controller = new AgentSessionController(port);
    assert(controller.stage(descriptor).ok());
    controller.activateStaged();
    controller.markDirty();
    auto committed = controller.commit(parseJSON(
            `{"messages":[{"role":"user","content":"after protected delete"}]}`), 2);
    assert(committed.kind == PersistenceKind.success);
    assert(store.has(inflight.id));
}

@("actor sidebar active deletion stages once and non-active deletion runs once")
@system unittest {
    import llm.agent.protocol;
    import llm.agent.session_port;
    import llm.app_agent.actor_session_host;
    import llm.app_agent.session_port_adapter;

    final class Requests : ActorSessionRequestPort, ActorActiveSessionRequestPort {
        StageSuccessor[] stages;
        ActivateSuccessor[] activations;
        RecoverActiveDelete[] recoveries;
        override void send(AssignSession request) {
        }

        override void send(StageSuccessor request) {
            stages ~= request;
        }

        override void send(ActivateSuccessor request) {
            activations ~= request;
        }

        override void send(RecoverActiveDelete request) {
            recoveries ~= request;
        }

        override void send(RenameActive request) {
        }

        override void send(SetActivePin request) {
        }
    }

    final class CountingStore : SessionStore {
        string[] removals;
        this(Path path) {
            super(path);
        }

        override void remove(SessionId id) @safe {
            removals ~= id.get;
            super.remove(id);
        }
    }

    auto area = testArea("app_agent_actor_sidebar_single_delete");
    scope (exit)
        area.cleanup();
    auto store = new CountingStore(area.Path);
    auto active = store.create();
    auto remaining = store.create();
    auto nonActive = store.create();
    auto actor = new AppAgentActor(UserConfig.init,
            UserConfig.AgentChatConfig.init, null, WeakAddress.init);
    ref app = actor.app;
    app.sessionStore = store;
    app.activeSession = active;
    app.llmConf.dataDir = area.Path;

    auto port = new SessionPortAdapter(area.Path);
    AgentSessionDescriptor descriptor;
    descriptor.sessionId = active.id.get;
    descriptor.absolutePath = store.filePathFor(active.id).toString;
    auto loaded = port.load(descriptor);
    assert(loaded.ok());
    auto transport = new Requests;
    auto host = new ActorSessionHost(transport, store);
    host.initialize(loaded.meta, AgentLifecycleState.waiting);
    app.installActorSessionHost(host);

    actor.sessionDelete(active.id);
    assert(transport.stages.length == 1);
    assert(store.has(active.id));
    assert(store.removals.length == 0);

    auto successor = SessionId(transport.stages[0].successor.sessionId);
    assert(store.has(successor));
    app.doSidebarDelete(successor);
    assert(store.has(successor), "the real facade deleted the staged successor");

    import std.file : readText;
    import std.json : parseJSON;
    import llm.agent.session_controller;

    auto controller = new AgentSessionController(port);
    assert(controller.stage(descriptor).ok());
    controller.activateStaged();
    auto staged = controller.stageSuccessor(transport.stages[0]);
    assert(staged.kind == CommandResultKind.succeeded, staged.error);
    actor.commandResult(staged);
    assert(transport.activations.length == 1);
    auto changed = controller.activateSuccessor(transport.activations[0],
            () => parseJSON("{}"), (JSONValue document, string sessionId) {}, () => string.init);
    assert(changed.result.kind == CommandResultKind.succeeded, changed.result.error);
    actor.activeSessionChanged(changed);
    assert(host.hasDeleteCompletion && host.lastDeleteResult.outcome
            == ActiveDeleteOutcome.succeeded);
    assert(!store.has(active.id));
    assert(store.has(successor));
    assert(port.load(transport.stages[0].successor).ok(),
            "the acknowledged successor must remain a valid durable session");
    auto saved = parseJSON((app.llmConf.dataDir ~ "state.json").readText);
    assert(saved["activeChatSessionId"].str == successor.get);
    auto unrelated = store.create();
    app.doSidebarDelete(unrelated.id);
    assert(store.removals == [unrelated.id.get]);
    assert(store.has(successor));
    assert(transport.stages.length == 1);
}

@("actor facade resumes an unknown active deletion with bounded current-state recovery")
@system unittest {
    import std.file : readText;
    import std.json : parseJSON;
    import llm.agent.protocol;
    import llm.agent.session_controller;
    import llm.agent.session_port;
    import llm.app_agent.actor_session_host;
    import llm.app_agent.session_port_adapter;

    final class Requests : ActorSessionRequestPort, ActorActiveSessionRequestPort {
        StageSuccessor[] stages;
        ActivateSuccessor[] activations;
        RecoverActiveDelete[] recoveries;

        override void send(AssignSession request) {
        }

        override void send(StageSuccessor request) {
            stages ~= request;
        }

        override void send(ActivateSuccessor request) {
            activations ~= request;
        }

        override void send(RecoverActiveDelete request) {
            recoveries ~= request;
        }

        override void send(RenameActive request) {
        }

        override void send(SetActivePin request) {
        }
    }

    auto area = testArea("app_agent_actor_active_delete_recovery");
    scope (exit)
        area.cleanup();
    auto store = new SessionStore(area.Path);
    auto active = store.create();
    auto fallback = store.create();
    auto actor = new AppAgentActor(UserConfig.init,
            UserConfig.AgentChatConfig.init, null, WeakAddress.init);
    ref app = actor.app;
    app.sessionStore = store;
    app.activeSession = active;
    app.llmConf.dataDir = area.Path;
    auto port = new SessionPortAdapter(area.Path);
    auto descriptor = AgentSessionDescriptor(active.id.get, store.filePathFor(active.id).toString);
    auto loaded = port.load(descriptor);
    assert(loaded.ok());
    auto controller = new AgentSessionController(port);
    assert(controller.stage(descriptor).ok());
    controller.activateStaged();
    auto transport = new Requests;
    auto host = new ActorSessionHost(transport, store);
    host.initialize(loaded.meta, AgentLifecycleState.waiting);
    app.installActorSessionHost(host);

    actor.sessionDelete(active.id);
    assert(transport.stages.length == 1);
    auto successor = SessionId(transport.stages[0].successor.sessionId);
    actor.sessionDelete(successor);
    assert(store.has(successor));
    auto staged = controller.stageSuccessor(transport.stages[0]);
    assert(staged.kind == CommandResultKind.succeeded, staged.error);
    actor.commandResult(staged);
    assert(transport.activations.length == 1);
    auto changed = controller.activateSuccessor(transport.activations[0],
            () => parseJSON("{}"), (JSONValue document, string sessionId) {}, () => string.init);
    assert(changed.result.kind == CommandResultKind.succeeded, changed.result.error);
    assert(controller.snapshot().descriptor.sessionId == successor.get);
    // Drop the successful activation acknowledgment before it reaches the facade.
    assert(store.has(active.id) && store.has(successor));

    auto activationRequest = transport.activations[0];
    foreach (attempt; 1 .. RequiredAckAttempts + 1) {
        ActorSessionAckTimeout timeout;
        timeout.operationId = activationRequest.operationId;
        timeout.requestId = activationRequest.requestId;
        timeout.attempt = cast(uint) attempt;
        actor.sessionAckTimeout(timeout);
    }
    assert(transport.activations.length == RequiredAckAttempts);
    assert(host.lastDeleteResult.outcome == ActiveDeleteOutcome.timedOut);
    assert(store.has(active.id) && store.has(successor));

    actor.sessionDelete(active.id);
    assert(transport.recoveries.length == 1);
    assert(transport.activations.length == RequiredAckAttempts);
    auto recoveryRequest = transport.recoveries[0];
    assert(recoveryRequest.operationId == activationRequest.operationId);
    assert(recoveryRequest.requestId != activationRequest.requestId);
    assert(recoveryRequest.expectedActiveId == active.id.get);
    assert(recoveryRequest.successorId == successor.get);
    actor.sessionDelete(active.id);
    assert(transport.recoveries.length == 1, "a duplicate delete must not bypass active recovery");

    foreach (attempt; 1 .. RequiredAckAttempts + 1) {
        ActorSessionAckTimeout timeout;
        timeout.operationId = recoveryRequest.operationId;
        timeout.requestId = recoveryRequest.requestId;
        timeout.attempt = cast(uint) attempt;
        actor.sessionAckTimeout(timeout);
    }
    assert(transport.recoveries.length == RequiredAckAttempts);
    assert(transport.activations.length == RequiredAckAttempts);
    assert(host.lastDeleteResult.outcome == ActiveDeleteOutcome.timedOut);
    assert(store.has(active.id) && store.has(successor));

    actor.sessionDelete(active.id);
    assert(transport.recoveries.length == RequiredAckAttempts + 1);
    assert(transport.activations.length == RequiredAckAttempts);
    auto resumedRequest = transport.recoveries[$ - 1];
    assert(resumedRequest.operationId == recoveryRequest.operationId);
    assert(resumedRequest.requestId != recoveryRequest.requestId);
    auto previousRecovery = recoveryRequest;

    ActiveSessionChanged currentResponse(RecoverActiveDelete request) {
        auto current = controller.snapshot();
        ActiveSessionChanged result;
        result.operationId = request.operationId;
        result.oldActiveId = request.expectedActiveId;
        result.newActiveId = current.descriptor.sessionId;
        result.result = CommandResult(request.requestId, CommandResultKind.succeeded, null);
        result.session = current;
        return result;
    }

    auto failedRecovery = currentResponse(resumedRequest);
    failedRecovery.result.kind = CommandResultKind.failed;
    failedRecovery.result.error = "injected current-state publication failure";
    actor.activeSessionChanged(failedRecovery);
    assert(app.activeSession.id == successor);
    assert(host.lastDeleteResult.outcome == ActiveDeleteOutcome.failed);
    assert(store.has(active.id) && store.has(successor));

    actor.sessionDelete(active.id);
    assert(transport.recoveries.length == RequiredAckAttempts + 2,
            "the normal facade delete must resume the unresolved operation after B became current");
    assert(transport.activations.length == RequiredAckAttempts);
    resumedRequest = transport.recoveries[$ - 1];
    assert(resumedRequest.requestId != failedRecovery.result.requestId);
    assert(store.has(active.id) && store.has(successor));

    actor.activeSessionChanged(currentResponse(resumedRequest));
    assert(host.hasDeleteCompletion && host.lastDeleteResult.outcome
            == ActiveDeleteOutcome.succeeded);
    assert(app.activeSession.id == successor);
    assert(!store.has(active.id));
    assert(store.has(successor));
    assert(port.load(transport.stages[0].successor).ok());
    auto saved = parseJSON((app.llmConf.dataDir ~ "state.json").readText);
    assert(saved["activeChatSessionId"].str == successor.get);
    assert(previousRecovery.requestId != resumedRequest.requestId);
    actor.activeSessionChanged(currentResponse(previousRecovery));
    assert(store.has(successor));
}
// sidebar rename input validation (empty title rejected, long non-empty title accepted - no length cap, matches /rename)
@("sidebar rename input validation")
unittest {
    import std.array : replicate;

    auto tmpDir = testArea("app_agent_rename_validate");
    scope (exit)
        tmpDir.cleanup;

    auto store = new SessionStore(tmpDir.Path);
    auto meta = store.create();
    auto other = store.create();
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.sessionStore = store;
    app.activeSession = meta;

    // Whitespace-only title: rejected, store unchanged.
    app.doSidebarRename(other.id, "   ");
    assert(orElse(store.load(other.id), SessionFile())
            .meta.title == other.title, "empty title must not change the stored title");

    // Long non-empty title: accepted (no length cap anywhere).
    auto longTitle = "T".replicate(300);
    app.doSidebarRename(other.id, longTitle);
    assert(orElse(store.load(other.id), SessionFile()).meta.title == longTitle,
            "long non-empty title must be accepted");
    assert(app.activeSession.title == meta.title,
            "renaming a non-active row leaves the active meta alone");
}

// sidebar rename-none error handling (unknown id, corrupt file:
// error emitted, active meta unchanged, list still refreshed)
@("sidebar rename-none error handling")
unittest {
    import std.file : write;
    import std.path : buildPath;

    auto tmpDir = testArea("app_agent_rename_none");
    scope (exit)
        tmpDir.cleanup;

    auto store = new SessionStore(tmpDir.Path);
    auto meta = store.create();
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.sessionStore = store;
    app.activeSession = meta;
    // Recording sink: the handler's error chat message and the
    // sendSessionList() refresh are recorded synchronously, so the test can
    // observe "error emitted" and "list still refreshed" without a UI thread
    // or a mailbox.
    auto sink = new TuiRecordingSink();
    app.uiMsg = new UiMessenger(sink);

    // Unknown id (valid format, no file): rename -> none -> error message,
    // active meta unchanged, list still refreshed.
    auto unknown = SessionId("20260618-153045-ffff");
    app.doSidebarRename(unknown, "New title");
    assert(sink.lastNoticeBody() == "error: Failed to rename session 'ffff'.",
            "rename-none must emit the error chat message");
    assert(app.activeSession.id == meta.id, "rename-none must keep the active meta");
    assert(app.activeSession.title == meta.title);
    assert(sink.lastSessionList().length == 1, "list still refreshed on rename-none");
    assert(sink.countOf("sessionList") == 1, "rename-none must still refresh the sidebar list");

    // Corrupt file (valid id, garbage JSON): same none path.
    write(buildPath(tmpDir, "20260618-153046-0bad.json"), "{ not json !!!");
    auto corrupt = SessionId("20260618-153046-0bad");
    app.doSidebarRename(corrupt, "New title");
    assert(sink.lastNoticeBody() == "error: Failed to rename session '0bad'.",
            "corrupt-file rename must emit the error chat message");
    assert(app.activeSession.id == meta.id, "corrupt-file rename must keep the active meta");
    assert(sink.countOf("sessionList") == 2,
            "corrupt-file rename must still refresh the sidebar list (one refresh per rename call)");
}

@(
        "stale pending-delete clearing by the sidebar New handler and store-exception degradation in a sidebar handler")
unittest {
    // A store whose create() throws simulates a disk-full failure.
    static class ThrowingStore : SessionStore {
        this(string dir) {
            super(dir.Path);
        }

        override SessionMeta create() @trusted {
            throw new Exception("simulated disk full");
        }
    }

    auto tmpDir = testArea("app_agent_new_throw");
    scope (exit)
        tmpDir.cleanup;

    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.sessionStore = new ThrowingStore(tmpDir);
    auto stale = SessionId("stale-pending");
    app.pendingDeleteId = stale;

    // The handler clears pendingDeleteId on entry even though the create()
    // below throws; the exception is caught and logged as a chat message - the
    // receive loop keeps running.
    app.doSidebarNew();
    assert(app.pendingDeleteId == SessionId.init,
            "New handler must clear stale pending delete on entry");
}

@(
        "sidebar snapshot keeps store order (updatedAt descending) with the active marker; clicking must not reorder")
unittest {
    import std.file : write;
    import std.path : buildPath;

    auto tmpDir = testArea("app_agent_snapshot_order");
    scope (exit)
        tmpDir.cleanup;

    // Three sessions with distinct updatedAt so the store order is
    // deterministic: a (100) < c (200) < b (300) -> store order [b, c, a].
    auto a = SessionId("20260618-153045-a1b2");
    auto b = SessionId("20260618-153045-b3c4");
    auto c = SessionId("20260618-153045-c5d6");
    void writeSession(SessionId id, long updatedAt) {
        write(buildPath(tmpDir, id.get ~ ".json"), i`{"title": "T", "createdAt": 100, "updatedAt": $(
                updatedAt), "messages": []}`.text);
    }

    writeSession(a, 100);
    writeSession(b, 300);
    writeSession(c, 200);

    auto store = new SessionStore(tmpDir.Path);
    assert(store.list().map!(s => s.id).array == [b, c, a],
            "store order must be updatedAt descending");

    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.sessionStore = store;
    app.activeSession.id = c; // the middle one is active
    // Recording sink: each sendSessionList() snapshot is recorded
    // synchronously (same pattern as the rename-none test).
    auto sink = new TuiRecordingSink();
    app.uiMsg = new UiMessenger(sink);

    // Active session stays in store order, only marked active.
    app.sendSessionList();
    auto snap = sink.lastSessionList();
    assert(snap.length == 3);
    assert(snap[0].id == b && !snap[0].isActive,
            "most recent session leads regardless of the active marker");
    assert(snap[1].id == c && snap[1].isActive,
            "the active session must stay at its store position");
    assert(snap[2].id == a && !snap[2].isActive);
    assert(sink.countOf("sessionList") == 1, "sendSessionList must emit the store-ordered snapshot");

    // Active at index 0 (store order): order unchanged, marked active.
    app.activeSession.id = b;
    app.sendSessionList();
    snap = sink.lastSessionList();
    assert(snap.length == 3);
    assert(snap[0].id == b && snap[0].isActive);
    assert(snap[1].id == c && snap[2].id == a, "snapshot must keep the store order");
    assert(sink.countOf("sessionList") == 2, "sendSessionList must emit the store-ordered snapshot");

    // Active absent from the list: snapshot keeps the store order.
    app.activeSession.id = SessionId("20260618-153045-9999");
    app.sendSessionList();
    snap = sink.lastSessionList();
    assert(snap.length == 3);
    assert(snap[0].id == b && snap[1].id == c && snap[2].id == a,
            "absent active id must leave the snapshot in store order");
    assert(!snap[0].isActive && !snap[1].isActive && !snap[2].isActive);
    assert(sink.countOf("sessionList") == 3, "sendSessionList must emit the store-ordered snapshot");

    // Empty store: empty snapshot, no throw.
    app.sessionStore = new SessionStore(buildPath(tmpDir, "empty_sub").Path);
    app.sendSessionList();
    snap = sink.lastSessionList();
    assert(snap.length == 0, "empty store must produce an empty snapshot");
    assert(sink.countOf("sessionList") == 4, "sendSessionList must emit the empty snapshot");
}

@("the running flag is the actor's run state, so every snapshot in a run carries it (task 24)")
unittest {
    import std.file : write;
    import std.format : format;
    import std.path : buildPath;

    auto tmpDir = testArea("app_agent_running_flag");
    scope (exit)
        tmpDir.cleanup;

    auto a = SessionId("20260618-153045-a1b2");
    auto b = SessionId("20260618-153045-b3c4");
    write(buildPath(tmpDir, a.get ~ ".json"),
            `{"title": "A", "createdAt": 100, "updatedAt": 100, "messages": []}`);
    write(buildPath(tmpDir, b.get ~ ".json"),
            `{"title": "B", "createdAt": 100, "updatedAt": 300, "messages": []}`);

    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.sessionStore = new SessionStore(tmpDir.Path);
    app.activeSession.id = a;
    auto sink = new TuiRecordingSink();
    app.uiMsg = new UiMessenger(sink);

    // No run: no row may be marked running, however the snapshot was reached.
    app.sendSessionList();
    assert(sink.lastSessionList().all!(item => item.flags == 0),
            "an idle actor marks no session running");

    // A run in flight: the *active* row carries bit 0 on every send. The flag lives on
    // the actor, so a rename or a switch served mid-run cannot report "no run" by
    // forgetting a parameter - that is the whole point of the member.
    app.runInFlight = true;
    app.sendSessionList();
    auto snap = sink.lastSessionList();
    size_t activeIndex = size_t.max;
    foreach (i, ref const item; snap) {
        if (item.id == a)
            activeIndex = i;
    }
    assert(activeIndex != size_t.max && snap[activeIndex].flags == 1,
            "the active session is marked running while the actor has a run in flight");
    foreach (i, ref const item; snap) {
        if (i != activeIndex)
            assert(item.flags == 0, "...and no other row claims the run");
    }

    // End of the run: the next snapshot clears it.
    app.runInFlight = false;
    app.sendSessionList();
    assert(sink.lastSessionList().all!(item => item.flags == 0),
            "the end-of-run snapshot clears the running flag");
}

@("the pinned set from state.json drives flags bit 1 (and combines with running)")
unittest {
    import std.file : mkdirRecurse, write;
    import std.path : buildPath;

    auto tmpDir = testArea("app_agent_pinned_flags");
    scope (exit)
        tmpDir.cleanup;

    auto a = SessionId("20260618-153045-a1b2");
    auto b = SessionId("20260618-153045-b3c4");
    write(buildPath(tmpDir, a.get ~ ".json"),
            `{"title": "A", "createdAt": 100, "updatedAt": 100, "messages": []}`);
    write(buildPath(tmpDir, b.get ~ ".json"),
            `{"title": "B", "createdAt": 100, "updatedAt": 300, "messages": []}`);

    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.sessionStore = new SessionStore(tmpDir.Path);
    app.activeSession.id = b;
    auto sink = new TuiRecordingSink();
    app.uiMsg = new UiMessenger(sink);

    // No pins yet: every row at 0.
    app.sendSessionList();
    assert(sink.lastSessionList().all!(item => item.flags == 0),
            "an empty pin set marks no session pinned");

    // Pin a (not the active one): only a's row carries bit 1.
    app.llmConf.dataDir = buildPath(tmpDir, "data").Path;
    mkdirRecurse(app.llmConf.dataDir.toString);
    app.llmConf.pinnedChatSessions = [a.get];
    app.sendSessionList();
    auto snap = sink.lastSessionList();
    size_t aIdx = size_t.max, bIdx = size_t.max;
    foreach (i, ref const item; snap) {
        if (item.id == a)
            aIdx = i;
        if (item.id == b)
            bIdx = i;
    }
    assert(aIdx != size_t.max && snap[aIdx].flags == 2, "a pinned id must carry flags bit 1");
    assert(bIdx != size_t.max && snap[bIdx].flags == 0, "an unpinned row keeps flags 0");

    // Active AND pinned: bit 0 and bit 1 both set on the same row.
    app.activeSession.id = a;
    app.runInFlight = true;
    app.sendSessionList();
    snap = sink.lastSessionList();
    assert(snap[aIdx].flags == 3, "running (bit 0) and pinned (bit 1) combine");
}

@("parseTuiBackendMode: value map, case-insensitivity, invalid fallback")
unittest {
    assert(parseTuiBackendMode("auto") == TuiBackendMode_Auto);
    assert(parseTuiBackendMode("gui") == TuiBackendMode_Gui);
    assert(parseTuiBackendMode("tui") == TuiBackendMode_Tui);
    assert(parseTuiBackendMode("TUI") == TuiBackendMode_Tui, "case-insensitive");
    assert(parseTuiBackendMode("") == TuiBackendMode_Auto, "empty -> Auto");
    assert(parseTuiBackendMode(null) == TuiBackendMode_Auto, "unset -> Auto");
    assert(parseTuiBackendMode("bogus") == TuiBackendMode_Auto, "invalid -> Auto (warns)");
}

@("resolveTuiBackendMode: CLI flag > env > Auto")
unittest {
    auto conf = UserConfig.AgentChatConfig.init;
    // The env value is injected ("" = unset) so the parallel runner's process
    // environment can never leak into the resolution.
    assert(resolveTuiBackendMode(conf, "") == TuiBackendMode_Auto, "no flag, no env -> Auto");
    assert(resolveTuiBackendMode(conf, "auto") == TuiBackendMode_Auto, "env auto -> Auto");
    assert(resolveTuiBackendMode(conf, "tui") == TuiBackendMode_Tui, "env tui -> Tui");
    assert(resolveTuiBackendMode(conf, "gui") == TuiBackendMode_Gui, "env gui -> Gui");
    assert(resolveTuiBackendMode(conf, "bogus") == TuiBackendMode_Auto, "invalid env -> Auto");
    // A CLI flag wins over every env value (empty, valid, invalid).
    conf.tui = true;
    foreach (v; ["", "auto", "tui", "gui", "bogus"])
        assert(resolveTuiBackendMode(conf, v) == TuiBackendMode_Tui,
                "--tui must win over env '" ~ v ~ "'");
    conf.gui = true; // both flags is a CLI usage error; gui wins if reached
    foreach (v; ["", "auto", "tui", "gui", "bogus"])
        assert(resolveTuiBackendMode(conf, v) == TuiBackendMode_Gui,
                "--gui must win over env '" ~ v ~ "'");
}

@("agent actor: uiTerminated sends AgentDone(0)")
unittest {
    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();

    auto sup = scopedActor;

    auto conf = UserConfig.AgentChatConfig.init;
    auto a = sys.spawn!AppAgentActor(UserConfig.init, conf, &sys, sup.address());

    dynSend(a, "uiTerminated");
    int code = -1;
    bool got = sup.receiveTimeout(5.dur!"seconds", (AgentDone ad) {
        code = ad.code;
    });
    assert(got && code == 0, "expected AgentDone(0) within 5s");
}

@("agent actor shell adopts a telemetry value sent by an actor")
@system unittest {
    import core.thread : Thread;

    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();

    auto supervisor = scopedActor;
    auto actor = sys.spawn!AppAgentActor(UserConfig.init,
            UserConfig.AgentChatConfig.init, &sys, supervisor.address());

    AgentTelemetrySnapshot sent;
    sent.agentId = "telemetry-shell";
    sent.terminals = 9;
    dynSend(actor, "agentTelemetry", sent);

    auto shell = ActorShell(makeAddress());
    auto channel = Channel!AppAgentActor(actor, &shell);
    OperationalSnapshot received;
    bool got;
    channel.operationalSnapshot().then((OperationalSnapshot value) {
        received = value;
        got = true;
    });
    const deadline = Clock.currTime + 5.dur!"seconds";
    while (!got && Clock.currTime < deadline) {
        shell.process(Clock.currTime);
        Thread.sleep(1.dur!"msecs");
    }
    assert(got, "the shell did not answer the telemetry snapshot request");
    assert(received.hasAgentSnapshot && received.agent.terminals == 9,
            "the shell did not adopt the actor's telemetry value");
}

@("agent actor: onException exits typed instead of dying silently")
unittest {
    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();

    auto sup = scopedActor;

    // The containment hook of a handler that threw: the shell reports a typed
    // exit (code 1) instead of leaving its supervisor without one.
    auto actor = new AppAgentActor(UserConfig.init,
            UserConfig.AgentChatConfig.init, &sys, sup.address());
    actor.onException(new Exception("injected handler failure"));

    int code = -1;
    bool got = sup.receiveTimeout(5.dur!"seconds", (AgentDone ad) {
        code = ad.code;
    });
    assert(got && code == 1, "expected the typed failure exit within 5s");
}

@("agent actor: diDegraded leaves the actor alive")
unittest {
    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();

    auto sup = scopedActor;

    auto conf = UserConfig.AgentChatConfig.init;
    auto a = sys.spawn!AppAgentActor(UserConfig.init, conf, &sys, sup.address());

    // The degraded hook only logs; a follow-up message must still be
    // answered (actor alive).
    dynSend(a, "diDegraded", "no embedder available");
    dynSend(a, "uiTerminated");

    int code = -1;
    bool got = sup.receiveTimeout(5.dur!"seconds", (AgentDone ad) {
        code = ad.code;
    });
    assert(got && code == 0, "expected AgentDone(0) within 5s");
}

@("legacy session files: healed turns, no durations, clean round-trip")
unittest {
    import std.file : readText;
    import std.path : buildPath;
    import std.json : JSONValue, JSONType, parseJSON;
    import std.datetime : dur;
    import my.optional : hasValue, orElse;
    import llm.chat;
    import llm.session : SessionFile, SessionStore;
    import llm.ui.typed : ToolFlags, buildTypedTurns;

    auto tmpDir = testArea("app_agent_nr_legacy");
    scope (exit)
        tmpDir.cleanup;

    auto store = new SessionStore(buildPath(tmpDir, "chat").Path);

    // Legacy doc: pre-feature shape - no save_data.processMs anywhere. The
    // save_data.user on the query is the pre-existing user-query marker, not
    // part of this feature.
    JSONValue doc;
    JSONValue lu;
    lu["role"] = "user";
    lu["content"] = "old question";
    lu["save_data"] = JSONValue(["user": JSONValue(true)]);
    JSONValue la1;
    la1["role"] = "assistant";
    la1["content"] = "old answer one";
    JSONValue la2;
    la2["role"] = "assistant";
    la2["content"] = "old answer two";
    doc["messages"] = JSONValue([lu, la1, la2]);
    auto meta = store.create();
    store.save(meta.id, meta, doc);

    // Projection of the healed legacy file: one turn carrying the query and the
    // two unmeasured contents (durationMs 0, not a fabricated duration).
    Chat chat;
    chat.load(doc);
    auto built = buildTypedTurns(chat.getMessages(), ToolFlags.init);
    assert(built.turns.length == 1 && built.turns[0].id == 1
            && built.turns[0].state == TuiTurnState_Done,
            "the healed legacy file projects one Done turn");
    assert(built.blocks.length == 3);
    assert(built.blocks[0].id == "query" && built.blocks[0].body == "old question");
    assert(built.blocks[1].id == "content#0"
            && built.blocks[1].body == "old answer one" && built.blocks[1].durationMs == 0);
    assert(built.blocks[2].id == "content#1"
            && built.blocks[2].body == "old answer two" && built.blocks[2].durationMs == 0);

    // Round-trip: a new measured turn persists; the legacy messages must not
    // gain processMs.
    auto q = Message(Role.user, true, "new question", null);
    auto a1 = Message(Role.assistant, false, "new answer", null);
    a1.setProcessTime(MessageTime(250.dur!"msecs"));
    chat.add(q);
    chat.add(a1);
    const saved = store.save(meta.id, meta, chat.toSaveJson());

    // Committed file: the legacy messages stayed pre-feature and the new message
    // is the ONLY one with processMs (no 0ms misrepresentation, no invented key).
    auto fileText = readText(buildPath(tmpDir, "chat", saved.id.get ~ ".json"));
    assert(fileText.canFind("processMs"), "the measured message persists processMs");
    auto fileJson = parseJSON(fileText);
    size_t nProcessMs = 0;
    long theValue = 0;
    foreach (m; fileJson["messages"].array) {
        if (m.type != JSONType.object || !("save_data" in m))
            continue;
        auto sd = m["save_data"];
        if (sd.type != JSONType.object || !("processMs" in sd))
            continue;
        nProcessMs++;
        theValue = sd["processMs"].integer;
    }
    assert(nProcessMs == 1, "exactly one message carries processMs (the new one)");
    assert(theValue == 250, "the new message's measured 250 ms round-trips; no 0ms");

    // Reload: the committed legacy+measured file projects two contiguous turns
    // (the healed legacy turn 1, then the measured turn 2), legacy contents and
    // query unmeasured, the measured content keeping its 250 ms.
    auto sfOpt = store.load(saved.id);
    assert(hasValue(sfOpt), "the committed session must reload");
    Chat reloaded;
    reloaded.load(orElse(sfOpt, SessionFile()).doc);
    auto reprojected = buildTypedTurns(reloaded.getMessages(), ToolFlags.init);
    const mturns = reprojected.turns;
    const mblocks = reprojected.blocks;
    assert(mturns.length == 2 && mturns[0].id == 1 && mturns[1].id == 2,
            "projected turn ids contiguous over the mixed file");
    assert(mturns[0].state == TuiTurnState_Done && mturns[1].state == TuiTurnState_Done);
    assert(mblocks.length == 5, "two queries + three contents project");
    assert(mblocks[0].id == "query" && mblocks[0].body == "old question");
    assert(mblocks[1].id == "content#0" && mblocks[1].body == "old answer one"
            && mblocks[1].durationMs == 0, "la1 projects unmeasured");
    assert(mblocks[2].id == "content#1" && mblocks[2].body == "old answer two"
            && mblocks[2].durationMs == 0, "la2 projects unmeasured");
    assert(mblocks[3].id == "query" && mblocks[3].body == "new question");
    assert(mblocks[4].id == "content#0" && mblocks[4].body == "new answer"
            && mblocks[4].durationMs == 250, "a1 projects its original 250 ms");
}

@("agentBusy/agentReady: one crossing per bracket pair, nesting absorbed")
unittest {
    auto sink = new TuiRecordingSink();
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.uiMsg = new UiMessenger(sink);

    assert(!app.runInFlight, "the app starts idle");
    app.agentBusy();
    assert(app.runInFlight, "the outer open raises the in-flight flag");
    app.agentBusy();
    assert(sink.countOf("busy") == 1, "a nested open must not cross a second busy");
    app.agentReady();
    assert(app.runInFlight, "a nested close must not restore ready mid-run");
    assert(sink.countOf("ready") == 0, "the composer stays busy through the nested close");
    app.agentReady();
    assert(!app.runInFlight, "the outermost close clears the flag");
    assert(sink.countOf("busy") == 1 && sink.countOf("ready") == 1,
            "one busy and one ready cross per bracket pair");

    // Unbalanced close: a stray ready with no open bracket is a no-op (no
    // negative depth, no crossing).
    app.agentReady();
    assert(!app.runInFlight && sink.countOf("ready") == 1, "a stray close does not cross");
}

version (unittest) {
    import llm.agent.protocol : BeginPipelineDisplay, CommandResult,
        CommandResultKind, EndPipelineDisplay, LaneFenceAck,
        PipelineDisplayGrant, PipelineLaneEnvelope, PipelineLaneFence,
        PipelineMetricDelta, PipelineMetricResult;
    import llm.app_agent.pipeline_invocation : PipelineControlPort, PipelineGraph,
        PipelineGrantOutcome, PipelineInvocation, PipelineInvocationFactory;
    import llm.rag.access : RagAccessFactory, ServiceLifetimeRegistry;

    /// Pipeline transport that fails inside create(), so the shell's busy bracket must unwind.
    private final class ThrowingPipelineInvocationFactory : PipelineInvocationFactory {
        override PipelineInvocation create(string query, PipelineGraph graph, void delegate() stop) {
            throw new Exception("injected pipeline setup failure");
        }
    }

    /// Control port whose begin() throws, so a real invocation settles closed with an error.
    private final class FailingBeginPipelineControl : PipelineControlPort {
        override CommandResult begin(BeginPipelineDisplay command) {
            throw new Exception("injected begin failure");
        }

        override PipelineGrantOutcome awaitGrant(string displayId) {
            return PipelineGrantOutcome(PipelineDisplayGrant.init, "unreachable");
        }

        // begin() throws before any of these later interface methods can be reached.
        override void lane(PipelineLaneEnvelope envelope) {
        }

        override PipelineMetricResult ingest(PipelineMetricDelta delta) {
            return PipelineMetricResult(delta.deltaId.idup, true);
        }

        override LaneFenceAck fence(PipelineLaneFence fence) {
            return LaneFenceAck(fence.agentId.idup, fence.attachmentEpoch,
                    fence.displayId.idup, fence.lastSequence, true);
        }

        override CommandResult end(EndPipelineDisplay command) {
            return CommandResult(command.requestId.idup,
                    CommandResultKind.failed, "no display was begun");
        }

        override CommandResult awaitClose(string requestId) {
            return CommandResult(requestId.idup, CommandResultKind.failed, "no display was begun");
        }
    }

    /// Hands the shell a real invocation driven by FailingBeginPipelineControl.
    private final class FailingBeginPipelineInvocationFactory : PipelineInvocationFactory {
        private PipelineControlPort control;
        private RagAccessFactory ragFactory;
        private ServiceLifetimeRegistry dependents;

        this() {
            control = new FailingBeginPipelineControl;
            ragFactory = new RagAccessFactory(() => null);
            dependents = new ServiceLifetimeRegistry(ragFactory, null);
        }

        override PipelineInvocation create(string query, PipelineGraph graph, void delegate() stop) {
            return new PipelineInvocation(control, ragFactory, dependents, query, graph, stop);
        }
    }
}

@("a pipeline invocation error reaches the UI as an error notice and releases the input guard")
unittest {
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    auto sink = new TuiRecordingSink();
    app.uiMsg = new UiMessenger(sink);
    app.pipelineInvocations_ = new FailingBeginPipelineInvocationFactory;

    app.slashCommands_.execute(app, "/plan plan the work");

    assert(sink.lastNoticeBody.startsWith("error: "), sink.lastNoticeBody);
    assert(sink.lastNoticeBody.canFind("pipeline display begin failed"), sink.lastNoticeBody);
    assert(sink.lastNoticeBody.canFind("injected begin failure"), sink.lastNoticeBody);
    assert(sink.countOf("busy") == 1 && sink.countOf("ready") == 1,
            "the failed invocation still closes its busy bracket");
    assert(!app.runInFlight, "the in-flight flag is restored");
    assert(!app.pipelineInvocationActive_ && !app.actorPipelineDisplayActive_,
            "the closed invocation releases both input guards");
}

@(
        "a pipeline command whose invocation setup throws restores the ready bracket and opens no shell turn")
unittest {
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    auto sink = new TuiRecordingSink();
    app.uiMsg = new UiMessenger(sink);
    app.pipelineInvocations_ = new ThrowingPipelineInvocationFactory;

    // create() throws after busy crossed; the unwinding must restore ready (the dispatcher swallows it).
    app.slashCommands_.execute(app, "/plan plan the work");
    assert(sink.countOf("busy") == 1 && sink.countOf("ready") == 1,
            "the thrown /plan setup is bracketed by exactly one busy and one ready");
    assert(sink.calls[$ - 1].kind == "ready", "ready crosses when the /plan unwinding fires, last");
    assert(!app.runInFlight, "the /plan unwinding restores the in-flight flag");
    assert(!app.pipelineInvocationActive_ && !app.actorPipelineDisplayActive_,
            "no display or input guard survives the failed /plan setup");

    sink.calls.length = 0;
    app.slashCommands_.execute(app, "/code write the fix");
    assert(sink.countOf("busy") == 1 && sink.countOf("ready") == 1,
            "the thrown /code setup is bracketed by exactly one busy and one ready");
    assert(sink.calls[$ - 1].kind == "ready", "ready crosses when the /code unwinding fires, last");
    assert(!app.runInFlight, "the /code unwinding restores the in-flight flag");
}

@("the agent prompt file carries the drag&drop attachment marker line") unittest {
    import std.file : write;
    import std.path : buildPath;

    // The drag&drop attachment marker sentence. The repo's real
    // promptDir/AGENT.md carries it verbatim; this feeds it through the same
    // getPrompt call the agent's prompt build uses.
    immutable markerLine = "A marker `[The user attached `path`]` means the user just added that file to the workarea; read it before answering; a path may be a directory \u2014 inspect it (list it, read what is relevant).";

    auto td = testArea("app_agent_prompt_marker");
    scope (exit)
        td.cleanup;

    auto cfg = testLlmConfig(td);
    write(buildPath(cfg.promptDir[0].toString, "AGENT.md"), "intro\n" ~ markerLine ~ "\n");

    auto skills = makeSkillManager(cfg);
    auto prompt = cfg.getPrompt(skills, cfg.agentPrompt, addSkills: true,
            agentsMd: AgentsMdPrompt.init);
    assert(prompt.canFind(markerLine),
            "the composed agent prompt must carry the attachment marker line verbatim");
}

@("the pipeline updater sends the context numbers and the newest tool as fields")
unittest {
    auto sink = new RecordingLaneSink;
    auto updater = new PipelineStreamMessageUpdater(sink, 8192, "model-x");
    updater.setId("coder");

    // No tool call yet: no tool name, and the numbers are the stat's (startContext + tokenCount).
    updater.messageUpdate(StreamMessage(content: "hello"), null,
            ServerStat(startContext: 1200, tokenCount: 34, predictedPerSecond: 38.1));
    assert(sink.laneUpdates.length == 1, "one tick, one recorded lane update");
    auto first = sink.laneUpdates[0];
    assert(first.agentId == "coder", "the agent id travels");
    assert(first.content.canFind("hello"), "the stream content still crosses");
    assert(first.currentTool.length == 0, "no tool call yet: the field is empty");
    assert(first.contextUsed == 1234, "contextUsed is stat.context: " ~ first
            .contextUsed.to!string);
    assert(first.contextMax == 8192, "contextMax is the model's context size");
    assert(first.tokensPerSecond == 38.1,
            "tokensPerSecond is stat.predictedPerSecond, sent raw: "
            ~ first.tokensPerSecond.to!string);
    assert(first.batch == 0, "the first tick is the run's first batch");

    // Two calls in one response: the array arrives in protocol order, so the last element is the
    // newest call - the tool name the row shows.
    StreamToolCall[] tools = [
        StreamToolCall(toolName: "grep_files", arguments: "{}"),
        StreamToolCall(toolName: "write_file", arguments: "{\"path\":\"/tmp/x\"}")
    ];
    updater.messageUpdate(StreamMessage(content: "done", role: "assistant"),
            tools, ServerStat(startContext: 10, tokenCount: 5));
    assert(sink.countOf("pipelineStreamChatMessage") == 2, "one message per tick");
    auto last = sink.laneUpdates[$ - 1];
    assert(last.currentTool == "write_file", "the newest call (highest index) is the field");
    assert(last.contextUsed == 15, "the numbers move with the stat");
    assert(last.tokensPerSecond == 0.0, "the rate is the stat's field too (0 = no reading)");
    assert(last.role == "assistant", "the role crosses");
    assert(last.content == "done",
            "the content carries no tool decoration: tool traffic rides the structured rows");
    assert(last.batch == 0, "no stream-done yet: the whole test is one batch");
}

@("the pipeline updater closes on the run boundary, not on a batch end") unittest {
    auto sink = new RecordingLaneSink;
    auto updater = new PipelineStreamMessageUpdater(sink, 8192, "model-x");
    updater.setId("coder");

    // The tool loop fires streamMessageDone after every LLM request: a batch
    // end must close nothing, or one run becomes one drill-down group per
    // batch. The close rides runDone, which fires once per run. The batch
    // counter still moves: the payloads carry the batch index.
    updater.messageUpdate(StreamMessage(content: "one"), null, ServerStat());
    updater.streamMessageDone();
    updater.messageUpdate(StreamMessage(content: "two"), null, ServerStat());
    assert(sink.countOf("pipelineStreamDone") == 0,
            "a batch end is not the run boundary: nothing closes on it");
    assert(sink.laneUpdates[0].batch == 0, "the first batch is batch 0");
    assert(sink.laneUpdates[1].batch == 1,
            "stream-done counts the batch: the next response is batch 1");

    updater.runDone();
    assert(sink.countOf("pipelineStreamDone") == 1,
            "the run's end closes the agent's turn exactly once");

    // The same updater instance is reused for every run of its node (built once
    // at build time), and a node re-runs in normal operation - its retry loop,
    // loop edges. The counter must restart at 0 so the numbers stay "within the
    // run" as the wire doc says; uniqueness across runs comes from the new
    // run's new turn, not from the batch number.
    updater.messageUpdate(StreamMessage(content: "three"), null, ServerStat());
    assert(sink.countOf("pipelineStreamDone") == 1,
            "the next run's stream is not closed by the last run's boundary");
    assert(sink.laneUpdates[2].batch == 0, "the next run counts its batches from 0 again");
}

@("the pipeline updater forwards the run's start with the run's task") unittest {
    auto sink = new RecordingLaneSink;
    auto updater = new PipelineStreamMessageUpdater(sink, 8192, "model-x");
    updater.setId("coder");

    // The pipeline's submit site fires runStart once per run, before the
    // agent's first batch: the drill-down's query row - the task the node
    // was invoked with (the C++ draws its own query row).
    updater.runStart("get the parser building");

    assert(sink.agentStarts.length == 1, "one start row per run");
    assert(sink.agentStarts[0].agentId == "coder", "the run's lane is the agent's own id");
    assert(sink.agentStarts[0].task == "get the parser building", "the run's task travels");
    assert(sink.laneUpdates.length == 0,
            "the start row is not a lane content update: the query is its own row");
    assert(sink.countOf("pipelineStreamDone") == 0,
            "the start opens nothing's end: the turn closes on runDone, not here");
}

@("the pipeline updater tags the step's tool traffic with the finished batch") unittest {
    import std.json : parseJSON;

    auto sink = new RecordingLaneSink;
    auto updater = new PipelineStreamMessageUpdater(sink, 8192, "model-x");
    updater.setId("coder");

    // The real per-batch order: the response streams (batch N), stream-done
    // counts it, then the step's tool calls/results emit - tagged with the
    // finished batch N, so they group under the batch whose stream the
    // drill-down just saw (the C++ builds batch-scoped ids from it).
    auto step = ProcessResult(chat: [
        Chat.MessageT(ToolMessage("t", parseJSON(`[]`))),
        Chat.MessageT(ToolResponse("r", "call-1", "grep_files", true))
    ]);
    updater.messageUpdate(StreamMessage(content: "thinking out loud"), null, ServerStat());
    updater.streamMessageDone();
    updater.stepEvent(step);

    assert(sink.laneUpdates.length == 1 && sink.laneUpdates[0].batch == 0,
            "the streamed tick is batch 0");
    assert(sink.toolCalls.length == 0 && sink.toolResults.length == 1, "setup: one result recorded");
    assert(sink.toolResults[0].batch == 0,
            "the step's traffic carries the finished batch, not the counter");
}

@("the pipeline emitter sends each step's tool calls and results as structured rows")
unittest {
    import std.json : parseJSON;

    auto sink = new RecordingLaneSink;

    // One step: a user message, two tool calls, then their responses - one
    // succeeding, one failing. The emitter walks the chat in order, so the
    // recorded rows line up with that order; nothing here is conditioned on a
    // finish reason (the step result carries none and still emits).
    const calls = parseJSON(`[
        {"id": "call-1", "type": "function", "function": {"name": "grep_files",
                "arguments": "{\"pattern\": \"x\"}"}},
        {"id": "call-2", "type": "function", "function": {"name": "write_file", "arguments": "{}"}}
    ]`);
    auto step = ProcessResult(chat: [
        Chat.MessageT(Message(Role.user, true, "prompt", "")),
        Chat.MessageT(ToolMessage("thinking", calls)),
        Chat.MessageT(ToolResponse("ok-1", "call-1", "grep_files", true)),
        Chat.MessageT(ToolResponse("ok-2", "call-2", "write_file", false))
    ]);

    emitStepToolEvents(sink, "coder", step, 0);

    assert(sink.toolCalls.length == 2,
            "one structured row per tool call: " ~ sink.toolCalls.length.to!string);
    assert(sink.toolCalls[0].agentId == "coder", "the agent id travels");
    assert(sink.toolCalls[0].name == "grep_files", "the call's name travels");
    assert(sink.toolCalls[0].arguments == `{"pattern": "x"}`, "the call's arguments travel");
    assert(sink.toolCalls[0].id == "call-1", "the protocol id travels");
    assert(sink.toolCalls[0].batch == 0, "the call carries the step's batch index");
    assert(sink.toolCalls[1].name == "write_file"
            && sink.toolCalls[1].id == "call-2", "the second call follows in chat order");

    assert(sink.toolResults.length == 2, "one structured row per tool response");
    assert(sink.toolResults[0].agentId == "coder" && sink.toolResults[0].name == "grep_files",
            "the response's agent and tool name travel");
    assert(sink.toolResults[0].ok == 1, "a successful response reports ok=1");
    assert(sink.toolResults[0].text == "ok-1", "the response's text travels");
    assert(sink.toolResults[1].ok == 0, "a failed response reports ok=0");
    assert(sink.toolResults[1].text == "ok-2");
    assert(sink.toolResults[0].batch == 0 && sink.toolResults[1].batch == 0,
            "the responses carry the step's batch index too");

    // The lane rows are untouched by the emitter: content updates stay content.
    assert(sink.laneUpdates.length == 0, "the emitter sends no lane content updates");
}

@("the pipeline emitter truncates oversized payloads to the wire cap")
unittest {
    import std.array : join;
    import std.json : JSONValue, parseJSON;
    import std.range : repeat;

    const big = "x".repeat(1200).join;
    auto sink = new RecordingLaneSink;

    auto calls = parseJSON(`[{"id": "c", "type": "function",
            "function": {"name": "write_file", "arguments": ""}}]`);
    // The oversized arguments ride the JSON: patch them in after parsing.
    auto patched = calls;
    patched.array[0]["function"]["arguments"] = JSONValue(big);

    auto step = ProcessResult(chat: [
        Chat.MessageT(ToolMessage("t", patched)),
        Chat.MessageT(ToolResponse(big, "c", "write_file", true))
    ]);

    emitStepToolEvents(sink, "coder", step, 0);

    assert(sink.toolCalls.length == 1 && sink.toolResults.length == 1,
            "setup: one call and one response recorded");
    assert(sink.toolCalls[0].arguments.length == 1003
            && sink.toolCalls[0].arguments[$ - 3 .. $] == "...",
            "arguments cut to the wire cap with a trailing ellipsis");
    assert(sink.toolResults[0].text.length == 1003 && sink.toolResults[0].text[$ - 3 .. $] == "...",
            "response text cut to the wire cap with a trailing ellipsis");
}

@("the pipeline emitter tolerates unusable tool call entries without emitting them")
unittest {
    import std.json : parseJSON;

    auto sink = new RecordingLaneSink;

    // A non-array payload, an entry that is not an object, one without a
    // function object, and one without a name: none of them emit, and none of
    // them throw - the emitter is defensive by design.
    const calls = parseJSON(`[42, {"id": "a"}, {"id": "b", "function": {}},
            {"id": "c", "function": {"name": ""}}]`);
    auto step = ProcessResult(chat: [
        Chat.MessageT(ToolMessage("t", calls)),
        Chat.MessageT(ToolResponse("r", "x", "grep_files", true))
    ]);

    emitStepToolEvents(sink, "coder", step, 0);

    assert(sink.toolCalls.length == 0, "no unusable entry emits a row");
    assert(sink.toolResults.length == 1 && sink.toolResults[0].text == "r",
            "the response still emits");
}

@("sidebar pin toggle flips the persisted pin set and refreshes the list")
unittest {
    import std.file : mkdirRecurse, readText;
    import std.json : parseJSON;
    import std.path : buildPath;

    import llm.test_util : testArea;

    auto tmpDir = testArea("app_agent_pin_toggle");
    scope (exit)
        tmpDir.cleanup;

    auto store = new SessionStore(tmpDir.Path);
    auto meta = store.create();
    auto other = store.create();

    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.sessionStore = store;
    app.activeSession = meta;
    app.llmConf.dataDir = Path(buildPath(tmpDir, "data"));
    mkdirRecurse(app.llmConf.dataDir.toString);
    auto sink = new TuiRecordingSink();
    app.uiMsg = new UiMessenger(sink);

    // A valid id toggles in: the in-memory set flips, the state.json on disk
    // carries it (the eager save), and the snapshot marks that row pinned
    // (flags bit 1) with every other bit untouched.
    app.doSidebarPinToggle(other.id);
    assert(app.pendingDeleteId == SessionId.init, "pin toggle clears pending delete");
    assert(app.llmConf.pinnedChatSessions.canFind(other.id.get), "the toggle pins the session");
    auto saved = parseJSON((app.llmConf.dataDir ~ "state.json").readText);
    assert("pinnedChatSessions" in saved, "state.json must carry pinnedChatSessions");
    assert(saved["pinnedChatSessions"].array.length == 1
            && saved["pinnedChatSessions"].array[0].str == other.id.get,
            "the eager save must persist the pinned id");
    auto snap = sink.lastSessionList();
    assert(snap.length == 2, "the refreshed list carries both rows");
    typeof(snap[0]) pinnedRow;
    foreach (row; snap) {
        if (row.id == other.id)
            pinnedRow = row;
        else
            assert(row.flags == 0, "the active row carries no pinned bit");
    }
    assert(pinnedRow.id == other.id && pinnedRow.flags == 2,
            "the refreshed list carries the pinned bit: " ~ pinnedRow.flags.to!string);
    assert(sink.countOf("sessionList") == 1, "one refreshed list per toggle");

    // Toggling twice returns to the original set, on disk too.
    app.doSidebarPinToggle(other.id);
    assert(app.llmConf.pinnedChatSessions.length == 0, "the second toggle unpins");
    saved = parseJSON((app.llmConf.dataDir ~ "state.json").readText);
    assert(saved["pinnedChatSessions"].array.length == 0,
            "the unpinned id leaves state.json as well");
    snap = sink.lastSessionList();
    assert(snap.all!(row => row.flags == 0), "the refreshed list drops the pinned bit");
    assert(sink.countOf("sessionList") == 2, "one refreshed list per toggle");
}

@("sidebar pin toggle tolerates malformed and unknown ids")
unittest {
    import std.file : mkdirRecurse;
    import std.path : buildPath;

    import llm.test_util : testArea;

    auto tmpDir = testArea("app_agent_pin_toggle_noise");
    scope (exit)
        tmpDir.cleanup;

    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.sessionStore = new SessionStore(buildPath(tmpDir, "store").Path);
    app.llmConf.dataDir = Path(buildPath(tmpDir, "data"));
    mkdirRecurse(app.llmConf.dataDir.toString);
    auto sink = new TuiRecordingSink();
    app.uiMsg = new UiMessenger(sink);

    // A malformed queued id (the regex gate rejects it) is noise: no throw, no
    // state change, no chat row, no refresh.
    app.doSidebarPinToggle(SessionId("not-an-id"));
    assert(app.pendingDeleteId == SessionId.init, "the gate clears pending delete");
    assert(app.llmConf.pinnedChatSessions.length == 0, "a malformed id changes nothing");
    assert(sink.countOf("sessionList") == 0, "a malformed id sends nothing");
    assert(sink.lastNoticeBody().length == 0, "a malformed id is not a user error");

    // An id that is well-formed but unknown to the store is tolerated the same
    // way (no throw, no crash): the set stays unchanged, nothing is saved or
    // sent - the store gate keeps a stale queued id from pinning a session
    // that no longer exists.
    auto unknown = SessionId("20260618-153045-ffff");
    app.doSidebarPinToggle(unknown);
    assert(app.pendingDeleteId == SessionId.init, "the store gate clears pending delete");
    assert(app.llmConf.pinnedChatSessions.length == 0, "an unknown id changes nothing");
    assert(sink.countOf("sessionList") == 0, "an unknown id sends nothing");
    assert(sink.lastNoticeBody().length == 0, "an unknown id is not a user error");
}

@("deleting a pinned non-active session drops the id from the pin set and persists it")
unittest {
    import std.file : mkdirRecurse, readText, write;
    import std.json : parseJSON;
    import std.path : buildPath;

    auto tmpDir = testArea("app_agent_delete_unpins");
    scope (exit)
        tmpDir.cleanup;

    auto cfg = testLlmConfig(tmpDir);
    cfg.dataDir = buildPath(tmpDir, "data").Path;
    mkdirRecurse(cfg.dataDir.toString);
    auto store = new SessionStore(tmpDir.Path);

    auto a = SessionId("20260618-153045-a1b2");
    auto b = SessionId("20260618-153045-b3c4");
    write(buildPath(tmpDir, a.get ~ ".json"),
            `{"title": "A", "createdAt": 100, "updatedAt": 400, "messages": []}`);
    write(buildPath(tmpDir, b.get ~ ".json"),
            `{"title": "B", "createdAt": 100, "updatedAt": 300, "messages": []}`);

    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf = cfg;
    app.llmConf.pinnedChatSessions = [a.get, b.get];
    app.sessionStore = store;
    app.activeSession = orElse(store.load(a), SessionFile()).meta;
    auto sink = new TuiRecordingSink();
    app.uiMsg = new UiMessenger(sink);

    // The active body is agent-owned; deleting a non-active row is the shell's
    // metadata path, and it must not leave a pin pointing at a removed file.
    app.doSidebarDelete(b);

    assert(!store.has(b), "the deleted session file is gone");
    assert(!app.llmConf.pinnedChatSessions.canFind(b.get),
            "a deleted session must not keep a dangling pin");
    assert(app.llmConf.pinnedChatSessions == [a.get], "the other pinned id must survive the delete");
    // The eager save persisted the set: state.json carries it.
    auto saved = parseJSON(readText(buildPath(cfg.dataDir.toString, "state.json")));
    assert(saved["pinnedChatSessions"].array.map!(v => v.str).array == [a.get],
            "the unpin must be persisted eagerly on delete");
    assert(sink.lastSessionList().length == 1, "the refreshed sidebar drops the removed row");
}

@("pin toggle survives a restart: state.json round-trip into a fresh app")
unittest {
    import std.algorithm : canFind;
    import std.file : mkdirRecurse;
    import std.path : buildPath;

    import llm.test_util : testArea;

    auto tmpDir = testArea("app_agent_pin_restart");
    scope (exit)
        tmpDir.cleanup;

    auto store = new SessionStore(tmpDir.Path);
    auto meta = store.create();
    auto other = store.create();

    // First run: the toggle pins the session, and the eager save has already
    // written state.json when the "process" ends.
    auto first = AgentApp(UserConfig.AgentChatConfig.init);
    first.sessionStore = store;
    first.activeSession = meta;
    first.llmConf.dataDir = Path(buildPath(tmpDir, "data"));
    mkdirRecurse(first.llmConf.dataDir.toString);
    first.doSidebarPinToggle(other.id);
    assert(first.llmConf.pinnedChatSessions.canFind(other.id.get), "the first run pins the session");

    // Restart: a fresh app over the same data dir loads state.json the way
    // startup does, and the pinned id comes back.
    auto second = AgentApp(UserConfig.AgentChatConfig.init);
    second.llmConf.dataDir = first.llmConf.dataDir;
    second.llmConf.loadState();
    assert(second.llmConf.pinnedChatSessions.canFind(other.id.get),
            "loadState restores the pinned id from state.json");

    // The restarted app projects the restored pin into the snapshot the rail
    // draws: the row carries the pinned bit (flags bit 1), grouped pinned-first
    // by the C++ half of this pair.
    second.sessionStore = new SessionStore(tmpDir.Path);
    second.activeSession = meta;
    auto sink = new TuiRecordingSink();
    second.uiMsg = new UiMessenger(sink);
    second.sendSessionList();
    auto snap = sink.lastSessionList();
    assert(snap.length == 2, "the restarted list names both sessions");
    typeof(snap[0]) restoredRow;
    foreach (row; snap)
        if (row.id == other.id)
            restoredRow = row;
    assert(restoredRow.id == other.id && restoredRow.flags == 2,
            "the restarted app's list still carries the pinned bit: " ~ restoredRow
                .flags.to!string);

    // Unpinning persists the same way: the next start loads an empty set.
    second.doSidebarPinToggle(other.id);
    assert(second.llmConf.pinnedChatSessions.length == 0, "the second run unpins");
    auto third = AgentApp(UserConfig.AgentChatConfig.init);
    third.llmConf.dataDir = first.llmConf.dataDir;
    third.llmConf.loadState();
    assert(third.llmConf.pinnedChatSessions.length == 0, "the unpin survives the restart too");
}

@("creating a session posts no chat message")
unittest {
    import llm.agent.protocol : AssignSession;
    import llm.app_agent.actor_session_host : ActorSessionHost, ActorSessionRequestPort;

    final class Requests : ActorSessionRequestPort {
        AssignSession[] sent;
        override void send(AssignSession request) {
            sent ~= request;
        }
    }

    auto area = testArea("app_agent_new_no_message");
    scope (exit)
        area.cleanup();
    auto store = new SessionStore(area.Path);
    auto active = store.create();
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.sessionStore = store;
    app.activeSession = active;
    app.llmConf.dataDir = (area.workArea ~ "no-state").Path;
    auto transport = new Requests;
    app.installActorSessionHost(new ActorSessionHost(transport, store));
    auto sink = new TuiRecordingSink();
    app.uiMsg = new UiMessenger(sink);

    app.doSidebarNew();

    assert(store.list().length == 2, "the new session is created in the store");
    assert(transport.sent.length == 1, "the creation selects the new session exactly once");
    // The new session is its own confirmation: a synthetic turn here would
    // render as an "agent - 1 step" work group and bury the real transcript.
    assert(sink.blockUpserts.empty, "creating a session posts no chat message");
}

// Projection of a chat's history: the one walk that turns messages into the
// view's turns and blocks.
@("typed result pairs: shapes through the projection")
unittest {
    import std.datetime : dur;
    import std.json : JSONValue;

    import llm.chat;
    import llm.ui.typed : ToolFlags, buildTypedTurns;

    Chat chat;

    JSONValue[string] calls;
    foreach (id; ["c1", "c2", "c3"]) {
        JSONValue c;
        c["id"] = id;
        c["type"] = "function";
        JSONValue fn;
        fn["name"] = "t_" ~ id;
        fn["arguments"] = "{}";
        c["function"] = fn;
        calls[id] = c;
    }
    auto tm = ToolMessage("", JSONValue([calls["c1"], calls["c2"], calls["c3"]]));
    chat.add(Message(Role.user, true, "q", null));
    chat.add(tm);
    chat.add(ToolResponse(`{"cmd": "ls -R", "n": 3, "nested": {"a": [1, 2]}}`, "c1", "t_c1", true));
    chat.add(ToolResponse(`[1, 2]`, "c2", "t_c2", true));
    chat.add(ToolResponse("plain text,  two spaces", "c3", "t_c3", false));

    const built = buildTypedTurns(chat.getMessages(), ToolFlags.init);
    const blocks = built.blocks;
    assert(blocks.length == 5, blocks.length.text);
    const c1Block = blocks[2];
    const c2Block = blocks[3];
    const c3Block = blocks[4];
    // The flat object walks one level: nested containers stringify as compact
    // JSON, scalars as text, keys byte-wise sorted.
    assert(c1Block.resultKeys == ["cmd", "n", "nested"], c1Block.resultKeys.text);
    assert(c1Block.resultValues == ["ls -R", "3", `{"a":[1,2]}`], c1Block.resultValues.text);
    assert(c1Block.resultCount == 3 && c1Block.resultMore == 0 && c1Block.resultRaw.empty);
    // The array result keeps the fallback: the pretty payload collapsed to one line.
    assert(c2Block.resultKeys.empty && c2Block.resultValues.empty && c2Block.resultMore == 0);
    assert(c2Block.resultRaw == "[ 1, 2 ]", c2Block.resultRaw);
    // The non-JSON payload keeps the fallback: the raw payload collapsed.
    assert(c3Block.resultKeys.empty && c3Block.resultMore == 0);
    assert(c3Block.resultRaw == "plain text, two spaces", c3Block.resultRaw);
}

@("typed result pairs: byte-wise sort pin, duplicate keys last-wins, zero-pair object")
unittest {
    import std.datetime : dur;
    import std.json : JSONValue;

    import llm.chat;
    import llm.ui.typed : ToolFlags, buildTypedTurns;

    Chat chat;

    JSONValue c1, c2, c3;
    c1["id"] = "c1";
    c1["type"] = "function";
    JSONValue fn1;
    fn1["name"] = "t1";
    fn1["arguments"] = "{}";
    c1["function"] = fn1;
    c2["id"] = "c2";
    c2["type"] = "function";
    JSONValue fn2;
    fn2["name"] = "t2";
    fn2["arguments"] = "{}";
    c2["function"] = fn2;
    c3["id"] = "c3";
    c3["type"] = "function";
    JSONValue fn3;
    fn3["name"] = "t3";
    fn3["arguments"] = "{}";
    c3["function"] = fn3;
    auto tm = ToolMessage("", JSONValue([c1, c2, c3]));
    chat.add(Message(Role.user, true, "q", null));
    chat.add(tm);
    // "Z" (0x5A) sorts before "a" (0x61): byte order is not alpha order.
    chat.add(ToolResponse(`{"Z": "1", "a": "2"}`, "c1", "t1", true));
    // std.json's duplicate-key parse keeps the last value.
    chat.add(ToolResponse(`{"k": "first", "k": "second"}`, "c2", "t2", true));
    // The zero-pair object keeps the fallback too.
    chat.add(ToolResponse(`{}`, "c3", "t3", true));

    const built = buildTypedTurns(chat.getMessages(), ToolFlags.init);
    const blocks = built.blocks;
    assert(blocks.length == 5, blocks.length.text);
    const c1Block = blocks[2];
    const c2Block = blocks[3];
    const c3Block = blocks[4];
    assert(c1Block.resultKeys == ["Z", "a"], c1Block.resultKeys.text);
    assert(c1Block.resultValues == ["1", "2"], c1Block.resultValues.text);
    assert(c2Block.resultKeys == ["k"] && c2Block.resultValues == ["second"],
            "duplicate keys keep the last value: " ~ c2Block.resultValues.text);
    assert(c3Block.resultKeys.empty && c3Block.resultRaw == "{}", c3Block.resultRaw);
}

@("typed result pairs: the pair and value caps")
unittest {
    import std.array : replicate;
    import std.conv : text;
    import std.datetime : dur;
    import std.json : JSONValue;

    import llm.chat;
    import llm.ui.typed : ToolFlags, buildTypedTurns;

    Chat chat;

    JSONValue[] calls;
    foreach (i; 0 .. 101) {
        JSONValue c;
        c["id"] = text("c", i);
        c["type"] = "function";
        JSONValue fn;
        fn["name"] = "t";
        fn["arguments"] = "{}";
        c["function"] = fn;
        calls ~= c;
    }
    chat.add(Message(Role.user, true, "q", null));
    chat.add(ToolMessage("", JSONValue(calls)));
    JSONValue[string] big;
    foreach (i; 0 .. 101)
        big[text("k", i)] = JSONValue("v");
    chat.add(ToolResponse(JSONValue(big).toString, "c0", "t", true));
    // A value at exactly 200 codepoints truncates nothing.
    chat.add(ToolResponse(JSONValue(["exact": JSONValue("x".replicate(200))])
            .toString, "c1", "t", true));
    // One codepoint over cuts to 200, and a multibyte character at the cut
    // stays whole.
    chat.add(ToolResponse(JSONValue(["over": JSONValue("x".replicate(201))])
            .toString, "c2", "t", true));
    chat.add(ToolResponse(JSONValue([
        "cut": JSONValue("a".replicate(199) ~ "é" ~ "b")
    ]).toString, "c3", "t", true));
    chat.add(ToolResponse(JSONValue(["all": JSONValue("é".replicate(201))])
            .toString, "c4", "t", true));

    const built = buildTypedTurns(chat.getMessages(), ToolFlags.init);

    foreach (b; built.blocks) {
        if (b.id == "c0") {
            assert(b.resultCount == 100 && b.resultMore == 1, text(b.resultCount,
                    " + ", b.resultMore));
            assert(b.resultKeys.length == 100 && b.resultValues.length == 100);
        } else if (b.id == "c1") {
            assert(b.resultValues == ["x".replicate(200)],
                    "a 200-codepoint value truncates nothing: " ~ b.resultValues[0].length.text);
        } else if (b.id == "c2") {
            assert(b.resultValues == ["x".replicate(200)]);
        } else if (b.id == "c3") {
            assert(b.resultValues == ["a".replicate(199) ~ "é"],
                    "the multibyte character at the cut stays whole: " ~ b.resultValues[0]);
        } else if (b.id == "c4") {
            assert(b.resultValues == ["é".replicate(200)]);
        }
    }
}

@("console formatter reproduces today's console output from typed events")
unittest {
    import std.array : join;

    import llm.tui : UiTurnData;

    // The one-shot console's event stream: turn start arms the echo, the
    // batch's blocks buffer, the turn close flushes, notices print verbatim.
    auto fmt = new ConsoleFormatter();
    string[] got;
    got ~= fmt.onTurnUpsert(UiTurnData(1, TuiTurnState_Running, 0));
    got ~= fmt.onBlockUpsert(makeBlockData(1, "query", "1#0",
            TuiBlockKind_Prose, TuiBlockStatus_None, 0, null, "user", "q", 0));
    got ~= fmt.onBlockUpsert(makeBlockData(1, "reasoning#0", "1#0", TuiBlockKind_Reasoning,
            TuiBlockStatus_None, TuiBlockFlag_Collapsible, null, null, "T0", 0));
    got ~= fmt.onBlockUpsert(makeBlockData(1, "content#0", "1#0",
            TuiBlockKind_Prose, TuiBlockStatus_None, 0, null, "assistant", "C0", 0));
    got ~= fmt.onBlockUpsert(makeBlockData(1, "c1", "1#0", TuiBlockKind_Tool,
            TuiBlockStatus_Ok, kToolBlockFlags, "grep_files", "ok-1", `pattern="x"`, 42));
    got ~= fmt.onTurnUpsert(UiTurnData(1, TuiTurnState_Done, 2));
    got ~= fmt.onBlockUpsert(makeBlockData(0, "notice#1", "0#0", TuiBlockKind_Notice,
            TuiBlockStatus_None, 0, null, null, "assistant: Compressing... 1/2 : x", 0));

    // The console lines for this content, hand-pinned.
    string[] expected = [
        "q", "Thinking: T0", "assistant: C0", `tool call: grep_files(pattern="x")`,
        "tool result \u2705: grep_files ok-1", "assistant: Compressing... 1/2 : x",
    ];

    assert(got == expected,
            "typed console output must match\ntoday: " ~ expected.join(
                "\n") ~ "\nv5: " ~ got.join("\n"));
    assert(got[0] == "q", "the live echo is the raw text, no prefix");
    assert(got[1] == "Thinking: T0" && got[2] == "assistant: C0");
    assert(got[3] == `tool call: grep_files(pattern="x")`);
    assert(got[5] == "assistant: Compressing... 1/2 : x", "notices print verbatim");
}

// The console hides from the flag alone: a tool block carrying
// TuiBlockFlag_Hidden prints nothing (and buffers nothing), while the same
// block without the flag prints the same call/result lines.
@("console formatter: the Hidden flag, not the name, hides a tool block")
unittest {
    import std.array : join;

    import llm.tui : UiTurnData;

    auto hidden = makeBlockData(1, "c1", "1#0", TuiBlockKind_Tool, TuiBlockStatus_Ok,
            kToolBlockFlags | TuiBlockFlag_Hidden, "pipeline_output", "out", "body", 0);
    auto fmt = new ConsoleFormatter();
    assert(fmt.onBlockUpsert(hidden).empty);
    assert(fmt.onTurnUpsert(UiTurnData(1, TuiTurnState_Done, 1)).empty,
            "a flagged-hidden block never reaches the console, buffer included");

    // The config's other verdict rides the same flag: the default hiddenTools
    // rule taskDone hidden (config.d:637), so a flagged taskDone call prints
    // nothing either.
    auto taskDoneHidden = hidden;
    taskDoneHidden.title = "taskDone";
    auto fmt3 = new ConsoleFormatter();
    assert(fmt3.onBlockUpsert(taskDoneHidden).empty);
    assert(fmt3.onTurnUpsert(UiTurnData(1, TuiTurnState_Done, 1)).empty,
            "the config's taskDone verdict rides the same flag: nothing prints");

    auto visible = hidden;
    visible.flags = kToolBlockFlags;
    auto fmt2 = new ConsoleFormatter();
    assert(fmt2.onBlockUpsert(visible).empty, "the block buffers until the batch ends");
    const got = fmt2.onTurnUpsert(UiTurnData(1, TuiTurnState_Done, 1));
    assert(got == [
        "tool call: pipeline_output(body)", "tool result ✅: pipeline_output out"
    ], "the same block without the flag prints today's lines: " ~ got.join(" | "));
}
