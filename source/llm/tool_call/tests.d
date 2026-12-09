/// Unit tests for the tool framework: `toParams` schemas, `initParams` decoding, the `getJsonValue` coercions, the async `MsgbusPort` seam and the registry's model-facing rendering.
/// Lives here, not in package.d, because LDC does not register module-scope unittests of a package index module in `__traits(getUnitTests, module)`, which is what the `dub test` discovery iterates.
module llm.tool_call.tests;

import std.algorithm : canFind, endsWith, startsWith;
import std.array : empty;
import std.conv : to;
import std.json : JSONException, JSONValue, parseJSON;

import llm.tool_call : Context, ExecuteFuncResult, Function, ParamDescription,
    ParamName, ParamOptional, RegFunction, RegParam,
    ToolOutcome, baseContextToSpecific, descAllFunctions, getFunctions,
    getJsonValue, initParams, toParams;
import llm.tool_call.async_port : MsgbusPort;

// The production parameter shape, not a replica: a drift between this test and llm/msgbus/tools.d must fail here rather than pass twice.
import llm.msgbus.tools : MsgbusSendParams;

/// Sample params struct used by the initParams unit tests (was private in llm/tool_call/package.d; moved here since only these tests use it).
struct TestCmdParams {
    string[] command;
    @ParamOptional string cwd;
}

@(
        "double-encoded array: a string holding JSON array integers yields a fix hint naming the parameter")
unittest {
    auto json = parseJSON(`{"command": "[1, 2]"}`);
    auto params = initParams!TestCmdParams(json, toParams!TestCmdParams);
    assert(params.errorMsg.length > 0);
    assert(params.errorMsg.canFind("array of strings"), params.errorMsg);
    assert(params.errorMsg.canFind("command"), params.errorMsg);
}

@("double-encoded array: a string holding JSON array text decodes to a D string array")
unittest {
    auto json = parseJSON(`{"command": "[\"cd\", \"llmfun\"]"}`);
    auto params = initParams!TestCmdParams(json, toParams!TestCmdParams);
    assert(params.errorMsg.empty);
    assert(params.value.command[0] == "cd");
    assert(params.value.command[1] == "llmfun");
}

@("a real JSON array converts without error")
unittest {
    auto okJson = parseJSON(`{"command": ["cd", "llmfun"]}`);
    auto okParams = initParams!TestCmdParams(okJson, toParams!TestCmdParams);
    assert(okParams.errorMsg.length == 0, okParams.errorMsg);
    assert(okParams.value.command == ["cd", "llmfun"]);
}

@("a plain string for an array parameter gets the generic received/expected message")
unittest {
    auto strJson = parseJSON(`{"command": "cd llmfun"}`);
    auto strParams = initParams!TestCmdParams(strJson, toParams!TestCmdParams);
    assert(strParams.errorMsg.canFind("received string"), strParams.errorMsg);
    assert(strParams.errorMsg.canFind("string[]"), strParams.errorMsg);
}

struct TagsFixtureParams {
}

@Function("tags fixture tool") private void tagsUdaFixture(Context ctx, TagsFixtureParams params) {
}

/// (Context, JSONValue)-shaped callback matching the RegFunction.callback type.
private ExecuteFuncResult tagsFixtureRawCallback(Context ctx, JSONValue args) {
    return ExecuteFuncResult("ok", true);
}

@("registration with a bare Function UDA leaves runtime tags empty")
unittest {
    import std.algorithm : filter;
    import std.array : array;
    import std.conv : text;
    import std.traits : getUDAs;

    import llm.tool_call : RegFunction, addFunction, getFunctions, toParams;
    import llm.utility : toSnakeCase;

    enum uda = getUDAs!(tagsUdaFixture, Function)[0];
    addFunction(RegFunction(name: "tags_uda_fixture_tool", nameSnakeCase: toSnakeCase("tags_uda_fixture_tool"), desc: uda.desc,
            params: toParams!TagsFixtureParams, callback: &tagsFixtureRawCallback));
    auto hits = getFunctions.filter!(f => f.name == "tags_uda_fixture_tool").array;
    assert(hits.length == 1);
    assert(hits[0].tags.empty, text(hits[0].tags));
}

@("duplicate-name registration warns and is ignored: the first registration wins")
unittest {
    import std.algorithm : filter;
    import std.array : array;
    import std.conv : text;
    import std.traits : getUDAs;

    import llm.tool_call : RegFunction, addFunction, getFunctions, toParams;
    import llm.utility : toSnakeCase;

    enum uda = getUDAs!(tagsUdaFixture, Function)[0];
    addFunction(RegFunction(name: "tags_dup_probe", nameSnakeCase: toSnakeCase("tags_dup_probe"), desc: uda.desc,
            params: toParams!TagsFixtureParams, callback: &tagsFixtureRawCallback, tags: [
                "first"
    ]));
    addFunction(RegFunction(name: "tags_dup_probe", nameSnakeCase: toSnakeCase("tags_dup_probe"), desc: "other", params: toParams!TagsFixtureParams,
            callback: &tagsFixtureRawCallback, tags: ["second"]));
    auto hits = getFunctions.filter!(f => f.name == "tags_dup_probe").array;
    assert(hits.length == 1, "duplicate addFunction must be ignored");
    assert(hits[0].tags == ["first"], text(hits[0].tags));
}

@(
        "snake-collision registration warns and is ignored: same snake name, different D names, first wins")
unittest {
    import std.algorithm : filter;
    import std.array : array;

    import llm.tool_call : RegFunction, addFunction, getFunctions, toParams;

    addFunction(RegFunction(name: "task2_queryBestMatch", desc: "task2 snake probe", nameSnakeCase: "task2_query_best_match",
            params: toParams!TagsFixtureParams, callback: &tagsFixtureRawCallback));
    addFunction(RegFunction(name: "task2_query_Best_Match", desc: "task2 snake probe 2", nameSnakeCase: "task2_query_best_match",
            params: toParams!TagsFixtureParams, callback: &tagsFixtureRawCallback));
    auto hits = getFunctions.filter!(f => f.nameSnakeCase == "task2_query_best_match").array;
    assert(hits.length == 1, "snake-collision addFunction must be ignored");
    assert(hits[0].name == "task2_queryBestMatch");
}

