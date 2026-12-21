/// Shared MCP client entry points: the named tool callback every registered
/// MCP tool runs through and the per-server client actor.
module llm.mcp_client;

import core.thread : Thread;
import core.time : msecs, seconds;
import logger = std.logger;
import std.conv : to;
import std.datetime : Clock, Duration, SysTime;
import std.exception : collectException;
import std.json : JSONValue;
import std.process : ProcessConfig = Config, Redirect;
import std.stdio : File;

import proc;

import my.actor : ActorRef, Config, ExitMsg, Promise, RequestResult, System,
    WeakAddress, dynSend, makePromise, scopedActor;

import llm.config : LlmConfig, McpServerConfig, appVersion;
import llm.mcp_client.naming : prefixedToolName;
import llm.mcp_client.protocol : Incoming, IncomingKind, ToolCallResult,
    ToolsPage, decodeInitialize, decodeToolCallResult, decodeToolsPage,
    mcpProtocolVersion, maxServerTools, maxToolListPages, normalizeArguments,
    parseIncoming, serializeErrorResponse, serializeNotification, serializeRequest;
import llm.mcp_client.routing : McpRoute, lookup, record, releaseWaitSlot,
    remove, tryAcquireWaitSlot;
import llm.mcp_client.transport : makeClientTransport;
import llm.mcp_server.transport : EOFException, Transport;
import llm.mcp_server.types : JsonRpcErrorCode, ToolDefinition;
import llm.tool_call : Context, ExecuteFuncResult, RegFunction, addFunction,
    getFunctions, removeFunction;
import llm.tool_call.announcer : ToolRegistryAnnouncer;
import llm.utility : toSnakeCase;

/// Default server timeout (mirrors McpServerConfig.timeout's default).
enum Duration defaultTimeout = 60.seconds;
/// Stop budget before the child's process group is killed.
enum long shutdownBudgetMs = 2000;
/// Slack added to the server timeout for the route's callback wait limit.
enum long callbackWaitSlackMs = 2000;
/// Tick interval while a request is outstanding.
enum long busyTickMs = 10;
/// Tick interval while connected and quiet.
enum long idleTickMs = 250;
/// Cap on the child's stderr bytes drained per tick.
private enum size_t maxStderrBytesPerTick = 16 * 1024;
/// Cap on one stderr line carried between ticks.
private enum size_t maxStderrLineBytes = 4 * 1024;
/// Cap on inbound messages handled per ready tick, so a flood cannot
/// starve deadlines or queued calls.
private enum size_t maxLinesPerTick = 256;

/** The shared namedCallback of every MCP tool.
 * Params:
 *   name is the model-facing matched tool name.
 * Returns: the tool call result message and success flag.
 */
ExecuteFuncResult mcpToolCallback(Context ctx, string name, JSONValue args) {
    McpRoute route;
    if (!lookup(name, route))
        return ExecuteFuncResult("error: unknown MCP tool " ~ name, false);
    if (!tryAcquireWaitSlot())
        return ExecuteFuncResult("error: too many in-flight MCP calls", false);
    scope (exit)
        releaseWaitSlot();

    auto result = ToolCallResult("error: MCP call aborted", false);
    bool answered;
    try {
        auto scoped = scopedActor;
        scoped.dynRequest(route.client, Clock.currTime + route.waitLimit,
                "callMcpTool", name, args).then((ToolCallResult r) {
            result = r;
            answered = true;
        });
    } catch (Exception e) {
        // The result was delivered before the client stopped: the ScopedActor
        // then-loop reports the target's DownMsg (an exception) after running
        // the reply handler, so an answered call keeps its result.
        if (answered)
            return ExecuteFuncResult(result.text, result.success);
        return ExecuteFuncResult("error: MCP tool call failed: " ~ e.msg, false);
    }
    return ExecuteFuncResult(result.text, result.success);
}

/** Take the child's stdio fds for the transport: duplicate both, then close the proc channel File handles so only the duplicates remain.
 * Params:
 *   sourceRead is the child's stdout File.
 *   sourceWrite is the child's stdin File.
 *   readFd receives the duplicated read fd.
 *   writeFd receives the duplicated write fd.
 */
