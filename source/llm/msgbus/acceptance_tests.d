/// The message bus acceptance suite: one named unittest per acceptance row, the latency measurement, the death-is-terminal tests and the delivery-seam tests, all against the stub participant - no model, no sleeps.
/// The body runs on its own thread wired to `MsgbusStubParticipant` endpoints through recording sinks, so every assertion is on a value. The death tests put it behind a real `MessageBusActor`.
module llm.msgbus.acceptance_tests;

version (unittest) {
    import core.time : Duration, msecs;
    import std.algorithm : canFind, count, filter, sort;
    import std.array : array, replicate;
    import std.conv : to;
    import std.datetime : Clock, dur;
    import std.datetime.stopwatch : AutoStart, StopWatch;
    import std.json : JSONType, JSONValue, parseJSON;
    import std.string : startsWith;
    import std.sumtype : SumType, match;

    import my.actor : ActorShell, ExitReason, StrongAddress, WeakAddress,
        makeAddress, makeSystem, scopedActor;
    import my.actor.msg : sendExit;
    import my.actor.registration : implActor;
    import my.path : Path;

    import llm.agent : Agent;
    import llm.app_agent : actorSink; // the production sink, test-only import
    import llm.config : CodeModelConfig, LlmConfig, MessageBusConfig, SummaryModelConfig;
    import llm.msgbus.actor : MessageBusActor;
    import llm.msgbus.core : MessageBus;
    import llm.msgbus.endpoint : BusEndpoint, BusParticipantCalls;
    import llm.msgbus.log : BusDiagnosticKind;
    import llm.msgbus.participant : MsgbusStubParticipant;
    import llm.msgbus.tools : withMsgbusExcluded;
    import llm.msgbus.types : BusBatch, BusBatchItem, BusError, BusKind, BusOk, BusOutcome, BusParticipantInfo,
        BusRefusal, BusRole, BusSnapshot, BusTopicInfo, BusTopicKind, BusWake,
        ClientToken, ParticipantId, TopicName, formatRefusal;
    import llm.tool_call : descAllFunctions, executeFunc, getFunctions;

    // Harness: a bus body wired to stub participants by endpoint identity.

    /// The participant's side of a pause sweep: the sweep id lands here when its stub is told to stop.
    /// With `forward` set it acks the bus at once. Without it the ack waits in `flush()` - a participant that was told to stop but has not actually stopped yet.
    private final class StubAcks : BusParticipantCalls {
        MessageBus bus;
        ClientToken token;
        bool forward = true;
        ulong[] received; /// every sweep id the stub acked (its `busPause` landed)
        private ulong[] deferred_;

        void pauseAck(ulong sweepId) @safe {
            received ~= sweepId;
            if (forward && token.valid())
                bus.pauseAck(token, sweepId);
            else
                deferred_ ~= sweepId;
        }

        /// The participant has actually stopped: deliver the acks it received while it was still running.
        void flush() @safe {
            auto pending = deferred_;
            deferred_ = null;
            foreach (sweepId; pending)
                bus.pauseAck(token, sweepId);
        }
    }

    /// One registered participant the rig can address: its identity and token, the stable endpoint address (kept alive by the rig) and the stub behind it.
    private struct Member {
        ParticipantId id;
        ClientToken token;
        StrongAddress address;
        MsgbusStubParticipant stub;
        StubAcks acks;
    }

    /// A bus body whose delivery, pause and resume sinks reach stub participants by endpoint identity.
    /// Every hand-over the body makes therefore lands in a stub's recorded batches (or its pause/resume counters), which is what the acceptance rows assert on.
    private final class BusRig {
        MessageBus bus;
        private MsgbusStubParticipant[ulong] stubs_;
        private StrongAddress[] keep_;
        /// The one endpoint whose deliveries answer `false`, and the released address that answer is taken from: the production sink's only `false`.
        private ulong refusedHash_;
        private WeakAddress releasedEndpoint_;

        this(MessageBusConfig conf = MessageBusConfig.init) @safe {
            bus = new MessageBus(conf, &deliver, &pauseOne, &resumeOne);
        }

        private bool deliver(WeakAddress endpoint, BusBatch batch) @safe {
            if (refusedHash_ != 0 && endpoint.toHash == refusedHash_) // The production sink's one `false` is a released address:
                // `lock()` is empty, so `actorSink` refuses the delivery.
                return actorSink(releasedEndpoint_, batch);
            auto stub = endpoint.toHash in stubs_;
            assert(stub !is null, "delivery to an endpoint no member owns");
            (*stub).busDeliver(batch);
            return true;
        }

        /// Answers every delivery to `member`'s endpoint with the production sink's `false`: it is handed a released address, the one input `actorSink` refuses.
        /// A killed actor is another path - its address stays non-null and its death arrives as a `DownMsg`.
        void refuseDeliveries(Member member) @safe {
            // Keyed the way the rig's `stubs_` and `deliver` compare endpoints: through a `WeakAddress`, not the `StrongAddress` handle.
            auto weak = member.address.weakRef;
            refusedHash_ = weak.toHash;
            weak.release();
            releasedEndpoint_ = weak;
        }

        private void pauseOne(WeakAddress endpoint, ulong sweepId) @safe {
            auto stub = endpoint.toHash in stubs_;
            assert(stub !is null, "pause to an endpoint no member owns");
            (*stub).busPause(sweepId);
        }

        private void resumeOne(WeakAddress endpoint) @safe {
            auto stub = endpoint.toHash in stubs_;
            assert(stub !is null, "resume to an endpoint no member owns");
            (*stub).busResume();
        }

        /// Register a participant with its endpoint already attached.
        Member add(ParticipantId id, BusRole role, string[] subscriptions = null,
                bool autoAck = false) @safe {
            return join(id, role, subscriptions, true, autoAck);
        }

        /// Register a participant with no endpoint yet: everything addressed to it lands in its attachment buffer until `attach`.
        Member addUnattached(ParticipantId id, BusRole role, string[] subscriptions = null) @safe {
            return join(id, role, subscriptions, false, false);
        }

        /// Register a participant whose endpoint is a manually pumped actor shell: the rig's recording sink still lands every batch in `stub`, while the address the body monitors is the shell's, so a `sendExit` on it is a death the bus receives as a real `DownMsg`.
        /// The returned `Member` carries the shell's strong address (`lock()`) and no `acks`: the stub has no client, and these tests never pause it.
        Member addShell(ParticipantId id, BusRole role, ActorShell* shell,
                MsgbusStubParticipant stub, string[] subscriptions = null) @safe {
            stubs_[shell.address.toHash] = stub;
            auto token = bus.register(id, role, shell.address, subscriptions,
                    id).mustSucceed("registering " ~ id);
            return Member(id, token, shell.address.lock(), stub, null);
        }

        private Member join(ParticipantId id, BusRole role,
                string[] subscriptions, bool attach, bool autoAck) @safe {
            auto address = makeAddress();
            // The stub is reachable by endpoint before register runs: a register during a live pause egresses the pause from inside the call.
            auto acks = new StubAcks;
            acks.bus = bus;
            acks.forward = autoAck;
            auto stub = new MsgbusStubParticipant(acks);
            stubs_[address.weakRef.toHash] = stub;
            keep_ ~= address;
            auto token = bus.register(id, role, attach ? address.weakRef
                    : WeakAddress.init, subscriptions, id).mustSucceed("registering " ~ id);
            acks.token = token;
            return Member(id, token, address, stub, acks);
        }
    }

    /// Every item the participant's stub has been handed, in arrival order.
    private BusBatchItem[] itemsFor(Member member) @safe {
        BusBatchItem[] items;
        foreach (batch; member.stub.batches())
            items ~= batch.items;
        return items;
    }

    /// The `data.op` of an object payload, or null for anything else.
    /// `@trusted`, not `@safe`: `JSONValue.opIndex` is still `@system` in this Phobos. The body only reads the key and never escapes the reference.
    private string objectOp(const JSONValue data) @trusted {
        if (data.type != JSONType.object)
            return null;
        auto op = "op" in data;
        return op is null ? null : op.str;
    }

    /// How many items carry `data.op == op`.
    private size_t opCount(const BusBatchItem[] items, string op) @safe {
        return items.filter!(item => objectOp(item.data) == op).count;
    }

    /// The snapshot row for `id`; fails the test when the snapshot has no such participant.
    private BusParticipantInfo participantIn(const BusSnapshot snapshot, ParticipantId id) @safe {
        foreach (row; snapshot.participants)
            if (row.id == id)
                return row;
        assert(0, "no participant '" ~ id ~ "' in the snapshot");
        return BusParticipantInfo.init;
    }

    /// True when the topic listing contains `name`.
    private bool hasTopic(const BusTopicInfo[] listed, TopicName name) @safe {
        foreach (row; listed)
            if (row.name == name)
                return true;
        return false;
    }

    /// How many diagnostics of `kind` the log holds.
    private size_t diagnosticCount(MessageBus bus, BusDiagnosticKind kind) @safe {
        return bus.log().diagnostics().filter!(entry => entry.kind == kind).count;
    }

    /// The refusal carried by `result`; fails the test when it carries a value.
    private BusRefusal mustRefuse(T)(SumType!(T, BusRefusal) result, string context = null) @safe {
        return result.match!((T value) {
            assert(0, prefix(context) ~ "expected a refusal, got a value");
            return BusRefusal();
        }, (BusRefusal refusal) => refusal);
    }

    /// The value carried by `result`; fails the test when it carries a refusal.
    private T mustSucceed(T)(SumType!(T, BusRefusal) result, string context = null) @safe {
        return result.match!((T value) => value, (BusRefusal refusal) {
            assert(0, prefix(context) ~ "unexpected " ~ formatRefusal(refusal));
            return T.init;
        });
    }

    /// Passes when `outcome` is success; fails with the refusal otherwise.
    private void mustBeOk(BusOutcome outcome, string context = null) @safe {
        outcome.match!((BusOk ok) => true, (BusRefusal refusal) {
            assert(0, prefix(context) ~ "unexpected " ~ formatRefusal(refusal));
            return false;
        });
    }

    /// The refusal carried by `outcome`; fails the test when it succeeded.
    private BusRefusal mustRefuseOutcome(BusOutcome outcome, string context = null) @safe {
        return outcome.match!((BusOk ok) {
            assert(0, prefix(context) ~ "expected a refusal, got success");
            return BusRefusal();
        }, (BusRefusal refusal) => refusal);
    }

    private string prefix(string context) @safe pure nothrow {
        return context is null ? "" : context ~ ": ";
    }

    /// The advertised tool names of an agent's model-facing array.
    private string[] advertisedNames(JSONValue[] tools) {
        string[] names;
        foreach (tool; tools)
            names ~= tool["function"]["name"].str;
        return names;
    }

    /// A minimal `LlmConfig` for a real `Agent` with no network, no skills and no RAG: one code model and one summary model, and a prompt dir holding the shipped templates.
    private LlmConfig soloAgentConfig(string promptDir) @safe {
        LlmConfig conf;
        conf.disableSkills = true;
        conf.promptDir = [promptDir.Path];
        conf.workArea = promptDir.Path;
        CodeModelConfig model;
        model.modelName = "test-code-model";
        model.contextSize = 8192;
        conf.codeModels ~= model;
        SummaryModelConfig summary;
        summary.modelName = "test-summary-model";
        summary.contextSize = 8192;
        summary.contextChunkSize = 8192;
        conf.summaryModel = summary;
        return conf;
    }

    /// Put `bus` behind a real `MessageBusActor` on `shell` and run its launch hook: `onSpawn` names the shell as the address a death is reported to, so an endpoint's `sendExit` reaches `onDownMessage` as a real `DownMsg`.
    private void attachBusActor(MessageBus bus, ActorShell* shell) @safe {
        implActor(new MessageBusActor(bus), shell);
        shell.process(Clock.currTime);
    }

    /// The endpoint actor the death tests kill: the rig's recording sink lands the batches in the stub beside it, so this actor holds no state.
    /// `ping` gives it one message method so its shell stays active until the exit.
    private final class EndpointActor {
        void ping() @safe nothrow {
        }
    }

    /// Drives two manually pumped shells together: the deterministic path a death takes - the monitor's `DownMsg` at the bus shell, then `deregister`.
    private void pump(ActorShell* first, ActorShell* second, size_t rounds = 6) @safe {
        foreach (_; 0 .. rounds) {
            first.process(Clock.currTime);
            second.process(Clock.currTime);
        }
    }
}

