/// The bus body: registry with tokens and attachment, the send paths (notice, request, reply) with their refusals, the topic lifecycle, the exit path with replyId resolution, the pause sweep, the delivery seam with its attachment-buffer flush, the timers, the log accessor and the derived state.
module llm.msgbus.core;

import std.algorithm : canFind, count, filter, sort, map, among;
import std.conv : to;
import std.json : JSONValue;
import std.sumtype : match;

import llm.config : MessageBusConfig, ToolLimits;
import llm.msgbus.log : BusDiagnosticKind, BusLog, BusLogEntry, BusRefusalEntry;
import llm.msgbus.types : BusBatch, BusBatchItem, BusCounters, BusEnvelope, BusError, BusFrom, BusKind, BusOk,
    BusOutcome, BusOutstandingInfo, BusParticipantInfo, BusRefusal, BusResult,
    BusRole, BusSnapshot, BusSweepInfo, BusTarget,
    BusTopicInfo, BusTopicKind, BusWake, ClientToken, ParticipantId,
    ParticipantTarget, TopicName, TopicTarget, dataBytes, toName;
import my.actor.channel : dynSend;
import my.actor.mailbox : WeakAddress;
import my.actor.msg : monitor;

/// The lifecycle topic (`agent_exited`, `system_paused`, ...): the name the root is granted at registration, so a bus-generated event about the session has one home.
enum agentsTopic = "agents";

/// The sender every bus-generated item is stamped with. The bus is not a participant, so this can never be forged by one.
private BusFrom busFrom_() @safe pure nothrow {
    return BusFrom("bus", BusRole.observer);
}

/// True when the role may stop and release the whole session. One privileged role, one check: `supervisor`.
/// The root agent is a supervisor. Its coordination duty is a label (`register`'s `label`), not a role.
private bool canControl_(BusRole role) @safe pure nothrow {
    return role == BusRole.supervisor;
}

/// The one place the bus touches a mailbox. Production binds the actor transport, tests bind a recorder.
/// `false` means "the endpoint address was released" - a death arrives as a `DownMsg`, never as this value.
alias DeliverySink = bool delegate(WeakAddress endpoint, BusBatch batch) @safe;

/// The egress for the system-level stop: how a `busPause` leaves the body.
/// Production binds `(endpoint, id) => dynSend(endpoint, "busPause", id)`; a test binds a recorder.
/// There is no success value because the put has none: a participant that cannot receive is found the way every other death is found, by the `DownMsg` its monitor delivers.
alias PauseSink = void delegate(WeakAddress endpoint, ulong sweepId) @safe;

/// The egress for the release: how a `busResume` leaves the body.
/// Production binds `(endpoint) => dynSend(endpoint, "busResume")`. A test binds a recorder. Same no-success-value rule as `PauseSink`: a put has no failure signal, so a participant that cannot receive is found by the `DownMsg` its monitor delivers.
alias ResumeSink = void delegate(WeakAddress endpoint) @safe;

/// One computed hand-over: the endpoint it goes to, the batch, and the participant it names.
/// `id` travels with the call because a hand-over that fails must resolve against the record it was meant for, and the name is at hand where the call is computed.
struct DeliveryCall {
    WeakAddress endpoint;
    BusBatch batch;
    ParticipantId id;
}

/// One registered participant.
/// `endpoint` is empty until the participant attaches itself, which is the normal start order: the root is registered before the agent actor that will be its endpoint exists, and everything addressed to it meanwhile waits in `attachmentBuffer`.
struct ParticipantRecord {
    ParticipantId id;
    BusRole role;
    WeakAddress endpoint; /// empty until attached
    BusBatchItem[] attachmentBuffer; /// accepted before an endpoint existed
    TopicName[] subscriptions; /// the granted names, each listed once
    string label; /// cosmetic, never used for addressing
    bool stopping; /// set by the exit path: a stopping id receives nothing more
    ClientToken token;
}

/// One topic; `owner` is empty for a shared topic.
struct TopicRecord {
    TopicName name;
    BusTopicKind kind;
    ParticipantId owner;
    ParticipantId creator;
    ParticipantId[] subscribers; /// a set: an id appears at most once
}

/// What a creation answers: the stored kind and owner, which an idempotent repeat returns unchanged. `owner` is empty for a shared topic.
struct BusTopicCreated {
    BusTopicKind kind;
    ParticipantId owner;
}

/// What a sweep answers: how many participants were members when the sweep started - each of them waited for and told to stop through the pause sink - and which sweep they belong to.
/// A participant that joins mid-sweep (`register`/`attach`) is told to stop too but is not part of this count.
/// `addressed == 0` means the barrier was already down - the caller is alone, or every other participant has no endpoint, which counts as already stopped - and the sweep completed inside the call.
struct BusSweepResult {
    size_t addressed;
    ulong sweepId;
}

/// One unanswered request: deliberately no timestamp and no deadline. The request envelope is kept for attribution (`pendingFor`).
struct OutstandingRequest {
    ulong replyId; /// == the request envelope's id
    ParticipantId requester;
    ParticipantId responder;
    BusEnvelope request;
}

/// One open request as `pendingFor` reports it: the replyId that closes it, the whole original request envelope (so a participant that lost its history can see what it asked or owes), and which side of the request the queried participant is on.
struct PendingRequest {
    ulong replyId; /// == the request envelope's id
    BusEnvelope request;
    bool owedByMe; /// true: the participant owes the answer; false: it is waiting for one
}

/// The pause in flight, if any (the pause owns its transitions).
/// Two phases: the barrier (`inProgress`, waiting for owed acks) and the hold (`announced`, still in force), which outlives the barrier and ends when `resumeAll` or the pauser's exit lifts it.
/// `members` is who was told to stop. The pauser is its token serial, not its name.
struct SweepState {
    bool inProgress; /// the barrier is still waiting for acks
    bool announced; /// `system_paused` was published, so the hold is in force
    ulong sweepId;
    ulong callerSerial;
    ParticipantId[ParticipantId] awaitingAck; /// members that have not acked yet (barrier phase)
    ParticipantId[ParticipantId] members; /// everyone told to stop, until the hold is lifted
}

/// One pending timer: the id a fired timer carries back, the participant it will wake, and the note that travels with it.
/// The deadline is not kept here - it lives only in the actor's delayed queue, so the body never reads a clock.
private struct TimerRecord {
    ulong timerId;
    ParticipantId owner;
    string note;
}

/// The longest delay `wake` accepts, in seconds: one year. `seconds(n)` is `n * 10^7` in a `long`, so an unbounded delay overflows that multiplication (and `SysTime + Duration`) and silently wraps the deadline into the past.
/// A year is far beyond any wait a session can mean and keeps the arithmetic far from the limit.
private enum maxTimerSeconds = 365L * 24 * 60 * 60;

/// The one timer payload. `wake` measures it at the id the timer would get and `timerFired` delivers the same object, so the bytes refused at `wake` are the bytes the notice will carry.
private JSONValue timerData_(ulong timerId, string note) @safe {
    return JSONValue([
        "op": JSONValue("timer"),
        "timerId": JSONValue(timerId),
        "note": JSONValue(note)
    ]);
}

/// The bus body; every method runs on the owning actor's thread and every handler of `MessageBusActor` has exactly one call in here.
/// No lock and no thread affinity are recorded: the body is private to the one actor that constructs it, whose mailbox serialises every decision, so single-threaded access is a property of ownership.
final class MessageBus {
    private {
        MessageBusConfig conf_;
        DeliverySink sink_;
        WeakAddress self_; /// the owning actor's address
        ParticipantRecord[ParticipantId] registry_;
        ParticipantId[ulong] byToken_; /// token serial -> participant id
        TopicRecord[TopicName] topics_;
        OutstandingRequest[ulong] outstanding_;
        /// The policy of each requester's most recent request set. Read it with `in` (or `get`): a missing-key `wakePolicy_[id]` read throws `RangeError`, it does not produce a default.
        /// A requester with no entry (a seeded request) is the default `BusWake.all`.
        BusWake[ParticipantId] wakePolicy_;
        BusLog log_;
        PauseSink pauseSink_; /// the system-level stop's egress; null in a body-only test
        ResumeSink resumeSink_; /// the release's egress; null in a body-only test
        SweepState sweep_; /// the pause, from `pauseAll` to the release
        TimerRecord[ulong] timers_; /// pending timers by id, from `wake` until their message fires
        ulong nextTokenSerial_ = 1;
        ulong nextId_ = 1;
        ulong nextTimerId_ = 1;
        ulong nextSweepId_ = 0;
        /// The edge cache of `isWedged`: true iff the last evaluated state was wedged.
        /// Only `evaluateWedge_` writes it on a state change, plus `clear()`, which sets it false without an edge diagnostic because the log it would land in is dropped. `query()` recomputes the predicate and reads no cache.
        bool wedged_;
        /// The topic-name length cap: `toolLimits.maxTopicLength` in the configuration, which the shell passes through `setMaxTopicLength`.
        /// The initial value is the shipped limit, so a body-only test creates topics without configuring anything.
        size_t maxTopicLength_ = cast(size_t) ToolLimits.init.maxTopicLength;
        /// The cumulative telemetry. Counted in the handler that makes the decision it counts, so a counter never disagrees with the log.
        /// The bus's own notices count too - a fired timer and a `recipient_stopped` resolution are accepted notices to an id and raise `sends`. Never reset - `clear()` drops the session's state, not the process's history.
        BusCounters counters_;
    }

    this(MessageBusConfig conf, DeliverySink sink, PauseSink pauseSink = null,
            ResumeSink resumeSink = null) @safe {
        conf_ = conf;
        sink_ = sink;
        pauseSink_ = pauseSink;
        resumeSink_ = resumeSink;
    }

    /// The bus actor's own address: it receives the `DownMsg` of every registered endpoint and is the target of a scheduled timer.
    /// Params:
    ///   self = the body's own actor address, learned once. A second, different address would strand every monitor already issued, so a re-point trips an assertion. With no address (a body-only test) nothing is monitored and no timer can be scheduled.
    /// The address is learned before any registration that carries an endpoint, because such a registration is monitored once and `attach` cannot repair a monitor that was never issued.
    void setSelf(WeakAddress self) @safe nothrow {
        // Debug-only, since `-release` removes asserts; an empty address never monitored anything, so only a real one is refused.
        assert(self_.empty, "the bus body learns its actor address once");
        self_ = self;
    }

    /// The one cap that does not live in `MessageBusConfig`: a topic name's length is `toolLimits.maxTopicLength`, shared with the `rag` and `memory` topic names the model already knows.
    /// Params:
    ///   limit = the resolved value the shell passes in. The body's initial value is the shipped limit. The last word wins, and a wrong value is visible: every creation is refused `not_permitted`.
    void setMaxTopicLength(size_t limit) @safe nothrow {
        maxTopicLength_ = limit;
    }

    /// Register a participant and mint its client token. A refused registration (empty or duplicate id, unusable name, cap overflow) grants nothing and leaks no capability.
    /// Subscriptions name topics: an unseen name becomes a `shared` topic created here, which is what makes `rootSubscriptions: [agents]` meaningful at startup.
    /// A registration during a live pause joins it. A present endpoint is monitored here. The token is the record.
    BusResult!ClientToken register(ParticipantId id, BusRole role,
            WeakAddress endpoint, string[] subscriptions, string label) @safe {
        if (!id.length)
            return BusResult!ClientToken(BusRefusal(BusError.not_permitted,
                    "a participant id must not be empty"));
        if (id in registry_)
            return BusResult!ClientToken(BusRefusal(BusError.not_permitted,
                    "participant '" ~ id ~ "' already exists"));
        // One address is one participant: a death names an address, so two records sharing one would make the death ambiguous (see `addressHolder_`).
        if (auto holder = addressHolder_(endpoint))
            return BusResult!ClientToken(BusRefusal(BusError.not_permitted,
                    "the endpoint is already attached to '" ~ holder ~ "'"));

        // A grant is the second place a topic can be created, so it pays both name invariants and the cap. Everything is counted before the first write, so a refusal creates nothing.
        foreach (name; subscriptions)
            if (auto detail = nameRefusal_(name))
                return BusResult!ClientToken(BusRefusal(BusError.not_permitted, detail));
        TopicName[] fresh;
        foreach (name; subscriptions.filter!(name => !(name in topics_) && !fresh.canFind(name)))
            fresh ~= name;
        if (topics_.length + fresh.length > cast(size_t) conf_.maxTopics)
            return BusResult!ClientToken(BusRefusal(BusError.too_many_topics,
                    "the session holds " ~ topics_.length.to!string
                    ~ " topics, the limit is " ~ conf_.maxTopics.to!string));

        auto token = ClientToken(nextTokenSerial_++);
        byToken_[token.serial] = id;

        // A name repeated in one call is granted once: the record's list and the topic's subscriber list are both sets.
        TopicName[] granted;
        foreach (name; subscriptions.filter!(name => !granted.canFind(name))) {
            granted ~= name;
            auto topic = name in topics_;
            if (topic is null)
                topics_[name] = TopicRecord(name: name, kind: BusTopicKind.shared_,
                        owner: null, creator: id, subscribers: [id]);
            else if (!topic.subscribers.canFind(id)) // An id can come back after a deregistration and is then already
                // listed; appending it again would deliver every publish twice.
                topic.subscribers ~= id;
        }

        registry_[id] = ParticipantRecord(id: id, role: role, endpoint: endpoint, attachmentBuffer: null,
                subscriptions: granted, label: label, stopping: false, token: token);

        if (!endpoint.empty && !self_.empty)
            monitor(self_, endpoint);

        // The pause marker covers the race: a participant that appears while the session is paused is told to stop inside this handler, so there is no window in which it runs unobserved.
        // One that has no endpoint yet has nothing to stop. `attach` repeats this when it gets one.
        if (pauseLive_() && !endpoint.empty)
            sweepStop_(id);

        evaluateWedge_();
        return BusResult!ClientToken(token);
    }

    /// Idempotent, first call wins: an unregistered id is success, because the graceful path and the death path are one code path.
    /// Order: resolve the replyIds it is part of, remove the topics it owns, re-evaluate the shared topics it created, record the exit, publish `agent_exited`, drop the record and token together.
    /// It leaves every subscriber list first, so no delivery targets it. A leaving member's ack is dropped and its barrier may complete. A leaving pauser's hold is lifted.
    BusOutcome deregister(ParticipantId id, string reason) @safe {
        auto record = id in registry_;
        if (record is null)
            return BusOutcome(BusOk());
        auto serial = record.token.serial; // read before the record is dropped
        record.stopping = true;

        foreach (_, ref topic; topics_)
            dropOne(topic.subscribers, id);

        // Two audiences, one pass each: a requester learns its work will never arrive, a responder learns the answer it owes is no longer wanted.
        // Ordered by replyId (== the request's message id), so the deliveries are the same on every run.
        DeliveryCall[] calls;
        ulong[] orphaned;
        foreach (replyId, request; outstanding_)
            if (request.requester == id || request.responder == id)
                orphaned ~= replyId;
        orphaned.sort();
        foreach (replyId; orphaned) {
            auto request = replyId in outstanding_;
            assert(request !is null, "a collected replyId is still outstanding");
            const requesterGone = request.requester == id;
            const other = requesterGone ? request.responder : request.requester;
            const detail = requesterGone ? "the requester '" ~ id
                ~ "' is gone" : "'" ~ id ~ "' is stopped";
            calls ~= handOver_(other in registry_, stopItem_(other, *request, detail));
            outstanding_.remove(replyId);
        }
        issue_(calls);

        // An owned topic belongs to its owner, so it goes with him. A shared topic survives while anyone subscribes, and the last unsubscribe ends it.
        TopicName[] owned, created;
        foreach (name, topic; topics_) {
            if (topic.owner == id)
                owned ~= name;
            else if (topic.kind == BusTopicKind.shared_ && topic.creator == id)
                created ~= name;
        }
        owned.sort();
        created.sort();
        foreach (name; owned)
            removeTopic_(name);
        foreach (name; created)
            maybeRemoveShared_(name);
        // The rule has two triggers and this exit can be either: a name the id merely *held* becomes empty when it leaves, and with its creator already gone that is the second half of the rule.
        // Re-evaluating is a no-op for a topic that is already gone.
        foreach (name; record.subscriptions)
            maybeRemoveShared_(name);

        record.attachmentBuffer = null; // nothing can be delivered to a stopped id
        log_.appendDiagnostic(BusDiagnosticKind.agentExited, id ~ ": " ~ reason);
        publishEvent(agentsTopic, JSONValue([
            "op": JSONValue("agent_exited"),
            "agentId": JSONValue(id),
            "reason": JSONValue(reason)
        ]));
        registry_.remove(id);
        byToken_.remove(serial);
        wakePolicy_.remove(id); // the policy belongs to the capability that left, not to the name

        // A pause member that leaves has stopped for good, so it is neither waited for nor resumed. Without this a death mid-barrier would leave the sweep waiting for an id the registry can no longer name.
        // A pauser that leaves takes the hold with it, because the members told to stop still need the `system_resumed` (and `busResume`) that lets them run again. Both are keyed on the token serial, so an id that comes back later is a stranger.
        if (pauseLive_()) {
            if (serial == sweep_.callerSerial) {
                releasePause_();
            } else {
                sweep_.members.remove(id);
                if (sweep_.awaitingAck.remove(id))
                    if (sweep_.inProgress && sweep_.awaitingAck.length == 0)
                        completeSweep_();
            }
        }

        evaluateWedge_();
        return BusOutcome(BusOk());
    }

    /// The one endpoint call: write the endpoint, issue the monitor, join a live pause and flush the attachment buffer in id order.
    /// It takes the client token because an endpoint is the one thing a participant must not set for another, and an unknown token refuses `not_permitted`, never `unknown_recipient`.
    /// The flush is the delivery, so a buffered reply is stamped `wakeNow` here. A sink that answers false runs the exit path while attach still reports success.
    BusOutcome attach(ClientToken who, WeakAddress endpoint) @safe {
        auto id = who.serial in byToken_;
        if (id is null)
            return BusOutcome(noSuchCapability());
        auto record = *id in registry_;
        if (record is null) // The two tables are written together, so this is a guard against a future
            // edit rather than a state the current code can reach.
            return refuse("participant '" ~ *id ~ "' is no longer registered");
        if (endpoint.empty)
            return refuse("participant '" ~ *id ~ "' cannot attach an empty address");
        if (!record.endpoint.empty)
            return refuse("participant '" ~ *id ~ "' has already attached its endpoint");
        if (auto holder = addressHolder_(endpoint))
            return refuse("the endpoint is already attached to '" ~ holder ~ "'");

        record.endpoint = endpoint;
        if (!self_.empty)
            monitor(self_, endpoint);
        log_.appendDiagnostic(BusDiagnosticKind.endpointAttached, *id);

        // The second half of the pause race rule: an endpoint that appears while the session is paused is reached at once, so a participant that registered without one cannot start running behind the barrier.
        // The flush comes after this arm: the `busPause` must be egressed before the buffered batch, or the participant starts a run on that work and is only stopped by the next message.
        if (pauseLive_())
            sweepStop_(*id);

        // The whole buffer goes out as one batch in id order. A reply buffered while the endpoint did not exist carries no stamp yet - the delivery *is* the flush, so the wake decision is made here, against the outstanding set of this moment.
        if (record.attachmentBuffer.length > 0) {
            auto buffered = record.attachmentBuffer;
            record.attachmentBuffer = null;
            foreach (ref item; buffered)
                if (item.kind == BusKind.reply)
                    item.wakeNow = wakeOnReply_(*id);
            foreach (item; buffered)
                log_.markDelivered(item.id);
            // The multi-item batch's size, for the counter the two emission moments carry: only an `attach` flush produces one, because every other hand-over is a single item per endpoint.
            counters_.lastFlushItems = buffered.length;
            issue_([
                DeliveryCall(record.endpoint, BusBatch(buffered), record.id)
            ]);
        }

        evaluateWedge_();
        return BusOutcome(BusOk());
    }

    /// Idempotent creation with first-creator ownership.
    /// A new name costs one topic slot. An existing name returns the stored kind and owner and changes nothing, so racing to create the same topic is normal and ownership never moves.
    /// The name is data: the core rejects only an empty and an over-long one - the grammar belongs to the tool layer.
    BusResult!BusTopicCreated createTopic(ClientToken who, TopicName name, BusTopicKind kind) @safe {
        return recordOf(who).match!((ParticipantRecord* participant) {
            assert(participant !is null, "recordOf must only return a live record");
            return createTopic_(*participant, name, kind);
        }, (BusRefusal refusal) => BusResult!BusTopicCreated(refusal));
    }

    /// A notice to every subscriber except the publisher; returns the message id.
    /// Only the owner speaks on an owned topic. Anyone speaks on a shared one.
    /// The size and the session cap are checked before the id is allocated, so a refusal leaves the log, the id sequence and every buffer untouched.
    BusResult!ulong publish(ClientToken who, TopicName name, JSONValue data) @safe {
        return recordOf(who).match!((ParticipantRecord* participant) {
            assert(participant !is null, "recordOf must only return a live record");
            return publish_(*participant, name, data);
        }, (BusRefusal refusal) => BusResult!ulong(refusal));
    }

    /// A one-way notice to one participant; returns the message id.
    /// A notice carries no replyId, no outstanding entry and no wake policy, and still reaches a participant waiting for an answer: the deadlock rule is about requests.
    /// Every refusal (order: stopping sender, payload size, session cap, recipient, self-address) precedes the id, so a refused send consumes nothing. A participant cannot address itself. The timer is the exception.
    BusResult!ulong send(ClientToken who, ParticipantId to, JSONValue data) @safe {
        return recordOf(who).match!((ParticipantRecord* participant) {
            assert(participant !is null, "recordOf must only return a live record");
            return send_(*participant, to, data);
        }, (BusRefusal refusal) => BusResult!ulong(refusal));
    }

    /// A request to one participant. The returned id is the reply handle, and the requester's blackout begins inside this call.
    /// A request to a participant holding an unanswered request of its own would close a wait cycle, so it is refused `would_deadlock` - the holder is the target, never the sender - and a request to oneself is refused `not_permitted` (a cycle of length one).
    /// The wake policy is stored for the requester as the policy of its most recent request set.
    BusResult!ulong ask(ClientToken who, ParticipantId to, JSONValue data, BusWake wake) @safe {
        return recordOf(who).match!((ParticipantRecord* participant) {
            assert(participant !is null, "recordOf must only return a live record");
            return ask_(*participant, to, data, wake);
        }, (BusRefusal refusal) => BusResult!ulong(refusal));
    }

    /// Answer an open request: close its replyId and hand the requester a reply item carrying the whole original request envelope, so the answer is attributable without a second lookup.
    /// Only the responder may answer, and only while the request is open. Both refuse `not_permitted`.
    /// The outstanding entry is removed before the hand-over, so a wake decision sees the set the reply leaves behind.
    BusOutcome reply(ClientToken who, ulong requestId, JSONValue data) @safe {
        return recordOf(who).match!((ParticipantRecord* participant) {
            assert(participant !is null, "recordOf must only return a live record");
            return reply_(*participant, requestId, data);
        }, (BusRefusal refusal) => BusOutcome(refusal));
    }

    /// A request from an agent to itself: record a timer and ask the actor shell to schedule it. Returns the allocated timer id, which the fired notice repeats with the note.
    /// A non-positive or over-long delay and a token naming nobody refuse, and allocate no id.
    /// The note is measured at the id it would get and pays the caps every accepted envelope pays (`too_large`, `session_full`). The body reads no clock. With no actor address the timer is only recorded.
    BusResult!ulong wake(ClientToken who, long afterSeconds, string note) @safe {
        return recordOf(who).match!((ParticipantRecord* participant) {
            assert(participant !is null, "recordOf must only return a live record");
            if (afterSeconds <= 0)
                return BusResult!ulong(denied(BusError.not_permitted, "afterSeconds must be > 0"));
            if (afterSeconds > maxTimerSeconds)
                return BusResult!ulong(denied(BusError.not_permitted,
                    "afterSeconds must not exceed " ~ maxTimerSeconds.to!string));
            BusError capCode;
            if (auto capDetail = capRefusal_(dataBytes(timerData_(nextTimerId_, note)), capCode))
                return BusResult!ulong(denied(capCode, capDetail));
            const timerId = nextTimerId_++;
            timers_[timerId] = TimerRecord(timerId: timerId, owner: participant.id, note: note);
            log_.appendDiagnostic(BusDiagnosticKind.timerScheduled,
                timerId.to!string ~ " '" ~ note ~ "'");
            if (!self_.empty)
                dynSend(self_, "scheduleTimer", timerId, afterSeconds);
            return BusResult!ulong(timerId);
        }, (BusRefusal refusal) => BusResult!ulong(refusal));
    }

    /// The actor's entry point for a timer that came due. An unknown or already-fired id is ignored, and so is a timer whose owner left the registry or whose notice would break the session cap: the entry drops with one `deliveryDropped` diagnostic and no message id is consumed.
    /// A live owner gets an ordinary notice from itself. The timer belongs to the **id**, not to the capability that set it: a timer set before an exit fires for an id that came back since.
    void timerFired(ulong timerId) @safe {
        auto found = timerId in timers_;
        if (found is null)
            return;
        auto timer = *found;
        timers_.remove(timerId);
        auto owner = timer.owner in registry_;
        if (owner is null || owner.stopping) {
            log_.appendDiagnostic(BusDiagnosticKind.deliveryDropped,
                    timerId.to!string ~ " for '" ~ timer.owner ~ "'");
            return;
        }
        const data = timerData_(timerId, timer.note);
        BusError capCode;
        if (auto capDetail = capRefusal_(dataBytes(data), capCode)) {
            log_.appendDiagnostic(BusDiagnosticKind.deliveryDropped,
                    timerId.to!string ~ " for '" ~ timer.owner ~ "': " ~ capDetail);
            return;
        }
        const id = nextId_++;
        const from = BusFrom(timer.owner, owner.role);
        log_.append(BusLogEntry(id: id, kind: BusKind.notice, from: from, to: BusTarget(
                ParticipantTarget(timer.owner)), replyId: 0, dataBytes: dataBytes(data)));
        ++counters_.sends; // a fired timer is an accepted notice to an id, counted next to its log entry
        DeliveryCall[] calls;
        calls ~= handOver_(owner, BusBatchItem(id: id, kind: BusKind.notice,
                from: from, data: data, replyId: 0, request: BusEnvelope.init, wakeNow: false));
        issue_(calls);
    }

    /// Drop a capability - the one safe direction (subscriptions are granted, never claimed).
    /// Removing a subscription the participant does not hold is a no-op, and so is unsubscribing from a name that no longer exists: a client is never punished for a race it cannot see.
    BusOutcome unsubscribe(ClientToken who, TopicName name) @safe {
        return recordOf(who).match!((ParticipantRecord* participant) {
            assert(participant !is null, "recordOf must only return a live record");
            return unsubscribe_(*participant, name);
        }, (BusRefusal refusal) => BusOutcome(refusal));
    }

    /// Every live topic with its kind, owner and subscriber count. Sorted by name, so two calls on the same state list identically and the model-facing listing is stable (`msgbus_topics`).
    /// The array is the caller's: every row is a value and the names are immutable, so nothing a caller does to the result can reach the namespace.
    BusTopicInfo[] topics() const @safe {
        BusTopicInfo[] listed;
        listed.reserve(topics_.length);
        foreach (name, topic; topics_)
            listed ~= BusTopicInfo(name: name, kind: topic.kind, owner: topic.owner,
                    subscriberCount: topic.subscribers.length);
        listed.sort!((a, b) => a.name < b.name)();
        return listed;
    }

    /// A bus-generated lifecycle event (`agent_exited`, `system_paused`, `topic_removed`, ...): stamped `from = {"bus", observer}`, `kind = event`, recorded with a real message id and handed to every subscriber.
    /// The bus is not a participant, so the no-self-delivery rule never applies. Never refused: an event with nowhere to go - a removed topic or one with no subscribers - is recorded and discarded, because the bus cannot report a refusal to itself.
    void publishEvent(TopicName name, JSONValue data) @safe {
        auto item = eventItem_(name, data);
        auto topic = name in topics_;
        if (topic is null)
            return;
        DeliveryCall[] calls;
        foreach (subscriber; topic.subscribers)
            if (auto record = subscriber in registry_)
                calls ~= handOver_(record, item);
        issue_(calls);
    }

    /// The system-level stop: mark the pause, tell every other participant to stop, and return at once. `system_paused` follows when the last ack lands, keeping the caller's turn free.
    /// The hold outlives the barrier until `resumeAll` or the pauser's exit. Only a supervisor may halt, and the caller is exempt from its own pause.
    /// A participant with no endpoint has never run, so it counts as already stopped. The membership is fixed before the first `busPause` is egressed.
    BusResult!BusSweepResult pauseAll(ClientToken who) @safe {
        return recordOf(who).match!((ParticipantRecord* participant) {
            assert(participant !is null, "recordOf must only return a live record");
            return pauseAll_(*participant);
        }, (BusRefusal refusal) => BusResult!BusSweepResult(refusal));
    }

    /// Lift the hold: `system_resumed` is published once, every member is told to run again, and the pause state is cleared.
    /// `busResume` is all a participant gets: an agent starts a run from its own pending list if non-empty, so the bus never knows who has work waiting.
    /// Idempotent: a resume with no pause in force is success and appends nothing.
    BusOutcome resumeAll(ClientToken who) @safe {
        return recordOf(who).match!((ParticipantRecord* participant) {
            assert(participant !is null, "recordOf must only return a live record");
            return resumeAll_(*participant);
        }, (BusRefusal refusal) => BusOutcome(refusal));
    }

    /// "I have actually stopped." An ack for a sweep that is not in progress, for an earlier sweep or from a non-member does nothing: a late ack must not complete the current sweep and a foreign one must not shrink it.
    /// The ack path consults no pause state, so acking is never blocked by the pause it acknowledges, and it answers nothing because there is nothing a participant could do with the answer.
    void pauseAck(ClientToken who, ulong sweepId) @safe {
        auto id = who.serial in byToken_;
        if (id is null || !sweep_.inProgress || sweepId != sweep_.sweepId)
            return;
        sweep_.awaitingAck.remove(*id);
        if (sweep_.awaitingAck.length == 0)
            completeSweep_();
    }

    /// Reset the bus for a new session: the caller's own participant survives with an empty buffer, so a switch never invalidates the running agent's capability, and dropped participants are not deregistered - no `agent_exited`, because a switch is not a termination.
    /// Its subscriptions are re-granted as `shared` topics. Outstanding requests, wake policies, the pause, timers and logs go undelivered. `wedged_` clears with no edge. Counters and id serials keep running.
    BusOutcome clear(ClientToken caller) @safe {
        return recordOf(caller).match!((ParticipantRecord* participant) {
            assert(participant !is null, "recordOf must only return a live record");
            // Copy the survivor before the table is rebuilt: the pointer refers to the old registry entry.
            ParticipantRecord survivor = *participant;
            survivor.attachmentBuffer = null;

            foreach (record; registry_)
                if (record.id != survivor.id)
                    byToken_.remove(record.token.serial);
            registry_ = null;
            registry_[survivor.id] = survivor;

            // A grant is to a name, not to an existing topic: the survivor's subscriptions are re-granted as `shared` names, so `agents` exists again immediately.
            topics_ = null;
            foreach (name; survivor.subscriptions)
                topics_[name] = TopicRecord(name: name, kind: BusTopicKind.shared_,
                    owner: null, creator: survivor.id, subscribers: [
                        survivor.id
            ]);

            outstanding_ = null;
            wakePolicy_ = null;
            sweep_ = SweepState.init; // no sweep spans a switch
            timers_ = null;
            log_.clear(); // accepted, refusals, diagnostics
            wedged_ = false;
            log_.appendDiagnostic(BusDiagnosticKind.busCleared, survivor.id);
            return BusOutcome(BusOk());
        }, (BusRefusal refusal) => BusOutcome(refusal));
    }

