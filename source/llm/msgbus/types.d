/// Message bus value types: identifiers, roles, kinds, targets, the request and reply envelopes, the hand-over batch, the refusal codes and their JSON codec.
/// Values and pure helpers only - no state, no clock, no logging.
module llm.msgbus.types;

import std.conv : to;
import std.json : JSONValue, JSONType;
import std.sumtype : SumType, match;

/// Readable, allocated by the bus: "root", "w-3", "w-3-1".
alias ParticipantId = string;
/// "[a-z0-9_]+", at most `ToolLimits.maxTopicLength` characters.
alias TopicName = string;

/// What a participant may do. `supervisor` is the one privileged role: it may stop and release the whole session, and its items ride the priority lane.
/// `worker` is every agent that does the work. `observer` holds neither work nor control, and it is also the role the bus stamps on its own events - an orchestrator is a supervisor whose *duty* is coordination, not a different rank.
enum BusRole : ubyte {
    supervisor,
    worker,
    observer
}

enum BusKind : ubyte {
    request,
    reply,
    notice,
    event
}
/// `shared` is a D keyword, so the member is `shared_` while its name - and the JSON spelling - stays "shared" (same device as `CompressionMode.auto_`).
enum BusTopicKind : ubyte {
    owned,
    shared_
}
/// Wake policy of an outstanding request set: `all` = when every request of the set is answered, `any` = at the first answer.
enum BusWake : ubyte {
    all,
    any
}

/// The role a configured `rootRole` name denotes: the inverse of `toName`.
/// `messageBusRoles` (`llm.config`) is the closed set the config validates against, and the unittest below walks that list - the drift guard between the two name lists. Throws naming the value so a typo is diagnosable.
BusRole busRoleFromName(string name) @safe pure {
    import llm.config : messageBusRoles;
    import std.traits : EnumMembers;

    switch (name) {
        static foreach (role; EnumMembers!BusRole) {
    case role.toName:
            return role;
        }
    default:
        throw new Exception(
                "unknown message bus role '" ~ name ~ "'; expected one of "
                ~ messageBusRoles.to!string);
    }
}

string toName(BusRole role) @safe pure nothrow {
    final switch (role) {
    case BusRole.supervisor:
        return "supervisor";
    case BusRole.worker:
        return "worker";
    case BusRole.observer:
        return "observer";
    }
}

string toName(BusKind kind) @safe pure nothrow {
    final switch (kind) {
    case BusKind.request:
        return "request";
    case BusKind.reply:
        return "reply";
    case BusKind.notice:
        return "notice";
    case BusKind.event:
        return "event";
    }
}

string toName(BusTopicKind kind) @safe pure nothrow {
    final switch (kind) {
    case BusTopicKind.owned:
        return "owned";
    case BusTopicKind.shared_:
        return "shared";
    }
}

string toName(BusWake wake) @safe pure nothrow {
    final switch (wake) {
    case BusWake.all:
        return "all";
    case BusWake.any:
        return "any";
    }
}

/// What a client presents. Opaque: a monotonically increasing registration serial, never rendered into a tool result.
struct ClientToken {
    ulong serial; /// 0 = invalid / never issued
    bool valid() const @safe pure nothrow {
        return serial != 0;
    }
}

/// Stamped by the bus, never sent by a participant: nothing an agent writes carries authority, so `from` cannot be forged.
struct BusFrom {
    ParticipantId id;
    BusRole role;
}

struct ParticipantTarget {
    ParticipantId id;
}

struct TopicTarget {
    TopicName topic;
}

/// Exactly one of the two, structurally - not by `invariant`, which `-release` removes.
alias BusTarget = SumType!(ParticipantTarget, TopicTarget);

struct BusEnvelope {
    ulong id; /// message id == log position
    BusKind kind;
    BusFrom from;
    BusTarget to;
    ulong replyId; /// replies only, 0 otherwise
    /// Opaque to the bus, a JSON object, size-capped (`dataBytes`).
    /// Borrowed, not copied: `JSONValue` copies share their payload, and the size was measured once at accept. Nothing may mutate it after that - the accept seam owns it and hands the receiver a copy.
    JSONValue data;
}

struct BusBatchItem {
    ulong id;
    BusKind kind;
    BusFrom from;
    JSONValue data; /// borrowed, immutable after acceptance - see `BusEnvelope.data`
    ulong replyId; /// replies only
    BusEnvelope request; /// replies only: the whole request
    bool wakeNow; /// stamped by the bus at delivery
}

/// One hand-over. No sequence number: the receiver orders by message id.
struct BusBatch {
    BusBatchItem[] items;
}

