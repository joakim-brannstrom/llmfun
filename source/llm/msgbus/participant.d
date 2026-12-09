/// A model-free participant for bus tests: it records what it is given, acks a pause sweep through its client, and drops every payload without answering anything.
module llm.msgbus.participant;

import llm.msgbus.endpoint : BusEndpoint, BusParticipantCalls;
import llm.msgbus.types : BusBatch;

/// Dropping is the point: a v1 participant that receives and drops is a complete bus implementation, because the bus delivers and the participant decides what a run does with the delivery. The request this stub never answers is the wedge diagnostic.
/// It imports nothing upward (no agent, no chat, no shell) and is not synchronised: record and observe on one thread, or observe after it has exited.
final class MsgbusStubParticipant : BusEndpoint {
    /// Supplied by the test (usually the real client): acks pauses. `null` means "no client", and a pause is then only recorded - the fallback a participant that never acks exercises.
    BusParticipantCalls calls;

    private BusBatch[] batches_;
    private ulong[] pauses_;
    private size_t resumes_;

    this() @safe {
    }

    this(BusParticipantCalls calls) @safe {
        this.calls = calls;
    }

    /// Record a snapshot of `batch` in arrival order and answer nothing: sending, replying and ending a turn all belong to the participant's own run, never to delivery.
    /// The `items` array is duplicated on the way in because a by-value array parameter shares the sender's buffer: without that copy, a sender that reuses a scratch array would rewrite every batch it handed over earlier.
    override void busDeliver(BusBatch batch) @safe {
        BusBatch record = batch;
        record.items = batch.items.dup;
        batches_ ~= record;
    }

    /// Record the sweep, then ack it through `calls` when there is one.
    override void busPause(ulong sweepId) @safe {
        pauses_ ~= sweepId;
        if (calls !is null)
            calls.pauseAck(sweepId);
    }

    /// Count the release. The stub has no run to start, so there is nothing to trigger - but a resume that is sent has to be observable, or a bus test cannot tell an egress from a no-op.
    override void busResume() @safe {
        ++resumes_;
    }

    /// Every recorded batch, in arrival order - a copy the caller owns.
    /// Each `items` array is duplicated too, so writing an item through a result cannot change what the stub recorded. The payloads are shared, not copied: both `item.data` and `item.request.data` are immutable after acceptance by contract.
    BusBatch[] batches() @safe {
        BusBatch[] copies;
        copies.reserve(batches_.length);
        foreach (batch; batches_) {
            BusBatch copy = batch;
            copy.items = batch.items.dup;
            copies ~= copy;
        }
        return copies;
    }

    /// Every recorded pause argument, in arrival order (a copy).
    ulong[] pauses() @safe {
        return pauses_.dup;
    }

    /// How many resumes were recorded.
    size_t resumes() const @safe {
        return resumes_;
    }

    /// Number of items delivered, summed over all recorded batches.
    size_t itemCount() const @safe {
        size_t total;
        foreach (batch; batches_)
            total += batch.items.length;
        return total;
    }

    /// Forget everything recorded so far, so an assertion window can start fresh without rebuilding the participant (and without losing `calls`).
    void reset() @safe {
        batches_ = null;
        pauses_ = null;
        resumes_ = 0;
    }
}

version (unittest) {
    import std.conv : to;
    import std.json : JSONValue;

    import llm.msgbus.types : BusBatchItem, BusFrom, BusKind, BusRole;

    /// One notice from `from`, carrying its own id so a mixed-up order is visible in what the stub hands back.
    private BusBatchItem noticeItem(ulong id, string from = "root") @safe {
        BusBatchItem item;
        item.id = id;
        item.kind = BusKind.notice;
        item.from = BusFrom(from, BusRole.worker);
        item.data = JSONValue.emptyObject;
        return item;
    }

    /// A request: the stub must record it and leave it unanswered for ever.
    private BusBatchItem requestItem(ulong id) @safe {
        BusBatchItem item = noticeItem(id, "root");
        item.kind = BusKind.request;
        return item;
    }

    private BusBatch batchOf(BusBatchItem[] items) @safe {
        BusBatch batch;
        batch.items = items;
        return batch;
    }

    /// The client side as a test observes it: every ack, in arrival order.
    private final class RecordingCalls : BusParticipantCalls {
        private ulong[] acks_;

        void pauseAck(ulong sweepId) @safe {
            acks_ ~= sweepId;
        }

        ulong[] acks() @safe {
            return acks_.dup;
        }
    }
}

@("two deliveries are recorded in arrival order and itemCount sums their items") unittest {
    auto stub = new MsgbusStubParticipant;
    assert(stub.batches().length == 0, "a fresh stub has recorded nothing");
    assert(stub.itemCount() == 0, "a fresh stub counts no items");

    stub.busDeliver(batchOf([noticeItem(1)]));
    stub.busDeliver(batchOf([noticeItem(2), noticeItem(3)]));

    auto batches = stub.batches();
    assert(batches.length == 2, "one delivery, one record: " ~ batches.length.to!string);
    // The two deliveries stay apart: a flush-on-attach batch is one hand-over, not a stream, and the stub must not merge what the bus kept separate.
    assert(batches[0].items.length == 1, "the first delivery had one item");
    assert(batches[0].items[0].id == 1, "the first delivery keeps its id");
    assert(batches[1].items.length == 2, "the second delivery had two items");
    assert(batches[1].items[0].id == 2 && batches[1].items[1].id == 3,
            "the second delivery keeps its order");
    assert(batches[1].items[0].kind == BusKind.notice, "an item keeps its kind");
    assert(stub.itemCount() == 3, "itemCount sums over all batches: " ~ stub.itemCount().to!string);
}

