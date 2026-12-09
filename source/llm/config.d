module llm.config;

import logger = std.logger;
import core.time : Duration, msecs, seconds;
import std.algorithm : filter, map, sort, among;
import std.array : array, empty, appender, join;
import std.conv : to, text;
import std.datetime : Clock;
import std.file : readText, exists, mkdirRecurse, rename, rmdirRecurse, thisExePath, isDir;
import std.format : format;
import std.functional : toDelegate;
import std.json : JSONValue, JSONType, parseJSON, JSONOptions;
import std.path : dirName, isAbsolute;
import std.string : toLower, startsWith, indexOf;
import std.sumtype : SumType, match;
import std.typecons : Nullable;

import my.filter : ReFilter;
import my.path;

import llm.query : RequestConfig;
import llm.skill : SkillManager;
import llm.environment.config : EnvironmentBackend, ExecutionConfigState, loadExecutionBackends;
import llm.yaml : loadYamlValue;
import llm.mcp_client.naming : isValidServerKey;
public import llm.common.embedder;
public import llm.common.config;

immutable ProgramName = "llmfun";

/// The application version reported in telemetry payloads
enum appVersion = "1.0.0";

// AGENTS.md prompt payload handed to the composer.
// payload empty (or whitespace-only) = no AGENTS.md treatment (no injection, no instruction).
// ragTopic empty = no pointer instruction (ragIndex=false, or full-text treatment).
struct AgentsMdPrompt {
    string payload; /// summary OR verbatim text (see AgentMdState.summary)
    string ragTopic; /// exact RAG topic name (agent_md_<8-hex>); empty = no pointer
}

// RAG instruction with exact topic name to use when retrieving the full AGENTS.md source.
private string composeAgentMdRagPointer(string topic) @safe pure {
    return "For detailed explanations, architecture justifications, or lengthy code "
        ~ "examples, query your RAG knowledge base for topic `"
        ~ topic ~ "`; however, you must obey the summarized rules listed above at all times.";
}

struct RagDatabaseConfig {
    Path path;
    string description;
    bool inMemory;
}

enum PathCategory {
    read,
    write
}

/// One include/exclude regex pair, shared by every config block that filters
/// paths or subjects (`toolLimits.filesystem`, `startLocation.filter`).
struct CategoryFilter {
    string[] include;
    string[] exclude;
}

struct FilesystemLimits {
    CategoryFilter read;
    CategoryFilter write;
}

struct ToolLimits {
    long readFileMaxLines = 20;
    long editFileMaxLines = 80;
    long maxDirEntries = 50;
    long grepMaxResults = 1000;
    long maxSummaryLength = 200;
    long maxTopicLength = 100;
    long maxTopK = 20;
    long maxArgLength = 200;
    long queryFtl5Mode = 0; // 0: full mode, 1: limited ftl5

    // Raw YAML data ONLY - the generic applyConfig walk touches a member
    // only when its exact name is a YAML key.
    FilesystemLimits filesystem;

    // Compiled runtime holder - NOT parsed from YAML
    FilesystemFilterRuntime filesystemFilterRuntime;
}

/// Raw YAML data plus the compiled holder for the start-location preflight.
/// Shaped like `ToolLimits`: `filter` is the YAML-visible member.
/// Changing `filter` after startup requires `buildStartLocationFilterRuntime`
/// again: `filterRuntime` is a compiled snapshot and stays disabled otherwise.
struct StartLocationLimits {
    CategoryFilter filter;

    // Compiled runtime holder - NOT parsed from YAML
    StartLocationFilterRuntime filterRuntime;
}

struct RagConfig {
    /// Sliding window overlap as percentage (0-99).
    /// 50 means each chunk overlaps 50% with the previous one.
    /// Must be in range [0, 99]. Value of 100 would cause infinite loop.
    long windowOverlapPercent = 50;

    long nBatch;

    long maxChunksPerTopic;

    /// SQLite busy_timeout in milliseconds
    long busyTimeoutMs = 500;

    /// The busy_timeout as a Duration, for the type-safe database APIs.
    Duration busyTimeout() const @safe {
        return busyTimeoutMs.msecs;
    }

    /// Write counter threshold that arms the one-shot startup auto-optimize check
    long autoOptimizeThreshold = 100;

    /// How many minutes after startup the one-shot auto-optimize check inspects
    /// the write counter against the threshold.
    long autoOptimizeCheckIntervalMin = 15;

    /// MMR (maximal marginal relevance) lambda applied to the vector-side KNN pool at query time.
    /// 1.0 disables MMR - the query SQL and bindings are then byte-identical to the plain ranking.
    /// Lower values trade pure relevance for diversity inside the vec0 KNN.
    double mmrLambda = 1.0;

    invariant {
        assert(windowOverlapPercent >= 0 && windowOverlapPercent <= 99,
                "windowOverlapPercent must be in range [0, 99], got "
                ~ windowOverlapPercent.to!string);
        assert(busyTimeoutMs >= 0, "busyTimeoutMs must be >= 0, got " ~ busyTimeoutMs.to!string);
        assert(autoOptimizeThreshold >= 0,
                "autoOptimizeThreshold must be >= 0, got " ~ autoOptimizeThreshold.to!string);
        assert(autoOptimizeCheckIntervalMin >= 1,
                "autoOptimizeCheckIntervalMin must be >= 1, got "
                ~ autoOptimizeCheckIntervalMin.to!string);
        assert(mmrLambda > 0.0 && mmrLambda <= 1.0,
                "mmrLambda must be in (0.0, 1.0], got " ~ mmrLambda.to!string);
    }
}

@("RagConfig busyTimeoutMs parses from YAML and rejects a negative value")
unittest {
    import std.algorithm : canFind;
    import std.conv : to;
    import std.exception : collectException;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("rag_busytimeout");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
ragConfig:
  busyTimeoutMs: 1234
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.ragConfig.busyTimeoutMs == 1234,
            "parse must accept 1234, got " ~ conf.ragConfig.busyTimeoutMs.to!string);
    assert(conf.busyTimeout.total!"msecs" == 1234, "the accessor must convert to 1234 ms");
    assert(!collectException(validateConfig(conf)), "busyTimeoutMs 1234 must validate");

    string yamlNeg = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
ragConfig:
  busyTimeoutMs: -1
