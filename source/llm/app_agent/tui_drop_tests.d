module llm.app_agent.tui_drop_tests;

import std.datetime : SysTime, dur;
import std.sumtype : match;

import my.actor;
import my.actor.registration : implActor;
import my.path : AbsolutePath, Path;

import llm.agent.protocol;
import llm.app_agent;
import llm.app_agent.actor_command_client;
import llm.app_agent.ui;
import llm.app_config : UserConfig;
import llm.dragdrop;
import llm.session : SessionId;
import llm.tui;
import llmfun_tui;

version (unittest) {
    private final class DropDrivenActor(T) {
        private ActorShell kernel;
        private SysTime fake;

        this(T instance) {
            kernel = ActorShell(makeAddress());
            implActor(instance, &kernel);
        }

        @property WeakAddress address() @safe {
            return kernel.address;
        }

        void process() {
            fake += 1.dur!"msecs";
            kernel.process(fake);
        }

        void kill() {
            sendExit(address, ExitReason.kill);
            process();
            process();
            process();
        }
    }

    private final class RecordingDropWorker {
        long[] chipIds;
        AbsolutePath[] paths;

        void drop(long chipId, AbsolutePath path) {
            chipIds ~= chipId;
            paths ~= path;
        }

        void stop(long chipId) {
        }
    }

    private final class DropOwnerTUIListener : TUIListener {
        private AppAgentActor owner;
        long[] dropChipIds;

        this(AppAgentActor owner) {
            this.owner = owner;
        }

        void userQuery(string query) {
        }

        void drop(long chipId, AbsolutePath path) {
            dropChipIds ~= chipId;
            if (owner !is null)
                owner.drop(chipId, path);
        }

        void sessionSelect(SessionId id) {
        }

        void sessionNew() {
        }

        void sessionRename(SessionId id, string title) {
        }

        void sessionDelete(SessionId id) {
        }

        void sessionPinToggle(SessionId id) {
        }

        void sessionClone(SessionId id) {
        }

        void uiTerminated() {
        }

        void uiStartupFailed(string reason) {
        }
    }

    private final class DropTuiFixture {
        DropOwnerTUIListener listener;
        RecordingDropWorker worker;
        DropDrivenActor!DropOwnerTUIListener listenerActor;
        DropDrivenActor!RecordingDropWorker workerActor;
        TextUserInterfaceActor tui;
        DropDrivenActor!TextUserInterfaceActor tuiActor;

        this(AppAgentActor owner) {
            worker = new RecordingDropWorker;
            workerActor = new DropDrivenActor!RecordingDropWorker(worker);
            listener = new DropOwnerTUIListener(owner);
            listenerActor = new DropDrivenActor!DropOwnerTUIListener(listener);
            auto workerAddress = TypedAddress!DropWorker(workerActor.address.lock);
            if (owner !is null)
                owner.dropWorker_ = workerAddress;
            tui = new TextUserInterfaceActor(TypedAddress!TUIListener(listenerActor.address.lock),
                    Path.init, 80, tuiCreateState(), 0, [], workerAddress);
            tuiActor = new DropDrivenActor!TextUserInterfaceActor(tui);
            tuiActor.process();
        }

        void frame(long chipId, string path) {
            tui.injectDroppedPathForTest(chipId, path);
            tui.uiTick();
            listenerActor.process();
            workerActor.process();
        }

        void teardown() {
            tuiActor.kill();
            listenerActor.kill();
            workerActor.kill();
        }
    }

}
@("actor drops wait for command-client run completion before worker admission")
unittest {
    auto owner = new AppAgentActor(UserConfig.init,
            UserConfig.AgentChatConfig.init, null, WeakAddress.init);
    auto sink = new TuiRecordingSink;
    owner.app.uiMsg = new UiMessenger(sink);
    auto port = new RecordingAgentRequestPort;
    auto client = new ActorCommandClient(port, WeakAddress.init,
            ActorCommandCallbacks.init, "drop-ingress");
    owner.app.installActorCommandClient(client);
    auto fixture = new DropTuiFixture(owner);
    scope (exit)
        fixture.teardown();

    auto startId = client.startTurn("running");
    fixture.frame(101, "/tmp/running.txt");
    fixture.workerActor.process();
    assert(fixture.listener.dropChipIds == [101]);
    assert(fixture.worker.chipIds.length == 0);
    assert(sink.countOf("dropChipReport") == 1);
    assert(sink.lastNoticeBody == "error: drop rejected: agent turn is active");

    client.commandResult(CommandResult(startId, CommandResultKind.accepted));
    auto stopId = client.stopTurn();
    client.commandResult(CommandResult(stopId, CommandResultKind.accepted));
    fixture.frame(102, "/tmp/stopping.txt");
    fixture.workerActor.process();
    assert(fixture.listener.dropChipIds == [101, 102]);
    assert(fixture.worker.chipIds.length == 0);
    assert(sink.countOf("dropChipReport") == 2);
    assert(sink.lastNoticeBody == "error: drop rejected: agent turn is active");

    TurnTerminal terminal;
    terminal.runId = startId ~ "-run";
    terminal.terminalId = "drop-ingress-terminal";
    client.turnTerminal(terminal);
    fixture.frame(103, "/tmp/idle.txt");
    assert(fixture.listener.dropChipIds == [101, 102, 103]);
    assert(fixture.worker.chipIds == [103]);
    assert(fixture.worker.paths == ["/tmp/idle.txt".AbsolutePath]);
    assert(sink.countOf("dropChipReport") == 2);
}
