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
import llm.app_agent.recovery_supervisor;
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
import llm.query;
import llm.rag.auto_optimize : AutoOptimizeActor;
import llm.rag.dialogue_index : DialogueIndex;
import llm.rag.drop_rag : DropRagActor;
import llm.rag.database : timeout;
import llm.rag.reasoning_index : ReasoningIndex, loadReasoningPrompt;
import llm.rag.access : DependentRecord, DependentStopPort, RagAccessFactory,
    ServiceLifetimeRegistry;
import llm.session : SessionId, SessionMeta, SessionStore, isValidId;
import llm.start_location : checkStartLocation;
import llm.telemetry : sendSyslog;
import llm.tui;
import llm.utility;
import llmfun_tui;

import my.actor : ExitReason, WeakAddress, sendExit, monitor;
import my.optional : Optional, hasValue, orElse;
import my.path : Path, AbsolutePath;

private immutable SysTime UnixEpoch = SysTime(DateTime(1970, 1, 1), UTC());

private immutable(string[]) MonthAbbr = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov",
    "Dec"
];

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

        // From LlmConfig so the recovery bootstrap hands the agent the same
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

    package void acknowledgeAgentStats(AgentStats stats) {
        stats.model = stats.model.idup;
        acknowledgedStats_ = stats;
        hasAcknowledgedStats_ = true;
    }

    package void acknowledgeModelSelection(ModelSelectionSnapshot selection) {
        acknowledgedModelIndex_ = selection.activeCodeModelIndex;
    }

    package void acknowledgeSkillManifest(SkillManifestSnapshot snapshot) {
        snapshot.agentId = snapshot.agentId.idup;
        acknowledgedSkillManifest_ = snapshot;
        hasSkillManifest_ = true;
    }

    /// The manifest published by the main agent, or null before the first
    /// acknowledgement. Never reads a SkillManager: the agent owns it.
    package immutable(SkillManifestEntry)[] currentSkillManifest() {
        return hasSkillManifest_ ? acknowledgedSkillManifest_.entries : null;
    }

    package void delegate() actorWorkSubmitted;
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
            if (auto commands = actorCommandsOrNotify()) {
                if (actorWorkSubmitted !is null)
                    actorWorkSubmitted();
                commands.startTurn(query);
            }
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
    /// The stable resume point is invalidated before the send, so no stale checkpoint survives the request.
    package void resumeActorTurn() {
        if (auto commands = actorCommandsOrNotify()) {
            if (actorWorkSubmitted !is null)
                actorWorkSubmitted();
            commands.resumeTurn();
        }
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

private final class RecoveryViewAckScheduler : ViewAckScheduler {
    import my.actor : dynDelayedSend;

    WeakAddress destination;
    HostView view;

    void schedule(string operationId, string snapshotId, Duration delay) {
        if (view is null || destination.empty)
            return;
        auto timeout = view.timeoutFor(operationId, snapshotId);
        if (timeout.operationId.length == 0)
            return;
        timeout.agentId = timeout.agentId.idup;
        timeout.operationId = timeout.operationId.idup;
        timeout.snapshotId = timeout.snapshotId.idup;
        dynDelayedSend(destination, Clock.currTime + delay, "viewAckTimeout", timeout);
    }

    void cancel(string operationId) {
        // Identity and attempt checks in HostView invalidate already queued timeouts.
    }
}

class AppAgentActor : DropOwner, ShutdownSupervisorHost, RecoveryHost {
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
        RecoverySupervisor recoverySupervisor_;
        RecoveryReplacementFactory recoveryFactory_;
        ActorPipelineControlPort actorPipelineControl_;
        AgentSessionDescriptor acknowledgedRecoverySession_;
        string acknowledgedRecoveryAgentId_;
        StableResumeCheckpoint stableResume_;
        string stableResumeAgentId_;
        string stableResumeTerminalId_;
        bool hasStableResume_;
        RecoveryReady pendingRecoveryView_;
        HostView recoveryView_;
        void delegate(RecoveryReady) recoveryViewPrepare_;
        bool hasAcknowledgedRecoverySession_;
        bool recoveryInputBlocked_;
        string[] recoveryUnconfirmedErrors_;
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
        app.actorWorkSubmitted = &invalidateStableResumeCheckpoint;
        watchMainAgentTransport();
    }

    /// Probes and recovery fixtures drive handlers without a spawn, so the
    /// process collector is created on first use rather than only in onSpawn.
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
        // A new incarnation must not inherit the dead one's counters.
        operationalMetricsOrCreate().clearAgentSnapshot();
        operationalMetricsOrCreate().recordRuntimeMode(AgentRuntimeMode.actor);
        sampleMailboxes();
        monitor(self_.address, source);
        if (shutdownSupervisor_ !is null)
            shutdownSupervisor_.watchAgent(source);
        if (recoverySupervisor_ !is null && !recoverySupervisor_.watches(source))
            recoverySupervisor_.watchPrimary(acknowledgedRecoveryAgentId_.length
                    ? acknowledgedRecoveryAgentId_ : "main", source);
    }

    RecoveryReplacementFactory createRecoveryReplacementFactory() {
        import llm.app_agent.production_recovery : ProductionRecoveryReplacementFactory;

        if (sys is null || ragFactory_ is null || self_.address.empty)
            return null;
        return new ProductionRecoveryReplacementFactory(sys, self_.address, ragFactory_,
                &prepareActorPipelineRuntime, () => app.dialogueIndex, () => app.reasoningIndex);
    }

    private void prepareRecoverySupervisor() {
        if (recoverySupervisor_ !is null || composition_ is null)
            return;
        if (recoveryFactory_ is null)
            recoveryFactory_ = createRecoveryReplacementFactory();
        recoverySupervisor_ = new RecoverySupervisor(composition_,
                recoveryFactory_, this, self_.address);
        if (!mainAgentSource_.empty)
            recoverySupervisor_.watchPrimary(acknowledgedRecoveryAgentId_.length
                    ? acknowledgedRecoveryAgentId_ : "main", mainAgentSource_);
        if (!tui_.empty)
            recoverySupervisor_.watchTui(tui_.weakRef);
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

    package void setRecoveryViewPreparation(void delegate(RecoveryReady) prepare) {
        recoveryViewPrepare_ = prepare;
    }

    version (unittest) {
        package ShutdownSupervisor prepareTestShutdownSupervisor(CompositionServices services) {
            composition_ = services;
            dependents_ = services.dependents;
            prepareShutdownSupervisor();
            return shutdownSupervisor_;
        }

        package RecoverySupervisor prepareTestRecoverySupervisor(CompositionServices services,
                RecoveryReplacementFactory factory) {
            composition_ = services;
            dependents_ = services.dependents;
            recoveryFactory_ = factory;
            prepareShutdownSupervisor();
            prepareRecoverySupervisor();
            return recoverySupervisor_;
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

        /// Probe handler: installs another incarnation's transport on this
        /// shell's strand and reports whether the new source was adopted.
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
            onDropReport(DropReport(chipId, TuiChipStatus_Failed, Path.init, reason.idup));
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
        prepareRecoverySupervisor();
        dependents_.register(mainAgentDependentId, new MainAgentStopPort);

        // The shell is body-free: the AgentActor constructs the Agent, chat,
        // tools, monitor, prompt, skills and its owner-local RAG on its own
        // execution path. Nothing in this actor's body owns such a handle.
        // The recovery bootstrap reuses the startup input.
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
        if (recoverySupervisor_ !is null)
            recoverySupervisor_.watchTui(tui_.weakRef);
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
            auto bootstrap = acknowledgedRecoveryBootstrap("main");
            AgentResourceFactory resources = new StandardAgentResourceFactory(ragFactory_,
                    app.dialogueIndex, app.reasoningIndex);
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

    /// Installs the correlated command/session transport for the initial agent
    /// incarnation, exactly as a recovery installation does.
    private void installActorAgentTransport(WeakAddress address) {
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
            auto scheduler = new RecoveryViewAckScheduler;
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
        if (recoveryView_ !is null) {
            const previousUnavailable = recoveryView_.unavailable;
            recoveryView_.commandResult(result);
            auto view = recoveryView_.status;
            if (recoverySupervisor_ !is null && view.inputEnabled
                    && recoverySupervisor_.status.awaitingView)
                recoverySupervisor_.acceptRecoveredSnapshot(view.agentId, view.attachmentEpoch);
            const currentUnavailable = recoveryView_.unavailable;
            if (currentUnavailable != previousUnavailable)
                routeRecoveryViewUnavailable(currentUnavailable);
        }
        invalidateStableResumeCheckpoint();
        if (app.actorSessions_ !is null && app.actorSessions_.commandResult(result))
            return;
        if (app.actorCommands_ !is null)
            app.actorCommands_.commandResult(result);
    }

    void viewAckTimeout(ViewAckTimeout timeout) {
        if (initialView_ !is null)
            initialView_.expire(timeout);
        if (recoveryView_ !is null)
            recoveryView_.expire(timeout);
    }

    void attachmentUnavailable(AttachmentUnavailable outcome) {
        if (initialView_ !is null) {
            initialView_.attachmentUnavailable(outcome);
            if (initialView_.status.recoveryRequired && !initialInputBlocked_) {
                initialInputBlocked_ = true;
                app.uiMsg.busy();
            }
        }
        if (recoveryView_ !is null)
            recoveryView_.attachmentUnavailable(outcome);
        routeRecoveryViewUnavailable(outcome);
    }

    private void routeRecoveryViewUnavailable(AttachmentUnavailable outcome) {
        if (recoverySupervisor_ is null)
            return;
        if (!recoverySupervisor_.rejectReplacementView(outcome))
            recoverySupervisor_.currentViewLost(outcome);
    }

    void sessionAckTimeout(ActorSessionAckTimeout timeout) {
        if (app.actorSessions_ !is null)
            app.actorSessions_.ackTimeout(timeout);
    }

    void turnTerminal(TurnTerminal terminal) {
        if (app.actorCommands_ is null)
            return;
        const previousTerminalId = app.actorCommands_.status.lastTerminalId;
        app.actorCommands_.turnTerminal(terminal);
        auto status = app.actorCommands_.status;
        if (status.lastTerminalId.length != 0 && status.lastTerminalId != previousTerminalId) {
            rememberRecoveryAcknowledgment(acknowledgedRecoveryAgentId_, terminal.session);
            recordStableResumeCheckpoint(terminal);
        }
    }

    void agentBootstrapReady(AgentBootstrapReady ready) {
        if (recoverySupervisor_ !is null) {
            if (recoverySupervisor_.replacementReady(ready))
                return;
            auto status = recoverySupervisor_.status;
            if (status.agentId.length && ready.agentId != status.agentId) {
                if (status.replacementAttempts != 0 || status.source != mainAgentSource_)
                    return;
                recoverySupervisor_.watchPrimary(ready.agentId, status.source,
                        status.attachmentEpoch);
            }
        }
        if (app.actorSessions_ is null) {
            app.sendChatMessage("error: Agent session host is unavailable.");
            return;
        }
        rememberRecoveryAcknowledgment(ready.agentId, ready.session);
        app.actorSessions_.initialize(ready.session, ready.state, ready.error);
    }

    void agentBootstrapFailed(AgentBootstrapFailed failed) {
        if (recoverySupervisor_ !is null && recoverySupervisor_.replacementFailed(failed))
            return;
        markMainAgentUnavailable("Agent startup failed before transport monitoring: " ~ failed
                .error);
        app.sendChatMessage("error: Agent startup failed: %s", failed.error);
    }

    AgentBootstrap acknowledgedRecoveryBootstrap(string newAgentId) {
        import llm.agent.production_resources : cloneAgentBootstrap;

        AgentBootstrap bootstrap;
        bootstrap.agentId = newAgentId.idup;
        bootstrap.config = app.llmConf;
        bootstrap.noCwdConfig = app.noCwdConfig_;
        if (hasAcknowledgedRecoverySession_) {
            bootstrap.initialSession = acknowledgedRecoverySession_;
        } else if (app.actorInitialSession_.sessionId.length != 0) {
            bootstrap.initialSession = app.actorInitialSession_;
        } else {
            throw new Exception("no acknowledged complete session snapshot is available");
        }
        if (bootstrap.initialSession.sessionId.length == 0)
            throw new Exception("acknowledged recovery session has no session identity");
        if (hasStableResume_) {
            bootstrap.stableResume = stableResume_;
            bootstrap.stableResume.session = ownedSessionSnapshot(stableResume_.session);
        }
        return cloneAgentBootstrap(bootstrap);
    }

    void recoveryWorkLost(RecoveryIncident incident) {
        captureStableResumeCheckpoint();
        if (app.actorCommands_ !is null)
            app.actorCommands_.abandonIncarnation(incident.reason);
        app.actorCommands_ = null;
        app.runBracketDepth_ = 0;
        app.runInFlight = false;
        app.hasAcknowledgedStats_ = false;
        app.hasSkillManifest_ = false;
        if (app.actorSessions_ !is null)
            app.actorSessions_.shutdown();
        recoveryInputBlocked_ = true;
    }

    void recoveryPipelineStop(RecoveryIncident incident) {
        if (actorPipelineControl_ !is null)
            actorPipelineControl_.pipelineAgentDied(incident.reason);
        stopAgent();
    }

    void recoveryDisplayInvalidated(RecoveryIncident incident) {
        recoveryView_ = null;
        app.actorPipelineDisplayActive_ = false;
        app.pipelineInvocationActive_ = false;
        app.releasePipelineInvocationInput();
    }

    void recoveryOwnerUnconfirmed(RecoveryIncident incident) {
        recoveryUnconfirmedErrors_ ~= text(incident.agentId, ": ", incident.reason).idup;
        if (shutdownSupervisor_ is null)
            prepareShutdownSupervisor();
        shutdownSupervisor_.previousIncarnationUnconfirmed(incident.agentId,
                incident.source, incident.reason);
    }

    void recoveryUnavailable(RecoveryIncident incident) {
        recoveryInputBlocked_ = true;
        app.actorCommands_ = null;
        app.uiMsg.busy();
        app.sendChatMessage("error: primary agent interrupted: %s", incident.reason);
    }

    void recoveryInstall(RecoveryReplacement replacement) {
        if (replacement.address.empty || self_.address.empty)
            throw new Exception("replacement lacks a transport or subscription address");
        if (app.sessionStore is null)
            throw new Exception("replacement requires the live session store");
        // The replacement transport replaces the initial view's receiver, which
        // must not keep the input gate closed.
        initialView_ = null;
        initialInputBlocked_ = false;
        auto commands = new ActorCommandClient(new ActorAgentRequestPort(replacement.address),
                self_.address);
        commands.callbacks.acceptsInput = () => !recoveryInputBlocked_ && !exiting_;
        app.installActorCommandClient(commands);
        app.installActorSessionHost(new ActorSessionHost(
                new ActorAgentSessionRequestPort(replacement.address), app.sessionStore));
        if (ragFactory_ !is null && !tui_.empty) {
            if (actorPipelineControl_ is null)
                throw new Exception("replacement pipeline control is unavailable");
            actorPipelineControl_.attachAgent(replacement.address);
        }
        app.actorCommands_.subscribeStats();
    }

    void recoveryPrepareView(RecoveryReady ready) {
        if (!recoveryInputBlocked_ || exiting_)
            throw new Exception("input is not blocked for view replacement");
        if (app.actorSessions_ is null || app.actorCommands_ is null)
            throw new Exception("replacement transport and session host are not installed");
        // A fresh-view recovery takes over from the initial view: the stale
        // receiver would otherwise re-block input on a late outcome.
        initialView_ = null;
        initialInputBlocked_ = false;
        rememberRecoveryAcknowledgment(ready.replacement.agentId, ready.session);
        app.actorSessions_.initialize(ready.session, ready.state, ready.error);
        pendingRecoveryView_ = ready;
        if (recoveryViewPrepare_ !is null) {
            recoveryViewPrepare_(ready);
            return;
        }
        if (tui_.empty || self_.address.empty)
            throw new Exception("no live TUI and host acknowledgment route is available");
        auto scheduler = new RecoveryViewAckScheduler;
        scheduler.destination = self_.address;
        auto view = new HostView(Channel!TUICommands(tui_.weakRef, self_), (AttachView command) {
            if (command.agentId != ready.replacement.agentId)
                throw new Exception("stale attach request reached the replacement host");
            dynSend(ready.replacement.address, "attachView", command);
        }, (DetachView command) {
            // A recovery view starts detached from every dead incarnation.
        }, scheduler, (AttachmentUnavailable outcome) {
            dynSend(self_.address, "attachmentUnavailable", outcome);
        });
        scheduler.view = view;
        recoveryView_ = view;
        view.attachAtEpoch(ready.replacement.agentId,
                ready.replacement.address, ready.replacement.attachmentEpoch);
    }

    void recoveryUnlock(RecoveryReady ready) {
        if (!recoveryInputBlocked_ || exiting_)
            throw new Exception("cannot unlock an exiting or already available host");
        app.uiMsg.ready();
        recoveryInputBlocked_ = false;
        initialInputBlocked_ = false;
        pendingRecoveryView_ = RecoveryReady.init;
        app.sendChatMessage(
                "Primary agent restarted from the last acknowledged session; interrupted work was not replayed.");
    }

    void recoveryViewLost(AttachmentUnavailable outcome) {
        scope (exit)
            startExit(1, ExitReason.kill);
        recoveryInputBlocked_ = true;
        recoveryView_ = null;
        pendingRecoveryView_ = RecoveryReady.init;
        app.actorPipelineDisplayActive_ = false;
        app.releasePipelineInvocationInput();
        app.uiMsg.busy();
        app.sendChatMessage("error: primary agent view was lost; stopping without replay: %s",
                outcome.error.length ? outcome.error : "attachment is unavailable");
    }

    void recoveryAbort(RecoveryFailure failure) {
        if (failure.bootstrapFailed)
            operationalMetricsOrCreate().recordReplacementFailure(failure.attempt);
        recoveryInputBlocked_ = true;
        recoveryUnconfirmedErrors_ ~= (failure.agentId ~ ": " ~ failure.error).idup;
        scope (exit)
            startExit(1, ExitReason.kill);
        try
            markMainAgentUnavailable(failure.error);
        catch (Exception e)
            logger.errorf("agent recovery unavailable state could not be recorded: %s",
                    e.msg).collectException;
        try
            app.sendChatMessage("error: primary agent recovery failed: %s", failure.error);
        catch (Exception e)
            logger.errorf("agent recovery UI failure notification failed: %s",
                    e.msg).collectException;
    }

    private void invalidateStableResumeCheckpoint() {
        stableResume_ = StableResumeCheckpoint.init;
        stableResumeAgentId_ = null;
        stableResumeTerminalId_ = null;
        hasStableResume_ = false;
    }

    private static bool sameResumeSession(SessionMetaSnapshot left, SessionMetaSnapshot right) {
        return left.descriptor.sessionId == right.descriptor.sessionId
            && left.descriptor.absolutePath == right.descriptor.absolutePath
            && left.descriptor.writeBlocked == right.descriptor.writeBlocked && left.documentRevision.length != 0
            && left.documentRevision == right.documentRevision && left.title == right.title
            && left.createdAt == right.createdAt && left.updatedAt == right.updatedAt
            && left.messageCount == right.messageCount && left.userMessageCount == right.userMessageCount
            && left.preview == right.preview && left.extra == right.extra;
    }

    private bool cleanStableResumeBoundary() {
        return app.actorCommands_ !is null && app.actorSessions_ !is null
            && !app.actorCommands_.hasOutstandingRun && !app.actorCommands_.status.incarnationAbandoned
            && !app.actorSessions_.selectionPending && !app.actorSessions_.activeOperationPending;
    }

    private void recordStableResumeCheckpoint(TurnTerminal terminal) {
        invalidateStableResumeCheckpoint();
        if (acknowledgedRecoveryAgentId_.length == 0 || terminal.runId.length == 0
                || terminal.terminalId.length == 0 || !terminal.resumeAllowed || terminal.persistence.dirty
                || terminal.persistence.kind == PersistenceKind.error
                || terminal.session.descriptor.sessionId.length == 0
                || terminal.session.descriptor.writeBlocked || terminal.session.documentRevision.length == 0
                || !cleanStableResumeBoundary() || !sameResumeSession(terminal.session,
                    app.actorSessions_.currentSnapshot())) {
            return;
        }
        stableResume_.session = ownedSessionSnapshot(terminal.session);
        stableResume_.resumeAllowed = true;
        stableResumeAgentId_ = acknowledgedRecoveryAgentId_.idup;
        stableResumeTerminalId_ = terminal.terminalId.idup;
        hasStableResume_ = true;
    }

    private void captureStableResumeCheckpoint() {
        if (!hasStableResume_)
            return;
        if (!stableResume_.resumeAllowed || stableResume_.session.documentRevision.length == 0
                || stableResumeAgentId_ != acknowledgedRecoveryAgentId_
                || !cleanStableResumeBoundary() || app.actorCommands_.status.lastTerminalId != stableResumeTerminalId_
                || !sameResumeSession(stableResume_.session, app.actorSessions_.currentSnapshot())) {
            invalidateStableResumeCheckpoint();
        }
    }

    private void rememberRecoveryAcknowledgment(string agentId, SessionMetaSnapshot session) {
        if (agentId.length == 0 || session.descriptor.sessionId.length == 0)
            return;
        if (acknowledgedRecoveryAgentId_.length != 0 && acknowledgedRecoveryAgentId_ != agentId) {
            invalidateStableResumeCheckpoint();
        }
        acknowledgedRecoveryAgentId_ = agentId.idup;
        acknowledgedRecoverySession_ = session.descriptor;
        hasAcknowledgedRecoverySession_ = true;
    }

    private void markMainAgentUnavailable(string error) {
        if (mainAgentUnavailableError_.length == 0)
            mainAgentUnavailableError_ = (error.length ? error
                    : "main agent terminated before its transport was monitored").idup;
        if (shutdownSupervisor_ !is null)
            shutdownSupervisor_.agentUnavailable(mainAgentUnavailableError_);
    }

    void sessionSwitchFinalized(SessionSwitchFinalization outcome) {
        if (app.actorSessions_ !is null)
            app.actorSessions_.sessionSwitchFinalized(outcome);
    }

    void activeSessionChanged(ActiveSessionChanged changed) {
        if (app.actorSessions_ is null)
            return;
        invalidateStableResumeCheckpoint();
        if (app.actorSessions_.activeSessionChanged(changed)
                && changed.result.kind == CommandResultKind.succeeded)
            rememberRecoveryAcknowledgment(acknowledgedRecoveryAgentId_, changed.session);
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

    void agentDownAfterMailbox(DownMsg d) {
        if (d.source != deferredMainAgentDown_)
            return;
        deferredMainAgentDown_ = WeakAddress.init;
        if (shutdownSupervisor_ !is null)
            shutdownSupervisor_.onDown(d);
    }

    void onDownMessage(DownMsg d) {
        sampleMailboxes();
        const actorExiting = shutdownSupervisor_ !is null ? shutdownSupervisor_.exiting : false;
        if (!actorExiting && recoverySupervisor_ !is null && recoverySupervisor_.watches(d.source)) {
            final switch (recoverySupervisor_.onDown(d)) {
            case RecoveryAction.consumed:
            case RecoveryAction.replacementStarted:
            case RecoveryAction.terminalFailure:
                operationalMetricsOrCreate().observeRecovery(recoverySupervisor_.status);
                return;
            case RecoveryAction.tuiFailure:
                logger.warningf("TUI actor terminated unexpectedly: %s", d.reason.to!string);
                startExit(1, ExitReason.kill);
                return;
            case RecoveryAction.workerFailure:
                logger.warningf("registered worker terminated unexpectedly: %s",
                        d.reason.to!string);
                startExit(1, ExitReason.kill);
                return;
            case RecoveryAction.unhandled:
                startExit(1, ExitReason.kill);
                return;
            }
        }
        if (actorExiting && d.source == mainAgentSource_
                && shutdownSupervisor_ !is null && shutdownSupervisor_.handlesDown(d)
                && !shutdownSupervisor_.completed && !shutdownSupervisor_.snapshot.agentStopped) {
            // Priority Down must not overtake the agent's typed terminal and stopped results.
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
            }
            shutdownSupervisor_.onDown(d);
            return;
        }
        if (actorExiting || (recoverySupervisor_ !is null && recoverySupervisor_.status.exiting)) {
            logger.tracef("ignored Down during actor shutdown: %s", d.reason.to!string);
            return;
        }
        logger.warningf("TUI actor terminated unexpectedly: %s", d.reason.to!string);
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
        if (recoverySupervisor_ !is null)
            recoverySupervisor_.beginExit();
        exitReason_ = reason;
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