/// v1 refusal codes. `toName` is a final switch so a new member cannot be forgotten.
/// The four members after `session_full` are reserved: declared and renderable, but never emitted in v1 (each carries the reason it is parked).
enum BusError : ubyte {
    unknown_recipient,
    recipient_stopped,
    not_permitted,
    would_deadlock,
    too_large,
    unknown_topic,
    too_many_topics,
    session_full,
    /// Reserved: coalescing was parked with bounded queues.
    coalescing,
    /// Reserved: needs a bounded queue and an overflow policy. V1 queues are unbounded and nothing is dropped for lack of room.
    queue_full,
    /// Reserved: a repeat of an already-closed request is `not_permitted` in v1 (the truthful statement). A dedicated code needs duplicate detection.
    duplicate,
    /// Reserved: "the requester abandoned a live request" has no v1 path.
    recipient_abandoned,
}

string toName(BusError code) @safe pure nothrow {
    final switch (code) {
    case BusError.unknown_recipient:
        return "unknown_recipient";
    case BusError.recipient_stopped:
        return "recipient_stopped";
    case BusError.not_permitted:
        return "not_permitted";
    case BusError.would_deadlock:
        return "would_deadlock";
    case BusError.too_large:
        return "too_large";
    case BusError.unknown_topic:
        return "unknown_topic";
    case BusError.too_many_topics:
        return "too_many_topics";
    case BusError.session_full:
        return "session_full";
    case BusError.coalescing:
        return "coalescing";
    case BusError.queue_full:
        return "queue_full";
    case BusError.duplicate:
        return "duplicate";
    case BusError.recipient_abandoned:
        return "recipient_abandoned";
    }
}

struct BusRefusal {
    BusError code;
    string detail; /// names the fix, one line
}

/// Success or a typed refusal - never both.
alias BusResult(T) = SumType!(T, BusRefusal);

/// The outcome of an operation that returns no value. `BusRefusal` alone cannot express success.
struct BusOk {
}

alias BusOutcome = SumType!(BusOk, BusRefusal);

/// `error: <code>: <detail>` - the exact tool-result shape.
string formatRefusal(BusRefusal r) @safe pure {
    return "error: " ~ r.code.toName ~ ": " ~ r.detail;
}

/// Length of the compact JSON serialization of `data`, measured once at send.
/// The `int` narrowing is deliberate: `maxDataBytes` is a `long` but a payload anywhere near 2 GiB is rejected long before this point (the tool argument limits bound it by orders of magnitude).
int dataBytes(const JSONValue data) @safe {
    import std.json : toJSON;

    return cast(int) toJSON(data).length;
}

// Query types (`query()`, `pendingFor`, `topics`).
struct BusParticipantInfo {
    ParticipantId id;
    BusRole role;
    string state; /// "stopped"|"paused"|"starting"|"busy"|"waiting"|"idle", in that precedence
    size_t queueDepth;
    size_t outstandingHeld;
    size_t outstandingOwed;
}

struct BusTopicInfo {
    TopicName name;
    BusTopicKind kind;
    ParticipantId owner;
    size_t subscriberCount;
}

struct BusOutstandingInfo {
    ulong replyId;
    ParticipantId requester;
    ParticipantId responder;
}

struct BusSweepInfo {
    bool inProgress;
    ulong sweepId;
    size_t awaitingAck;
}

/// The bus's cumulative telemetry: accepted calls by kind, the sink calls and the items they carried, and the refused calls by code, counted in the handler that makes the decision it counts.
/// Never reset: `clear()` drops the session's state, not the process's history. `maxAttachmentDepth` is the attachment buffer's high-water mark - the deepest a participant's buffer has ever been, not a total. There is no other queue to measure: the pending list belongs to the ActorAgent.
struct BusCounters {
    ulong sends; // accepted notices to an id
    ulong publishes; // accepted topic notices
    ulong asks; // accepted requests
    ulong replies; // accepted replies
    ulong events; // bus-generated events
    ulong deliveries; // sink calls with a non-empty batch
    ulong deliveredItems; // envelopes actually handed over
    size_t lastFlushItems; // size of the most recent multi-item batch (only an `attach` flush produces one)
    size_t maxAttachmentDepth; // high-water mark of the attachment buffer
    size_t[BusError] refusals; // refused calls by code (the refusals the funnel logs; a refusal with no log entry is not counted)
}

struct BusSnapshot {
    BusParticipantInfo[] participants;
    BusTopicInfo[] topics;
    BusOutstandingInfo[] outstanding;
    BusSweepInfo sweep;
    bool wedged;
    size_t acceptedCount;
    size_t refusalCount;
    ulong nextId;
    /// The cumulative counters, read by the two explicit emission moments - never polled.
    BusCounters counters;
}

// Codec: envelope <-> JSON, batch <-> JSON. `data` travels as-is.

