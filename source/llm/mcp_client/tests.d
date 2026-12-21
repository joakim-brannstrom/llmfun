/// Tests for the shared MCP tool callback and the client actor
/// (llm.mcp_client is a package.d module: its unittest blocks are not
/// discovered by dub test).
module llm.mcp_client.tests;

version (unittest) {
    import core.sync.mutex : Mutex;
    import core.thread : Thread;
    import core.time : Duration, MonoTime, msecs, seconds;
    import std.algorithm : filter;
    import std.array : array, split;
    import std.conv : to;
    import std.datetime : Clock;
    import std.json : JSONType, JSONValue, parseJSON;
    import std.parallelism : TaskPool;
    import std.stdio : File;
    import std.string : startsWith, strip;

    import my.actor : ActorRef, Config, ExitReason, RequestResult, System, WeakAddress,
        dynSend, makeAddress, makePromise, makeSystem, scopedActor, sendExit;

    import llm.config : LlmConfig, McpServerConfig, appVersion;
    import llm.mcp_client : McpClientActor, McpClientState, busyTickMs, callbackWaitSlackMs, idleTickMs,
        mcpToolCallback, shutdownBudgetMs, spawnMcpClients, stopMcpClients, takeChildStdio;
    import llm.mcp_client.protocol : ToolCallResult, mcpProtocolVersion;
    import llm.mcp_client.routing : McpRoute, lockRoutingTest, lookup, record,
        releaseWaitSlot, remove, tryAcquireWaitSlot, unlockRoutingTest;
    import llm.mcp_client.transport : InProcessTransport, makeClientTransport;
    import llm.mcp_server.transport : EOFException, Transport;
    import llm.mcp_server.types : ToolDefinition;
    import llm.tool_call : RegFunction, addFunction, getFunctions, removeFunction;
    import llm.tool_call.announcer : ToolRegistryAnnouncer;
    import llm.utility : toSnakeCase;

    /// Shared state between a fake client actor and the test that inspects it.
    private final class ClientProbe {
        int calls;
        string lastTool;
        JSONValue lastArgs;
    }

    /// Answers callMcpTool with a preset result.
    private class AnsweringClient {
        ActorRef self_;
        ClientProbe probe;
        ToolCallResult reply;

        this(ClientProbe probe, ToolCallResult reply) {
            this.probe = probe;
            this.reply = reply;
        }

        void onSpawn(ActorRef self) {
            self_ = self;
        }

        ToolCallResult callMcpTool(string tool, JSONValue args) {
            ++probe.calls;
            probe.lastTool = tool;
            probe.lastArgs = args;
            return reply;
        }
    }

    /// Accepts callMcpTool and never answers: the caller waits until its deadline.
    private class SilentClient {
        ActorRef self_;

        void onSpawn(ActorRef self) {
            self_ = self;
        }

        RequestResult!ToolCallResult callMcpTool(string tool, JSONValue args) {
            return RequestResult!ToolCallResult(makePromise!ToolCallResult);
        }
    }

    /// Dies when asked for a tool call: the waiting caller observes it going down.
    private class DyingClient {
        ActorRef self_;

        void onSpawn(ActorRef self) {
            self_ = self;
        }

        RequestResult!ToolCallResult callMcpTool(string tool, JSONValue args) {
            sendExit(self_.address, ExitReason.kill);
            return RequestResult!ToolCallResult(makePromise!ToolCallResult);
        }
    }

    /// The callback must release its wait slot on every exit path: take it back.
    private void assertNoWaitSlotLeaked() {
        assert(tryAcquireWaitSlot(), "the callback must release its in-flight wait slot");
        releaseWaitSlot();
    }

    @("mcpToolCallback is assignable to RegFunction.namedCallback")
    unittest {
        static assert(__traits(compiles, {
                RegFunction rf;
                rf.namedCallback = &mcpToolCallback;
            }));

        RegFunction rf;
        rf.namedCallback = &mcpToolCallback;
        assert(rf.namedCallback is &mcpToolCallback);
    }

    @("an answering client maps ToolCallResult text and success to ExecuteFuncResult")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();

        auto okProbe = new ClientProbe;
        auto okClient = sys.spawn!AnsweringClient(okProbe, ToolCallResult("value: 42", true));
        immutable okKey = "mcpc_t7_cb_ok";
        assert(record(okKey, McpRoute(okClient.weakRef, 2.seconds)));
        scope (exit)
            remove(okKey);

        auto args = parseJSON(`{"x": 7}`);
        auto ok = mcpToolCallback(null, okKey, args);
        assert(ok.success, ok.msg);
        assert(ok.msg == "value: 42", ok.msg);
        assert(okProbe.calls == 1, "the client answered exactly once");
        assert(okProbe.lastTool == okKey, "the model-facing name reaches the client");
        assert(okProbe.lastArgs["x"].integer == 7, "the arguments reach the client");
        assertNoWaitSlotLeaked();

        auto failProbe = new ClientProbe;
        auto failClient = sys.spawn!AnsweringClient(failProbe,
                ToolCallResult("denied by server", false));
        immutable failKey = "mcpc_t7_cb_fail";
        assert(record(failKey, McpRoute(failClient.weakRef, 2.seconds)));
        scope (exit)
            remove(failKey);

        auto failed = mcpToolCallback(null, failKey, JSONValue.emptyObject);
        assert(!failed.success, "a failing result must not report success");
        assert(failed.msg == "denied by server", failed.msg);
        assertNoWaitSlotLeaked();
    }

    @("an unknown tool name fails with the unknown MCP tool text")
    unittest {
        auto res = mcpToolCallback(null, "mcpc_t7_cb_unknown_tool", JSONValue.emptyObject);
        assert(!res.success);
        assert(res.msg == "error: unknown MCP tool mcpc_t7_cb_unknown_tool", res.msg);
    }

    @("a down client target yields success=false with the callback failure text")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();
        auto client = sys.spawn!SilentClient;
        auto target = client.weakRef;
        sendExit(target, ExitReason.kill);
        auto deadline = MonoTime.currTime + 5.seconds;
        while (target.isAlive() && MonoTime.currTime() < deadline)
            Thread.sleep(1.msecs);
        assert(!target.isAlive(), "the fake client must be down before the call");

        immutable key = "mcpc_t7_cb_down";
        assert(record(key, McpRoute(target, 50.msecs)));
        scope (exit)
            remove(key);

        auto res = mcpToolCallback(null, key, JSONValue.emptyObject);
        assert(!res.success);
        assert(res.msg.startsWith("error: MCP tool call failed:"), res.msg);
        assertNoWaitSlotLeaked();
    }

    @("a never-answering client target yields success=false after the wait limit")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();
        auto client = sys.spawn!SilentClient;

        immutable key = "mcpc_t7_cb_silent";
        assert(record(key, McpRoute(client.weakRef, 50.msecs)));
        scope (exit)
            remove(key);

        auto res = mcpToolCallback(null, key, JSONValue.emptyObject);
        assert(!res.success);
        assert(res.msg.startsWith("error: MCP tool call failed:"), res.msg);
        assertNoWaitSlotLeaked();
    }

    @("a client that dies while answering yields success=false with the callback failure text")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();
        auto client = sys.spawn!DyingClient;

        immutable key = "mcpc_t7_cb_dying";
        assert(record(key, McpRoute(client.weakRef, 50.msecs)));
        scope (exit)
            remove(key);

        auto res = mcpToolCallback(null, key, JSONValue.emptyObject);
        assert(!res.success);
        assert(res.msg.startsWith("error: MCP tool call failed:"), res.msg);
        assertNoWaitSlotLeaked();
    }

    @("a call over the in-flight cap fails immediately with the too-many message")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();
        auto probe = new ClientProbe;
        auto client = sys.spawn!AnsweringClient(probe, ToolCallResult("must not run", true));

        immutable key = "mcpc_t7_cb_cap";
        assert(record(key, McpRoute(client.weakRef, 2.seconds)));
        scope (exit)
            remove(key);

        int held;
        scope (exit) {
            foreach (_; 0 .. held)
                releaseWaitSlot();
        }
        while (held < 1000 && tryAcquireWaitSlot())
            ++held;
        assert(held >= 1, "at least one slot must be available");
        assert(held < 1000, "the cap must refuse before the loop bound");

        auto res = mcpToolCallback(null, key, JSONValue.emptyObject);
        assert(!res.success);
        assert(res.msg == "error: too many in-flight MCP calls", res.msg);
        assert(probe.calls == 0, "the client must not be asked when no slot is free");
    }

    // McpClientActor

    /// Counts toolRegistryChanged notices delivered to a subscriber actor.
    private final class NoticeProbe {
        int count;
    }

    /// Subscriber fixture: counts every toolRegistryChanged notice.
    private class NoticeSubscriber {
        private NoticeProbe probe;

        this(NoticeProbe probe) {
            this.probe = probe;
        }

        void toolRegistryChanged() {
            ++probe.count;
        }
    }

    private bool waitForNotices(NoticeProbe probe, int expected, Duration timeout = 5.seconds) {
        auto deadline = MonoTime.currTime + timeout;
        while (probe.count < expected && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        return probe.count >= expected;
    }

    /// Installs the announcer in the System named registry and one subscriber
    /// that has received its replay notice; returns the subscriber's probe.
    private NoticeProbe installAnnouncer(System* sys) {
        auto announcer = sys.spawn!ToolRegistryAnnouncer;
        sys.register(ToolRegistryAnnouncer.registryKey, announcer.weakRef);
        auto probe = new NoticeProbe;
        auto subscriber = sys.spawn!NoticeSubscriber(probe);
        dynSend(announcer, "register", subscriber.weakRef);
        assert(waitForNotices(probe, 1), "the subscriber must receive the replay notice");
        return probe;
    }

    private string resultReply(JSONValue id, JSONValue result) {
        JSONValue reply = JSONValue.emptyObject;
        reply["jsonrpc"] = "2.0";
        reply["id"] = id;
        reply["result"] = result;
        return reply.toString();
    }

    private string errorReply(JSONValue id, int code, string message) {
        JSONValue reply = JSONValue.emptyObject;
        reply["jsonrpc"] = "2.0";
        reply["id"] = id;
        JSONValue err = JSONValue.emptyObject;
        err["code"] = code;
        err["message"] = message;
        reply["error"] = err;
        return reply.toString();
    }

    /// Scripted MCP server for the in-process transport: answers initialize
    /// and tools/list (paged); records every client line in order.
    private final class FakeMcpServer {
        ToolDefinition[] tools;
        size_t pageSize = 1000;
        string protocolVersion = mcpProtocolVersion;
        string[] cursors; // nextCursor per served page; absent -> none
        bool silent; // never answer
        bool silentToolsList; // answer initialize, never tools/list
        bool failInitialize; // JSON-RPC error response to initialize
        // tools/call script: message -> reply line; null = no reply.
        string delegate(JSONValue message) onToolsCall;
        string[] received; // raw client lines in order

        private size_t pagesServed_;

        string handle(string line) {
            received ~= line;
            auto message = parseJSON(line);
            auto methodPtr = "method" in message;
            if (methodPtr is null)
                return null; // a client response (e.g. the -32601 answer)
            auto method = methodPtr.str;
            if (method == "notifications/initialized")
                return null;
            if (silent)
                return null;
            if (method == "initialize") {
                auto id = message["id"];
                if (failInitialize)
                    return errorReply(id, -32603, "initialize failed");
                JSONValue result = JSONValue.emptyObject;
                result["protocolVersion"] = protocolVersion;
                result["capabilities"] = JSONValue.emptyObject;
                return resultReply(id, result);
            }
            if (method == "tools/list") {
                if (silentToolsList)
                    return null;
                return toolsListReply(message["id"]);
            }
            if (method == "tools/call")
                return onToolsCall is null ? null : onToolsCall(message);
            return null;
        }

        private string toolsListReply(JSONValue id) {
            auto page = pagesServed_++;
            JSONValue[] entries;
            auto start = page * pageSize;
            if (start < tools.length) {
                auto end = start + pageSize;
                if (end > tools.length)
                    end = tools.length;
                foreach (def; tools[start .. end])
                    entries ~= def.toJson();
            }
            JSONValue result = JSONValue.emptyObject;
            result["tools"] = JSONValue(entries);
            if (page < cursors.length && cursors[page].length != 0)
                result["nextCursor"] = cursors[page];
            return resultReply(id, result);
        }
    }

    private ToolDefinition makeTool(string name, string description = "test tool",
            string schemaJson = `{"type":"object"}`) {
        ToolDefinition def;
        def.name = name;
        def.description = description;
        def.inputSchema = parseJSON(schemaJson);
        return def;
    }

    private McpServerConfig clientConfig(Duration timeout = 5.seconds) {
        return McpServerConfig(command: "unused-command", args: ["--unused"],
                tags: ["mcp_t9_tag"], timeout: timeout);
    }

    private RegFunction[] functionsNamed(string name) {
        return getFunctions.filter!(f => f.name == name).array;
    }

    private RegFunction[] functionsWithSnakeName(string snake) {
        return getFunctions.filter!(f => f.nameSnakeCase == snake).array;
    }

    private size_t functionsWithPrefix(string prefix) {
        size_t count;
        foreach (f; getFunctions())
            if (f.name.startsWith(prefix))
                ++count;
        return count;
    }

    private size_t toolsListRequests(const string[] received) {
        size_t count;
        foreach (line; received) {
            auto message = parseJSON(line);
            if (auto method = "method" in message)
                if (method.str == "tools/list")
                    ++count;
        }
        return count;
    }

    /// Reads the client's state through its test-seam request message.
    private bool requestClientState(WeakAddress client, out McpClientState state) {
        if (!client.isAlive())
            return false;
        bool got;
        auto scoped = scopedActor;
        try {
            scoped.dynRequest(client, Clock.currTime + 250.msecs,
                    "connectionState").then((McpClientState value) {
                state = value;
                got = true;
            });
        } catch (Exception e) {
            return false;
        }
        return got;
    }

    private bool waitForClientState(WeakAddress client, McpClientState expected,
            Duration timeout = 5.seconds) {
        auto deadline = MonoTime.currTime + timeout;
        while (MonoTime.currTime < deadline) {
            McpClientState state;
            if (requestClientState(client, state) && state == expected)
                return true;
            Thread.sleep(1.msecs);
        }
        return false;
    }

    private bool waitForClientDead(WeakAddress client, Duration timeout = 5.seconds) {
        auto deadline = MonoTime.currTime + timeout;
        while (client.isAlive() && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        return !client.isAlive();
    }

    /// Reads the connection's owned model-facing names through its test-seam
    /// request message.
    private string[] requestOwnedToolNames(WeakAddress client) {
        if (!client.isAlive())
            return null;
        string[] names;
        auto scoped = scopedActor;
        try {
            scoped.dynRequest(client, Clock.currTime + 250.msecs,
                    "ownedToolNames").then((string[] value) { names = value; });
        } catch (Exception e) {
            return null;
        }
        return names;
    }

    /// Removes the registry entries and routes a test's client created.
    private void removeTools(const string[] snakeNames) {
        foreach (name; snakeNames) {
            removeFunction(name);
            remove(name);
        }
    }

}

@(
        "takeChildStdio moves the child's stdio to duplicated fds and closes the File-owned originals exactly once")
unittest {
    import core.sys.posix.fcntl : F_GETFD, fcntl;
    import core.sys.posix.unistd : pipe, posixClose = close;

    int[2] inPipe;
    int[2] outPipe;
    assert(pipe(inPipe) == 0 && pipe(outPipe) == 0, "pipe failed");
    scope (exit) {
        posixClose(inPipe[1]);
        posixClose(outPipe[0]);
    }

    // The File objects own the original fds, as proc's channels do.
    File readFile;
    readFile.fdopen(inPipe[0], "rb");
    File writeFile;
    writeFile.fdopen(outPipe[1], "wb");
    immutable originalReadFd = readFile.fileno;
    immutable originalWriteFd = writeFile.fileno;
    assert(originalReadFd == inPipe[0] && originalWriteFd == outPipe[1]);

    int readFd;
    int writeFd;
    takeChildStdio(readFile, writeFile, readFd, writeFd);
    assert(readFd >= 0 && readFd != originalReadFd,
            "the transport read fd must be a fresh duplicated descriptor");
    assert(writeFd >= 0 && writeFd != originalWriteFd,
            "the transport write fd must be a fresh duplicated descriptor");
    assert(!readFile.isOpen && !writeFile.isOpen, "the File handles must be closed");
    assert(fcntl(originalReadFd, F_GETFD) == -1, "the original read fd must be closed");
    assert(fcntl(originalWriteFd, F_GETFD) == -1, "the original write fd must be closed");

    auto transport = makeClientTransport(readFd, writeFd);
    transport.close();
    assert(fcntl(readFd, F_GETFD) == -1 && fcntl(writeFd, F_GETFD) == -1,
            "the transport must close its duplicated fds");

    // A closed File must not close whatever descriptor reused its number.
    auto probe = File("/dev/null", "rb");
    scope (exit)
        probe.close();
    readFile.close();
    writeFile.close();
    assert(fcntl(probe.fileno, F_GETFD) != -1,
            "the closed File handles must not close a reused descriptor");
}

@("mcp client actor: a successful connect runs the exact handshake, registers the server's schema and tags, and announces once with state ready")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();
    auto probe = installAnnouncer(&sys);

    auto server = new FakeMcpServer;
    server.tools = [
        makeTool("echoText", "echo the input",
                `{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}`)
    ];
    auto transport = new InProcessTransport((string line) => server.handle(line));

    auto cfg = clientConfig();
    auto client = sys.spawn!McpClientActor(cfg, "mcpc_t9_basic", transport);
    immutable prefixed = "mcpc_t9_basic__echoText";
    immutable snake = "mcpc_t9_basic__echo_text";
    scope (exit)
        removeTools([snake]);

    assert(waitForClientState(client.weakRef, McpClientState.ready), "the client must reach ready");

    // initialize -> notifications/initialized -> tools/list {}
    assert(server.received.length == 3, "expected three handshake lines");
    auto init = parseJSON(server.received[0]);
    assert(init["jsonrpc"].str == "2.0");
    assert(init["id"].type == JSONType.integer && init["id"].integer == 1);
    assert(init["method"].str == "initialize");
    auto initParams = init["params"];
    assert(initParams["protocolVersion"].str == "2024-11-05");
    assert(initParams["capabilities"].type == JSONType.object
            && initParams["capabilities"].objectNoRef.length == 0);
    assert(initParams["clientInfo"]["name"].str == "llmfun");
    assert(initParams["clientInfo"]["version"].str == appVersion);

    auto initialized = parseJSON(server.received[1]);
    assert(initialized["method"].str == "notifications/initialized");
    assert("id" !in initialized, "notifications/initialized must not carry an id");

    auto list = parseJSON(server.received[2]);
    assert(list["id"].type == JSONType.integer && list["id"].integer == 2);
    assert(list["method"].str == "tools/list");
    assert(list["params"].type == JSONType.object
            && list["params"].objectNoRef.length == 0, "the first tools/list carries {}");

    auto hits = functionsWithSnakeName(snake);
    assert(hits.length == 1, "the tool must be registered under the namespaced name");
    assert(hits[0].name == prefixed);
    assert(hits[0].nameSnakeCase == snake);
    assert(hits[0].nameSnakeCase == toSnakeCase(prefixed),
            "nameSnakeCase must be toSnakeCase(prefixed)");
    assert(hits[0].desc == "echo the input");
    assert(hits[0].params.length == 0, "MCP tools carry no flat RegParams");
    assert(hits[0].parametersJson == server.tools[0].inputSchema,
            "parametersJson must be the server inputSchema verbatim");
    assert(hits[0].tags == cfg.tags, "the tool inherits the server tags");
    assert(hits[0].namedCallback is &mcpToolCallback);
    assert(hits[0].callback is null);

    McpRoute route;
    assert(lookup(snake, route), "the route must be recorded under the model-facing name");
    assert(route.waitLimit == cfg.timeout + callbackWaitSlackMs.msecs);
    assert(route.client.toHash() == client.weakRef.toHash());

    auto owned = requestOwnedToolNames(client.weakRef);
    assert(owned.length == 1 && owned[0] == snake, "the recorded name must be owned");

    assert(waitForNotices(probe, 2), "a successful connect announces once");
    Thread.sleep(30.msecs);
    assert(probe.count == 2, "a successful connect announces exactly once");
}