@("send to unknown id is refused and the turn continues") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor);
    auto worker = rig.add("w-1", BusRole.worker);

    auto refused = rig.bus.send(root.token, "w-404", JSONValue([
        "n": JSONValue(1)
    ])).mustRefuse("a send to an unknown id is refused");
    assert(refused.code == BusError.unknown_recipient, formatRefusal(refused));

    auto after = rig.bus.query();
    auto sender = participantIn(after, "root");
    assert(sender.outstandingHeld == 0 && rig.bus.pendingFor("root").length == 0,
            "a refused send enters no blackout for the sender");
    assert(sender.state == "idle", "the sender is still idle: " ~ sender.state);
    assert(after.acceptedCount == 0 && after.nextId == 1,
            "the refused send is no accepted envelope and consumed no id");

    // The turn continues: the next send is accepted and delivered.
    auto id = rig.bus.send(root.token, "w-1", JSONValue(["n": JSONValue(2)]))
        .mustSucceed("the turn continues after the refusal");
    auto items = itemsFor(worker);
    assert(items.length == 1 && items[0].id == id, "the following notice is delivered");
}

@("request while the target holds a replyId is refused") unittest {
    auto rig = new BusRig;
    auto a = rig.add("a", BusRole.supervisor);
    auto b = rig.add("b", BusRole.worker);
    auto c = rig.add("c", BusRole.worker);
    auto data = JSONValue(["q": JSONValue(1)]);

    rig.bus.ask(a.token, "b", data, BusWake.all).mustSucceed("a may ask b");
    rig.bus.ask(b.token, "c", data, BusWake.all)
        .mustSucceed("b holds a replyId; c holds none, so b may ask c");

    auto refused = rig.bus.ask(a.token, "b", data, BusWake.all)
        .mustRefuse("asking a participant that holds a replyId would close a wait cycle");
    assert(refused.code == BusError.would_deadlock, formatRefusal(refused));
    assert(rig.bus.query().outstanding.length == 2,
            "the refused request opened no outstanding entry");
}