@("toSnakeCase contract vectors")
unittest {
    import std.algorithm : filter;
    import std.array : array;

    import llm.tool_call : getFunctions;
    import llm.utility : toSnakeCase;

    // The 19 required vectors, verbatim from the task spec: 16 conversions
    // + the identity set {already_snake, my-tool, ""}.
    string[][] vectors = [
        ["taskDone", "task_done"], ["queryBestMatch", "query_best_match"],
        ["listRAGDatabases", "list_rag_databases"],
        ["removeTopicFromRAG", "remove_topic_from_rag"],
        ["pipelineOutput", "pipeline_output"], [
            "listToolTags", "list_tool_tags"
        ], ["loadImageApi", "load_image_api"], ["md5HashFile", "md5_hash_file"],
        ["base64Encode", "base64_encode"], ["md5Hash", "md5_hash"],
        ["already_snake", "already_snake"], ["my-tool", "my-tool"],
        ["mixed_Bar", "mixed_bar"], ["Foo", "foo"], ["ABC", "abc"], [
            "aBc", "a_bc"
        ], ["foo2Bar", "foo2_bar"], ["HTTP2", "http2"], ["", ""],
    ];
    foreach (v; vectors)
        assert(toSnakeCase(v[0]) == v[1], v[0] ~ " -> " ~ toSnakeCase(v[0]) ~ " (want " ~ v[1] ~ ")");

    // Idempotency over the whole table: the output charset has no uppercase,
    // so a second application hits the identity rule.
    foreach (v; vectors) {
        const once = toSnakeCase(v[0]);
        assert(toSnakeCase(once) == once, once ~ " is not idempotent");
    }

    // Registry spot-check: the mixin-registered tools in the test binary
    // carry the converted nameSnakeCase (conversion live, not stub identity).
    auto tdone = getFunctions.filter!(f => f.name == "taskDone").array;
    assert(tdone.length == 1, "taskDone missing from the test-binary registry");
    assert(tdone[0].nameSnakeCase == "task_done", tdone[0].nameSnakeCase);
    auto pout = getFunctions.filter!(f => f.name == "pipelineOutput").array;
    assert(pout.length == 1, "pipelineOutput missing from the test-binary registry");
    assert(pout[0].nameSnakeCase == "pipeline_output", pout[0].nameSnakeCase);
}

// Registry mutation (copy-on-write add/remove/replace) fixtures

private ExecuteFuncResult registryFixtureCallback(Context ctx, JSONValue args) {
    return ExecuteFuncResult("ok", true);
}

private RegFunction registryFixture(string name, string nameSnakeCase, string desc) {
    return RegFunction(name: name, nameSnakeCase: nameSnakeCase, desc: desc,
            callback: &registryFixtureCallback);
}

@("addFunction reports true when appended and false for a duplicate name or snake name")
unittest {
    import std.algorithm : filter;
    import std.array : array;

    import llm.tool_call : addFunction, getFunctions, removeFunction;

    assert(addFunction(registryFixture("mcpc_t2_add_probe",
            "mcpc_t2_add_probe_snake", "first")), "appending a new entry must report true");
    scope (exit)
        removeFunction("mcpc_t2_add_probe");

    assert(!addFunction(registryFixture("mcpc_t2_add_probe",
            "mcpc_t2_add_other_snake", "dup name")), "a duplicate name must report false");
    assert(!addFunction(registryFixture("mcpc_t2_add_other", "mcpc_t2_add_probe_snake",
            "dup snake")), "a duplicate snake name must report false");

    auto hits = getFunctions.filter!(f => f.name == "mcpc_t2_add_probe"
            || f.nameSnakeCase == "mcpc_t2_add_probe_snake").array;
    assert(hits.length == 1, "duplicates must not be appended");
    assert(hits[0].desc == "first");
}

@("removeFunction removes by name and by snake name, prefers the name match, and reports absence")
unittest {
    import std.algorithm : filter;
    import std.array : array;

    import llm.tool_call : addFunction, getFunctions, removeFunction;

    // The first entry's snake name equals the second entry's name: removing by
    // that string must pick the entry whose name matches.
    assert(addFunction(registryFixture("mcpc_t2_rm_first", "mcpc_t2_rm_target", "snake owner")));
    assert(addFunction(registryFixture("mcpc_t2_rm_target",
            "mcpc_t2_rm_target_snake", "name owner")));
    scope (exit) {
        removeFunction("mcpc_t2_rm_first");
        removeFunction("mcpc_t2_rm_target");
        removeFunction("mcpc_t2_rm_target_snake");
    }

    assert(removeFunction("mcpc_t2_rm_target"), "removing by name must report true");
    auto remaining = getFunctions.filter!(f => f.name == "mcpc_t2_rm_first"
            || f.name == "mcpc_t2_rm_target").array;
    assert(remaining.length == 1, "exactly one of the two entries must remain");
    assert(remaining[0].name == "mcpc_t2_rm_first", "the name match must win over the snake match");
    assert(!removeFunction("mcpc_t2_rm_absent"), "removing an absent entry must report false");

    // With the name match gone, the same string matches the remaining entry's
    // snake name.
    assert(removeFunction("mcpc_t2_rm_target"),
            "the snake match is used when no entry matches by name");
    auto removedFirst = getFunctions.filter!(f => f.name == "mcpc_t2_rm_first").array;
    assert(removedFirst.length == 0, "the snake-matched entry must be removed");

    assert(addFunction(registryFixture("mcpc_t2_rm_byname", "mcpc_t2_rm_bysnake", "by snake")));
    scope (exit)
        removeFunction("mcpc_t2_rm_byname");
    assert(removeFunction("mcpc_t2_rm_bysnake"), "removing by snake name must report true");
    auto gone = getFunctions.filter!(f => f.name == "mcpc_t2_rm_byname").array;
    assert(gone.length == 0, "the snake-matched entry must be removed");
    assert(!removeFunction("mcpc_t2_rm_bysnake"), "a repeated remove must report false");
}