package void takeChildStdio(File sourceRead, File sourceWrite, out int readFd, out int writeFd) {
    import core.sys.posix.unistd : dup, posixClose = close;

    auto dupRead = dup(sourceRead.fileno);
    auto dupWrite = dupRead < 0 ? -1 : dup(sourceWrite.fileno);
    if (dupRead < 0 || dupWrite < 0) {
        if (dupWrite >= 0)
            posixClose(dupWrite);
        if (dupRead >= 0)
            posixClose(dupRead);
        throw new Exception("failed to duplicate the child's stdio fds");
    }
    try {
        // All File copies share one handle: closing it here also disarms
        // every other copy's destructor.
        sourceRead.close();
        sourceWrite.close();
    } catch (Exception e) {
        posixClose(dupRead);
        posixClose(dupWrite);
        throw e;
    }
    readFd = dupRead;
    writeFd = dupWrite;
}

/// Connection lifecycle state of one client actor.
enum McpClientState : ubyte {
    starting,
    handshaking,
    listing,
    ready,
    stopping,
    stopped,
    failed
}

/// One in-flight tools/call request, keyed by JSON-RPC id.
private struct PendingCall {
    Promise!ToolCallResult promise;
    SysTime deadline;
    string remote;
}

/// One MCP server connection. Spawns the configured child (or drives the
/// injected test transport), performs the handshake and exposes the server's
/// tools to the model.
class McpClientActor {
    private {
        McpServerConfig cfg_;
        string serverKey_;
        Transport transport_;
        proc.Sandbox!(proc.PipeProcess) child_;
        bool hasChild_;
        ActorRef self_;

        McpClientState state_;

        // JSON-RPC request id counter; the initialize request uses id 1.
        int nextRequestId_ = 1;
        // Id of the outstanding handshake request (initialize or a
        // tools/list page); the handshake budget covers all of them.
        long handshakeRequestId_;
        SysTime handshakeDeadline_;

        // tools/list paging state.
        ToolDefinition[] collected_;
        bool[string] seenCursors_;
        size_t pages_;

        // Model-facing (snake) names this connection registered and their
        // remote tool names; the route table shares the same key set.
        string[] ownedNames_;
        string[string] remoteToolName_;

        // In-flight tools/call requests keyed by JSON-RPC id.
        PendingCall[long] pending_;

        // Armed repeating-tick interval in ms; 0 = no tick armed.
        long tickArmedMs_;

        // Partial stderr line carried between ticks (bounded).
        char[] stderrPartial_;

        // Single finish path state: cleanedUp_ stops a second run, reaped_
        // means the child was waited for, removalAnnounced_ means the removal
        // announce was sent (the connect announce is tracked separately),
        // stopDeadline_ bounds the stop wait.
        bool cleanedUp_;
        bool reaped_;
        bool removalAnnounced_;
        SysTime stopDeadline_;
    }

    /** No I/O here; the child spawns in onSpawn.
     * Params:
     *   cfg is the mcpServers entry for this server.
     *   serverKey is the entry's key (the tool name prefix).
     *   transport is the test seam: non-null means use it and spawn no child.
     */
    this(McpServerConfig cfg, string serverKey, Transport transport = null) {
        cfg_ = cfg;
        serverKey_ = serverKey;
        transport_ = transport;
    }

    /// Framework launch hook: spawns the child (unless a transport is
    /// injected) and starts the handshake.
    void onSpawn(ActorRef self) {
        self_ = self;
        state_ = McpClientState.starting;
        if (transport_ is null) {
            try {
                auto cwd = cfg_.cwd.length == 0 ? null : cfg_.cwd;
                child_ = proc.sandbox(proc.pipeProcess([cfg_.command] ~ cfg_.args,
                        Redirect.all, cfg_.env, ProcessConfig.none, cwd));
                hasChild_ = true;
                int readFd;
                int writeFd;
                takeChildStdio(child_.stdout.file, child_.stdin.file, readFd, writeFd);
                transport_ = makeClientTransport(readFd, writeFd);
            } catch (Exception e) {
                failConnection("failed to start server: " ~ e.msg);
                return;
            }
        }
        state_ = McpClientState.handshaking;
        handshakeDeadline_ = Clock.currTime + cfg_.timeout;
        try {
            handshakeRequestId_ = sendRequest("initialize", initializeParams());
        } catch (Exception e) {
            failConnection("failed to send initialize: " ~ e.msg);
            return;
        }
        armTick(busyTickMs);
    }