@("nested chain closing on the first sender is refused at the closing edge") unittest {
    auto rig = new BusRig;
    auto a = rig.add("a", BusRole.supervisor);
    auto b = rig.add("b", BusRole.worker);
    auto c = rig.add("c", BusRole.worker);
    auto data = JSONValue(["q": JSONValue(1)]);

    rig.bus.ask(a.token, "b", data, BusWake.all).mustSucceed("a -> b opens the chain");
    rig.bus.ask(b.token, "c", data, BusWake.all).mustSucceed("b -> c extends the chain");

    auto refused = rig.bus.ask(c.token, "a", data, BusWake.all)
        .mustRefuse("c -> a closes the cycle on the first sender, who holds its request");
    assert(refused.code == BusError.would_deadlock, formatRefusal(refused));
    assert(rig.bus.query().outstanding.length == 2,
            "only the closing edge refused; the two earlier requests stay open");
}

@("reply from a non-owner of the replyId is refused and the request stays open") unittest {
    auto rig = new BusRig;
    auto a = rig.add("a", BusRole.supervisor);
    auto b = rig.add("b", BusRole.worker);
    auto c = rig.add("c", BusRole.worker);
    auto data = JSONValue(["q": JSONValue(1)]);

    const requestId = rig.bus.ask(a.token, "b", data, BusWake.all).mustSucceed("a asks b");

    auto refused = rig.bus.reply(c.token, requestId, JSONValue([
        "ok": JSONValue(true)
    ])).mustRefuse("c is not the request's responder");
    assert(refused.code == BusError.not_permitted, formatRefusal(refused));

    auto waiting = rig.bus.pendingFor("a");
    assert(waiting.length == 1 && waiting[0].replyId == requestId
            && !waiting[0].owedByMe, "the request stays open for its requester");
    auto owed = rig.bus.pendingFor("b");
    assert(owed.length == 1 && owed[0].replyId == requestId && owed[0].owedByMe,
            "and is still owed by its responder");

    rig.bus.reply(b.token, requestId, JSONValue(["ok": JSONValue(true)]))
        .mustBeOk("the owner can still answer the request it holds");
}

@("terminating with requests in the attachment buffer resolves every replyId") unittest {
    auto rig = new BusRig;
    auto a = rig.add("a", BusRole.supervisor);
    auto c = rig.add("c", BusRole.worker);
    auto b = rig.addUnattached("b", BusRole.worker);

    const first = rig.bus.ask(a.token, "b", JSONValue(["q": JSONValue(1)]),
            BusWake.all).mustSucceed("the request to an unattached responder is accepted");
    const second = rig.bus.ask(c.token, "b", JSONValue(["q": JSONValue(2)]),
            BusWake.all).mustSucceed("the second requester's request is accepted too");
    assert(participantIn(rig.bus.query(), "b").queueDepth == 2,
            "both requests sit in the responder's attachment buffer");

    rig.bus.deregister("b", "responder gone").mustBeOk("the responder's exit succeeds");

    assert(rig.bus.pendingFor("a").length == 0 && rig.bus.pendingFor("c")
            .length == 0, "every replyId is resolved");
    auto toA = itemsFor(a);
    assert(toA.length == 1 && toA[0].replyId == first, "a holds one item for its replyId");
    assert(objectOp(toA[0].data) == "recipient_stopped",
            "a's item says the recipient stopped: " ~ objectOp(toA[0].data));
    auto toC = itemsFor(c);
    assert(toC.length == 1 && toC[0].replyId == second, "c holds one item for its replyId");
    assert(objectOp(toC[0].data) == "recipient_stopped",
            "c's item says the recipient stopped: " ~ objectOp(toC[0].data));
    assert(b.stub.itemCount() == 0, "the stopped participant was handed nothing");
}

@("terminating with an owned topic removes it and notifies subscribers") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor);
    rig.bus.createTopic(root.token, "plan", BusTopicKind.owned)
        .mustSucceed("the owner creates an owned topic");
    auto w1 = rig.add("w-1", BusRole.worker, ["plan"]);
    auto w2 = rig.add("w-2", BusRole.worker, ["plan"]);

    rig.bus.deregister("root", "owner gone").mustBeOk("the owner's exit succeeds");

    assert(!hasTopic(rig.bus.topics(), "plan"), "the owned topic is removed with its owner");
    foreach (member; [w1, w2]) {
        auto items = itemsFor(member);
        assert(items.length == 1, "each subscriber is told once");
        assert(objectOp(items[0].data) == "topic_removed",
                "the subscriber receives a topic_removed event: " ~ objectOp(items[0].data));
        assert(items[0].kind == BusKind.event, "it is a bus event");
    }
}

@("terminating leaving a shared topic empty removes it only once the creator is gone") unittest {
    auto rig = new BusRig;
    rig.add("w-1", BusRole.worker, ["shared_topic"]);
    rig.add("w-2", BusRole.worker, ["shared_topic"]);
    assert(hasTopic(rig.bus.topics(), "shared_topic"), "the grant created the shared topic");

    rig.bus.deregister("w-1", "creator gone").mustBeOk("the creator may leave");
    assert(hasTopic(rig.bus.topics(), "shared_topic"),
            "a shared topic with a subscriber survives its creator");

    rig.bus.deregister("w-2", "last subscriber gone").mustBeOk("the last subscriber may leave");
    assert(!hasTopic(rig.bus.topics(), "shared_topic"),
            "the topic is removed once it is empty and its creator is gone");

    // The other trigger order: the subscriber count reaches zero while the creator is alive - the topic must stay until the creator leaves too.
    auto keeper = rig.add("w-3", BusRole.worker, ["still_alive"]);
    rig.bus.unsubscribe(keeper.token, "still_alive").mustBeOk("the creator drops its own grant");
    assert(hasTopic(rig.bus.topics(), "still_alive"),
            "an empty shared topic survives while its creator is alive");
    rig.bus.deregister("w-3", "creator gone").mustBeOk("the creator leaves");
    assert(!hasTopic(rig.bus.topics(), "still_alive"),
            "the creator's exit removes the now-empty shared topic it created");
}

@("notice flood is delivered in full, in order, individually attributable") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor);
    auto w1 = rig.add("w-1", BusRole.worker);
    enum N = 200;

    foreach (i; 0 .. N)
        rig.bus.send(root.token, "w-1", JSONValue([
        "seq": JSONValue(cast(long) i)
    ])).mustSucceed("every notice is accepted");

    auto items = itemsFor(w1);
    assert(items.length == N, "every notice was delivered: " ~ items.length.to!string);
    foreach (i, item; items) {
        assert(item.id == cast(ulong) i + 1, "the ids ascend, one per accepted notice");
        assert(item.kind == BusKind.notice, "each item is a notice");
        assert(item.from.id == "root" && item.from.role == BusRole.supervisor,
                "each item is attributable to the sender");
        assert(item.data["seq"].integer == cast(long) i, "each item carries its own payload");
    }

    auto entries = rig.bus.log().since(0);
    assert(entries.length == N && entries[0].kind == BusKind.notice
            && entries[0].from.id == "root" && entries[0].replyId == 0,
            "the accepted log records every notice with its sender and kind");
    assert(entries[N - 1].id == cast(ulong) N, "the last entry is the last notice");
}