/// The wire field names, spelled once so encode and decode cannot drift.
private enum fieldId = "id";
private enum fieldKind = "kind";
private enum fieldFrom = "from";
private enum fieldTo = "to";
private enum fieldReplyId = "replyId";
private enum fieldData = "data";
private enum fieldRole = "role";
private enum fieldTopic = "topic";
private enum fieldItems = "items";
private enum fieldRequest = "request";
private enum fieldWakeNow = "wakeNow";
private enum targetKindParticipant = "participant";
private enum targetKindTopic = "topic";

/// Throws `Exception` naming the field when `data` is not a JSON object - the decoder rejects it, so the encoder must too or the codec would not be closed under `encode` (a record nothing can read back).
JSONValue encodeEnvelope(const BusEnvelope env) @safe {
    JSONValue json = JSONValue.emptyOrderedObject;
    json[fieldId] = JSONValue(env.id);
    json[fieldKind] = JSONValue(env.kind.toName);
    json[fieldFrom] = encodeFrom(env.from);
    json[fieldTo] = encodeTarget(env.to);
    json[fieldReplyId] = JSONValue(env.replyId);
    requireObject(env.data, "envelope." ~ fieldData);
    json[fieldData] = env.data;
    return json;
}

/// Throws `Exception` naming the field when a field is missing or malformed.
BusEnvelope decodeEnvelope(JSONValue json) @safe {
    requireObject(json, "envelope");
    auto id = ulongField(json, fieldId, "envelope");
    auto kind = enumField!BusKind(json, fieldKind, "envelope");
    auto from = decodeFrom(requireMember(json, fieldFrom, "envelope"), "envelope.from");
    auto target = decodeTarget(requireMember(json, fieldTo, "envelope"), "envelope.to");
    ulong replyId;
    if (auto raw = fieldReplyId in json)
        replyId = ulongValue(*raw, "envelope." ~ fieldReplyId);
    JSONValue data = JSONValue.emptyObject;
    if (auto raw = fieldData in json) {
        requireObject(*raw, "envelope." ~ fieldData);
        data = *raw;
    }
    // One literal, no member assignment: assigning into a SumType member is @system (its other members hold indirections), constructing it is not.
    return BusEnvelope(id, kind, from, target, replyId, data);
}

JSONValue encodeBatch(const BusBatch batch) @safe {
    JSONValue[] items;
    foreach (item; batch.items)
        items ~= encodeBatchItem(item);
    JSONValue json = JSONValue.emptyOrderedObject;
    json[fieldItems] = JSONValue(items);
    return json;
}

/// Throws `Exception` naming the field when a field is missing or malformed.
BusBatch decodeBatch(JSONValue json) @safe {
    requireObject(json, "batch");
    auto rawItems = requireMember(json, fieldItems, "batch");
    if (rawItems.type != JSONType.array)
        throw new Exception("batch." ~ fieldItems ~ ": expected an array");
    BusBatch batch;
    foreach (item; rawItems.arrayNoRef)
        batch.items ~= decodeBatchItem(item);
    return batch;
}

private JSONValue encodeBatchItem(const BusBatchItem item) @safe {
    JSONValue json = JSONValue.emptyOrderedObject;
    json[fieldId] = JSONValue(item.id);
    json[fieldKind] = JSONValue(item.kind.toName);
    json[fieldFrom] = encodeFrom(item.from);
    json[fieldReplyId] = JSONValue(item.replyId);
    json[fieldWakeNow] = JSONValue(item.wakeNow);
    requireObject(item.data, "batch item." ~ fieldData);
    json[fieldData] = item.data;
    // A reply carries the whole request it answers, so the receiver can attribute the answer. Nothing else does.
    if (item.kind == BusKind.reply) {
        requireAnsweredRequest(item.request, item.replyId);
        json[fieldRequest] = encodeEnvelope(item.request);
    }
    return json;
}

private BusBatchItem decodeBatchItem(JSONValue json) @safe {
    requireObject(json, "batch item");
    auto id = ulongField(json, fieldId, "batch item");
    auto kind = enumField!BusKind(json, fieldKind, "batch item");
    auto from = decodeFrom(requireMember(json, fieldFrom, "batch item"), "batch item.from");
    ulong replyId;
    if (auto raw = fieldReplyId in json)
        replyId = ulongValue(*raw, "batch item." ~ fieldReplyId);
    JSONValue data = JSONValue.emptyObject;
    if (auto raw = fieldData in json) {
        requireObject(*raw, "batch item." ~ fieldData);
        data = *raw;
    }
    bool wakeNow;
    if (auto raw = fieldWakeNow in json) {
        if (raw.type != JSONType.true_ && raw.type != JSONType.false_)
            throw new Exception("batch item." ~ fieldWakeNow ~ ": expected a boolean");
        wakeNow = raw.boolean;
    }
    // One literal, no member assignment - see decodeEnvelope.
    return BusBatchItem(id, kind, from, data, replyId, answeredRequest(json,
            kind, replyId), wakeNow);
}

