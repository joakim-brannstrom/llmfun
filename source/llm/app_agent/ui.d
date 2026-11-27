/// UI plumbing for the shell: the UiMessenger sink bridge (notices, status,
/// session list, drop chips), the bounded TUI channel sink and the pipeline
/// lane/console renderers. The main view is the agent view receiver's; this
/// module never mirrors agent state.
module llm.app_agent.ui;

import std.algorithm : filter;
import std.array : empty;
import std.conv : text;
import std.json : JSONType, JSONValue, parseJSON;
import std.stdio : writeln;
import std.sumtype : match;

import llm.types : ServerStat, StreamMessage, StreamToolCall, IStreamCallback,
    IStepEventEmitter, IRunDoneEmitter, IRunStartEmitter, ProcessResult;
import llm.tui;
public import llm.ui.typed : ToolFlags, TypedEmitContext, contentBlockId,
    kToolBlockFlags, makeBlockData, queryBatchId, reasoningBlockId, responseBatchId;
import llmfun_tui;
import my.path : Path;
import my.actor.channel : Channel;
import my.actor.mailbox : TypedAddress;
import llm.chat : MessageTime, NoProcessingTime, Message, ToolMessage,
    ToolResponse, VisionMessage;
import llm.utility : summarizeToolCallArguments;

/// One-way sink for agent->TUI messages. Abstracts where TUI traffic goes so
/// the agent can target a live TUI actor (channel), the console (one-shot),
/// or a recording buffer (tests) without the call sites changing.
interface TuiSink {
    bool isActive();
    void ready();
    void busy();
    void terminate();
    void runtimeStatus(UiRuntimeStatus status);
    void logFile(bool useFile);
    void sessionList(UiSessionItem[] items);
    void blockUpsert(UiBlockData block);
    void dropChipReport(UiDropReport report);
}

/// Production sink: each call is one checked message on the TUI actor's
/// Channel (the app spawns the actor and hands its address in here).
class TuiChannelSink : TuiSink {
    private Channel!TUICommands ch;

    this(TypedAddress!TextUserInterfaceActor addr) {
        // Send-only channel: self is null (every TUICommands method is void).
        ch = Channel!TUICommands(addr, null);
    }

    override bool isActive() {
        return true;
    }

    override void ready() {
        ch.uiAgentReady();
    }

    override void busy() {
        ch.uiAgentBusy();
    }

    override void terminate() {
        ch.uiTerminate();
    }

    override void runtimeStatus(UiRuntimeStatus status) {
        ch.uiMsg(status);
    }

    override void logFile(bool useFile) {
        ch.uiMsg(UiLogFile(useFile));
    }

    override void blockUpsert(UiBlockData block) {
        ch.uiMsg(UiBlockUpsert(block));
    }

    override void sessionList(UiSessionItem[] items) {
        ch.uiMsg(UiSessionList(items));
    }

    override void dropChipReport(UiDropReport report) {
        ch.uiMsg(report);
    }
}

/// Blocked sink: no UI is attached, so every ordinary message is dropped.
/// One-shot output is rendered from its own closed run, never from here.
class TuiBlockedSink : TuiSink {
    override bool isActive() {
        return false;
    }

    override void ready() {
    }

    override void busy() {
    }

    override void terminate() {
    }

    override void runtimeStatus(UiRuntimeStatus status) {
    }

    override void logFile(bool useFile) {
    }

    override void sessionList(UiSessionItem[] items) {
    }

    override void blockUpsert(UiBlockData block) {
    }

    override void dropChipReport(UiDropReport report) {
    }
}

/// Test sink: records every call so tests can assert what the agent sent to
/// the TUI without a live UI thread.
class TuiRecordingSink : TuiSink {
    struct Call {
        string kind;
        string payload; // best-effort summary of the arguments
    }

    Call[] calls;

    /// sessionList snapshots in call order; items are copied at record time so later store mutations cannot leak into the recording.
    UiSessionItem[][] sessionLists;

    int countOf(string kind) const {
        int n;
        foreach (c; calls)
            if (c.kind == kind)
                n++;
        return n;
    }

