/// Deterministic snapshot cost measurement over the real projection builder,
/// the send-path ownership copy and the receiving seam. In-process actor
/// messaging has no serialization stage, and the report says so instead of
/// reporting a fabricated zero-cost serializer.
module llm.agent.snapshot_benchmark;

import core.memory : GC;
import std.algorithm : map, sort;
import std.array : array;
import std.conv : to, text;
import std.json : JSONValue;

import llm.agent.attachment : AgentSnapshotBuilder, agentViewSnapshotUtf8Bytes, ownedSnapshot;
import llm.agent.protocol : AgentViewDelta, AgentViewSnapshot,
    CommandResultKind, RequiredAckAttempts, RequiredAckTimeout, SelectView;
import llm.agent.projection : AgentInitialState, AgentProjectionHostState,
    AgentProjectionSource, AgentViewProjection, AgentViewProjectionSink;
import llm.agent.telemetry : TelemetryClock, monotonicTelemetryClock;
import llm.chat : Chat, Message, Role, ToolMessage, ToolResponse;
import llm.tui.view_receiver : ViewProjectionTarget, ViewReceiver;
import llm.ui.typed : ToolFlags, buildTypedTurns;
import llm.ui.types : UiBlockData, UiBlockUpsert, UiRuntimeStatus, UiTurnData,
    UiTurnRemove, UiTurnUpsert;
import my.actor : WeakAddress;

/// One deterministic history shape for a snapshot workload.
struct SnapshotBenchmarkProfile {
    string name;
    size_t turns;
    size_t toolStepsPerTurn;
    size_t contentBytes;
    size_t thinkingBytes;
    size_t argumentBytes;
    size_t resultBytes;
}

/// Representative interactive history.
SnapshotBenchmarkProfile normalSnapshotProfile() {
    return SnapshotBenchmarkProfile("normal", 8, 2, 96, 48, 128, 256);
}

/// Large history that gates default rollout.
SnapshotBenchmarkProfile stressSnapshotProfile() {
    return SnapshotBenchmarkProfile("stress", 64, 3, 512, 256, 512, 1536);
}

/// One measured stage, where an absent stage names why it does not exist.
struct SnapshotStageSummary {
    bool measured;
    string absentReason;
    size_t samples;
    long p50Nanos;
    long p95Nanos;
    long maxNanos;
    size_t allocatedBytesPerIteration;
    size_t payloadBytesPerIteration;
    /// Full ownership copies of the DTO containers this stage declares, not an
    /// observed allocation count.
    size_t ownershipCopiesDeclared;
}

struct SnapshotBenchmarkReport {
    string profile;
    size_t warmupIterations;
    size_t measuredIterations;
    size_t turns;
    size_t blocks;
    size_t inputHistoryEntries;
    size_t snapshotBytes;
    SnapshotStageSummary sourceSnapshot;
    SnapshotStageSummary build;
    SnapshotStageSummary copy;
    SnapshotStageSummary serialization;
    SnapshotStageSummary handoff;
    SnapshotStageSummary receiver;
    SnapshotStageSummary buildPlusHandoff;
    /// Required-control retry window, excluding any measured build time.
    long retryWindowNanos;
    /// Retry window plus measured build+handoff p95, kept separate from an SLA.
    long pauseUpperBoundNanos;
}

enum SnapshotRolloutBlocker : ubyte {
    none,
    wrongProfile,
    noMeasuredSamples,
    stressBuildPlusHandoffExceedsAttemptWindow
}

struct SnapshotRolloutVerdict {
    bool defaultRolloutReady;
    SnapshotRolloutBlocker[] blockers;
}