/// The whole request a reply answers. A reply without one is malformed: decoding fails instead of silently losing the attribution.
private BusEnvelope answeredRequest(JSONValue json, BusKind kind, ulong replyId) @safe {
    if (kind != BusKind.reply)
        return BusEnvelope.init;
    auto raw = fieldRequest in json;
    if (raw is null)
        throw new Exception(
                "batch item." ~ fieldRequest ~ ": a reply must carry the request it answers");
    auto request = decodeEnvelope(*raw);
    requireAnsweredRequest(request, replyId);
    return request;
}

/// The attribution rule, shared by the encoder and the decoder: a reply carries a real request (id 0 is the "no request" marker) and that request's id is the item's `replyId`.
private void requireAnsweredRequest(const BusEnvelope request, ulong replyId) @safe {
    if (request.id == 0)
        throw new Exception(
                "batch item." ~ fieldRequest ~ ": a reply must carry the request it answers");
    if (request.id != replyId)
        throw new Exception("batch item." ~ fieldRequest ~ "." ~ fieldId ~ ": request id " ~ request.id.to!string
                ~ " does not match the item's " ~ fieldReplyId ~ " " ~ replyId.to!string);
}

private JSONValue encodeFrom(const BusFrom from) @safe {
    JSONValue json = JSONValue.emptyOrderedObject;
    json[fieldId] = JSONValue(from.id);
    json[fieldRole] = JSONValue(from.role.toName);
    return json;
}

private BusFrom decodeFrom(JSONValue json, string field) @safe {
    requireObject(json, field);
    return BusFrom(stringField(json, fieldId, field), enumField!BusRole(json, fieldRole, field));
}

private JSONValue encodeTarget(const BusTarget target) @safe {
    JSONValue json = JSONValue.emptyOrderedObject;
    target.match!((ParticipantTarget p) {
        json[fieldKind] = JSONValue(targetKindParticipant);
        json[fieldId] = JSONValue(p.id);
    }, (TopicTarget t) {
        json[fieldKind] = JSONValue(targetKindTopic);
        json[fieldTopic] = JSONValue(t.topic);
    },);
    return json;
}

private BusTarget decodeTarget(JSONValue json, string field) @safe {
    requireObject(json, field);
    auto id = fieldId in json;
    auto topic = fieldTopic in json;
    if ((id is null) == (topic is null))
        throw new Exception(
                field ~ ": exactly one of '" ~ fieldId ~ "' or '" ~ fieldTopic ~ "' is required");
    if (auto kind = fieldKind in json) {
        if (kind.type != JSONType.string)
            throw new Exception(field ~ "." ~ fieldKind ~ ": expected a string");
        const expected = id !is null ? targetKindParticipant : targetKindTopic;
        if (kind.str != expected)
            throw new Exception(field ~ "." ~ fieldKind ~ ": '" ~ kind.str ~ "' does not match the target key '" ~ (
                    id !is null ? fieldId : fieldTopic) ~ "'");
    }
    if (id !is null) {
        if (id.type != JSONType.string)
            throw new Exception(field ~ "." ~ fieldId ~ ": expected a string");
        return BusTarget(ParticipantTarget(id.str));
    }
    if (topic.type != JSONType.string)
        throw new Exception(field ~ "." ~ fieldTopic ~ ": expected a string");
    return BusTarget(TopicTarget(topic.str));
}

private void requireObject(JSONValue json, string field) @safe {
    if (json.type != JSONType.object)
        throw new Exception(field ~ ": expected a JSON object, got " ~ json.type.to!string);
}

private JSONValue requireMember(JSONValue json, string key, string field) @safe {
    if (auto member = key in json)
        return *member;
    throw new Exception(field ~ ": missing field '" ~ key ~ "'");
}

private string stringField(JSONValue json, string key, string field) @safe {
    auto member = requireMember(json, key, field);
    if (member.type != JSONType.string)
        throw new Exception(field ~ "." ~ key ~ ": expected a string");
    return member.str;
}

private ulong ulongField(JSONValue json, string key, string field) @safe {
    return ulongValue(requireMember(json, key, field), field ~ "." ~ key);
}

private ulong ulongValue(JSONValue value, string field) @safe {
    final switch (value.type) {
    case JSONType.uinteger:
        return value.uinteger;
    case JSONType.integer:
        if (value.integer < 0)
            throw new Exception(
                    field ~ ": must not be negative, got " ~ value.integer.to!string);
        return cast(ulong) value.integer;
    case JSONType.null_:
    case JSONType.string:
    case JSONType.float_:
    case JSONType.array:
    case JSONType.object:
    case JSONType.true_:
    case JSONType.false_:
        throw new Exception(field ~ ": expected a non-negative integer");
    }
}

private T enumField(T)(JSONValue json, string key, string field) @safe {
    return enumFromName!T(field ~ "." ~ key, stringField(json, key, field));
}

