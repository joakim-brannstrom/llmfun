/// Application-entry composition for the main agent: the actor system/pool root, the interactive
/// shell start and the root's typed completion wait. No runtime selector is consulted, because
/// the actor runtime is the only one. The interactive entry creates its own system and worker
/// pool, spawns the shell-only `AppAgentActor` host and leaves every main-agent execution resource
/// to the `AgentActor` that host starts; the one-shot entry is `llm.app_agent.actor_one_shot`.
module llm.app_agent.actor_entry;

import logger = std.logger;
import std.datetime : Duration, dur;
import std.parallelism : TaskPool;

import llm.app_agent : AgentDone, AppAgentActor;
import llm.app_agent.runtime_config : runtimePoolSize;
import llm.app_agent.shutdown_supervisor : ShutdownCleanupKind;
import llm.app_config : UserConfig;
import llm.mcp_client.routing : maxInFlightMcpWaits;
import llm.subsystem : deinitLlmfunLocalModel, initLlmfunLocalModel;
import llm.tool_call.announcer : ToolRegistryAnnouncer;
import my.actor : ExitReason, System, TypedAddress, dynSend, makeSystem, scopedActor, sendExit;

version (unittest) import llm.app_agent.shutdown_supervisor : ShutdownResult;

/// The two invocation shapes of the application entry. The runtime itself is
/// always the actor runtime; only the invocation differs.
enum AgentInvocationShape : ubyte {
    interactive,
    oneShot
}

/// A prompt selects the synchronous one-shot; otherwise the interactive shell
/// host starts.
AgentInvocationShape agentInvocationShape(UserConfig.AgentChatConfig conf) @safe pure nothrow {
    return conf.prompt.length == 0 ? AgentInvocationShape.interactive : AgentInvocationShape
        .oneShot;
}

/// Waits for the root's typed completion and reports whether the process
/// backend was finalized. Every production completion carries a shutdown
/// handshake; a completion without one proves nothing about the owner's
/// resources, so its backend flag is not trusted and the entry fails. A missing
/// completion leaves the owner possibly live, so its backend state is kept.
/// The timeout only bounds one wait iteration: a timed-out wait is re-armed, so
/// an interactive session stays alive until the root sends its typed completion.
int awaitAgentDone(T)(ref T root, ref bool backendsFinalized, Duration timeout = 30.dur!"seconds") {
    int code = 0;
    while (true) {
        if (root.receiveTimeout(timeout, (AgentDone ad) {
                code = ad.code;
                if (ad.shutdown.shutdownId.length == 0) {
                    backendsFinalized = false;
                    logger.error("actor entry received a completion without a shutdown handshake");
                    code = code == 0 ? 1 : code;
                } else {
                    backendsFinalized = ad.shutdown.backendFinalized
                    || ad.shutdown.hostFinalizedBackend;
                    if (code == 0 && !backendsFinalized) {
                        logger.error("actor entry completion did not report backend finalization");
                        code = 1;
                    }
                    if (ad.shutdown.cleanup != ShutdownCleanupKind.clean) {
                        foreach (error; ad.shutdown.errors)
                            logger.errorf("shutdown %s cleanup: %s", ad.shutdown.shutdownId, error);
                        if (code == 0)
                            code = 1;
                    }
                }
            }))
            return code;
    }
}

/// The process backend is destroyed only when no execution owner can still use it.
private bool shouldDeinitProcessBackend(bool backendsFinalized, bool ownerMayBeLive) @safe pure nothrow {
    return !backendsFinalized && !ownerMayBeLive;
}

/// Ignore SIGPIPE at app startup: a write to an MCP server child that has
/// just exited must fail with EPIPE (the client reads that as child exit)
/// instead of terminating the process.
void ignoreSigpipe() @trusted nothrow {
    import core.sys.posix.signal : SIGPIPE, SIG_IGN, signal;

    signal(SIGPIPE, SIG_IGN);
}

/// Spawn the per-System registry announcer right after the System exists and
/// register it in the System named registry under its key; the returned
/// handle keeps the address. Both app entries call this before the shell or
/// the `AgentActor` is spawned, so every spawn looks the announcer up.
TypedAddress!ToolRegistryAnnouncer spawnToolRegistryAnnouncer(ref System sys) {
    auto announcer = sys.spawn!ToolRegistryAnnouncer();
    sys.register(ToolRegistryAnnouncer.registryKey, announcer.weakRef);
    return announcer;
}

