/// The bus as an actor: a shell that owns a `MessageBus` body and is its only caller. It carries no policy - every rule lives in the body.
/// What needs an actor runtime is death observation and the clock: every registered endpoint is monitored and its `DownMsg` runs the same `deregister` the graceful path calls. A timer's deadline is computed here. It also speaks the client protocol: one handler per message, answering a pending call with a `dynSend`, never a synchronous call.
module llm.msgbus.actor;

import core.time : seconds;
import std.conv : to;
import std.datetime : Clock;
import std.json : JSONValue;
import std.sumtype : match;

import llm.msgbus.core : BusSweepResult, BusTopicCreated, MessageBus;
import llm.msgbus.types : BusBatch, BusCounters, BusError, BusOk, BusRefusal, BusResult,
    BusTopicKind, BusWake, ClientToken, ParticipantId, TopicName, formatRefusal;
import llm.msgbus.wording;
import llm.tool_call : ExecuteFuncResult;
import my.actor : ActorRef;
import my.actor.channel : dynDelayedSend, dynSend;
import my.actor.mailbox : WeakAddress;
import my.actor.system_msg : DownMsg;

/// The owner of the body and the only thread that ever calls it.
/// The composition root spawns it detached (`sys.spawn!(Config.detached, MessageBusActor)(bus)`): a pooled bus could be starved by busy workers, and the bus's liveness must not depend on pool occupancy. Nothing here reaches the shell, `llm.chat` or the tool layer.
final class MessageBusActor {
    private {
        MessageBus bus_;
        ActorRef self_; /// the handle the timer arm schedules through
    }

    this(MessageBus bus) @safe nothrow {
        bus_ = bus;
    }

    /// The body learns the address deaths are reported to and timers are scheduled on.
    /// It is the actor's first act, before any message is processed, so every monitor issued from here on names an address that is really listening.
    void onSpawn(ActorRef self) @safe {
        self_ = self;
        bus_.setSelf(self.address);
    }

    /// The client protocol: one handler per message `MessageBusClient` sends, each calling one body method and answering the pending call (a refusal is `formatRefusal`; a success is the wording helper's).
    /// Parameter types match the client's `dynSend` calls exactly: unqualified, because a mismatch is dropped silently.
    void busSend(ClientToken who, ParticipantId to, JSONValue data, ulong callId) @safe {
        const result = bus_.send(who, to, data)
            .match!((ulong id) => ExecuteFuncResult(renderSendResult(id, to), true),
                    (BusRefusal refusal) => ExecuteFuncResult(formatRefusal(refusal), false));
        answer_(who, callId, result);
    }

    void busAsk(ClientToken who, ParticipantId to, JSONValue data, BusWake wake, ulong callId) @safe {
        const result = bus_.ask(who, to, data, wake)
            .match!((ulong id) => ExecuteFuncResult(renderAskResult(id, to), true),
                    (BusRefusal refusal) => ExecuteFuncResult(formatRefusal(refusal), false));
        answer_(who, callId, result);
    }

    void busReply(ClientToken who, ulong requestId, JSONValue data, ulong callId) @safe {
        const result = bus_.reply(who, requestId, data)
            .match!((BusOk _) => ExecuteFuncResult(renderReplyResult(requestId), true),
                    (BusRefusal refusal) => ExecuteFuncResult(formatRefusal(refusal), false));
        answer_(who, callId, result);
    }

    void busPublish(ClientToken who, TopicName topic, JSONValue data, ulong callId) @safe {
        const result = bus_.publish(who, topic, data)
            .match!((ulong id) => ExecuteFuncResult(renderPublishResult(id, topic), true),
                    (BusRefusal refusal) => ExecuteFuncResult(formatRefusal(refusal), false));
        answer_(who, callId, result);
    }

    void busCreateTopic(ClientToken who, TopicName topic, BusTopicKind kind, ulong callId) @safe {
        const result = bus_.createTopic(who, topic, kind)
            .match!((BusTopicCreated created) => ExecuteFuncResult(renderCreateTopicResult(topic,
                    created.kind, created.owner), true),
                    (BusRefusal refusal) => ExecuteFuncResult(formatRefusal(refusal), false));
        answer_(who, callId, result);
    }

    void busUnsubscribe(ClientToken who, TopicName topic, ulong callId) @safe {
        const result = bus_.unsubscribe(who, topic).match!((BusOk _) => ExecuteFuncResult(
                renderUnsubscribeResult(topic), true),
                (BusRefusal refusal) => ExecuteFuncResult(formatRefusal(refusal), false));
        answer_(who, callId, result);
    }

    /// `topics()` is tokenless, so the capability is checked first: a dead token learns nothing.
    void busTopics(ClientToken who, ulong callId) @safe {
        const result = bus_.participantOf(who).match!((ParticipantId _) => ExecuteFuncResult(
                renderTopics(bus_.topics()), true),
                (BusRefusal refusal) => ExecuteFuncResult(formatRefusal(refusal), false));
        answer_(who, callId, result);
    }