    /// Requests `id` sent and has no answer for - the input the deadlock rule reads; derived from routed traffic, never reported.
    /// O(n) over the outstanding table; `ask` reads it once per request, which is cheap at session scale.
    size_t outstandingHeld(ParticipantId id) const @safe {
        return outstanding_.byValue.filter!(request => request.requester == id).count;
    }

    /// Requests `id` owes an answer for; independent of `outstandingHeld`, because a participant can hold one and owe another at the same time.
    size_t outstandingOwed(ParticipantId id) const @safe {
        return outstanding_.byValue.filter!(request => request.responder == id).count;
    }

    /// Every open request `id` is part of, from both sides: the ones it sent and awaits an answer for (`owedByMe == false`) and the ones it owes (`owedByMe == true`), each carrying the whole original request envelope, ordered by replyId so the report is stable.
    /// A replyId appears twice only for a self-request, which `ask` refuses. A query: it changes nothing, and an id that is no side of an open request (or is not registered) gets an empty array.
    PendingRequest[] pendingFor(ParticipantId id) const @safe {
        PendingRequest[] found;
        foreach (replyId, request; outstanding_) {
            if (request.requester == id)
                found ~= PendingRequest(replyId: replyId, request: request.request, owedByMe: false);
            if (request.responder == id)
                found ~= PendingRequest(replyId: replyId, request: request.request, owedByMe: true);
        }
        found.sort!((a, b) => a.replyId < b.replyId)();
        return found;
    }

    /// The "what am I waiting for" text: the open requests this participant is part of, rendered as one system block the caller re-injects after a context compression.
    /// Two blocks - requests it awaits answers for (naming the responder) and requests it owes (naming the requester) - in `pendingFor` order, payloads as JSON so no newline or quote breaks the line shape.
    /// Empty when nothing is open or the token resolves to nobody. A query that reads only.
    string describePending(ClientToken who) @safe {
        import std.array : empty, join;
        import std.json : toJSON;

        const pending = recordOf(who).match!((ParticipantRecord* participant) {
            assert(participant !is null, "recordOf must only return a live record");
            return pendingFor(participant.id);
        }, (BusRefusal) => (PendingRequest[]).init);

        string[] waiting;
        string[] owed;
        foreach (entry; pending) {
            const payload = toJSON(entry.request.data);
            if (entry.owedByMe)
                owed ~= "- request id=" ~ entry.replyId.to!string ~ " from "
                    ~ entry.request.from.id ~ " (" ~ toName(
                            entry.request.from.role) ~ "), received as: " ~ payload;
            else {
                // `ask` only files participant-targeted requests, so the topic arm is dead code kept for totality. An empty id renders, it never asserts.
                const responder = entry.request.to.match!((ParticipantTarget target) => target.id,
                        (TopicTarget) => ParticipantId.init);
                waiting ~= "- request id=" ~ entry.replyId.to!string ~ " from " ~ responder ~ " (" ~ roleOf_(
                        responder) ~ "): " ~ payload;
            }
        }
        if (waiting.empty && owed.empty)
            return "";

        string[] lines = ["[SYSTEM MESSAGE - NOT USER INPUT]"];
        if (!waiting.empty) {
            lines ~= "You are waiting for replies to " ~ waiting.length.to!string ~ (
                    waiting.length == 1 ? " request" : " requests") ~ ":";
            lines ~= waiting;
        }
        if (!owed.empty) {
            if (!waiting.empty)
                lines ~= ""; // one blank line between the two blocks
            lines ~= "You still owe answers to " ~ owed.length.to!string ~ (owed.length == 1
                    ? " request" : " requests") ~ ":";
            lines ~= owed;
        }
        return lines.join("\n");
    }

    /// The role the registry holds for `id`, for the pending summary's counterparty: the request envelope carries only the sender's role, so the responder's comes from the registry.
    /// Every live outstanding entry names a registered responder (`deregister` removes every entry touching a departing id), so the fallback never fires in practice. It keeps the renderer total without asserting.
    private string roleOf_(ParticipantId id) @safe {
        auto record = id in registry_;
        return record is null ? "unknown" : toName(record.role);
    }

    /// The counters as one value for the two emission moments. The refusal table is copied, so the caller's copy cannot alias the body's and grow with it.
    BusCounters counters() @safe {
        auto copy = counters_;
        copy.refusals = counters_.refusals.dup;
        return copy;
    }

    /// The whole session as one value: every participant with its derived state, the topic listing, the outstanding table, the sweep and the wedge flag, plus log counts and the next message id.
    /// A query: nothing is recorded. `wedged` is **recomputed** (`isWedged`) rather than read from the edge cache, so the report cannot lag the state.
    /// Every array is sorted, so two snapshots of the same state compare equal. `queueDepth` is the attachment buffer, the bus's only queue.
    BusSnapshot query() @safe {
        BusSnapshot snapshot;

        ParticipantId[] ids;
        foreach (id, _; registry_)
            ids ~= id;
        ids.sort();
        snapshot.participants.reserve(ids.length);
        foreach (id; ids) {
            const record = id in registry_;
            const paused = (id in sweep_.members) !is null;
            const held = outstandingHeld(id);
            const owed = outstandingOwed(id);
            snapshot.participants ~= BusParticipantInfo(id: id, role: record.role, state: participantState(
                    record.stopping, paused, !record.endpoint.empty, held, owed > 0), queueDepth: record
                    .attachmentBuffer.length, outstandingHeld: held, outstandingOwed: owed);
        }

        snapshot.topics = topics();

        ulong[] replyIds;
        foreach (replyId, _; outstanding_)
            replyIds ~= replyId;
        replyIds.sort();
        snapshot.outstanding.reserve(replyIds.length);
        foreach (replyId; replyIds) {
            const request = replyId in outstanding_;
            snapshot.outstanding ~= BusOutstandingInfo(replyId: replyId,
                    requester: request.requester, responder: request.responder);
        }

        snapshot.sweep = BusSweepInfo(inProgress: sweep_.inProgress, sweepId: sweep_.sweepId,
                awaitingAck: sweep_.awaitingAck.length);
        snapshot.wedged = isWedged(pauseLive_(), registry_, outstanding_.length);
        snapshot.acceptedCount = log_.length();
        snapshot.refusalCount = log_.refusals().length;
        snapshot.nextId = nextId_;
        snapshot.counters = counters();
        return snapshot;
    }

    /// The one path from a capability to an identity; a token that was never issued, or whose participant has left, refuses `not_permitted`.
    BusResult!ParticipantId participantOf(ClientToken who) const @safe {
        auto id = who.serial in byToken_;
        if (id is null)
            return BusResult!ParticipantId(noSuchCapability());
        return BusResult!ParticipantId(*id);
    }

    /// The address a pending tool call's answer goes to: the endpoint `attach` wrote - the agent actor is the participant's endpoint, and `toolResultDelivered` is its method.
    /// Success with an empty address means the participant has not attached yet. A token that names nobody refuses `not_permitted` (`noSuchCapability`).
    BusResult!WeakAddress endpointOf(ClientToken who) const @safe {
        return participantOf(who).match!((ParticipantId id) {
            auto record = id in registry_;
            if (record is null) // the two tables are written together: a guard, not a reachable state
                return BusResult!WeakAddress(BusRefusal(BusError.not_permitted,
                    "participant '" ~ id ~ "' is no longer registered"));
            return BusResult!WeakAddress(endpointCopy_(record.endpoint));
        }, (BusRefusal refusal) => BusResult!WeakAddress(refusal));
    }

    /// A copy of a `const(WeakAddress)`: the address holds a pointer, so D will not convert the const value to the mutable one a `BusResult` carries.
    /// The cast copies the pointer and never writes through it - a value copy, not a mutation.
    private static WeakAddress endpointCopy_(const WeakAddress endpoint) @trusted nothrow @nogc {
        return cast() endpoint;
    }

    /// The reverse lookup a `DownMsg.source` needs: which participant, if any, attached this address.
    /// An address nobody attached, a released one and the empty address all refuse `unknown_recipient`: a death naming nobody is not an error.
    /// The answer is unambiguous because one address is one participant - `register` and `attach` refuse an endpoint another live record already holds.
    BusResult!ParticipantId participantForAddress(WeakAddress source) const @safe nothrow {
        if (auto id = addressHolder_(source))
            return BusResult!ParticipantId(id);
        return BusResult!ParticipantId(BusRefusal(BusError.unknown_recipient,
                "the address names no participant the bus holds"));
    }

    /// The live id whose endpoint is `endpoint`, or null. The one place the address comparison is written: identity is the address itself, compared by `toHash` - pointer identity, since `WeakAddress` has no `==` - never by value.
    /// The `empty` test is on the **record** and is the only one: an empty endpoint hashes like an empty source and neither names a participant, so one rule covers an unattached record, no address at all and the empty endpoint of a registration.
    private ParticipantId addressHolder_(WeakAddress endpoint) const @safe nothrow {
        const target = endpoint.toHash;
        foreach (id, record; registry_)
            if (!record.endpoint.empty && record.endpoint.toHash == target)
                return id;
        return null;
    }

    /// A deep `snapshot()`: the copy owns every array, so a caller may answer any query - the delivery questions included - after the call returns.
    /// Not `const`: a const view would see `log_` as `const(BusLog)`, and `snapshot()` cannot make a mutable copy of that without the const-to-mutable bridge the log deliberately does not have.
    BusLog log() @safe {
        return log_.snapshot();
    }

    /// The one wording for a capability that names nobody.
    private static BusRefusal noSuchCapability() @safe pure nothrow {
        return BusRefusal(BusError.not_permitted,
                "the client token was never issued or its participant has left");
    }

    /// A refusal with the one code the registry half uses: "this capability does not let you do that".
    private static BusOutcome refuse(string detail) @safe pure nothrow {
        return BusOutcome(BusRefusal(BusError.not_permitted, detail));
    }

    /// The capability -> record path every token-taking half shares: a token that was never issued, or that names a participant whose record is gone, refuses `not_permitted` - never `unknown_recipient`, so a token cannot probe the registry for ids.
    private BusResult!(ParticipantRecord*) recordOf(ClientToken who) @safe {
        auto id = who.serial in byToken_;
        if (id is null)
            return BusResult!(ParticipantRecord*)(noSuchCapability());
        auto record = *id in registry_;
        if (record is null) // The two tables are written together, so this is a guard against a future
            // edit rather than a state the current code can reach.
            return BusResult!(ParticipantRecord*)(denied(BusError.not_permitted,
                    "participant '" ~ *id ~ "' is no longer registered"));
        return BusResult!(ParticipantRecord*)(record);
    }

    /// The topic half of `createTopic`, with the capability already resolved.
    /// A creation refusal has no envelope kind, so it is answered but not entered in the refusal log (`BusRefusalEntry.kind` is a `BusKind`). `publish` refusals are, because a notice is exactly what was attempted.
    private BusResult!BusTopicCreated createTopic_(const ref ParticipantRecord participant,
            TopicName name, BusTopicKind kind) @safe {
        if (auto detail = nameRefusal_(name))
            return BusResult!BusTopicCreated(denied(BusError.not_permitted, detail));

        if (auto existing = name in topics_) // Idempotent: the stored kind and owner win, and no slot is spent.
            return BusResult!BusTopicCreated(BusTopicCreated(existing.kind, existing.owner));

        // The cap is enforced where the namespace grows, which is here.
        if (topics_.length >= cast(size_t) conf_.maxTopics)
            return BusResult!BusTopicCreated(denied(BusError.too_many_topics,
                    "the session holds " ~ topics_.length.to!string
                    ~ " topics, the limit is " ~ conf_.maxTopics.to!string));

        // An owned topic belongs to its creator; a shared one has no owner at all.
        auto owner = kind == BusTopicKind.owned ? participant.id : "";
        topics_[name] = TopicRecord(name: name, kind: kind, owner: owner,
                creator: participant.id, subscribers: null);
        log_.appendDiagnostic(BusDiagnosticKind.topicCreated, name);
        return BusResult!BusTopicCreated(BusTopicCreated(kind, owner));
    }

    /// The topic half of `publish`, with the capability already resolved.
    private BusResult!ulong publish_(const ref ParticipantRecord participant,
            TopicName name, JSONValue data) @safe {
        // Measured before the checks so every refusal entry can carry the size. The measurement has no side effect, and the order in which the refusals are decided is unchanged.
        const bytes = dataBytes(data);

        auto topic = name in topics_;
        if (topic is null)
            return refusePublish_(participant, name, BusError.unknown_topic,
                    "no topic named '" ~ name ~ "'", bytes);
        if (topic.kind == BusTopicKind.owned && topic.owner != participant.id)
            return refusePublish_(participant, name, BusError.not_permitted,
                    "'" ~ name ~ "' is owned by '" ~ topic.owner ~ "'", bytes);
        BusError capCode;
        if (auto capDetail = capRefusal_(bytes, capCode))
            return refusePublish_(participant, name, capCode, capDetail, bytes);

        const id = nextId_++;
        const from = BusFrom(participant.id, participant.role);
        log_.append(BusLogEntry(id: id, kind: BusKind.notice, from: from, to: BusTarget(
                TopicTarget(name)), replyId: 0, dataBytes: bytes));
        ++counters_.publishes; // counted where it is accepted, next to its log entry

        // No self-delivery: a publisher that subscribes to its own topic would otherwise wake itself forever. Every other subscriber receives the same item.
        DeliveryCall[] calls;
        foreach (subscriber; topic.subscribers.filter!(subscriber => subscriber != participant.id))
            calls ~= handOver_(subscriber in registry_, BusBatchItem(id: id, kind: BusKind.notice, from: from,
                    data: data, replyId: 0, request: BusEnvelope.init, wakeNow: false));
        issue_(calls);
        return BusResult!ulong(id);
    }

    /// Records a refused publish and returns it as the caller's value: a bus that only logs success cannot explain a stuck system, and a refused publish knows its sender, topic, kind and size.
    /// Only an operation with an envelope kind is recorded here - a creation, a registry operation or an unsubscribe has no kind to record, and a token that resolves to nobody has no sender.
    private BusResult!ulong refusePublish_(const ref ParticipantRecord participant,
            TopicName name, BusError code, string detail, int bytes) @safe {
        log_.appendRefusal(BusRefusalEntry(seq: 0, kind: BusKind.notice, from: participant.id,
                to: BusTarget(TopicTarget(name)), code: code, dataBytes: bytes));
        ++counters_.refusals[code]; // by code, so the counter mirrors the refusal log
        return BusResult!ulong(BusRefusal(code, detail));
    }

    /// Files one outstanding request. `@trusted`, not `@safe`: `OutstandingRequest` carries a `BusEnvelope`, whose generated assignment is `@system` because of the `SumType` and `JSONValue` inside it - the same reason the test helper that seeds this table is `@trusted`.
    /// The copy is a plain value copy of an immutable-after-accept payload. Nothing here writes through an unchecked pointer.
    private void recordOutstanding_(ulong replyId, OutstandingRequest request) @trusted {
        outstanding_[replyId] = request;
    }

    /// One admitted send: the measured payload size and the recipient's record.
    private struct Admission {
        int bytes;
        ParticipantRecord* recipient;
    }

    /// The refusal detail of the two caps every accepted envelope pays - payload size first, then the session total - or null when both pass. `code` names the cap that refused.
    /// One wording for all three participant send paths and for `publish`.
    private string capRefusal_(int bytes, out BusError code) @safe {
        if (bytes > conf_.maxDataBytes) {
            code = BusError.too_large;
            return "data is " ~ bytes.to!string ~ " bytes, the limit is "
                ~ conf_.maxDataBytes.to!string;
        }
        if (conf_.maxMessagesPerSession > 0
                && log_.length() >= cast(size_t) conf_.maxMessagesPerSession) {
            code = BusError.session_full;
            return "the session cap of "
                ~ conf_.maxMessagesPerSession.to!string ~ " messages is reached";
        }
        return null;
    }

    /// The admission funnel `send` and `ask` share, in one fixed order: a stopping sender, the payload size, the session cap, the recipient's existence and liveness, then the self-address rule.
    /// `kind` is the envelope kind the attempted operation would carry, so a refusal is recorded with it, and one copy of the checks means no send path can miss a rule.
    /// The self-address rule closes what the deadlock rule cannot. A self-notice is what the timer is for.
    private BusResult!Admission admit_(const ref ParticipantRecord participant,
            BusKind kind, ParticipantId to, JSONValue data) @safe {
        const int bytes = dataBytes(data);
        if (participant.stopping)
            return BusResult!Admission(refuseSend_(participant.id, kind, to,
                    BusError.not_permitted, "you are stopping", bytes));
        BusError capCode;
        if (auto capDetail = capRefusal_(bytes, capCode))
            return BusResult!Admission(refuseSend_(participant.id, kind, to,
                    capCode, capDetail, bytes));

        auto recipient = to in registry_;
        if (recipient is null)
            return BusResult!Admission(refuseSend_(participant.id, kind, to,
                    BusError.unknown_recipient, "no participant with id '" ~ to ~ "'", bytes));
        if (recipient.stopping)
            return BusResult!Admission(refuseSend_(participant.id, kind, to,
                    BusError.recipient_stopped, "'" ~ to ~ "' is stopping", bytes));
        if (to == participant.id)
            return BusResult!Admission(refuseSend_(participant.id, kind, to,
                    BusError.not_permitted, kind == BusKind.request
                    ? "a participant cannot ask itself" : "a participant cannot send to itself",
                    bytes));
        return BusResult!Admission(Admission(bytes, recipient));
    }

    /// The notice half of `send`, with the sender's capability already resolved: the shared admission funnel, then the id, the log entry and the hand-over.
    private BusResult!ulong send_(const ref ParticipantRecord participant,
            ParticipantId to, JSONValue data) @safe {
        return admit_(participant, BusKind.notice, to, data).match!((Admission admitted) {
            const id = nextId_++;
            const from = BusFrom(participant.id, participant.role);
            log_.append(BusLogEntry(id: id, kind: BusKind.notice, from: from,
                to: BusTarget(ParticipantTarget(to)), replyId: 0, dataBytes: admitted.bytes));
            ++counters_.sends; // counted where it is accepted, next to its log entry
            DeliveryCall[] calls;
            calls ~= handOver_(admitted.recipient, BusBatchItem(id: id, kind: BusKind.notice, from: from,
                data: data, replyId: 0, request: BusEnvelope.init, wakeNow: false));
            issue_(calls);
            return BusResult!ulong(id);
        }, (BusRefusal refusal) => BusResult!ulong(refusal));
    }

    /// The request half of `ask`, with the requester's capability already resolved: the shared admission funnel, the deadlock rule, then the outstanding entry and the hand-over.
    /// The deadlock rule is the one check that reads routed traffic: a request to a participant holding an unanswered request of its own is refused `would_deadlock`.
    /// The accepted request becomes an outstanding entry before the hand-over, and the wake policy is stored for the requester.
    private BusResult!ulong ask_(const ref ParticipantRecord participant,
            ParticipantId to, JSONValue data, BusWake wake) @safe {
        return admit_(participant, BusKind.request, to, data).match!((Admission admitted) {
            if (outstandingHeld(admitted.recipient.id) > 0)
                return BusResult!ulong(refuseSend_(participant.id, BusKind.request, to, BusError.would_deadlock,
                    "'" ~ to ~ "' is waiting for a reply and cannot be asked", admitted.bytes));

            const id = nextId_++;
            const from = BusFrom(participant.id, participant.role);
            const target = BusTarget(ParticipantTarget(to));
            auto request = BusEnvelope(id: id, kind: BusKind.request, from: from,
                to: target, replyId: 0, data: data);
            log_.append(BusLogEntry(id: id, kind: BusKind.request, from: from,
                to: target, replyId: 0, dataBytes: admitted.bytes));
            ++counters_.asks; // counted where it is accepted, next to its log entry
            recordOutstanding_(id, OutstandingRequest(replyId: id, requester: participant.id,
                responder: admitted.recipient.id, request: request));
            wakePolicy_[participant.id] = wake;
            DeliveryCall[] calls;
            calls ~= handOver_(admitted.recipient, BusBatchItem(id: id, kind: BusKind.request, from: from,
                data: data, replyId: 0, request: BusEnvelope.init, wakeNow: false));
            issue_(calls);
            evaluateWedge_();
            return BusResult!ulong(id);
        }, (BusRefusal refusal) => BusResult!ulong(refusal));
    }

    /// The reply half of `reply`, with the responder's capability already resolved. The request must be open and addressed to the caller. A closed or foreign replyId is `not_permitted` and leaves every open request as it was.
    /// The outstanding entry is removed before the hand-over, so the reply's wake decision sees the set it leaves behind, and the item keeps the whole original request envelope.
    private BusOutcome reply_(const ref ParticipantRecord participant,
            ulong requestId, JSONValue data) @safe {
        const int bytes = dataBytes(data);
        auto open = requestId in outstanding_;
        if (open is null)
            return refuseReply_(participant.id, ParticipantTarget(""), BusError.not_permitted,
                    "no open request with id " ~ requestId.to!string ~ " for you", bytes);
        if (open.responder != participant.id)
            return refuseReply_(participant.id, ParticipantTarget(open.requester), BusError.not_permitted,
                    "request " ~ requestId.to!string ~ " is addressed to '" ~ open.responder ~ "'",
                    bytes);
        BusError capCode;
        if (auto capDetail = capRefusal_(bytes, capCode))
            return refuseReply_(participant.id,
                    ParticipantTarget(open.requester), capCode, capDetail, bytes);

        const id = nextId_++;
        const from = BusFrom(participant.id, participant.role);
        const requester = open.requester;
        const request = open.request; // the entry is about to go; the item keeps the whole envelope
        log_.append(BusLogEntry(id: id, kind: BusKind.reply, from: from, to: BusTarget(
                ParticipantTarget(requester)), replyId: requestId, dataBytes: bytes));
        ++counters_.replies; // counted where it is accepted, next to its log entry
        outstanding_.remove(requestId);
        DeliveryCall[] calls;
        calls ~= handOver_(requester in registry_, BusBatchItem(id: id, kind: BusKind.reply, from: from,
                data: data, replyId: requestId, request: request, wakeNow: false));
        issue_(calls);
        evaluateWedge_();
        return BusOutcome(BusOk());
    }

    /// One refusal from a participant-addressed send path: recorded with its code, sender, target as attempted and offered size, then handed back for the caller to wrap in its own result.
    /// The envelope kind is the one the attempted operation would have carried.
    private BusRefusal refuseSend_(ParticipantId from, BusKind kind,
            ParticipantId to, BusError code, string detail, int bytes) @safe {
        log_.appendRefusal(BusRefusalEntry(seq: 0, kind: kind, from: from, to: BusTarget(
                ParticipantTarget(to)), code: code, dataBytes: bytes));
        ++counters_.refusals[code]; // by code, so the counter mirrors the refusal log
        return BusRefusal(code, detail);
    }

    /// The `BusOutcome` twin of `refuseSend_`, for `reply`: the target is the requester the open request names, or the empty id when no open request names one.
    private BusOutcome refuseReply_(ParticipantId from, ParticipantTarget to,
            BusError code, string detail, int bytes) @safe {
        log_.appendRefusal(BusRefusalEntry(seq: 0, kind: BusKind.reply, from: from,
                to: BusTarget(to), code: code, dataBytes: bytes));
        ++counters_.refusals[code]; // by code, so the counter mirrors the refusal log
        return BusOutcome(BusRefusal(code, detail));
    }

    /// The topic half of `unsubscribe`, with the capability already resolved. The capability is dropped from both sets - the record's list and the topic's subscriber list - and then the shared-topic removal rule is re-evaluated.
    /// That re-evaluation is unconditional: the last unsubscribe and the creator's exit are the two events the rule is defined on, and an unsubscribe that drops nothing can still be the second one.
    private BusOutcome unsubscribe_(ref ParticipantRecord participant, TopicName name) @safe {
        auto topic = name in topics_;
        if (topic is null)
            return BusOutcome(BusOk());
        dropOne(participant.subscriptions, name);
        dropOne(topic.subscribers, participant.id);
        maybeRemoveShared_(name);
        return BusOutcome(BusOk());
    }

    /// True while a pause is in force: the barrier is still waiting for acks, or the hold has been announced (`system_paused` published) and not yet lifted.
    private bool pauseLive_() const @safe {
        return sweep_.inProgress || sweep_.announced;
    }

    /// Evaluate the wedge predicate and append the one diagnostic a transition deserves.
    /// Edge-triggered: the caller is the end of every handler that can move the predicate - never a timer - and only a change of the answer appends a record (`wedgeEntered` on the false -> true edge, `wedgeCleared` on the reverse), so a `query()` cannot make the log and the snapshot disagree.
    /// The detail is the outstanding count the verdict was reached with.
    private void evaluateWedge_() @safe {
        const now = isWedged(pauseLive_(), registry_, outstanding_.length);
        if (now == wedged_)
            return;
        wedged_ = now;
        log_.appendDiagnostic(now ? BusDiagnosticKind.wedgeEntered
                : BusDiagnosticKind.wedgeCleared, outstanding_.length.to!string);
    }

    /// The pause half of `pauseAll`, with the capability already resolved: gate, membership, marker, then egress - in that order, so the state a `busPause` is sent under is already whole.
    /// Membership is every other live participant that has an endpoint, sorted so the egress order is stable.
    /// A body with no pause sink may only take an empty membership - it would report members it never told to stop - so the assert keeps that composition error at the call site.
    private BusResult!BusSweepResult pauseAll_(const ref ParticipantRecord caller) @safe {
        if (!canControl_(caller.role))
            return BusResult!BusSweepResult(denied(BusError.not_permitted,
                    "only a supervisor may pause the session"));
        if (pauseLive_()) // Already paused: no second pause, no second event, nothing addressed.
            return BusResult!BusSweepResult(BusSweepResult(0, sweep_.sweepId));

        ParticipantId[] members;
        foreach (id, record; registry_)
            if (id != caller.id && !record.endpoint.empty)
                members ~= id;
        members.sort();
        assert(pauseSink_ !is null || members.length == 0,
                "a body with attached participants must be given a pause sink");

        sweep_ = SweepState(inProgress: true, sweepId: ++nextSweepId_,
                callerSerial: caller.token.serial);
        const sweepId = sweep_.sweepId;
        log_.appendDiagnostic(BusDiagnosticKind.sweepStarted, sweepId.to!string);
        foreach (id; members) {
            sweep_.members[id] = id;
            sweep_.awaitingAck[id] = id;
        }
        if (sweep_.awaitingAck.length == 0)
            completeSweep_(); // nobody to wait for: the barrier is already down
        // Egress last, so the membership a `busPause` is sent under is already whole and a pause with no members has nothing to send.
        foreach (id; members)
            egressPause_(id, sweepId);
        evaluateWedge_();
        return BusResult!BusSweepResult(BusSweepResult(members.length, sweepId));
    }

    /// The release half of `resumeAll`, with the capability already resolved.
    private BusOutcome resumeAll_(const ref ParticipantRecord caller) @safe {
        if (!canControl_(caller.role))
            return refuse("only a supervisor may resume the session");
        if (!pauseLive_()) // Nothing to lift, so no event: none was promised.
            return BusOutcome(BusOk());
        releasePause_();
        return BusOutcome(BusOk());
    }

    /// Lift the pause: tell the session, give every member its trigger back, and clear the state.
    /// The state is cleared before the event is published, so the event's delivery runs against a session that is not held.
    /// `system_resumed` says the session may run. `busResume` gives a stopped participant its trigger, since the bus never knows whether work is waiting. Both endings come here - `resumeAll` and the pauser's exit - publishing one event, no diagnostic.
    private void releasePause_() @safe {
        const sweepId = sweep_.sweepId;
        auto members = sweep_.members.keys;
        members.sort();
        sweep_ = SweepState(sweepId: sweepId);
        publishEvent(agentsTopic, JSONValue([
            "op": JSONValue("system_resumed"),
            "sweepId": JSONValue(sweepId)
        ]));
        foreach (id; members)
            egressResume_(id);
        evaluateWedge_();
    }

    /// The last ack: record the barrier and announce the hold. The barrier ends here. The pause does not.
    /// `inProgress` is cleared and `announced` is set before the event is published, so the `system_paused` delivery runs under a session that is paused, not one still sweeping, and every later handler sees the hold.
    /// `members` survives. The release still has to reach them.
    private void completeSweep_() @safe {
        const sweepId = sweep_.sweepId;
        log_.appendDiagnostic(BusDiagnosticKind.sweepCompleted, sweepId.to!string);
        sweep_.inProgress = false;
        sweep_.announced = true;
        publishEvent(agentsTopic, JSONValue([
            "op": JSONValue("system_paused"),
            "sweepId": JSONValue(sweepId)
        ]));
        evaluateWedge_();
    }

    /// One participant joins the live pause: told to stop, and waited for while the barrier is open.
    /// This is the arm of `register` and of `attach` in both phases, so a participant that becomes reachable while the session is paused cannot run unobserved.
    /// The exemption is the pauser's **capability**, not its name: an id registered again is a different participant, and the pauser itself is exempt, or the system it stopped could never be resumed.
    private void sweepStop_(ParticipantId id) @safe {
        assert(pauseLive_(), "sweepStop_ is the arm of a live pause");
        assert(pauseSink_ !is null, "a pause with a member must be given a pause sink");
        if (auto record = id in registry_)
            if (record.token.serial == sweep_.callerSerial)
                return;
        sweep_.members[id] = id;
        if (sweep_.inProgress)
            sweep_.awaitingAck[id] = id;
        egressPause_(id, sweep_.sweepId);
    }

    /// The stop's egress: one `busPause` to one member's endpoint. Nothing happens for a member with no endpoint - it never ran, so it is already stopped - or when no sink is bound.
    /// Nothing can be reported either: a put has no failure signal, so a dead participant is found by its `DownMsg`. The id is a parameter, not read from the state, so the call cannot name a later pause.
    private void egressPause_(ParticipantId id, ulong sweepId) @safe {
        if (pauseSink_ is null)
            return;
        if (auto record = id in registry_)
            if (!record.endpoint.empty)
                pauseSink_(record.endpoint, sweepId);
    }

    /// The release's egress: one `busResume` to one member's endpoint.
    /// A body with no resume sink is a test composition: the hold is lifted and nobody is told. A member that left is not in `members` any more, so it is never resumed.
    private void egressResume_(ParticipantId id) @safe {
        if (resumeSink_ is null)
            return;
        if (auto record = id in registry_)
            if (!record.endpoint.empty)
                resumeSink_(record.endpoint);
    }

    /// The wake decision for one reply: an `any` policy wakes on every reply, an `all` policy - the default, and the reading for a requester with no stored entry - only on the reply that leaves no outstanding request.
    /// Read with `in`, never `[]`: a missing key throws `RangeError` instead of producing a default.
    private bool wakeOnReply_(ParticipantId requester) @safe {
        const wake = (requester in wakePolicy_) ? wakePolicy_[requester] : BusWake.all;
        return wake == BusWake.any || outstandingHeld(requester) == 0;
    }

