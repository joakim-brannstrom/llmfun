/// The bus's three logs and its delivery side index: accepted traffic (ordered by message id, immutable once appended), refusals and diagnostics (each carries its own sequence), and the index that records a hand-over without touching the accepted log.
/// No clock and no locking: the log has one owner, the bus body on the bus actor's thread.
module llm.msgbus.log;

import std.algorithm : filter, map, count;

import std.conv : to;

import llm.msgbus.types : BusError, BusFrom, BusKind, BusTarget, ParticipantId;

/// Accepted traffic - immutable once appended. The ids are contiguous and ascending. A fresh log starts at 1, and after a session switch the first entry carries the next id (the message-id counter keeps running).
struct BusLogEntry {
    ulong id;
    BusKind kind;
    BusFrom from;
    BusTarget to;
    ulong replyId;
    int dataBytes;
}

/// Refused traffic - no message id exists, so it carries its own sequence. The payload size is kept so a `too_large` refusal stays explainable.
struct BusRefusalEntry {
    ulong seq; /// 1-based
    BusKind kind;
    ParticipantId from;
    BusTarget to; /// as attempted
    BusError code;
    int dataBytes;
}

/// Bus-generated, non-traffic events. `detail` is free-form and never parsed.
enum BusDiagnosticKind : ubyte {
    agentExited,
    agentFailed,
    topicCreated,
    topicRemoved,
    sweepStarted,
    sweepCompleted,
    wedgeEntered,
    wedgeCleared,
    timerScheduled,
    deliveryDropped,
    /// A participant's endpoint was written for the first and only time.
    endpointAttached,
    /// Reserved: the agent actor *is* the endpoint, so nothing emits this in v1.
    endpointSwapped,
    busCleared,
}

/// One diagnostic record.
struct BusDiagnosticEntry {
    ulong seq;
    BusDiagnosticKind kind;
    string detail;
}

/// The three logs plus the delivery side index. Not synchronised by design: its one owner is the bus body, on the bus actor's thread, and this struct never takes a lock.
/// A plain copy is shallow - the arrays are shared - so `markDelivered` on a copy writes into this log's index as well. `snapshot()` is the deep copy the core hands out. There is deliberately no const view: a shallow copy cannot protect the shared index, a deep copy does not need protecting.
struct BusLog {
    private {
        BusLogEntry[] entries_;
        BusRefusalEntry[] refusals_;
        BusDiagnosticEntry[] diagnostics_;
        /// Slot of `id` in `entries_`/`deliveredSeq_`: `id - entries_[0].id`, 0 = not handed over. Parallel to `entries_`, so recording a delivery never writes into the log itself. Indexed by the id, not by `id - 1`: after a `clear()` the accepted ids do not start at 1 (the message-id counter keeps running).
        ulong[] deliveredSeq_;
        /// The hand-over allocator: 1-based, one number per recorded delivery, and the only reason `deliveredAtSeq` can answer "which hand-over" from one field. Delivery questions are asked through `delivered`/`deliveredAtSeq`. A delivered *count* is not exposed.
        ulong deliveries_;
        /// The id the next accepted envelope must carry: 1 for a fresh log, and one past the last id the previous session's log held after `clear()`, which deliberately keeps it - the message-id counter is process-monotonic and the log is session-scoped.
        ulong nextId_ = 1;
    }

    /// Append the record of an accepted envelope. Accepted ids are contiguous and the caller allocates the next one in the same handler, on the same thread. Anything else is a bug and trips the assertion. The ids are not array indices after a `clear()`: the message-id counter keeps running across a session switch, so the expected id is `nextId_`, not `length + 1`.
    void append(BusLogEntry env) @safe {
        assert(env.id == nextId_,
                "message id " ~ env.id.to!string ~ " is not the next id (" ~ nextId_.to!string
                ~ ")");
        nextId_ = env.id + 1;
        entries_ ~= env;
        deliveredSeq_ ~= 0;
    }

    /// Record a refusal. The refusal sequence is owned here (1-based).
    void appendRefusal(BusRefusalEntry refusal) @safe {
        refusal.seq = cast(ulong) refusals_.length + 1;
        refusals_ ~= refusal;
    }

