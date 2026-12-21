module llm.tool_call;

import logger = std.logger;
import std.algorithm : canFind, filter, map;
import std.array : empty;
import std.conv : text;
import std.json : JSONValue, JSONType, parseJSON, JSONOptions;
import std.range : array;
import std.traits : isIntegral, isFloatingPoint;
import std.typecons : Nullable;

import my.filter : ReFilter;

import llm.config : VisionModelConfig;

interface Context {
}

// UDA use to mark a function as a tool to be used by llm.
struct Function {
    string desc;
}

// UDA to mark a parameter as optional
struct ParamOptional {
}

// UDA to describe a parameter (in the parameter struct)
struct ParamDescription {
    string value;
}

struct ExecuteFuncResult {
    string msg;
    bool success;
}

struct RegParam {
    string name;
    string type;
    string desc;
    bool required;
    /// For array types, specifies the item type (e.g., "string" for string[])
    string itemsType;
}

struct RegFunction {
    string name;
    string nameSnakeCase;
    string desc;
    RegParam[] params;
    ExecuteFuncResult function(Context, JSONValue) callback;
    string[] tags; // runtime tags, filled only by MCP registration
    // Set = this exact value is emitted as the model-facing "parameters" object.
    // Unset (JSONType.null_) = the flat RegParam path.
    JSONValue parametersJson;
    // Preferred over callback when non-null; receives the matched name and raw args.
    ExecuteFuncResult function(Context, string name, JSONValue args) namedCallback;
}

struct FunctionCall {
    string name;
    JSONValue args;
}

/// Snapshot of the registered functions. The returned array is a
/// copy-on-write snapshot; safe to read without holding the registry lock.
RegFunction[] getFunctions() @trusted nothrow @nogc {
    import llm.tool_call.registry_lock : registrySpinAcquire, registrySpinRelease;

    registrySpinAcquire();
    scope (exit)
        registrySpinRelease();
    return cast(RegFunction[]) registeredFunc;
}

/// Outcome of replaceFunction.
enum ReplaceOutcome : ubyte {
    replaced,
    appended
}

/// Register a tool function. Duplicate names warn and are ignored, first
/// registration wins. Thread-safe.
/// Returns: true when the entry was appended, false when ignored as a duplicate.
bool addFunction(RegFunction f) {
    import llm.tool_call.registry_lock : withRegistryLock;

    bool added;
    withRegistryLock(() {
        if (registeredFunc.canFind!(fd => fd.name == f.name)) {
            logger.warningf("Duplicate tool function '%s' registered, ignoring", f.name);
            return;
        }
        if (!f.nameSnakeCase.empty
            && registeredFunc.canFind!(fd => fd.nameSnakeCase == f.nameSnakeCase)) {
            logger.warningf("Duplicate tool function (snake) '%s' registered, ignoring",
                f.nameSnakeCase);
            return;
        }
        registeredFunc = withEntryAppended(registeredFunc, f);
        added = true;
    });
    return added;
}

/// Remove the entry matching `name` first, then its nameSnakeCase; the first
/// hit wins.
/// Returns: true when an entry was removed, false (no-op) when absent.
bool removeFunction(string name) {
    import llm.tool_call.registry_lock : withRegistryLock;

    bool removed;
    withRegistryLock(() {
        // The same string is also matched against an entry's nameSnakeCase.
        auto idx = findFunctionIndex(name, name);
        if (idx < 0)
            return;
        registeredFunc = withoutEntry(registeredFunc, cast(size_t) idx);
        removed = true;
    });
    return removed;
}

/// Replace the entry matching f.name first, then f.nameSnakeCase, keeping its
/// position; append when absent. Never warns about duplicates.
ReplaceOutcome replaceFunction(RegFunction f) {
    import llm.tool_call.registry_lock : withRegistryLock;

    auto outcome = ReplaceOutcome.appended;
    withRegistryLock(() {
        auto idx = findFunctionIndex(f.name, f.nameSnakeCase);
        if (idx >= 0) {
            registeredFunc = withEntryReplaced(registeredFunc, cast(size_t) idx, f);
            outcome = ReplaceOutcome.replaced;
        } else {
            registeredFunc = withEntryAppended(registeredFunc, f);
        }
    });
    return outcome;
}