`;
    // A negative value fails validation: validateConfig throws for it.
    File(tmpFile, "w").write(yamlNeg);
    auto confNeg = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    bool threw;
    string msg;
    try {
        validateConfig(confNeg);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for busyTimeoutMs < 0");
    assert(canFind(msg, "busyTimeoutMs"), "unexpected error message: " ~ msg);
}

@("RagConfig auto-optimize entries parse from YAML and reject out-of-range values")
unittest {
    import std.algorithm : canFind;
    import std.conv : to;
    import std.exception : collectException;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("rag_autooptimize_cfg");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
ragConfig:
  autoOptimizeThreshold: 250
  autoOptimizeCheckIntervalMin: 5
  mmrLambda: 0.3
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.ragConfig.autoOptimizeThreshold == 250,
            "parse must accept 250, got " ~ conf.ragConfig.autoOptimizeThreshold.to!string);
    assert(conf.ragConfig.autoOptimizeCheckIntervalMin == 5,
            "parse must accept 5, got " ~ conf.ragConfig.autoOptimizeCheckIntervalMin.to!string);
    assert(conf.ragConfig.mmrLambda == 0.3,
            "parse must accept 0.3, got " ~ conf.ragConfig.mmrLambda.to!string);
    assert(!collectException(validateConfig(conf)), "defaults in range must validate");

    string yamlNeg = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
ragConfig:
  autoOptimizeThreshold: -1
`;
    // A negative threshold fails validation: validateConfig throws for it.
    File(tmpFile, "w").write(yamlNeg);
    auto confNeg = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    bool threw;
    string msg;
    try {
        validateConfig(confNeg);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for autoOptimizeThreshold < 0");
    assert(canFind(msg, "autoOptimizeThreshold"), "unexpected error message: " ~ msg);

    string yamlZeroInterval = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
ragConfig:
  autoOptimizeCheckIntervalMin: 0
`;
    // A zero check interval fails validation: validateConfig throws for it.
    File(tmpFile, "w").write(yamlZeroInterval);
    auto confZero = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    threw = false;
    try {
        validateConfig(confZero);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for autoOptimizeCheckIntervalMin < 1");
    assert(canFind(msg, "autoOptimizeCheckIntervalMin"), "unexpected error message: " ~ msg);

    string yamlMmrHigh = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
ragConfig:
  mmrLambda: 1.5
`;
    // An mmrLambda above 1 fails validation: validateConfig throws for it.
    File(tmpFile, "w").write(yamlMmrHigh);
    auto confMmr = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    threw = false;
    try {
        validateConfig(confMmr);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for mmrLambda > 1");
    assert(canFind(msg, "mmrLambda"), "unexpected error message: " ~ msg);

    string yamlMmrZero = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
ragConfig:
  mmrLambda: 0.0
`;
    // A zero mmrLambda fails validation: validateConfig throws for it.
    File(tmpFile, "w").write(yamlMmrZero);
    auto confMmrZero = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    threw = false;
    try {
        validateConfig(confMmrZero);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for mmrLambda <= 0");
    assert(canFind(msg, "mmrLambda"), "unexpected error message: " ~ msg);
}

@("RagConfig mmrLambda invariant rejects out-of-range values")
unittest {
    import core.exception : AssertError;
    import std.exception : assertThrown, collectException;

    // D struct invariants are NOT checked on construction; they run when entering
    // public members, so trigger them through the busyTimeout() accessor.
    auto bad1 = RagConfig(mmrLambda: 0.0);
    assertThrown!AssertError(bad1.busyTimeout(), "invariant must reject mmrLambda <= 0");
    auto bad2 = RagConfig(mmrLambda: -0.5);
    assertThrown!AssertError(bad2.busyTimeout(), "invariant must reject mmrLambda < 0");
    auto bad3 = RagConfig(mmrLambda: 1.5);
    assertThrown!AssertError(bad3.busyTimeout(), "invariant must reject mmrLambda > 1");
    auto ok1 = RagConfig(mmrLambda: 0.25);
    assert(!collectException(ok1.busyTimeout()), "0.25 must pass the invariant");
    auto ok2 = RagConfig(mmrLambda: 1.0);
    assert(!collectException(ok2.busyTimeout()), "1.0 must pass the invariant");
}

struct SandboxConfig {
    /// Default container options as tag -> CLI arguments map.
    /// Keys are logical group names (e.g., "security", "network", "mounts").
    /// Values are arrays of CLI arguments flattened into the command line.
    string[][string] defaultOptions;

    /// Maximum output bytes per stream (stdout/stderr)
    long maxOutputBytes = 1_048_576;

    /// Path to system execution environments config file (relative to config directory).
    /// Loaded as layer 1; user file entries override system entries with the same tag.
    string systemExecutionEnvironmentsFile;

    /// Path to user execution environments config file (relative to config directory).
    /// Loaded as layer 2; entries with the same tag override system entries.
    string userExecutionEnvironmentsFile;

    /// Execution environments (loaded from the configured environments file at startup).
    EnvironmentBackend[] executionEnvironments;

    /// Loading state of the execution environments config.
    ExecutionConfigState executionConfigState = ExecutionConfigState.notConfigured;

    invariant {
        assert(maxOutputBytes > 0, i"maxOutputBytes must be positive, got $(maxOutputBytes)".text);
    }
}

struct TuiConfig {
    /// Maximum TUI width in terminal columns. 0 = unlimited (default).
    /// Valid values: 0 or [40, 10000] (40 = C++ MIN_TERMINAL_WIDTH; 10000
    /// caps the long->int conversion at the C API boundary).
    long maxWidth = 0;

    /// Idle park timeout in ms: what a blocking render pass waits when
    /// nothing happened in it. Only the idle cadence depends on it; input
    /// latency is unaffected (the wait wakes early on events). Effective idle
    /// cycle = the newFrame wait (~17 ms) + this park + the render time.
    /// 0 = the C++ default 16 ms (the ~30 fps design cap). Valid values:
    /// 0 or [4, 1000] (~40 fps to ~1 fps idle); e.g. 75 lands a
    /// software-GL box near 10 fps idle.
    long idleParkMs = 100;
    /// Font files for the GUI profile's glyph fallback chain. fonts[0] is the primary
    /// face; the rest merge into it in order, the embedded Roboto always merges last,
    /// absent or empty = the builtin chain. Magic words (@{llmfun}, @{llmfun_workarea})
    /// expand in resolvePaths; at most maxFontChainEntries entries (validateConfig);
    /// paths are not existence-checked - a dangling path is a load-time skip (stderr).
    string[] fonts;
}

enum maxFontChainEntries = 8;

enum NudgeKind {
    keepReasoning,
    recovery
}

public immutable DefaultCompressionNudge = "NUDGE_COMPRESSION.md";

struct EscalationConfig {
    /// Soft-phase nudge files resolved through promptDir. Empty = kind default.
    string[] softNudges;
    /// Soft strikes before the hard phase. 0 = skip soft phase.
    long softStrikes = 2;
    /// Hard-phase nudge files. Empty = kind default.
    string[] hardNudges;
    /// Hard strikes before the turn fails. 0 = unlimited (backstop governs).
    long hardStrikes = 1;
    /// Master switch for the kind's ladder. False = no nudge, counter untouched, files not loaded (turn ends via backstops).
    bool enabled = true;
}

struct CompressionNudgeConfig {
    /// Gates the one-shot compression nudge. False = no nudge at any usage, template not loaded (the 90% forced point is not gated).
    bool enabled = true;
    /// Fraction of the context window that triggers the one-shot nudge.
    double threshold = 0.8;
    string prompt; // empty = shipped default file
}

struct FeedbackNudgeConfig {
    /// Gates the tool-call feedback warning. False = no warnings; intervalSecs/minToolCalls ignored.
    bool enabled = true;
    long intervalSecs = 900;
    long minToolCalls = 50;
}

struct NudgeConfig {
    EscalationConfig keepReasoning; // default files differ per kind:
    EscalationConfig recovery; // resolved by defaultNudgeFiles(kind)
    CompressionNudgeConfig compression;
    FeedbackNudgeConfig feedback;
}

/// Kind -> shipped default file names (config/prompt/):
///   keepReasoning: soft NUDGE_KEEP_REASONING_SOFT.md  hard NUDGE_KEEP_REASONING_HARD.md
///   recovery:      soft NUDGE_RECOVERY_SOFT.md        hard NUDGE_RECOVERY_HARD.md
string[] defaultNudgeFiles(NudgeKind kind, bool hard) @safe pure {
    final switch (kind) with (NudgeKind) {
    case keepReasoning:
        return hard ? ["NUDGE_KEEP_REASONING_HARD.md"] : [
            "NUDGE_KEEP_REASONING_SOFT.md"
        ];
    case recovery:
        return hard ? ["NUDGE_RECOVERY_HARD.md"] : ["NUDGE_RECOVERY_SOFT.md"];
    }
}

/// Facilities accepted by telemetry.syslog.facility (POSIX-safe set).
/// Values are the POSIX facility codes so the sink can cast them
/// straight into openlog.
enum SyslogFacility {
    user = 1 << 3,
    daemon = 3 << 3,
    local0 = 16 << 3,
    local1 = 17 << 3,
    local2 = 18 << 3,
    local3 = 19 << 3,
    local4 = 20 << 3,
    local5 = 21 << 3,
    local6 = 22 << 3,
    local7 = 23 << 3,
}

struct SyslogTelemetryConfig {
    bool enabled = false;
    /// Ident handed to openlog; prefixes every record. Must not be
    /// empty while enabled (an empty ident makes records
    /// unattributable).
    string ident = "llmfun";
    SyslogFacility facility = SyslogFacility.user;
    /// Remote syslog collector address, e.g. "192.168.1.22" or "::1".
    /// Empty selects the local libc syslog.
    string address;
    /// Remote collector port, only meaningful with a non-empty address.
    long port = 514;
}

struct TelemetryConfig {
    SyslogTelemetryConfig syslog;
}

struct DragDropConverter {
    string[] extensions;
    string[] command;
}

struct DragDropRagSyncConfig {
    /// Feature gate for the background drop->RAG indexing actor.
    bool enabled = true;
    /// Per-file size cap in KiB; larger files are skipped (and logged).
    long maxFileKb = 10240;
    /// Max files indexed per sweep tick
    long batchFiles = 256;
}

struct DragDropConfig {
    string destination = "dropped";
    string conversionTimeout = "10 minutes";
    DragDropRagSyncConfig ragSync;
    DragDropConverter[] converters;
}

struct LlmConfig {
    Path dataDir = ProgramName ~ "/data";

    /// LLM saves memories to this area, persisted between runs.
    Path[] memoryArea;

    bool noMemory;

    Path[] promptDir;

    Path chatDir;
    /// Directory holding per-session dialogue RAG databases.
    /// Defaults to <dataDir>/dialogue (see resolvePaths).
    Path dialogueDir;
    /// Active chat session id (stored in state.json; empty = none).
    string activeChatSessionId;
    /// Chat session ids the user pinned (stored in state.json; a file without
    /// the key loads an empty set). Invalid ids are filtered out on load -
    /// a malformed entry never aborts startup.
    string[] pinnedChatSessions;

    Path[] skillPathsUser;
    Path[] skillPathsSystem;
    long maxManifestSkills = 200;
    long maxAlwaysApplyTokens = 4000;
    bool disableSkills = false;

    Path uiInitFile;

    RagDatabaseConfig ragPrimary = RagDatabaseConfig((ProgramName ~ "/data/rag.sqlite3").Path,
            "Recent project source code, documentation and files added with tools loadFileToRAG, loadContentToRAG");
    RagDatabaseConfig[][string] ragSecondary;

    void resolvePaths(bool cwdConfig) {
        import my.resource;
        import my.optional;

        AbsolutePath[] prioConfCwdDirs = configSearch(ProgramName);
        if (cwdConfig) {
            prioConfCwdDirs = AbsolutePath(ProgramName ~ "/config") ~ prioConfCwdDirs;
        }

        // Use only the cwd and the closest directory: a user who creates the
        // "memory" directory on purpose in the llmfun directory wants all
        // memories there, not in any other writable memory directory.
        if (memoryArea.empty) {
            if (cwdConfig)
                memoryArea ~= (ProgramName ~ "/data/memory").Path;
            dataSearch(ProgramName).resolve("memory".Path).match!((ResourceFile a) {
                memoryArea ~= a.get;
            }, (_) {});
        } else {
            memoryArea = memoryArea.map!(a => replaceMagicWord(a,
                    workArea.AbsolutePath).Path).array;
        }

        if (promptDir.empty) {
            promptDir = prioConfCwdDirs.map!(a => cast(Path)(a ~ "prompt")).array;
        } else {
            promptDir = promptDir.map!(a => replaceMagicWord(a, workArea.AbsolutePath).Path).array;
        }
        tui.fonts = tui.fonts.map!(a => replaceMagicWord(a, workArea.AbsolutePath)).array;

        bool skillsFromDataSearch;
        if (skillPathsSystem.empty) {
            if (cwdConfig)
                skillPathsSystem ~= (ProgramName ~ "/skills").Path;
            dataSearch(ProgramName).resolve("skills".Path).match!((ResourceFile a) {
                skillPathsSystem ~= a.get;
            }, (_) {});
            skillsFromDataSearch = true;
        } else {
            skillPathsSystem = skillPathsSystem.map!(a => replaceMagicWord(a,
                    workArea.AbsolutePath).Path).array;
        }
        if (skillPathsUser.empty && !skillsFromDataSearch) {
            dataSearch(ProgramName).resolve("skills".Path).match!((ResourceFile a) {
                skillPathsUser ~= a.get;
            }, (_) {});
        } else {
            skillPathsUser = skillPathsUser.map!(a => replaceMagicWord(a,
                    workArea.AbsolutePath).Path).array;
        }

        auto localChat = (ProgramName ~ "/data/chat").Path;
        if (cwdConfig && chatDir.empty && localChat.exists && localChat.isDir) {
            chatDir = localChat;
        } else if (chatDir.empty || !chatDir.exists) {
            dataSearch(ProgramName).resolve("chat".Path).match!((ResourceFile a) {
                chatDir = a.get;
            }, (_) { chatDir = localChat; });
        }

        auto localDialogue = (ProgramName ~ "/data/dialogue").Path;
        if (cwdConfig && dialogueDir.empty && localDialogue.exists && localDialogue.isDir) {
            dialogueDir = localDialogue;
        } else if (dialogueDir.empty || !dialogueDir.exists) {
            dataSearch(ProgramName).resolve("dialogue".Path).match!((ResourceFile a) {
                dialogueDir = a.get;
            }, (_) { dialogueDir = localDialogue; });
        }

        if (nudges.keepReasoning.softNudges.empty)
            nudges.keepReasoning.softNudges = defaultNudgeFiles(NudgeKind.keepReasoning, false);
        if (nudges.keepReasoning.hardNudges.empty)
            nudges.keepReasoning.hardNudges = defaultNudgeFiles(NudgeKind.keepReasoning, true);
        if (nudges.recovery.softNudges.empty)
            nudges.recovery.softNudges = defaultNudgeFiles(NudgeKind.recovery, false);
        if (nudges.recovery.hardNudges.empty)
            nudges.recovery.hardNudges = defaultNudgeFiles(NudgeKind.recovery, true);
        if (nudges.compression.prompt.empty)
            nudges.compression.prompt = DefaultCompressionNudge;

        if (uiInitFile.empty) {
            import my.xdg : xdgDataHome;

            uiInitFile = xdgDataHome ~ Path(ProgramName) ~ "ui.ini";
        }
    }

    /// Directory where the LLM can work with assets, create files etc.
    Path workArea = ProgramName ~ "/workarea";

    SandboxConfig sandboxConfig;

    ToolLimits toolLimits;
    StartLocationLimits startLocation;
    TuiConfig tui;

    ToolFilter toolFilter;
    RagFilter ragFilter;

    /// User-configured MCP servers (stdio client); trusted config layers only.
    McpServerConfig[string] mcpServers;

    /// Broker kill switch + tuning-free config.
    ToolBrokerConfig toolBroker;

    /// Message bus caps and the root participant's identity.
    MessageBusConfig messageBus;

    RagConfig ragConfig;

    /// AGENTS.md prompt treatment: compression mode, threshold, RAG indexing.
    AgentsMdConfig agentsMd;

    /// Opt-in, off by default.
    TelemetryConfig telemetry;

    /// Drag & drop attachments
    DragDropConfig dragDrop;

    /// Agent prompt filename searched for in promptDir.
    string agentPrompt = "AGENT.md";

    /// Reasoning-summary prompt filename searched for in promptDir.
    string reasoningSummaryPrompt = "REASONING_SUMMARY.md";

    CodeModelConfig[] codeModels;
    long activeCodeModelIndex = 0;

    /// Short-term memory lifetime in days. Memories older than this are promoted.
    uint shortTermDays = 7;
    /// Long-term memory lifetime in days. Older memories are demoted to archive.
    uint longTermDays = 100;
    /// Hours between MemoryTierActor passes. 0 = startup-only pass.
    uint tierPassIntervalHours = 6;

    SummaryModelConfig summaryModel;

    /// Optional dedicated vision model for image processing. When set, image analysis
    /// delegates to a separate model specialized for vision tasks.
    Nullable!VisionModelConfig visionModel;

    NudgeConfig nudges;

    string taskDoneTool = "taskDone";
    string[] hiddenTools = ["taskDone", "pipelineOutput"];

    invariant {
        assert(maxManifestSkills > 0, i"maxManifestSkills must be positive, got $(maxManifestSkills)"
                .text);
        assert(maxAlwaysApplyTokens >= 0, i"maxAlwaysApplyTokens must be non-negative (0 = unlimited), got $(
                maxAlwaysApplyTokens)".text);
        assert(shortTermDays > 0, i"shortTermDays must be positive, got $(shortTermDays)".text);
        assert(longTermDays > shortTermDays, i"longTermDays must be greater than shortTermDays (short=$(
                shortTermDays), long=$(longTermDays))".text);
    }

    EmbedConfig embedConfig;
    long embedDimensions() const @safe {
        return embedConfig.match!((LocalEmbedConfig a) => a.dimensions,
                (RemoteEmbedConfig a) => a.dimensions);
    }

    /// The RAG busy_timeout.
    Duration busyTimeout() const @safe {
        return ragConfig.busyTimeout;
    }

    /// Return: the currently active code model config (value copy, no mutex needed).
    /// Non-const on purpose: a const accessor could not return a mutable value
    /// copy once CodeModelConfig grew a member with mutable indirections
    /// (Nullable!NudgeConfig - string[] ladders) - const(CodeModelConfig) does
    /// not implicitly convert to CodeModelConfig.
    CodeModelConfig activeCodeModel() @safe {
        if (codeModels.length == 0)
            throw new Exception("No code models configured");
        if (activeCodeModelIndex < 0 || activeCodeModelIndex >= codeModels.length)
            throw new Exception(i"Active code model index $(activeCodeModelIndex) is out of bounds (count: $(
                    codeModels.length))".text);
        return codeModels[activeCodeModelIndex];
    }

    /// Return: the name of the active model.
    string activeModelName() @safe {
        return activeCodeModel().modelName;
    }

    /// Return: the display name of the active model.
    string activeModelDisplayName() @safe {
        return activeCodeModel().display;
    }

    /// Select model by index. Returns true on success, false if index out of bounds.
    bool selectModelByIndex(long index) @safe {
        if (index >= codeModels.length) {
            logger.warningf("Invalid model index %s. Available models: 0-%s",
                    index, codeModels.length - 1);
            return false;
        }
        activeCodeModelIndex = index;
        saveState();
        return true;
    }

    /// Select model by name (case-insensitive partial match). Returns empty string on success, error message on failure.
    string selectModelByName(string name) @safe {
        import std.algorithm : count;

        if (name.empty) {
            return "Model name cannot be empty";
        }

        auto lowerName = name.toLower;
        size_t matchCount = 0;
        size_t matchIndex = size_t.max;

        foreach (i, model; codeModels) {
            if (model.display.toLower == lowerName) {
                matchCount++;
                matchIndex = i;
            }
        }

        if (matchCount == 0) {
            return i"No model matches '$(name)'. Available models: $(
                    codeModels.map!(m => m.display))".text;
        }
        if (matchCount > 1) {
            return i"Ambiguous model name '$(name)'. Matches: $(
                    codeModels.filter!(m => m.display.toLower == lowerName)
                    .map!(m => m.display))".text;
        }

        activeCodeModelIndex = matchIndex;
        saveState();
        return null;
    }

    /// List all configured model names with index and active indicator.
    string[] listModels() const @safe {
        auto app = appender!(string[])();
        foreach (i, model; codeModels) {
            app.put(i"$(model.display) (index: $(i))$(i == activeCodeModelIndex ? " [active]" : "")"
                    .text);
        }
        return app.data;
    }

    /// Load state from llmfun/data/state.json. Silently ignores errors.
    void loadState() @safe {
        Path stateFile = dataDir ~ "state.json";
        if (!stateFile.exists) {
            return;
        }

        try {
            auto json = stateFile.readText.parseJSON;
            if ("activeCodeModelIndex" in json) {
                auto idxVal = json["activeCodeModelIndex"].integer;
                if (idxVal < 0) {
                    logger.tracef("Invalid negative activeCodeModelIndex: %s", idxVal);
                } else {
                    auto idx = cast(size_t) idxVal;
                    if (idx < codeModels.length) {
                        activeCodeModelIndex = idx;
                    }
                }
            }
            import llm.utility : getValue;

            activeChatSessionId = getValue!(string)(json, v => v["activeChatSessionId"].str, "");

            import std.algorithm : filter, map, sort, uniq;
            import llm.session.types : isValidId, SessionId;

            // Pinned ids: a missing key loads an empty set; ids that fail the
            // session-id validation (the same one the store applies) are
            // dropped, never abort startup. Duplicates from a hand-edited file
            // are collapsed so the persisted set stays canonical.
            pinnedChatSessions = getValue!(string[])(json,
                    v => v["pinnedChatSessions"].array.map!(a => a.str).array, [
            ]).filter!(id => isValidId(SessionId(id))).array.sort.uniq.array;
        } catch (Exception e) {
            logger.tracef("Failed to load state: %s", e.msg);
        }
    }

    /// Save state to llmfun/data/state.json. Only saves if directory exists.
    void saveState() const @safe nothrow {
        trySaveState();
    }

    /// Save state, reporting the outcome. Same write path as `saveState`
    /// (tmp + rename, only when the data dir exists), but a failed write is
    /// reported instead of swallowed, so callers that lose a user action on
    /// failure (the pin toggle) can log it louder than the trace here.
    /// Returns: null on success, else the failure message (a missing data dir stays a no-op).
    package string trySaveState() const @safe nothrow {
        import std.stdio : File;

        if (!dataDir.exists) {
            return null;
        }

        try {
            auto stateFile = dataDir ~ "state.json";
            string tempFile = stateFile.toString ~ ".tmp";
            JSONValue stateObj;
            stateObj["activeCodeModelIndex"] = activeCodeModelIndex;
            stateObj["activeChatSessionId"] = activeChatSessionId;
            stateObj["pinnedChatSessions"] = pinnedChatSessions;
            File(tempFile, "w").writeln(stateObj.toString(JSONOptions.doNotEscapeSlashes));
            rename(tempFile, stateFile);
        } catch (Exception e) {
            try {
                logger.tracef("Failed to save state: %s", e.msg);
            } catch (Exception e) {
            }
            return e.msg;
        }
        return null;
    }

    RagDatabaseConfig[] getRagSecondary() @safe {
        import std.algorithm : joiner;

        return ragSecondary.byValue.joiner.array;
    }

    private string getBasePrompt(string prompt) {
        import llm.vfs : FlatVfs;

        auto vfs = FlatVfs(promptDir);
        return vfs.read(prompt).match!((string a) => a, (_) {
            logger.warningf("Prompt '%s' not found", prompt);
            throw new Exception("System prompt not found: " ~ prompt);
            return null;
        });
    }

    /// Read a prompt file raw from promptDir. No composition: unlike
    /// getPrompt, no skills/agentMd/rag blocks are appended. THROWS when the
    /// file is missing (mirrors getBasePrompt).
    string readPromptFile(string name) {
        import llm.vfs : FlatVfs;

        auto vfs = FlatVfs(promptDir);
        return vfs.read(name).match!((string a) => a, (_) {
            logger.warningf("Prompt '%s' not found", name);
            throw new Exception("Prompt file not found: " ~ name);
            return null;
        });
    }

    /// Compose system prompt: basePrompt -> alwaysApplyBlock -> agentsMd payload
    /// -> agentsMd instruction (pointer iff payload && ragTopic non-empty) -> manifestXml.
    string getPrompt(SkillManager skillManager, string promptName = null,
            bool addSkills = true, AgentsMdPrompt agentsMd = AgentsMdPrompt.init) {
        import std.string : strip;
        import llm.skill : buildAlwaysApplyBlock;

        string basePrompt = promptName.empty ? getBasePrompt(agentPrompt) : getBasePrompt(
                promptName);

        string fullPrompt = basePrompt;

        string alwaysApplyBlock;
        string manifestXml;

        if (!disableSkills && addSkills) {
            alwaysApplyBlock = buildAlwaysApplyBlock(skillManager.getAlwaysApplySkills(),
                    maxAlwaysApplyTokens);
            manifestXml = skillManager.getManifestXml(maxManifestSkills);
        }

        const hasAgentMd = !agentsMd.payload.strip.empty;
        string agentMdInstruction;
        if (hasAgentMd && !agentsMd.ragTopic.empty)
            agentMdInstruction = composeAgentMdRagPointer(agentsMd.ragTopic);

        if (hasAgentMd || !alwaysApplyBlock.empty || !manifestXml.empty) {
            string[] parts;
            parts ~= basePrompt;
            if (!alwaysApplyBlock.empty)
                parts ~= alwaysApplyBlock;
            if (hasAgentMd)
                parts ~= agentsMd.payload;
            if (!agentMdInstruction.empty)
                parts ~= agentMdInstruction;
            if (!manifestXml.empty)
                parts ~= manifestXml;

            fullPrompt = parts.join("\n\n").strip;
        }

        return fullPrompt;
    }

    Path[] skillPaths() @safe {
        return skillPathsUser ~ skillPathsSystem;
    }

    /** Check if the tool is the tool that mark a query loop as done.
     * Params:
     *  name: name of the tool the llm is using, can be camelCase or snake_case
     */
    bool isTaskDone(string name) {
        import llm.utility : toSnakeCase;

        static string toolName;
        static string toolSnakeCase;
        if (toolSnakeCase.empty || toolName != taskDoneTool) {
            toolName = taskDoneTool;
            toolSnakeCase = taskDoneTool.toSnakeCase;
        }
        return name == taskDoneTool || name == toolSnakeCase;
    }

    /** Check if the tool should be hidden in the UI.
     * Params:
     *  name: name of the tool the llm is using, can be camelCase or snake_case
     */
    bool isHiddenTool(string name) {
        import std.algorithm : canFind;
        import llm.utility : toSnakeCase;

        static string[] toolNames;
        static string[] toolsSnakeCase;
        if (toolsSnakeCase.empty || toolNames != hiddenTools) {
            toolNames = hiddenTools;
            toolsSnakeCase = hiddenTools.map!(a => a.toSnakeCase).array;
        }
        return hiddenTools.canFind(name) || toolsSnakeCase.canFind(name);
    }
}

@("taskDoneNames resolves the dual-axis taskDone identity from the registry")
unittest {
    LlmConfig conf;

    assert(conf.isTaskDone("taskDone"),
            "isTaskDone must match both name axes of the configured tool");
    assert(conf.isTaskDone("task_done"),
            "isTaskDone must match both name axes of the configured tool");
    assert(conf.isHiddenTool("taskDone"));
    assert(conf.isHiddenTool("task_done"));
    assert(conf.isHiddenTool("pipelineOutput"));
    assert(conf.isHiddenTool("pipeline_output"));

    // A second config with custom values must resolve against its own
    // fields, not against any other LlmConfig instance in the process.
    LlmConfig custom;
    custom.taskDoneTool = "customDone";
    custom.hiddenTools = ["customHidden"];
    assert(custom.isTaskDone("customDone"));
    assert(custom.isTaskDone("custom_done"));
    assert(!custom.isTaskDone("taskDone"),
            "custom config must not match the default tool's D axis");
    assert(!custom.isTaskDone("task_done"),
            "custom config must not match the default tool's snake axis");
    assert(custom.isHiddenTool("customHidden"));
    assert(custom.isHiddenTool("custom_hidden"));
    assert(!custom.isHiddenTool("taskDone"));
    assert(!custom.isHiddenTool("task_done"));
}

/// Tier subdirectories under each memoryArea dir.
Path memoryShortDir(Path area) => area ~ "short";
Path memoryLongDir(Path area) => area ~ "long";
Path memoryArchiveDir(Path area) => area ~ "archive";

/// Create `short/`, `long/` and `archive/` under every memory area dir.
/// Idempotent: existing tier dirs are left alone.
/// Non-fatal: an area that cannot be created is logged and skipped, so a read-only area never blocks startup; the tier pass retries on every run.
void ensureMemoryTierDirs(Path[] memoryAreas) {
    foreach (area; memoryAreas.filter!(a => !a.empty)) {
        foreach (dir; [
            memoryShortDir(area), memoryLongDir(area), memoryArchiveDir(area)
        ]) {
            if (dir.exists)
                continue;
            try {
                logger.trace("Creating directory ", dir);
                mkdirRecurse(dir);
            } catch (Exception e) {
                logger.warningf("failed to create memory tier directory '%s': %s", dir, e.msg);
            }
        }
    }
}

void makeDefaultFileStructure() {
    import std.file : mkdirRecurse;
    import my.xdg : xdgDataHome;

    auto programDataDir = xdgDataHome ~ Path(ProgramName);
    ensureMemoryTierDirs([programDataDir ~ Path("memory")]);

    foreach (path; [
        (programDataDir ~ Path("skills")), (programDataDir ~ Path("chat")),
        (programDataDir ~ Path("dialogue"))
    ].filter!(a => !a.exists)) {
        try {
            logger.trace("Creating directory ", path);
            mkdirRecurse(path);
        } catch (Exception e) {
            logger.warning(e);
        }
    }
}

void makeLocalSetupFileStructure(LlmConfig conf) {
    import std.file : mkdirRecurse;

    foreach (path; [
        conf.dataDir, conf.workArea, conf.dataDir ~ "chat",
        conf.dataDir ~ "dialogue"
    ].filter!(a => !a.empty && !a.exists)) {
        try {
            logger.info("Creating directory ", path);
            mkdirRecurse(path);
        } catch (Exception e) {
            logger.warning(e);
        }
    }
    if (!conf.dataDir.empty)
        ensureMemoryTierDirs([conf.dataDir ~ "memory"]);
}

/// Copy the central UI profile into the locations a local-setup instance
/// reads. First run only.
void inheritCentralUiProfile(LlmConfig conf) @safe {
    import std.path : dirName;
    import my.xdg : xdgDataHome;

    auto centralIni = xdgDataHome ~ Path(ProgramName) ~ "ui.ini";
    auto localIni = conf.uiInitFile;

    if (localIni.empty || localIni == centralIni)
        return;

    static void copyIfAbsent(Path source, Path target) @safe {
        import std.file : copy, exists, mkdirRecurse, rename;
        import std.path : dirName;

        if (source == target || !source.exists || target.exists)
            return;
        try {
            mkdirRecurse(dirName(target));
            auto tmp = Path(target.toString ~ ".tmp");
            copy(source.toString, tmp);
            rename(tmp.toString, target);
            logger.trace("Copied UI profile file ", target);
        } catch (Exception e) {
            logger.warningf("failed to copy UI profile file '%s' to '%s': %s",
                    source, target, e.msg);
        }
    }

    copyIfAbsent(centralIni, localIni);
    copyIfAbsent(Path(dirName(centralIni.toString)) ~ "ui.conf",
            Path(dirName(localIni.toString)) ~ "ui.conf");
}

struct ToolFilter {
    string[] include;
    string[] exclude;

    ReFilter to() @safe {
        return ReFilter(include, exclude);
    }
}

struct RagFilter {
    string[] include = [".*\\.txt", ".*\\.md"];
    string[] exclude;

    ReFilter to() @safe {
        return ReFilter(include, exclude);
    }
}

struct FilesystemFilterRuntime {
    ReFilter readFilter;
    ReFilter writeFilter;
    bool enabled;

    bool allows(PathCategory cat, AbsolutePath path) @safe {
        if (!enabled)
            return true;
        final switch (cat) {
        case PathCategory.read:
            return readFilter.match(path);
        case PathCategory.write:
            return writeFilter.match(path);
        }
    }
}

/// The single per-startup compile point for the runtime holder. Called
/// from readConfigInternal after validateConfig, from the fully merged
/// config. Never called per tool call or per overlay pass.
FilesystemFilterRuntime buildFilesystemFilterRuntime(ToolLimits limits) @safe {
    auto rt = FilesystemFilterRuntime(ReFilter(limits.filesystem.read.include,
            limits.filesystem.read.exclude), ReFilter(limits.filesystem.write.include,
            limits.filesystem.write.exclude), true);
    rt.enabled = !(limits.filesystem.read.include.empty
            && limits.filesystem.read.exclude.empty
            && limits.filesystem.write.include.empty && limits.filesystem.write.exclude.empty);
    return rt;
}

/// Compiled start-location filter. `deniedBy` is the rule suffix that refused
/// the path: "include" or "exclude[i]" (the message prefix
/// "startLocation.filter." is added by the refusal text).
struct StartLocationFilterRuntime {
    ReFilter filter;
    bool enabled;

    /// Returns: true when `resolvedPath` passes the filter (and when the holder
    /// is disabled); false otherwise, with the refusing rule in `deniedBy`.
    bool allows(string resolvedPath, out string deniedBy) @safe {
        import std.regex : matchFirst;

        if (!enabled)
            return true;
        string category;
        if (filter.match(resolvedPath, (string s, string type)@safe {
                category = type;
            }))
            return true;
        if (category == "include") {
            deniedBy = "include";
            return false;
        }
        foreach (i, ref re; filter.excludeRe) {
            if (!matchFirst(resolvedPath, re).empty) {
                deniedBy = i"exclude[$(i)]".text;
                return false;
            }
        }
        // Defensive: match reported "exclude" but no single pattern matched.
        deniedBy = "exclude";
        return false;
    }
}

/// The single per-startup compile point for the start-location holder,
/// mirroring `buildFilesystemFilterRuntime`. An empty filter compiles to a
/// disabled holder, so an unconfigured run never touches a path.
StartLocationFilterRuntime buildStartLocationFilterRuntime(StartLocationLimits limits) @safe {
    auto rt = StartLocationFilterRuntime(ReFilter(limits.filter.include,
            limits.filter.exclude), true);
    rt.enabled = !(limits.filter.include.empty && limits.filter.exclude.empty);
    return rt;
}

/// A named group of tools. The group name is the activation key, the
/// description feeds discovery, and `tools` lists the member tool names. A
/// tool may be listed in multiple groups.
struct GroupConfig {
    string description;
    string[] tools;
}

struct ToolBrokerConfig {
    /// Kill switch: false means all tools are treated as ungrouped
    /// (alwaysOn) and discovery is inert.
    bool enabled = false;
    /// Named tool groups. The group name is the activation key, the
    /// description feeds discovery, and `tools` lists the member tool
    /// names. A tool may be listed in multiple groups.
    GroupConfig[string] groups;
    /// Group names whose members start hidden, activatable via
    /// listToolTags. Omitted or empty hides nothing.
    string[] hiddenTags;
    /// Tool names or group names forced visible. A group name un-hides
    /// the whole membership.
    string[] alwaysOn;
    /// Tools never hidden regardless of LlmConfig.toolFilter. A neverHide tool missing
    /// from the registry warns at startup.
    string[] neverHideTools = ["taskDone"];
    /// Raw YAML keys inside the `toolBroker` block that named no struct member -
    /// populated by applyConfig while parsing (the unknown-key warning loop
    /// collects them as it warns). The removed `toolTagDescriptions` key lands
    /// here, and the startup validator turns it into the groups migration
    /// warning. Parser-filled, not a hand-maintained presence list.
    string[] unknownYamlKeys;
}

private enum Duration defaultMcpTimeout = 60.seconds;

/// One user-configured MCP server the llmfun MCP client connects to over stdio.
struct McpServerConfig {
    string command; // required
    string[] args;
    string[string] env; // extra env vars, added to the inherited environment
    string cwd; // empty = inherit the parent's cwd
    string[] tags; // runtime tags -> broker group membership
    bool enabled = true;
    Duration timeout = defaultMcpTimeout; // initialize, tools/list and tools/call
}

/// The closed role set of the message bus. `llm.msgbus.types.BusRole` carries the same names. A unittest below asserts the two lists agree.
/// `supervisor` is the one privileged role: an orchestrator is its *duty*, never a second name.
enum messageBusRoles = ["supervisor", "worker", "observer"];

/// Session-scoped message bus. `enabled: false` creates no bus and keeps the ten `msgbus_*` tools out of the per-agent tool filter (see `llm.msgbus.tools`).
/// The `invariant` below documents the numeric caps. `validateConfig` is what enforces them, because a struct invariant only runs around an explicit constructor and this struct has none.
struct MessageBusConfig {
    /// Kill switch.
    bool enabled = true;
    /// Size cap for `data`, in bytes of compact JSON. Violations are too_large.
    long maxDataBytes = 16_384;
    /// Session-wide cap on live topics; hitting it is too_many_topics.
    long maxTopics = 64;
    /// Session-wide cap on accepted envelopes (0 = unlimited).
    long maxMessagesPerSession = 0;
    /// Cap on items delivered in one batch (0 = unlimited).
    long maxMessagesPerTurn = 0;
    /// Id of the root agent at registration.
    string rootId = "root";
    /// The root registers as the session's control holder: coordination is a duty, not a second role, so `supervisor` is the default name and the closed set is what is validated.
    string rootRole = "supervisor"; // role *name*; validated against the closed set
    /// Topics the root agent is granted at registration.
    string[] rootSubscriptions = ["agents"];

    invariant {
        assert(maxDataBytes > 0, "messageBus.maxDataBytes must be > 0");
        assert(maxTopics > 0, "messageBus.maxTopics must be > 0");
        assert(maxMessagesPerSession >= 0, "messageBus.maxMessagesPerSession must be >= 0");
        assert(maxMessagesPerTurn >= 0, "messageBus.maxMessagesPerTurn must be >= 0");
        assert(rootId.length > 0, "messageBus.rootId must not be empty");
    }
}

/// AGENTS.md compression treatment under `mode: auto`. `auto` adapts to the
/// document size: verbatim injection when it fits the model's context window,
/// summary when it does not.
enum CompressionMode {
    /// Verbatim when size <= thresholdKb, summary when larger (the default).
    auto_,
    /// Never compress; verbatim injection regardless of size.
    full,
    /// Always compress (the old unconditional behavior).
    summary,
}

struct AgentsMdCompression {
    /// Auto = verbatim when size <= thresholdKb, summary when larger.
    CompressionMode mode = CompressionMode.auto_;
    /// kbyte threshold for the auto boundary (size <= thresholdKb*1024 -> full);
    /// also consulted by the over-size warning on the full path. 0 = legal
    /// (always-summary under auto); negative is a parse error.
    long thresholdKb = 20;
}

struct AgentsMdConfig {
    /// Master switch. False = complete opt-out: no injection, no RAG indexing,
    /// no cache activity; overrides ragIndex and everything else.
    bool enabled = true;
    AgentsMdCompression compression;
    /// Index the full doc into RAG regardless of prompt treatment.
    bool ragIndex = true;
}

/// Per-model override of the global `AgentsMd` block. Null = inherit the
/// global value; non-null replaces it. Per-model entries only restate keys
/// they want to differ - absent fields fall back to the global section
/// (per-field semantics, not whole-block).
struct AgentsMdOverride {
    Nullable!bool enabled;
    Nullable!CompressionMode mode;
    Nullable!long thresholdKb;
    Nullable!bool ragIndex;
}

/// Per-model override of the global `toolBroker` block. Null = no override
/// for that field; non-null replaces the global value. The `groups` map is
/// merged per entry by group name - a model entry with the same name
/// replaces the global entry wholesale.
struct ToolBrokerOverride {
    Nullable!bool enabled;
    Nullable!(string[]) hiddenTags;
    Nullable!(string[]) alwaysOn;
    Nullable!(GroupConfig[string]) groups;
}

/// Resolve the effective tool broker config for a model: built-in struct
/// defaults, then the global `toolBroker` block (applyConfig already folded
/// the global block over the defaults when parsing), then the model's
/// `toolBroker` override. Present override fields replace the global value;
/// absent fields keep it. The `groups` map is merged per entry by group
/// name - a model entry with the same name replaces the global entry
/// wholesale.
ToolBrokerConfig resolveToolBrokerConfig(const LlmConfig conf, const CodeModelConfig model) @safe {
    // Global layer: applyConfig parsed the global block over the built-in
    // defaults, so conf.toolBroker already holds layers 1 + 2.
    ToolBrokerConfig resolved;
    resolved.enabled = conf.toolBroker.enabled;
    resolved.hiddenTags = conf.toolBroker.hiddenTags.dup;
    resolved.alwaysOn = conf.toolBroker.alwaysOn.dup;
    resolved.neverHideTools = conf.toolBroker.neverHideTools.dup;
    foreach (name, group; conf.toolBroker.groups)
        resolved.groups[name] = GroupConfig(group.description, group.tools.dup);

    // Model layer: present fields replace, absent fields keep the global value.
    if (!model.toolBroker.enabled.isNull)
        resolved.enabled = model.toolBroker.enabled.get;
    if (!model.toolBroker.hiddenTags.isNull)
        resolved.hiddenTags = model.toolBroker.hiddenTags.get.dup;
    if (!model.toolBroker.alwaysOn.isNull)
        resolved.alwaysOn = model.toolBroker.alwaysOn.get.dup;
    if (!model.toolBroker.groups.isNull)
        foreach (name, group; model.toolBroker.groups.get)
            resolved.groups[name] = GroupConfig(group.description, group.tools.dup);
    return resolved;
}

/// Effective AGENTS.md treatment for a model: built-in struct defaults, then the
/// global `agentsMd` block (applyConfig already folded the global block over the
/// defaults when parsing), then the model's `agentsMd` override. Present override
/// fields replace the global value; absent fields keep it.
AgentsMdConfig effectiveAgentsMd(const LlmConfig conf, const CodeModelConfig model) @safe {
    // Global layer: applyConfig parsed the global block over the built-in
    // defaults, so conf.agentsMd already holds layers 1 + 2.
    AgentsMdConfig resolved;
    resolved.enabled = conf.agentsMd.enabled;
    resolved.compression.mode = conf.agentsMd.compression.mode;
    resolved.compression.thresholdKb = conf.agentsMd.compression.thresholdKb;
    resolved.ragIndex = conf.agentsMd.ragIndex;

    // Model layer: present fields replace, absent fields keep the global value.
    if (!model.agentsMd.enabled.isNull)
        resolved.enabled = model.agentsMd.enabled.get;
    if (!model.agentsMd.mode.isNull)
        resolved.compression.mode = model.agentsMd.mode.get;
    if (!model.agentsMd.thresholdKb.isNull)
        resolved.compression.thresholdKb = model.agentsMd.thresholdKb.get;
    if (!model.agentsMd.ragIndex.isNull)
        resolved.ragIndex = model.agentsMd.ragIndex.get;

    return resolved;
}

/// Inverse of compressionModeFromYaml: the YAML spelling of a CompressionMode
/// (`auto` is a D keyword, so the member is `auto_`). Used by the treatment
/// log's provenance summary.
private string compressionModeToYaml(CompressionMode mode) @safe pure nothrow {
    final switch (mode) with (CompressionMode) {
    case CompressionMode.auto_:
        return "auto";
    case CompressionMode.full:
        return "full";
    case CompressionMode.summary:
        return "summary";
    }
}

/// One-line provenance of the effective AGENTS.md treatment for a model: each
/// field's value with the config layer that supplied it (built-in default /
/// global `agentsMd` block / per-model override). A global-block value equal to
/// the built-in default is reported as "default" (the layers are value-identical
/// there). Feeds the treatment log line
/// in processAgentMd; the resolver effectiveAgentsMd itself stays silent
/// because it also runs on hot paths like model listings.
string agentsMdSourceSummary(const LlmConfig conf, const CodeModelConfig model) @safe {
    const resolved = effectiveAgentsMd(conf, model);
    const globalBlock = conf.agentsMd;
    const defaults = AgentsMdConfig.init;

    static string layer(bool perModel, bool restatedGlobal) @safe pure nothrow {
        return perModel ? "per-model" : restatedGlobal ? "global" : "default";
    }

    import std.string : format;

    return format!"enabled=%s (%s), mode=%s (%s), thresholdKb=%s (%s), ragIndex=%s (%s)"(
            resolved.enabled, layer(!model.agentsMd.enabled.isNull,
            globalBlock.enabled != defaults.enabled), compressionModeToYaml(resolved.compression.mode),
            layer(!model.agentsMd.mode.isNull,
                globalBlock.compression.mode != defaults.compression.mode),
            resolved.compression.thresholdKb, layer(!model.agentsMd.thresholdKb.isNull,
                globalBlock.compression.thresholdKb != defaults.compression.thresholdKb), resolved.ragIndex,
            layer(!model.agentsMd.ragIndex.isNull, globalBlock.ragIndex != defaults.ragIndex));
}

struct CodeModelConfig {
    ServerConfig server;
    /// What is shown to the user
    string display;
    /// The name of the model in the request to the server
    string modelName;
    double temp = 0.0;
    long contextSize;
    long maxTokens;
    /// Per-model nudge override. Whole-block semantics: when set,
    /// this is the model's ENTIRE policy - fields not restated here fall
    /// back to struct defaults, NOT to the global LlmConfig.nudges.
    /// Omit the block entirely to inherit the global policy.
    Nullable!NudgeConfig nudges;

    /// Per-model tool broker override (see ToolBrokerOverride)
    ToolBrokerOverride toolBroker;

    /// Per-model AGENTS.md override (see AgentsMdOverride).
    AgentsMdOverride agentsMd;
}

struct SummaryModelConfig {
    ServerConfig server;
    string modelName;
    string prompt = "SUMMARY.md";
    double temp = 0.0;
    long contextSize;
    long contextChunkSize = 32768;
    long maxTokens;
}

struct VisionModelConfig {
    ServerConfig server;
    string modelName;
    string systemPrompt;
    double temp = 0.0;
    long contextSize;
    long maxTokens;
    long timeoutSecs = 60;

    invariant {
        assert(!modelName.empty, "Vision model name must not be empty");
        assert(!server.url.empty, "Vision model server URL must not be empty");
        assert(temp >= 0.0 && temp <= 2.0, i"Temperature must be in [0.0, 2.0], got $(temp)".text);
        assert(contextSize > 0, i"Context size must be positive, got $(contextSize)".text);
        assert(timeoutSecs > 0 && timeoutSecs <= 3600, i"Timeout must be in (0, 3600], got $(
                timeoutSecs)".text);
    }
}

RequestConfig toRequestConfig(ConfigT)(ConfigT conf) {
    JSONValue makeHeader(string model, double temp, long maxTokens, ServerConfig cfg) {
        import std.math : isNaN;
        import std.array : empty;

        JSONValue j;

        if (!model.empty)
            j["model"] = model;
        if (!temp.isNaN)
            j["temperature"] = temp;
        if (maxTokens != 0)
            j["max_tokens"] = maxTokens;

        final switch (cfg.toType) {
        case EndpointType.unknown:
        case EndpointType.openAiv1:
            break;
        case EndpointType.llamaCpp:
            break;
        case EndpointType.deepseek:
            if (maxTokens == -1)
                j["max_tokens"] = null;
            break;
        }

        if (!cfg.jsonFields.empty) {
            try {
                auto fields = parseJSON(cfg.jsonFields);
                foreach (key, value; fields.object) {
                    j[key] = value;
                }
            } catch (Exception e) {
                logger.warningf("Unable to parse jsonFields '%s' in model config '%s': %s",
                        cfg.jsonFields, model, e.msg);
            }
        }

        return j;
    }

    // dfmt off
    return RequestConfig(
         chatUrl: conf.server.toChatUrl,
         promptUrl: conf.server.toPromptUrl,
         slotUrl: conf.server.toSlotUrl,
         timeoutS: cast(int) conf.server.timeoutSeconds,
         verifySslCert: conf.server.verifySslCert,
         verbosity: cast(int) conf.server.httpVerbosity,
         apiKey: conf.server.apiKeyEnv.empty ? "" : getEnvApiKey(conf.server.apiKeyEnv),
         header: makeHeader(conf.modelName, conf.temp, conf.maxTokens, conf.server));
    // dfmt on
}

/// Load execution environments into `conf.sandboxConfig`, mirroring the image
/// catalog loading done in `readConfigInternal`. Supports system/user split
/// with user entries overriding system entries by tag.
///
/// (The config layers have a separate system/user split: `readConfig`'s
/// `includeSystemConfig` flag opts out of the system base layer.)
///
/// When `systemExecutionEnvironmentsFile` or `userExecutionEnvironmentsFile`
/// are configured in `SandboxConfig`, they are loaded from paths relative to
/// `configDir` and merged (user overrides system).
///
/// A missing config file disables command execution (empty backend list,
/// `ExecutionConfigState.notConfigured`). `loadExecutionBackends` handles all
/// logging; this function only applies the results.
private void loadExecutionEnvironments(ref LlmConfig conf,
        Path explicitConfigFile, string configDir, bool loadedAnyFile) {
    import std.path : buildPath;

    // If system/user files are configured, use them with merge logic.
    if (!conf.sandboxConfig.systemExecutionEnvironmentsFile.empty
            || !conf.sandboxConfig.userExecutionEnvironmentsFile.empty) {

        EnvironmentBackend[] systemEntries;
        ExecutionConfigState systemState = ExecutionConfigState.notConfigured;
        string systemDefaultTag;

        if (!conf.sandboxConfig.systemExecutionEnvironmentsFile.empty) {
            try {
                auto systemPath = AbsolutePath(buildPath(configDir,
                        conf.sandboxConfig.systemExecutionEnvironmentsFile));
                systemEntries = loadExecutionBackends(systemPath,
                        conf.sandboxConfig.defaultOptions, systemState, systemDefaultTag);
            } catch (Exception e) {
                logger.warningf("Failed to load system execution environments '%s': %s",
                        conf.sandboxConfig.systemExecutionEnvironmentsFile, e.msg);
                systemState = ExecutionConfigState.loadFailed;
            }
        }

        EnvironmentBackend[] userEntries;
        ExecutionConfigState userState = ExecutionConfigState.notConfigured;
        string userDefaultTag;

        if (!conf.sandboxConfig.userExecutionEnvironmentsFile.empty) {
            try {
                auto userPath = AbsolutePath(buildPath(configDir,
                        conf.sandboxConfig.userExecutionEnvironmentsFile));
                userEntries = loadExecutionBackends(userPath,
                        conf.sandboxConfig.defaultOptions, userState, userDefaultTag);
            } catch (Exception e) {
                logger.warningf("Failed to load user execution environments '%s': %s",
                        conf.sandboxConfig.userExecutionEnvironmentsFile, e.msg);
                userState = ExecutionConfigState.loadFailed;
            }
        }

        if (systemState == ExecutionConfigState.loaded || userState == ExecutionConfigState.loaded) {
            EnvironmentBackend[string] merged;

            // User entries take priority (inserted first, not overwritten by system)
            foreach (entry; userEntries) {
                if (entry.tag !in merged) {
                    merged[entry.tag] = entry;
                }
            }

            // System entries fill gaps not covered by user entries
            foreach (entry; systemEntries) {
                if (entry.tag !in merged) {
                    merged[entry.tag] = entry;
                }
            }

            conf.sandboxConfig.executionEnvironments = merged.byValue.array;
            conf.sandboxConfig.executionConfigState = ExecutionConfigState.loaded;
        } else {
            conf.sandboxConfig.executionConfigState = ExecutionConfigState.loadFailed;
        }

        return;
    }
}

/// Load the layered configuration for `path` (layer 2) over the system base
/// config (layer 1), with the same system/user split as `readConfigInternal`.
///
/// `includeSystemConfig = false` skips layer-1 resolution entirely: no
/// `LLMFUN_SYSTEM_CONFIG` env read, no XDG default resolution, no base-config
/// file read, and no layer-1 log line. Production callers keep the default
/// (`true`); unittests opt out so no test reads the real machine config.
LlmConfig readConfig(Path path, bool silent = false, bool noCwdConfig,
        bool trustedConfig, Path userCliWorkArea = Path.init, bool includeSystemConfig = true) {
    import std.file : getcwd;
    import std.process : environment;
    import my.xdg : xdgConfigHome;

    Path systemConfigPath;
    if (includeSystemConfig) {
        systemConfigPath = environment.get("LLMFUN_SYSTEM_CONFIG",
                (xdgConfigHome ~ Path(ProgramName) ~ Path("config.yaml")).toString).Path;
    }
    return readConfigInternal(path: path, silent: silent, noCwdConfig: noCwdConfig, trustedConfig: trustedConfig,
            userCliWorkArea: userCliWorkArea, cwd: Path(getcwd()),
            systemConfigPath: systemConfigPath);
}

private LlmConfig readConfigInternal(Path path, bool silent = false, bool noCwdConfig,
        bool trustedConfig, Path userCliWorkArea = Path.init, Path cwd = Path.init,
        Path systemConfigPath = Path.init, bool includeSystemConfig = true) {
    import std.path : buildPath, dirName;

    LlmConfig conf;
    bool loadedAnyFile = false;
    string configDir = "."; // Directory of the last successfully loaded config file

    void layerOneLoad() {
        // Layer 1: Base config from LLMFUN_SYSTEM_CONFIG
        if (!includeSystemConfig || systemConfigPath.empty) {
            return;
        }
        if (systemConfigPath.exists) {
            logger.infof(!silent, "Reading base configuration from %s", systemConfigPath);
            try {
                conf = applyLlmConfig(conf, loadYamlValue(systemConfigPath));
                loadedAnyFile = true;
                configDir = systemConfigPath.dirName;
            } catch (Exception e) {
                logger.errorf(!silent, "Failed to load base config %s: %s",
                        systemConfigPath, e.msg);
            }
        } else {
            logger.infof(!silent,
                    "No base configuration found (LLMFUN_SYSTEM_CONFIG not set or file missing)");
        }
    }

    void layerTwoLoad() {
        // Layer 2: Overlay config. Skip CWD config if workArea == CWD unless --trusted-config.
        Path overlayPath;

        if (!path.empty) {
            overlayPath = path; // from -c/--config (explicit path, always trusted)
        } else if (!noCwdConfig) {
            // Determine effective workArea for the CWD check.
            // CLI-specified workArea (-w) takes priority over config file workArea.
            Path effectiveWorkArea = !userCliWorkArea.empty ? userCliWorkArea : conf.workArea;
            bool workAreaIsCwd = effectiveWorkArea.toString.among(".", "./")
                || AbsolutePath(effectiveWorkArea) == AbsolutePath(cwd);
            if (workAreaIsCwd && !trustedConfig) {
                logger.warningf(!silent, "Skipping CWD config: workarea equals CWD (%s). Use --trusted-config to allow loading .llmfun.yaml from CWD, or --no-cwd-config to suppress this warning.",
                        cwd);
                overlayPath = Path.init;
            } else {
                overlayPath = buildPath(cwd, ".llmfun.yaml").Path;
            }
        }

        if (!overlayPath.empty && overlayPath.exists) {
            logger.infof(!silent, "Reading project configuration from '%s'", overlayPath);
            try {
                auto layer = loadYamlValue(overlayPath);
                // mcpServers starts processes: only trusted layers may carry it
                // (an explicit --config path or --trusted-config for the CWD overlay).
                if (path.empty && !trustedConfig) {
                    auto skipped = stripMcpServers(layer);
                    if (skipped.length > 0)
                        logger.warningf(!silent, "Ignoring mcpServers from untrusted overlay %s (servers: %s); use --trusted-config to allow it",
                                overlayPath, skipped.join(", "));
                }
                conf = applyLlmConfig(conf, layer);
                loadedAnyFile = true;
                configDir = overlayPath.dirName;
            } catch (Exception e) {
                logger.errorf(!silent, "Failed to load project config %s: %s", overlayPath, e.msg);
            }
        } else if (!overlayPath.empty) {
            logger.tracef(!silent, "No project configuration found at %s", overlayPath);
        }
    }

    layerOneLoad();
    layerTwoLoad();
    if (loadedAnyFile) {
        sanitizeMcpServers(conf, silent);
        validateConfig(conf);
    }
    conf.toolLimits.filesystemFilterRuntime = buildFilesystemFilterRuntime(conf.toolLimits);
    // after validateConfig: the regex validators must name a bad pattern before
    // ReFilter's constructor can throw the keyless RegexException
    conf.startLocation.filterRuntime = buildStartLocationFilterRuntime(conf.startLocation);

    conf.resolvePaths(!noCwdConfig);
    conf.loadState();

    // Load execution environments: system layer 1, user layer 2.
    // User environment entries override system entries with the same tag.
    loadExecutionEnvironments(conf, path, configDir, loadedAnyFile);
    return conf;
}

/// Removes the `mcpServers` key from an untrusted layer; returns the server
/// keys that were removed (empty when the block was absent). A non-object
/// `mcpServers` block is removed too and yields no keys.
string[] stripMcpServers(ref JSONValue layer) {
    if (layer.type != JSONType.object)
        return [];
    auto block = "mcpServers" in layer;
    if (block is null)
        return [];
    string[] keys;
    if (block.type == JSONType.object) {
        auto blockObj = block.objectNoRef;
        foreach (key; blockObj.byKey)
            keys ~= key;
    }
    layer.object.remove("mcpServers");
    return keys;
}

/// Drops invalid entries (bad key, empty command) and normalises a
/// non-positive timeout to 60 seconds; returns the dropped keys. One warning
/// per dropped entry names the actual cause; `silent` suppresses logging.
string[] sanitizeMcpServers(ref LlmConfig conf, bool silent = false) {
    string[] dropped;
    foreach (key, ref cfg; conf.mcpServers) {
        if (!isValidServerKey(key)) {
            logger.warningf(!silent,
                    "Ignoring mcpServers.%s: the server key must match [a-z0-9_-]{1,32} without '__'",
                    key);
            dropped ~= key;
        } else if (cfg.command.empty) {
            logger.warningf(!silent, "Ignoring mcpServers.%s: command must not be empty", key);
            dropped ~= key;
        }
    }
    foreach (key; dropped)
        conf.mcpServers.remove(key);
    foreach (key, ref cfg; conf.mcpServers) {
        if (cfg.timeout <= Duration.zero) {
            logger.warningf(!silent, "mcpServers.%s.timeout must be positive, got %s; using %s",
                    key, cfg.timeout, defaultMcpTimeout);
            cfg.timeout = defaultMcpTimeout;
        }
    }
    return dropped;
}

private EmbedConfig embedConfigFromValue(JSONValue json,
        void delegate(logger.LogLevel, string) warn = toDelegate(&defaultConfigWarnSink)) {
    import std.exception : enforce;

    if ("type" !in json) {
        throw new Exception("embedConfig missing required field 'type'");
    }

    string type = json["type"].str;
    json.object.remove("type");
    if (type == "remote") {
        return EmbedConfig(applyConfig!(RemoteEmbedConfig)(RemoteEmbedConfig.init, json, warn));
    }
    if (type == "local") {
        return EmbedConfig(applyConfig!(LocalEmbedConfig)(LocalEmbedConfig.init, json, warn));
    }
    throw new Exception("embedConfig: unknown type '" ~ type ~ "', expected 'remote' or 'local'");
}

/// Map a YAML `compression.mode` spelling to CompressionMode. The YAML
/// spellings match the member names except `auto`: it is a D keyword, so the
/// member is `auto_`. Unknown spellings are a parse error naming the valid
/// values.
private CompressionMode compressionModeFromYaml(string spelling) @safe {
    switch (spelling) {
    case "auto":
        return CompressionMode.auto_;
    case "full":
        return CompressionMode.full;
    case "summary":
        return CompressionMode.summary;
    default:
        throw new Exception(
                "invalid compression.mode '" ~ spelling ~ "' (valid: auto | full | summary)");
    }
}

/// Case-insensitive; an unknown spelling is a parse error naming the
/// dotted path and the valid values.
private SyslogFacility syslogFacilityFromYaml(string spelling) @safe {
    import std.string : toLower;

    switch (spelling.toLower) {
    case "user":
        return SyslogFacility.user;
    case "daemon":
        return SyslogFacility.daemon;
    case "local0":
        return SyslogFacility.local0;
    case "local1":
        return SyslogFacility.local1;
    case "local2":
        return SyslogFacility.local2;
    case "local3":
        return SyslogFacility.local3;
    case "local4":
        return SyslogFacility.local4;
    case "local5":
        return SyslogFacility.local5;
    case "local6":
        return SyslogFacility.local6;
    case "local7":
        return SyslogFacility.local7;
    default:
        throw new Exception(
                "invalid telemetry.syslog.facility '" ~ spelling
                ~ "' (valid: user | daemon | local0..local7)");
    }
}

private void defaultConfigWarnSink(logger.LogLevel lvl, string msg) {
    logger.logf(lvl, "%s", msg);
}

auto applyConfig(ConfigT)(ConfigT conf, JSONValue json,
        void delegate(logger.LogLevel, string) warn = toDelegate(&defaultConfigWarnSink)) {
    import std.traits;

    template NullableInner(T) {
        static if (is(T == Nullable!U_, U_))
            alias NullableInner = U_;
        else
            alias NullableInner = void;
    }

    template isNullableType(T) {
        enum isNullableType = is(T == Nullable!U_, U_);
    }

    void validateRagDatabase(JSONValue elem) {
        // Object format: {"path": "...", "description": "..."}
        if ("path" !in elem) {
            throw new Exception("rag entry missing required field 'path'");
        }
        auto pathVal = elem["path"];
        if (pathVal.type != JSONType.STRING) {
            throw new Exception("rag 'path' must be a string");
        }
        if ("description" in elem) {
            auto descVal = elem["description"];
            if (descVal.type != JSONType.STRING) {
                throw new Exception("rag 'description' must be a string");
            }
        }
        if ("inMemory" in elem) {
            auto memoryVal = elem["inMemory"];
            if (memoryVal.type != JSONType.true_ && memoryVal.type != JSONType.false_) {
                throw new Exception("rag 'inMemory' must be a boolean");
            }
        }
    }

    logger.trace("apply config start: " ~ ConfigT.stringof);
    bool[string] used;

    static foreach (llmMemberName; __traits(allMembers, ConfigT)) {
        {
            alias member = __traits(getMember, conf, llmMemberName);
            static if (!isType!member) {
                alias Type = typeof(member);

                // The YAML key for this member: the member name itself.
                enum yamlKey = llmMemberName;

                if (yamlKey in json) {
                    try {
                        // mcpServers entries may carry secrets in env: never log
                        // their values in the recursive call either.
                        static if (is(Type == McpServerConfig[string])
                                || is(ConfigT == McpServerConfig))
                            logger.tracef("using config value for %s:%s (values omitted)",
                                    ConfigT.stringof, llmMemberName);
                        else
                            logger.tracef("using config value for %s:%s - %s",
                                    ConfigT.stringof, llmMemberName, json[yamlKey]);

                        used[yamlKey] = true;
                        static if (is(Type : Path)) {
                            __traits(getMember, conf, llmMemberName) = json[yamlKey].str.Path;
                        } else static if (is(Type == RagDatabaseConfig)) {
                            auto elem = json[yamlKey];
                            validateRagDatabase(elem);
                            string path = elem["path"].str;
                            string desc = elem["description"].str;
                            bool inMemory = "inMemory" in elem && elem["inMemory"].boolean;
                            __traits(getMember, conf, llmMemberName) = RagDatabaseConfig(path.Path,
                                    desc, inMemory);
                        } else static if (is(Type == RagDatabaseConfig[][string])) {
                            foreach (key, ref JSONValue dbs; json[yamlKey].object) {
                                RagDatabaseConfig[] configs;
                                foreach (db; dbs.array) {
                                    validateRagDatabase(db);
                                    string path = db["path"].str;
                                    string desc = db["description"].str;
                                    bool inMemory = "inMemory" in db && db["inMemory"].boolean;
                                    configs ~= RagDatabaseConfig(path.Path, desc, inMemory);
                                }
                                __traits(getMember, conf, llmMemberName)[key] = configs;
                            }
                        } else static if (is(Type == Path[])) {
                            auto val = json[yamlKey];
                            if (val.type == JSONType.STRING) {
                                __traits(getMember, conf, llmMemberName) = [
                                    val.str.Path
                                ];
                            } else {
                                __traits(getMember, conf, llmMemberName) = val.array.map!(a => a.str.Path)
                                    .array;
                            }
                        } else static if (is(Type == CodeModelConfig[])) {
                            __traits(getMember, conf, llmMemberName) = json[yamlKey].array.map!(
                                    a => applyConfig(CodeModelConfig.init, a, warn)).array;
                        } else static if (is(Type == DragDropConverter[])) {
                            __traits(getMember, conf, llmMemberName) = json[yamlKey].array.map!(
                                    a => applyConfig(DragDropConverter.init, a, warn)).array;
                        } else static if (is(Type : string)) {
                            __traits(getMember, conf, llmMemberName) = json[yamlKey].str;
                        } else static if (is(Type : bool)) {
                            __traits(getMember, conf, llmMemberName) = json[yamlKey].boolean;
                        } else static if (is(Type == CompressionMode)) {
                            // `auto` is a D keyword, so the member is `auto_`
                            // while the YAML spelling stays `auto`: map
                            // explicitly and reject unknown spellings naming
                            // the valid values.
                            __traits(getMember, conf, llmMemberName) = compressionModeFromYaml(
                                    json[yamlKey].str);
                        } else static if (is(Type == SyslogFacility)) {
                            __traits(getMember, conf, llmMemberName) = syslogFacilityFromYaml(
                                    json[yamlKey].str);
                        } else static if (is(Type == enum)) {
                            // Enum fields are configured by member name, e.g. `mode: mixed`.
                            __traits(getMember, conf, llmMemberName) = json[yamlKey].str.to!Type;
                        } else static if (is(Type == Duration)) {
                            // Duration fields use the my.parse.parseDuration form,
                            // e.g. `timeout: "1 minutes 20 seconds"`.
                            import my.parse : parseDuration;

                            __traits(getMember, conf, llmMemberName) = parseDuration(
                                    json[yamlKey].str);
                        } else static if (isNullableType!Type && is(NullableInner!Type == long)) {
                            // Per-model AgentsMd override (Nullable!long
                            // thresholdKb): present scalar replaces, absent or
                            // JSON-null keeps the Nullable unset. Negative
                            // values are a parse error.
                            auto val = json[yamlKey];
                            if (val.type != JSONType.NULL) {
                                auto raw = val.integer;
                                static if (llmMemberName.among("thresholdKb")) {
                                    if (raw < 0)
                                        throw new Exception("config key '" ~ llmMemberName
                                                ~ "' must be non-negative, got " ~ raw.to!string);
                                }
                                __traits(getMember, conf, llmMemberName) = Nullable!long(raw);
                            }
                        } else static if (isFloatingPoint!Type) {
                            __traits(getMember, conf, llmMemberName) = json[yamlKey].floating;
                        } else static if (isIntegral!Type) {
                            auto raw = json[yamlKey].integer;
                            static if ((is(Type : uint) && llmMemberName.among("shortTermDays", "longTermDays",
                                    "tierPassIntervalHours")) || (is(Type == long)
                                    && llmMemberName.among("thresholdKb"))) {
                                if (raw < 0)
                                    throw new Exception(
                                            "config key '" ~ llmMemberName
                                            ~ "' must be non-negative, got " ~ raw.to!string);
                            }
                            import std.exception : enforce;

                            static if (is(Type : uint)) {
                                if (raw < 0) {
                                    throw new Exception(
                                            "config key '" ~ llmMemberName
                                            ~ "' must be non-negative");
                                }
                            }
                            __traits(getMember, conf, llmMemberName) = cast(Type) raw;
                        } else static if (is(Type == string[][string])) {
                            foreach (key, ref JSONValue valArr; json[yamlKey].object) {
                                string[] vals;
                                foreach (v; valArr.array) {
                                    vals ~= v.str;
                                }
                                __traits(getMember, conf, llmMemberName)[key] = vals;
                            }
                        } else static if (is(Type == string[string])) {
                            foreach (key, ref JSONValue val; json[yamlKey].object) {
                                __traits(getMember, conf, llmMemberName)[key] = val.str;
                            }
                        } else static if (isNullableType!Type && is(NullableInner!Type == bool)) {
                            // Nullable!bool (per-model toolBroker override):
                            // present scalar replaces, absent or JSON-null
                            // keeps the Nullable unset.
                            auto val = json[yamlKey];
                            if (val.type != JSONType.NULL) {
                                __traits(getMember, conf, llmMemberName) = Nullable!bool(
                                        val.boolean);
                            }
                        } else static if (isNullableType!Type
                                && is(NullableInner!Type == CompressionMode)) {
                            // Per-model AgentsMd override (Nullable!CompressionMode):
                            // present spelling replaces, absent or JSON-null
                            // keeps the Nullable unset.
                            auto val = json[yamlKey];
                            if (val.type != JSONType.NULL) {
                                __traits(getMember, conf, llmMemberName) = Nullable!CompressionMode(
                                        compressionModeFromYaml(val.str));
                            }
                        } else static if (isNullableType!Type && is(NullableInner!Type : string[])) {
                            alias InnerT = NullableInner!Type;
                            auto val = json[yamlKey];
                            if (val.type != JSONType.NULL) {
                                __traits(getMember, conf, llmMemberName) = Nullable!InnerT(val.array.map!(a => a.str)
                                        .array);
                            }
                        } else static if (is(Type == GroupConfig[string])) {
                            auto val = json[yamlKey];
                            if (val.type != JSONType.NULL) {
                                __traits(getMember, conf, llmMemberName) = Type.init;
                                foreach (key, ref JSONValue groupVal; val.object) {
                                    __traits(getMember, conf, llmMemberName)[key] = applyConfig(GroupConfig.init,
                                            groupVal, warn);
                                }
                            }
                        } else static if (is(Type == McpServerConfig[string])) {
                            auto val = json[yamlKey];
                            if (val.type != JSONType.NULL) {
                                __traits(getMember, conf, llmMemberName) = Type.init;
                                foreach (key, ref JSONValue serverVal; val.object) {
                                    __traits(getMember, conf, llmMemberName)[key] = applyConfig(McpServerConfig.init,
                                            serverVal, warn);
                                }
                            }
                        } else static if (isNullableType!Type
                                && is(NullableInner!Type == GroupConfig[string])) {
                            alias InnerT = NullableInner!Type;
                            auto val = json[yamlKey];
                            if (val.type != JSONType.NULL) {
                                InnerT groups;
                                foreach (key, ref JSONValue groupVal; val.object) {
                                    groups[key] = applyConfig(GroupConfig.init, groupVal, warn);
                                }
                                __traits(getMember, conf, llmMemberName) = Nullable!InnerT(groups);
                            }
                        } else static if (is(Type : string[])) {
                            __traits(getMember, conf, llmMemberName) = json[yamlKey].array.map!(a => a.str)
                                .array;
                        } else static if (is(Type : EmbedConfig)) {
                            __traits(getMember, conf, llmMemberName) = embedConfigFromValue(json[yamlKey],
                                    warn);
                        } else static if (isNullableType!Type
                                && isAggregateType!(NullableInner!Type)) {
                            // Handle Nullable!T for aggregate types (e.g., Nullable!VisionModelConfig)
                            alias InnerT = NullableInner!Type;
                            auto val = json[yamlKey];
                            if (val.type != JSONType.NULL) {
                                auto innerConf = InnerT.init;
                                __traits(getMember, conf, llmMemberName) = Nullable!InnerT(applyConfig(innerConf,
                                        val, warn));
                            }
                        } else static if (isAggregateType!Type) {
                            __traits(getMember, conf, llmMemberName) = applyConfig(__traits(getMember,
                                    conf, llmMemberName), *(yamlKey in json), warn);
                        }
                    } catch (Exception e) {
                        warn(logger.LogLevel.warning,
                                format!"unable to read '%s': %s"(llmMemberName, e.msg));
                    }
                } else {
                    logger.tracef("using default value for %s:%s", ConfigT.stringof, llmMemberName);
                }
            }
        }
    }

    foreach (k; json.object.byKey.filter!(a => a !in used)) {
        static if (is(typeof(conf.unknownYamlKeys)))
            conf.unknownYamlKeys ~= k;
        warn(logger.LogLevel.warning,
                format!"Unknown configuration key %s.%s"(ConfigT.stringof, k));
    }

    logger.trace("apply config done: " ~ ConfigT.stringof);
    return conf;
}

/// Rendered warnings for models configured without API keys. Called from
/// validateConfig(), which renders them via logger.warningf exactly as
/// before - production log output is byte-identical. The "To suppress these
/// warnings..." footer is part of the data (rendered at the boundary like
/// the rest).
private string[] checkApiKeyWarnings(LlmConfig conf) {
    string[] warnings;

    void warnOrNot(ref ServerConfig conf, string name, string helpText) {
        if (conf.warnIfNoApiKey && getEnvApiKey(conf.apiKeyEnv).empty) {
            warnings ~= i"No API key found in environment variable '$(conf.apiKeyEnv)' for $(
                    helpText): $(name)".text;
        }

        if (!conf.jsonFields.empty) {
            try {
                auto dummy = parseJSON(conf.jsonFields);
            } catch (Exception e) {
                warnings ~= i"Unable to parse jsonFields '$(conf.jsonFields)' in model config '$(
                        name)': $(e.msg)".text;
            }
        }
    }

    foreach (model; conf.codeModels) {
        warnOrNot(model.server, model.display, "code model");
    }

    if (!conf.summaryModel.server.url.empty) {
        warnOrNot(conf.summaryModel.server, conf.summaryModel.modelName, "summary model");
    }

    if (!conf.visionModel.isNull && !conf.visionModel.get.server.url.empty) {
        warnOrNot(conf.visionModel.get.server, conf.visionModel.get.modelName, "vision model");
    }

    conf.embedConfig.match!((RemoteEmbedConfig r) {
        warnOrNot(r.server, r.modelName, "embed model");
    }, (LocalEmbedConfig) {} // No API key needed for local embed
    );

    if (!warnings.empty) {
        warnings ~= "To suppress these warnings, set 'warnIfNoApiKey' to false or provide the an environment variable with the API key.";
    }

    return warnings;
}

/// Validate one escalation ladder of the nudge policy:
/// non-negative strike counts, and - only when the kind is enabled -
/// non-empty user-supplied file names. Empty lists are allowed (they resolve
/// to the kind's shipped defaults at load time); files of disabled kinds are
/// not validated here. `keyPath` names the offending block in messages
/// (e.g. "nudges.keepReasoning").
private void validateNudgeEscalation(string keyPath, in EscalationConfig esc) {
    if (esc.softStrikes < 0)
        throw new Exception(i"$(keyPath).softStrikes must be >= 0, got $(esc.softStrikes)".text);
    if (esc.hardStrikes < 0)
        throw new Exception(i"$(keyPath).hardStrikes must be >= 0, got $(esc.hardStrikes)".text);
    if (esc.softStrikes == 0 && esc.hardStrikes == 0)
        throw new Exception(keyPath
                ~ ": softStrikes and hardStrikes must not both be 0 (the escalation ladder would fail on the first strike)");
    if (esc.enabled) {
        import std.string : strip;

        foreach (i, file; esc.softNudges)
            if (file.strip().empty)
                throw new Exception(i"$(keyPath).softNudges[$(i)] must not be an empty file name"
                        .text);
        foreach (i, file; esc.hardNudges)
            if (file.strip().empty)
                throw new Exception(i"$(keyPath).hardNudges[$(i)] must not be an empty file name"
                        .text);
    }
}

/// Validate a whole nudge policy (NudgeConfig structs): both escalation
/// ladders, the compression threshold range and its `>= 0.9` warning, and the
/// feedback floors. `keyPath` names the block in messages (e.g. "nudges" for
/// the global default, "codeModels[0].nudges" for a per-model wholesale
/// override). Files of disabled kinds are neither loaded nor validated here.
private string[] validateNudgeConfig(string keyPath, in NudgeConfig n) {
    string[] warnings;
    validateNudgeEscalation(keyPath ~ ".keepReasoning", n.keepReasoning);
    validateNudgeEscalation(keyPath ~ ".recovery", n.recovery);

    immutable forcedCompression = 0.9; // the hard-coded forced point
    if (!(n.compression.threshold > 0.0) || !(n.compression.threshold < 1.0))
        throw new Exception(i"$(keyPath).compression.threshold must be in (0.0, 1.0) and below 0.9 to ever fire (values in [0.9, 1.0) only warn), got $(
                n.compression.threshold)".text);
    if (n.compression.enabled && n.compression.threshold >= forcedCompression)
        warnings ~= format("%s.compression.threshold %s is at or above the forced-compression point %.1f — the advisory compression nudge can never fire",
                keyPath, n.compression.threshold, forcedCompression);

    if (n.feedback.intervalSecs < 1)
        throw new Exception(i"$(keyPath).feedback.intervalSecs must be >= 1, got $(
                n.feedback.intervalSecs) (with enabled: false the value is ignored; 0 would warn after every tool call)"
                .text);
    if (n.feedback.minToolCalls < 1)
        throw new Exception(i"$(keyPath).feedback.minToolCalls must be >= 1, got $(
                n.feedback.minToolCalls) (with enabled: false the value is ignored; 0 would warn after every tool call)"
                .text);

    return warnings;
}
/// Validate LlmConfig after JSON parsing. Throws on validation failure.
void validateConfig(LlmConfig conf) {
    if (conf.codeModels.length <= 0)
        throw new Exception(
                "No code models configured. 'codeModels' array or 'codeModel' object is required in configuration.");

    // Validate activeCodeModelIndex is within bounds
    if (conf.activeCodeModelIndex < 0 || conf.activeCodeModelIndex >= conf.codeModels.length)
        throw new Exception(i"activeCodeModelIndex $(conf.activeCodeModelIndex) is out of bounds (codeModels count: $(
                conf.codeModels.length))".text);

    foreach (i, model; conf.codeModels) {
        if (model.modelName.empty)
            throw new Exception(i"codeModels[$(i)].modelName must not be empty".text);
        if (model.display.empty)
            throw new Exception(i"codeModels[$(i)].display must not be empty".text);
        if (model.server.url.empty)
            throw new Exception(i"codeModels[$(i)].server.url must not be empty for $(
                    model.modelName)".text);
    }

    if (!conf.visionModel.isNull) {
        auto vm = conf.visionModel.get;
        if (vm.server.url.empty)
            throw new Exception("visionModel.server.url must not be empty");
    }

    if (conf.toolLimits.readFileMaxLines < 1)
        throw new Exception("toolLimits.readFileMaxLines must be >= 1");
    if (conf.toolLimits.editFileMaxLines < 1)
        throw new Exception("toolLimits.editFileMaxLines must be >= 1");
    if (conf.toolLimits.maxDirEntries < 1)
        throw new Exception("toolLimits.maxDirEntries must be >= 1");
    if (conf.toolLimits.grepMaxResults < 1)
        throw new Exception("toolLimits.grepMaxResults must be >= 1");
    if (conf.toolLimits.maxSummaryLength < 1)
        throw new Exception("toolLimits.maxSummaryLength must be >= 1");
    if (conf.toolLimits.maxTopicLength < 1)
        throw new Exception("toolLimits.maxTopicLength must be >= 1");
    if (conf.toolLimits.maxTopK < 1)
        throw new Exception("toolLimits.maxTopK must be >= 1");
    if (conf.toolLimits.maxArgLength < 1)
        throw new Exception("toolLimits.maxArgLength must be >= 1");

    // The message bus block: numeric caps, root identity and the topics granted at registration.
    // The struct invariant documents the caps but is inert without an explicit constructor, so the caps are checked here (same style as the toolLimits block above). Topic rules match the tool-facing ones (alphanumeric + underscore, bounded by toolLimits.maxTopicLength).
    import std.algorithm.searching : any, canFind;
    import std.ascii : isAlphaNum;

    if (conf.messageBus.maxDataBytes < 1)
        throw new Exception("messageBus.maxDataBytes must be >= 1");
    if (conf.messageBus.maxTopics < 1)
        throw new Exception("messageBus.maxTopics must be >= 1");
    if (conf.messageBus.maxMessagesPerSession < 0)
        throw new Exception("messageBus.maxMessagesPerSession must be >= 0 (0 = unlimited)");
    if (conf.messageBus.maxMessagesPerTurn < 0)
        throw new Exception("messageBus.maxMessagesPerTurn must be >= 0 (0 = unlimited)");
    if (conf.messageBus.rootId.length == 0)
        throw new Exception("messageBus.rootId must not be empty");
    if (!messageBusRoles.canFind(conf.messageBus.rootRole))
        throw new Exception(i"messageBus.rootRole '$(conf.messageBus.rootRole)' is not one of $(
                messageBusRoles)".text);
    foreach (name; conf.messageBus.rootSubscriptions) {
        if (name.empty)
            throw new Exception("messageBus.rootSubscriptions must not contain an empty topic name");
        if (name.length > conf.toolLimits.maxTopicLength)
            throw new Exception(i"messageBus.rootSubscriptions: topic '$(name)' is longer than toolLimits.maxTopicLength ($(
                    conf.toolLimits.maxTopicLength))".text);
        if (name.any!(c => !c.isAlphaNum && c != '_'))
            throw new Exception(i"messageBus.rootSubscriptions: topic '$(name)' may only contain alphanumeric characters and underscores [0-9,a-z,A-Z,_]"
                    .text);
    }

    // An invalid regex aborts startup: the compile check throws here,
    // outside applyConfig's per-member warning path.
    foreach (w; validateCategoryFilter("toolLimits.filesystem", "read",
            conf.toolLimits.filesystem.read))
        logger.warning(w);
    foreach (w; validateCategoryFilter("toolLimits.filesystem", "write",
            conf.toolLimits.filesystem.write))
        logger.warning(w);

    // Empty patterns in the start-location block warn here; an invalid regex
    // aborts the load before the preflight can run.
    foreach (w; validateStartLocation(conf))
        logger.warning(w);

    if (conf.tui.maxWidth != 0 && (conf.tui.maxWidth < 40 || conf.tui.maxWidth > 10_000))
        throw new Exception(i"tui.maxWidth must be 0 or in [40, 10000], got $(conf.tui.maxWidth)"
                .text);
    if (conf.tui.idleParkMs != 0 && (conf.tui.idleParkMs < 4 || conf.tui.idleParkMs > 1000))
        throw new Exception(i"tui.idleParkMs must be 0 or in [4, 1000], got $(conf.tui.idleParkMs)"
                .text);
    if (conf.tui.fonts.length > maxFontChainEntries)
        throw new Exception(i"tui.fonts must hold at most $(maxFontChainEntries) entries, got $(
                conf.tui.fonts.length)".text);

    if (conf.ragConfig.busyTimeoutMs < 0)
        throw new Exception(i"ragConfig.busyTimeoutMs must be >= 0, got $(
                conf.ragConfig.busyTimeoutMs) ms".text);

    if (conf.ragConfig.autoOptimizeThreshold < 0)
        throw new Exception(i"ragConfig.autoOptimizeThreshold must be >= 0, got $(
                conf.ragConfig.autoOptimizeThreshold)".text);

    if (conf.ragConfig.autoOptimizeCheckIntervalMin < 1)
        throw new Exception(i"ragConfig.autoOptimizeCheckIntervalMin must be >= 1, got $(
                conf.ragConfig.autoOptimizeCheckIntervalMin) min".text);

    if (conf.ragConfig.mmrLambda <= 0.0 || conf.ragConfig.mmrLambda > 1.0)
        throw new Exception(i"ragConfig.mmrLambda must be in (0.0, 1.0], got $(
                conf.ragConfig.mmrLambda)".text);

    if (conf.telemetry.syslog.enabled && conf.telemetry.syslog.ident.empty)
        throw new Exception(
                "telemetry.syslog.ident must not be empty while telemetry.syslog.enabled is true");

    // Nudge policy (NudgeConfig structs), global default and per-model
    // wholesale overrides. Files of disabled kinds are neither loaded
    // nor validated here.
    // Warnings are data: the nudge and API-key validators collect the
    // rendered warnings; the boundary caller renders them stage by stage, so
    // each stage's warnings go out before the next validation can throw -
    // the emission order holds on failure paths too.
    foreach (w; validateNudgeConfig("nudges", conf.nudges))
        logger.warning(w);
    foreach (i, model; conf.codeModels)
        if (!model.nudges.isNull)
            foreach (w; validateNudgeConfig(i"codeModels[$(i)].nudges".text, model.nudges.get))
                logger.warning(w);
    foreach (w; checkApiKeyWarnings(conf))
        logger.warning(w);
    foreach (w; validateDragDropConfig(conf.dragDrop))
        logger.warning(w);
}

/// Validate one include/exclude category. Every message names `keyPrefix`,
/// plus `subKey` when it is non-empty (`toolLimits.filesystem` + `read`,
/// `startLocation.filter` + `""`).
private string[] validateCategoryFilter(string keyPrefix, string subKey, CategoryFilter cat) {
    const key = subKey.empty ? keyPrefix : keyPrefix ~ "." ~ subKey;
    string[] warnings;

    foreach (_; cat.include.filter!(a => a.empty))
        warnings ~= key ~ ".include: empty pattern matches everything (include = allow-all)";
    foreach (_; cat.exclude.filter!(a => a.empty))
        warnings ~= key ~ ".exclude: empty pattern matches everything (exclude = deny-all)";

    // Compile each pattern individually so the abort names the key and pattern
    void compileCheck(string where, string pattern) {
        try {
            ReFilter([pattern], []);
        } catch (Exception e) {
            throw new Exception(where ~ ": invalid regex '" ~ pattern ~ "': " ~ e.msg);
        }
    }

    foreach (p; cat.include)
        compileCheck(key ~ ".include", p);
    foreach (p; cat.exclude)
        compileCheck(key ~ ".exclude", p);

    ReFilter(cat.include, cat.exclude); // full construction, discarded
    return warnings;
}

/// Start-location rules: empty patterns warn (an empty include allows everything,
/// an empty exclude denies everything) and so does an empty configured subject,
/// which the preflight skips instead of substituting the CWD. Subject warnings need
/// a configured filter - without one the preflight never runs. An invalid regex
/// throws, outside applyConfig's per-member warning path.
private string[] validateStartLocation(LlmConfig conf) {
    string[] warnings = validateCategoryFilter("startLocation.filter", "",
            conf.startLocation.filter);
    const enabled = !(conf.startLocation.filter.include.empty
            && conf.startLocation.filter.exclude.empty);
    if (enabled && conf.workArea.empty)
        warnings ~= "startLocation: the configured workArea is empty - the start-location preflight skips it (no CWD substitution)";
    if (enabled && conf.dataDir.empty)
        warnings ~= "startLocation: the configured dataDir is empty - the start-location preflight skips it (no CWD substitution)";
    return warnings;
}

// The `dragDrop` table's rules.
// Throws on a destination that is not a workarea-relative path (empty,
// absolute, containing a '..' segment, or the workarea root '.'), on a
// conversionTimeout that my.parseDuration would reject, on a converter
// rule without extensions or without a command, and on a non-positive
// ragSync.maxFileKb or ragSync.batchFiles.
private string[] validateDragDropConfig(DragDropConfig dd) {
    import std.algorithm.searching : canFind;
    import std.array : split;

    string[] warnings;

    if (dd.destination.empty)
        throw new Exception("dragDrop.destination must not be empty");
    if (dd.destination.startsWith("/"))
        throw new Exception(i"dragDrop.destination must be a workarea-relative path, got '$(
                dd.destination)'".text);
    foreach (seg; dd.destination.split("/"))
        if (seg == "..")
            throw new Exception(i"dragDrop.destination must not contain a '..' segment, got '$(
                    dd.destination)'".text);
    if (dd.destination == ".")
        throw new Exception("dragDrop.destination must not be the workarea root '.'");

    if (dd.conversionTimeout.empty)
        throw new Exception("dragDrop.conversionTimeout must not be empty");

    try {
        import my.parse : parseDuration;

        parseDuration(dd.conversionTimeout);
    } catch (Exception e) {
        throw new Exception(i"dragDrop.conversionTimeout: $(e.msg)".text);
    }

    foreach (i, rule; dd.converters) {
        if (rule.extensions.empty)
            throw new Exception(i"dragDrop.converters[$(i)].extensions must not be empty".text);
        if (rule.command.empty)
            throw new Exception(i"dragDrop.converters[$(i)].command must not be empty".text);
    }

    foreach (i, rule; dd.converters)
        foreach (ext; rule.extensions)
            foreach (j, later; dd.converters[i + 1 .. $])
                if (later.extensions.canFind(ext))
                    warnings ~= format!"dragDrop.converters: extension '%s' is listed by both converters[%s] and converters[%s]; the first match wins"(
                            ext, i, i + 1 + j);

    if (dd.ragSync.maxFileKb <= 0)
        throw new Exception("dragDrop.ragSync.maxFileKb must be positive");
    if (dd.ragSync.batchFiles <= 0)
        throw new Exception("dragDrop.ragSync.batchFiles must be positive");
    return warnings;
}

/// The discovery meta-tools (listToolTags, then toolSearch). They
/// must stay out of the discovery vocabulary: a group
/// with a description that contains a meta-tool advertises it in
/// discovery (the vocabulary is what the model sees). A meta-tool
/// itself is infrastructure, not a capability - describing a group
/// around it entangles the vocabulary with plumbing, and if that group
/// is hidden the discovery tool starts hidden: the loop would die with
/// the very tools it is meant to reveal. Undescribed (or ungrouped)
/// meta-tool names stay silent here. The UDA-side test lives next to
/// the tools (tool_call/discovery.d + search.d); this is the registry-
/// side startup warning (warnings only).
///
/// Membership is checked config-side only (`g.tools`); runtime
/// `RegFunction.tags` naming a group (the MCP fallback) is not
/// consulted, so a runtime-tagged tool shadowing a meta-tool name
/// inside a described group would be advertised without this warning.
///
/// Takes the resolved block (the caller owns it) plus the warning
/// label ("toolBroker" for the global block, "model '<name>'
/// toolBroker" for a model's resolved view); the two meta-tool names
/// live ONLY here, so a third discovery meta-tool means touching one
/// line. The helper stays import-light and trivially testable.
string[] discoveryMetaToolTagWarnings(const ToolBrokerConfig resolved, string label) @safe {
    import std.algorithm : canFind;

    string[] warnings;
    foreach (name; ["listToolTags", "toolSearch"]) {
        string[] described;
        foreach (a; resolved.groups.byKeyValue.filter!(a => !a.value.description.empty
                && a.value.tools.canFind(name)))
            described ~= a.key;
        if (!described.empty) {
            auto list = described.join(", ");
            warnings ~= i"$(label): discovery meta-tool '$(name)' is described via group(s) [$(list)] - it would be advertised in discovery; keep meta-tools ungrouped (or undescribed)"
                .text;
        }
    }
    return warnings;
}

static import llm.tool_call;

/// Startup validation (neverHide + group sanity + typo protection).
/// Warnings only - never fatal. Not `pure`: reads the global tool
/// registry. Returns the warnings; the caller (Agent ctor) logs them.
/// Reads the tool registry (populated by shared static ctors, which run
/// before main), so it is only meaningful after module construction.
///
/// Per-model `toolBroker` overrides are validated too, on their RESOLVED
/// view (global + model merged): a model entry may name a group that only
/// the global block defines. A finding for the global block therefore
/// repeats under each overridden model's label - the model's effective
/// view genuinely has the issue, and fixing the global block clears it
/// for every model. The migration warning stays global-only.
///
/// Duplicate group names are NOT checked - within one YAML mapping the
/// composer collapses duplicate keys at load, and the global-vs-model
/// merge is per entry by name, so a duplicate cannot arise. Group
/// sanity + typo-protection rules are shared by the global `toolBroker`
/// block and each model's resolved view. `label` prefixes each warning
/// ("toolBroker" for the global block, "model '<name>' toolBroker" for a
/// model's resolved view) so the user can tell which block to fix.
private string[] brokerBlockWarnings(ToolBrokerConfig resolved,
        llm.tool_call.RegFunction[string] registry, string label) @safe {
    import std.algorithm : canFind, filter;
    import llm.tool_call : RegFunction;

    string[] warnings;

    // Group sanity: a listed tool that is not registered cannot be
    // grouped (a typo means it silently stays ungrouped/alwaysOn), and an
    // empty UNDESCRIBED group is inert config - an empty DESCRIBED group is
    // a valid runtime-vocabulary preset (MCP tools arrive via
    // onToolRegistryChanged after construction). Group names are sorted for a
    // deterministic warning order.
    string[] groupNames;
    foreach (gname, _; resolved.groups)
        groupNames ~= gname;
    groupNames.sort;
    foreach (gname; groupNames) {
        auto g = resolved.groups[gname];
        if (g.tools.empty && g.description.empty) {
            warnings ~= i"$(label): group '$(gname)' has an empty tools list and an empty description - it is inert; give it tools or a description, or drop it"
                .text;
            continue;
        }
        foreach (tool; g.tools)
            if (tool !in registry)
                warnings ~= i"$(label): group '$(gname)' lists '$(tool)' which is not in the registry - a typo means it silently stays ungrouped (alwaysOn)"
                    .text;
    }

    // A hiddenTags or alwaysOn entry that names neither a defined group
    // nor a registered tool can never have an effect - almost certainly
    // a misspelling.
    foreach (entry; resolved.hiddenTags)
        if (entry !in resolved.groups && entry !in registry)
            warnings ~= i"$(label).hiddenTags: '$(entry)' names neither a group nor a registered tool"
                .text;
    foreach (entry; resolved.alwaysOn)
        if (entry !in resolved.groups && entry !in registry)
            warnings ~= i"$(label).alwaysOn: '$(entry)' names neither a group nor a registered tool"
                .text;

    // The discovery meta-tools must stay out of the discovery vocabulary
    // (see discoveryMetaToolTagWarnings); a described group containing one
    // warns.
    warnings ~= discoveryMetaToolTagWarnings(resolved, label);

    return warnings;
}

string[] validateToolBrokerConfig(LlmConfig conf) @safe {
    import std.algorithm : canFind;
    import llm.tool_call : RegFunction, getFunctions;

    string[] warnings;

    // Registry lookup: name -> tags (empty tags = alwaysOn).
    RegFunction[string] registry;
    foreach (func; getFunctions)
        registry[func.name] = func;

    // A neverHide tool is too important to hide silently - a name that is
    // not in the registry cannot be protected, so warn. Global block only:
    // a ToolBrokerOverride has no neverHideTools field.
    foreach (name; conf.toolBroker.neverHideTools.filter!(name => name !in registry)) {
        warnings ~= i"neverHideTools: tool '$(name)' is not in the registry - it cannot be protected from hiding"
            .text;
    }

    // The global block's rules, then each model override's resolved view
    // (see the per-model note in the doc). A fully-unset override resolves
    // to the global block and is skipped.
    warnings ~= brokerBlockWarnings(conf.toolBroker, registry, "toolBroker");
    foreach (model; conf.codeModels) {
        auto over = model.toolBroker;
        if (over.enabled.isNull && over.hiddenTags.isNull
                && over.alwaysOn.isNull && over.groups.isNull)
            continue;
        warnings ~= brokerBlockWarnings(resolveToolBrokerConfig(conf, model),
                registry, "model '" ~ model.modelName ~ "' toolBroker");
    }

    // Migration: a toolBroker block still carrying the removed
    // toolTagDescriptions key (collected by applyConfig at parse time)
    // points at the groups replacement.
    if (conf.toolBroker.unknownYamlKeys.canFind("toolTagDescriptions"))
        warnings ~= "toolBroker: 'toolTagDescriptions' was removed - move each tag's description to a 'groups' entry (group name: description, tools list)";

    return warnings;
}

alias applyLlmConfig = applyConfig!LlmConfig;

/// Returns the key from the environment variable, or "" if not set.
string getEnvApiKey(string envVariable) {
    import std.process : environment;

    return environment.get(envVariable, null);
}

/// Replace magic words in text with actual paths.
/// Supports @{llmfun} (binary directory) and @{llmfun_workarea} (workarea path).
auto replaceMagicWord(T)(T variable, AbsolutePath workArea) @safe nothrow {
    import std.path : dirName;
    import std.file : thisExePath;
    import std.string : replace;

    immutable BinaryMagic = "@{llmfun}";
    immutable WorkareaMagic = "@{llmfun_workarea}";

    string s;
    static if (is(T == Path) || is(T == AbsolutePath)) {
        s = variable.toString;
    } else {
        s = variable;
    }

    auto result = s.replace(WorkareaMagic, workArea.toString);
    try {
        result = result.replace(BinaryMagic, thisExePath.dirName);
    } catch (Exception e) {
        try {
            logger.warningf("Unable to replace %s with llmfun executables path in variable with content: %s",
                    WorkareaMagic, variable);
        } catch (Exception e) {
        }
    }

    static if (!is(T : string))
        return T(result);
    else
        return result;
}

/// Apply magic word substitution to all values in an options map.
/// Keys are not modified. Supports @{llmfun} and @{llmfun_workarea}.
string[][string] replaceContainerMagicWords(string[][string] options, AbsolutePath workArea) @safe nothrow {
    string[][string] result;
    try {
        foreach (key, values; options) {
            string[] newValues;
            foreach (v; values) {
                newValues ~= replaceMagicWord(v, workArea);
            }
            result[key] = newValues;
        }
    } catch (Exception e) {
        // fix for ldc-1.40. Remove when min compiler is updated
    }
    return result;
}

/// Expand magic words llmfun, llmfun_workarea, llmfun_src, llmfun_dst.
string[] replaceConverterMagicWords(string[] command, AbsolutePath src,
        AbsolutePath dst, AbsolutePath workArea) @safe nothrow {
    import std.algorithm : canFind;
    import std.string : replace;

    immutable SrcMagic = "@{llmfun_src}";
    immutable DstMagic = "@{llmfun_dst}";

    string[] result;
    try {
        bool srcReferenced;
        bool dstReferenced;
        foreach (element; command) {
            srcReferenced = srcReferenced || element.canFind(SrcMagic);
            dstReferenced = dstReferenced || element.canFind(DstMagic);
            result ~= element.replace(SrcMagic, src.toString).replace(DstMagic,
                    dst.toString).replaceMagicWord(workArea);
        }
        if (!srcReferenced)
            result ~= src.toString;
        if (!dstReferenced)
            result ~= dst.toString;
    } catch (Exception e) {
        // fix for ldc-1.40. Remove when min compiler is updated
    }
    return result;
}

@("@{llmfun_workarea} in a value expands to the workarea path") unittest {
    auto result = replaceMagicWord!string("@{llmfun_workarea}/file.txt",
            AbsolutePath("/my/workarea"));
    assert(result == "/my/workarea/file.txt", result);
}

@("@{llmfun} in a value expands to the llmfun binary directory") unittest {
    auto result = replaceMagicWord!string("@{llmfun}/bin/tool", AbsolutePath("/my/workarea"));
    assert(result == i"$(thisExePath.dirName)/bin/tool".text);
}

@("a value with both magic words expands both") unittest {
    auto result = replaceMagicWord!string(
            "-v @{llmfun_workarea}:/work -v @{llmfun}/data:/data", AbsolutePath("/my/work"));
    assert(result == i"-v /my/work:/work -v $(thisExePath.dirName)/data:/data".text);
}

@("no magic words, values unchanged") unittest {
    auto result = replaceMagicWord!string("just a plain string", AbsolutePath("/my/workarea"));
    assert(result == "just a plain string");
}

@("an empty options map yields an empty result") unittest {
    string[][string] options;
    auto result = replaceContainerMagicWords(options, AbsolutePath("/work"));
    assert(result.length == 0);
}

@("keys pass through unchanged; only values expand") unittest {
    string[][string] options;
    options["@{llmfun_workarea}"] = ["@{llmfun_workarea}/path"];
    auto result = replaceContainerMagicWords(options, AbsolutePath("/work"));
    assert(result.length == 1);
    assert(result["@{llmfun_workarea}"][0] == "/work/path");
}

@("every value in an options array expands") unittest {
    string[][string] options;
    options["mounts"] = ["-v", "@{llmfun_workarea}:/w", "@{llmfun}/data:/d"];
    auto result = replaceContainerMagicWords(options, AbsolutePath("/work"));
    assert(result["mounts"][0] == "-v");
    assert(result["mounts"][1] == "/work:/w");
    assert(result["mounts"][2] == i"$(thisExePath.dirName)/data:/d".text);
}

@("converter invocation: all four magic words substitute in one command") unittest {
    string[] command = [
        "wrap", "@{llmfun_workarea}", "@{llmfun}", "@{llmfun_dst}",
        "@{llmfun_src}"
    ];
    auto result = replaceConverterMagicWords(command, AbsolutePath("/drop/in.md"),
            AbsolutePath("/wa/out.md"), AbsolutePath("/wa"));
    assert(result == [
        "wrap", "/wa", i"$(thisExePath.dirName)".text, "/wa/out.md", "/drop/in.md"
    ], result.to!string);
}

@("converter invocation: unreferenced src/dst are appended as trailing args") unittest {
    string[] command = ["tool", "-f", "@{llmfun_src}"];
    auto result = replaceConverterMagicWords(command, AbsolutePath("/drop/in.md"),
            AbsolutePath("/wa/out.md"), AbsolutePath("/wa"));
    assert(result == ["tool", "-f", "/drop/in.md", "/wa/out.md"], result.to!string);
}

@("a plain [tool] converter command still gets src/dst appended") unittest {
    auto result = replaceConverterMagicWords(["tool"], AbsolutePath("/drop/in.md"),
            AbsolutePath("/wa/out.md"), AbsolutePath("/wa"));
    assert(result == ["tool", "/drop/in.md", "/wa/out.md"], result.to!string);
}

@("job-word expansion is order-safe against @{llmfun}") unittest {
    import std.algorithm : canFind;

    // The job words contain a closing brace, so @{llmfun} never matches
    // inside them; expanding @{llmfun} first must not corrupt them.
    assert("@{llmfun_src}".canFind("@{llmfun}") == false,
            "@{llmfun} must not be a substring of @{llmfun_src}");
    auto result = replaceConverterMagicWords([
        "t", "@{llmfun}/bin", "@{llmfun_src}"
    ], AbsolutePath("/drop/in.md"), AbsolutePath("/wa/out.md"), AbsolutePath("/wa"));
    assert(result == [
        "t", i"$(thisExePath.dirName)/bin".text, "/drop/in.md", "/wa/out.md"
    ], result.to!string);
}

@("the parse-time pass does NOT expand the job words (D3)") unittest {
    // The parse-time pass is replaceMagicWord: a non-converter config
    // value carrying a job word must stay unexpanded.
    auto result = replaceMagicWord!string("@{llmfun_src}/out.md", AbsolutePath("/my/workarea"));
    assert(result == "@{llmfun_src}/out.md", result);
    auto result2 = replaceMagicWord!string("-o @{llmfun_dst}", AbsolutePath("/my/workarea"));
    assert(result2 == "-o @{llmfun_dst}", result2);
}

@("a string[][string] options block loads into the options field") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    struct TestConfig {
        string[][string] options;
    }

    auto tmpDir = buildPath("llmfun_test", "config_" ~ __LINE__.to!string);
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `options:
  security: ["--read-only"]
  network: ["--network", "none"]
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyConfig!(TestConfig)(TestConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.options.length == 2);
    assert(conf.options["security"] == ["--read-only"]);
    assert(conf.options["network"] == ["--network", "none"]);
}

@("a valid enum member name selects that member; an invalid one keeps the default") unittest {
    auto ec = embedConfigFromValue(parseJSON(`{"type": "local", "mode": "cpu"}`));
    ec.match!((LocalEmbedConfig l) {
        assert(l.mode == EmbedMode.cpu, "mode: cpu must parse");
    }, (RemoteEmbedConfig) { assert(false, "expected a local embed config"); });

    ec = embedConfigFromValue(parseJSON(`{"type": "local", "mode": "gpu"}`));
    ec.match!((LocalEmbedConfig l) {
        assert(l.mode == EmbedMode.gpu, "mode: gpu must parse");
    }, (RemoteEmbedConfig) { assert(false, "expected a local embed config"); });

    // Absent mode keeps the default.
    ec = embedConfigFromValue(parseJSON(`{"type": "local"}`));
    ec.match!((LocalEmbedConfig l) {
        assert(l.mode == EmbedMode.cpu, "absent mode must default to cpu");
    }, (RemoteEmbedConfig) { assert(false, "expected a local embed config"); });

    // Invalid member name: warns (not fails silently) and keeps the default.
    auto conf = applyConfig!(LocalEmbedConfig)(LocalEmbedConfig.init,
            parseJSON(`{"mode": "bogus"}`));
    assert(conf.mode == EmbedMode.cpu, "invalid mode must fall back to the default");
}

@("explicit config path always loads regardless of trusted-config") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "trustedconfig_1");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    // Create a config file with a custom value we can check
    auto configFile = buildPath(tmpDir, "test_config.yaml");
    string configYaml = `sandboxConfig:
  maxOutputBytes: 42
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(configFile, "w").write(configYaml);

    // Explicit config path should always load
    auto conf = readConfig(configFile.Path, silent: true, noCwdConfig: false,
            trustedConfig: false, includeSystemConfig: false);
    assert(conf.sandboxConfig.maxOutputBytes == 42);
}

@("--no-cwd-config skips CWD config entirely") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "trustedconfig_2");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto configFile = buildPath(tmpDir, ".llmfun.yaml");
    string configYaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(configFile, "w").write(configYaml);

    // With --no-cwd-config, no CWD config should be loaded
    auto conf = readConfigInternal(Path.init, silent: true, noCwdConfig: true, trustedConfig: false,
            userCliWorkArea: tmpDir.Path, cwd: tmpDir.Path, systemConfigPath: Path.init);
    assert(conf.codeModels.empty, "No config should have been loaded: " ~ conf.to!string);

    // With workArea == CWD and no --trusted-config, the CWD config is skipped.
    conf = readConfigInternal(Path.init, silent: true, noCwdConfig: false, trustedConfig: false,
            userCliWorkArea: tmpDir.Path, cwd: tmpDir.Path, systemConfigPath: Path.init);
    assert(conf.codeModels.empty,
            "CWD config must be skipped when workArea == CWD without --trusted-config: "
            ~ conf.to!string);

    // with trusted it should load
    conf = readConfigInternal(Path.init, silent: true, noCwdConfig: false, trustedConfig: true,
            userCliWorkArea: tmpDir.Path, cwd: tmpDir.Path, systemConfigPath: Path.init);
    assert(!conf.codeModels.empty, "Config should have been loaded: " ~ conf.to!string);
}

@("the shipped config/example.yaml loads with its defaultOptions map intact") unittest {
    // Parse guard: the shipped file must load, and every defaultOptions item
    // must be a string (the merger's .str access would throw otherwise).
    import std.algorithm : canFind;

    auto json = loadYamlValue(Path("config/example.yaml"));
    foreach (key, val; json["sandboxConfig"]["defaultOptions"].object) {
        foreach (item; val.array) {
            assert(item.type == JSONType.STRING,
                    "defaultOptions['" ~ key ~ "'] item must be a string: " ~ item.to!string);
        }
    }

    // Full pipeline: the merged config must keep every defaultOptions entry.
    auto conf = readConfigInternal(Path("config/example.yaml"), silent: true, noCwdConfig: true,
            trustedConfig: false, userCliWorkArea: Path.init, cwd: Path.init,
            systemConfigPath: Path.init);
    auto opts = conf.sandboxConfig.defaultOptions;
    assert(opts.length == 8, "defaultOptions must have 8 keys, got " ~ opts.length.to!string);
    assert(opts["00_subcommand"] == ["run"]);
    assert(opts["01_cleanup"] == ["--rm"]);
    assert(opts["02_user"] == ["--user", "1000:1000"]);
    assert(opts["03_resources"] == ["--memory", "256m", "--cpus", "0.5"]);
    assert(opts["04_tmpfs"] == ["--tmpfs", "/tmp:rw,noexec,nosuid,size=64m"]);
    assert(opts["05_timeout"] == ["--stop-timeout", "60"]);
    assert(opts["06_network"] == ["--network", "none"]);
    assert(opts["entrypoint_shell"] == ["sh", "-c"]);

    // The tool-broker keys shipped in the example: groups + hiddenTags +
    // alwaysOn, an explicit kill switch (false, per model overridable), and
    // neverHideTools overriding the default (it un-hides taskDone).
    assert(!conf.toolBroker.enabled, "shipped example kill switch must be false");
    assert(conf.toolBroker.neverHideTools == ["taskDone"],
            "shipped example neverHideTools: " ~ conf.toolBroker.neverHideTools.to!string);

    // Groups: the shipped example defines workarea, pipeline, rag and msgbus (each exists so the hiddenTags entry below names a defined group and the example validates silently).
    assert(conf.toolBroker.groups.length == 4,
            "shipped example groups: " ~ conf.toolBroker.groups.keys.to!string);
    assert(conf.toolBroker.groups["workarea"] == GroupConfig("Files in the agent workarea: read/write/list/search",
            ["writeFile", "readFile", "editFile", "listDirectory", "grepFiles"]));
    assert(conf.toolBroker.groups["pipeline"].tools == ["pipelineOutput"]);
    assert(conf.toolBroker.groups["rag"].tools == [
        "queryBestMatch", "querySemantic", "queryTextSearch", "queryReadFile",
        "readRAGSource", "listRAGSources", "loadFileToRAG",
        "loadContentToRAG", "removeTopicFromRAG"
    ]);
    assert(conf.toolBroker.groups["msgbus"] == GroupConfig(
            "Agent-to-agent messaging: send, ask, publish, topics, timers",
            [
                "msgbusSend", "msgbusPublish", "msgbusAsk", "msgbusReply",
                "msgbusCreateTopic", "msgbusUnsubscribe", "msgbusTopics",
                "msgbusWake", "msgbusPauseAll", "msgbusResumeAll"
    ]));
    assert(conf.toolBroker.hiddenTags == ["workarea", "rag", "msgbus"]);
    assert(conf.toolBroker.alwaysOn == ["taskDone", "listToolTags"]);

    // Resolution: the model override wins per field - enabled flips to true,
    // the empty hiddenTags replaces the global non-empty list (unhide-all),
    // the workarea group is replaced wholesale, the other groups inherit.
    auto resolved = resolveToolBrokerConfig(conf, conf.codeModels[0]);
    assert(resolved.enabled, "model enabled: true must win");
    assert(resolved.hiddenTags.empty, "model hiddenTags: [] must replace the global list");
    assert(resolved.groups["workarea"] == GroupConfig("Fewer workarea tools for this model",
            ["readFile", "listDirectory"]));
    assert(resolved.groups["pipeline"].tools == ["pipelineOutput"],
            "groups the model does not name inherit the global entry");
    assert(resolved.groups["rag"].description == "RAG tools: search/add/remove/list");

    // The dragDrop table: parsed and validated as shipped (destination, backstop
    // timeout, the pandoc docx converter).
    assert(conf.dragDrop.destination == "dropped",
            "shipped example dragDrop.destination: " ~ conf.dragDrop.destination);
    assert(conf.dragDrop.conversionTimeout == "10 minutes",
            "shipped example dragDrop.conversionTimeout: " ~ conf.dragDrop.conversionTimeout);
    assert(conf.dragDrop.converters.length == 2,
            "shipped example dragDrop rules: " ~ conf.dragDrop.converters.length.to!string);
    assert(conf.dragDrop.converters[0].extensions == [".docx", ".doc"],
            "shipped example extensions");
    assert(conf.dragDrop.converters[0].command.canFind("@{llmfun_src}"),
            "shipped example command placeholders");
    assert(conf.dragDrop.converters[1].extensions == [".pdf"],
            "shipped example pdf rule extensions");
    assert(conf.dragDrop.converters[1].command.canFind("@{llmfun_dst}"),
            "shipped example pdf rule command placeholders");
    assert(resolved.alwaysOn == ["taskDone", "listToolTags"]);

    // The shipped messageBus block: enabled, 16 KiB payloads, 64 topics, no session/turn cap, the root identity and its one granted topic.
    assert(conf.messageBus.enabled, "shipped example must enable the bus");
    assert(conf.messageBus.maxDataBytes == 16_384,
            "shipped example maxDataBytes: " ~ conf.messageBus.maxDataBytes.to!string);
    assert(conf.messageBus.maxTopics == 64,
            "shipped example maxTopics: " ~ conf.messageBus.maxTopics.to!string);
    assert(conf.messageBus.maxMessagesPerSession == 0, "shipped example session cap is unlimited");
    assert(conf.messageBus.maxMessagesPerTurn == 0, "shipped example turn cap is unlimited");
    assert(conf.messageBus.rootId == "root", "shipped example root id");
    assert(conf.messageBus.rootRole == "supervisor", "shipped example root role");
    assert(conf.messageBus.rootSubscriptions == ["agents"], "shipped example root topics");

    // Silent-valid rule: zero warnings for the global block and the model's
    // resolved view (per-model overrides are validated on their resolved view).
    auto warns = validateToolBrokerConfig(conf);
    assert(warns.empty, warns.to!string);
}

@("tui.maxWidth parses from YAML into LlmConfig.tui.maxWidth") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_maxwidth_parse");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `tui:
  maxWidth: 255
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.tui.maxWidth == 255, "expected 255, got " ~ conf.tui.maxWidth.to!string);
}