    /// The last Notice block body or "" when no notice was sent.
    string lastNoticeBody() {
        foreach_reverse (b; blockUpserts)
            if (b.kind == TuiBlockKind_Notice)
                return b.body;
        return null;
    }

    UiSessionItem[] lastSessionList() {
        return sessionLists.length == 0 ? null : sessionLists[sessionLists.length - 1];
    }

    private void record(string kind, string payload = "") {
        calls ~= Call(kind, payload);
    }

    override bool isActive() {
        return true;
    }

    override void ready() {
        record("ready");
    }

    override void busy() {
        record("busy");
    }

    override void terminate() {
        record("terminate");
    }

    override void runtimeStatus(UiRuntimeStatus status) {
        record("runtimeStatus", status.detail);
    }

    override void logFile(bool useFile) {
        record("logFile", useFile ? "on" : "off");
    }

    override void sessionList(UiSessionItem[] items) {
        auto copy = new UiSessionItem[items.length];
        foreach (i, ref const it; items)
            copy[i] = it;
        sessionLists ~= copy;
        record("sessionList", "n=" ~ items.length.text);
    }

    override void dropChipReport(UiDropReport report) {
        record("dropChipReport",
                report.chipId.text ~ " state " ~ report.state.text ~ " " ~ report.display);
    }

    /// blockUpsert payloads in call order (copied at record time).
    UiBlockData[] blockUpserts;

    override void blockUpsert(UiBlockData block) {
        blockUpserts ~= block;
        record("blockUpsert", block.id);
    }
}

interface PipelineMessageSink {
    void pipelineStreamChatMessage(string agentId, string content, string thinking, string role,
            double tokensPerSecond, string currentTool, long contextUsed,
            long contextMax, long batch);
    void pipelineStreamDone(string agentId);
    void pipelineAgentStart(string agentId, string task);
    void pipelineClear();
    void pipelineToolCall(string agentId, string name, string arguments, string id, long batch);
    void pipelineToolResult(string agentId, string name, int ok, string text, long batch);
}

/// Message bridge between the agent and the TUI: a thin wrapper over a
/// TuiSink. The destination of the traffic is chosen by the injected sink
/// (channel for the actor, console for one-shot, recording for tests).
class UiMessenger {
    TuiSink sink;

    this(TuiSink s) {
        sink = s;
    }

    bool isActive() {
        return sink.isActive();
    }

    void ready() {
        sink.ready();
    }

    void busy() {
        sink.busy();
    }

    void terminate() {
        sink.terminate();
    }

    void runtimeStatus(UiRuntimeStatus status) {
        sink.runtimeStatus(status);
    }

    void logFile(bool useFile) {
        sink.logFile(useFile);
    }

    void sessionList(UiSessionItem[] items) {
        sink.sessionList(items);
    }

    void blockUpsert(UiBlockData block) {
        sink.blockUpsert(block);
    }

    void dropChipReport(UiDropReport report) {
        sink.dropChipReport(report);
    }
}

/// Cut a tool payload to the wire cap: D is the producer, so the C side
/// never sees an unbounded string. A cut ends with `...`, and backs off to a
/// code-point boundary first: a byte-level cut can split a UTF-8 sequence, and
/// the garbage glyph ImGui then renders at the cut is worse than a byte or two
/// less of payload.
private string truncatedForWire(string payload) {
    if (payload.length <= 1000)
        return payload;
    size_t end = 1000;
    while (end > 0 && (payload[end] & 0xC0) == 0x80)
        --end;
    return payload[0 .. end] ~ "...";
}

// TODO: use getValue instead
/// Read `obj[key]` if it is a JSON string, null otherwise
package string jsonStringAt(const JSONValue obj, string key) {
    if (obj.type != JSONType.object)
        return null;
    auto v = key in obj;
    if (v is null || v.type != JSONType.string)
        return null;
    return v.str;
}

