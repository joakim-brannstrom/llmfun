module llm.agent.production_resources_tests;

version (unittest) {
    import core.time : dur;
    import std.algorithm : canFind;
    import std.json : JSONValue, parseJSON;
    import std.string : startsWith;
    import std.sumtype : match;
    import std.typecons : nullable;

    import llm.agent : makeAgentTestConfig;
    import llm.agent.actor : AgentBootstrap;
    import llm.agent.production_resources;
    import llm.config;
    import llm.environment.config;
    import llm.msgbus.client : MessageBusClient;
    import llm.msgbus.tools : withMsgbusExcluded;
    import llm.msgbus.types : ClientToken;
    import llm.rag.access : OwnedRagAccess, RagAccessFactory;
    import llm.rag.rag : RAG;
    import llm.test_util : TestArea, TestEmbedder, testArea;
    import llm.tool_call : executeFunc;
    import my.actor : WeakAddress, scopedActor;
    import my.path : Path;

    // The tests below pin the bus -> tool-visibility wiring: the factory's bus wiring (actor address + token) is the only switch that decides whether the ten `msgbus_*` tools reach the model-facing array and the dispatch filter.

    /// The factory config the agent is built from: the shipped prompt dir and a per-test data dir so no monitor file is shared between runs.
    private LlmConfig factoryConfig(TestArea area) {
        auto config = makeAgentTestConfig("llmfun/config/prompt");
        config.dataDir = Path(area.workArea.toString);
        return config;
    }

    /// A throwaway owned RAG access: the factory requires one and these tests never query it.
    private OwnedRagAccess openProbeRag(TestArea area) {
        return new OwnedRagAccess(new RAG(new TestEmbedder,
                RagDatabaseConfig(Path(area.workArea.toString) ~ "factory-probe.sqlite3",
                "factory probe"), null));
    }

    private StandardAgentResourceFactory newFactory(WeakAddress busActor = WeakAddress.init,
            ClientToken busToken = ClientToken.init) {
        return new StandardAgentResourceFactory(new RagAccessFactory(() => null),
                null, null, busActor, busToken);
    }

    private AgentBootstrap factoryBootstrap(LlmConfig config) {
        AgentBootstrap bootstrap;
        bootstrap.agentId = "factory-probe";
        bootstrap.config = config;
        return bootstrap;
    }

    private string[] advertisedToolNames(JSONValue[] tools) {
        string[] names;
        foreach (tool; tools)
            names ~= tool["function"]["name"].str;
        return names;
    }
}

@("recovery bootstrap deep-copies mutable configuration indirections")
unittest {
    LlmConfig source;
    CodeModelConfig model;
    model.display = "original model";
    model.modelName = "model";
    NudgeConfig nudges;
    nudges.keepReasoning.softNudges = ["original nudge"];
    model.nudges = nullable(nudges);
    source.codeModels = [model];
    source.promptDir = ["original prompt".Path];
    source.hiddenTools = ["first tool"];
    source.ragSecondary["secondary"] = [
        RagDatabaseConfig("original database".Path, "original description")
    ];
    source.sandboxConfig.defaultOptions["mount"] = ["original mount", "--flag"];
    HostConfig host;
    host.envVars["MODE"] = "original mode";
    source.sandboxConfig.executionEnvironments ~= EnvironmentBackend("host",
            "original backend", ["shell"], false, dur!"seconds"(1),
            EnvironmentConfig(host), 1, 3);

    AgentBootstrap bootstrap;
    bootstrap.agentId = "main";
    bootstrap.initialSession.sessionId = "original session";
    bootstrap.initialSession.absolutePath = "/original/session.json";
    bootstrap.agentsMdFile = "original agents";
    bootstrap.config = source;
    auto copy = cloneAgentBootstrap(bootstrap);
    bootstrap.agentId = "next";
    bootstrap.initialSession.sessionId = "next";
    source.codeModels[0].display = "changed model";
    source.codeModels[0].nudges.get().keepReasoning.softNudges[0] = "changed nudge";
    source.promptDir[0] = "changed prompt".Path;
    source.hiddenTools[0] = "changed tool";
    source.ragSecondary["secondary"][0].description = "changed description";
    source.sandboxConfig.defaultOptions["mount"][0] = "changed mount";
    host.envVars["MODE"] = "changed mode";
    source.sandboxConfig.executionEnvironments[0].description = "changed backend";
    source.sandboxConfig.executionEnvironments[0].config = EnvironmentConfig(host);

    assert(copy.agentId == "main");
    assert(copy.initialSession.sessionId == "original session");
    auto copiedConfig = copy.config;
    assert(copiedConfig.codeModels[0].display == "original model");
    assert(copiedConfig.codeModels[0].nudges.get().keepReasoning.softNudges == [
        "original nudge"
    ]);
    assert(copiedConfig.promptDir[0] == "original prompt");
    assert(copiedConfig.hiddenTools == ["first tool"]);
    assert(copiedConfig.ragSecondary["secondary"][0].description == "original description");
    assert(copiedConfig.sandboxConfig.defaultOptions["mount"] == [
        "original mount", "--flag"
    ]);
    assert(copiedConfig.sandboxConfig.executionEnvironments[0].description == "original backend");
    auto environment = copiedConfig.sandboxConfig.executionEnvironments[0].config;
    assert(match!((HostConfig value) => value.envVars["MODE"] == "original mode",
            _ => false)(environment));
    assert(copy.config.codeModels.ptr !is source.codeModels.ptr);
    assert(copy.config.hiddenTools.ptr !is source.hiddenTools.ptr);
}

