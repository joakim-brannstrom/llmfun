/// Handles the 'agent' subcommand: the interactive shell host. The shell owns
/// non-active session metadata, global state, the bounded TUI lane, pipeline
/// display bracketing and the typed shutdown handshake; the AgentActor owns the
/// main agent, its chat, model, prompt, skills and owner-local RAG resources.
module llm.app_agent;

import logger = std.logger;
import core.time : msecs;
import std.algorithm;
import std.array : empty, array, appender;
import std.conv : to, text;
import std.datetime : Clock, SysTime, DateTime, UTC, Duration, dur;
import std.exception : collectException;
import std.format : format;
import std.path : buildPath;
import std.string : strip, startsWith, join;
import std.sumtype : match;

import llm.agent.actor : AgentActor, AgentBootstrap, AgentBootstrapFailed,
    AgentBootstrapReady, AgentResourceFactory;
import llm.agent.production_resources : StandardAgentResourceFactory;
import llm.agent.protocol;
import llm.agent.session_port : AgentSessionDescriptor, SessionMetaSnapshot;
import llm.agent.session_controller : ownedSessionSnapshot;
import llm.agent.stats : ModelChanged, ModelSelectionSnapshot,
    SkillManifestEntry, SkillManifestSnapshot;
import llm.agent.telemetry : AgentRuntimeMode, AgentTelemetrySnapshot;
import llm.app_agent.actor_command_client;
import llm.app_agent.pipeline_invocation : ActorPipelineControlPort,
    PipelineInvocationFactory, StandardPipelineInvocationFactory;
import llm.app_agent.actor_session_host;
import llm.app_agent.host_view : HostView;
import llm.app_agent.operational_metrics : OperationalMetrics, OperationalSnapshot;
import llm.app_agent.session_port_adapter : SessionPortAdapter;
import llm.app_agent.shutdown_supervisor : ShutdownCleanupKind, ShutdownResult,
    ShutdownSupervisor, ShutdownSupervisorHost;
import llm.app_agent.slash;
import llm.app_agent.ui;
import llm.app_config : UserConfig, userToLlmConfig, openRagOwner;
import llm.composition_services : BackendAdapters, CompositionServices, autoOptimizeDependentId,
    dialogueReasoningWorkerDependentId, dropRagSyncDependentId,
    mainAgentDependentId, memoryTierDependentId;
import llm.common.embedder : Embedder, createEmbedder;
import llm.config : RagConfig;
import llm.config;
import llm.dragdrop : DropOwner, DropReport, DropWorker, makeDropWorkerConfig;
import llm.mcp_client : spawnMcpClients, stopMcpClients;
import llm.msgbus.actor : MessageBusActor;
import llm.msgbus.core : MessageBus;
import llm.msgbus.endpoint : BusEndpoint;
import llm.msgbus.types : BusBatch, BusRefusal, ClientToken, busRoleFromName, formatRefusal;
import llm.query;
import llm.rag.auto_optimize : AutoOptimizeActor;
import llm.rag.dialogue_index : DialogueIndex;
import llm.rag.drop_rag : DropRagActor;
import llm.rag.database : timeout;
import llm.rag.reasoning_index : ReasoningIndex, loadReasoningPrompt;
import llm.rag.access : DependentRecord, DependentState, DependentStopPort,
    RagAccessFactory, ServiceLifetimeRegistry;
import llm.session : SessionId, SessionMeta, SessionStore, isValidId;
import llm.start_location : checkStartLocation;
import llm.telemetry : sendSyslog;
import llm.tui;
import llm.utility;
import llmfun_tui;

import my.actor : ActorShell, Channel, Config, ExitReason, System, WeakAddress, monitor, sendExit;
import my.optional : Optional, hasValue, orElse;
import my.path : Path, AbsolutePath;

private immutable SysTime UnixEpoch = SysTime(DateTime(1970, 1, 1), UTC());

private immutable(string[]) MonthAbbr = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov",
    "Dec"
];

/// The dependent id of the session's bus actor in `dependents_` and the shutdown supervisor.
/// The bus actor owns no RAG resource, so its terminal acknowledgment is its own `DownMsg` after the stop-port exit.
enum messageBusActorDependentId = "message-bus-actor";

/// Everything the shell owns for the bus. `sys.spawn` returns a typed address, never the instance, so actors are held as addresses.
/// The root's client token is the capability the agent's own client presents when it attaches itself: the shell mints it here, on the body, before the bus actor exists, and keeps no client handle.
struct MessageBusSession {
    MessageBus bus;
    WeakAddress busActorAddress; // MessageBusActor
    ClientToken rootToken; // the capability the agent's client presents
}

/// The production delivery sink: a released address is `false`. A live one gets one compile-time-checked `busDeliver` put. A death arrives as the endpoint's `DownMsg`, never here.
/// `package(llm)`, not bare `package`: this is a package module (`module llm.app_agent`), so a bare `package` stops inside `llm.app_agent`, and the acceptance suite binds this production sink to prove the delivery seam.
package(llm) bool actorSink(WeakAddress endpoint, BusBatch batch) @trusted {
    auto strong = endpoint.lock();
    if (strong.empty)
        return false;
    Channel!BusEndpoint(endpoint, cast(ActorShell*) null).busDeliver(batch);
    return true;
}

/// The production pause egress: one `busPause(sweepId)` put.
package void actorPauseSink(WeakAddress endpoint, ulong sweepId) @trusted {
    Channel!BusEndpoint(endpoint, cast(ActorShell*) null).busPause(sweepId);
}

/// The production resume egress: one `busResume` put.
package void actorResumeSink(WeakAddress endpoint) @trusted {
    Channel!BusEndpoint(endpoint, cast(ActorShell*) null).busResume();
}

/// Composes the session's message bus into the shell: the body with the production sinks, the detached `MessageBusActor`, and the root participant registered with no endpoint.
/// `messageBus.enabled: false` creates nothing.
package void composeMessageBus(ref AgentApp app, System* sys,
        ServiceLifetimeRegistry dependents, ShutdownSupervisor supervisor, WeakAddress shellAddress) {
    if (!app.llmConf.messageBus.enabled)
        return;
    auto busConf = app.llmConf.messageBus;
    auto bus = new MessageBus(busConf, (WeakAddress endpoint, BusBatch batch) @safe => actorSink(endpoint,
            batch), (WeakAddress endpoint, ulong sweepId) @safe => actorPauseSink(endpoint,
            sweepId), (WeakAddress endpoint) @safe => actorResumeSink(endpoint));
    // The one cap that is not in MessageBusConfig: the shared topic-name limit.
    bus.setMaxTopicLength(cast(size_t) app.llmConf.toolLimits.maxTopicLength);
    // No endpoint yet - the agent exists later and attaches itself. The body is single-owner, so the registration runs here, before the actor that takes it over is spawned. After the spawn only the actor calls it.
    auto registered = bus.register(busConf.rootId, busRoleFromName(busConf.rootRole),
            WeakAddress.init, busConf.rootSubscriptions, "root");
    ClientToken token;
    string refusal;
    registered.match!((ClientToken minted) { token = minted; }, (BusRefusal r) {
        refusal = formatRefusal(r);
    });
    if (refusal.length)
        throw new Exception("message bus root registration failed: " ~ refusal);
    auto busActor = sys.spawn!(Config.detached, MessageBusActor)(bus);
    app.msgbus_ = MessageBusSession(bus, busActor.weakRef, token);
    auto busStop = new ActorExitStopPort;
    dependents.register(messageBusActorDependentId, busStop);
    busStop.attach(busActor.weakRef);
    supervisor.watchDependent(messageBusActorDependentId, busActor.weakRef);
    monitor(shellAddress, busActor.weakRef);
}

/// Tells the agent actor the bus actor's address as its async callee, so the bus's death resolves a waiting tool call instead of leaving it without an answer.
/// The shell does not attach the agent to the bus: the agent owns its bus client and attaches itself in `handleStart`, using the token the shell minted here.
package void observeBusForAgent(ref AgentApp app, WeakAddress agent) {
    import my.actor : dynSend;

    if (app.msgbus_.bus is null)
        return; // messageBus.enabled: false
    if (!app.msgbus_.rootToken.valid())
        return; // no capability: nothing to observe for
    dynSend(agent, "observeAsyncCallee", app.msgbus_.busActorAddress);
}