/// Evaluates the stress measurement: a different profile, a missing sample set
/// or a build+handoff p95 that does not fit one required-control attempt window
/// blocks default rollout instead of being reported as an informational number.
SnapshotRolloutVerdict snapshotRolloutVerdict(in SnapshotBenchmarkReport report) {
    SnapshotRolloutVerdict verdict;
    if (report.profile != stressSnapshotProfile.name) {
        verdict.blockers ~= SnapshotRolloutBlocker.wrongProfile;
        return verdict;
    }
    if (report.measuredIterations == 0 || !report.buildPlusHandoff.measured) {
        verdict.blockers ~= SnapshotRolloutBlocker.noMeasuredSamples;
        return verdict;
    }
    if (report.buildPlusHandoff.p95Nanos >= RequiredAckTimeout.total!"nsecs")
        verdict.blockers ~= SnapshotRolloutBlocker.stressBuildPlusHandoffExceedsAttemptWindow;
    verdict.defaultRolloutReady = verdict.blockers.length == 0;
    return verdict;
}

/// Actual sender handoff for a built snapshot, typically a channel enqueue.
alias SnapshotHandoff = void delegate(AgentViewSnapshot);

/// Runs the stages of one deterministic workload. Construction builds the real
/// history projection; `measure` performs the real builder, copy, handoff and
/// receiver calls.
final class SnapshotBenchmark {
    private {
        Chat chat;
        BenchmarkProjectionSource source;
        AgentViewProjection builder;
        TelemetryClock clock;
        SnapshotHandoff handoff;
        ulong iterationSequence;
    }

    this(in SnapshotBenchmarkProfile profile, TelemetryClock clock = null,
            SnapshotHandoff handoff = null) {
        this.clock = clock is null ? monotonicTelemetryClock() : clock;
        this.handoff = handoff;
        chat = buildChat(profile);
        source = new BenchmarkProjectionSource(chat, this.clock);
        builder = new AgentViewProjection(source,
                () => AgentProjectionHostState.init, new NullProjectionSink);
    }

    SnapshotBenchmarkReport measure(in SnapshotBenchmarkProfile profile,
            size_t warmupIterations, size_t measuredIterations)
    in (measuredIterations > 0) {
        SnapshotBenchmarkReport report;
        report.profile = profile.name;
        report.warmupIterations = warmupIterations;
        report.measuredIterations = measuredIterations;

        StageAccumulator sourceStage;
        StageAccumulator buildStage;
        StageAccumulator copyStage;
        StageAccumulator handoffStage;
        StageAccumulator receiverStage;
        StageAccumulator combinedStage;
        size_t payloadBytes;

        foreach (iteration; 0 .. warmupIterations + measuredIterations) {
            const record = iteration >= warmupIterations;
            ++iterationSequence;
            const operationId = "benchmark-operation-" ~ to!string(iterationSequence);
            const snapshotId = operationId ~ "-snapshot";
            auto target = new BenchmarkProjectionTarget;
            auto receiver = new ViewReceiver(target);
            const selection = receiver.selectView(SelectView(operationId ~ "-select-request",
                    operationId, BenchmarkAgentId, 1));
            if (selection.kind != CommandResultKind.succeeded)
                throw new Exception("snapshot benchmark view selection failed: " ~ (
                        selection.error.length == 0 ? "rejected" : selection.error));

            auto buildStart = clock();
            const buildAllocatedStart = allocatedHere();
            auto snapshot = builder.build(BenchmarkAgentId, 1, operationId, snapshotId);
            const buildAllocated = allocatedHere() - buildAllocatedStart;
            const buildNanos = clock() - buildStart;

            const snapshotBytes = agentViewSnapshotUtf8Bytes(snapshot);

            auto copyStart = clock();
            const copyAllocatedStart = allocatedHere();
            auto transferred = ownedSnapshot(snapshot);
            const copyAllocated = allocatedHere() - copyAllocatedStart;
            const copyNanos = clock() - copyStart;

            long handoffNanos;
            size_t handoffAllocated;
            if (handoff !is null) {
                auto handoffStart = clock();
                const handoffAllocatedStart = allocatedHere();
                handoff(transferred);
                handoffAllocated = allocatedHere() - handoffAllocatedStart;
                handoffNanos = clock() - handoffStart;
            }

            auto receiverStart = clock();
            const receiverAllocatedStart = allocatedHere();
            const ack = receiver.applySnapshot(transferred);
            const receiverAllocated = allocatedHere() - receiverAllocatedStart;
            const receiverNanos = clock() - receiverStart;
            if (!ack.accepted)
                throw new Exception("snapshot benchmark receiver rejected the snapshot: " ~ (ack.error.length == 0
                        ? "no reason" : ack.error));

            if (!record)
                continue;

            if (report.turns == 0) {
                report.turns = snapshot.turns.length;
                report.blocks = snapshot.blocks.length;
                report.inputHistoryEntries = snapshot.inputHistory.length;
                report.snapshotBytes = snapshotBytes;
                payloadBytes = snapshotBytes;
            }
            sourceStage.record(source.lastSnapshotNanos, source.lastSnapshotAllocated);
            buildStage.record(buildNanos, buildAllocated);
            copyStage.record(copyNanos, copyAllocated);
            receiverStage.record(receiverNanos, receiverAllocated);
            if (handoff !is null) {
                handoffStage.record(handoffNanos, handoffAllocated);
                combinedStage.record(buildNanos + handoffNanos, buildAllocated + handoffAllocated);
            }

            snapshot = AgentViewSnapshot.init;
            transferred = AgentViewSnapshot.init;
        }

        report.sourceSnapshot = sourceStage.summary(payloadBytes, 1);
        report.build = buildStage.summary(payloadBytes, 1);
        report.copy = copyStage.summary(payloadBytes, 1);
        report.receiver = receiverStage.summary(payloadBytes, 0);
        report.serialization.measured = false;
        report.serialization.absentReason = "in-process my.actor messaging transfers DTO values"
            ~ " without a transport serialization stage; the history JSON document is built"
            ~ " inside the source snapshot stage and is counted there";
        if (handoff is null) {
            report.handoff.measured = false;
            report.handoff.absentReason = "no handoff target was supplied";
            report.buildPlusHandoff.measured = false;
            report.buildPlusHandoff.absentReason = "build+handoff needs a handoff target";
        } else {
            report.handoff = handoffStage.summary(payloadBytes, 0);
            report.buildPlusHandoff = combinedStage.summary(payloadBytes, 1);
        }
        report.retryWindowNanos = RequiredAckAttempts * RequiredAckTimeout.total!"nsecs";
        report.pauseUpperBoundNanos = report.buildPlusHandoff.measured
            ? report.retryWindowNanos + report.buildPlusHandoff.p95Nanos : report.retryWindowNanos;
        return report;
    }
}