    /// Gracefully shuts down the MCP client.
    void stop() {
        if (cleanedUp_) {
            self_.shutdown();
            return;
        }
        if (state_ != McpClientState.stopping) {
            state_ = McpClientState.stopping;
            stopDeadline_ = Clock.currTime + shutdownBudgetMs.msecs;
            cancelArmedTick();
            closeTransport();
            failPendingCalls();
        }
        stopWait();
    }

    /// Framework exit hook: runs the shutdown path without waiting for the child.
    void onExit(ExitMsg msg) {
        state_ = McpClientState.stopped;
        cancelArmedTick();
        finishConnection();
        self_.shutdown();
    }

    /// Repeating self-tick: drains messages and stderr, expires deadlines and
    /// keeps the tick schedule.
    void tick() {
        final switch (state_) {
        case McpClientState.handshaking:
        case McpClientState.listing:
            try {
                drainStderr();
                tickHandshake();
            } catch (EOFException e) {
                failConnection("connection closed by the server");
            } catch (Exception e) {
                failConnection("handshake failed: " ~ e.msg);
            }
            return;
        case McpClientState.ready:
            try {
                tickReady();
            } catch (EOFException e) {
                handleConnectionLost(connectionLostReason());
            } catch (Exception e) {
                handleConnectionLost("tick failed: " ~ e.msg);
            }
            return;
        case McpClientState.stopping:
            if (!cleanedUp_)
                stopWait();
            else
                cancelArmedTick();
            return;
        case McpClientState.starting:
        case McpClientState.stopped:
        case McpClientState.failed:
            cancelArmedTick();
            return;
        }
    }

    /** Model tool call entry point.
     * Params:
     *   tool is the model-facing name this connection registered.
     * Returns: a promise the tick delivers when the response arrives; a
     * non-ready connection fails immediately as not connected, and a closed
     * connection fails with "connection closed".
     */
    RequestResult!ToolCallResult callMcpTool(string tool, JSONValue args) {
        if (state_ != McpClientState.ready)
            return RequestResult!ToolCallResult(
                    ToolCallResult("error: MCP client is not connected", false));
        if (connectionGone()) {
            handleConnectionLost(connectionLostReason());
            return RequestResult!ToolCallResult(ToolCallResult("connection closed", false));
        }
        auto remotePtr = tool in remoteToolName_;
        if (remotePtr is null)
            return RequestResult!ToolCallResult(
                    ToolCallResult("error: unknown MCP tool " ~ tool, false));

        auto id = nextRequestId_++;
        auto promise = makePromise!ToolCallResult;
        pending_[id] = PendingCall(promise, Clock.currTime + cfg_.timeout, *remotePtr);
        try {
            JSONValue params = JSONValue.emptyObject;
            params["name"] = *remotePtr;
            params["arguments"] = normalizeArguments(args);
            transport_.writeMessage(serializeRequest(id, "tools/call", params));
        } catch (Exception e) {
            pending_.remove(id);
            logger.warningf("MCP server '%s': failed to send tools/call: %s", serverKey_, e.msg);
            return RequestResult!ToolCallResult(
                    ToolCallResult("error: MCP client is not connected", false));
        }
        armTick(busyTickMs);
        return RequestResult!ToolCallResult(promise);
    }

    /** Test seam (request message; tests only).
     * Returns: the current connection state.
     */
    McpClientState connectionState() {
        return state_;
    }

    /** Test seam (request message; tests only).
     * Returns: the model-facing names this connection owns.
     */
    string[] ownedToolNames() {
        return ownedNames_;
    }

    /** Test seam (request message; tests only).
     * Returns: the armed repeating-tick interval in ms; 0 = no tick armed.
     */
    long tickIntervalMs() {
        return tickArmedMs_;
    }

    /** Test seam (request message; tests only).
     * Returns: the number of in-flight tools/call entries.
     */
    size_t pendingCallCount() {
        return pending_.length;
    }

    private void tickHandshake() {
        if (transport_ is null) {
            failConnection("no transport");
            return;
        }
        while (transport_.hasData()) {
            handleLine(transport_.readMessage());
            if (state_ != McpClientState.handshaking && state_ != McpClientState.listing)
                return;
            if (Clock.currTime >= handshakeDeadline_) {
                handshakeTimedOut();
                return;
            }
        }
        if (transport_.closed()) {
            failConnection("transport closed (end of stream or inbound line limit)");
            return;
        }
        if (Clock.currTime >= handshakeDeadline_)
            handshakeTimedOut();
    }

