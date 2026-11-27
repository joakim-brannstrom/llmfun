/// Pipeline slash commands: /plan and /code.
/// Self-contained pipeline dispatch (System Designer -> Implementation
/// Planner for /plan; Coder -> Code Reviewer loop for /code. Both are `SlashArgMode.required` -
/// bare `/plan`/`/code` take the unknown-command path, and the handler receives the raw unstripped arg.
module llm.app_agent.slash_pipeline;

import std.functional : toDelegate;

import llm.app_agent; // AgentApp (cyclic package import, same pattern as slash.d)
import llm.app_agent.pipeline_invocation;
import llm.app_agent.slash;
import llm.coder : runCoderPipeline;
import llm.pipeline : PipelineResult, prettyPrint;
import llm.plan : runPlanPipeline;
import llm.utility : isStopAgentTriggered, stopAgent;

/// One synchronous pipeline invocation, where the graph itself runs unchanged on invocation-local resources.
/// The shell owns only the actor display transport: park, acknowledged start, fence before close, restore.
private AgentStatus runPipeline(ref AgentApp app, string query, PipelineGraph graph, bool coder) {
    app.agentBusy();
    scope (exit)
        app.agentReady();
    auto invocation = app.pipelineInvocations_ is null
        ? null : app.pipelineInvocations_.create(query, graph, toDelegate(&stopAgent));
    if (invocation is null) {
        app.sendChatMessage("error: pipeline invocation transport is unavailable");
        return AgentStatus.active;
    }

    app.pipelineInvocationActive_ = true;
    app.actorPipelineDisplayActive_ = true;
    PipelineInvocationResult outcome;
    scope (exit) {
        if (outcome.closed)
            app.completePipelineInvocation();
    }
    outcome = invocation.run(() => isStopAgentTriggered, () {
        app.sendChatMessage(coder
            ? "assistant: Running coder pipeline: %s" : "assistant: Running plan pipeline: %s",
            query);
    }, (PipelineResult result) {
        if (coder && result.wasInterrupted) {
            app.sendChatMessage("assistant: Pipeline interrupted by user.");
            return;
        }
        app.sendChatMessage(coder ? "assistant: " ~ prettyPrint(result) : prettyPrint(result));
    });
    if (outcome.error.length != 0)
        app.sendChatMessage("error: %s", outcome.error);
    return AgentStatus.active;
}

package void registerPipelineCommands(ref SlashCommandRegistry registry) {
    auto ignore = registry.register(SlashCommand("plan", [], [
        "   /plan <query>      Run the plan pipeline"
    ], SlashArgMode.required, 120, toDelegate(&planHandler)));
    ignore = registry.register(SlashCommand("code", [], [
        "   /code <query>      Run the coder pipeline"
    ], SlashArgMode.required, 130, toDelegate(&codeHandler)));
}

private AgentStatus planHandler(ref AgentApp app, string arg) {
    return runPipeline(app, arg, &runPlanPipeline, false);
}

private AgentStatus codeHandler(ref AgentApp app, string arg) {
    return runPipeline(app, arg, &runCoderPipeline, true);
}

@("bare /plan and /code take the unknown-command path, and the help lines render in order")
unittest {
    import llm.app_config : UserConfig;
    import std.algorithm.searching : canFind;
    import std.string : indexOf;

    // AgentApp's constructor installs a blocked UiMessenger; the
    // unknown-command path dereferences uiMsg, so a real instance is needed.
    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    SlashCommandRegistry reg;
    registerPipelineCommands(reg);

    // SlashArgMode.required is asserted directly via the registry getter
    // (primary guard - decoupled from dispatch behavior; the stub-based
    // registry test in slash.d pins the required-rule mechanics). The
    // execute calls below are the behavioral fallback: bare /plan and /code
    // (with or without a trailing space - the registry tokenizes "/plan "
    // as an empty arg) take the unknown-command path.
    assert(reg.argModeOf("plan") == SlashArgMode.required);
    assert(reg.argModeOf("code") == SlashArgMode.required);
    assert(reg.execute(app, "/plan") == AgentStatus.active);
    assert(reg.execute(app, "/plan ") == AgentStatus.active);
    assert(reg.execute(app, "/code") == AgentStatus.active);
    assert(reg.execute(app, "/code ") == AgentStatus.active);

    // Help lines are the verbatim strings
    auto help = reg.helpText();
    assert(help.canFind("   /plan <query>      Run the plan pipeline"));
    assert(help.canFind("   /code <query>      Run the coder pipeline"));

    // Help ordering is (order asc, registration index asc): 120, 130
    assert(help.indexOf("   /plan") < help.indexOf("   /code"));
}

@(
        "a qualified pipeline command without an invocation transport reports and restores the run bracket")
unittest {
    import llm.app_agent.ui : TuiRecordingSink, UiMessenger;
    import llm.app_config : UserConfig;
    import std.algorithm.searching : canFind;

    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    auto sink = new TuiRecordingSink;
    app.uiMsg = new UiMessenger(sink);
    SlashCommandRegistry reg;
    registerPipelineCommands(reg);

    assert(reg.execute(app, "/plan initialize the subsystem") == AgentStatus.active);

    assert(sink.lastNoticeBody.canFind("pipeline invocation transport is unavailable"),
            sink.lastNoticeBody);
    assert(sink.countOf("busy") == 1 && sink.countOf("ready") == 1,
            "the refused command still closes its busy bracket");
    assert(!app.runInFlight, "the in-flight flag is restored");
    assert(!app.pipelineInvocationActive_ && !app.actorPipelineDisplayActive_,
            "no display or input guard survives the refusal");
    assert(sink.countOf("pipelineClear") == 0, "the shell opens no display turn of its own");
}