struct AgentApp {
    package {
        LlmConfig llmConf;
        DialogueIndex dialogueIndex;
        ReasoningIndex reasoningIndex;
        SessionStore sessionStore;
        SessionMeta activeSession;
        SessionId pendingDeleteId; // session id awaiting /delete confirmation

        AgentStats acknowledgedStats_;
        bool hasAcknowledgedStats_;
        // Last model index the main agent acknowledged. -1 means none, so no row is marked active.
        long acknowledgedModelIndex_ = -1;
        SkillManifestSnapshot acknowledgedSkillManifest_;
        bool hasSkillManifest_;
        ActorCommandClient actorCommands_;
        ActorSessionHost actorSessions_;
        AgentSessionDescriptor actorInitialSession_;
        bool actorPipelineDisplayActive_;
        bool pipelineInvocationActive_;
        PipelineInvocationFactory pipelineInvocations_;
        void delegate() pipelineInvocationCloseBarrier_;
        bool debugMode;
        UserConfig.AgentChatConfig conf_;
        UiMessenger uiMsg;
        SlashCommandRegistry slashCommands_;

        // From LlmConfig so the startup bootstrap hands the agent the same
        // no-CWD input the shell started with.
        bool noCwdConfig_;

        // The app-side half of "a run is in flight", true for the whole bracket
        // of a pipeline invocation.
        bool runInFlight;

        // Nesting depth of open display brackets: a pipeline invocation can be
        // nested inside another bracket, so the ready edge only crosses at the
        // outermost close.
        int runBracketDepth_;

        // The busy edge, bracketing one display run. The ready flag clears on
        // the first (outermost) open and sets on the last close; the crossing
        // carries the messenger's busy/ready message so the composer follows
        // the real run span. Unwinding closes the bracket (scope-exit), keeping
        // the flag and the composer consistent on thrown runs.
        void agentBusy() {
            if (runBracketDepth_++ == 0) {
                runInFlight = true;
                uiMsg.busy();
            }
        }

        void agentReady() {
            if (runBracketDepth_ > 0 && --runBracketDepth_ == 0) {
                runInFlight = false;
                uiMsg.ready();
            }
        }

        long noticeSeq_;

        /// The session's message bus. Null fields until `startSetup` composes it. `bus is null` when `messageBus.enabled: false`.
        MessageBusSession msgbus_;
    }

    @disable this(this);

    this(UserConfig.AgentChatConfig conf) {
        this.conf_ = conf;
        this.uiMsg = new UiMessenger(new TuiBlockedSink());
        registerBuiltinCommands(slashCommands_);
        foreach (cmd; startupSlashCommands()) {
            auto ignore = slashCommands_.register(cmd);
        }
    }

    /// Public plugin seam: register a slash command on this agent instance.
    public void registerSlashCommand(SlashCommand cmd) {
        auto ignore = slashCommands_.register(cmd);
    }

    /// Public plugin seam: access the live command registry (e.g. to render
    /// help text or list command names for TUI completion).
    /// Not thread-safe: register commands before the agent actor starts
    /// (or at module load via `addStartupSlashCommand`); concurrent
    /// `register` from another thread while the TUI dispatches is a data
    /// race.
    public ref SlashCommandRegistry slashCommands() {
        return slashCommands_;
    }

    /// Final-state write of the exiting shell: the non-active session metadata
    /// host shuts down and the selected global state is persisted. The main
    /// agent owns the active session and its own resources; nothing here
    /// touches them.
    package void finishDispose() {
        if (actorSessions_ !is null)
            actorSessions_.shutdown();
        const error = llmConf.trySaveState();
        if (error.length)
            throw new Exception("final global-state save failed: " ~ error);
    }

    package string printHelp() {
        return slashCommands_.helpText();
    }

    public void sendChatMessage(Args...)(string msg, Args args) {
        static if (args.length > 0) {
            msg = format(msg, args);
        }
        emitNoticeTyped(msg);
    }

    private void sendRuntimeStatus(bool readyState) {
        if (!hasAcknowledgedStats_)
            return;
        const stats = acknowledgedStats_;
        uiMsg.runtimeStatus(UiRuntimeStatus(phase: readyState ? TuiPhase.idle : TuiPhase.thinking,
                contextUsed: stats.contextUsed, contextMax: stats.contextMax, compactAt: stats.compactAt,
                tokensPerSecond: stats.tokensPerSecond, model: stats.model));
    }

    /// View-only: the tool the running turn just dispatched. A batch gains its call and its answer together, so a started call has no chat message to ride on - the now bar's tooling step is where it surfaces, and it costs the transcript nothing.
    /// The phase is `tooling`, not `thinking`: a tool name next to a "thinking" chip would misdescribe the step.
    package void showToolStarted(string name) {
        if (!hasAcknowledgedStats_ || name.length == 0)
            return;
        const stats = acknowledgedStats_;
        uiMsg.runtimeStatus(UiRuntimeStatus(phase: TuiPhase.tooling, detail: name, contextUsed: stats.contextUsed,
                contextMax: stats.contextMax,
                compactAt: stats.compactAt, tokensPerSecond: stats.tokensPerSecond,
                model: stats.model));
    }

    package void acknowledgeAgentStats(AgentStats stats) {
        acknowledgedStats_ = stats;
        hasAcknowledgedStats_ = true;
    }

    package void acknowledgeModelSelection(ModelSelectionSnapshot selection) {
        acknowledgedModelIndex_ = selection.activeCodeModelIndex;
    }

    package void acknowledgeSkillManifest(SkillManifestSnapshot snapshot) {
        acknowledgedSkillManifest_ = snapshot;
        hasSkillManifest_ = true;
    }

    /// The manifest published by the main agent, or null before the first
    /// acknowledgement. Never reads a SkillManager: the agent owns it.
    package immutable(SkillManifestEntry)[] currentSkillManifest() {
        return hasSkillManifest_ ? acknowledgedSkillManifest_.entries : null;
    }

    package void delegate() actorCommandsInstalled;

    package void installActorCommandClient(ActorCommandClient client)
    in (client !is null) {
        actorCommands_ = client;
        client.callbacks.notice = (string notice) => sendChatMessage("%s", notice);
        client.callbacks.stats = (AgentStats stats) => acknowledgeAgentStats(stats);
        client.callbacks.modelSelection = (
                ModelSelectionSnapshot selection) => acknowledgeModelSelection(selection);
        client.callbacks.skillManifest = (
                SkillManifestSnapshot snapshot) => acknowledgeSkillManifest(snapshot);
        client.callbacks.modelChanged = (ModelChanged changed) {
            acknowledgeAgentStats(changed.stats);
            acknowledgeModelSelection(changed.selection);
        };
        client.callbacks.terminal = (TurnTerminal terminal) {
            if (actorSessions_ !is null)
                actorSessions_.turnTerminal(terminal);
        };
        if (actorCommandsInstalled !is null)
            actorCommandsInstalled();
    }

    package void delegate(ActorSessionAckTimeout, Duration) sessionAckScheduler;

    package void setSessionAckScheduler(void delegate(ActorSessionAckTimeout, Duration) scheduler) {
        sessionAckScheduler = scheduler;
        if (actorSessions_ !is null)
            actorSessions_.callbacks.scheduleAck = scheduler;
    }

    package void installActorSessionHost(ActorSessionHost host)
    in (host !is null) {
        actorSessions_ = host;
        host.callbacks.notice = (string message) => sendChatMessage("%s", message);
        host.callbacks.persistSelected = (string id) {
            const previous = llmConf.activeChatSessionId;
            llmConf.activeChatSessionId = id;
            auto error = llmConf.trySaveState();
            if (error.length != 0)
                llmConf.activeChatSessionId = previous;
            return error;
        };
        host.callbacks.metadata = (SessionMetaSnapshot snapshot) {
            activeSession.id = SessionId(snapshot.descriptor.sessionId);
            activeSession.title = snapshot.title;
            activeSession.createdAt = snapshot.createdAt;
            activeSession.updatedAt = snapshot.updatedAt;
            activeSession.messageCount = snapshot.messageCount;
            activeSession.userMessageCount = snapshot.userMessageCount;
            activeSession.preview = snapshot.preview;
            activeSession.extra = ownedSessionSnapshot(snapshot).extra;
        };
        host.callbacks.refreshSidebar = () => sendSessionList();
        host.callbacks.executionActive = () => pipelineInvocationActive_
            || (actorCommands_ !is null && actorCommands_.hasOutstandingRun);
        host.callbacks.displayActive = () => actorPipelineDisplayActive_
            || pipelineInvocationActive_;
        host.callbacks.scheduleAck = sessionAckScheduler;
        host.callbacks.persistPin = (SessionId id, bool pinned) {
            auto previous = llmConf.pinnedChatSessions;
            auto updated = previous.filter!(entry => entry != id.get).array;
            if (pinned)
                updated ~= id.get;
            llmConf.pinnedChatSessions = updated;
            auto error = llmConf.trySaveState();
            if (error.length != 0)
                llmConf.pinnedChatSessions = previous;
            return error;
        };
        host.callbacks.deleteResult = (ActiveDeleteResult result) {
            if (!result.oldDeleted)
                return;
            if (llmConf.pinnedChatSessions.canFind(result.oldActiveId)) {
                llmConf.pinnedChatSessions = llmConf.pinnedChatSessions.filter!(
                        pinned => pinned != result.oldActiveId).array;
                savePinsEagerly();
            }
            sendSessionList();
        };
        host.callbacks.metadataResult = (ActiveMetadataResult result) {
            if (result.result.kind == CommandResultKind.succeeded) {
                if (!result.pinChange)
                    sendChatMessage("Session renamed to '%s'.", result.session.title);
            } else {
                sendChatMessage("error: Active metadata update failed: %s", result.result.error);
            }
            sendSessionList();
        };
    }

    package ActorCommandClient actorCommandsOrNotify() {
        if (actorCommands_ is null) {
            sendChatMessage("error: agent command transport is unavailable");
            return null;
        }
        return actorCommands_;
    }

    /** Switch to a different session: submit the correlated selection.
     *
     * The agent commits the outgoing session, stages and activates the target,
     * and publishes the resulting snapshot; the shell only routes the request.
     */
    package void switchToSession(SessionId id) {
        if (actorSessions_ is null || !actorSessions_.select(id))
            sendChatMessage(
                    "error: Agent session transport is unavailable or rejected the selection.");
    }

