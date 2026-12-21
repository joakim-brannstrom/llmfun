/// JSON-RPC client message layer for the MCP client: serialisation,
/// incoming-message classification and the initialize / tools/list /
/// tools/call result decoders. No I/O, no registry access.
module llm.mcp_client.protocol;

import logger = std.logger;
import std.array : join;
import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON;

import llm.mcp_server.types : JsonRpcErrorCode, ToolDefinition;

enum string mcpProtocolVersion = "2024-11-05";
enum size_t maxToolResultBytes = 1024 * 1024; // 1 MiB
enum size_t maxToolListPages = 10;
enum size_t maxServerTools = 256;
// Untrusted server lines: cap JSON nesting so a hostile line cannot exhaust
// the stack in parseJSON (it throws "Nesting too deep." instead).
private enum int maxJsonDepth = 64;

struct ToolCallResult {
    string text;
    bool success;
}

/// Returns: single-line JSON, no trailing newline (the transport adds "\n").
string serializeRequest(int id, string method, JSONValue params) @safe {
    JSONValue j = JSONValue.emptyObject;
    j["jsonrpc"] = "2.0";
    j["id"] = id;
    j["method"] = method;
    j["params"] = params;
    return j.toString();
}

/// Returns: single-line JSON notification, no trailing newline.
string serializeNotification(string method, JSONValue params) @safe {
    JSONValue j = JSONValue.emptyObject;
    j["jsonrpc"] = "2.0";
    j["method"] = method;
    j["params"] = params;
    return j.toString();
}

/// Returns: single-line JSON-RPC error response echoing the raw id.
string serializeErrorResponse(JSONValue id, int code, string message) @safe {
    JSONValue j = JSONValue.emptyObject;
    j["jsonrpc"] = "2.0";
    j["id"] = id;
    JSONValue err = JSONValue.emptyObject;
    err["code"] = code;
    err["message"] = message;
    j["error"] = err;
    return j.toString();
}

enum IncomingKind : ubyte {
    response,
    serverRequest,
    notification,
    malformed
}

struct Incoming {
    IncomingKind kind;
    long id; // response / serverRequest: the JSON integer id
    JSONValue idValue; // raw id for an echo reply (serverRequest)
    JSONValue result; // response: "result" member
    bool hasResult;
    bool hasError;
    int errorCode; // response error.code
    string errorMessage; // response error.message
    string method; // serverRequest / notification
    JSONValue params; // serverRequest / notification ({} when absent)
    string malformedReason; // malformed only
    JSONValue message; // the parsed JSON object (decodeToolCallResult takes this)
}