    void busWake(ClientToken who, long afterSeconds, string note, ulong callId) @safe {
        const result = bus_.wake(who, afterSeconds, note)
            .match!((ulong timerId) => ExecuteFuncResult(renderWakeResult(timerId), true),
                    (BusRefusal refusal) => ExecuteFuncResult(formatRefusal(refusal), false));
        answer_(who, callId, result);
    }

    void busPauseAll(ClientToken who, ulong callId) @safe {
        const result = bus_.pauseAll(who).match!((BusSweepResult swept) => ExecuteFuncResult(
                renderPauseAllResult(swept.addressed), true),
                (BusRefusal refusal) => ExecuteFuncResult(formatRefusal(refusal), false));
        answer_(who, callId, result);
    }

    void busResumeAll(ClientToken who, ulong callId) @safe {
        const result = bus_.resumeAll(who).match!((BusOk _) => ExecuteFuncResult(renderResumeAllResult(),
                true), (BusRefusal refusal) => ExecuteFuncResult(formatRefusal(refusal), false));
        answer_(who, callId, result);
    }

    /// The endpoint call has no answer: the body refuses a second attach and keeps the first, and the client is fire-and-forget.
    void busAttach(ClientToken who, WeakAddress endpoint) @safe {
        bus_.attach(who, endpoint);
    }

    /// "I have actually stopped" - no answer: a stale or foreign sweep id is ignored.
    void busPauseAck(ClientToken who, ulong sweepId) @safe {
        bus_.pauseAck(who, sweepId);
    }

    /// The session switch: the body resets the session state and keeps the caller's participant. Fire-and-forget - `clear` has no answer.
    void busClear(ClientToken who) @safe {
        bus_.clear(who);
    }

    /// The "what am I waiting for" query: an internal actor request, never a tool. The body renders. The answer goes to the address the request carried - the participant's own endpoint - as `pendingSummary(text, sessionId)`, whose handler appends the block unless the stamp names a session that has ended.
    /// A dead token renders "", and the requester's injection helper adds nothing for empty text, so the answer is always sent and always total.
    void describePending(ClientToken who, WeakAddress replyTo, string sessionId) @safe {
        const text = bus_.describePending(who);
        if (!replyTo.empty)
            dynSend(replyTo, "pendingSummary", text, sessionId);
    }

    /// The counters the two explicit moments emit with: an internal request, never a tool. The body answers a plain copy. The answer goes to the address the request carried as `busCountersSnapshot(counters)`.
    /// The token rides along like every control call, but the counters describe the bus, not the caller, so they are not capability-gated beyond the request itself.
    void busCounters(ClientToken who, WeakAddress replyTo) @safe {
        if (!replyTo.empty)
            dynSend(replyTo, "busCountersSnapshot", bus_.counters());
    }

    /// The answer to a pending call: the agent's `toolResultDelivered(callId, result)` at the requester's endpoint. A dead token or an unattached participant has no address to answer to. The call is dropped.
    /// The client's local gate covers only the unattached case: a handle whose participant has left still goes pending (`ClientToken.valid()` checks only the serial), and this drop is then the whole answer.
    private void answer_(ClientToken who, ulong callId, ExecuteFuncResult result) @safe {
        bus_.endpointOf(who).match!((WeakAddress address) {
            if (!address.empty)
                dynSend(address, "toolResultDelivered", callId, result);
        }, (BusRefusal) {});
    }

    /// Schedule a timer the body has recorded: the only clock in the bus.
    /// The deadline is computed here, on the bus actor's thread, from the `scheduleTimer` the body sent itself - so the request path never reads a clock. The delayed message names `timerFired` with the timer's own `ulong` id: `dynDelayedSend` matches the parameter types exactly.
    void scheduleTimer(ulong timerId, long afterSeconds) @safe {
        dynDelayedSend(self_.address, Clock.currTime + afterSeconds.seconds, "timerFired", timerId);
    }

    /// A timer came due: the body turns it into the owner's notice (or drops it, for a stale id).
    void timerFired(ulong timerId) @safe {
        bus_.timerFired(timerId);
    }

    /// A `DownMsg` is terminal: the endpoint the bus holds is the only one the participant will ever have, so its death *is* the participant's death and it runs the same `deregister` a graceful stop runs. A death that names no attached address is ignored.
    /// Nothing on this path may throw: the framework wraps a `DownMsg` handler in `catch (Throwable)`, so an escaping exception would abort the exit halfway - a live token for a dead participant.
    void onDownMessage(DownMsg msg) @safe {
        bus_.participantForAddress(msg.source).match!((ParticipantId id) {
            bus_.deregister(id, "actor_down: " ~ msg.reason.to!string);
        }, (BusRefusal) { /* a death the bus never monitored: nothing to deregister */ });
    }
}

