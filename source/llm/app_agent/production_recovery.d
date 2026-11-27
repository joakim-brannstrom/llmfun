/// Production composition for one independent recovery AgentActor.
module llm.app_agent.production_recovery;

import llm.agent.actor : AgentActor, AgentResourceFactory;
import llm.agent.production_resources : StandardAgentResourceFactory, cloneAgentBootstrap;
import llm.app_agent.pipeline_invocation : ActorPipelineControlPort;
import llm.app_agent.recovery_supervisor;
import llm.app_agent.session_port_adapter : SessionPortAdapter;
import llm.rag.access : RagAccessFactory;
import llm.rag.dialogue_index : DialogueIndex;
import llm.rag.reasoning_index : ReasoningIndex;
import my.actor : System, WeakAddress;

final class ProductionRecoveryReplacementFactory : RecoveryReplacementFactory {
    private {
        System* sys;
        WeakAddress supervisor;
        RagAccessFactory ragFactory;
        ActorPipelineControlPort delegate() preparePipeline;
        DialogueIndex delegate() dialogueIndex;
        ReasoningIndex delegate() reasoningIndex;
        AgentResourceFactory injectedResources;
    }

    this(System* sys, WeakAddress supervisor, RagAccessFactory ragFactory,
            ActorPipelineControlPort delegate() preparePipeline = null,
            DialogueIndex delegate() dialogueIndex = null, ReasoningIndex delegate() reasoningIndex = null,
            AgentResourceFactory injectedResources = null)
    in (sys !is null && ragFactory !is null) {
        this.sys = sys;
        this.supervisor = supervisor;
        this.ragFactory = ragFactory;
        this.preparePipeline = preparePipeline;
        this.dialogueIndex = dialogueIndex;
        this.reasoningIndex = reasoningIndex;
        this.injectedResources = injectedResources;
    }

    override RecoveryReplacement spawn(RecoveryReplacementRequest request) {
        if (request.services is null || request.services.ragFactory() !is ragFactory)
            throw new Exception("replacement requires the same live composed RAG root");
        ActorPipelineControlPort pipelineControl;
        if (preparePipeline !is null) {
            pipelineControl = preparePipeline();
            if (pipelineControl is null)
                throw new Exception("replacement pipeline preparation returned no control port");
        }
        auto bootstrap = cloneAgentBootstrap(request.bootstrap);
        AgentResourceFactory resources = injectedResources;
        if (resources is null) {
            resources = new StandardAgentResourceFactory(ragFactory, dialogueIndex is null
                    ? null : dialogueIndex(), reasoningIndex is null ? null : reasoningIndex());
        } else if (resources.ragAccessFactory() !is ragFactory) {
            throw new Exception("replacement resources require the same live composed RAG root");
        }
        auto sessions = new SessionPortAdapter(bootstrap.config.chatDir);
        auto actor = sys.spawn!AgentActor(resources, sessions, bootstrap,
                supervisor, pipelineControl);
        return RecoveryReplacement(actor.weakRef, bootstrap.agentId, 0, request.attempt);
    }
}