@("absent tui key keeps the default maxWidth = 0") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_maxwidth_absent");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.tui.maxWidth == 0, "expected default 0, got " ~ conf.tui.maxWidth.to!string);
}

@("maxWidth below 40 is rejected by validateConfig") unittest {
    import std.path : buildPath;
    import std.stdio : File;
    import std.algorithm : canFind;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_maxwidth_toosmall");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
tui:
  maxWidth: 20
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.tui.maxWidth == 20, "parse must accept 20, got " ~ conf.tui.maxWidth.to!string);
    bool threw;
    string msg;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for maxWidth < 40");
    assert(canFind(msg, "tui.maxWidth"), "unexpected error message: " ~ msg);
}

@("maxWidth above 10000 is rejected by validateConfig") unittest {
    import std.path : buildPath;
    import std.stdio : File;
    import std.algorithm : canFind;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_maxwidth_toobig");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
tui:
  maxWidth: 999999
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.tui.maxWidth == 999999,
            "parse must accept 999999, got " ~ conf.tui.maxWidth.to!string);
    bool threw;
    string msg;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for maxWidth > 10000");
    assert(canFind(msg, "tui.maxWidth"), "unexpected error message: " ~ msg);
}

@("tui.idleParkMs parses from YAML into LlmConfig.tui.idleParkMs") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_idlepark_parse");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `tui:
  idleParkMs: 75
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.tui.idleParkMs == 75, "expected 75, got " ~ conf.tui.idleParkMs.to!string);
}

