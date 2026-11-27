module llm.tool_call.rag;

import logger = std.logger;
import std.algorithm : canFind, filter, map, startsWith;
import std.array : empty, appender, array;
import std.conv : to, text;
import std.json : JSONValue;
import std.range : enumerate;
import std.regex : Regex, regex;
import std.stdio : File;
import std.string : join, splitLines, strip, toLower;
import std.sumtype : match;

import my.path : Path, AbsolutePath;

import llm.config : ToolLimits, RagConfig, PathCategory;
import llm.rag.access : RagAccess;
import llm.rag.database : cleanFts5;
import llm.rag.rag : RAG, Document, Topic, Origin, Offset, Url;
import llm.tool_call : RegisterLlmFunctions, Context, ParamDescription,
    ParamOptional, ExecuteFuncResult, Function, baseContextToSpecific;
import llm.tool_call.utility : checkAlphaNumUnderscore, pathToWorkarea;

mixin RegisterLlmFunctions!();

interface RAGContext : Context {
    RagAccess getRagAccess();
    bool isPathInsideWorkArea(AbsolutePath path);
    AbsolutePath workArea();
    ToolLimits getToolLimits() @safe;
    RagConfig getRagConfig();
}

private string checkTopic(RAGContext ctx, string topic) @safe {
    if (topic.empty)
        return "error: topic must not be empty";
    auto maxLen = ctx.getToolLimits().maxTopicLength;
    if (topic.length > maxLen)
        return i"error: topic too long. Max $(maxLen) characters".text;
    if (auto err = checkAlphaNumUnderscore(topic))
        return err;
    return null;
}

/// Check if a topic name belongs to the protected AGENTS.md namespace.
/// Topics starting with "agent_md_" are managed exclusively by the system
/// (agent_md.d module) and cannot be modified via agent tool calls.
private bool isAgentMdTopic(string topic) @safe pure nothrow {
    return topic.startsWith("agent_md_");
}

/// Reject protected AGENTS.md topics, returning an error message or null if allowed.
private string checkAgentMdProtection(string topic) @safe pure {
    if (isAgentMdTopic(topic)) {
        return i"error: topic '$(topic)' is protected. AGENTS.md topics (agent_md_*) are managed exclusively by the system and cannot be modified via tool calls."
            .text;
    }
    return null;
}

private string location(Document doc) @safe pure {
    return doc.origin.match!((Topic a) => "topic: " ~ a.name, (Url a) => a.value,
            (Path a) => a.toString);
}

private string toResult(Document[] docs) @safe {
    return docs.enumerate.map!(doc => i"--- Result $(doc.index + 1) ('$(location(doc.value))' in database '$(
            doc.value.databaseName)' line $(doc.value.line.begin)-$(doc.value.line.end) chars $(
            doc.value.offset.begin)-$(doc.value.offset.end) ---\n$(doc.value.data)".text).join(
            "\n\n");
}

/**
 * Generic query helper that works with param structs.
 * Uses compile-time field detection to determine which RAG query method to call:
 * - Both textQuery and vectorQuery present → queryBestMatch
 * - Only textQuery present - queryTextSearch
 * - Only vectorQuery present - querySemantic
 */