/// Parses the *rendered* name (`toName`), not the D identifier: `shared_` is the identifier for the rendered "shared", and `toName`/`enumFromName` must stay symmetric for every enum that has a `toName`.
private T enumFromName(T)(string field, string name) @safe pure {
    import std.traits : EnumMembers;

    static foreach (member; EnumMembers!T)
        if (name == member.toName)
            return member;
    throw new Exception(field ~ ": unknown value '" ~ name ~ "'; expected one of " ~ enumNameList!T);
}

private string enumNameList(T)() @safe pure {
    import std.array : join;
    import std.traits : EnumMembers;

    string[] names;
    static foreach (member; EnumMembers!T)
        names ~= member.toName;
    return names.join(", ");
}

@("every refusal code has a unique, non-empty name") unittest {
    import std.algorithm : canFind;
    import std.traits : EnumMembers;

    string[] names;
    static foreach (code; EnumMembers!BusError) {
        {
            const name = code.toName;
            assert(name.length > 0, "BusError." ~ code.stringof ~ " has no name");
            assert(!names.canFind(name), "duplicate refusal name: " ~ name);
            names ~= name;
        }
    }
    assert(names.length == [EnumMembers!BusError].length, "every code must be named");
    assert(names.canFind("too_large"), names.to!string);
    assert(names.canFind("session_full"), names.to!string);
    // The reserved tail must render too, or the final switch above drifted from the enum.
    assert(names.canFind("coalescing"), names.to!string);
    assert(names.canFind("queue_full"), names.to!string);
    assert(names.canFind("duplicate"), names.to!string);
    assert(names.canFind("recipient_abandoned"), names.to!string);
}

@("busRoleFromName maps every messageBusRoles name and rejects an unknown role") unittest {
    import std.algorithm : canFind;
    import std.traits : EnumMembers;

    import llm.config : messageBusRoles;

    assert(messageBusRoles.length == [EnumMembers!BusRole].length,
            "messageBusRoles and BusRole must have the same members: " ~ messageBusRoles.to!string);

    // Walking the config's closed set is the drift guard: every name it accepts must map to the BusRole member that renders back to the same name.
    foreach (name; messageBusRoles) {
        const role = busRoleFromName(name);
        assert(role.toName == name, "'" ~ name ~ "' must map to a role that renders back to it");
    }
    static foreach (role; EnumMembers!BusRole)
        assert(messageBusRoles.canFind(role.toName),
                "BusRole." ~ role.stringof ~ " (wire name '" ~ role.toName
                ~ "') is missing from messageBusRoles");

    try {
        busRoleFromName("boss");
        assert(0, "an unknown role name must throw");
    } catch (Exception e) {
        assert(e.msg.canFind("boss"), "the message must name the value: " ~ e.msg);
    }
}

@("toName and the decoder agree for every enum name") unittest {
    import std.meta : AliasSeq;
    import std.traits : EnumMembers;

    // `toName` renders the wire spelling (`shared_` renders as "shared"), so the decoder must match the rendered name, not the D identifier - otherwise a name the bus prints cannot be parsed back.
    static foreach (T; AliasSeq!(BusRole, BusKind, BusTopicKind, BusWake)) {
        {
            static foreach (member; EnumMembers!T) {
                {
                    const rendered = member.toName;
                    assert(rendered.length > 0, T.stringof ~ "." ~ member.stringof ~ " has no name");
                    assert(enumFromName!T(T.stringof, rendered) == member,
                            T.stringof ~ ": '" ~ rendered
                            ~ "' must decode back to " ~ member.stringof);
                }
            }
        }
    }
    assert(BusTopicKind.shared_.toName == "shared", "shared_ renders as 'shared'");
    assert(enumFromName!BusTopicKind("BusTopicKind",
            "shared") == BusTopicKind.shared_, "'shared' must decode to shared_");
}

@("every role and kind travels as its member name and decodes back") unittest {
    import std.traits : EnumMembers;

    // Double braces: static foreach unrolls into one scope, so each body needs its own.
    static foreach (role; EnumMembers!BusRole) {
        {
            BusEnvelope env;
            env.id = 1;
            env.kind = BusKind.request;
            env.from = BusFrom("w-1", role);
            env.to = BusTarget(ParticipantTarget("root"));
            env.data = JSONValue.emptyObject;
            auto encoded = encodeEnvelope(env);
            assert(encoded["from"]["role"].str == role.toName, "role must travel by name");
            assert(decodeEnvelope(encoded).from.role == role,
                    "role " ~ role.stringof ~ " must decode");
        }
    }

    static foreach (kind; EnumMembers!BusKind) {
        {
            BusBatchItem item;
            item.id = 5;
            item.kind = kind;
            item.from = BusFrom("w-1", BusRole.worker);
            item.data = JSONValue.emptyObject;
            if (kind == BusKind.reply) {
                item.replyId = 4;
                item.request = BusEnvelope(4, BusKind.request, BusFrom("root",
                        BusRole.supervisor), BusTarget(ParticipantTarget("w-1")),
                        0, JSONValue.emptyObject);
            }
            BusBatch batch;
            batch.items = [item];
            auto encoded = encodeBatch(batch);
            assert(encoded["items"][0]["kind"].str == kind.toName, "kind must travel by name");
            assert(decodeBatch(encoded).items[0].kind == kind,
                    "kind " ~ kind.stringof ~ " must decode");
        }
    }
}

