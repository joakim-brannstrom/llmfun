/// Constructs independent main-agent resources on the agent execution path.
module llm.agent.production_resources;

import std.string : startsWith;
import std.sumtype : SumType, match;
import std.traits : FieldTypeTuple, Unqual, isAssociativeArray, isDynamicArray,
    isInstanceOf, isStaticArray, isSomeString, moduleName;
import std.typecons : Nullable;

import my.actor : WeakAddress;
import my.path : AbsolutePath, Path;

import llm.agent : Agent;
import llm.agent.actor : AgentBootstrap, AgentLocalResources,
    AgentResourceFactory, StandardAgentLocalResources;
import llm.config : LlmConfig;
import llm.metric.monitor : MetricMonitor;
import llm.msgbus.client : MessageBusClient;
import llm.msgbus.tools : withMsgbusExcluded;
import llm.msgbus.types : ClientToken;
import llm.rag.access : RagAccess, RagAccessFactory;
import llm.rag.dialogue_index : DialogueIndex;
import llm.rag.reasoning_index : ReasoningIndex;

private T ownedConfigValue(T)(T source) {
    alias U = Unqual!T;
    U normalized = cast(U) source;
    static if (is(U == Path)) {
        return cast(T) Path(source.value);
    } else static if (is(U == AbsolutePath)) {
        return cast(T) AbsolutePath(source.toString);
    } else static if (is(U == string)) {
        return cast(T) normalized;
    } else static if (isSomeString!U) {
        return cast(T) source.idup;
    } else static if (isDynamicArray!U && __traits(compiles, {
            U value;
            if (value.length)
                value[0] = value[0];
        })) {
        U result = normalized.dup;
        foreach (index, value; normalized)
            result[index] = ownedConfigValue(value);
        return cast(T) result;
    } else static if (isStaticArray!U) {
        U result;
        foreach (index, value; normalized)
            result[index] = ownedConfigValue(value);
        return cast(T) result;
    } else static if (isAssociativeArray!U) {
        U result;
        foreach (key, value; normalized)
            result[ownedConfigValue(key)] = ownedConfigValue(value);
        return cast(T) result;
    } else static if (isInstanceOf!(Nullable, U)) {
        return cast(T)(normalized.isNull ? U.init : U(ownedConfigValue(normalized.get())));
    } else static if (isInstanceOf!(SumType, U)) {
        return cast(T) match!((value) => U(ownedConfigValue(value)))(normalized);
    } else static if (is(U == struct) && moduleName!U.startsWith("llm.")) {
        U result;
        foreach (index, type; FieldTypeTuple!U)
            result.tupleof[index] = ownedConfigValue(normalized.tupleof[index]);
        return cast(T) result;
    } else {
        return cast(T) normalized;
    }
}

LlmConfig cloneLlmConfig(LlmConfig source) {
    return ownedConfigValue(source);
}

AgentBootstrap cloneAgentBootstrap(AgentBootstrap source) {
    AgentBootstrap result = source;
    result.config = cloneLlmConfig(source.config);
    return result;
}

/// The agent and the local resources one `createOnAgentThread` call builds.
/// Package-visible so the tool-visibility contract can be pinned on the agent the production path actually builds: the resources own it privately.
package struct BuiltAgentResources {
    Agent agent;
    StandardAgentLocalResources resources;
}

/// Root indices are long-lived process workers, and every other resource is new per AgentActor.
final class StandardAgentResourceFactory : AgentResourceFactory {
    private {
        RagAccessFactory ragFactory_;
        DialogueIndex dialogueIndex;
        ReasoningIndex reasoningIndex;
        WeakAddress busActor;
        ClientToken busToken;
    }

    this(RagAccessFactory ragFactory, DialogueIndex dialogueIndex = null, ReasoningIndex reasoningIndex = null,
            WeakAddress busActor = WeakAddress.init, ClientToken busToken = ClientToken.init)
    in (ragFactory !is null) {
        ragFactory_ = ragFactory;
        this.dialogueIndex = dialogueIndex;
        this.reasoningIndex = reasoningIndex;
        this.busActor = busActor;
        this.busToken = busToken;
    }

    override RagAccessFactory ragAccessFactory() {
        return ragFactory_;
    }

    override LlmConfig copyConfigOnAgentThread(LlmConfig source) {
        return cloneLlmConfig(source);
    }

    override AgentLocalResources createOnAgentThread(AgentBootstrap bootstrap,
            RagAccess ragAccess, WeakAddress agentAddress) {
        return buildOnAgentThread(bootstrap, ragAccess).resources;
    }

    /// Builds the agent and its owned local resources on the agent's thread.
    /// Params:
    ///   bootstrap = the agent bootstrap (id, config, session, prompt options).
    ///   ragAccess = the owned RAG access the agent queries. Never null.
    /// Returns: the built agent and its resources. The bus address and root token are the visibility switch for the ten `msgbus_*` tools: with no bus they are excluded through the same per-agent `toolFilter` that gates advertising and dispatch, and with a bus the one client the agent owns is bound on the tool context as the port the tools call and the attach handle.
    package BuiltAgentResources buildOnAgentThread(AgentBootstrap bootstrap, RagAccess ragAccess) {
        import llm.skill : makeSkillManager;

        if (ragAccess is null)
            throw new Exception("an owned RAG access is required");

        auto config = cloneLlmConfig(bootstrap.config);
        auto skills = makeSkillManager(config);
        auto monitor = new MetricMonitor(config.dataDir ~ "monitor.jsonl");
        const hasBus = !busActor.empty && busToken.valid();
        auto toolFilter = config.toolFilter.to();
        if (!hasBus) {
            toolFilter = withMsgbusExcluded(toolFilter);
        }
        auto agent = new Agent(bootstrap.agentId, config, skills, monitor, ragAccess, toolFilter);
        if (hasBus) {
            auto client = new MessageBusClient(busActor, busToken);
            agent.toolContext().setMsgbusClient(client);
            agent.toolContext().setMsgbusControl(client);
        }
        if (dialogueIndex !is null) {
            agent.addCompressionCheckpointListener(&dialogueIndex.onCheckpoint);
            agent.toolContext().setDialogueIndex(dialogueIndex);
        }
        if (reasoningIndex !is null) {
            agent.addCompressionCheckpointListener(&reasoningIndex.onCheckpoint);
            agent.toolContext().setReasoningIndex(reasoningIndex);
        }
        agent.setSystemPrompt(config.getPrompt(skillManager: skills,
                promptName: config.agentPrompt, addSkills: true));
        auto resources = new StandardAgentLocalResources(agent, config, ragAccess, null, null, null, dialogueIndex,
                reasoningIndex, null, bootstrap.noCwdConfig, bootstrap.agentsMdFile.Path);
        return BuiltAgentResources(agent, resources);
    }
}