@("a delivery snapshots its items, so a sender that reuses its buffer rewrites nothing") unittest {
    auto stub = new MsgbusStubParticipant;
    auto scratch = [noticeItem(1)];
    stub.busDeliver(batchOf(scratch));

    // The sender keeps its buffer and writes the next envelope into it: the shape a batching producer has, and the reason the record may not alias that buffer.
    scratch[0].id = 99;
    scratch ~= noticeItem(2);

    auto recorded = stub.batches();
    // Only the element write is observable: a slice carries its length, so the append cannot change it. The id is the witness.
    assert(recorded[0].items[0].id == 1,
            "a later write to the sender's buffer must not reach the record");
}

@("busPause records the sweep and acks it exactly once through the client") unittest {
    auto calls = new RecordingCalls;
    auto stub = new MsgbusStubParticipant(calls);

    stub.busPause(4);

    auto pauses = stub.pauses();
    assert(pauses.length == 1, "one pause, one record: " ~ pauses.length.to!string);
    assert(pauses[0] == 4, "the recorded sweep is the one that was addressed");
    auto acks = calls.acks();
    assert(acks.length == 1, "exactly one ack for one pause: " ~ acks.length.to!string);
    assert(acks[0] == 4, "the ack names the same sweep");

    // A second sweep is a second record and a second ack: nothing is coalesced, and the stub never answers a sweep it was not sent.
    stub.busPause(5);
    assert(stub.pauses() == [4UL, 5UL], "pauses keep arrival order");
    assert(calls.acks() == [4UL, 5UL], "each sweep is acked once");
}

@("a pause with no client is still recorded and does not throw") unittest {
    auto stub = new MsgbusStubParticipant;
    assert(stub.calls is null, "a default stub has no client");

    stub.busPause(7);

    auto pauses = stub.pauses();
    assert(pauses.length == 1 && pauses[0] == 7, "the pause is recorded without a client");
}

@("busResume is recorded and acks nothing") unittest {
    auto calls = new RecordingCalls;
    auto stub = new MsgbusStubParticipant(calls);

    stub.busResume();
    stub.busResume();

    assert(stub.resumes() == 2, "every resume is counted: " ~ stub.resumes().to!string);
    assert(stub.pauses().length == 0, "a resume is not a pause");
    assert(calls.acks().length == 0, "and there is nothing to ack");

    stub.reset();
    assert(stub.resumes() == 0, "reset forgets the resumes too");
}

@("a delivered request is recorded and left unanswered") unittest {
    auto calls = new RecordingCalls;
    auto stub = new MsgbusStubParticipant(calls);

    stub.busDeliver(batchOf([requestItem(1)]));

    assert(stub.itemCount() == 1, "the request is recorded like any other item");
    assert(stub.batches()[0].items[0].kind == BusKind.request, "the item keeps its kind");
    // Nothing is answered: no pause was swept, and the only calls the stub can make are acks. The unanswered request is what the wedge diagnostic reports.
    assert(calls.acks().length == 0, "delivering a request must not answer it");
    assert(stub.pauses().length == 0, "delivering a request must not ack a sweep");
}

@("the stub is reached through BusEndpoint, and what it hands out is a copy") unittest {
    auto calls = new RecordingCalls;
    BusEndpoint endpoint = new MsgbusStubParticipant(calls);

    endpoint.busDeliver(batchOf([noticeItem(1)]));
    endpoint.busPause(9);
    endpoint.busResume();

    auto stub = cast(MsgbusStubParticipant) endpoint;
    assert(stub !is null, "the interface put lands on the stub");
    assert(stub.batches().length == 1, "the delivery through the interface was recorded");
    assert(stub.pauses() == [9UL], "the pause through the interface was recorded");
    assert(stub.resumes() == 1, "the resume through the interface was recorded");
    assert(calls.acks() == [9UL], "the pause through the interface was acked");

    // Writing through a result cannot change the record: the outer array and every `items` array are copies, so neither appending nor writing an item lands.
    auto recorded = stub.batches();
    recorded ~= batchOf([noticeItem(7)]);
    recorded[0].items[0].id = 999;
    recorded[0].items = null;
    assert(stub.batches().length == 1, "appending to a result must not reach the record");
    assert(stub.batches()[0].items.length == 1,
            "clearing a result's items must not reach the record");
    assert(stub.batches()[0].items[0].id == 1, "writing an item must not reach the record");

    // A fresh assertion window: both surfaces forget, the client stays attached.
    stub.reset();
    assert(stub.batches().length == 0, "reset forgets every batch");
    assert(stub.itemCount() == 0, "reset forgets every item");
    assert(stub.pauses().length == 0, "reset forgets every pause");
    assert(stub.calls is calls, "reset keeps the client");
}