@("mcp client actor: tools/list paging follows nextCursor and requests each page exactly once")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto server = new FakeMcpServer;
    server.tools = [makeTool("a"), makeTool("b"), makeTool("c")];
    server.pageSize = 2;
    server.cursors = ["page2"];
    auto transport = new InProcessTransport((string line) => server.handle(line));

    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t9_page", transport);
    immutable names = ["mcpc_t9_page__a", "mcpc_t9_page__b", "mcpc_t9_page__c"];
    scope (exit)
        removeTools(names);

    assert(waitForClientState(client.weakRef, McpClientState.ready),
            "the client must reach ready after both pages");

    assert(server.received.length == 4, "one tools/list request per page");
    auto firstList = parseJSON(server.received[2]);
    assert(firstList["params"].type == JSONType.object && firstList["params"]
            .objectNoRef.length == 0);
    auto secondList = parseJSON(server.received[3]);
    assert(secondList["method"].str == "tools/list");
    assert(secondList["id"].integer == 3, "request ids are sequential");
    assert(secondList["params"]["cursor"].str == "page2");

    foreach (name; names) {
        assert(functionsNamed(name).length == 1, "every page's tools must be registered: " ~ name);
        McpRoute route;
        assert(lookup(name, route), "every registered tool gets a route: " ~ name);
    }
}

