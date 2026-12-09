/// One `MetricMonitor` event carrying the bus counters, emitted at explicit moments only - after the session switch's clear and when the agent's shutdown begins - because the bus has no clock to poll with.
/// The function turns a `BusCounters` into the one JSON event and imports nothing else from the bus, so a metric consumer cannot drift into bus internals.
module llm.msgbus.metrics;
import std.json : JSONValue;
import std.traits : EnumMembers;
import logger = std.logger;

import llm.metric.monitor : MetricMonitor;
import llm.msgbus.types : BusCounters, BusError, toName;

/// Publishes the bus counters as one `MetricMonitor` event: the session switch and the shutdown path call this on the agent's thread, where the monitor lives. A null monitor is a no-op.
/// Params:
///   counters = the snapshot to publish. agentName = the name the event is recorded under.
/// The event is plain counters (no envelope, no timestamp). `kind` keeps `MetricMonitor.loadEvents` from reading the line as a `ToolCallEvent`, and `refusals` carries one entry per refused code with a non-zero count. A failure inside the monitor's write stays caught: telemetry must never break the call it observes.
void publishBusMetrics(const BusCounters counters, MetricMonitor monitor, string agentName) @safe {
    if (monitor is null)
        return;
    try {
        JSONValue[string] refused;
        foreach (code; EnumMembers!BusError)
            if (auto count = code in counters.refusals)
                if (*count != 0)
                    refused[toName(code)] = JSONValue(*count);
        monitor.recordEvent(JSONValue([
            // "kind" is the key loadEvents skips by: without it this line reloads as a junk ToolCallEvent on the next monitor construction, the same device as the broker's own events.
            "kind": JSONValue("msgbus_counters"),
            "event": JSONValue("msgbus_counters"),
            "agentName": JSONValue(agentName),
            "sends": JSONValue(counters.sends),
            "publishes": JSONValue(counters.publishes),
            "asks": JSONValue(counters.asks),
            "replies": JSONValue(counters.replies),
            "events": JSONValue(counters.events),
            "deliveries": JSONValue(counters.deliveries),
            "deliveredItems": JSONValue(counters.deliveredItems),
            "lastFlushItems": JSONValue(counters.lastFlushItems),
            "maxAttachmentDepth": JSONValue(counters.maxAttachmentDepth),
            "refusals": JSONValue(refused),
        ]));
    } catch (Exception e)
        logger.tracef("msgbus metric failed: %s", e.msg);
}

version (unittest)  : @(
        "publishBusMetrics records exactly one msgbus_counters event per call")
unittest {
    import std.algorithm : filter;
    import std.array : array, empty;
    import std.conv : text;
    import std.datetime : Clock;
    import std.file : mkdirRecurse, rmdirRecurse, readText;
    import std.json : parseJSON;
    import std.path : buildPath;
    import std.string : splitLines;

    import my.path : Path;

    auto now = Clock.currTime();
    auto tmpDir = i"llmfun_test/msgbus_metrics_one_$(now.toUnixTime())_$(now.stdTime)".text;
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);
    auto monitor = new MetricMonitor(buildPath(tmpDir, "monitor.jsonl").Path);

    auto counters = BusCounters();
    counters.sends = 12;
    counters.publishes = 3;
    counters.asks = 4;
    counters.replies = 4;
    counters.events = 2;
    counters.deliveries = 9;
    counters.deliveredItems = 9;
    counters.lastFlushItems = 3;
    counters.maxAttachmentDepth = 3;
    counters.refusals[BusError.would_deadlock] = 1;
    counters.refusals[BusError.too_large] = 0;

    publishBusMetrics(counters, monitor, "main");

    const lines = readText(buildPath(tmpDir, "monitor.jsonl")).splitLines.filter!(
            a => !a.empty).array;
    assert(lines.length == 1, "one call is one event, not a batch: " ~ lines.length.text);
    const back = parseJSON(lines[0]);
    assert(back["event"].str == "msgbus_counters", "the event names itself");
    assert(back["kind"].str == "msgbus_counters",
            "the kind key is the loadEvents skip key; the line must carry it");
    assert(back["agentName"].str == "main", "the event names the agent");
    assert(back["sends"].integer == 12, "the counters ride with their names");
    assert(back["publishes"].integer == 3);
    assert(back["asks"].integer == 4);
    assert(back["replies"].integer == 4);
    assert(back["events"].integer == 2);
    assert(back["deliveries"].integer == 9);
    assert(back["deliveredItems"].integer == 9);
    assert(back["lastFlushItems"].integer == 3);
    assert(back["maxAttachmentDepth"].integer == 3);
    assert(back["refusals"]["would_deadlock"].integer == 1,
            "a refusal is named by its code: " ~ back["refusals"].toString);
    assert("too_large" !in back["refusals"], "a zero count is omitted, never a zero entry");

    // The kind key is the loadEvents skip key: a monitor rebuilt over the same file must not see the counters line as a tool-call event, or the feedback engine would warn about a tool named "".
    auto reloaded = new MetricMonitor(buildPath(tmpDir, "monitor.jsonl").Path);
    assert(reloaded.getRecentEvents(10).empty,
            "the counters line must not reload as a tool-call event");
}

