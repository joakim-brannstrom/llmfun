/// Characterization fixtures for the synchronous run loop, actor lifecycle, and projection costs.
module llm.app_agent.actor_baseline_tests;

version (unittest) {
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;
    import std.algorithm : sort;
    import std.conv : text;
    import std.datetime : dur;
    import std.datetime.stopwatch : AutoStart, StopWatch;
    import std.format : format;
    import std.json : JSONOptions, JSONValue;
    import std.stdio : writeln;

    import llm.agent;
    import llm.chat;
    import llm.config;
    import llm.tui;
    import llm.ui.typed : ToolFlags, buildTypedTurns;
    import my.actor;
    import my.actor.system_msg : ExitMsg;
    import my.path : Path;

    private final class CannedBaselineAgent : Agent {
        ProcessResult[] canned;
        size_t served;
        void delegate() nothrow onProcess;

        this(string name, LlmConfig conf) {
            super(name, conf, null, null);
        }

        override ProcessResult process(bool delegate() interrupt) @trusted nothrow {
            if (onProcess !is null)
                onProcess();
            assert(served < canned.length, "the baseline driver requested an unconfigured result");
            return canned[served++];
        }
    }

    private immutable BaselinePromptDir = "llmfun/config/prompt";

    private LlmConfig baselineAgentConfig(string promptDir) {
        LlmConfig conf;
        conf.disableSkills = true;
        conf.promptDir = [promptDir.Path];
        conf.workArea = promptDir.Path;
        CodeModelConfig code;
        code.modelName = "baseline-code-model";
        code.contextSize = 8192;
        conf.codeModels ~= code;
        SummaryModelConfig summary;
        summary.modelName = "baseline-summary-model";
        summary.contextSize = 8192;
        summary.contextChunkSize = 8192;
        conf.summaryModel = summary;
        return conf;
    }

    private CannedBaselineAgent makeCannedBaselineAgent(ProcessResult[] canned) {
        auto agent = new CannedBaselineAgent("baseline", baselineAgentConfig(BaselinePromptDir));
        agent.canned = canned;
        return agent;
    }

    @("the synchronous driver observes a result before its interrupt decision")
    @system unittest {
        string[] trace;
        auto agent = makeCannedBaselineAgent([
            ProcessResult(status: ProcessResult.Status.needCompression)
        ]);
        agent.toolContext.agentRequestCompression("sentinel");
        agent.onProcess = { trace ~= "process"; };
        auto result = agent.runToCompletion((stepResult) {
            trace ~= "step:" ~ stepResult.status.text;
        }, interrupt: () { trace ~= "interrupt"; return true; });
        assert(result.status == ProcessResult.Status.needCompression);
        assert(trace == ["process", "step:needCompression", "interrupt"]);
        assert(agent.served == 1);
        assert(agent.toolContext.agentCompressionRequest);
        assert(agent.toolContext.agentCompressionMessageToSelf == "sentinel");
    }

    @("the repeated non-ok status guard trips only above three matching advances")
    @system unittest {
        ProcessResult[] canned;
        canned.length = 8;
        foreach (ref result; canned)
            result.status = ProcessResult.Status.retryLater;
        auto agent = makeCannedBaselineAgent(canned);
        size_t observed;
        auto result = agent.runToCompletion((stepResult) {
            assert(stepResult.status == ProcessResult.Status.retryLater);
            observed++;
        });
        assert(observed == 4);
        assert(agent.served == 4);
        assert(result.status == ProcessResult.Status.agentStuckInLoop);
    }

    private enum TeardownCall {
        wait,
        shutdown
    }

    private final class ActorProbeGate {
        private Mutex mutex;
        private Condition changed;
        private Thread constructorThread;
        private Thread spawnThread;
        private bool exitEntered;
        private bool exitReleased;
        private bool teardownReturned;

        this() {
            mutex = new Mutex;
            changed = new Condition(mutex);
        }

        void recordConstructor() {
            synchronized (mutex) {
                constructorThread = Thread.getThis;
                changed.notifyAll;
            }
        }

        void recordSpawn() {
            synchronized (mutex) {
                spawnThread = Thread.getThis;
                changed.notifyAll;
            }
        }

        bool awaitSpawn() {
            synchronized (mutex) {
                while (spawnThread is null) {
                    if (!changed.wait(5.dur!"seconds"))
                        return spawnThread !is null;
                }
                return true;
            }
        }

        bool constructorRanOn(Thread expected) {
            synchronized (mutex)
                return constructorThread is expected;
        }

        bool spawnRanOffConstructorThread() {
            synchronized (mutex)
                return spawnThread !is null && spawnThread !is constructorThread;
        }

        void holdExitUntilReleased() {
            synchronized (mutex) {
                exitEntered = true;
                changed.notifyAll;
                while (!exitReleased)
                    changed.wait;
            }
        }

        bool awaitExit() {
            synchronized (mutex) {
                while (!exitEntered) {
                    if (!changed.wait(5.dur!"seconds"))
                        return exitEntered;
                }
                return true;
            }
        }

        bool hasReturned() {
            synchronized (mutex)
                return teardownReturned;
        }

        void markReturned() {
            synchronized (mutex) {
                teardownReturned = true;
                changed.notifyAll;
            }
        }

        void releaseExit() {
            synchronized (mutex) {
                exitReleased = true;
                changed.notifyAll;
            }
        }
    }

    private final class PlacementProbeActor {
        private ActorProbeGate gate;

        this(ActorProbeGate gate) {
            this.gate = gate;
            gate.recordConstructor;
        }

        void onSpawn(ActorRef self) {
            gate.recordSpawn;
        }

        void ping() {
        }
    }

    private final class TeardownProbeActor {
        private ActorProbeGate gate;

        this(ActorProbeGate gate) {
            this.gate = gate;
        }

        void onSpawn(ActorRef self) {
            gate.recordSpawn;
        }

        void onExit(ExitMsg msg) {
            gate.holdExitUntilReleased;
        }

        void ping() {
        }
    }

    @("real actor construction stays on the caller while onSpawn uses an execution thread")
    @system unittest {
        auto sys = makeSystem();
        scope (exit)
            sys.shutdown;
        auto gate = new ActorProbeGate;
        auto expectedConstructorThread = Thread.getThis;
        auto address = sys.spawn!PlacementProbeActor(gate);
        assert(!address.empty);
        assert(gate.constructorRanOn(expectedConstructorThread));
        assert(gate.awaitSpawn, "the actor did not reach onSpawn");
        assert(gate.spawnRanOffConstructorThread);
    }

    private void runTeardownProbe(TeardownCall call) {
        auto sys = makeSystem();
        auto gate = new ActorProbeGate;
        auto address = sys.spawn!TeardownProbeActor(gate);
        assert(!address.empty);
        assert(gate.awaitSpawn, "the teardown actor did not reach onSpawn");

        auto sysPtr = () @trusted { return &sys; }();
        auto teardownThread = new Thread(() @trusted {
            if (call == TeardownCall.wait)
                sysPtr.wait;
            else
                sysPtr.shutdown;
            gate.markReturned;
        });
        teardownThread.start;
        const exitObserved = gate.awaitExit;
        const returnedBeforeRelease = gate.hasReturned;
        gate.releaseExit;
        teardownThread.join;

        assert(exitObserved, "scheduler teardown did not deliver the actor exit path");
        assert(!returnedBeforeRelease,
                "the system call returned while the controlled actor exit was still blocked");
        assert(gate.hasReturned);
        sys.shutdown;
    }

    @("System.wait initiates scheduler teardown instead of supplying an application drain phase")
    @system unittest {
        runTeardownProbe(TeardownCall.wait);
    }

    @("System.shutdown initiates the same controlled scheduler teardown path")
    @system unittest {
        runTeardownProbe(TeardownCall.shutdown);
    }

    private struct SnapshotProfile {
        string name;
        size_t turns;
        size_t toolStepsPerTurn;
        size_t contentBytes;
        size_t thinkingBytes;
        size_t argumentBytes;
        size_t resultBytes;
    }

    private struct StageSummary {
        long p50Nanos;
        long p95Nanos;
        long maxNanos;
    }

    private struct SnapshotBenchmarkReport {
        string profile;
        size_t warmupIterations;
        size_t measuredIterations;
        size_t turns;
        size_t blocks;
        size_t projectedUtf8Bytes;
        size_t serializedBytesPerIteration;
        size_t copyAllocationsPerIteration;
        size_t copiedBytesPerIteration;
        size_t handoffAllocationsPerIteration;
        StageSummary build;
        StageSummary serialization;
        StageSummary copy;
        StageSummary handoff;
        StageSummary buildPlusHandoff;
    }

    private alias NanoClock = long delegate();

    private final class SnapshotHandoffFixture {
        private ubyte[] receiver;

        void transfer(ref ubyte[] sender) {
            receiver = sender;
            sender = null;
        }

        const(ubyte)[] received() const {
            return receiver;
        }
    }

    private string asciiPayload(char value, size_t length) {
        auto mutable = new char[length];
        mutable[] = value;
        return cast(immutable(char)[]) mutable;
    }

    private JSONValue serializeBaselineSnapshot(const(UiTurnData)[] turns,
            const(UiBlockData)[] blocks) {
        JSONValue[] encodedTurns;
        encodedTurns.reserve(turns.length);
        foreach (turn; turns) {
            auto value = JSONValue.emptyObject;
            value["id"] = JSONValue(turn.id);
            value["state"] = JSONValue(turn.state);
            value["messageCount"] = JSONValue(turn.messageCount);
            encodedTurns ~= value;
        }

        JSONValue[] encodedBlocks;
        encodedBlocks.reserve(blocks.length);
        foreach (block; blocks) {
            auto value = JSONValue.emptyObject;
            value["turnId"] = JSONValue(block.turnId);
            value["id"] = JSONValue(block.id);
            value["batchId"] = JSONValue(block.batchId);
            value["title"] = JSONValue(block.title);
            value["meta"] = JSONValue(block.meta);
            value["body"] = JSONValue(block.body);
            value["durationMs"] = JSONValue(block.durationMs);
            value["tokensIn"] = JSONValue(block.tokensIn);
            value["tokensOut"] = JSONValue(block.tokensOut);
            value["kind"] = JSONValue(block.kind);
            value["status"] = JSONValue(block.status);
            value["flags"] = JSONValue(block.flags);
            value["resultKeys"] = JSONValue(block.resultKeys);
            value["resultValues"] = JSONValue(block.resultValues);
            value["resultRaw"] = JSONValue(block.resultRaw);
            value["resultCount"] = JSONValue(block.resultCount);
            value["resultMore"] = JSONValue(block.resultMore);
            encodedBlocks ~= value;
        }

        auto root = JSONValue.emptyObject;
        root["turns"] = JSONValue(encodedTurns);
        root["blocks"] = JSONValue(encodedBlocks);
        return root;
    }

    private size_t projectedUtf8Bytes(const(UiTurnData)[] turns, const(UiBlockData)[] blocks) {
        size_t result;
        foreach (block; blocks) {
            result += block.id.length + block.batchId.length + block.title.length
                + block.meta.length + block.body.length + block.resultRaw.length;
            foreach (key; block.resultKeys)
                result += key.length;
            foreach (value; block.resultValues)
                result += value.length;
        }
        return result;
    }

    private StageSummary summarizeSamples(long[] samples) {
        assert(samples.length > 0);
        auto ordered = samples.dup;
        ordered.sort;
        size_t percentileIndex(size_t percentage) {
            return (percentage * ordered.length + 99) / 100 - 1;
        }

        return StageSummary(ordered[percentileIndex(50)],
                ordered[percentileIndex(95)], ordered[$ - 1]);
    }

    private long since(NanoClock clock, long start) {
        const elapsed = clock() - start;
        assert(elapsed >= 0, "snapshot benchmark clocks must be monotonic");
        return elapsed;
    }

    private SnapshotBenchmarkReport measureSnapshotBenchmark(SnapshotProfile profile,
            size_t warmupIterations, size_t measuredIterations, NanoClock clock) {
        assert(measuredIterations > 0);
        Chat chat;
        chat.setSystemPrompt("excluded from the projection");

        foreach (turn; 0 .. profile.turns) {
            chat.add(Message(Role.user, userQuery: true, content: asciiPayload('q',
                    profile.contentBytes), thinking: null));
            foreach (step; 0 .. profile.toolStepsPerTurn) {
                chat.add(Message(Role.assistant, userQuery: false, content: asciiPayload('a',
                        profile.contentBytes), thinking: asciiPayload('t', profile.thinkingBytes)));
                const callId = format("call-%s-%s", turn, step);
                auto functionValue = JSONValue.emptyObject;
                functionValue["name"] = JSONValue("baseline_tool");
                functionValue["arguments"] = JSONValue(asciiPayload('x', profile.argumentBytes));
                auto call = JSONValue.emptyObject;
                call["id"] = JSONValue(callId);
                call["type"] = JSONValue("function");
                call["function"] = functionValue;
                chat.add(ToolMessage(asciiPayload('h', profile.thinkingBytes), JSONValue([
                            call
                ])));
                chat.add(ToolResponse(asciiPayload('r', profile.resultBytes),
                        callId, "baseline_tool", true));
            }
            chat.add(Message(Role.assistant, userQuery: false, content: asciiPayload('f',
                    profile.contentBytes), thinking: asciiPayload('n', profile.thinkingBytes)));
        }

        SnapshotBenchmarkReport report;
        report.profile = profile.name;
        report.warmupIterations = warmupIterations;
        report.measuredIterations = measuredIterations;
        long[] buildSamples;
        long[] serializationSamples;
        long[] copySamples;
        long[] handoffSamples;
        long[] buildPlusHandoffSamples;

        foreach (iteration; 0 .. warmupIterations + measuredIterations) {
            const record = iteration >= warmupIterations;
            auto start = clock();
            const built = buildTypedTurns(chat.getMessages(), ToolFlags.init);
            const buildNanos = since(clock, start);
            const projectedBytes = projectedUtf8Bytes(built.turns, built.blocks);

            start = clock();
            const encoded = serializeBaselineSnapshot(built.turns, built.blocks).toString(
                    JSONOptions.doNotEscapeSlashes);
            const serializationNanos = since(clock, start);

            start = clock();
            auto payload = new ubyte[encoded.length];
            payload[] = cast(const(ubyte)[]) encoded;
            const copyNanos = since(clock, start);

            auto handoff = new SnapshotHandoffFixture;
            start = clock();
            handoff.transfer(payload);
            assert(payload is null, "the sender must drop its reference during handoff");
            assert(handoff.received.length == encoded.length);
            const handoffNanos = since(clock, start);

            if (!record)
                continue;
            if (report.serializedBytesPerIteration == 0) {
                report.turns = built.turns.length;
                report.blocks = built.blocks.length;
                report.projectedUtf8Bytes = projectedBytes;
                report.serializedBytesPerIteration = encoded.length;
                report.copiedBytesPerIteration = encoded.length;
            } else {
                assert(report.turns == built.turns.length && report.blocks == built.blocks.length);
                assert(report.projectedUtf8Bytes == projectedBytes);
                assert(report.serializedBytesPerIteration == encoded.length);
            }
            buildSamples ~= buildNanos;
            serializationSamples ~= serializationNanos;
            copySamples ~= copyNanos;
            handoffSamples ~= handoffNanos;
            buildPlusHandoffSamples ~= buildNanos + handoffNanos;
        }

        report.copyAllocationsPerIteration = 1;
        report.handoffAllocationsPerIteration = 0;
        report.build = summarizeSamples(buildSamples);
        report.serialization = summarizeSamples(serializationSamples);
        report.copy = summarizeSamples(copySamples);
        report.handoff = summarizeSamples(handoffSamples);
        report.buildPlusHandoff = summarizeSamples(buildPlusHandoffSamples);
        return report;
    }

    private string nanosToMicros(long value) {
        return format("%.3f", cast(double) value / 1000.0);
    }

    private string formatSnapshotBenchmarkReport(SnapshotBenchmarkReport report) {
        return format("SNAPSHOT_BASELINE profile=%s warmup=%s samples=%s turns=%s blocks=%s projectedUtf8Bytes=%s serializedBytes=%s copyAllocations=%s copiedBytes=%s handoffAllocations=%s\n",
                report.profile, report.warmupIterations, report.measuredIterations,
                report.turns, report.blocks, report.projectedUtf8Bytes,
                report.serializedBytesPerIteration, report.copyAllocationsPerIteration,
                report.copiedBytesPerIteration, report.handoffAllocationsPerIteration) ~ format("stage Microseconds p50/p95/max: build=%s/%s/%s serialization=%s/%s/%s copy=%s/%s/%s handoff=%s/%s/%s build+handoff=%s/%s/%s",
                nanosToMicros(report.build.p50Nanos), nanosToMicros(report.build.p95Nanos),
                nanosToMicros(report.build.maxNanos), nanosToMicros(report.serialization.p50Nanos),
                nanosToMicros(report.serialization.p95Nanos),
                nanosToMicros(report.serialization.maxNanos), nanosToMicros(report.copy.p50Nanos),
                nanosToMicros(report.copy.p95Nanos), nanosToMicros(report.copy.maxNanos),
                nanosToMicros(report.handoff.p50Nanos),
                nanosToMicros(report.handoff.p95Nanos), nanosToMicros(report.handoff.maxNanos),
                nanosToMicros(report.buildPlusHandoff.p50Nanos),
                nanosToMicros(report.buildPlusHandoff.p95Nanos),
                nanosToMicros(report.buildPlusHandoff.maxNanos));
    }

    private NanoClock monotonicNanoClock() {
        auto watch = StopWatch(AutoStart.yes);
        return () { return watch.peek.total!"nsecs"; };
    }

    private SnapshotProfile normalSnapshotProfile() {
        return SnapshotProfile("normal", 8, 2, 96, 48, 128, 256);
    }

    private SnapshotProfile stressSnapshotProfile() {
        return SnapshotProfile("stress", 64, 3, 512, 256, 512, 1536);
    }

    @("an injected clock and explicit counters explain every snapshot benchmark stage")
    @system unittest {
        long now;
        auto report = measureSnapshotBenchmark(normalSnapshotProfile, 0, 1, () {
            now += 10;
            return now;
        });
        assert(report.turns == 8);
        assert(report.blocks > 0);
        assert(report.serializedBytesPerIteration > 0);
        assert(report.copiedBytesPerIteration == report.serializedBytesPerIteration);
        assert(report.copyAllocationsPerIteration == 1);
        assert(report.handoffAllocationsPerIteration == 0);
        assert(report.build.p50Nanos == 10 && report.build.p95Nanos == 10);
        assert(report.serialization.p50Nanos == 10);
        assert(report.copy.p50Nanos == 10);
        assert(report.handoff.p50Nanos == 10);
        assert(report.buildPlusHandoff.p50Nanos == 20);
    }

    @("normal projection reports build serialization copy and handoff distributions")
    @system unittest {
        auto report = measureSnapshotBenchmark(normalSnapshotProfile, 3, 21, monotonicNanoClock);
        assert(report.turns == normalSnapshotProfile.turns);
        assert(report.blocks > 0 && report.serializedBytesPerIteration > 0);
        writeln(formatSnapshotBenchmarkReport(report));
    }

    @("stress projection reports build serialization copy and handoff distributions")
    @system unittest {
        auto report = measureSnapshotBenchmark(stressSnapshotProfile, 2, 15, monotonicNanoClock);
        assert(report.turns == stressSnapshotProfile.turns);
        assert(report.blocks > 0 && report.serializedBytesPerIteration > 0);
        writeln(formatSnapshotBenchmarkReport(report));
    }
}