/// Set the process-wide MCP in-flight wait cap from the worker-pool capacity:
/// max(1, runtimePoolSize() / 2).
void installMcpInFlightCap() @trusted nothrow {
    import core.atomic : atomicStore;
    import std.algorithm : max;

    atomicStore(maxInFlightMcpWaits, max(1, runtimePoolSize() / 2));
}

/// Send the System's registry announcer its exit message when one is
/// registered; a null System or a System without an announcer is a no-op.
void sendToolRegistryAnnouncerExit(System* sys) @safe {
    if (sys is null)
        return;
    auto announcer = sys.lookup(ToolRegistryAnnouncer.registryKey);
    if (!announcer.empty())
        sendExit(announcer, ExitReason.userShutdown);
}

/// The interactive actor entry's system/pool root. The pool carries at least
/// four workers and rises with the CPU count (runtimePoolSize); the main thread
/// stays free for the acknowledged wait.
int appMainActor(UserConfig uconf, UserConfig.AgentChatConfig conf) {
    ignoreSigpipe();
    auto sup = scopedActor;
    auto pool = new TaskPool(runtimePoolSize());
    pool.isDaemon = true;
    auto sys = makeSystem(pool);
    // The announcer address is kept in the System named registry; the
    // shell's startExit looks it up to send its exit message.
    spawnToolRegistryAnnouncer(sys);
    installMcpInFlightCap();
    scope (exit) {
        sys.shutdown();
        pool.finish(true);
    }

    initLlmfunLocalModel();
    // Process-backend ownership follows the one-shot entry: the composed root's
    // dependent barriers finalize the backend, so the entry keeps it only while
    // no owner exists that can have taken it over. A launched or unconfirmed
    // owner therefore always keeps its backend state.
    bool backendsFinalized;
    bool ownerMayBeLive;
    scope (exit) {
        if (shouldDeinitProcessBackend(backendsFinalized, ownerMayBeLive))
            deinitLlmfunLocalModel();
        else if (!backendsFinalized)
            logger.error("actor entry reached actor-system/pool teardown without a confirmed "
                    ~ "owner shutdown; preserving actor-owned backend state");
    }

    try {
        auto shell = sys.spawn!AppAgentActor(uconf, conf, &sys, sup.address());
        ownerMayBeLive = true;
        dynSend(shell, "start");
        return awaitAgentDone(sup, backendsFinalized);
    } catch (Exception e) {
        logger.error("actor entry startup/completion failed: ", e.msg);
    }
    return 1;
}

@("the entry shape follows the prompt and no other input")
unittest {
    UserConfig.AgentChatConfig conf;
    assert(agentInvocationShape(conf) == AgentInvocationShape.interactive,
            "a normal invocation starts the interactive shell host");
    conf.prompt = "summarize this";
    assert(agentInvocationShape(conf) == AgentInvocationShape.oneShot,
            "a prompt starts the synchronous one-shot");
}

@("the actor root keeps a clean typed AgentDone as an owner-closed completion")
unittest {
    auto supervisor = scopedActor;
    bool backendsFinalized;

    ShutdownResult shutdown;
    shutdown.shutdownId = "actor-entry-shutdown";
    shutdown.cleanup = ShutdownCleanupKind.clean;
    shutdown.backendFinalized = true;
    dynSend(supervisor.address, "agentDone", AgentDone(7, shutdown));

    assert(awaitAgentDone(supervisor, backendsFinalized) == 7,
            "the root reports the typed exit code");
    assert(backendsFinalized, "the entry adopts the root's backend finalization");
}

@("a clean completion without backend finalization fails the entry")
unittest {
    auto supervisor = scopedActor;
    bool backendsFinalized;

    ShutdownResult shutdown;
    shutdown.shutdownId = "actor-entry-shutdown";
    shutdown.cleanup = ShutdownCleanupKind.clean;
    dynSend(supervisor.address, "agentDone", AgentDone(0, shutdown));

    assert(awaitAgentDone(supervisor, backendsFinalized) == 1,
            "a clean completion without backend finalization cannot report success");
    assert(!backendsFinalized, "the entry keeps the backend fact honest");
}

