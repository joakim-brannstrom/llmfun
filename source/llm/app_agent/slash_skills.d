/// Skill-management slash command: /skills.
module llm.app_agent.slash_skills;

import std.algorithm : filter;
import std.array : appender, array, empty, join;
import std.conv : text;
import std.format : format;
import std.functional : toDelegate;

import llm.app_agent;
import llm.app_agent.slash;
import llm.agent.stats : SkillManifestEntry, SkillManifestSnapshot;

import llm.config : effectiveAgentsMd;

package void registerSkillsCommands(ref SlashCommandRegistry registry) {
    auto ignore = registry.register(SlashCommand("skills", [],
            ["   /skills            List available skills"], SlashArgMode.none,
            150, toDelegate(&skillsHandler)));
    ignore = registry.register(SlashCommand("refresh-agent-md", [],
            ["   /refresh-agent-md  Force re-summarize AGENTS.md"],
            SlashArgMode.none, 160, toDelegate(&refreshAgentMdHandler)));
}

/// `/skills`: list the last manifest the main agent published.
/// The value is immutable, so rendering it also works while a run is in flight.
private AgentStatus skillsHandler(ref AgentApp app, string arg) {
    app.sendChatMessage(formatSkillsList(app.currentSkillManifest()));
    return AgentStatus.active;
}

private string formatSkillsList(immutable(SkillManifestEntry)[] skills) {
    if (skills.empty)
        return "No skills are currently loaded.";

    auto alwaysApplyCount = skills.filter!(skill => skill.alwaysApply).array.length;
    auto lines = appender!(string[])();
    lines.put("Available skills:");
    lines.put("");

    foreach (skill; skills) {
        auto tag = skill.alwaysApply ? " [always-apply]" : "";
        auto desc = skill.description.length > 80
            ? skill.description[0 .. 77] ~ "..." : skill.description;
        lines.put(format("  %-25s %s", skill.name ~ tag, desc));
    }

    lines.put("");
    lines.put(i"$(skills.length) skills available, $(alwaysApplyCount) always-apply".text);
    return lines[].join("\n");
}

/// `/refresh-agent-md`: a disabled effective configuration reports and does nothing.
/// Otherwise the main agent rebuilds the prompt on its own resources (waiting-only RefreshPrompt).
private AgentStatus refreshAgentMdHandler(ref AgentApp app, string arg) {
    if (agentsMdRefreshDisabled(app)) {
        app.sendChatMessage("AGENTS.md handling is disabled; nothing to refresh");
        return AgentStatus.active;
    }
    app.rebuildSystemPrompt(); // waiting-only RefreshPrompt; the agent rebuilds on its own resources
    return AgentStatus.active;
}

/// Whether the acknowledged model's effective AGENTS.md configuration disables handling.
/// Only that model may decide after acknowledgement: the shell's configured index is a startup value and goes stale after a switch.
/// Before the first acknowledgement the configured shell index is authoritative, and an invalid index falls back to the global switch.
private bool agentsMdRefreshDisabled(const ref AgentApp app) {
    const index = app.acknowledgedModelIndex_;
    if (index >= 0 && index < app.llmConf.codeModels.length)
        return !effectiveAgentsMd(app.llmConf, app.llmConf.codeModels[cast(size_t) index]).enabled;

    // Before the first acknowledgement the configured shell index is not stale.
    // Use it when valid, and an out-of-range acknowledgement falls back to the global switch.
    if (index < 0) {
        const configured = app.llmConf.activeCodeModelIndex;
        if (configured >= 0 && configured < app.llmConf.codeModels.length)
            return !effectiveAgentsMd(app.llmConf, app.llmConf.codeModels[cast(size_t) configured])
                .enabled;
    }
    return !app.llmConf.agentsMd.enabled;
}

@("bare /skills uses the published manifest and the help lines render")
unittest {
    import llm.app_config : UserConfig;
    import std.algorithm.searching : canFind;

    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.runInFlight = true; // a mid-run shell must not change what /skills renders
    SlashCommandRegistry reg;
    registerSkillsCommands(reg);

    assert(reg.argModeOf("skills") == SlashArgMode.none);
    assert(reg.argModeOf("refresh-agent-md") == SlashArgMode.none);

    // No manifest exists before the first acknowledgement, and a published empty one renders the same text.
    assert(reg.execute(app, "/skills") == AgentStatus.active);
    assert(formatSkillsList(app.currentSkillManifest()) == "No skills are currently loaded.");
    app.acknowledgeSkillManifest(SkillManifestSnapshot("agent-a", null));
    assert(formatSkillsList(app.currentSkillManifest()) == "No skills are currently loaded.");

    auto help = reg.helpText();
    assert(help.canFind("   /skills            List available skills"));
    assert(help.canFind("   /refresh-agent-md  Force re-summarize AGENTS.md"));

    import std.string : indexOf;

    assert(help.indexOf("   /skills") < help.indexOf("   /refresh-agent-md"));
}