// Filter the JSON tool descriptions array using ReFilter. Only tools whose name matches the filter are returned.
// A filter matching nothing must render an empty list: an empty filtered
// array is null, and descAllFunctions must not treat that as "use all".
JSONValue filterToolDescriptions(RegFunction[] funcs, ReFilter filter_) {
    return descAllFunctions(funcs.filter!(a => filter_.match(a.name)).array);
}

private ExecuteFuncResult executeFunc(Context ctx, string name, JSONValue args) nothrow {
    try {
        foreach (func; getFunctions.filter!(a => a.nameSnakeCase == name)) {
            auto rval = func.namedCallback !is null ? func.namedCallback(ctx,
                    name, args) : func.callback(ctx, args);
            logger.tracef("call %s with args %s -> %s", name, args, rval.msg);
            return rval;
        }
        return ExecuteFuncResult(i"error: unknown tool $(name)".text, false);
    } catch (Exception e) {
        try {
            return ExecuteFuncResult(i"error: executing tool '$(name)': $(e.msg)".text, false);
        } catch (Exception e) {
        }
    }
    return ExecuteFuncResult("error: should not happen", false);
}

// If the tool name does not match the filter, returns an error.
ExecuteFuncResult executeFunc(Context ctx, string name, JSONValue args, ReFilter filter_) nothrow {
    try {
        foreach (func; getFunctions.filter!(a => a.nameSnakeCase == name)
                .filter!(a => filter_.match(a.name))) {
            return executeFunc(ctx, name, args);
        }
    } catch (Exception e) {
        return ExecuteFuncResult("error: tool '" ~ name ~ "' is not available to this agent", false);
    }
    return ExecuteFuncResult("error: tool '" ~ name ~ "' is not available to this agent", false);
}

/// The single model-tool description emitter: one tools-array entry in the
/// OpenAI shape ({"type":"function","function":{...}}). A set parametersJson
/// is emitted verbatim as the "parameters" object (the copy shares its payload
/// with the registered schema, so an emitted description must never be edited
/// in place); unset (JSONType.null_) builds the flat RegParam shape.
JSONValue toolDescription(const RegFunction f) @safe pure {
    JSONValue jfunc;
    jfunc["name"] = f.nameSnakeCase;
    jfunc["description"] = f.desc;

    if (f.parametersJson.type != JSONType.null_) {
        jfunc["parameters"] = f.parametersJson;
    } else {
        auto jparams = JSONValue.emptyObject;
        foreach (p; f.params) {
            auto j = JSONValue.emptyObject;
            j["type"] = p.type;
            if (!p.itemsType.empty) {
                auto items = JSONValue.emptyObject;
                items["type"] = p.itemsType;
                j["items"] = items;
            }
            if (!p.desc.empty) {
                j["description"] = p.desc;
            }
            jparams[p.name] = j;
        }
        jfunc["parameters"] = JSONValue.emptyObject;
        jfunc["parameters"]["type"] = "object";
        jfunc["parameters"]["properties"] = jparams;
        jfunc["parameters"]["required"] = JSONValue(f.params
                .filter!(a => a.required)
                .map!(a => a.name)
                .array);
    }

    JSONValue jwrap;
    jwrap["type"] = "function";
    jwrap["function"] = jfunc;
    return jwrap;
}

// Returns: JSON following the OpenAI format
JSONValue descAllFunctions(RegFunction[] funcs) @safe {
    JSONValue[] rval;
    foreach (func; funcs)
        rval ~= toolDescription(func);
    return JSONValue(rval);
}