@("mcp client actor: a repeated tools/list cursor stops paging and registers what was collected")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto server = new FakeMcpServer;
    server.tools = [makeTool("a"), makeTool("b"), makeTool("c")];
    server.pageSize = 1;
    server.cursors = ["same", "same", "same"];
    auto transport = new InProcessTransport((string line) => server.handle(line));

    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t9_repeat", transport);
    immutable names = [
        "mcpc_t9_repeat__a", "mcpc_t9_repeat__b", "mcpc_t9_repeat__c"
    ];
    scope (exit)
        removeTools(names);

    assert(waitForClientState(client.weakRef, McpClientState.ready),
            "a repeated cursor must end paging, not loop");

    assert(server.received.length == 4, "the repeated cursor must not be requested a second time");
    assert(toolsListRequests(server.received) == 2);
    auto secondList = parseJSON(server.received[3]);
    assert(secondList["params"]["cursor"].str == "same");

    assert(functionsNamed("mcpc_t9_repeat__a").length == 1);
    assert(functionsNamed("mcpc_t9_repeat__b").length == 1);
    assert(functionsNamed("mcpc_t9_repeat__c").length == 0,
            "tools after the repeated cursor are not fetched");
}

@("mcp client actor: tools/list stops at the page cap and registers the pages collected")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto server = new FakeMcpServer;
    string[] names;
    foreach (i; 0 .. 10) {
        server.tools ~= makeTool("t" ~ to!string(i));
        names ~= "mcpc_t9_pcap__t" ~ to!string(i);
    }
    server.pageSize = 1;
    foreach (i; 0 .. 10)
        server.cursors ~= "c" ~ to!string(i);
    auto transport = new InProcessTransport((string line) => server.handle(line));

    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t9_pcap", transport);
    scope (exit)
        removeTools(names);

    assert(waitForClientState(client.weakRef, McpClientState.ready),
            "the page cap must end paging with state ready");

    assert(toolsListRequests(server.received) == 10,
            "the page cap must stop at 10 tools/list requests");
    foreach (name; names)
        assert(functionsNamed(name).length == 1,
                "every collected page's tool must be registered: " ~ name);
}

@("mcp client actor: tools/list truncates at maxServerTools and stops paging")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto server = new FakeMcpServer;
    foreach (i; 0 .. 300)
        server.tools ~= makeTool("t" ~ to!string(i));
    server.pageSize = 200;
    server.cursors = ["c2", "c3"];
    auto transport = new InProcessTransport((string line) => server.handle(line));

    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t9_cap", transport);
    string[] names;
    foreach (i; 0 .. 300)
        names ~= "mcpc_t9_cap__t" ~ to!string(i);
    scope (exit)
        removeTools(names);

    assert(waitForClientState(client.weakRef, McpClientState.ready),
            "the tool cap must end paging with state ready");

    assert(server.received.length == 4, "only two tools/list pages may be requested");
    assert(toolsListRequests(server.received) == 2);
    foreach (line; server.received) {
        auto message = parseJSON(line);
        if (auto method = "method" in message)
            if (method.str == "tools/list")
                assert(message["id"].integer <= 3,
                        "the page after the tool cap must not be requested");
        if (auto cursor = "cursor" in message)
            assert(cursor.str != "c3", "the cursor after the capped page must not be requested");
    }
    assert(functionsWithPrefix("mcpc_t9_cap__") == 256,
            "exactly maxServerTools tools must be registered");
    assert(functionsNamed("mcpc_t9_cap__t255").length == 1);
    assert(functionsNamed("mcpc_t9_cap__t256").length == 0,
            "no tool beyond the cap may be registered");
}