    /** Format a unix timestamp as a human-readable relative or absolute date. */
    private string formatSessionDate(long unixSec) @trusted {
        if (unixSec == 0)
            return "never";
        // Use proper Unix epoch (1970-01-01), not DateTime.init (year 0)
        auto dt = (UnixEpoch + unixSec.dur!"seconds").toLocalTime();
        auto now = Clock.currTime();

        if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
            return format("%02d:%02d", dt.hour, dt.minute);
        }
        if (dt.year == now.year) {
            return format("%s %02d", MonthAbbr[cast(size_t)(dt.month - 1)], dt.day);
        }
        return format("%04d-%02d-%02d", dt.year, dt.month, dt.day);
    }

    /** Extract the short id (hex suffix) from a full session id. */
    package static string shortSessionId(SessionId id) @safe pure nothrow {
        // id format: YYYYMMDD-HHMMSS-NNNN
        auto idStr = id.get;
        ptrdiff_t pos = -1;
        foreach (i, c; idStr) {
            if (c == '-')
                pos = cast(ptrdiff_t) i;
        }
        if (pos >= 0 && pos < idStr.length) {
            return idStr[pos + 1 .. $];
        }
        return idStr;
    }

    /** List all sessions with index, active marker, id, title, preview, count, date. */
    package void doListSessions() {
        auto sessions = sessionStore.list();

        if (sessions.length == 0) {
            this.sendChatMessage("No sessions found.");
            return;
        }

        auto lines = appender!(string[])();
        lines.put("Sessions (most recent first):");

        foreach (i, s; sessions) {
            // Fixed-width marker keeps the short-id column aligned
            auto marker = (s.id == activeSession.id) ? " [*]" : "    ";
            auto shortId = shortSessionId(s.id);
            auto preview = s.preview.length > 0 ? s.preview : "(empty)";
            auto dateStr = formatSessionDate(s.updatedAt);

            lines.put(format("  %d.%s %-4s  %-25s — %-25s — %s msgs (updated %s)",
                    i + 1, marker, shortId, s.title, preview, s.messageCount, dateStr));
        }

        this.sendChatMessage(lines[].join("\n"));
    }

    /** Create a new session and switch to it.
     *
     * The agent saves the outgoing session, creates the target and publishes
     * the snapshot. The new session is its own confirmation: it becomes the
     * active rail row and the thread is empty. No chat message is posted - a
     * synthetic assistant turn here renders as an "agent - 1 step" work group
     * and buries the real transcript.
     */
    package void doCreateSession() {
        if (actorSessions_ is null)
            sendChatMessage("error: Agent session transport is unavailable.");
        else
            actorSessions_.create();
    }

    /** Rename the active session.
     *
     * Strips whitespace; rejects empty title (keeps previous).
     */
    package void doRenameSession(string title) {
        auto stripped = title.strip;
        if (stripped.empty) {
            // runAgent already rejects empty args; this guards direct callers.
            this.sendChatMessage("error: Rename rejected — empty title, keeping previous title '%s'.",
                    activeSession.title);
            return;
        }

        if (actorSessions_ is null)
            sendChatMessage("error: Agent session transport is unavailable.");
        else
            actorSessions_.renameActive(stripped);
    }

    /** Delete a session by id.
     *
     * The active session is agent-owned: the request stages a distinct
     * successor before the checked deletion, and the shell only relays it. A
     * non-active session is shell metadata and is removed from the store here.
     * A pending assignment target is rejected because its staged successor
     * activation has to run first.
     */
    package void doDeleteSession(SessionId id) {
        if (actorSessions_ !is null && actorSessions_.resumeActiveDeletion(id))
            return;
        if (id == activeSession.id) {
            if (actorSessions_ is null)
                sendChatMessage("error: Agent session transport is unavailable.");
            else
                actorSessions_.deleteActive(id);
            return;
        }
        if (actorSessions_ !is null && actorSessions_.assignmentTargets(id.get)) {
            sendChatMessage("error: Pending session deletion requires staged successor activation.");
            return;
        }
        sessionStore.remove(id);
        this.sendChatMessage("Session deleted: %s", shortSessionId(id));
        // No activation runs on this path, so the removed session must leave
        // the sidebar here.
        sendSessionList();
    }

    /** Map a session list to the sidebar snapshot items (pure).
     *
     * `isActive` marks the session whose id equals `activeId`; all other
     * fields pass through unchanged, preserving the caller's sort order
     * (the store already sorts by updatedAt descending).
     *
     * `updatedAtMs` is `SessionMeta.updatedAt` (unix seconds) converted to
     * milliseconds - the one conversion, no formatting (D-SESSION-TS). A
     * timestamp of 0 stays 0, which the rail reads as "unknown" and answers
     * with a flat list rather than a fabricated date.
     *
     * `activeRunning` sets the `running` flag (bit 0) for the *active* row only.
     * That is the documented hole in the snapshot: the store has no per-session
     * run state, and the run the actor knows about is always the active
     * session's, so any other row is left at 0 instead of guessing.
     *
     * `pinnedIds` sets the `pinned` flag (bit 1) on every row whose id is in
     * the persisted pin set (`LlmConfig.pinnedChatSessions`): pinned is agent
     * state, not `ui.conf` preference, so it crosses the ABI with the snapshot.
     */
    package static UiSessionItem[] mapSessionItems(const SessionMeta[] sessions,
            SessionId activeId, bool activeRunning = false, string[] pinnedIds = null) @safe pure nothrow {
        auto items = new UiSessionItem[sessions.length];
        foreach (i, ref const s; sessions) {
            const isActive = s.id.get == activeId.get;
            const pinned = pinnedIds.canFind(s.id.get);
            items[i] = UiSessionItem(s.id, s.title, s.preview, s.messageCount,
                    isActive, s.updatedAt * 1000, (isActive && activeRunning
                        ? 1 : 0) | (pinned ? 2 : 0));
        }
        return items;
    }

    /** Send the current session snapshot to the UI thread.
     *
     * Maps `sessionStore.list()` (already sorted by updatedAt descending,
     * i.e. by the latest message in each session) merged with the actor's
     * pending rows to UiSessionItem[] with the active marker. The sidebar
     * shows this order verbatim - clicking a row never reorders the list;
     * only a new message in a session moves that session to the top. Guarded
     * by `uiMsg.isActive()` so a one-shot invocation never sends.
     *
     * The `running` flag is read from `runInFlight`, not from a parameter: the
     * shell owns that state for exactly as long as its display bracket is
     * open, and a parameter would let a call site report "no run" in the
     * middle of one (a rename served from a slash command during a run would
     * silently stop the rail's spinner). The store has no per-session run
     * state, so every row except the active one keeps flag 0.
     */
    package void sendSessionList() {
        if (!uiMsg.isActive())
            return;
        auto sessions = actorSessions_ is null ? sessionStore.list() : actorSessions_.mergeSidebar(
                sessionStore.list());
        uiMsg.sessionList(mapSessionItems(sessions, activeSession.id,
                runInFlight, llmConf.pinnedChatSessions));
    }

    /** Relay one drop-chip report to the UI thread.
     *
     * The DropWorker sends these from its own actor thread; the relay goes
     * through the same UiMessenger channel as every other shell -> UI
     * message. Guarded by `uiMsg.isActive()` so a one-shot invocation never
     * sends (no worker exists there either way).
     */
    package void onDropReport(DropReport r) {
        if (!uiMsg.isActive())
            return;
        uiMsg.dropChipReport(UiDropReport(r.chipId, r.state, r.finalPath, r.display));
    }

    /** Sidebar select handler (TUIListener.sessionSelect): clear pending
     * delete, validate the untrusted UI id, then switch. Store failures
     * degrade to a chat message - the actor keeps processing.
     */
    package void doSidebarSelect(SessionId id) {
        pendingDeleteId = SessionId.init;
        try {
            if (!isValidId(id)) {
                this.sendChatMessage("error: Invalid session id '%s'. Switch rejected.", id);
                return;
            }
            switchToSession(id); // sends the refreshed list
        } catch (Exception e) {
            this.sendChatMessage("error: Failed to switch session: %s.", e.msg);
        }
    }

    /** Sidebar new handler (TUIListener.sessionNew): clear pending delete,
     * then create + switch. Store failures degrade to a chat message.
     */
    package void doSidebarNew() {
        pendingDeleteId = SessionId.init;
        try {
            doCreateSession(); // sends the refreshed list
        } catch (Exception e) {
            this.sendChatMessage("error: Failed to create session: %s.", e.msg);
        }
    }

    /** Sidebar rename handler (TUIListener.sessionRename): clear pending delete,
     * validate the id, reject empty titles only (no length cap, mirrors
     * /rename), rename the CARRIED id, refresh the active meta on
     * success, and always send the refreshed list - the rename goes
     * straight to the store, so this handler owns the send on both paths.
     */
    package void doSidebarRename(SessionId id, string title) {
        pendingDeleteId = SessionId.init;
        try {
            if (!isValidId(id)) {
                this.sendChatMessage("error: Invalid session id '%s'. Rename rejected.", id);
                return;
            }
            // Exact mirror of doRenameSession: reject empty/stripped
            // titles only; no length cap anywhere (SessionStore.rename
            // accepts any non-empty title).
            auto stripped = title.strip;
            if (stripped.length == 0) {
                this.sendChatMessage("error: Rename rejected — empty title.");
                return;
            }
            if (id == activeSession.id) {
                if (actorSessions_ is null)
                    sendChatMessage("error: Agent session transport is unavailable.");
                else
                    actorSessions_.renameActive(stripped);
                return;
            }
            auto result = sessionStore.rename(id, stripped);
            if (hasValue(result)) {
                auto newMeta = orElse(result, SessionMeta());
                this.sendChatMessage("Session renamed to '%s'.", newMeta.title);
            } else {
                // Unknown/corrupt id
                this.sendChatMessage("error: Failed to rename session '%s'.", shortSessionId(id));
            }
            // The rename goes straight to the store (no sending callee),
            // so this handler sends the refreshed list on both paths.
            sendSessionList();
        } catch (Exception e) {
            this.sendChatMessage("error: Failed to rename session: %s.", e.msg);
        }
    }

    /** Sidebar delete handler (TUIListener.sessionDelete).
     * Clear pending delete, validate the id, then delete. The UI panel queues
     * the delete single-press (no confirmation); this handler validates the id
     * and delegates to doDeleteSession (active fallback incl.).
     */
    package void doSidebarDelete(SessionId id) {
        pendingDeleteId = SessionId.init;
        try {
            if (!isValidId(id)) {
                this.sendChatMessage("error: Invalid session id '%s'. Delete rejected.", id);
                return;
            }
            doDeleteSession(id); // sends the refreshed list
            if (id != activeSession.id && llmConf.pinnedChatSessions.canFind(id.get)) {
                llmConf.pinnedChatSessions = llmConf.pinnedChatSessions.filter!(
                        pinned => pinned != id.get).array;
                savePinsEagerly();
            }
        } catch (Exception e) {
            this.sendChatMessage("error: Failed to delete session: %s.", e.msg);
        }
    }

    package void doSidebarPinToggle(SessionId id) {
        pendingDeleteId = SessionId.init;
        try {
            if (!isValidId(id))
                return;
            if (id == activeSession.id) {
                if (actorSessions_ !is null)
                    actorSessions_.setActivePin(!llmConf.pinnedChatSessions.canFind(id.get));
                return;
            }
            if (!sessionStore.has(id))
                return;
            if (llmConf.pinnedChatSessions.canFind(id.get)) {
                llmConf.pinnedChatSessions = llmConf.pinnedChatSessions.filter!(
                        pinned => pinned != id.get).array;
            } else {
                llmConf.pinnedChatSessions ~= id.get;
            }
            savePinsEagerly();
            sendSessionList();
        } catch (Exception e) {
            logger.warningf("pin toggle refresh failed: %s", e.msg);
        }
    }

    package void doSidebarClone(SessionId id) {
        pendingDeleteId = SessionId.init;
        try {
            if (!isValidId(id)) {
                this.sendChatMessage("error: Invalid session id '%s'. Clone rejected.", id);
                return;
            }
            if (actorSessions_ is null)
                sendChatMessage("error: Agent session transport is unavailable.");
            else if (actorSessions_.clone(id))
                sendChatMessage("Session clone queued for '%s'.", shortSessionId(id));
        } catch (Exception e) {
            this.sendChatMessage("error: Failed to clone session: %s.", e.msg);
        }
    }

    package void savePinsEagerly() @safe {
        if (auto err = llmConf.trySaveState())
            logger.warningf("pin persistence: state.json save failed: %s", err);
    }

    package void completePipelineInvocation() {
        if (pipelineInvocationCloseBarrier_ !is null) {
            pipelineInvocationCloseBarrier_();
            return;
        }
        releasePipelineInvocationInput();
    }

    package void releasePipelineInvocationInput() {
        pipelineInvocationActive_ = false;
        actorPipelineDisplayActive_ = false;
    }

    /// One submitted line. The shell's read loop outlives every input, so the
    /// dispatch below cannot throw: an Exception becomes a notice to the user
    /// and the loop keeps running.
    package AgentStatus runAgent(string query) nothrow {
        try
            return dispatchInput(query);
        catch (Exception e) {
            reportInputFailure(e.msg);
            return AgentStatus.active;
        }
    }

    /// A notice is best effort: if even the notice cannot be delivered, the
    /// failure goes to the log and the read loop still survives.
    private void reportInputFailure(string message) nothrow {
        try
            sendChatMessage("error: input dispatch failed: %s", message);
        catch (Exception e)
            logger.errorf("input dispatch failed: %s (notice failed: %s)",
                    message, e.msg).collectException;
    }

    /// Route one submitted line: a slash command, or a turn for the agent.
    private AgentStatus dispatchInput(string query) {
        if (pipelineInvocationActive_ && query != "/quit" && query != "/q" && query != "/exit") {
            sendChatMessage(
                    "error: input submitted during a pipeline invocation was not run; resubmit it after close");
            return AgentStatus.active;
        }

        // Any input other than /delete clears the pending delete confirmation.
        // It applies to bare queries and unknown commands too, so it lives here,
        // not in the registry.
        if (!query.startsWith("/delete"))
            pendingDeleteId = SessionId.init;

        if (slashCommands_.isSlashCommand(query)) {
            // /delete-prefixed non-commands like `/deletefoo` skip the top
            // rule, and the registry's unknown path does not clear pending
            // state. Clear before dispatch - a stale confirmation would
            // otherwise make the next `/delete <n>` confirm-delete without
            // re-prompting.
            if (query.startsWith("/delete") && !slashCommands_.isRegistered(query))
                pendingDeleteId = SessionId.init;
            return slashCommands_.execute(this, query);
        }

        if (!query.empty) {
            if (auto commands = actorCommandsOrNotify())
                commands.startTurn(query);
        }
        return AgentStatus.active;
    }

    /// A shell notice as a Notice block. Notices are ordinary lane traffic:
    /// best effort, one bounded message each.
    package void emitNoticeTyped(string notice) {
        noticeSeq_++;
        uiMsg.blockUpsert(makeBlockData(0, "notice#" ~ text(noticeSeq_), queryBatchId(0),
                TuiBlockKind_Notice, TuiBlockStatus_None, 0, null, null, notice, 0));
    }

    /// Select the startup session and hand its descriptor to the bootstrap.
    /// The agent owns loading the history; the shell records only the identity,
    /// path and metadata the actor needs to open the session.
    private void setupSession() {
        sessionStore = new SessionStore(llmConf.chatDir);
        SessionMeta selected;
        auto configuredId = SessionId(llmConf.activeChatSessionId);
        auto sessions = sessionStore.list();
        if (isValidId(configuredId)) {
            selected.id = configuredId;
            auto found = sessions.filter!(s => s.id == configuredId).array;
            if (found.length != 0)
                selected = found[0];
        }
        if (selected.id.length == 0 && sessions.length != 0)
            selected = sessions[0];
        if (selected.id.length == 0)
            selected = sessionStore.create();
        activeSession = selected;
        actorInitialSession_.sessionId = selected.id.get;
        actorInitialSession_.absolutePath = sessionStore.filePathFor(selected.id).toString;
        actorInitialSession_.writeBlocked = false;
    }

    /// `/model`, `/skills` and `/refresh-agent-md` submit the correlated
    /// RefreshPrompt. The agent owns the prompt and enforces the waiting-only
    /// boundary.
    package void rebuildSystemPrompt() {
        if (auto commands = actorCommandsOrNotify())
            commands.refreshPrompt();
    }

    package void changeModel(string arg) {
        if (auto commands = actorCommandsOrNotify())
            commands.changeModel(arg);
    }

    /// `/continue`: submit the correlated ResumeTurn for the interrupted run.
    package void resumeActorTurn() {
        if (auto commands = actorCommandsOrNotify())
            commands.resumeTurn();
    }

    /// `/compact`: submit the correlated ForceCompact for the active session.
    package void forceCompactActor() {
        if (auto commands = actorCommandsOrNotify())
            commands.forceCompact();
    }

    package void stopActorTurn() {
        if (auto commands = actorCommandsOrNotify())
            commands.stopTurn();
    }

    package void clearActorChat() {
        if (auto commands = actorCommandsOrNotify())
            commands.clearChat();
    }
}