    /// Record a bus event. The diagnostic sequence is owned here (1-based).
    void appendDiagnostic(BusDiagnosticKind kind, string detail) @safe {
        diagnostics_ ~= BusDiagnosticEntry(cast(ulong) diagnostics_.length + 1, kind, detail);
    }

    /// Record the hand-over of `id`: it takes the next delivery number, so `deliveredAtSeq` answers "which hand-over" and "never" (0) with one field. The first hand-over wins, and an id the log does not hold is ignored: a mistake stays visible in `delivered(id)` instead of a fatal `Error`.
    /// Returns: true when a delivery number was recorded. False when the id is outside the log or was already handed over, and no number was consumed.
    bool markDelivered(ulong id) @safe {
        if (entries_.length == 0)
            return false;
        const first = entries_[0].id;
        if (id < first || id > entries_[$ - 1].id)
            return false;
        const slot = cast(size_t)(id - first);
        if (deliveredSeq_[slot] != 0)
            return false;
        deliveredSeq_[slot] = ++deliveries_;
        return true;
    }

    /// True when `id` has been handed over.
    bool delivered(ulong id) @safe {
        return deliveredAtSeq(id) != 0;
    }

    /// Hand-over number of `id` (1 = the first delivery recorded in this log), 0 when it was never delivered.
    ulong deliveredAtSeq(ulong id) @safe {
        if (entries_.length == 0)
            return 0;
        const first = entries_[0].id;
        if (id < first || id > entries_[$ - 1].id)
            return 0;
        return deliveredSeq_[cast(size_t)(id - first)];
    }

    /// Accepted entries with `id > argument`, in id order. An empty result is a null array, so every query agrees on what "nothing found" looks like.
    BusLogEntry[] since(ulong id) @safe {
        if (entries_.length == 0)
            return null;
        const first = entries_[0].id;
        if (id >= entries_[$ - 1].id)
            return null;
        // The accepted ids are contiguous, so the first entry after `id` sits at `id - first + 1` - and at 0 when `id` predates the log (a fresh session).
        const start = id < first ? 0 : cast(size_t)(id - first + 1);
        return entries_[start .. $].dup;
    }

    /// Accepted entries sent by `id`, in id order.
    BusLogEntry[] bySender(ParticipantId id) @safe {
        return filtered((const ref BusLogEntry entry) @safe => entry.from.id == id);
    }

    /// Accepted entries of one kind, in id order.
    BusLogEntry[] byKind(BusKind kind) @safe {
        return filtered((const ref BusLogEntry entry) @safe => entry.kind == kind);
    }

    /// The one filtering query both of the above use: count first, then reserve exactly and fill. `~=` without room to grow is quadratic (a session log can be long), while reserving the worst case up front allocates for every query that matches nothing - and `null` is what an empty query returns.
    private BusLogEntry[] filtered(scope const bool delegate(const ref BusLogEntry) @safe match) @safe {
        const matches = entries_.filter!(a => match(a)).count;
        if (matches == 0)
            return null;
        BusLogEntry[] hits;
        hits.reserve(matches);
        foreach (entry; entries_.filter!(a => match(a)))
            hits ~= entry;
        return hits;
    }

    /// Refusals in sequence order.
    BusRefusalEntry[] refusals() @safe {
        return refusals_.dup;
    }

    /// Diagnostics in sequence order.
    BusDiagnosticEntry[] diagnostics() @safe {
        return diagnostics_.dup;
    }

    /// Number of accepted messages.
    size_t length() @safe {
        return entries_.length;
    }

    /// Id of the newest accepted message, 0 when the log is empty.
    ulong lastId() @safe {
        return entries_.length == 0 ? 0 : entries_[$ - 1].id;
    }

    /// A deep copy the caller owns: every log and the delivery index are duplicated, so the copy answers delivery questions correctly and no write through it can reach this log. A plain copy stays shallow and would.
    BusLog snapshot() @safe {
        BusLog copy;
        copy.entries_ = entries_.dup;
        copy.refusals_ = refusals_.dup;
        copy.diagnostics_ = diagnostics_.dup;
        copy.deliveredSeq_ = deliveredSeq_.dup;
        copy.deliveries_ = deliveries_;
        copy.nextId_ = nextId_;
        return copy;
    }