private ExecuteFuncResult queryFunc(P)(RAGContext ctx, P params) {
    if (ctx.getRagAccess() is null) {
        return ExecuteFuncResult("error: RAG not available", success: false);
    }
    if (params.topK < 1 || params.topK > ctx.getToolLimits().maxTopK) {
        return ExecuteFuncResult(i"error: params.topK parameter must be in range [1, $(
                ctx.getToolLimits().maxTopK)]".text, success: false);
    }

    string textQuery;
    static if (__traits(hasMember, P, "textQuery")) {
        textQuery = cleanFts5(params.textQuery);
        if (textQuery.strip.empty)
            return ExecuteFuncResult("error: textQuery must not be empty", success: false);
    }

    string vectorQuery;
    static if (__traits(hasMember, P, "vectorQuery")) {
        vectorQuery = params.vectorQuery;
        if (vectorQuery.strip.empty)
            return ExecuteFuncResult("error: vectorQuery must not be empty", success: false);
    }

    try {
        Document[] docs;
        static if (__traits(hasMember, P, "textQuery") && __traits(hasMember, P, "vectorQuery")) {
            docs = ctx.getRagAccess().queryBestMatch(textQuery, vectorQuery,
                    params.topK, params.database);
        } else static if (__traits(hasMember, P, "textQuery")) {
            docs = ctx.getRagAccess().queryTextSearch(textQuery, params.topK, params.database);
        } else {
            docs = ctx.getRagAccess().querySemantic(vectorQuery, params.topK, params.database);
        }

        if (docs.length == 0) {
            auto queryDesc = () {
                static if (__traits(hasMember, P, "textQuery")
                        && __traits(hasMember, P, "vectorQuery")) {
                    return i"textQuery: $(textQuery) vectorQuery: $(vectorQuery)".text;
                } else static if (__traits(hasMember, P, "textQuery")) {
                    return i"textQuery: $(textQuery)".text;
                } else {
                    return i"vectorQuery: $(vectorQuery)".text;
                }
            }();
            return ExecuteFuncResult(i"error: search completed but no results found for $(queryDesc)".text,
                    success: false);
        }
        return ExecuteFuncResult(toResult(docs), success: true);
    } catch (Exception e) {
        return ExecuteFuncResult(i"error: database error during search: $(e.msg)".text,
                success: false);
    }
}

struct QuerySemanticParams {
    @ParamDescription("Natural language query for semantic similarity search")
    string vectorQuery;

    @ParamDescription("Number of results to return")
    @ParamOptional long topK = 5;

    @ParamDescription("Database name to search, or '*' for all databases")
    @ParamOptional string database = "*";
}

@Function(
        "Search the RAG using semantic queries. Use list_rag_databases to discover available database names") ExecuteFuncResult querySemantic(
        Context baseCtx, QuerySemanticParams params) {
    mixin(baseContextToSpecific!RAGContext);
    return queryFunc(ctx, params);
}

struct QueryTextSearchParams {
    @ParamDescription("FTS5 full-text search query. See function description for syntax details")
    string textQuery;

    @ParamDescription("Number of results to return")
    @ParamOptional long topK = 5;

    @ParamDescription("Database name to search, or '*' for all databases")
    @ParamOptional string database = "*";
}

@Function("Search RAG using FTS5 full-text search for topK relevant results. The `textQuery` is passed directly to SQLite FTS5") ExecuteFuncResult queryTextSearch(
        Context baseCtx, QueryTextSearchParams params) {
    mixin(baseContextToSpecific!RAGContext);
    auto res = queryFunc(ctx, params);
    if (!res.success) {
        res.msg ~= fts5Help(ctx.getToolLimits.queryFtl5Mode, params.textQuery);
    }
    return res;
}

struct QueryBestMatchParams {
    @ParamDescription("FTS5 full-text search query")
    string textQuery;

    @ParamDescription("Natural language query for semantic similarity search")
    string vectorQuery;

    @ParamDescription("Number of results to return")
    @ParamOptional long topK = 5;

    @ParamDescription("Database name to search, or '*' for all databases")
    @ParamOptional string database = "*";
}

@Function("Search RAG using combined semantic and FTS5 full-text. Use `list_rag_databases` to discover available database names") ExecuteFuncResult queryBestMatch(
        Context baseCtx, QueryBestMatchParams params) {
    mixin(baseContextToSpecific!RAGContext);
    auto res = queryFunc(ctx, params);
    if (!res.success) {
        res.msg ~= fts5Help(ctx.getToolLimits.queryFtl5Mode, params.textQuery);
    }
    return res;
}

struct ListRAGDatabasesParams {
}