/// Parse the `LLMFUN_TUI_BACKEND` value; invalid values warn and yield Auto.
TuiBackendMode parseTuiBackendMode(string value) {
    import std.string : toLower;

    switch (value.toLower) {
    case "auto":
        return TuiBackendMode_Auto;
    case "gui":
        return TuiBackendMode_Gui;
    case "tui":
        return TuiBackendMode_Tui;
    case "":
        break;
    default:
        logger.warningf("LLMFUN_TUI_BACKEND: unknown value '%s' (expected auto|gui|tui); using auto",
                value);
        break;
    }
    return TuiBackendMode_Auto;
}

/// Resolve the requested backend mode: CLI flag > env > Auto. `envValue`
/// is injectable for tests (null = read the process environment).
TuiBackendMode resolveTuiBackendMode(ref const UserConfig.AgentChatConfig conf,
        string envValue = null) {
    if (conf.gui)
        return TuiBackendMode_Gui;
    if (conf.tui)
        return TuiBackendMode_Tui;
    auto v = envValue;
    if (v is null) {
        import std.process : environment;

        v = environment.get("LLMFUN_TUI_BACKEND", null);
    }
    return parseTuiBackendMode(v);
}

private final class ActorExitStopPort : DependentStopPort {
    private WeakAddress destination_;