/// Send every tool call in a ToolMessage's `toolCalls` JSON as its own structured
/// message. Entries without a usable `function.name` are skipped.
private void emitToolCallsFromJson(PipelineMessageSink uiMsg, string agentId,
        const JSONValue toolCalls, long batch) {
    if (toolCalls.type != JSONType.array)
        return;
    foreach (entry; toolCalls.array) {
        if (entry.type != JSONType.object)
            continue;
        auto fn = "function" in entry;
        if (fn is null || fn.type != JSONType.object)
            continue;
        auto name = jsonStringAt(*fn, "name");
        if (name.empty)
            continue;
        uiMsg.pipelineToolCall(agentId, name, truncatedForWire(jsonStringAt(*fn,
                "arguments")), jsonStringAt(entry, "id"), batch);
    }
}

/// The per-step emitter: walk one completed step's chat in order and send
/// each tool call and tool result as its own structured message, beside the streamed
/// content instead of spliced into it. Tool messages and tool responses carry the
/// traffic; finish reasons are never consulted. `batch` is the index of the
/// response the step belongs to: the step always follows that response's
/// stream-done, so the emitter's traffic groups under the batch whose stream
/// the drill-down just saw. This is the pipeline's UI seam: the pipeline knows
/// only IStepEventEmitter, and this function supplies the UI knowledge.
void emitStepToolEvents(PipelineMessageSink uiMsg, string agentId, ProcessResult result, long batch) {
    foreach (ref msg; result.chat) {
        msg.match!((ToolMessage tool) {
            emitToolCallsFromJson(uiMsg, agentId, tool.toolCalls, batch);
        }, (ToolResponse resp) {
            uiMsg.pipelineToolResult(agentId, resp.toolName, resp.success()
                ? 1 : 0, truncatedForWire(resp.content), batch);
        }, (Message _) {}, (VisionMessage _) {});
    }
}

/// Forwards streaming pipeline output to the TUI (per-agent messages).
class PipelineStreamMessageUpdater : IStreamCallback, IStepEventEmitter,
    IRunStartEmitter, IRunDoneEmitter {
        PipelineMessageSink uiMsg;
        long contextSize;
        string modelName;
        string agentId;

        /// 0-based index of the batch whose stream is live: one LLM response of
        /// the lane's run, counted on stream-done and reset by run-done -
        /// the run is the boundary on both ends, so every run counts from 0 again
        /// . The payloads carry it so the C++ derives no step numbering of its own.
        long batchIndex;

        this(PipelineMessageSink messenger, long contextSize, string modelName)
        in (messenger !is null, "PipelineMessageSink must not be null") {
            this.uiMsg = messenger;
            this.contextSize = contextSize;
            this.modelName = modelName;
        }

        override void messageUpdate(StreamMessage msg, StreamToolCall[] tools, ServerStat stat) {
            string content = msg.content;

            uiMsg.pipelineStreamChatMessage(agentId: agentId, content: content, thinking: msg.reasoning, role: msg
                    .role, tokensPerSecond: stat.predictedPerSecond, currentTool: tools.empty
                    ? null : tools[$ - 1].toolName,
                    contextUsed: stat.context, contextMax: contextSize, batch: batchIndex);
        }

        override void streamMessageDone() {
            ++batchIndex;
        }

        override void runDone() {
            uiMsg.pipelineStreamDone(agentId);
            batchIndex = 0;
        }

        override void runStart(string task) {
            uiMsg.pipelineAgentStart(agentId, task);
        }

        override void stepEvent(ProcessResult result) {
            // The step follows the batch's stream-done (the agent's loop calls step
            // after process returns), so the finished batch is the one below the
            // counter - the batch whose stream the drill-down just saw.
            emitStepToolEvents(uiMsg, agentId, result, batchIndex - 1);
        }

        override void setId(string id) {
            agentId = id;
        }

        override IStreamCallback clone() {
            return new PipelineStreamMessageUpdater(uiMsg, contextSize, modelName);
        }
    }

package bool blockDisplayable(UiBlockData b) {
    if (b.kind != TuiBlockKind_Tool)
        return true;
    // Pending/Running exist only on the live path. The console prints a
    // call's line only once its result arrived (Ok/Failed) or the turn
    // ended (Cancelled), so an un-merged live call renders nothing yet.
    if (b.status == TuiBlockStatus_Pending || b.status == TuiBlockStatus_Running)
        return false;
    return (b.flags & TuiBlockFlag_Hidden) == 0;
}