@Function("List all available RAG databases with their names and file paths. Use this to discover database names for filtering queries") ExecuteFuncResult listRAGDatabases(
        Context baseCtx, ListRAGDatabasesParams params) {
    mixin(baseContextToSpecific!RAGContext);
    if (ctx.getRagAccess() is null) {
        return ExecuteFuncResult("error: RAG not available", success: false);
    }

    try {
        auto infos = ctx.getRagAccess().getDatabaseInfo();
        if (infos.empty) {
            return ExecuteFuncResult("No RAG databases loaded", success: true);
        }
        import std.typecons : tuple;

        auto lines = appender!(string[])();
        bool isFirst = true;
        foreach (a; infos) {
            lines.put(i"$(a.name) -$(isFirst ? " [primary] - " : "") '$(a.description)'".text);
            isFirst = false;
        }

        return ExecuteFuncResult(i"Available RAG databases:\n$(lines[].join("\n"))".text,
                success: true);
    } catch (Exception e) {
        return ExecuteFuncResult(i"error: failed to list RAG databases: $(e.msg)".text,
                success: false);
    }
}

struct LoadFileToRAGParams {
    @ParamDescription("Path to the file to load into the RAG index")
    string path;
}

@Function("Load file content into RAG index") ExecuteFuncResult loadFileToRAG(
        Context baseCtx, LoadFileToRAGParams params) {
    import std.path : relativePath, buildNormalizedPath;
    import llm.utility : readFileUtf8;

    mixin(baseContextToSpecific!RAGContext);

    if (ctx.getRagAccess() is null) {
        return ExecuteFuncResult("error: RAG not available", success: false);
    }
    auto path_ = pathToWorkarea(ctx, params.path, PathCategory.read, checkExist: true);
    if (!path_.valid) {
        return ExecuteFuncResult(path_.errorMsg, success: false);
    }

    try {
        auto data = readFileUtf8(path_);
        auto relPath = relativePath(path_.toString, ctx.workArea.toString);
        auto normalizedPath = buildNormalizedPath(relPath);
        auto result = ctx.getRagAccess().addAndRebuild(Document(Origin(Path(normalizedPath)),
                data, Offset.init), ctx.getRagConfig());
        return ExecuteFuncResult(i"File '$(params.path)' ($(result.length) length) added as $(
                result.chunks) chunks to the RAG".text, success: true);
    } catch (Exception e) {
        return ExecuteFuncResult(i"error: failed loading file into rag: $(e.msg)".text,
                success: false);
    }
}

struct LoadContentToRAGParams {
    @ParamDescription("Topic name for the content (alphanumeric + underscore)")
    string topic;

    @ParamDescription("Content to store in the RAG index")
    string content;
}

@Function("Load content into RAG index with a topic name") ExecuteFuncResult loadContentToRAG(
        Context baseCtx, LoadContentToRAGParams params) {
    mixin(baseContextToSpecific!RAGContext);

    if (ctx.getRagAccess() is null) {
        return ExecuteFuncResult("error: RAG not available", success: false);
    }

    if (auto e = checkTopic(ctx, params.topic)) {
        return ExecuteFuncResult(e, success: false);
    }
    if (auto e = checkAgentMdProtection(params.topic)) {
        return ExecuteFuncResult(e, success: false);
    }
    if (params.content.empty) {
        return ExecuteFuncResult("error: content must not be empty", success: false);
    }
    const ulong maxContentSize = 1024 * 1024; // 1MB
    if (params.content.length > maxContentSize) {
        return ExecuteFuncResult("error: content too large. Max $(maxContentSize) bytes".text,
                success: false);
    }

    try {
        auto result = ctx.getRagAccess().addAndRebuild(Document(Origin(Topic(params.topic)),
                params.content, Offset.init), ctx.getRagConfig());
        return ExecuteFuncResult(i"Content ($(result.length) length) added to '$(params.topic)' as $(
                result.chunks) chunks to the RAG".text, success: true);
    } catch (Exception e) {
        return ExecuteFuncResult(i"error: failed loading topic into rag: $(e.msg)".text,
                success: false);
    }
}

struct RemoveTopicFromRAGParams {
    @ParamDescription(
            "Topic name to remove from the RAG index (alphanumeric + underscore, limited length)")
    string topic;
}

