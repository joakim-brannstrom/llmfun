module llm.agent.session_controller_tests;

import std.algorithm : canFind;
import std.file : mkdirRecurse, read, rmdirRecurse, tempDir, write;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import std.uuid : randomUUID;

import my.path : Path;

import llm.agent.protocol;
import llm.agent.session_controller;
import llm.agent.session_port;
import llm.app_agent.actor_session_host;
import llm.app_agent.session_port_adapter;
import llm.session.store;
import llm.session.types;

private struct StoreArea {
    string root;
    SessionStore store;

    static StoreArea create(string label) {
        StoreArea result;
        result.root = buildPath(tempDir, "llmfun_" ~ label ~ "_" ~ randomUUID.toString());
        mkdirRecurse(result.root);
        result.store = new SessionStore(result.root.Path);
        return result;
    }

    void cleanup() {
        if (root.length != 0)
            rmdirRecurse(root);
        root = null;
    }

    AgentSessionDescriptor descriptor(SessionId id) {
        AgentSessionDescriptor result;
        result.sessionId = id.get;
        result.absolutePath = store.filePathFor(id).toString;
        return result;
    }
}

private final class FaultSessionPort : AgentSessionPort {
    AgentSessionPort inner;
    bool failLoad;
    bool failSave;
    bool failFresh;
    size_t loads;
    size_t saves;
    size_t fresh;

    this(AgentSessionPort inner) {
        this.inner = inner;
    }

    override SessionLoadResult load(AgentSessionDescriptor descriptor) {
        ++loads;
        if (failLoad) {
            SessionLoadResult result;
            result.requested = descriptor;
            result.error = "injected staged load failure";
            return result;
        }
        return inner.load(descriptor);
    }

    override SessionCommitResult save(AgentSessionDescriptor descriptor,
            SessionMetaSnapshot current, JSONValue document) {
        ++saves;
        if (failSave) {
            SessionCommitResult result;
            result.meta = current;
            result.error = "injected commit failure";
            return result;
        }
        return inner.save(descriptor, current, document);
    }

    override SessionCommitResult renameActive(AgentSessionDescriptor descriptor, string title) {
        return inner.renameActive(descriptor, title);
    }

    override SessionLoadResult createFresh() {
        ++fresh;
        if (failFresh) {
            SessionLoadResult result;
            result.error = "injected fresh creation failure";
            return result;
        }
        return inner.createFresh();
    }
}

@("session controller stages without swapping and preserves current bytes on load failure")
@system unittest {
    auto area = StoreArea.create("staged_assignment");
    scope (exit)
        area.cleanup();
    auto current = area.store.create();
    auto target = area.store.create();
    area.store.save(current.id, current,
            parseJSON(`{"messages":[{"role":"user","content":"old body"}]}`));
    area.store.save(target.id, target,
            parseJSON(`{"messages":[{"role":"user","content":"new body"}]}`));
    auto currentPath = area.store.filePathFor(current.id).toString;
    auto targetPath = area.store.filePathFor(target.id).toString;
    auto currentBytes = currentPath.read();
    auto targetBytes = targetPath.read();
    auto port = new FaultSessionPort(new SessionPortAdapter(area.root.Path));
    auto controller = new AgentSessionController(port);

    assert(controller.stage(area.descriptor(current.id)).ok());
    assert(!controller.dirty && controller.snapshot.descriptor.sessionId.length == 0);
    controller.activateStaged();
    assert(controller.hasValidAssignment && !controller.dirty);
    assert(controller.snapshot.descriptor.sessionId == current.id.get);
    assert(currentPath.read() == currentBytes);

    assert(controller.stage(area.descriptor(target.id)).ok());
    assert(controller.snapshot.descriptor.sessionId == current.id.get);
    assert(!controller.dirty);
    assert(currentPath.read() == currentBytes && targetPath.read() == targetBytes);
    port.failLoad = true;
    auto failed = controller.stage(area.descriptor(target.id));
    assert(!failed.ok() && failed.error.canFind("injected staged load failure"));
    assert(controller.snapshot.descriptor.sessionId == current.id.get);
    assert(currentPath.read() == currentBytes && targetPath.read() == targetBytes);

    port.failLoad = false;
    assert(controller.stage(area.descriptor(target.id)).ok());
    auto activated = controller.activateStaged();
    assert(activated.descriptor.sessionId == target.id.get && !controller.dirty);
    assert(targetPath.read() == targetBytes, "loading dirtied the staged target");
    controller.markDirty();
    port.failSave = true;
    auto persistence = controller.commit(parseJSON(`{"messages":[]}`), 7);
    assert(persistence.kind == PersistenceKind.error && persistence.dirty);
    assert(controller.dirty && controller.snapshot.descriptor.sessionId == target.id.get);
    assert(targetPath.read() == targetBytes);
    port.failSave = false;
    persistence = controller.commit(
            parseJSON(`{"messages":[{"role":"user","content":"committed"}]}`), 7);
    assert(persistence.kind == PersistenceKind.success && !controller.dirty);
    assert(port.saves == 2 && targetPath.read() != targetBytes);
}

