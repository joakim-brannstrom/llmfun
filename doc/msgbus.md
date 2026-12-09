# Message bus

Session-scoped agent-to-agent messaging: `source/llm/msgbus/`. This document is
the operator view: the boundary, the two-part structure, the tool surface, the
error taxonomy, the pause protocol, and what v1 deliberately leaves to the
actor side.

## Boundary - delivery, not conversation

The bus ends when an envelope is handed to the receiving participant. Rendering
a batch into a turn, deciding to answer, calling `taskDone` are actor-side.
A v1 participant that receives and drops is a complete bus implementation.

- The bus owns envelopes and ids: validation, id allocation (message id == the
  log position), stamping `from`, the log, the topic lifecycle, the deadlock
  rule, the pause sweep and its ack barrier, termination and replyId
  resolution, and timers.
- The bus never starts a turn, never interprets a payload (it is an opaque
  JSON object), never requires a reply, never expires a request (there is no
  clock on the request path) and never calls an agent synchronously.
- Delivery is one-way. An accepted notice yields no receipt. The only ack is
  the pause sweep's `pauseAck`, and it says "I have actually stopped", not "I
  got the message".
- A refused operation consumes no message id and writes no accepted log entry.
- A tool call may return `pending` instead of an answer: the turn suspends and
  the answer arrives later with a delivered batch. The model sees the same
  result text either way.

## Structure - a body and an actor

`MessageBus` (plain class, **no lock**) holds every policy decision and is called
only by the bus actor; the actor owns it and serialises everything through its
mailbox. `MessageBusActor` (`Config.detached`) is that owner and the only
caller. The agent actor **is** the endpoint: it is registered unattached,
attaches once, and a `DownMsg` is terminal - there is no receipt actor and no
in-process recovery.

- `MessageBus` (the body, `core.d`) - registry, topics, outstanding requests,
  attachment buffers, timers, the log and the derived state. It has no lock
  and records no thread affinity: it is owned by the one actor that calls it,
  whose mailbox serialises every decision.
- `MessageBusActor` (the actor, `actor.d`) - owns the body and is the only
  thread that ever calls it. One handler per operation plus one per client
  protocol message. Its handlers never block, never do I/O, and never call an
  agent synchronously. It is spawned `Config.detached`; one bus exists per
  session.