@("absent tui.idleParkMs keeps the struct default of 100") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_idlepark_absent");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `tui:
  maxWidth: 255
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.tui.idleParkMs == 100,
            "expected the struct default 100, got " ~ conf.tui.idleParkMs.to!string);
}

@("idleParkMs below 4 is rejected by validateConfig") unittest {
    import std.path : buildPath;
    import std.stdio : File;
    import std.algorithm : canFind;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_idlepark_toosmall");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
tui:
  idleParkMs: 2
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.tui.idleParkMs == 2, "parse must accept 2, got " ~ conf.tui.idleParkMs.to!string);
    bool threw;
    string msg;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for idleParkMs < 4");
    assert(canFind(msg, "tui.idleParkMs"), "unexpected error message: " ~ msg);
}

@("idleParkMs above 1000 is rejected by validateConfig") unittest {
    import std.path : buildPath;
    import std.stdio : File;
    import std.algorithm : canFind;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_idlepark_toobig");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
tui:
  idleParkMs: 1001
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.tui.idleParkMs == 1001,
            "parse must accept 1001, got " ~ conf.tui.idleParkMs.to!string);
    bool threw;
    string msg;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for idleParkMs > 1000");
    assert(canFind(msg, "tui.idleParkMs"), "unexpected error message: " ~ msg);
}