@("mcp client actor: tools whose remote name breaks the name policy are skipped")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    string longRemote;
    foreach (i; 0 .. 60)
        longRemote ~= 'x';
    auto server = new FakeMcpServer;
    server.tools = [
        makeTool("good"), makeTool("bad name"), makeTool(longRemote),
    ];
    auto transport = new InProcessTransport((string line) => server.handle(line));

    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t9_pol", transport);
    immutable good = "mcpc_t9_pol__good";
    scope (exit)
        removeTools([good]);

    assert(waitForClientState(client.weakRef, McpClientState.ready),
            "the valid tool must still connect the server");

    assert(functionsNamed(good).length == 1, "the valid tool must be registered");
    assert(functionsWithPrefix("mcpc_t9_pol__") == 1, "the invalid remote names must be skipped");
    McpRoute route;
    assert(lookup(good, route));

    auto owned = requestOwnedToolNames(client.weakRef);
    assert(owned.length == 1 && owned[0] == good, "only the valid name may be owned");
}

@(
        "mcp client actor: an addFunction collision is skipped with no route and keeps the existing entry")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    immutable snake = "mcpc_t9_col__dup";
    assert(addFunction(RegFunction(name: snake, nameSnakeCase: snake, desc: "pre-existing")));
    scope (exit)
        removeTools([snake]);

    auto server = new FakeMcpServer;
    server.tools = [makeTool("dup")];
    auto transport = new InProcessTransport((string line) => server.handle(line));

    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t9_col", transport);
    assert(waitForClientState(client.weakRef, McpClientState.ready),
            "a collision must not fail the connection");

    auto hits = functionsNamed(snake);
    assert(hits.length == 1 && hits[0].desc == "pre-existing",
            "the colliding tool must be skipped and the existing entry kept");
    McpRoute route;
    assert(!lookup(snake, route), "a refused addFunction must not record a route");
    auto owned = requestOwnedToolNames(client.weakRef);
    assert(owned.length == 0, "a refused addFunction must not be owned");
}

@(
        "mcp client actor: a refused routing.record rolls the registry entry back and keeps the existing route")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    immutable prefixed = "mcpc_t9_belt__doThing";
    immutable snake = "mcpc_t9_belt__do_thing";
    assert(toSnakeCase(prefixed) == snake);
    auto other = makeAddress();
    assert(record(snake, McpRoute(other.weakRef, 4321.msecs)));
    scope (exit)
        removeTools([snake]);

    auto server = new FakeMcpServer;
    server.tools = [makeTool("doThing")];
    auto transport = new InProcessTransport((string line) => server.handle(line));

    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t9_belt", transport);
    assert(waitForClientState(client.weakRef, McpClientState.ready),
            "a refused route must not fail the connection");

    assert(functionsNamed(prefixed).length == 0,
            "the refused route must roll the registry entry back by snake name");
    assert(functionsWithSnakeName(snake).length == 0,
            "the rolled-back entry must be gone from the snake-name lookup too");
    McpRoute route;
    assert(lookup(snake, route));
    assert(route.waitLimit == 4321.msecs, "the existing route must never be overwritten");
    assert(route.client.toHash() == other.weakRef.toHash());
    auto owned = requestOwnedToolNames(client.weakRef);
    assert(owned.length == 0, "a refused route must not be owned");
}

@(
        "mcp client actor: a JSON-RPC error to initialize fails the connection with no registry entry and no announce")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();
    auto probe = installAnnouncer(&sys);

    auto server = new FakeMcpServer;
    server.failInitialize = true;
    server.tools = [makeTool("a")];
    auto transport = new InProcessTransport((string line) => server.handle(line));

    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t9_err", transport);
    assert(waitForClientDead(client.weakRef), "the client must stop after a handshake error");

    assert(functionsWithPrefix("mcpc_t9_err__") == 0,
            "a failed handshake must leave no registry entry");
    McpRoute route;
    assert(!lookup("mcpc_t9_err__a", route), "a failed handshake must record no route");
    assert(transport.closed(), "the failed connection must close the transport");
    Thread.sleep(30.msecs);
    assert(probe.count == 1, "a failed connect must not announce");
}

@("mcp client actor: an initialize protocol version mismatch fails the connection with no registry entry and no announce")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();
    auto probe = installAnnouncer(&sys);

    auto server = new FakeMcpServer;
    server.protocolVersion = "2025-03-26";
    server.tools = [makeTool("a")];
    auto transport = new InProcessTransport((string line) => server.handle(line));

    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t9_ver", transport);
    assert(waitForClientDead(client.weakRef), "the client must stop after a version mismatch");

    assert(functionsWithPrefix("mcpc_t9_ver__") == 0,
            "a version mismatch must leave no registry entry");
    McpRoute route;
    assert(!lookup("mcpc_t9_ver__a", route), "a version mismatch must record no route");
    assert(transport.closed(), "the failed connection must close the transport");
    Thread.sleep(30.msecs);
    assert(probe.count == 1, "a version mismatch must not announce");
}

@("mcp client actor: a silent initialize expires the handshake budget and fails the connection")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();
    auto probe = installAnnouncer(&sys);

    auto server = new FakeMcpServer;
    server.silent = true;
    server.tools = [makeTool("a")];
    auto transport = new InProcessTransport((string line) => server.handle(line));

    auto client = sys.spawn!McpClientActor(clientConfig(50.msecs), "mcpc_t9_to", transport);
    assert(waitForClientDead(client.weakRef), "the handshake budget expiry must stop the client");

    assert(functionsWithPrefix("mcpc_t9_to__") == 0, "a budget expiry must leave no registry entry");
    McpRoute route;
    assert(!lookup("mcpc_t9_to__a", route), "a budget expiry must record no route");
    assert(transport.closed(), "the failed connection must close the transport");
    Thread.sleep(30.msecs);
    assert(probe.count == 1, "a budget expiry must not announce");
}

@(
        "mcp client actor: the single handshake budget also covers tools/list, so a silent page fails the connection")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();
    auto probe = installAnnouncer(&sys);

    auto server = new FakeMcpServer;
    server.silentToolsList = true;
    server.tools = [makeTool("a")];
    auto transport = new InProcessTransport((string line) => server.handle(line));

    auto client = sys.spawn!McpClientActor(clientConfig(80.msecs), "mcpc_t9_pgto", transport);
    assert(waitForClientDead(client.weakRef),
            "the handshake budget expiry must stop the client during tools/list");

    auto list = parseJSON(server.received[2]);
    assert(list["method"].str == "tools/list",
            "initialize must have been answered before the budget expired");
    assert(functionsWithPrefix("mcpc_t9_pgto__") == 0,
            "a budget expiry must leave no registry entry");
    McpRoute route;
    assert(!lookup("mcpc_t9_pgto__a", route), "a budget expiry must record no route");
    assert(transport.closed(), "the failed connection must close the transport");
    Thread.sleep(30.msecs);
    assert(probe.count == 1, "a budget expiry must not announce");
}

@(
        "mcp client actor: a transport that closes during the handshake fails the connection with no registry entry")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();
    auto probe = installAnnouncer(&sys);

    InProcessTransport transport;
    transport = new InProcessTransport((string line) {
        auto message = parseJSON(line);
        if (message["method"].str == "initialize") {
            JSONValue result = JSONValue.emptyObject;
            result["protocolVersion"] = mcpProtocolVersion;
            auto reply = resultReply(message["id"], result);
            transport.close();
            return reply;
        }
        return null;
    });

    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t9_closed", transport);
    assert(waitForClientDead(client.weakRef), "a closed transport must fail the connection");

    assert(functionsWithPrefix("mcpc_t9_closed__") == 0,
            "a closed transport must leave no registry entry");
    assert(transport.closed());
    Thread.sleep(30.msecs);
    assert(probe.count == 1, "a closed transport must not announce");
}