@("an envelope round-trips through its documented JSON shape") unittest {
    import std.json : parseJSON, toJSON;

    BusEnvelope request;
    request.id = 7;
    request.kind = BusKind.request;
    request.from = BusFrom("root", BusRole.supervisor);
    request.to = BusTarget(ParticipantTarget("w-3"));
    request.data = JSONValue.emptyObject;

    const expectedRequest = `{"id":7,"kind":"request","from":{"id":"root","role":"supervisor"}`
        ~ `,"to":{"kind":"participant","id":"w-3"},"replyId":0,"data":{}}`;
    const encodedRequest = encodeEnvelope(request);
    assert(toJSON(encodedRequest) == expectedRequest, toJSON(encodedRequest));
    auto decodedRequest = decodeEnvelope(encodedRequest);
    assert(decodedRequest.id == 7, "id must round-trip");
    assert(decodedRequest.kind == BusKind.request, "kind must round-trip");
    assert(decodedRequest.from.id == "root"
            && decodedRequest.from.role == BusRole.supervisor, "from must round-trip");
    assert(decodedRequest.to.match!((ParticipantTarget p) => p.id == "w-3",
            (TopicTarget t) => false), "to must decode as a participant target");
    assert(decodedRequest.replyId == 0, "a request has no replyId");
    assert(decodedRequest.data == JSONValue.emptyObject, "data must round-trip");

    BusEnvelope reply;
    reply.id = 9;
    reply.kind = BusKind.reply;
    reply.from = BusFrom("w-3", BusRole.worker);
    reply.to = BusTarget(ParticipantTarget("root"));
    reply.replyId = 7;
    reply.data = JSONValue.emptyObject;
    reply.data["ok"] = JSONValue(true);

    const expectedReply = `{"id":9,"kind":"reply","from":{"id":"w-3","role":"worker"}`
        ~ `,"to":{"kind":"participant","id":"root"},"replyId":7,"data":{"ok":true}}`;
    const encodedReply = encodeEnvelope(reply);
    assert(toJSON(encodedReply) == expectedReply, toJSON(encodedReply));
    auto decodedReply = decodeEnvelope(encodedReply);
    assert(decodedReply.replyId == 7, "replyId must round-trip");
    assert(decodedReply.from.id == "w-3"
            && decodedReply.from.role == BusRole.worker, "a reply keeps its sender");
    assert(decodedReply.data == reply.data, "data must compare equal after a round trip");

    BusEnvelope notice;
    notice.id = 11;
    notice.kind = BusKind.notice;
    notice.from = BusFrom("w-3", BusRole.worker);
    notice.to = BusTarget(TopicTarget("agents"));
    notice.data = JSONValue.emptyObject;
    notice.data["text"] = JSONValue("done");

    const expectedNotice = `{"id":11,"kind":"notice","from":{"id":"w-3","role":"worker"}`
        ~ `,"to":{"kind":"topic","topic":"agents"},"replyId":0,"data":{"text":"done"}}`;
    const encodedNotice = encodeEnvelope(notice);
    assert(toJSON(encodedNotice) == expectedNotice, toJSON(encodedNotice));
    auto decodedNotice = decodeEnvelope(encodedNotice);
    assert(decodedNotice.to.match!((ParticipantTarget p) => false,
            (TopicTarget t) => t.topic == "agents"), "a topic target must round-trip");
    assert(decodedNotice.data == notice.data, "data must compare equal after a round trip");

    // A target without "kind" decodes too: `kind` is a cross-check, the key itself is the source of truth.
    auto shortForm = decodeEnvelope(parseJSON(
            `{"id":12,"kind":"request",`
            ~ `"from":{"id":"root","role":"supervisor"},"to":{"id":"w-3"}}`));
    assert(shortForm.to.match!((ParticipantTarget p) => p.id == "w-3",
            (TopicTarget t) => false), "a kind-less participant target must decode");
    assert(shortForm.replyId == 0, "an absent replyId means 0");
    assert(shortForm.data == JSONValue.emptyObject, "an absent data is an empty object");
}