/// Classifies one message line. A response whose id is absent or not a JSON
/// integer is malformed (never matched to a pending call). Nesting deeper
/// than maxJsonDepth is malformed too.
Incoming parseIncoming(string text) @safe {
    Incoming inc;
    JSONValue message;
    try {
        message = parseJSON(text, maxJsonDepth);
    } catch (Exception e) {
        inc.kind = IncomingKind.malformed;
        inc.malformedReason = "invalid JSON: " ~ e.msg;
        return inc;
    }
    if (message.type != JSONType.object) {
        inc.kind = IncomingKind.malformed;
        inc.malformedReason = "message is not a JSON object";
        return inc;
    }
    inc.message = message;

    auto jsonrpc = "jsonrpc" in message;
    if (jsonrpc is null || jsonrpc.type != JSONType.string || jsonrpc.str != "2.0") {
        inc.kind = IncomingKind.malformed;
        inc.malformedReason = "missing or invalid jsonrpc version";
        return inc;
    }

    auto idPtr = "id" in message;
    auto resultPtr = "result" in message;
    auto errorPtr = "error" in message;
    auto methodPtr = "method" in message;

    if (resultPtr !is null || errorPtr !is null) {
        if (resultPtr !is null && errorPtr !is null) {
            inc.kind = IncomingKind.malformed;
            inc.malformedReason = "response has both result and error";
            return inc;
        }
        if (idPtr is null || idPtr.type != JSONType.integer) {
            inc.kind = IncomingKind.malformed;
            inc.malformedReason = "response id is missing or not an integer";
            return inc;
        }
        if (resultPtr !is null) {
            inc.kind = IncomingKind.response;
            inc.id = idPtr.integer;
            inc.idValue = *idPtr;
            inc.hasResult = true;
            inc.result = *resultPtr;
            return inc;
        }
        auto err = *errorPtr;
        if (err.type != JSONType.object) {
            inc.kind = IncomingKind.malformed;
            inc.malformedReason = "response error is not an object";
            return inc;
        }
        auto codePtr = "code" in err;
        if (codePtr is null || codePtr.type != JSONType.integer) {
            inc.kind = IncomingKind.malformed;
            inc.malformedReason = "response error.code is missing or not an integer";
            return inc;
        }
        if (codePtr.integer < int.min || codePtr.integer > int.max) {
            inc.kind = IncomingKind.malformed;
            inc.malformedReason = "response error.code is out of int range";
            return inc;
        }
        auto messagePtr = "message" in err;
        if (messagePtr is null || messagePtr.type != JSONType.string) {
            inc.kind = IncomingKind.malformed;
            inc.malformedReason = "response error.message is missing or not a string";
            return inc;
        }
        inc.kind = IncomingKind.response;
        inc.id = idPtr.integer;
        inc.idValue = *idPtr;
        inc.hasError = true;
        inc.errorCode = cast(int) codePtr.integer;
        inc.errorMessage = messagePtr.str;
        return inc;
    }

    if (methodPtr !is null) {
        if (methodPtr.type != JSONType.string) {
            inc.kind = IncomingKind.malformed;
            inc.malformedReason = "method is not a string";
            return inc;
        }
        inc.method = methodPtr.str;
        if (auto paramsPtr = "params" in message)
            inc.params = *paramsPtr;
        else
            inc.params = JSONValue.emptyObject;

        if (idPtr !is null) {
            inc.kind = IncomingKind.serverRequest;
            inc.idValue = *idPtr;
            if (idPtr.type == JSONType.integer)
                inc.id = idPtr.integer;
        } else {
            inc.kind = IncomingKind.notification;
        }
        return inc;
    }

    inc.kind = IncomingKind.malformed;
    inc.malformedReason = "message is neither a response nor a request or notification";
    return inc;
}

/** Validate the initialize result.
 * Params:
 *   result is the `result` member of the initialize response.
 * Returns: "" on success, otherwise the failure reason.
 */
string decodeInitialize(JSONValue result) @safe {
    if (result.type != JSONType.object)
        return "initialize result is not a JSON object";
    auto versionPtr = "protocolVersion" in result;
    if (versionPtr is null || versionPtr.type != JSONType.string)
        return "initialize result has no protocolVersion string";
    if (versionPtr.str != mcpProtocolVersion)
        return "unsupported protocolVersion '" ~ versionPtr.str ~ "' (expected "
            ~ mcpProtocolVersion ~ ")";
    return "";
}

struct ToolsPage {
    ToolDefinition[] tools;
    string nextCursor;
}

/** Validate a tools/list result and decode its tools.
 * Params:
 *   result is the `result` member of a tools/list response.
 *   page receives the decoded tools and the next cursor.
 * Returns: "" on success, otherwise the failure reason. A missing `tools`
 * member is an error (MCP requires the field; an empty page carries `tools: []`).
 */
string decodeToolsPage(JSONValue result, out ToolsPage page) @safe {
    if (result.type != JSONType.object)
        return "tools/list result is not a JSON object";
    auto toolsPtr = "tools" in result;
    if (toolsPtr is null)
        return "tools/list result has no tools array";
    if (toolsPtr.type != JSONType.array)
        return "tools/list result.tools is not an array";
    foreach (i, entry; toolsPtr.arrayNoRef) {
        if (entry.type != JSONType.object)
            return "tools/list result.tools[" ~ i.to!string ~ "] is not an object";
        auto namePtr = "name" in entry;
        if (namePtr is null || namePtr.type != JSONType.string)
            return "tools/list result.tools[" ~ i.to!string ~ "] has no string name";
        ToolDefinition def;
        def.name = namePtr.str;
        if (auto descriptionPtr = "description" in entry)
            if (descriptionPtr.type == JSONType.string)
                def.description = descriptionPtr.str;
        if (auto schemaPtr = "inputSchema" in entry)
            def.inputSchema = *schemaPtr;
        else
            def.inputSchema = JSONValue.emptyObject;
        page.tools ~= def;
    }
    if (auto cursorPtr = "nextCursor" in result)
        if (cursorPtr.type == JSONType.string)
            page.nextCursor = cursorPtr.str;
    return "";
}

