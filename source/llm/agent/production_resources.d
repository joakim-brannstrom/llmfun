/// Constructs independent main-agent resources on the agent execution path.
module llm.agent.production_resources;

import std.string : startsWith;
import std.sumtype : SumType, match;
import std.traits : FieldTypeTuple, Unqual, isAssociativeArray, isDynamicArray,
    isInstanceOf, isStaticArray, isSomeString, moduleName;
import std.typecons : Nullable;

import my.actor : WeakAddress;
import my.path : AbsolutePath, Path;

import llm.agent.actor : AgentBootstrap, AgentLocalResources,
    AgentResourceFactory, StandardAgentLocalResources;
import llm.agent.session_controller : ownedSessionSnapshot;
import llm.config : LlmConfig;
import llm.metric.monitor : MetricMonitor;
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
    result.stableResume.session = ownedSessionSnapshot(source.stableResume.session);
    return result;
}

/// Root indices are long-lived process workers, and every other resource is new per AgentActor.
final class StandardAgentResourceFactory : AgentResourceFactory {
    private {
        RagAccessFactory ragFactory_;
        DialogueIndex dialogueIndex;
        ReasoningIndex reasoningIndex;
    }

    this(RagAccessFactory ragFactory, DialogueIndex dialogueIndex = null,
            ReasoningIndex reasoningIndex = null)
    in (ragFactory !is null) {
        ragFactory_ = ragFactory;
        this.dialogueIndex = dialogueIndex;
        this.reasoningIndex = reasoningIndex;
    }

    override RagAccessFactory ragAccessFactory() {
        return ragFactory_;
    }

    override LlmConfig copyConfigOnAgentThread(LlmConfig source) {
        return cloneLlmConfig(source);
    }

    override AgentLocalResources createOnAgentThread(AgentBootstrap bootstrap,
            RagAccess ragAccess, WeakAddress agentAddress) {
        import llm.agent : Agent;
        import llm.skill : makeSkillManager;

        if (ragAccess is null)
            throw new Exception("an owned RAG access is required");

        auto config = cloneLlmConfig(bootstrap.config);
        auto skills = makeSkillManager(config);
        auto monitor = new MetricMonitor(config.dataDir ~ "monitor.jsonl");
        auto agent = new Agent(bootstrap.agentId, config, skills, monitor,
                ragAccess, config.toolFilter.to());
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
        return new StandardAgentLocalResources(agent, config, ragAccess, null, null, null, dialogueIndex,
                reasoningIndex, null, bootstrap.noCwdConfig, bootstrap.agentsMdFile.Path);
    }
}
