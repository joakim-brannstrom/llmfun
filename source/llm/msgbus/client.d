/// The client capability handle: the per-participant hand that turns a tool call into one message to the bus actor.
/// It holds no bus state: every method builds one message with the token `register` minted, a correlation id and the call's arguments, then `dynSend`s it. The body resolves the participant from the token alone. A dead handle is a typed refusal, never a throw. The handle is single-threaded and a call may only go pending once `attach` gave it an endpoint to answer at.
module llm.msgbus.client;

import std.json : JSONValue;

import llm.msgbus.endpoint : BusParticipantCalls;
import llm.msgbus.types : BusError, BusRefusal, BusTopicKind, BusWake,
    ClientToken, formatRefusal, ParticipantId, TopicName;
import llm.tool_call : ExecuteFuncResult, ToolOutcome;
import llm.tool_call.async_port : MsgbusControl, MsgbusPort;
import my.actor.channel : dynSend;
import my.actor.mailbox : WeakAddress;

/// The refusal a dead handle answers with: one literal, used by every method, so the model reads one sentence and a test can grep for it.
BusRefusal deadClient() @safe pure nothrow {
    return BusRefusal(BusError.not_permitted, "this agent has no live message bus");
}

final class MessageBusClient : MsgbusPort, MsgbusControl, BusParticipantCalls {
    private {
        WeakAddress busActor_; /// where messages go
        /// The endpoint `attach` was called with: the handle's own record of the first endpoint. The body keeps the endpoint the answer is addressed to (`endpointOf`). This is only the local record, written while it is empty so a second attach cannot repoint the handle.
        WeakAddress answerTo_;
        /// The gate a pending call waits on - `attach` sets it and every port call reads it. The handle is single-threaded: the agent actor constructs it, attaches it and calls it from its own handlers, so a plain flag is enough.
        bool attached_;
        /// The capability for exactly one participant: set by the constructor and read on every call. `invalidate` is the only other writer and has no production caller.
        ClientToken token_;
        /// The correlation id the next pending result carries. Monotonic for the handle's lifetime and never reset: the pending table keys the answer slot on it, and a reused id would let an old answer fill a new slot. One client per agent for its lifetime - a second client would restart the counter at 1 and could alias the first one's open calls.
        ulong nextCallId_ = 1;
    }

    this(WeakAddress busActor, ClientToken token) @safe nothrow {
        busActor_ = busActor;
        token_ = token;
    }

    /// The capability the body matches on.
    ClientToken token() const @safe pure nothrow {
        return token_;
    }

    /// Whether the handle can still act: the token has not been invalidated.
    bool valid() const @safe pure nothrow {
        return token_.valid();
    }

    /// Bus teardown: no message is sent afterwards.
    void invalidate() @safe nothrow {
        token_ = ClientToken.init;
    }

    // `MsgbusPort`: one message per call, one pending result per message. The refusals the client can see locally - a dead token, a handle built with no address at all, or a handle not attached yet - are `done`. Every other refusal is the body's and arrives as the call's answer, keyed on the call id.

    override ExecuteFuncResult send(string to, JSONValue data) @safe {
        if (!canAct())
            return refused(deadClient());
        if (!attached())
            return notAttached();
        const callId = nextCallId_++;
        dynSend(busActor_, "busSend", token_, to, data, callId);
        return pendingResult(callId);
    }

    override ExecuteFuncResult ask(string to, JSONValue data, bool wakeAny) @safe {
        if (!canAct())
            return refused(deadClient());
        if (!attached())
            return notAttached();
        const callId = nextCallId_++;
        dynSend(busActor_, "busAsk", token_, to, data, wakeAny ? BusWake.any : BusWake.all, callId);
        return pendingResult(callId);
    }

    override ExecuteFuncResult reply(ulong requestId, JSONValue data) @safe {
        if (!canAct())
            return refused(deadClient());
        if (!attached())
            return notAttached();
        const callId = nextCallId_++;
        dynSend(busActor_, "busReply", token_, requestId, data, callId);
        return pendingResult(callId);
    }

    override ExecuteFuncResult publish(string topic, JSONValue data) @safe {
        if (!canAct())
            return refused(deadClient());
        if (!attached())
            return notAttached();
        const callId = nextCallId_++;
        dynSend(busActor_, "busPublish", token_, topic, data, callId);
        return pendingResult(callId);
    }