@("messages accepted while paused are delivered with no bus-side hold") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor);
    auto w1 = rig.add("w-1", BusRole.worker);

    const sweep = rig.bus.pauseAll(root.token).mustSucceed("a supervisor may pause the session");
    assert(rig.bus.query().sweep.inProgress, "the barrier is open");
    assert(w1.stub.pauses() == [sweep.sweepId], "the member was told to stop");

    auto id = rig.bus.send(root.token, "w-1", JSONValue([
        "note": JSONValue("while paused")
    ])).mustSucceed("a message is accepted while paused");

    auto items = itemsFor(w1);
    assert(items.length == 1 && items[0].id == id,
            "the message is delivered at once, not held by the bus");
    assert(participantIn(rig.bus.query(), "w-1").queueDepth == 0,
            "nothing is kept in the attachment buffer");
}

@("oversized data is refused without an id or a log entry") unittest {
    auto conf = MessageBusConfig.init;
    conf.maxDataBytes = 32;
    auto rig = new BusRig(conf);
    auto root = rig.add("root", BusRole.supervisor);
    auto w1 = rig.add("w-1", BusRole.worker);

    auto big = JSONValue(["blob": JSONValue("x".replicate(64))]);
    auto before = rig.bus.log().length();
    assert(before == 0, "the log starts empty");

    auto refused = rig.bus.send(root.token, "w-1", big)
        .mustRefuse("data over the byte cap is refused");
    assert(refused.code == BusError.too_large, formatRefusal(refused));
    assert(rig.bus.log().length() == before, "a refused send appends no accepted entry");
    assert(rig.bus.query().nextId == 1, "and consumes no message id");
    assert(rig.bus.query().refusalCount == 1, "the refusal itself is recorded");
    assert(w1.stub.itemCount() == 0, "nothing was delivered");
}

@("publishing to a topic you subscribe to does not deliver to yourself") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor, ["agents"]);
    auto w1 = rig.add("w-1", BusRole.worker, ["agents"]);

    auto id = rig.bus.publish(root.token, "agents", JSONValue([
        "op": JSONValue("hello")
    ])).mustSucceed("the publisher may publish to the shared topic");

    assert(itemsFor(root).length == 0, "the publisher receives no item for its own publish");
    auto items = itemsFor(w1);
    assert(items.length == 1 && items[0].id == id && items[0].from.id == "root",
            "the other subscriber receives the published item");
}

@("pause completes when the stub acks") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor, ["agents"]);
    auto w1 = rig.add("w-1", BusRole.worker);
    auto w2 = rig.add("w-2", BusRole.worker);

    const sweep = rig.bus.pauseAll(root.token).mustSucceed("a supervisor may pause the session");
    assert(rig.bus.query().sweep.inProgress, "the barrier waits for the acks");
    assert(rig.bus.query().sweep.awaitingAck == 2,
            "both members are awaited: " ~ rig.bus.query().sweep.awaitingAck.to!string);
    assert(w1.stub.pauses() == [sweep.sweepId] && w2.stub.pauses() == [
        sweep.sweepId
    ], "each member was told to stop with the sweep id");
    assert(opCount(itemsFor(root), "system_paused") == 0, "no system_paused before the last ack");

    w1.acks.flush();
    assert(rig.bus.query().sweep.inProgress && rig.bus.query()
            .sweep.awaitingAck == 1, "the first ack does not complete the barrier");
    assert(opCount(itemsFor(root), "system_paused") == 0, "still no system_paused after one ack");

    w2.acks.flush();
    assert(!rig.bus.query().sweep.inProgress, "the last ack closes the barrier");
    assert(rig.bus.query().sweep.awaitingAck == 0, "nobody is awaited any more");
    assert(opCount(itemsFor(root), "system_paused") == 1, "system_paused follows the last ack");
}

@("a participant registered during a sweep is paused too") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor);
    auto w1 = rig.add("w-1", BusRole.worker);

    const sweep = rig.bus.pauseAll(root.token).mustSucceed("a supervisor may pause the session");
    assert(rig.bus.query().sweep.inProgress, "the barrier is open");

    auto late = rig.add("w-2", BusRole.worker);
    assert(late.stub.pauses() == [sweep.sweepId],
            "registering during the sweep delivers busPause inside register");
    assert(rig.bus.query().sweep.awaitingAck == 2, "the late joiner is awaited by the open barrier");
    assert(participantIn(rig.bus.query(), "w-2").state == "paused", "and already reads paused");
}

@("an ack is not blocked by the pause it acknowledges") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor, ["agents"]);
    auto w1 = rig.add("w-1", BusRole.worker);

    const sweep = rig.bus.pauseAll(root.token).mustSucceed("a supervisor may pause the session");
    assert(rig.bus.query().sweep.inProgress && rig.bus.query()
            .sweep.awaitingAck == 1, "the sweep is open and waiting for the member's ack");

    rig.bus.pauseAck(w1.token, sweep.sweepId);

    assert(!rig.bus.query().sweep.inProgress && rig.bus.query().sweep.awaitingAck == 0,
            "the ack landed while the sweep was open and completed it");
    assert(opCount(itemsFor(root), "system_paused") == 1,
            "the barrier completes on the ack the pause was waiting for");
}

@("attaching the endpoint flushes what was buffered, and attaches once") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor);
    auto w1 = rig.addUnattached("w-1", BusRole.worker);

    const first = rig.bus.send(root.token, "w-1", JSONValue(["n": JSONValue(1)]))
        .mustSucceed("the first notice is accepted");
    const second = rig.bus.send(root.token, "w-1", JSONValue(["n": JSONValue(2)]))
        .mustSucceed("the second notice is accepted");
    const third = rig.bus.send(root.token, "w-1", JSONValue(["n": JSONValue(3)]))
        .mustSucceed("the third notice is accepted");

    assert(w1.stub.itemCount() == 0, "nothing is delivered before the endpoint exists");
    assert(participantIn(rig.bus.query(), "w-1").queueDepth == 3,
            "the buffer holds the three envelopes");

    rig.bus.attach(w1.token, w1.address.weakRef).mustBeOk("the first attach succeeds");

    assert(w1.stub.batches().length == 1, "the buffer is handed over as one batch");
    auto items = itemsFor(w1);
    assert(items.length == 3, "the three buffered envelopes arrive: " ~ items.length.to!string);
    assert(items[0].id == first && items[1].id == second && items[2].id == third,
            "the buffered envelopes arrive in id order");
    assert(participantIn(rig.bus.query(), "w-1").queueDepth == 0,
            "the buffer is empty after the flush");

    auto again = rig.bus.attach(w1.token, makeAddress().weakRef)
        .mustRefuseOutcome("a second attach is refused");
    assert(again.code == BusError.not_permitted, formatRefusal(again));
    assert(itemsFor(w1).length == 3, "the refused attach changed nothing");
}