@("a published skill manifest renders names, descriptions and always-apply totals")
unittest {
    import llm.app_config : UserConfig;
    import std.algorithm.searching : canFind;

    SkillManifestEntry[] entries = [
        SkillManifestEntry("alpha", "First skill", true),
        SkillManifestEntry("beta", "Second skill", false)
    ];
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.acknowledgeSkillManifest(SkillManifestSnapshot("agent-a",
            cast(immutable(SkillManifestEntry)[]) entries));

    auto rendered = formatSkillsList(app.currentSkillManifest());
    assert(rendered.canFind("alpha [always-apply]"));
    assert(rendered.canFind("First skill"));
    assert(rendered.canFind("beta"));
    assert(rendered.canFind("Second skill"));
    assert(rendered.canFind("2 skills available, 1 always-apply"));
}

@("refresh-agent-md decides from the acknowledged model, not the stale shell index")
unittest {
    import llm.agent.protocol : RefreshPrompt;
    import llm.agent.stats : ModelSelectionSnapshot;
    import llm.app_agent.actor_command_client : ActorCommandCallbacks,
        ActorCommandClient, RecordingAgentRequestPort;
    import llm.app_agent.ui : TuiRecordingSink, UiMessenger;
    import llm.app_config : UserConfig;
    import llm.common.config : ServerConfig;
    import llm.config : AgentsMdOverride, CodeModelConfig;
    import my.actor : WeakAddress;
    import std.sumtype : match;
    import std.typecons : Nullable;

    // The shell's configured index (0) still handles AGENTS.md; the agent acknowledged model 1, which disabled it.
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    app.llmConf.codeModels = [
        CodeModelConfig(server: ServerConfig.init, display: "model-a", modelName: "model-a"),
        CodeModelConfig(server: ServerConfig.init, display: "model-b", modelName: "model-b")
    ];
    AgentsMdOverride disabled;
    disabled.enabled = Nullable!bool(false);
    app.llmConf.codeModels[1].agentsMd = disabled;
    app.llmConf.activeCodeModelIndex = 1;
    auto sink = new TuiRecordingSink;
    app.uiMsg = new UiMessenger(sink);
    auto port = new RecordingAgentRequestPort;
    app.installActorCommandClient(new ActorCommandClient(port, WeakAddress.init,
            ActorCommandCallbacks.init, "skills-test"));
    SlashCommandRegistry reg;
    registerSkillsCommands(reg);

    // Before the first acknowledgement the configured model index is authoritative.
    assert(reg.execute(app, "/refresh-agent-md") == AgentStatus.active);
    assert(sink.lastNoticeBody == "AGENTS.md handling is disabled; nothing to refresh",
            sink.lastNoticeBody);
    assert(port.sent.length == 0, "the pre-ack configured disabled model must not refresh");

    // No acknowledgement and no usable model-specific setting falls back to the global switch.
    app.llmConf.activeCodeModelIndex = 0;
    app.llmConf.agentsMd.enabled = false;
    assert(reg.execute(app, "/refresh-agent-md") == AgentStatus.active);
    assert(sink.lastNoticeBody == "AGENTS.md handling is disabled; nothing to refresh",
            sink.lastNoticeBody);
    assert(port.sent.length == 0, "the global disabled switch must not refresh");
    app.llmConf.agentsMd.enabled = true;

    // The acknowledged model's override still decides after acknowledgement.
    app.acknowledgeModelSelection(ModelSelectionSnapshot("agent-a", 1, "model-b"));
    assert(reg.execute(app, "/refresh-agent-md") == AgentStatus.active);
    assert(sink.lastNoticeBody == "AGENTS.md handling is disabled; nothing to refresh",
            sink.lastNoticeBody);
    assert(port.sent.length == 0, "a disabled treatment must not submit a prompt refresh");

    // The acknowledged model handles AGENTS.md: the refresh reaches the agent.
    app.acknowledgeModelSelection(ModelSelectionSnapshot("agent-a", 0, "model-a"));
    assert(reg.execute(app, "/refresh-agent-md") == AgentStatus.active);
    assert(port.sent.length == 1);
    port.sent[0].match!((RefreshPrompt _) {}, (_) => assert(false));

    // An out-of-range acknowledgement falls back to the global switch without a RangeError.
    app.acknowledgeModelSelection(ModelSelectionSnapshot("agent-a", 99, "out-of-range"));
    assert(reg.execute(app, "/refresh-agent-md") == AgentStatus.active);
    assert(port.sent.length == 2);
    port.sent[1].match!((RefreshPrompt _) {}, (_) => assert(false));
}
