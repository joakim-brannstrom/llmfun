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
import llm.subsystem : deinitLlmfunLocalModel, initLlmfunLocalModel;
import my.actor : dynSend, makeSystem, scopedActor;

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
int awaitAgentDone(T)(ref T root, ref bool backendsFinalized, Duration timeout = 30.dur!"seconds") {
    int code = 0;
    bool done;
    while (!done) {
        if (!root.receiveTimeout(timeout, (AgentDone ad) {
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
                done = true;
            })) {
            logger.error("actor entry did not receive typed AgentDone before completion timeout");
            return 1;
        }
    }
    return code;
}

/// The process backend is destroyed only when no execution owner can still use it.
private bool shouldDeinitProcessBackend(bool backendsFinalized, bool ownerMayBeLive) @safe pure nothrow {
    return !backendsFinalized && !ownerMayBeLive;
}

/// The interactive actor entry's system/pool root. The pool has one worker per
/// execution owner and the main thread stays free for the acknowledged wait.
int appMainActor(UserConfig uconf, UserConfig.AgentChatConfig conf) {
    auto sup = scopedActor;
    auto pool = new TaskPool(runtimePoolSize);
    pool.isDaemon = true;
    auto sys = makeSystem(pool);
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

@("a missing AgentDone times out as a failed entry instead of hanging")
unittest {
    auto supervisor = scopedActor;
    bool backendsFinalized;

    assert(awaitAgentDone(supervisor, backendsFinalized, 5.dur!"msecs") == 1,
            "absence of typed completion must produce a nonzero entry result");
    assert(!backendsFinalized, "the owner may still be live, so its resources stay unfinalized");
}

@("the process backend is deinitialized only when no owner may be live")
unittest {
    assert(shouldDeinitProcessBackend(false, false));
    assert(!shouldDeinitProcessBackend(true, false));
    assert(!shouldDeinitProcessBackend(false, true));
    assert(!shouldDeinitProcessBackend(true, true));
}