    private void handshakeTimedOut() {
        auto timeoutMs = cfg_.timeout.total!"msecs";
        failConnection("handshake timed out after " ~ timeoutMs.to!string ~ " ms");
    }

    /// One ready tick: drains server messages, expires call deadlines and
    /// handles a lost connection.
    private void tickReady() {
        size_t handled;
        while (handled < maxLinesPerTick && transport_.hasData()) {
            handleReadyLine(transport_.readMessage());
            ++handled;
        }
        drainStderr();
        expireDeadlines();
        if (connectionGone()) {
            handleConnectionLost(connectionLostReason());
            return;
        }
        // A capped tick with more data waiting stays on the busy interval.
        const moreData = handled == maxLinesPerTick && transport_.hasData();
        armTick(moreData || pending_.length != 0 ? busyTickMs : idleTickMs);
    }

    /// Handles one inbound line while ready.
    private void handleReadyLine(string line) {
        auto inc = parseIncoming(line);
        final switch (inc.kind) {
        case IncomingKind.response:
            if (auto found = inc.id in pending_) {
                auto entry = *found;
                pending_.remove(inc.id);
                entry.promise.deliver(decodeToolCallResult(inc.message));
            } else
                logger.tracef("MCP server '%s': ignoring response with unknown id %s",
                        serverKey_, inc.id);
            return;
        case IncomingKind.serverRequest:
            answerServerRequest(inc);
            return;
        case IncomingKind.notification:
            logger.tracef("MCP server '%s': ignoring notification '%s'", serverKey_, inc.method);
            return;
        case IncomingKind.malformed:
            logger.warningf("MCP server '%s': ignoring malformed message: %s",
                    serverKey_, inc.malformedReason);
            return;
        }
    }

    /// Answers a server-to-client request with JSON-RPC error -32601 (method
    /// not found).
    private void answerServerRequest(Incoming inc) {
        logger.tracef("MCP server '%s': answering server request '%s' with -32601",
                serverKey_, inc.method);
        transport_.writeMessage(serializeErrorResponse(inc.idValue,
                JsonRpcErrorCode.MethodNotFound, "method not found"));
    }

    /// Fails every pending call whose deadline has passed.
    private void expireDeadlines() {
        const now = Clock.currTime;
        long[] expired;
        foreach (id, call; pending_)
            if (now >= call.deadline)
                expired ~= id;
        foreach (id; expired) {
            auto entry = pending_[id];
            pending_.remove(id);
            logger.tracef("MCP server '%s': tool '%s' timed out", serverKey_, entry.remote);
            entry.promise.deliver(ToolCallResult(timeoutMessage(), false));
        }
    }

    /// Returns: "Timed out after <timeout> ms" for the configured server timeout.
    private string timeoutMessage() {
        return "Timed out after " ~ cfg_.timeout
            .total!"msecs"
            .to!string ~ " ms";
    }

    /// Drains the child's stderr pipe (bounded per tick) and logs its lines.
    private void drainStderr() {
        if (!hasChild_)
            return;
        ubyte[4096] buf;
        size_t drained;
        while (drained < maxStderrBytesPerTick && child_.stderr.hasPendingData()) {
            auto want = buf.length;
            if (want > maxStderrBytesPerTick - drained)
                want = maxStderrBytesPerTick - drained;
            ubyte[] slice = buf[0 .. want];
            auto chunk = child_.stderr.read(slice);
            if (chunk.length == 0)
                break;
            drained += chunk.length;
            foreach (b; chunk) {
                if (b == '\n') {
                    logStderrLine();
                    continue;
                }
                if (stderrPartial_.length >= maxStderrLineBytes)
                    logStderrLine();
                stderrPartial_ ~= cast(char) b;
            }
        }
    }

    private void logStderrLine() {
        if (stderrPartial_.length == 0)
            return;
        auto line = stderrPartial_.idup;
        stderrPartial_ = null;
        logger.tracef("MCP server '%s' stderr: %s", serverKey_, line);
    }

