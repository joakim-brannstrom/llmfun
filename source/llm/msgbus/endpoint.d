/// The delivery contract a participant implements, and the one call a participant makes on its client.
/// The bus reaches a participant only by a mailbox put, so a receiver's parameter types must match exactly.
module llm.msgbus.endpoint;

import my.actor : ActorShell, Channel, WeakAddress;

import llm.msgbus.types : BusBatch;

/// The delivery contract a participant implements.
/// Reached only by a mailbox put (`dynSend(addr, "busDeliver", batch)`), never by a synchronous call, so the parameter types must match exactly or the message is silently dropped.
interface BusEndpoint {
    /// Delivers one batch of envelopes to this participant. The participant answers nothing here, because a reply is a new message through its client.
    /// Params:
    ///   batch = one or more envelopes, more only when an attachment buffer is flushed on attach. Each item carries its own message id, and the receiver orders its pending list by it. `items` is borrowed, so copy it to keep the batch. The payloads are immutable and may be shared.
    void busDeliver(BusBatch batch);

    /// Tells the participant to stop: it is a member of sweep `sweepId`.
    /// Params:
    ///   sweepId = the sweep this pause belongs to. The participant acks it with `calls.pauseAck(sweepId)` once it has actually stopped.
    /// A participant that never acks stays in the sweep and is reported there, which is why the bus needs no heartbeat. A participant that has never run has no endpoint, counts as already stopped and is not addressed.
    void busPause(ulong sweepId);

    /// The pause is over: start a run from your pending list if it is not empty.
    /// Sent once to every participant the pause told to stop, after `system_resumed` is published. It carries no sweep id, because a resume is not acknowledged and cannot overtake the pause it lifts. A participant that was not held (the pauser, or one that attached after the release) ignores it.
    void busResume();
}

/// What a participant needs from its own client: the whole client surface towards the bus.
/// `pauseAck` is the only call the participant side makes. Everything else the bus learns from the traffic it routes.
interface BusParticipantCalls {
    /// "I have actually stopped": acks the pause of sweep `sweepId`.
    /// A second ack for the same sweep, or one from an earlier sweep, finds no entry left in `awaitingAck` and is ignored. It is `@safe` on purpose, so a `@safe` participant can ack. LDC does not reject a `@system` override of an `@safe` interface method, so the client's implementation stays a review matter.
    void pauseAck(ulong sweepId) @safe;
}

// The compile-time pin: `Channel!BusEndpoint` is how the production sink reaches a participant, and it checks each interface method at compile time - an exact parameter list and a `void` return, because a non-void method would take `Channel`'s request branch with no requesting actor (`self is null`). A changed method shape stops compiling here instead of being dropped silently by `dynSend`.
static assert(is(typeof(Channel!BusEndpoint(WeakAddress.init,
        cast(ActorShell*) null).busDeliver(BusBatch.init)) == void));
static assert(is(typeof(Channel!BusEndpoint(WeakAddress.init,
        cast(ActorShell*) null).busPause(0UL)) == void));
static assert(is(typeof(Channel!BusEndpoint(WeakAddress.init,
        cast(ActorShell*) null).busResume()) == void));
