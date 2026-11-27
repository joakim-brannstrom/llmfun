/// Application-independent values exchanged between agent projections and UI receivers.
module llm.ui.types;

import llm.session : SessionId;
import my.path : Path;

struct UiInitHistory {
    string[] queries;
}

/// The UI's phase vocabulary, mirrored from the C side's `model::Phase`
/// (`cpp_tui/model/status_chips.h`).
enum TuiPhase {
    idle = 0,
    thinking = 1,
    tooling = 2,
    writing = 3,
    waiting = 4,
    error = 5,
    offline = 6,
}

/// The run's status as data: the four facts the now bar's chips show, plus phase and step. The
/// C++ side formats the numbers and never parses them back. Sender contract (the ABI's,
/// `tui_api.h`): send at or below 20 Hz per render tick, once when a turn starts work, once at a
/// request boundary after a swallowed window, always at turn end. `phase == offline` also drives
/// the offline card and composer, and a capacity or rate of `0` means *absence*, never a guess.
struct UiRuntimeStatus {
    int phase = TuiPhase.idle;
    /// The current step: a tool name while tooling, one line.
    string detail;
    /// The model context's used/total tokens and the threshold the agent's
    /// `needCompression` compares the used count with.
    long contextUsed;
    long contextMax;
    long compactAt;
    /// Generated tokens per second; `0` while none is known.
    double tokensPerSecond;
    /// The model display name, `"none"` when no model is configured.
    string model = "none";
}

struct UiLogFile {
    bool useFile;
}

struct UiTerminate {
}

struct UiAgentBusy {
}

struct UiAgentReady {
}

struct UiPipelineStreamChatMessage {
    string agentId;
    string content;
    string thinking;
    string role;
    double tokensPerSecond;
    string currentTool;
    long contextUsed;
    long contextMax;
    long batch;
}

struct UiPipelineStreamDone {
    string agentId;
}

struct UiPipelineAgentStart {
    string agentId;
    /// The task the node was invoked with
    string task;
}

struct UiPipelineToolCall {
    string agentId;
    string name;
    string arguments;
    string id;
    long batch;
}

struct UiPipelineToolResult {
    string agentId;
    string name;
    int ok;
    string text;
    long batch;
}

struct UiPipelineClear {
}

// Session sidebar snapshot (D -> UI): full ordered list of sessions.
//
// `flags` bit 0 = a run is in flight, bit 1 = the user
// pinned the session.
struct UiSessionItem {
    SessionId id;
    string title;
    string preview;
    size_t messageCount;
    bool isActive;
    long updatedAtMs; // SessionMeta.updatedAt (unix seconds) * 1000; 0 = unknown
    int flags;
}

struct UiSessionList {
    UiSessionItem[] items;
}

// One dropped-attachment chip outcome (agent -> UI)
struct UiDropReport {
    long chipId;
    int state; // TuiChipStatus_*
    Path finalPath;
    string display;
}

// One turn of the typed thread store.
struct UiTurnData {
    long id; // persisted turnId (0 = unstamped)
    int state; // TuiTurnState_*
    int messageCount; // informational: LLM messages the turn covers
}

// One block of the typed thread store.
struct UiBlockData {
    long turnId;
    string id; // tool callId | "answer" | "query" | "content#<n>" | ...
    string batchId; // "<turnId>#<batchIndex>" (per-response groups); "<turnId>#q" for query/vision/notice
    string title; // tool block: tool name
    string meta; // tool block: result summary
    string body; // display body
    long durationMs;
    long tokensIn;
    long tokensOut;
    int kind; // TuiBlockKind_*
    int status; // TuiBlockStatus_*
    int flags; // TuiBlockFlags bits
    string[] resultKeys;
    string[] resultValues;
    string resultRaw;
    uint resultCount; // informational: the sender's pair count (== resultKeys.length when set)
    uint resultMore; // pairs past the sender's cap, 0 when under
}

struct UiTurnUpsert {
    UiTurnData turn;
}

struct UiBlockUpsert {
    UiBlockData block;
}

struct UiTurnRemove {
    long turnId;
}

@("neutral runtime values retain their wire defaults")
unittest {
    import std.math : isNaN;

    UiRuntimeStatus status;
    assert(status.phase == TuiPhase.idle);
    assert(status.contextUsed == 0 && status.contextMax == 0 && status.compactAt == 0);
    assert(status.tokensPerSecond.isNaN);
    assert(status.model == "none");

    UiBlockData block;
    assert(block.resultCount == 0 && block.resultMore == 0);
    assert(block.resultKeys is null && block.resultValues is null);
}