private enum BenchmarkAgentId = "benchmark-agent";

private final class BenchmarkProjectionSource : AgentProjectionSource {
    private Chat chat;
    private TelemetryClock clock;
    long lastSnapshotNanos;
    size_t lastSnapshotAllocated;

    this(Chat chat, TelemetryClock clock) {
        this.chat = chat;
        this.clock = clock;
    }

    override AgentInitialState initialStateSnapshot() {
        import std.json : parseJSON;

        auto start = clock();
        const allocatedStart = allocatedHere();
        auto persistedProjection = buildTypedTurns(chat.getMessages(), ToolFlags.init);
        AgentInitialState result;
        result.document = parseJSON(chat.toSaveJson().toString());
        result.projection.turns = persistedProjection.turns.dup;
        result.projection.blocks.length = persistedProjection.blocks.length;
        foreach (index, block; persistedProjection.blocks) {
            auto copy = block;
            copy.id = block.id;
            copy.batchId = block.batchId;
            copy.title = block.title;
            copy.meta = block.meta;
            copy.body = block.body;
            copy.resultKeys = block.resultKeys;
            copy.resultValues = block.resultValues;
            copy.resultRaw = block.resultRaw;
            result.projection.blocks[index] = copy;
        }
        result.inputHistory = chat.getUserQueries().map!(query => query.content).array;
        result.stats.contextUsed = cast(long) chat.getMessages().length * 16;
        result.stats.contextMax = 32768;
        result.stats.compactAt = (result.stats.contextMax * 9) / 10;
        result.stats.tokensPerSecond = 12.5;
        result.stats.model = "benchmark-model";
        lastSnapshotAllocated = allocatedHere() - allocatedStart;
        lastSnapshotNanos = clock() - start;
        return result;
    }