@("a malformed envelope is rejected with the field name in the message") unittest {
    import std.algorithm : canFind;
    import std.json : parseJSON;

    // Missing id.
    try {
        decodeEnvelope(parseJSON(`{"kind":"request"}`));
        assert(false, "a missing id must be rejected");
    } catch (Exception e) {
        assert(e.msg.canFind("missing field 'id'"),
                "the message must name the missing field: " ~ e.msg);
    }

    // Unknown kind.
    try {
        decodeEnvelope(parseJSON(`{"id":1,"kind":"broadcast"}`));
        assert(false, "an unknown kind must be rejected");
    } catch (Exception e) {
        assert(e.msg.canFind("envelope.kind: unknown value 'broadcast'"),
                "the message must name the field and the value: " ~ e.msg);
        assert(e.msg.canFind("request, reply, notice, event"),
                "the message must list the valid kinds: " ~ e.msg);
    }

    // A `to` with both keys, and one with neither.
    foreach (bad; [
        `{"id":1,"kind":"notice","from":{"id":"root","role":"worker"},"to":{"id":"w-1","topic":"agents"}}`,
        `{"id":1,"kind":"notice","from":{"id":"root","role":"worker"},"to":{"kind":"topic"}}`,
    ]) {
        try {
            decodeEnvelope(parseJSON(bad));
            assert(false, "an ambiguous target must be rejected: " ~ bad);
        } catch (Exception e) {
            assert(e.msg.canFind("envelope.to: exactly one of 'id' or 'topic' is required"),
                    "unexpected message: " ~ e.msg);
        }
    }
}

@("a batch round-trips in order, with a reply carrying its request") unittest {
    BusBatch batch;
    batch.items.length = 3;

    batch.items[0].id = 1;
    batch.items[0].kind = BusKind.request;
    batch.items[0].from = BusFrom("root", BusRole.supervisor);
    batch.items[0].data = JSONValue.emptyObject;
    batch.items[0].data["op"] = JSONValue("task");

    batch.items[1].id = 2;
    batch.items[1].kind = BusKind.reply;
    batch.items[1].from = BusFrom("w-3", BusRole.worker);
    batch.items[1].replyId = 1;
    batch.items[1].wakeNow = true;
    batch.items[1].data = JSONValue.emptyObject;
    batch.items[1].data["ok"] = JSONValue(true);
    batch.items[1].request.id = 1;
    batch.items[1].request.kind = BusKind.request;
    batch.items[1].request.from = BusFrom("root", BusRole.supervisor);
    batch.items[1].request.to = BusTarget(ParticipantTarget("w-3"));
    batch.items[1].request.data = JSONValue.emptyObject;

    batch.items[2].id = 3;
    batch.items[2].kind = BusKind.event;
    batch.items[2].from = BusFrom("w-3", BusRole.worker);
    batch.items[2].data = JSONValue.emptyObject;
    batch.items[2].data["note"] = JSONValue("started");

    auto decoded = decodeBatch(encodeBatch(batch));
    assert(decoded.items.length == 3, "all three items must survive");
    foreach (i; 0 .. 3) {
        assert(decoded.items[i].id == batch.items[i].id,
                "order must be preserved at item " ~ i.to!string);
        assert(decoded.items[i].kind == batch.items[i].kind,
                "kind must round-trip at item " ~ i.to!string);
        assert(decoded.items[i].from == batch.items[i].from, "from must round-trip");
        assert(decoded.items[i].data == batch.items[i].data, "data must round-trip");
    }
    assert(decoded.items[1].replyId == 1, "replyId must round-trip");
    assert(decoded.items[1].wakeNow, "wakeNow must round-trip");
    assert(decoded.items[1].request.id == 1, "the answer keeps the whole request");
    assert(decoded.items[1].request.to.match!((ParticipantTarget p) => p.id == "w-3",
            (TopicTarget t) => false), "the carried request keeps its target");
    assert(!decoded.items[0].wakeNow, "wakeNow defaults to false");
}

@("a reply batch item must carry the request it answers") unittest {
    import std.algorithm : canFind;
    import std.json : parseJSON;

    // A reply without its request loses the attribution, so it must fail.
    try {
        decodeBatch(parseJSON(`{"items":[{"id":2,"kind":"reply","from":{"id":"w-3","role":"worker"},`
                ~ `"replyId":1,"wakeNow":true,"data":{}}]}`));
        assert(false, "a reply without its request must be rejected");
    } catch (Exception e) {
        assert(e.msg.canFind("batch item.request: a reply must carry the request it answers"),
                "unexpected message: " ~ e.msg);
    }

    // A carried request that does not answer this item's replyId is a corrupted record, not an attribution.
    try {
        decodeBatch(parseJSON(`{"items":[{"id":2,"kind":"reply","from":{"id":"w-3","role":"worker"},`
                ~ `"replyId":1,"data":{},"request":{"id":9,"kind":"request",`
                ~ `"from":{"id":"root","role":"supervisor"},"to":{"id":"w-3"},"data":{}}}]}`));
        assert(false, "a request whose id is not the replyId must be rejected");
    } catch (Exception e) {
        assert(e.msg.canFind("batch item.request.id: request id 9 does not match the item's replyId 1"),
                "unexpected message: " ~ e.msg);
    }

    // The encoder applies the same rule, so the bus cannot write a batch it could not read back.
    BusBatchItem unanswered;
    unanswered.id = 2;
    unanswered.kind = BusKind.reply;
    unanswered.from = BusFrom("w-3", BusRole.worker);
    unanswered.replyId = 1;
    unanswered.data = JSONValue.emptyObject;
    BusBatch batch;
    batch.items = [unanswered];
    try {
        encodeBatch(batch);
        assert(false, "a reply without its request must not be encoded");
    } catch (Exception e) {
        assert(e.msg.canFind("batch item.request: a reply must carry the request it answers"),
                "unexpected message: " ~ e.msg);
    }
}