version (unittest) {
    // McpClientActor tool calls

    /// Scripted transport for the tool-call tests: written lines are recorded
    /// in `sent`; an optional responder answers at write time; the test pushes
    /// server lines (deferred replies, requests, notifications) itself.
    private final class ScriptedTransport : Transport {
        private Mutex mtx_;
        private string[] sent_;
        private string[] inbox_;
        private string delegate(string) responder_;
        private bool closed_;

        this(string delegate(string) responder = null) {
            responder_ = responder;
            mtx_ = new Mutex;
        }

        string readMessage() {
            synchronized (mtx_) {
                if (closed_ || inbox_.length == 0)
                    throw new EOFException();
                auto line = inbox_[0];
                inbox_ = inbox_[1 .. $];
                return line;
            }
        }

        void writeMessage(string jsonMessage) {
            synchronized (mtx_) {
                if (closed_)
                    return;
                sent_ ~= jsonMessage;
            }
            if (responder_ is null)
                return;
            auto reply = responder_(jsonMessage);
            if (reply !is null)
                push(reply);
        }

        /// Queue one server line for the client to read on its next tick.
        void push(string line) {
            synchronized (mtx_)
                inbox_ ~= line;
        }

        /// A copy of every line the client has written so far.
        string[] sentLines() {
            synchronized (mtx_)
                return sent_.dup;
        }

        void close() {
            synchronized (mtx_) {
                closed_ = true;
                inbox_ = null;
            }
        }

        bool closed() @safe {
            synchronized (mtx_)
                return closed_;
        }

        bool hasData() @safe {
            synchronized (mtx_)
                return !closed_ && inbox_.length > 0;
        }
    }

    private string callResultReply(JSONValue id, string text, bool isError = false) {
        JSONValue block = JSONValue.emptyObject;
        block["type"] = "text";
        block["text"] = text;
        JSONValue result = JSONValue.emptyObject;
        result["content"] = JSONValue([block]);
        if (isError)
            result["isError"] = true;
        return resultReply(id, result);
    }

    private string[] toolsCallLines(const string[] lines) {
        string[] calls;
        foreach (line; lines) {
            auto message = parseJSON(line);
            if (auto method = "method" in message)
                if (method.str == "tools/call")
                    calls ~= line;
        }
        return calls;
    }

    private bool requestToolCall(WeakAddress client, string tool, JSONValue args,
            out ToolCallResult result, Duration wait = 5.seconds) {
        bool got;
        auto scoped = scopedActor;
        try {
            scoped.dynRequest(client, Clock.currTime + wait, "callMcpTool",
                    tool, args).then((ToolCallResult r) { result = r; got = true; });
        } catch (Exception e) {
            // The ScopedActor then-loop throws the target's DownMsg even when
            // the reply handler already captured the result: keep that result.
            return got;
        }
        return got;
    }

    private bool waitForToolsCallCount(ScriptedTransport transport,
            size_t expected, Duration timeout = 5.seconds) {
        auto deadline = MonoTime.currTime + timeout;
        while (MonoTime.currTime < deadline) {
            if (toolsCallLines(transport.sentLines()).length >= expected)
                return true;
            Thread.sleep(1.msecs);
        }
        return toolsCallLines(transport.sentLines()).length >= expected;
    }

    private bool requestTickInterval(WeakAddress client, out long interval) {
        bool got;
        auto scoped = scopedActor;
        try {
            scoped.dynRequest(client, Clock.currTime + 250.msecs, "tickIntervalMs").then(
                    (long value) { interval = value; got = true; });
        } catch (Exception e) {
            return false;
        }
        return got;
    }

    private bool waitForTickInterval(WeakAddress client, long expected, Duration timeout = 5
            .seconds) {
        auto deadline = MonoTime.currTime + timeout;
        while (MonoTime.currTime < deadline) {
            long interval;
            if (requestTickInterval(client, interval) && interval == expected)
                return true;
            Thread.sleep(1.msecs);
        }
        return false;
    }

    private bool requestPendingCallCount(WeakAddress client, out size_t count) {
        bool got;
        auto scoped = scopedActor;
        try {
            scoped.dynRequest(client, Clock.currTime + 250.msecs,
                    "pendingCallCount").then((size_t value) {
                count = value;
                got = true;
            });
        } catch (Exception e) {
            return false;
        }
        return got;
    }

    /// One tool call on its own thread: the test can inspect and answer the
    /// in-flight request; join() is idempotent.
    private final class PendingCallWorker {
        private Thread thread_;
        ToolCallResult result;
        bool got;

        this(WeakAddress client, string tool, JSONValue args) {
            thread_ = new Thread(() {
                got = requestToolCall(client, tool, args, result);
            });
        }

        void start() {
            thread_.start();
        }

        void join() {
            if (thread_ !is null) {
                thread_.join();
                thread_ = null;
            }
        }
    }

    @(
            "mcp client actor: two concurrent tool calls are matched by JSON-RPC id and each caller gets its own result")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();

        auto server = new FakeMcpServer;
        server.tools = [makeTool("alpha"), makeTool("beta")];
        auto transport = new ScriptedTransport((string line) => server.handle(line));
        auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t10_conc", transport);
        immutable alpha = "mcpc_t10_conc__alpha";
        immutable beta = "mcpc_t10_conc__beta";
        scope (exit)
            removeTools([alpha, beta]);
        assert(waitForClientState(client.weakRef, McpClientState.ready),
                "the client must reach ready");

        auto first = new PendingCallWorker(client.weakRef, alpha, parseJSON(`{"n":1}`));
        auto second = new PendingCallWorker(client.weakRef, beta, parseJSON(`{"n":2}`));
        first.start();
        second.start();
        scope (exit) {
            first.join();
            second.join();
        }

        assert(waitForToolsCallCount(transport, 2),
                "both calls must be written while both are in flight");
        auto calls = toolsCallLines(transport.sentLines());
        assert(calls.length == 2);
        // The two worker threads race for the actor, so identify each call by
        // its remote tool name instead of by write order.
        auto firstMsg = parseJSON(calls[0]);
        auto secondMsg = parseJSON(calls[1]);
        bool firstIsAlpha = firstMsg["params"]["name"].str == "alpha";
        assert(firstIsAlpha || firstMsg["params"]["name"].str == "beta",
                "the remote tool name is sent");
        auto callA = firstIsAlpha ? firstMsg : secondMsg;
        auto callB = firstIsAlpha ? secondMsg : firstMsg;
        assert(callA["params"]["name"].str == "alpha", "the remote tool name is sent");
        assert(callB["params"]["name"].str == "beta", "the remote tool name is sent");
        assert(callA["params"]["arguments"]["n"].integer == 1, "the arguments are sent");
        assert(callB["params"]["arguments"]["n"].integer == 2, "the arguments are sent");
        assert(callA["id"].integer != callB["id"].integer, "each call carries its own id");

        // Answer out of order: the later call's id first, then the earlier one.
        transport.push(callResultReply(callB["id"], "beta result"));
        transport.push(callResultReply(callA["id"], "alpha result"));
        first.join();
        second.join();

        assert(first.got && first.result.success && first.result.text == "alpha result",
                "the first caller must receive its own result by id");
        assert(second.got && second.result.success && second.result.text == "beta result",
                "the second caller must receive its own result by id");
    }

    @("mcp client actor: isError and a JSON-RPC error response both deliver success=false")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();

        auto server = new FakeMcpServer;
        server.tools = [makeTool("echoText")];
        auto transport = new ScriptedTransport((string line) => server.handle(line));
        auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t10_map", transport);
        immutable tool = "mcpc_t10_map__echo_text";
        scope (exit)
            removeTools([tool]);
        assert(waitForClientState(client.weakRef, McpClientState.ready),
                "the client must reach ready");

        server.onToolsCall = (JSONValue message) {
            return callResultReply(message["id"], "denied by server", true);
        };
        ToolCallResult r;
        assert(requestToolCall(client.weakRef, tool, JSONValue.emptyObject, r));
        assert(!r.success, "isError must map to success=false");
        assert(r.text == "denied by server", r.text);

        server.onToolsCall = (JSONValue message) {
            return errorReply(message["id"], -32603, "boom");
        };
        assert(requestToolCall(client.weakRef, tool, JSONValue.emptyObject, r));
        assert(!r.success, "a JSON-RPC error response must map to success=false");
        assert(r.text == "error: -32603 boom", r.text);
    }

    @("mcp client actor: an expired tools/call deadline delivers the timeout text, removes the entry and ignores a late response")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();

        auto server = new FakeMcpServer;
        server.tools = [makeTool("alpha")];
        auto transport = new ScriptedTransport((string line) => server.handle(line));
        auto client = sys.spawn!McpClientActor(clientConfig(500.msecs), "mcpc_t10_dl", transport);
        immutable tool = "mcpc_t10_dl__alpha";
        scope (exit)
            removeTools([tool]);
        assert(waitForClientState(client.weakRef, McpClientState.ready),
                "the client must reach ready");

        // No tools/call reply: the call expires at the deadline.
        ToolCallResult r;
        assert(requestToolCall(client.weakRef, tool, JSONValue.emptyObject, r),
                "the expiry must deliver a result");
        assert(!r.success, "an expired call must fail");
        assert(r.text == "Timed out after 500 ms", r.text);

        size_t pending;
        assert(requestPendingCallCount(client.weakRef, pending));
        assert(pending == 0, "the expired entry must be removed");

        // A late response for the expired id is unknown and ignored.
        auto calls = toolsCallLines(transport.sentLines());
        assert(calls.length == 1, "the call must have been written once");
        auto call = parseJSON(calls[0]);
        transport.push(callResultReply(call["id"], "too late"));
        server.onToolsCall = (JSONValue message) {
            return callResultReply(message["id"], "fresh");
        };
        assert(requestToolCall(client.weakRef, tool, JSONValue.emptyObject, r));
        assert(r.success && r.text == "fresh", r.text);
        auto after = toolsCallLines(transport.sentLines());
        assert(after.length == 2, "a second call must be written");
        assert(parseJSON(after[1])["id"].integer > call["id"].integer,
                "a late response must not be matched to a later call");
    }

    @(
            "mcp client actor: a tools/call before the connection is ready fails immediately with the not-connected text")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();

        auto server = new FakeMcpServer;
        server.silent = true;
        server.tools = [makeTool("alpha")];
        auto transport = new ScriptedTransport((string line) => server.handle(line));
        auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t10_nr", transport);
        immutable tool = "mcpc_t10_nr__alpha";
        scope (exit)
            removeTools([tool]);

        auto started = MonoTime.currTime;
        ToolCallResult r;
        assert(requestToolCall(client.weakRef, tool, JSONValue.emptyObject, r),
                "a non-ready call must answer");
        assert(!r.success);
        assert(r.text == "error: MCP client is not connected", r.text);
        assert(MonoTime.currTime - started < 2.seconds, "the failure must not wait");
        assert(server.received.length == 1, "only the initialize line may have been written");
        assert(toolsCallLines(transport.sentLines()).length == 0,
                "a non-ready call must not write tools/call");
    }

    @("mcp client actor: a tools/call that sees the closed transport fails with connection closed and runs the exit path")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();

        // The idle tick and the request race for the closed connection; a
        // tick that wins runs the same exit path, so retry with a fresh
        // client until the callMcpTool branch is the one exercised.
        bool exercised;
        foreach (attempt; 0 .. 8) {
            auto server = new FakeMcpServer;
            server.tools = [makeTool("alpha")];
            auto transport = new ScriptedTransport((string line) => server.handle(line));
            immutable key = "mcpc_t10_gone" ~ attempt.to!string;
            auto client = sys.spawn!McpClientActor(clientConfig(), key, transport);
            immutable tool = key ~ "__alpha";
            scope (exit)
                removeTools([tool]);
            assert(waitForClientState(client.weakRef, McpClientState.ready),
                    "the client must reach ready");

            transport.close();
            ToolCallResult r;
            if (!requestToolCall(client.weakRef, tool, JSONValue.emptyObject, r)) {
                assert(waitForClientDead(client.weakRef),
                        "a tick that won the race must still stop the client");
                continue;
            }
            if (r.text != "connection closed") {
                assert(waitForClientDead(client.weakRef),
                        "a tick that won the race must still stop the client");
                continue;
            }
            exercised = true;
            assert(!r.success);
            assert(toolsCallLines(transport.sentLines()).length == 0,
                    "a closed connection must not write tools/call");
            assert(functionsNamed(tool).length == 0,
                    "the dead connection's exit path must remove the owned tool");
            assert(waitForClientDead(client.weakRef), "the client must stop");
            break;
        }
        assert(exercised, "the callMcpTool dead-connection branch must be exercised");
    }

    @(
            "mcp client actor: non-object arguments are sent as {} and a non-integer or unknown response id is ignored")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();

        auto server = new FakeMcpServer;
        server.tools = [makeTool("alpha")];
        auto transport = new ScriptedTransport((string line) => server.handle(line));
        auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t10_arg", transport);
        immutable tool = "mcpc_t10_arg__alpha";
        scope (exit)
            removeTools([tool]);
        assert(waitForClientState(client.weakRef, McpClientState.ready),
                "the client must reach ready");

        server.onToolsCall = (JSONValue message) {
            return callResultReply(message["id"], "ok");
        };
        ToolCallResult r;
        assert(requestToolCall(client.weakRef, tool, JSONValue("not an object"), r));
        assert(r.success && r.text == "ok", r.text);
        auto calls = toolsCallLines(transport.sentLines());
        assert(calls.length == 1);
        auto first = parseJSON(calls[0]);
        assert(first["params"]["arguments"].type == JSONType.object
                && first["params"]["arguments"].objectNoRef.length == 0,
                "non-object arguments must be sent as {}");

        // Defer the next reply so the call stays pending while the bad ids are
        // pushed: both must be ignored.
        server.onToolsCall = null;
        auto worker = new PendingCallWorker(client.weakRef, tool, JSONValue.emptyObject);
        worker.start();
        scope (exit)
            worker.join();
        assert(waitForToolsCallCount(transport, 2), "the second call must be written");
        auto pendingCall = parseJSON(toolsCallLines(transport.sentLines())[1]);

        transport.push(resultReply(JSONValue("abc"), JSONValue.emptyObject));
        transport.push(resultReply(JSONValue(999), JSONValue.emptyObject));
        Thread.sleep(30.msecs);
        size_t pending;
        assert(requestPendingCallCount(client.weakRef, pending));
        assert(pending == 1, "a non-integer or unknown response id must leave the call pending");

        transport.push(callResultReply(pendingCall["id"], "real"));
        worker.join();
        assert(worker.got && worker.result.success && worker.result.text == "real",
                "the matching response must still be delivered");
    }

    @(
            "mcp client actor: a server request is answered with JSON-RPC error -32601 and a notification is ignored")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();

        auto server = new FakeMcpServer;
        server.tools = [makeTool("alpha")];
        auto transport = new ScriptedTransport((string line) => server.handle(line));
        auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t10_srv", transport);
        immutable tool = "mcpc_t10_srv__alpha";
        scope (exit)
            removeTools([tool]);
        assert(waitForClientState(client.weakRef, McpClientState.ready),
                "the client must reach ready");

        transport.push(`{"jsonrpc":"2.0","id":"srv-1","method":"sampling/createMessage"}`);
        transport.push(`{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}`);

        string answer;
        auto deadline = MonoTime.currTime + 5.seconds;
        while (answer.length == 0 && MonoTime.currTime < deadline) {
            foreach (line; transport.sentLines()) {
                auto message = parseJSON(line);
                if (("method" !in message) && ("error" in message)) {
                    answer = line;
                    break;
                }
            }
            if (answer.length == 0)
                Thread.sleep(1.msecs);
        }
        assert(answer.length != 0, "the server request must be answered");
        auto j = parseJSON(answer);
        assert(j["jsonrpc"].str == "2.0");
        assert(j["id"].str == "srv-1", "the raw request id must be echoed");
        assert(j["error"]["code"].integer == -32601);
        assert(j["error"]["message"].str == "method not found");

        size_t answers;
        foreach (line; transport.sentLines()) {
            auto message = parseJSON(line);
            if ("method" !in message)
                ++answers;
        }
        assert(answers == 1, "the notification must be ignored, not answered");
        assert(waitForClientState(client.weakRef, McpClientState.ready),
                "the connection must stay ready");
    }

    @(
            "mcp client actor: a server request during the handshake is answered with JSON-RPC error -32601")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();

        auto server = new FakeMcpServer;
        server.silent = true;
        auto transport = new ScriptedTransport((string line) => server.handle(line));
        auto client = sys.spawn!McpClientActor(clientConfig(10.seconds), "mcpc_t10_hs", transport);
        immutable tool = "mcpc_t10_hs__alpha";
        scope (exit)
            removeTools([tool]);

        // A server request arrives while initialize is still unanswered.
        transport.push(`{"jsonrpc":"2.0","id":7,"method":"roots/list"}`);

        string answer;
        auto deadline = MonoTime.currTime + 5.seconds;
        while (answer.length == 0 && MonoTime.currTime < deadline) {
            foreach (line; transport.sentLines()) {
                auto message = parseJSON(line);
                if (("method" !in message) && ("error" in message)) {
                    answer = line;
                    break;
                }
            }
            if (answer.length == 0)
                Thread.sleep(1.msecs);
        }
        assert(answer.length != 0, "the handshake state must answer a server request");
        auto j = parseJSON(answer);
        assert(j["jsonrpc"].str == "2.0");
        assert(j["id"].integer == 7, "the raw request id must be echoed");
        assert(j["error"]["code"].integer == -32601);
        assert(j["error"]["message"].str == "method not found");
        assert(waitForClientState(client.weakRef, McpClientState.handshaking),
                "the connection must stay in the handshake");
    }

    @("mcp client actor: the tick is armed at 10 ms while a call is outstanding and at 250 ms when connected and quiet")
    unittest {
        lockRoutingTest();
        scope (exit)
            unlockRoutingTest();

        auto sys = makeSystem;
        scope (exit)
            sys.shutdown();

        auto server = new FakeMcpServer;
        server.tools = [makeTool("alpha")];
        auto transport = new ScriptedTransport((string line) => server.handle(line));
        auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t10_tick", transport);
        immutable tool = "mcpc_t10_tick__alpha";
        scope (exit)
            removeTools([tool]);
        assert(waitForClientState(client.weakRef, McpClientState.ready),
                "the client must reach ready");
        assert(waitForTickInterval(client.weakRef, idleTickMs),
                "a quiet ready connection must tick at the idle interval");

        auto worker = new PendingCallWorker(client.weakRef, tool, JSONValue.emptyObject);
        worker.start();
        scope (exit)
            worker.join();
        assert(waitForToolsCallCount(transport, 1), "the call must be written");
        assert(waitForTickInterval(client.weakRef, busyTickMs),
                "an outstanding call must arm the busy tick");

        transport.push(callResultReply(parseJSON(toolsCallLines(transport.sentLines())[0])["id"],
                "done"));
        worker.join();
        assert(worker.got && worker.result.success && worker.result.text == "done");
        assert(waitForTickInterval(client.weakRef, idleTickMs),
                "a quiet connection must return to the idle tick");
    }

    // McpClientActor child exit, cleanup and shutdown

    /// Unique temp file path for a real-child fixture (removed by the test).
    private string tempMarkerPath(string tag) {
        import std.file : tempDir;
        import std.path : buildPath;
        import std.uuid : randomUUID;

        return buildPath(tempDir, "llmfun_mcpc_t11_" ~ tag ~ "_" ~ randomUUID.toString());
    }

    /// Removes a fixture file when it exists.
    private void removeMarkerFile(string path) {
        import std.file : eraseFile = remove;

        try
            eraseFile(path);
        catch (Exception e) {
        }
    }

    /// Waits until `path` holds non-empty text; false on timeout.
    private bool waitForFileText(string path, out string text, Duration timeout = 5.seconds) {
        import std.file : exists, readText;

        auto deadline = MonoTime.currTime + timeout;
        while (MonoTime.currTime < deadline) {
            if (exists(path)) {
                try {
                    text = readText(path);
                    if (text.length != 0)
                        return true;
                } catch (Exception e) {
                }
            }
            Thread.sleep(1.msecs);
        }
        return false;
    }

    /// True when the pid names a live (non-zombie) process.
    private bool processAlive(int pid) {
        import core.sys.posix.signal : kill;
        import std.file : exists, readText;
        import std.path : buildPath;

        if (kill(pid, 0) != 0)
            return false;
        auto statPath = buildPath("/proc", pid.to!string, "stat");
        if (!exists(statPath))
            return false;
        string stat;
        try
            stat = readText(statPath);
        catch (Exception e)
            return false;
        ptrdiff_t rparen = -1;
        foreach (i, c; stat)
            if (c == ')')
                rparen = cast(ptrdiff_t) i;
        if (rparen < 0 || rparen + 2 >= cast(ptrdiff_t) stat.length)
            return false;
        return stat[rparen + 2] != 'Z';
    }

    private bool waitForProcessGone(int pid, Duration timeout = 2.seconds) {
        auto deadline = MonoTime.currTime + timeout;
        while (processAlive(pid) && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        return !processAlive(pid);
    }

    /// Failure cleanup for a real-child fixture: SIGKILL the recorded pid
    /// and, when it leads one, its process group.
    private void killRecordedPid(int pid) {
        import core.sys.posix.signal : kill, SIGKILL;

        if (pid <= 1)
            return;
        kill(-pid, SIGKILL);
        kill(pid, SIGKILL);
    }

    /// A real-child server config: `sh -c <script>`.
    private McpServerConfig shellConfig(string script, Duration timeout = 10.seconds) {
        return McpServerConfig(command: "sh", args: ["-c", script], tags: [
            "mcp_t11_tag"
        ], timeout: timeout);
    }

}