    /** Arms the repeating tick at intervalMs; an unchanged interval is a no-op.
     * Params:
     *   intervalMs is the tick interval in milliseconds.
     */
    private void armTick(long intervalMs) {
        if (tickArmedMs_ == intervalMs)
            return;
        self_.scheduleRepeating(intervalMs.msecs, "tick");
        tickArmedMs_ = intervalMs;
    }

    /// Cancels the repeating tick.
    private void cancelArmedTick() {
        if (tickArmedMs_ == 0)
            return;
        tickArmedMs_ = 0;
        self_.cancelTick();
    }

    /// Returns: true when the child has exited or the transport is already closed.
    private bool connectionGone() {
        if (transport_ is null || transport_.closed())
            return true;
        return hasChild_ && child_.tryWait();
    }

    /// Handles one inbound line while the handshake is in progress.
    private void handleLine(string line) {
        auto inc = parseIncoming(line);
        final switch (inc.kind) {
        case IncomingKind.response:
            if (inc.id != handshakeRequestId_) {
                logger.warningf("MCP server '%s': ignoring unexpected response id %s",
                        serverKey_, inc.id);
                return;
            }
            handleHandshakeResponse(inc);
            return;
        case IncomingKind.serverRequest:
            answerServerRequest(inc);
            return;
        case IncomingKind.notification:
            logger.tracef("MCP server '%s': ignoring notification '%s'", serverKey_, inc.method);
            return;
        case IncomingKind.malformed:
            logger.warningf("MCP server '%s': ignoring malformed message: %s",
                    serverKey_, inc.malformedReason);
            return;
        }
    }

    private void handleHandshakeResponse(Incoming inc) {
        if (inc.hasError) {
            failConnection("JSON-RPC error " ~ inc.errorCode.to!string ~ " " ~ inc.errorMessage);
            return;
        }
        if (!inc.hasResult) {
            failConnection("response has no result");
            return;
        }
        if (state_ == McpClientState.handshaking) {
            auto reason = decodeInitialize(inc.result);
            if (reason.length != 0) {
                failConnection(reason);
                return;
            }
            try {
                transport_.writeMessage(serializeNotification("notifications/initialized",
                        JSONValue.emptyObject));
                handshakeRequestId_ = sendRequest("tools/list", JSONValue.emptyObject);
            } catch (Exception e) {
                failConnection("failed to send tools/list: " ~ e.msg);
                return;
            }
            pages_ = 1;
            state_ = McpClientState.listing;
            return;
        }
        ToolsPage page;
        auto reason = decodeToolsPage(inc.result, page);
        if (reason.length != 0) {
            failConnection(reason);
            return;
        }
        handleToolsPage(page);
    }

    /// Collects one tools/list page, then requests the next page or finishes
    /// listing.
    private void handleToolsPage(ToolsPage page) {
        collected_ ~= page.tools;
        bool toolCap = false;
        if (collected_.length > maxServerTools) {
            collected_ = collected_[0 .. maxServerTools];
            toolCap = true;
        }
        auto next = page.nextCursor;
        if (toolCap) {
            logger.warningf("MCP server '%s': tools/list tool cap (%s) reached, truncating",
                    serverKey_, maxServerTools);
            finishListing();
            return;
        }
        if (next.length == 0) {
            finishListing();
            return;
        }
        if (collected_.length >= maxServerTools) {
            logger.warningf("MCP server '%s': tools/list tool cap (%s) reached, stopping paging",
                    serverKey_, maxServerTools);
            finishListing();
            return;
        }
        if (next in seenCursors_) {
            logger.warningf("MCP server '%s': repeated tools/list cursor '%s', stopping paging",
                    serverKey_, next);
            finishListing();
            return;
        }
        if (pages_ >= maxToolListPages) {
            logger.warningf("MCP server '%s': tools/list page cap (%s) reached, stopping paging",
                    serverKey_, maxToolListPages);
            finishListing();
            return;
        }
        seenCursors_[next] = true;
        ++pages_;
        try {
            JSONValue params = JSONValue.emptyObject;
            params["cursor"] = next;
            handshakeRequestId_ = sendRequest("tools/list", params);
        } catch (Exception e) {
            failConnection("failed to send tools/list: " ~ e.msg);
        }
    }