    void attach(WeakAddress destination)
    in (!destination.empty) {
        destination_ = destination;
    }

    void requestStop(string shutdownId) {
        if (destination_.empty)
            throw new Exception("dependent actor address was not installed");
        sendExit(destination_, ExitReason.userShutdown);
    }
}

/// AgentStopped acknowledges the main actor's owner-local RAG close.
private final class MainAgentStopPort : DependentStopPort {
    void requestStop(string shutdownId) {
        stopAgent();
    }
}

struct AgentDone {
    int code;
    ShutdownResult shutdown;
}

/// Schedules the view-acknowledgment timeouts of the shell's one attachment.
private final class InitialViewAckScheduler : ViewAckScheduler {
    import my.actor : dynDelayedSend;

    WeakAddress destination;
    HostView view;

    void schedule(string operationId, string snapshotId, Duration delay) {
        if (view is null || destination.empty)
            return;
        auto timeout = view.timeoutFor(operationId, snapshotId);
        if (timeout.operationId.length == 0)
            return;
        dynDelayedSend(destination, Clock.currTime + delay, "viewAckTimeout", timeout);
    }

    void cancel(string operationId) {
        // Identity and attempt checks in HostView invalidate already queued timeouts.
    }
}

class AppAgentActor : DropOwner, ShutdownSupervisorHost {
    import my.actor;
    import llm.tui;

    package AgentApp app;
    package TypedAddress!DropWorker dropWorker_;

    private {
        ActorRef self_;
        CompositionServices composition_;
        // The host finalized the process backend itself because it never
        // composed a root that could own that finalization.
        bool rootBackendFinalized_;
        RagAccessFactory ragFactory_;
        ServiceLifetimeRegistry dependents_;
        ActorPipelineControlPort actorPipelineControl_;
        UserConfig uconf;
        System* sys;
        WeakAddress supervisor;
        HostView initialView_;
        bool initialInputBlocked_;
        HostView delegate(WeakAddress agent) initialViewPrepare_;
        TypedAddress!TextUserInterfaceActor tui_;
        TypedAddress!DropRagActor dropRag_;
        WeakAddress mainAgentSource_;
        WeakAddress deferredMainAgentDown_;
        string mainAgentUnavailableError_;
        OperationalMetrics operationalMetrics_;
        version (unittest) bool skipStartSetupForTest;

        // Client actors for the enabled mcpServers entries, spawned right
        // after the config load and stopped at shutdown without a wait.
        WeakAddress[] mcpClients_;

        // The typed exit state. exiting_ latches forever, so an actor exits once.
        bool exiting_;
        ExitReason exitReason_;
        ShutdownSupervisor shutdownSupervisor_;
    }

    // runs on the MAIN thread inside sys.spawn (ctor-on-calling-thread).
    // supervisor is a WeakAddress: agent sends are safe even if the
    // supervisor thread already finished (drop, no crash).
    this(UserConfig uconf, UserConfig.AgentChatConfig conf, System* sys, WeakAddress supervisor) {
        this.uconf = uconf;
        this.sys = sys;
        this.supervisor = supervisor;
        this.app = AgentApp(conf); // slash registration happens here
    }

    package ActorPipelineControlPort prepareActorPipelineRuntime() {
        if (tui_.empty || ragFactory_ is null || dependents_ is null)
            throw new Exception("pipeline runtime requires the composed RAG owner and live TUI");
        if (app.pipelineInvocationActive_)
            throw new Exception("cannot replace pipeline transport during an active invocation");
        actorPipelineControl_ = new ActorPipelineControlPort(tui_.weakRef, () => stopAgent());
        app.pipelineInvocations_ = new StandardPipelineInvocationFactory(actorPipelineControl_,
                ragFactory_, dependents_);
        return actorPipelineControl_;
    }

    void onSpawn(ActorRef self) {
        self_ = self;
        app.pipelineInvocationCloseBarrier_ = () {
            dynSend(self_.address, "releasePipelineInvocationInputBarrier");
        };
        app.actorCommandsInstalled = &watchMainAgentTransport;
        watchMainAgentTransport();
    }

    /// Probe fixtures drive handlers without a spawn, so the process collector
    /// is created on first use rather than only in onSpawn.
    private OperationalMetrics operationalMetricsOrCreate() {
        if (operationalMetrics_ is null)
            operationalMetrics_ = new OperationalMetrics;
        return operationalMetrics_;
    }

    /// Process report for tests and fixtures. Creates the collector on first
    /// use. Read it on the owning strand (the shell actor or a fixture driving
    /// it). Across strands use a channel request, as the shell test does.
    public OperationalSnapshot operationalSnapshot() {
        return operationalMetricsOrCreate().snapshot();
    }

    /// Real mailbox gauges at a shell boundary; a closed, released or
    /// unreadable address keeps its last real reading instead of inventing an
    /// empty one.
    private void sampleMailboxes() {
        if (mainAgentSource_.empty && tui_.empty)
            return;
        operationalMetricsOrCreate().sample(mainAgentSource_, tui_.empty
                ? WeakAddress.init : tui_.weakRef);
    }

    /// Adopts the agent's own counters so both reports describe the same run.
    void agentTelemetry(AgentTelemetrySnapshot snapshot) {
        operationalMetricsOrCreate().recordAgentSnapshot(snapshot);
        sampleMailboxes();
    }

    private void watchMainAgentTransport() {
        if (app.actorCommands_ is null || self_.address.empty)
            return;
        auto source = app.actorCommands_.requestAddress();
        if (source.empty || source == mainAgentSource_)
            return;
        mainAgentSource_ = source;
        operationalMetricsOrCreate().recordRuntimeMode(AgentRuntimeMode.actor);
        sampleMailboxes();
        monitor(self_.address, source);
        if (shutdownSupervisor_ !is null)
            shutdownSupervisor_.watchAgent(source);
    }

    private void prepareShutdownSupervisor() {
        if (shutdownSupervisor_ !is null)
            return;
        shutdownSupervisor_ = new ShutdownSupervisor(composition_, this);
        if (!mainAgentSource_.empty)
            shutdownSupervisor_.watchAgent(mainAgentSource_);
        if (dependents_ !is null) {
            dependents_.observeTerminal((DependentRecord outcome) {
                dynSend(self_.address, "dependentRegistryStopped", outcome);
            });
        }
    }

    version (unittest) {
        package ShutdownSupervisor prepareTestShutdownSupervisor(CompositionServices services) {
            composition_ = services;
            dependents_ = services.dependents;
            prepareShutdownSupervisor();
            return shutdownSupervisor_;
        }

        /// Probe handler: starts a shutdown on this shell's strand so a real
        /// actor-to-actor `agentStopped` can be adopted and observed.
        public string beginTestShutdown(CompositionServices services, string reason) {
            prepareTestShutdownSupervisor(services);
            return shutdownSupervisor_.begin(reason, 0);
        }

        /// Probe handler: reports whether the execution owner's stopped
        /// acknowledgment was adopted by the shutdown supervisor.
        public bool testAgentStoppedAdopted() {
            return shutdownSupervisor_ !is null && shutdownSupervisor_.snapshot.agentStopped;
        }

        /// Probe handler: installs a transport for `source` on this shell's
        /// strand and reports whether that source was adopted.
        public bool probeInstallTransport(WeakAddress source) {
            app.actorCommands_ = new ActorCommandClient(new ActorAgentRequestPort(source),
                    self_.address);
            watchMainAgentTransport();
            return mainAgentSource_ == source;
        }

        /// Probe handler: skips full setup so a test can drive the real
        /// `start()` notification path without a composed runtime.
        public void setSkipStartSetupForTest() {
            skipStartSetupForTest = true;
        }
    }

    void drop(long chipId, AbsolutePath path) {
        void reject(string reason) {
            app.sendChatMessage("error: %s", reason);
            onDropReport(DropReport(chipId, TuiChipStatus_Failed, Path.init, reason));
        }

        if (exiting_) {
            reject("drop rejected: host is exiting");
            return;
        }
        if (app.actorCommands_ is null) {
            reject("drop rejected: agent command transport is unavailable");
            return;
        }
        if (app.actorCommands_.hasOutstandingRun) {
            reject("drop rejected: agent turn is active");
            return;
        }
        if (app.pipelineInvocationActive_) {
            reject("drop rejected: pipeline invocation is active");
            return;
        }
        if (dropWorker_.empty) {
            reject("drop rejected: drop worker is unavailable");
            return;
        }
        try {
            Channel!DropWorker(dropWorker_, null).drop(chipId, path);
        } catch (Exception e) {
            reject(text("drop rejected: worker hand-off failed: ", e.msg));
        }
    }
    // DropWorker -> owner edge: the chip's outcome is relayed to the UI
    // thread through the messenger (the worker never touches the sink).
    void onDropReport(DropReport r) {
        app.onDropReport(r);
        if (!dropRag_.empty) {
            try {
                Channel!DropRagActor(dropRag_, self_).onDropReport(r);
            } catch (Exception e) {
                logger.errorf("DropRagSync relay failed: %s", e.msg).collectException;
            }
        }
    }