/** Decode a tools/call response.
 * Params:
 *   response is the whole JSON-RPC response object.
 * Returns: the ToolCallResult: an error becomes text "error: <code> <message>"
 * with success=false; else result.content[] type=="text" blocks joined with
 * "\n" in order (other block types ignored), isError==true -> success=false,
 * text truncated at maxToolResultBytes with the truncation suffix.
 */
ToolCallResult decodeToolCallResult(JSONValue response) @safe {
    if (response.type != JSONType.object)
        return ToolCallResult("error: invalid tools/call response", false);
    if (auto errorPtr = "error" in response) {
        auto err = *errorPtr;
        long code;
        string message;
        if (err.type == JSONType.object) {
            if (auto codePtr = "code" in err)
                if (codePtr.type == JSONType.integer)
                    code = codePtr.integer;
            if (auto messagePtr = "message" in err)
                if (messagePtr.type == JSONType.string)
                    message = messagePtr.str;
        }
        return ToolCallResult("error: " ~ code.to!string ~ " " ~ message, false);
    }
    auto resultPtr = "result" in response;
    if (resultPtr is null)
        return ToolCallResult("error: missing tools/call result", false);
    auto result = *resultPtr;
    if (result.type != JSONType.object)
        return ToolCallResult("error: invalid tools/call result", false);

    string[] textBlocks;
    if (auto contentPtr = "content" in result) {
        if (contentPtr.type == JSONType.array) {
            foreach (block; contentPtr.arrayNoRef) {
                if (block.type != JSONType.object)
                    continue;
                auto typePtr = "type" in block;
                if (typePtr is null || typePtr.type != JSONType.string || typePtr.str != "text")
                    continue;
                auto textPtr = "text" in block;
                if (textPtr is null || textPtr.type != JSONType.string)
                    continue;
                textBlocks ~= textPtr.str;
            }
        }
    }

    bool isError;
    if (auto isErrorPtr = "isError" in result)
        if (isErrorPtr.type == JSONType.true_)
            isError = true;

    string text = textBlocks.join("\n");
    if (text.length > maxToolResultBytes) {
        logger.warningf("MCP tools/call result truncated at %s bytes", maxToolResultBytes);
        // Never cut inside a UTF-8 sequence: back off over continuation bytes.
        size_t cut = maxToolResultBytes;
        while (cut > 0 && (text[cut] & 0xC0) == 0x80)
            --cut;
        text = text[0 .. cut] ~ truncationSuffix();
    }
    return ToolCallResult(text, !isError);
}

/// Returns: "\n[truncated: result exceeded 1048576 bytes]" for the current cap.
private string truncationSuffix() @safe pure {
    return "\n[truncated: result exceeded " ~ maxToolResultBytes.to!string ~ " bytes]";
}

/** Normalise tools/call arguments.
 * Params:
 *   args is the incoming arguments value.
 * Returns: args when it is an object, else {} (JSONValue.emptyObject).
 */
JSONValue normalizeArguments(JSONValue args) @safe {
    if (args.type == JSONType.object)
        return args;
    return JSONValue.emptyObject;
}

@("serializeRequest emits single-line JSON with jsonrpc, integer id, method and params")
unittest {
    import std.algorithm : canFind;
    import std.json : parseJSON;

    auto params = parseJSON(`{"protocolVersion":"2024-11-05"}`);
    string line = serializeRequest(7, "initialize", params);
    assert(!line.canFind('\n') && !line.canFind('\r'), "request must be single-line: " ~ line);
    assert(line.length > 0 && line[$ - 1] != '\n', "request must have no trailing newline");
    auto j = parseJSON(line);
    assert(j["jsonrpc"].str == "2.0");
    assert(j["id"].type == JSONType.integer && j["id"].integer == 7);
    assert(j["method"].str == "initialize");
    assert(j["params"]["protocolVersion"].str == "2024-11-05");
    assert(j.objectNoRef.length == 4, "request must have exactly four fields");
}

