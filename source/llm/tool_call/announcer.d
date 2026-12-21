/// Per-System actor that broadcasts the payload-less `toolRegistryChanged`
/// notice to its subscribers: replay-on-register and dead-subscriber pruning.
module llm.tool_call.announcer;

import std.array : array;
import std.algorithm : filter;

import my.actor : ActorRef, WeakAddress, dynSend;

/// Subscriber list of the registry-change notice. One instance exists per
/// `System` (the app spawns it at startup and registers it in the System
/// named registry under `registryKey`).
class ToolRegistryAnnouncer {
    /// System named-registry key the announcer is registered under.
    enum string registryKey = "toolRegistryAnnouncer";

    private {
        ActorRef self_;
        WeakAddress[] subscribers_;
    }

    void onSpawn(ActorRef self) @safe {
        self_ = self;
    }

    /// Register subscriber and immediately send it "toolRegistryChanged".
    /// A dead new address is dropped without a send attempt.
    void register(WeakAddress subscriber) @safe {
        pruneDead();
        if (!subscriber.isAlive())
            return;
        subscribers_ ~= subscriber;
        dynSend(subscriber, "toolRegistryChanged");
    }

    /// Remove every entry pointing at the same target identity. Removing an
    /// absent identity is a no-op.
    void unregister(WeakAddress subscriber) @safe {
        const target = subscriber.toHash();
        subscribers_ = subscribers_.filter!(a => a.toHash() != target).array;
    }

    /// Prune dead subscribers, then send "toolRegistryChanged" (no payload)
    /// to every live subscriber. No subscribers is a no-op.
    void announce() @safe {
        pruneDead();
        foreach (subscriber; subscribers_)
            dynSend(subscriber, "toolRegistryChanged");
    }

    private void pruneDead() @safe {
        WeakAddress[] alive;
        foreach (subscriber; subscribers_)
            if (subscriber.isAlive())
                alive ~= subscriber;
        subscribers_ = alive;
    }

    /// Returns: the number of subscribers held.
    size_t subscriberCount() @safe {
        return subscribers_.length;
    }
}

