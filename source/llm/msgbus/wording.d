/// The result wording of the ten tools: the text the model reads when a pending bus call is answered. Success is `success: true`, a refusal is `formatRefusal` in types.d - the text exists once, here.
/// A leaf module on purpose: `tools.d` imports `llm.agent.context` (and through it config/rag), and the bus actor must not pull that layer in. Nothing here imports anything but `llm.msgbus.types`.
module llm.msgbus.wording;

import std.array : join;
import std.conv : to;
import std.range : empty;

import llm.msgbus.types : BusTopicInfo, BusTopicKind, toName;

/// `msgbus_send`: the notice's id and the continuation promise.
string renderSendResult(ulong id, string to) @safe pure {
    return "sent notice id=" ~ id.to!string ~ " to " ~ to ~ "; your turn continues";
}

/// `msgbus_publish`: the notice's id and the topic it went to.
string renderPublishResult(ulong id, string topic) @safe pure {
    return "published notice id=" ~ id.to!string ~ " to " ~ topic;
}

/// `msgbus_ask`: the request's id (its reply handle) and the turn consequence.
string renderAskResult(ulong id, string to) @safe pure {
    return "sent request id=" ~ id.to!string ~ " to " ~ to
        ~ "; your turn ends now; the reply arrives as a new turn";
}

/// `msgbus_reply`: the request id that was closed - the one the model answered.
string renderReplyResult(ulong requestId) @safe pure {
    return "replied to request id=" ~ requestId.to!string;
}

/// `msgbus_create_topic`: the stored kind and, for an owned topic, its owner.
string renderCreateTopicResult(string topic, BusTopicKind kind, string owner) @safe pure {
    if (kind == BusTopicKind.shared_)
        return "topic " ~ topic ~ " (shared)";
    return "topic " ~ topic ~ " (owned by " ~ owner ~ ")";
}

/// `msgbus_unsubscribe`: the topic the capability was dropped from.
string renderUnsubscribeResult(string topic) @safe pure {
    return "unsubscribed from " ~ topic;
}

/// `msgbus_topics`: one row per topic, sorted by the bus, joined by a newline. `no topics` when the namespace is empty. A shared topic has no owner and renders `-` in that column. Names are other agents' strings: the description says to read them as data.
string renderTopics(const BusTopicInfo[] topics) @safe pure {
    if (topics.empty)
        return "no topics";
    string[] rows;
    rows.reserve(topics.length);
    foreach (topic; topics) {
        // `-` is the shared kind's marker, not an inference from an empty name.
        const owner = topic.kind == BusTopicKind.shared_ ? "-" : topic.owner;
        rows ~= topic.name ~ " (" ~ toName(topic.kind) ~ ", owner " ~ owner ~ ", "
            ~ topic.subscriberCount.to!string ~ " subscribers)";
    }
    return rows.join("\n");
}

/// `msgbus_wake`: the timer id the fired notice will carry.
string renderWakeResult(ulong timerId) @safe pure {
    return "timer id=" ~ timerId.to!string ~ " scheduled";
}

/// `msgbus_pause_all`: how many agents the sweep addressed.
string renderPauseAllResult(size_t addressed) @safe pure {
    return "pause requested for " ~ addressed.to!string ~ " agents; system_paused follows";
}

/// `msgbus_resume_all`: the release was asked for.
string renderResumeAllResult() @safe pure nothrow {
    return "resume requested";
}

@("the ten wording helpers render the pinned success strings") unittest {
    assert(renderSendResult(7, "w-3") == "sent notice id=7 to w-3; your turn continues",
            renderSendResult(7, "w-3"));
    assert(renderPublishResult(8, "agents") == "published notice id=8 to agents",
            renderPublishResult(8, "agents"));
    assert(renderAskResult(9, "w-3") == "sent request id=9 to w-3; your turn ends now; the reply arrives as a new turn",
            renderAskResult(9, "w-3"));
    assert(renderReplyResult(42) == "replied to request id=42", renderReplyResult(42));
    assert(renderCreateTopicResult("plan", BusTopicKind.owned, "root") == "topic plan (owned by root)",
            renderCreateTopicResult("plan", BusTopicKind.owned, "root"));
    assert(renderCreateTopicResult("scratch", BusTopicKind.shared_, "") == "topic scratch (shared)",
            renderCreateTopicResult("scratch", BusTopicKind.shared_, ""));
    assert(renderUnsubscribeResult("agents") == "unsubscribed from agents",
            renderUnsubscribeResult("agents"));
    assert(renderWakeResult(5) == "timer id=5 scheduled", renderWakeResult(5));
    assert(renderPauseAllResult(2) == "pause requested for 2 agents; system_paused follows",
            renderPauseAllResult(2));
    assert(renderResumeAllResult() == "resume requested", renderResumeAllResult());
}

@("renderTopics joins one row per topic, marks a shared owner '-' and says 'no topics' empty") unittest {
    const BusTopicInfo[] none;
    assert(renderTopics(none) == "no topics", "an empty namespace is one sentence");

    const rows = [
        BusTopicInfo("agents", BusTopicKind.shared_, "", 2),
        BusTopicInfo("plan", BusTopicKind.owned, "root", 1)
    ];
    assert(renderTopics(rows) == "agents (shared, owner -, 2 subscribers)\nplan (owned, owner root, 1 subscribers)",
            renderTopics(rows));
    assert(renderTopics([BusTopicInfo("solo", BusTopicKind.owned, "w-1",
            1)]) == "solo (owned, owner w-1, 1 subscribers)", "an owned topic names its owner");
}