@("mcp client actor: EOF fails the pending calls with connection closed, removes exactly the owned tools and announces once")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto probe = installAnnouncer(&sys);
    assert(probe.count == 1, "the announcer replay reaches the subscriber");

    // A foreign entry with the same name as one server tool: the server's
    // gamma is refused at registration and must survive the disconnect.
    immutable foreignName = "mcpc_t11_eof__gamma";
    immutable keepName = "mcpc_t11_eof_keep";
    assert(addFunction(RegFunction(name: foreignName, nameSnakeCase: foreignName)));
    assert(addFunction(RegFunction(name: keepName, nameSnakeCase: keepName)));
    scope (exit) {
        removeFunction(foreignName);
        removeFunction(keepName);
    }

    auto server = new FakeMcpServer;
    server.tools = [makeTool("alpha"), makeTool("beta"), makeTool("gamma")];
    auto transport = new ScriptedTransport((string line) => server.handle(line));
    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t11_eof", transport);
    immutable alpha = "mcpc_t11_eof__alpha";
    immutable beta = "mcpc_t11_eof__beta";
    scope (exit)
        removeTools([alpha, beta]);
    assert(waitForClientState(client.weakRef, McpClientState.ready), "the client must reach ready");
    assert(waitForNotices(probe, 2), "a successful connect announces once");
    assert(probe.count == 2, "a successful connect announces exactly once");
    auto owned = requestOwnedToolNames(client.weakRef);
    assert(owned.length == 2, "the colliding gamma must not be owned");
    assert(functionsNamed(alpha).length == 1 && functionsNamed(beta).length == 1);

    // One call in flight when the connection drops.
    server.onToolsCall = null;
    auto worker = new PendingCallWorker(client.weakRef, alpha, JSONValue.emptyObject);
    worker.start();
    scope (exit)
        worker.join();
    assert(waitForToolsCallCount(transport, 1), "the call must be written");

    transport.close();
    worker.join();
    assert(worker.got, "the pending call must be answered");
    assert(!worker.result.success, "a disconnected call must fail");
    assert(worker.result.text == "connection closed", worker.result.text);
    assert(waitForClientDead(client.weakRef), "the client must stop");

    assert(functionsNamed(alpha).length == 0, "an owned tool must be removed");
    assert(functionsNamed(beta).length == 0, "an owned tool must be removed");
    assert(functionsNamed(foreignName).length == 1,
            "a name the connection never owned must survive");
    assert(functionsNamed(keepName).length == 1, "an unrelated tool must survive");
    McpRoute route;
    assert(!lookup(alpha, route), "the owned route must be removed");
    assert(!lookup(beta, route), "the owned route must be removed");
    assert(waitForNotices(probe, 3), "the removal announces once");
    Thread.sleep(50.msecs);
    assert(probe.count == 3, "the removal announces exactly once");
}