@("serializeNotification omits id and is single-line JSON")
unittest {
    import std.algorithm : canFind;
    import std.json : parseJSON;

    string line = serializeNotification("notifications/initialized", JSONValue.emptyObject);
    assert(!line.canFind('\n') && !line.canFind('\r'), "notification must be single-line: " ~ line);
    auto j = parseJSON(line);
    assert(j["jsonrpc"].str == "2.0");
    assert(j["method"].str == "notifications/initialized");
    assert("id" !in j, "a notification must not carry an id");
    assert(j["params"].type == JSONType.object && j["params"].objectNoRef.length == 0);
}

@("serializeErrorResponse emits jsonrpc, the raw id and an error object with code and message")
unittest {
    import std.algorithm : canFind;
    import std.json : parseJSON;

    string line = serializeErrorResponse(JSONValue(9),
            JsonRpcErrorCode.MethodNotFound, "method not found");
    assert(!line.canFind('\n'), "error response must be single-line: " ~ line);
    auto j = parseJSON(line);
    assert(j["jsonrpc"].str == "2.0");
    assert(j["id"].integer == 9);
    assert(j["error"]["code"].integer == -32601);
    assert(j["error"]["message"].str == "method not found");

    auto j2 = parseJSON(serializeErrorResponse(JSONValue("abc"), -32601, "method not found"));
    assert(j2["id"].str == "abc", "a string id must be echoed verbatim");
}

@("parseIncoming classifies a result response with its integer id")
unittest {
    auto inc = parseIncoming(`{"jsonrpc":"2.0","id":5,"result":{"protocolVersion":"2024-11-05"}}`);
    assert(inc.kind == IncomingKind.response);
    assert(inc.id == 5);
    assert(inc.hasResult && !inc.hasError);
    assert(inc.result["protocolVersion"].str == "2024-11-05");
    assert(inc.message.type == JSONType.object);
}

@("parseIncoming classifies an error response with its code and message")
unittest {
    auto inc = parseIncoming(
            `{"jsonrpc":"2.0","id":6,"error":{"code":-32601,"message":"not found"}}`);
    assert(inc.kind == IncomingKind.response);
    assert(inc.id == 6);
    assert(!inc.hasResult && inc.hasError);
    assert(inc.errorCode == -32601);
    assert(inc.errorMessage == "not found");
}

@("parseIncoming classifies a server request and keeps its raw id and params")
unittest {
    auto inc = parseIncoming(`{"jsonrpc":"2.0","id":3,"method":"ping","params":{"x":1}}`);
    assert(inc.kind == IncomingKind.serverRequest);
    assert(inc.id == 3);
    assert(inc.idValue.integer == 3);
    assert(inc.method == "ping");
    assert(inc.params["x"].integer == 1);

    // Absent params become an empty object; a non-integer id is kept raw.
    auto inc2 = parseIncoming(`{"jsonrpc":"2.0","id":"abc","method":"ping"}`);
    assert(inc2.kind == IncomingKind.serverRequest);
    assert(inc2.idValue.str == "abc");
    assert(inc2.params.type == JSONType.object && inc2.params.objectNoRef.length == 0);
}

@("parseIncoming classifies a notification and defaults absent params to {}")
unittest {
    auto inc = parseIncoming(`{"jsonrpc":"2.0","method":"notifications/initialized"}`);
    assert(inc.kind == IncomingKind.notification);
    assert(inc.method == "notifications/initialized");
    assert(inc.params.type == JSONType.object && inc.params.objectNoRef.length == 0);
}

@(
        "parseIncoming marks malformed messages (bad JSON, non-object, bad jsonrpc, bad ids, missing method) with a reason")
unittest {
    string[] bad = [
        "{not json", `[]`, `"text"`, `{"id":1,"result":{}}`,
        `{"jsonrpc":"1.0","id":1,"result":{}}`, `{"jsonrpc":"2.0","result":{}}`,
        `{"jsonrpc":"2.0","id":null,"result":{}}`,
        `{"jsonrpc":"2.0","id":"5","result":{}}`,
        `{"jsonrpc":"2.0","id":5.5,"result":{}}`,
        `{"jsonrpc":"2.0","id":1,"result":{},"error":{"code":1,"message":"x"}}`,
        `{"jsonrpc":"2.0","id":1,"error":"oops"}`,
        `{"jsonrpc":"2.0","id":1,"error":{"code":1}}`,
        `{"jsonrpc":"2.0","id":2}`, `{"jsonrpc":"2.0","id":2,"method":7}`,
    ];
    foreach (text; bad) {
        auto inc = parseIncoming(text);
        assert(inc.kind == IncomingKind.malformed, "expected malformed for " ~ text);
        assert(inc.malformedReason.length > 0, "malformed must carry a reason: " ~ text);
    }
}