@("encoding rejects data that the decoder would reject") unittest {
    import std.algorithm : canFind;
    import std.json : parseJSON;

    // The codec is closed under encode: a non-object payload would be a record nothing can read back, so the encoder refuses it with the same field path the decoder uses.
    BusEnvelope env = BusEnvelope(1, BusKind.request, BusFrom("root", BusRole.supervisor),
            BusTarget(ParticipantTarget("w-1")), 0, parseJSON(`"plain-string"`));
    try {
        encodeEnvelope(env);
        assert(false, "a non-object envelope payload must be rejected");
    } catch (Exception e) {
        assert(e.msg.canFind("envelope.data: expected a JSON object, got string"),
                "unexpected message: " ~ e.msg);
    }

    BusBatchItem item;
    item.id = 1;
    item.kind = BusKind.notice;
    item.from = BusFrom("root", BusRole.supervisor);
    item.data = parseJSON(`[1,2]`);
    BusBatch batch;
    batch.items = [item];
    try {
        encodeBatch(batch);
        assert(false, "a non-object batch item payload must be rejected");
    } catch (Exception e) {
        assert(e.msg.canFind("batch item.data: expected a JSON object, got array"),
                "unexpected message: " ~ e.msg);
    }
}

@("data is borrowed, not copied: the codec shares one payload") unittest {
    // JSONValue copies alias their payload, and the bus records the size once at accept, so `data` is documented as borrowed-immutable: nobody may mutate it after acceptance. This pins that the codec does not deep-copy - the accept seam owns the copy.
    JSONValue payload = JSONValue(string[string].init);
    payload["a"] = JSONValue(1);
    BusEnvelope env = BusEnvelope(1, BusKind.request, BusFrom("root",
            BusRole.supervisor), BusTarget(ParticipantTarget("w-1")), 0, payload);

    auto decoded = decodeEnvelope(encodeEnvelope(env));
    decoded.data["injected"] = JSONValue(true);
    assert(payload["injected"] == JSONValue(true),
            "the codec must not deep-copy data - the borrowing rule is on the type");
}

@("dataBytes measures the compact serialization") unittest {
    import std.json : parseJSON;

    assert(dataBytes(parseJSON(`{"a":1}`)) == 7, "{\"a\":1} is 7 bytes");
    assert(dataBytes(JSONValue.emptyObject) == 2, "{} is 2 bytes");
    const nestedJson = `{"a":{"b":[1,2]}}`;
    const nested = dataBytes(parseJSON(nestedJson));
    assert(nested > dataBytes(parseJSON(`{"a":1}`)), "nesting must grow the measurement");
    assert(nested == nestedJson.length,
            `expected ` ~ nestedJson.length.to!string ~ ` bytes, got ` ~ nested.to!string);
}

@("formatRefusal renders the tool-result shape") unittest {
    const r = BusRefusal(BusError.too_large, "data is 24310 bytes, the limit is 16384");
    assert(formatRefusal(r) == "error: too_large: data is 24310 bytes, the limit is 16384",
            formatRefusal(r));
}

@("the reserved codes render through formatRefusal") unittest {
    // Reserved members are constructed by no v1 path. What is pinned here is the rendered spelling a caller matching on the string would rely on.
    assert(formatRefusal(BusRefusal(BusError.coalescing, "d")) == "error: coalescing: d");
    assert(formatRefusal(BusRefusal(BusError.queue_full, "d")) == "error: queue_full: d");
    assert(formatRefusal(BusRefusal(BusError.duplicate, "d")) == "error: duplicate: d");
    assert(formatRefusal(BusRefusal(BusError.recipient_abandoned,
            "d")) == "error: recipient_abandoned: d");
}

@("an unissued client token is invalid") unittest {
    assert(!ClientToken.init.valid(), "serial 0 means never issued");
    assert(ClientToken(1).valid(), "any issued serial is valid");
}