@("corrupt recovery writes only a distinct fresh path and fresh failure stays blocked")
@system unittest {
    auto area = StoreArea.create("corrupt_recovery");
    scope (exit)
        area.cleanup();
    auto corrupt = area.store.create();
    auto corruptPath = area.store.filePathFor(corrupt.id).toString;
    corruptPath.write("{ definitely not a session");
    auto corruptBytes = corruptPath.read();
    auto port = new FaultSessionPort(new SessionPortAdapter(area.root.Path));
    auto controller = new AgentSessionController(port);

    assert(!controller.stage(area.descriptor(corrupt.id)).ok());
    controller.block(area.descriptor(corrupt.id), "corrupt history");
    auto fresh = controller.stageFresh(area.descriptor(corrupt.id));
    assert(fresh.ok());
    assert(fresh.meta.descriptor.sessionId != corrupt.id.get);
    assert(fresh.meta.descriptor.absolutePath != corruptPath);
    controller.activateStaged();
    assert(controller.hasValidAssignment && !controller.sessionBlocked && !controller.dirty);
    assert(corruptPath.read() == corruptBytes);
    auto freshPath = controller.snapshot.descriptor.absolutePath;
    controller.markDirty();
    assert(controller.commit(parseJSON(`{"messages":[{"role":"user","content":"fresh work"}]}`),
            2).kind == PersistenceKind.success);
    assert((cast(string) freshPath.read()).canFind("fresh work"));
    assert(corruptPath.read() == corruptBytes);

    auto blockedPort = new FaultSessionPort(new SessionPortAdapter(area.root.Path));
    blockedPort.failFresh = true;
    auto blocked = new AgentSessionController(blockedPort);
    assert(!blocked.stage(area.descriptor(corrupt.id)).ok());
    blocked.block(area.descriptor(corrupt.id), "corrupt history");
    assert(!blocked.stageFresh(area.descriptor(corrupt.id)).ok());
    blocked.block(area.descriptor(corrupt.id), "fresh recovery unavailable");
    assert(blocked.sessionBlocked && !blocked.hasValidAssignment);
    auto rejected = blocked.commit(parseJSON(`{"messages":[]}`), 1);
    assert(rejected.kind == PersistenceKind.error);
    assert(blockedPort.saves == 0 && corruptPath.read() == corruptBytes);
}

private final class RecordingSessionRequests : ActorSessionRequestPort {
    AssignSession[] sent;

    override void send(AssignSession request) {
        sent ~= request;
    }
}