@(
        "replaceFunction replaces in place keeping the position, appends when absent, and prefers the name match")
unittest {
    import std.algorithm : filter;
    import std.array : array;

    import llm.tool_call : ReplaceOutcome, addFunction, getFunctions,
        removeFunction, replaceFunction;

    assert(addFunction(registryFixture("mcpc_t2_rp_a", "mcpc_t2_rp_a_snake", "a")));
    assert(addFunction(registryFixture("mcpc_t2_rp_b", "mcpc_t2_rp_b_snake", "b")));
    assert(addFunction(registryFixture("mcpc_t2_rp_c", "mcpc_t2_rp_c_snake", "c")));
    scope (exit) {
        foreach (n; [
            "mcpc_t2_rp_a", "mcpc_t2_rp_a_snake", "mcpc_t2_rp_b",
            "mcpc_t2_rp_b_snake", "mcpc_t2_rp_c", "mcpc_t2_rp_c_snake",
            "mcpc_t2_rp_new", "mcpc_t2_rp_new_snake", "mcpc_t2_rp_other"
        ])
            removeFunction(n);
    }

    auto mine = getFunctions.filter!(f => f.name == "mcpc_t2_rp_a"
            || f.name == "mcpc_t2_rp_b" || f.name == "mcpc_t2_rp_c").array;
    assert(mine.length == 3);
    assert(mine[0].name == "mcpc_t2_rp_a" && mine[1].name == "mcpc_t2_rp_b"
            && mine[2].name == "mcpc_t2_rp_c", "fixture entries must be in insertion order");

    assert(replaceFunction(registryFixture("mcpc_t2_rp_b", "mcpc_t2_rp_b_snake",
            "b2")) == ReplaceOutcome.replaced, "an existing name must report replaced");
    auto after = getFunctions.filter!(f => f.name == "mcpc_t2_rp_a"
            || f.name == "mcpc_t2_rp_b" || f.name == "mcpc_t2_rp_c").array;
    assert(after.length == 3);
    assert(after[0].name == "mcpc_t2_rp_a" && after[1].name == "mcpc_t2_rp_b"
            && after[2].name == "mcpc_t2_rp_c", "the replaced entry must keep its position");
    assert(after[1].desc == "b2");
    assert(after[0].desc == "a" && after[2].desc == "c");

    assert(replaceFunction(registryFixture("mcpc_t2_rp_new", "mcpc_t2_rp_new_snake",
            "new")) == ReplaceOutcome.appended, "an absent entry must be appended");
    auto appended = getFunctions.filter!(f => f.name == "mcpc_t2_rp_new").array;
    assert(appended.length == 1 && appended[0].desc == "new");

    // A snake name match replaces that entry.
    assert(replaceFunction(registryFixture("mcpc_t2_rp_other", "mcpc_t2_rp_a_snake",
            "a2")) == ReplaceOutcome.replaced, "a snake name match must report replaced");
    auto renamed = getFunctions.filter!(f => f.name == "mcpc_t2_rp_other").array;
    assert(renamed.length == 1 && renamed[0].desc == "a2");
    assert(getFunctions.filter!(f => f.name == "mcpc_t2_rp_a").array.length == 0,
            "the snake-matched entry must have been replaced");

    // The name beats the snake name when each matches a different entry.
    assert(addFunction(registryFixture("mcpc_t2_rp_pre_first",
            "mcpc_t2_rp_pre_target", "snake owner")));
    assert(addFunction(registryFixture("mcpc_t2_rp_pre_target",
            "mcpc_t2_rp_pre_second", "name owner")));
    scope (exit) {
        removeFunction("mcpc_t2_rp_pre_first");
        removeFunction("mcpc_t2_rp_pre_target");
        removeFunction("mcpc_t2_rp_pre_second");
    }
    assert(replaceFunction(registryFixture("mcpc_t2_rp_pre_target",
            "mcpc_t2_rp_pre_target", "name owner 2")) == ReplaceOutcome.replaced);
    auto preFirst = getFunctions.filter!(f => f.name == "mcpc_t2_rp_pre_first").array;
    assert(preFirst.length == 1 && preFirst[0].desc == "snake owner",
            "the snake-name entry must stay untouched when the name matches another entry");
    auto preTarget = getFunctions.filter!(f => f.name == "mcpc_t2_rp_pre_target").array;
    assert(preTarget.length == 1 && preTarget[0].desc == "name owner 2");
}

@("a registry snapshot taken before a remove or replace keeps the old entry and its content")
unittest {
    import std.algorithm : filter;
    import std.array : array;

    import llm.tool_call : ReplaceOutcome, addFunction, getFunctions,
        removeFunction, replaceFunction;

    assert(addFunction(registryFixture("mcpc_t2_snap_a", "mcpc_t2_snap_a_snake", "old a")));
    assert(addFunction(registryFixture("mcpc_t2_snap_b", "mcpc_t2_snap_b_snake", "old b")));
    scope (exit) {
        removeFunction("mcpc_t2_snap_a");
        removeFunction("mcpc_t2_snap_a_snake");
        removeFunction("mcpc_t2_snap_b");
        removeFunction("mcpc_t2_snap_b_snake");
    }

    auto before = getFunctions;
    assert(before.filter!(f => f.name == "mcpc_t2_snap_a").array.length == 1);
    assert(replaceFunction(registryFixture("mcpc_t2_snap_b",
            "mcpc_t2_snap_b_snake", "new b")) == ReplaceOutcome.replaced);
    assert(removeFunction("mcpc_t2_snap_a"));

    auto after = getFunctions;
    assert(after.ptr !is before.ptr, "a mutation must publish a new array");

    auto oldA = before.filter!(f => f.name == "mcpc_t2_snap_a").array;
    assert(oldA.length == 1, "the old snapshot must still show the removed entry");
    auto oldB = before.filter!(f => f.name == "mcpc_t2_snap_b").array;
    assert(oldB.length == 1 && oldB[0].desc == "old b",
            "the old snapshot must keep the pre-replace content");

    auto newB = after.filter!(f => f.name == "mcpc_t2_snap_b").array;
    assert(newB.length == 1 && newB[0].desc == "new b");
    assert(after.filter!(f => f.name == "mcpc_t2_snap_a").array.length == 0);
}