@("attaching flushes the attachment buffer in id order") unittest {
    auto rig = new BusRig;
    auto root = rig.addUnattached("root", BusRole.supervisor);
    auto sender = rig.add("w-1", BusRole.worker);

    rig.bus.createTopic(root.token, "plan", BusTopicKind.owned)
        .mustSucceed("the unattached root creates an owned topic");
    auto topicsBefore = rig.bus.topics();

    const first = rig.bus.send(sender.token, "root",
            JSONValue(["n": JSONValue(1)])).mustSucceed("the first notice is accepted");
    const second = rig.bus.send(sender.token, "root",
            JSONValue(["n": JSONValue(2)])).mustSucceed("the second notice is accepted");

    assert(root.stub.itemCount() == 0, "both notices wait in the attachment buffer: no sink call");
    auto waiting = participantIn(rig.bus.query(), "root");
    assert(waiting.queueDepth == 2,
            "the buffer holds both envelopes: " ~ waiting.queueDepth.to!string);
    assert(waiting.state == "starting",
            "an endpoint-less participant reads starting: " ~ waiting.state);

    rig.bus.attach(root.token, root.address.weakRef).mustBeOk("the attach flushes the buffer");

    auto batches = root.stub.batches();
    assert(batches.length == 1, "the flush is one batch: " ~ batches.length.to!string);
    auto items = itemsFor(root);
    assert(items.length == 2, "both envelopes arrive: " ~ items.length.to!string);
    assert(items[0].id == first && items[1].id == second, "they arrive in id order");
    assert(items[0].data["n"].integer == 1 && items[1].data["n"].integer == 2,
            "each carries its own payload");

    auto after = rig.bus.query();
    auto attached = participantIn(after, "root");
    assert(attached.state == "idle", "query() shows the participant attached: " ~ attached.state);
    assert(attached.queueDepth == 0, "the attachment buffer is empty after the flush");
    assert(after.topics == topicsBefore, "the owned topic is unchanged by the attach");
    foreach (row; after.topics)
        if (row.name == "plan")
            assert(row.kind == BusTopicKind.owned && row.owner == "root" && row.subscriberCount == 0,
                    "the owned topic keeps its kind, owner and subscriber count");
}

@("a second attach is refused and the first endpoint survives") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor);
    auto w1 = rig.addUnattached("w-1", BusRole.worker);

    // The second endpoint is held by nobody: only the write-once rule can refuse the attach (an address another participant owns would be refused by the uniqueness check even if a second write were allowed).
    auto otherShell = ActorShell(makeAddress);
    implActor(new EndpointActor, &otherShell);
    auto otherStub = new MsgbusStubParticipant;
    rig.stubs_[otherShell.address.toHash] = otherStub;

    rig.bus.attach(w1.token, w1.address.weakRef).mustBeOk("the first attach succeeds");

    auto refused = rig.bus.attach(w1.token, otherShell.address)
        .mustRefuseOutcome("a second attach is refused");
    assert(refused.code == BusError.not_permitted, formatRefusal(refused));
    assert(refused.detail.canFind("has already attached"),
            "the refusal is the write-once rule: " ~ refused.detail);

    const id = rig.bus.send(root.token, "w-1", JSONValue(["n": JSONValue(1)]))
        .mustSucceed("the send after the refused attach is accepted");
    auto items = itemsFor(w1);
    assert(items.length == 1 && items[0].id == id, "the first endpoint keeps receiving");
    assert(otherStub.itemCount() == 0, "the second endpoint receives nothing");
    assert(rig.bus.participantForAddress(w1.address.weakRef)
            .mustSucceed("the first endpoint still names w-1") == "w-1",
            "the first endpoint is still the participant's");
    assert(diagnosticCount(rig.bus, BusDiagnosticKind.endpointAttached) == 1,
            "the refused attach recorded no second attachment");

    // The address-uniqueness rule, kept as its own assertion: a participant with no endpoint yet cannot take an address another participant holds.
    auto holder = rig.add("w-2", BusRole.worker);
    auto newcomer = rig.addUnattached("w-3", BusRole.worker);
    auto held = rig.bus.attach(newcomer.token, holder.address.weakRef)
        .mustRefuseOutcome("an address another participant holds is refused");
    assert(held.code == BusError.not_permitted, formatRefusal(held));
    assert(held.detail.canFind("already attached to '" ~ holder.id ~ "'"),
            "the refusal names the holder: " ~ held.detail);
    assert(holder.stub.itemCount() == 0, "the holder received nothing");
    assert(participantIn(rig.bus.query(), "w-3").state == "starting",
            "the newcomer is still unattached");
}

@("a DownMsg deregisters the participant exactly once") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor, ["agents"]);

    // The death has to arrive as a `DownMsg` at the bus's own address, so the body runs behind its real actor and the monitored endpoint is a live shell.
    auto busShell = ActorShell(makeAddress);
    attachBusActor(rig.bus, &busShell);

    auto endpointShell = ActorShell(makeAddress);
    implActor(new EndpointActor, &endpointShell);
    auto responder = rig.addShell("w-1", BusRole.worker, &endpointShell,
            new MsgbusStubParticipant);

    rig.bus.createTopic(responder.token, "plan", BusTopicKind.owned)
        .mustSucceed("the responder creates an owned topic");
    const requestId = rig.bus.ask(root.token, "w-1", JSONValue([
        "q": JSONValue(1)
    ]), BusWake.all).mustSucceed("the request to the responder is accepted");
    assert(responder.stub.itemCount() == 1,
            "the request was handed to the responder's stub: " ~ responder.stub.itemCount()
                .to!string);

    // Kill the endpoint actor: the monitor turns the death into a `DownMsg` at the bus actor, which runs the same `deregister` a graceful stop runs.
    sendExit(endpointShell.address, ExitReason.kill);
    pump(&endpointShell, &busShell);

    // Exactly one exit, on both records the bus writes: the diagnostic and the `agent_exited` event its `agents` subscriber received.
    assert(diagnosticCount(rig.bus, BusDiagnosticKind.agentExited) == 1,
            "exactly one agent_exited diagnostic: " ~ diagnosticCount(rig.bus,
                BusDiagnosticKind.agentExited).to!string);
    auto items = itemsFor(root);
    assert(opCount(items, "agent_exited") == 1,
            "exactly one agent_exited event: " ~ opCount(items, "agent_exited").to!string);

    // The replyId is resolved on both sides: the requester holds the recipient_stopped item with its original request envelope, and the outstanding table is empty.
    auto stops = items.filter!(item => item.replyId == requestId
            && objectOp(item.data) == "recipient_stopped").array;
    assert(stops.length == 1, "the requester holds one recipient_stopped item for its replyId");
    assert(stops[0].kind == BusKind.notice, "the resolution is a notice");
    assert(stops[0].request.id == requestId, "the original request envelope rides along");
    assert(rig.bus.pendingFor("root").length == 0, "the requester is no longer waiting");
    assert(rig.bus.pendingFor("w-1").length == 0, "the dead responder owes nothing");
    assert(rig.bus.query().outstanding.length == 0, "no replyId survives the death");
    assert(!rig.bus.query().wedged, "the resolved replyId clears the wedge predicate");

    // The owned topic went with its owner.
    assert(!hasTopic(rig.bus.topics(), "plan"), "the owned topic is removed with the responder");

    // No recovery: no replacement participant appeared, and pumping the shells on records nothing else - the death is terminal.
    auto snapshot = rig.bus.query();
    foreach (row; snapshot.participants)
        assert(row.id != "w-1", "the dead participant is not re-registered");
    assert(snapshot.participants.length == 1,
            "no replacement participant appeared: " ~ snapshot.participants.length.to!string);
    const logLength = rig.bus.log().length();
    const diagnostics = rig.bus.log().diagnostics().length;
    pump(&endpointShell, &busShell, 4);
    assert(rig.bus.log().length() == logLength && rig.bus.log().diagnostics()
            .length == diagnostics, "the death is terminal: nothing else is recorded");
}