    /// Registers the collected tools, announces the change and marks the
    /// connection ready.
    private void finishListing() {
        auto registered = registerTools();
        collected_ = null;
        seenCursors_ = null;
        state_ = McpClientState.ready;
        armTick(idleTickMs);
        announceRegistryChange();
        logger.infof("MCP server '%s' connected with %s tools", serverKey_, registered);
    }

    /** Registers the collected tools.
     * Returns: the number of tools registered.
     */
    private size_t registerTools() {
        size_t registered;
        auto waitLimit = cfg_.timeout + callbackWaitSlackMs.msecs;
        foreach (def; collected_) {
            auto prefixed = prefixedToolName(serverKey_, def.name);
            if (prefixed.length == 0) {
                logger.warningf("MCP server '%s': skipping tool with invalid name '%s'",
                        serverKey_, def.name);
                continue;
            }
            auto snake = toSnakeCase(prefixed);
            auto rf = RegFunction(name: prefixed, nameSnakeCase: snake, desc: def.description,
                    params: [], parametersJson: def.inputSchema, tags: cfg_.tags,
                    callback: null, namedCallback: &mcpToolCallback);
            if (!addFunction(rf)) {
                logger.warningf("MCP server '%s': tool '%s' (%s) collides with existing tool '%s', skipping",
                        serverKey_, snake, rf.name, existingToolName(rf));
                continue;
            }
            if (!record(snake, McpRoute(self_.address, waitLimit))) {
                logger.warningf("MCP server '%s': route for tool '%s' already exists, skipping",
                        serverKey_, snake);
                removeFunction(snake);
                continue;
            }
            ownedNames_ ~= snake;
            remoteToolName_[snake] = def.name;
            ++registered;
        }
        return registered;
    }

    /** Looks up the registry entry that made addFunction refuse rf, for the
     * collision warning.
     * Params:
     *   rf is the RegFunction that addFunction refused.
     * Returns: the entry's name, or "" when the entry vanished in between.
     */
    private string existingToolName(RegFunction rf) @safe {
        foreach (f; getFunctions()) {
            if (f.name == rf.name || (rf.nameSnakeCase.length != 0
                    && f.nameSnakeCase == rf.nameSnakeCase))
                return f.name;
        }
        return "";
    }

    /// Sends one announce to the System's announcer; absent is a no-op.
    private void announceRegistryChange() @safe {
        auto sys = self_.homeSystem;
        if (sys is null)
            return;
        auto announcer = sys.lookup(ToolRegistryAnnouncer.registryKey);
        if (announcer.empty())
            return;
        dynSend(announcer, "announce");
    }

    /// The idempotent end path shared by child exit/EOF, stop and onExit; a
    /// second call returns at once.
    private void finishConnection() {
        if (cleanedUp_)
            return;
        failPendingCalls();
        bool removed;
        foreach (name; ownedNames_) {
            if (removeFunction(name))
                removed = true;
            if (remove(name))
                removed = true;
        }
        ownedNames_ = null;
        remoteToolName_ = null;
        if (removed && !removalAnnounced_) {
            removalAnnounced_ = true;
            announceRegistryChange();
        }
        if (!reaped_) {
            killAndReapChild();
            reaped_ = true;
        }
        closeTransport();
        cleanedUp_ = true;
    }

    /// Fails every pending tools/call with "connection closed".
    private void failPendingCalls() {
        if (pending_.length == 0)
            return;
        auto entries = pending_;
        pending_ = null;
        foreach (id, entry; entries)
            entry.promise.deliver(ToolCallResult("connection closed", false));
    }

    /// Child exit or EOF while connected: logs the reason, cleans up and stops
    /// the actor.
    private void handleConnectionLost(string reason) {
        logger.warningf("MCP server '%s': %s", serverKey_, reason);
        state_ = McpClientState.stopped;
        cancelArmedTick();
        failPendingCalls();
        finishConnection();
        self_.shutdown();
    }

    /// Returns: the reason text for a lost connection (the child's exit status
    /// when known).
    private string connectionLostReason() {
        if (hasChild_ && child_.tryWait()) {
            reaped_ = true;
            try
                return "child exited with status " ~ child_.status.to!string;
            catch (Exception e)
                return "child exited";
        }
        return "connection closed by the server";
    }