@("session host defers last-click-wins and persists only acknowledged activation")
@system unittest {
    auto area = StoreArea.create("last_click_host");
    scope (exit)
        area.cleanup();
    auto current = area.store.create();
    auto first = area.store.create();
    auto second = area.store.create();
    auto third = area.store.create();
    auto currentDescriptor = area.descriptor(current.id);
    auto currentLoad = (new SessionPortAdapter(area.root.Path)).load(currentDescriptor);
    assert(currentLoad.ok());
    auto transport = new RecordingSessionRequests;
    bool executing;
    string[] persisted;
    ActorSessionHostCallbacks callbacks;
    callbacks.executionActive = () => executing;
    callbacks.persistSelected = (string id) { persisted ~= id; return null; };
    auto host = new ActorSessionHost(transport, area.store, callbacks);
    host.initialize(currentLoad.meta, AgentLifecycleState.waiting);
    assert(persisted == [current.id.get]);
    assert(!host.select(SessionId("../outside")) && transport.sent.length == 0);
    assert(persisted.length == 1);

    executing = true;
    assert(host.select(first.id) && host.select(second.id));
    assert(transport.sent.length == 0);
    TurnTerminal terminal;
    terminal.runId = "run-1";
    terminal.terminalId = "terminal-1";
    terminal.session = currentLoad.meta;
    terminal.execution.kind = ExecutionKind.failed;
    host.turnTerminal(terminal);
    assert(transport.sent.length == 0,
            "executionActive must defer independent of execution outcome");
    terminal.presentation.kind = PresentationKind.recoveryRequired;
    host.turnTerminal(terminal);
    assert(host.selectionError.canFind("valid committed view"));
    terminal.presentation.kind = PresentationKind.success;
    executing = false;
    host.turnTerminal(terminal);
    assert(transport.sent.length == 0,
            "terminal success must not bypass the final/ready settlement");
    assert(host.select(second.id));
    assert(transport.sent.length == 0, "final acknowledgment alone must not send an assignment");
    SessionSwitchFinalization settled;
    settled.runId = terminal.runId;
    settled.terminalId = terminal.terminalId;
    settled.successful = true;
    auto staleSettlement = settled;
    staleSettlement.runId = "older-run";
    assert(!host.sessionSwitchFinalized(staleSettlement));
    assert(transport.sent.length == 0);
    assert(host.sessionSwitchFinalized(settled));
    assert(transport.sent.length == 1);
    assert(transport.sent[0].descriptor.sessionId == second.id.get);

    assert(host.select(third.id));
    assert(transport.sent.length == 1, "a newer click must wait for the in-flight assignment");
    ActiveSessionChanged secondChanged;
    secondChanged.operationId = transport.sent[0].requestId;
    secondChanged.oldActiveId = current.id.get;
    secondChanged.newActiveId = second.id.get;
    secondChanged.result = CommandResult(secondChanged.operationId,
            CommandResultKind.succeeded, null);
    auto secondLoad = (new SessionPortAdapter(area.root.Path)).load(area.descriptor(second.id));
    secondLoad.meta.title = "merged active title";
    secondChanged.session = secondLoad.meta;
    assert(host.activeSessionChanged(secondChanged));
    assert(persisted == [current.id.get, second.id.get]);
    assert(transport.sent.length == 2);
    assert(transport.sent[1].descriptor.sessionId == third.id.get);
    assert(!host.activeSessionChanged(secondChanged));
    assert(persisted.length == 2);

    auto thirdRequest = transport.sent[1];
    ActiveSessionChanged thirdFailed;
    thirdFailed.operationId = thirdRequest.requestId;
    thirdFailed.oldActiveId = second.id.get;
    thirdFailed.result = CommandResult(thirdRequest.requestId,
            CommandResultKind.failed, "injected target load failure");
    thirdFailed.session = secondLoad.meta;
    assert(host.activeSessionChanged(thirdFailed));
    assert(host.currentSnapshot.descriptor.sessionId == second.id.get);
    assert(host.selectionPending && host.selectionError.canFind("injected target load failure"));
    assert(transport.sent.length == 2 && persisted.length == 2);
    auto merged = host.mergeSidebar(area.store.list());
    bool foundMerged;
    foreach (item; merged) {
        if (item.id == second.id) {
            assert(item.title == "merged active title");
            foundMerged = true;
        }
    }
    assert(foundMerged);

    executing = true;
    assert(host.select(first.id));
    assert(transport.sent.length == 2);
    host.shutdown();
    host.ready();
    assert(transport.sent.length == 2 && !host.selectionPending);
}