@("a client-less factory advertises no msgbus tool under the default tool broker config")
unittest {
    auto area = testArea("factory_b3_no_client");
    scope (exit)
        area.cleanup();
    auto config = factoryConfig(area);
    assert(!config.toolBroker.enabled, "the shipped default is the kill-switch path");
    auto owner = openProbeRag(area);
    scope (exit)
        owner.close();

    auto built = newFactory().buildOnAgentThread(factoryBootstrap(config), owner);

    auto names = advertisedToolNames(built.agent.tools);
    assert(names.length > 0, "the agent still advertises the other tools");
    foreach (name; names)
        assert(!name.startsWith("msgbus"),
                "no msgbus tool may be advertised without a client: " ~ name);
    assert(built.agent.toolContext().msgbusClient() is null);
    assert(built.agent.toolContext().msgbusControl() is null);
}

@(
        "half the bus wiring (address without token, token without address) builds no client and hides the tools")
unittest {
    auto area = testArea("factory_b3_partial_bus");
    scope (exit)
        area.cleanup();
    auto config = factoryConfig(area);
    auto busActor = scopedActor;

    auto addressOnlyOwner = openProbeRag(area);
    scope (exit)
        addressOnlyOwner.close();
    auto addressOnly = newFactory(busActor.address(), ClientToken.init).buildOnAgentThread(
            factoryBootstrap(config), addressOnlyOwner);
    assert(addressOnly.agent.toolContext().msgbusClient() is null,
            "an address without a token builds no client");
    assert(addressOnly.agent.toolContext().msgbusControl() is null, "and no control handle");
    foreach (name; advertisedToolNames(addressOnly.agent.tools))
        assert(!name.startsWith("msgbus"), "no msgbus tool is advertised without a token: " ~ name);

    auto tokenOnlyOwner = openProbeRag(area);
    scope (exit)
        tokenOnlyOwner.close();
    auto tokenOnly = newFactory(WeakAddress.init, ClientToken(7)).buildOnAgentThread(
            factoryBootstrap(config), tokenOnlyOwner);
    assert(tokenOnly.agent.toolContext().msgbusClient() is null,
            "a token without an address builds no client");
    assert(tokenOnly.agent.toolContext().msgbusControl() is null, "and no control handle");
    foreach (name; advertisedToolNames(tokenOnly.agent.tools))
        assert(!name.startsWith("msgbus"),
                "no msgbus tool is advertised without an address: " ~ name);
}

@("the pool itself excludes the msgbus tools while the tool broker is enabled")
unittest {
    auto area = testArea("factory_b3_broker_enabled");
    scope (exit)
        area.cleanup();
    auto config = factoryConfig(area);
    config.toolBroker.enabled = true;
    auto owner = openProbeRag(area);
    scope (exit)
        owner.close();

    auto built = newFactory().buildOnAgentThread(factoryBootstrap(config), owner);

    assert(built.agent.toolCtx.brokerEnabled, "the broker path is the one being pinned");
    assert(built.agent.toolCtx.pool.length > 0, "the pool is built from the registry");
    foreach (f; built.agent.toolCtx.pool)
        assert(!f.name.startsWith("msgbus"), "the pool itself excludes the bus tools: " ~ f.name);
    foreach (name; advertisedToolNames(built.agent.tools))
        assert(!name.startsWith("msgbus"),
                "the broker-selected model array excludes the bus tools: " ~ name);
    // The broker's default config has no groups and no hiddenTags, so the rest of the pool stays visible: the assertion above is not vacuous.
    assert(built.agent.tools.length > 0, "the visible pool tools stay advertised");
}

@("a factory given the bus actor address and root token advertises the ten bus tools "
        ~ "and binds one client as port and control")
unittest {
    auto area = testArea("factory_b3_live_client");
    scope (exit)
        area.cleanup();
    auto config = factoryConfig(area);
    auto owner = openProbeRag(area);
    scope (exit)
        owner.close();

    auto busActor = scopedActor;
    auto built = newFactory(busActor.address(), ClientToken(7)).buildOnAgentThread(
            factoryBootstrap(config), owner);

    auto names = advertisedToolNames(built.agent.tools);
    foreach (name; [
        "msgbus_send", "msgbus_publish", "msgbus_ask", "msgbus_reply",
        "msgbus_create_topic", "msgbus_unsubscribe", "msgbus_topics",
        "msgbus_wake", "msgbus_pause_all", "msgbus_resume_all"
    ])
        assert(names.canFind(name), "a bus-configured agent advertises " ~ name);
    auto port = built.agent.toolContext().msgbusClient();
    auto control = built.agent.toolContext().msgbusControl();
    assert(port !is null, "the factory built a client for the bus");
    auto portObject = cast(Object) port;
    assert(cast(Object) control is portObject,
            "the factory built one client and bound the same object as port and control");
    auto client = cast(MessageBusClient) port;
    assert(client !is null && client.token() == ClientToken(7),
            "the client presents the token the factory was given");
}