@("decodeInitialize accepts only protocol version 2024-11-05 and rejects others or a missing field")
unittest {
    assert(decodeInitialize(parseJSON(`{"protocolVersion":"2024-11-05","capabilities":{}}`)) == "");
    assert(decodeInitialize(parseJSON(`{"protocolVersion":"2025-03-26"}`)) != "",
            "another protocol version must fail");
    assert(decodeInitialize(parseJSON(`{}`)) != "", "missing protocolVersion must fail");
    assert(decodeInitialize(parseJSON(`{"protocolVersion":5}`)) != "",
            "non-string protocolVersion must fail");
    assert(decodeInitialize(parseJSON(`[]`)) != "", "non-object result must fail");
}

@("decodeToolsPage fills description, inputSchema and nextCursor defaults and decodes tools")
unittest {
    ToolsPage page;
    auto result = parseJSON(`{
        "tools": [
            {"name": "t1", "description": "first", "inputSchema": {"type": "object"}},
            {"name": "t2"}
        ],
        "nextCursor": "c2"
    }`);
    assert(decodeToolsPage(result, page) == "");
    assert(page.tools.length == 2);
    assert(page.tools[0].name == "t1");
    assert(page.tools[0].description == "first");
    assert(page.tools[0].inputSchema["type"].str == "object");
    assert(page.tools[1].name == "t2");
    assert(page.tools[1].description == "", "a missing description must default to empty");
    assert(page.tools[1].inputSchema.type == JSONType.object && page.tools[1].inputSchema.objectNoRef.length == 0,
            "a missing inputSchema must default to the empty object");
    assert(page.nextCursor == "c2");

    ToolsPage noCursorPage;
    assert(decodeToolsPage(parseJSON(`{"tools": []}`), noCursorPage) == "");
    assert(noCursorPage.tools.length == 0);
    assert(noCursorPage.nextCursor == "", "an absent nextCursor must be empty");

    ToolsPage emptyCursorPage;
    assert(decodeToolsPage(parseJSON(`{"tools": [], "nextCursor": ""}`), emptyCursorPage) == "");
    assert(emptyCursorPage.nextCursor == "", "an empty nextCursor must stay empty");
}

@("decodeToolsPage rejects a non-object result and a tool entry without a string name")
unittest {
    ToolsPage page;
    assert(decodeToolsPage(parseJSON(`[]`), page) != "", "non-object result must fail");
    assert(decodeToolsPage(parseJSON(`{"tools": [{"description": "no name"}]}`),
            page) != "", "missing tool name must fail");
    assert(decodeToolsPage(parseJSON(`{"tools": [{"name": 5}]}`), page) != "",
            "non-string tool name must fail");
    assert(decodeToolsPage(parseJSON(`{"tools": {}}`), page) != "", "non-array tools must fail");
    assert(decodeToolsPage(parseJSON(`{}`), page) != "", "missing tools must fail");
}

@("decodeToolCallResult concatenates text blocks with newlines and ignores non-text blocks")
unittest {
    auto response = parseJSON(`{
        "jsonrpc": "2.0",
        "id": 1,
        "result": {"content": [
            {"type": "text", "text": "line one"},
            {"type": "image", "data": "zzz"},
            {"type": "text", "text": "line two"}
        ]}
    }`);
    auto r = decodeToolCallResult(response);
    assert(r.text == "line one\nline two", "unexpected text: " ~ r.text);
    assert(r.success);
}

@("decodeToolCallResult maps isError true to success false and keeps the text")
unittest {
    auto response = parseJSON(`{
        "jsonrpc": "2.0", "id": 1,
        "result": {"content": [{"type": "text", "text": "boom"}], "isError": true}
    }`);
    auto r = decodeToolCallResult(response);
    assert(r.text == "boom");
    assert(!r.success, "isError true must map to success=false");
}

