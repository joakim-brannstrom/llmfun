/// Shared runtime configuration for the application entries.
module llm.app_agent.runtime_config;

import std.algorithm : max;

int runtimePoolSize() @safe pure nothrow {
    import std.parallelism : totalCPUs;

    return poolSizeFor(totalCPUs);
}

private int poolSizeFor(uint cpus) @safe pure nothrow @nogc {
    return cast(int) max(4u, cpus);
}

@("the worker pool keeps a floor of four workers and follows the CPU count")
unittest {
    import std.parallelism : totalCPUs;

    assert(poolSizeFor(0) == 4);
    assert(poolSizeFor(1) == 4);
    assert(poolSizeFor(3) == 4);
    assert(poolSizeFor(4) == 4);
    assert(poolSizeFor(5) == 5);
    assert(poolSizeFor(8) == 8);
    assert(poolSizeFor(64) == 64);
    assert(runtimePoolSize() == poolSizeFor(totalCPUs));
    assert(runtimePoolSize() >= 4);
}
