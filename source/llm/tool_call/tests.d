/// Unit tests for initParams parameter decoding.
module llm.tool_call.tests;

import std.algorithm : canFind;
import std.array : empty;
import std.json : JSONValue, parseJSON;

import llm.tool_call : Context, ExecuteFuncResult, Function, ParamOptional,
    RegFunction, initParams, toParams;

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
