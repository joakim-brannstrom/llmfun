/// Copy-on-write MCP route table (model-facing tool name -> owning client
/// actor address + wait limit) and the process-wide in-flight wait cap.
module llm.mcp_client.routing;

import core.atomic : MemoryOrder, atomicLoad, atomicStore, cas;
import core.thread : Thread;
import std.datetime : Duration;

import my.actor.mailbox : WeakAddress;

/// One registered MCP tool's route back to the client actor that owns it.
struct McpRoute {
    /// Address of the owning client actor.
    WeakAddress client;
    /// Max time the shared callback waits for the client actor: the server
    /// timeout plus the callback wait slack.
    Duration waitLimit;
}

/// Process-wide in-flight MCP wait cap; the app wiring sets it to
/// max(1, runtimePoolSize() / 2).
__gshared int maxInFlightMcpWaits = 1;

// Copy-on-write snapshot: mutations run under routesSpin_ and publish a fresh
// table; a published table is never written, so lookup copies the reference
// without locking (the __gshared access is why these functions are @trusted).
private __gshared McpRoute[string] routes_;
private __gshared shared(int) routesSpin_;
private __gshared shared(int) inFlightWaits_;

private void lockRoutes() @trusted nothrow @nogc {
    while (!cas(&routesSpin_, 0, 1))
        Thread.yield();
}

private void unlockRoutes() @trusted nothrow @nogc {
    atomicStore!(MemoryOrder.rel)(routesSpin_, 0);
}

/** Record a route if its name is free.
 * Params:
 *   modelFacingName is the tool name the model calls.
 *   route is the client address and wait limit to record.
 * Returns: true when recorded, false when the key exists (never overwritten).
 */
bool record(string modelFacingName, McpRoute route) @trusted {
    lockRoutes();
    scope (exit)
        unlockRoutes();
    if (modelFacingName in routes_)
        return false;
    McpRoute[string] next;
    foreach (name, existing; routes_)
        next[name] = existing;
    next[modelFacingName] = route;
    routes_ = next;
    return true;
}

/** Remove a route.
 * Params:
 *   modelFacingName is the tool name to remove.
 * Returns: true when a route existed and was removed.
 */
bool remove(string modelFacingName) @trusted {
    lockRoutes();
    scope (exit)
        unlockRoutes();
    if ((modelFacingName in routes_) is null)
        return false;
    McpRoute[string] next;
    foreach (name, existing; routes_)
        if (name != modelFacingName)
            next[name] = existing;
    routes_ = next;
    return true;
}

/** Look up a route. Lock-free: copies the published table reference; a
 * published table is never written again.
 * Params:
 *   modelFacingName is the tool name to look up.
 *   route receives the found route.
 * Returns: true and the route when present.
 */
bool lookup(string modelFacingName, out McpRoute route) @trusted {
    auto table = routes_;
    if (auto found = modelFacingName in table) {
        route = *found;
        return true;
    }
    return false;
}

/// Returns: true when a wait slot was taken, false when already at maxInFlightMcpWaits.
bool tryAcquireWaitSlot() @trusted nothrow @nogc {
    auto cap = atomicLoad(maxInFlightMcpWaits);
    for (;;) {
        auto current = atomicLoad(inFlightWaits_);
        if (current >= cap)
            return false;
        if (cas(&inFlightWaits_, current, current + 1))
            return true;
    }
}

/// Return one in-flight wait slot (never drops below zero).
void releaseWaitSlot() @trusted nothrow @nogc {
    for (;;) {
        auto current = atomicLoad(inFlightWaits_);
        if (current <= 0)
            return;
        if (cas(&inFlightWaits_, current, current - 1))
            return;
    }
}

version (unittest) {
    import core.sys.posix.pthread : PTHREAD_MUTEX_INITIALIZER,
        pthread_mutex_lock, pthread_mutex_t, pthread_mutex_unlock;

    // Statically initialized: no module constructor, so this adds no
    // constructor-order edge.
    private __gshared pthread_mutex_t routingTestMutex = PTHREAD_MUTEX_INITIALIZER;

    /// Serializes the tests that depend on the process-wide route table or the
    /// in-flight wait cap: the test runner executes unittests concurrently.
    void lockRoutingTest() @trusted nothrow {
        pthread_mutex_lock(&routingTestMutex);
    }

    void unlockRoutingTest() @trusted nothrow {
        pthread_mutex_unlock(&routingTestMutex);
    }

    /// Clear the route table (test isolation only).
    void resetForTests() @trusted {
        lockRoutes();
        scope (exit)
            unlockRoutes();
        routes_ = null;
    }
}

@("route table: record, lookup and remove round-trip; record never overwrites an existing key")
unittest {
    import core.time : msecs;

    import my.actor.mailbox : makeAddress;

    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    immutable key = "mcpc_t7_route_roundtrip";
    scope (exit)
        remove(key);

    McpRoute route;
    assert(!lookup(key, route), "an unregistered key has no route");
    assert(!remove(key), "removing an absent key returns false");

    auto target = makeAddress();
    auto first = McpRoute(target.weakRef, 1500.msecs);
    assert(record(key, first));
    assert(lookup(key, route));
    assert(route.waitLimit == first.waitLimit, "lookup returns the recorded wait limit");
    assert(route.client.toHash() == first.client.toHash(), "lookup returns the recorded client");

    auto second = McpRoute(WeakAddress.init, 500.msecs);
    assert(!record(key, second), "an existing key is refused");
    assert(lookup(key, route));
    assert(route.waitLimit == first.waitLimit, "record must never overwrite the stored route");

    assert(remove(key));
    assert(!lookup(key, route));
    assert(!remove(key));
}

@("in-flight wait slots refuse at the cap and are reusable after release")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto savedCap = maxInFlightMcpWaits;
    scope (exit)
        maxInFlightMcpWaits = savedCap;
    maxInFlightMcpWaits = 1;

    int held;
    scope (exit) {
        foreach (_; 0 .. held)
            releaseWaitSlot();
    }

    while (held < 1000 && tryAcquireWaitSlot())
        ++held;
    assert(held >= 1, "at least one slot must be available");
    assert(held < 1000, "the cap must refuse before the loop bound");
    assert(!tryAcquireWaitSlot(), "the cap keeps refusing while every slot is held");

    releaseWaitSlot();
    --held;
    assert(tryAcquireWaitSlot(), "a released slot can be acquired again");
    ++held;
}

@("resetForTests clears the recorded routes")
unittest {
    import core.time : msecs;

    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    immutable key = "mcpc_t7_route_reset";
    assert(record(key, McpRoute(WeakAddress.init, 100.msecs)));
    resetForTests();
    McpRoute route;
    assert(!lookup(key, route), "a reset table has no routes");
}
