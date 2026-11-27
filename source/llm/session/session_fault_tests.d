/// Fault matrix for staged active deletion and acknowledged active metadata.
module llm.session.session_fault_tests;

version (unittest) {
    import std.algorithm : canFind;
    import std.datetime : Duration;
    import std.file : mkdir, read, readText, remove;
    import std.json : JSONValue, parseJSON;

    import llm.agent.protocol;
    import llm.agent.session_controller;
    import llm.agent.session_port;
    import llm.app_agent.actor_session_host;
    import llm.app_agent.session_port_adapter;
    import llm.session.store;
    import llm.session.types;
    import llm.test_util : testArea;
    import my.path : Path;

    private final class FaultSessionStore : SessionStore {
        bool useInjectedRemoval;
        SessionDeleteResult injectedRemoval;
        string[] removals;

        this(Path path) {
            super(path);
        }

        override SessionDeleteResult removeChecked(SessionId id) @safe {
            removals ~= id.get;
            if (useInjectedRemoval)
                return injectedRemoval;
            return super.removeChecked(id);
        }
    }

    private final class RecordingActiveRequests : ActorSessionRequestPort,
        ActorActiveSessionRequestPort {
            AssignSession[] assignments;
            StageSuccessor[] stages;
            ActivateSuccessor[] activations;
            RecoverActiveDelete[] recoveries;
            RenameActive[] renames;
            SetActivePin[] pins;

            override void send(AssignSession request) {
                assignments ~= request;
            }

            override void send(StageSuccessor request) {
                stages ~= request;
            }

            override void send(ActivateSuccessor request) {
                activations ~= request;
            }

            override void send(RecoverActiveDelete request) {
                recoveries ~= request;
            }

            override void send(RenameActive request) {
                renames ~= request;
            }

            override void send(SetActivePin request) {
                pins ~= request;
            }
        }

    private final class ActiveDeleteFixture {
        typeof(testArea("fixture")) area;
        FaultSessionStore store;
        SessionPortAdapter port;
        AgentSessionController controller;
        RecordingActiveRequests transport;
        ActorSessionHost host;
        SessionMeta current;
        SessionMeta successor;
        string selectedState;
        string selectedStateFailure;
        string activationPublicationFailure;
        string injectedLoadFailure;
        string[] persisted;
        string[] deletes;
        string[] loaded;
        string[] timerTokens;
        string runtimeSessionId;
        JSONValue runtimeDocument;
        ActiveSessionChanged lastActivation;
        CommandResult lastStageResult;
        ActiveDeleteResult[] deleteResults;
        ActiveMetadataResult[] metadataResults;
        string[] pinWrites;
        size_t publicationCalls;
        string pinWriteFailure;
        bool executing;
        bool displayActive;

        this(string name) {
            area = testArea(name);
            store = new FaultSessionStore(area.Path);
            current = store.create();
            successor = store.create();
            port = new SessionPortAdapter(area.Path);
            controller = new AgentSessionController(port);
            assert(controller.stage(descriptor(current.id)).ok());
            controller.activateStaged();
            auto original = parseJSON(readText(store.filePathFor(current.id).toString()));
            runtimeSessionId = current.id.get;
            runtimeDocument = original;
            transport = new RecordingActiveRequests;
            ActorSessionHostCallbacks callbacks;
            callbacks.executionActive = () => executing;
            callbacks.displayActive = () => displayActive;
            callbacks.persistSelected = (string id) {
                persisted ~= id;
                if (selectedStateFailure.length != 0)
                    return selectedStateFailure;
                selectedState = id;
                return null;
            };
            callbacks.persistPin = (SessionId id, bool pinned) {
                if (pinWriteFailure.length != 0)
                    return pinWriteFailure;
                pinWrites ~= id.get ~ ":" ~ (pinned ? "on" : "off");
                return null;
            };
            callbacks.deleteResult = (ActiveDeleteResult result) {
                deleteResults ~= result;
            };
            callbacks.metadataResult = (ActiveMetadataResult result) {
                metadataResults ~= result;
            };
            callbacks.scheduleAck = (ActorSessionAckTimeout timeout, Duration delay) {
                assert(delay == RequiredAckTimeout);
                timerTokens ~= timeout.operationId ~ ":" ~ timeout.requestId;
            };
            host = new ActorSessionHost(transport, store, callbacks);
            auto loaded = port.load(descriptor(current.id));
            assert(loaded.ok());
            host.initialize(loaded.meta, AgentLifecycleState.waiting);
        }

        AgentSessionDescriptor descriptor(SessionId id) {
            AgentSessionDescriptor result;
            result.sessionId = id.get;
            result.absolutePath = store.filePathFor(id).toString;
            return result;
        }

        void cleanup() {
            area.cleanup();
        }

        CommandResult stage(size_t index = 0, bool deliver = true) {
            lastStageResult = controller.stageSuccessor(transport.stages[index]);
            if (deliver)
                assert(host.commandResult(lastStageResult));
            return lastStageResult;
        }

        ActiveSessionChanged activate(size_t index = 0, bool deliver = true) {
            lastActivation = controller.activateSuccessor(transport.activations[index],
                    () => parseJSON(runtimeDocument.toString()),
                    (JSONValue document, string sessionId) {
                loaded ~= sessionId;
                runtimeDocument = parseJSON(document.toString());
                runtimeSessionId = sessionId;
                if (sessionId == injectedLoadFailure)
                    throw new Exception("injected successor resource failure");
            }, () => publishActivation());
            if (deliver)
                assert(host.activeSessionChanged(lastActivation));
            return lastActivation;
        }

        string publishActivation() {
            publicationCalls++;
            return activationPublicationFailure;
        }

        ActiveSessionChanged recover(size_t index, bool deliver = true) {
            auto request = transport.recoveries[index];
            auto actual = controller.snapshot();
            string error;
            if (actual.descriptor.sessionId != request.successorId) {
                error = "the actual active session does not match the deletion successor";
            } else {
                error = publishActivation();
            }
            ActiveSessionChanged changed;
            changed.operationId = request.operationId;
            changed.oldActiveId = request.expectedActiveId;
            changed.newActiveId = actual.descriptor.sessionId;
            changed.result = CommandResult(request.requestId, error.length == 0
                    ? CommandResultKind.succeeded : CommandResultKind.failed, error);
            changed.session = actual;
            if (deliver)
                assert(host.activeSessionChanged(changed));
            return changed;
        }

        ActiveSessionChanged rename(size_t index, bool deliver = true) {
            auto request = transport.renames[index];
            auto before = controller.snapshot();
            auto renamed = controller.renameActive(request.title);
            ActiveSessionChanged changed;
            changed.operationId = request.requestId;
            changed.oldActiveId = before.descriptor.sessionId;
            changed.newActiveId = before.descriptor.sessionId;
            changed.result = CommandResult(request.requestId, renamed.ok
                    ? CommandResultKind.succeeded : CommandResultKind.failed, renamed.error);
            changed.session = renamed.ok ? controller.snapshot() : before;
            if (deliver)
                assert(host.activeSessionChanged(changed));
            return changed;
        }

        ActiveSessionChanged pin(size_t index, bool deliver = true) {
            auto request = transport.pins[index];
            ActiveSessionChanged changed;
            changed.operationId = request.requestId;
            changed.oldActiveId = current.id.get;
            changed.newActiveId = current.id.get;
            changed.result = CommandResult(request.requestId, CommandResultKind.succeeded, null);
            changed.session = controller.snapshot();
            if (deliver)
                assert(host.activeSessionChanged(changed));
            return changed;
        }

        ActiveDeleteResult lastDeleteResult() {
            return host.lastDeleteResult();
        }

    }

    @("staging and pre-swap faults preserve the old assignment and never delete it")
    @system unittest {
        auto fixture = new ActiveDeleteFixture("stage_and_pre_swap_faults");
        scope (exit)
            fixture.cleanup();
        const oldBytes = fixture.store.filePathFor(fixture.current.id).read();
        const oldDocument = fixture.runtimeDocument.toString();
        assert(fixture.host.deleteActive(fixture.current.id));
        const successorPath = fixture.transport.stages[0].successor.absolutePath;
        remove(successorPath);
        mkdir(successorPath);

        assert(fixture.stage().kind == CommandResultKind.failed, fixture.lastStageResult.error);
        assert(fixture.transport.stages.length == 1 && fixture.transport.activations.length == 0);
        assert(fixture.controller.snapshot().descriptor.sessionId == fixture.current.id.get);
        assert(fixture.store.filePathFor(fixture.current.id).read() == oldBytes);
        assert(fixture.runtimeDocument.toString() == oldDocument);
        assert(fixture.store.removals.length == 0 && fixture.deleteResults.length == 1);

        fixture.cleanup();
        fixture = new ActiveDeleteFixture("activation_pre_swap_fault");
        const previousDocument = fixture.runtimeDocument.toString();
        const previousBytes = fixture.store.filePathFor(fixture.current.id).read();
        assert(fixture.host.deleteActive(fixture.current.id));
        assert(fixture.stage().kind == CommandResultKind.succeeded);
        fixture.injectedLoadFailure = fixture.transport.stages[0].successor.sessionId;
        auto changed = fixture.activate();
        assert(changed.result.kind == CommandResultKind.failed && changed.newActiveId.length == 0);
        assert(fixture.controller.snapshot().descriptor.sessionId == fixture.current.id.get);
        assert(fixture.runtimeSessionId == fixture.current.id.get);
        assert(fixture.runtimeDocument.toString() == previousDocument);
        assert(fixture.store.filePathFor(fixture.current.id).read() == previousBytes);
        assert(fixture.store.removals.length == 0);
        string delegate() noCachedPublication = () {
            assert(false, "a cached activation must not republish effects");
            return null;
        };
        auto duplicate = fixture.controller.activateSuccessor(fixture.transport.activations[0], () {
            assert(false, "a cached activation must not resnapshot the old body");
            return JSONValue.init;
        }, (JSONValue document, string id) {
            assert(false, "a cached activation must not load again");
        }, noCachedPublication);
        assert(duplicate == changed);
        assert(!fixture.host.activeSessionChanged(duplicate));
    }

    @(
            "selected-state persistence precedes old-file deletion and confirmed duplicate notFound is idempotent")
    @system unittest {
        auto fixture = new ActiveDeleteFixture("delete_ack_order");
        scope (exit)
            fixture.cleanup();
        assert(fixture.host.deleteActive(fixture.current.id));
        fixture.stage();
        auto changed = fixture.activate();
        assert(changed.result.kind == CommandResultKind.succeeded);
        assert(fixture.persisted == [
            fixture.current.id.get, fixture.successor.id.get
        ]);
        assert(fixture.store.removals == [fixture.current.id.get]);
        assert(!fixture.store.has(fixture.current.id) && fixture.store.has(fixture.successor.id));
        assert(fixture.selectedState == fixture.successor.id.get);
        assert(fixture.host.hasDeleteCompletion);
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.succeeded);
        auto operationId = fixture.lastDeleteResult.operationId;
        assert(fixture.host.resynchronizeActiveDeletion(operationId));
        assert(fixture.store.removals == [
            fixture.current.id.get, fixture.current.id.get
        ]);
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.succeeded);
        assert(fixture.transport.activations.length == 1,
                "a confirmed disk cleanup must not replay activation");
    }

    @(
            "stage and activation retries are bounded; resync resolves an unknown activation without replaying the swap")
    @system unittest {
        auto fixture = new ActiveDeleteFixture("ack_retry_and_resync");
        scope (exit)
            fixture.cleanup();
        assert(fixture.host.deleteActive(fixture.current.id));
        fixture.stage(0, false);
        foreach (attempt; 1 .. RequiredAckAttempts + 1) {
            ActorSessionAckTimeout timeout;
            timeout.operationId = fixture.transport.stages[0].operationId;
            timeout.requestId = fixture.transport.stages[0].requestId;
            timeout.attempt = cast(uint) attempt;
            assert(fixture.host.ackTimeout(timeout));
            if (attempt == 1)
                assert(!fixture.host.ackTimeout(timeout),
                        "a stale attempt must not advance retries");
        }
        assert(fixture.transport.stages.length == RequiredAckAttempts);
        assert(!fixture.host.activeOperationPending && fixture.store.has(fixture.current.id));
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.timedOut);
        assert(!fixture.host.commandResult(fixture.lastStageResult));

        assert(!fixture.host.resynchronizeActiveDeletion(fixture.lastDeleteResult.operationId),
                "staging never attempted an assignment, so cached recovery must not be offered");
        assert(fixture.host.deleteActive(fixture.current.id));
        assert(fixture.stage(fixture.transport.stages.length - 1)
                .kind == CommandResultKind.succeeded, fixture.lastStageResult.error);
        auto changed = fixture.activate();
        assert(changed.result.kind == CommandResultKind.succeeded);
        assert(fixture.loaded == [fixture.successor.id.get]);
        string delegate() noCachedPublication = () {
            assert(false, "a cached activation must not republish effects");
            return null;
        };
        auto duplicate = fixture.controller.activateSuccessor(fixture.transport.activations[0], () {
            assert(false);
            return JSONValue.init;
        }, (JSONValue document, string id) { assert(false); }, noCachedPublication);
        assert(duplicate == changed && fixture.loaded.length == 1);
        assert(!fixture.store.has(fixture.current.id));

        fixture.cleanup();
        fixture = new ActiveDeleteFixture("activation_timeout");
        assert(fixture.host.deleteActive(fixture.current.id));
        fixture.stage();
        auto lostActivation = fixture.activate(0, false);
        assert(lostActivation.result.kind == CommandResultKind.succeeded);
        assert(fixture.controller.snapshot().descriptor.sessionId == fixture.successor.id.get);
        foreach (attempt; 1 .. RequiredAckAttempts + 1) {
            ActorSessionAckTimeout timeout;
            timeout.operationId = fixture.transport.activations[0].operationId;
            timeout.requestId = fixture.transport.activations[0].requestId;
            timeout.attempt = cast(uint) attempt;
            assert(fixture.host.ackTimeout(timeout));
        }
        assert(fixture.transport.activations.length == RequiredAckAttempts);
        assert(fixture.store.has(fixture.current.id) && fixture.store.removals.length == 0);
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.timedOut);
        assert(fixture.host.resynchronizeActiveDeletion(fixture.lastDeleteResult.operationId));
        assert(fixture.transport.activations.length == RequiredAckAttempts,
                "recovery must obtain fresh current-state evidence without replaying the swap");
        assert(fixture.transport.recoveries.length == 1);
        auto recovery = fixture.recover(0);
        assert(recovery.result.requestId == fixture.transport.recoveries[0].requestId);
        assert(recovery.operationId == fixture.lastDeleteResult.operationId);
        assert(!fixture.store.has(fixture.current.id));
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.succeeded);
    }

    @("selected-state save failure never deletes; an explicit handshake can recover")
    @system unittest {
        auto fixture = new ActiveDeleteFixture("selected_state_save_fault");
        scope (exit)
            fixture.cleanup();
        fixture.selectedStateFailure = "injected state.json failure";
        assert(fixture.host.deleteActive(fixture.current.id));
        fixture.stage();
        fixture.activate();
        assert(fixture.store.has(fixture.current.id) && fixture.store.removals.length == 0);
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.failed);
        assert(fixture.lastDeleteResult.error.canFind("state.json"));
        assert(fixture.deleteResults.length == 1);
        assert(fixture.selectedState == fixture.current.id.get);

        fixture.selectedStateFailure = null;
        assert(fixture.host.resynchronizeActiveDeletion(fixture.lastDeleteResult.operationId));
        assert(fixture.store.removals == [fixture.current.id.get]);
        assert(fixture.selectedState == fixture.successor.id.get);
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.succeeded);
    }

    @("post-swap removal failure is partial, and unknown notFound does not prove deletion")
    @system unittest {
        auto fixture = new ActiveDeleteFixture("old_delete_failure");
        scope (exit)
            fixture.cleanup();
        fixture.store.useInjectedRemoval = true;
        fixture.store.injectedRemoval = SessionDeleteResult(SessionDeleteStatus.failed,
                "I/O denied");
        assert(fixture.host.deleteActive(fixture.current.id));
        fixture.stage();
        fixture.activate();
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.partial);
        assert(fixture.lastDeleteResult.error.canFind("successor activation"));
        assert(!fixture.lastDeleteResult.oldDeleted);
        assert(fixture.store.has(fixture.current.id) && fixture.store.has(fixture.successor.id));
        assert(fixture.controller.snapshot().descriptor.sessionId == fixture.successor.id.get);

        fixture.cleanup();
        fixture = new ActiveDeleteFixture("unknown_not_found");
        fixture.store.useInjectedRemoval = true;
        fixture.store.injectedRemoval = SessionDeleteResult(SessionDeleteStatus.notFound, null);
        assert(fixture.host.deleteActive(fixture.current.id));
        fixture.stage();
        fixture.activate();
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.partial);
        assert(fixture.lastDeleteResult.error.canFind("notFound"));
        assert(fixture.store.has(fixture.current.id));
        assert(fixture.host.resynchronizeActiveDeletion(fixture.lastDeleteResult.operationId));
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.partial);
        assert(fixture.store.removals.length == 2);
    }

    @("restart does not resume pending disk cleanup")
    @system unittest {
        auto fixture = new ActiveDeleteFixture("restart_no_cleanup_replay");
        scope (exit)
            fixture.cleanup();
        fixture.store.useInjectedRemoval = true;
        fixture.store.injectedRemoval = SessionDeleteResult(SessionDeleteStatus.failed,
                "stop before delete");
        assert(fixture.host.deleteActive(fixture.current.id));
        fixture.stage();
        fixture.activate();
        const removalsBeforeRestart = fixture.store.removals.length;
        auto replacementRequests = new RecordingActiveRequests;
        auto replacement = new ActorSessionHost(replacementRequests, fixture.store);
        replacement.initialize(fixture.controller.snapshot(), AgentLifecycleState.waiting);
        replacement.ready();
        assert(replacement.currentSnapshot().descriptor.sessionId == fixture.successor.id.get);
        assert(fixture.store.removals.length == removalsBeforeRestart);
        assert(replacementRequests.stages.length == 0 && replacementRequests.activations.length == 0);
        assert(fixture.store.has(fixture.current.id));
    }

    @(
            "active metadata writes acknowledged runtime effects once and pin persistence waits for its result")
    @system unittest {
        auto fixture = new ActiveDeleteFixture("active_metadata_ack");
        scope (exit)
            fixture.cleanup();
        fixture.executing = true;
        assert(fixture.host.renameActive("agent title"));
        assert(fixture.transport.renames.length == 1 && fixture.pinWrites.length == 0);
        auto renamed = fixture.rename(0, false);
        assert(fixture.pinWrites.length == 0);
        assert(fixture.host.activeSessionChanged(renamed));
        assert(fixture.host.currentSnapshot().title == "agent title");
        assert(fixture.metadataResults.length == 1);
        assert(!fixture.host.activeSessionChanged(renamed));
        assert(fixture.metadataResults.length == 1);

        assert(fixture.host.setActivePin(true));
        auto pinned = fixture.pin(0, false);
        assert(fixture.pinWrites.length == 0);
        assert(fixture.host.activeSessionChanged(pinned));
        assert(fixture.pinWrites == [fixture.current.id.get ~ ":on"]);
        assert(fixture.metadataResults[$ - 1].stateSaved);
        assert(!fixture.host.activeSessionChanged(pinned));
        assert(fixture.pinWrites.length == 1);

        fixture.pinWriteFailure = "injected pin state failure";
        assert(fixture.host.setActivePin(false));
        auto unpinned = fixture.pin(1, false);
        ActorSessionAckTimeout stale;
        stale.operationId = unpinned.operationId;
        stale.requestId = unpinned.result.requestId;
        stale.attempt = 0;
        assert(!fixture.host.ackTimeout(stale));
        assert(fixture.transport.pins.length == 2,
                "a stale metadata timer must not consume an acknowledgment attempt");
        assert(fixture.host.activeSessionChanged(unpinned));
        auto failedPin = fixture.host.lastMetadataResult();
        assert(failedPin.result.kind == CommandResultKind.failed);
        assert(failedPin.pinChange && !failedPin.pinned && !failedPin.stateSaved);
        assert(failedPin.result.error.canFind("pin state failure"));
        assert(fixture.pinWrites == [fixture.current.id.get ~ ":on"]);

        fixture.displayActive = true;
        assert(!fixture.host.renameActive("blocked") && !fixture.host.setActivePin(false));
        assert(!fixture.host.deleteActive(fixture.current.id));
        assert(fixture.transport.stages.length == 0);
        fixture.displayActive = false;
        assert(!fixture.host.deleteActive(fixture.current.id),
                "active delete must remain discarded while execution is running");
        assert(fixture.transport.stages.length == 0 && fixture.store.removals.length == 0);
    }

    @(
            "activation publication failure prevents disk cleanup and resynchronization preserves the successor")
    @system unittest {
        auto fixture = new ActiveDeleteFixture("activation_publication_fault");
        scope (exit)
            fixture.cleanup();
        const oldBytes = fixture.store.filePathFor(fixture.current.id).read();
        fixture.activationPublicationFailure = "injected projection failure";
        assert(fixture.host.deleteActive(fixture.current.id));
        assert(fixture.stage().kind == CommandResultKind.succeeded);
        auto changed = fixture.activate();
        assert(changed.result.kind == CommandResultKind.failed);
        assert(changed.result.error.canFind("projection failure"));
        assert(fixture.controller.snapshot().descriptor.sessionId == fixture.successor.id.get);
        assert(fixture.runtimeSessionId == fixture.successor.id.get);
        assert(fixture.store.filePathFor(fixture.current.id).read() == oldBytes);
        assert(fixture.selectedState == fixture.current.id.get);
        assert(fixture.persisted == [fixture.current.id.get]);
        assert(fixture.store.removals.length == 0);
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.failed);
        assert(fixture.deleteResults.length == 1);

        assert(fixture.host.resynchronizeActiveDeletion(fixture.lastDeleteResult.operationId));
        assert(fixture.transport.recoveries.length == 1);
        auto failedRecovery = fixture.recover(0);
        assert(failedRecovery.result.kind == CommandResultKind.failed);
        assert(failedRecovery.newActiveId == fixture.successor.id.get);
        assert(failedRecovery.result.error.canFind("projection failure"));
        assert(fixture.publicationCalls == 2,
                "recovery must invoke publication again rather than trusting the failed cached outcome");
        assert(fixture.transport.activations.length == 1,
                "current-state recovery must not replay activation");
        assert(fixture.store.filePathFor(fixture.current.id).read() == oldBytes);
        assert(fixture.store.removals.length == 0);
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.failed);
        assert(fixture.deleteResults.length == 2);

        fixture.activationPublicationFailure = null;
        assert(fixture.host.resynchronizeActiveDeletion(fixture.lastDeleteResult.operationId));
        assert(fixture.transport.recoveries.length == 2);
        assert(
                fixture.transport.recoveries[0].requestId
                != fixture.transport.recoveries[1].requestId);
        auto recovered = fixture.recover(1);
        assert(recovered.result.kind == CommandResultKind.succeeded);
        assert(recovered.operationId == failedRecovery.operationId);
        assert(fixture.publicationCalls == 3);
        assert(fixture.controller.snapshot().descriptor.sessionId == fixture.successor.id.get);
        assert(fixture.selectedState == fixture.successor.id.get);
        assert(fixture.store.removals == [fixture.current.id.get]);
        assert(!fixture.store.has(fixture.current.id));
        assert(fixture.store.has(fixture.successor.id));
        assert(fixture.port.load(fixture.descriptor(fixture.successor.id)).ok());
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.succeeded);
    }

    @("current-state recovery rejects a later assignment without deleting or republishing it")
    @system unittest {
        auto fixture = new ActiveDeleteFixture("recovery_different_assignment");
        scope (exit)
            fixture.cleanup();
        assert(fixture.host.deleteActive(fixture.current.id));
        fixture.stage();
        auto lost = fixture.activate(0, false);
        assert(lost.result.kind == CommandResultKind.succeeded);
        foreach (attempt; 1 .. RequiredAckAttempts + 1) {
            ActorSessionAckTimeout timeout;
            timeout.operationId = lost.operationId;
            timeout.requestId = lost.result.requestId;
            timeout.attempt = cast(uint) attempt;
            assert(fixture.host.ackTimeout(timeout));
        }

        auto latest = fixture.store.create();
        assert(fixture.controller.stage(fixture.descriptor(latest.id)).ok());
        fixture.controller.activateStaged();
        assert(fixture.host.resynchronizeActiveDeletion(lost.operationId));
        assert(fixture.transport.recoveries.length == 1);
        auto changed = fixture.recover(0);
        assert(changed.result.kind == CommandResultKind.failed);
        assert(changed.result.error.canFind("actual active session does not match"));
        assert(changed.newActiveId == latest.id.get);
        assert(fixture.host.currentSnapshot().descriptor.sessionId == latest.id.get);
        assert(fixture.publicationCalls == 1,
                "a mismatched current assignment must not be republished as if it were the successor");
        assert(fixture.store.has(fixture.current.id)
                && fixture.store.has(fixture.successor.id) && fixture.store.has(latest.id));
        assert(fixture.store.removals.length == 0);
        assert(fixture.transport.activations.length == RequiredAckAttempts);
        assert(fixture.lastDeleteResult.outcome == ActiveDeleteOutcome.failed);
        assert(!fixture.host.resynchronizeActiveDeletion(lost.operationId),
                "a definite different current assignment closes the uncertain candidate");
        assert(!fixture.host.assignmentTargets(fixture.current.id.get));
        assert(!fixture.host.assignmentTargets(fixture.successor.id.get));
    }

    @("checked removal distinguishes invalid, missing and real removal errors")
    @system unittest {
        auto area = testArea("checked_remove_status");
        scope (exit)
            area.cleanup();
        auto store = new SessionStore(area.Path);
        assert(store.removeChecked(SessionId("../invalid")).status == SessionDeleteStatus.failed);
        auto meta = store.create();
        store.remove(meta.id);
        assert(store.removeChecked(meta.id).status == SessionDeleteStatus.notFound);
        auto blocked = store.create();
        auto blockedPath = store.filePathFor(blocked.id).toString();
        remove(blockedPath);
        mkdir(blockedPath);
        auto failed = store.removeChecked(blocked.id);
        assert(failed.status == SessionDeleteStatus.failed && failed.error.length != 0);
        auto target = store.create();
        assert(store.removeChecked(target.id).status == SessionDeleteStatus.deleted);
    }
}
