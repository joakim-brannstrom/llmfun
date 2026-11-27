/// Model-selection slash command: /model.
/// Self-contained model selection logic. ArgMode is `optional` - NOT `none`: the empty-arg form must
/// dispatch to the handler to list the available models.
module llm.app_agent.slash_model;

import std.array : empty;
import std.conv : text;
import std.functional : toDelegate;
import std.string : strip;

import llm.app_agent; // AgentApp (cyclic package import, same pattern as slash.d)
import llm.app_agent.slash;

package void registerModelCommands(ref SlashCommandRegistry registry) {
    auto ignore = registry.register(SlashCommand("model", [],
            [
                "   /model             List available models",
                "   /model <index>     Select model by index",
                "   /model <name>      Select model by exact name (case-insensitive)"
    ], SlashArgMode.optional, 110, toDelegate(&modelHandler)));
}

/// `/model [arg]`: no arg lists the immutable table with the last acknowledged selection marked.
/// Any arg goes to the main agent's ChangeModel command, whose correlated result is the only switch output.
private AgentStatus modelHandler(ref AgentApp app, string arg) {
    arg = arg.strip;
    if (arg.empty) {
        auto m = "Available models:";
        const activeIndex = app.acknowledgedModelIndex_;
        foreach (i, model; app.llmConf.codeModels) {
            auto activeMarker = activeIndex >= 0 && i == cast(size_t) activeIndex ? " [active]" : "";
            m ~= i"  $(i)  $(model.display)$(activeMarker)\n".text;
        }
        m ~= "Use /model <index> or /model <name> to switch.";
        app.sendChatMessage(m);
    } else {
        app.changeModel(arg);
    }
    return AgentStatus.active;
}

@(
        "bare /model dispatches to the handler to list models, and the three help lines keep their registration order")
unittest {
    import llm.app_config : UserConfig;
    import std.algorithm.searching : canFind;
    import std.string : indexOf;

    // AgentApp's constructor installs a blocked UiMessenger; the
    // unknown-command path dereferences uiMsg, so a real instance is needed.
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    SlashCommandRegistry reg;
    registerModelCommands(reg);

    // SlashArgMode.optional: bare /model dispatches to the handler (lists
    // models) - the empty-arg form must NOT take the unknown-command path.
    // The default LlmConfig has an empty codeModels list.
    assert(reg.execute(app, "/model") == AgentStatus.active);
    assert(reg.execute(app, "/model ") == AgentStatus.active);

    // Help lines are the verbatim strings
    auto help = reg.helpText();
    assert(help.canFind("   /model             List available models"));
    assert(help.canFind("   /model <index>     Select model by index"));
    assert(help.canFind("   /model <name>      Select model by exact name (case-insensitive)"));

    // Help ordering: the three /model lines keep their registration order
    assert(help.indexOf("   /model             List available models") < help.indexOf(
            "   /model <index>"));
    assert(help.indexOf("   /model <index>") < help.indexOf("   /model <name>"));
}

@(
        "bare /model marks only the last acknowledged selection and a selector submits one correlated ChangeModel")
unittest {
    import llm.agent.protocol : ChangeModel, CommandResult, CommandResultKind;
    import llm.agent.stats : ModelChanged, ModelSelectionSnapshot;
    import llm.app_agent.actor_command_client : ActorCommandCallbacks,
        ActorCommandClient, RecordingAgentRequestPort;
    import llm.app_agent.ui : TuiRecordingSink, UiMessenger;
    import llm.app_config : UserConfig;
    import llm.common.config : ServerConfig;
    import llm.config : CodeModelConfig;
    import my.actor : WeakAddress;
    import std.algorithm.searching : canFind;
    import std.sumtype : match;

    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf.codeModels = [
        CodeModelConfig(server: ServerConfig.init, display: "gpt-test", modelName: "gpt-test"),
        CodeModelConfig(server: ServerConfig.init, display: "gpt-other", modelName: "gpt-other")
    ];
    auto sink = new TuiRecordingSink;
    app.uiMsg = new UiMessenger(sink);
    auto port = new RecordingAgentRequestPort;
    auto client = new ActorCommandClient(port, WeakAddress.init,
            ActorCommandCallbacks.init, "model-test");
    app.installActorCommandClient(client);
    SlashCommandRegistry reg;
    registerModelCommands(reg);

    // Listing only reads the immutable table plus the acknowledged selection.
    assert(reg.execute(app, "/model") == AgentStatus.active);
    assert(port.sent.length == 0, "listing must not submit a command");
    assert(sink.lastNoticeBody.canFind("  0  gpt-test"), sink.lastNoticeBody);
    assert(!sink.lastNoticeBody.canFind("[active]"),
            "no acknowledged selection means no active marker");

    app.acknowledgeModelSelection(ModelSelectionSnapshot("agent-a", 1, "gpt-other"));
    assert(reg.execute(app, "/model") == AgentStatus.active);
    assert(sink.lastNoticeBody.canFind("  1  gpt-other [active]"), sink.lastNoticeBody);
    assert(!sink.lastNoticeBody.canFind("gpt-test [active]"),
            "the marker follows the acknowledged selection only");
    assert(port.sent.length == 0);

    // A selector submits exactly one ChangeModel with the raw argument.
    assert(reg.execute(app, "/model  gpt-other") == AgentStatus.active);
    assert(port.sent.length == 1);
    string requestId;
    port.sent[0].match!((ChangeModel command) {
        requestId = command.requestId;
        assert(command.selector == "gpt-other");
    }, (_) => assert(false));

    // The correlated failure is the only source of the error text.
    client.commandResult(CommandResult(requestId, CommandResultKind.failed,
            "No model matches 'gpt-other'. Available models: [gpt-test]"));
    assert(sink.lastNoticeBody == "error: No model matches 'gpt-other'. Available models: [gpt-test]",
            sink.lastNoticeBody);

    // A correlated switch publishes the acknowledged model and context.
    assert(reg.execute(app, "/model 0") == AgentStatus.active);
    port.sent[$ - 1].match!((ChangeModel command) {
        requestId = command.requestId;
    }, (_) => assert(false));
    ModelChanged changed;
    changed.requestId = requestId;
    changed.oldModel = "gpt-other";
    changed.selection = ModelSelectionSnapshot("agent-a", 0, "gpt-test");
    changed.stats.contextMax = 40;
    client.commandResult(CommandResult(requestId, CommandResultKind.succeeded));
    assert(client.modelChanged(changed), "the matching ChangeModel waiter takes the event");
    assert(sink.lastNoticeBody == "switched agent model: gpt-other -> gpt-test context: 40",
            sink.lastNoticeBody);
}