@("the refusals object stays present when nothing was refused") unittest {
    import std.algorithm : filter;
    import std.array : array, empty;
    import std.conv : text;
    import std.datetime : Clock;
    import std.file : mkdirRecurse, rmdirRecurse, readText;
    import std.json : JSONType, parseJSON;
    import std.path : buildPath;
    import std.string : splitLines;

    import my.path : Path;

    auto now = Clock.currTime();
    auto tmpDir = i"llmfun_test/msgbus_metrics_empty_$(now.toUnixTime())_$(now.stdTime)".text;
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);
    auto monitor = new MetricMonitor(buildPath(tmpDir, "monitor.jsonl").Path);

    publishBusMetrics(BusCounters.init, monitor, "main");

    const lines = readText(buildPath(tmpDir, "monitor.jsonl")).splitLines.filter!(
            a => !a.empty).array;
    assert(lines.length == 1, "a zero bus is still one event");
    const back = parseJSON(lines[0]);
    assert(back["kind"].str == "msgbus_counters", "the empty bus still skips");
    assert(back["sends"].integer == 0, "the zero bus reads as zeros");
    assert(back["refusals"].type == JSONType.object && back["refusals"].object.length == 0,
            "the refusals key is present and empty: " ~ back["refusals"].toString);
}

@("a null monitor and a failing write change nothing the caller can see")
unittest {
    import std.conv : text;
    import std.datetime : Clock;
    import std.file : mkdirRecurse, rmdirRecurse;
    import std.path : buildPath;

    import my.path : Path;

    auto now = Clock.currTime();
    auto tmpDir = i"llmfun_test/msgbus_metrics_null_$(now.toUnixTime())_$(now.stdTime)".text;
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    // A null monitor is a no-op, not a crash: probes run without recording.
    publishBusMetrics(BusCounters.init, null, "main");

    // A monitor pointed at a directory cannot open its file. The failure stays caught inside, and the call returns as if it wrote.
    mkdirRecurse(buildPath(tmpDir, "blocked").text ~ "/as_file");
    auto monitor = new MetricMonitor(buildPath(tmpDir, "blocked").Path);
    publishBusMetrics(BusCounters.init, monitor, "main");
}

@("metrics.d sees the counters, not the bus's other types") unittest {
    // The selective import is the seam: a metric consumer that could see the snapshot or the bus would drift into internals, one that sees only `BusCounters` cannot. The counters arrive by parameter, never by import.
    static assert(__traits(compiles, BusCounters.init),
            "the counters type is the one bus type metrics.d works with");
    static assert(!__traits(compiles, BusSnapshot.init),
            "the snapshot must not be visible to the metric function");
    static assert(!__traits(compiles, BusParticipant.init),
            "no participant type is visible to the metric function");
    static assert(!__traits(compiles, BusEnvelope.init),
            "no envelope type is visible to the metric function");
    static assert(!__traits(compiles, MessageBus.init),
            "the bus itself must not be visible to the metric function");
}
