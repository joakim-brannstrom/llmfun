/// Shared deterministic fixtures for real-agent and cross-stage acceptance tests.
module llm.agent.actor_test_support;

version (unittest) {
    import core.sync : Condition, Mutex;
    import core.time : Duration, seconds;
    import core.sync : Condition, Mutex;
    import core.time : Duration, seconds;
    import std.conv : text;
    import std.json : JSONValue;

    import llm.agent.protocol;
    import llm.agent.run_finalizer : RunFinalizationPort;
    import llm.agent.session_port;
    import llm.tui : TUICommands;
    import llm.tui.view_receiver : PipelineViewTarget, ViewProjectionTarget, ViewReceiver;
    import llm.ui.types;
    import llmfun_tui : TuiTurnState_Running;
    import my.actor;

    private enum AcceptanceTimeout = 5.seconds;

    final class ControlledLatch {
        private Mutex mutex;
        private Condition condition;
        private size_t entered;
        private bool released;
        private bool fired;

        this() {
            mutex = new Mutex;
            condition = new Condition(mutex);
        }

        void enter() {
            mutex.lock();
            ++entered;
            condition.notifyAll();
            while (!released)
                condition.wait();
            mutex.unlock();
        }

        bool awaitEntries(size_t count, Duration timeout = AcceptanceTimeout) {
            mutex.lock();
            scope (exit)
                mutex.unlock();
            while (entered < count) {
                if (!condition.wait(timeout))
                    return entered >= count;
            }
            return true;
        }

        void release() {
            mutex.lock();
            released = true;
            mutex.unlock();
            condition.notifyAll();
        }

        void fire() {
            mutex.lock();
            fired = true;
            mutex.unlock();
            condition.notifyAll();
        }

        bool awaitFire(Duration timeout = AcceptanceTimeout) {
            mutex.lock();
            scope (exit)
                mutex.unlock();
            while (!fired) {
                if (!condition.wait(timeout))
                    return fired;
            }
            return true;
        }

        size_t count() {
            mutex.lock();
            scope (exit)
                mutex.unlock();
            return entered;
        }
    }

    final class RecordingPipelineTarget : ViewProjectionTarget, PipelineViewTarget {
        PipelineLanePayload[] lanes;
        bool[] readiness;
        size_t pipelineResetCalls;

        override void replaceSnapshot(AgentViewSnapshot snapshot) {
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

        override void setReady(bool ready) {
            readiness ~= ready;
        }

        override void resetPipeline() {
            ++pipelineResetCalls;
            lanes = null;
        }

        override void applyPipelineLane(PipelineLanePayload payload) {
            lanes ~= payload;
        }
    }

    SelectView acceptanceSelection() {
        return SelectView("acceptance-select", "acceptance-attachment", "acceptance-agent", 1);
    }

    AgentViewSnapshot acceptanceSnapshot(ulong revision, bool ready, string runId, string terminalId) {
        AgentViewSnapshot snapshot;
        snapshot.agentId = "acceptance-agent";
        snapshot.attachmentEpoch = 1;
        snapshot.operationId = "acceptance-attachment";
        snapshot.snapshotId = "acceptance-snapshot-" ~ text(revision);
        snapshot.projectionRevision = revision;
        snapshot.currentRunId = runId;
        snapshot.currentTerminalId = terminalId;
        snapshot.ready = ready;
        return snapshot;
    }

    AgentViewDelta acceptanceDelta(ulong revision, string runId) {
        AgentViewDelta delta;
        delta.agentId = "acceptance-agent";
        delta.attachmentEpoch = 1;
        delta.projectionRevision = revision;
        delta.runId = runId;
        delta.payload = AgentViewDeltaPayload(UiTurnUpsert(UiTurnData(revision,
                TuiTurnState_Running, 0)));
        return delta;
    }

    LifecycleControl acceptanceLifecycle(LifecycleControlKind kind,
            ulong revision, string operationId, string runId, string terminalId) {
        LifecycleControl control;
        control.agentId = "acceptance-agent";
        control.attachmentEpoch = 1;
        control.operationId = operationId;
        control.runId = runId;
        control.terminalId = terminalId;
        control.projectionRevision = revision;
        control.kind = kind;
        return control;
    }

    final class AcceptanceViewActor : TUICommands {
        private ViewReceiver receiver;
        private ControlledLatch gate;

        this(ControlledLatch gate) {
            this.gate = gate;
            receiver = new ViewReceiver(new RecordingPipelineTarget);
            auto selected = receiver.selectView(acceptanceSelection());
            assert(selected.kind == CommandResultKind.succeeded, selected.error);
            auto snapshot = receiver.applySnapshot(acceptanceSnapshot(1, true, null, null));
            assert(snapshot.accepted, snapshot.error);
        }

        override CommandResult selectView(SelectView selection,
                WeakAddress acknowledgmentDestination) {
            return receiver.selectView(selection);
        }

        override void snapshotOffer(AgentViewSnapshot snapshot) {
            receiver.applySnapshot(snapshot);
        }

        override SnapshotAck snapshotOfferRequest(AgentViewSnapshot snapshot) {
            return receiver.applySnapshot(snapshot);
        }

        override void lifecycleControl(LifecycleControl control) {
            receiver.applyLifecycle(control);
        }

        override ReadyAck lifecycleControlRequest(LifecycleControl control) {
            return receiver.applyLifecycle(control);
        }

        override void viewDelta(AgentViewDelta delta) {
            gate.enter();
            receiver.applyDelta(delta);
        }

        override void uiMsg(UiRuntimeStatus message) {
        }

        override void uiMsg(UiSessionList message) {
        }

        override void uiMsg(UiLogFile message) {
        }

        override void uiMsg(UiDropReport message) {
        }

        override void uiAgentBusy() {
        }

        override void uiAgentReady() {
        }

        override void uiTerminate() {
        }

        override void uiMsg(UiBlockUpsert message) {
        }

    }

    final class AcceptanceFloodActor {
        private WeakAddress receiver;
        private ControlledLatch sent;

        this(WeakAddress receiver, ControlledLatch sent) {
            this.receiver = receiver;
            this.sent = sent;
        }

        void flood() {
            auto channel = Channel!TUICommands(receiver, null);
            foreach (_; 0 .. 1005)
                channel.viewDelta(acceptanceDelta(4, "run-current"));
            sent.fire();
        }
    }

    struct DeterministicIdGenerator {
        private size_t runCount;
        private size_t operationCount;
        private size_t requestCount;
        private size_t displayCount;
        private size_t[string] terminalCounts;

        string nextRun() {
            return "run-" ~ text(++runCount);
        }

        string nextOperation() {
            return "operation-" ~ text(++operationCount);
        }

        string nextRequest() {
            return "request-" ~ text(++requestCount);
        }

        string nextDisplay() {
            return "display-" ~ text(++displayCount);
        }

        string nextTerminal(string runId) {
            auto count = runId in terminalCounts;
            if (count is null)
                terminalCounts[runId] = 0;
            ++terminalCounts[runId];
            return runId ~ "-terminal-" ~ text(terminalCounts[runId]);
        }
    }

    class RecordingFinalizationPort : RunFinalizationPort {
        bool throwOnCommit;
        bool throwOnClose;
        bool throwOnStatsPublication;
        bool durable = true;
        AgentStats stats;
        SessionMetaSnapshot session;
        TurnTerminal[] terminals;
        string[] trace;
        size_t commitCalls;
        size_t closeCalls;
        size_t statsPublicationCalls;

        override PersistenceOutcome commitClosedRun() {
            ++commitCalls;
            trace ~= "commit";
            if (throwOnCommit)
                throw new Exception("injected commit failure");
            return PersistenceOutcome(PersistenceKind.success, null, false);
        }

        override bool durableResumeAllowed() {
            return durable;
        }

        override PresentationOutcome closeFinalView(TurnTerminal terminal) {
            ++closeCalls;
            trace ~= "view";
            if (throwOnClose)
                throw new Exception("injected final-view failure");
            return PresentationOutcome(PresentationKind.success);
        }

        override AgentStats finalStats() {
            trace ~= "stats";
            return stats;
        }

        override SessionMetaSnapshot finalSession() {
            return session;
        }

        override void publishFinalStats(AgentStats published) {
            ++statsPublicationCalls;
            trace ~= "publish-stats";
            if (throwOnStatsPublication)
                throw new Exception("injected stats publication failure");
        }

        override void publishTurnTerminal(TurnTerminal terminal) {
            trace ~= "terminal";
            terminals ~= terminal;
        }
    }

    final class ProbeSessionPort : AgentSessionPort {
        size_t remainingLoadFailures;
        AgentSessionDescriptor freshDescriptor;
        AgentSessionDescriptor[] savedDescriptors;

        override SessionLoadResult load(AgentSessionDescriptor descriptor) {
            if (remainingLoadFailures > 0) {
                --remainingLoadFailures;
                SessionLoadResult failed;
                failed.requested = descriptor;
                failed.error = "injected session load failure";
                return failed;
            }
            SessionLoadResult loaded;
            loaded.requested = descriptor;
            loaded.meta.descriptor = descriptor;
            loaded.document = JSONValue.emptyObject;
            return loaded;
        }

        override SessionCommitResult save(AgentSessionDescriptor descriptor,
                SessionMetaSnapshot current, JSONValue document) {
            savedDescriptors ~= descriptor;
            SessionCommitResult saved;
            saved.meta = current;
            saved.meta.descriptor = descriptor;
            saved.changed = true;
            return saved;
        }

        override SessionCommitResult renameActive(AgentSessionDescriptor descriptor, string title) {
            SessionCommitResult saved;
            saved.meta.descriptor = descriptor;
            saved.meta.title = title;
            saved.changed = true;
            return saved;
        }

        override SessionLoadResult createFresh() {
            SessionLoadResult loaded;
            loaded.requested = freshDescriptor;
            loaded.meta.descriptor = freshDescriptor;
            loaded.document = JSONValue.emptyObject;
            return loaded;
        }
    }
}