    /// The one delivery decision: hand the item to the participant's endpoint, or buffer it for a participant registered without one yet.
    /// The buffer is the bus's only queue, in arrival order (which is id order). `endpoint.empty` is the whole test for "not attached yet". `stopping` is the other half, so a departing participant receives nothing it would leave undelivered.
    /// A reply's `wakeNow` is stamped here - or at flush time (`attach`), which is its delivery.
    private DeliveryCall[] handOver_(ParticipantRecord* participant, BusBatchItem item) @safe {
        if (participant is null) // an id that outlived its record: nothing can be delivered
            return null;
        if (participant.stopping) // on its way out: its own exit resolves what it was part of
            return null;
        if (participant.endpoint.empty) {
            participant.attachmentBuffer ~= item;
            if (participant.attachmentBuffer.length > counters_.maxAttachmentDepth)
                counters_.maxAttachmentDepth = participant.attachmentBuffer.length;
            return null;
        }
        if (item.kind == BusKind.reply)
            item.wakeNow = wakeOnReply_(participant.id);
        log_.markDelivered(item.id);
        return [
            DeliveryCall(participant.endpoint, BusBatch([item]), participant.id)
        ];
    }

    /// Issues the hand-overs one accepted envelope produced, in the order they were computed. One sink call per hand-over, on the bus actor's thread: there is no lock and no second thread.
    /// A sink that answers `false` means the endpoint address was released - the one death the sink sees itself - and it runs the same deregistration a `DownMsg` runs. That exit can run from inside this loop, so the id is looked up again before every call.
    private void issue_(DeliveryCall[] calls) @safe {
        foreach (call; calls) {
            if (call.id !in registry_)
                continue;
            if (sink_ is null)
                continue;
            // Counted when the sink is actually invoked with a non-empty batch, never when the delivery is only planned: the two lines sit behind the same guard the sink call sits behind, so the counter cannot disagree with what the sink saw.
            // A `false` answer still counts - the sink saw the batch.
            if (call.batch.items.length > 0) {
                ++counters_.deliveries;
                counters_.deliveredItems += call.batch.items.length;
            }
            if (!sink_(call.endpoint, call.batch))
                dispatchSinkFailure(call.id);
        }
    }

    /// A `false` from the delivery sink: the endpoint address was released, so the participant is gone. Same path as a `DownMsg`. `deregister` is idempotent, so a death that arrives through both paths changes nothing the second time.
    private void dispatchSinkFailure(ParticipantId id) @safe {
        deregister(id, "actor_down: endpoint released");
    }

    /// One `recipient_stopped` notice for a request whose other side is leaving, together with its log entry.
    /// A stale replyId must be recognisable, so it travels twice - as the item's `replyId` and in the data - and the whole request envelope rides along, so the receiving side can attribute the failure without asking the parent.
    /// `from` is the bus, and the recipient is the participant that is *not* leaving. The size is recorded but not capped: the bus cannot refuse itself.
    private BusBatchItem stopItem_(ParticipantId to,
            ref const OutstandingRequest request, string reason) @safe {
        const id = nextId_++;
        const from = busFrom_();
        const data = JSONValue([
            "op": JSONValue(toName(BusError.recipient_stopped)),
            "replyId": JSONValue(request.replyId),
            "reason": JSONValue(reason)
        ]);
        log_.append(BusLogEntry(id: id, kind: BusKind.notice, from: from, to: BusTarget(
                ParticipantTarget(to)), replyId: request.replyId, dataBytes: dataBytes(data)));
        ++counters_.sends; // a recipient_stopped resolution is an accepted notice to an id, counted next to its log entry
        return BusBatchItem(id: id, kind: BusKind.notice, from: from, data: data,
                replyId: request.replyId, request: request.request, wakeNow: false);
    }

    /// One event item together with its log entry: allocate the id, record it (the id is the log position, so an id is never consumed without an entry), then build the item.
    private BusBatchItem eventItem_(TopicName name, JSONValue data) @safe {
        const id = nextId_++;
        const from = busFrom_();
        log_.append(BusLogEntry(id: id, kind: BusKind.event, from: from, to: BusTarget(
                TopicTarget(name)), replyId: 0, dataBytes: dataBytes(data)));
        ++counters_.events; // a bus-generated event, counted next to its log entry
        return BusBatchItem(id: id, kind: BusKind.event, from: from, data: data,
                replyId: 0, request: BusEnvelope.init, wakeNow: false);
    }

    /// The shared-topic half of the removal rule: gone only when nobody subscribes **and** the creator has left the registry - one rule, two events (the last unsubscribe, the creator's exit).
    /// A creator on its way out counts as gone: the exit path sets `stopping` and re-evaluates this rule before it drops the record, so the topic does not outlive its creator by one handler.
    private void maybeRemoveShared_(TopicName name) @safe {
        auto topic = name in topics_;
        if (topic is null || topic.kind != BusTopicKind.shared_)
            return;
        if (topic.subscribers.length > 0)
            return;
        if (auto creator = topic.creator in registry_)
            if (!creator.stopping)
                return;
        removeTopic_(name);
    }

    /// Removes a topic for good: whoever still subscribes is told why the channel went quiet, the removal is recorded, and the name is dropped - so a publisher is refused `unknown_topic` from then on.
    private void removeTopic_(TopicName name) @safe {
        auto topic = name in topics_;
        if (topic is null)
            return;
        auto item = eventItem_(name, JSONValue([
            "op": JSONValue("topic_removed"),
            "topic": JSONValue(name)
        ]));
        // A subscriber id that outlived its record resolves to no record, and `handOver_` delivers nothing for it - one rule, so no second "is it still there?" test here.
        DeliveryCall[] calls;
        foreach (subscriber; topic.subscribers)
            calls ~= handOver_(subscriber in registry_, item);
        issue_(calls);
        log_.appendDiagnostic(BusDiagnosticKind.topicRemoved, name);
        topics_.remove(name);
    }

    /// Drops `value` from `values` when present: a record's subscription list and a topic's subscriber list are both sets, so one occurrence is the whole entry.
    private static void dropOne(T)(ref T[] values, T value) @safe {
        foreach (i, candidate; values)
            if (candidate == value) {
                values = values[0 .. i] ~ values[i + 1 .. $];
                return;
            }
    }

    /// One refusal value carrying the detail the caller wrote, so every code is spelled once.
    private static BusRefusal denied(BusError code, string detail) @safe pure nothrow {
        return BusRefusal(code, detail);
    }

    /// The two name invariants the core owns. The grammar belongs to the tool layer that also holds the participant's context.
    /// Null when the name is usable, so both creation points - the subscription grant and `createTopic` - pay the same rule.
    private string nameRefusal_(TopicName name) const @safe {
        if (!name.length)
            return "topic name must not be empty";
        if (name.length > maxTopicLength_)
            return "topic '" ~ name ~ "' is too long";
        return null;
    }
}

/// The derived-state table, as a pure function so it is testable without a bus. Nothing is reported by a participant: every input comes from traffic the core routed or from the registry.
/// Precedence is fixed: stopping -> "stopped", paused -> "paused", !attached -> "starting", busy -> "busy" (an incoming request is unanswered), outstandingHeld > 0 -> "waiting", else -> "idle".
/// `waiting` and `busy` can both hold. Only this order decides, and the deadlock rule reads the count.
string participantState(bool stopping, bool paused, bool attached, size_t outstandingHeld, bool busy) @safe pure nothrow {
    if (stopping)
        return "stopped";
    if (paused)
        return "paused";
    if (!attached)
        return "starting";
    if (busy)
        return "busy";
    if (outstandingHeld > 0)
        return "waiting";
    return "idle";
}

/// Wedged: no pause in force, no participant in a progress state, and at least one replyId outstanding.
/// A participant registered but not yet attached is `starting` - bootstrapping, not stuck - so while one exists the bus is not wedged.
/// `busy` cannot suppress the wedge: an outstanding replyId makes its responder busy by definition, and that is the abandonment the diagnostic reports. `empty()` is not `pure`, so the attachment test is the address's hash.
bool isWedged(bool pauseLive, const(ParticipantRecord[string]) registry, size_t outstandingCount) @safe pure {
    if (pauseLive || outstandingCount == 0)
        return false;
    foreach (_, record; registry)
        if (!record.stopping && record.endpoint.toHash == 0)
            return false;
    return true;
}

version (unittest) {
    import core.atomic : atomicLoad, atomicStore;
    import core.exception : AssertError;
    import core.thread : Thread;
    import std.array : join, replicate;
    import std.json : JSONType;
    import std.sumtype : SumType;

    import llm.msgbus.types : BusFrom, BusKind, BusTarget, BusTopicInfo,
        ParticipantTarget, TopicTarget, formatRefusal, toName;
    import my.actor : ExitReason, makeAddress, makeSystem;
    import my.actor.msg : sendExit;
    import my.actor.system_msg : DownMsg;

    /// Records every hand-over the body made through its delivery sink: the endpoint it named, the batch and the item count.
    /// The registry and topic halves never reach the sink - delivery is the seam's - so any item recorded here is a hand-over that skipped the attachment buffer.
    private final class DeliveryCounter {
        private size_t count_;
        private WeakAddress[] endpoints_;
        private BusBatch[] batches_;

        bool opCall(WeakAddress endpoint, BusBatch batch) @safe {
            ++count_;
            endpoints_ ~= endpoint;
            batches_ ~= batch;
            return true;
        }

        size_t count() const @safe {
            return count_;
        }

        /// The endpoint each hand-over named, in call order.
        WeakAddress[] endpoints() @safe {
            return endpoints_;
        }

        /// The batch each hand-over carried, in call order.
        BusBatch[] batches() @safe {
            return batches_;
        }
    }

    /// A sink that refuses one chosen endpoint and accepts the rest: a test can let deliveries land and then fail exactly the one it wants to see run the exit path.
    private final class SelectiveSink {
        private WeakAddress reject_;
        private size_t calls_;

        this(WeakAddress reject) @safe nothrow {
            reject_ = reject;
        }

        bool opCall(WeakAddress endpoint, BusBatch batch) @safe {
            if (endpoint.toHash == reject_.toHash) {
                ++calls_;
                return false;
            }
            return true;
        }

        /// How many hand-overs named the rejected endpoint.
        size_t count() const @safe {
            return calls_;
        }
    }

    /// A body wired to a delivery counter, with no actor address: a test that wants the monitor arm calls `setSelf` with a real actor first.
    private struct Harness {
        MessageBus bus;
        DeliveryCounter sink;
    }

    private Harness makeHarness() @safe {
        return makeHarness(busConf());
    }

    private Harness makeHarness(MessageBusConfig conf) @safe {
        auto sink = new DeliveryCounter;
        return Harness(new MessageBus(conf, (WeakAddress endpoint,
                BusBatch batch) @safe => sink.opCall(endpoint, batch)), sink);
    }

    /// Records every `busPause` the body egressed: the endpoint it named and the sweep it belongs to.
    private final class PauseRecorder {
        private WeakAddress[] endpoints_;
        private ulong[] sweeps_;

        void opCall(WeakAddress endpoint, ulong sweepId) @safe {
            endpoints_ ~= endpoint;
            sweeps_ ~= sweepId;
        }

        size_t count() const @safe {
            return sweeps_.length;
        }

        ulong[] sweeps() const @safe {
            return sweeps_.dup;
        }

        /// True when `endpoint` was told to stop.
        bool addressed(WeakAddress endpoint) const @safe {
            foreach (candidate; endpoints_)
                if (candidate.toHash == endpoint.toHash)
                    return true;
            return false;
        }
    }

    /// Records every `busResume` the body egressed: the endpoint it released.
    private final class ResumeRecorder {
        private WeakAddress[] endpoints_;

        void opCall(WeakAddress endpoint) @safe {
            endpoints_ ~= endpoint;
        }

        size_t count() const @safe {
            return endpoints_.length;
        }

        /// True when `endpoint` was told to run again.
        bool addressed(WeakAddress endpoint) const @safe {
            foreach (candidate; endpoints_)
                if (candidate.toHash == endpoint.toHash)
                    return true;
            return false;
        }
    }

    /// A body wired to the pause and resume recorders instead of a transport: the system-level stop and its release are observable and reach no mailbox.
    /// The endpoints come from `makeAddress()` and the harness never calls `setSelf`, so no monitor is issued and no actor is spawned.
    private struct PauseHarness {
        MessageBus bus;
        PauseRecorder pauses;
        ResumeRecorder resumes;
        DeliveryCounter deliveries;
    }

    private PauseHarness makePauseHarness() @safe {
        auto pauses = new PauseRecorder;
        auto resumes = new ResumeRecorder;
        auto deliveries = new DeliveryCounter;
        return PauseHarness(new MessageBus(busConf(), (WeakAddress endpoint,
                BusBatch batch) @safe => deliveries.opCall(endpoint, batch), (WeakAddress endpoint,
                ulong sweepId) @safe => pauses.opCall(endpoint, sweepId),
                (WeakAddress endpoint) @safe => resumes.opCall(endpoint)),
                pauses, resumes, deliveries);
    }

    /// The `data.op` of every item the sink delivered to `endpoint`, in delivery order.
    private string[] deliveredOps(DeliveryCounter sink, WeakAddress endpoint) @safe {
        string[] found;
        auto endpoints = sink.endpoints();
        auto batches = sink.batches();
        foreach (i, candidate; endpoints) {
            if (candidate.toHash == endpoint.toHash) {
                foreach (op; batches[i].items
                        .map!(a => objectOp(a.data))
                        .filter!(a => a !is null)) {
                    found ~= op;
                }
            }
        }
        return found;
    }

    /// How many items the sink delivered to `endpoint`.
    private size_t deliveredCount(DeliveryCounter sink, WeakAddress endpoint) @safe {
        size_t found;
        auto endpoints = sink.endpoints();
        auto batches = sink.batches();
        foreach (i, candidate; endpoints)
            if (candidate.toHash == endpoint.toHash)
                found += batches[i].items.length;
        return found;
    }

    /// The derived state of one participant, as `query()` will report it: every input is the registry, the pause and the traffic the body routed.
    /// `paused` is a property of the pause, not of the barrier: a member is paused from the moment it is told to stop until the hold is lifted, whether it has acked or not - an ack says it stopped, not that it may run again.
    private string stateOf(MessageBus bus, ParticipantId id) @safe {
        auto record = id in bus.registry_;
        assert(record !is null, "no participant named '" ~ id ~ "'");
        const paused = (id in bus.sweep_.members) !is null;
        return participantState(record.stopping, paused, !record.endpoint.empty,
                bus.outstandingHeld(id), bus.outstandingOwed(id) > 0);
    }

    /// The wedge diagnostics (`wedgeEntered`/`wedgeCleared`) in sequence order - what the one edge-triggered predicate appended, and nothing else.
    private BusDiagnosticKind[] wedgeKinds(MessageBus bus) @safe {
        BusDiagnosticKind[] found;
        foreach (diagnostic; bus.log().diagnostics()
                .filter!(a => a.kind.among(BusDiagnosticKind.wedgeEntered,
                    BusDiagnosticKind.wedgeCleared)))
            found ~= diagnostic.kind;
        return found;
    }

    /// The snapshot row for `id`; fails the test when the snapshot has no such participant.
    private BusParticipantInfo participantInfo(BusSnapshot snapshot, ParticipantId id) @safe {
        foreach (row; snapshot.participants)
            if (row.id == id)
                return row;
        assert(0, "no participant '" ~ id ~ "' in the snapshot");
        return BusParticipantInfo.init;
    }

    /// The `op` field of an object payload, or null for anything else.
    /// `@trusted`, not `@safe`: `JSONValue.object` is still `@system` in this Phobos (it hands out the associative array). The body only reads the key and never escapes the reference.
    private string objectOp(JSONValue data) @trusted {
        if (data.type != JSONType.object || !("op" in data.object))
            return null;
        return data["op"].str;
    }

    /// The shipped defaults with only the caps a test cares about changed.
    private MessageBusConfig busConf(long maxTopics = 64,
            long maxDataBytes = 16_384, long maxMessagesPerSession = 0) @safe {
        MessageBusConfig conf;
        conf.maxTopics = maxTopics;
        conf.maxDataBytes = maxDataBytes;
        conf.maxMessagesPerSession = maxMessagesPerSession;
        return conf;
    }

    /// A request envelope, so a seeded outstanding entry looks like the routed traffic it stands in for.
    private BusEnvelope requestEnvelope(ulong id, ParticipantId from, ParticipantId to) @safe {
        return BusEnvelope(id: id, kind: BusKind.request, from: BusFrom(from,
                BusRole.worker), to: BusTarget(ParticipantTarget(to)), replyId: 0,
                data: JSONValue.init);
    }

    /// A request like the ones `ask` creates: the exit path reads the same table, so a seeded entry stands in for the routed traffic it has to resolve.
    /// `@trusted`, not `@safe`: `OutstandingRequest` carries a `BusEnvelope`, whose generated assignment is `@system` because of the `JSONValue` inside it.
    private void seedRequest(MessageBus bus, ulong replyId,
            ParticipantId requester, ParticipantId responder) @trusted {
        bus.outstanding_[replyId] = OutstandingRequest(replyId: replyId, requester: requester,
                responder: responder, request: requestEnvelope(replyId, requester, responder));
    }

    private string yesNo(bool value) @safe pure nothrow {
        return value ? "yes" : "no";
    }

    /// Everything the exit path can leave behind, as one comparable rendering. `maskReason` blanks the one field the graceful and the abrupt path deliberately differ in.
    private string lifecycleState(MessageBus bus, bool maskReason) @safe {
        string text;
        ParticipantId[] ids;
        foreach (id, _; bus.registry_)
            ids ~= id;
        ids.sort();
        foreach (id; ids) {
            auto record = bus.registry_[id];
            text ~= "participant " ~ id ~ " role=" ~ record.role.toName ~ " stopping=" ~ yesNo(
                    record.stopping) ~ " attached=" ~ yesNo(!record.endpoint.empty) ~ " subs=" ~ record.subscriptions.join(
                    ",") ~ " buffer=" ~ record.attachmentBuffer.length.to!string ~ "\n";
        }

        TopicName[] names;
        foreach (name, _; bus.topics_)
            names ~= name;
        names.sort();
        foreach (name; names) {
            auto topic = bus.topics_[name];
            text ~= "topic " ~ name ~ " " ~ topic.kind.toName ~ " owner=" ~ topic.owner
                ~ " creator=" ~ topic.creator ~ " subs=" ~ topic.subscribers.join(",") ~ "\n";
        }

        ulong[] replyIds;
        foreach (replyId, _; bus.outstanding_)
            replyIds ~= replyId;
        replyIds.sort();
        foreach (replyId; replyIds)
            text ~= "outstanding " ~ replyId.to!string ~ " " ~ bus.outstanding_[replyId].requester
                ~ "->" ~ bus.outstanding_[replyId].responder ~ "\n";

        text ~= "tokens " ~ bus.byToken_.length.to!string ~ "\n";
        foreach (entry; bus.log().since(0))
            text ~= "entry " ~ entry.id.to!string ~ " " ~ entry.kind.toName
                ~ " from=" ~ entry.from.id ~ " replyId=" ~ entry.replyId.to!string // The size of the exit event is measured over its payload, which carries the reason
                // - so it is part of the one field the two paths deliberately differ in.
                 ~ (maskReason
                        ? "" : " bytes=" ~ entry.dataBytes.to!string) ~ "\n";
        foreach (diagnostic; bus.log().diagnostics())
            text ~= "diagnostic " ~ diagnostic.kind.to!string ~ (maskReason
                    ? "" : " " ~ diagnostic.detail) ~ "\n";
        return text;
    }

    /// A bus in the state the exit path has to resolve: a requester holding an open request, an owned topic with a subscriber, a shared topic, and an accepted item in the requester's attachment buffer.
    /// Every participant is unattached, so the buffers are the observable delivery and no hand-over reaches the sink.
    private Harness makeLifecycleHarness() @safe {
        auto h = makeHarness();
        auto requester = h.bus.register("root", BusRole.supervisor,
                WeakAddress.init, ["agents"], "root").mustSucceed();
        h.bus.register("w-1", BusRole.worker, WeakAddress.init, ["agents"], "worker").mustSucceed();
        h.bus.createTopic(requester, "plan", BusTopicKind.owned)
            .mustSucceed("the requester owns a topic");
        h.bus.register("w-2", BusRole.worker, WeakAddress.init, ["plan"], "worker").mustSucceed();
        seedRequest(h.bus, 7, "root", "w-1");
        h.bus.publishEvent("agents", JSONValue([
            "op": JSONValue("system_paused")
        ]));
        return h;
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
    private BusRefusal outcomeRefusal(BusOutcome outcome, string context = null) @safe {
        return outcome.match!((BusOk ok) {
            assert(0, prefix(context) ~ "expected a refusal, got success");
            return BusRefusal();
        }, (BusRefusal refusal) => refusal);
    }

    private string prefix(string context) @safe pure nothrow {
        return context is null ? "" : context ~ ": ";
    }

    /// The `topics()` row for `name`. Fails the test when the listing has no such row, so a query test never passes on an empty listing.
    private BusTopicInfo topicNamed(BusTopicInfo[] listed, TopicName name) @safe {
        foreach (row; listed)
            if (row.name == name)
                return row;
        assert(0, "no topic named '" ~ name ~ "' in the listing");
        return BusTopicInfo.init;
    }

    /// The single item `buffer` holds: the count is part of the check, because a duplicated hand-over is exactly what a subscriber's buffer would show it as.
    private BusBatchItem onlyItem(BusBatchItem[] buffer, string context) @safe {
        assert(buffer.length == 1,
                prefix(context) ~ "expected one item, got " ~ buffer.length.to!string);
        return buffer[0];
    }

    /// Waits - without sleeping - until `flag` is set, and gives up after a generous number of trips: a monitor that never fires must fail the test, not hang it.
    /// (`Thread.yield` is `@system` in this runtime, so the loop carries the `@trusted` marking instead of forcing `@trusted` on every caller.)
    private bool awaitFlag(shared(bool)* flag) @trusted {
        foreach (_; 0 .. 4_000_000) {
            if (atomicLoad(*flag))
                return true;
            Thread.yield();
        }
        return atomicLoad(*flag);
    }

    /// The bus's actor address in the monitor tests: what it records is that a death reached the address, which is the only observable effect of `monitor`.
    private final class DownRecorder {
        private shared(bool)* down_;

        this(shared(bool)* down) @safe nothrow {
            down_ = down;
        }

        void onDownMessage(DownMsg message) @trusted nothrow {
            atomicStore(*down_, true);
        }

        /// Keeps the actor alive: one with a message method stays until it is stopped.
        void ping() @safe nothrow {
        }
    }

    /// An endpoint that lives until it is told to exit, so its death is an event the bus's monitor can observe.
    private final class DeathProbe {
        void ping() @safe nothrow {
        }
    }
}

@("register mints a token that resolves to its id, and a second register of the id is refused") unittest {
    auto h = makeHarness();
    auto token = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["agents"], "root").mustSucceed("a fresh id must be registrable");

    assert(token.valid(), "a registration must mint a usable token");
    assert(h.bus.participantOf(token).mustSucceed("the token must resolve") == "root",
            "the token must resolve to the id it was minted for");

    auto refusal = h.bus.register("root", BusRole.worker, WeakAddress.init,
            ["bogus"], "impostor").mustRefuse("a duplicate id must be refused");
    assert(refusal.code == BusError.not_permitted, formatRefusal(refusal));
    assert(refusal.detail.canFind("root"), "the refusal names the id: " ~ refusal.detail);

    // The refused registration neither disturbed the first nor cost a token, and its subscriptions were granted nothing: every refusal precedes the first side effect.
    assert(h.bus.participantOf(token).mustSucceed("the first token must still resolve") == "root",
            "a refused registration must not disturb the one that holds the id");
    assert(h.bus.registry_.length == 1, "the registry holds exactly one participant");
    assert(h.bus.byToken_.length == 1, "the refused registration minted no token");
    assert(h.bus.registry_["root"].role == BusRole.supervisor,
            "the surviving record keeps its role");
    assert(!("bogus" in h.bus.topics_), "a refused registration must not create a topic");
    assert(h.bus.topics_.length == 1, "the only topic is the one the first grant created");
    assert(h.bus.log().length() == 0, "registration is not an accepted message");
    assert(h.bus.log().diagnostics().length == 0, "registration is not a diagnostic either");
    assert(h.sink.count() == 0, "registration delivers nothing");

    // An empty id would become a registry key nobody can name, and every later refusal about it would print as ''.
    auto nameless = h.bus.register("", BusRole.worker, WeakAddress.init,
            ["bogus2"], "nameless").mustRefuse("an empty id must be refused");
    assert(nameless.code == BusError.not_permitted, formatRefusal(nameless));
    assert(h.bus.registry_.length == 1, "the empty id was not registered");
    assert(h.bus.byToken_.length == 1, "the empty id minted no token");
    assert(!("bogus2" in h.bus.topics_), "an empty-id refusal must not create a topic either");
    assert(h.bus.topics_.length == 1, "still only the granted topic exists");
}

@("participantState reports every derived row in its documented precedence") unittest {
    static struct Row {
        bool stopping;
        bool paused;
        bool attached;
        bool busy;
        size_t held;
        string expected;
    }

    // Every row also carries the conditions of the rows below it, so an order change is visible here rather than in a stale precedence comment.
    static immutable Row[] rows = [
        Row(true, true, false, true, 1, "stopped"),
        Row(false, true, false, true, 1, "paused"),
        Row(false, false, false, true, 1, "starting"),
        Row(false, false, true, true, 1, "busy"),
        Row(false, false, true, false, 1, "waiting"),
        Row(false, false, true, false, 0, "idle"),
    ];

    foreach (row; rows) {
        auto state = participantState(row.stopping, row.paused, row.attached, row.held, row.busy);
        assert(state == row.expected, "expected '" ~ row.expected ~ "' but got '" ~ state ~ "'");
    }
}