@(
        "decodeToolCallResult maps a JSON-RPC error response to \"error: <code> <message>\" with success false")
unittest {
    auto response = parseJSON(
            `{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}`);
    auto r = decodeToolCallResult(response);
    assert(r.text == "error: -32601 Method not found", "unexpected text: " ~ r.text);
    assert(!r.success);
}

@(
        "decodeToolCallResult truncates text above maxToolResultBytes with the suffix and keeps success true")
unittest {
    enum n = maxToolResultBytes + 16;
    char[] buf = new char[n];
    buf[] = 'a';
    string big = buf.idup;

    JSONValue block = JSONValue.emptyObject;
    block["type"] = "text";
    block["text"] = big;
    JSONValue result = JSONValue.emptyObject;
    result["content"] = JSONValue([block]);
    JSONValue response = JSONValue.emptyObject;
    response["jsonrpc"] = "2.0";
    response["id"] = 1;
    response["result"] = result;

    auto r = decodeToolCallResult(response);
    assert(r.success, "a truncated success result must stay success=true");
    string suffix = "\n[truncated: result exceeded 1048576 bytes]";
    assert(r.text.length == maxToolResultBytes + suffix.length,
            "unexpected truncated length: " ~ r.text.length.to!string);
    assert(r.text[0 .. maxToolResultBytes] == big[0 .. maxToolResultBytes]);
    assert(r.text[$ - suffix.length .. $] == suffix, "the truncation suffix must end the text");
}

@("normalizeArguments maps a non-object value to an empty object and passes an object through")
unittest {
    auto obj = parseJSON(`{"a": 1}`);
    auto same = normalizeArguments(obj);
    assert(same.type == JSONType.object);
    assert(same["a"].integer == 1);

    foreach (nonObject; [
            JSONValue(5), JSONValue("text"), JSONValue([JSONValue(1)]),
            JSONValue(null)
        ]) {
        auto normalized = normalizeArguments(nonObject);
        assert(normalized.type == JSONType.object, "non-object must become an object");
        assert(normalized.objectNoRef.length == 0, "normalized arguments must be the empty object");
    }
}

@("decodeToolCallResult truncation backs off over a UTF-8 continuation byte at the boundary")
unittest {
    char[] buf = new char[maxToolResultBytes + 8];
    buf[] = 'a';
    string twoByte = "\u00e9"; // 0xC3 0xA9
    buf[maxToolResultBytes - 1] = twoByte[0];
    buf[maxToolResultBytes] = twoByte[1];
    string big = buf.idup;

    JSONValue block = JSONValue.emptyObject;
    block["type"] = "text";
    block["text"] = big;
    JSONValue result = JSONValue.emptyObject;
    result["content"] = JSONValue([block]);
    JSONValue response = JSONValue.emptyObject;
    response["jsonrpc"] = "2.0";
    response["id"] = 1;
    response["result"] = result;

    auto r = decodeToolCallResult(response);
    assert(r.success);
    string suffix = "\n[truncated: result exceeded 1048576 bytes]";
    assert(r.text.length == maxToolResultBytes - 1 + suffix.length,
            "the split code point must be backed off: " ~ r.text.length.to!string);
    assert(r.text[$ - suffix.length .. $] == suffix);
    foreach (c; r.text[0 .. maxToolResultBytes - 1])
        assert(c == 'a', "the kept prefix must end at a code point boundary");
}

@(
        "parseIncoming rejects deeply nested JSON as malformed instead of crashing on unbounded recursion")
unittest {
    import std.array : join;
    import std.range : repeat;

    string deep = "[".repeat(50_000).join ~ "]".repeat(50_000).join;
    auto inc = parseIncoming(deep);
    assert(inc.kind == IncomingKind.malformed, "deep nesting must be malformed");
    assert(inc.malformedReason.length > 0, "malformed must carry a reason");

    // Nesting within the cap still parses.
    auto ok = parseIncoming(`{"jsonrpc":"2.0","id":1,"result":{"a":{"b":{"c":1}}}}`);
    assert(ok.kind == IncomingKind.response, "shallow nesting must stay a valid response");
}
