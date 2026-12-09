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
    });
    // Publish the graph result only after the display bracket has closed. The
    // close restores the parked main projection with a full replacement, which
    // erases every block (this notice included) emitted while the bracket was
    // open; the ready/handshake ordering puts this notice after that restore so
    // the user keeps the pipeline output.
    if (outcome.graphReturned) {
        if (coder && outcome.result.wasInterrupted)
            app.sendChatMessage("assistant: Pipeline interrupted by user.");
        else
            app.sendChatMessage(coder
                    ? "assistant: " ~ prettyPrint(outcome.result) : prettyPrint(outcome.result));
    }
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

version (unittest) {
    import std.algorithm.searching : canFind, startsWith;

    import llm.agent.protocol : BeginPipelineDisplay, CommandResult,
        CommandResultKind, EndPipelineDisplay, LaneFenceAck,
        PipelineDisplayGrant, PipelineLaneEnvelope, PipelineLaneFence,
        PipelineMetricDelta, PipelineMetricResult;
    import llm.app_agent.pipeline_invocation : PipelineGraph,
        PipelineInvocation, PipelineInvocationFactory;
    import llm.app_agent.ui : TuiRecordingSink, UiMessenger;
    import llm.config : LlmConfig, RagDatabaseConfig;
    import llm.metric.monitor : MetricMonitor;
    import llm.pipeline : PipelineResult;
    import llm.rag.access : OwnedRagAccess, RagAccess, RagAccessFactory, ServiceLifetimeRegistry;
    import llm.rag.rag : RAG;
    import llm.test_util : TestArea, TestEmbedder, testArea;
    import llm.types : IStreamCallback;
    import llm.ui.types : UiBlockData;
    import my.filter : ReFilter;
    import my.path : Path;

    /// Shared append-only event log; both the control port and the sink push
    /// into the same object so their relative order is observable.
    private final class SharedTrace {
        string[] entries;
    }

    /// Records the control handshake so the test can pin the result notice
    /// after the display close, not inside the bracket.
    private final class OrderedPipelineControl : PipelineControlPort {
        SharedTrace trace;
        LlmConfig invocationConfig;

        override CommandResult begin(BeginPipelineDisplay command) {
            trace.entries ~= "begin";
            return CommandResult(command.requestId.idup, CommandResultKind.accepted);
        }

        override PipelineGrantOutcome awaitGrant(string displayId) {
            trace.entries ~= "grant";
            return PipelineGrantOutcome(PipelineDisplayGrant("pipeline-agent",
                    1, displayId.idup, 4096, invocationConfig, "pipeline-model"));
        }

        override void lane(PipelineLaneEnvelope envelope) {
        }

        override PipelineMetricResult ingest(PipelineMetricDelta delta) {
            return PipelineMetricResult(delta.deltaId.idup, true);
        }

        override LaneFenceAck fence(PipelineLaneFence fence) {
            trace.entries ~= "fence";
            return LaneFenceAck(fence.agentId.idup, fence.attachmentEpoch,
                    fence.displayId.idup, fence.lastSequence, true);
        }

        override CommandResult end(EndPipelineDisplay command) {
            trace.entries ~= "end";
            return CommandResult(command.requestId.idup, CommandResultKind.accepted);
        }

        override CommandResult awaitClose(string requestId) {
            trace.entries ~= "close";
            return CommandResult(requestId.idup, CommandResultKind.succeeded);
        }
    }

    /// Hands the shell a real invocation with a scripted graph and the
    /// recording control above.
    private final class OrderedPipelineInvocationFactory : PipelineInvocationFactory {
        private PipelineControlPort control;
        private RagAccessFactory ragFactory;
        private ServiceLifetimeRegistry dependents;
        private PipelineGraph graph;

        this(PipelineControlPort control, RagAccessFactory ragFactory,
                ServiceLifetimeRegistry dependents, PipelineGraph graph) {
            this.control = control;
            this.ragFactory = ragFactory;
            this.dependents = dependents;
            this.graph = graph;
        }

        override PipelineInvocation create(string query, PipelineGraph, void delegate() stop) {
            return new PipelineInvocation(control, ragFactory, dependents, query, graph, stop);
        }
    }

    private PipelineResult scriptedPipelineGraph(string, LlmConfig, RagAccess,
            MetricMonitor, bool delegate(), ReFilter, IStreamCallback) {
        return PipelineResult(finalOutput: "scripted output", allSuccess: true, totalDurationMs: 1);
    }

    /// TuiRecordingSink plus the control trace, so block publication order is
    /// comparable with the close handshake.
    private final class TraceRecordingSink : TuiRecordingSink {
        private SharedTrace trace;

        this(SharedTrace trace) {
            this.trace = trace;
        }

        override void blockUpsert(UiBlockData block) {
            trace.entries ~= "block:" ~ block.body;
            super.blockUpsert(block);
        }
    }
}

@("the pipeline result notice is published after the display bracket closes")
unittest {
    import llm.app_config : UserConfig;

    auto area = testArea("pipeline_result_after_close");
    scope (exit)
        area.cleanup();

    auto trace = new SharedTrace;
    auto control = new OrderedPipelineControl;
    control.trace = trace;
    control.invocationConfig = LlmConfig.init;
    control.invocationConfig.dataDir = area;

    RAG rag;
    auto ragFactory = new RagAccessFactory(() {
        rag = new RAG(new TestEmbedder, RagDatabaseConfig("invocation".Path,
            "invocation", inMemory: true), null);
        area.addRag(rag);
        return new OwnedRagAccess(rag);
    });
    auto dependents = new ServiceLifetimeRegistry(ragFactory, null);

    auto app = AgentApp(UserConfig.AgentChatConfig.init);
    auto sink = new TraceRecordingSink(trace);
    app.uiMsg = new UiMessenger(sink);
    app.pipelineInvocations_ = new OrderedPipelineInvocationFactory(control,
            ragFactory, dependents, &scriptedPipelineGraph);

    assert(app.slashCommands_.execute(app, "/code write the fix") == AgentStatus.active);

    size_t closeIndex = size_t.max;
    size_t resultIndex = size_t.max;
    foreach (index, entry; trace.entries) {
        if (entry == "close")
            closeIndex = index;
        if (entry.canFind("# Pipeline Result"))
            resultIndex = index;
    }
    assert(closeIndex != size_t.max, "the display close handshake must run");
    assert(resultIndex != size_t.max, "the pipeline result must reach the UI");
    assert(resultIndex > closeIndex, "the result notice must be published after the bracket close");
    assert(trace.entries[resultIndex].startsWith("block:assistant: "), trace.entries[resultIndex]);
    assert(!app.pipelineInvocationActive_ && !app.actorPipelineDisplayActive_,
            "the input guard is released after the result notice");
}