@("tui.fonts parses from YAML into LlmConfig.tui.fonts") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_fonts_parse");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `tui:
  fonts:
    - a.ttf
    - b.ttf
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.tui.fonts == ["a.ttf", "b.ttf"],
            "expected [a.ttf, b.ttf], got " ~ conf.tui.fonts.to!string);
}

@("absent tui.fonts keeps the empty default") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_fonts_absent");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `tui:
  maxWidth: 255
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.tui.fonts.empty, "expected the empty default, got " ~ conf.tui.fonts.to!string);
}

@("tui.fonts with more than 8 entries is rejected by validateConfig") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_fonts_toomany");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
tui:
  fonts:
`;
    foreach (i; 0 .. 9)
        yaml ~= i"    - font$(i).ttf\n".text;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.tui.fonts.length == 9,
            "parse must accept 9 entries, got " ~ conf.tui.fonts.length.to!string);
    bool threw;
    string msg;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for more than 8 tui.fonts entries");
    assert(canFind(msg, "tui.fonts"), "unexpected error message: " ~ msg);
}

@("8 tui.fonts entries pass validateConfig") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_fonts_eight_ok");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
tui:
  fonts:
`;
    foreach (i; 0 .. 8)
        yaml ~= i"    - font$(i).ttf\n".text;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.tui.fonts.length == 8,
            "parse must accept 8 entries, got " ~ conf.tui.fonts.length.to!string);
    validateConfig(conf);
}

@("tui.fonts entries expand @{llmfun_workarea} and @{llmfun} in resolvePaths") unittest {
    import std.algorithm : canFind;

    import llm.test_util : testArea;

    auto tmpDir = testArea("tui_fonts_magicwords");
    scope (exit)
        tmpDir.cleanup;

    LlmConfig conf;
    conf.workArea = Path(tmpDir.toString);
    conf.tui.fonts = ["@{llmfun_workarea}/f1.ttf", "@{llmfun}/f2.ttf"];
    conf.resolvePaths(false);
    assert(conf.tui.fonts[0] == tmpDir.toString ~ "/f1.ttf",
            "expected the workarea expansion, got " ~ conf.tui.fonts[0]);
    assert(!conf.tui.fonts[1].canFind("@{"), "@{llmfun} must be expanded, got " ~ conf.tui.fonts[1]);
}

@("a relative fonts path passes through resolvePaths unchanged") unittest {
    LlmConfig conf;
    conf.tui.fonts = ["fonts/fonts.ttf"];
    conf.resolvePaths(false);
    assert(conf.tui.fonts == ["fonts/fonts.ttf"],
            "a relative path must not be rewritten, got " ~ conf.tui.fonts[0]);
}

@("toolLimits.filesystem absent, empty block, and empty category block are all allow-all") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("config_fs_limits_allowall");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string baseYaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;

    // Block entirely absent: filter disabled.
    File(tmpFile, "w").write(baseYaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    auto rt = buildFilesystemFilterRuntime(conf.toolLimits);
    assert(!rt.enabled, "an absent toolLimits.filesystem block must disable the filter");

    // Explicitly empty block: still disabled.
    File(tmpFile, "w").write(baseYaml ~ "toolLimits:\n  filesystem: {}\n");
    conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    rt = buildFilesystemFilterRuntime(conf.toolLimits);
    assert(!rt.enabled, "an empty toolLimits.filesystem block must disable the filter");

    // Empty category block: allow-all for that category even when the
    // other category is configured (the empty category must not inherit
    // deny-all semantics).
    File(tmpFile, "w").write(baseYaml ~ `toolLimits:
  filesystem:
    read: {}
    write:
      exclude: [/\.git/]
`);
    conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    rt = buildFilesystemFilterRuntime(conf.toolLimits);
    assert(rt.enabled, "a configured category must enable the filter");
    assert(rt.allows(PathCategory.read, AbsolutePath("/anything/at/all")),
            "an empty read category must be allow-all");
    assert(rt.allows(PathCategory.write, AbsolutePath("/wa/file.md")),
            "write with excludes only must allow unexcluded paths");
    assert(!rt.allows(PathCategory.write, AbsolutePath("/wa/.git/x")),
            "write excludes must still apply");
}

@("filesystem include region minus excludes; exclude wins over include") unittest {
    ToolLimits tl;
    tl.filesystem.read = CategoryFilter(["^/wa/plan/"], ["/\\.git/"]);
    auto rt = buildFilesystemFilterRuntime(tl);
    assert(rt.enabled);
    assert(rt.allows(PathCategory.read, AbsolutePath("/wa/plan/a.md")));
    assert(!rt.allows(PathCategory.read, AbsolutePath("/wa/plan/.git/x")),
            "exclude must win over include");
    assert(!rt.allows(PathCategory.read, AbsolutePath("/wa/other")),
            "paths outside the include region must be rejected");
    assert(rt.allows(PathCategory.write, AbsolutePath("/wa/other")),
            "an unconfigured write category must stay allow-all");
}

@("include: [] with excludes still applies the excludes") unittest {
    ToolLimits tl;
    tl.filesystem.read = CategoryFilter([], ["/\\.git/"]);
    auto rt = buildFilesystemFilterRuntime(tl);
    assert(rt.enabled);
    assert(rt.allows(PathCategory.read, AbsolutePath("/home/user/file.md")));
    assert(!rt.allows(PathCategory.read, AbsolutePath("/home/.git/config")),
            "an empty include list must not disable excludes");
}

@("an invalid regex aborts startup from validateConfig, not an applyConfig warning") unittest {
    import std.algorithm : canFind;

    auto conf = nudgesValidateTestConfig();
    conf.toolLimits.filesystem.read.include = ["*"];
    bool threw;
    string msg;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must abort startup on an invalid filesystem regex");
    assert(canFind(msg, "toolLimits.filesystem.read"),
            "the abort must name the category path: " ~ msg);
    assert(canFind(msg, "invalid regex"), "the abort must name the failure: " ~ msg);
    assert(canFind(msg, "*"), "the abort must name the pattern: " ~ msg);
    assert(!canFind(msg, "unable to read"),
            "an invalid regex must not surface as an applyConfig-style warning: " ~ msg);
}

@("an empty-string pattern warns at startup but does not throw") unittest {
    import std.algorithm : canFind;

    auto conf = nudgesValidateTestConfig();
    conf.toolLimits.filesystem.write.include = [""];
    string[] warnings;
    bool threw;
    try {
        warnings = validateCategoryFilter("toolLimits.filesystem", "write",
                conf.toolLimits.filesystem.write);
    } catch (Exception e) {
        threw = true;
    }
    assert(!threw, "an empty pattern must warn, not abort startup");
    assert(warnings.canFind!(w => w.canFind("empty pattern matches everything")),
            warnings.to!string);

    // The same config must also pass validateConfig end to end (the
    // rendering happens in validateConfig; the collector-free no-throw is
    // the load-bearing assertion here).
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
    }
    assert(!threw, "validateConfig must not throw for an empty-string pattern");
}

@("the filesystem category warnings and abort messages are unchanged") unittest {
    import std.algorithm : startsWith;

    auto conf = nudgesValidateTestConfig();
    conf.toolLimits.filesystem.read.include = [""];
    conf.toolLimits.filesystem.write.exclude = [""];

    auto readWarnings = validateCategoryFilter("toolLimits.filesystem", "read",
            conf.toolLimits.filesystem.read);
    assert(readWarnings.length == 1, readWarnings.to!string);
    assert(
            readWarnings[0] == "toolLimits.filesystem.read.include: empty pattern matches everything (include = allow-all)",
            readWarnings[0]);

    auto writeWarnings = validateCategoryFilter("toolLimits.filesystem",
            "write", conf.toolLimits.filesystem.write);
    assert(writeWarnings.length == 1, writeWarnings.to!string);
    assert(writeWarnings[0]
            == "toolLimits.filesystem.write.exclude: empty pattern matches everything (exclude = deny-all)",
            writeWarnings[0]);

    conf.toolLimits.filesystem.read.include = ["*"];
    bool threw;
    string msg;
    try {
        validateCategoryFilter("toolLimits.filesystem", "read", conf.toolLimits.filesystem.read);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "an invalid filesystem regex must abort");
    assert(msg.startsWith("toolLimits.filesystem.read.include: invalid regex '*': "), msg);
}

@("an invalid startLocation pattern aborts naming the key and the pattern") unittest {
    import std.algorithm : startsWith;

    auto includeConf = nudgesValidateTestConfig();
    includeConf.startLocation.filter.include = ["*"];
    bool includeThrew;
    string includeMsg;
    try {
        validateStartLocation(includeConf);
    } catch (Exception e) {
        includeThrew = true;
        includeMsg = e.msg;
    }
    assert(includeThrew, "an invalid startLocation include pattern must abort the config load");
    assert(includeMsg.startsWith("startLocation.filter.include: invalid regex '*': "), includeMsg);

    auto excludeConf = nudgesValidateTestConfig();
    excludeConf.startLocation.filter.exclude = ["("];
    bool excludeThrew;
    string excludeMsg;
    try {
        validateStartLocation(excludeConf);
    } catch (Exception e) {
        excludeThrew = true;
        excludeMsg = e.msg;
    }
    assert(excludeThrew, "an invalid startLocation exclude pattern must abort the config load");
    assert(excludeMsg.startsWith("startLocation.filter.exclude: invalid regex '(': "), excludeMsg);
}

@("empty startLocation patterns warn as allow-all and deny-all") unittest {
    auto includeConf = nudgesValidateTestConfig();
    includeConf.startLocation.filter.include = [""];
    auto includeWarnings = validateStartLocation(includeConf);
    assert(includeWarnings.length == 1, includeWarnings.to!string);
    assert(includeWarnings[0] == "startLocation.filter.include: empty pattern matches everything (include = allow-all)",
            includeWarnings[0]);

    auto excludeConf = nudgesValidateTestConfig();
    excludeConf.startLocation.filter.exclude = [""];
    auto excludeWarnings = validateStartLocation(excludeConf);
    assert(excludeWarnings.length == 1, excludeWarnings.to!string);
    assert(excludeWarnings[0] == "startLocation.filter.exclude: empty pattern matches everything (exclude = deny-all)",
            excludeWarnings[0]);
}

@("an empty configured subject warns instead of falling back to the CWD") unittest {
    auto emptyConf = nudgesValidateTestConfig();
    emptyConf.startLocation.filter.exclude = ["^/foo$"];
    emptyConf.workArea = Path("");
    emptyConf.dataDir = Path("");
    auto warnings = validateStartLocation(emptyConf);
    assert(warnings.length == 2, warnings.to!string);
    assert(warnings[0] == "startLocation: the configured workArea is empty - the start-location preflight skips it (no CWD substitution)",
            warnings[0]);
    assert(warnings[1]
            == "startLocation: the configured dataDir is empty - the start-location preflight skips it (no CWD substitution)",
            warnings[1]);

    // Without a configured filter the preflight never runs, so the same empty
    // subjects must stay silent.
    auto inertConf = nudgesValidateTestConfig();
    inertConf.workArea = Path("");
    inertConf.dataDir = Path("");
    assert(validateStartLocation(inertConf).empty,
            "an unconfigured startLocation block must not warn about an empty subject");

    auto configuredConf = nudgesValidateTestConfig();
    assert(configuredConf.workArea.length != 0, "the default workArea must be non-empty");
    assert(configuredConf.dataDir.length != 0, "the default dataDir must be non-empty");
    assert(validateStartLocation(configuredConf).empty,
            "two configured subjects must warn about nothing");
}

@("readConfig aborts on an invalid startLocation regex before any check") unittest {
    import std.algorithm : startsWith;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto area = testArea("config_start_location_invalid_regex");
    scope (exit)
        area.cleanup;
    auto configFile = buildPath(area, "test.yaml");
    File(configFile, "w").write(`startLocation:
  filter:
    exclude: ['(']
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`);

    bool threw;
    string msg;
    try {
        readConfig(configFile.Path, silent: true, noCwdConfig: true,
                trustedConfig: false, includeSystemConfig: false);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "readConfig must abort the load on an invalid startLocation regex");
    assert(msg.startsWith("startLocation.filter.exclude: invalid regex '(': "), msg);
}

@("unknown keys under toolLimits.filesystem produce the unknown-key warning") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("config_fs_limits_unknownkey");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `toolLimits:
  filesystem:
    bogus: 1
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);

    // Explicit collector instead of a sharedLog swap (AGENTS.md Testing rule).
    string[] warnings;
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)),
            (logger.LogLevel lvl, string msg) { warnings ~= msg; });
    assert(warnings.canFind!(w => w.canFind("Unknown configuration key FilesystemLimits.bogus")),
            warnings.to!string);
    // The struct defaults survive the unknown key.
    assert(conf.toolLimits.filesystem.read.include.empty);
    assert(conf.toolLimits.filesystem.read.exclude.empty);
    assert(conf.toolLimits.filesystem.write.include.empty);
    assert(conf.toolLimits.filesystem.write.exclude.empty);
}

@("string[] members are replaced, not merged, across config layers") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("config_fs_limits_layers");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");

    string baseYaml = `toolLimits:
  filesystem:
    read:
      include: [a]
`;
    File(tmpFile, "w").write(baseYaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.toolLimits.filesystem.read.include == ["a"]);

    // An overlay with an explicit empty list resets the base list.
    File(tmpFile, "w").write(`toolLimits:
  filesystem:
    read:
      include: []
`);
    conf = applyLlmConfig(conf, loadYamlValue(Path(tmpFile)));
    assert(conf.toolLimits.filesystem.read.include.empty,
            "an explicit empty overlay list must reset the base list");

    // An overlay with no filesystem key keeps the base value.
    File(tmpFile, "w").write(baseYaml);
    conf = applyLlmConfig(conf, loadYamlValue(Path(tmpFile)));
    assert(conf.toolLimits.filesystem.read.include == ["a"],
            "re-applying the base must restore the include list");
    File(tmpFile, "w").write("codeModels:\n  - modelName: test\n");
    conf = applyLlmConfig(conf, loadYamlValue(Path(tmpFile)));
    assert(conf.toolLimits.filesystem.read.include == ["a"],
            "an overlay without the key must keep the base value");
}

@("the runtime holder survives ToolLimits struct copies") unittest {
    FilesystemLimits limits;
    limits.read = CategoryFilter(["^/wa/plan/"], []);
    limits.write = CategoryFilter([], ["/\\.git/"]);

    ToolLimits tl;
    tl.filesystem = limits;
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);

    auto copy = tl; // struct assignment (getToolLimits()-style by-value handoff)
    assert(copy.filesystemFilterRuntime.enabled);
    assert(copy.filesystemFilterRuntime.allows(PathCategory.read, AbsolutePath("/wa/plan/a.md")));
    assert(!copy.filesystemFilterRuntime.allows(PathCategory.read, AbsolutePath("/wa/other")));
    assert(!copy.filesystemFilterRuntime.allows(PathCategory.write,
            AbsolutePath("/repo/.git/config")));
    assert(copy.filesystemFilterRuntime.allows(PathCategory.write,
            AbsolutePath("/repo/src/main.d")));
}

@("readConfig attaches the compiled filesystem filter holder after validation") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_fs_holder_attach_" ~ __LINE__.to!string);
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto configFile = buildPath(tmpDir, "test.yaml");
    string yaml = `toolLimits:
  filesystem:
    read:
      include: [^/wa/plan/]
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(configFile, "w").write(yaml);

    auto conf = readConfig(configFile.Path, silent: true, noCwdConfig: true,
            trustedConfig: false, includeSystemConfig: false);
    auto rt = conf.toolLimits.filesystemFilterRuntime;
    assert(rt.enabled, "readConfig must attach the compiled holder");
    assert(rt.allows(PathCategory.read, AbsolutePath("/wa/plan/a.md")));
    assert(!rt.allows(PathCategory.read, AbsolutePath("/wa/other")),
            "the attached holder must carry the configured include region");
}

@("default filesystem limits allow everything") unittest {
    ToolLimits tl;
    assert(!tl.filesystemFilterRuntime.enabled,
            "an uninitialized holder must be disabled (allow-all)");
    assert(tl.filesystemFilterRuntime.allows(PathCategory.read, AbsolutePath("/wa/any/file.md")));
    assert(tl.filesystemFilterRuntime.allows(PathCategory.write, AbsolutePath("/wa/any/file.md")));
    assert(tl.filesystemFilterRuntime.allows(PathCategory.read, AbsolutePath("/repo/.git/config")));
    assert(tl.filesystemFilterRuntime.allows(PathCategory.write, AbsolutePath("/repo/.git/config")));
}

@("startLocation.filter parses into the config and draws no unknown-key warning") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto area = testArea("config_start_location_parse");
    scope (exit)
        area.cleanup;
    auto configFile = buildPath(area, "test.yaml");
    File(configFile, "w").write(`startLocation:
  filter:
    exclude: ['^/foo$']
`);

    // Explicit collector instead of a sharedLog swap (AGENTS.md Testing rule).
    string[] warnings;
    auto conf = applyConfig!LlmConfig(LlmConfig.init,
            loadYamlValue(Path(configFile)), (logger.LogLevel lvl, string msg) {
        warnings ~= msg;
    });
    assert(conf.startLocation.filter.exclude == ["^/foo$"],
            conf.startLocation.filter.exclude.to!string);
    assert(conf.startLocation.filter.include.empty, "an unconfigured include list must stay empty");
    assert(warnings.empty, warnings.to!string);
}

