module llm.agent.production_resources_tests;

version (unittest) {
    import core.time : dur;
    import std.sumtype : match;
    import std.typecons : nullable;

    import llm.agent.actor : AgentBootstrap;
    import llm.agent.production_resources;
    import llm.config;
    import llm.environment.config;
    import my.path : Path;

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
        source.sandboxConfig.defaultOptions["mount"] = [
            "original mount", "--flag"
        ];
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
        assert(copiedConfig.codeModels[0].nudges.get()
                .keepReasoning.softNudges == ["original nudge"]);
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
}