@("waiting and busy are independent: the state says busy while the held count still says waiting") unittest {
    auto h = makeHarness();
    h.bus.register("root", BusRole.supervisor, WeakAddress.init, null, "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();

    // Both facts are read off routed traffic. The table is seeded directly here, the way `ask` fills it.
    h.bus.outstanding_[7] = OutstandingRequest(replyId: 7, requester: "root",
            responder: "w-1", request: requestEnvelope(7, "root", "w-1"));

    assert(h.bus.outstandingHeld("root") == 1, "root holds one unanswered outgoing request");
    assert(h.bus.outstandingOwed("w-1") == 1, "w-1 owes one answer");
    assert(h.bus.outstandingHeld("w-1") == 0, "w-1 holds nothing");
    assert(h.bus.outstandingOwed("root") == 0, "root owes nothing: the counts are per side");

    auto holder = participantState(false, false, true, h.bus.outstandingHeld("root"), false);
    assert(holder == "waiting",
            "a participant holding an unanswered request is waiting, got " ~ holder);
    auto owed = participantState(false, false, true, h.bus.outstandingHeld("w-1"), true);
    assert(owed == "busy", "one that owes an answer is busy, got " ~ owed);

    // A participant that asked someone *and* owes another is both at once. The state string shows the higher-precedence fact while the count the deadlock rule reads still says waiting - that is why the rule reads the count and not the string.
    h.bus.outstanding_[8] = OutstandingRequest(replyId: 8, requester: "w-1",
            responder: "root", request: requestEnvelope(8, "w-1", "root"));
    auto both = participantState(false, false, true,
            h.bus.outstandingHeld("w-1"), h.bus.outstandingOwed("w-1") > 0);
    assert(both == "busy", "busy outranks waiting in the state string, got " ~ both);
    assert(h.bus.outstandingHeld("w-1") == 1, "the held count still says waiting");
}

@("deregister is idempotent, removes the record, invalidates the token and records the exit once") unittest {
    auto h = makeHarness();
    auto token = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();

    h.bus.deregister("w-1", "user_stop").mustBeOk("the first deregistration succeeds");
    assert("w-1" !in h.bus.registry_, "the record is gone");
    assert(h.bus.byToken_.length == 0, "the token is no longer bound to the id");
    auto refusal = h.bus.participantOf(token)
        .mustRefuse("a token must not survive its participant");
    assert(refusal.code == BusError.not_permitted, formatRefusal(refusal));

    // The exit is recorded twice, on purpose: `agent_exited` is lifecycle information for the subscribers of `agents` (there are none here, so the event is recorded and discarded), and the diagnostic is the bus's own record of who left and why.
    auto diagnostics = h.bus.log().diagnostics();
    assert(diagnostics.length == 1, "one exit, one diagnostic: " ~ diagnostics.length.to!string);
    assert(diagnostics[0].kind == BusDiagnosticKind.agentExited, "the diagnostic is the exit");
    assert(diagnostics[0].detail == "w-1: user_stop",
            "the diagnostic keeps the reason: " ~ diagnostics[0].detail);
    auto entries = h.bus.log().since(0);
    assert(entries.length == 1, "the exit is one accepted event: " ~ entries.length.to!string);
    assert(entries[0].kind == BusKind.event, "the exit event");
    assert(entries[0].from.id == "bus" && entries[0].from.role == BusRole.observer,
            "the bus stamps itself as the sender");
    assert(h.sink.count() == 0,
            "a participant without an endpoint receives nothing through the sink");

    // Idempotent, first call wins: a second call and an unknown id are both success and change nothing, because the graceful path and the death path must be one code path.
    h.bus.deregister("w-1", "user_stop").mustBeOk("a second deregistration is a no-op");
    h.bus.deregister("nobody", "user_stop").mustBeOk("an unknown id is not an error");
    assert(h.bus.log().length() == 1, "a repeated exit records no second message");
    assert(h.bus.log().diagnostics().length == 1, "and no second diagnostic");
    assert(h.bus.nextId_ == 2, "and allocates no second id");
    assert(h.sink.count() == 0, "a no-op deregistration delivers nothing either");
}

@("a graceful stop and an abrupt death reach the same end state, apart from the recorded reason") unittest {
    // The two paths are one code path: the only difference the state may show is the text the caller passed as the reason.
    auto graceful = makeLifecycleHarness();
    graceful.bus.deregister("root", "user_stop").mustBeOk("the graceful stop succeeds");
    auto abrupt = makeLifecycleHarness();
    abrupt.bus.deregister("root", "actor_down").mustBeOk("the death path succeeds");

    assert(lifecycleState(graceful.bus, true) == lifecycleState(abrupt.bus, true),
            "the two exits must leave the same state:\n" ~ lifecycleState(graceful.bus,
                true) ~ "---\n" ~ lifecycleState(abrupt.bus, true));
    assert(lifecycleState(graceful.bus, false) != lifecycleState(abrupt.bus,
            false), "the recorded reason is the one field they differ in");
    assert(lifecycleState(graceful.bus, false).canFind("root: user_stop"),
            "the graceful path keeps its own reason");
    assert(lifecycleState(abrupt.bus, false).canFind("root: actor_down"),
            "the death path keeps its own reason");
    assert(graceful.sink.count() == 0 && abrupt.sink.count() == 0,
            "no participant is attached, so neither exit reaches the sink");
}

@("terminating a requester puts one recipient_stopped item in the responder's queue") unittest {
    auto h = makeHarness();
    h.bus.register("root", BusRole.supervisor, WeakAddress.init, null, "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    seedRequest(h.bus, 7, "root", "w-1");

    h.bus.deregister("root", "user_stop").mustBeOk("the requester's exit succeeds");

    assert(h.bus.outstanding_.length == 0, "the request is resolved, not left dangling");
    auto item = onlyItem(h.bus.registry_["w-1"].attachmentBuffer, "the responder");
    assert(item.kind == BusKind.notice, "the resolution is a notice, got " ~ item.kind.toName);
    assert(item.from.id == "bus" && item.from.role == BusRole.observer,
            "the bus stamps itself as the sender");
    assert(item.replyId == 7,
            "the stale replyId travels as the item's replyId, got " ~ item.replyId.to!string);
    assert(item.data["op"].str == "recipient_stopped", "the item names the operation");
    assert(item.data["replyId"].uinteger == 7, "and carries the stale replyId in its data");
    assert(item.data["reason"].str.canFind("root"),
            "the reason names the requester: " ~ item.data["reason"].str);
    assert(item.request.id == 7 && item.request.kind == BusKind.request,
            "the whole request envelope rides along");
    assert(item.request.from.id == "root", "the envelope keeps its sender");
    assert(item.request.to.match!((ParticipantTarget target) => target.id == "w-1",
            (TopicTarget target) => false), "and its original recipient");

    // The notice is accepted traffic: it has its own message id and its own log entry, ahead of the `agent_exited` event the same handler publishes.
    auto entries = h.bus.log().since(0);
    assert(entries.length == 2, "one resolution and one exit event: " ~ entries.length.to!string);
    assert(entries[0].id == item.id && entries[0].kind == BusKind.notice,
            "the first entry is the notice that was handed over");
    assert(entries[0].replyId == 7, "the log keeps the stale replyId too");
    assert(entries[0].to.match!((ParticipantTarget target) => target.id == "w-1",
            (TopicTarget target) => false), "the notice is addressed to the responder");
    assert(h.bus.log().diagnostics().length == 1, "the exit is recorded as one diagnostic");

    // The resolution is an accepted notice to an id, so it raises `sends`. The exit itself is the bus's one event. W-1 is unattached, so the notice sits in its attachment buffer and no delivery is counted.
    auto counters = h.bus.query().counters;
    assert(counters.sends == 1,
            "the recipient_stopped notice is counted as a send: " ~ counters.sends.to!string);
    assert(counters.events == 1, "the exit is the bus's one event: " ~ counters.events.to!string);
    assert(counters.deliveries == 0, "nothing reached a sink: w-1 is unattached");
}

@("terminating a responder resolves every requester's replyId, not only the parent's") unittest {
    auto h = makeHarness();
    h.bus.register("root", BusRole.supervisor, WeakAddress.init, null, "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    h.bus.register("w-2", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    seedRequest(h.bus, 3, "root", "w-1");
    seedRequest(h.bus, 4, "w-2", "w-1");

    h.bus.deregister("w-1", "user_stop").mustBeOk("the responder's exit succeeds");

    // Both requesters are answered, and neither of them had to ask the parent anything.
    auto toRoot = onlyItem(h.bus.registry_["root"].attachmentBuffer, "root");
    assert(toRoot.replyId == 3, "root is told about its own request");
    assert(toRoot.data["reason"].str.canFind("w-1"),
            "the reason names the dead responder: " ~ toRoot.data["reason"].str);
    auto toWorker = onlyItem(h.bus.registry_["w-2"].attachmentBuffer, "w-2");
    assert(toWorker.replyId == 4, "w-2 is told about its own request");
    assert(toRoot.id != toWorker.id, "each resolution is its own message");

    assert("w-1" !in h.bus.registry_, "the responder's record is gone");
    assert(h.bus.outstanding_.length == 0, "no replyId survives the exit");
    assert(h.bus.outstandingOwed("w-1") == 0 && h.bus.outstandingHeld("w-1") == 0,
            "and the derived counters agree");
}

@("an exit owns both sides of its traffic and drops what it had queued") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["plan"], "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, ["plan"], "worker").mustSucceed();

    // An accepted envelope that is still in w-1's attachment buffer, because it never attached.
    h.bus.publish(root, "plan", JSONValue(["text": JSONValue("go")]))
        .mustSucceed("a publish reaches the unattached subscriber's buffer");
    assert(h.bus.registry_["w-1"].attachmentBuffer.length == 1, "the item is queued, not delivered");

    // Both directions at once: one request it sent, one it owes.
    seedRequest(h.bus, 11, "w-1", "root");
    seedRequest(h.bus, 12, "root", "w-1");
    h.bus.deregister("w-1", "user_stop").mustBeOk("the exit succeeds");

    assert("w-1" !in h.bus.registry_, "the record and the buffer it held are gone");
    assert(h.bus.outstanding_.length == 0, "neither replyId outlives the participant");
    assert(h.bus.outstandingHeld("w-1") == 0 && h.bus.outstandingOwed("w-1") == 0,
            "the derived state agrees");

    // Both notices land in root's buffer, ordered by replyId - the request w-1 sent first.
    auto buffer = h.bus.registry_["root"].attachmentBuffer;
    assert(buffer.length == 2, "two resolutions, one per direction: " ~ buffer.length.to!string);
    assert(buffer[0].replyId == 11, "the request w-1 sent is resolved first");
    assert(buffer[0].data["reason"].str.canFind("is gone"),
            "as a requester's exit: " ~ buffer[0].data["reason"].str);
    assert(buffer[1].replyId == 12, "then the request it owed");
    assert(buffer[1].data["reason"].str.canFind("is stopped"),
            "as a stopped recipient: " ~ buffer[1].data["reason"].str);
    assert(buffer[0].id < buffer[1].id, "the ids follow the resolution order");
}

@("an exit never hands an item to the participant that is leaving") unittest {
    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();
    auto endpoint = sys.spawn!DeathProbe();

    auto h = makeHarness();
    auto token = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();
    h.bus.attach(token, endpoint.weakRef).mustBeOk("the participant is attached");

    // A request it holds against itself: the only way an exit's own resolution can name the participant that is leaving.
    // The notice is recorded - an id is never consumed without an entry - and handed to nobody, because the endpoint is about to disappear. This pins the outcome the `stopping` arm in `handOver_` exists for: the exit completes and nothing reaches the delivery sink.
    seedRequest(h.bus, 21, "w-1", "w-1");
    h.bus.deregister("w-1", "user_stop").mustBeOk("the exit succeeds");

    assert(h.bus.outstanding_.length == 0, "the request is resolved");
    assert(h.sink.count() == 0, "nothing is handed to the endpoint that is leaving");
    assert(h.bus.registry_.length == 0, "and the dead record queues nothing");
    assert(h.bus.participantForAddress(endpoint.weakRef)
            .match!((ParticipantId id) => false,
                (BusRefusal refusal) => refusal.code == BusError.unknown_recipient),
            "the dead address names nobody");
    auto entries = h.bus.log().since(0);
    assert(entries.length == 2, "the notice and the exit event: " ~ entries.length.to!string);
    assert(entries[0].kind == BusKind.notice && entries[0].replyId == 21,
            "the notice is recorded with the replyId it resolves");
    assert(entries[1].kind == BusKind.event, "and the exit event follows it");
}

@(
        "an owned topic goes with its owner while a shared one survives a subscriber, and the exit is published") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["agents"], "root").mustSucceed();
    h.bus.createTopic(root, "plan", BusTopicKind.owned).mustSucceed("root owns a topic");
    auto worker = h.bus.register("w-1", BusRole.worker, WeakAddress.init,
            ["agents", "plan"], "worker").mustSucceed();

    h.bus.deregister("root", "user_stop").mustBeOk("the owner's exit succeeds");

    // An owned topic belongs to its owner (one speaker per channel), so it cannot outlive him - and whoever still subscribed is told why the channel went quiet.
    assert(!("plan" in h.bus.topics_), "an owned topic goes with its owner");
    // A shared topic is nobody's, so it survives while anyone subscribes. The dead id is no longer listed as one of them.
    assert("agents" in h.bus.topics_, "a shared topic with a subscriber outlives its creator");
    assert(h.bus.topics_["agents"].subscribers == ["w-1"], "the dead id left the subscriber list");
    assert(h.bus.topics_["agents"].creator == "root", "the creator is still recorded");

    auto buffer = h.bus.registry_["w-1"].attachmentBuffer;
    assert(buffer.length == 2, "two lifecycle events: " ~ buffer.length.to!string);
    assert(buffer[0].data["op"].str == "topic_removed"
            && buffer[0].data["topic"].str == "plan", "the removal comes before the exit");
    assert(buffer[1].data["op"].str == "agent_exited", "then the exit");
    assert(buffer[1].data["agentId"].str == "root", "which names the participant");
    assert(buffer[1].data["reason"].str == "user_stop", "and keeps the reason it was given");

    // The last unsubscribe is the other event the shared rule is defined on.
    h.bus.unsubscribe(worker, "agents").mustBeOk("the last subscriber drops its capability");
    assert(!("agents" in h.bus.topics_), "the shared topic is gone with its last subscriber");
    // A registration appends no diagnostic (the token *is* its record), so the log holds the creation of `plan`, its removal, the exit, and then the removal of `agents`.
    auto diagnostics = h.bus.log().diagnostics();
    string kinds;
    foreach (diagnostic; diagnostics)
        kinds ~= " " ~ diagnostic.kind.to!string ~ "(" ~ diagnostic.detail ~ ")";
    assert(diagnostics.length == 4,
            "a creation, two removals and an exit: " ~ diagnostics.length.to!string ~ ":" ~ kinds);
    assert(diagnostics[0].kind == BusDiagnosticKind.topicCreated
            && diagnostics[0].detail == "plan",
            "the first diagnostic is the creation of the owned topic");
    assert(diagnostics[$ - 1].kind == BusDiagnosticKind.topicRemoved
            && diagnostics[$ - 1].detail == "agents", "the last diagnostic is the second removal");
}

@("the last subscriber's exit removes a shared topic whose creator is already gone") unittest {
    auto h = makeHarness();
    h.bus.register("c", BusRole.worker, WeakAddress.init, ["t"], "creator").mustSucceed();
    h.bus.register("w", BusRole.worker, WeakAddress.init, ["t"], "subscriber").mustSucceed();
    assert(h.bus.topics_["t"].creator == "c", "the first registrant created the topic");

    // The creator goes first: the topic stays, because it still has a subscriber.
    h.bus.deregister("c", "user_stop").mustBeOk("the creator's exit succeeds");
    assert("t" in h.bus.topics_, "a shared topic survives while anyone subscribes");
    assert(h.bus.topics_["t"].creator == "c", "the creator stays recorded");

    // The last subscriber's exit is the rule's *other* trigger: nobody subscribes and the creator is gone, so the topic goes in that same handler - it does not wait for an unrelated later unsubscribe to happen to name it (that would spend the session's topic budget on dead names).
    h.bus.deregister("w", "user_stop").mustBeOk("the last subscriber's exit succeeds");
    assert(!("t" in h.bus.topics_), "no subscriber and no creator: the topic is gone");
    auto diagnostics = h.bus.log().diagnostics();
    assert(diagnostics.length == 3, "two exits and a removal: " ~ diagnostics.length.to!string);
    assert(diagnostics[1].kind == BusDiagnosticKind.topicRemoved && diagnostics[1].detail == "t",
            "the removal is recorded inside the second exit: " ~ diagnostics[1].detail);
    assert(diagnostics[$ - 1].kind == BusDiagnosticKind.agentExited, "and the exit follows it");
    assert(h.bus.log().length() == 3, "two agent_exited events and one topic_removed event");
}

@("an attached target's hand-over reaches the sink, so the exit still completes") unittest {
    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();
    auto endpoint = sys.spawn!DeathProbe();

    auto h = makeHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            WeakAddress.init, null, "root").mustSucceed();
    h.bus.attach(rootToken, endpoint.weakRef).mustBeOk("the requester is attached");
    auto workerToken = h.bus.register("w-1", BusRole.worker, WeakAddress.init,
            null, "worker").mustSucceed();
    seedRequest(h.bus, 7, "root", "w-1");

    // The notice's target is attached, so it is a hand-over through the delivery sink rather than an abort of the exit: an exit that threw here would leave a live token for a dead participant, and the actor framework would swallow the throw (`forwardDown`), so the half state would have no symptom at all.
    h.bus.deregister("w-1", "actor_down").mustBeOk("the exit completes");

    assert("w-1" !in h.bus.registry_, "the participant is gone");
    auto dead = h.bus.participantOf(workerToken).mustRefuse("its token died with it");
    assert(dead.code == BusError.not_permitted, formatRefusal(dead));
    assert(h.bus.outstanding_.length == 0, "the replyId is resolved");
    assert(h.sink.count() == 1, "the notice went out through the delivery sink: one hand-over");
    assert(h.sink.endpoints()[0].toHash == endpoint.weakRef.toHash,
            "to the endpoint the requester attached");
    auto item = onlyItem(h.sink.batches()[0].items, "the attached requester");
    assert(item.kind == BusKind.notice && item.replyId == 7, "the notice is delivered, not lost");
    assert(item.data["reason"].str.canFind("w-1"), "and says why: " ~ item.data["reason"].str);
    assert(h.bus.log().diagnostics()[$ - 1].kind == BusDiagnosticKind.agentExited,
            "the exit was recorded");
}

@("one endpoint belongs to one participant, for register and for attach") unittest {
    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();
    auto endpoint = sys.spawn!DeathProbe();

    auto h = makeHarness();
    h.bus.register("w-1", BusRole.worker, endpoint.weakRef, null, "worker")
        .mustSucceed("the first registration takes the address");
    auto duplicate = h.bus.register("w-2", BusRole.worker, endpoint.weakRef, null,
            "worker").mustRefuse("a second registration must not share the address");
    assert(duplicate.code == BusError.not_permitted, formatRefusal(duplicate));
    assert(duplicate.detail.canFind("w-1"), "the refusal names the holder: " ~ duplicate.detail);
    assert(!("w-2" in h.bus.registry_), "the refused registration registered nobody");

    // The same rule through the other door: a death names an address, so the reverse lookup has to answer one id.
    auto token = h.bus.register("w-3", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();
    auto taken = h.bus.attach(token, endpoint.weakRef)
        .outcomeRefusal("attach must not share an address either");
    assert(taken.code == BusError.not_permitted, formatRefusal(taken));
    assert(taken.detail.canFind("w-1"), "the refusal names the holder: " ~ taken.detail);
    assert(h.bus.registry_["w-3"].endpoint.empty, "the refused address was not written");
    assert(h.bus.participantForAddress(endpoint.weakRef)
            .mustSucceed("the address answers one participant") == "w-1",
            "and the lookup stays unambiguous");
}

@("participantForAddress answers with the id behind an attached endpoint and refuses any other") unittest {
    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();
    auto endpoint = sys.spawn!DeathProbe();
    auto stranger = sys.spawn!DeathProbe();

    auto h = makeHarness();
    auto token = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();
    // A second participant that never attaches: it is what makes the empty-source case real, since an unattached record's endpoint hashes to the same value an empty address does.
    h.bus.register("w-2", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();

    // A registration without an endpoint is not addressable yet: there is nothing to find.
    auto unattached = h.bus.participantForAddress(endpoint.weakRef)
        .mustRefuse("an unattached participant has no address");
    assert(unattached.code == BusError.unknown_recipient, formatRefusal(unattached));

    h.bus.attach(token, endpoint.weakRef).mustBeOk("attach to a live address succeeds");
    assert(h.bus.participantForAddress(endpoint.weakRef)
            .mustSucceed("the attached address names its participant") == "w-1",
            "the lookup answers the id the address was written for");

    // An address the bus never held, and the empty address, both refuse with the same code: a death naming nobody is not an error, it is a death of something the bus never knew.
    foreach (source; [stranger.weakRef, WeakAddress.init]) {
        auto refusal = h.bus.participantForAddress(source)
            .mustRefuse("an address the bus does not hold must be refused");
        assert(refusal.code == BusError.unknown_recipient, formatRefusal(refusal));
    }

    // The stored endpoint is registered in the id's lifetime, not in its address's: after the exit the same address names nobody.
    h.bus.deregister("w-1", "user_stop").mustBeOk("the exit succeeds");
    auto dead = h.bus.participantForAddress(endpoint.weakRef)
        .mustRefuse("a dead participant's address names nobody");
    assert(dead.code == BusError.unknown_recipient, formatRefusal(dead));
}

@("attach writes the endpoint once, records one endpointAttached, and delivers nothing") unittest {
    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();
    auto first = sys.spawn!DeathProbe();
    auto second = sys.spawn!DeathProbe();

    auto h = makeHarness();
    auto token = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();
    assert(h.bus.registry_["w-1"].endpoint.empty,
            "a registration without an endpoint stays unattached");

    // A released address can never receive, and accepting it would leave the record looking unattached - that is, attachable a second time.
    auto empty = h.bus.attach(token, WeakAddress.init)
        .outcomeRefusal("an empty endpoint must be refused");
    assert(empty.code == BusError.not_permitted, formatRefusal(empty));
    assert(empty.detail.canFind("w-1"), "the refusal names the participant: " ~ empty.detail);
    assert(h.bus.registry_["w-1"].endpoint.empty, "the refused address was not written");
    assert(h.bus.log().diagnostics().length == 0, "a refused attach records nothing");

    h.bus.attach(token, first.weakRef).mustBeOk("attach to a live address succeeds");
    assert(h.bus.registry_["w-1"].endpoint.toHash == first.weakRef.toHash,
            "attach writes the address it was given");

    auto diagnostics = h.bus.log().diagnostics();
    assert(diagnostics.length == 1,
            "one attachment, one diagnostic: " ~ diagnostics.length.to!string);
    assert(diagnostics[0].kind == BusDiagnosticKind.endpointAttached,
            "the diagnostic is the endpoint event");
    assert(diagnostics[0].detail == "w-1",
            "the diagnostic names the participant: " ~ diagnostics[0].detail);

    // An endpoint is written at most once: the second attach refuses and changes nothing, so the monitor of the first address is never stranded.
    auto again = h.bus.attach(token, second.weakRef)
        .outcomeRefusal("a second attach must be refused");
    assert(again.code == BusError.not_permitted, formatRefusal(again));
    assert(again.detail.canFind("w-1"), "the refusal names the participant: " ~ again.detail);
    assert(h.bus.registry_["w-1"].endpoint.toHash == first.weakRef.toHash,
            "the first endpoint survives the refused second attach");
    assert(h.bus.log().diagnostics().length == 1, "the refused attach recorded nothing");

    // Attachment is not traffic: no message id, no timer id, no token and no delivery.
    assert(h.bus.nextId_ == 1, "an attachment consumes no message id");
    assert(h.bus.nextTimerId_ == 1, "an attachment consumes no timer id");
    assert(h.bus.nextTokenSerial_ == 2, "an attachment mints no token");
    assert(h.bus.log().length() == 0, "an attachment is not an accepted message");
    assert(h.sink.count() == 0, "an attachment delivers nothing");
}

@("each token resolves to the id it was minted for, and a dead token acts for nobody") unittest {
    auto h = makeHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            WeakAddress.init, null, "root").mustSucceed();
    auto workerToken = h.bus.register("w-1", BusRole.worker, WeakAddress.init,
            null, "worker").mustSucceed();
    assert(rootToken.serial != workerToken.serial, "two registrations mint two serials");
    assert(h.bus.participantOf(rootToken).mustSucceed() == "root",
            "the first token resolves to the first id");
    assert(h.bus.participantOf(workerToken).mustSucceed() == "w-1",
            "the second token to the second id");

    // A capability dies with its participant, and only with its participant - so a token can identify one participant and never another.
    h.bus.deregister("w-1", "user_stop").mustBeOk();
    auto refusal = h.bus.participantOf(workerToken).mustRefuse("a token dies with its participant");
    assert(refusal.code == BusError.not_permitted, formatRefusal(refusal));
    assert(h.bus.participantOf(rootToken).mustSucceed("the other token still resolves") == "root",
            "deregistering one participant leaves the other capability alone");
    assert(h.bus.byToken_.length == 1, "only the live participant's token stays bound");
}

@(
        "endpointOf answers the endpoint attach wrote, an empty address before attach, and refuses a dead token") unittest {
    auto h = makeHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            WeakAddress.init, null, "root").mustSucceed();
    auto workerToken = h.bus.register("w-1", BusRole.worker, WeakAddress.init,
            null, "worker").mustSucceed();

    assert(h.bus.endpointOf(rootToken).mustSucceed("an unattached participant resolves").empty,
            "success with an empty address means the participant has not attached yet");

    auto endpoint = makeAddress();
    h.bus.attach(workerToken, endpoint.weakRef).mustBeOk("the worker attaches its endpoint");
    assert(h.bus.endpointOf(workerToken).mustSucceed("the attached address resolves")
            .toHash == endpoint.weakRef.toHash, "endpointOf answers the address attach wrote");
    assert(h.bus.endpointOf(rootToken).mustSucceed("the other participant still resolves")
            .empty, "attach through one token leaves the other record's endpoint empty");

    h.bus.deregister("w-1", "user_stop").mustBeOk("the worker leaves");
    auto refusal = h.bus.endpointOf(workerToken).mustRefuse("a dead token names nobody");
    assert(refusal.code == BusError.not_permitted, formatRefusal(refusal));
    assert(refusal.detail == "the client token was never issued or its participant has left",
            "the refusal is noSuchCapability's: " ~ refusal.detail);
    assert(h.bus.endpointOf(rootToken).mustSucceed("the live token still resolves")
            .empty, "a dead token's exit leaves the other capability alone");

    auto unminted = h.bus.endpointOf(ClientToken(h.bus.nextTokenSerial_ + 1))
        .mustRefuse("a token that was never issued names nobody");
    assert(unminted.code == BusError.not_permitted, formatRefusal(unminted));
}

@("attach through a token writes only that participant's record") unittest {
    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();
    auto endpoint = sys.spawn!DeathProbe();

    auto h = makeHarness();
    h.bus.register("root", BusRole.supervisor, WeakAddress.init, null, "root").mustSucceed();
    auto workerToken = h.bus.register("w-1", BusRole.worker, WeakAddress.init,
            null, "worker").mustSucceed();

    // The capability addresses one record: attaching through the second token must not touch the first, which is still waiting for its own attach.
    h.bus.attach(workerToken, endpoint.weakRef)
        .mustBeOk("the second token attaches its own participant");
    assert(h.bus.registry_["w-1"].endpoint.toHash == endpoint.weakRef.toHash,
            "the second participant got the endpoint it was given");
    assert(h.bus.registry_["root"].endpoint.empty, "the first participant is untouched");
    assert(h.bus.log().diagnostics().length == 1, "one attach, one diagnostic");
}

@("attach with a token that resolves to nobody refuses not_permitted, never unknown_recipient") unittest {
    auto h = makeHarness();
    h.bus.register("root", BusRole.supervisor, WeakAddress.init, null, "root").mustSucceed();

    // Serial 0 is never issued, and no serial above the counter has been minted: neither is a way to ask the registry whether an id exists.
    auto unminted = ClientToken(h.bus.nextTokenSerial_ + 1);
    foreach (who; [ClientToken.init, unminted]) {
        auto refusal = h.bus.attach(who, WeakAddress.init)
            .outcomeRefusal("a token that resolves to nobody must be refused");
        assert(refusal.code == BusError.not_permitted,
                "a token is not a way to probe the registry: " ~ formatRefusal(refusal));
        auto lookup = h.bus.participantOf(who).mustRefuse("participantOf must refuse the same way");
        assert(lookup.code == BusError.not_permitted, formatRefusal(lookup));
    }
    assert(h.bus.log().diagnostics().length == 0, "a refused attach records nothing");
}

@("a subscription grant creates a shared topic and subscribes the id exactly once") unittest {
    auto h = makeHarness();

    // The name is granted to, not looked up: the root's grant is what creates `agents` at startup, before anything has published to it.
    h.bus.register("root", BusRole.supervisor, WeakAddress.init, [
        "agents", "agents"
    ], "root").mustSucceed();
    auto created = "agents" in h.bus.topics_;
    assert(created !is null, "the granted name must exist as a topic");
    assert(created.kind == BusTopicKind.shared_, "a grant creates a shared topic");
    assert(created.owner.length == 0, "a shared topic has no owner");
    assert(created.creator == "root", "the registrant is the creator");
    assert(created.subscribers == ["root"], "a name repeated in one call subscribes once");
    assert(h.bus.registry_["root"].subscriptions == ["agents"],
            "the record lists the granted name once");
    assert(h.bus.topics_.length == 1, "one grant, one topic");

    // A second participant joins the topic that already exists instead of creating it.
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, ["agents"], "worker").mustSucceed();
    assert(h.bus.topics_.length == 1, "joining an existing topic creates nothing");
    assert(h.bus.topics_["agents"].subscribers == ["root", "w-1"], "the joiner is subscribed");

    // An id can come back after a deregistration and must not be listed twice: one publish would otherwise deliver twice to one live participant.
    h.bus.deregister("w-1", "restart").mustBeOk();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, ["agents"], "worker").mustSucceed();
    assert(h.bus.topics_["agents"].subscribers == ["root", "w-1"],
            "a re-registered id must not be listed twice");
}

@("attach issues the monitor, so the endpoint's death reaches the bus address as a DownMsg") unittest {
    shared bool down;
    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();
    auto recorder = sys.spawn!DownRecorder(&down);
    auto probe = sys.spawn!DeathProbe();

    auto h = makeHarness();
    h.bus.setSelf(recorder.weakRef);
    auto token = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();
    h.bus.attach(token, probe.weakRef).mustBeOk("attach to a live endpoint succeeds");

    // Nothing but the monitor connects the bus's address to this death.
    sendExit(probe.weakRef, ExitReason.userShutdown);
    assert(awaitFlag(&down), "the bus address must receive the endpoint's death as a DownMsg");
}

@("a registration that arrives with an endpoint monitors it as well") unittest {
    shared bool down;
    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();
    auto recorder = sys.spawn!DownRecorder(&down);
    auto probe = sys.spawn!DeathProbe();

    auto h = makeHarness();
    h.bus.setSelf(recorder.weakRef);
    // A participant that already exists when it is registered needs no attach, so registration is the only place its monitor can be issued.
    h.bus.register("w-1", BusRole.worker, probe.weakRef, null, "worker").mustSucceed();

    sendExit(probe.weakRef, ExitReason.userShutdown);
    assert(awaitFlag(&down), "a registration carrying an endpoint must monitor it");
}

@("setSelf refuses a second address, because a re-point would strand every monitor") unittest {
    auto sys = makeSystem();
    scope (exit)
        sys.shutdown();
    auto first = sys.spawn!DeathProbe();
    auto second = sys.spawn!DeathProbe();

    auto h = makeHarness();
    h.bus.setSelf(first.weakRef);
    assert(h.bus.self_.toHash == first.weakRef.toHash, "setSelf records the address it is given");

    // Debug-only pin: `-release` removes asserts, and the guard is one. A second address would re-point the body while the monitors of the first keep firing elsewhere - exactly the stranding `attach`'s one-write rule prevents for endpoints.
    version (assert) {
        bool refused;
        try
            h.bus.setSelf(second.weakRef);
        catch (AssertError)
            refused = true;
        assert(refused, "setSelf must refuse a second address");
        assert(h.bus.self_.toHash == first.weakRef.toHash,
                "the refused re-point leaves the first address in place");
    }
}

@("createTopic is idempotent, keeps the first creator's ownership, and guards the name") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    auto worker = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();

    auto created = h.bus.createTopic(root, "plan", BusTopicKind.owned)
        .mustSucceed("a fresh name must be creatable");
    assert(created.kind == BusTopicKind.owned, "the creator asked for an owned topic");
    assert(created.owner == "root", "the creator owns it, got '" ~ created.owner ~ "'");

    auto stored = "plan" in h.bus.topics_;
    assert(stored !is null, "the topic exists");
    assert(stored.kind == BusTopicKind.owned && stored.owner == "root"
            && stored.creator == "root", "the record carries kind, owner and creator");
    assert(stored.subscribers.length == 0, "creation subscribes nobody");

    auto diagnostics = h.bus.log().diagnostics();
    assert(diagnostics.length == 1, "one creation, one diagnostic");
    assert(diagnostics[0].kind == BusDiagnosticKind.topicCreated, "the diagnostic is the creation");
    assert(diagnostics[0].detail == "plan",
            "the diagnostic names the topic: " ~ diagnostics[0].detail);
    assert(h.bus.log().length() == 0, "creating a topic is not accepted traffic");
    assert(h.bus.nextId_ == 1, "creating a topic consumes no message id");

    // Idempotent, and the first creator keeps everything: the stored kind and owner win, because ownership attaches at creation and never moves.
    // A second participant creating the same name gets the first creator as answer, not as conflict.
    auto again = h.bus.createTopic(worker, "plan", BusTopicKind.shared_)
        .mustSucceed("re-creating an existing name must succeed");
    assert(again.kind == BusTopicKind.owned, "the stored kind wins, not the requested one");
    assert(again.owner == "root", "a second creator is told who owns it, got '" ~ again.owner ~ "'");
    stored = "plan" in h.bus.topics_;
    assert(stored.kind == BusTopicKind.owned && stored.owner == "root"
            && stored.creator == "root", "an idempotent creation changes nothing");
    assert(h.bus.topics_.length == 1, "an idempotent creation costs no slot");
    assert(h.bus.log().diagnostics().length == 1, "an idempotent creation records nothing");

    // The core keeps two name invariants of its own; the grammar is the tool layer's.
    auto nameless = h.bus.createTopic(root, "", BusTopicKind.shared_)
        .mustRefuse("an empty name must be refused");
    assert(nameless.code == BusError.not_permitted, formatRefusal(nameless));
    assert(nameless.detail.canFind("must not be empty"),
            "the refusal says what is wrong: " ~ nameless.detail);

    assert(h.bus.maxTopicLength_ == cast(size_t) ToolLimits.init.maxTopicLength,
            "the body defaults to the shipped tool limit");
    h.bus.createTopic(root, replicate("a", h.bus.maxTopicLength_), BusTopicKind.shared_)
        .mustSucceed("a name of exactly the limit must be accepted");
    auto tooLong = h.bus.createTopic(root, replicate("b", h.bus.maxTopicLength_ + 1),
            BusTopicKind.shared_).mustRefuse("a name over the limit must be refused");
    assert(tooLong.code == BusError.not_permitted, formatRefusal(tooLong));
    assert(tooLong.detail.canFind("too long"), "the refusal says what is wrong: " ~ tooLong.detail);
    assert(h.bus.topics_.length == 2, "neither refused name was created");

    // A shared topic created here has no owner at all, and the listing must agree: an owner on a shared topic would also survive every idempotent repeat.
    auto sharedTopic = h.bus.createTopic(root, "shared_plan",
            BusTopicKind.shared_).mustSucceed("a shared name must be creatable");
    assert(sharedTopic.kind == BusTopicKind.shared_, "the requested kind is stored");
    assert(sharedTopic.owner.length == 0,
            "a shared topic has no owner, got '" ~ sharedTopic.owner ~ "'");
    assert(topicNamed(h.bus.topics(), "shared_plan").owner.length == 0, "the listing agrees");

    // The one value the shell has to hand over, and the reason it must: a lowered cap is enforced here, not only in the tool layer.
    h.bus.setMaxTopicLength(4);
    h.bus.createTopic(root, "abcd", BusTopicKind.shared_)
        .mustSucceed("a name of the new limit must be accepted");
    auto narrowed = h.bus.createTopic(root, "abcde", BusTopicKind.shared_)
        .mustRefuse("a name over the new limit must be refused");
    assert(narrowed.detail.canFind("too long"),
            "the lowered limit is the one that refuses: " ~ narrowed.detail);
}

@("the topic cap refuses a new name and creates nothing, while an existing name still answers") unittest {
    auto h = makeHarness(busConf(2));
    auto token = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    h.bus.createTopic(token, "one", BusTopicKind.shared_).mustSucceed();
    h.bus.createTopic(token, "two", BusTopicKind.shared_).mustSucceed();

    auto refusal = h.bus.createTopic(token, "three", BusTopicKind.shared_)
        .mustRefuse("the third name must be refused");
    assert(refusal.code == BusError.too_many_topics, formatRefusal(refusal));
    assert(refusal.detail.canFind("limit is 2"), "the refusal names the cap: " ~ refusal.detail);
    assert(!("three" in h.bus.topics_), "the refused name was not created");
    assert(h.bus.topics_.length == 2, "the namespace holds exactly the cap, not more");
    assert(h.bus.topics().length == 2, "the listing agrees");

    // The idempotent path precedes the cap: an existing name is not growth.
    auto existing = h.bus.createTopic(token, "one", BusTopicKind.owned)
        .mustSucceed("an existing name answers even at the cap");
    assert(existing.kind == BusTopicKind.shared_, "the stored kind is returned");
    assert(h.bus.log().diagnostics().length == 2, "only the two real creations were recorded");
}