    /// The bounded stop wait: waits for the child up to the stop budget, then
    /// kills and reaps it and runs the finish path.
    private void stopWait() {
        while (hasChild_ && !reaped_) {
            drainWhileStopping();
            if (child_.tryWait()) {
                reaped_ = true;
                break;
            }
            if (Clock.currTime >= stopDeadline_)
                break;
            if (self_.hasPending()) {
                armTick(busyTickMs);
                return;
            }
            Thread.sleep(10.msecs);
        }
        if (!reaped_) {
            killAndReapChild();
            reaped_ = true;
        }
        finishConnection();
        state_ = McpClientState.stopped;
        self_.shutdown();
    }

    /// Discards buffered transport lines and drains stderr during the stop wait.
    private void drainWhileStopping() {
        try {
            size_t lines;
            while (lines < maxLinesPerTick && transport_ !is null && transport_.hasData()) {
                transport_.readMessage();
                ++lines;
            }
        } catch (Exception e) {
            logger.tracef("MCP server '%s': transport drain while stopping: %s", serverKey_, e.msg);
        }
        drainStderr();
    }

    /// Close the transport (idempotent); a failure is logged.
    private void closeTransport() {
        if (transport_ is null)
            return;
        try
            transport_.close();
        catch (Exception e)
            logger.warningf("MCP server '%s': closing the transport failed: %s", serverKey_, e.msg);
    }

    /// Kill the child and every descendant, then reap the child (no-op
    /// without a child).
    private void killAndReapChild() {
        if (!hasChild_)
            return;
        hasChild_ = false;
        import core.sys.posix.signal : kill, SIGKILL;

        const childPid = child_.osHandle;
        try {
            // Collect the descendants while the direct child is still alive:
            // once it is gone they are reparented. proc's sandbox kill filters
            // its map by loginuid, which matches no process in a container, so
            // the descendants are signalled directly here.
            auto descendants = proc.pid.makePidMap.getSubMap(childPid);
            descendants.remove(childPid);
            child_.kill();
            foreach (p; descendants.pids)
                kill(p, SIGKILL);
            // kill() marked the child terminated, so tryWait performs the
            // blocking wait and reaps it.
            child_.tryWait();
        } catch (Exception e) {
            logger.warningf("MCP server '%s': failed to kill and reap the child: %s",
                    serverKey_, e.msg);
        }
    }

    private JSONValue initializeParams() @safe {
        JSONValue params = JSONValue.emptyObject;
        params["protocolVersion"] = mcpProtocolVersion;
        params["capabilities"] = JSONValue.emptyObject;
        JSONValue clientInfo = JSONValue.emptyObject;
        clientInfo["name"] = "llmfun";
        clientInfo["version"] = appVersion;
        params["clientInfo"] = clientInfo;
        return params;
    }

    private int sendRequest(string method, JSONValue params) {
        auto id = nextRequestId_++;
        transport_.writeMessage(serializeRequest(id, method, params));
        return id;
    }

    /// Marks the connection failed, cleans up and stops the actor.
    private void failConnection(string reason) {
        if (state_ == McpClientState.failed || state_ == McpClientState.stopped)
            return;
        logger.warningf("MCP server '%s': connection failed: %s", serverKey_, reason);
        state_ = McpClientState.failed;
        cancelArmedTick();
        finishConnection();
        self_.shutdown();
    }
}

/** One detached `McpClientActor` per enabled `mcpServers` entry; spawn never
 * waits for a handshake.
 * Params:
 *   sys is the System that spawns and owns the clients.
 *   cfg is the config holding the `mcpServers` entries.
 * Returns: the client addresses.
 */
WeakAddress[] spawnMcpClients(ref System sys, LlmConfig cfg) nothrow {
    import std.algorithm : filter;

    WeakAddress[] clients;
    foreach (a; cfg.mcpServers.byKeyValue.filter!(a => a.value.enabled)) {
        try {
            auto client = sys.spawn!(Config.detached, McpClientActor)(a.value, a.key);
            clients ~= client.weakRef;
        } catch (Exception e)
            logger.warningf("MCP server '%s': failed to spawn the client: %s",
                    a.key, e.msg).collectException;
    }
    return clients;
}

/** Send "stop" to every client address (no waiting; the `System.shutdown()`
 * join is the wait and all clients stop in parallel).
 * Params:
 *   clients are the addresses returned by spawnMcpClients.
 */
void stopMcpClients(WeakAddress[] clients) {
    foreach (client; clients)
        dynSend(client, "stop");
}