@Function("Remove topic from RAG index") ExecuteFuncResult removeTopicFromRAG(
        Context baseCtx, RemoveTopicFromRAGParams params) {
    mixin(baseContextToSpecific!RAGContext);

    if (ctx.getRagAccess() is null) {
        return ExecuteFuncResult("error: RAG not available", success: false);
    }

    if (auto e = checkTopic(ctx, params.topic)) {
        return ExecuteFuncResult(e, success: false);
    }
    if (auto e = checkAgentMdProtection(params.topic)) {
        return ExecuteFuncResult(e, success: false);
    }

    try {
        const chunks = ctx.getRagAccess().removeSourceAndRebuild(Origin(Topic(params.topic)));
        return ExecuteFuncResult(i"removed topic '$(params.topic)' with $(chunks) chunks from RAG".text,
                success: true);
    } catch (Exception e) {
        return ExecuteFuncResult(i"error: failed to remove topic '$(params.topic)' from RAG: $(
                e.msg)".text, success: false);
    }
}

/**
 * Private helper: prefix each line of text with its absolute line number.
 * When appendLoc is true, splits text into lines and prefixes each with
 * "LINE_NUM→ " starting from startLineNumber.
 */
private string applyAppendLoc(string text, long startLineNumber, bool appendLoc) {
    if (!appendLoc)
        return text;

    auto buf = appender!(string)();
    auto lines = text.splitLines();
    long lineNum = startLineNumber;
    foreach (i, l; lines) {
        if (i > 0)
            buf.put('\n');
        buf.put(i"$(lineNum++)→ $(l)".text);
    }
    buf.put('\n');
    return buf[];
}

struct QueryReadFileParams {
    @ParamDescription("Path of the file in the RAG index. The exact indexed path or any suffix ending at a path boundary (e.g. the bare file name) works.")
    string filePath;

    @ParamDescription("Line number to read (1-based)")
    long lineNumber;

    @ParamDescription("Database name to search, or '*' for all databases")
    @ParamOptional string database = "*";

    @ParamDescription("Prefix each line with its line number")
    @ParamOptional bool appendLoc = true;
}

@Function("Read a specific line from a file in the RAG index. Resolves bare file names. Use read_rag_source to read a whole document") ExecuteFuncResult queryReadFile(
        Context baseCtx, QueryReadFileParams params) {
    mixin(baseContextToSpecific!RAGContext);

    if (ctx.getRagAccess() is null) {
        return ExecuteFuncResult("error: RAG not available", success: false);
    }
    if (params.filePath.empty) {
        return ExecuteFuncResult("error: filePath must not be empty", success: false);
    }
    if (params.lineNumber < 1) {
        return ExecuteFuncResult(i"error: lineNumber must be >= 1, got: $(params.lineNumber)".text,
                success: false);
    }
    if (!params.database.empty && !ctx.getRagAccess().databaseExists(params.database)) {
        return ExecuteFuncResult(i"error: database '$(params.database)' not found".text,
                success: false);
    }

    try {
        auto fileAsPath = Path(params.filePath);
        auto matches = ctx.getRagAccess().queryReadFile(fileAsPath,
                params.lineNumber, params.database);

        if (matches.length == 0) {
            if (!ctx.getRagAccess().hasFile(fileAsPath, params.database)) {
                return ExecuteFuncResult(i"error: file '$(params.filePath)' not found in RAG index".text,
                        success: false);
            }
            return ExecuteFuncResult(i"error: file '$(params.filePath)' exists in RAG but no chunk contains line $(
                    params.lineNumber)".text, success: false);
        }

        string[] resultBlocks;
        foreach (i, match; matches) {
            string originStr = match.origin.match!((Topic a) => i"topic: '$(a.name)'".text,
                    (Url a) => a.value, (Path a) => a.toString);

            string text = applyAppendLoc(match.data, match.line.begin, params.appendLoc);

            resultBlocks ~= i"--- Result $(i + 1) ('$(originStr)' in database '$(match.databaseName)' line $(
                    match.line.begin)-$(match.line.end) chars $(match.offset.begin)-$(
                    match.offset.end) ---\n$(text)".text;
        }

        return ExecuteFuncResult(resultBlocks.join("\n\n"), success: true);
    } catch (Exception e) {
        return ExecuteFuncResult(i"error: database error during query: $(e.msg)".text,
                success: false);
    }
}