    /// Drop every log and the delivery index: the session-switch hook starts a new log. The refusal and diagnostic sequences and the hand-over numbers restart at 1. `nextId_` is kept, because the message-id counter is the bus's and runs across a session switch - an id from either side of the switch is never ambiguous.
    void clear() @safe {
        entries_ = null;
        refusals_ = null;
        diagnostics_ = null;
        deliveredSeq_ = null;
        deliveries_ = 0;
    }
}

version (unittest) {
    import core.exception : AssertError;
    import std.algorithm : canFind;

    import llm.msgbus.types : BusRole, ParticipantTarget;

    /// A notice record from `from` to `to`, sized by its id so a mixed-up entry is visible.
    private BusLogEntry noticeEntry(ulong id, ParticipantId from = "w-3", ParticipantId to = "root") @safe {
        return BusLogEntry(id, BusKind.notice, BusFrom(from, BusRole.worker),
                BusTarget(ParticipantTarget(to)), 0, cast(int) id);
    }
}

@("100 accepted envelopes keep ids 1..100 and come back in id order") unittest {
    BusLog log;
    foreach (i; 1 .. 101)
        log.append(noticeEntry(cast(ulong) i));

    assert(log.length() == 100, log.length().to!string);
    assert(log.lastId() == 100, log.lastId().to!string);
    auto all = log.since(0);
    assert(all.length == 100, all.length.to!string);
    foreach (i; 0 .. 100) {
        assert(all[i].id == cast(ulong) i + 1,
                "entry " ~ i.to!string ~ " has id " ~ all[i].id.to!string);
        assert(all[i].dataBytes == cast(int) i + 1,
                "entry " ~ i.to!string ~ " lost its payload size");
    }
    assert(log.since(98)[0].id == 99, "since(id) starts at the entry after id");
    assert(log.since(100).length == 0, "since(lastId) is empty");
    assert(log.since(200).length == 0, "since() past the end is empty");
}

@("a refusal consumes no message id: accepted ids and refusal seqs stay contiguous") unittest {
    BusLog log;
    log.append(noticeEntry(1));
    log.appendRefusal(BusRefusalEntry(0, BusKind.notice, "w-3",
            BusTarget(ParticipantTarget("w-9")), BusError.unknown_recipient, 12));
    log.appendDiagnostic(BusDiagnosticKind.wedgeEntered, "1");
    log.append(noticeEntry(2));
    log.appendRefusal(BusRefusalEntry(0, BusKind.request, "root",
            BusTarget(ParticipantTarget("w-3")), BusError.would_deadlock, 8));
    log.append(noticeEntry(3));
    log.appendDiagnostic(BusDiagnosticKind.wedgeCleared, "0");

    auto accepted = log.since(0);
    assert(accepted.length == 3, accepted.length.to!string);
    foreach (i; 0 .. 3)
        assert(accepted[i].id == cast(ulong) i + 1,
                "accepted ids must have no gap at " ~ i.to!string);
    assert(log.lastId() == 3, "two refusals and two diagnostics consumed no id");

    auto refused = log.refusals();
    assert(refused.length == 2, refused.length.to!string);
    assert(refused[0].seq == 1 && refused[0].code == BusError.unknown_recipient,
            "first refusal keeps seq 1");
    assert(refused[0].from == "w-3" && refused[0].dataBytes == 12,
            "a refusal keeps its sender and size");
    assert(refused[1].seq == 2 && refused[1].code == BusError.would_deadlock,
            "second refusal keeps seq 2");

    auto diags = log.diagnostics();
    assert(diags.length == 2, diags.length.to!string);
    assert(diags[0].seq == 1 && diags[0].kind == BusDiagnosticKind.wedgeEntered,
            "first diagnostic keeps seq 1");
    assert(diags[0].detail == "1", diags[0].detail);
    assert(diags[1].seq == 2 && diags[1].kind == BusDiagnosticKind.wedgeCleared,
            "second diagnostic keeps seq 2");
}