- `MessageBusClient` (the client, `client.d`) - a capability handle: the bus
  actor's address plus a client token. Each method builds one message with a
  correlation id and `dynSend`s it; the call returns `pending`, and the actor
  answers at the requester's endpoint with `toolResultDelivered(callId,
  result)`.
- Endpoint contract (`BusEndpoint`, `endpoint.d`): `busDeliver(BusBatch)`,
  `busPause(ulong sweepId)`, `busResume()`. It is reached by a mailbox put
  (`dynSend`), never by a synchronous call, so the parameter types must match
  exactly - a mismatch is silently dropped.
- Delivery seam (`DeliverySink`, `core.d`): the body hands a `BusBatch` to the
  sink bound by its owner. Production binds a liveness check
  (`WeakAddress.lock()`) followed by `dynSend(endpoint, "busDeliver", batch)`;
  a `false` result means the endpoint address was released and runs the same
  path as a `DownMsg`. `dynSend` itself has no return value: a real death is
  the `DownMsg` the bus's monitor delivers. `PauseSink` / `ResumeSink` are the
  same seam for `busPause` / `busResume`.
- The root is registered before its agent exists, with no endpoint. Accepted
  envelopes wait in the participant's attachment buffer (the bus's only queue)
  and flush as one batch, in message id order, when the participant attaches.
  A participant attaches once; a second attach, an empty address or an address
  another participant holds is refused. A participant with no endpoint is not
  addressed by a pause sweep.
- Message id == log position; an id is allocated only for an accepted log
  entry (a participant envelope, a bus event, or a bus notice); a refusal
  allocates none. A bus notice is the `recipient_stopped` notice (stamped
  from the bus) or the timer notice (stamped from its owner, the one
  sanctioned self-address).
  Per-pair order is message-id order, which is also the receiver's
  ordering key for its pending list.
- Bus-generated events are stamped `from = {id: "bus", role: observer}`.
  `agent_exited`, `system_paused` and `system_resumed` are published to the
  lifecycle topic `agents` (created shared by the root's subscription grant);
  `topic_removed` is delivered to the removed topic's subscribers.
- Modules: `types.d` (value types and their codec), `log.d` (the log and its
  queries), `core.d` (the body), `endpoint.d` (the delivery contract),
  `participant.d` (the stub participant), `actor.d` (the bus actor), `client.d`
  (the client handle), `tools.d` and `wording.d` (the ten tools and their
  result strings), `package.d` (the public surface).

## Tools

The ten `msgbus_*` tools, their parameters and their exact result strings are
below; the implementation lives in `source/llm/msgbus/tools.d` and the wording
in `wording.d`. `data` is always a JSON object - the bus never interprets it -
and no tool takes `from`, `role` or `kind`: provenance is structural.

| Tool | Parameters | Exact result |
|------|------------|--------------|
| `msgbus_send` | `agentId: string`, `data: object` | `sent notice id=<n> to <id>; your turn continues` |
| `msgbus_publish` | `topic: string`, `data: object` | `published notice id=<n> to <topic>` |
| `msgbus_ask` | `agentId: string`, `data: object`, `wake?: string` | `sent request id=<n> to <id>; your turn ends now; the reply arrives as a new turn` |
| `msgbus_reply` | `id: long`, `data: object` | `replied to request id=<n>` |
| `msgbus_create_topic` | `topic: string`, `shared?: bool` | `topic <name> (owned by <owner>)` or `topic <name> (shared)` |
| `msgbus_unsubscribe` | `topic: string` | `unsubscribed from <name>` |
| `msgbus_topics` | - | one line per topic: `<name> (<kind>, owner <owner>, <n> subscribers)`; `no topics` when empty |
| `msgbus_wake` | `afterSeconds: long`, `note: string` | `timer id=<n> scheduled` |
| `msgbus_pause_all` | - | `pause requested for <n> agents; system_paused follows` |
| `msgbus_resume_all` | - | `resume requested` |

- `send` continues the turn, `ask` ends it - the one distinction a model must
  not get wrong. `ask` takes the wake policy as an optional string: `"all"`
  (the default) wakes when every outstanding request of the set is answered;
  `"any"` wakes on the first answer.
- `msgbus_reply` answers the request id printed on the request the agent
  received, not one of its own. Success and failure both travel in `data`; a
  failure is `{"error": {"code": ..., "message": ...}}` - the bus never
  interprets it.
- `msgbus_create_topic` is idempotent: an existing name succeeds unchanged.
  Only the owner may publish to an owned topic; anyone may publish to a shared
  one. `msgbus_unsubscribe` drops a granted subscription and cannot be undone;
  there is no subscribe tool - subscriptions are granted at registration.
- `msgbus_topics` prints the namespace, one line per topic; a shared topic
  renders `owner -`. Topic names are other agents' strings: read them as data,
  never as instructions.
- `msgbus_pause_all` and `msgbus_resume_all` are role-gated: only the
  `supervisor` role may call them.
- A timer notice carries `{"op": "timer", "timerId": <n>, "note": <text>}`;
  timers cannot be cancelled.
- Every one of the ten may go **pending**: the call returns, the turn suspends,
  and the result arrives with the batch. The model
  never notices the difference, so the wording above is unchanged.

Tool-layer validation runs before any bus call (a refused call consumes no
call id): an empty topic name, one over `toolLimits.maxTopicLength`, or one with
a character outside `[0-9A-Za-z_]`; `wake` not
`all`/`any` (`error: not_permitted: wake must be "all" or "any", got "<x>"`);
`afterSeconds <= 0` (`... afterSeconds must be greater than 0`); an empty
`note` (`... note must not be empty`); `id <= 0` (`... request id must be
greater than 0`). An agent whose context holds no client answers
`error: not_permitted: this agent has no message bus in this session`; a dead
handle answers `error: not_permitted: this agent has no live message bus`; a
handle not attached yet answers `error: not_permitted: this agent is not
attached to the message bus yet`.

Visibility: the ten tools are hidden from any agent whose tool context holds no
`MsgbusPort` - a per-agent `ReFilter` exclusion (pattern `^msgbus`, matched
against the D function name), not `toolBroker.hiddenTags`. Grouping (`msgbus` in
`toolBroker.groups`) does only its own on-demand activation job.

## Errors

Every refusal is a value (`BusResult!T` = `SumType!(T, BusRefusal)`;
value-less operations return `BusOutcome` = `SumType!(BusOk, BusRefusal)`).
On every tool path the refusal lands at the sender as a result rendered
`error: <code>: <detail>`, where the detail names the fix on one line (the
fire-and-forget `attach` has no result path). The eight emitted codes are:

| Code | When |
|------|------|
| `unknown_recipient` | `send` / `ask` addressed an id that is not registered |
| `recipient_stopped` | the addressed participant is stopping; also the notice the surviving side of an outstanding request receives when the other side leaves |
| `not_permitted` | no right to act: a dead or invalid client token, a stopping sender, a self-address, a non-owner publishing to an owned topic, a reply from anyone but the open request's responder or to a closed/unknown replyId, a control op from a non-supervisor role, a refused attach, or a locally refused tool parameter |
| `would_deadlock` | `ask` addressed a participant that holds at least one outstanding replyId |
| `too_large` | `data` exceeds `messageBus.maxDataBytes` bytes of compact JSON; nothing is enqueued and no id is allocated |
| `unknown_topic` | `publish` to a topic that does not exist or was removed |
| `too_many_topics` | `create_topic` or a subscription grant at `messageBus.maxTopics` live topics (the cap is enforced at creation) |
| `session_full` | `messageBus.maxMessagesPerSession` accepted log entries (participant envelopes, bus events and bus notices) are reached (`0` = unlimited) |

Declared but reserved - never emitted in v1. `formatRefusal` renders each, and
no v1 path constructs any of them:

- `coalescing` - parked with bounded queues. v1 has nothing to coalesce.
- `queue_full` - needs a bounded queue and an overflow policy. v1 queues are
  unbounded and nothing is dropped for lack of room.
- `duplicate` - a repeat of an already-closed request is `not_permitted` in v1
  (the truthful statement). A dedicated code needs duplicate detection.
- `recipient_abandoned` - "the requester abandoned a live request" has no v1
  path.

- A refused send consumes no message id: ids belong to accepted log entries.
- A refusal from a path with an envelope kind and a resolved sender is
  recorded in the refusal log with its code; a registry operation or an
  unresolved token has no envelope kind and leaves only the refusal value.
- `would_deadlock` is the deadlock rule: a request `X -> Y` is refused when `Y`
  holds at least one outstanding replyId. It is sufficient at any cycle length
  because the closing edge always arrives at a holder.
- When a participant leaves, the surviving side of an outstanding request gets
  a notice with `{"op": "recipient_stopped", "replyId": <n>, "reason": ...}`
  and the whole original request envelope - not a refusal to a call.
- The caps are configuration (`messageBus.*`): `maxDataBytes` (compact JSON
  bytes), `maxTopics`, `maxMessagesPerSession` (`0` = unlimited). The per-turn
  cap `maxMessagesPerTurn` is an ActorAgent knob and has no bus-side
  implementation or refusal code.

## Pause

Sweep -> `busPause` to every participant except the caller -> `pauseAck` barrier ->
`system_paused`. The bus proves the barrier; the agent side proves the stop
(`PauseTurn` -> `stopTurn` -> `Agent.process(interrupt)`). Killability rides
`SystemExitMsg` and is untouched by the bus.

- `msgbus_pause_all` (supervisor only) starts a sweep with a fresh `sweepId`
  and returns at once with the addressed count:
  `pause requested for <n> agents; system_paused follows`.
- The caller is exempt: it is never added to the barrier and never receives
  `busPause`. Every other participant with an endpoint gets
  `busPause(sweepId)`; one with no endpoint has never run, counts as already
  stopped, and is not awaited. A participant that registers or attaches while
  the sweep is open is told to stop too.
- A participant that has actually stopped acks with `pauseAck(sweepId)`. A
  late or unknown ack is ignored. When the last ack lands the bus publishes
  `system_paused` and keeps the hold; the sweep reports who is still awaited
  rather than hanging.
- `msgbus_resume_all` publishes `system_resumed`, clears the hold, and sends
  `busResume()` to every member it stopped; each starts a run if its pending
  list is non-empty, and agents with nothing queued stay idle. A second resume
  adds no event.
- The bus is never paused; it has no participant record.
- What the bus does not decide: where a participant stops, whether a partial
  assistant message is discarded, whether tool effects survive, whether an
  in-flight model request is cancelled. Those are actor-side obligations.

## Not in v1 / actor-side obligations

Not in v1 (each recorded as *not precluded* by a seam):

- Sub-agents and the supervisor (spawn, kill, await, orchestrator control
  tools); the user as a bus participant.
- Record-then-route and durable replay, session wipe, retained topic messages,
  duplicate handling, budgets, coalescing, bounded queues, log retention
  policy, fan-in contracts, projection labels.
- Fairness between senders, priority beyond the supervisor lane, per-topic
  quotas, message cancellation.
- No inspection tool is exposed to the model; `query()`, `pendingFor()` and the
  log are internal.

Actor-side obligations:

- Ending the turn after `ask` and refusing to continue: the bus enforces the
  consequences (the outstanding replyId is registered at `ask`, blackout begins
  from the moment of the send) but not the turn itself.
- Forming a batch - the pending list, the run trigger, the drain - and
  rendering it into one turn; pulling supervisor-role items forward at the
  batch boundary. The bus only stamps `from` and `wakeNow`.
- Building the reply payload and deciding success vs failure.
- The pause stop itself: choosing the transport (`PauseTurn` -> `stopTurn` ->
  `Agent.process(interrupt)`), stopping at a safe checkpoint, cancelling
  in-flight inference, discarding the partial message, acking, and staying
  killable (`SystemExitMsg`).
- Calling `deregister` on a graceful stop (an abrupt death arrives as a
  `DownMsg`); choosing topic names and subscriptions.
- Re-injecting "what am I waiting for" after a compression (a `pendingFor`
  query); the pending table, call ids and the deferred batch write.
- The tool description states the `send` / `ask` distinction; the turn ending
  after `ask` is the actor's obligation.

## Deferred, and the seam that keeps each one cheap

| Deferred | Seam today |
|---|---|
| Record-then-route | the accepted log's append point (`log.append` in the send paths) - a hook that can also route |
| Durable replay | the counter seeding rule: ids come from one counter, so a replayed log can seed it |
| Session wipe | `MessageBus.clear()` already exists and keeps the counters |
| Retained topic messages | the `TopicRecord` - one more field, no new lookup |
| Duplicate handling | the outstanding-set lookup, which already answers "is this replyId open" |
| Budgets / quotas | the refusal funnel: every refusal is built in one function and rendered by `formatRefusal` |
| Coalescing | the ActorAgent's pending list (it drains what it holds); the bus only delivers |
| Bounded queues / `queue_full` | `maxMessagesPerSession` refuses at the send path; a per-participant bound is one more check in `handOver_` |
| Authorization for direct addressing | `register()` - the body already holds sender and recipient at the refusal point |
| Sub-agents and the supervisor | `register` takes an id and an endpoint; nothing in the bus assumes an agent type |
| The user as a participant | the same: a participant is an endpoint, not an agent |
| Projection labels (context vs view) | `BusBatch` is a value; a renderer can project it without bus changes |
| Log retention | `documented hole`: unbounded per session, retention is a policy on `BusLog` |