@(
        "a subscription grant that would create a topic pays the cap, and a refused grant creates nothing") unittest {
    auto h = makeHarness(busConf(1));

    // The root's grant creates the session's only topic.
    h.bus.register("root", BusRole.supervisor, WeakAddress.init, ["agents"],
            "root").mustSucceed("the first grant fits the cap");

    // `agents` already exists, so only `other` would grow the namespace - and that is one too many. The refusal precedes the token, so nothing is granted and nothing created.
    auto refusal = h.bus.register("w-1", BusRole.worker, WeakAddress.init, [
        "agents", "other"
    ], "worker").mustRefuse("a grant that would create a second topic must be refused");
    assert(refusal.code == BusError.too_many_topics, formatRefusal(refusal));
    assert(!("w-1" in h.bus.registry_), "the refused registration registered nobody");
    assert(h.bus.byToken_.length == 1, "the refused registration minted no token");
    assert(!("other" in h.bus.topics_), "the refused grant created nothing");
    assert(h.bus.topics_["agents"].subscribers == ["root"], "and subscribed nobody");
}

@(
        "publish refuses a non-owner and an unknown topic, then delivers one item to every other subscriber") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    h.bus.createTopic(root, "plan", BusTopicKind.owned).mustSucceed();
    auto worker = h.bus.register("w-1", BusRole.worker, WeakAddress.init,
            ["plan"], "worker").mustSucceed();
    h.bus.register("w-2", BusRole.worker, WeakAddress.init, ["plan"], "worker").mustSucceed();

    auto payload = JSONValue(["text": JSONValue("go")]);

    // Only the owner speaks on an owned topic, and the refusal names the owner.
    auto denied = h.bus.publish(worker, "plan", payload).mustRefuse("a non-owner must be refused");
    assert(denied.code == BusError.not_permitted, formatRefusal(denied));
    assert(denied.detail.canFind("plan") && denied.detail.canFind("root"),
            "the refusal names the topic and its owner: " ~ denied.detail);
    assert(h.bus.log().length() == 0 && h.bus.nextId_ == 1,
            "a refused publish records no traffic and allocates no id");
    assert(h.bus.registry_["w-1"].attachmentBuffer.length == 0,
            "a refused publish delivers nothing");

    // A name the namespace does not hold is unknown, and it costs no id either.
    auto unknown = h.bus.publish(root, "nowhere", payload)
        .mustRefuse("an unknown topic must be refused");
    assert(unknown.code == BusError.unknown_topic, formatRefusal(unknown));
    assert(unknown.detail.canFind("nowhere"), "the refusal names the topic: " ~ unknown.detail);
    assert(h.bus.nextId_ == 1, "the refused publish allocated no id");

    // A refused publish is entered in the refusal log with its code, sender, topic as attempted and size: a bus that only logs success cannot explain a stuck system.
    auto refusals = h.bus.log().refusals();
    assert(refusals.length == 2, "both refusals are recorded: " ~ refusals.length.to!string);
    assert(refusals[0].seq == 1 && refusals[1].seq == 2, "the refusal log owns its own sequence");
    assert(refusals[0].code == BusError.not_permitted, "a non-owner publish is refused");
    assert(refusals[0].kind == BusKind.notice, "the attempted kind is recorded");
    assert(refusals[0].from == "w-1", "the sender is recorded: " ~ refusals[0].from);
    assert(refusals[0].to.match!((ParticipantTarget target) => false,
            (TopicTarget target) => target.topic == "plan"), "the topic is recorded as attempted");
    assert(refusals[0].dataBytes == dataBytes(payload), "and the size the sender offered");
    assert(refusals[1].code == BusError.unknown_topic && refusals[1].from == "root",
            "the second refusal keeps its own sender and code");
    assert(refusals[1].to.match!((ParticipantTarget target) => false,
            (TopicTarget target) => target.topic == "nowhere"),
            "the unknown name is recorded as attempted");

    // The owner speaks: one accepted message and one identical item per subscriber.
    auto id = h.bus.publish(root, "plan", payload).mustSucceed("the owner must be able to publish");
    assert(id == 1, "the first accepted message is id 1, got " ~ id.to!string);
    auto entry = h.bus.log().since(0)[0];
    assert(entry.kind == BusKind.notice, "a publish is a notice");
    assert(entry.from.id == "root", "the bus stamps the sender: " ~ entry.from.id);
    assert(entry.to.match!((ParticipantTarget target) => false,
            (TopicTarget target) => target.topic == "plan"),
            "the envelope is addressed to the topic");
    assert(entry.dataBytes == dataBytes(payload), "the accepted size is recorded");

    foreach (subscriber; ["w-1", "w-2"]) {
        auto item = onlyItem(h.bus.registry_[subscriber].attachmentBuffer, subscriber);
        assert(item.id == id && item.kind == BusKind.notice, "the item carries the id and the kind");
        assert(item.from.id == "root", "the item carries the stamped sender");
        assert(item.data == payload, "the item carries the payload");
        assert(item.replyId == 0, "a notice carries no replyId");
        assert(item.request == BusEnvelope.init, "a notice carries no request envelope");
    }
    assert(h.bus.registry_["root"].attachmentBuffer.length == 0,
            "the publisher subscribes to nothing");
    assert(h.sink.count() == 0, "the delivery seam is not the topic half's");
}

@("a subscriber that publishes to its own topic does not receive its own message") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["plan"], "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, ["plan"], "worker").mustSucceed();
    auto payload = JSONValue(["text": JSONValue("go")]);

    // `plan` came from root's own grant, so root is its creator and a subscriber.
    assert(h.bus.topics_["plan"].subscribers == ["root", "w-1"], "both are subscribers");
    h.bus.publish(root, "plan", payload).mustSucceed("a shared topic accepts any publisher");
    assert(h.bus.registry_["root"].attachmentBuffer.length == 0,
            "no self-delivery: the publisher does not receive its own message");
    auto item = onlyItem(h.bus.registry_["w-1"].attachmentBuffer, "the other subscriber");
    assert(item.data == payload, "the other subscriber still receives it");
    assert(h.bus.log().length() == 1, "the message is accepted once");
}

@("unsubscribe drops one subscriber, and a shared topic outlives it until its creator is gone") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["plan"], "root").mustSucceed();
    auto worker = h.bus.register("w-1", BusRole.worker, WeakAddress.init,
            ["plan"], "worker").mustSucceed();
    assert(h.bus.topics_["plan"].subscribers == ["root", "w-1"], "both start subscribed");

    h.bus.unsubscribe(worker, "plan").mustBeOk("dropping a held capability succeeds");
    assert(h.bus.topics_["plan"].subscribers == ["root"], "exactly one subscriber was removed");
    assert(h.bus.registry_["w-1"].subscriptions.length == 0, "the record no longer lists the name");
    assert(h.bus.log().diagnostics().length == 0,
            "a shared topic with a registered creator survives");
    h.bus.unsubscribe(worker, "plan").mustBeOk("dropping it again is a no-op");
    assert(h.bus.topics_["plan"].subscribers == ["root"],
            "a no-op unsubscribe removes nothing else");

    // The creator's own unsubscribe empties the list, and the topic still survives: the creator's record is what the second half of the removal rule reads.
    h.bus.unsubscribe(root, "plan").mustBeOk("the creator may drop its own subscription");
    assert(h.bus.topics_["plan"].subscribers.length == 0, "no subscriber is left");
    assert("plan" in h.bus.topics_,
            "a shared topic outlives its last subscriber while its creator is registered");
    assert(h.bus.log().diagnostics().length == 0, "nothing was removed, so nothing was recorded");

    // The creator's exit is the second event the rule is defined on: with no subscriber left the topic goes in the same handler, and its removal is recorded before the exit itself.
    h.bus.deregister("root", "user_stop").mustBeOk();
    assert(h.bus.topics_.length == 0, "the topic went with its creator");
    h.bus.unsubscribe(worker, "plan")
        .mustBeOk("an unsubscribe that drops nothing is still a no-op");
    assert(h.bus.topics_.length == 0, "and the no-op changes nothing");
    auto diagnostics = h.bus.log().diagnostics();
    assert(diagnostics.length == 2, "a removal and an exit: " ~ diagnostics.length.to!string);
    assert(diagnostics[0].kind == BusDiagnosticKind.topicRemoved, "the diagnostic is the removal");
    assert(diagnostics[0].detail == "plan",
            "the diagnostic names the topic: " ~ diagnostics[0].detail);
    assert(diagnostics[$ - 1].kind == BusDiagnosticKind.agentExited, "then the creator's exit");

    // A removed name is unknown to a publisher; a name that never existed is not an error.
    auto unknown = h.bus.publish(worker, "plan", JSONValue.init)
        .mustRefuse("a removed topic is unknown");
    assert(unknown.code == BusError.unknown_topic, formatRefusal(unknown));
    h.bus.unsubscribe(worker, "never_created")
        .mustBeOk("a name that never existed is not an error");
}

@("removeTopic_ tells the subscribers it strands, and a removed topic still takes bus events") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    h.bus.createTopic(root, "plan", BusTopicKind.owned).mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, ["plan"], "worker").mustSucceed();
    h.bus.register("w-2", BusRole.worker, WeakAddress.init, ["plan"], "worker").mustSucceed();

    // The owned-topic arm of the rule belongs to the exit path (`deregister`). This covers what the helper does to the subscribers and the log.
    h.bus.removeTopic_("plan");

    auto diagnostics = h.bus.log().diagnostics();
    assert(diagnostics.length == 2, "the creation and the removal are both recorded");
    assert(diagnostics[0].kind == BusDiagnosticKind.topicCreated, "the first was the creation");
    assert(diagnostics[$ - 1].kind == BusDiagnosticKind.topicRemoved, "the last is the removal");
    assert(!("plan" in h.bus.topics_), "the name is gone");
    auto entry = h.bus.log().since(0)[0];
    assert(entry.kind == BusKind.event, "a removal event is an event");
    assert(entry.from.id == "bus" && entry.from.role == BusRole.observer, "the bus stamps itself");
    foreach (subscriber; ["w-1", "w-2"]) {
        auto item = onlyItem(h.bus.registry_[subscriber].attachmentBuffer, subscriber);
        assert(item.id == entry.id, "one event, one id for every subscriber");
        assert(item.kind == BusKind.event, "the item is an event");
        assert(item.data == JSONValue([
            "op": JSONValue("topic_removed"),
            "topic": JSONValue("plan")
        ]), "the event says which topic went away");
    }

    // A publisher of a removed topic is refused. The bus's own event to the same name is recorded and discarded instead (the bus cannot refuse itself).
    auto unknown = h.bus.publish(root, "plan", JSONValue.init)
        .mustRefuse("a removed topic is unknown to a publisher");
    assert(unknown.code == BusError.unknown_topic, formatRefusal(unknown));
    h.bus.publishEvent("plan", JSONValue(["op": JSONValue("agent_exited")]));
    auto recorded = h.bus.log().since(entry.id);
    assert(recorded.length == 1, "the event was recorded: " ~ recorded.length.to!string);
    assert(recorded[0].kind == BusKind.event, "the entry is an event");
    assert(h.bus.registry_["w-1"].attachmentBuffer.length == 1,
            "nothing was delivered for a topic that no longer exists");

    // A name whose only subscriber left is gone with it: the exit drops the id from every subscriber list, so `handOver_` is never asked about a record that no longer exists, and the removal that follows is a no-op on a missing name.
    h.bus.register("w-3", BusRole.worker, WeakAddress.init, ["ghost"], "worker").mustSucceed();
    h.bus.deregister("w-3", "user_stop").mustBeOk();
    assert(!("ghost" in h.bus.topics_),
            "the exit took the id out of the list and the topic with it");
    h.bus.removeTopic_("ghost");
    assert(!("ghost" in h.bus.topics_), "removing a name that is gone is a no-op");
}

@("publishEvent reaches every subscriber of a live topic and is never refused") unittest {
    auto h = makeHarness();
    h.bus.register("root", BusRole.supervisor, WeakAddress.init, ["agents"], "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, ["agents"], "worker").mustSucceed();

    h.bus.publishEvent("agents", JSONValue([
        "op": JSONValue("agent_exited"),
        "agentId": JSONValue("w-9")
    ]));
    auto entry = h.bus.log().since(0)[0];
    assert(entry.kind == BusKind.event, "a bus event is an event");
    assert(entry.from.id == "bus" && entry.from.role == BusRole.observer,
            "the bus stamps itself as the sender");
    // The bus is not a participant, so no self-delivery rule applies to it: every subscriber receives the event, including the root that would be excluded if it had published it.
    foreach (subscriber; ["root", "w-1"])
        assert(onlyItem(h.bus.registry_[subscriber].attachmentBuffer,
                subscriber).id == entry.id, "every subscriber receives the same event");
    assert(h.bus.log().length() == 1, "one event, one accepted entry");
    assert(h.sink.count() == 0, "delivery is still the seam's");
}

@("topics() lists every live topic sorted by name, with its kind, owner and subscriber count") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["agents"], "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, ["agents"], "worker").mustSucceed();
    h.bus.createTopic(root, "plan", BusTopicKind.owned).mustSucceed();

    auto listed = h.bus.topics();
    assert(listed.length == 2, "one row per live topic: " ~ listed.length.to!string);
    assert(listed[0].name == "agents" && listed[1].name == "plan", "the listing is sorted by name");
    auto agents = topicNamed(listed, "agents");
    assert(agents.kind == BusTopicKind.shared_, "the grant created a shared topic");
    assert(agents.owner.length == 0, "a shared topic has no owner");
    assert(agents.subscriberCount == 2, "both participants are counted");
    auto plan = topicNamed(listed, "plan");
    assert(plan.kind == BusTopicKind.owned, "the created topic is owned");
    assert(plan.owner == "root", "the owner is listed: " ~ plan.owner);
    assert(plan.subscriberCount == 0, "creation subscribes nobody");

    // Copies: the record is the truth, the returned array is the caller's.
    listed[0].subscriberCount = 99;
    listed ~= BusTopicInfo(name: "extra", kind: BusTopicKind.shared_);
    auto fresh = h.bus.topics();
    assert(fresh.length == 2, "appending to the returned array changes nothing");
    assert(topicNamed(fresh, "agents").subscriberCount == 2,
            "mutating a returned row changes nothing");
}

@("publish measures the payload and the session, and the exact size is accepted") unittest {
    auto payload = JSONValue(["text": JSONValue("0123456789")]);
    const exact = cast(long) dataBytes(payload);

    // The boundary belongs to the accepted side: `bytes > cap` is the refusal.
    auto roomy = makeHarness(busConf(64, exact));
    auto roomyToken = roomy.bus.register("root", BusRole.supervisor,
            WeakAddress.init, ["plan"], "root").mustSucceed();
    roomy.bus.publish(roomyToken, "plan", payload)
        .mustSucceed("a payload of exactly the limit must be accepted");
    assert(roomy.bus.log().length() == 1, "the accepted publish is recorded");

    auto tight = makeHarness(busConf(64, exact - 1));
    auto tightToken = tight.bus.register("root", BusRole.supervisor,
            WeakAddress.init, ["plan"], "root").mustSucceed();
    auto tooLarge = tight.bus.publish(tightToken, "plan", payload)
        .mustRefuse("one byte over the limit must be refused");
    assert(tooLarge.code == BusError.too_large, formatRefusal(tooLarge));
    assert(tooLarge.detail.canFind(exact.to!string) && tooLarge.detail.canFind((exact - 1)
            .to!string), "the refusal names the size and the limit: " ~ tooLarge.detail);
    assert(tight.bus.log().length() == 0, "the refused publish is not accepted traffic");
    auto tooLargeRefusal = tight.bus.log().refusals();
    assert(tooLargeRefusal.length == 1, "the size refusal is recorded");
    assert(tooLargeRefusal[0].code == BusError.too_large && tooLargeRefusal[0].dataBytes == cast(int) exact,
            "the refusal entry keeps the size that was refused");

    // The session cap counts accepted messages, so the refusal comes after the cap is reached.
    auto capped = makeHarness(busConf(64, 16_384, 2));
    auto cappedToken = capped.bus.register("root", BusRole.supervisor,
            WeakAddress.init, ["plan"], "root").mustSucceed();
    capped.bus.publish(cappedToken, "plan", payload).mustSucceed();
    capped.bus.publish(cappedToken, "plan", payload).mustSucceed();
    auto full = capped.bus.publish(cappedToken, "plan", payload)
        .mustRefuse("the session cap must refuse a third message");
    assert(full.code == BusError.session_full, formatRefusal(full));
    assert(full.detail == "the session cap of 2 messages is reached",
            "the refusal sentence is pinned: " ~ full.detail);
    assert(capped.bus.log().length() == 2, "the refused publish is not accepted traffic");
    assert(capped.bus.nextId_ == 3, "and it allocated no id");
    auto fullRefusal = capped.bus.log().refusals();
    assert(fullRefusal.length == 1 && fullRefusal[0].code == BusError.session_full,
            "the session refusal is recorded too");
    assert(fullRefusal[0].seq == 1, "the refusal sequence is the refusal log's own");
}

@("a grant with an unusable name is refused before anything is granted") unittest {
    auto h = makeHarness();

    // The bad name is the second one, so a check that ran while granting would already have created `tasks` and subscribed the id by the time it refused.
    auto nameless = h.bus.register("w-1", BusRole.worker, WeakAddress.init,
            ["tasks", ""], "worker").mustRefuse("an empty grant name must be refused");
    assert(nameless.code == BusError.not_permitted, formatRefusal(nameless));
    assert(nameless.detail.canFind("must not be empty"),
            "the refusal says what is wrong: " ~ nameless.detail);
    assert(!("w-1" in h.bus.registry_), "the refused registration registered nobody");
    assert(h.bus.byToken_.length == 0, "and minted no token");
    assert(h.bus.topics_.length == 0, "and created nothing, not even the usable name before it");

    auto tooLong = h.bus.register("w-1", BusRole.worker, WeakAddress.init,
            [replicate("a", h.bus.maxTopicLength_ + 1)], "worker").mustRefuse(
            "an over-long grant name must be refused");
    assert(tooLong.code == BusError.not_permitted, formatRefusal(tooLong));
    assert(tooLong.detail.canFind("too long"), "the refusal says what is wrong: " ~ tooLong.detail);
    assert(h.bus.topics_.length == 0, "the over-long grant created nothing");

    // The guard rejects the name, not the grant: the same registration works once the name fits.
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, ["tasks"],
            "worker").mustSucceed("a usable grant still registers");
    assert(h.bus.topics_["tasks"].subscribers == ["w-1"], "and subscribes the participant");
}

@("any registered participant may publish to a shared topic it was never granted") unittest {
    auto h = makeHarness();
    h.bus.register("root", BusRole.supervisor, WeakAddress.init, ["plan"], "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, ["plan"], "worker").mustSucceed();
    auto outsider = h.bus.register("w-2", BusRole.observer, WeakAddress.init,
            null, "observer").mustSucceed();

    // A shared topic has no owner, so authority cannot depend on the subscription either.
    auto payload = JSONValue(["text": JSONValue("go")]);
    assert(h.bus.publish(outsider, "plan", payload)
            .mustSucceed("a shared topic accepts any participant") == 1);
    assert(h.bus.registry_["w-2"].subscriptions.length == 0,
            "the publisher was never granted the topic");
    assert(h.bus.log().length() == 1, "the publish is accepted once");
    assert(onlyItem(h.bus.registry_["root"].attachmentBuffer, "root")
            .data == payload, "a subscriber receives it");
    assert(onlyItem(h.bus.registry_["w-1"].attachmentBuffer, "w-1")
            .data == payload, "the other subscriber too");
    assert(h.bus.registry_["w-2"].attachmentBuffer.length == 0,
            "and the publisher still does not receive its own message");
}

@("a live topic with no subscribers accepts and discards, for a publisher and for the bus") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    h.bus.createTopic(root, "quiet", BusTopicKind.owned).mustSucceed();

    // A channel nobody listens to is not an error: only a removed topic is `unknown_topic`.
    auto payload = JSONValue(["a": JSONValue(1)]);
    assert(h.bus.publish(root, "quiet", payload).mustSucceed("no subscriber is not a refusal") == 1);
    h.bus.publishEvent("quiet", JSONValue(["op": JSONValue("agent_exited")]));

    auto entries = h.bus.log().since(0);
    assert(entries.length == 2, "both are recorded: " ~ entries.length.to!string);
    assert(entries[0].kind == BusKind.notice, "the publish was accepted as a notice");
    assert(entries[1].kind == BusKind.event, "the event was accepted as an event");
    assert(h.bus.topics_["quiet"].subscribers.length == 0, "delivering subscribed nobody");
    assert(h.sink.count() == 0, "and nothing was handed over");
}

@("pauseAll addresses every other participant that has an endpoint and leaves the caller unpaused") unittest {
    auto rootEndpoint = makeAddress();
    auto firstEndpoint = makeAddress();
    auto secondEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed("the root registers");
    h.bus.register("w-1", BusRole.worker, firstEndpoint.weakRef, null, "worker").mustSucceed();
    h.bus.register("w-2", BusRole.worker, secondEndpoint.weakRef, null, "worker").mustSucceed();
    // A participant that never attached has never run: there is nothing to stop, so it is neither addressed nor waited for.
    h.bus.register("w-3", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();

    const callerBefore = stateOf(h.bus, "root");
    assert(callerBefore == "idle", "a fresh attached participant is idle: " ~ callerBefore);

    auto sweep = h.bus.pauseAll(rootToken).mustSucceed("a supervisor may pause the session");
    assert(sweep.addressed == 2,
            "the two attached workers are addressed: " ~ sweep.addressed.to!string);
    assert(sweep.sweepId == 1, "the first sweep of a session is numbered 1");
    assert(h.pauses.count() == 2,
            "one busPause per addressed participant: " ~ h.pauses.count().to!string);
    assert(h.pauses.addressed(firstEndpoint.weakRef)
            && h.pauses.addressed(secondEndpoint.weakRef), "the pause names the workers' endpoints");
    assert(!h.pauses.addressed(rootEndpoint.weakRef),
            "the caller is exempt, so it is never addressed");
    assert(h.pauses.sweeps() == [1UL, 1UL], "both calls name the sweep that was started");

    assert(h.bus.sweep_.inProgress, "the sweep is in progress until the last ack");
    assert(h.bus.sweep_.awaitingAck.length == 2, "two acks are outstanding");
    assert("w-3" !in h.bus.sweep_.awaitingAck, "an endpoint-less participant is not waited for");

    assert(stateOf(h.bus, "w-1") == "paused", "a sweep member reads paused");
    assert(stateOf(h.bus, "w-2") == "paused", "a sweep member reads paused");
    assert(stateOf(h.bus, "root") == callerBefore, "the caller is not paused by its own sweep");
    assert(h.deliveries.count() == 0,
            "starting a sweep tells nobody anything: the pause is its own channel, not bus traffic");

    // Pausing a session that is already paused is not an error: the running sweep is reported back and a second one is not started, so no participant is told to stop twice.
    auto again = h.bus.pauseAll(rootToken).mustSucceed("an already halted session is not an error");
    assert(again.addressed == 0 && again.sweepId == sweep.sweepId,
            "the sweep in progress is reported, not restarted");
    assert(h.pauses.count() == 2, "and nobody is addressed a second time");
    assert(h.bus.log().diagnostics().length == 1, "and no second sweep is recorded");
}

@("the last ack completes the sweep, publishes one system_paused, and a late ack changes nothing") unittest {
    auto rootEndpoint = makeAddress();
    auto firstEndpoint = makeAddress();
    auto secondEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed();
    auto firstToken = h.bus.register("w-1", BusRole.worker,
            firstEndpoint.weakRef, null, "worker").mustSucceed();
    auto secondToken = h.bus.register("w-2", BusRole.worker,
            secondEndpoint.weakRef, null, "worker").mustSucceed();

    auto sweep = h.bus.pauseAll(rootToken).mustSucceed();
    assert(sweep.addressed == 2, "both workers are addressed");

    h.bus.pauseAck(firstToken, sweep.sweepId);
    assert(h.bus.sweep_.inProgress, "one ack of two does not complete the sweep");
    assert(h.bus.sweep_.awaitingAck.length == 1, "the acked member is no longer waited for");
    assert(stateOf(h.bus, "w-1") == "paused", "an acked member is still paused: the pause holds it");
    assert(h.deliveries.count() == 0, "no event before the barrier is down");

    h.bus.pauseAck(secondToken, sweep.sweepId);
    assert(!h.bus.sweep_.inProgress, "the last ack completes the sweep");
    assert(h.bus.sweep_.awaitingAck.length == 0, "and leaves nobody waiting");
    assert(deliveredOps(h.deliveries, rootEndpoint.weakRef) == ["system_paused"],
            "exactly one system_paused event");
    assert(deliveredCount(h.deliveries, rootEndpoint.weakRef) == 1,
            "and the caller is the one subscriber that is told");
    assert(stateOf(h.bus, "w-1") == "paused",
            "an acked member has stopped, and the pause still holds it until it is released");

    // The barrier is recorded twice - started, completed - and its event is accepted traffic.
    auto diagnostics = h.bus.log().diagnostics();
    assert(diagnostics.length == 2, "two diagnostics: " ~ diagnostics.length.to!string);
    assert(diagnostics[0].kind == BusDiagnosticKind.sweepStarted, "the sweep was started");
    assert(diagnostics[0].detail == "1", "and named its id: " ~ diagnostics[0].detail);
    assert(diagnostics[$ - 1].kind == BusDiagnosticKind.sweepCompleted, "and then completed");
    assert(h.bus.log().length() == 1, "the event is the only accepted message");

    // An ack beyond the last one finds no sweep in progress: it is ignored, not an error.
    h.bus.pauseAck(firstToken, sweep.sweepId);
    assert(deliveredCount(h.deliveries, rootEndpoint.weakRef) == 1,
            "an ack beyond the last one changes nothing");
    assert(!h.bus.sweep_.inProgress, "and cannot reopen a finished sweep");
    assert(h.bus.log().length() == 1, "nor publish a second event");
}

@("a completed pause stays live until it is released, and the release tells every member") unittest {
    auto rootEndpoint = makeAddress();
    auto firstEndpoint = makeAddress();
    auto secondEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed();
    auto firstToken = h.bus.register("w-1", BusRole.worker,
            firstEndpoint.weakRef, null, "worker").mustSucceed();
    auto secondToken = h.bus.register("w-2", BusRole.worker,
            secondEndpoint.weakRef, null, "worker").mustSucceed();

    auto sweep = h.bus.pauseAll(rootToken).mustSucceed();
    h.bus.pauseAck(firstToken, sweep.sweepId);
    h.bus.pauseAck(secondToken, sweep.sweepId);
    assert(!h.bus.sweep_.inProgress && h.bus.sweep_.announced,
            "the barrier is down, the pause is not");

    // A member that acked has stopped. It has not been released. This is the state a supervisor resumes from, and reporting `idle` here would say the session is running when it is not.
    assert(stateOf(h.bus, "w-1") == "paused" && stateOf(h.bus, "w-2") == "paused",
            "a completed pause still reports its members as paused");
    assert(stateOf(h.bus, "root") == "idle", "the pauser is never held by its own pause");

    h.bus.resumeAll(rootToken).mustBeOk("the pauser releases its own pause");
    assert(deliveredOps(h.deliveries, rootEndpoint.weakRef) == [
        "system_paused", "system_resumed"
    ], "one event each way");
    assert(h.resumes.count() == 2, "one release per member: " ~ h.resumes.count().to!string);
    assert(h.resumes.addressed(firstEndpoint.weakRef) && h.resumes.addressed(secondEndpoint.weakRef),
            "the release names the endpoints that were told to stop");
    assert(stateOf(h.bus, "w-1") == "idle" && stateOf(h.bus, "w-2") == "idle",
            "and the members are free to run again");

    // Idempotent: a second release has nothing to lift, so it neither publishes nor egresses.
    h.bus.resumeAll(rootToken).mustBeOk("releasing a running session is success");
    assert(h.resumes.count() == 2, "nobody is released twice");
    assert(deliveredOps(h.deliveries, rootEndpoint.weakRef) == [
        "system_paused", "system_resumed"
    ], "and no second event");
}

@("a participant that registers after the barrier joins the live pause and is told to stop") unittest {
    auto rootEndpoint = makeAddress();
    auto firstEndpoint = makeAddress();
    auto newcomerEndpoint = makeAddress();
    auto lateEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed();
    auto firstToken = h.bus.register("w-1", BusRole.worker,
            firstEndpoint.weakRef, null, "worker").mustSucceed();

    auto sweep = h.bus.pauseAll(rootToken).mustSucceed();
    h.bus.pauseAck(firstToken, sweep.sweepId);
    assert(h.bus.sweep_.announced && !h.bus.sweep_.inProgress, "the pause outlived the barrier");

    // The race rule does not end at the barrier: an agent created while the session is paused must not start running.
    h.bus.register("w-2", BusRole.worker, newcomerEndpoint.weakRef, null, "worker").mustSucceed();
    assert(h.pauses.addressed(newcomerEndpoint.weakRef), "the newcomer is told to stop");
    assert(stateOf(h.bus, "w-2") == "paused", "and reads paused");

    // One that registers without an endpoint has never run, so it joins nothing until it attaches.
    auto lateToken = h.bus.register("w-3", BusRole.worker, WeakAddress.init,
            null, "worker").mustSucceed();
    assert(stateOf(h.bus, "w-3") == "starting", "an endpoint-less participant is not held");
    h.bus.attach(lateToken, lateEndpoint.weakRef).mustBeOk("its endpoint arrives while paused");
    assert(h.pauses.addressed(lateEndpoint.weakRef) && stateOf(h.bus,
            "w-3") == "paused", "attaching joins the live pause");

    assert(deliveredOps(h.deliveries, rootEndpoint.weakRef) == ["system_paused"],
            "no second system_paused for a newcomer");

    h.bus.resumeAll(rootToken).mustBeOk();
    assert(h.resumes.addressed(firstEndpoint.weakRef) && h.resumes.addressed(
            newcomerEndpoint.weakRef) && h.resumes.addressed(lateEndpoint.weakRef),
            "every member is released");
}

@("a member that leaves during a live pause is not resumed") unittest {
    auto rootEndpoint = makeAddress();
    auto firstEndpoint = makeAddress();
    auto secondEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed();
    auto firstToken = h.bus.register("w-1", BusRole.worker,
            firstEndpoint.weakRef, null, "worker").mustSucceed();
    auto secondToken = h.bus.register("w-2", BusRole.worker,
            secondEndpoint.weakRef, null, "worker").mustSucceed();

    auto sweep = h.bus.pauseAll(rootToken).mustSucceed();
    h.bus.pauseAck(firstToken, sweep.sweepId);
    h.bus.pauseAck(secondToken, sweep.sweepId);

    // The member that leaves is gone, so the release must not name its endpoint any more.
    h.bus.deregister("w-2", "actor_down").mustBeOk("the exit succeeds");
    h.bus.resumeAll(rootToken).mustBeOk("the pause is released");
    assert(h.resumes.addressed(firstEndpoint.weakRef), "the surviving member is released");
    assert(!h.resumes.addressed(secondEndpoint.weakRef), "the departed member is not");
    assert(h.resumes.count() == 1,
            "one release for one live member: " ~ h.resumes.count().to!string);
    assert(deliveredOps(h.deliveries, rootEndpoint.weakRef) == [
        "system_paused", "agent_exited", "system_resumed"
    ], "the exit is recorded before the release");
}

@("the pauser's exit after the barrier releases the pause it started") unittest {
    auto rootEndpoint = makeAddress();
    auto workerEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, null, "root").mustSucceed();
    auto workerToken = h.bus.register("w-1", BusRole.worker,
            workerEndpoint.weakRef, ["agents"], "worker").mustSucceed();

    auto sweep = h.bus.pauseAll(rootToken).mustSucceed();
    h.bus.pauseAck(workerToken, sweep.sweepId);
    assert(h.bus.sweep_.announced, "the pause is live");

    // The capability that started the pause is gone, so the hold has no owner: the members were told to stop and now have to be told to run again.
    h.bus.deregister("root", "actor_down").mustBeOk("the pauser's exit succeeds");
    assert(!h.bus.pauseLive_(), "the pause goes with the capability that started it");
    assert(h.resumes.addressed(workerEndpoint.weakRef), "the member is released");
    assert(deliveredOps(h.deliveries, workerEndpoint.weakRef) == [
        "system_paused", "agent_exited", "system_resumed"
    ], "the pause, then the exit, then the release");
}

