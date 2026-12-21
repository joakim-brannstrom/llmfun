/// Name policy for the MCP client: server keys, remote tool names and the
/// server-namespaced model-facing tool name. Shared by config validation and
/// the client actor; names are validated, never truncated.
module llm.mcp_client.naming;

enum size_t maxServerKeyLength = 32;
enum size_t maxPrefixedNameLength = 64;

/// 1-32 chars of [a-z0-9_-] and no "__".
bool isValidServerKey(string key) @safe pure nothrow {
    if (key.length == 0 || key.length > maxServerKeyLength)
        return false;
    foreach (i, c; key) {
        if (!(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') && c != '_' && c != '-')
            return false;
        if (c == '_' && i + 1 < key.length && key[i + 1] == '_')
            return false;
    }
    return true;
}

/// Non-empty, only [A-Za-z0-9_-].
bool isValidRemoteToolName(string name) @safe pure nothrow {
    if (name.length == 0)
        return false;
    foreach (c; name) {
        if (!(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') && !(c >= '0'
                && c <= '9') && c != '_' && c != '-')
            return false;
    }
    return true;
}

/// "<serverKey>__<remoteName>"; "" when either part is invalid or the total
/// length exceeds maxPrefixedNameLength (names are never truncated).
string prefixedToolName(string serverKey, string remoteName) @safe pure nothrow {
    if (!isValidServerKey(serverKey) || !isValidRemoteToolName(remoteName))
        return "";
    if (serverKey.length + 2 + remoteName.length > maxPrefixedNameLength)
        return "";
    return serverKey ~ "__" ~ remoteName;
}

@(
        "isValidServerKey accepts 1-32 lowercase key chars and rejects other chars, empty and double underscore")
unittest {
    assert(isValidServerKey("a"));
    assert(isValidServerKey("github"));
    assert(isValidServerKey("my-server_1"));
    assert(isValidServerKey("a-b_c1"));
    assert(isValidServerKey("01234567890123456789012345678901"), "32 chars must be valid");

    assert(!isValidServerKey(""), "empty key must be invalid");
    assert(!isValidServerKey("012345678901234567890123456789012"), "33 chars must be invalid");
    assert(!isValidServerKey("Upper"), "uppercase must be invalid");
    assert(!isValidServerKey("has space"), "space must be invalid");
    assert(!isValidServerKey("has.dot"), "dot must be invalid");
    assert(!isValidServerKey("a__b"), "double underscore must be invalid");
    assert(!isValidServerKey("__"), "double underscore alone must be invalid");
    assert(!isValidServerKey("trailing__"), "trailing double underscore must be invalid");
}

@("isValidRemoteToolName accepts non-empty [A-Za-z0-9_-] names and rejects empty and other chars")
unittest {
    assert(isValidRemoteToolName("doThing"));
    assert(isValidRemoteToolName("a"));
    assert(isValidRemoteToolName("a-b_C9"));

    assert(!isValidRemoteToolName(""));
    assert(!isValidRemoteToolName("has space"));
    assert(!isValidRemoteToolName("has.dot"));
    assert(!isValidRemoteToolName("a/b"));
    assert(!isValidRemoteToolName("caf\u00e9"));
}

@(
        "prefixedToolName joins server and remote name and returns empty on invalid parts or over 64 chars")
unittest {
    import std.array : join;
    import std.range : repeat;

    assert(prefixedToolName("github", "createIssue") == "github__createIssue");
    assert(prefixedToolName("a", "b") == "a__b");

    // Exactly maxPrefixedNameLength (64) is allowed; one more is not.
    string serverKey = "sr";
    string remote60 = "0123456789".repeat(6).join; // 60 chars
    assert(remote60.length + serverKey.length + 2 == maxPrefixedNameLength);
    assert(prefixedToolName(serverKey, remote60) == serverKey ~ "__" ~ remote60);
    assert(prefixedToolName(serverKey, remote60 ~ "x") == "",
            "names over 64 chars must yield empty");

    assert(prefixedToolName("Bad", "tool") == "", "invalid server key must yield empty");
    assert(prefixedToolName("ok", "") == "", "invalid remote name must yield empty");
    assert(prefixedToolName("ok", "has space") == "", "invalid remote name must yield empty");
}
