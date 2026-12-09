/// Invocation-private RAG, metrics, configuration and stream callback ownership.
module llm.app_agent.pipeline_resources;

import std.file : exists, remove;
import std.path : buildPath;

import llm.agent.protocol : PipelineDisplayGrant;
import llm.app_agent.ui : PipelineMessageSink, PipelineStreamMessageUpdater;
import llm.config : LlmConfig;
import llm.metric.monitor : MetricInvocation, MetricMonitor, ToolCallEvent;
import llm.msgbus.tools : withMsgbusExcluded;
import llm.rag.access : DependentStopPort, OwnedRagAccess, RagAccess,
    RagAccessFactory, ServiceLifetimeRegistry;
import llm.types : IStreamCallback;
import my.filter : ReFilter;
import my.path : Path;

struct PipelineGraphResources {
    LlmConfig config;
    RagAccess rag;
    MetricMonitor monitor;
    ReFilter toolFilter;
    IStreamCallback callback;
}

final class PipelineResources : DependentStopPort {
    private {
        PipelineDisplayGrant grant;
        RagAccessFactory ragFactory;
        ServiceLifetimeRegistry dependents;
        void delegate() stop;
        PipelineMessageSink laneSink;
        OwnedRagAccess ownedRag;
        MetricInvocation metricInvocation;
        PipelineStreamMessageUpdater streamCallback;
        bool registered;
        bool resourcesClosed;
        string dependentId;
    }

    this(PipelineDisplayGrant grant, RagAccessFactory ragFactory,
            ServiceLifetimeRegistry dependents, void delegate() stop, PipelineMessageSink laneSink)
    in (ragFactory !is null)
    in (dependents !is null)
    in (stop !is null)
    in (laneSink !is null) {
        this.grant = grant;
        this.ragFactory = ragFactory;
        this.dependents = dependents;
        this.stop = stop;
        this.laneSink = laneSink;
        dependentId = ("pipeline-" ~ grant.displayId).idup;
    }

    bool open() {
        if (resourcesClosed)
            throw new Exception("pipeline invocation resources are closed");
        if (registered || ownedRag !is null || metricInvocation !is null || streamCallback !is null)
            throw new Exception("pipeline invocation resources were already opened");
        dependents.register(dependentId, this);
        registered = true;
        const dataFile = buildPath(grant.invocationConfig.dataDir.toString,
                "pipeline-" ~ grant.displayId ~ ".jsonl").Path;
        if (dataFile.exists)
            remove(dataFile);
        metricInvocation = new MetricInvocation(dataFile);
        ownedRag = ragFactory.open(dependentId);
        if (ownedRag is null)
            return false;
        streamCallback = new PipelineStreamMessageUpdater(laneSink,
                grant.contextMax, grant.modelDisplay.idup);
        return true;
    }

    PipelineGraphResources graphArguments() {
        if (resourcesClosed || ownedRag is null || metricInvocation is null || streamCallback is null)
            throw new Exception("pipeline invocation resources are unavailable");
        // No pipeline agent is ever granted a bus client, so the ten msgbus tools stay out of its model-facing array and dispatch filter: an agent without a client advertises no msgbus tool.
        return PipelineGraphResources(grant.invocationConfig, ownedRag, metricInvocation.monitor(),
                withMsgbusExcluded(grant.invocationConfig.toolFilter.to()), streamCallback);
    }

    ToolCallEvent[] closeMetricDelta() {
        return metricInvocation is null ? null : metricInvocation.closeAndTakeDelta();
    }

    string close(string error = null) {
        if (resourcesClosed)
            return null;
        resourcesClosed = true;
        closeMetricDelta();
        streamCallback = null;
        laneSink = null;
        if (ownedRag !is null) {
            try
                ownedRag.close();
            catch (Exception e)
                appendCloseError(error, "RAG close failed: " ~ e.msg);
            ownedRag = null;
        }
        if (registered) {
            try
                dependents.recordStopped(dependentId, error);
            catch (Exception e)
                appendCloseError(error, "dependent close failed: " ~ e.msg);
            registered = false;
        }
        stop = null;
        return error;
    }

    bool closed() const @safe nothrow {
        return resourcesClosed;
    }

    override void requestStop(string shutdownId) {
        if (stop !is null)
            stop();
    }

    private static void appendCloseError(ref string error, string addition) {
        if (error.length != 0)
            error ~= "; ";
        error ~= addition.idup;
    }
}