@("a later config layer can empty an earlier startLocation exclude") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    // The config layer is the trust root, so the last layer wins.
    auto area = testArea("config_start_location_layers");
    scope (exit)
        area.cleanup;
    auto configFile = buildPath(area, "test.yaml");

    File(configFile, "w").write(`startLocation:
  filter:
    exclude: ['^/foo$']
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(configFile)));
    assert(conf.startLocation.filter.exclude == ["^/foo$"],
            conf.startLocation.filter.exclude.to!string);

    File(configFile, "w").write(`startLocation:
  filter:
    exclude: []
`);
    conf = applyLlmConfig(conf, loadYamlValue(Path(configFile)));
    assert(conf.startLocation.filter.exclude.empty,
            "the last layer wins - documented override, not a gap");
}

@("the start-location holder is enabled only when a pattern exists") unittest {
    StartLocationLimits unconfigured;
    assert(!buildStartLocationFilterRuntime(unconfigured).enabled,
            "an empty filter must compile to a disabled holder (allow-all)");

    StartLocationLimits includeOnly;
    includeOnly.filter.include = ["^/wa/"];
    assert(buildStartLocationFilterRuntime(includeOnly).enabled,
            "an include-only filter must be enabled");

    StartLocationLimits excludeOnly;
    excludeOnly.filter.exclude = ["^/foo$"];
    assert(buildStartLocationFilterRuntime(excludeOnly).enabled,
            "an exclude-only filter must be enabled");
}

@(
        "allows reports the include rule for an allow-list miss and exclude[i] for the first matching pattern") unittest {
    StartLocationLimits includeOnly;
    includeOnly.filter.include = ["^/wa/"];
    auto includeRt = buildStartLocationFilterRuntime(includeOnly);

    string deniedBy;
    assert(includeRt.allows("/wa/plan", deniedBy), "a path inside the include region must pass");
    assert(deniedBy.empty, deniedBy);
    assert(!includeRt.allows("/elsewhere", deniedBy),
            "a path outside the include region must be refused");
    assert(deniedBy == "include", deniedBy);

    StartLocationLimits excludeOnly;
    excludeOnly.filter.exclude = ["^/foo$", "^/bar$"];
    auto excludeRt = buildStartLocationFilterRuntime(excludeOnly);
    assert(excludeRt.allows("/baz", deniedBy), "an unmatched path must pass");
    assert(!excludeRt.allows("/bar", deniedBy), "the second exclude pattern must refuse its match");
    assert(deniedBy == "exclude[1]", deniedBy);
}

@("an exclude match inside the include region denies with exclude[i] (exclude wins)") unittest {
    StartLocationLimits both;
    both.filter.include = ["^/wa/"];
    both.filter.exclude = ["^/wa/plan"];
    auto rt = buildStartLocationFilterRuntime(both);

    string deniedBy;
    assert(!rt.allows("/wa/plan/x", deniedBy),
            "an exclude match inside the include region must deny");
    assert(deniedBy == "exclude[0]", deniedBy);
    assert(rt.allows("/wa/other", deniedBy), "the rest of the region still passes");
}

@("the start-location holder survives a struct copy") unittest {
    LlmConfig conf;
    conf.startLocation.filter.exclude = ["^/foo$"];
    conf.startLocation.filterRuntime = buildStartLocationFilterRuntime(conf.startLocation);

    auto copy = conf; // by-value handoff (the entry points pass LlmConfig around)
    assert(copy.startLocation.filterRuntime.enabled);
    string deniedBy;
    assert(!copy.startLocation.filterRuntime.allows("/foo", deniedBy));
    assert(deniedBy == "exclude[0]", deniedBy);
    assert(copy.startLocation.filterRuntime.allows("/bar", deniedBy),
            "a path outside the exclude rule must pass");
}

@("readConfig attaches the compiled start-location holder") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto area = testArea("config_start_location_holder_attach");
    scope (exit)
        area.cleanup;
    auto configFile = buildPath(area, "test.yaml");
    File(configFile, "w").write(`startLocation:
  filter:
    exclude: ['^/foo$']
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`);

    auto conf = readConfig(configFile.Path, silent: true, noCwdConfig: true,
            trustedConfig: false, includeSystemConfig: false);
    auto rt = conf.startLocation.filterRuntime;
    assert(rt.enabled, "readConfig must attach the compiled start-location holder");
    string deniedBy;
    assert(!rt.allows("/foo", deniedBy),
            "the attached holder must carry the configured exclude rule");
    assert(deniedBy == "exclude[0]", deniedBy);
    assert(rt.allows("/bar", deniedBy));
}

@("include matching and anchoring: unanchored patterns are substring matches") unittest {
    ToolLimits tl;
    tl.filesystem.read = CategoryFilter(["plan/"], []);
    auto rt = buildFilesystemFilterRuntime(tl);
    assert(rt.allows(PathCategory.read, AbsolutePath("/x/myplan/y")),
            "an unanchored pattern matches anywhere the substring occurs");
    assert(rt.allows(PathCategory.read, AbsolutePath("/wa/plan/x")),
            "an unanchored pattern matches its literal occurrence");

    tl.filesystem.read = CategoryFilter(["^/wa/plan/"], []);
    rt = buildFilesystemFilterRuntime(tl);
    assert(!rt.allows(PathCategory.read, AbsolutePath("/x/myplan/y")),
            "the ^ anchor must reject the substring occurrence");
    assert(rt.allows(PathCategory.read, AbsolutePath("/wa/plan/x")),
            "the ^ anchor must keep the literal prefix match");
}

@("patterns are case-insensitive") unittest {
    ToolLimits tl;
    tl.filesystem.read = CategoryFilter(["plan/"], []);
    auto rt = buildFilesystemFilterRuntime(tl);
    assert(rt.allows(PathCategory.read, AbsolutePath("/wa/Plan/x")),
            "ReFilter compiles patterns with the \"i\" flag");
    assert(rt.allows(PathCategory.read, AbsolutePath("/wa/PLAN/x")),
            "case-insensitivity holds for all casing variants");
}

@("exclude beats include") unittest {
    ToolLimits tl;
    tl.filesystem.read = CategoryFilter(["^/wa/"], ["/\\.git/"]);
    auto rt = buildFilesystemFilterRuntime(tl);
    assert(!rt.allows(PathCategory.read, AbsolutePath("/wa/.git/config")),
            "an exclude match must deny a path the include region accepts");
    assert(rt.allows(PathCategory.read, AbsolutePath("/wa/src/a.d")),
            "paths inside the include region but outside the excludes stay allowed");
}

@("a bare * pattern is invalid and throws at construction") unittest {
    bool threw;
    try {
        ReFilter(["*"], []);
    } catch (Exception) {
        threw = true;
    }
    assert(threw, "ReFilter must reject the bare * pattern (startup abort semantics)");

    // The allow-all spellings: ".*" and an empty include list.
    ToolLimits tl;
    tl.filesystem.read = CategoryFilter([".*"], []);
    auto rt = buildFilesystemFilterRuntime(tl);
    assert(rt.allows(PathCategory.read, AbsolutePath("/any/path/at/all")));
    assert(rt.allows(PathCategory.read, AbsolutePath("no-anchor-at-all")));

    tl.filesystem.read = CategoryFilter([], []);
    rt = buildFilesystemFilterRuntime(tl);
    assert(rt.allows(PathCategory.read, AbsolutePath("/any/path/at/all")));
}

@("an empty-string pattern matches everything") unittest {
    ToolLimits tl;
    tl.filesystem.read = CategoryFilter([""], []);
    auto rt = buildFilesystemFilterRuntime(tl);
    assert(rt.allows(PathCategory.read, AbsolutePath("/any/file")),
            "an empty include pattern matches every path");
    assert(rt.allows(PathCategory.read, AbsolutePath("/x/y")));

    tl.filesystem.read = CategoryFilter([], [""]);
    rt = buildFilesystemFilterRuntime(tl);
    assert(!rt.allows(PathCategory.read, AbsolutePath("/any/file")),
            "an empty exclude pattern denies every path");
    assert(!rt.allows(PathCategory.read, AbsolutePath("/x/y")));
}

@("the shipped example.yaml parses without the tui key; maxWidth stays 0") unittest {
    auto json = loadYamlValue(Path("config/example.yaml"));
    auto conf = applyLlmConfig(LlmConfig.init, json);
    assert(conf.tui.maxWidth == 0,
            "shipped example.yaml must keep default 0, got " ~ conf.tui.maxWidth.to!string);
}

@("an explicit dialogueDir in YAML round-trips unchanged") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "dialogueDir_roundtrip_" ~ __LINE__.to!string);
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto configFile = buildPath(tmpDir, "test.yaml");
    string yaml = i`dialogueDir: $(tmpDir)
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080`
        .text;
    File(configFile, "w").write(yaml);

    auto conf = readConfig(configFile.Path, silent: true, noCwdConfig: true,
            trustedConfig: false, includeSystemConfig: false);
    assert(conf.dialogueDir == tmpDir,
            "dialogueDir round-trip failed: " ~ conf.dialogueDir.to!string);
}

@("absent dialogueDir key defaults to the dialogue subdirectory of dataDir") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "dialogueDir_default_" ~ __LINE__.to!string);
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto configFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(configFile, "w").write(yaml);

    auto conf = readConfig(configFile.Path, silent: true, noCwdConfig: false,
            trustedConfig: false, includeSystemConfig: false);
    assert(!conf.dialogueDir.empty, "dialogueDir should be non-empty after defaulting");
    assert(conf.dialogueDir == (conf.dataDir ~ "dialogue"),
            "dialogueDir default mismatch: " ~ conf.dialogueDir.to!string);
}

@("default reasoningSummaryPrompt ships as the named file") unittest {
    assert(LlmConfig().reasoningSummaryPrompt == "REASONING_SUMMARY.md");
}

@("an explicit reasoningSummaryPrompt in YAML round-trips unchanged") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "reasoningSummaryPrompt_roundtrip_" ~ __LINE__
            .to!string);
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto configFile = buildPath(tmpDir, "test.yaml");
    string yaml = `reasoningSummaryPrompt: MY_PROMPT.md
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(configFile, "w").write(yaml);

    auto conf = readConfig(configFile.Path, silent: true, noCwdConfig: true,
            trustedConfig: false, includeSystemConfig: false);
    assert(conf.reasoningSummaryPrompt == "MY_PROMPT.md",
            "reasoningSummaryPrompt round-trip failed: " ~ conf.reasoningSummaryPrompt);
}

@("validateConfig accepts an empty dialogueDir and a safe explicit one") unittest {
    LlmConfig conf;
    conf.codeModels ~= CodeModelConfig(server: ServerConfig(url: "http://localhost:8080"),
            display: "test", modelName: "test");

    // Empty (the pre-resolution default) is accepted.
    conf.dialogueDir = Path.init;
    validateConfig(conf);

    // A safe explicit value is accepted.
    conf.dialogueDir = (Path("llmfun/data/dialogue"));
    validateConfig(conf);
}

version (unittest) {
    /// Minimal LlmConfig that passes validateConfig's non-nudge checks, so
    /// nudge-policy tests can mutate only the nudges block.
    private LlmConfig nudgesValidateTestConfig() {
        LlmConfig conf;
        conf.codeModels ~= CodeModelConfig(server: ServerConfig(url: "http://localhost:8080",
                warnIfNoApiKey: false), display: "test", modelName: "test");
        return conf;
    }
}

@("global nudges block parses into LlmConfig.nudges") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_nudges_global");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `nudges:
  keepReasoning:
    enabled: true
    softNudges: [NUDGE_KEEP_REASONING_SOFT.md]
    softStrikes: 2
    hardNudges: [NUDGE_KEEP_REASONING_HARD.md]
    hardStrikes: 1
  recovery:
    softNudges: [NUDGE_RECOVERY_SOFT.md]
    softStrikes: 2
    hardNudges: [NUDGE_RECOVERY_HARD.md]
    hardStrikes: 1
  compression:
    enabled: true
    threshold: 0.8
    prompt: NUDGE_COMPRESSION.md
  feedback:
    enabled: true
    intervalSecs: 900
    minToolCalls: 50
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);

    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    auto n = conf.nudges;
    assert(n.keepReasoning.enabled);
    assert(n.keepReasoning.softNudges == ["NUDGE_KEEP_REASONING_SOFT.md"]);
    assert(n.keepReasoning.softStrikes == 2);
    assert(n.keepReasoning.hardNudges == ["NUDGE_KEEP_REASONING_HARD.md"]);
    assert(n.keepReasoning.hardStrikes == 1);
    assert(n.recovery.softNudges == ["NUDGE_RECOVERY_SOFT.md"]);
    assert(n.recovery.softStrikes == 2);
    assert(n.recovery.hardNudges == ["NUDGE_RECOVERY_HARD.md"]);
    assert(n.recovery.hardStrikes == 1);
    assert(n.compression.enabled);
    assert(n.compression.threshold == 0.8);
    assert(n.compression.prompt == "NUDGE_COMPRESSION.md");
    assert(n.feedback.enabled);
    assert(n.feedback.intervalSecs == 900);
    assert(n.feedback.minToolCalls == 50);
}

/// `nudges` absent everywhere -> the struct defaults survive.
@("nudges absent everywhere keeps the struct defaults") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_nudges_defaults");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);

    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    auto n = conf.nudges;
    assert(n.keepReasoning.enabled);
    assert(n.keepReasoning.softNudges.empty);
    assert(n.keepReasoning.softStrikes == 2);
    assert(n.keepReasoning.hardStrikes == 1);
    assert(n.recovery.softNudges.empty);
    assert(n.recovery.softStrikes == 2);
    assert(n.recovery.hardNudges.empty);
    assert(n.recovery.hardStrikes == 1);
    assert(n.compression.enabled);
    assert(n.compression.threshold == 0.8);
    assert(n.compression.prompt.empty);
    assert(n.feedback.enabled);
    assert(n.feedback.intervalSecs == 900);
    assert(n.feedback.minToolCalls == 50);
}

/// `nudges` absent everywhere -> readConfig still materializes the shipped
/// default prompt files (resolvePaths), unlike the raw struct defaults above.
@("a config without nudges gets the shipped default nudge files") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_nudges_resolved");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
      warnIfNoApiKey: false
embedConfig:
  type: remote
  server:
    warnIfNoApiKey: false
`;
    File(tmpFile, "w").write(yaml);

    auto conf = readConfigInternal(Path(tmpFile), silent: true, noCwdConfig: true,
            trustedConfig: false, userCliWorkArea: Path.init, cwd: Path.init,
            systemConfigPath: Path.init);
    auto n = conf.nudges;
    assert(n.keepReasoning.softNudges == ["NUDGE_KEEP_REASONING_SOFT.md"]);
    assert(n.keepReasoning.hardNudges == ["NUDGE_KEEP_REASONING_HARD.md"]);
    assert(n.recovery.softNudges == ["NUDGE_RECOVERY_SOFT.md"]);
    assert(n.recovery.hardNudges == ["NUDGE_RECOVERY_HARD.md"]);
    assert(n.compression.prompt == "NUDGE_COMPRESSION.md");
    assert(n.keepReasoning.softStrikes == 2);
    assert(n.recovery.hardStrikes == 1);
}

/// a model without its own `nudges:` block stays null (inherit the
/// global policy) even when the global default is customized.
@("model without its own nudges block inherits the global policy") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_nudges_inherit");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `nudges:
  keepReasoning:
    softStrikes: 7
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);

    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.nudges.keepReasoning.softStrikes == 7);
    assert(conf.codeModels[0].nudges.isNull,
            "model without its own nudges block must inherit the global policy");
}

@(
        "per-model nudges block parses wholesale; restated wins, missing fields fall back to struct defaults") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_nudges_permodel");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `nudges:
  keepReasoning:
    softStrikes: 7
  recovery:
    softStrikes: 3
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
    nudges:
      keepReasoning:
        softNudges: [MY_SOFT.md]
        softStrikes: 5
`;
    File(tmpFile, "w").write(yaml);

    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    // Global default customized...
    assert(conf.nudges.keepReasoning.softStrikes == 7);
    assert(conf.nudges.recovery.softStrikes == 3);

    // ...but the model's block is its ENTIRE policy:
    auto mn = conf.codeModels[0].nudges;
    assert(!mn.isNull, "per-model nudges must parse into the Nullable field");
    // Restated fields take the per-model values, not the global ones.
    assert(mn.get.keepReasoning.softStrikes == 5, "per-model value must win over the global 7");
    assert(mn.get.keepReasoning.softNudges == ["MY_SOFT.md"]);
    // Fields not restated in the model block fall back to STRUCT defaults,
    // NOT to the customized global values (recovery.softStrikes: global 3).
    assert(mn.get.recovery.softStrikes == 2,
            "unrestated fields must use struct defaults, not the global 3");
    assert(mn.get.recovery.softNudges.empty);
    assert(mn.get.keepReasoning.hardStrikes == 1);
    assert(mn.get.compression.threshold == 0.8);
    assert(mn.get.feedback.intervalSecs == 900);
    assert(mn.get.feedback.minToolCalls == 50);
}

@("unknown key inside nudges warns instead of throwing") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    // TODO: should use TestArea from test_util
    auto tmpDir = buildPath("llmfun_test", "config_nudges_unknownkey");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `nudges:
  keepReasoning:
    softStrikes: 2
  bogusKey: 1
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);

    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.nudges.keepReasoning.softStrikes == 2);
    assert(conf.nudges.keepReasoning.hardStrikes == 1);
    assert(conf.codeModels[0].nudges.isNull);
}

/// The empty prompt means the shipped default file, resolved at load time.
@("default nudge policy shape passes validateConfig") unittest {
    validateConfig(nudgesValidateTestConfig());
}

/// A 0/0 ladder would fail on the first strike - a foot-gun, not a policy.
@("0/0 escalation ladder is rejected") unittest {
    import std.algorithm : canFind;

    auto conf = nudgesValidateTestConfig();
    conf.nudges.keepReasoning.softStrikes = 0;
    conf.nudges.keepReasoning.hardStrikes = 0;

    bool threw;
    string msg;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for a 0/0 escalation ladder");
    assert(canFind(msg, "nudges.keepReasoning"),
            "error message must name the offending key path, got: " ~ msg);
}

@("negative strike counts are rejected with the key path named") unittest {
    import std.algorithm : canFind;

    auto conf = nudgesValidateTestConfig();
    conf.nudges.recovery.softStrikes = -1;

    bool threw;
    string msg;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for a negative softStrikes");
    assert(canFind(msg, "nudges.recovery.softStrikes"),
            "error message must name the offending key path, got: " ~ msg);

    conf = nudgesValidateTestConfig();
    conf.nudges.recovery.hardStrikes = -3;
    threw = false;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for a negative hardStrikes");
    assert(canFind(msg, "nudges.recovery.hardStrikes"),
            "error message must name the offending key path, got: " ~ msg);
}

/// Disabled kinds are not validated: a disabled kind loads nothing and nudges nothing.
@("empty file names are rejected only for enabled kinds") unittest {
    auto conf = nudgesValidateTestConfig();
    conf.nudges.keepReasoning.enabled = false;
    conf.nudges.keepReasoning.softNudges = ["", "GARBAGE.md"];
    conf.nudges.keepReasoning.hardNudges = [" "];
    validateConfig(conf); // must not throw

    conf = nudgesValidateTestConfig();
    conf.nudges.keepReasoning.enabled = true;
    conf.nudges.keepReasoning.softNudges = ["OK.md", ""];
    bool threw;
    string msg;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for an empty file name in an enabled kind");
    import std.algorithm : canFind;

    assert(canFind(msg, "nudges.keepReasoning.softNudges[1]"),
            "error message must name the offending entry, got: " ~ msg);
}

/// A threshold in [0.9, 1.0) only warns: the advisory nudge can never fire
/// before forced compression at 90%.
@("compression threshold: >= 0.9 warns, outside (0.0, 1.0) throws") unittest {
    import std.algorithm : canFind;

    auto conf = nudgesValidateTestConfig();
    validateConfig(conf); // default 0.8 is valid and silent

    // At/above the forced point: warning, not throw. The warning is data:
    // validateNudgeConfig returns it; the boundary caller
    // (validateConfig) renders it via logger.warningf.
    conf.nudges.compression.threshold = 0.95;
    auto warnings = validateNudgeConfig("nudges", conf.nudges);
    assert(warnings.canFind!(w => w.canFind("nudges.compression.threshold")),
            "threshold >= 0.9 must warn, got: " ~ warnings.join("\n"));

    // Outside (0.0, 1.0): throw.
    conf.nudges.compression.threshold = 0.0;
    bool threw;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
    }
    assert(threw, "validateConfig must throw for threshold 0.0");

    conf.nudges.compression.threshold = 1.0;
    threw = false;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
    }
    assert(threw, "validateConfig must throw for threshold 1.0");
}

/// A floor of 0 would warn after every tool call; use `enabled: false` to
/// turn the warning off instead.
@("feedback floors of 0 are rejected") unittest {
    auto conf = nudgesValidateTestConfig();
    conf.nudges.feedback.intervalSecs = 0;
    bool threw;
    string msg;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for intervalSecs 0");
    import std.algorithm : canFind;

    assert(canFind(msg, "nudges.feedback.intervalSecs"),
            "error message must name the offending key path, got: " ~ msg);

    conf = nudgesValidateTestConfig();
    conf.nudges.feedback.minToolCalls = 0;
    threw = false;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for minToolCalls 0");
    assert(canFind(msg, "nudges.feedback.minToolCalls"),
            "error message must name the offending key path, got: " ~ msg);
}

@("a per-model nudges violation is reported with the model's key path") unittest {
    import std.algorithm : canFind;

    auto conf = nudgesValidateTestConfig();
    conf.codeModels[0].nudges = NudgeConfig(keepReasoning: EscalationConfig(softStrikes: 0,
            hardStrikes: 0));

    bool threw;
    string msg;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for a 0/0 ladder in a per-model override");
    assert(canFind(msg, "codeModels[0].nudges.keepReasoning"),
            "error message must name the per-model key path, got: " ~ msg);

    conf = nudgesValidateTestConfig();
    conf.codeModels[0].nudges = NudgeConfig(compression: CompressionNudgeConfig(enabled: true,
            threshold: 1.5));
    threw = false;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for a per-model threshold outside (0.0, 1.0)");
    assert(canFind(msg, "codeModels[0].nudges.compression.threshold"),
            "error message must name the per-model key path, got: " ~ msg);

    conf = nudgesValidateTestConfig();
    conf.codeModels[0].nudges = NudgeConfig(feedback: FeedbackNudgeConfig(enabled: true,
            intervalSecs: 900, minToolCalls: 0));
    threw = false;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for a per-model feedback floor violation");
    assert(canFind(msg, "codeModels[0].nudges.feedback.minToolCalls"),
            "error message must name the per-model key path, got: " ~ msg);
}

@("valid per-model override passes; disabled kinds not validated") unittest {
    auto conf = nudgesValidateTestConfig();
    conf.codeModels[0].nudges = NudgeConfig(keepReasoning: EscalationConfig(softNudges: [
        "MY_SOFT.md"
    ], softStrikes: 5));
    validateConfig(conf); // must not throw

    conf = nudgesValidateTestConfig();
    conf.codeModels[0].nudges = NudgeConfig(keepReasoning: EscalationConfig(enabled: false,
            softNudges: ["", "GARBAGE.md"]));
    validateConfig(conf); // disabled kind inside a per-model block: not validated
}

@("default nudge policy validates silently") unittest {
    assert(validateNudgeConfig("nudges", nudgesValidateTestConfig().nudges).empty);
}

@("toolBroker keys parse from YAML") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_toolbroker_parse");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `toolBroker:
  enabled: false
  groups:
    workarea:
      description: "Files in the agent workarea: read, write, list, search."
      tools: [writeFile, readFile, editFile, listDirectory, grepFiles]
    rag:
      description: "RAG knowledge base tools."
      tools: [queryBestMatch, queryTextSearch]
  hiddenTags: [workarea, rag]
  alwaysOn: [taskDone, listToolTags]
  neverHideTools:
    - taskDone
    - pipelineOutput
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
    toolBroker:
      enabled: true
      hiddenTags: []
      alwaysOn: [taskDone]
      groups:
        workarea:
          description: "Fewer workarea tools for this model."
          tools: [readFile, listDirectory]
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(!conf.toolBroker.enabled, "toolBroker.enabled: false must parse");
    assert(conf.toolBroker.groups["workarea"].description.canFind("workarea"),
            "group description must parse: " ~ conf.toolBroker.groups["workarea"].description);
    assert(conf.toolBroker.groups["workarea"].tools == [
        "writeFile", "readFile", "editFile", "listDirectory", "grepFiles"
    ], "group tools must parse: " ~ conf.toolBroker.groups["workarea"].tools.to!string);
    assert(conf.toolBroker.groups["rag"].tools == [
        "queryBestMatch", "queryTextSearch"
    ]);
    assert(conf.toolBroker.hiddenTags == ["workarea", "rag"],
            "hiddenTags must parse: " ~ conf.toolBroker.hiddenTags.to!string);
    assert(conf.toolBroker.alwaysOn == ["taskDone", "listToolTags"],
            "alwaysOn must parse: " ~ conf.toolBroker.alwaysOn.to!string);
    assert(conf.toolBroker.neverHideTools == ["taskDone", "pipelineOutput"],
            "explicit neverHideTools must parse: " ~ conf.toolBroker.neverHideTools.to!string);

    // Per-model override block.
    auto model = conf.codeModels[0];
    assert(model.toolBroker.enabled.get, "model toolBroker.enabled: true must parse");
    assert(model.toolBroker.hiddenTags.get.empty, "model-level empty hiddenTags must parse");
    assert(model.toolBroker.alwaysOn.get == ["taskDone"]);
    assert(
            model.toolBroker.groups.get["workarea"].description
            == "Fewer workarea tools for this model.");
    assert(model.toolBroker.groups.get["workarea"].tools == [
        "readFile", "listDirectory"
    ], "model groups must parse: " ~ model.toolBroker.groups.get["workarea"].tools.to!string);
}

@("ragPrimary inMemory parses explicitly")
unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_rag_inmemory");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    File(tmpFile, "w").write(`ragPrimary:
  path: ignored-memory
  description: memory primary
  inMemory: true
`);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.ragPrimary.inMemory, "ragPrimary.inMemory must parse as true");
}

@("absent toolBroker keys keep the struct defaults") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_toolbroker_defaults");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(!conf.toolBroker.enabled, "default toolBroker.enabled must be false");
    assert(conf.toolBroker.groups.empty, "no groups by default");
    assert(conf.toolBroker.hiddenTags.empty, "no hiddenTags by default");
    assert(conf.toolBroker.alwaysOn.empty, "no alwaysOn by default");
    assert(conf.toolBroker.neverHideTools == ["taskDone"],
            "default neverHideTools must be [\"taskDone\"]");

    auto model = conf.codeModels[0];
    assert(model.toolBroker.enabled.isNull, "absent model toolBroker block stays unset");
    assert(model.toolBroker.hiddenTags.isNull);
    assert(model.toolBroker.groups.isNull);
}

@("per-model toolBroker overrides of any kind parse silently") unittest {
    import std.path : buildPath;

    // TODO: should use TestArea from test_util
    auto tmpDir = buildPath("llmfun_test", "config_toolbroker_override_kinds");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto parse = (string yamlText, string name) {
        import std.path : buildPath;
        import std.stdio : File;

        auto tmpFile = buildPath(tmpDir, name ~ ".yaml");
        File(tmpFile, "w").write(yamlText);
        return applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    };

    // All three Nullable kinds present, including the groups map.
    auto conf = parse(`codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
    toolBroker:
      enabled: true
      hiddenTags: [rag]
      alwaysOn: [taskDone]
      groups:
        workarea:
          description: "Fewer workarea tools for this model."
          tools: [readFile, listDirectory]
`, "present");
    auto model = conf.codeModels[0];
    assert(model.toolBroker.enabled.get, "Nullable!bool must parse");
    assert(model.toolBroker.hiddenTags.get == ["rag"], "Nullable!(string[]) must parse");
    assert(model.toolBroker.alwaysOn.get == ["taskDone"]);
    assert(model.toolBroker.groups.get["workarea"].tools == [
        "readFile", "listDirectory"
    ], "groups map must parse: " ~ model.toolBroker.groups.get.to!string);
    assert(
            model.toolBroker.groups.get["workarea"].description
            == "Fewer workarea tools for this model.");

    // The groups map absent: the field stays unset.
    auto confNoGroups = parse(`codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
    toolBroker:
      enabled: true