// Shared emitter, raw schema and namedCallback fixtures

@("a raw JSON schema is emitted verbatim and equals the descAllFunctions entry")
unittest {
    import llm.tool_call : RegFunction, descAllFunctions, toolDescription;

    auto schema = parseJSON(`{
        "$defs": {"Item": {"type": "object", "properties": {"id": {"type": "integer"}}}},
        "type": "object",
        "properties": {
            "name": {"type": "string"},
            "nested": {"type": "object", "properties": {"x": {"type": "number"}}}
        },
        "required": ["name"],
        "additionalProperties": false
    }`);
    auto fn = RegFunction(name: "mcpc_t3_schema_raw", nameSnakeCase: "mcpc_t3_schema_raw",
            desc: "raw schema fixture", parametersJson: schema);

    auto card = toolDescription(fn);
    assert(card["type"].str == "function");
    assert(card["function"]["name"].str == "mcpc_t3_schema_raw");
    assert(card["function"]["description"].str == "raw schema fixture");
    assert(card["function"]["parameters"] == schema, "the raw schema must be emitted verbatim");
    assert(
            card["function"]["parameters"]["properties"]["nested"]["properties"]["x"]["type"].str
            == "number");
    assert(card["function"]["parameters"]["required"].array[0].str == "name");
    assert(card["function"]["parameters"]["additionalProperties"].boolean == false);
    assert(
            card["function"]["parameters"]["$defs"]["Item"]["properties"]["id"]["type"].str
            == "integer");

    auto all = descAllFunctions([fn]);
    assert(all.array.length == 1);
    assert(all.array[0] == card, "descAllFunctions must emit the shared description");
}

@("the flat parameter path is unchanged when parametersJson is unset")
unittest {
    import std.json : JSONType;

    import llm.tool_call : RegFunction, RegParam, descAllFunctions, toolDescription;

    auto fn = RegFunction(name: "mcpc_t3_flat", nameSnakeCase: "mcpc_t3_flat", desc: "flat fixture",
            params: [
                RegParam("path", "string", "File to read", true, ""),
                RegParam("tags", "array", "", false, "string"),
                RegParam("count", "number", "", false, "")
    ]);

    auto card = toolDescription(fn);
    auto params = card["function"]["parameters"];
    assert(params.type == JSONType.object);
    assert(params["type"].str == "object");
    assert(params["properties"]["path"]["type"].str == "string");
    assert(params["properties"]["path"]["description"].str == "File to read");
    assert("description" !in params["properties"]["tags"], "empty descriptions are omitted");
    assert(params["properties"]["tags"]["items"]["type"].str == "string");
    assert("items" !in params["properties"]["path"], "non-array params carry no items");
    assert(params["required"].array.length == 1);
    assert(params["required"].array[0].str == "path");
    assert("$defs" !in params);
    assert("additionalProperties" !in params);

    auto all = descAllFunctions([fn]);
    assert(all.array.length == 1 && all.array[0] == card);
}

@("broker selectTools emits the same tool descriptions as the shared emitter")
unittest {
    import llm.tool_call : RegFunction, RegParam, toolDescription;
    import llm.tool_call.broker : selectTools;

    auto flat = RegFunction(name: "mcpc_t3_emit_flat", nameSnakeCase: "mcpc_t3_emit_flat", desc: "flat emitter fixture", params: [
        RegParam("path", "string", "File to read", true, "")
    ]);
    auto raw = RegFunction(name: "mcpc_t3_emit_raw", nameSnakeCase: "mcpc_t3_emit_raw", desc: "raw emitter fixture", parametersJson: parseJSON(
            `{"type": "object", "properties": {"x": {"type": "number"}}}`));

    auto pool = [flat, raw];
    auto selected = selectTools(pool, [], [], [
        "mcpc_t3_emit_flat", "mcpc_t3_emit_raw"
    ]);
    assert(selected.length == 2);
    assert(selected == [toolDescription(flat), toolDescription(raw)]);

    // The activated path (no alwaysOn) emits through the same function.
    auto activated = selectTools(pool, ["mcpc_t3_emit_raw"], [], []);
    assert(activated.length == 1);
    assert(activated[0] == toolDescription(raw));
}

private __gshared {
    string registryNamedProbeName;
    JSONValue registryNamedProbeArgs;
    int registryNamedProbeCalls;
    int registryPreferredPlainCalls;
    int registryFallbackProbeCalls;
}

private ExecuteFuncResult registryNamedProbeCallback(Context ctx, string name, JSONValue args) {
    registryNamedProbeName = name;
    registryNamedProbeArgs = args;
    registryNamedProbeCalls++;
    return ExecuteFuncResult("named:" ~ name, true);
}

private ExecuteFuncResult registryPreferredPlainCallback(Context ctx, JSONValue args) {
    registryPreferredPlainCalls++;
    return ExecuteFuncResult("plain", true);
}

private ExecuteFuncResult registryFallbackCallback(Context ctx, JSONValue args) {
    registryFallbackProbeCalls++;
    return ExecuteFuncResult("fallback", true);
}