struct ListRAGSourcesParams {
    @ParamDescription(
            "Only list sources whose path/topic/url contains this filter (case-insensitive). Empty lists all sources")
    @ParamOptional string filter;

    @ParamDescription("Database name to list, or '*' for all databases")
    @ParamOptional string database = "*";

    @ParamDescription("Maximum number of sources to list")
    @ParamOptional long limit = 50;
}

@Function("List documents (sources) indexed in the RAG: file paths, topics and URLs with chunk counts. Use this to resolve the exact stored path of a document, then read it with read_rag_source") ExecuteFuncResult listRAGSources(
        Context baseCtx, ListRAGSourcesParams params) {
    mixin(baseContextToSpecific!RAGContext);

    if (ctx.getRagAccess() is null) {
        return ExecuteFuncResult("error: RAG not available", success: false);
    }
    if (params.limit < 1) {
        return ExecuteFuncResult(i"error: limit must be >= 1, got: $(params.limit)".text,
                success: false);
    }
    if (!params.database.empty && !ctx.getRagAccess().databaseExists(params.database)) {
        return ExecuteFuncResult(i"error: database '$(params.database)' not found".text,
                success: false);
    }

    try {
        auto all = ctx.getRagAccess().listSources(params.database);
        const filterLower = params.filter.toLower;
        auto matched = all.filter!(a => filterLower.empty
                || a.origin.toLower.canFind(filterLower)).array;

        if (matched.empty) {
            return ExecuteFuncResult(i"no sources found matching filter '$(params.filter)'".text,
                    success: true);
        }

        auto lines = appender!(string[])();
        foreach (i, s; matched) {
            if (i >= params.limit)
                break;
            lines.put(i"  [$(s.database)] $(s.origin) ($(s.chunks) chunks)".text);
        }
        const shown = matched.length > params.limit ? params.limit : matched.length;
        const header = i"Sources in RAG ($(matched.length) matched, showing $(shown)):".text;
        return ExecuteFuncResult(header ~ "\n" ~ lines[].join("\n"), success: true);
    } catch (Exception e) {
        return ExecuteFuncResult(i"error: failed to list RAG sources: $(e.msg)".text,
                success: false);
    }
}

struct ReadRAGSourceParams {
    @ParamDescription("Path of the document in the RAG index. The exact indexed path or any suffix ending at a path boundary (e.g. the bare file name) works")
    string filePath;

    @ParamDescription("Database name to read from, or '*' for all databases")
    @ParamOptional string database = "*";

    @ParamDescription("Maximum number of bytes to return per document")
    @ParamOptional long maxBytes = 65536;
}

@Function("Read a whole document from the RAG index by path (resolves bare file names). Use it to read a document that another result referenced") ExecuteFuncResult readRAGSource(
        Context baseCtx, ReadRAGSourceParams params) {
    mixin(baseContextToSpecific!RAGContext);

    if (ctx.getRagAccess() is null) {
        return ExecuteFuncResult("error: RAG not available", success: false);
    }
    if (params.filePath.empty) {
        return ExecuteFuncResult("error: filePath must not be empty", success: false);
    }
    if (params.maxBytes < 1024) {
        return ExecuteFuncResult("error: maxBytes must be >= 1024", success: false);
    }

    try {
        auto matches = ctx.getRagAccess().readSource(Path(params.filePath), params.database);
        if (matches.length == 0) {
            return ExecuteFuncResult(i"error: no document ending with '$(params.filePath)' found in the RAG index"
                    .text, success: false);
        }

        auto blocks = appender!(string[])();
        foreach (i, m; matches) {
            auto text = truncateUtf8(m.text, params.maxBytes);
            const truncated = text.length < m.text.length;
            const suffixText = truncated ? ", truncated" : "";
            auto header = i"--- Document $(i + 1) '$(RAG.originLabel(m.origin))' in database '$(
                    m.databaseName)' ($(m.chunks) chunks, $(m.text.length) bytes$(suffixText)) ---"
                .text;
            blocks.put(header ~ "\n" ~ text);
        }

        return ExecuteFuncResult(blocks[].join("\n\n"), success: true);
    } catch (Exception e) {
        return ExecuteFuncResult(i"error: failed to read document from RAG: $(e.msg)".text,
                success: false);
    }
}