@("mcp client actor: stop fails the pending calls with connection closed, removes the owned tools and announces once; a second stop is a no-op")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto probe = installAnnouncer(&sys);
    auto server = new FakeMcpServer;
    server.tools = [makeTool("alpha")];
    auto transport = new ScriptedTransport((string line) => server.handle(line));
    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t11_stop", transport);
    immutable tool = "mcpc_t11_stop__alpha";
    scope (exit)
        removeTools([tool]);
    assert(waitForClientState(client.weakRef, McpClientState.ready), "the client must reach ready");
    assert(waitForNotices(probe, 2), "a successful connect announces once");

    server.onToolsCall = null;
    auto worker = new PendingCallWorker(client.weakRef, tool, JSONValue.emptyObject);
    worker.start();
    scope (exit)
        worker.join();
    assert(waitForToolsCallCount(transport, 1), "the call must be written");

    // Two stops queue up: the second runs after cleanup and must not
    // remove or announce a second time.
    dynSend(client.weakRef, "stop");
    dynSend(client.weakRef, "stop");
    worker.join();
    assert(worker.got, "the pending call must be answered");
    assert(!worker.result.success, "a stopped call must fail");
    assert(worker.result.text == "connection closed", worker.result.text);
    assert(waitForClientDead(client.weakRef), "the client must stop");

    assert(functionsNamed(tool).length == 0, "the owned tool must be removed");
    McpRoute route;
    assert(!lookup(tool, route), "the owned route must be removed");
    assert(waitForNotices(probe, 3), "the removal announces once");
    Thread.sleep(50.msecs);
    assert(probe.count == 3, "a second stop must not announce again");
}