private ExecuteFuncResult registryThrowingNamedCallback(Context ctx, string name, JSONValue args) {
    throw new Exception("named callback boom");
}

@("executeFunc prefers namedCallback and passes the matched snake name and raw args")
unittest {
    import my.filter : ReFilter;

    import llm.tool_call : RegFunction, addFunction, executeFunc, removeFunction;

    assert(addFunction(RegFunction(name: "mcpcT3NamedCamel", nameSnakeCase: "mcpc_t3_named_camel", desc: "named callback fixture",
            callback: &registryPreferredPlainCallback, namedCallback: &registryNamedProbeCallback)));
    scope (exit)
        removeFunction("mcpcT3NamedCamel");

    auto args = parseJSON(`{"value": [1, 2], "flag": true}`);
    auto res = executeFunc(null, "mcpc_t3_named_camel", args, ReFilter([], []));
    assert(res.success, res.msg);
    assert(res.msg == "named:mcpc_t3_named_camel");
    assert(registryNamedProbeName == "mcpc_t3_named_camel",
            "the callback must receive the matched snake name");
    assert(registryNamedProbeArgs == args, "the callback must receive the raw JSON args");
    assert(registryNamedProbeCalls == 1);
    assert(registryPreferredPlainCalls == 0, "namedCallback must be preferred over callback");
}

@("executeFunc calls callback when namedCallback is null")
unittest {
    import my.filter : ReFilter;

    import llm.tool_call : RegFunction, addFunction, executeFunc, removeFunction;

    assert(addFunction(RegFunction(name: "mcpc_t3_plain_fallback", nameSnakeCase: "mcpc_t3_plain_fallback",
            desc: "fallback fixture", callback: &registryFallbackCallback)));
    scope (exit)
        removeFunction("mcpc_t3_plain_fallback");

    auto res = executeFunc(null, "mcpc_t3_plain_fallback",
            parseJSON(`{"a": 1}`), ReFilter([], []));
    assert(res.success);
    assert(res.msg == "fallback");
    assert(registryFallbackProbeCalls == 1);
}

@("executeFunc turns an exception from namedCallback into a failed result")
unittest {
    import my.filter : ReFilter;

    import llm.tool_call : RegFunction, addFunction, executeFunc, removeFunction;

    assert(addFunction(RegFunction(name: "mcpc_t3_named_throw", nameSnakeCase: "mcpc_t3_named_throw", desc: "throwing named callback fixture",
            namedCallback: &registryThrowingNamedCallback)));
    scope (exit)
        removeFunction("mcpc_t3_named_throw");

    auto res = executeFunc(null, "mcpc_t3_named_throw", parseJSON(`{}`), ReFilter([
    ], []));
    assert(!res.success);
    assert(res.msg.canFind("error: executing tool 'mcpc_t3_named_throw': named callback boom"),
            res.msg);
}

/// The object-refusal shape: a single required `JSONValue`, so the object check is the first thing `initParams` reports (no missing-required pass in front of it).
/// Shared by both object-refusal tests so the shape cannot drift between them.
struct DataOnlyParams {
    JSONValue data;
}

/// One field of every parameter shape that existed before the object and coercion branches, so the golden test can pin that nothing moved.
struct GoldenParams {
    @ParamDescription("a string")
    string text;
    long count;
    double ratio;
    bool verbose_;
    string[] items;
    @ParamOptional string cwd;
}

@("a JSONValue parameter renders as a required object schema entry") unittest {
    const params = toParams!MsgbusSendParams;
    assert(params.length == 2, "both fields must register");
    assert(params[0] == RegParam("agentId", "string",
            "Participant id to notify, e.g. \"w-3\".", true, ""));
    assert(params[1] == RegParam("data", "object",
            "JSON object payload. The bus never interprets it.", true, ""), params[1].type);
}

@("toParams renders the pre-existing parameter shapes unchanged") unittest {
    // Written out literally: a change to any existing branch of `toParam` fails here instead of silently reshaping every registered tool.
    const expected = [
        RegParam("text", "string", "a string", true, ""),
        RegParam("count", "number", "", true, ""),
        RegParam("ratio", "number", "", true, ""),
        RegParam("verbose_", "boolean", "", true, ""),
        RegParam("items", "array", "", true, "string"),
        RegParam("cwd", "string", "", false, ""),
    ];
    assert(toParams!GoldenParams == expected, toParams!GoldenParams.to!string);
}

/// A parameter whose model-facing name is a D keyword: the field carries the trailing underscore and @ParamName carries the name the model reads.
struct KeywordNameParams {
    @ParamName("shared")
    @ParamOptional bool shared_;
}

@("a @ParamName field renders and decodes under its model-facing name") unittest {
    auto schema = toParams!KeywordNameParams;
    assert(schema.length == 1, "both the field and its UDA must stay one parameter");
    assert(schema[0] == RegParam("shared", "boolean", "", false, ""), schema[0].name);

    auto decoded = initParams!KeywordNameParams(parseJSON(`{"shared":true}`), schema);
    assert(decoded.errorMsg.empty, decoded.errorMsg);
    assert(decoded.value.shared_, "the JSON name fills the field");

    auto unknown = initParams!KeywordNameParams(parseJSON(`{"shared_":true}`), schema);
    assert(unknown.errorMsg == "error: no such parameter 'shared_'", unknown.errorMsg);
}

@("initParams hands a JSON object parameter through deep-equal") unittest {
    auto json = parseJSON(`{"agentId":"w-3","data":{"a":[1,2],"note":"x"}}`);
    auto params = initParams!MsgbusSendParams(json, toParams!MsgbusSendParams);
    assert(params.errorMsg.empty, params.errorMsg);
    assert(params.value.agentId == "w-3", params.value.agentId);
    assert(params.value.data == json["data"], "data must arrive deep-equal");
    assert(params.value.data["a"][1] == JSONValue(2), "nested values must survive");
}