private:

/// Cut `text` to at most `maxBytes` bytes without splitting a UTF-8
/// codepoint (the cut walks back off continuation bytes).
string truncateUtf8(string text, long maxBytes) {
    if (text.length <= cast(size_t) maxBytes)
        return text;
    size_t end = cast(size_t) maxBytes;
    while (end > 0 && (text[end] & 0xC0) == 0x80)
        --end;
    return text[0 .. end];
}

string fts5Help(long mode, string query) {
    import llm.rag.database : fts5Help, fts5SimpleHelp;

    auto help = mode == 0 ? fts5Help : fts5SimpleHelp;
    return i"\nFiltered textQuery: $(cleanFts5(query))\n\ntextQuery must be according to the FTS5 syntax.\n$(
            help)".text;
}

version (unittest) {
    import std.file : mkdirRecurse, write;

    import llm.config : LlmConfig, RagDatabaseConfig;
    import llm.rag.access : OwnedRagAccess, RagAccess;
    import llm.test_util : TestArea, TestEmbedder, testArea;

    enum toolFixturePath = "docs/guide.md";
    enum toolFixtureText = "alpha beta\ngamma delta";

    final class RagToolContext : RAGContext {
        private LlmConfig conf;
        private RagAccess rag;

        this(LlmConfig conf, RagAccess rag) {
            this.conf = conf;
            this.rag = rag;
        }

        override RagAccess getRagAccess() {
            return rag;
        }

        override bool isPathInsideWorkArea(AbsolutePath path) {
            import llm.utility : isPathInsideWorkarea;

            return isPathInsideWorkarea(path, conf.workArea.AbsolutePath);
        }

        override AbsolutePath workArea() {
            return conf.workArea.AbsolutePath;
        }

        override ToolLimits getToolLimits() @safe {
            return conf.toolLimits;
        }

        override RagConfig getRagConfig() {
            return conf.ragConfig;
        }
    }

    struct RagToolFixture {
        LlmConfig conf;
        Path workArea;
        OwnedRagAccess owner;
        RagAccess access;
        RagToolContext ctx;

        this(ref TestArea area) {
            workArea = area ~ "work";
            mkdirRecurse(workArea.toString);
            conf = LlmConfig();
            conf.workArea = workArea;
            conf.ragConfig.busyTimeoutMs = 2000;
            auto raw = new RAG(new TestEmbedder, RagDatabaseConfig(area ~ "corpus.sqlite3",
                    "persistent corpus"), null, conf.ragConfig);
            owner = new OwnedRagAccess(raw);
            access = owner;
            ctx = new RagToolContext(conf, access);
            auto added = access.addAndRebuild(Document(Origin(Path(toolFixturePath)),
                    toolFixtureText, Offset.init), conf.ragConfig);
            assert(added.chunks == 1, "the persistent golden fixture must contain one chunk");
        }

        void writeWorkFile(string name, string content) {
            write((workArea ~ name).toString, content);
        }

        void close() {
            if (owner !is null) {
                owner.close();
                owner = null;
            }
        }
    }

    alias GoldenOperation = ExecuteFuncResult delegate();

    struct GoldenCase {
        string name;
        GoldenOperation operation;
        bool success;
        string message;
    }

    void runGoldenCases(GoldenCase[] cases) {
        foreach (ref test; cases) {
            auto actual = test.operation();
            assert(actual.success == test.success,
                    test.name ~ ": unexpected success flag: " ~ actual.msg);
            assert(actual.msg == test.message,
                    test.name ~ ":\nexpected:\n" ~ test.message ~ "\nactual:\n" ~ actual.msg);
        }
    }
}