@("a sweep with no other participants completes inside the call") unittest {
    auto rootEndpoint = makeAddress();
    auto workerEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed();

    auto sweep = h.bus.pauseAll(rootToken).mustSucceed("the caller is the only participant");
    assert(sweep.addressed == 0, "nobody was addressed: " ~ sweep.addressed.to!string);
    assert(!h.bus.sweep_.inProgress, "the barrier was already down when the call returned");
    assert(h.pauses.count() == 0, "and no busPause was egressed");
    assert(deliveredOps(h.deliveries, rootEndpoint.weakRef) == ["system_paused"],
            "the event exists when the call returns");
    assert(h.bus.sweep_.announced, "and the pause it announced is still in force");

    // With nobody to stop the release still pairs the event and egresses nothing.
    h.bus.resumeAll(rootToken).mustBeOk("a pause with no members is still released");
    assert(deliveredOps(h.deliveries, rootEndpoint.weakRef) == [
        "system_paused", "system_resumed"
    ], "one event each way, even with no members");
    assert(h.resumes.count() == 0, "and nobody is told to run again");

    // The pause sink is optional for a body with nothing to stop: the body-only harness is a legal composition as long as its membership is empty, which is what the ctor's default is for.
    auto bare = makeHarness();
    auto bareToken = bare.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed();
    auto bareSweep = bare.bus.pauseAll(bareToken).mustSucceed("a sinkless body still sweeps");
    assert(bareSweep.addressed == 0, "it has nobody to address: " ~ bareSweep.addressed.to!string);
    assert(!bare.bus.sweep_.inProgress, "so its sweep completes inside the call");
    assert(deliveredOps(bare.sink, rootEndpoint.weakRef) == ["system_paused"],
            "and says so to its subscribers");

    // The composition error the guard exists for: a member to stop and no sink to tell it.
    // The body would report a member it never addressed and no barrier it started could complete, so a debug build refuses the call outright rather than hand back an `addressed` nobody can act on.
    version (assert) {
        auto sinkless = makeHarness();
        auto chairToken = sinkless.bus.register("chair", BusRole.supervisor,
                WeakAddress.init, null, "root").mustSucceed();
        sinkless.bus.register("w-1", BusRole.worker, workerEndpoint.weakRef,
                null, "worker").mustSucceed();
        bool refused;
        try
            sinkless.bus.pauseAll(chairToken);
        catch (AssertError)
            refused = true;
        assert(refused, "a body with a member and no pause sink must refuse to sweep");
        assert(!sinkless.bus.sweep_.inProgress, "and the refused call leaves no sweep behind");
    }
}

@("a participant that becomes reachable during a sweep is told to stop, in register and in attach") unittest {
    auto rootEndpoint = makeAddress();
    auto firstEndpoint = makeAddress();
    auto secondEndpoint = makeAddress();
    auto thirdEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed();
    auto firstToken = h.bus.register("w-1", BusRole.worker,
            firstEndpoint.weakRef, null, "worker").mustSucceed();
    auto sweep = h.bus.pauseAll(rootToken).mustSucceed();
    assert(sweep.addressed == 1 && h.pauses.count() == 1, "the session holds one worker to stop");

    // A participant that appears mid-sweep is reached inside `register`, so there is no window in which it runs unobserved.
    auto secondToken = h.bus.register("w-2", BusRole.worker, secondEndpoint.weakRef,
            null, "worker").mustSucceed("a registration during the sweep is normal");
    assert(h.pauses.count() == 2, "the new participant was told to stop");
    assert(h.pauses.addressed(secondEndpoint.weakRef), "at its own endpoint");
    assert("w-2" in h.bus.sweep_.awaitingAck, "and it is waited for");

    // One that has no endpoint yet joins nothing - there is nothing to stop - and `attach` repeats the arm when the endpoint appears, which is the second half of the same rule.
    auto thirdToken = h.bus.register("w-3", BusRole.worker, WeakAddress.init, null, "worker")
        .mustSucceed("a registration without an endpoint is the normal start order");
    assert("w-3" !in h.bus.sweep_.awaitingAck, "an endpoint-less registration joins no sweep");
    assert(h.pauses.count() == 2, "and is not addressed");
    h.bus.attach(thirdToken, thirdEndpoint.weakRef).mustBeOk("its endpoint arrives mid-sweep");
    assert("w-3" in h.bus.sweep_.awaitingAck, "the participant joins the sweep with its endpoint");
    assert(h.pauses.addressed(thirdEndpoint.weakRef), "and is told to stop at once");

    // The barrier is the members it has, not the members it started with.
    h.bus.pauseAck(firstToken, sweep.sweepId);
    h.bus.pauseAck(secondToken, sweep.sweepId);
    assert(h.bus.sweep_.inProgress, "a member that has not acked keeps the sweep open");
    h.bus.pauseAck(thirdToken, sweep.sweepId);
    assert(!h.bus.sweep_.inProgress, "the last member's ack completes the sweep");
    assert(deliveredOps(h.deliveries,
            rootEndpoint.weakRef) == ["system_paused"], "one event for one sweep");
}

@("a participant that dies mid-sweep resolves its ack, so the barrier still completes") unittest {
    auto rootEndpoint = makeAddress();
    auto firstEndpoint = makeAddress();
    auto secondEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed();
    auto firstToken = h.bus.register("w-1", BusRole.worker,
            firstEndpoint.weakRef, null, "worker").mustSucceed();
    h.bus.register("w-2", BusRole.worker, secondEndpoint.weakRef, null, "worker").mustSucceed();

    auto sweep = h.bus.pauseAll(rootToken).mustSucceed();
    assert(sweep.addressed == 2, "both workers are members of the sweep");
    h.bus.pauseAck(firstToken, sweep.sweepId);
    assert(h.bus.sweep_.inProgress, "one of the two has acked");

    // The second member leaves instead of acking. Its exit is terminal, so the ack is not owed any more - a barrier that waited for it would wait for an id the registry cannot name.
    h.bus.deregister("w-2", "actor_down").mustBeOk("the exit succeeds");
    assert(!h.bus.sweep_.inProgress, "the exit completes the barrier");
    assert(h.bus.sweep_.awaitingAck.length == 0, "and nobody is waited for any more");
    assert(deliveredOps(h.deliveries, rootEndpoint.weakRef) == [
        "agent_exited", "system_paused"
    ], "the exit is recorded first, then the barrier it resolved");
}

@("a sweep cannot outlive its pauser, and an id that comes back is not the pauser") unittest {
    auto rootEndpoint = makeAddress();
    auto firstEndpoint = makeAddress();
    auto secondEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed();
    // The observer of the lift is a participant that stays: the pauser is about to leave.
    h.bus.register("w-1", BusRole.worker, firstEndpoint.weakRef, ["agents"],
            "worker").mustSucceed();
    auto sweep = h.bus.pauseAll(rootToken).mustSucceed();
    assert(sweep.addressed == 1 && h.bus.sweep_.inProgress, "the sweep waits for the worker");

    // The pauser leaves while the sweep is open: the barrier has no owner any more, and a member that was told to stop needs the lift that lets it run again - otherwise the session stays paused behind an id the registry cannot name.
    h.bus.deregister("root", "actor_down").mustBeOk("the pauser's exit succeeds");
    assert(!h.bus.sweep_.inProgress, "the sweep goes with the capability that started it");
    assert(h.bus.sweep_.awaitingAck.length == 0, "and it waits for nobody");
    assert(deliveredOps(h.deliveries, firstEndpoint.weakRef) == [
        "agent_exited", "system_resumed"
    ], "the session is told the exit first, then that the hold is lifted");

    // The exemption is the pauser's capability, not its name. Seeded rather than driven, because the exit above is exactly what keeps a live sweep from having a dead caller: this is the state a name-keyed exemption misreads - a sweep whose pauser serial belongs to somebody else while the caller's name is back in the registry as a different participant.
    h.bus.sweep_ = SweepState(inProgress: true, sweepId: 9, callerSerial: h.bus
            .registry_["w-1"].token.serial);
    h.bus.register("root", BusRole.worker, secondEndpoint.weakRef, null,
            "worker").mustSucceed("the id comes back as a new participant");
    assert("root" in h.bus.sweep_.awaitingAck, "an id that comes back joins the sweep");
    assert(h.pauses.addressed(secondEndpoint.weakRef), "and is told to stop, unlike the pauser");
    assert(h.pauses.count() == 2, "one pause for the worker, one for the newcomer");

    // The seed's pauser serial belongs to the worker, which was never added to `members`, so it reads idle. The newcomer was added by `sweepStop_`, so it reads paused.
    // The report follows membership: the exemption itself is structural (there is no name in the state to compare).
    assert(stateOf(h.bus, "w-1") == "idle",
            "the participant the seed names as the pauser is not held");
    assert(stateOf(h.bus, "root") == "paused", "an id that came back is held");
}

@("pausing while a participant holds an outstanding request is allowed and changes nothing") unittest {
    auto workerEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            WeakAddress.init, ["agents"], "root").mustSucceed();
    auto workerToken = h.bus.register("w-1", BusRole.worker,
            workerEndpoint.weakRef, null, "worker").mustSucceed();
    seedRequest(h.bus, 7, "root", "w-1");

    // A stalled request is the pauser's cost to own: the pause is not refused, and nothing in the protocol touches the replyId table.
    auto sweep = h.bus.pauseAll(rootToken).mustSucceed("a held request does not refuse a pause");
    assert(sweep.addressed == 1, "the worker is a member of the sweep");
    assert(h.bus.outstandingHeld("root") == 1 && h.bus.outstandingOwed("w-1") == 1,
            "the request is outstanding on both sides");

    h.bus.pauseAck(workerToken, sweep.sweepId);
    assert(!h.bus.sweep_.inProgress, "the barrier completes");
    assert(h.bus.outstandingHeld("root") == 1, "the stalled request is still held after the pause");
    assert(h.bus.outstanding_.length == 1, "exactly the one request, still open");
}

@("a sweep's caller is exempt from its own sweep, even when its endpoint arrives mid-sweep") unittest {
    auto rootEndpoint = makeAddress();
    auto workerEndpoint = makeAddress();

    auto h = makePauseHarness();
    // The caller needs no endpoint to halt the session: a supervisor may pause before it is reachable, which is the normal start order.
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            WeakAddress.init, null, "root").mustSucceed();
    auto workerToken = h.bus.register("w-1", BusRole.worker,
            workerEndpoint.weakRef, null, "worker").mustSucceed();
    auto sweep = h.bus.pauseAll(rootToken).mustSucceed("the caller may be unattached");
    assert(sweep.addressed == 1, "the worker is the sweep's only member");

    // Its endpoint arrives while the sweep waits: it is the caller, so it is neither stopped nor waited for - a sweep that waited for its own caller could never complete.
    h.bus.attach(rootToken, rootEndpoint.weakRef).mustBeOk("the caller attaches mid-sweep");
    assert("root" !in h.bus.sweep_.awaitingAck, "the caller never joins its own sweep");
    assert(!h.pauses.addressed(rootEndpoint.weakRef), "and is never told to stop");
    assert(h.pauses.count() == 1, "only the worker was addressed");

    h.bus.pauseAck(workerToken, sweep.sweepId);
    assert(!h.bus.sweep_.inProgress, "the worker's ack is the whole barrier");
}

@("an ack carrying an earlier sweep id is ignored, so the current sweep waits for its own acks") unittest {
    auto rootEndpoint = makeAddress();
    auto workerEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed();
    auto workerToken = h.bus.register("w-1", BusRole.worker,
            workerEndpoint.weakRef, null, "worker").mustSucceed();

    auto first = h.bus.pauseAll(rootToken).mustSucceed();
    assert(first.sweepId == 1, "the first sweep of a session is numbered 1");
    h.bus.pauseAck(workerToken, first.sweepId);
    assert(!h.bus.sweep_.inProgress, "the first sweep completed");

    // The completed pause is still in force, so it is released before the session is paused again.
    h.bus.resumeAll(rootToken).mustBeOk("the first pause is released before the next one");

    auto second = h.bus.pauseAll(rootToken).mustSucceed("the session can be paused again");
    assert(second.sweepId == 2, "a new sweep gets its own id: " ~ second.sweepId.to!string);
    assert(second.addressed == 1, "and addresses the one worker again");

    h.bus.pauseAck(workerToken, first.sweepId); // a late ack for the sweep that is already over
    assert(h.bus.sweep_.inProgress, "a stale ack must not complete the current sweep");
    assert(h.bus.sweep_.awaitingAck.length == 1, "and must not shrink it");
    assert(deliveredOps(h.deliveries, rootEndpoint.weakRef) == [
        "system_paused", "system_resumed"
    ], "and publishes nothing");

    h.bus.pauseAck(workerToken, second.sweepId);
    assert(!h.bus.sweep_.inProgress, "the current sweep's own ack completes it");
    assert(deliveredOps(h.deliveries, rootEndpoint.weakRef) == [
        "system_paused", "system_resumed", "system_paused"
    ], "one event per completed sweep, and one release between them");
}

@("only a supervisor may pause and resume the session") unittest {
    auto rootEndpoint = makeAddress();
    auto workerEndpoint = makeAddress();
    auto observerEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, null, "root").mustSucceed();
    auto workerToken = h.bus.register("w-1", BusRole.worker,
            workerEndpoint.weakRef, null, "worker").mustSucceed();
    auto observerToken = h.bus.register("o-1", BusRole.observer,
            observerEndpoint.weakRef, null, "observer").mustSucceed();

    // One authority, one name: both halves of control are refused for the two other roles, each refusal names that one role and its own half - the two details differ by the verb, so a copy-paste between them must show.
    auto workerPaused = h.bus.pauseAll(workerToken).mustRefuse("a worker may not halt the session");
    assert(workerPaused.code == BusError.not_permitted, formatRefusal(workerPaused));
    assert(workerPaused.detail.canFind("only a supervisor may pause the session"),
            "the worker's pause refusal names the role and the half: " ~ workerPaused.detail);

    auto workerResumed = h.bus.resumeAll(workerToken)
        .outcomeRefusal("a worker may not resume the session either");
    assert(workerResumed.code == BusError.not_permitted, formatRefusal(workerResumed));
    assert(workerResumed.detail.canFind("only a supervisor may resume the session"),
            "the worker's resume refusal names the role and the half: " ~ workerResumed.detail);

    auto observerPaused = h.bus.pauseAll(observerToken)
        .mustRefuse("an observer may not halt the session");
    assert(observerPaused.code == BusError.not_permitted, formatRefusal(observerPaused));
    assert(observerPaused.detail.canFind("only a supervisor may pause the session"),
            "the observer's pause refusal names the role and the half: " ~ observerPaused.detail);

    auto observerResumed = h.bus.resumeAll(observerToken)
        .outcomeRefusal("an observer may not resume the session either");
    assert(observerResumed.code == BusError.not_permitted, formatRefusal(observerResumed));
    assert(observerResumed.detail.canFind("only a supervisor may resume the session"),
            "the observer's resume refusal names the role and the half: " ~ observerResumed.detail);

    assert(!h.bus.sweep_.inProgress, "a refused pause starts no sweep");
    assert(h.pauses.count() == 0, "and addresses nobody");

    // A token that names nobody is a capability that no longer exists: `not_permitted`, never `unknown_recipient`, so a token cannot probe the registry.
    auto strangerRefused = h.bus.pauseAll(ClientToken(9_999))
        .mustRefuse("a token that names nobody is refused");
    assert(strangerRefused.code == BusError.not_permitted, formatRefusal(strangerRefused));

    // A label is display, not authority: the duty never travels as a role. The root may register with `label: "orchestrator"` and the log still shows it. A worker carrying the same label holds no control.
    auto labelledToken = h.bus.register("w-9", BusRole.worker, WeakAddress.init,
            null, "orchestrator").mustSucceed("a label is cosmetic, never a role");
    auto labelledPaused = h.bus.pauseAll(labelledToken)
        .mustRefuse("a label confers no control over the session");
    assert(labelledPaused.code == BusError.not_permitted, formatRefusal(labelledPaused));
    auto labelledResumed = h.bus.resumeAll(labelledToken)
        .outcomeRefusal("a label confers no control over the release either");
    assert(labelledResumed.code == BusError.not_permitted, formatRefusal(labelledResumed));

    auto sweep = h.bus.pauseAll(rootToken).mustSucceed("a supervisor may pause the session");
    assert(sweep.addressed == 2,
            "every other attached participant is addressed: " ~ sweep.addressed.to!string);
    assert(!h.pauses.addressed(rootEndpoint.weakRef),
            "and the supervisor is exempt from its own sweep");
    h.bus.resumeAll(rootToken).mustBeOk("a supervisor may resume the session");
}

@(
        "resumeAll lifts the hold for every participant, publishes one system_resumed and wakes every member") unittest {
    auto rootEndpoint = makeAddress();
    auto firstEndpoint = makeAddress();
    auto secondEndpoint = makeAddress();

    auto h = makePauseHarness();
    auto rootToken = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed();
    auto firstToken = h.bus.register("w-1", BusRole.worker,
            firstEndpoint.weakRef, null, "worker").mustSucceed();
    h.bus.register("w-2", BusRole.worker, secondEndpoint.weakRef, null, "worker").mustSucceed();

    auto sweep = h.bus.pauseAll(rootToken).mustSucceed();
    assert(stateOf(h.bus, "w-1") == "paused", "the sweep holds the workers");
    assert(h.deliveries.count() == 0, "a sweep in progress has published nothing");

    h.bus.resumeAll(rootToken).mustBeOk("a supervisor may resume the session");
    assert(!h.bus.sweep_.inProgress, "the hold is lifted");
    assert(h.bus.sweep_.awaitingAck.length == 0, "and nobody is waited for any more");
    assert(stateOf(h.bus, "w-1") == "idle" && stateOf(h.bus, "w-2") == "idle",
            "the hold is lifted, so the members are no longer paused");
    assert(deliveredOps(h.deliveries, rootEndpoint.weakRef) == [
        "system_resumed"
    ], "one lifecycle event and nothing else");
    assert(h.resumes.count() == 2, "and every member is woken: " ~ h.resumes.count().to!string);
    assert(h.resumes.addressed(firstEndpoint.weakRef) && h.resumes.addressed(secondEndpoint.weakRef),
            "the release names the endpoints that were told to stop");
    assert(deliveredCount(h.deliveries, firstEndpoint.weakRef) == 0
            && deliveredCount(h.deliveries, secondEndpoint.weakRef) == 0,
            "the wake is not a delivery: each starts a run from its own pending list");

    // A swept member's ack arrives after the resume: the sweep it names is gone, so nothing happens.
    h.bus.pauseAck(firstToken, sweep.sweepId);
    assert(deliveredCount(h.deliveries, rootEndpoint.weakRef) == 1,
            "a late ack after a resume changes nothing");

    // A resume with nothing to lift is success and appends nothing.
    const entriesBefore = h.bus.log().length();
    const diagnosticsBefore = h.bus.log().diagnostics().length;
    h.bus.resumeAll(rootToken).mustBeOk("resuming a running session is success");
    assert(h.bus.log().length() == entriesBefore, "an idempotent resume is not traffic");
    assert(h.bus.log().diagnostics().length == diagnosticsBefore, "and is not a diagnostic");
    assert(deliveredOps(h.deliveries, rootEndpoint.weakRef) == [
        "system_resumed"
    ], "and publishes no second event");
}

@("send returns consecutive ids and records a notice, and an unknown recipient costs no id") unittest {
    auto h = makeHarness();
    auto sender = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    auto payload = JSONValue(["text": JSONValue("hello")]);

    assert(h.bus.send(sender, "w-1", payload)
            .mustSucceed("a known id accepts a notice") == 1, "the first accepted message is id 1");
    auto entries = h.bus.log().since(0);
    assert(entries.length == 1, "one entry per accepted envelope: " ~ entries.length.to!string);
    assert(entries[0].kind == BusKind.notice, "a send is a notice");
    assert(entries[0].from.id == "root" && entries[0].from.role == BusRole.supervisor,
            "the bus stamps the sender and its registry role");
    assert(entries[0].to.match!((ParticipantTarget target) => target.id == "w-1",
            (TopicTarget target) => false), "the notice is addressed to the participant");
    assert(entries[0].replyId == 0, "a notice carries no replyId");
    assert(entries[0].dataBytes == dataBytes(payload), "the accepted size is recorded");
    auto item = onlyItem(h.bus.registry_["w-1"].attachmentBuffer, "the recipient");
    assert(item.id == 1 && item.kind == BusKind.notice, "the item carries the id and the kind");
    assert(item.from.id == "root" && item.data == payload, "and the stamped sender and payload");
    assert(item.replyId == 0 && item.request == BusEnvelope.init,
            "a notice carries neither a replyId nor a request envelope");
    assert(h.bus.outstanding_.length == 0, "a notice opens no outstanding entry");

    // An id nobody registered is refused before the id is allocated: the next accepted send is still 2, so a typo cannot punch a hole in the id sequence.
    auto unknown = h.bus.send(sender, "w-9", payload).mustRefuse("an unknown id must be refused");
    assert(unknown.code == BusError.unknown_recipient, formatRefusal(unknown));
    assert(unknown.detail == "no participant with id 'w-9'",
            "the refusal sentence is pinned: " ~ unknown.detail);
    assert(h.bus.log().length() == 1 && h.bus.nextId_ == 2, "the refused send allocated no id");
    assert(h.bus.registry_["w-1"].attachmentBuffer.length == 1, "and delivered nothing");
    auto refusal = h.bus.log().refusals();
    assert(refusal.length == 1, "the refused send is recorded: " ~ refusal.length.to!string);
    assert(refusal[0].kind == BusKind.notice
            && refusal[0].code == BusError.unknown_recipient, "with its attempted kind and code");
    assert(refusal[0].from == "root", "its sender: " ~ refusal[0].from);
    assert(refusal[0].to.match!((ParticipantTarget target) => target.id == "w-9",
            (TopicTarget target) => false), "its target as attempted");
    assert(refusal[0].dataBytes == dataBytes(payload), "and the size it offered");

    assert(h.bus.send(sender, "w-1", payload)
            .mustSucceed("the next accepted send") == 2, "the refused send consumed no id");
}

@("ask holds an outstanding replyId and the reply item carries the whole request envelope") unittest {
    auto rootEndpoint = makeAddress();
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, null, "root").mustSucceed();
    auto worker = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();

    auto asked = JSONValue(["task": JSONValue("lint")]);
    auto requestId = h.bus.ask(root, "w-1", asked, BusWake.all)
        .mustSucceed("a request to a participant that holds nothing is accepted");
    assert(requestId == 1, "the first accepted message is id 1");
    assert(h.bus.outstanding_.length == 1, "the request is an outstanding entry");
    assert(h.bus.outstandingHeld("root") == 1 && h.bus.outstandingOwed("w-1") == 1,
            "held by the requester, owed by the responder");
    assert(stateOf(h.bus, "root") == "waiting",
            "the requester is waiting: " ~ stateOf(h.bus, "root"));
    assert(h.bus.wakePolicy_["root"] == BusWake.all, "the policy is stored for the requester");

    auto entry = h.bus.log().since(0)[0];
    assert(entry.kind == BusKind.request, "an ask is a request");
    assert(entry.replyId == 0, "a request carries no replyId");
    assert(entry.dataBytes == dataBytes(asked), "the request size is recorded");
    auto requestItem = onlyItem(h.bus.registry_["w-1"].attachmentBuffer, "the responder");
    assert(requestItem.id == requestId && requestItem.kind == BusKind.request,
            "the responder gets the request item");
    assert(requestItem.replyId == 0 && requestItem.request == BusEnvelope.init,
            "with no replyId and no carried request envelope");

    auto answered = JSONValue(["ok": JSONValue(true)]);
    h.bus.reply(worker, requestId, answered).mustBeOk("the responder may answer");
    assert(h.bus.outstanding_.length == 0, "the reply closes the replyId");
    assert(h.bus.outstandingHeld("root") == 0, "and the requester's blackout is lifted");
    assert(stateOf(h.bus, "root") == "idle",
            "the requester reads idle again: " ~ stateOf(h.bus, "root"));
    assert(h.bus.registry_["w-1"].attachmentBuffer.length == 1, "the responder gets no reply copy");
    assert(h.sink.count() == 1, "the reply goes out through the delivery sink: one hand-over");

    auto replyEntry = h.bus.log().since(requestId)[0];
    assert(replyEntry.kind == BusKind.reply && replyEntry.replyId == requestId,
            "the reply is recorded against the request");
    assert(replyEntry.dataBytes == dataBytes(answered), "with its own size");
    auto replyItem = onlyItem(h.sink.batches()[0].items, "the requester");
    assert(replyItem.kind == BusKind.reply && replyItem.replyId == requestId,
            "the item names the request it answers: " ~ replyItem.replyId.to!string);
    assert(replyItem.data == answered, "and carries the reply's own payload");
    assert(replyItem.request.id == requestId, "the whole original request rides along");
    assert(replyItem.request.data == asked, "with the payload that was asked");
    assert(replyItem.request.from.id == "root"
            && replyItem.request.kind == BusKind.request, "and its stamped sender and kind");

    // A second request replaces the stored policy with the policy of its most recent ask.
    auto secondId = h.bus.ask(root, "w-1", asked, BusWake.any).mustSucceed("a second request");
    assert(secondId == 3, "the reply consumed id 2, so the next accepted message is id 3");
    assert(h.bus.wakePolicy_["root"] == BusWake.any, "the policy follows the most recent ask");
}

@("a request cycle a->b->c->a is refused at the closing edge with would_deadlock") unittest {
    auto h = makeHarness();
    auto a = h.bus.register("a", BusRole.worker, WeakAddress.init, null, "a").mustSucceed();
    auto b = h.bus.register("b", BusRole.worker, WeakAddress.init, null, "b").mustSucceed();
    auto c = h.bus.register("c", BusRole.worker, WeakAddress.init, null, "c").mustSucceed();
    auto data = JSONValue(["x": JSONValue(1)]);

    assert(h.bus.ask(a, "b", data, BusWake.all).mustSucceed("a -> b: b holds nothing") == 1,
            "the first edge of the cycle is accepted");
    assert(h.bus.ask(b, "c", data, BusWake.all)
            .mustSucceed("b -> c: c holds nothing") == 2, "the second edge is accepted");
    auto closing = h.bus.ask(c, "a", data, BusWake.all)
        .mustRefuse("c -> a closes the cycle and must be refused");
    assert(closing.code == BusError.would_deadlock, formatRefusal(closing));
    assert(closing.detail == "'a' is waiting for a reply and cannot be asked",
            "the refusal sentence is pinned: " ~ closing.detail);
    assert(h.bus.log().length() == 2 && h.bus.nextId_ == 3,
            "the refused ask allocated no id and recorded no accepted entry");
    assert(h.bus.outstanding_.length == 2, "only the two accepted requests are open");
    assert(h.bus.registry_["a"].attachmentBuffer.length == 0,
            "and nothing was handed to the holder");

    // The refusal comes from the outstanding-set check: once a's request is answered the same edge is accepted. Deleting that check is the mutation this row is named for.
    h.bus.reply(b, 1, data).mustBeOk("b answers a, emptying a's held set");
    assert(h.bus.ask(c, "a", data, BusWake.all).mustSucceed("a holds nothing now") == 4,
            "the same edge is accepted once the holder's set is empty");

    auto refusals = h.bus.log().refusals();
    assert(refusals.length == 1 && refusals[0].code == BusError.would_deadlock,
            "the refused ask is recorded with its code");
    assert(refusals[0].kind == BusKind.request && refusals[0].from == "c",
            "and its attempted kind and sender");
    assert(refusals[0].to.match!((ParticipantTarget target) => target.id == "a",
            (TopicTarget target) => false), "and the holder it could not ask");
}

@(
        "a reply from a non-responder is refused and leaves the request open, and the responder answers once") unittest {
    auto rootEndpoint = makeAddress();
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, null, "root").mustSucceed();
    auto w1 = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    auto w2 = h.bus.register("w-2", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    auto data = JSONValue(["task": JSONValue("lint")]);

    auto requestId = h.bus.ask(root, "w-1", data, BusWake.all).mustSucceed();
    assert(stateOf(h.bus, "root") == "waiting", "the requester waits for its answer");

    // Only the request's responder may answer it: a neighbour's reply is refused and changes nothing - the request stays open and the requester stays in blackout.
    auto wrong = h.bus.reply(w2, requestId, data).outcomeRefusal("only the responder may answer");
    assert(wrong.code == BusError.not_permitted, formatRefusal(wrong));
    assert(wrong.detail == "request 1 is addressed to 'w-1'",
            "the refusal sentence is pinned: " ~ wrong.detail);
    assert(h.bus.pendingFor("root").length == 1, "the request is still open");
    assert(h.bus.outstandingHeld("root") == 1 && stateOf(h.bus,
            "root") == "waiting", "and the requester is still waiting");
    assert(h.bus.registry_["root"].attachmentBuffer.length == 0, "nobody was handed anything");
    auto refusals = h.bus.log().refusals();
    assert(refusals.length == 1 && refusals[0].code == BusError.not_permitted,
            "the refused reply is recorded with its code");
    assert(refusals[0].kind == BusKind.reply && refusals[0].from == "w-2",
            "with its attempted kind and sender");
    assert(refusals[0].to.match!((ParticipantTarget target) => target.id == "root",
            (TopicTarget target) => false), "and the requester the reply would have reached");

    h.bus.reply(w1, requestId, data).mustBeOk("the responder answers its request");
    assert(h.bus.outstanding_.length == 0, "the request is closed");
    assert(stateOf(h.bus, "root") == "idle",
            "and the requester is cleared: " ~ stateOf(h.bus, "root"));

    // A reply to a closed replyId is not_permitted too - never a duplicate error.
    auto again = h.bus.reply(w1, requestId, data)
        .outcomeRefusal("a closed request cannot be answered");
    assert(again.code == BusError.not_permitted, formatRefusal(again));
    assert(again.detail == "no open request with id 1 for you",
            "the refusal sentence is pinned: " ~ again.detail);
    assert(h.bus.log().length() == 2, "the refused second reply recorded no accepted entry");
}