    void start() {
        // The actor runtime is the application's only runtime, so the shell
        // announces the actor composition before any setup or exit decision.
        operationalMetricsOrCreate().recordRuntimeMode(AgentRuntimeMode.actor);
        version (unittest) {
            if (skipStartSetupForTest)
                return;
        }
        app.setSessionAckScheduler((ActorSessionAckTimeout timeout, Duration delay) {
            dynDelayedSend(self_.address, Clock.currTime + delay, "sessionAckTimeout", timeout);
        });
        try {
            startSetup();
        } catch (Exception e) {
            logger.error("AppAgentActor start failed: ", e.msg);
            startExit(1, ExitReason.unhandledException);
        }
    }

    private BackendAdapters compositionBackends() {
        import llm.subsystem : deinitLlmfunLocalModel;

        return BackendAdapters(null, () { deinitLlmfunLocalModel(); }, true);
    }

    private void startSetup() {
        makeDefaultFileStructure();
        if (app.conf_.setupDirs)
            makeLocalSetupFileStructure(LlmConfig.init);
        app.llmConf = readConfig(uconf.config, false, uconf.noCwdConfig,
                uconf.trustedConfig, app.conf_.workArea).userToLlmConfig(app.conf_);
        // One client actor per enabled server; spawn does not wait for any
        // handshake, so an unresponsive server never delays startup.
        mcpClients_ = spawnMcpClients(*sys, app.llmConf);
        // The preflight sees the merged config, so `-w` is already folded in.
        auto startRefusal = checkStartLocation(app.llmConf);
        if (startRefusal.hasValue)
            throw new Exception(startRefusal.orElse(""));
        if (app.conf_.setupDirs)
            inheritCentralUiProfile(app.llmConf);

        if (app.llmConf.telemetry.syslog.enabled)
            sendSyslog(sys, app.llmConf.telemetry.syslog);

        composition_ = new CompositionServices(app.llmConf, (conf,
                secondary) => openRagOwner(conf, secondary), compositionBackends());
        composition_.preparePersistentSchema();
        ragFactory_ = composition_.ragFactory();
        dependents_ = composition_.dependents();
        prepareShutdownSupervisor();
        dependents_.register(mainAgentDependentId, new MainAgentStopPort);

        // The shell is body-free: the AgentActor constructs the Agent, chat,
        // tools, monitor, prompt, skills and its owner-local RAG on its own
        // execution path. Nothing in this actor's body owns such a handle.
        app.noCwdConfig_ = uconf.noCwdConfig;
        auto dialogueRagCfg = RagConfig(windowOverlapPercent: 10, nBatch: 1,
                maxChunksPerTopic: 512);
        // owner = this actor: the worker's one-shot DiDegraded lands
        // directly on the agent's diDegraded handler (no supervisor
        // forward). The actor ctor spawns the worker on sys and leaves
        // the live handle in `worker`, so the RiJob dispatch below is
        // wired from here on.
        auto reasoningPrompt = loadReasoningPrompt(app.llmConf);
        auto dialogueStop = new ActorExitStopPort;
        dependents_.register(dialogueReasoningWorkerDependentId, dialogueStop);
        auto dialogueOwner = ragFactory_.acquireExternal(dialogueReasoningWorkerDependentId);
        try {
            app.dialogueIndex = new DialogueIndex(app.llmConf.dialogueDir.AbsolutePath,
                    app.llmConf.embedConfig, dialogueRagCfg, sys, null, app.llmConf.summaryModel,
                    reasoningPrompt, null, self_.address, dialogueOwner);
        } catch (Exception e) {
            dependents_.recordRegistrationFailure(dialogueReasoningWorkerDependentId,
                    "dialogue worker startup failed: " ~ e.msg);
            throw e;
        }
        dialogueStop.attach(app.dialogueIndex.worker.weakRef);
        shutdownSupervisor_.watchDependent(dialogueReasoningWorkerDependentId,
                app.dialogueIndex.worker.weakRef);
        // Live handle to the shared dialogue worker (spawned by the
        // DialogueIndex above), and the reasoning index dispatches RiJobs to it.
        app.reasoningIndex = new ReasoningIndex(app.llmConf.dialogueDir.AbsolutePath,
                app.llmConf.summaryModel, app.dialogueIndex.worker.weakRef);
        app.setupSession();

        import llm.memory_tier : MemoryTierActor;

        {
            auto memoryStop = new ActorExitStopPort;
            dependents_.register(memoryTierDependentId, memoryStop);
            auto memoryOwner = ragFactory_.acquireExternal(memoryTierDependentId);
            try {
                auto address = sys.spawn!MemoryTierActor(app.llmConf, memoryOwner, self_.address);
                memoryStop.attach(address.weakRef);
                shutdownSupervisor_.watchDependent(memoryTierDependentId, address.weakRef);
            } catch (Exception e) {
                try
                    memoryOwner.close(() {}, "memory tier spawn failed: " ~ e.msg);
                catch (Exception closeError)
                    logger.errorf("memory tier startup accounting failed: %s", closeError.msg);
                throw e;
            }

            auto optimizeStop = new ActorExitStopPort;
            dependents_.register(autoOptimizeDependentId, optimizeStop);
            auto optimizeOwner = ragFactory_.acquireExternal(autoOptimizeDependentId);
            try {
                auto address = sys.spawn!AutoOptimizeActor(app.llmConf, app.llmConf.ragConfig.autoOptimizeThreshold,
                        app.llmConf.ragConfig.autoOptimizeCheckIntervalMin,
                        timeout, optimizeOwner, self_.address);
                optimizeStop.attach(address.weakRef);
                shutdownSupervisor_.watchDependent(autoOptimizeDependentId, address.weakRef);
            } catch (Exception e) {
                try
                    optimizeOwner.close(() {}, "auto-optimize spawn failed: " ~ e.msg);
                catch (Exception closeError)
                    logger.errorf("auto-optimize startup accounting failed: %s", closeError.msg);
                throw e;
            }
        }

        // One bus per session. The root registers with no endpoint and the agent attaches itself on its ready path.
        composeMessageBus(app, sys, dependents_, shutdownSupervisor_, self_.address);

        { // DropRagSync: background RAG indexing of the drop destination.
            if (app.llmConf.dragDrop.ragSync.enabled) {
                auto dropStop = new ActorExitStopPort;
                dependents_.register(dropRagSyncDependentId, dropStop);
                auto dropOwner = ragFactory_.acquireExternal(dropRagSyncDependentId);
                Embedder embed;
                string embedError;
                try {
                    embed = createEmbedder(app.llmConf.embedConfig);
                } catch (Exception e) {
                    embedError = e.msg;
                }
                if (embedError.length || embed is null) {
                    const reason = embedError.length ? embedError : "no embedder from the config";
                    try
                        dropOwner.close(() {}, "DropRagSync startup failed: " ~ reason);
                    catch (Exception e)
                        logger.errorf("DropRagSync startup accounting failed: %s", e.msg);
                    logger.warningf("DropRagSync disabled: %s", reason);
                } else {
                    try {
                        dropRag_ = sys.spawn!DropRagActor(buildPath(app.llmConf.workArea.toString,
                                app.llmConf.dragDrop.destination).AbsolutePath,
                                app.llmConf.dragDrop.destination.Path, embed,
                                app.llmConf.ragPrimary.path.AbsolutePath,
                                app.llmConf.dragDrop.ragSync.maxFileKb * 1024, app.llmConf.ragConfig,
                                cast(uint) app.llmConf.dragDrop.ragSync.batchFiles,
                                500.msecs, dropOwner, self_.address);
                        dropStop.attach(dropRag_.weakRef);
                        shutdownSupervisor_.watchDependent(dropRagSyncDependentId,
                                dropRag_.weakRef);
                    } catch (Exception e) {
                        try
                            dropOwner.close(() { embed.destroy(); embed = null; },
                                    "DropRagSync spawn failed: " ~ e.msg);
                        catch (Exception closeError)
                            logger.errorf("DropRagSync startup accounting failed: %s",
                                    closeError.msg);
                        throw e;
                    }
                }
            }
        }

        dropWorker_ = sys.spawn!DropWorker(makeDropWorkerConfig(app.llmConf.workArea.AbsolutePath,
                app.llmConf.dragDrop), TypedAddress!DropOwner(self_.address().lock()));

        // threads, like this supervisor, may block on a full mailbox.
        // Config.detached: the TUI actor must own one FIXED thread. Its GLFW
        // window/GL context are thread-affine. The backend mode (where to draw) is the only
        // choice left: the workbench is the one renderer (task 41).
        tui_ = sys.spawnBounded!(Config.detached, TextUserInterfaceActor)(1000,
                TypedAddress!TUIListener(self_.address().lock()), app.llmConf.uiInitFile, app.llmConf.tui.maxWidth,
                resolveTuiBackendMode(app.conf_), app.conf_.debugUi,
                app.llmConf.tui.idleParkMs, app.llmConf.tui.fonts, dropWorker_);
        app.uiMsg = new UiMessenger(new TuiChannelSink(tui_));
        monitor(self_.address(), tui_);
        app.sendSessionList();
        if (!startActorAgentRuntime())
            return;
        app.sendRuntimeStatus(true);
    }