@("a JSON string holding an object is rejected when an object is required") unittest {
    auto json = parseJSON(`{"agentId":"w-3","data":"{\"a\":1}"}`);
    auto params = initParams!MsgbusSendParams(json, toParams!MsgbusSendParams);
    assert(params.errorMsg.canFind("wrong parameter type for 'data'"), params.errorMsg);
    assert(params.errorMsg.canFind("object"), params.errorMsg);
}

@("an array is rejected when an object is required") unittest {
    auto json = parseJSON(`{"agentId":"w-3","data":[1]}`);
    auto params = initParams!MsgbusSendParams(json, toParams!MsgbusSendParams);
    assert(params.errorMsg.canFind("received array"), params.errorMsg);
    assert(params.errorMsg.canFind("object"), params.errorMsg);
}

@("a missing required parameter is reported before any type check") unittest {
    // `{"data": [1]}` never reaches the object check: the required-field pass runs first, which is why the type message needs a complete argument object.
    auto params = initParams!MsgbusSendParams(parseJSON(`{"data":[1]}`), toParams!MsgbusSendParams);
    assert(params.errorMsg == "error: missing required parameter 'agentId'", params.errorMsg);
}

@("an integral parameter accepts a number, an integral float and a canonical string") unittest {
    assert(getJsonValue!long(parseJSON(`42`)) == 42L);
    assert(getJsonValue!long(parseJSON(`42.0`)) == 42L);
    assert(getJsonValue!long(parseJSON(`"42"`)) == 42L);
    assert(getJsonValue!long(parseJSON(`-7`)) == -7L);
    assert(getJsonValue!long(parseJSON(`"-7"`)) == -7L);
}

@("integral coercion rejects every non-whole number with the fix in the message") unittest {
    // 42.5 and true are values. "42.0", " 42", "+42", "042" and "many" are strings a model wrote instead of a number.
    foreach (input; [
        `42.5`, `"42.0"`, `" 42"`, `"+42"`, `"042"`, `"many"`, `true`, `null`,
        `[]`, `{}`, `1e30`
    ]) {
        try {
            const value = getJsonValue!long(parseJSON(input));
            assert(false, "accepted " ~ input ~ " as " ~ value.to!string);
        } catch (JSONException e)
            assert(e.msg.canFind("whole number"), input ~ " -> " ~ e.msg);
    }
}

@("a boolean parameter still decodes as a boolean") unittest {
    // `isIntegral` excludes `bool` in this Phobos, which is what keeps the integral branch above from swallowing every `bool` tool parameter.
    // If that ever changed, the schema would say "number" and this decoder would throw.
    assert(getJsonValue!bool(parseJSON(`true`)));
    assert(!getJsonValue!bool(parseJSON(`false`)));
}

@("an integral parameter rejection carries the standard wrong-type prefix") unittest {
    struct CountParams {
        long count;
    }

    auto params = initParams!CountParams(parseJSON(`{"count":42.5}`), toParams!CountParams);
    assert(params.errorMsg.canFind("wrong parameter type for 'count'"), params.errorMsg);
    assert(params.errorMsg.canFind("whole number"), params.errorMsg);
    assert(params.errorMsg.canFind("pass an integer such as 42"), params.errorMsg);
}

@("a JSON number above long.max is refused instead of truncated") unittest {
    // `parseJSON` classifies anything above long.max as `uinteger`, which is the only way the `uinteger` arm is reachable. `1e30` is a float and exercises a different branch.
    assert(getJsonValue!long(parseJSON(`9223372036854775807`)) == long.max,
            "long.max itself must decode");
    try {
        const value = getJsonValue!long(parseJSON(`9223372036854775808`));
        assert(false, "accepted 2^63 as a long: " ~ value.to!string);
    } catch (JSONException e) {
        assert(e.msg.canFind("whole number"), e.msg);
        assert(e.msg.canFind("9223372036854775807"), "the message must name the limit: " ~ e.msg);
    }

    // The same two values written as floats pin the double ties of the conversion: -2^63 is exactly long.min, 2^63 is exactly one past long.max.
    assert(getJsonValue!long(parseJSON(`-9.223372036854775808e18`)) == long.min,
            "-2^63 is representable as a long");
    try {
        const value = getJsonValue!long(parseJSON(`9.223372036854775808e18`));
        assert(false, "accepted 2^63 as a double: " ~ value.to!string);
    } catch (JSONException e)
        assert(e.msg.canFind("whole number"), e.msg);
}

@("an out-of-range number is refused for a narrow parameter, not wrapped") unittest {
    // A bare `cast(T)` would wrap each of these into a plausible-looking number: 0, 4294967295, 44, -2147483648 and -4464 respectively.
    void expectRefused(T, string input)(string expected) {
        try {
            const value = getJsonValue!T(parseJSON(input));
            assert(false, "accepted " ~ input ~ " as " ~ value.to!string);
        } catch (JSONException e)
            assert(e.msg.canFind(expected), input ~ " -> " ~ e.msg);
    }

    expectRefused!(int, `4294967296`)("between -2147483648 and 2147483647, got 4294967296");
    expectRefused!(uint, `-1`)("between 0 and 4294967295, got -1");
    expectRefused!(ubyte, `"300"`)("between 0 and 255, got 300"); // via the string branch
    expectRefused!(int, `1e10`)("between -2147483648 and 2147483647, got 10000000000"); // via the float branch
    expectRefused!(short, `"-70000"`)("between -32768 and 32767, got -70000");

    // In range, the same parameter types still decode - including the `uinteger` that only a 64-bit unsigned parameter can hold.
    assert(getJsonValue!int(parseJSON(`42`)) == 42);
    assert(getJsonValue!ubyte(parseJSON(`"255"`)) == ubyte.max);
    assert(getJsonValue!uint(parseJSON(`4294967295`)) == uint.max);
    assert(getJsonValue!short(parseJSON(`-32768`)) == short.min);
    assert(getJsonValue!ulong(parseJSON(`9223372036854775808`)) == 9_223_372_036_854_775_808UL);
}