@("too_large refuses one byte over maxDataBytes, and the exact size is accepted") unittest {
    auto payload = JSONValue(["text": JSONValue("0123456789")]);
    const exact = cast(long) dataBytes(payload);

    // The boundary belongs to the accepted side: `bytes > cap` is the refusal.
    auto roomy = makeHarness(busConf(64, exact));
    auto roomyToken = roomy.bus.register("root", BusRole.supervisor,
            WeakAddress.init, null, "root").mustSucceed();
    roomy.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    roomy.bus.send(roomyToken, "w-1", payload)
        .mustSucceed("a payload of exactly the limit must be accepted");
    assert(roomy.bus.log().length() == 1, "the accepted send is recorded");

    auto tight = makeHarness(busConf(64, exact - 1));
    auto tightToken = tight.bus.register("root", BusRole.supervisor,
            WeakAddress.init, null, "root").mustSucceed();
    tight.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    auto tooLarge = tight.bus.send(tightToken, "w-1", payload)
        .mustRefuse("one byte over the limit must be refused");
    assert(tooLarge.code == BusError.too_large, formatRefusal(tooLarge));
    assert(tooLarge.detail == "data is " ~ exact.to!string ~ " bytes, the limit is " ~ (exact - 1)
            .to!string, "the refusal sentence is pinned: " ~ tooLarge.detail);
    assert(tight.bus.log().length() == 0 && tight.bus.nextId_ == 1,
            "the refused send is not accepted traffic and allocates no id");
    assert(tight.bus.registry_["w-1"].attachmentBuffer.length == 0, "and delivers nothing");
    auto refusal = tight.bus.log().refusals();
    assert(refusal.length == 1 && refusal[0].code == BusError.too_large,
            "the size refusal is recorded");
    assert(refusal[0].kind == BusKind.notice && refusal[0].from == "root"
            && refusal[0].dataBytes == cast(int) exact, "with its sender and the refused size");

    // Every send path pays the same cap, and the size is decided before the recipient lookup: an oversized ask to an id nobody registered is still too_large.
    auto asked = tight.bus.ask(tightToken, "w-9", payload, BusWake.all)
        .mustRefuse("an oversized ask is refused");
    assert(asked.code == BusError.too_large, formatRefusal(asked));

    auto small = JSONValue(["ok": JSONValue(true)]);
    const smallBytes = cast(long) dataBytes(small);
    auto smallBus = makeHarness(busConf(64, smallBytes));
    auto smallRoot = smallBus.bus.register("root", BusRole.supervisor,
            WeakAddress.init, null, "root").mustSucceed();
    auto smallWorker = smallBus.bus.register("w-1", BusRole.worker,
            WeakAddress.init, null, "worker").mustSucceed();
    auto id = smallBus.bus.ask(smallRoot, "w-1", small, BusWake.all)
        .mustSucceed("a payload of exactly the cap is accepted by ask too");
    auto replyTooLarge = smallBus.bus.reply(smallWorker, id, payload)
        .outcomeRefusal("an oversized reply is refused");
    assert(replyTooLarge.code == BusError.too_large, formatRefusal(replyTooLarge));
    assert(smallBus.bus.outstanding_.length == 1, "and the request stays open");
}

@("session_full refuses at maxMessagesPerSession accepted messages, and 0 is unlimited") unittest {
    auto data = JSONValue(["n": JSONValue(1)]);
    auto h = makeHarness(busConf(64, 16_384, 2));
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();

    assert(h.bus.send(root, "w-1", data).mustSucceed("the first message fits") == 1,
            "the first accepted message is id 1");
    assert(h.bus.send(root, "w-1", data).mustSucceed("the second message fits") == 2,
            "the second accepted message is id 2");
    auto full = h.bus.send(root, "w-1", data)
        .mustRefuse("the session cap must refuse a third message");
    assert(full.code == BusError.session_full, formatRefusal(full));
    assert(full.detail == "the session cap of 2 messages is reached",
            "the refusal sentence is pinned: " ~ full.detail);
    assert(h.bus.log().length() == 2 && h.bus.nextId_ == 3,
            "the refused send is not accepted traffic and allocates no id");
    auto fullAsk = h.bus.ask(root, "w-1", data, BusWake.all)
        .mustRefuse("the cap applies to a request as well");
    assert(fullAsk.code == BusError.session_full, formatRefusal(fullAsk));
    auto refused = h.bus.log().refusals();
    assert(refused.length == 2 && refused[0].code == BusError.session_full
            && refused[1].code == BusError.session_full, "both refusals are recorded");
    assert(refused[0].kind == BusKind.notice
            && refused[1].kind == BusKind.request, "each with its attempted kind");
    assert(refused[0].seq == 1 && refused[1].seq == 2, "the refusal sequence is the log's own");

    // 0 = unlimited: 200 accepted messages in a row, with no refusal.
    auto unlimited = makeHarness(busConf(64, 16_384, 0));
    auto free = unlimited.bus.register("root", BusRole.supervisor,
            WeakAddress.init, null, "root").mustSucceed();
    unlimited.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    foreach (i; 1 .. 201)
        assert(unlimited.bus.send(free, "w-1", data).mustSucceed("0 is unlimited") == i,
                "message " ~ i.to!string ~ " must be accepted");
    assert(unlimited.bus.log().length() == 200, "all 200 accepted messages are in the log");
    assert(unlimited.bus.log().refusals().length == 0, "and none was refused");
}

@("recipient_stopped refuses a send to a participant whose stopping is set") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    auto data = JSONValue(["a": JSONValue(1)]);

    // `stopping` is set only inside the exit handler, which finishes in the same call. The flag is the state the send paths read, so it is set here to reach that arm.
    h.bus.registry_["w-1"].stopping = true;

    auto refused = h.bus.send(root, "w-1", data).mustRefuse("a stopping recipient takes no notice");
    assert(refused.code == BusError.recipient_stopped, formatRefusal(refused));
    assert(refused.detail == "'w-1' is stopping",
            "the refusal sentence is pinned: " ~ refused.detail);
    assert(h.bus.log().length() == 0 && h.bus.nextId_ == 1,
            "nothing is allocated, recorded or delivered");
    assert(h.bus.registry_["w-1"].attachmentBuffer.length == 0,
            "the stopping record queues nothing");

    auto asked = h.bus.ask(root, "w-1", data, BusWake.all).mustRefuse("a request is refused too");
    assert(asked.code == BusError.recipient_stopped, formatRefusal(asked));
    assert(h.bus.outstanding_.length == 0, "no outstanding entry is left behind");
    auto refusals = h.bus.log().refusals();
    assert(refusals.length == 2 && refusals[0].kind == BusKind.notice
            && refusals[1].kind == BusKind.request, "both attempts are recorded with their kinds");
    assert(refusals[0].code == BusError.recipient_stopped
            && refusals[1].code == BusError.recipient_stopped, "and with the refusing code");

    // A stopping sender is refused before its target is even looked at.
    h.bus.registry_["root"].stopping = true;
    auto self = h.bus.send(root, "w-9", data).mustRefuse("a stopping sender may not send");
    assert(self.code == BusError.not_permitted, formatRefusal(self));
    assert(self.detail == "you are stopping", "the refusal sentence is pinned: " ~ self.detail);
}

@("pendingFor reports both sides of the outstanding table, each with the original envelope") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    auto w2 = h.bus.register("w-2", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();

    // A participant can only be asked while it holds nothing, so reaching one that holds and owes at once means asking it first and then having it ask someone.
    auto owed = JSONValue(["task": JSONValue("check")]);
    auto asked = JSONValue(["task": JSONValue("lint")]);
    const owedId = h.bus.ask(w2, "root", owed, BusWake.all).mustSucceed("w-2 asks root");
    const heldId = h.bus.ask(root, "w-1", asked, BusWake.all).mustSucceed("root asks w-1");

    auto pending = h.bus.pendingFor("root");
    assert(pending.length == 2, "root is on both sides: " ~ pending.length.to!string);
    assert(pending[0].replyId == owedId && pending[0].owedByMe, "first the request it must answer");
    assert(pending[0].request.id == owedId && pending[0].request.data == owed,
            "carrying the original envelope it received");
    assert(pending[1].replyId == heldId && !pending[1].owedByMe,
            "then the request it sent and awaits");
    assert(pending[1].request.id == heldId && pending[1].request.data == asked,
            "carrying the original envelope it sent");

    // The other side of each request sees the opposite flag.
    auto w1Pending = h.bus.pendingFor("w-1");
    assert(w1Pending.length == 1 && w1Pending[0].owedByMe
            && w1Pending[0].replyId == heldId, "the responder owes the answer");
    auto w2Pending = h.bus.pendingFor("w-2");
    assert(w2Pending.length == 1 && !w2Pending[0].owedByMe
            && w2Pending[0].replyId == owedId, "the requester awaits one");

    // A query, not a mutation: the report is a copy and changes nothing.
    pending[0].owedByMe = false;
    assert(h.bus.pendingFor("root")[0].owedByMe, "mutating the report changes nothing");
    assert(h.bus.outstanding_.length == 2, "and the table is untouched");
    assert(h.bus.pendingFor("nobody").length == 0, "an unknown id holds and owes nothing");
    assert(h.bus.pendingFor("root").length == 2, "and asking again reports the same two");
}

@("describePending is empty when nothing is open, for an idle token and an unknown one") unittest {
    auto h = makeHarness();
    auto token = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    assert(h.bus.describePending(token) == "", "an idle participant has no open request");
    assert(h.bus.describePending(ClientToken()) == "",
            "a token that resolves to nobody renders the empty text");
    assert(h.bus.outstanding_.length == 0, "a query, not a mutation: nothing was filed");
}

@(
        "describePending renders the waiting block from the responder's side and the owed block from the requester's") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    auto w1 = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();

    const asked = JSONValue(["task": JSONValue("lint")]);
    const replyId = h.bus.ask(root, "w-1", asked, BusWake.all).mustSucceed("root asks w-1");

    // The reply root awaits comes from w-1, so w-1 is the counterparty the line names - and the role after the id is the responder's, read from the registry because the envelope names only its sender.
    const expected = "[SYSTEM MESSAGE - NOT USER INPUT]\n" ~ "You are waiting for replies to 1 request:\n"
        ~ "- request id=" ~ replyId.to!string ~ " from w-1 (worker): {\"task\":\"lint\"}";
    const text = h.bus.describePending(root);
    assert(text == expected, "the exact waiting block: [" ~ text ~ "]");

    // The same request from the responder's side: the requester is named and the payload is the one it received. The exact match is also the no-leak check: an address, a token serial or any other state would break the text.
    const expectedOwed = "[SYSTEM MESSAGE - NOT USER INPUT]\n"
        ~ "You still owe answers to 1 request:\n" ~ "- request id="
        ~ replyId.to!string ~ " from root (supervisor), received as:" ~ " {\"task\":\"lint\"}";
    const owed = h.bus.describePending(w1);
    assert(owed == expectedOwed, "the exact owed block: [" ~ owed ~ "]");

    assert(h.bus.outstanding_.length == 1, "a query, not a mutation: the request is still open");
    assert(h.bus.pendingFor("root").length == 1, "and the report is unchanged");
}

@("describePending renders both blocks in order with one blank line and the payload as JSON") unittest {
    import std.algorithm : canFind;
    import std.array : split;

    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    auto w1 = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    auto w2 = h.bus.register("w-2", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();

    // Both of root's owed asks go out before root's own ask, because the deadlock rule refuses a request to a participant that holds one - the same order the pendingFor test reaches both sides with.
    const checkId = h.bus.ask(w2, "root", JSONValue(["task": JSONValue("check")]),
            BusWake.all).mustSucceed("w-2 asks root");
    const raggedId = h.bus.ask(w2, "root", JSONValue([
        "task": JSONValue("line\nquote\"x\"")
    ]), BusWake.all).mustSucceed("the second payload carries a newline and a quote");
    const heldId = h.bus.ask(root, "w-1", JSONValue(["task": JSONValue("lint")]),
            BusWake.all).mustSucceed("root asks w-1");

    const text = h.bus.describePending(root);
    const expected = "[SYSTEM MESSAGE - NOT USER INPUT]\n"
        ~ "You are waiting for replies to 1 request:\n" ~ "- request id="
        ~ heldId.to!string ~ " from w-1 (worker): {\"task\":\"lint\"}\n" ~ "\n"
        ~ "You still owe answers to 2 requests:\n" ~ "- request id=" ~ checkId
            .to!string ~ " from w-2 (worker), received as:"
            ~ " {\"task\":\"check\"}\n" ~ "- request id=" ~ raggedId.to!string
            ~ " from w-2 (worker), received as:" ~ " {\"task\":\"line\\nquote\\\"x\\\"\"}";
    assert(text == expected, "the exact both-blocks text: [" ~ text ~ "]");
    assert(text.split('\n').length == 7, "one blank line between the blocks, and the payload's"
            ~ " newline stayed escaped: " ~ text.split('\n').length.to!string ~ " lines");
    assert(text.canFind("quote\\\"x\\\""), "the quote is escaped, not raw: " ~ text);

    // The plural the count decrees, on both sides: root owes two, w-2 awaits two.
    assert(text.canFind("You still owe answers to 2 requests:"), "the count noun declines: " ~ text);
    assert(h.bus.describePending(w2).canFind("You are waiting for replies to 2 requests:"),
            "and so does the waiting block");
}

@("a participant cannot send or ask itself: the timer is the one sanctioned self-address") unittest {
    auto h = makeHarness();
    auto a = h.bus.register("a", BusRole.worker, WeakAddress.init, null, "a").mustSucceed();
    auto b = h.bus.register("b", BusRole.worker, WeakAddress.init, null, "b").mustSucceed();
    auto data = JSONValue(["x": JSONValue(1)]);

    auto sent = h.bus.send(a, "a", data).mustRefuse("a self-send is refused");
    assert(sent.code == BusError.not_permitted, formatRefusal(sent));
    assert(sent.detail == "a participant cannot send to itself",
            "the refusal sentence is pinned: " ~ sent.detail);
    assert(h.bus.log().length() == 0 && h.bus.nextId_ == 1,
            "a refused self-send allocates no id and delivers nothing");
    assert(h.bus.registry_["a"].attachmentBuffer.length == 0,
            "and the sender's own buffer stays empty");

    auto asked = h.bus.ask(a, "a", data, BusWake.all).mustRefuse("a self-ask is refused");
    assert(asked.code == BusError.not_permitted, formatRefusal(asked));
    assert(asked.detail == "a participant cannot ask itself",
            "the refusal sentence is pinned: " ~ asked.detail);
    assert(h.bus.outstanding_.length == 0, "no self request is filed");
    assert(h.bus.outstandingHeld("a") == 0 && h.bus.outstandingOwed("a") == 0,
            "so nobody holds or owes a replyId");
    assert(h.bus.log().length() == 0 && h.bus.nextId_ == 1, "the refused self-ask allocated no id");

    // A refused self-address leaves the participant askable by everyone else and out of blackout.
    assert(h.bus.ask(b, "a", data, BusWake.all)
            .mustSucceed("a is still askable") == 1, "another participant can still ask it");

    // The two attempts are recorded in the refusal log, with their attempted kind and target.
    auto refusals = h.bus.log().refusals();
    assert(refusals.length == 2 && refusals[0].kind == BusKind.notice
            && refusals[1].kind == BusKind.request,
            "both self refusals are recorded with their kinds");
    assert(refusals[0].code == BusError.not_permitted
            && refusals[1].code == BusError.not_permitted, "and their code");
    assert(refusals[1].to.match!((ParticipantTarget target) => target.id == "a",
            (TopicTarget target) => false), "the target is the sender itself, as attempted");
}

@("the wake policy dies with the capability that stored it") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    h.bus.ask(root, "w-1", JSONValue(["n": JSONValue(1)]), BusWake.any)
        .mustSucceed("the request stores the policy");
    assert(h.bus.wakePolicy_["root"] == BusWake.any, "the policy is stored for the requester");

    h.bus.deregister("root", "user_stop").mustBeOk("the requester exits");
    assert("root" !in h.bus.wakePolicy_, "the policy belongs to the capability that left");

    // An id that comes back is a new participant and inherits no old policy.
    h.bus.register("root", BusRole.worker, WeakAddress.init, null, "root").mustSucceed();
    assert("root" !in h.bus.wakePolicy_, "a returning id inherits no policy");
}

@(
        "a participant with no endpoint buffers three notices, and attach flushes them as one batch in id order") unittest {
    auto endpoint = makeAddress();
    auto h = makeHarness();
    auto sender = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    auto late = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();

    JSONValue[] payloads;
    foreach (n; 0 .. 3)
        payloads ~= JSONValue(["n": JSONValue(n)]);
    foreach (n; 0 .. 3)
        assert(h.bus.send(sender, "w-1", payloads[n]).mustSucceed() == n + 1,
                "the notice is accepted and numbered");

    assert(h.sink.count() == 0, "an unattached participant's envelopes never reach the sink");
    assert(h.bus.registry_["w-1"].attachmentBuffer.length == 3,
            "all three wait in the attachment buffer");

    h.bus.attach(late, endpoint.weakRef).mustBeOk("the endpoint arrives");
    assert(h.sink.count() == 1, "the flush is one hand-over: " ~ h.sink.count().to!string);
    assert(h.sink.endpoints()[0].toHash == endpoint.weakRef.toHash, "to the endpoint that attached");
    auto batch = h.sink.batches()[0];
    assert(batch.items.length == 3, "the whole buffer rides in one batch");
    foreach (i, item; batch.items) {
        assert(item.id == i + 1, "ids are in order: " ~ item.id.to!string);
        assert(item.kind == BusKind.notice, "each item keeps its kind");
        assert(item.from.id == "root" && item.from.role == BusRole.supervisor,
                "and its stamped sender");
        assert(item.data == payloads[i], "and its own payload");
    }
    assert(h.bus.registry_["w-1"].attachmentBuffer.length == 0, "the flush clears the buffer");
    assert(h.bus.log().delivered(1) && h.bus.log().delivered(3),
            "the flush records the deliveries in the log's index");
}

@("an attached participant gets one delivery per accepted envelope, and nothing is held") unittest {
    auto endpoint = makeAddress();
    auto h = makeHarness();
    auto sender = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, endpoint.weakRef, null, "worker").mustSucceed();

    foreach (n; 0 .. 3)
        assert(h.bus.send(sender, "w-1", JSONValue(["n": JSONValue(n)])).mustSucceed() == n + 1);

    assert(h.sink.count() == 3, "three sends, three hand-overs: " ~ h.sink.count().to!string);
    foreach (i, batch; h.sink.batches()) {
        assert(batch.items.length == 1, "each hand-over carries exactly one item");
        assert(batch.items[0].id == i + 1, "in id order");
        assert(!batch.items[0].wakeNow, "a non-reply never carries wakeNow");
    }
    assert(h.bus.registry_["w-1"].attachmentBuffer.length == 0,
            "nothing is held for an attached participant");
    assert(h.bus.log().delivered(1) && h.bus.log().delivered(2) && h.bus.log()
            .delivered(3), "every hand-over is recorded in the delivery index");
}

@("an ask to an unattached participant buffers the request and still counts as held") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    auto worker = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();

    auto id = h.bus.ask(root, "w-1", JSONValue(["q": JSONValue(1)]), BusWake.all)
        .mustSucceed("an ask to an unattached participant is accepted");
    assert(h.sink.count() == 0, "there is no endpoint to hand it to");
    assert(h.bus.registry_["w-1"].attachmentBuffer.length == 1,
            "the request waits in the attachment buffer");
    assert(h.bus.registry_["w-1"].attachmentBuffer[0].kind == BusKind.request
            && h.bus.registry_["w-1"].attachmentBuffer[0].id == id, "as a request item with its id");
    assert(h.bus.outstandingHeld("root") == 1,
            "the buffered request is still an outstanding replyId");

    // Because the requester holds it, a request to the requester closes a cycle and is refused.
    auto refused = h.bus.ask(worker, "root", JSONValue(["q": JSONValue(2)]),
            BusWake.all).mustRefuse("a request to a holder closes a cycle");
    assert(refused.code == BusError.would_deadlock, formatRefusal(refused));
    assert(h.bus.log().length() == 1, "the refused ask allocated no id");
}

@("the wake policy stamps wakeNow: all wakes on the last reply, any on every reply") unittest {
    auto endpoint = makeAddress();
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, endpoint.weakRef,
            null, "root").mustSucceed();
    auto w1 = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    auto w2 = h.bus.register("w-2", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    auto data = JSONValue(["q": JSONValue(1)]);

    // `all` (the default): only the reply that empties the outstanding set wakes.
    auto r1 = h.bus.ask(root, "w-1", data, BusWake.all).mustSucceed();
    auto r2 = h.bus.ask(root, "w-2", data, BusWake.all).mustSucceed();
    h.bus.reply(w1, r1, data).mustBeOk("the first reply is accepted");
    assert(h.sink.count() == 1 && h.sink.batches()[0].items.length == 1,
            "the reply is one delivered item");
    assert(!h.sink.batches()[0].items[0].wakeNow,
            "`all`: a reply that leaves another request outstanding does not wake");
    h.bus.reply(w2, r2, data).mustBeOk("the second reply is accepted");
    assert(h.sink.count() == 2, "the second reply is delivered");
    assert(h.sink.batches()[1].items[0].wakeNow,
            "`all`: the reply that empties the set wakes the requester");

    // `any`: the policy of the most recent ask replaces `all`, and every reply wakes.
    auto r3 = h.bus.ask(root, "w-1", data, BusWake.any).mustSucceed();
    auto r4 = h.bus.ask(root, "w-2", data, BusWake.any).mustSucceed();
    h.bus.reply(w1, r3, data).mustBeOk();
    assert(h.sink.batches()[2].items[0].wakeNow, "`any`: the first reply wakes");
    h.bus.reply(w2, r4, data).mustBeOk();
    assert(h.sink.batches()[3].items[0].wakeNow, "`any`: every reply wakes");

    // A non-reply never carries the stamp - its kind is what wakes the ActorAgent.
    const noticeId = h.bus.send(w1, "root", JSONValue(["n": JSONValue(1)]))
        .mustSucceed("a notice to the requester");
    auto notice = h.sink.batches()[4].items[0];
    assert(notice.id == noticeId && notice.kind == BusKind.notice
            && !notice.wakeNow, "a notice carries wakeNow false and wakes by its kind");
}

@("a false from the delivery sink removes the participant and resolves its replyIds") unittest {
    auto endpoint = makeAddress();
    auto bus = new MessageBus(busConf(), (WeakAddress ep, BusBatch batch) @safe => false);
    auto root = bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();
    auto worker = bus.register("w-1", BusRole.worker, endpoint.weakRef, null,
            "worker").mustSucceed();

    auto id = bus.ask(root, "w-1", JSONValue(["q": JSONValue(1)]), BusWake.all)
        .mustSucceed("the request is accepted; the sink fails on the way out");
    assert("w-1" !in bus.registry_, "a false sink result removes the participant");
    assert(bus.participantOf(worker).match!((ParticipantId found) => false,
            (BusRefusal refusal) => refusal.code == BusError.not_permitted),
            "and its token names nobody");
    assert(bus.outstanding_.length == 0, "the replyId is resolved, not left dangling");
    auto item = onlyItem(bus.registry_["root"].attachmentBuffer, "the requester");
    assert(item.replyId == id && item.data["op"].str == "recipient_stopped",
            "the requester gets a recipient_stopped notice");
    assert(item.data["reason"].str.canFind("w-1"), "that names the dead responder");

    // The death path is idempotent: a later deregister changes nothing.
    const diagnostics = bus.log().diagnostics().length;
    bus.deregister("w-1", "actor_down: late").mustBeOk("a second exit is a no-op");
    assert(bus.log().diagnostics().length == diagnostics, "no second diagnostic");
}

@("wake records a timer, asks the shell to schedule it, and consumes no message id") unittest {
    auto h = makeHarness();
    auto token = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();

    auto timerId = h.bus.wake(token, 30, "check the build")
        .mustSucceed("a positive delay is accepted");
    assert(timerId == 1, "the first timer is id 1: " ~ timerId.to!string);
    assert(h.bus.log().length() == 0, "a timer is not accepted traffic");
    assert(h.bus.nextId_ == 1, "no message id is consumed");
    auto diagnostics = h.bus.log().diagnostics();
    assert(diagnostics.length == 1, "one diagnostic: " ~ diagnostics.length.to!string);
    assert(diagnostics[0].kind == BusDiagnosticKind.timerScheduled, "the timer was scheduled");
    assert(diagnostics[0].detail == "1 'check the build'",
            "the diagnostic names the id and the note: " ~ diagnostics[0].detail);
    assert(h.sink.count() == 0, "nothing is delivered when the timer is set");
    assert(h.bus.timers_.length == 1, "the timer is recorded in the table");
}

@("timerFired turns a due timer into the owner's notice, with the owner's registry role in from") unittest {
    auto endpoint = makeAddress();
    auto h = makeHarness();
    auto token = h.bus.register("w-1", BusRole.worker, endpoint.weakRef, null,
            "worker").mustSucceed();

    auto timerId = h.bus.wake(token, 30, "check the build").mustSucceed();
    h.bus.timerFired(timerId);

    assert(h.sink.count() == 1, "the owner is attached, so its notice goes to the sink");
    auto batch = h.sink.batches()[0];
    assert(batch.items.length == 1, "one notice");
    auto item = batch.items[0];
    assert(item.kind == BusKind.notice, "a timer is a notice");
    assert(item.id == 1, "it is accepted traffic with the next message id");
    assert(item.from.id == "w-1" && item.from.role == BusRole.worker,
            "from is the owner itself with its registry role");
    assert(item.replyId == 0 && item.request == BusEnvelope.init,
            "a timer is not a reply and carries no request envelope");
    assert(item.data == JSONValue([
        "op": JSONValue("timer"),
        "timerId": JSONValue(timerId),
        "note": JSONValue("check the build")
    ]), "the data is exactly the timer payload");
    assert(!item.wakeNow, "a timer is a non-reply: it wakes by its kind");
    assert(h.bus.log().length() == 1, "the notice is one accepted message");
    auto entry = h.bus.log().since(0)[0];
    assert(entry.kind == BusKind.notice && entry.replyId == 0, "recorded as a notice");
    assert(entry.from.id == "w-1" && entry.from.role == BusRole.worker, "with the owner as sender");
    assert(entry.to.match!((ParticipantTarget target) => target.id == "w-1",
            (TopicTarget target) => false), "addressed to the owner");
    assert(h.bus.timers_.length == 0, "the fired timer leaves the table");

    // The fired timer is an accepted notice to an id, so it raises `sends` like any participant's send - the counter and the log agree.
    auto counters = h.bus.query().counters;
    assert(counters.sends == 1, "the fired timer is counted as a send: " ~ counters
            .sends.to!string);
    assert(counters.deliveries == 1 && counters.deliveredItems == 1,
            "the delivery was counted where the sink was invoked: "
            ~ counters.deliveries.to!string ~ "/" ~ counters.deliveredItems.to!string);
}

@("timerFired ignores an unknown or already-fired id, changing nothing") unittest {
    auto endpoint = makeAddress();
    auto h = makeHarness();
    auto token = h.bus.register("w-1", BusRole.worker, endpoint.weakRef, null,
            "worker").mustSucceed();
    auto timerId = h.bus.wake(token, 30, "once").mustSucceed();

    h.bus.timerFired(99); // never allocated
    assert(h.bus.log().length() == 0 && h.bus.nextId_ == 1 && h.sink.count() == 0,
            "an unknown id changes nothing");

    h.bus.timerFired(timerId);
    assert(h.bus.log().length() == 1 && h.bus.nextId_ == 2 && h.sink.count() == 1,
            "the real id fires once");
    const diagnostics = h.bus.log().diagnostics().length;

    h.bus.timerFired(timerId); // already removed from the table
    assert(h.bus.log().length() == 1 && h.bus.nextId_ == 2 && h.sink.count() == 1,
            "a second firing of the same id changes nothing");
    assert(h.bus.log().diagnostics().length == diagnostics, "and adds no diagnostic");
}

@("a timer whose owner has left is dropped, and the next live timer is unaffected") unittest {
    auto deadEndpoint = makeAddress();
    auto liveEndpoint = makeAddress();
    auto h = makeHarness();
    auto gone = h.bus.register("w-1", BusRole.worker, deadEndpoint.weakRef,
            null, "worker").mustSucceed();
    auto live = h.bus.register("w-2", BusRole.worker, liveEndpoint.weakRef,
            null, "worker").mustSucceed();

    auto deadTimer = h.bus.wake(gone, 30, "nobody home").mustSucceed();
    auto liveTimer = h.bus.wake(live, 30, "still here").mustSucceed();
    h.bus.deregister("w-1", "user_stop").mustBeOk("the owner leaves before the timer fires");
    const entriesBefore = h.bus.log().length();
    const nextIdBefore = h.bus.nextId_;

    h.bus.timerFired(deadTimer); // the owner is gone: dropped, no id, no delivery
    assert(h.sink.count() == 0, "nothing is delivered to a departed owner");
    assert(h.bus.log().length() == entriesBefore && h.bus.nextId_ == nextIdBefore,
            "the drop consumes no message id");
    auto diagnostics = h.bus.log().diagnostics();
    assert(diagnostics[$ - 1].kind == BusDiagnosticKind.deliveryDropped,
            "the dropped timer is recorded as one diagnostic");

    h.bus.timerFired(liveTimer); // the next live timer is unaffected
    assert(h.sink.count() == 1, "the live timer is delivered");
    assert(h.sink.endpoints()[0].toHash == liveEndpoint.weakRef.toHash, "to its own owner");
    auto item = onlyItem(h.sink.batches()[0].items, "the live owner");
    assert(item.id == nextIdBefore, "with the next message id: the drop consumed none");
    assert(item.data["note"].str == "still here", "and its own note");
}

@("wake refuses a non-positive or over-long delay and allocates no timer id") unittest {
    auto h = makeHarness();
    auto token = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();

    auto good = h.bus.wake(token, 5, "first").mustSucceed();
    assert(good == 1, "a positive delay takes timer id 1");
    auto zero = h.bus.wake(token, 0, "x").mustRefuse("zero is not a delay");
    assert(zero.code == BusError.not_permitted, formatRefusal(zero));
    assert(zero.detail == "afterSeconds must be > 0",
            "the refusal sentence is pinned: " ~ zero.detail);
    auto negative = h.bus.wake(token, -1, "x").mustRefuse("a negative delay is not a delay");
    assert(negative.code == BusError.not_permitted, formatRefusal(negative));
    assert(negative.detail == "afterSeconds must be > 0", "same sentence: " ~ negative.detail);
    // A delay past `maxTimerSeconds` would overflow `seconds()` / `SysTime + Duration` and wrap the deadline into the past, so it is refused like any other impossible delay.
    auto huge = h.bus.wake(token, maxTimerSeconds + 1, "x")
        .mustRefuse("a delay past the maximum is refused");
    assert(huge.code == BusError.not_permitted, formatRefusal(huge));
    assert(huge.detail == "afterSeconds must not exceed " ~ maxTimerSeconds.to!string,
            "the refusal names the limit: " ~ huge.detail);
    assert(h.bus.timers_.length == 1, "none of the refusals allocated a timer");
    assert(h.bus.wake(token, 5, "second").mustSucceed() == 2,
            "the next accepted wake takes the id after the last good one");
    auto unknown = h.bus.wake(ClientToken(9_999), 5, "x").mustRefuse("a dead token is refused");
    assert(unknown.code == BusError.not_permitted, formatRefusal(unknown));
    assert(h.bus.wake(token, 5, "third").mustSucceed() == 3, "and allocates no timer id either");
    assert(h.bus.wake(token, maxTimerSeconds, "max").mustSucceed() == 4,
            "the maximum delay itself is accepted");
}