@("session host retains a pending target when required view settlement fails")
@system unittest {
    auto area = StoreArea.create("failed_view_settlement");
    scope (exit)
        area.cleanup();
    auto current = area.store.create();
    auto target = area.store.create();
    auto currentLoad = (new SessionPortAdapter(area.root.Path)).load(area.descriptor(current.id));
    auto transport = new RecordingSessionRequests;
    bool executing = true;
    ActorSessionHostCallbacks callbacks;
    callbacks.executionActive = () => executing;
    auto host = new ActorSessionHost(transport, area.store, callbacks);
    host.initialize(currentLoad.meta, AgentLifecycleState.waiting);
    assert(host.select(target.id));
    executing = false;
    TurnTerminal terminal;
    terminal.runId = "run-final";
    terminal.terminalId = "terminal-final";
    terminal.session = currentLoad.meta;
    host.turnTerminal(terminal);
    assert(transport.sent.length == 0 && host.selectionPending);
    SessionSwitchFinalization failed;
    failed.runId = terminal.runId;
    failed.terminalId = terminal.terminalId;
    failed.error = "ready retries exhausted";
    assert(host.sessionSwitchFinalized(failed));
    assert(transport.sent.length == 0);
    assert(host.selectionPending && host.selectionError.canFind("ready retries exhausted"));
    assert(host.select(target.id));
    assert(transport.sent.length == 0, "a failed settled view must not be bypassed by reselection");
}

@("session host defers for pipeline display and reports selected-state save failure")
@system unittest {
    auto area = StoreArea.create("display_and_state_failures");
    scope (exit)
        area.cleanup();
    auto current = area.store.create();
    auto target = area.store.create();
    auto currentLoad = (new SessionPortAdapter(area.root.Path)).load(area.descriptor(current.id));
    auto transport = new RecordingSessionRequests;
    bool displayActive = true;
    string[] persistAttempts;
    string[] notices;
    ActorSessionHostCallbacks callbacks;
    callbacks.displayActive = () => displayActive;
    callbacks.notice = (string message) { notices ~= message; };
    callbacks.persistSelected = (string id) {
        persistAttempts ~= id;
        return "injected state save failure";
    };
    auto host = new ActorSessionHost(transport, area.store, callbacks);
    host.initialize(currentLoad.meta, AgentLifecycleState.waiting);
    assert(host.select(target.id));
    assert(transport.sent.length == 0, "pipeline display must defer assignment");
    displayActive = false;
    host.ready();
    assert(transport.sent.length == 1);

    auto request = transport.sent[0];
    ActiveSessionChanged changed;
    changed.operationId = request.requestId;
    changed.newActiveId = target.id.get;
    changed.result = CommandResult(request.requestId, CommandResultKind.succeeded, null);
    changed.session = (new SessionPortAdapter(area.root.Path)).load(
            area.descriptor(target.id)).meta;
    assert(host.activeSessionChanged(changed));
    assert(host.currentSnapshot.descriptor.sessionId == target.id.get);
    assert(!host.selectionPending);
    assert(persistAttempts == [current.id.get, target.id.get]);
    assert(notices[$ - 1].canFind("Selected-session state was not saved"));

    assert(host.select(current.id));
    assert(transport.sent.length == 2,
            "a failed selected-state save must not block a new assignment");
}