@("an unconfirmed actor shutdown stays visible and fails the exit status")
unittest {
    auto supervisor = scopedActor;
    bool backendsFinalized;

    ShutdownResult shutdown;
    shutdown.shutdownId = "actor-entry-shutdown";
    shutdown.cleanup = ShutdownCleanupKind.unconfirmed;
    shutdown.errors = ["owner close was not confirmed"];
    dynSend(supervisor.address, "agentDone", AgentDone(0, shutdown));

    assert(awaitAgentDone(supervisor, backendsFinalized) == 1,
            "an unconfirmed cleanup cannot report a clean process status");
    assert(!backendsFinalized, "an unconfirmed root did not finalize the process backend");
}

@("an exit without a shutdown handshake is unconfirmed and does not trust its backend flag")
unittest {
    auto supervisor = scopedActor;
    bool backendsFinalized;

    // Production only completes through the typed shutdown supervisor. A
    // completion without that handshake proves nothing about the owner's
    // resources, so its backend flag cannot report a clean process status.
    ShutdownResult shutdown;
    shutdown.backendFinalized = true;
    dynSend(supervisor.address, "agentDone", AgentDone(0, shutdown));

    assert(awaitAgentDone(supervisor, backendsFinalized) == 1,
            "an unacknowledged completion cannot report a clean process status");
    assert(!backendsFinalized, "a handshake-free completion's backend flag is not trusted");
}

@("a host-finalized completion is adopted even without an owner")
unittest {
    auto supervisor = scopedActor;
    bool backendsFinalized;

    ShutdownResult shutdown;
    shutdown.shutdownId = "unavailable-shutdown-1";
    shutdown.cleanup = ShutdownCleanupKind.unconfirmed;
    shutdown.hostFinalizedBackend = true;
    dynSend(supervisor.address, "agentDone", AgentDone(1, shutdown));

    assert(awaitAgentDone(supervisor, backendsFinalized) == 1,
            "the host-finalized shell still reports its unconfirmed closure");
    assert(backendsFinalized, "the entry adopts the host's backend finalization");
}

@("a timed-out wait re-arms until the typed AgentDone arrives")
unittest {
    import core.thread : Thread;

    auto supervisor = scopedActor;
    bool backendsFinalized;
    auto target = supervisor.address;

    auto sender = new Thread({
        Thread.sleep(20.dur!"msecs");
        ShutdownResult shutdown;
        shutdown.shutdownId = "actor-entry-shutdown";
        shutdown.cleanup = ShutdownCleanupKind.clean;
        shutdown.backendFinalized = true;
        dynSend(target, "agentDone", AgentDone(7, shutdown));
    });
    sender.start();
    scope (exit)
        sender.join();

    assert(awaitAgentDone(supervisor, backendsFinalized, 2.dur!"msecs") == 7,
            "a timed-out wait must re-arm until the typed completion arrives");
    assert(backendsFinalized, "the entry adopts the root's backend finalization");
}

@("the process backend is deinitialized only when no owner may be live")
unittest {
    assert(shouldDeinitProcessBackend(false, false));
    assert(!shouldDeinitProcessBackend(true, false));
    assert(!shouldDeinitProcessBackend(false, true));
    assert(!shouldDeinitProcessBackend(true, true));
}

@("the entry startup wiring ignores SIGPIPE, spawns and registers the announcer, and sets the MCP in-flight cap from the pool size")
unittest {
    import core.sys.posix.signal : SIGPIPE, SIG_IGN, sigaction, sigaction_t;
    import std.algorithm : max;

    import llm.mcp_client.routing : lockRoutingTest, unlockRoutingTest;

    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();
    auto savedCap = maxInFlightMcpWaits;
    scope (exit)
        maxInFlightMcpWaits = savedCap;

    ignoreSigpipe();
    sigaction_t disposition;
    assert(sigaction(SIGPIPE, null, &disposition) == 0, "reading the SIGPIPE disposition failed");
    assert(disposition.sa_handler == SIG_IGN, "SIGPIPE must be ignored after the startup wiring");

    auto pool = new TaskPool(2);
    pool.isDaemon = true;
    auto sys = makeSystem(pool);
    scope (exit) {
        sys.shutdown();
        pool.finish(true);
    }

    auto announcer = spawnToolRegistryAnnouncer(sys);
    auto registered = sys.lookup(ToolRegistryAnnouncer.registryKey);
    assert(!registered.empty(), "the announcer is registered under its key");
    assert(registered.toHash == announcer.weakRef.toHash,
            "the registered address is the spawned announcer");
    assert(registered.isAlive(), "the announcer is alive after the spawn");

    installMcpInFlightCap();
    assert(maxInFlightMcpWaits == max(1, runtimePoolSize() / 2),
            "the in-flight cap is max(1, runtimePoolSize() / 2)");
}