@("a DownMsg after an explicit deregister changes nothing") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor, ["agents"]);

    auto busShell = ActorShell(makeAddress);
    attachBusActor(rig.bus, &busShell);

    auto endpointShell = ActorShell(makeAddress);
    implActor(new EndpointActor, &endpointShell);
    auto responder = rig.addShell("w-1", BusRole.worker, &endpointShell,
            new MsgbusStubParticipant);
    rig.bus.createTopic(responder.token, "plan", BusTopicKind.owned)
        .mustSucceed("the responder creates an owned topic");
    rig.bus.ask(root.token, "w-1", JSONValue(["q": JSONValue(1)]), BusWake.all)
        .mustSucceed("the request to the responder is accepted");

    // The graceful deregistration path.
    rig.bus.deregister("w-1", "user_stop").mustBeOk("the explicit deregistration succeeds");
    assert(diagnosticCount(rig.bus, BusDiagnosticKind.agentExited) == 1,
            "one agent_exited before the death");

    const logLength = rig.bus.log().length();
    auto topicsBefore = rig.bus.topics();
    auto outstandingBefore = rig.bus.query().outstanding;
    auto diagnosticsBefore = rig.bus.log().diagnostics();

    // The actor now dies and its `DownMsg` reaches the bus: the address names the participant that already left, so idempotence makes it a no-op.
    sendExit(endpointShell.address, ExitReason.kill);
    pump(&endpointShell, &busShell);

    assert(rig.bus.log().length() == logLength, "the late DownMsg appends no message");
    assert(rig.bus.topics() == topicsBefore, "the topic set is unchanged");
    assert(rig.bus.query().outstanding == outstandingBefore, "the replyId table is unchanged");
    assert(rig.bus.log().diagnostics() == diagnosticsBefore, "no diagnostic is appended");
    assert(diagnosticCount(rig.bus, BusDiagnosticKind.agentExited) == 1, "no second agent_exited");
    assert(opCount(itemsFor(root), "agent_exited") == 1, "still one agent_exited event");
}

@("a solo configuration advertises no msgbus tools") unittest {
    // `buildOnAgentThread` is package to llm.agent, so the agent the factory builds on the client-less path is built here with the same filter. The factory-shape test lives in production_resources_tests.
    auto config = soloAgentConfig("llmfun/config/prompt");
    auto filter = withMsgbusExcluded(config.toolFilter.to());
    auto agent = new Agent("solo", config, null, null, filter);

    auto names = advertisedNames(agent.tools);
    assert(names.length > 0, "the solo agent still advertises its other tools");
    foreach (name; names)
        assert(!name.startsWith("msgbus"),
                "a solo configuration advertises no msgbus tool: " ~ name);

    auto refused = executeFunc(agent.toolContext(), "msgbus_send",
            parseJSON(`{"agentId": "w-1", "data": {}}`), filter);
    assert(!refused.success, "the direct call does not succeed");
    assert(refused.msg == "error: tool 'msgbus_send' is not available to this agent", refused.msg);
}

@("a pause survives its barrier and resume releases it") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor, ["agents"]);
    auto w1 = rig.add("w-1", BusRole.worker, null, true);
    auto w2 = rig.add("w-2", BusRole.worker, null, true);

    const sweep = rig.bus.pauseAll(root.token).mustSucceed("a supervisor may pause the session");
    assert(sweep.addressed == 2, "both other participants were addressed");
    assert(!rig.bus.query().sweep.inProgress && rig.bus.query()
            .sweep.awaitingAck == 0, "both acks completed the barrier");
    assert(opCount(itemsFor(root), "system_paused") == 1,
            "system_paused is published once per completed barrier");
    assert(w1.acks.received == [sweep.sweepId] && w2.acks.received == [
        sweep.sweepId
    ], "each member acked the sweep exactly once");
    assert(participantIn(rig.bus.query(), "w-1").state == "paused"
            && participantIn(rig.bus.query(), "w-2").state == "paused",
            "a member still reads paused after the barrier");

    rig.bus.resumeAll(root.token).mustBeOk("the supervisor releases the pause");
    assert(opCount(itemsFor(root), "system_resumed") == 1,
            "system_resumed is published once per release");
    assert(w1.stub.resumes() == 1 && w2.stub.resumes() == 1, "one busResume per member");
    assert(participantIn(rig.bus.query(), "w-1").state == "idle",
            "the release lifts the paused state");

    auto accepted = rig.bus.log().length();
    rig.bus.resumeAll(root.token).mustBeOk("a resume with no pause in force is success");
    assert(rig.bus.log().length() == accepted, "the second resume publishes no event");
    assert(w1.stub.resumes() == 1 && w2.stub.resumes() == 1, "and sends no second busResume");
    assert(opCount(itemsFor(root), "system_resumed") == 1, "still one system_resumed");
}

@("a quiescent participant holding a replyId is reported as wedged") unittest {
    auto rig = new BusRig;
    auto a = rig.add("a", BusRole.supervisor);
    auto b = rig.add("b", BusRole.worker);

    rig.bus.ask(a.token, "b", JSONValue(["q": JSONValue(1)]), BusWake.all).mustSucceed("a asks b");

    assert(rig.bus.query().wedged,
            "a held replyId with every participant attached is the wedge predicate");
    assert(diagnosticCount(rig.bus, BusDiagnosticKind.wedgeEntered) == 1,
            "exactly one wedgeEntered diagnostic was appended");
}