@(
        "dispatch: the client-less filter refuses msgbus_send and the bare filter reaches the no-bus refusal")
unittest {
    auto area = testArea("factory_b3_dispatch");
    scope (exit)
        area.cleanup();
    auto config = factoryConfig(area);
    auto owner = openProbeRag(area);
    scope (exit)
        owner.close();

    auto built = newFactory().buildOnAgentThread(factoryBootstrap(config), owner);
    auto args = parseJSON(`{"agentId": "w-1", "data": {}}`);

    auto refused = executeFunc(built.agent.toolContext(), "msgbus_send", args,
            withMsgbusExcluded(config.toolFilter.to()));
    assert(!refused.success);
    assert(refused.msg == "error: tool 'msgbus_send' is not available to this agent", refused.msg);

    auto reached = executeFunc(built.agent.toolContext(), "msgbus_send", args,
            config.toolFilter.to());
    assert(!reached.success);
    assert(reached.msg == "error: not_permitted: this agent has no message bus in this session",
            "the filter is a call-path lever, not a missing handler: " ~ reached.msg);
}

@("a user toolFilter.exclude stays in force after withMsgbusExcluded appends to it")
unittest {
    auto area = testArea("factory_b3_user_filter");
    scope (exit)
        area.cleanup();
    auto config = factoryConfig(area);
    config.toolFilter.exclude = ["^grep"];
    auto owner = openProbeRag(area);
    scope (exit)
        owner.close();

    auto built = newFactory().buildOnAgentThread(factoryBootstrap(config), owner);
    auto names = advertisedToolNames(built.agent.tools);

    assert(!names.canFind("grep_files"), "the caller's ^grep exclusion still hides grep_files");
    foreach (name; names)
        assert(!name.startsWith("msgbus"), "the helper appends, so msgbus stays hidden: " ~ name);
    assert(names.length > 0, "the rest of the registry is still advertised");
}

@("the one-shot factory shape builds a client-less agent with no msgbus tool and no client")
unittest {
    auto area = testArea("factory_oneshot_shape");
    scope (exit)
        area.cleanup();
    auto config = factoryConfig(area);
    auto owner = openProbeRag(area);
    scope (exit)
        owner.close();

    // Exactly the one-shot call site: only the RAG factory is given.
    auto factory = new StandardAgentResourceFactory(new RagAccessFactory(() => null));
    auto built = factory.buildOnAgentThread(factoryBootstrap(config), owner);

    assert(built.agent.toolContext().msgbusClient() is null);
    foreach (name; advertisedToolNames(built.agent.tools))
        assert(!name.startsWith("msgbus"), "one-shot has no bus: " ~ name);

    // The public entry point the actor calls carries the same construction.
    auto resources = factory.createOnAgentThread(factoryBootstrap(config), owner, WeakAddress.init);
    assert(resources !is null, "createOnAgentThread still returns the local resources");
}

@("the resources' counters seam publishes the production monitor's msgbus_counters event")
unittest {
    import std.algorithm : filter;
    import std.array : array, empty;
    import std.conv : text;
    import std.file : readText;
    import std.json : parseJSON;
    import std.string : splitLines;

    import llm.msgbus.types : BusCounters, BusError;

    auto area = testArea("factory_task21_counters");
    scope (exit)
        area.cleanup();
    auto config = factoryConfig(area);
    auto owner = openProbeRag(area);
    scope (exit)
        owner.close();

    auto built = newFactory().buildOnAgentThread(factoryBootstrap(config), owner);

    // The seam the agent actor's arrivals go through: one call is one `MetricMonitor` event on the production monitor, named for the agent.
    BusCounters counters;
    counters.sends = 2;
    counters.refusals[BusError.would_deadlock] = 1;
    built.resources.publishBusCounters(counters);

    const lines = readText((config.dataDir ~ "monitor.jsonl").toString).splitLines.filter!(
            a => !a.empty).array;
    assert(lines.length == 1, "one arrival is one monitor event: " ~ lines.length.text);
    const back = parseJSON(lines[0]);
    assert(back["event"].str == "msgbus_counters", "the production path names the event");
    assert(back["agentName"].str == built.agent.name,
            "and the agent's name: " ~ back["agentName"].str);
    assert(back["sends"].integer == 2, "the counters are the arrival's");
    assert(back["refusals"]["would_deadlock"].integer == 1, "and the refusals ride too");
}