@(
        "the entry shutdown wiring stops the registered announcer and is a no-op without a System or an announcer")
unittest {
    import core.thread : Thread;
    import core.time : MonoTime, seconds;

    sendToolRegistryAnnouncerExit(null);

    auto pool = new TaskPool(1);
    pool.isDaemon = true;
    auto sys = makeSystem(pool);
    scope (exit) {
        sys.shutdown();
        pool.finish(true);
    }

    assert(sys.lookup(ToolRegistryAnnouncer.registryKey).empty(),
            "no announcer is registered on a fresh System");
    sendToolRegistryAnnouncerExit(&sys);

    auto announcer = spawnToolRegistryAnnouncer(sys);
    auto registered = sys.lookup(ToolRegistryAnnouncer.registryKey);
    assert(registered.isAlive(), "the announcer is alive before the exit message");
    sendToolRegistryAnnouncerExit(&sys);
    auto deadline = MonoTime.currTime + 5.seconds;
    while (registered.isAlive() && MonoTime.currTime < deadline)
        Thread.sleep(1.dur!"msecs");
    assert(!registered.isAlive(), "the exit message stops the announcer");
}

@(
        "the entry wiring with a temp config spawns one client per enabled server and a silent server contributes no tools")
unittest {
    import core.thread : Thread;
    import core.time : MonoTime, seconds;
    import std.algorithm : max;
    import std.string : startsWith;

    import llm.config : LlmConfig, McpServerConfig;
    import llm.mcp_client : spawnMcpClients, stopMcpClients;
    import llm.mcp_client.routing : lockRoutingTest, unlockRoutingTest;
    import llm.tool_call : getFunctions;

    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();
    auto savedCap = maxInFlightMcpWaits;
    scope (exit)
        maxInFlightMcpWaits = savedCap;

    auto pool = new TaskPool(2);
    pool.isDaemon = true;
    auto sys = makeSystem(pool);
    scope (exit) {
        sys.shutdown();
        pool.finish(true);
    }

    ignoreSigpipe();
    auto announcer = spawnToolRegistryAnnouncer(sys);
    installMcpInFlightCap();

    LlmConfig cfg;
    cfg.mcpServers["mcpc_t13_entry_a"] = McpServerConfig(command: "sh", args: [
        "-c", "exec cat > /dev/null"
    ], timeout: 10.dur!"seconds");
    cfg.mcpServers["mcpc_t13_entry_b"] = McpServerConfig(command: "sh", args: [
        "-c", "exec cat > /dev/null"
    ], timeout: 10.dur!"seconds");
    auto clients = spawnMcpClients(sys, cfg);

    assert(clients.length == 2, "one client actor per enabled server");
    foreach (client; clients)
        assert(client.isAlive(), "the spawned client actor is alive");
    foreach (f; getFunctions())
        assert(!f.name.startsWith("mcpc_t13_entry_"), "a silent server must not contribute a tool");

    stopMcpClients(clients);
    foreach (client; clients) {
        auto deadline = MonoTime.currTime + 5.seconds;
        while (client.isAlive() && MonoTime.currTime < deadline)
            Thread.sleep(1.dur!"msecs");
        assert(!client.isAlive(), "stopMcpClients ends every client actor");
    }
    sendToolRegistryAnnouncerExit(&sys);
    assert(maxInFlightMcpWaits == max(1, runtimePoolSize() / 2),
            "the in-flight cap stays set while the clients stop");
}