@("the refusal names every JSON type the way it was written") unittest {
    // Exact messages: `std.json`'s own `toString` would spell these `float_`, `true_` and `null_`, and a model reads them.
    const cases = [
        [
            `9223372036854775808`,
            "parameter must be a whole number between -9223372036854775808 and 9223372036854775807, got 9223372036854775808"
        ],
        [
            `42.5`,
            "parameter must be a whole number, got 42.5 - pass an integer such as 42"
        ],
        [
            `true`,
            "parameter must be a whole number, got boolean - pass an integer such as 42"
        ],
        [
            `null`,
            "parameter must be a whole number, got null - pass an integer such as 42"
        ],
        [
            `[]`,
            "parameter must be a whole number, got array - pass an integer such as 42"
        ],
        [
            `{}`,
            "parameter must be a whole number, got object - pass an integer such as 42"
        ],
    ];
    foreach (c; cases) {
        try {
            const value = getJsonValue!long(parseJSON(c[0]));
            assert(false, "accepted " ~ c[0] ~ " as " ~ value.to!string);
        } catch (JSONException e)
            assert(e.msg == c[1], c[0] ~ " -> " ~ e.msg);
    }
}

@("an out-of-range double is refused, whatever its digits print as") unittest {
    // `1e30` is a `float_` like 42.5, but the digits in its message are `text(double)`'s rendering - Phobos's business, not this module's contract - so only the wording around the number is pinned.
    // The `number` *spelling* this module owns is pinned by the wrong-type-prefix test below.
    try {
        const value = getJsonValue!long(parseJSON(`1e30`));
        assert(false, "accepted 1e30 as a long: " ~ value.to!string);
    } catch (JSONException e) {
        assert(e.msg.startsWith("parameter must be a whole number, got "), e.msg);
        assert(e.msg.endsWith(" - pass an integer such as 42"), e.msg);
    }
}

@("the wrong-type prefix names JSON integers and numbers the way they were written") unittest {
    // `integer` and `number` are only reachable through a `JSONValue` parameter - an integral parameter coerces both - and `std.json` spells the second one `float_`.
    // All three spellings go through `jsonTypeName`, so the exact message is what proves the model is not shown a D type name.
    void expectExact(string input, string expected) {
        auto params = initParams!DataOnlyParams(parseJSON(input), toParams!DataOnlyParams);
        assert(params.errorMsg == expected, input ~ " -> " ~ params.errorMsg);
    }

    expectExact(`{"data":1}`, `error: wrong parameter type for 'data': received integer, expected object. `
            ~ `parameter must be a JSON object, e.g. {"key": "value"} - got integer`);
    // A JSON number above long.max is a `uinteger`; it is still an integer.
    expectExact(`{"data":9223372036854775808}`,
            `error: wrong parameter type for 'data': received integer, expected object. `
            ~ `parameter must be a JSON object, e.g. {"key": "value"} - got integer`);
    expectExact(`{"data":1.5}`, `error: wrong parameter type for 'data': received number, expected object. `
            ~ `parameter must be a JSON object, e.g. {"key": "value"} - got number`);
}

@("the wrong-type prefix speaks the schema vocabulary") unittest {
    // The prefix renders `received float_` / `received true_`, and a `JSONValue` parameter as `expected JSONValue`.
    struct CountParams {
        long count;
    }

    auto params = initParams!CountParams(parseJSON(`{"count":true}`), toParams!CountParams);
    assert(params.errorMsg == "error: wrong parameter type for 'count': received boolean, expected long. "
            ~ "parameter must be a whole number, got boolean - pass an integer such as 42",
            params.errorMsg);
}

@("an object parameter refusal asks for an object with a neutral example") unittest {
    // Also pins `expected object` instead of `expected JSONValue`, and an example that teaches no key convention (`data` is opaque).
    auto params = initParams!DataOnlyParams(parseJSON(`{"data":"x"}`), toParams!DataOnlyParams);
    assert(params.errorMsg == `error: wrong parameter type for 'data': received string, expected object. `
            ~ `parameter must be a JSON object, e.g. {"key": "value"} - got string`,
            params.errorMsg);
}

/// One call a `RecordingPort` saw, flattened to what a test compares.
private struct RecordedCall {
    string method; // which port method: "send", "ask", ...
    string target; // the addressee, topic or request id, as text
    JSONValue data; // the payload exactly as the tool passed it
    long number; // `wake`'s afterSeconds, otherwise 0
    bool option; // `ask`'s wakeAny / `createTopic`'s shared, otherwise false
}

/// A recording `MsgbusPort`: no actor, no bus, no thread. Every method records its arguments and answers the way a live port answers an accepted call - `pending` plus an id from the port's own counter, which is the id the agent's pending table keys the slot on.
private final class RecordingPort : MsgbusPort {
    RecordedCall[] calls;
    private ulong nextId_ = 100;

    private ExecuteFuncResult accepted() {
        return ExecuteFuncResult("accepted", true, ToolOutcome.pending, nextId_++);
    }

    ExecuteFuncResult send(string to, JSONValue data) {
        calls ~= RecordedCall("send", to, data);
        return accepted();
    }

    ExecuteFuncResult ask(string to, JSONValue data, bool wakeAny) {
        calls ~= RecordedCall("ask", to, data, 0, wakeAny);
        return accepted();
    }

    ExecuteFuncResult reply(ulong requestId, JSONValue data) {
        calls ~= RecordedCall("reply", requestId.to!string, data);
        return accepted();
    }

    ExecuteFuncResult publish(string topic, JSONValue data) {
        calls ~= RecordedCall("publish", topic, data);
        return accepted();
    }