@("a timer note pays the payload cap and the session cap, and a full session drops the notice") unittest {
    // 50 bytes fits `{"op":"timer","timerId":1,"note":"hi"}` (38) and not a 40-byte note (76).
    auto h = makeHarness(busConf(64, 50));
    auto token = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            null, "root").mustSucceed();

    auto tooBig = h.bus.wake(token, 5, "0123456789012345678901234567890123456789")
        .mustRefuse("a note that pushes the notice past the payload cap is refused");
    assert(tooBig.code == BusError.too_large, formatRefusal(tooBig));
    assert(tooBig.detail.canFind("the limit is 50"), "the refusal names the cap: " ~ tooBig.detail);
    assert(h.bus.timers_.length == 0 && h.bus.nextTimerId_ == 1,
            "the refusal allocated no timer id");
    assert(h.bus.log().diagnostics().length == 0, "and scheduled nothing");

    assert(h.bus.wake(token, 5, "hi").mustSucceed("a notice that fits the cap is accepted") == 1,
            "the next accepted wake is id 1");
    assert(h.bus.timers_.length == 1, "the timer is recorded");

    // The session cap: one accepted envelope fills it, so no new timer can be scheduled, and a timer already set is dropped at fire time instead of pushing the log past the cap.
    auto capped = makeHarness(busConf(64, 16_384, 1));
    auto root = capped.bus.register("root", BusRole.supervisor,
            WeakAddress.init, null, "root").mustSucceed();
    capped.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    auto timerId = capped.bus.wake(root, 5, "late").mustSucceed("the session is still empty");
    assert(capped.bus.send(root, "w-1", JSONValue(["n": JSONValue(1)]))
            .mustSucceed() == 1, "one accepted envelope fills the cap");
    auto full = capped.bus.wake(root, 5, "another").mustRefuse("a full session accepts no timer");
    assert(full.code == BusError.session_full, formatRefusal(full));
    assert(capped.bus.timers_.length == 1, "the refused wake allocated no timer id");

    capped.bus.timerFired(timerId);
    assert(capped.bus.log().length() == 1,
            "the full session stays at its cap: " ~ capped.bus.log().length().to!string);
    assert(capped.bus.nextId_ == 2, "the dropped notice consumes no message id");
    assert(capped.sink.count() == 0, "and delivers nothing");
    auto diagnostics = capped.bus.log().diagnostics();
    assert(diagnostics[$ - 1].kind == BusDiagnosticKind.deliveryDropped,
            "the drop is recorded as one diagnostic");
}

@("a timer for an unattached owner waits in its buffer and is flushed by attach") unittest {
    auto endpoint = makeAddress();
    auto h = makeHarness();
    auto token = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();

    auto timerId = h.bus.wake(token, 30, "later").mustSucceed();
    h.bus.timerFired(timerId);
    assert(h.sink.count() == 0, "an unattached owner has no endpoint to hand the notice to");
    auto item = onlyItem(h.bus.registry_["w-1"].attachmentBuffer, "the unattached owner");
    assert(item.kind == BusKind.notice && item.data["op"].str == "timer"
            && item.data["note"].str == "later", "the notice waits in the attachment buffer");

    h.bus.attach(token, endpoint.weakRef).mustBeOk("the endpoint arrives");
    assert(h.sink.count() == 1, "the flush hands the notice over");
    auto flushed = onlyItem(h.sink.batches()[0].items, "the flushed owner");
    assert(flushed.id == item.id && flushed.data == item.data, "the buffered notice is delivered");
}

@("a reentrant sink failure does not keep calling the sink for a participant that just left") unittest {
    auto rootEndpoint = makeAddress();
    auto workerEndpoint = makeAddress();
    auto sink = new SelectiveSink(rootEndpoint.weakRef);
    auto bus = new MessageBus(busConf(), (WeakAddress endpoint,
            BusBatch batch) @safe => sink.opCall(endpoint, batch));
    auto root = bus.register("root", BusRole.supervisor, rootEndpoint.weakRef,
            null, "root").mustSucceed();
    bus.register("w-1", BusRole.worker, workerEndpoint.weakRef, null, "worker").mustSucceed();

    // Two requests hold two replyIds: the responder's exit resolves both to the same requester.
    bus.ask(root, "w-1", JSONValue(["q": JSONValue(1)]), BusWake.all).mustSucceed();
    bus.ask(root, "w-1", JSONValue(["q": JSONValue(2)]), BusWake.all).mustSucceed();
    assert(sink.count() == 0, "the two requests to w-1 were accepted by the sink");

    bus.deregister("w-1", "actor_down").mustBeOk("the responder's exit succeeds");
    // The first resolution's sink call fails and removes root. The second resolution must not be handed to root's endpoint again.
    assert(sink.count() == 1,
            "the released endpoint is called once, not once per replyId: " ~ sink.count()
                .to!string);
    assert("root" !in bus.registry_, "the failed hand-over removed the requester");
    assert("w-1" !in bus.registry_, "and the exit completed");
    assert(bus.outstanding_.length == 0, "every replyId is resolved");
}

@("an ask the responder never answers enters the wedge exactly once") unittest {
    auto endpointA = makeAddress();
    auto endpointB = makeAddress();
    auto h = makeHarness();
    auto a = h.bus.register("a", BusRole.supervisor, endpointA.weakRef, null, "a").mustSucceed();
    h.bus.register("b", BusRole.worker, endpointB.weakRef, null, "b").mustSucceed();

    h.bus.ask(a, "b", JSONValue(["q": JSONValue(1)]), BusWake.all).mustSucceed();
    assert(wedgeKinds(h.bus) == [BusDiagnosticKind.wedgeEntered],
            "the open request is the one wedgeEntered");
    assert(h.bus.query().wedged, "the snapshot reports the wedge");

    // A query recomputes the predicate and appends nothing, and a notice moves no input of it.
    assert(h.bus.query().wedged, "still wedged");
    h.bus.send(a, "b", JSONValue(["note": JSONValue("hello")])).mustSucceed();
    assert(wedgeKinds(h.bus).length == 1, "the query and the send append no second diagnostic");
    assert(h.bus.query().wedged, "still wedged after the notice");
}

@("the reply to the open request clears the wedge with exactly one wedgeCleared") unittest {
    auto endpointA = makeAddress();
    auto endpointB = makeAddress();
    auto h = makeHarness();
    auto a = h.bus.register("a", BusRole.supervisor, endpointA.weakRef, null, "a").mustSucceed();
    auto b = h.bus.register("b", BusRole.worker, endpointB.weakRef, null, "b").mustSucceed();

    const requestId = h.bus.ask(a, "b", JSONValue(["q": JSONValue(1)]), BusWake.all).mustSucceed();
    assert(wedgeKinds(h.bus) == [BusDiagnosticKind.wedgeEntered], "the request entered the wedge");

    h.bus.reply(b, requestId, JSONValue(["ok": JSONValue(true)]))
        .mustBeOk("the answer closes the request");
    assert(wedgeKinds(h.bus) == [
        BusDiagnosticKind.wedgeEntered, BusDiagnosticKind.wedgeCleared
    ], "the reply clears the wedge once");
    assert(!h.bus.query().wedged, "the snapshot agrees");
    assert(!h.bus.query().wedged, "a second query appends nothing either");
    assert(wedgeKinds(h.bus).length == 2, "and there is no third diagnostic");
}

@("a starting participant holding a request does not wedge the bus") unittest {
    auto endpointRoot = makeAddress();
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor,
            endpointRoot.weakRef, null, "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();

    h.bus.ask(root, "w-1", JSONValue(["q": JSONValue(1)]), BusWake.all).mustSucceed();
    assert(h.bus.outstanding_.length == 1, "an outstanding replyId is present");

    auto snapshot = h.bus.query();
    auto w = participantInfo(snapshot, "w-1");
    assert(w.state == "starting", "the unattached participant is starting: " ~ w.state);
    assert(w.queueDepth == 1, "it holds the buffered request: " ~ w.queueDepth.to!string);
    assert(!snapshot.wedged, "a bootstrapping participant is not a wedge");
    assert(wedgeKinds(h.bus).length == 0, "and no wedgeEntered exists");
}

@("a live pause suppresses the wedge and its release enters it exactly once") unittest {
    auto endpointRoot = makeAddress();
    auto endpointW = makeAddress();
    auto h = makePauseHarness();
    auto root = h.bus.register("root", BusRole.supervisor,
            endpointRoot.weakRef, null, "root").mustSucceed();
    auto w = h.bus.register("w-1", BusRole.worker, endpointW.weakRef, null, "worker").mustSucceed();

    h.bus.ask(root, "w-1", JSONValue(["q": JSONValue(1)]), BusWake.all).mustSucceed();
    assert(wedgeKinds(h.bus) == [BusDiagnosticKind.wedgeEntered], "the request enters the wedge");

    auto sweep = h.bus.pauseAll(root).mustSucceed("a supervisor may pause");
    assert(h.bus.query().sweep.inProgress, "the barrier is open");
    assert(!h.bus.query().wedged, "during the barrier the predicate is false");
    assert(wedgeKinds(h.bus) == [
        BusDiagnosticKind.wedgeEntered, BusDiagnosticKind.wedgeCleared
    ], "the pause clears the wedge");

    h.bus.pauseAck(w, sweep.sweepId);
    assert(!h.bus.query().sweep.inProgress, "the last ack ends the barrier");
    assert(!h.bus.query().wedged, "with the hold live the predicate is still false");
    assert(wedgeKinds(h.bus).length == 2, "completing the barrier appended nothing");

    h.bus.resumeAll(root).mustBeOk("the supervisor releases the pause");
    assert(h.bus.query().wedged, "releasing the pause enters the wedge");
    assert(wedgeKinds(h.bus) == [
        BusDiagnosticKind.wedgeEntered, BusDiagnosticKind.wedgeCleared,
        BusDiagnosticKind.wedgeEntered
    ], "exactly one wedgeEntered on the release");
}

@("a full wedge transition sequence appends exactly four diagnostics in order") unittest {
    auto endpointA = makeAddress();
    auto endpointB = makeAddress();
    auto h = makeHarness();
    auto a = h.bus.register("a", BusRole.supervisor, endpointA.weakRef, null, "a").mustSucceed();
    auto b = h.bus.register("b", BusRole.worker, endpointB.weakRef, null, "b").mustSucceed();

    const first = h.bus.ask(a, "b", JSONValue(["q": JSONValue(1)]), BusWake.all).mustSucceed();
    h.bus.reply(b, first, JSONValue(["ok": JSONValue(1)])).mustBeOk();
    const second = h.bus.ask(a, "b", JSONValue(["q": JSONValue(2)]), BusWake.all).mustSucceed();
    h.bus.reply(b, second, JSONValue(["ok": JSONValue(2)])).mustBeOk();

    assert(wedgeKinds(h.bus) == [
        BusDiagnosticKind.wedgeEntered, BusDiagnosticKind.wedgeCleared,
        BusDiagnosticKind.wedgeEntered, BusDiagnosticKind.wedgeCleared
    ], "normal -> wedged -> normal -> wedged -> normal");
    assert(!h.bus.query().wedged, "the bus ends normal");
}

@("query reports participants, topics, outstanding, sweep, counts and the wedge flag") unittest {
    auto endpointRoot = makeAddress();
    auto endpointW = makeAddress();
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor,
            endpointRoot.weakRef, ["agents"], "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, endpointW.weakRef, null, "worker").mustSucceed();

    auto initial = h.bus.query();
    assert(initial.participants.length == 2, "both participants are listed");
    assert(initial.participants[0].id == "root"
            && initial.participants[1].id == "w-1", "participants are sorted by id");
    assert(initial.topics.length == 1 && initial.topics[0].name == "agents"
            && initial.topics[0].kind == BusTopicKind.shared_, "the topic listing is `topics()`");
    assert(initial.outstanding.length == 0 && !initial.wedged, "nothing is open, so not wedged");
    assert(initial.nextId == 1 && initial.acceptedCount == 0
            && initial.refusalCount == 0, "the counts start at zero and the next id at 1");

    const requestId = h.bus.ask(root, "w-1", JSONValue(["q": JSONValue(1)]),
            BusWake.all).mustSucceed();
    h.bus.send(root, "nobody", JSONValue(["n": JSONValue(1)]))
        .mustRefuse("an unknown recipient is a refusal");

    auto snapshot = h.bus.query();
    assert(snapshot.acceptedCount == 1,
            "one accepted envelope: " ~ snapshot.acceptedCount.to!string);
    assert(snapshot.refusalCount == 1, "one refusal: " ~ snapshot.refusalCount.to!string);
    assert(snapshot.nextId == 2, "the id after the accepted request");
    assert(snapshot.outstanding.length == 1, "the request is outstanding");
    assert(snapshot.outstanding[0].replyId == requestId
            && snapshot.outstanding[0].requester == "root"
            && snapshot.outstanding[0].responder == "w-1", "the outstanding row names both sides");
    assert(!snapshot.sweep.inProgress && snapshot.sweep.awaitingAck == 0, "no sweep is in force");
    assert(participantInfo(snapshot, "root").state == "waiting"
            && participantInfo(snapshot, "root").outstandingHeld == 1, "the requester is waiting");
    assert(participantInfo(snapshot, "w-1").state == "busy"
            && participantInfo(snapshot, "w-1").outstandingOwed == 1, "the responder is busy");
    assert(snapshot.wedged, "and the snapshot agrees with the wedge");
}

@("isWedged is false under a pause or with no replyId, and starting is not a wedge") unittest {
    auto attached = makeAddress();
    ParticipantRecord wedgeRecord(string id, WeakAddress endpoint, bool stopping = false) @safe {
        return ParticipantRecord(id: id, role: BusRole.worker, endpoint: endpoint,
                stopping: stopping);
    }

    ParticipantRecord[string] plain;
    plain["a"] = wedgeRecord("a", attached.weakRef);
    assert(isWedged(false, plain, 1), "attached and one replyId outstanding is the wedge");
    assert(!isWedged(true, plain, 1), "a pause in force is never a wedge");
    assert(!isWedged(false, plain, 0), "no outstanding replyId, no wedge");

    ParticipantRecord[string] withStarting;
    withStarting["a"] = wedgeRecord("a", attached.weakRef);
    withStarting["w"] = wedgeRecord("w", WeakAddress.init);
    assert(!isWedged(false, withStarting, 1), "a starting participant is progress, not a wedge");

    ParticipantRecord[string] withStopping;
    withStopping["a"] = wedgeRecord("a", attached.weakRef);
    withStopping["w"] = wedgeRecord("w", WeakAddress.init, true);
    assert(isWedged(false, withStopping, 1), "a stopping record is stopped, not starting");

    ParticipantRecord[string] empty;
    assert(isWedged(false, empty, 1), "an empty registry with a replyId outstanding is wedged");
}

@("clear keeps only the caller, re-grants its subscriptions and starts a fresh log") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["agents"], "root").mustSucceed();
    auto worker = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();
    h.bus.createTopic(root, "plan", BusTopicKind.owned).mustSucceed("the owned topic exists");
    h.bus.register("w-2", BusRole.worker, WeakAddress.init, ["plan"], "worker").mustSucceed();

    // Every table the clear must empty holds something: a buffered notice on root, a buffered request, an outstanding replyId and a wake policy.
    h.bus.send(worker, "root", JSONValue(["k": JSONValue(1)])).mustSucceed();
    h.bus.ask(root, "w-2", JSONValue(["q": JSONValue(1)]), BusWake.all).mustSucceed();
    h.bus.wake(root, 10, "later").mustSucceed();
    assert(h.bus.query().outstanding.length == 1, "one request is outstanding before the switch");
    assert(participantInfo(h.bus.query(), "root").queueDepth == 1,
            "root has a buffered notice before the switch");
    assert(participantInfo(h.bus.query(), "w-2").queueDepth == 1, "w-2 has the buffered request");
    assert(h.bus.topics_.length == 2 && "plan" in h.bus.topics_, "the live plan topic exists");
    assert(h.bus.wakePolicy_.length == 1, "the ask recorded the requester's wake policy");
    assert(h.bus.timers_.length == 1, "the timer is pending");

    h.bus.clear(root).mustBeOk("the caller is live, so the clear succeeds");

    auto snapshot = h.bus.query();
    assert(snapshot.participants.length == 1
            && snapshot.participants[0].id == "root", "only the caller survives the switch");
    assert(snapshot.participants[0].role == BusRole.supervisor, "the survivor keeps its role");
    assert(snapshot.participants[0].queueDepth == 0, "the attachment buffers are empty");
    assert(snapshot.topics.length == 1 && snapshot.topics[0].name == "agents",
            "the plan topic is gone; only the re-granted agents remains");
    assert(snapshot.topics[0].kind == BusTopicKind.shared_,
            "the re-grant makes agents a shared topic again");
    assert(snapshot.topics[0].subscriberCount == 1, "the caller is subscribed to its re-grant");
    assert(snapshot.outstanding.length == 0, "the outstanding set is empty");
    assert(snapshot.acceptedCount == 0 && snapshot.refusalCount == 0, "both counts are zero");
    assert(!snapshot.wedged && !snapshot.sweep.inProgress, "the wedge and the sweep are clear");
    assert(snapshot.nextId == 3, "the id counter keeps running: " ~ snapshot.nextId.to!string);

    assert(h.bus.log().length() == 0, "the accepted log starts empty");
    assert(h.bus.log().refusals() is null, "the refusal log starts empty");
    auto diagnostics = h.bus.log().diagnostics();
    assert(diagnostics.length == 1, "the new log holds exactly one diagnostic");
    assert(diagnostics[0].kind == BusDiagnosticKind.busCleared, "the first entry is busCleared");
    assert(diagnostics[0].detail == "root", "it names the survivor: " ~ diagnostics[0].detail);

    assert(h.bus.registry_.length == 1 && "root" in h.bus.registry_, "only root is registered");
    assert(h.bus.byToken_.length == 1 && h.bus.byToken_[root.serial] == "root",
            "only the caller's capability stays bound");
    assert(h.bus.registry_["root"].subscriptions == ["agents"], "the subscription list is kept");
    assert(h.bus.topics_["agents"].subscribers == ["root"], "and re-granted to the caller");
    assert(h.bus.outstanding_.length == 0 && h.bus.wakePolicy_.length == 0
            && h.bus.timers_.length == 0, "the outstanding, wake and timer tables are empty");
    assert(h.bus.nextTimerId_ == 2, "the timer counter keeps running");
}

@("counters report the accepted calls by kind and the refusals by code") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["agents"], "root").mustSucceed();
    auto peer = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();

    const data = JSONValue(["op": JSONValue("hi")]);
    h.bus.send(root, "w-1", data).mustSucceed("the first notice");
    h.bus.send(root, "w-1", data).mustSucceed("the second notice");
    h.bus.publish(root, "agents", data).mustSucceed("the topic notice");
    const requestId = h.bus.ask(peer, "root", data, BusWake.all).mustSucceed("the request");

    // The two refusals the funnel records with a code: a request to a peer that holds an unanswered request of its own would close a wait cycle, and a payload over the cap is too large.
    // Each refusal lands in the table under its code.
    h.bus.ask(root, "w-1", data, BusWake.all).mustRefuse("the peer holds a replyId");
    h.bus.send(root, "w-1", JSONValue(["op": JSONValue(replicate("x",
            16_384))])).mustRefuse("over the payload cap");

    h.bus.reply(root, requestId, data).mustBeOk("the reply");

    auto counters = h.bus.query().counters;
    assert(counters.sends == 2, "two accepted notices: " ~ counters.sends.to!string);
    assert(counters.publishes == 1, "one accepted topic notice: " ~ counters.publishes.to!string);
    assert(counters.asks == 1, "one accepted request: " ~ counters.asks.to!string);
    assert(counters.replies == 1, "one accepted reply: " ~ counters.replies.to!string);
    assert(counters.events == 0, "no bus event was generated: " ~ counters.events.to!string);
    assert(counters.refusals.get(BusError.would_deadlock, 0) == 1,
            "the deadlock refusal is counted: " ~ counters.refusals.get(
                BusError.would_deadlock, 0).to!string);
    assert(counters.refusals.get(BusError.too_large, 0) == 1,
            "the cap refusal is counted: " ~ counters.refusals.get(BusError.too_large,
                0).to!string);
    assert(counters.refusals.length == 2,
            "only the refused codes are in the table, never a zero count: "
            ~ counters.refusals.length.to!string);
}

@("deliveries count the sink calls with a non-empty batch and their items") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["agents"], "root").mustSucceed();
    auto peer = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();

    const data = JSONValue(["op": JSONValue("hi")]);
    h.bus.send(root, "w-1", data).mustSucceed("the first notice");
    h.bus.send(root, "w-1", data).mustSucceed("the second notice");

    auto counters = h.bus.query().counters;
    assert(counters.deliveries == 0 && counters.deliveredItems == 0, "buffering is not delivery");
    assert(h.sink.count() == 0, "and the sink really saw nothing");

    // The attach flush is one sink call carrying both buffered items.
    h.bus.attach(peer, makeAddress().weakRef).mustBeOk("the attach flushes the buffer");
    counters = h.bus.query().counters;
    assert(counters.deliveries == 1, "one flush, one sink call: " ~ counters.deliveries.to!string);
    assert(counters.deliveredItems == 2,
            "the flush carried both items: " ~ counters.deliveredItems.to!string);
    assert(h.sink.count() == 1 && h.sink.batches()[0].items.length == 2,
            "the sink really saw the two-item batch");

    // A publish with no other subscriber issues nothing: no empty batch, no delivery, no sink call.
    h.bus.publish(root, "agents", data).mustSucceed("accepted with nobody to tell");
    counters = h.bus.query().counters;
    assert(counters.deliveries == 1 && counters.deliveredItems == 2,
            "an empty call list is not a delivery");
    assert(h.sink.count() == 1, "the sink saw nothing new");

    // A delivered notice is one more sink call with one item.
    h.bus.send(root, "w-1", data).mustSucceed("the third notice");
    counters = h.bus.query().counters;
    assert(counters.deliveries == 2,
            "the third notice made one more delivery: " ~ counters.deliveries.to!string);
    assert(counters.deliveredItems == 3,
            "and carried one item: " ~ counters.deliveredItems.to!string);
    assert(h.sink.count() == 2, "the sink really saw it");
}

@("maxAttachmentDepth is a high-water mark no flush lowers") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["agents"], "root").mustSucceed();
    auto peer = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();
    auto other = h.bus.register("w-2", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();
    const data = JSONValue(["op": JSONValue("hi")]);

    h.bus.send(root, "w-1", data).mustSucceed("one");
    h.bus.send(root, "w-1", data).mustSucceed("two");
    h.bus.send(root, "w-1", data).mustSucceed("three");
    assert(h.bus.query().counters.maxAttachmentDepth == 3,
            "three buffered items are the mark so far");

    // The flush empties the buffer. The mark stays, and the flush batch's size is the one `lastFlushItems` records.
    h.bus.attach(peer, makeAddress().weakRef).mustBeOk("the attach flushes the buffer");
    auto counters = h.bus.query().counters;
    assert(h.bus.registry_["w-1"].attachmentBuffer.length == 0, "the flush emptied the buffer");
    assert(counters.maxAttachmentDepth == 3,
            "the mark survives the flush: " ~ counters.maxAttachmentDepth.to!string);
    assert(counters.lastFlushItems == 3,
            "the flush batch held the three items: " ~ counters.lastFlushItems.to!string);

    // The buffer fills again for another participant: the mark only holds while the depth climbs back up to it.
    h.bus.send(root, "w-2", data).mustSucceed("four");
    h.bus.send(root, "w-2", data).mustSucceed("five");
    h.bus.send(root, "w-2", data).mustSucceed("six");
    assert(h.bus.query().counters.maxAttachmentDepth == 3,
            "climbing back to the mark does not raise it: " ~ h.bus.query()
                .counters.maxAttachmentDepth.to!string);

    h.bus.send(root, "w-2", data).mustSucceed("seven");
    assert(h.bus.query().counters.maxAttachmentDepth == 4,
            "a deeper buffer raises the mark: " ~ h.bus.query()
                .counters.maxAttachmentDepth.to!string);
}

@("counters are cumulative: a session switch clears the state, not the history") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["agents"], "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    h.bus.send(root, "w-1", JSONValue(["op": JSONValue("hi")])).mustSucceed();

    h.bus.clear(root).mustBeOk("the switch succeeds");
    auto counters = h.bus.query().counters;
    assert(counters.sends == 1, "the send survives the switch: " ~ counters.sends.to!string);

    // The caller's copy is its own: raising a code in it cannot reach the body's table, so two readers can never grow each other's counts.
    counters.refusals[BusError.not_permitted] = 99;
    assert(h.bus.counters().refusals.length == 0, "the body's table is not the caller's copy");
}

@("ids keep increasing across a clear and the new log's first envelope has the next id") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["agents"], "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    const lastBefore = h.bus.send(root, "w-1", JSONValue(["k": JSONValue(1)])).mustSucceed();
    assert(lastBefore == 1, "the first accepted envelope is id 1");

    h.bus.clear(root).mustBeOk("the switch succeeds");
    assert(h.bus.log().length() == 0 && h.bus.log().lastId() == 0,
            "the accepted log is empty after the switch");
    assert(h.bus.query().nextId == lastBefore + 1, "the id counter survives the switch");

    const firstAfter = h.bus.publish(root, "agents", JSONValue([
        "k": JSONValue(2)
    ])).mustSucceed("a publish after the switch is accepted");
    assert(firstAfter > lastBefore,
            "the first id after the switch is greater than the last before it");
    assert(firstAfter == lastBefore + 1, "and continues the one sequence");
    auto entries = h.bus.log().since(0);
    assert(entries.length == 1 && entries[0].id == firstAfter,
            "the new log's first envelope carries that id");
    assert(h.bus.log().lastId() == firstAfter, "the log's last id is the continuing one");

    // A delivery after the switch is indexed against the continuing id too, and the token serial keeps running: a capability from the old session cannot come back as a new participant's token.
    auto w2 = h.bus.register("w-2", BusRole.worker, WeakAddress.init, null, "worker").mustSucceed();
    assert(w2.serial == 3,
            "the token serial keeps running across the switch: " ~ w2.serial.to!string);
    auto endpoint = makeAddress();
    h.bus.attach(w2, endpoint.weakRef).mustBeOk("the new participant attaches");
    const delivered = h.bus.send(root, "w-2", JSONValue(["n": JSONValue(1)])).mustSucceed();
    assert(h.bus.log().delivered(delivered), "the delivery index follows the continuing id");
    assert(h.bus.log().deliveredAtSeq(delivered) == 1, "the first hand-over of the new log is 1");
}

@("clear drops every other token and keeps the caller's token unchanged") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["agents"], "root").mustSucceed();
    auto worker = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();
    auto droppedWorker = h.bus.register("w-2", BusRole.worker,
            WeakAddress.init, null, "worker").mustSucceed();

    h.bus.clear(root).mustBeOk("the switch succeeds");

    // The caller's capability is the same token before and after: a switch never invalidates the running agent's capability.
    assert(h.bus.participantOf(root)
            .mustSucceed("the caller's token still resolves") == "root",
            "root keeps its capability");
    assert(h.bus.byToken_[root.serial] == "root", "and its serial stays bound to root");
    assert(h.bus.participantOf(droppedWorker).mustRefuse("the dropped token names nobody")
            .code == BusError.not_permitted, "a dropped participant's token is dead");

    // The dropped worker's next message is refused and changes nothing.
    auto refusal = h.bus.send(droppedWorker, "root",
            JSONValue(["k": JSONValue(1)])).mustRefuse("a dropped token cannot send");
    assert(refusal.code == BusError.not_permitted, formatRefusal(refusal));
    assert(h.bus.log().length() == 0, "the refused message appended no accepted entry");
    assert(h.bus.log().refusals() is null, "and no refusal entry either");
    assert(h.bus.log().diagnostics().length == 1,
            "the log still holds only the busCleared diagnostic");
    assert(h.bus.nextId_ == 1, "the refused message consumed no id");

    // While the worker's token dies with the switch, root's messages still take effect.
    const published = h.bus.publish(root, "agents", JSONValue([
        "k": JSONValue(2)
    ])).mustSucceed("root still acts after the switch");
    assert(published == 1, "root's publish takes the next id");
    auto entries = h.bus.log().since(0);
    assert(entries.length == 1 && entries[0].id == published
            && entries[0].from.id == "root", "root's publish was recorded as accepted traffic");
    assert(worker.serial != root.serial && droppedWorker.serial != root.serial,
            "distinct participants minted distinct tokens");
}

@("a clear drops a sweep in progress and emits no agent_exited for the dropped participants") unittest {
    auto h = makePauseHarness();
    auto rootEndpoint = makeAddress();
    auto workerEndpoint = makeAddress();
    auto root = h.bus.register("root", BusRole.supervisor,
            rootEndpoint.weakRef, ["agents"], "root").mustSucceed();
    h.bus.register("w-1", BusRole.worker, workerEndpoint.weakRef, ["agents"],
            "worker").mustSucceed();

    auto sweep = h.bus.pauseAll(root).mustSucceed("a supervisor may pause the session");
    assert(h.bus.query().sweep.inProgress, "the barrier is open before the switch");
    assert(h.pauses.count() == 1, "the worker was told to stop");
    assert(h.bus.query().outstanding.length == 0, "nothing is outstanding");

    h.bus.clear(root).mustBeOk("the switch succeeds");

    assert(!h.bus.query().sweep.inProgress, "no sweep spans a switch");
    assert(h.bus.query().sweep.sweepId == 0, "the sweep id is reset with the state");
    assert(h.bus.sweep_.members.length == 0
            && h.bus.sweep_.awaitingAck.length == 0, "no member survives the clear");

    // A session switch is not a termination: nobody is deregistered, so no `agent_exited` event is recorded or delivered for the dropped participant.
    auto diagnostics = h.bus.log().diagnostics();
    assert(diagnostics.length == 1 && diagnostics[0].kind == BusDiagnosticKind.busCleared,
            "the new log holds only the busCleared diagnostic");
    assert(h.bus.log().length() == 0, "no accepted event was recorded");
    assert(h.deliveries.count() == 0, "and nothing was delivered");
    assert(deliveredOps(h.deliveries, workerEndpoint.weakRef).length == 0,
            "no delivery op reached the dropped worker");
    assert(h.pauses.count() == 1, "the clear egressed no pause");
    assert(h.resumes.count() == 0, "and no resume either");

    // The sweep allocator keeps running as well: the next pause takes the next id.
    assert(h.bus.nextSweepId_ == 1, "the sweep counter survived the clear");
    auto next = h.bus.pauseAll(root).mustSucceed("a supervisor may pause again after the switch");
    assert(next.addressed == 0 && next.sweepId == 2,
            "the next sweep takes the next id: " ~ next.sweepId.to!string);
}

@("clear carrying an already-deregistered token changes nothing") unittest {
    auto h = makeHarness();
    auto root = h.bus.register("root", BusRole.supervisor, WeakAddress.init,
            ["agents"], "root").mustSucceed();
    auto gone = h.bus.register("w-1", BusRole.worker, WeakAddress.init, null,
            "worker").mustSucceed();
    h.bus.deregister("w-1", "user_stop").mustBeOk("the worker leaves before the switch");

    h.bus.clear(root).mustBeOk("the switch succeeds");
    auto before = h.bus.query();
    const beforeDiagnostics = h.bus.log().diagnostics().length;
    assert(beforeDiagnostics == 1, "the log holds the one busCleared diagnostic");

    // The clear is fire-and-forget: the body answers a dead token with a refusal value, but no one is waiting for it and it changes nothing.
    auto refusal = h.bus.clear(gone).outcomeRefusal("a dead token is refused");
    assert(refusal.code == BusError.not_permitted, formatRefusal(refusal));

    auto after = h.bus.query();
    assert(after == before, "the refused clear changed no state");
    assert(h.bus.log().diagnostics().length == beforeDiagnostics, "and appended no diagnostic");
    assert(h.bus.log().length() == 0, "the accepted log stays empty");
}