    /// Starts the agent execution owner for this shell and installs the
    /// host-side transport. The shell keeps no Agent/model/monitor/prompt
    /// handle: identity, stats, skills, sessions and the view all arrive as
    /// acknowledgments from the AgentActor.
    private bool startActorAgentRuntime() {
        if (sys is null || self_.address.empty || ragFactory_ is null || app.sessionStore is null) {
            logger.error(
                    "actor shell startup requires a live system, RAG factory and session store");
            startExit(1, ExitReason.userShutdown);
            return false;
        }
        initialInputBlocked_ = true;
        try {
            auto bootstrap = initialAgentBootstrap();
            // The factory builds the agent's one bus client from the bus actor's address and the root token, on the agent's thread. With no bus both are empty and it hides the ten msgbus tools.
            AgentResourceFactory resources = new StandardAgentResourceFactory(ragFactory_, app.dialogueIndex,
                    app.reasoningIndex, app.msgbus_.busActorAddress, app.msgbus_.rootToken);
            auto sessions = new SessionPortAdapter(app.llmConf.chatDir);
            ActorPipelineControlPort pipelineControl;
            if (!tui_.empty)
                pipelineControl = prepareActorPipelineRuntime();
            auto address = sys.spawn!AgentActor(resources, sessions,
                    bootstrap, self_.address, pipelineControl).weakRef;
            installActorAgentTransport(address);
            startInitialAgentView(address);
            return true;
        } catch (Exception e) {
            logger.errorf("actor shell could not start the agent: %s", e.msg);
            startExit(1, ExitReason.unhandledException);
            return false;
        }
    }

    /// Installs the correlated command and session transport for the agent, and
    /// attaches the pipeline control to the same address. It is the only
    /// transport attach path in the shell.
    private void installActorAgentTransport(WeakAddress address) {
        // The agent attaches itself to the bus in `handleStart`. The shell only names the bus actor as its async callee, before the command client - the only way a turn reaches the agent - is installed.
        observeBusForAgent(app, address);
        auto commands = new ActorCommandClient(new ActorAgentRequestPort(address), self_.address);
        commands.callbacks.acceptsInput = () => acceptsActorInput();
        app.installActorCommandClient(commands);
        app.installActorSessionHost(new ActorSessionHost(new ActorAgentSessionRequestPort(address),
                app.sessionStore));
        if (actorPipelineControl_ !is null)
            actorPipelineControl_.attachAgent(address);
        app.actorCommands_.subscribeStats();
    }

    /// Selects this shell's receiver identity and attaches the TUI to the fresh
    /// agent; input stays closed until the complete snapshot is acknowledged.
    /// A probe may supply the view through `setInitialViewPreparation`.
    package void startInitialAgentView(WeakAddress agent) {
        HostView view;
        if (initialViewPrepare_ !is null) {
            view = initialViewPrepare_(agent);
        } else if (!tui_.empty && !self_.address.empty) {
            auto scheduler = new InitialViewAckScheduler;
            scheduler.destination = self_.address;
            view = new HostView(Channel!TUICommands(tui_.weakRef, self_), (AttachView command) {
                dynSend(agent, "attachView", command);
            }, (DetachView command) { dynSend(agent, "detachView", command); },
                    scheduler, (AttachmentUnavailable outcome) {
                dynSend(self_.address, "attachmentUnavailable", outcome);
            });
            scheduler.view = view;
        } else {
            // No selectable view exists: nothing can acknowledge a snapshot, so
            // the typed command boundary is the only gate left.
            initialInputBlocked_ = false;
            return;
        }
        if (view is null) {
            initialInputBlocked_ = false;
            return;
        }
        initialView_ = view;
        initialInputBlocked_ = true;
        app.uiMsg.busy();
        view.attachAtEpoch("main", agent, 1);
    }

    /// Probe seam for the initial attachment handshake.
    package void setInitialViewPreparation(HostView delegate(WeakAddress agent) prepare) {
        initialViewPrepare_ = prepare;
    }

    /// The typed-command admission predicate while the initial view is being
    /// established. The same predicate is installed on the command client.
    package bool acceptsActorInput() const {
        return !initialInputBlocked_ && !exiting_;
    }

    private bool initialViewAccepted() {
        return initialView_ !is null && initialView_.status.inputEnabled;
    }

    void releasePipelineInvocationInputBarrier() {
        app.releasePipelineInvocationInput();
    }

    void userQuery(string s) {
        if (exiting_)
            return;
        sampleMailboxes();
        auto query = s.strip;
        if (query.empty)
            return;

        final switch (app.runAgent(query)) {
        case AgentStatus.active:
            break;
        case AgentStatus.terminate:
            app.uiMsg.terminate();
            break;
        }
    }

    void commandResult(CommandResult result) {
        if (initialView_ !is null) {
            initialView_.commandResult(result);
            if (initialInputBlocked_ && initialViewAccepted()) {
                initialInputBlocked_ = false;
                app.uiMsg.ready();
            }
        }
        if (app.actorSessions_ !is null && app.actorSessions_.commandResult(result))
            return;
        if (app.actorCommands_ !is null)
            app.actorCommands_.commandResult(result);
    }

    void viewAckTimeout(ViewAckTimeout timeout) {
        if (initialView_ !is null)
            initialView_.expire(timeout);
    }

    void attachmentUnavailable(AttachmentUnavailable outcome) {
        if (initialView_ !is null) {
            initialView_.attachmentUnavailable(outcome);
            if (initialView_.status.recoveryRequired && !initialInputBlocked_) {
                initialInputBlocked_ = true;
                app.uiMsg.busy();
            }
        }
    }

    void sessionAckTimeout(ActorSessionAckTimeout timeout) {
        if (app.actorSessions_ !is null)
            app.actorSessions_.ackTimeout(timeout);
    }

    void turnTerminal(TurnTerminal terminal) {
        if (app.actorCommands_ !is null)
            app.actorCommands_.turnTerminal(terminal);
    }

    /// View-only: a tool the running turn dispatched. The call id is the correlator a later view event pairs with, so it goes to the trace rather than to the now bar, which shows the name and the step.
    void toolStarted(string name, string callId) {
        logger.tracef("shell: tool '%s' (%s) started", name, callId).collectException;
        app.showToolStarted(name);
    }

    void agentBootstrapReady(AgentBootstrapReady ready) {
        if (app.actorSessions_ is null) {
            app.sendChatMessage("error: Agent session host is unavailable.");
            return;
        }
        app.actorSessions_.initialize(ready.session, ready.state, ready.error);
    }

    void agentBootstrapFailed(AgentBootstrapFailed failed) {
        markMainAgentUnavailable("Agent startup failed before transport monitoring: " ~ failed
                .error);
        app.sendChatMessage("error: Agent startup failed: %s", failed.error);
    }

    /// Builds the one bootstrap this shell ever hands to an agent: the merged
    /// config, the no-CWD input the shell started with, and the session identity
    /// the shell selected at startup.
    package AgentBootstrap initialAgentBootstrap() {
        import llm.agent.production_resources : cloneAgentBootstrap;

        AgentBootstrap bootstrap;
        bootstrap.agentId = "main";
        bootstrap.config = app.llmConf;
        bootstrap.noCwdConfig = app.noCwdConfig_;
        bootstrap.initialSession = app.actorInitialSession_;
        if (bootstrap.initialSession.sessionId.length == 0)
            throw new Exception("no startup session snapshot is available");
        return cloneAgentBootstrap(bootstrap);
    }

    private void markMainAgentUnavailable(string error) {
        if (mainAgentUnavailableError_.length == 0)
            mainAgentUnavailableError_ = (error.length ? error
                    : "main agent terminated before its transport was monitored");
        if (shutdownSupervisor_ !is null)
            shutdownSupervisor_.agentUnavailable(mainAgentUnavailableError_);
    }

    void sessionSwitchFinalized(SessionSwitchFinalization outcome) {
        if (app.actorSessions_ !is null)
            app.actorSessions_.sessionSwitchFinalized(outcome);
    }

    void activeSessionChanged(ActiveSessionChanged changed) {
        if (app.actorSessions_ !is null)
            app.actorSessions_.activeSessionChanged(changed);
    }

    void agentStats(AgentStats stats) {
        if (app.actorCommands_ !is null)
            app.actorCommands_.agentStats(stats);
    }

    void modelSelection(ModelSelectionSnapshot selection) {
        if (app.actorCommands_ !is null)
            app.actorCommands_.modelSelection(selection);
    }

    void skillManifest(SkillManifestSnapshot snapshot) {
        if (app.actorCommands_ !is null)
            app.actorCommands_.skillManifest(snapshot);
    }

    void modelChanged(ModelChanged changed) {
        if (app.actorCommands_ is null || !app.actorCommands_.modelChanged(changed))
            return;
        app.llmConf.activeCodeModelIndex = changed.selection.activeCodeModelIndex;
        try
            app.llmConf.saveState();
        catch (Exception e)
            logger.errorf("acknowledged model selection persistence failed: %s", e.msg);
    }

    void sessionSelect(SessionId id) {
        if (!exiting_)
            app.doSidebarSelect(id);
    }

    void sessionNew() {
        if (!exiting_)
            app.doSidebarNew();
    }

    void sessionRename(SessionId id, string title) {
        if (!exiting_)
            app.doSidebarRename(id, title);
    }

    void sessionDelete(SessionId id) {
        if (!exiting_)
            app.doSidebarDelete(id);
    }

    void sessionPinToggle(SessionId id) {
        if (!exiting_)
            app.doSidebarPinToggle(id);
    }

    void sessionClone(SessionId id) {
        if (!exiting_)
            app.doSidebarClone(id);
    }