`, "groups_absent");
    assert(confNoGroups.codeModels[0].toolBroker.groups.isNull, "absent groups key stays unset");
    assert(confNoGroups.codeModels[0].toolBroker.enabled.get);
}

@("resolveToolBrokerConfig merges global and per-model toolBroker") unittest {
    LlmConfig conf;
    conf.toolBroker.enabled = true;
    conf.toolBroker.groups["workarea"] = GroupConfig("Files in the agent workarea.",
            ["writeFile", "readFile", "editFile"]);
    conf.toolBroker.groups["pipeline"] = GroupConfig("Pipeline tools.", [
        "pipelineOutput"
    ]);
    conf.toolBroker.hiddenTags = ["workarea", "pipeline"];
    conf.toolBroker.alwaysOn = ["taskDone"];

    // Absent model block: the global config passes through unchanged.
    auto resolved = resolveToolBrokerConfig(conf, CodeModelConfig.init);
    assert(resolved.enabled);
    assert(resolved.hiddenTags == ["workarea", "pipeline"]);
    assert(resolved.alwaysOn == ["taskDone"]);
    assert(resolved.groups["workarea"].tools == [
        "writeFile", "readFile", "editFile"
    ]);
    assert(resolved.groups["pipeline"].tools == ["pipelineOutput"]);
    assert(resolved.neverHideTools == ["taskDone"]);

    // Per-field overrides: scalar flip + empty model hiddenTags unhide-all.
    CodeModelConfig model;
    model.toolBroker.enabled = Nullable!bool(false);
    model.toolBroker.hiddenTags = Nullable!(string[])([]);
    model.toolBroker.alwaysOn = Nullable!(string[])(["readFile"]);
    resolved = resolveToolBrokerConfig(conf, model);
    assert(!resolved.enabled, "model enabled: false overrides global true");
    assert(resolved.hiddenTags.empty, "model empty hiddenTags replaces the global list");
    assert(resolved.alwaysOn == ["readFile"]);
    // Absent override fields keep the global value.
    assert(resolved.neverHideTools == ["taskDone"]);
    assert(resolved.groups["pipeline"].tools == ["pipelineOutput"]);

    // Per-entry groups merge: a model entry with the same name replaces the
    // global entry wholesale; other entries pass through.
    GroupConfig[string] modelGroups;
    model.toolBroker.groups = Nullable!(GroupConfig[string])(modelGroups);
    model.toolBroker.groups.get["workarea"] = GroupConfig(
            "Fewer workarea tools for this model.", [
        "readFile", "listDirectory"
    ]);
    resolved = resolveToolBrokerConfig(conf, model);
    assert(resolved.groups["workarea"].tools == ["readFile", "listDirectory"],
            "model group entry replaces the global entry wholesale");
    assert(resolved.groups["workarea"].description == "Fewer workarea tools for this model.");
    assert(resolved.groups["pipeline"].tools == ["pipelineOutput"], "global-only entry survives");
}

@("AgentsMd global block parses; absent block keeps the built-in defaults") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_agentsmd_globals");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);
    auto tmpFile = buildPath(tmpDir, "test.yaml");

    // Absent block: the built-in defaults survive.
    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.agentsMd == AgentsMdConfig.init, "absent AgentsMd keeps the defaults");
    assert(conf.agentsMd.enabled);
    assert(conf.agentsMd.compression.mode == CompressionMode.auto_);
    assert(conf.agentsMd.compression.thresholdKb == 20);
    assert(conf.agentsMd.ragIndex);

    // Full explicit block: every field applies; thresholdKb: 0 is legal.
    yaml = `agentsMd:
  enabled: false
  compression:
    mode: full
    thresholdKb: 0
  ragIndex: false
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);
    conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(!conf.agentsMd.enabled);
    assert(conf.agentsMd.compression.mode == CompressionMode.full);
    assert(conf.agentsMd.compression.thresholdKb == 0,
            "thresholdKb: 0 must parse (always-summary under auto), got "
            ~ conf.agentsMd.compression.thresholdKb.to!string);
    assert(!conf.agentsMd.ragIndex);
}

@("effectiveAgentsMd resolves per-field: restated keys win, absent inherit global") unittest {
    import std.typecons : Nullable;

    // Absent global block: the built-in defaults are the base layer.
    auto conf = LlmConfig.init;
    auto resolved = effectiveAgentsMd(conf, CodeModelConfig.init);
    assert(resolved.enabled);
    assert(resolved.compression.mode == CompressionMode.auto_);
    assert(resolved.compression.thresholdKb == 20);
    assert(resolved.ragIndex);

    // Global block set + absent model block: the global passes through.
    conf.agentsMd.enabled = false;
    conf.agentsMd.compression.mode = CompressionMode.summary;
    conf.agentsMd.compression.thresholdKb = 100;
    conf.agentsMd.ragIndex = false;
    resolved = effectiveAgentsMd(conf, CodeModelConfig.init);
    assert(!resolved.enabled);
    assert(resolved.compression.mode == CompressionMode.summary);
    assert(resolved.compression.thresholdKb == 100);
    assert(!resolved.ragIndex);

    // Per-field overrides: restated keys replace the global value,
    // unspecified keys inherit it.
    CodeModelConfig model;
    model.agentsMd.mode = Nullable!CompressionMode(CompressionMode.full);
    model.agentsMd.thresholdKb = Nullable!long(5);
    resolved = effectiveAgentsMd(conf, model);
    assert(!resolved.enabled, "absent model enabled inherits the global false");
    assert(resolved.compression.mode == CompressionMode.full, "restated mode wins");
    assert(resolved.compression.thresholdKb == 5, "restated thresholdKb wins");
    assert(!resolved.ragIndex, "absent model ragIndex inherits the global false");
}

@("unknown AgentsMd keys warn via the existing unknown-key loop") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("config_agentsmd_unknown");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `agentsMd:
  enabled: true
  bogusKey: 1
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);

    // Explicit collector instead of a sharedLog swap (AGENTS.md Testing rule).
    string[] warnings;
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)),
            (logger.LogLevel lvl, string msg) { warnings ~= msg; });
    assert(conf.agentsMd.enabled, "the known key still parsed");
    assert(warnings.canFind!(w => w.canFind("bogusKey")), warnings.to!string);
    assert(warnings.canFind!(w => w.canFind("Unknown configuration key AgentsMdConfig.bogusKey")),
            warnings.to!string);

}

@("thresholdKb: -1 is a parse error; thresholdKb: 0 is legal") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("config_agentsmd_threshold");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");

    // Explicit collector instead of a sharedLog swap (AGENTS.md Testing rule).
    string[] warnings;

    // Negative: parse error - the invalid value is not applied and the
    // warning names the key; the field keeps its default.
    string yaml = `agentsMd:
  compression:
    mode: summary
    thresholdKb: -1
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)),
            (logger.LogLevel lvl, string msg) { warnings ~= msg; });
    assert(conf.agentsMd.compression.thresholdKb == 20,
            "the rejected value must not be applied, got "
            ~ conf.agentsMd.compression.thresholdKb.to!string);
    assert(warnings.canFind!(w => w.canFind("thresholdKb") && w.canFind("-1")), warnings.to!string);
    assert(warnings.canFind!(w => w.canFind("non-negative")), warnings.to!string);

    // Zero is legal (always-summary under auto).
    yaml = `agentsMd:
  compression:
    thresholdKb: 0
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);
    warnings = null;
    conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)),
            (logger.LogLevel lvl, string msg) { warnings ~= msg; });
    assert(conf.agentsMd.compression.thresholdKb == 0,
            "thresholdKb: 0 must parse, got " ~ conf.agentsMd.compression.thresholdKb.to!string);
}

@("unknown compression.mode is a parse error naming the valid values") unittest {
    import std.algorithm : canFind;
    import std.exception : collectException;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    // The mapping helper rejects unknown spellings naming the valid values.
    auto e = collectException(compressionModeFromYaml("bogus"));
    assert(e !is null, "unknown compression.mode must be a parse error");
    assert(e.msg.canFind("auto | full | summary"), e.msg);

    auto tmpDir = testArea("config_agentsmd_mode");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");

    // Explicit collector instead of a sharedLog swap (AGENTS.md Testing rule).
    string[] warnings;

    // End to end: the bad spelling is a per-field parse error - the mode
    // field keeps its enum default, the sibling keys still apply, and the
    // warning names the valid values.
    string yaml = `agentsMd:
  enabled: false
  compression:
    mode: bogus
    thresholdKb: 7
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)),
            (logger.LogLevel lvl, string msg) { warnings ~= msg; });
    assert(!conf.agentsMd.enabled, "AgentsMd-level siblings still parse");
    assert(conf.agentsMd.compression.mode == CompressionMode.auto_,
            "the rejected field keeps its default");
    assert(conf.agentsMd.compression.thresholdKb == 7,
            "sibling keys still parse, got " ~ conf.agentsMd.compression.thresholdKb.to!string);
    assert(warnings.canFind!(w => w.canFind("auto | full | summary")), warnings.to!string);
}

@("telemetry absent keeps the struct defaults") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("telemetry_absent_defaults");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `tui:
  idleParkMs: 75
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(!conf.telemetry.syslog.enabled, "telemetry must be opt-in, got enabled");
    assert(conf.telemetry.syslog.ident == "llmfun",
            "expected the default ident llmfun, got " ~ conf.telemetry.syslog.ident);
    assert(conf.telemetry.syslog.facility == SyslogFacility.user,
            "expected the default facility user");
    assert(conf.telemetry.syslog.address.empty, "the remote collector must be empty by default");
    assert(conf.telemetry.syslog.port == 514,
            "expected the default syslog port 514, got " ~ conf.telemetry.syslog.port.to!string);
}

@("telemetry.syslog parses enabled, ident, facility and the remote target") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("telemetry_syslog_parse");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `telemetry:
  syslog:
    enabled: true
    ident: mytag
    facility: LOCAL3
    address: 192.168.1.22
    port: 5514
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.telemetry.syslog.enabled, "enabled must parse");
    assert(conf.telemetry.syslog.ident == "mytag",
            "expected ident mytag, got " ~ conf.telemetry.syslog.ident);
    assert(conf.telemetry.syslog.facility == SyslogFacility.local3,
            "facility spelling is case-insensitive, got "
            ~ conf.telemetry.syslog.facility.to!string);
    assert(conf.telemetry.syslog.address == "192.168.1.22",
            "expected remote address 192.168.1.22, got " ~ conf.telemetry.syslog.address);
    assert(conf.telemetry.syslog.port == 5514,
            "expected remote port 5514, got " ~ conf.telemetry.syslog.port.to!string);
}

@("unknown facility name is rejected naming the path and valid values") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("telemetry_facility_unknown");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `telemetry:
  syslog:
    enabled: true
    ident: mytag
    facility: local9
`;
    File(tmpFile, "w").write(yaml);

    string[] warnings;
    void delegate(logger.LogLevel, string) capture = (logger.LogLevel lvl, string msg) {
        warnings ~= msg;
    };
    auto syslogConf = applyConfig(SyslogTelemetryConfig.init,
            loadYamlValue(Path(tmpFile))["telemetry"]["syslog"], capture);
    assert(warnings.canFind!(w => w.canFind("facility") && w.canFind("local9")),
            warnings.to!string);
    assert(syslogConf.facility == SyslogFacility.user,
            "the rejected facility must not be applied, got " ~ syslogConf.facility.to!string);
    assert(syslogConf.enabled, "sibling keys still parse");
    assert(syslogConf.ident == "mytag", "sibling keys still parse");
}

@("empty ident with enabled throws naming the path") unittest {
    import std.algorithm : canFind;

    auto conf = nudgesValidateTestConfig();
    conf.telemetry.syslog.enabled = true;
    conf.telemetry.syslog.ident = "";
    bool threw;
    string msg;
    try {
        validateConfig(conf);
    } catch (Exception e) {
        threw = true;
        msg = e.msg;
    }
    assert(threw, "validateConfig must throw for an empty ident on an enabled sink");
    assert(canFind(msg, "telemetry.syslog.ident"),
            "error message must name the dotted path, got: " ~ msg);
}

@("empty ident with disabled passes validateConfig") unittest {
    auto conf = nudgesValidateTestConfig();
    conf.telemetry.syslog.enabled = false;
    conf.telemetry.syslog.ident = "";
    validateConfig(conf);
}

/// Regression: a YAML float whose value differs from the struct default must
/// actually apply - the duplicate empty isFloatingPoint branch used to make
/// the assignment unreachable (silently keeping the default).
@("a YAML float value that differs from the struct default is applied") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_float_applies");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `nudges:
  compression:
    threshold: 0.75
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);

    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.nudges.compression.threshold == 0.75,
            "float config value must override the struct default, got "
            ~ conf.nudges.compression.threshold.to!string);
}

@("tool broker validation warns on invalid configs and stays silent on valid ones") unittest {
    import std.algorithm : canFind;

    // Shipped defaults validate silently: taskDone is registered and
    // untagged (registered by tool_call's module ctor, which runs first).
    auto conf = LlmConfig.init;
    assert(validateToolBrokerConfig(conf).empty);

    // An unknown neverHide name cannot be protected - warn.
    conf.toolBroker.neverHideTools = ["taskDone", "bogus_no_hide"];
    auto warnings = validateToolBrokerConfig(conf);
    assert(warnings.length == 1, warnings.to!string);
    assert(warnings[0].canFind("bogus_no_hide"), warnings.to!string);

    // A group listing an unregistered tool warns; an empty
    // undescribed group warns; a group listing a registered tool stays
    // silent; an empty DESCRIBED group stays silent (the MCP preset shape).
    conf = LlmConfig.init;
    conf.toolBroker.groups = [
        "workarea": GroupConfig("Workarea tools.", ["readFile", "bogus_tool"]),
        "empty": GroupConfig("", []),
        "preset": GroupConfig("Nothing here.", []),
        "good": GroupConfig("Fine.", ["taskDone"]),
    ];
    warnings = validateToolBrokerConfig(conf);
    assert(warnings.length == 2, warnings.to!string);
    assert(warnings[0].canFind("empty"), warnings.to!string);
    assert(warnings[1].canFind("workarea"), warnings.to!string);
    assert(warnings[1].canFind("bogus_tool"), warnings.to!string);

    // A fully valid config (groups + hiddenTags + alwaysOn + neverHide all
    // consistent) validates silently.
    conf = LlmConfig.init;
    conf.toolBroker.groups = [
        "workarea": GroupConfig("Workarea tools.", ["readFile", "taskDone"])
    ];
    conf.toolBroker.hiddenTags = ["workarea"];
    conf.toolBroker.alwaysOn = ["taskDone"];
    conf.toolBroker.neverHideTools = ["taskDone", "readFile"];
    assert(validateToolBrokerConfig(conf).empty);

    // A hiddenTags entry that names neither a group nor a registered
    // tool warns; alwaysOn likewise. A defined group name and a registered
    // tool name stay silent.
    conf = LlmConfig.init;
    conf.toolBroker.groups["workarea"] = GroupConfig("Workarea tools.", [
        "taskDone"
    ]);
    conf.toolBroker.hiddenTags = ["workarea", "ghost_group"];
    conf.toolBroker.alwaysOn = ["taskDone", "ghost_tool"];
    warnings = validateToolBrokerConfig(conf);
    assert(warnings.length == 2, warnings.to!string);
    assert(warnings[0].canFind("hiddenTags"), warnings.to!string);
    assert(warnings[0].canFind("ghost_group"), warnings.to!string);
    assert(warnings[1].canFind("alwaysOn"), warnings.to!string);
    assert(warnings[1].canFind("ghost_tool"), warnings.to!string);

    // A per-model toolBroker override is validated on its resolved view:
    // an override listing an unregistered tool warns with the model's label;
    // a fully-unset override resolves to the global block and stays silent.
    conf = LlmConfig.init;
    conf.toolBroker.groups["workarea"] = GroupConfig("Workarea tools.", [
        "taskDone"
    ]);
    conf.codeModels.length = 1;
    conf.codeModels[0].modelName = "test";
    conf.codeModels[0].toolBroker.groups = Nullable!(GroupConfig[string])(
            [
        "workarea": GroupConfig("Workarea tools.", [
            "taskDone", "ghost_model_tool"
        ])
    ]);
    warnings = validateToolBrokerConfig(conf);
    assert(warnings.length == 1, warnings.to!string);
    assert(warnings[0].canFind("model 'test'"), warnings.to!string);
    assert(warnings[0].canFind("ghost_model_tool"), warnings.to!string);

    // A fully-unset override resolves to the global block - no duplicate
    // warnings, silence.
    conf = LlmConfig.init;
    conf.toolBroker.groups["workarea"] = GroupConfig("Workarea tools.", [
        "taskDone"
    ]);
    conf.codeModels.length = 1;
    conf.codeModels[0].modelName = "test";
    warnings = validateToolBrokerConfig(conf);
    assert(warnings.empty, warnings.to!string);
}

// The warning path: applyConfig's unknown-key loop collects the orphan key
// into ToolBrokerConfig.unknownYamlKeys, and the startup validator turns it
// into the warning.
@("a leftover toolTagDescriptions key warns with a pointer to groups") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_toolbroker_migration");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    string yaml = `toolBroker:
  toolTagDescriptions:
    workarea: "Files in the agent workarea."
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    auto warnings = validateToolBrokerConfig(conf);
    assert(warnings.length == 1, warnings.to!string);
    assert(warnings[0].canFind("toolTagDescriptions"), warnings.to!string);
    assert(warnings[0].canFind("groups"), warnings.to!string);
}

@("a meta-tool in a described group warns; ungrouped or empty-description groups stay silent") unittest {
    import std.algorithm : canFind;

    // Silent: no groups at all.
    assert(discoveryMetaToolTagWarnings(ToolBrokerConfig.init, "toolBroker").empty);

    // Silent: the meta-tool is ungrouped, or in a group whose description is
    // empty. A described group without the meta-tool is silent too.
    auto conf = ToolBrokerConfig.init;
    conf.groups["vague"] = GroupConfig("", ["listToolTags"]);
    conf.groups["other"] = GroupConfig("Other tools.", ["taskDone"]);
    assert(discoveryMetaToolTagWarnings(conf, "toolBroker").empty);

    // Warn: the meta-tool is a member of a described group.
    conf.groups["vague"].description = "Tag tools.";
    auto warnings = discoveryMetaToolTagWarnings(conf, "toolBroker");
    assert(warnings.length == 1, warnings.to!string);
    assert(warnings[0].canFind("listToolTags"), warnings.to!string);
    assert(warnings[0].canFind("vague"), warnings.to!string);
}

@("default LlmConfig carries the time-based tier knobs") unittest {
    auto conf = LlmConfig.init;
    assert(conf.shortTermDays == 7);
    assert(conf.longTermDays == 100);
    assert(conf.tierPassIntervalHours == 6);
}

@("memory tier dir helpers append the tier name to the area dir") unittest {
    assert(memoryShortDir(Path("a")).toString == "a/short");
    assert(memoryLongDir(Path("a")).toString == "a/long");
    assert(memoryArchiveDir(Path("a")).toString == "a/archive");
}

@("makeLocalSetupFileStructure creates the tier subdirs and is idempotent") unittest {
    import std.path : buildPath;

    auto tmpDir = buildPath("llmfun_test", "config_tier_dirs");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);

    auto conf = LlmConfig.init;
    conf.dataDir = Path(buildPath(tmpDir, "data"));
    conf.workArea = Path(buildPath(tmpDir, "workarea"));
    makeLocalSetupFileStructure(conf);
    makeLocalSetupFileStructure(conf);

    foreach (tier; ["short", "long", "archive"])
        assert(buildPath(tmpDir, "data", "memory", tier).exists, tier);
}

@("ensureMemoryTierDirs creates the tier subdirs under EVERY memory area and is idempotent") unittest {
    import std.path : buildPath;
    import llm.test_util : testArea;

    auto tmpDir = testArea("ensure_tier_dirs");
    scope (exit)
        tmpDir.cleanup;

    // Two areas, like the default resolution (local data dir + XDG home).
    auto areas = [
        Path(buildPath(tmpDir, "local", "memory")),
        Path(buildPath(tmpDir, "xdg", "memory"))
    ];
    // Pre-existing structure in one area only: the other must still be fixed.
    mkdirRecurse((areas[1] ~ "short").toString);

    ensureMemoryTierDirs(areas);
    ensureMemoryTierDirs(areas); // idempotent

    foreach (area; areas)
        foreach (tier; ["short", "long", "archive"])
            assert((area ~ tier).exists, area.toString ~ "/" ~ tier);
}

@("pinnedChatSessions round-trips through state.json, and invalid ids are filtered on load") unittest {
    import std.algorithm : canFind;
    import std.file : write;
    import std.json : parseJSON;
    import std.path : buildPath;

    import llm.test_util : testArea;

    auto tmpDir = testArea("config_pinned_roundtrip");
    scope (exit)
        tmpDir.cleanup;

    auto conf = LlmConfig.init;
    conf.dataDir = Path(buildPath(tmpDir, "data"));
    mkdirRecurse(conf.dataDir.toString);

    conf.pinnedChatSessions = [
        "20260101-120000-abcd", "20260101-130000-ffff", "bogus"
    ];
    conf.saveState();

    // The saved JSON carries the key with all three ids.
    auto saved = parseJSON((conf.dataDir ~ "state.json").readText);
    assert("pinnedChatSessions" in saved, "state.json must carry pinnedChatSessions");
    assert(saved["pinnedChatSessions"].array.length == 3);

    // Restart simulation: a fresh load keeps only the valid ids.
    auto reloaded = LlmConfig.init;
    reloaded.dataDir = conf.dataDir;
    reloaded.loadState();
    assert(reloaded.pinnedChatSessions.length == 2, "exactly the two valid ids survive the reload");
    assert(reloaded.pinnedChatSessions.canFind("20260101-120000-abcd")
            && reloaded.pinnedChatSessions.canFind("20260101-130000-ffff"),
            "both valid ids survive the reload");
    assert(!reloaded.pinnedChatSessions.canFind("bogus"),
            "an invalid id is dropped on load, never aborting startup");

    // A hand-edited file with a duplicated id loads a canonical (deduped) set.
    write(buildPath(conf.dataDir.toString, "state.json"),
            `{"pinnedChatSessions": ["20260101-120000-abcd", "20260101-120000-abcd"]}`);
    reloaded.loadState();
    assert(reloaded.pinnedChatSessions == ["20260101-120000-abcd"],
            "a duplicated pinned id collapses on load");
}

@("state.json without pinnedChatSessions (or with a non-array value) loads an empty pin set") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("config_pinned_missing_key");
    scope (exit)
        tmpDir.cleanup;

    auto conf = LlmConfig.init;
    conf.dataDir = Path(buildPath(tmpDir, "data"));
    mkdirRecurse(conf.dataDir.toString);

    // An old state.json without the key (hand-written: saveState now always
    // writes it).
    File(buildPath(conf.dataDir.toString, "state.json"), "w").writeln(
            `{"activeChatSessionId": "20260101-120000-abcd"}`);
    conf.loadState();
    assert(conf.pinnedChatSessions.empty, "a file without the key loads an empty set");

    // A non-array value is tolerated too (getValue falls back to the default).
    File(buildPath(conf.dataDir.toString, "state.json"), "w").writeln(
            `{"pinnedChatSessions": "nope"}`);
    conf.loadState();
    assert(conf.pinnedChatSessions.empty, "a non-array pin value loads an empty set");
}

@("trySaveState reports a failed write, saveState keeps its nothrow swallow") unittest {
    import std.path : buildPath;

    import llm.test_util : testArea;

    auto tmpDir = testArea("config_pinned_save_failure");
    scope (exit)
        tmpDir.cleanup;

    auto conf = LlmConfig.init;
    conf.dataDir = Path(buildPath(tmpDir, "data"));
    mkdirRecurse(conf.dataDir.toString);
    conf.pinnedChatSessions = ["20260101-120000-abcd"];

    // The tmp write target is a directory, so File(tempFile, "w") throws.
    mkdirRecurse((conf.dataDir ~ "state.json.tmp").toString);
    assert(conf.trySaveState() !is null, "a failed write must be reported as the message");

    conf.saveState(); // must not throw (the no-throw contract stays)
}

@("per-model compression.mode: bogus is a parse error naming the valid values") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("config_agentsmd_bogus_mode");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");

    // Explicit collector instead of a sharedLog swap (AGENTS.md Testing rule).
    string[] warnings;

    // Per-model block: the bogus mode spelling is rejected with a warning, so
    // that Nullable override field stays unset and the model inherits the
    // global value. (The global-block half of this scenario is covered by the
    // existing `unknown compression.mode` unittest above.)
    string yaml = `agentsMd:
  compression:
    mode: summary
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
    agentsMd:
      mode: bogus
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)),
            (logger.LogLevel lvl, string msg) { warnings ~= msg; });
    assert(conf.agentsMd.compression.mode == CompressionMode.summary);
    assert(conf.codeModels[0].agentsMd.mode.isNull,
            "the rejected override must not be applied, got "
            ~ conf.codeModels[0].agentsMd.mode.to!string);
    assert(warnings.canFind!(w => w.canFind("bogus")
            && w.canFind("auto | full | summary")), warnings.to!string);
}

@("per-model agentsMd YAML block parses; effectiveAgentsMd layers it over the global") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_agentsmd_model");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);
    auto tmpFile = buildPath(tmpDir, "test.yaml");

    // Global block + per-model per-field override: restated keys win,
    // unspecified keys inherit the global block.
    string yaml = `agentsMd:
  enabled: false
  compression:
    mode: summary
    thresholdKb: 100
  ragIndex: false
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
    agentsMd:
      mode: full
      thresholdKb: 5
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    auto resolved = effectiveAgentsMd(conf, conf.codeModels[0]);
    assert(!resolved.enabled, "absent model enabled inherits the global false");
    assert(resolved.compression.mode == CompressionMode.full, "restated mode wins");
    assert(resolved.compression.thresholdKb == 5, "restated thresholdKb wins");
    assert(!resolved.ragIndex, "absent model ragIndex inherits the global false");

    // A model without an agentsMd block inherits the global as-is.
    resolved = effectiveAgentsMd(conf, CodeModelConfig.init);
    assert(!resolved.enabled);
    assert(resolved.compression.mode == CompressionMode.summary);
    assert(resolved.compression.thresholdKb == 100);
    assert(!resolved.ragIndex);

    // Absent global block: the built-in defaults are the base layer.
    yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
    agentsMd:
      enabled: true
`;
    File(tmpFile, "w").write(yaml);
    conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    resolved = effectiveAgentsMd(conf, conf.codeModels[0]);
    assert(resolved.enabled, "restated model enabled wins over the built-in default");
    assert(resolved.compression.mode == CompressionMode.auto_);
    assert(resolved.compression.thresholdKb == 20);
    assert(resolved.ragIndex);
}

@("agentsMdSourceSummary reports per-field provenance: per-model, global, default") unittest {
    import std.algorithm.searching : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    auto tmpDir = buildPath("llmfun_test", "config_agentsmd_source");
    mkdirRecurse(tmpDir);
    scope (exit)
        rmdirRecurse(tmpDir);
    auto tmpFile = buildPath(tmpDir, "test.yaml");

    // Global block restates mode (global layer), per-model restates thresholdKb
    // (per-model layer); enabled and ragIndex come from the built-in defaults.
    string yaml = `agentsMd:
  compression:
    mode: summary
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
    agentsMd:
      thresholdKb: 5
`;
    File(tmpFile, "w").write(yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));

    auto source = agentsMdSourceSummary(conf, conf.codeModels[0]);
    assert(source.canFind("mode=summary (global)"), source);
    assert(source.canFind("thresholdKb=5 (per-model)"), source);
    assert(source.canFind("enabled=true (default)"), source);
    assert(source.canFind("ragIndex=true (default)"), source);

    // No agentsMd anywhere: everything reports the built-in default layer.
    yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`;
    File(tmpFile, "w").write(yaml);
    conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    source = agentsMdSourceSummary(conf, conf.codeModels[0]);
    assert(source == "enabled=true (default), mode=auto (default), "
            ~ "thresholdKb=20 (default), ragIndex=true (default)", source);
}

version (unittest) {
    /// Minimal LlmConfig whose promptDir holds only AGENT.md, with skills
    /// disabled so getPrompt never touches the (null) skill manager.
    private LlmConfig agentMdComposeTestConfig(string promptDir) {
        LlmConfig conf;
        conf.disableSkills = true;
        conf.promptDir = [promptDir.Path];
        return conf;
    }
}

@("getPrompt with an empty payload injects nothing") unittest {
    import std.file : write;

    import llm.test_util : testArea;

    auto td = testArea("getprompt_empty_payload");
    scope (exit)
        td.cleanup;
    write(td.workArea ~ "AGENT.md", "Base prompt.");
    auto conf = agentMdComposeTestConfig(td.workArea);

    auto prompt = conf.getPrompt(null, "AGENT.md", addSkills: true, agentsMd: AgentsMdPrompt.init);
    assert(prompt == "Base prompt.", "empty payload must inject nothing");
}

@("getPrompt with a whitespace-only payload injects nothing") unittest {
    import std.file : write;

    import llm.test_util : testArea;

    auto td = testArea("getprompt_whitespace_payload");
    scope (exit)
        td.cleanup;
    write(td.workArea ~ "AGENT.md", "Base prompt.");
    auto conf = agentMdComposeTestConfig(td.workArea);

    auto prompt = conf.getPrompt(null, "AGENT.md", addSkills: true, agentsMd: AgentsMdPrompt("  \n\t",
            "agent_md_0a1b2c3d"));
    assert(prompt == "Base prompt.", "whitespace-only payload counts as absent");
}