    override ExecuteFuncResult createTopic(string topic, bool isShared) @safe {
        if (!canAct())
            return refused(deadClient());
        if (!attached())
            return notAttached();
        const callId = nextCallId_++;
        dynSend(busActor_, "busCreateTopic", token_, topic, isShared
                ? BusTopicKind.shared_ : BusTopicKind.owned, callId);
        return pendingResult(callId);
    }

    override ExecuteFuncResult unsubscribe(string topic) @safe {
        if (!canAct())
            return refused(deadClient());
        if (!attached())
            return notAttached();
        const callId = nextCallId_++;
        dynSend(busActor_, "busUnsubscribe", token_, topic, callId);
        return pendingResult(callId);
    }

    override ExecuteFuncResult topics() @safe {
        if (!canAct())
            return refused(deadClient());
        if (!attached())
            return notAttached();
        const callId = nextCallId_++;
        dynSend(busActor_, "busTopics", token_, callId);
        return pendingResult(callId);
    }

    override ExecuteFuncResult wake(long afterSeconds, string note) @safe {
        if (!canAct())
            return refused(deadClient());
        if (!attached())
            return notAttached();
        const callId = nextCallId_++;
        dynSend(busActor_, "busWake", token_, afterSeconds, note, callId);
        return pendingResult(callId);
    }

    override ExecuteFuncResult pauseAll() @safe {
        if (!canAct())
            return refused(deadClient());
        if (!attached())
            return notAttached();
        const callId = nextCallId_++;
        dynSend(busActor_, "busPauseAll", token_, callId);
        return pendingResult(callId);
    }

    override ExecuteFuncResult resumeAll() @safe {
        if (!canAct())
            return refused(deadClient());
        if (!attached())
            return notAttached();
        const callId = nextCallId_++;
        dynSend(busActor_, "busResumeAll", token_, callId);
        return pendingResult(callId);
    }

    // `MsgbusControl`: one message each, fire and forget. There is nothing to answer, and a dead handle has nothing to say.

    /// The endpoint call, and the local answer gate: the first non-empty endpoint is recorded so a pending call has somewhere to be answered. A later attach is still sent but never repoints the handle.
    /// A refused attach still sets the gate locally, so the handle goes pending and the body answers at the endpoint the record holds - or drops the call if the record has none. The gate is set after the `busAttach` put, which program order alone puts ahead of the calls that follow.
    void attach(WeakAddress endpoint) @safe {
        if (!canAct())
            return;
        const records = answerTo_.empty && !endpoint.empty;
        if (records)
            answerTo_ = endpoint;
        dynSend(busActor_, "busAttach", token_, endpoint);
        if (records)
            attached_ = true;
    }

    void pauseAck(ulong sweepId) @safe {
        if (canAct())
            dynSend(busActor_, "busPauseAck", token_, sweepId);
    }

    void clear() @safe {
        if (canAct())
            dynSend(busActor_, "busClear", token_);
    }

    /// The re-injection a compression is followed by: the bus actor answers `pendingSummary(text, sessionId)` at the endpoint `attach` recorded, and the agent actor appends the block - or drops it, when a session switch overtook the answer in flight.
    /// The endpoint is what makes the answer deliverable, so an unattached handle sends nothing: a query whose answer could not be delivered is not worth the round trip.
    void requestPendingSummary(string sessionId) @safe {
        if (!canAct() || !attached())
            return;
        dynSend(busActor_, "describePending", token_, answerTo_, sessionId);
    }

    /// The counters the two explicit moments emit with: the bus actor answers `busCountersSnapshot(counters)` at the endpoint `attach` recorded, and the agent actor publishes them on the metric file - after the session-switch clear, and when the agent's shutdown begins.
    /// Like the pending query it is a fire-and-forget ask whose answer rides back to the recorded endpoint, so an unattached handle sends nothing.
    void requestCounters() @safe {
        if (!canAct() || !attached())
            return;
        dynSend(busActor_, "busCounters", token_, answerTo_);
    }

    /// A dead token, or a handle that was built with no address to send to: no message can go anywhere, so the call is refused here instead of being dropped into an empty `WeakAddress` (`dynSend` has no failure signal).
    private bool canAct() const @safe nothrow {
        return token_.valid() && !busActor_.empty;
    }

    /// Whether `attach` has recorded an endpoint: the gate a pending call waits on. Single-threaded like the rest of the handle, so a plain read.
    private bool attached() const @safe nothrow {
        return attached_;
    }

    /// The handle has no endpoint yet, so a pending call would have no address to be answered at.
    private static ExecuteFuncResult notAttached() @safe pure nothrow {
        return ExecuteFuncResult(
                "error: not_permitted: this agent is not attached to the message bus yet", false);
    }