// Register all functions marked by @Function in the module.
mixin template RegisterLlmFunctions() {
    shared static this() {
        import llm.tool_call : addFunction, RegFunction, Function, toParams, initParams;
        import llm.utility : toSnakeCase;
        import std.array : empty;
        import std.json : JSONValue;
        import std.logger;
        import std.traits : hasUDA, getUDAs, Parameters, isAggregateType;

        mixin("alias TheModule = " ~ __MODULE__ ~ ";");

        static foreach (moduleMemberName; __traits(allMembers, TheModule)) {
            {
                static if (moduleMemberName != "object" && moduleMemberName != "TheModule") {
                    mixin("alias moduleMember = " ~ moduleMemberName ~ ";");
                    static if (is(typeof(moduleMember) == function)
                            && hasUDA!(moduleMember, Function)) {
                        enum funcDesc = getUDAs!(moduleMember, Function)[0].desc;
                        alias FuncParamTypes = Parameters!moduleMember;
                        static assert(FuncParamTypes.length == 2,
                                "Function " ~ __MODULE__ ~ "." ~ moduleMemberName
                                ~ " must take only two arguments where the second is a struct");
                        alias ParamsT = FuncParamTypes[1];
                        static assert(isAggregateType!ParamsT,
                                "Function " ~ __MODULE__ ~ "." ~ moduleMemberName
                                ~ " second parameter must be an aggregate type but is a "
                                ~ ParamsT.stringof);

                        static ExecuteFuncResult funcCallback(Context ctx, JSONValue args) {
                            auto params = initParams!ParamsT(args, toParams!ParamsT);
                            if (params.errorMsg.empty) {
                                return moduleMember(ctx, params.value);
                            }
                            return ExecuteFuncResult(msg: params.errorMsg, success: false);
                        }

                        addFunction(RegFunction(name: moduleMemberName,
                                nameSnakeCase: toSnakeCase(moduleMemberName), desc: funcDesc,
                                params: toParams!ParamsT, callback: &funcCallback));
                    }
                }
            }
        }
    }
}

string baseContextToSpecific(TargetT, string func = __PRETTY_FUNCTION__)() {
    return `auto ctx = cast(` ~ TargetT.stringof ~ `) baseCtx;
    if (ctx is null)
        return ExecuteFuncResult("error: context do not support ` ~ func ~ `", false);
`;
}

RegParam toParam(T)(string name, string desc, bool required) {
    RegParam result;
    result.name = name;
    result.desc = desc;
    result.required = required;

    static if (is(T == string))
        result.type = "string";
    else static if (isIntegral!T || isFloatingPoint!T)
        result.type = "number";
    else static if (is(T == bool))
        result.type = "boolean";
    else static if (is(T == string[])) {
        result.type = "array";
        result.itemsType = "string";
    } else
        static assert(0, "unsupported type " ~ T.stringof);

    return result;
}

auto getJsonValue(T)(JSONValue json) {
    static if (is(T == string))
        return json.str;
    else static if (isIntegral!T)
        return cast(T) json.integer;
    else static if (isFloatingPoint!T)
        return json.floating;
    else static if (is(T == bool))
        return json.boolean;
    else static if (is(T == string[])) {
        string[] result;
        foreach (item; json.array) {
            result ~= item.str;
        }
        return result;
    } else
        static assert(0, "unsupported type " ~ T.stringof);
}

struct InitParams(T) {
    string errorMsg;
    T value;
}