@("bySender and byKind filter in id order, and every query hands back a copy") unittest {
    BusLog log;
    log.append(noticeEntry(1, "w-3"));
    log.append(BusLogEntry(2, BusKind.reply, BusFrom("w-3", BusRole.worker),
            BusTarget(ParticipantTarget("root")), 1, 4));
    log.append(noticeEntry(3, "root", "w-3"));

    auto fromWorker = log.bySender("w-3");
    assert(fromWorker.length == 2, fromWorker.length.to!string);
    assert(fromWorker[0].id == 1 && fromWorker[1].id == 2, "bySender must keep id order");

    auto replies = log.byKind(BusKind.reply);
    assert(replies.length == 1, replies.length.to!string);
    assert(replies[0].id == 2, replies[0].id.to!string);

    // A query with no match allocates nothing and returns a null array, so every query agrees on what "empty" looks like - including `since` past the end.
    assert(log.bySender("nobody") is null, "an unknown sender yields a null array");
    assert(log.byKind(BusKind.event) is null, "a kind with no traffic yields a null array");
    assert(log.since(3) is null, "since(lastId) yields a null array");

    // The result is a copy the caller owns, so writing through it cannot reach the log - and it is mutable, so no cast is needed to prove that.
    auto result = log.bySender("w-3");
    result[0].id = 999;
    result[0].kind = BusKind.event;
    assert(log.since(0)[0].id == 1, "the log must not see a write through a query result");
    assert(log.since(0)[0].kind == BusKind.notice, "the log keeps its kind");
}

@("snapshot is a deep copy: querying or writing through it never reaches the log") unittest {
    BusLog log;
    log.append(noticeEntry(1, "w-3"));
    log.append(noticeEntry(2, "w-3"));
    log.appendRefusal(BusRefusalEntry(0, BusKind.notice, "w-3",
            BusTarget(ParticipantTarget("w-9")), BusError.unknown_recipient, 12));
    log.appendDiagnostic(BusDiagnosticKind.wedgeEntered, "1");
    assert(log.markDelivered(1), "the first hand-over of id 1 is recorded");

    auto snap = log.snapshot();
    assert(snap.length() == log.length() && snap.lastId() == log.lastId(),
            "a snapshot holds the same entries");
    BusLogEntry[] accepted = snap.since(0);
    assert(accepted.length == 2 && snap.bySender("w-3").length == 2
            && snap.byKind(BusKind.notice).length == 2, "every accepted query answers a snapshot");
    assert(snap.refusals().length == 1 && snap.diagnostics().length == 1,
            "the other two logs are copied too");
    assert(snap.deliveredAtSeq(1) == 1, "a snapshot carries the delivery index");

    accepted[0].id = 42;
    snap.append(noticeEntry(3, "w-3"));
    assert(snap.markDelivered(2), "the snapshot's own index records a hand-over");
    assert(snap.deliveredAtSeq(2) == 2, "the snapshot counts on from the copied hand-over number");

    assert(log.length() == 2, "appending to the snapshot must not grow the log");
    assert(log.deliveredAtSeq(2) == 0, "the snapshot's hand-over must not reach the log's index");
    assert(log.since(0)[0].id == 1, "a write into a query result must not reach the log");

    // Why `snapshot` exists: a plain copy shares the arrays, so its hand-over would be visible in the log. (`log()` therefore hands out a snapshot, never a copy.)
    BusLog shallow = log;
    shallow.markDelivered(2);
    assert(log.deliveredAtSeq(2) == 2, "a plain copy writes through to the log's delivery index");
}

@("markDelivered records a hand-over without touching the log entry") unittest {
    BusLog log;
    foreach (i; 1 .. 5)
        log.append(noticeEntry(cast(ulong) i));
    static assert(!__traits(hasMember, BusLogEntry, "delivered"),
            "delivery must not be a field of the accepted log entry (m4)");
    auto before = log.since(0);

    assert(log.markDelivered(1), "the first hand-over of id 1 is recorded");
    assert(log.markDelivered(3), "the first hand-over of id 3 is recorded");

    assert(log.delivered(3), "id 3 was handed over");
    assert(log.deliveredAtSeq(3) == 2, "id 3 was the second hand-over");
    assert(log.deliveredAtSeq(1) == 1, "id 1 was the first hand-over");
    assert(!log.delivered(4), "id 4 was never handed over");
    assert(log.deliveredAtSeq(4) == 0, "0 means 'never delivered'");
    assert(log.deliveredAtSeq(99) == 0, "an id outside the log was never delivered");
    assert(log.deliveredAtSeq(0) == 0, "id 0 cannot be delivered");
    assert(log.since(0) == before, "a hand-over must leave the accepted log untouched");
}