    private static ExecuteFuncResult pendingResult(ulong callId) @safe pure nothrow {
        return ExecuteFuncResult("", true, ToolOutcome.pending, callId);
    }

    private static ExecuteFuncResult refused(BusRefusal refusal) @safe pure {
        return ExecuteFuncResult(formatRefusal(refusal), false);
    }
}

version (unittest) {
    import std.algorithm : canFind;
    import std.conv : to;
    import std.datetime : Clock;
    import std.json : parseJSON;
    import std.sumtype : SumType, match;

    import llm.config : MessageBusConfig;
    import llm.msgbus.core : BusSweepResult, MessageBus;
    import llm.msgbus.types : BusBatch, BusOk, BusOutcome, BusRole;
    import my.actor : ActorShell, makeAddress;
    import my.actor.registration : implActor;

    /// Records every hand-over the body made through its delivery sink.
    private final class DeliveryLog {
        private WeakAddress[] endpoints_;
        private BusBatch[] batches_;

        bool opCall(WeakAddress endpoint, BusBatch batch) @safe {
            endpoints_ ~= endpoint;
            batches_ ~= batch;
            return true;
        }

        BusBatch[] batches() @safe {
            return batches_;
        }

        /// The endpoint each hand-over named, in call order.
        WeakAddress[] endpoints() @safe {
            return endpoints_;
        }
    }

    /// The bus actor's side of the protocol as the client sees it: every handler forwards the message to the real body with the arguments it was handed and records both those arguments and what the body answered. Nothing here reads the caller's data for identity.
    /// One handler only emulates the actor's own half: `busTopics` gates the tokenless query on the capability and then runs `bus.topics()`.
    private final class FakeBusActor {
        MessageBus bus;
        ClientToken[] tokens_; /// the token every message carried, in arrival order
        string[] methods_; /// the handler each message reached, in arrival order
        ulong[] callIds_; /// the correlation id of every call, in arrival order
        ExecuteFuncResult[ulong] answers_; /// what the body answered for a call id
        ulong[] pauseAcks_; /// the sweep ids a `busPauseAck` carried, in arrival order
        string[] targets_; /// the `to` of a `busSend`/`busAsk` and the topic of a topic call
        JSONValue[] data_; /// the payload of every call that carried one
        BusWake[] wakes_; /// the wake policy of every `busAsk`
        BusTopicKind[] kinds_; /// the kind of every `busCreateTopic`
        ulong[] replyIds_; /// the request id of every `busReply`
        long[] afterSeconds_; /// the delay of every `busWake`
        string[] notes_; /// the note of every `busWake`
        WeakAddress[] replyTos_; /// the answer address of every `describePending`
        string[] sessionIds_; /// the session stamp of every `describePending`

        this(MessageBus bus) @safe nothrow {
            this.bus = bus;
        }

        private void record(ClientToken who, string method, ulong callId) @safe {
            tokens_ ~= who;
            methods_ ~= method;
            callIds_ ~= callId;
        }

        private void answer(ulong callId, ExecuteFuncResult result) @safe {
            answers_[callId] = result;
        }

        void busSend(ClientToken who, ParticipantId to, JSONValue data, ulong callId) @safe {
            record(who, "busSend", callId);
            targets_ ~= to;
            data_ ~= data;
            answer(callId, asToolResult(bus.send(who, to, data)));
        }

        void busAsk(ClientToken who, ParticipantId to, JSONValue data, BusWake wake, ulong callId) @safe {
            record(who, "busAsk", callId);
            targets_ ~= to;
            data_ ~= data;
            wakes_ ~= wake;
            answer(callId, asToolResult(bus.ask(who, to, data, wake)));
        }

        void busReply(ClientToken who, ulong requestId, JSONValue data, ulong callId) @safe {
            record(who, "busReply", callId);
            replyIds_ ~= requestId;
            data_ ~= data;
            answer(callId, asToolResult(bus.reply(who, requestId, data)));
        }

        void busPublish(ClientToken who, TopicName topic, JSONValue data, ulong callId) @safe {
            record(who, "busPublish", callId);
            targets_ ~= topic;
            data_ ~= data;
            answer(callId, asToolResult(bus.publish(who, topic, data)));
        }

        void busCreateTopic(ClientToken who, TopicName topic, BusTopicKind kind, ulong callId) @safe {
            record(who, "busCreateTopic", callId);
            targets_ ~= topic;
            kinds_ ~= kind;
            answer(callId, asToolResult(bus.createTopic(who, topic, kind)));
        }

        void busUnsubscribe(ClientToken who, TopicName topic, ulong callId) @safe {
            record(who, "busUnsubscribe", callId);
            targets_ ~= topic;
            answer(callId, asToolResult(bus.unsubscribe(who, topic)));
        }

        void busTopics(ClientToken who, ulong callId) @safe {
            record(who, "busTopics", callId);
            // The body's `topics()` takes no token, so the actor gates the query on the capability first: a dead token learns nothing.
            auto live = bus.participantOf(who);
            BusRefusal refusal;
            bool refused;
            live.match!((ParticipantId _) { refused = false; }, (BusRefusal r) {
                refusal = r;
                refused = true;
            });
            if (refused) {
                answer(callId, ExecuteFuncResult(formatRefusal(refusal), false));
                return;
            }
            // The real actor renders the listing. The fake answers its size, so the query itself still runs against the body.
            answer(callId, ExecuteFuncResult(bus.topics().length.to!string ~ " topics", true));
        }

        void busWake(ClientToken who, long afterSeconds, string note, ulong callId) @safe {
            record(who, "busWake", callId);
            afterSeconds_ ~= afterSeconds;
            notes_ ~= note;
            answer(callId, asToolResult(bus.wake(who, afterSeconds, note)));
        }

        void busPauseAll(ClientToken who, ulong callId) @safe {
            record(who, "busPauseAll", callId);
            answer(callId, asToolResult(bus.pauseAll(who)));
        }

        void busResumeAll(ClientToken who, ulong callId) @safe {
            record(who, "busResumeAll", callId);
            answer(callId, asToolResult(bus.resumeAll(who)));
        }

        void busAttach(ClientToken who, WeakAddress endpoint) @safe {
            tokens_ ~= who;
            methods_ ~= "busAttach";
            bus.attach(who, endpoint);
        }

        void busPauseAck(ClientToken who, ulong sweepId) @safe {
            tokens_ ~= who;
            methods_ ~= "busPauseAck";
            pauseAcks_ ~= sweepId;
            bus.pauseAck(who, sweepId);
        }

        void busClear(ClientToken who) @safe {
            tokens_ ~= who;
            methods_ ~= "busClear";
            bus.clear(who);
        }

        /// The real actor answers `pendingSummary(text, sessionId)` at the address the request carried. The fake only records it, which is what this handler's test asserts (the round trip itself is the real actor's test in `actor.d`).
        void describePending(ClientToken who, WeakAddress replyTo, string sessionId) @safe {
            tokens_ ~= who;
            methods_ ~= "describePending";
            replyTos_ ~= replyTo;
            sessionIds_ ~= sessionId;
        }

        /// The real actor answers `busCountersSnapshot(counters)` at the address the request carried. The fake only records it, like `describePending` above.
        void busCounters(ClientToken who, WeakAddress replyTo) @safe {
            tokens_ ~= who;
            methods_ ~= "busCounters";
            replyTos_ ~= replyTo;
        }
    }

    /// What the tool would read: a success, or the refusal rendered the one way the tool layer renders it (`formatRefusal`).
    private ExecuteFuncResult asToolResult(T)(SumType!(T, BusRefusal) result) @safe {
        return result.match!((T _) => ExecuteFuncResult("ok", true),
                (BusRefusal refusal) => ExecuteFuncResult(formatRefusal(refusal), false));
    }

    private ExecuteFuncResult asToolResult(BusOutcome result) @safe {
        return result.match!((BusOk _) => ExecuteFuncResult("ok", true),
                (BusRefusal refusal) => ExecuteFuncResult(formatRefusal(refusal), false));
    }

    /// Registers through the body and answers the minted token. Fails the test when the registration is refused.
    private ClientToken registerIn(MessageBus bus, ParticipantId id, BusRole role,
            WeakAddress endpoint, string[] subscriptions) @safe {
        return bus.register(id, role, endpoint, subscriptions, id)
            .match!((ClientToken token) => token, (BusRefusal refusal) {
                assert(0, "a test registration must succeed: " ~ formatRefusal(refusal));
                return ClientToken.init;
            });
    }

    /// A body wired to a delivery log, with the sinks a pause needs bound to no-ops: a test drives the client, not the egress.
    private MessageBus clientBus(DeliveryLog log) @safe {
        return new MessageBus(MessageBusConfig.init, (WeakAddress endpoint,
                BusBatch batch) @safe => log.opCall(endpoint, batch),
                (WeakAddress endpoint, ulong sweepId) @safe {}, (WeakAddress endpoint) @safe {
        });
    }

    /// The mailbox is drained one message per `process` call.
    private void pump(ref ActorShell shell, size_t count) {
        foreach (_; 0 .. count)
            shell.process(Clock.currTime);
    }
}