InitParams!ParamsT initParams(ParamsT)(JSONValue json, RegParam[] regParams) {
    import std.algorithm : filter, map;
    import std.conv : text;

    InitParams!ParamsT rval;

    foreach (a; regParams.filter!(a => a.required)) {
        if (a.name !in json) {
            rval.errorMsg = i"error: missing required parameter '$(a.name)'".text;
            return rval;
        }
    }

    bool[string] allFields;
    static foreach (field; __traits(allMembers, ParamsT)) {
        {
            alias FT = typeof(__traits(getMember, rval.value, field));
            allFields[field] = true;
            if (auto v = field in json) {
                try {
                    __traits(getMember, rval.value, field) = getJsonValue!FT(*v);
                } catch (Exception e) {
                    bool success;

                    // The JSON value has the wrong kind for this parameter. Detect the common double-encoding mistake: a string whose content is a JSON-encoded array. Name the fix instead of leaving the caller with a bare type error.
                    static if (is(FT == string[])) {
                        if (v.type == JSONType.string) {
                            // the LLM is retarded and sometimes go into a loop where it keep on passing a JSON array as a string. Try to decode the string. If it succeeds use that.
                            try {
                                __traits(getMember, rval.value, field) = getJsonValue!FT(
                                        parseJSON(v.str));
                                success = true;
                            } catch (Exception e) {
                            }

                            if (!success) {
                                try {
                                    auto inner = parseJSON(v.str);
                                    if (inner.type == JSONType.array) {
                                        rval.errorMsg = i"error: parameter '$(field)' must be an array of strings, but a string was passed that contains JSON-encoded array text ($(
                                                v.str)). Pass a real JSON array instead, e.g. \"$(
                                                field)\": [\"a\", \"b\"]".text;
                                        return rval;
                                    }
                                } catch (Exception) {
                                    // inner string is not JSON; report the generic mismatch below
                                }
                            }
                        }
                    }
                    if (!success) {
                        rval.errorMsg = i"error: wrong parameter type for '$(field)': received $(
                                v.type), expected $(FT.stringof). $(e.msg)".text;
                        return rval;
                    }
                }
            }
        }
    }

    foreach (key; json.object.byKey) {
        if (key !in allFields) {
            rval.errorMsg = i"error: no such parameter '$(key)'".text;
        }
    }

    return rval;
}

RegParam[] toParams(FunctionParamT)() {
    import std.traits : hasUDA, getUDAs;

    RegParam[] rval;
    static foreach (field; FunctionParamT.tupleof) {
        {
            enum name = field.stringof;
            static if (hasUDA!(field, ParamDescription)) {
                enum desc = getUDAs!(field, ParamDescription)[0].value;
            } else {
                enum desc = "";
            }
            enum isOptional = hasUDA!(field, ParamOptional);
            rval ~= toParam!(typeof(field))(name: name, desc: desc, required: !isOptional);
        }
    }

    return rval;
}

private:

shared(RegFunction[]) registeredFunc;

/// Caller must hold the registry mutation lock (withRegistryLock).
/// Index of the entry matching `name` first, then `snakeMatch` against
/// nameSnakeCase; the first hit wins. An empty snakeMatch never matches.
ptrdiff_t findFunctionIndex(string name, string snakeMatch) {
    foreach (i, fd; registeredFunc)
        if (fd.name == name)
            return i;
    if (!snakeMatch.empty)
        foreach (i, fd; registeredFunc)
            if (fd.nameSnakeCase == snakeMatch)
                return i;
    return -1;
}

// Copy-on-write publish helpers: each mutation builds a fresh array and
// assigns registeredFunc; a published buffer is never written again, so
// getFunctions snapshot readers stay lock-free.

shared(RegFunction)[] withEntryAppended(shared(RegFunction)[] src, RegFunction f) {
    auto copy = new RegFunction[src.length + 1];
    copy[0 .. src.length] = cast(RegFunction[]) src;
    copy[$ - 1] = f;
    return cast(shared) copy;
}

shared(RegFunction)[] withEntryReplaced(shared(RegFunction)[] src, size_t idx, RegFunction f) {
    assert(idx < src.length);
    auto copy = new RegFunction[src.length];
    copy[] = cast(RegFunction[]) src;
    copy[idx] = f;
    return cast(shared) copy;
}

shared(RegFunction)[] withoutEntry(shared(RegFunction)[] src, size_t idx) {
    assert(src.length > 0);
    assert(idx < src.length);
    auto copy = new RegFunction[src.length - 1];
    copy[0 .. idx] = cast(RegFunction[]) src[0 .. idx];
    copy[idx .. $] = cast(RegFunction[]) src[idx + 1 .. $];
    return cast(shared) copy;
}