version (unittest) {
    import std.algorithm : canFind;
    import std.json : parseJSON;

    import llm.config : MessageBusConfig;
    import llm.msgbus.client : MessageBusClient;
    import llm.msgbus.core : PauseSink, ResumeSink;
    import llm.msgbus.log : BusDiagnosticKind;
    import llm.msgbus.types : BusBatch, BusError, BusKind, BusParticipantInfo,
        BusResult, BusRole, ClientToken, formatRefusal;
    import llm.tool_call : ToolOutcome;
    import my.actor : ActorShell, ExitReason, makeAddress;
    import my.actor.channel : dynSend;
    import my.actor.mailbox : WeakAddress;
    import my.actor.msg : sendExit;
    import my.actor.registration : implActor;

    /// The transport production binds: a released address is the one death the sink can see itself. Otherwise the batch is a `dynSend`, which is `void` and never reports one, so a death always arrives as a `DownMsg`.
    private bool actorSink(WeakAddress endpoint, BusBatch batch) @trusted {
        auto strong = endpoint.lock();
        if (strong.empty)
            return false;
        dynSend(strong.weakRef, "busDeliver", batch);
        return true;
    }

    /// The endpoint of a participant: an actor that lives until it is told to exit.
    private final class StubParticipant {
        void ping() @safe nothrow {
        }

        void busDeliver(BusBatch batch) @safe nothrow {
        }
    }

    /// An endpoint that keeps every batch its mailbox delivered, so a fired timer's notice can be read back instead of only counted.
    private final class TimerRecorder {
        private BusBatch[] batches_;

        void ping() @safe nothrow {
        }

        void busDeliver(BusBatch batch) @safe nothrow {
            batches_ ~= batch;
        }

        size_t count() const @safe {
            return batches_.length;
        }
    }

    /// Registers through the body and answers the minted token; fails the test when refused.
    private ClientToken registered(MessageBus bus, ParticipantId id, BusRole role,
            WeakAddress endpoint, string[] subscriptions) @safe {
        return bus.register(id, role, endpoint, subscriptions, id)
            .match!((ClientToken token) => token, (BusRefusal refusal) {
                assert(0, "a test registration must succeed: " ~ formatRefusal(refusal));
                return ClientToken.init;
            });
    }

    /// A body wired to the real transport: the composition production binds, so a test that reaches the sink proves the delegate types line up with what `actorSink` provides.
    private MessageBus busWithActorSink(MessageBusConfig conf = MessageBusConfig.init) @safe {
        return new MessageBus(conf, (WeakAddress endpoint,
                BusBatch batch) @safe => actorSink(endpoint, batch));
    }

    /// The same body with the pause and resume egress a test binds: the delivery path is production's, the two sinks are the test's (no-op or recorder).
    private MessageBus busWithSinks(MessageBusConfig conf, PauseSink pause, ResumeSink resume) @safe {
        return new MessageBus(conf, (WeakAddress endpoint,
                BusBatch batch) @safe => actorSink(endpoint, batch), pause, resume);
    }

    /// True when `found` names nobody - the shape both a dead token and an unknown address answer with, so a test never asserts on a value that could be a false positive.
    private bool namesNobody(BusResult!ParticipantId found) @safe {
        return found.match!((ParticipantId id) => false, (BusRefusal refusal) => true);
    }

    /// The probe endpoint: records every answer the bus hands back through `toolResultDelivered`, and every batch a subscription delivered.
    private final class ToolResultProbe {
        private ulong[] callIds_;
        private ExecuteFuncResult[] results_;
        private BusBatch[] batches_;

        void ping() @safe nothrow {
        }

        void toolResultDelivered(ulong callId, ExecuteFuncResult result) nothrow {
            callIds_ ~= callId;
            results_ ~= result;
        }

        void busDeliver(BusBatch batch) @safe nothrow {
            batches_ ~= batch;
        }
    }

    /// The endpoint a `describePending` answer arrives at: the text the bus rendered, with the session stamp the request carried, as `pendingSummary(text, sessionId)` delivered it.
    private final class SummaryProbe {
        private string[] texts_;
        private string[] stamps_;

        void ping() @safe nothrow {
        }

        void pendingSummary(string text, string sessionId) nothrow {
            texts_ ~= text;
            stamps_ ~= sessionId;
        }

        void busDeliver(BusBatch batch) @safe nothrow {
        }

        string[] summaries() @safe {
            return texts_;
        }

        string[] stamps() @safe {
            return stamps_;
        }
    }

    /// The endpoint a `busCounters` answer arrives at: the counters the bus answered with, as `busCountersSnapshot(counters)` delivered them.
    private final class CountersProbe {
        private BusCounters[] counters_;

        void ping() @safe nothrow {
        }

        void busCountersSnapshot(BusCounters counters) nothrow {
            counters_ ~= counters;
        }

        void busDeliver(BusBatch batch) @safe nothrow {
        }

        BusCounters[] arrivals() @safe {
            return counters_;
        }
    }

    /// The `query()` row for `id`; fails the test when the snapshot has no such participant.
    private BusParticipantInfo participantRow(MessageBus bus, ParticipantId id) @safe {
        foreach (row; bus.query().participants)
            if (row.id == id)
                return row;
        assert(0, "no participant row for '" ~ id ~ "'");
        return BusParticipantInfo.init;
    }

    /// The mailbox is drained one message per `process` call.
    private void pump(ref ActorShell shell, size_t count) {
        foreach (_; 0 .. count)
            shell.process(Clock.currTime);
    }
}