@("a client call builds one message with its token and call id, and the body stamps from") unittest {
    auto log = new DeliveryLog;
    auto bus = clientBus(log);
    auto shell = ActorShell(makeAddress);
    auto actor = new FakeBusActor(bus);
    implActor(actor, &shell);

    auto root = registerIn(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto workerEndpoint = makeAddress();
    registerIn(bus, "w-3", BusRole.worker, workerEndpoint.weakRef, null);

    auto client = new MessageBusClient(shell.address, root);
    auto rootEndpoint = makeAddress();
    client.attach(rootEndpoint.weakRef);
    auto result = client.send("w-3",
            parseJSON(`{"task":"hello","from":{"id":"w-3","role":"worker"}}`));

    assert(result.outcome == ToolOutcome.pending, "an accepted call is answered later");
    assert(result.callId != 0, "a pending result carries the id its answer will name");
    assert(actor.methods_.length == 0, "the client builds the messages; the actor has not run");

    shell.process(Clock.currTime); // busAttach
    shell.process(Clock.currTime); // busSend

    assert(actor.methods_.length == 2 && actor.methods_[1] == "busSend",
            "the attach then the one call: one message each");
    assert(actor.tokens_[1].serial == root.serial && actor.tokens_[1].serial == client.token()
            .serial, "the message carries the client's ClientToken");
    assert(actor.callIds_[0] == result.callId, "the correlation id is the call id");
    assert(actor.answers_[result.callId].success, "the body accepted the notice");

    auto batches = log.batches();
    assert(batches.length == 1 && batches[0].items.length == 1, "one notice was handed over");
    assert(log.endpoints().length == 1 && log.endpoints()[0].toHash == workerEndpoint.weakRef.toHash,
            "the hand-over named w-3's endpoint");
    auto item = batches[0].items[0];
    assert(item.from.id == "root" && item.from.role == BusRole.supervisor,
            "the body stamps from from the registry, never from the payload");
    assert(item.data["task"].str == "hello", "the payload is the caller's data");
    assert(item.data["from"]["id"].str == "w-3", "a `from` inside data is data, not identity");
}

@("after deregister every port method reaches the body and is refused not_permitted") unittest {
    auto log = new DeliveryLog;
    auto bus = clientBus(log);
    auto shell = ActorShell(makeAddress);
    auto actor = new FakeBusActor(bus);
    implActor(actor, &shell);

    auto root = registerIn(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto workerEndpoint = makeAddress();
    registerIn(bus, "w-3", BusRole.worker, workerEndpoint.weakRef, null);

    auto client = new MessageBusClient(shell.address, root);
    auto rootEndpoint = makeAddress();
    client.attach(rootEndpoint.weakRef);
    shell.process(Clock.currTime); // busAttach: the body attaches root before it leaves
    bus.deregister("root", "user_stop").match!((BusOk _) => true, (BusRefusal refusal) {
        assert(0, "the deregistration must succeed: " ~ formatRefusal(refusal));
        return false;
    });

    const data = parseJSON(`{"k":1}`);
    ExecuteFuncResult[] results;
    results ~= client.send("w-3", data);
    results ~= client.ask("w-3", data, false);
    results ~= client.reply(1, data);
    results ~= client.publish("agents", data);
    results ~= client.createTopic("plan", false);
    results ~= client.unsubscribe("agents");
    results ~= client.topics();
    results ~= client.wake(5, "later");
    results ~= client.pauseAll();
    results ~= client.resumeAll();

    foreach (i, r; results)
        assert(i == 0 || r.callId > results[i - 1].callId,
                "every call gets a fresh, increasing call id");

    foreach (r; results)
        assert(r.outcome == ToolOutcome.pending,
                "the handle is still locally alive, so the refusal is the body's answer");

    // What answers below is the FAKE actor, not production: the real MessageBusActor's `answer_` resolves the endpoint via `endpointOf(who)`, which refuses a dead token, so production drops the call and leaves the handle pending for ever (no timeout). That window is unreachable in v1 and becomes an input to `clear()`.
    pump(shell, results.length);

    foreach (r; results) {
        auto answer = r.callId in actor.answers_;
        assert(answer !is null, "every call got an answer");
        assert(answer.outcome == ToolOutcome.done && !answer.success,
                "a refusal is done with a failure: " ~ answer.msg);
        assert(answer.msg.canFind("error: not_permitted:"), answer.msg);
        // The exact wording is core.d's: pinning it proves the answer came from the body through the fake actor, not from the handle.
        assert(answer.msg.canFind("the client token was never issued or its participant has left"),
                "the body's own refusal: " ~ answer.msg);
    }
}

@("an invalidated client refuses every port method locally and builds no message") unittest {
    auto log = new DeliveryLog;
    auto bus = clientBus(log);
    auto shell = ActorShell(makeAddress);
    auto actor = new FakeBusActor(bus);
    implActor(actor, &shell);

    auto root = registerIn(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto client = new MessageBusClient(shell.address, root);
    assert(client.valid(), "a fresh handle with a token can act");
    assert(client.token().serial == root.serial, "token round-trips the registration token");

    client.invalidate();
    assert(!client.valid(), "an invalidated handle is dead");

    const data = parseJSON(`{"k":1}`);
    ExecuteFuncResult[] results;
    results ~= client.send("w-3", data);
    results ~= client.ask("w-3", data, false);
    results ~= client.reply(1, data);
    results ~= client.publish("agents", data);
    results ~= client.createTopic("plan", false);
    results ~= client.unsubscribe("agents");
    results ~= client.topics();
    results ~= client.wake(5, "later");
    results ~= client.pauseAll();
    results ~= client.resumeAll();

    const dead = formatRefusal(deadClient());
    assert(dead == "error: not_permitted: this agent has no live message bus", dead);
    foreach (r; results) {
        assert(r.outcome == ToolOutcome.done, "a dead handle answers now");
        assert(!r.success, "the answer is a refusal");
        assert(r.msg == dead, "one literal for every method: " ~ r.msg);
        assert(r.callId == 0, "a refusal carries no call id");
    }

    // The control calls are fire and forget: there is no result to refuse through, so a dead handle must simply not send them.
    auto endpointStrong = makeAddress();
    client.attach(endpointStrong.weakRef);
    client.pauseAck(1);
    client.clear();

    // A handle built with no address at all is just as dead: an empty WeakAddress swallows a `dynSend` silently, so the call is refused here.
    auto addressless = new MessageBusClient(WeakAddress.init, root);
    auto noAddress = addressless.send("w-3", data);
    assert(noAddress.outcome == ToolOutcome.done && !noAddress.success
            && noAddress.msg == dead, "no actor address is the same dead handle");

    pump(shell, results.length + 4);
    assert(actor.methods_.length == 0, "the dead handle sent nothing");
    assert(actor.tokens_.length == 0, "not even an empty message");
}

@("an unattached client refuses every port call locally; after attach a call goes pending and a second attach does not repoint it") unittest {
    auto log = new DeliveryLog;
    auto bus = clientBus(log);
    auto shell = ActorShell(makeAddress);
    auto actor = new FakeBusActor(bus);
    implActor(actor, &shell);

    auto root = registerIn(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto workerEndpoint = makeAddress();
    registerIn(bus, "w-3", BusRole.worker, workerEndpoint.weakRef, null);

    auto client = new MessageBusClient(shell.address, root);
    const data = parseJSON(`{"k":1}`);
    ExecuteFuncResult[] results;
    results ~= client.send("w-3", data);
    results ~= client.ask("w-3", data, false);
    results ~= client.reply(1, data);
    results ~= client.publish("agents", data);
    results ~= client.createTopic("plan", false);
    results ~= client.unsubscribe("agents");
    results ~= client.topics();
    results ~= client.wake(5, "later");
    results ~= client.pauseAll();
    results ~= client.resumeAll();

    const gate = "error: not_permitted: this agent is not attached to the message bus yet";
    foreach (r; results) {
        assert(r.outcome == ToolOutcome.done, "an unattached handle answers now");
        assert(!r.success, "the answer is a refusal");
        assert(r.msg == gate, "one literal for every method: " ~ r.msg);
        assert(r.callId == 0, "a refusal carries no call id");
    }

    pump(shell, results.length);
    assert(actor.methods_.length == 0, "no message reached the actor before the attach");

    auto first = makeAddress();
    auto second = makeAddress();
    client.attach(first.weakRef);
    shell.process(Clock.currTime);
    assert(actor.methods_.length == 1 && actor.methods_[0] == "busAttach", "attach is one message");
    assert(client.answerTo_.toHash == first.weakRef.toHash,
            "the client records the endpoint it was attached with");

    client.attach(second.weakRef);
    shell.process(Clock.currTime);
    assert(actor.methods_.length == 2 && actor.methods_[1] == "busAttach",
            "the second attach is still sent (the body refuses it)");
    assert(client.answerTo_.toHash == first.weakRef.toHash,
            "and the handle is not repointed by the second attach");
    assert(bus.participantForAddress(first.weakRef).match!((ParticipantId id) => id == "root",
            (BusRefusal _) => false), "the body kept the first endpoint too");

    auto sent = client.send("w-3", data);
    assert(sent.outcome == ToolOutcome.pending, "after attach the same call goes pending");
    assert(sent.callId == 1, "the refused calls consumed no call id: " ~ sent.callId.to!string);
    shell.process(Clock.currTime);
    assert(actor.methods_.length == 3 && actor.methods_[2] == "busSend",
            "the call reached the actor");
    assert(actor.answers_[sent.callId].success, "and the body accepted it");
}

@("pauseAck reaches the core: a stale sweep is ignored and the matching ack ends the sweep") unittest {
    auto log = new DeliveryLog;
    auto bus = clientBus(log);
    auto shell = ActorShell(makeAddress);
    auto actor = new FakeBusActor(bus);
    implActor(actor, &shell);

    auto root = registerIn(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto workerEndpoint = makeAddress();
    auto worker = registerIn(bus, "w-3", BusRole.worker, workerEndpoint.weakRef, null);
    auto workerClient = new MessageBusClient(shell.address, worker);

    auto sweep = bus.pauseAll(root).match!((BusSweepResult paused) => paused, (BusRefusal refusal) {
        assert(0, "the supervisor may pause: " ~ formatRefusal(refusal));
        return BusSweepResult.init;
    });
    assert(sweep.addressed == 1, "w-3 was addressed");
    assert(bus.query().sweep.inProgress && bus.query().sweep.awaitingAck == 1,
            "the barrier waits for w-3");

    workerClient.pauseAck(7); // no such sweep
    shell.process(Clock.currTime);

    assert(actor.methods_.length == 1 && actor.methods_[0] == "busPauseAck",
            "the ack reached the actor");
    assert(actor.tokens_[0].serial == worker.serial, "with the client's token");
    assert(actor.pauseAcks_.length == 1 && actor.pauseAcks_[0] == 7,
            "and the sweep id the caller gave");
    assert(bus.query().sweep.inProgress, "a stale ack is ignored, not completed");
    assert(bus.query().sweep.awaitingAck == 1, "w-3 is still owed");

    workerClient.pauseAck(sweep.sweepId);
    shell.process(Clock.currTime);
    assert(!bus.query().sweep.inProgress, "the real ack completes the barrier");
    assert(bus.query().sweep.awaitingAck == 0, "nobody is owed any more");
}

@("the port's value arguments reach the body unchanged: wakeAny, shared, ids, notes and data") unittest {
    auto log = new DeliveryLog;
    auto bus = clientBus(log);
    auto shell = ActorShell(makeAddress);
    auto actor = new FakeBusActor(bus);
    implActor(actor, &shell);

    auto root = registerIn(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto workerEndpoint = makeAddress();
    registerIn(bus, "w-3", BusRole.worker, workerEndpoint.weakRef, null);
    auto client = new MessageBusClient(shell.address, root);
    auto rootEndpoint = makeAddress();
    client.attach(rootEndpoint.weakRef);
    pump(shell, 1); // busAttach: the body attaches root before the calls
    const data = parseJSON(`{"k":1}`);
    auto asked = client.ask("w-3", data, true);
    auto created = client.createTopic("plan", true);
    auto woke = client.wake(5, "later");
    auto replied = client.reply(42, data);

    pump(shell, 4);

    assert(actor.wakes_ == [BusWake.any], "wakeAny true is the `any` wake policy");
    assert(actor.kinds_ == [BusTopicKind.shared_], "isShared true is a shared topic");
    assert(actor.targets_ == ["w-3", "plan"], "the id and the topic travel as given");
    assert(actor.afterSeconds_ == [5] && actor.notes_ == ["later"],
            "the timer's delay and note travel as given");
    assert(actor.replyIds_ == [42], "the request id travels as given");
    assert(actor.data_.length == 2 && actor.data_[0] == data
            && actor.data_[1] == data, "the JSON payload travels unchanged");
    assert(actor.answers_[asked.callId].success, "the request was accepted");
    assert(actor.answers_[created.callId].success, "the topic was created");
    assert(actor.answers_[woke.callId].success, "the timer was scheduled");

    // The shared kind reached the body, not only the fake's recorder.
    bool sawPlan;
    foreach (row; bus.topics())
        if (row.name == "plan") {
            sawPlan = true;
            assert(row.kind == BusTopicKind.shared_ && row.owner.length == 0,
                    "a shared topic has no owner");
        }
    assert(sawPlan, "the topic exists");
}

@("attach and clear each build one control message carrying the client's token") unittest {
    auto log = new DeliveryLog;
    auto bus = clientBus(log);
    auto shell = ActorShell(makeAddress);
    auto actor = new FakeBusActor(bus);
    implActor(actor, &shell);

    auto root = registerIn(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto client = new MessageBusClient(shell.address, root);
    auto endpointStrong = makeAddress();
    auto endpoint = endpointStrong.weakRef;

    assert(bus.participantForAddress(endpoint).match!((ParticipantId _) => false,
            (BusRefusal _) => true), "nobody holds the address yet");

    client.attach(endpoint);
    shell.process(Clock.currTime);
    assert(actor.methods_[0] == "busAttach" && actor.tokens_[0].serial == root.serial,
            "attach is one message with the capability");
    assert(bus.participantForAddress(endpoint).match!((ParticipantId id) => id == "root",
            (BusRefusal _) => false), "the body wrote the endpoint");

    client.clear();
    shell.process(Clock.currTime);
    assert(actor.methods_[1] == "busClear" && actor.tokens_[1].serial == root.serial,
            "clear is one message with the capability");
}

@("requestPendingSummary builds one describePending with the token and the attached endpoint") unittest {
    auto log = new DeliveryLog;
    auto bus = clientBus(log);
    auto shell = ActorShell(makeAddress);
    auto actor = new FakeBusActor(bus);
    implActor(actor, &shell);

    auto root = registerIn(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto client = new MessageBusClient(shell.address, root);

    // Unattached: the answer would have no address to be delivered at, so the query is not even sent.
    client.requestPendingSummary("session-1");
    shell.process(Clock.currTime);
    assert(actor.methods_.length == 0, "an unattached handle sends nothing");

    auto endpointStrong = makeAddress();
    client.attach(endpointStrong.weakRef);
    shell.process(Clock.currTime);
    assert(actor.methods_.length == 1, "the attach is the first message");

    client.requestPendingSummary("session-1");
    shell.process(Clock.currTime);
    assert(actor.methods_.length == 2 && actor.methods_[1] == "describePending",
            "the query is one message: " ~ (actor.methods_.length == 2 ? actor.methods_[1] : "none"));
    assert(actor.tokens_[1].serial == root.serial, "it carries the capability");
    assert(actor.replyTos_[0].toHash == endpointStrong.weakRef.toHash,
            "and the endpoint attach recorded, the address the answer goes to");
    assert(actor.sessionIds_[0] == "session-1",
            "and the session stamp the answer correlates with: " ~ actor.sessionIds_[0]);

    // An invalidated handle cannot act, so it sends nothing - the local gates the port methods share.
    client.invalidate();
    client.requestPendingSummary("session-1");
    shell.process(Clock.currTime);
    assert(actor.methods_.length == 2, "a dead handle sends nothing");
}

@("requestCounters builds one busCounters with the token and the attached endpoint") unittest {
    auto log = new DeliveryLog;
    auto bus = clientBus(log);
    auto shell = ActorShell(makeAddress);
    auto actor = new FakeBusActor(bus);
    implActor(actor, &shell);

    auto root = registerIn(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto client = new MessageBusClient(shell.address, root);

    // Unattached: the counters' answer would have no address to be delivered at, so the query is not even sent.
    client.requestCounters();
    shell.process(Clock.currTime);
    assert(actor.methods_.length == 0, "an unattached handle sends nothing");

    auto endpointStrong = makeAddress();
    client.attach(endpointStrong.weakRef);
    shell.process(Clock.currTime);
    assert(actor.methods_.length == 1, "the attach is the first message");

    client.requestCounters();
    shell.process(Clock.currTime);
    assert(actor.methods_.length == 2 && actor.methods_[1] == "busCounters",
            "the query is one message: " ~ (actor.methods_.length == 2 ? actor.methods_[1] : "none"));
    assert(actor.tokens_[1].serial == root.serial, "it carries the capability");
    assert(actor.replyTos_[0].toHash == endpointStrong.weakRef.toHash,
            "and the endpoint attach recorded, the address the answer goes to");

    // An invalidated handle cannot act, so it sends nothing - the local gates the port methods share.
    client.invalidate();
    client.requestCounters();
    shell.process(Clock.currTime);
    assert(actor.methods_.length == 2, "a dead handle sends nothing");
}