@("persistent main RAG tools retain golden query, listing and source-read results")
unittest {
    auto area = testArea("rag_tool_persistent_queries");
    scope (exit)
        area.cleanup();
    auto fx = RagToolFixture(area);
    scope (exit)
        fx.close();

    enum documentResult = "--- Result 1 ('docs/guide.md' in database 'corpus' line 1-2 chars 0-22 ---\n"
        ~ "alpha beta\ngamma delta";
    GoldenCase[] cases = [
        GoldenCase("semantic query", () => querySemantic(fx.ctx, QuerySemanticParams("alpha",
                5, "*")), true, documentResult),
        GoldenCase("text query", () => queryTextSearch(fx.ctx, QueryTextSearchParams("gamma",
                5, "*")), true, documentResult),
        GoldenCase("best-match query", () => queryBestMatch(fx.ctx,
                QueryBestMatchParams("alpha", "alpha", 5, "*")), true, documentResult),
        GoldenCase("line read", () => queryReadFile(fx.ctx, QueryReadFileParams(toolFixturePath,
                2, "*", false)), true, documentResult),
        GoldenCase("database listing", () => listRAGDatabases(fx.ctx, ListRAGDatabasesParams()), true,
                "Available RAG databases:\ncorpus - [primary] -  'persistent corpus'"),
        GoldenCase("source listing", () => listRAGSources(fx.ctx, ListRAGSourcesParams()), true,
                "Sources in RAG (1 matched, showing 1):\n  [corpus] docs/guide.md (1 chunks)"),
        GoldenCase("whole source read", () => readRAGSource(fx.ctx,
                ReadRAGSourceParams("guide.md", "*", 65536)), true,
                "--- Document 1 'docs/guide.md' in database 'corpus' (1 chunks, 22 bytes) ---\n"
                ~ toolFixtureText)
    ];
    runGoldenCases(cases);
}

@("main RAG tools retain exact validation and missing-resource errors")
unittest {
    auto area = testArea("rag_tool_validation_errors");
    scope (exit)
        area.cleanup();
    auto fx = RagToolFixture(area);
    scope (exit)
        fx.close();

    enum protectedError = "error: topic 'agent_md_secret' is protected. AGENTS.md topics (agent_md_*) are managed exclusively by the system and cannot be modified via tool calls.";
    auto helpMode = fx.conf.toolLimits.queryFtl5Mode;
    auto aboveMax = fx.conf.toolLimits.maxTopK + 1;
    GoldenCase[] cases = [
        GoldenCase("zero topK", () => querySemantic(fx.ctx,
                QuerySemanticParams("alpha", 0, "*")), false, i"error: params.topK parameter must be in range [1, $(
                fx.conf.toolLimits.maxTopK)]".text),
        GoldenCase("topK above maximum", () => querySemantic(fx.ctx,
                QuerySemanticParams("alpha", aboveMax, "*")), false,
                i"error: params.topK parameter must be in range [1, $(fx.conf.toolLimits.maxTopK)]"
                    .text),
        GoldenCase("empty semantic query", () => querySemantic(fx.ctx, QuerySemanticParams(" ", 5, "*")), false,
                "error: vectorQuery must not be empty"),
        GoldenCase("empty text query", () => queryTextSearch(fx.ctx, QueryTextSearchParams("", 5,
                "*")), false, "error: textQuery must not be empty" ~ fts5Help(helpMode, "")),
        GoldenCase("empty best-match vector", () => queryBestMatch(fx.ctx, QueryBestMatchParams("alpha",
                " ", 5, "*")), false,
                "error: vectorQuery must not be empty" ~ fts5Help(helpMode, "alpha")),
        GoldenCase("empty read path", () => queryReadFile(fx.ctx, QueryReadFileParams("", 1,
                "*", false)), false, "error: filePath must not be empty"),
        GoldenCase("invalid read line", () => queryReadFile(fx.ctx, QueryReadFileParams(toolFixturePath, 0, "*",
                false)), false, "error: lineNumber must be >= 1, got: 0"),
        GoldenCase("missing read database", () => queryReadFile(fx.ctx, QueryReadFileParams(toolFixturePath, 1,
                "missing", false)), false, "error: database 'missing' not found"),
        GoldenCase("missing read file", () => queryReadFile(fx.ctx, QueryReadFileParams("missing.md", 1, "*", false)),
                false, "error: file 'missing.md' not found in RAG index"),
        GoldenCase("line outside file", () => queryReadFile(fx.ctx,
                QueryReadFileParams(toolFixturePath, 99, "*", false)),
                false, "error: file 'docs/guide.md' exists in RAG but no chunk contains line 99"),
        GoldenCase("invalid source limit", () => listRAGSources(fx.ctx, ListRAGSourcesParams("", "*", 0)), false,
                "error: limit must be >= 1, got: 0"),
        GoldenCase("missing listing database", () => listRAGSources(fx.ctx,
                ListRAGSourcesParams("", "missing", 50)), false,
                "error: database 'missing' not found"),
        GoldenCase("invalid source byte cap", () => readRAGSource(fx.ctx,
                ReadRAGSourceParams(toolFixturePath, "*", 1023)),
                false, "error: maxBytes must be >= 1024"),
        GoldenCase("missing whole source", () => readRAGSource(fx.ctx,
                ReadRAGSourceParams("missing.md", "*", 65536)), false,
                "error: no document ending with 'missing.md' found in the RAG index"),
        GoldenCase("empty load topic", () => loadContentToRAG(fx.ctx, LoadContentToRAGParams("", "content")), false,
                "error: topic must not be empty"),
        GoldenCase("empty load content", () => loadContentToRAG(fx.ctx,
                LoadContentToRAGParams("valid_topic", "")), false,
                "error: content must not be empty"),
        GoldenCase("protected load topic", () => loadContentToRAG(fx.ctx, LoadContentToRAGParams("agent_md_secret",
                "content")), false, protectedError),
        GoldenCase("protected removal topic", () => removeTopicFromRAG(fx.ctx,
                RemoveTopicFromRAGParams("agent_md_secret")), false, protectedError)
    ];
    runGoldenCases(cases);
}