version (unittest) {
    import core.thread : Thread;
    import core.time : Duration, MonoTime, msecs, seconds;
    import std.datetime : Clock;

    import my.actor : ExitReason, makeSystem, scopedActor, sendExit;

    /// Counts the notices a subscriber actor received.
    private final class NoticeProbe {
        int count;
    }

    /// Subscriber fixture: counts every toolRegistryChanged notice in its probe.
    private class NoticeSubscriber {
        private NoticeProbe probe;

        this(NoticeProbe probe) {
            this.probe = probe;
        }

        void toolRegistryChanged() {
            ++probe.count;
        }
    }

    private bool waitForCount(NoticeProbe probe, int expected, Duration timeout = 5.seconds) {
        auto deadline = MonoTime.currTime + timeout;
        while (probe.count < expected && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        return probe.count >= expected;
    }

    private bool waitForDead(WeakAddress addr, Duration timeout = 5.seconds) {
        auto deadline = MonoTime.currTime + timeout;
        while (addr.isAlive() && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        return !addr.isAlive();
    }

    /// Reads the announcer's subscriber count through a request message (the
    /// read stays on the actor thread and orders after every earlier send).
    private size_t subscriberCount(WeakAddress announcer) {
        size_t count;
        auto scoped = scopedActor;
        scoped.dynRequest(announcer, Clock.currTime + 5.seconds,
                "subscriberCount").then((size_t value) { count = value; });
        return count;
    }
}

@("announcer: register replays exactly one toolRegistryChanged notice to the new subscriber")
unittest {
    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto announcer = sys.spawn!ToolRegistryAnnouncer;
    auto probe = new NoticeProbe;
    auto subscriber = sys.spawn!NoticeSubscriber(probe);

    dynSend(announcer, "register", subscriber.weakRef);
    assert(waitForCount(probe, 1), "register must replay one notice to the new subscriber");
    Thread.sleep(20.msecs);
    assert(probe.count == 1, "register must replay exactly one notice");
}

@("announcer: announce reaches every live subscriber")
unittest {
    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto announcer = sys.spawn!ToolRegistryAnnouncer;
    auto firstProbe = new NoticeProbe;
    auto secondProbe = new NoticeProbe;
    auto first = sys.spawn!NoticeSubscriber(firstProbe);
    auto second = sys.spawn!NoticeSubscriber(secondProbe);

    dynSend(announcer, "register", first.weakRef);
    dynSend(announcer, "register", second.weakRef);
    assert(waitForCount(firstProbe, 1) && waitForCount(secondProbe, 1),
            "both subscribers must receive the replay");

    dynSend(announcer, "announce");
    assert(waitForCount(firstProbe, 2) && waitForCount(secondProbe, 2),
            "announce must reach every live subscriber");
}

@("announcer: dead addresses are pruned on register and on announce without a send attempt")
unittest {
    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto announcer = sys.spawn!ToolRegistryAnnouncer;
    auto dead = sys.spawn!NoticeSubscriber(new NoticeProbe);
    auto deadAddr = dead.weakRef;
    sendExit(deadAddr, ExitReason.kill);
    assert(waitForDead(deadAddr), "the subscriber must be down before it is registered");

    // Registering a dead address drops it: no entry is added, no notice sent.
    dynSend(announcer, "register", deadAddr);
    assert(subscriberCount(announcer.weakRef) == 0, "a dead subscriber must not be added");

    auto liveProbe = new NoticeProbe;
    auto live = sys.spawn!NoticeSubscriber(liveProbe);
    dynSend(announcer, "register", live.weakRef);
    assert(waitForCount(liveProbe, 1), "the live subscriber must receive the replay");
    assert(subscriberCount(announcer.weakRef) == 1,
            "only the live subscriber may be held after register");

    // A subscriber dying later is pruned by announce.
    sendExit(live.weakRef, ExitReason.kill);
    assert(waitForDead(live.weakRef), "the live subscriber must be down before announce");
    dynSend(announcer, "announce");
    assert(subscriberCount(announcer.weakRef) == 0, "announce must prune the dead subscriber");
}

@("announcer: unregister removes by target identity and a second unregister is harmless")
unittest {
    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto announcer = sys.spawn!ToolRegistryAnnouncer;
    auto firstProbe = new NoticeProbe;
    auto secondProbe = new NoticeProbe;
    auto first = sys.spawn!NoticeSubscriber(firstProbe);
    auto second = sys.spawn!NoticeSubscriber(secondProbe);
    dynSend(announcer, "register", first.weakRef);
    dynSend(announcer, "register", second.weakRef);
    assert(waitForCount(firstProbe, 1) && waitForCount(secondProbe, 1),
            "both subscribers must receive the replay");

    dynSend(announcer, "unregister", first.weakRef);
    dynSend(announcer, "announce");
    assert(waitForCount(secondProbe, 2), "the remaining subscriber must receive the announce");
    Thread.sleep(20.msecs);
    assert(firstProbe.count == 1, "the unregistered subscriber must not receive the announce");

    dynSend(announcer, "unregister", first.weakRef); // second unregister: harmless
    dynSend(announcer, "unregister", WeakAddress.init); // absent identity: harmless
    dynSend(announcer, "announce");
    assert(waitForCount(secondProbe, 3), "announce must keep reaching the remaining subscriber");
    Thread.sleep(20.msecs);
    assert(firstProbe.count == 1, "a repeated unregister must not touch another subscriber");
    assert(subscriberCount(announcer.weakRef) == 1,
            "only the remaining subscriber may stay registered");
}

@("announcer: announce with no subscribers is a no-op and the actor stays alive")
unittest {
    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto announcer = sys.spawn!ToolRegistryAnnouncer;
    dynSend(announcer, "announce");
    assert(subscriberCount(announcer.weakRef) == 0, "no subscriber may appear from an announce");
    assert(announcer.weakRef.isAlive(), "an empty announce must not stop the announcer");

    auto probe = new NoticeProbe;
    auto subscriber = sys.spawn!NoticeSubscriber(probe);
    dynSend(announcer, "register", subscriber.weakRef);
    assert(waitForCount(probe, 1), "the announcer must still replay after an empty announce");
}

@(
        "announcer: register does not dedup, so a repeated registration gets two notices and unregister removes every entry")
unittest {
    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto announcer = sys.spawn!ToolRegistryAnnouncer;
    auto probe = new NoticeProbe;
    auto subscriber = sys.spawn!NoticeSubscriber(probe);

    dynSend(announcer, "register", subscriber.weakRef);
    dynSend(announcer, "register", subscriber.weakRef);
    assert(waitForCount(probe, 2), "each registration must replay one notice");
    assert(subscriberCount(announcer.weakRef) == 2, "register must append without deduplication");

    dynSend(announcer, "announce");
    assert(waitForCount(probe, 4), "a duplicate registration must receive the announce twice");

    dynSend(announcer, "unregister", subscriber.weakRef);
    assert(subscriberCount(announcer.weakRef) == 0,
            "unregister must remove every entry of the target identity");
}