    void uiTerminated() {
        startExit(0, ExitReason.userShutdown);
    }

    // The TUI actor failed to bring up its backend (e.g. --gui without a
    // display, or Auto in a non-interactive console). Auto's fallback is
    // C++-side and already resolved when this fires, so there is nothing to
    // retry: report the reason and exit non-zero (deterministic for scripts).
    void uiStartupFailed(string reason) {
        logger.warning("TUI startup failed: ", reason);
        startExit(1, ExitReason.userShutdown);
    }

    // The dialogue worker sends this directly to its owner (this actor -
    // wired as `self_` in the DI ctor in startSetup): no supervisor
    // forward.
    void diDegraded(string reason) {
        // The dialogue worker sends this exactly once (its embedder is
        // unavailable for the process lifetime). The worker already logged
        // the cause; this owner-side line records the degradation state.
        logger.warningf("dialogue index worker degraded: %s (dialogue indexing disabled for process lifetime)",
                reason);
    }

    /// Delivers a deferred main-agent Down after the agent's own last
    /// publication. A Down is a system message and is handled ahead of queued
    /// typed results, so an inline death would mask the specific reason (for
    /// example `agentBootstrapFailed`) with the reason-less system message.
    void agentDownAfterMailbox(DownMsg d) {
        if (d.source != deferredMainAgentDown_)
            return;
        deferredMainAgentDown_ = WeakAddress.init;
        if (shutdownSupervisor_ !is null && shutdownSupervisor_.exiting) {
            shutdownSupervisor_.onDown(d);
            return;
        }
        terminateOnMainAgentDown(d);
    }

    /// A Down is terminal for the main agent: there is no replacement
    /// incarnation, so an unexpected death is recorded as "agent unavailable"
    /// and the shell stops instead of waiting for an acknowledgment that can
    /// never arrive.
    void onDownMessage(DownMsg d) {
        sampleMailboxes();
        const actorExiting = shutdownSupervisor_ !is null ? shutdownSupervisor_.exiting : false;
        const mainAgentDown = !mainAgentSource_.empty && d.source == mainAgentSource_;
        if (actorExiting && mainAgentDown && shutdownSupervisor_ !is null && shutdownSupervisor_.handlesDown(d)
                && !shutdownSupervisor_.completed && !shutdownSupervisor_.snapshot.agentStopped) {
            // Priority Down must not overtake the agent's typed terminal and stopped results.
            if (deferredMainAgentDown_.empty) {
                deferredMainAgentDown_ = d.source;
                dynSend(self_.address, "agentDownAfterMailbox", d);
            }
            return;
        }
        if (mainAgentDown && !actorExiting) {
            // The agent's last typed publication (a bootstrap failure, say) is
            // still queued behind this system message: defer the death one hop
            // so the specific reason wins over the reason-less Down.
            if (deferredMainAgentDown_.empty) {
                deferredMainAgentDown_ = d.source;
                dynSend(self_.address, "agentDownAfterMailbox", d);
            }
            return;
        }
        if (shutdownSupervisor_ !is null && shutdownSupervisor_.watches(d.source)) {
            if (!shutdownSupervisor_.handlesDown(d)) {
                if (shutdownSupervisor_.isResolvedDependent(d.source))
                    return;
                startExit(1, ExitReason.kill);
            } else
                recordBusActorStopped(d.source);
            shutdownSupervisor_.onDown(d);
            return;
        }
        if (actorExiting) {
            logger.tracef("ignored Down during actor shutdown: %s", d.reason.to!string);
            return;
        }
        logger.warningf("TUI actor terminated unexpectedly: %s", d.reason.to!string);
        startExit(1, ExitReason.kill);
    }

    /// The bus actor owns no external resource: its death after the stop-port exit is its whole final operation, so its Down records the dependent stopped instead of leaving the barrier to fail as unacknowledged.
    /// Only a stop the shell asked for counts: a bus actor that dies on its own while the shell is exiting stays unconfirmed, like any other dependent.
    private void recordBusActorStopped(WeakAddress source) {
        if (dependents_ is null || source.empty || source != app.msgbus_.busActorAddress)
            return;
        foreach (record; dependents_.snapshot())
            if (record.userId == messageBusActorDependentId
                    && record.state == DependentState.stopRequested) {
                try
                    dependents_.recordStopped(messageBusActorDependentId);
                catch (Exception e)
                    logger.errorf("message bus actor stop could not be recorded: %s",
                            e.msg).collectException;
                return;
            }
    }

    /// Records a main-agent death as "agent unavailable" and stops the shell.
    /// An already latched reason (the agent's own last publication) wins over
    /// the reason-less Down, so the shutdown result names the real cause.
    private void terminateOnMainAgentDown(DownMsg d) {
        logger.warningf("main agent terminated unexpectedly: %s", d.reason.to!string);
        markMainAgentUnavailable(text("main agent terminated unexpectedly (",
                d.reason.to!string, "); commit, drain and owner closure are unconfirmed"));
        app.sendChatMessage("error: main agent terminated unexpectedly (%s); stopping",
                d.reason.to!string);
        startExit(1, ExitReason.kill);
    }

    void onException(Exception e) {
        logger.warning("AppAgentActor exception: ", e.msg);
        startExit(1, ExitReason.kill);
    }

    void onError(ErrorMsg e) {
        logger.warning("AppAgentActor error: ", e.reason.to!string);
        startExit(1, ExitReason.kill);
    }

    void cancelDeferredWork() {
        if (app.actorSessions_ !is null)
            app.actorSessions_.shutdown();
    }

    void interruptAgent() {
        // A dead agent has no run left to interrupt. The stop flag is a
        // process-global latch, so setting it here would outlive the shutdown and
        // be visible to whatever runs next, while interrupting a live agent is
        // the shutdown's fastest lever.
        if (mainAgentUnavailableError_.length != 0)
            return;
        stopAgent();
    }

    string requestShutdown(string reason) {
        return app.actorCommands_ is null ? null : app.actorCommands_.shutdown(reason);
    }

    void writeFinalState(string shutdownId) {
        app.finishDispose();
    }

    void complete(ShutdownResult result) {
        // The entry initialized the process backend and the composed root's
        // barriers own it. A host that never composed that root still owns it,
        // so it finalizes the backend here and reports a host-owned result.
        finalizeUncomposedRootBackend();
        if (rootBackendFinalized_)
            result.hostFinalizedBackend = true;
        sampleMailboxes();
        operationalMetricsOrCreate().recordShutdown(result);
        dynSend(supervisor, "agentDone", AgentDone(result.exitCode, result));
        sendExit(self_.address, exitReason_);
    }

    /// Finalizes the process backend of a host that never composed a root, so a
    /// completion cannot claim an owner-closed backend it never handed off.
    private void finalizeUncomposedRootBackend() {
        if (composition_ !is null || rootBackendFinalized_)
            return;
        auto backends = compositionBackends();
        if (backends.finalize is null)
            return;
        // A failing finalization stays visible and keeps the result honest.
        try {
            backends.finalize();
            rootBackendFinalized_ = true;
        } catch (Exception e)
            logger.errorf("process backend finalization without a composed root failed: %s", e.msg);
    }

    void agentStopped(AgentStopped stopped) {
        if (shutdownSupervisor_ !is null)
            shutdownSupervisor_.agentStopped(stopped);
    }

    void dependentStopped(DependentUserStopped stopped) {
        if (shutdownSupervisor_ !is null)
            shutdownSupervisor_.dependentStopped(stopped);
    }

    void dependentRegistryStopped(DependentRecord outcome) {
        if (shutdownSupervisor_ !is null)
            shutdownSupervisor_.dependentRegistryStopped(outcome);
    }

    void startExit(int code, ExitReason reason) {
        if (exiting_)
            return;
        exiting_ = true;
        exitReason_ = reason;
        // The MCP clients stop in parallel with the rest of the shutdown (no
        // per-client wait; the System join at the entry is the wait), and the
        // announcer gets its exit message before System.shutdown().
        stopMcpClients(mcpClients_);
        mcpClients_ = null;
        import llm.app_agent.actor_entry : sendToolRegistryAnnouncerExit;

        sendToolRegistryAnnouncerExit(sys);
        // The supervisor always exists; with no composed root it records the
        // unconfirmed owner closure and still drives the typed shutdown.
        prepareShutdownSupervisor();
        const shutdownId = shutdownSupervisor_.begin(reason.to!string, code);
        if (mainAgentUnavailableError_.length)
            shutdownSupervisor_.agentUnavailable(mainAgentUnavailableError_);
        shutdownSupervisor_.hostDone(HostDone(shutdownId, CommandResult("host",
                CommandResultKind.succeeded)));
    }
}

int appMain(UserConfig uconf, UserConfig.AgentChatConfig conf) {
    import llm.app_agent.actor_entry : AgentInvocationShape, agentInvocationShape, appMainActor;
    import llm.app_agent.actor_one_shot : appMainOneShot;

    // One runtime, two invocation shapes: a prompt runs the synchronous
    // one-shot, otherwise the interactive shell host starts. This selection is
    // the contract that keeps a prompt out of the shell: the shell has no
    // prompt path of its own.
    return agentInvocationShape(conf) == AgentInvocationShape.oneShot
        ? appMainOneShot(uconf, conf) : appMainActor(uconf, conf);
}