@("mcp client actor: stop followed by a system exit finishes the connection exactly once")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto probe = installAnnouncer(&sys);
    auto server = new FakeMcpServer;
    server.tools = [makeTool("alpha")];
    auto transport = new ScriptedTransport((string line) => server.handle(line));
    auto client = sys.spawn!McpClientActor(clientConfig(), "mcpc_t11_both", transport);
    immutable tool = "mcpc_t11_both__alpha";
    scope (exit)
        removeTools([tool]);
    assert(waitForClientState(client.weakRef, McpClientState.ready), "the client must reach ready");
    assert(waitForNotices(probe, 2), "a successful connect announces once");

    dynSend(client.weakRef, "stop");
    sendExit(client.weakRef, ExitReason.kill);
    assert(waitForClientDead(client.weakRef), "the client must stop");
    assert(functionsNamed(tool).length == 0, "the owned tool must be removed");
    assert(waitForNotices(probe, 3), "the removal announces once");
    Thread.sleep(50.msecs);
    assert(probe.count == 3, "stop plus exit must announce exactly once");
}

@(
        "mcp client actor: stop closes stdin and a child that exits on EOF is reaped through tryWait without a kill")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto marker = tempMarkerPath("eof");
    scope (exit)
        removeMarkerFile(marker);
    auto cfg = shellConfig("cat > /dev/null; echo eof-exit > " ~ marker);
    auto client = sys.spawn!(Config.detached, McpClientActor)(cfg, "mcpc_t11_eofchild");
    Thread.sleep(50.msecs);

    auto started = MonoTime.currTime;
    dynSend(client.weakRef, "stop");
    assert(waitForClientDead(client.weakRef, 3.seconds), "the client must stop");
    auto elapsed = MonoTime.currTime - started;
    assert(elapsed < shutdownBudgetMs.msecs,
            "a child that exits on EOF must finish the stop before the budget");

    string text;
    assert(waitForFileText(marker, text), "the child must exit by itself after stdin EOF (no kill)");
    assert(text.strip == "eof-exit", text);
}

@("mcp client actor: stop kills a child that ignores EOF after the shutdown budget and leaves no process-group survivor")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto pidFile = tempMarkerPath("pid");
    scope (exit)
        removeMarkerFile(pidFile);
    auto cfg = shellConfig("sleep 300 & echo $$ $! > " ~ pidFile ~ "; wait");
    auto client = sys.spawn!(Config.detached, McpClientActor)(cfg, "mcpc_t11_kill");
    string pidText;
    assert(waitForFileText(pidFile, pidText), "the child must write its pids");
    auto parts = pidText.strip.split;
    assert(parts.length == 2, pidText);
    auto shellPid = parts[0].to!int;
    auto sleepPid = parts[1].to!int;
    scope (exit) {
        killRecordedPid(shellPid);
        killRecordedPid(sleepPid);
    }

    auto started = MonoTime.currTime;
    dynSend(client.weakRef, "stop");
    assert(waitForClientDead(client.weakRef, shutdownBudgetMs.msecs + 4.seconds),
            "the client must stop after the shutdown budget");
    auto elapsed = MonoTime.currTime - started;
    assert(elapsed >= 1800.msecs, "the stop must wait the budget before killing");
    assert(elapsed < shutdownBudgetMs.msecs + 3500.msecs,
            "the stop must return within the budget plus a small margin");

    assert(waitForProcessGone(shellPid), "the child must be killed and reaped");
    assert(waitForProcessGone(sleepPid), "the process group must have no survivors");
}

@(
        "mcp client actor: a queued message leaves the stop wait without killing the child and the tick resumes the stop")
unittest {
    lockRoutingTest();
    scope (exit)
        unlockRoutingTest();

    auto sys = makeSystem;
    scope (exit)
        sys.shutdown();

    auto pidFile = tempMarkerPath("pend");
    scope (exit)
        removeMarkerFile(pidFile);
    auto cfg = shellConfig("echo $$ > " ~ pidFile ~ "; sleep 300");
    auto client = sys.spawn!(Config.detached, McpClientActor)(cfg, "mcpc_t11_pend");
    string pidText;
    assert(waitForFileText(pidFile, pidText), "the child must write its pid");
    auto childPid = pidText.strip.to!int;
    scope (exit)
        killRecordedPid(childPid);

    auto started = MonoTime.currTime;
    dynSend(client.weakRef, "stop");
    Thread.sleep(100.msecs); // let the stop handler enter its bounded wait

    // A request queued while the stop handler waits: it is served only if
    // the handler returns to the mailbox instead of waiting out the
    // budget (the request deadline is far below the budget).
    McpClientState state;
    assert(requestClientState(client.weakRef, state),
            "the queued request must be served during the stop wait");
    assert(state == McpClientState.stopping, "the connection must still be stopping");
    assert(processAlive(childPid), "leaving the wait must not kill the child");

    // The re-armed tick resumes the stop: the wait finishes through the
    // same budget and the single finish path without an exit message.
    assert(waitForClientDead(client.weakRef, shutdownBudgetMs.msecs + 2.seconds),
            "the resumed stop must finish the connection");
    assert(waitForProcessGone(childPid), "the resumed stop must kill and reap the child");
    auto elapsed = MonoTime.currTime - started;
    assert(elapsed >= 1800.msecs, "the resumed wait must keep the original stop budget");
}

@(
        "spawnMcpClients spawns one detached client per enabled server without waiting and skips disabled entries")
unittest {
    import std.file : exists;

    auto pool = new TaskPool(2);
    pool.isDaemon = true;
    auto sys = makeSystem(pool);
    scope (exit) {
        sys.shutdown();
        pool.finish(true);
    }

    auto disabledMarker = tempMarkerPath("disabled_spawn");
    scope (exit)
        removeMarkerFile(disabledMarker);

    LlmConfig cfg;
    cfg.mcpServers["mcpc_t13_enabled"] = shellConfig("exec cat > /dev/null");
    cfg.mcpServers["mcpc_t13_disabled"] = shellConfig("echo spawned > " ~ disabledMarker);
    cfg.mcpServers["mcpc_t13_disabled"].enabled = false;

    auto started = MonoTime.currTime;
    auto clients = spawnMcpClients(sys, cfg);
    auto elapsed = MonoTime.currTime - started;

    assert(clients.length == 1, "only the enabled server gets a client actor");
    assert(clients[0].isAlive(), "the enabled server's client actor is alive after the spawn");
    assert(elapsed < 2.seconds, "spawnMcpClients must return without waiting for a handshake");
    assert(functionsWithPrefix("mcpc_t13_enabled__") == 0,
            "a server that never answers contributes no tools");

    stopMcpClients(clients);
    assert(waitForClientDead(clients[0]), "stopMcpClients ends the client actor");
    Thread.sleep(50.msecs);
    assert(!exists(disabledMarker), "a disabled server is never spawned");
}

@("stopMcpClients sends stop to every client and the reaped child leaves no process behind")
unittest {
    auto pool = new TaskPool(2);
    pool.isDaemon = true;
    auto sys = makeSystem(pool);
    scope (exit) {
        sys.shutdown();
        pool.finish(true);
    }

    auto pidFile = tempMarkerPath("stop_pid");
    scope (exit)
        removeMarkerFile(pidFile);

    LlmConfig cfg;
    cfg.mcpServers["mcpc_t13_stop_a"] = shellConfig("echo $$ > " ~ pidFile
            ~ "; exec cat > /dev/null");
    cfg.mcpServers["mcpc_t13_stop_b"] = shellConfig("exec cat > /dev/null");

    auto clients = spawnMcpClients(sys, cfg);
    assert(clients.length == 2, "one client actor per enabled server");

    string pidText;
    assert(waitForFileText(pidFile, pidText), "the server child must start and record its pid");
    auto childPid = pidText.strip.to!int;
    assert(processAlive(childPid), "the server child is alive while its client runs");

    stopMcpClients(clients);
    foreach (client; clients)
        assert(waitForClientDead(client), "stopMcpClients sends stop to every client");
    assert(waitForProcessGone(childPid), "the stopped child is reaped");
}