@("a compressed agent receives its pending summary") unittest {
    // The same text the bus answers a `describePending` query with: the block a compressed agent re-injects. The waiting block names the responder, and the owed block names the envelope's `from`.
    auto rig = new BusRig;
    auto a = rig.add("a", BusRole.supervisor);
    auto b = rig.add("b", BusRole.worker);
    const payload = JSONValue(["task": JSONValue("summarise")]);

    const requestId = rig.bus.ask(a.token, "b", payload, BusWake.all).mustSucceed("a asks b");

    const waiting = rig.bus.describePending(a.token);
    assert(waiting.canFind("[SYSTEM MESSAGE - NOT USER INPUT]"),
            "the block is marked as system text, not a user query: " ~ waiting);
    assert(waiting.canFind("You are waiting for replies to 1 request:"),
            "the waiting block carries the count: " ~ waiting);
    assert(waiting.canFind("id=" ~ requestId.to!string ~ " from b (worker):"),
            "the waiting block names the responder, not the envelope's from: " ~ waiting);
    assert(waiting.canFind(`"task":"summarise"`),
            "the waiting block carries the payload as JSON: " ~ waiting);

    const owed = rig.bus.describePending(b.token);
    assert(owed.canFind("You still owe answers to 1 request:"),
            "the owed block carries the count: " ~ owed);
    assert(owed.canFind("id=" ~ requestId.to!string ~ " from a (supervisor), received as:"),
            "the owed block names the envelope's from: " ~ owed);
    assert(owed.canFind(`"task":"summarise"`), "the owed block carries the payload as JSON: " ~ owed);

    assert(!waiting.canFind("still owe"), "the requester owes nothing");
    assert(!owed.canFind("waiting for replies"), "the responder waits for nothing");
}

@("publishing to an owned topic by a non-owner is refused") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor);
    auto w1 = rig.add("w-1", BusRole.worker);

    rig.bus.createTopic(root.token, "plan", BusTopicKind.owned)
        .mustSucceed("the owner creates the owned topic");

    auto refused = rig.bus.publish(w1.token, "plan", JSONValue([
        "n": JSONValue(1)
    ])).mustRefuse("only the owner may publish to an owned topic");
    assert(refused.code == BusError.not_permitted, formatRefusal(refused));

    rig.bus.publish(root.token, "plan", JSONValue(["n": JSONValue(2)]))
        .mustSucceed("the owner may publish to its own topic");
}

@("no tool lets an agent name itself, its kind or its sender") unittest {
    auto ten = getFunctions().filter!(f => f.nameSnakeCase.startsWith("msgbus_")).array;
    assert(ten.length == 10, "ten msgbus tools are registered: " ~ ten.length.to!string);

    auto schemas = descAllFunctions(ten);
    foreach (schema; schemas.arrayNoRef) {
        auto name = schema["function"]["name"].str;
        assert(name.startsWith("msgbus_"), name);
        auto props = schema["function"]["parameters"]["properties"];
        assert(props.type == JSONType.object, "the tool has a properties object: " ~ name);
        assert(("from" in props) is null, "no tool takes a `from` parameter: " ~ name);
        assert(("role" in props) is null, "no tool takes a `role` parameter: " ~ name);
        assert(("kind" in props) is null, "no tool takes a `kind` parameter: " ~ name);
    }
}

@("publishing to a topic that was never created is refused") unittest {
    auto rig = new BusRig;
    auto root = rig.add("root", BusRole.supervisor);

    auto refused = rig.bus.publish(root.token, "ghost", JSONValue([
        "n": JSONValue(1)
    ])).mustRefuse("a topic that was never created cannot be published to");
    assert(refused.code == BusError.unknown_topic, formatRefusal(refused));
    auto after = rig.bus.query();
    assert(after.acceptedCount == 0 && after.nextId == 1,
            "the refused publish consumes no id and no accepted entry");
    assert(after.refusalCount == 1, "the refusal itself is recorded");
}

@("creating a topic at the cap is refused") unittest {
    auto conf = MessageBusConfig.init;
    conf.maxTopics = 2;
    auto rig = new BusRig(conf);
    auto root = rig.add("root", BusRole.supervisor);

    rig.bus.createTopic(root.token, "first", BusTopicKind.owned).mustSucceed("one slot is free");
    rig.bus.createTopic(root.token, "second", BusTopicKind.owned)
        .mustSucceed("the last slot is taken");
    assert(rig.bus.topics().length == 2, "the cap is reached");

    auto refused = rig.bus.createTopic(root.token, "third", BusTopicKind.owned)
        .mustRefuse("a creation at the cap is refused");
    assert(refused.code == BusError.too_many_topics, formatRefusal(refused));
    assert(rig.bus.topics().length == 2 && !hasTopic(rig.bus.topics(), "third"),
            "no record was added by the refused creation");
}

@("an answered request stops counting as busy") unittest {
    auto rig = new BusRig;
    auto a = rig.add("a", BusRole.supervisor);
    auto b = rig.add("b", BusRole.worker);

    const requestId = rig.bus.ask(a.token, "b", JSONValue(["q": JSONValue(1)]),
            BusWake.all).mustSucceed("a asks b");

    auto busy = participantIn(rig.bus.query(), "b");
    assert(busy.state == "busy" && busy.outstandingOwed == 1,
            "the responder of an open request is busy: " ~ busy.state);

    rig.bus.reply(b.token, requestId, JSONValue(["ok": JSONValue(true)])).mustBeOk("b answers");

    auto after = rig.bus.query();
    auto answered = participantIn(after, "b");
    assert(answered.outstandingOwed == 0, "the answer clears what b owed");
    assert(answered.state == "idle", "an answered request stops counting as busy: " ~ answered
            .state);
    assert(participantIn(after, "a").state == "idle", "the requester stops waiting too");
}

@("bus calls stay under 1 ms at p95 with 16 participants and 1000 envelopes") unittest {
    auto rig = new BusRig;
    Member[] members;
    foreach (i; 0 .. 16)
        members ~= rig.add("p" ~ i.to!string, i == 0 ? BusRole.supervisor
                : BusRole.worker, ["bench"]);
    auto payload = JSONValue(["probe": JSONValue(1)]);

    StopWatch watch = StopWatch(AutoStart.no);
    Duration[] samples;
    samples.reserve(1000);

    foreach (i; 0 .. 250) {
        const a = i % 16;
        const b = (i + 1) % 16;
        const c = (i + 2) % 16;
        const d = (i + 3) % 16;
        const e = i % 16;

        watch.start();
        auto sent = rig.bus.send(members[a].token, members[b].id, payload);
        watch.stop();
        samples ~= watch.peek;
        watch.reset();
        sent.mustSucceed("the scripted send is accepted");

        watch.start();
        auto asked = rig.bus.ask(members[c].token, members[d].id, payload, BusWake.all);
        watch.stop();
        samples ~= watch.peek;
        watch.reset();
        auto requestId = asked.mustSucceed("the scripted ask is accepted");

        watch.start();
        auto replied = rig.bus.reply(members[d].token, requestId, payload);
        watch.stop();
        samples ~= watch.peek;
        watch.reset();
        replied.mustBeOk("the scripted reply is accepted");

        watch.start();
        auto published = rig.bus.publish(members[e].token, "bench", payload);
        watch.stop();
        samples ~= watch.peek;
        watch.reset();
        published.mustSucceed("the scripted publish is accepted");
    }

    assert(samples.length == 1000, "one sample per call: " ~ samples.length.to!string);
    assert(rig.bus.log().length() == 1000,
            "the scripted run accepted 1000 envelopes: " ~ rig.bus.log().length().to!string);

    samples.sort();
    auto p95 = samples[cast(size_t)(0.95 * samples.length)];
    assert(p95 < msecs(1), "p95 bus-call latency " ~ p95.total!"usecs"
            .to!string ~ " us is not under 1 ms");
}