@("a dead endpoint deregisters its participant, with no manual call anywhere in the test") unittest {
    auto busShell = ActorShell(makeAddress);
    auto bus = busWithActorSink();
    auto busActor = new MessageBusActor(bus);
    implActor(busActor, &busShell);

    auto stubShell = ActorShell(makeAddress);
    auto stub = new StubParticipant;
    implActor(stub, &stubShell);

    // The launch hook is the actor's first act, so the body knows where deaths arrive before the registration that monitors an endpoint.
    busShell.process(Clock.currTime);

    auto token = registered(bus, "w-1", BusRole.worker, stubShell.address, [
        "tasks"
    ]);
    assert(bus.topics().length == 1, "the grant created the shared topic");
    assert(!namesNobody(bus.participantForAddress(stubShell.address)),
            "the endpoint is the participant's identity");

    // Nothing but the death of its endpoint can tell the bus that this participant is gone: no `deregister` call is made anywhere below.
    sendExit(stubShell.address, ExitReason.userShutdown);
    foreach (_; 0 .. 5) {
        stubShell.process(Clock.currTime);
        busShell.process(Clock.currTime);
    }

    assert(namesNobody(bus.participantForAddress(stubShell.address)), "a dead address names nobody");
    assert(namesNobody(bus.participantOf(token)), "the token died with its participant");
    assert(bus.topics().length == 0, "the shared topic it created went with the last subscriber");

    // The abrupt path is the graceful path: one removal diagnostic and one exit diagnostic, whose detail carries the literal reason the monitor path uses plus the runtime's own code.
    auto diagnostics = bus.log().diagnostics();
    assert(diagnostics.length == 2, "a removal and an exit: " ~ diagnostics.length.to!string);
    assert(diagnostics[0].kind == BusDiagnosticKind.topicRemoved, "the topic went first");
    assert(diagnostics[$ - 1].kind == BusDiagnosticKind.agentExited, "then the participant");
    assert(diagnostics[$ - 1].detail.canFind("w-1: actor_down: "),
            "the reason names the death path and the runtime's code: " ~ diagnostics[$ - 1].detail);
    assert(bus.log().length() == 2, "one topic_removed event and one agent_exited event");
}

@("a death that names no participant the bus holds changes nothing") unittest {
    auto bus = busWithActorSink();
    auto actor = new MessageBusActor(bus);
    auto token = registered(bus, "w-1", BusRole.worker, WeakAddress.init, null);

    // An address nobody attached: the bus cannot know whose death this is, and must not guess.
    auto stranger = makeAddress();
    actor.onDownMessage(DownMsg(stranger.weakRef));

    assert(!namesNobody(bus.participantOf(token)), "the live participant keeps its token");
    assert(bus.log().length() == 0, "an unrecognised death is not accepted traffic");
    assert(bus.log().diagnostics().length == 0, "and not a diagnostic either");
    assert(bus.topics().length == 0, "and it removed nothing");
    assert(bus.participantForAddress(stranger.weakRef).match!((ParticipantId id) => false,
            (BusRefusal refusal) => refusal.code == BusError.unknown_recipient),
            "the stranger still names nobody, with the code the lookup owns");
}

@("wake schedules through the shell and the delayed timerFired reaches the owner's batch") unittest {
    auto busShell = ActorShell(makeAddress);
    auto stubShell = ActorShell(makeAddress);
    auto stub = new TimerRecorder;
    implActor(stub, &stubShell);

    auto bus = busWithActorSink();
    auto busActor = new MessageBusActor(bus);
    implActor(busActor, &busShell);
    busShell.process(Clock.currTime); // the launch hook: the body learns its actor address

    auto token = registered(bus, "w-1", BusRole.worker, stubShell.address, null);
    auto timerId = bus.wake(token, 30, "later").match!((ulong id) => id, (BusRefusal refusal) {
        assert(0, "a wake must be accepted: " ~ formatRefusal(refusal));
        return 0UL;
    });
    assert(timerId == 1, "the timer is recorded and numbered");

    // The body asked its own shell to schedule the timer; the shell now computes the deadline.
    busShell.process(Clock.currTime);
    busShell.process(Clock.currTime);
    assert(stub.count() == 0, "nothing fires before the deadline");

    busShell.process(Clock.currTime + 31.seconds); // past the deadline: the delayed timerFired
    stubShell.process(Clock.currTime); // the delivery reaches the endpoint's mailbox
    assert(stub.count() == 1,
            "the fired timer reaches the owner's mailbox once: " ~ stub.count().to!string);
    assert(stub.batches_[0].items.length == 1, "as one notice item");
    auto item = stub.batches_[0].items[0];
    assert(item.kind == BusKind.notice, "a timer is a notice");
    assert(item.from.id == "w-1" && item.from.role == BusRole.worker, "from the owner itself");
    assert(item.data["op"].str == "timer" && item.data["timerId"].uinteger == 1
            && item.data["note"].str == "later", "with the timer payload");
}