@("file and content tools retain exact success text and synchronous FTS removal visibility")
unittest {
    auto area = testArea("rag_tool_load_remove_golden");
    scope (exit)
        area.cleanup();
    auto fx = RagToolFixture(area);
    scope (exit)
        fx.close();

    fx.writeWorkFile("incoming.md", "incoming unique text");
    GoldenCase[] writes = [
        GoldenCase("file load", () => loadFileToRAG(fx.ctx, LoadFileToRAGParams("incoming.md")), true,
                "File 'incoming.md' (20 length) added as 1 chunks to the RAG"),
        GoldenCase("file FTS visibility", () => queryTextSearch(fx.ctx,
                QueryTextSearchParams("incoming", 5, "*")), true,
                "--- Result 1 ('incoming.md' in database 'corpus' line 1-1 chars 0-20 ---\n" ~ "incoming unique text"),
        GoldenCase("content load", () => loadContentToRAG(fx.ctx,
                LoadContentToRAGParams("notes", "extra topic text")), true,
                "Content (16 length) added to 'notes' as 1 chunks to the RAG"),
        GoldenCase("content FTS visibility", () => queryTextSearch(fx.ctx,
                QueryTextSearchParams("extra", 5, "*")), true,
                "--- Result 1 ('topic: notes' in database 'corpus' line 1-1 chars 0-16 ---\n" ~ "extra topic text"),
        GoldenCase("topic removal", () => removeTopicFromRAG(fx.ctx, RemoveTopicFromRAGParams("notes")), true,
                "removed topic 'notes' with 1 chunks from RAG"),
        GoldenCase("removed content is absent from FTS",
                () => queryTextSearch(fx.ctx, QueryTextSearchParams("extra", 5,
                    "*")), false, "error: search completed but no results found for textQuery: extra" ~ fts5Help(
                    fx.conf.toolLimits.queryFtl5Mode, "extra"))
    ];
    runGoldenCases(writes);
}