    ExecuteFuncResult createTopic(string topic, bool isShared) {
        calls ~= RecordedCall("createTopic", topic, JSONValue(), 0, isShared);
        return accepted();
    }

    ExecuteFuncResult unsubscribe(string topic) {
        calls ~= RecordedCall("unsubscribe", topic, JSONValue());
        return accepted();
    }

    ExecuteFuncResult topics() {
        calls ~= RecordedCall("topics", "", JSONValue());
        return accepted();
    }

    ExecuteFuncResult wake(long afterSeconds, string note) {
        calls ~= RecordedCall("wake", note, JSONValue(), afterSeconds);
        return accepted();
    }

    ExecuteFuncResult pauseAll() {
        calls ~= RecordedCall("pauseAll", "", JSONValue());
        return accepted();
    }

    ExecuteFuncResult resumeAll() {
        calls ~= RecordedCall("resumeAll", "", JSONValue());
        return accepted();
    }
}

/// The body every `msgbus_*` tool shares: cast the base context, take the port, refuse when there is none, otherwise let the port do the call. Not registered - the registry must stay the production registry.
private ExecuteFuncResult portSendTool(Context baseCtx, string to, JSONValue data) {
    import llm.agent.context : AgentContext;

    mixin(baseContextToSpecific!AgentContext);
    auto client = ctx.msgbusClient();
    if (client is null)
        return ExecuteFuncResult(
                "error: not_permitted: this agent has no message bus in this session", false);
    return client.send(to, data);
}

/// The OpenAI shape of one registered tool, written out here on purpose: `descAllFunctions` is compared against this reference, so a change to the renderer shows up as a failing diff instead of quietly reshaping every pre-existing tool's schema in the model-facing array.
private JSONValue referenceToolDescription(RegFunction f) {
    auto properties = JSONValue.emptyObject;
    string[] requiredNames;
    foreach (p; f.params) {
        auto property = JSONValue.emptyObject;
        property["type"] = p.type;
        if (!p.itemsType.empty) {
            auto items = JSONValue.emptyObject;
            items["type"] = p.itemsType;
            property["items"] = items;
        }
        if (!p.desc.empty)
            property["description"] = p.desc;
        properties[p.name] = property;
        if (p.required)
            requiredNames ~= p.name;
    }

    auto parameters = JSONValue.emptyObject;
    parameters["type"] = "object";
    parameters["properties"] = properties;
    parameters["required"] = JSONValue(requiredNames);

    auto function_ = JSONValue.emptyObject;
    function_["name"] = f.nameSnakeCase;
    function_["description"] = f.desc;
    function_["parameters"] = parameters;

    auto tool = JSONValue.emptyObject;
    tool["type"] = "function";
    tool["function"] = function_;
    return tool;
}

@("executeFuncResult keeps its old field order and defaults: two arguments still mean done") unittest {
    // Positional construction pins that `msg` is first and `success` is second - every pre-existing tool writes its result that way - and that a result nobody marked is final and carries no call id.
    const old = ExecuteFuncResult("ok", true);
    assert(old.msg == "ok", old.msg);
    assert(old.success);
    assert(old.outcome == ToolOutcome.done, "a result nobody marked is a final one");
    assert(old.callId == 0, "only a pending result carries an id");

    const refusal = ExecuteFuncResult(msg: "error: nope", success: false);
    assert(!refusal.success);
    assert(refusal.outcome == ToolOutcome.done,
            "a refusal is done with a failure, not a pending call");
}

@("every registered tool renders the schema it rendered before async results") unittest {
    // The render side of the golden pair: `toParams renders the pre-existing parameter shapes unchanged` pins what the framework infers from a parameter struct, this pins how the registry is rendered for a model.
    // The two together are the model-facing `tools` array the broker sends.
    auto funcs = getFunctions();
    assert(funcs.canFind!(f => f.nameSnakeCase == "task_done"),
            "the test registry must be populated: an empty one would make this test vacuous");

    JSONValue[] expected;
    foreach (f; funcs)
        expected ~= referenceToolDescription(f);

    assert(descAllFunctions(funcs) == JSONValue(expected),
            "the model-facing tool schema changed shape");
}

@("a tool reaches the bus through the port: one call, pending, with the port's id") unittest {
    import llm.agent.context : AgentContext;
    import llm.config : LlmConfig;

    auto ctx = new AgentContext(LlmConfig(), null, null);
    auto port = new RecordingPort;
    ctx.msgbusClient_ = port;
    assert(ctx.msgbusClient() is port, "the accessor must read the field the agent binds");

    auto data = parseJSON(`{"a":[1,2],"note":"x"}`);
    const rval = portSendTool(ctx, "w-3", data);

    assert(rval.outcome == ToolOutcome.pending, "an accepted call is answered later: " ~ rval.msg);
    assert(rval.callId != 0, "a pending result must carry the id the answer will match");
    assert(port.calls.length == 1,
            "exactly one call must reach the port, got " ~ port.calls.length.to!string);
    assert(port.calls[0] == RecordedCall("send", "w-3", data),
            "the port must see the tool's own arguments");
}

@("a tool with no bus refuses instead of inventing a call id nobody resolves") unittest {
    import llm.agent.context : AgentContext;
    import llm.config : LlmConfig;

    auto ctx = new AgentContext(LlmConfig(), null, null);
    assert(ctx.msgbusClient() is null, "a bare context has no bus");

    const rval = portSendTool(ctx, "w-3", parseJSON(`{"a":1}`));

    assert(rval.outcome == ToolOutcome.done, "a call nobody can answer is final, not pending");
    assert(!rval.success, "it is a refusal");
    assert(rval.callId == 0, "a refusal must never carry a call id");
    assert(rval.msg.startsWith("error: "), rval.msg);
    assert(rval.msg.canFind("message bus"), "the message must name the missing bus: " ~ rval.msg);
}
