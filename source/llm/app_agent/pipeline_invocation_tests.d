/// Invocation lifecycle tests with staged controls and owner-local backend fixtures.
module llm.app_agent.pipeline_invocation_tests;

version (unittest) {
    import core.thread : Thread;
    import std.algorithm : canFind, count, filter;
    import std.array : empty;
    import std.conv : to;
    import std.datetime : dur;
    import std.exception : assertThrown;
    import std.file : readText;
    import std.json : JSONValue;
    import std.string : splitLines;
    import std.typecons : Tuple;

    import llm.agent.protocol;
    import llm.app_agent.pipeline_invocation;
    import llm.app_agent.pipeline_resources : PipelineResources;
    import llm.config : LlmConfig, RagDatabaseConfig;
    import llm.metric.monitor : MetricMonitor;
    import llm.pipeline : PipelineResult;
    import llm.rag.access : DependentState, OwnedRagAccess, RagAccess,
        RagAccessFactory, ServiceLifetimeRegistry;
    import llm.rag.rag : RAG;
    import llm.test_util : TestArea, TestEmbedder, testArea;
    import llm.app_agent.ui : PipelineMessageSink;
    import llm.tui.view_receiver : PipelineLaneAcknowledgments;
    import llm.types : IRunDoneEmitter, IRunStartEmitter, IStreamCallback;
    import my.actor : ScopedActor, WeakAddress, scopedActor;
    import my.actor.channel : Channel;
    import my.filter : ReFilter;
    import my.path : Path;

    private final class DiscardingPipelineSink : PipelineMessageSink {
        override void pipelineStreamChatMessage(string, string, string, string,
                double, string, long, long, long) {
        }

        override void pipelineStreamDone(string) {
        }

        override void pipelineAgentStart(string, string) {
        }

        override void pipelineClear() {
        }

        override void pipelineToolCall(string, string, string, string, long) {
        }

        override void pipelineToolResult(string, string, int, string, long) {
        }
    }

    private final class LifecycleTrace {
        string[] events;
        alias events this;

        bool opEquals(const string[] other) const {
            return events == other;
        }
    }

    private final class CloseObservedRag : RAG {
        private LifecycleTrace trace;
        private bool destroyed;

        this(LifecycleTrace trace) {
            super(new TestEmbedder, RagDatabaseConfig("invocation".Path,
                    "invocation", inMemory: true), null);
            this.trace = trace;
        }

        override void destroy() {
            if (destroyed)
                return;
            destroyed = true;
            trace ~= "rag-close";
            super.destroy();
        }
    }

    private final class StagedControl : PipelineControlPort {
        private LlmConfig invocationConfig;
        private MetricMonitor mainMonitor;
        private LifecycleTrace trace;
        private PipelineLaneEnvelope[] envelopes;
        private PipelineMetricDelta delta;
        private EndPipelineDisplay endCommand;
        private PipelineLaneFence fenceCommand;
        private CommandResultKind initialCloseKind = CommandResultKind.accepted;
        private CommandResultKind finalCloseKind = CommandResultKind.succeeded;
        private string grantError;
        private string closeError;
        private bool wrongFence;

        this(LlmConfig invocationConfig, MetricMonitor mainMonitor, LifecycleTrace trace) {
            this.invocationConfig = invocationConfig;
            this.mainMonitor = mainMonitor;
            this.trace = trace;
        }

        override CommandResult begin(BeginPipelineDisplay command) {
            trace ~= "begin";
            return CommandResult(command.requestId, CommandResultKind.accepted);
        }

        override PipelineGrantOutcome awaitGrant(string displayId) {
            trace ~= "grant";
            if (grantError.length)
                return PipelineGrantOutcome(PipelineDisplayGrant.init, grantError);
            return PipelineGrantOutcome(PipelineDisplayGrant("invocation-agent",
                    4, displayId, 4096, invocationConfig, "invocation-model"));
        }

        override void lane(PipelineLaneEnvelope envelope) {
            trace ~= "lane";
            envelopes ~= envelope;
        }

        override PipelineMetricResult ingest(PipelineMetricDelta incoming) {
            trace ~= "ingest";
            delta = incoming;
            if (incoming.events.length) {
                const filename = invocationConfig.dataDir ~ (
                        "pipeline-" ~ incoming.displayId ~ ".jsonl");
                assert(filename.toString.readText.splitLines.filter!(line => line.length).count == 1);
            }
            mainMonitor.ingestRecentEvents(incoming.events);
            return PipelineMetricResult(incoming.deltaId, true);
        }

        override LaneFenceAck fence(PipelineLaneFence command) {
            trace ~= "fence";
            fenceCommand = command;
            if (wrongFence) {
                command.agentId = "different-agent";
                return LaneFenceAck(command.agentId, command.attachmentEpoch,
                        command.displayId, command.lastSequence, true);
            }
            return LaneFenceAck(command.agentId, command.attachmentEpoch,
                    command.displayId, command.lastSequence, true);
        }

        override CommandResult end(EndPipelineDisplay command) {
            trace ~= "end";
            endCommand = command;
            return CommandResult(command.requestId, initialCloseKind, closeError);
        }

        override CommandResult awaitClose(string requestId) {
            trace ~= "close";
            return CommandResult(requestId, finalCloseKind,
                    finalCloseKind == CommandResultKind.succeeded ? null : "close unconfirmed");
        }
    }

    private PipelineResult delegate(string query, LlmConfig llmConf, RagAccess rag,
            MetricMonitor monitor, bool delegate() interrupt, ReFilter toolFilter,
            IStreamCallback callback) graphProbe;

    private PipelineResult invokeGraphProbe(string query, LlmConfig llmConf, RagAccess rag,
            MetricMonitor monitor, bool delegate() interrupt, ReFilter toolFilter,
            IStreamCallback callback) {
        assert(graphProbe !is null);
        return graphProbe(query, llmConf, rag, monitor, interrupt, toolFilter, callback);
    }

    private struct InvocationFixture {
        TestArea area;
        LlmConfig config;
        MetricMonitor mainMonitor;
        LifecycleTrace trace;
        OwnedRagAccess opened;
        RAG unrelatedMainRag;
        bool failRagOpen;
        int stopCount;
        RagAccessFactory factory;
        ServiceLifetimeRegistry registry;
        StagedControl control;

        this(string name) {
            area = testArea(name);
            trace = new LifecycleTrace;
            config.dataDir = area;
            mainMonitor = new MetricMonitor(area ~ "main.jsonl");
            mainMonitor.record("main", "existing",
                    JSONValue(["before": JSONValue(1)]), "main", true, 1);
            unrelatedMainRag = new RAG(new TestEmbedder,
                    RagDatabaseConfig("main".Path, "main", inMemory: true), null);
            area.addRag(unrelatedMainRag);
            factory = new RagAccessFactory(() {
                if (failRagOpen)
                    return null;
                auto rag = new CloseObservedRag(trace);
                opened = new OwnedRagAccess(rag);
                return opened;
            });
            registry = new ServiceLifetimeRegistry(factory, null);
            control = new StagedControl(config, mainMonitor, trace);
        }

        PipelineInvocation invocation(string query = "invocation query") {
            return new StandardPipelineInvocationFactory(control, factory, registry).create(query,
                    &invokeGraphProbe, () { ++stopCount; });
        }

        void cleanup() {
            scope (exit)
                area.cleanup();
            assert(factory.outstandingOwners() == 0);
            assert(unrelatedMainRag.databases.length != 0);
        }
    }

    @("pipeline graph receives only local resources and settles metrics before fence and close")
    unittest {
        auto fixture = InvocationFixture("local_resources");
        scope (exit) {
            graphProbe = null;
            fixture.cleanup();
        }
        MetricMonitor localMonitor;
        auto mainFile = (fixture.area ~ "main.jsonl").toString;
        const mainLinesBefore = mainFile.readText.splitLines.filter!(line => line.length).count;
        auto fullResult = PipelineResult(null, "graph result", true, 11, [
            "planner"
        ], false);
        graphProbe = (query, config, rag, monitor, interrupt, filter, callback) {
            fixture.trace ~= "graph";
            assert(query == "invocation query");
            assert(config.dataDir == fixture.area);
            assert(rag is fixture.opened);
            assert(monitor !is fixture.mainMonitor);
            assert(callback !is null);
            localMonitor = monitor;
            callback.setId("graph-child");
            auto runStartEmitter = cast(IRunStartEmitter) callback;
            auto runDoneEmitter = cast(IRunDoneEmitter) callback;
            assert(runStartEmitter !is null && runDoneEmitter !is null);
            runStartEmitter.runStart("graph-child");
            runDoneEmitter.runDone();
            monitor.record("child", "read",
                    JSONValue(["input": JSONValue("value")]), "output", true, 2);
            return fullResult;
        };
        PipelineResult delivered;
        auto outcome = fixture.invocation.run(() => false, null, (result) {
            delivered = result;
        });
        assert(delivered.finalOutput == "graph result");
        assert(outcome.graphStarted && outcome.graphReturned && outcome.closed);
        assert(!outcome.wasInterrupted && outcome.error.length == 0);
        assert(outcome.result.finalOutput == "graph result");
        assert(fixture.control.envelopes.length == 3);
        assert(fixture.control.fenceCommand.lastSequence == 3);
        auto recent = fixture.mainMonitor.getRecentEvents(2);
        assert(recent.length == 2 && recent[0].toolName == "existing" && recent[1].toolName
                == "read");
        assert(mainFile.readText.splitLines.filter!(line => line.length).count == mainLinesBefore);
        assert(fixture.factory.openedOwners == 1 && fixture.factory.closedOwners == 1);
        auto records = fixture.registry.snapshot();
        assert(records.length == 1 && records[0].state == DependentState.stopped);
        assert(fixture.trace == [
            "begin", "grant", "lane", "graph", "lane", "lane", "ingest",
            "fence", "end", "close", "rag-close"
        ]);
        assert(fixture.stopCount == 0);
        localMonitor.record("child", "after-close", JSONValue.init, "ignored", true, 3);
        auto repeated = fixture.invocation.run(() => true);
        auto metricFile = fixture.area ~ ("pipeline-" ~ fixture.control.delta.displayId ~ ".jsonl");
        assert(metricFile.readText.splitLines.filter!(line => line.length).count == 1);
    }

    @("the pipeline graph filter excludes the msgbus tools: no pipeline agent has a bus client")
    unittest {
        auto fixture = InvocationFixture("msgbus_filter");
        scope (exit) {
            graphProbe = null;
            fixture.cleanup();
        }
        bool sawGraph;
        graphProbe = (query, config, rag, monitor, interrupt, filter, callback) {
            import std.algorithm : startsWith;
            import llm.tool_call : getFunctions;

            sawGraph = true;
            size_t msgbusTools;
            foreach (f; getFunctions()) {
                if (!f.name.startsWith("msgbus"))
                    continue;
                ++msgbusTools;
                assert(!filter.match(f.name), "the pipeline filter must exclude " ~ f.name);
            }
            assert(msgbusTools == 10,
                    "the registry holds the ten bus tools: " ~ msgbusTools.to!string);
            assert(filter.match("taskDone"), "the rest of the registry stays in the filter");
            return PipelineResult();
        };
        auto outcome = fixture.invocation.run(() => false);
        assert(sawGraph && outcome.graphStarted && outcome.graphReturned
                && outcome.error.length == 0, outcome.error);
    }

    @("ordinary failures and interrupt latches close in order without fabricating graph completion")
    unittest {
        void runCase(bool interrupted) {
            auto fixture = InvocationFixture(interrupted ? "interrupt" : "failure");
            scope (exit) {
                graphProbe = null;
                fixture.cleanup();
            }
            int polls;
            graphProbe = (query, config, rag, monitor, interrupt, filter, callback) {
                fixture.trace ~= "graph";
                assert(interrupt() == interrupted);
                assert(interrupt() == interrupted);
                if (!interrupted)
                    throw new Exception("graph failed");
                auto result = PipelineResult(finalOutput: "stopped", wasInterrupted: true);
                return result;
            };
            auto outcome = fixture.invocation.run(() {
                ++polls;
                return interrupted && polls == 1;
            });
            assert(outcome.graphStarted && outcome.graphReturned == interrupted
                    && outcome.wasInterrupted == interrupted && outcome.closed);
            assert(outcome.error.canFind("graph failed") == !interrupted);
            assert(polls == (interrupted ? 1 : 2));
            assert(fixture.control.endCommand.status == (interrupted
                    ? PipelineAssociationStatus.interrupted : PipelineAssociationStatus.failed));
            assert(fixture.control.fenceCommand.lastSequence == 1);
            assert(fixture.trace == [
                "begin", "grant", "lane", "graph", "ingest", "fence", "end",
                "close", "rag-close"
            ]);
            assert(fixture.factory.outstandingOwners == 0);
            auto records = fixture.registry.snapshot();
            assert(records.length == 1);
            assert(records[0].state == (interrupted ? DependentState.stopped
                    : DependentState.failed), records.to!string);
        }

        runCase(false);
        runCase(true);
    }

    @(
            "incomplete grants and final-close failures release resources without releasing the active display")
    unittest {
        auto failedGrant = InvocationFixture("failed_grant");
        failedGrant.control.grantError = "grant refused";
        scope (exit) {
            graphProbe = null;
            failedGrant.cleanup();
        }
        graphProbe = (query, config, rag, monitor, interrupt, filter, callback) {
            assert(false, "graph ran without its grant");
        };
        auto first = failedGrant.invocation.run(() => false);
        assert(!first.graphStarted && !first.graphReturned && first.closed);
        assert(first.error.canFind("grant refused"));
        assert(failedGrant.control.endCommand.status == PipelineAssociationStatus.failed);
        assert(failedGrant.factory.openedOwners == 0);
        assert(failedGrant.trace == ["begin", "grant", "fence", "end", "close"]);

        auto failedClose = InvocationFixture("failed_close");
        failedClose.control.finalCloseKind = CommandResultKind.timedOut;
        failedClose.control.wrongFence = true;
        scope (exit) {
            graphProbe = null;
            failedClose.cleanup();
        }
        int graphCalls;
        graphProbe = (query, config, rag, monitor, interrupt, filter, callback) {
            ++graphCalls;
            failedClose.trace ~= "graph";
            return PipelineResult(finalOutput: "returned", allSuccess: true);
        };
        auto invocation = failedClose.invocation;
        auto second = invocation.run(() => false);
        auto replay = invocation.run(() => true);
        assert(graphCalls == 1);
        assert(second.graphStarted && second.graphReturned && !second.closed);
        assert(replay == second);
        assert(second.error.canFind("fence acknowledgment"));
        assert(second.error.canFind("close unconfirmed"));
        assert(failedClose.factory.openedOwners == 1
                && failedClose.factory.closedOwners == 1
                && failedClose.factory.outstandingOwners == 0);
        assert(failedClose.trace == [
            "begin", "grant", "lane", "graph", "ingest", "fence", "end", "close",
            "rag-close"
        ], failedClose.trace.events.to!string);
    }

    @(
            "RAG-open unavailability preserves the not-started completion and closes the registered dependent")
    unittest {
        auto fixture = InvocationFixture("rag_open_failure");
        fixture.failRagOpen = true;
        scope (exit) {
            graphProbe = null;
            fixture.cleanup();
        }
        graphProbe = (query, config, rag, monitor, interrupt, filter, callback) {
            assert(false, "graph ran without a local RAG");
        };
        auto outcome = fixture.invocation.run(() => false);
        assert(!outcome.graphStarted && !outcome.graphReturned && !outcome.wasInterrupted && outcome.closed,
                [
                    outcome.graphStarted, outcome.graphReturned,
                    outcome.wasInterrupted, outcome.closed
        ].to!string ~ ": " ~ outcome.error);
        assert(outcome.error.canFind("Could not initialize the pipeline-local RAG"));
        assert(fixture.control.endCommand.status == PipelineAssociationStatus.completed);
        assert(fixture.trace == [
            "begin", "grant", "ingest", "fence", "end", "close"
        ]);
        assert(fixture.registry.snapshot()[0].state == DependentState.stopped);
    }

    private bool awaitControlMessage(T)(ref ScopedActor mailbox, out T value) {
        return mailbox.receiveTimeout(2.dur!"seconds", (T received) {
            value = received;
        });
    }

    @("a reconstructed invocation initializes fresh metrics instead of replaying its previous file")
    unittest {
        auto fixture = InvocationFixture("metric_restart_lifetime");
        scope (exit)
            fixture.cleanup();
        auto grant = PipelineDisplayGrant("restart-agent", 7, "pipeline-1",
                4096, fixture.config, "restart-model");
        auto invocationFile = fixture.config.dataDir ~ ("pipeline-" ~ grant.displayId ~ ".jsonl");
        foreach (incarnation; 0 .. 2) {
            auto factory = new RagAccessFactory(() {
                auto rag = new CloseObservedRag(fixture.trace);
                fixture.opened = new OwnedRagAccess(rag);
                return fixture.opened;
            });
            auto registry = new ServiceLifetimeRegistry(factory, null);
            auto resources = new PipelineResources(grant, factory, registry, () {
            }, new DiscardingPipelineSink());
            assert(resources.open());
            const toolName = incarnation == 0 ? "prior-incarnation" : "new-incarnation";
            resources.graphArguments.monitor.record("pipeline", toolName,
                    JSONValue(["incarnation": JSONValue(incarnation)]), toolName, true, 1);
            auto delta = resources.closeMetricDelta();
            assert(delta.length == 1 && delta[0].toolName == toolName);
            assert(resources.close(null) == null);
            assert(invocationFile.toString.readText.splitLines.filter!(line => line.length)
                    .count == 1);
        }
    }

    private string fenceState(PipelineLaneFence fence) {
        return [
            fence.agentId, fence.attachmentEpoch.to!string, fence.displayId,
            fence.lastSequence.to!string
        ].to!string;
    }

    private void acceptFenceBegin(ActorPipelineControlPort control,
            ref ScopedActor agent, string displayId) {
        CommandResult result;
        auto worker = new Thread({
            result = control.begin(BeginPipelineDisplay(displayId ~ "-begin", displayId, "query"));
        });
        worker.start;
        scope (exit)
            worker.join;
        BeginPipelineDisplay command;
        assert(awaitControlMessage(agent, command));
        assert(command.requestId == displayId ~ "-begin");
        control.pipelineCommandResult(CommandResult(command.requestId, CommandResultKind.accepted));
        worker.join;
        assert(result.kind == CommandResultKind.accepted, result.error);
    }

    private void succeedEnd(ActorPipelineControlPort control,
            ref ScopedActor agent, string requestId, string displayId, ulong lastSequence) {
        CommandResult result;
        auto worker = new Thread({
            result = control.end(EndPipelineDisplay(requestId, displayId,
                PipelineAssociationStatus.completed, lastSequence));
        });
        worker.start;
        scope (exit)
            worker.join;
        EndPipelineDisplay command;
        assert(awaitControlMessage(agent, command));
        assert(command.requestId == requestId);
        control.pipelineCommandResult(CommandResult(requestId, CommandResultKind.succeeded));
        worker.join;
        assert(result.kind == CommandResultKind.succeeded, result.error);
        assert(control.awaitClose(requestId).kind == CommandResultKind.succeeded);
    }

    private ActorPipelineControlPort associatedFenceControl(ref ScopedActor agent,
            ref ScopedActor tui, string displayId) {
        auto control = new ActorPipelineControlPort(agent.address, tui.address, () {
        }, 2.dur!"seconds");
        acceptFenceBegin(control, agent, displayId);
        control.pipelineGrant(PipelineDisplayGrant("fence-agent", 11,
                displayId, 4096, LlmConfig.init, "fence-model"));
        return control;
    }

    @("actor fence waits through uncorrelated replies and settles only a fully matching ack")
    unittest {
        auto agent = scopedActor;
        auto tui = scopedActor;
        auto control = associatedFenceControl(agent, tui, "display-fence");
        const fence = PipelineLaneFence("fence-agent", 11, "display-fence", 9);
        LaneFenceAck outcome;
        auto worker = new Thread({ outcome = control.fence(fence); });
        worker.start;
        scope (exit)
            worker.join;
        Tuple!(PipelineLaneFence, WeakAddress) offered;
        assert(awaitControlMessage(tui, offered));
        assert(offered[0] == fence && offered[1] == agent.address);
        control.pipelineFenceAck(LaneFenceAck("other-agent", 12,
                fence.displayId, fence.lastSequence + 1, true));
        assert(awaitControlMessage(tui, offered));
        assert(offered[0] == fence, fenceState(offered[0]) ~ " != " ~ fenceState(fence));
        auto matching = LaneFenceAck(fence.agentId, fence.attachmentEpoch,
                fence.displayId, fence.lastSequence, true);
        control.pipelineFenceAck(matching);
        worker.join;
        assert(outcome == matching);
        control.pipelineFenceAck(matching);
        succeedEnd(control, agent, "close-fence", fence.displayId, fence.lastSequence);
        acceptFenceBegin(control, agent, "display-next");
        control.pipelineFenceAck(matching);
        const nextFence = PipelineLaneFence("other-agent", 19, "display-next", 0);
        auto nextWorker = new Thread({ outcome = control.fence(nextFence); });
        nextWorker.start;
        scope (exit)
            nextWorker.join;
        foreach (attempt; 1 .. RequiredAckAttempts + 1) {
            assert(awaitControlMessage(tui, offered));
            assert(offered[0] == nextFence);
            control.pipelineFenceAck(LaneFenceAck(nextFence.agentId, nextFence.attachmentEpoch, nextFence.displayId,
                    nextFence.lastSequence, false, "view declined fence " ~ attempt.to!string));
        }
        nextWorker.join;
        assert(!outcome.accepted);
        assert(outcome.error == "view declined fence " ~ RequiredAckAttempts.to!string);
    }

    @("correlated negative fence replies retry until a matching third attempt succeeds")
    unittest {
        auto agent = scopedActor;
        auto tui = scopedActor;
        auto control = associatedFenceControl(agent, tui, "display-negative-retry");
        const fence = PipelineLaneFence("fence-agent", 11, "display-negative-retry", 6);
        LaneFenceAck outcome;
        auto worker = new Thread({ outcome = control.fence(fence); });
        worker.start;
        scope (exit)
            worker.join;
        Tuple!(PipelineLaneFence, WeakAddress) offered;
        foreach (attempt; 1 .. RequiredAckAttempts + 1) {
            assert(awaitControlMessage(tui, offered));
            assert(offered[0] == fence && offered[1] == agent.address);
            const accepted = attempt == RequiredAckAttempts;
            control.pipelineFenceAck(LaneFenceAck(fence.agentId, fence.attachmentEpoch, fence.displayId,
                    fence.lastSequence, accepted, accepted ? null : "transient fence rejection"));
        }
        worker.join;
        assert(outcome.accepted && outcome.error.length == 0);
        assert(outcome.agentId == fence.agentId && outcome.attachmentEpoch == fence.attachmentEpoch
                && outcome.displayId == fence.displayId && outcome.lastSequence
                == fence.lastSequence);
        succeedEnd(control, agent, "close-negative-retry", fence.displayId, fence.lastSequence);
    }

    @("actor fence uses three bounded attempts without duplicate or stale-timeout settlement")
    unittest {
        auto agent = scopedActor;
        auto tui = scopedActor;
        auto control = associatedFenceControl(agent, tui, "display-retry");
        const fence = PipelineLaneFence("fence-agent", 11, "display-retry", 4);
        LaneFenceAck outcome;
        auto worker = new Thread({ outcome = control.fence(fence); });
        worker.start;
        Tuple!(PipelineLaneFence, WeakAddress) offered;
        foreach (attempt; 1 .. RequiredAckAttempts + 1) {
            assert(awaitControlMessage(tui, offered));
            assert(offered[0] == fence && offered[1] == agent.address);
        }
        auto matching = LaneFenceAck(fence.agentId, fence.attachmentEpoch,
                fence.displayId, fence.lastSequence, true);
        control.pipelineFenceAck(matching);
        worker.join;
        assert(outcome == matching);
        control.pipelineFenceAck(matching);
        succeedEnd(control, agent, "close-retry", fence.displayId, fence.lastSequence);
        acceptFenceBegin(control, agent, "display-no-grant-needed-here");
        control.pipelineFenceAck(matching);

        const exhaustedFence = PipelineLaneFence("fence-agent", 11,
                "display-no-grant-needed-here", 4);
        auto exhaustedWorker = new Thread({
            outcome = control.fence(exhaustedFence);
        });
        exhaustedWorker.start;
        scope (exit) {
            worker.join;
            exhaustedWorker.join;
        }
        foreach (attempt; 1 .. RequiredAckAttempts + 1) {
            assert(awaitControlMessage(tui, offered));
            assert(offered[0] == exhaustedFence && offered[1] == agent.address);
        }
        exhaustedWorker.join;
        assert(!outcome.accepted && outcome.error.canFind("timed out"));
        assert(outcome.agentId == exhaustedFence.agentId && outcome.attachmentEpoch == exhaustedFence.attachmentEpoch
                && outcome.displayId == exhaustedFence.displayId
                && outcome.lastSequence == exhaustedFence.lastSequence);
        control.pipelineFenceAck(matching);
        control.pipelineFenceAck(LaneFenceAck(matching.agentId,
                matching.attachmentEpoch, "display-next", matching.lastSequence + 1, true));
    }

    @(
            "actor control preserves terminal begin before late acceptance and waits separately for a grant")
    unittest {
        auto agent = scopedActor;
        auto tui = scopedActor;
        auto control = new ActorPipelineControlPort(agent.address, tui.address, () {
        }, 2.dur!"seconds");
        CommandResult beginResult;
        Exception workerError;
        auto worker = new Thread({
            try
                beginResult = control.begin(BeginPipelineDisplay("begin-1", "display-1", "query"));
            catch (Exception e)
                workerError = e;
        });
        worker.start;
        scope (exit)
            worker.join;
        BeginPipelineDisplay command;
        assert(awaitControlMessage(agent, command));
        assert(command.requestId == "begin-1");
        control.pipelineCommandResult(CommandResult("begin-1",
                CommandResultKind.failed, "start failed after receipt"));
        control.pipelineCommandResult(CommandResult("begin-1", CommandResultKind.accepted));
        worker.join;
        assert(workerError is null);
        assert(beginResult.kind == CommandResultKind.failed);
        assert(beginResult.error == "start failed after receipt");

        PipelineGrantOutcome granted;
        auto second = new Thread({
            beginResult = control.begin(BeginPipelineDisplay("begin-2", "display-2", "query"));
            granted = control.awaitGrant("display-2");
        });
        second.start;
        scope (exit)
            second.join;
        assert(awaitControlMessage(agent, command));
        assert(command.requestId == "begin-2");
        control.pipelineCommandResult(CommandResult("begin-2", CommandResultKind.accepted));
        control.pipelineGrant(PipelineDisplayGrant("agent", 1, "other-display",
                100, LlmConfig.init, "other"));
        control.pipelineGrant(PipelineDisplayGrant("agent", 2, "display-2",
                200, LlmConfig.init, "current"));
        second.join;
        assert(beginResult.kind == CommandResultKind.accepted);
        assert(granted.error.length == 0);
        assert(granted.grant.displayId == "display-2" && granted.grant.attachmentEpoch == 2);
        assert(granted.grant.modelDisplay == "current");
    }

    @(
            "accepted actor begin failure before grant preserves its result and releases the control port")
    unittest {
        auto fixture = InvocationFixture("failed_start_settles");
        scope (exit) {
            graphProbe = null;
            fixture.cleanup();
        }
        auto agent = scopedActor;
        auto tui = scopedActor;
        auto control = new ActorPipelineControlPort(agent.address, tui.address, () {
            ++fixture.stopCount;
        }, 2.dur!"seconds");
        bool graphStarted;
        graphProbe = (query, config, rag, monitor, interrupt, filter, callback) {
            graphStarted = true;
            return PipelineResult(finalOutput: "must not run", allSuccess: true);
        };
        auto invocation = new StandardPipelineInvocationFactory(control,
                fixture.factory, fixture.registry).create("failed start", &invokeGraphProbe, () {
            ++fixture.stopCount;
        });
        PipelineInvocationResult outcome;
        Exception workerError;
        auto worker = new Thread({
            try
                outcome = invocation.run(() => false);
            catch (Exception e)
                workerError = e;
        });
        worker.start;
        scope (exit)
            worker.join;
        BeginPipelineDisplay command;
        assert(awaitControlMessage(agent, command));
        control.pipelineCommandResult(CommandResult(command.requestId, CommandResultKind.accepted));
        control.pipelineCommandResult(CommandResult(command.requestId,
                CommandResultKind.failed, "accepted start failed"));
        worker.join;
        assert(workerError is null, workerError is null ? null : workerError.msg);
        assert(outcome.error == "accepted start failed");
        assert(!outcome.graphStarted && !outcome.graphReturned && outcome.closed);
        assert(!graphStarted && fixture.factory.openedOwners == 0);
        bool unexpectedClose;
        assert(!agent.receiveTimeout(10.dur!"msecs", (EndPipelineDisplay received) {
                unexpectedClose = true;
            }));
        assert(!unexpectedClose);
        bool unexpectedMetric;
        assert(!agent.receiveTimeout(10.dur!"msecs", (PipelineMetricDelta received) {
                unexpectedMetric = true;
            }));
        assert(!unexpectedMetric);
        bool unexpectedFence;
        assert(!tui.receiveTimeout(10.dur!"msecs",
                (Tuple!(PipelineLaneFence, WeakAddress) received) {
                unexpectedFence = true;
            }));
        assert(!unexpectedFence);

        acceptFenceBegin(control, agent, "display-after-failed-start");
        control.pipelineGrant(PipelineDisplayGrant("next-agent", 3,
                "display-after-failed-start", 4096, LlmConfig.init, "next-model"));
        auto granted = control.awaitGrant("display-after-failed-start");
        assert(!granted.alreadySettled && granted.error.length == 0);
        assert(granted.grant.agentId == "next-agent" && granted.grant.attachmentEpoch == 3);
    }

    private PipelineResult transportGraph(string query, LlmConfig llmConf, RagAccess rag,
            MetricMonitor monitor, bool delegate() interrupt, ReFilter toolFilter,
            IStreamCallback callback) {
        assert(rag !is null && monitor !is null && callback !is null);
        return PipelineResult(finalOutput: "transport result", allSuccess: true);
    }

    @("actor invocation correlates lane, fence, metric and final close stages")
    unittest {
        auto fixture = InvocationFixture("transport_invocation");
        scope (exit)
            fixture.cleanup();
        auto agent = scopedActor;
        auto tui = scopedActor;
        auto control = new ActorPipelineControlPort(agent.address, tui.address, () {
            ++fixture.stopCount;
        }, 2.dur!"seconds");
        auto invocation = new StandardPipelineInvocationFactory(control,
                fixture.factory, fixture.registry).create("transport query", &transportGraph, () {
            ++fixture.stopCount;
        });
        PipelineInvocationResult outcome;
        auto worker = new Thread({ outcome = invocation.run(() => false); });
        worker.start;
        scope (exit)
            worker.join;

        BeginPipelineDisplay begin;
        assert(awaitControlMessage(agent, begin));
        control.pipelineCommandResult(CommandResult(begin.requestId, CommandResultKind.accepted));
        control.pipelineGrant(PipelineDisplayGrant("transport-agent", 8,
                begin.displayId, 4096, fixture.config, "transport-model"));
        PipelineLaneEnvelope clear;
        assert(awaitControlMessage(tui, clear));
        assert(clear.displayId == begin.displayId && clear.sequence == 1);
        PipelineMetricDelta metric;
        assert(awaitControlMessage(agent, metric));
        assert(metric.displayId == begin.displayId && metric.events.length == 0);
        control.pipelineMetricResult(PipelineMetricResult(metric.deltaId, true));

        Tuple!(PipelineLaneFence, WeakAddress) fenceRequest;
        assert(awaitControlMessage(tui, fenceRequest));
        const fence = fenceRequest[0];
        assert(fence.agentId == "transport-agent" && fence.attachmentEpoch == 8
                && fence.displayId == begin.displayId && fence.lastSequence == 1);
        auto ack = LaneFenceAck(fence.agentId, fence.attachmentEpoch,
                fence.displayId, fence.lastSequence, true);
        Channel!PipelineLaneAcknowledgments(fenceRequest[1], null).laneFenceAck(ack);
        LaneFenceAck receivedAck;
        assert(awaitControlMessage(agent, receivedAck));
        assert(receivedAck == ack);
        control.pipelineFenceAck(receivedAck);
        EndPipelineDisplay end;
        assert(awaitControlMessage(agent, end));
        assert(end.displayId == begin.displayId && end.status == PipelineAssociationStatus
                .completed);
        control.pipelineCommandResult(CommandResult(end.requestId, CommandResultKind.succeeded));
        control.pipelineCommandResult(CommandResult(end.requestId, CommandResultKind.accepted));
        worker.join;
        assert(outcome.graphStarted && outcome.graphReturned && outcome.closed);
        assert(outcome.result.finalOutput == "transport result" && outcome.error.length == 0);
        assert(fixture.trace == ["rag-close"]);
        assert(fixture.factory.outstandingOwners == 0);
        assert(fixture.stopCount == 0);
    }

    @("actor control retains immediate end success and releases the display for another begin")
    unittest {
        auto agent = scopedActor;
        auto tui = scopedActor;
        auto control = new ActorPipelineControlPort(agent.address, tui.address, () {
        }, 2.dur!"seconds");
        auto first = new Thread({
            control.begin(BeginPipelineDisplay("begin-1", "display-1", "query"));
        });
        first.start;
        scope (exit)
            first.join;
        BeginPipelineDisplay begin;
        assert(awaitControlMessage(agent, begin));
        control.pipelineCommandResult(CommandResult("begin-1", CommandResultKind.accepted));
        first.join;

        CommandResult endResult;
        CommandResult closeResult;
        auto closing = new Thread({
            endResult = control.end(EndPipelineDisplay("end-1", "display-1",
                PipelineAssociationStatus.completed, 0));
            closeResult = control.awaitClose("end-1");
        });
        closing.start;
        scope (exit)
            closing.join;
        EndPipelineDisplay end;
        assert(awaitControlMessage(agent, end));
        control.pipelineCommandResult(CommandResult("end-1", CommandResultKind.succeeded));
        control.pipelineCommandResult(CommandResult("end-1", CommandResultKind.accepted));
        closing.join;
        assert(endResult.kind == CommandResultKind.succeeded);
        assert(closeResult.kind == CommandResultKind.succeeded);

        CommandResult secondBegin;
        auto next = new Thread({
            secondBegin = control.begin(BeginPipelineDisplay("begin-2", "display-2", "query"));
        });
        next.start;
        scope (exit)
            next.join;
        assert(awaitControlMessage(agent, begin));
        assert(begin.requestId == "begin-2" && begin.displayId == "display-2");
        control.pipelineCommandResult(CommandResult("begin-2", CommandResultKind.accepted));
        next.join;
        assert(secondBegin.kind == CommandResultKind.accepted);
    }

    @("actor control timeout and owner death reject pending and subsequent work")
    unittest {
        auto agent = scopedActor;
        auto tui = scopedActor;
        int stopCount;
        auto timeoutControl = new ActorPipelineControlPort(agent.address, tui.address, () {
            ++stopCount;
        }, 10.dur!"msecs");
        auto timeout = timeoutControl.begin(BeginPipelineDisplay("timeout",
                "display-timeout", "query"));
        assert(timeout.kind == CommandResultKind.timedOut);
        assert(stopCount == 0);
        BeginPipelineDisplay abandoned;
        assert(awaitControlMessage(agent, abandoned));
        assert(abandoned.requestId == "timeout");

        auto control = new ActorPipelineControlPort(agent.address, tui.address, () {
            ++stopCount;
        }, 2.dur!"seconds");
        CommandResult initialResult;
        auto initial = new Thread({
            initialResult = control.begin(BeginPipelineDisplay("begin-death",
                "display-death", "query"));
        });
        initial.start;
        scope (exit)
            initial.join;
        BeginPipelineDisplay begin;
        assert(awaitControlMessage(agent, begin));
        assert(begin.requestId == "begin-death");
        control.pipelineCommandResult(CommandResult("begin-death", CommandResultKind.accepted));
        initial.join;
        assert(initialResult.kind == CommandResultKind.accepted, initialResult.error);

        PipelineGrantOutcome outcome;
        auto waiting = new Thread({
            outcome = control.awaitGrant("display-death");
        });
        waiting.start;
        scope (exit)
            waiting.join;
        control.pipelineAgentDied("agent exited");
        waiting.join;
        assert(outcome.error.canFind("agent exited"));
        assert(stopCount == 1, stopCount.to!string);
        control.pipelineGrant(PipelineDisplayGrant("agent", 1, "display-death",
                100, LlmConfig.init, "not-replayed"));
        assertThrown!Exception(control.lane(PipelineLaneEnvelope("agent", 1, "display-death", 1)));
        auto metric = control.ingest(PipelineMetricDelta("agent", 1, "display-death", "late"));
        assert(!metric.accepted);
        assert(control.end(EndPipelineDisplay("end-death", "display-death",
                PipelineAssociationStatus.failed, 0)).kind == CommandResultKind.failed);
    }
}