@("the production sink delivers a batch to a spawned participant") unittest {
    auto system = makeSystem();
    scope (exit)
        system.shutdown();

    // A real spawned actor implements the contract: the production `actorSink` reaches it with one compile-time-checked `Channel!BusEndpoint` put, and the stub records the batch (read back through its own accessor - the test-observation protocol).
    auto participant = system.spawn!MsgbusStubParticipant;
    auto bus = new MessageBus(MessageBusConfig.init, (WeakAddress endpoint,
            BusBatch batch) @safe => actorSink(endpoint, batch));
    auto root = bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed("the sender is registered");
    bus.register("w-1", BusRole.worker, participant.weakRef, null, "worker")
        .mustSucceed("the spawned participant is registered with its endpoint");

    const id = bus.send(root, "w-1", JSONValue(["n": JSONValue(1)]))
        .mustSucceed("the send is accepted and handed to the production sink");

    auto observer = scopedActor;
    BusBatch[] batches;
    observer.dynRequest(participant, Clock.currTime + 5.dur!"seconds",
            "batches").then((BusBatch[] recorded) { batches = recorded; });

    assert(batches.length == 1, "one send, one batch: " ~ batches.length.to!string);
    auto items = batches[0].items;
    assert(items.length == 1,
            "the batch carries the one accepted envelope: " ~ items.length.to!string);
    assert(items[0].kind == BusKind.notice, "the item keeps its kind");
    assert(items[0].data == JSONValue(["n": JSONValue(1)]), "and its payload");

    // The delivered item id is the id the send accepted: `query()` reports the one accepted envelope and the sink call it caused, and the log's delivery index has the same id recorded as delivered.
    auto snapshot = bus.query();
    assert(snapshot.acceptedCount == 1 && snapshot.nextId == id + 1,
            "query() reports the one accepted envelope: " ~ snapshot.acceptedCount.to!string);
    assert(snapshot.counters.deliveries == 1,
            "query() counts one sink call: " ~ snapshot.counters.deliveries.to!string);
    assert(snapshot.counters.deliveredItems == items.length,
            "query() counts the delivered items: " ~ snapshot.counters.deliveredItems.to!string);
    assert(items[0].id == id && bus.log().delivered(items[0].id),
            "the item id the spawned participant recorded is the id delivered");
}

@("a sink result of false deregisters the participant and resolves its replyIds") unittest {
    auto rig = new BusRig;
    auto a = rig.add("a", BusRole.worker);
    auto b = rig.add("b", BusRole.worker);
    auto w = rig.addUnattached("w-1", BusRole.worker);

    // Both requests are open and wait in the attachment buffer: the responder has no endpoint yet, so no sink call has been made for either.
    const idA = rig.bus.ask(a.token, "w-1", JSONValue(["q": JSONValue(1)]),
            BusWake.all).mustSucceed("the first request is accepted");
    const idB = rig.bus.ask(b.token, "w-1", JSONValue(["q": JSONValue(2)]),
            BusWake.all).mustSucceed("the second request is accepted");
    assert(rig.bus.query().outstanding.length == 2, "both replyIds are open");
    assert(rig.bus.pendingFor("a").length == 1 && rig.bus.pendingFor("b")
            .length == 1, "each requester is waiting on its own replyId");

    // The production sink's one `false` is a released address. The attach flush is the one sink call the two buffered requests make, and it gets that answer - not a killed actor, whose address stays non-null and whose death arrives as a DownMsg.
    rig.refuseDeliveries(w);
    rig.bus.attach(w.token, w.address.weakRef).mustBeOk("the attach completes");

    // (a) The participant is removed.
    auto snapshot = rig.bus.query();
    assert(snapshot.participants.length == 2,
            "only the two requesters remain: " ~ snapshot.participants.length.to!string);
    foreach (row; snapshot.participants)
        assert(row.id != "w-1", "the participant the sink refused is removed: " ~ row.id);
    assert(snapshot.outstanding.length == 0, "no replyId survives the exit");
    assert(diagnosticCount(rig.bus, BusDiagnosticKind.agentExited) == 1,
            "one agent_exited diagnostic: " ~ diagnosticCount(rig.bus,
                BusDiagnosticKind.agentExited).to!string);
    auto exitDiagnostics = rig.bus.log().diagnostics()
        .filter!(entry => entry.kind == BusDiagnosticKind.agentExited).array;
    assert(exitDiagnostics.length == 1, "exactly one agentExited diagnostic row");
    assert(exitDiagnostics[0].detail.canFind("w-1"),
            "the diagnostic names the refused participant: " ~ exitDiagnostics[0].detail);

    // (b) Each requester holds a recipient_stopped item for its own replyId.
    auto aItems = itemsFor(a);
    assert(aItems.length == 1, "a receives exactly one item: " ~ aItems.length.to!string);
    assert(aItems[0].kind == BusKind.notice, "the resolution is a notice");
    assert(aItems[0].replyId == idA && objectOp(aItems[0].data) == "recipient_stopped",
            "a's item names its replyId and the stop");
    assert(aItems[0].request.id == idA, "the whole request envelope rides along");
    assert(aItems[0].data["reason"].str.canFind("w-1"), "the reason names the dead responder");
    auto bItems = itemsFor(b);
    assert(bItems.length == 1, "b receives exactly one item: " ~ bItems.length.to!string);
    assert(bItems[0].kind == BusKind.notice, "the resolution is a notice");
    assert(bItems[0].replyId == idB && objectOp(bItems[0].data) == "recipient_stopped",
            "b's item names its replyId and the stop");
    assert(bItems[0].request.id == idB, "the whole request envelope rides along");
    assert(rig.bus.pendingFor("a").length == 0 && rig.bus.pendingFor("b")
            .length == 0, "neither requester is waiting any more");

    // (c) The exit is idempotent: a later deregister appends no second diagnostic.
    const accepted = rig.bus.log().length();
    const diagnostics = rig.bus.log().diagnostics().length;
    rig.bus.deregister("w-1", "actor_down: late").mustBeOk("a second exit is a no-op");
    assert(rig.bus.log().diagnostics().length == diagnostics, "no second diagnostic");
    assert(diagnosticCount(rig.bus, BusDiagnosticKind.agentExited) == 1,
            "still one agent_exited diagnostic");
    assert(rig.bus.log().length() == accepted, "and no message is appended");
}

@("a participant whose busDeliver parameter drifted cannot compile against BusEndpoint") unittest {
    // Nominal, not structural: a class that claims the contract with a drifted `busDeliver` parameter does not implement `BusEndpoint`, so the compiler rejects it - where `dynSend` matches on the method name and the unqualified parameter types and silently drops the mismatch.
    // The faithful control keeps the negation honest: the interface does accept the exact signature.
    static assert(__traits(compiles, () {
            final class Faithful : BusEndpoint {
                void busDeliver(BusBatch) {
                }

                void busPause(ulong) {
                }

                void busResume() {
                }
            }

            BusEndpoint participant = new Faithful;
        }));
    static assert(!__traits(compiles, () {
            final class Drifted : BusEndpoint {
                void busDeliver(string) {
                }

                void busPause(ulong) {
                }

                void busResume() {
                }
            }

            BusEndpoint participant = new Drifted;
        }));
}