@(
        "a tool call goes pending and the bus answers it at the requester's endpoint with the rendered result") unittest {
    auto busShell = ActorShell(makeAddress);
    auto bus = busWithActorSink();
    auto busActor = new MessageBusActor(bus);
    implActor(busActor, &busShell);
    busShell.process(Clock.currTime); // the launch hook: the body learns its actor address

    auto probeShell = ActorShell(makeAddress);
    auto probe = new ToolResultProbe;
    implActor(probe, &probeShell);

    auto root = registered(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto workerEndpoint = makeAddress();
    registered(bus, "w-1", BusRole.worker, workerEndpoint.weakRef, null);

    auto client = new MessageBusClient(busShell.address, root);
    client.attach(probeShell.address);
    busShell.process(Clock.currTime); // busAttach reaches the body

    auto result = client.send("w-1", parseJSON(`{"task":"hello"}`));
    assert(result.outcome == ToolOutcome.pending, "an accepted call is answered later");
    assert(result.callId == 1, "the first call id is 1: " ~ result.callId.to!string);

    busShell.process(Clock.currTime); // busSend: the body accepts and answers at the probe
    pump(probeShell, 3); // the monitor request, then the answer

    assert(probe.callIds_.length == 1 && probe.callIds_[0] == 1, "the answer names the call id");
    assert(probe.results_.length == 1, "one answer");
    assert(probe.results_[0] == ExecuteFuncResult("sent notice id=1 to w-1; your turn continues",
            true), "the pinned wording with success: " ~ probe.results_[0].msg);
}

@("a refused tool call is answered on the same path with the rendered refusal") unittest {
    auto busShell = ActorShell(makeAddress);
    auto bus = busWithActorSink();
    auto busActor = new MessageBusActor(bus);
    implActor(busActor, &busShell);
    busShell.process(Clock.currTime);

    auto probeShell = ActorShell(makeAddress);
    auto probe = new ToolResultProbe;
    implActor(probe, &probeShell);

    auto root = registered(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto workerEndpoint = makeAddress();
    registered(bus, "w-1", BusRole.worker, workerEndpoint.weakRef, null);

    auto client = new MessageBusClient(busShell.address, root);
    client.attach(probeShell.address);
    busShell.process(Clock.currTime);

    auto result = client.send("w-9", parseJSON(`{"k":1}`));
    assert(result.outcome == ToolOutcome.pending, "the call is answered by the bus");
    busShell.process(Clock.currTime);
    pump(probeShell, 3);

    assert(probe.callIds_.length == 1 && probe.callIds_[0] == result.callId,
            "the refusal names the call id of the request");
    assert(probe.results_.length == 1 && !probe.results_[0].success, "a refusal is a failed result");
    assert(probe.results_[0].msg == "error: unknown_recipient: no participant with id 'w-9'",
            probe.results_[0].msg);
}

@("describePending answers pendingSummary with the rendered text at the address the request named") unittest {
    auto busShell = ActorShell(makeAddress);
    auto bus = busWithActorSink();
    auto busActor = new MessageBusActor(bus);
    implActor(busActor, &busShell);
    busShell.process(Clock.currTime); // the launch hook: the body learns its actor address

    auto probeShell = ActorShell(makeAddress);
    auto probe = new SummaryProbe;
    implActor(probe, &probeShell);

    auto root = registered(bus, "root", BusRole.supervisor, probeShell.address, [
        "agents"
    ]);
    auto workerEndpoint = makeAddress();
    registered(bus, "w-1", BusRole.worker, workerEndpoint.weakRef, null);

    const replyId = bus.ask(root, "w-1", JSONValue(["task": JSONValue("lint")]),
            BusWake.all).match!((ulong id) => id, (BusRefusal refusal) {
        assert(0, "the ask must be accepted: " ~ formatRefusal(refusal));
        return 0UL;
    });

    // The internal request the agent's compression path makes: one message, the capability, the address the answer goes to and the session stamp the answer correlates with.
    dynSend(busShell.address, "describePending", root, probeShell.address, "session-1");
    pump(busShell, 1); // the query reaches the bus actor
    pump(probeShell, 1); // the pendingSummary answer reaches the requester's mailbox

    assert(probe.summaries().length == 1, "one answer: " ~ probe.summaries().length.to!string);
    assert(probe.summaries()[0].canFind("You are waiting for replies to 1 request:"),
            "the rendered block: [" ~ probe.summaries()[0] ~ "]");
    assert(probe.summaries()[0].canFind("request id=" ~ replyId.to!string ~ " from w-1 (worker)"),
            "it names the open request: [" ~ probe.summaries()[0] ~ "]");
    assert(probe.stamps().length == 1 && probe.stamps()[0] == "session-1",
            "the answer echoes the query's session stamp: " ~ (probe.stamps()
                .length == 1 ? probe.stamps()[0] : "none"));

    // A query about the state, not a message in it: the log grew by the ask alone.
    assert(bus.log().length() == 1, "no log entry for the query: " ~ bus.log().length().to!string);
}

@(
        "busCounters answers busCountersSnapshot with the body's counters at the address the request named") unittest {
    auto busShell = ActorShell(makeAddress);
    auto bus = busWithActorSink();
    auto busActor = new MessageBusActor(bus);
    implActor(busActor, &busShell);
    busShell.process(Clock.currTime); // the launch hook: the body learns its actor address

    auto probeShell = ActorShell(makeAddress);
    auto probe = new CountersProbe;
    implActor(probe, &probeShell);

    auto root = registered(bus, "root", BusRole.supervisor, probeShell.address, [
        "agents"
    ]);
    auto workerEndpoint = makeAddress();
    auto workerToken = registered(bus, "w-1", BusRole.worker, workerEndpoint.weakRef, null);

    // Make the counters non-trivial before the query: two accepted notices, one accepted request, and one refusal the funnel counted - the peer holds an unanswered request of its own, so the closing ask must be refused.
    const data = JSONValue(["op": JSONValue("hi")]);
    const accept = (BusResult!ulong result, string what) => result.match!((ulong id) {
        return id;
    }, (BusRefusal refusal) {
        assert(0, what ~ " must be accepted: " ~ formatRefusal(refusal));
        return 0UL;
    });
    accept(bus.send(root, "w-1", data), "the first notice");
    accept(bus.send(root, "w-1", data), "the second notice");
    accept(bus.ask(workerToken, "root", data, BusWake.all), "the request");
    bus.ask(root, "w-1", data, BusWake.all).match!((ulong id) {
        assert(0, "the peer holds a replyId, so this ask cannot be accepted");
        return 0UL;
    }, (BusRefusal refusal) => 0UL);

    // The internal request the agent's two explicit moments make: one message, the capability, and the address the answer goes to.
    dynSend(busShell.address, "busCounters", root, probeShell.address);
    pump(busShell, 1); // the query reaches the bus actor
    // The ask the counters ride behind delivered its own busDeliver to the requester's endpoint first: one pump takes that batch, the next the busCountersSnapshot answer.
    pump(probeShell, 2);

    const arrivals = probe.arrivals();
    assert(arrivals.length == 1, "one answer: " ~ arrivals.length.to!string);
    const expected = bus.query().counters;
    assert(arrivals[0].sends == expected.sends && arrivals[0].sends == 2,
            "the counters are the body's: " ~ arrivals[0].sends.to!string);
    assert(arrivals[0].asks == expected.asks && arrivals[0].asks == 1,
            "the accepted request: " ~ arrivals[0].asks.to!string);
    assert(arrivals[0].refusals.get(BusError.would_deadlock, 0) == 1,
            "the refused request is counted: " ~ arrivals[0].refusals.length.to!string);
    assert(bus.log().length() == 3, "no log entry for the query: " ~ bus.log().length().to!string);
}

@("describePending for a dead token answers the empty text, which the requester adds nothing for") unittest {
    auto busShell = ActorShell(makeAddress);
    auto bus = busWithActorSink();
    auto busActor = new MessageBusActor(bus);
    implActor(busActor, &busShell);
    busShell.process(Clock.currTime);

    auto probeShell = ActorShell(makeAddress);
    auto probe = new SummaryProbe;
    implActor(probe, &probeShell);

    registered(bus, "root", BusRole.supervisor, probeShell.address, null);

    dynSend(busShell.address, "describePending", ClientToken(), probeShell.address, "session-1");
    pump(busShell, 1);
    pump(probeShell, 1);

    assert(probe.summaries().length == 1,
            "the answer is still sent: " ~ probe.summaries().length.to!string);
    assert(probe.summaries()[0] == "",
            "a token that resolves to nobody renders the empty text: [" ~ probe.summaries()[0] ~ "]");
}

@(
        "busAttach reaches the body: query() shows the participant attached and a second attach keeps the first endpoint") unittest {
    auto busShell = ActorShell(makeAddress);
    auto bus = busWithActorSink();
    auto busActor = new MessageBusActor(bus);
    implActor(busActor, &busShell);
    busShell.process(Clock.currTime);

    auto probeShell = ActorShell(makeAddress);
    auto probe = new ToolResultProbe;
    implActor(probe, &probeShell);

    auto root = registered(bus, "root", BusRole.supervisor, WeakAddress.init, null);
    auto client = new MessageBusClient(busShell.address, root);

    assert(participantRow(bus, "root").state == "starting",
            "an unattached participant reports starting");

    client.attach(probeShell.address);
    busShell.process(Clock.currTime);
    assert(participantRow(bus, "root").state == "idle",
            "the endpoint attach wrote makes the participant attached, not starting");

    auto second = makeAddress();
    client.attach(second.weakRef);
    busShell.process(Clock.currTime);

    assert(bus.participantForAddress(probeShell.address).match!((ParticipantId id) => id == "root",
            (BusRefusal) => false), "the first endpoint stays the participant's address");
    assert(bus.participantForAddress(second.weakRef).match!((ParticipantId _) => false,
            (BusRefusal refusal) => refusal.code == BusError.unknown_recipient),
            "the refused second attach wrote nothing");
    assert(participantRow(bus, "root").state == "idle",
            "the refused second attach leaves the participant attached");
}

@(
        "busPauseAck reaches the body: the last ack completes the sweep and stages system_paused for the subscriber") unittest {
    auto busShell = ActorShell(makeAddress);
    auto bus = busWithSinks(MessageBusConfig.init, (WeakAddress endpoint, ulong sweepId) @safe {
    }, (WeakAddress endpoint) @safe {});
    auto busActor = new MessageBusActor(bus);
    implActor(busActor, &busShell);
    busShell.process(Clock.currTime);

    auto probeShell = ActorShell(makeAddress);
    auto probe = new ToolResultProbe;
    implActor(probe, &probeShell);

    auto workerShell = ActorShell(makeAddress);
    auto worker = new StubParticipant;
    implActor(worker, &workerShell);

    auto root = registered(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto workerToken = registered(bus, "w-1", BusRole.worker, workerShell.address, null);
    registered(bus, "w-2", BusRole.worker, WeakAddress.init, ["agents"]); // unattached subscriber

    auto rootCaller = new MessageBusClient(busShell.address, root);
    rootCaller.attach(probeShell.address);
    busShell.process(Clock.currTime); // busAttach

    auto paused = rootCaller.pauseAll();
    assert(paused.outcome == ToolOutcome.pending, "an accepted pause is answered later");
    busShell.process(Clock.currTime); // busPauseAll: the sweep starts and the answer goes to the probe
    pump(probeShell, 3);
    assert(probe.results_.length == 1 && probe.results_[0].success, "the pause call is answered");
    assert(probe.results_[0].msg == "pause requested for 1 agents; system_paused follows",
            probe.results_[0].msg);
    assert(bus.query().sweep.inProgress && bus.query().sweep.awaitingAck == 1,
            "the sweep waits for w-1's ack");

    auto workerClient = new MessageBusClient(busShell.address, workerToken);
    workerClient.pauseAck(bus.query().sweep.sweepId);
    busShell.process(Clock.currTime); // busPauseAck: the last ack completes the sweep
    assert(!bus.query().sweep.inProgress, "the last ack completes the sweep");

    // system_paused went to the agents topic: delivered to root (attached to the probe) and staged in w-2's attachment buffer (unattached).
    pump(probeShell, 3);
    assert(probe.batches_.length == 1, "the attached subscriber receives one batch");
    assert(probe.batches_[0].items.length == 1
            && probe.batches_[0].items[0].kind == BusKind.event, "one event item");
    assert(probe.batches_[0].items[0].data["op"].str == "system_paused",
            probe.batches_[0].items[0].data["op"].str);
    assert(participantRow(bus, "w-2").queueDepth == 1,
            "the unattached subscriber has the event staged in its attachment buffer");
}

@("the remaining tool-call handlers answer through the same path with their pinned wording") unittest {
    auto busShell = ActorShell(makeAddress);
    auto bus = busWithActorSink();
    auto busActor = new MessageBusActor(bus);
    implActor(busActor, &busShell);
    busShell.process(Clock.currTime);

    auto probeShell = ActorShell(makeAddress);
    auto probe = new ToolResultProbe;
    implActor(probe, &probeShell);

    auto root = registered(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    auto client = new MessageBusClient(busShell.address, root);
    client.attach(probeShell.address);
    busShell.process(Clock.currTime); // busAttach

    const data = parseJSON(`{"k":1}`);
    auto listed = client.topics();
    auto created = client.createTopic("plan", false);
    auto published = client.publish("agents", data);
    auto dropped = client.unsubscribe("agents");
    auto woke = client.wake(5, "later");
    auto resumed = client.resumeAll();
    foreach (call; [listed, created, published, dropped, woke, resumed])
        assert(call.outcome == ToolOutcome.pending, "every call is answered by the bus");

    pump(busShell, 6); // one message per call; the wake's scheduleTimer stays queued
    pump(probeShell, 8); // the monitor request, then one answer per call

    immutable expected = [
        "agents (shared, owner -, 1 subscribers)", "topic plan (owned by root)",
        "published notice id=1 to agents", "unsubscribed from agents",
        "timer id=1 scheduled", "resume requested"
    ];
    assert(probe.results_.length == expected.length,
            "one answer per call: " ~ probe.results_.length.to!string);
    foreach (i, answer; probe.results_) {
        assert(answer.success, answer.msg);
        assert(answer.msg == expected[i], "call " ~ (i + 1).to!string ~ ": " ~ answer.msg);
        assert(probe.callIds_[i] == i + 1, "the answer names its call id");
    }
}

@("busAsk and busReply answer both sides at their endpoints and carry the request to the responder") unittest {
    auto busShell = ActorShell(makeAddress);
    auto bus = busWithActorSink();
    auto busActor = new MessageBusActor(bus);
    implActor(busActor, &busShell);
    busShell.process(Clock.currTime);

    auto rootProbeShell = ActorShell(makeAddress);
    auto rootProbe = new ToolResultProbe;
    implActor(rootProbe, &rootProbeShell);

    auto workerProbeShell = ActorShell(makeAddress);
    auto workerProbe = new ToolResultProbe;
    implActor(workerProbe, &workerProbeShell);

    auto root = registered(bus, "root", BusRole.supervisor, WeakAddress.init, null);
    auto worker = registered(bus, "w-1", BusRole.worker, WeakAddress.init, null);

    auto rootCaller = new MessageBusClient(busShell.address, root);
    rootCaller.attach(rootProbeShell.address);
    busShell.process(Clock.currTime); // busAttach root

    auto workerClient = new MessageBusClient(busShell.address, worker);
    workerClient.attach(workerProbeShell.address);
    busShell.process(Clock.currTime); // busAttach worker

    auto asked = rootCaller.ask("w-1", parseJSON(`{"q":1}`), false);
    assert(asked.outcome == ToolOutcome.pending, "the request call is answered later");
    busShell.process(Clock.currTime); // busAsk: the request reaches w-1 and the answer root

    pump(rootProbeShell, 3);
    assert(rootProbe.results_.length == 1 && rootProbe.results_[0].success,
            "the asker's answer is a success");
    assert(rootProbe.results_[0].msg == "sent request id=1 to w-1; your turn ends now; the reply arrives as a new turn",
            rootProbe.results_[0].msg);

    pump(workerProbeShell, 3);
    assert(workerProbe.batches_.length == 1 && workerProbe.batches_[0].items.length == 1,
            "the request reached w-1's endpoint as one batch");
    auto request = workerProbe.batches_[0].items[0];
    assert(request.kind == BusKind.request && request.id == 1
            && request.from.id == "root", "a request item with id 1 from root");
    assert(request.data["q"].integer == 1, "with the caller's payload");

    auto replied = workerClient.reply(1, parseJSON(`{"a":1}`));
    assert(replied.outcome == ToolOutcome.pending, "the reply call is answered later");
    busShell.process(Clock.currTime); // busReply: the reply reaches root and the answer w-1

    pump(rootProbeShell, 3);
    assert(rootProbe.batches_.length == 1 && rootProbe.batches_[0].items.length == 1,
            "the reply reached the requester's endpoint");
    auto replyItem = rootProbe.batches_[0].items[0];
    assert(replyItem.kind == BusKind.reply && replyItem.replyId == 1
            && replyItem.request.id == 1, "a reply item carrying the whole request");

    pump(workerProbeShell, 3);
    assert(workerProbe.results_.length == 1 && workerProbe.results_[0].success,
            "the responder's answer is a success");
    assert(workerProbe.results_[0].msg == "replied to request id=1", workerProbe.results_[0].msg);
    assert(bus.query().outstanding.length == 0, "the reply closed the request");
}

@("busClear reaches the body: the caller survives and the rest of the session is dropped") unittest {
    auto busShell = ActorShell(makeAddress);
    auto bus = busWithActorSink();
    auto busActor = new MessageBusActor(bus);
    implActor(busActor, &busShell);
    busShell.process(Clock.currTime); // the launch hook: the body learns its actor address

    auto root = registered(bus, "root", BusRole.supervisor, WeakAddress.init, [
        "agents"
    ]);
    registered(bus, "w-1", BusRole.worker, WeakAddress.init, null);

    auto rootCaller = new MessageBusClient(busShell.address, root);
    rootCaller.clear();
    busShell.process(Clock.currTime); // busClear reaches the body

    auto snapshot = bus.query();
    assert(snapshot.participants.length == 1
            && snapshot.participants[0].id == "root", "only the caller survives the switch");
    assert(snapshot.topics.length == 1 && snapshot.topics[0].name == "agents"
            && snapshot.topics[0].kind == BusTopicKind.shared_,
            "the caller's subscription is re-granted as the shared agents topic");
    auto diagnostics = bus.log().diagnostics();
    assert(diagnostics.length == 1 && diagnostics[0].kind == BusDiagnosticKind.busCleared,
            "the body reset the log and wrote the busCleared diagnostic");
}