@("getPrompt injects the summary payload and a pointer instruction naming the exact RAG topic") unittest {
    import std.algorithm : canFind;
    import std.file : write;

    import llm.test_util : testArea;

    auto td = testArea("getprompt_summary_pointer");
    scope (exit)
        td.cleanup;
    write(td.workArea ~ "AGENT.md", "Base prompt.");
    auto conf = agentMdComposeTestConfig(td.workArea);

    auto prompt = conf.getPrompt(null, "AGENT.md", addSkills: true, agentsMd: AgentsMdPrompt(
            "# AGENTS.md Rules\n- Rule 1", "agent_md_0a1b2c3d"));

    assert(prompt.canFind("# AGENTS.md Rules"), "summary payload injected");
    assert(prompt.canFind("query your RAG knowledge base for topic `agent_md_0a1b2c3d`"),
            "pointer instruction must embed the exact RAG topic name");
    assert(indexOf(prompt, "Base prompt.") < indexOf(prompt, "# AGENTS.md Rules")
            && indexOf(prompt, "# AGENTS.md Rules") < indexOf(prompt,
                "query your RAG knowledge base"), "order: base → payload → pointer instruction");
}

@("getPrompt with an empty ragTopic emits no pointer instruction") unittest {
    import std.algorithm : canFind;
    import std.file : write;

    import llm.test_util : testArea;

    auto td = testArea("getprompt_summary_no_pointer");
    scope (exit)
        td.cleanup;
    write(td.workArea ~ "AGENT.md", "Base prompt.");
    auto conf = agentMdComposeTestConfig(td.workArea);

    auto prompt = conf.getPrompt(null, "AGENT.md", addSkills: true, agentsMd: AgentsMdPrompt(
            "# AGENTS.md Rules", ""));

    assert(prompt.canFind("# AGENTS.md Rules"), "payload still injected");
    assert(!prompt.canFind("query your RAG knowledge base"),
            "no pointer instruction without a ragTopic");
}

@("getPrompt with an empty payload injects nothing even with a ragTopic set") unittest {
    import std.file : write;

    import llm.test_util : testArea;

    auto td = testArea("getprompt_empty_payload_ragtopic");
    scope (exit)
        td.cleanup;
    write(td.workArea ~ "AGENT.md", "Base prompt.");
    auto conf = agentMdComposeTestConfig(td.workArea);

    auto prompt = conf.getPrompt(null, "AGENT.md", addSkills: true, agentsMd: AgentsMdPrompt("",
            "agent_md_0a1b2c3d"));

    assert(prompt == "Base prompt.", "empty payload wins: no injection, no instruction");
}

@("composeAgentMdRagPointer embeds the topic name in the pointer wording") unittest {
    const instruction = composeAgentMdRagPointer("agent_md_0a1b2c3d");
    assert(instruction == "For detailed explanations, architecture justifications, or lengthy code examples, "
            ~ "query your RAG knowledge base for topic `agent_md_0a1b2c3d`; however, you must obey the "
            ~ "summarized rules listed above at all times.");
}

@("composeAgentMdRagPointer embeds the topic name in the pointer wording") unittest {
    const instruction = composeAgentMdRagPointer("agent_md_0a1b2c3d");
    assert(instruction == "For detailed explanations, architecture justifications, or lengthy code examples, "
            ~ "query your RAG knowledge base for topic `agent_md_0a1b2c3d`; however, you must obey the "
            ~ "summarized rules listed above at all times.");
}

private string dragDropTestYaml(string table) {
    return "codeModels:\n  - modelName: test\n    display: test42\n    server:\n      url: http://localhost:8080\n"
        ~ table;
}

@("absent dragDrop key keeps the defaults") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("dragdrop_absent");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    File(tmpFile, "w").write(dragDropTestYaml(""));
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.dragDrop.destination == "dropped",
            "expected default 'dropped', got " ~ conf.dragDrop.destination);
    assert(conf.dragDrop.conversionTimeout == "10 minutes",
            "expected default '10 minutes', got " ~ conf.dragDrop.conversionTimeout);
    assert(conf.dragDrop.converters.empty, "expected no converters by default");
    validateConfig(conf); // the defaults validate
}

@("the dragDrop table parses with the converter order preserved") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("dragdrop_parse");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    File(tmpFile, "w").write(dragDropTestYaml(`dragDrop:
  destination: dropped/inbox
  conversionTimeout: "2 minutes"
  converters:
    - extensions: [".docx", ".doc"]
      command: ["pandoc", "-f", "docx", "-t", "gfm", "@{llmfun_src}", "-o", "@{llmfun_dst}"]
    - extensions: [".odt"]
      command: ["pandoc", "@{llmfun_src}", "-o", "@{llmfun_dst}"]
`));
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.dragDrop.destination == "dropped/inbox",
            "expected 'dropped/inbox', got " ~ conf.dragDrop.destination);
    assert(conf.dragDrop.conversionTimeout == "2 minutes",
            "expected '2 minutes', got " ~ conf.dragDrop.conversionTimeout);
    assert(conf.dragDrop.converters.length == 2,
            "expected 2 rules, got " ~ conf.dragDrop.converters.length.to!string);
    assert(conf.dragDrop.converters[0].extensions == [".docx", ".doc"], "order must be preserved");
    assert(conf.dragDrop.converters[0].command.canFind("@{llmfun_dst}"),
            "command must carry the placeholders");
    assert(conf.dragDrop.converters[1].extensions == [".odt"], "the second rule must be its own");
    validateConfig(conf); // and the parsed table validates
}

@("validateConfig rejects an absolute dragDrop.destination and a '..' segment") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    foreach (destination; ["/tmp/dropped", "dropped/../escape", "."]) {
        auto tmpDir = testArea("dragdrop_destination");
        scope (exit)
            tmpDir.cleanup;
        auto tmpFile = buildPath(tmpDir, "test.yaml");
        File(tmpFile, "w").write(dragDropTestYaml("dragDrop:\n  destination: " ~ destination ~ "\n"));
        auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
        assert(conf.dragDrop.destination == destination,
                "parse must accept it, got " ~ conf.dragDrop.destination);
        bool threw;
        string msg;
        try {
            validateConfig(conf);
        } catch (Exception e) {
            threw = true;
            msg = e.msg;
        }
        assert(threw, "validateConfig must reject destination '" ~ destination ~ "'");
        assert(msg.canFind("dragDrop.destination"), "unexpected error message: " ~ msg);
    }
}

@("validateConfig rejects an unparseable dragDrop.conversionTimeout and accepts durations") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    foreach (timeout; ["35 km", "soon", ""]) {
        auto tmpDir = testArea("dragdrop_timeout_bad");
        scope (exit)
            tmpDir.cleanup;
        auto tmpFile = buildPath(tmpDir, "test.yaml");
        File(tmpFile, "w").write(
                dragDropTestYaml("dragDrop:\n  conversionTimeout: \"" ~ timeout ~ "\"\n"));
        auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
        bool threw;
        string msg;
        try {
            validateConfig(conf);
        } catch (Exception e) {
            threw = true;
            msg = e.msg;
        }
        assert(threw, "validateConfig must reject conversionTimeout '" ~ timeout ~ "'");
        assert(msg.canFind("dragDrop.conversionTimeout"), "unexpected error message: " ~ msg);
    }

    foreach (timeout; ["10 minutes", "2 minutes 30 seconds", "1 hours"]) {
        auto tmpDir = testArea("dragdrop_timeout_ok");
        scope (exit)
            tmpDir.cleanup;
        auto tmpFile = buildPath(tmpDir, "test.yaml");
        File(tmpFile, "w").write(
                dragDropTestYaml("dragDrop:\n  conversionTimeout: \"" ~ timeout ~ "\"\n"));
        auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
        assert(conf.dragDrop.conversionTimeout == timeout,
                "parse must carry the raw string, got " ~ conf.dragDrop.conversionTimeout);
        validateConfig(conf); // my.parseDuration accepts it: no throw
    }
}

@("validateConfig rejects a converter rule without extensions or command") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    foreach (key; ["extensions", "command"]) {
        auto tmpDir = testArea("dragdrop_rule_" ~ key);
        scope (exit)
            tmpDir.cleanup;
        auto tmpFile = buildPath(tmpDir, "test.yaml");
        string yaml;
        if (key == "extensions")
            yaml = dragDropTestYaml(
                    "dragDrop:\n  converters:\n    - extensions: []\n      command: [\"pandoc\"]\n");
        else
            yaml = dragDropTestYaml(
                    "dragDrop:\n  converters:\n    - extensions: [\".docx\"]\n      command: []\n");
        File(tmpFile, "w").write(yaml);
        auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
        bool threw;
        string msg;
        try {
            validateConfig(conf);
        } catch (Exception e) {
            threw = true;
            msg = e.msg;
        }
        assert(threw, "validateConfig must reject an empty converters." ~ key);
        assert(msg.canFind("dragDrop.converters[0]." ~ key), "unexpected error message: " ~ msg);
    }
}

@("a duplicate extension across converter rules is warned, not rejected") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("dragdrop_duplicate_extension");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    File(tmpFile, "w").write(dragDropTestYaml(`dragDrop:
  converters:
    - extensions: [".docx", ".doc"]
      command: ["pandoc", "-f", "docx", "-t", "gfm", "@{llmfun_src}", "-o", "@{llmfun_dst}"]
    - extensions: [".docx"]
      command: ["libreoffice", "--headless", "--convert-to", "txt", "@{llmfun_src}"]
`));
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    // The warning is data: rendered by validateConfig, collected by the helper.
    const warnings = validateDragDropConfig(conf.dragDrop);
    assert(warnings.length == 1,
            "expected one duplicate-extension warning, got " ~ warnings.length.to!string);
    assert(warnings[0].canFind("'.docx'") && warnings[0].canFind("converters[0]")
            && warnings[0].canFind("converters[1]"), "unexpected warning: " ~ warnings[0]);
    validateConfig(conf); // must not throw
}

@("absent dragDrop.ragSync keeps the defaults") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("dragsync_absent");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    File(tmpFile, "w").write(dragDropTestYaml(""));
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(conf.dragDrop.ragSync.enabled, "ragSync must be enabled by default");
    assert(conf.dragDrop.ragSync.maxFileKb == 10240,
            "expected default 10240 maxFileKb, got " ~ conf.dragDrop.ragSync.maxFileKb.to!string);
    assert(conf.dragDrop.ragSync.batchFiles == 256,
            "expected default 256 batchFiles, got " ~ conf.dragDrop.ragSync.batchFiles.to!string);
    validateConfig(conf); // the defaults validate
}

@("the dragDrop.ragSync table parses with overrides") unittest {
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("dragsync_parse");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    File(tmpFile, "w").write(dragDropTestYaml(`dragDrop:
  ragSync:
    enabled: false
    maxFileKb: 512
    batchFiles: 8
`));
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(!conf.dragDrop.ragSync.enabled, "the explicit enabled must override");
    assert(conf.dragDrop.ragSync.maxFileKb == 512,
            "expected 512 maxFileKb, got " ~ conf.dragDrop.ragSync.maxFileKb.to!string);
    assert(conf.dragDrop.ragSync.batchFiles == 8,
            "expected 8 batchFiles, got " ~ conf.dragDrop.ragSync.batchFiles.to!string);
    validateConfig(conf); // and the parsed table validates
}

@("validateConfig rejects non-positive dragDrop.ragSync values") unittest {
    import std.algorithm : canFind;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    foreach (line; [
        "maxFileKb: 0", "maxFileKb: -5", "batchFiles: 0", "batchFiles: -1"
    ]) {
        import std.array : split;

        const key = line.split(":")[0];
        auto tmpDir = testArea("dragsync_bad_" ~ key);
        scope (exit)
            tmpDir.cleanup;
        auto tmpFile = buildPath(tmpDir, "test.yaml");
        File(tmpFile, "w").write(dragDropTestYaml("dragDrop:\n  ragSync:\n    " ~ line ~ "\n"));
        auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
        bool threw;
        string msg;
        try {
            validateConfig(conf);
        } catch (Exception e) {
            threw = true;
            msg = e.msg;
        }
        assert(threw, "validateConfig must reject ragSync '" ~ line ~ "'");
        assert(msg.canFind("dragDrop.ragSync." ~ key), "unexpected error message: " ~ msg);
    }
}

@("mcpServers YAML entries bind command, args, env, cwd, tags, enabled and timeout and keep the enabled and timeout defaults") unittest {
    import llm.test_util : testArea;

    auto tmpDir = testArea("mcpServers_bind");
    scope (exit)
        tmpDir.cleanup;
    string yaml = `mcpServers:
  github:
    command: npx
    args: ["-y", "@modelcontextprotocol/server-github"]
    env: { GITHUB_TOKEN: "abc" }
    cwd: /tmp/work
    tags: [mcp]
    enabled: false
    timeout: "1 minutes 20 seconds"
  minimal:
    command: server
`;
    auto tmpFile = tmpDir.createFile("test.yaml", yaml);
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(tmpFile));
    assert(conf.mcpServers.length == 2,
            "two servers must bind, got " ~ conf.mcpServers.length.to!string);
    auto full = conf.mcpServers["github"];
    assert(full.command == "npx", "command mismatch: " ~ full.command);
    assert(full.args == ["-y", "@modelcontextprotocol/server-github"],
            "args mismatch: " ~ full.args.to!string);
    assert(full.env == ["GITHUB_TOKEN": "abc"], "env mismatch");
    assert(full.cwd == "/tmp/work", "cwd mismatch: " ~ full.cwd);
    assert(full.tags == ["mcp"], "tags mismatch: " ~ full.tags.to!string);
    assert(!full.enabled, "explicit enabled: false must bind");
    assert(full.timeout == 80.seconds, "timeout mismatch: " ~ full.timeout.to!string);

    auto minimal = conf.mcpServers["minimal"];
    assert(minimal.enabled, "enabled must default to true");
    assert(minimal.timeout == 60.seconds,
            "timeout must default to 60 seconds, got " ~ minimal.timeout.to!string);
    assert(minimal.args.empty && minimal.env.empty && minimal.cwd.empty
            && minimal.tags.empty, "absent fields must keep their empty defaults");
}

@(
        "sanitizeMcpServers drops invalid server keys and empty commands and normalises a non-positive timeout") unittest {
    LlmConfig conf;
    conf.mcpServers["Bad Key"] = McpServerConfig(command: "cmd");
    conf.mcpServers["has__dunder"] = McpServerConfig(command: "cmd");
    conf.mcpServers["no_command"] = McpServerConfig();
    conf.mcpServers["zero_timeout"] = McpServerConfig(command: "cmd", timeout: Duration.zero);
    conf.mcpServers["negative_timeout"] = McpServerConfig(command: "cmd", timeout: seconds(-5));
    conf.mcpServers["ok"] = McpServerConfig(command: "cmd", timeout: msecs(500));
    conf.mcpServers["disabled"] = McpServerConfig(command: "cmd", enabled: false);

    auto dropped = sanitizeMcpServers(conf, true);
    dropped.sort();
    assert(dropped == ["Bad Key", "has__dunder", "no_command"],
            "dropped keys mismatch: " ~ dropped.to!string);

    assert(conf.mcpServers.length == 4, "only the valid entries must remain");
    assert(conf.mcpServers["zero_timeout"].timeout == 60.seconds,
            "a zero timeout must normalise to 60 seconds");
    assert(conf.mcpServers["negative_timeout"].timeout == 60.seconds,
            "a negative timeout must normalise to 60 seconds");
    assert(conf.mcpServers["ok"].timeout == msecs(500), "a positive timeout must be kept");
    assert(!conf.mcpServers["disabled"].enabled, "an enabled: false entry must be kept");
}

@("stripMcpServers removes the mcpServers block and returns the removed server keys") unittest {
    auto layer = parseJSON(
            `{"mcpServers": {"b": {"command": "x"}, "a": {"command": "y"}}, "other": 42}`);
    auto removed = stripMcpServers(layer);
    removed.sort();
    assert(removed == ["a", "b"], "removed keys mismatch: " ~ removed.to!string);
    assert("mcpServers" !in layer, "the block must be removed");
    assert(layer["other"].integer == 42, "other keys must be untouched");

    auto withoutBlock = parseJSON(`{"other": 1}`);
    assert(stripMcpServers(withoutBlock).length == 0, "an absent block must return no keys");
    assert(withoutBlock["other"].integer == 1);

    JSONValue nonObject = JSONValue(7);
    assert(stripMcpServers(nonObject).length == 0, "a non-object layer is a no-op");

    auto listBlock = parseJSON(`{"mcpServers": [1, 2], "other": 3}`);
    assert(stripMcpServers(listBlock).length == 0, "a non-object block yields no keys");
    assert("mcpServers" !in listBlock, "a non-object block must still be removed");
    assert(listBlock["other"].integer == 3);
}

@("a CWD overlay with workarea != CWD loses mcpServers without trustedConfig and keeps it with it") unittest {
    import llm.test_util : testArea;

    auto tmpDir = testArea("mcpServers_trust_gate");
    scope (exit)
        tmpDir.cleanup;

    string yaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
mcpServers:
  overlay_srv:
    command: npx
`;
    tmpDir.createFile(".llmfun.yaml", yaml);

    // CWD overlay, workarea elsewhere, untrusted: the block is dropped.
    auto conf = readConfigInternal(Path.init, silent: true, noCwdConfig: false, trustedConfig: false,
            userCliWorkArea: tmpDir.workArea ~ "other", cwd: tmpDir.workArea,
            systemConfigPath: Path.init);
    assert(!conf.codeModels.empty, "the overlay itself must load");
    assert(conf.mcpServers.length == 0, "untrusted CWD overlay must not contribute mcpServers");

    // Same overlay with --trusted-config: the block is kept.
    auto trusted = readConfigInternal(Path.init, silent: true, noCwdConfig: false, trustedConfig: true,
            userCliWorkArea: tmpDir.workArea ~ "other", cwd: tmpDir.workArea,
            systemConfigPath: Path.init);
    assert(trusted.mcpServers.length == 1 && "overlay_srv" in trusted.mcpServers,
            "trusted CWD overlay must keep mcpServers");

    // An explicit --config path is trusted even without --trusted-config.
    auto explicitFile = tmpDir.createFile("explicit.yaml", yaml);
    auto explicitConf = readConfigInternal(explicitFile, silent: true, noCwdConfig: true, trustedConfig: false,
            userCliWorkArea: Path.init, cwd: Path.init, systemConfigPath: Path.init);
    assert(explicitConf.mcpServers.length == 1 && "overlay_srv" in explicitConf.mcpServers,
            "an explicit --config path must be trusted");
}

@("a layer-1 base config mcpServers block is honoured and survives an untrusted CWD overlay") unittest {
    import llm.test_util : testArea;

    auto tmpDir = testArea("mcpServers_layer1_trust");
    scope (exit)
        tmpDir.cleanup;

    string baseYaml = `codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
mcpServers:
  base_srv:
    command: npx
`;
    auto baseFile = tmpDir.createFile("base.yaml", baseYaml);
    tmpDir.createFile(".llmfun.yaml", `mcpServers:
  overlay_srv:
    command: npx
`);

    auto conf = readConfigInternal(Path.init, silent: true, noCwdConfig: false, trustedConfig: false,
            userCliWorkArea: tmpDir.workArea ~ "other", cwd: tmpDir.workArea,
            systemConfigPath: baseFile);
    assert(conf.mcpServers.length == 1, "only the base config entry must remain");
    assert("base_srv" in conf.mcpServers, "the layer-1 mcpServers block must be honoured");
    assert("overlay_srv" !in conf.mcpServers, "the untrusted overlay mcpServers must be stripped");
}

// The `messageBus` block's rules.

private string messageBusTestYaml(string table) {
    return "codeModels:\n  - modelName: test\n    display: test42\n    server:\n      url: http://localhost:8080\n"
        ~ table;
}

@("a messageBus key parses and leaves the other members at their defaults") unittest {
    import std.conv : to;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("msgbus_parse");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    File(tmpFile, "w").write(messageBusTestYaml("messageBus:\n  maxTopics: 7\n"));
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));

    assert(conf.messageBus.maxTopics == 7,
            "expected maxTopics 7, got " ~ conf.messageBus.maxTopics.to!string);
    assert(conf.messageBus.maxDataBytes == 16_384,
            "a partial block must keep maxDataBytes at the default, got "
            ~ conf.messageBus.maxDataBytes.to!string);
    assert(conf.messageBus.enabled, "the bus is enabled by default");
    assert(conf.messageBus.maxMessagesPerSession == 0, "0 = unlimited is the default");
    assert(conf.messageBus.maxMessagesPerTurn == 0, "0 = unlimited is the default");
    assert(conf.messageBus.rootId == "root", "got '" ~ conf.messageBus.rootId ~ "'");
    assert(conf.messageBus.rootRole == "supervisor", "got '" ~ conf.messageBus.rootRole ~ "'");
    assert(conf.messageBus.rootSubscriptions == ["agents"],
            "got " ~ conf.messageBus.rootSubscriptions.to!string);

    validateConfig(conf); // the parsed block validates
}

@("the shipped messageBus defaults validate") unittest {
    import std.exception : collectException;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    // codeModels is required by validateConfig, so the one model is the only non-default entry. Everything else (incl. messageBus) is shipped defaults.
    auto tmpDir = testArea("msgbus_defaults");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    File(tmpFile, "w").write(messageBusTestYaml(""));
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));

    assert(conf.messageBus.enabled, "enabled by default");
    assert(conf.messageBus.maxDataBytes == 16_384, "16 KiB by default");
    assert(conf.messageBus.maxTopics == 64, "64 topics by default");
    assert(conf.messageBus.maxMessagesPerSession == 0, "unlimited by default");
    assert(conf.messageBus.maxMessagesPerTurn == 0, "unlimited by default");
    assert(conf.messageBus.rootId == "root", "the root id default");
    assert(conf.messageBus.rootRole == "supervisor", "the root role default");
    assert(conf.messageBus.rootSubscriptions == ["agents"], "the root topic default");
    assert(!collectException(validateConfig(conf)), "the shipped defaults must validate");
}

@("validateConfig rejects bad messageBus caps, root identity and root topics") unittest {
    import std.algorithm : canFind;
    import std.array : array;
    import std.path : buildPath;
    import std.range : repeat;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("msgbus_validate");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    File(tmpFile, "w").write(messageBusTestYaml(""));
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));

    // The message a mutation is rejected with, or null when it is accepted.
    string rejectedWith(void delegate(ref MessageBusConfig) mutate) {
        auto bad = conf;
        mutate(bad.messageBus);
        try {
            validateConfig(bad);
        } catch (Exception e) {
            return e.msg;
        }
        return null;
    }

    // The numeric caps: the struct invariant documents them but never runs (a struct invariant needs an explicit constructor), so validateConfig is the only place a bad cap is caught.
    auto zeroData = rejectedWith((ref MessageBusConfig m) { m.maxDataBytes = 0; });
    assert(zeroData !is null, "maxDataBytes 0 must be rejected");
    assert(zeroData.canFind("messageBus.maxDataBytes"), "unexpected message: " ~ zeroData);

    auto negativeData = rejectedWith((ref MessageBusConfig m) {
        m.maxDataBytes = -5;
    });
    assert(negativeData !is null, "a negative maxDataBytes must be rejected");
    assert(negativeData.canFind("messageBus.maxDataBytes"), "unexpected message: " ~ negativeData);

    auto zeroTopics = rejectedWith((ref MessageBusConfig m) { m.maxTopics = 0; });
    assert(zeroTopics !is null, "maxTopics 0 must be rejected");
    assert(zeroTopics.canFind("messageBus.maxTopics"), "unexpected message: " ~ zeroTopics);

    auto negativeSession = rejectedWith((ref MessageBusConfig m) {
        m.maxMessagesPerSession = -1;
    });
    assert(negativeSession !is null, "a negative maxMessagesPerSession must be rejected");
    assert(negativeSession.canFind("messageBus.maxMessagesPerSession"),
            "unexpected message: " ~ negativeSession);

    auto negativeTurn = rejectedWith((ref MessageBusConfig m) {
        m.maxMessagesPerTurn = -2;
    });
    assert(negativeTurn !is null, "a negative maxMessagesPerTurn must be rejected");
    assert(negativeTurn.canFind("messageBus.maxMessagesPerTurn"),
            "unexpected message: " ~ negativeTurn);

    // A bad cap in the file is accepted by the parser (the key exists and is an integer) and rejected by the validator, which names the key.
    File(tmpFile, "w").write(messageBusTestYaml("messageBus:\n  maxTopics: 0\n"));
    auto parsedBadCap = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)));
    assert(parsedBadCap.messageBus.maxTopics == 0, "the parser applies the value it was given");
    try {
        validateConfig(parsedBadCap);
        assert(false, "maxTopics: 0 parsed from YAML must be rejected");
    } catch (Exception e) {
        assert(e.msg.canFind("messageBus.maxTopics"), "unexpected message: " ~ e.msg);
    }

    auto emptyRoot = rejectedWith((ref MessageBusConfig m) { m.rootId = ""; });
    assert(emptyRoot !is null, "an empty rootId must be rejected");
    assert(emptyRoot.canFind("messageBus.rootId"), "unexpected message: " ~ emptyRoot);

    auto unknownRole = rejectedWith((ref MessageBusConfig m) {
        m.rootRole = "boss";
    });
    assert(unknownRole !is null, "an unknown rootRole must be rejected");
    assert(unknownRole.canFind("messageBus.rootRole"), "unexpected message: " ~ unknownRole);
    assert(unknownRole.canFind("boss"), "the message must name the role: " ~ unknownRole);
    static foreach (role; messageBusRoles)
        assert(unknownRole.canFind(role), "the message lists '" ~ role ~ "': " ~ unknownRole);

    auto dashTopic = rejectedWith((ref MessageBusConfig m) {
        m.rootSubscriptions = ["bad-topic"];
    });
    assert(dashTopic !is null, "a topic with a '-' must be rejected");
    assert(dashTopic.canFind("messageBus.rootSubscriptions"), "unexpected message: " ~ dashTopic);

    auto emptyTopic = rejectedWith((ref MessageBusConfig m) {
        m.rootSubscriptions = [""];
    });
    assert(emptyTopic !is null, "an empty topic name must be rejected");
    assert(emptyTopic.canFind("messageBus.rootSubscriptions"), "unexpected message: " ~ emptyTopic);

    const tooLongTopic = 'a'.repeat(conf.toolLimits.maxTopicLength + 1).array.idup;
    auto longTopic = rejectedWith((ref MessageBusConfig m) {
        m.rootSubscriptions = [tooLongTopic];
    });
    assert(longTopic !is null, "a topic longer than toolLimits.maxTopicLength must be rejected");
    assert(longTopic.canFind("messageBus.rootSubscriptions"), "unexpected message: " ~ longTopic);
    assert(longTopic.canFind("toolLimits.maxTopicLength"), "unexpected message: " ~ longTopic);

    // The unmutated block passes: the rejections above are the mutations' doing.
    assert(rejectedWith((ref MessageBusConfig) {}) is null, "the defaults must validate");
}

@("an unknown key inside messageBus warns and names the key") unittest {
    import std.algorithm : canFind;
    import std.conv : to;
    import std.path : buildPath;
    import std.stdio : File;

    import llm.test_util : testArea;

    auto tmpDir = testArea("msgbus_unknown");
    scope (exit)
        tmpDir.cleanup;
    auto tmpFile = buildPath(tmpDir, "test.yaml");
    File(tmpFile, "w").write(messageBusTestYaml("messageBus:\n  maxTopics: 7\n  bogus: 1\n"));

    // Explicit collector instead of a sharedLog swap (AGENTS.md Testing rule).
    string[] warnings;
    auto conf = applyLlmConfig(LlmConfig.init, loadYamlValue(Path(tmpFile)),
            (logger.LogLevel lvl, string msg) { warnings ~= msg; });
    assert(conf.messageBus.maxTopics == 7, "the known key still parsed");
    assert(warnings.canFind!(w => w.canFind("MessageBusConfig.bogus")), warnings.to!string);
}

@("messageBusRoles lists exactly the BusRole member names") unittest {
    import std.algorithm : canFind;
    import std.traits : EnumMembers;

    import llm.msgbus.types : BusRole, toName;

    assert(messageBusRoles.length == [EnumMembers!BusRole].length,
            "the config role list and BusRole must have the same length: "
            ~ messageBusRoles.to!string);
    // The rendered name is the contract: `rootRole` names a role and `enumFromName` decodes by `toName`, so the list must hold the wire spelling, not the D identifier.
    static foreach (role; EnumMembers!BusRole)
        assert(messageBusRoles.canFind(role.toName),
                "BusRole." ~ role.stringof ~ " (wire name '" ~ role.toName
                ~ "') is missing from messageBusRoles");
}