/// The one-shot console rebuilt over typed events: a small accumulator
/// with one method per typed event, each returning the lines that event
/// produces.
package final class ConsoleFormatter {
    private string pendingThinking;
    private string pendingContent;
    private string pendingContentMeta;
    private string currentBatchKey;
    private UiBlockData[] pendingTools; // insertion order, upsert-merged by id
    private bool[long] seenTurns;
    private bool echoArmed;

    string[] onTurnUpsert(UiTurnData t) {
        string[] lines;
        if (t.state == TuiTurnState_Running && (t.id in seenTurns) is null) {
            seenTurns[t.id] = true;
            echoArmed = true; // the next query block echoes the raw text
            return lines;
        }
        // Done / Interrupted / a re-upsert: the turn's displayable tail is
        // complete, so flush whatever batch is pending.
        return flushPending();
    }

    string[] onBlockUpsert(UiBlockData b) {
        return handleBlock(b);
    }

    private string[] handleBlock(UiBlockData b) {
        if (!blockDisplayable(b))
            return null;
        string[] lines;
        if (b.kind == TuiBlockKind_Notice) {
            lines ~= b.body;
            return lines;
        }
        if (b.kind == TuiBlockKind_Answer) {
            lines ~= flushHead();
            lines ~= b.body;
            lines ~= flushResults();
            return lines;
        }
        if (b.kind == TuiBlockKind_Prose && b.meta == "user") {
            // The query echo is the raw text, once per turn.
            if (echoArmed) {
                lines ~= b.body;
                echoArmed = false;
            }
            return lines;
        }
        // Response-batch blocks: a new batch flushes the previous one.
        if (b.batchId != currentBatchKey) {
            lines ~= flushPending();
            currentBatchKey = b.batchId;
        }
        if (b.kind == TuiBlockKind_Reasoning)
            pendingThinking = "Thinking: " ~ b.body;
        else if (b.kind == TuiBlockKind_Prose) {
            pendingContent = b.body;
            pendingContentMeta = b.meta;
        } else
            upsertTool(b);
        return lines;
    }

    private string[] flushPending() {
        return flushHead() ~ flushResults();
    }

    /// The batch's thinking and content lines, then the tool-call line; does
    /// not touch the result lines (the answer block flushes them after
    /// itself, see handleBlock).
    private string[] flushHead() {
        import std.array : join;

        string[] lines;
        if (!pendingThinking.empty) {
            lines ~= pendingThinking;
            pendingThinking = null;
        }
        if (!pendingContent.empty)
            lines ~= pendingContentMeta ~ ": " ~ pendingContent;
        pendingContent = null;
        pendingContentMeta = null;
        bool anyVisible;
        foreach (t; pendingTools)
            if (blockDisplayable(t))
                anyVisible = true;
        if (anyVisible) {
            string[] bodies;
            foreach (t; pendingTools)
                if (blockDisplayable(t))
                    bodies ~= t.title ~ "(" ~ t.body ~ ")";
            lines ~= "tool call: " ~ bodies.join("\n");
        }
        return lines;
    }

    /// The batch's tool-result lines (visible calls with Ok/Failed status),
    /// then the pending state is cleared.
    private string[] flushResults() {
        string[] lines;
        foreach (t; pendingTools)
            if (t.status == TuiBlockStatus_Ok || t.status == TuiBlockStatus_Failed)
                lines ~= "tool result " ~ (t.status == TuiBlockStatus_Ok
                        ? "✅" : "❌") ~ ": " ~ t.title ~ " " ~ t.meta;
        pendingTools = null;
        currentBatchKey = null;
        return lines;
    }

    private void upsertTool(UiBlockData b) {
        foreach (i, ref t; pendingTools)
            if (t.id == b.id) {
                pendingTools[i] = b;
                return;
            }
        pendingTools ~= b;
    }
}
