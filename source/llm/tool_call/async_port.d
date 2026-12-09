/// Async tool results and the one seam a tool has to wait for another actor: `ToolOutcome` (re-exported by `llm.tool_call` because `ExecuteFuncResult` carries it) and the port the `msgbus_*` tools call.
/// A tool call must produce a value now, so one that has to wait reports `pending` with a call id and the turn suspends while a mailbox carries the answer. The port's parameter types are primitives and `JSONValue` only, and it imports neither `llm.msgbus` nor `llm.agent.context`, so it cannot grow.
module llm.tool_call.async_port;

import std.json : JSONValue;

import my.actor.mailbox : WeakAddress;

// Imports `llm.tool_call` although `llm.tool_call` imports this module: the result type belongs to the framework, the outcome and the port to the async layer.
import llm.tool_call : ExecuteFuncResult;

/// How a tool call ended. There is no third outcome: a refusal is `done` with `success == false`, and `success` and `msg` carry the result.
enum ToolOutcome : ubyte {
    /// A final result: the call answered now.
    done,
    /// Accepted and answered later. `ExecuteFuncResult.callId` names the batch slot the answer fills.
    pending,
}

/// The bus as a tool sees it: one call, one request, one result.
/// Every method answers with a tool-layer result - a refusal (`done` with `success == false`) or `pending` with the call id whose answer completes this batch slot. The method set is fixed and bus-shaped: a tool must not be able to address arbitrary actor methods.
interface MsgbusPort {
    /// Send a notice to one participant by id.
    ExecuteFuncResult send(string to, JSONValue data);

    /// Send a request to one participant by id. `wakeAny` lets the bus wake the callee if it is idle instead of leaving the request queued.
    ExecuteFuncResult ask(string to, JSONValue data, bool wakeAny);

    /// Answer the request with this id.
    ExecuteFuncResult reply(ulong requestId, JSONValue data);

    /// Send a notice to every subscriber of a topic.
    ExecuteFuncResult publish(string topic, JSONValue data);

    /// Create a topic, or return the one that already exists. `isShared` makes it writable by everyone instead of only by its owner.
    ExecuteFuncResult createTopic(string topic, bool isShared);

    /// Stop receiving a topic's traffic.
    ExecuteFuncResult unsubscribe(string topic);

    /// List the topics of this session; the rendering is the result text.
    ExecuteFuncResult topics();

    /// Schedule a notice to this participant `afterSeconds` from now, carrying `note`.
    ExecuteFuncResult wake(long afterSeconds, string note);

    /// Ask every other participant to pause.
    ExecuteFuncResult pauseAll();

    /// Lift a pause.
    ExecuteFuncResult resumeAll();
}

/// The participant-side calls: the agent actor's, never a tool's - which is why they are not on `MsgbusPort`. Fire and forget: none of these answers, so none returns a result.
/// `attach` is the one call that names an actor address, `clear` is the session switch. `@safe` on purpose, like `BusParticipantCalls.pauseAck`: the agent actor calls these from `@safe` code.
interface MsgbusControl {
    /// The one endpoint call. The endpoint is written at most once.
    void attach(WeakAddress endpoint) @safe;

    /// "I have actually stopped."
    void pauseAck(ulong sweepId) @safe;

    /// Reset the bus for a new session; the caller's participant survives.
    void clear() @safe;

    /// Ask the bus what this participant still has open: the re-injection that follows a compression.
    /// The reply is not a tool result - the bus actor answers `pendingSummary(text, sessionId)` at the endpoint `attach` recorded, and the agent actor appends the block. The answer carries the session stamp it was asked under, so an answer a session switch overtook is dropped. Fire and forget. A handle with no attached endpoint sends nothing.
    void requestPendingSummary(string sessionId) @safe;

    /// Ask the bus for its counters: the bus actor answers `busCountersSnapshot(counters)` at the endpoint `attach` recorded, and the agent actor publishes them on the metric file - once after the session-switch clear, once when the agent's shutdown begins.
    /// Fire and forget. A handle with no attached endpoint sends nothing.
    void requestCounters() @safe;
}