    override long currentTurnId() {
        return chat.currentTurnId;
    }

    override ToolFlags projectionToolFlags() {
        return ToolFlags.init;
    }
}

private final class NullProjectionSink : AgentViewProjectionSink {
    override void sendViewDelta(WeakAddress destination, AgentViewDelta delta) {
    }
}

private final class BenchmarkProjectionTarget : ViewProjectionTarget {
    UiTurnData[] turns;
    UiBlockData[] blocks;
    bool ready;

    override void replaceSnapshot(AgentViewSnapshot snapshot) {
        turns = snapshot.turns;
        blocks = snapshot.blocks;
        ready = snapshot.ready;
    }

    override void replaceInputHistory(string[] history) {
    }

    override void upsertTurn(UiTurnUpsert update) {
    }

    override void upsertBlock(UiBlockUpsert update) {
    }

    override void removeTurn(UiTurnRemove update) {
    }

    override void updateRuntimeStatus(UiRuntimeStatus status) {
    }

    override void setReady(bool value) {
        ready = value;
    }
}

private struct StageAccumulator {
    long[] nanos;
    size_t[] allocated;

    void record(long elapsedNanos, size_t allocatedBytes) {
        nanos ~= elapsedNanos;
        allocated ~= allocatedBytes;
    }

    SnapshotStageSummary summary(size_t payloadBytes, size_t ownershipCopies) const {
        SnapshotStageSummary result;
        if (nanos.length == 0)
            return result;
        auto ordered = nanos.dup;
        ordered.sort;
        result.measured = true;
        result.samples = ordered.length;
        result.p50Nanos = percentile(ordered, 50);
        result.p95Nanos = percentile(ordered, 95);
        result.maxNanos = ordered[$ - 1];
        size_t allocatedTotal;
        foreach (bytes; allocated)
            allocatedTotal += bytes;
        result.allocatedBytesPerIteration = allocatedTotal / allocated.length;
        result.payloadBytesPerIteration = payloadBytes;
        result.ownershipCopiesDeclared = ownershipCopies;
        return result;
    }
}

private long percentile(long[] ordered, size_t percentage) {
    if (ordered.length == 1)
        return ordered[0];
    const index = (percentage * ordered.length + 99) / 100 - 1;
    return ordered[index < ordered.length ? index : ordered.length - 1];
}

private size_t allocatedHere() {
    return cast(size_t) GC.stats.allocatedInCurrentThread;
}

private Chat buildChat(in SnapshotBenchmarkProfile profile) {
    Chat chat;
    chat.setSystemPrompt("excluded from the projection");
    foreach (turn; 0 .. profile.turns) {
        chat.add(Message(Role.user, userQuery: true, content: asciiPayload('q',
                profile.contentBytes), thinking: null));
        foreach (step; 0 .. profile.toolStepsPerTurn) {
            chat.add(Message(Role.assistant, userQuery: false, content: asciiPayload('a',
                    profile.contentBytes), thinking: asciiPayload('t', profile.thinkingBytes)));
            const callId = text("call-", turn, "-", step);
            auto functionValue = JSONValue.emptyObject;
            functionValue["name"] = JSONValue("benchmark_tool");
            functionValue["arguments"] = JSONValue(asciiPayload('x', profile.argumentBytes));
            auto call = JSONValue.emptyObject;
            call["id"] = JSONValue(callId);
            call["type"] = JSONValue("function");
            call["function"] = functionValue;
            chat.add(ToolMessage(asciiPayload('h', profile.thinkingBytes), JSONValue([
                call
            ])));
            chat.add(ToolResponse(asciiPayload('r', profile.resultBytes),
                    callId, "benchmark_tool", true));
        }
        chat.add(Message(Role.assistant, userQuery: false, content: asciiPayload('f',
                profile.contentBytes), thinking: asciiPayload('n', profile.thinkingBytes)));
    }
    return chat;
}

private string asciiPayload(char value, size_t length) {
    auto mutable = new char[length];
    mutable[] = value;
    return cast(immutable(char)[]) mutable;
}