@("append rejects an id that is not the next id in the log") unittest {
    BusLog log;
    log.append(noticeEntry(1));

    try {
        log.append(noticeEntry(3));
        assert(false, "an id gap must be rejected");
    } catch (AssertError e)
        assert(e.msg.canFind("is not the next id"), e.msg);

    try {
        log.append(noticeEntry(1));
        assert(false, "a duplicate id must be rejected");
    } catch (AssertError e)
        assert(e.msg.canFind("is not the next id"), e.msg);

    assert(log.length() == 1, "a rejected append must not grow the log");
    assert(log.deliveredAtSeq(1) == 0, "a rejected append must not mark anything delivered");
}

@("clear empties all three logs and the delivery index") unittest {
    BusLog log;
    log.append(noticeEntry(1));
    log.appendRefusal(BusRefusalEntry(0, BusKind.notice, "w-3",
            BusTarget(ParticipantTarget("w-9")), BusError.unknown_recipient, 12));
    log.appendDiagnostic(BusDiagnosticKind.wedgeEntered, "1");
    log.markDelivered(1);

    log.clear();
    assert(log.length() == 0 && log.lastId() == 0, "the accepted log is empty");
    assert(log.since(0).length == 0, "no entry survives a clear");
    assert(log.refusals() is null, "an empty refusal log yields a null array");
    assert(log.diagnostics() is null, "an empty diagnostic log yields a null array");
    assert(!log.delivered(1), "the delivery index is empty too");

    // The refusal and diagnostic sequences and the hand-over numbers restart at 1. The accepted-id counter belongs to the bus and keeps running.
    log.append(noticeEntry(2));
    log.appendDiagnostic(BusDiagnosticKind.busCleared, "root");
    assert(log.markDelivered(2), "the fresh index records its first delivery");
    assert(log.lastId() == 2, log.lastId().to!string);
    assert(log.diagnostics()[0].seq == 1, "the diagnostic sequence restarts");
    assert(log.deliveredAtSeq(2) == 1, "the hand-over number restarts");
}

@("clear keeps the id counter: the next session's log continues after the last id") unittest {
    BusLog log;
    log.append(noticeEntry(1));
    log.append(noticeEntry(2));
    log.clear();

    log.append(noticeEntry(3));
    assert(log.lastId() == 3,
            "the accepted id continues across the clear: " ~ log.lastId().to!string);
    auto entries = log.since(0);
    assert(entries.length == 1 && entries[0].id == 3,
            "the new log's first envelope has the continuing id");
    assert(log.since(2).length == 1, "since(id) still starts at the entry after id");
    assert(log.since(3) is null, "since(lastId) is still empty");

    assert(log.markDelivered(3), "the delivery index follows the continuing id");
    assert(log.deliveredAtSeq(3) == 1, "and numbers its first hand-over from 1");
    assert(!log.markDelivered(1), "an id from the previous log is not held any more");
    assert(log.deliveredAtSeq(1) == 0, "and it was never delivered");
}

@("markDelivered ignores an id the log does not hold, and the first hand-over wins") unittest {
    BusLog log;
    foreach (i; 1 .. 6)
        log.append(noticeEntry(cast(ulong) i));
    assert(log.markDelivered(2), "a held id takes the first hand-over number");

    // Nothing to index, so nothing is recorded - a release build has no assert to catch a bad id, and an `Error` here would be a fatal exit. The `false` return is what makes the ignorable call visible to the caller.
    assert(!log.markDelivered(99), "an id the log does not hold records nothing");
    assert(!log.markDelivered(0), "id 0 records nothing");
    assert(!log.delivered(99), "an id the log does not hold must not report a delivery");
    assert(log.deliveredAtSeq(0) == 0, "id 0 is never delivered");
    assert(log.deliveredAtSeq(2) == 1, "the real delivery keeps its number");

    // A repeat is ignored: the index reports the first hand-over, and the number of deliveries stays the number of delivered ids.
    assert(!log.markDelivered(2), "a repeat records nothing");
    assert(log.deliveredAtSeq(2) == 1, "a repeat must not renumber the delivery");
    assert(log.markDelivered(3), "a later first hand-over is still recorded");
    assert(log.deliveredAtSeq(3) == 2, "an ignored call must not consume a hand-over number");
}
