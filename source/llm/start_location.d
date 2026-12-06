/// Startup start-location preflight: resolve the configured workarea and data
/// directory and refuse to run when a root matches `startLocation.filter`.
///
/// Policy, not parsing: `llm.config` owns the config block and the compiled filter
/// holder, and nothing here re-derives or re-compiles them. The entry points that
/// call it are listed on `checkStartLocation`.
module llm.start_location;

import logger = std.logger;

import my.optional : Optional, hasValue, none, orElse, some;
import my.path : AbsolutePath, Path;

import llm.config : LlmConfig;

/// `realpath` with a null buffer, so glibc allocates the result. `@trusted`
/// because it is C interop on a pointer this function alone owns and frees.
private Optional!string realpathC(string p, out int err) @trusted nothrow {
    import core.stdc.errno : errno;
    import core.stdc.stdlib : free;
    import core.sys.posix.stdlib : realpath;
    import std.string : fromStringz, toStringz;

    err = 0;
    auto r = realpath(toStringz(p), null);
    if (r is null) {
        err = errno;
        return none!string;
    }
    scope (exit)
        free(r);
    return some!string(fromStringz(r).idup);
}

/// Absolute, normalized subject for a configured path. The `AbsolutePath`
/// constructor is not `nothrow`, so a conversion failure becomes `none` with the
/// exception text and the caller refuses (fail-closed). An empty `Path` converts
/// to `""` instead, which `evaluateSubject` skips.
private Optional!AbsolutePath toAbsoluteSubject(Path configured, out string why) @safe nothrow {
    try {
        return some!AbsolutePath(AbsolutePath(configured));
    } catch (Exception e) {
        why = e.msg;
        return none!AbsolutePath;
    }
}

/// Resolve an absolute, normalized subject to its canonical path. An empty subject
/// - representable in `AbsolutePath`, but not a path - is refused with `EINVAL`
/// rather than handed to `realpath`. `ENOENT` / `ENOTDIR` fall back to the nearest
/// existing ancestor plus the lexical remainder; every other errno fails closed.
private Optional!string resolveSubject(AbsolutePath subject, out int failureErr) @safe nothrow {
    import core.stdc.errno : EINVAL, ENOENT, ENOTDIR;
    import std.array : array;
    import std.path : buildPath, pathSplitter;

    failureErr = 0;
    if (subject.empty) {
        failureErr = EINVAL;
        return none!string;
    }
    auto text = subject.toString;
    int err;
    auto direct = realpathC(text, err);
    if (direct.hasValue)
        return direct;
    if (err != ENOENT && err != ENOTDIR) {
        failureErr = err;
        return none!string;
    }

    // the root is the first element, so the loop never tries it as an ancestor
    auto parts = pathSplitter(text).array;
    foreach (removed; 1 .. parts.length) {
        int ancestorErr;
        auto resolvedAncestor = realpathC(buildPath(parts[0 .. $ - removed]), ancestorErr);
        if (resolvedAncestor.hasValue) {
            failureErr = 0;
            const tail = buildPath(parts[$ - removed .. $]);
            return some!string(buildPath(resolvedAncestor.orElse(""), tail));
        }
        if (ancestorErr != ENOENT && ancestorErr != ENOTDIR) {
            failureErr = ancestorErr;
            return none!string;
        }
    }
    failureErr = err;
    return none!string;
}

/// The errno as it appears in the refusal message: the POSIX name for the
/// listed values, the number for anything else.
private string errnoName(int err) @safe pure nothrow {
    import core.stdc.errno : EACCES, EINVAL, ELOOP, ENAMETOOLONG, ENOENT, ENOTDIR, EPERM;

    switch (err) {
    case EACCES:
        return "EACCES";
    case EINVAL:
        return "EINVAL";
    case EPERM:
        return "EPERM";
    case ELOOP:
        return "ELOOP";
    case ENAMETOOLONG:
        return "ENAMETOOLONG";
    case ENOENT:
        return "ENOENT";
    case ENOTDIR:
        return "ENOTDIR";
    default:
        break;
    }
    return decimal(err);
}

/// Decimal rendering for a `@safe nothrow` message builder: `i"$(n)".text` and
/// `to!string(int)` throw inside std.format, so the digits are built by hand.
private string decimal(int v) @safe pure nothrow {
    auto negative = v < 0;
    long n = negative ? -cast(long) v : v;
    char[20] tmp; // wide enough for any 64-bit signed value plus its sign
    size_t i = tmp.length;
    do {
        tmp[--i] = cast(char)('0' + n % 10);
        n /= 10;
    }
    while (n != 0);
    if (negative)
        tmp[--i] = '-';
    return tmp[i .. $].idup;
}

/// One subject: convert, resolve, match. `allows` is injected so the
/// fail-closed branch is testable without a throwing regex.
private Optional!string evaluateSubject(string label, Path configured,
        scope bool delegate(string resolvedPath, out string deniedBy) @safe allows) @safe nothrow {
    if (configured.empty)
        return none!string;

    string why;
    auto absolute = toAbsoluteSubject(configured, why);
    if (!absolute.hasValue)
        return some!string(pathRefusal(label, configured.toString, why));

    int failureErr;
    auto resolved = resolveSubject(absolute.orElse(AbsolutePath.init), failureErr);
    if (!resolved.hasValue)
        return some!string(resolveRefusal(label, configured.toString, errnoName(failureErr)));

    string deniedBy;
    bool ok;
    auto resolvedPath = resolved.orElse("");
    try {
        ok = allows(resolvedPath, deniedBy);
    } catch (Exception e) {
        // A throwing match refuses (fail-closed); the diagnostic is best effort.
        try {
            logger.tracef("startLocation: the filter match threw: %s", e.msg);
        } catch (Exception e) {
        }
        return some!string(forbiddenRefusal(label, resolvedPath, null));
    }
    if (!ok)
        return some!string(forbiddenRefusal(label, resolvedPath, deniedBy));
    return none!string;
}

/// The start-location preflight: `agent` (after the CLI merge) and `mcp` call it
/// once on their final config and exit 1 on a refusal, `rag` runs no check.
/// Params: `conf` - only `workArea`, `dataDir` and the compiled `filterRuntime` are
/// read, never rebuilt there; `trace` - emit the success line, false where stdout is
/// the JSON-RPC channel. Returns: the one-line refusal text, or `none` to run on.
Optional!string checkStartLocation(LlmConfig conf, bool trace = true) @safe nothrow {
    if (!conf.startLocation.filterRuntime.enabled)
        return none!string;

    // Workarea first, then dataDir: deterministic when both are forbidden.
    auto workareaRefusal = evaluateSubject("workarea", conf.workArea,
            &conf.startLocation.filterRuntime.allows);
    if (workareaRefusal.hasValue)
        return workareaRefusal;
    auto dataDirRefusal = evaluateSubject("dataDir", conf.dataDir,
            &conf.startLocation.filterRuntime.allows);
    if (dataDirRefusal.hasValue)
        return dataDirRefusal;

    if (!trace)
        return none!string;
    try {
        logger.tracef("startLocation: allowed (workarea=%s, dataDir=%s)",
                conf.workArea, conf.dataDir);
    } catch (Exception) {
        // The logging call is the failing one here, so there is nothing left to
        // report it with; the decision above is already made.
    }
    return none!string;
}

/// Report a refusal at error level (stderr; `mcp --stdio` owns stdout) and
/// answer whether the caller must abort. The single owner of the level and the
/// text, so the entry points cannot drift apart.
///
/// Returns: true when `refusal` holds a message, false otherwise.
bool reportStartLocationRefusal(Optional!string refusal) @safe nothrow {
    if (!refusal.hasValue)
        return false;
    try {
        logger.error(refusal.orElse(""));
    } catch (Exception e) {
        try {
            logger.tracef("startLocation: failed to log the refusal: %s", e.msg);
        } catch (Exception e) {
        }
    }
    return true;
}

/// The forbidden-root text, one line of ASCII. An empty `deniedBy` (the match
/// threw, so no single rule refused) renders the bare `startLocation.filter`.
/// The level word is not part of it: the logger renders `level: message`, so
/// stderr shows `error: <this>`.
private string forbiddenRefusal(string label, string resolvedPath, string deniedBy) @safe nothrow {
    auto rule = deniedBy.length == 0 ? "startLocation.filter" : "startLocation.filter." ~ deniedBy;
    return label ~ " '" ~ resolvedPath ~ "' is forbidden (" ~ rule ~ "). Refusing to start.";
}

/// The resolution-failed text: `reason` is an errno name or number.
private string resolveRefusal(string label, string configuredPath, string reason) @safe nothrow {
    return label ~ " '" ~ configuredPath
        ~ "' cannot be resolved (startLocation.realpath: " ~ reason ~ "). Refusing to start.";
}

/// The conversion-failed text: `reason` is the `AbsolutePath` rejection. A net
/// rather than a path a user can walk into - `my.path` only throws for a relative,
/// non-empty subject when `getcwd` itself fails, so no documented error message
/// should present this branch as reachable.
private string pathRefusal(string label, string configuredPath, string reason) @safe nothrow {
    return label ~ " '" ~ configuredPath
        ~ "' cannot be resolved (startLocation.path: " ~ reason ~ "). Refusing to start.";
}

@("an existing directory and the root resolve to their canonical path") unittest {
    import std.file : exists;
    import std.path : isAbsolute;

    import llm.test_util : testArea;

    int err;
    auto root = resolveSubject(AbsolutePath("/"), err);
    assert(root.hasValue, "the root must resolve");
    assert(root.orElse("") == "/", root.orElse(""));
    assert(err == 0, "a successful resolution must not report an errno");

    // The fixture's own path may itself contain a symlink (the test root is
    // built from the CWD), so only the canonical-path properties are asserted.
    auto area = testArea("start_location_resolve_existing");
    scope (exit)
        area.cleanup();
    auto resolved = resolveSubject(area, err);
    assert(resolved.hasValue, "an existing directory must resolve");
    assert(err == 0, "a successful resolution must not report an errno");
    assert(resolved.orElse("").isAbsolute, resolved.orElse(""));
    assert(resolved.orElse("").exists, "an existing subject must resolve to an existing path");
    auto again = resolveSubject(AbsolutePath(resolved.orElse("")), err);
    assert(again.orElse("") == resolved.orElse(""),
            "resolving a canonical path must return it unchanged");
}

@("a not-yet-created tail resolves to the nearest existing ancestor plus the remainder") unittest {
    import std.path : buildPath;

    import llm.test_util : testArea;

    auto area = testArea("start_location_resolve_missing_tail");
    scope (exit)
        area.cleanup();

    int err;
    auto canonicalArea = resolveSubject(area, err).orElse("");
    auto resolved = resolveSubject(AbsolutePath(buildPath(area.toString, "nope/deeper")), err);
    assert(resolved.hasValue, "a missing tail under an existing ancestor must resolve");
    assert(resolved.orElse("") == buildPath(canonicalArea, "nope/deeper"), resolved.orElse(""));
    assert(err == 0, "the ancestor fallback is not a failure");
}

@("a trailing slash and dot segments normalize before resolution") unittest {
    import std.path : buildPath;

    import llm.test_util : testArea;

    auto area = testArea("start_location_resolve_normalize");
    scope (exit)
        area.cleanup();

    int err;
    auto canonicalArea = resolveSubject(area, err).orElse("");
    auto trailing = resolveSubject(AbsolutePath(area.toString ~ "/"), err);
    assert(trailing.orElse("") == canonicalArea, trailing.orElse(""));

    auto dotted = resolveSubject(AbsolutePath(area.toString ~ "/x/../y"), err);
    assert(dotted.orElse("") == buildPath(canonicalArea, "y"), dotted.orElse(""));
}

@("an empty subject is refused with EINVAL") unittest {
    int err;
    auto empty = resolveSubject(AbsolutePath(""), err);
    assert(!empty.hasValue, "an empty subject must not resolve");
    assert(errnoName(err) == "EINVAL", errnoName(err));
}

@("a symlinked root resolves to its target") unittest {
    import std.file : mkdir, symlink;
    import std.path : buildPath;

    import llm.test_util : testArea;

    auto area = testArea("start_location_resolve_symlink");
    scope (exit)
        area.cleanup();

    auto target = buildPath(area.toString, "real");
    mkdir(target);
    auto link = buildPath(area.toString, "link");
    symlink(target, link);

    int targetErr;
    int linkErr;
    auto resolvedTarget = resolveSubject(AbsolutePath(target), targetErr);
    auto resolvedLink = resolveSubject(AbsolutePath(link), linkErr);
    assert(resolvedTarget.hasValue && resolvedLink.hasValue,
            "both the target and the link must resolve");
    assert(resolvedLink.orElse("") == resolvedTarget.orElse(""),
            resolvedLink.orElse("") ~ " != " ~ resolvedTarget.orElse(""));
    assert(resolvedLink.orElse("") != link,
            "the link must resolve to its target, not to its own name");
}

@("a symlink loop refuses and reports ELOOP") unittest {
    import std.file : symlink;
    import std.path : buildPath;

    import llm.test_util : testArea;

    auto area = testArea("start_location_resolve_eloop");
    scope (exit)
        area.cleanup();

    auto first = buildPath(area.toString, "loopA");
    auto second = buildPath(area.toString, "loopB");
    symlink(second, first);
    symlink(first, second);

    int err;
    auto resolved = resolveSubject(AbsolutePath(first), err);
    assert(!resolved.hasValue, "a symlink loop must not resolve");
    assert(errnoName(err) == "ELOOP", errnoName(err));
}

@("an unreadable parent refuses and reports EACCES") unittest {
    import core.sys.posix.sys.stat : chmod;
    import core.sys.posix.unistd : getuid;
    import std.conv : octal;
    import std.file : mkdir;
    import std.path : buildPath;
    import std.string : toStringz;

    import llm.test_util : testArea;

    if (getuid() == 0)
        return; // root ignores the mode bits, so the lookup succeeds

    auto area = testArea("start_location_resolve_eacces");
    scope (exit)
        area.cleanup();

    auto blocked = buildPath(area.toString, "blocked");
    mkdir(blocked);
    chmod(toStringz(blocked), 0u);
    scope (exit)
        chmod(toStringz(blocked), octal!755);

    int err;
    auto resolved = resolveSubject(AbsolutePath(buildPath(blocked, "sub")), err);
    assert(!resolved.hasValue, "an unreadable component must not resolve");
    assert(errnoName(err) == "EACCES", errnoName(err));
}

@("an errno without a POSIX name renders as its number") unittest {
    assert(errnoName(9999) == "9999", errnoName(9999));
}

@("a tilde and a relative configured path are expanded before resolution") unittest {
    import std.algorithm.searching : startsWith;

    string why;
    auto home = toAbsoluteSubject(Path("~/"), why);
    assert(home.hasValue, why);
    assert(home.orElse(AbsolutePath.init).toString.startsWith("/"),
            home.orElse(AbsolutePath.init).toString);
    assert(!home.orElse(AbsolutePath.init).toString.startsWith("~"),
            home.orElse(AbsolutePath.init).toString);

    auto relative = toAbsoluteSubject(Path("./rel"), why);
    assert(relative.hasValue, why);
    assert(relative.orElse(AbsolutePath.init).toString == AbsolutePath("./rel")
            .toString, relative.orElse(AbsolutePath.init).toString);
}

version (unittest) {
    import llm.config : CategoryFilter, PathCategory, ToolLimits,
        buildFilesystemFilterRuntime, buildStartLocationFilterRuntime, readConfig;

    /// A minimal config carrying `filter` plus its compiled runtime holder -
    /// the only two pieces the preflight reads.
    private LlmConfig startConf(Path workArea, Path dataDir, string[] include, string[] exclude) {
        LlmConfig conf;
        conf.workArea = workArea;
        conf.dataDir = dataDir;
        conf.startLocation.filter = CategoryFilter(include, exclude);
        conf.startLocation.filterRuntime = buildStartLocationFilterRuntime(conf.startLocation);
        return conf;
    }
}

@("a disabled holder runs without touching any path") unittest {
    auto conf = startConf(Path("/nope/no-such-workarea"), Path("/nope/no-such-datadir"), [
    ], []);
    assert(!checkStartLocation(conf).hasValue, "an unconfigured filter must let the process run");
}

@("the root as workarea is refused with the exact message") unittest {
    auto conf = startConf(Path("/"), Path("/"), [], ["^/$"]);
    auto refusal = checkStartLocation(conf);
    assert(refusal.hasValue, "the root as workarea must refuse");
    assert(refusal.orElse("") == "workarea '/' is forbidden (startLocation.filter.exclude[0]). Refusing to start.",
            refusal.orElse(""));
}

@("dataDir is refused with its own label") unittest {
    import llm.test_util : testArea;

    auto area = testArea("start_location_data_dir_label");
    scope (exit)
        area.cleanup();

    auto conf = startConf(area.workArea, Path("/"), [], ["^/$"]);
    auto refusal = checkStartLocation(conf);
    assert(refusal.hasValue, "a forbidden dataDir must refuse");
    assert(refusal.orElse("") == "dataDir '/' is forbidden (startLocation.filter.exclude[0]). Refusing to start.",
            refusal.orElse(""));
}

@("both subjects forbidden yields the workarea message only") unittest {
    import std.string : indexOf;

    // Two distinct forbidden roots, so only the workarea-first order can pick
    // the message (equal subjects are the separate case pinned further down).
    auto conf = startConf(Path("/foo"), Path("/bar"), [], ["^/foo$", "^/bar$"]);
    auto refusal = checkStartLocation(conf);
    assert(refusal.hasValue, "two forbidden subjects must refuse");
    assert(refusal.orElse("") == "workarea '/foo' is forbidden (startLocation.filter.exclude[0]). Refusing to start.",
            refusal.orElse(""));
    assert(refusal.orElse("").indexOf("dataDir") == -1,
            "only the first refusal may be reported: " ~ refusal.orElse(""));
}

@("include only: a matching root runs, a non-matching root names the include rule") unittest {
    auto allowed = startConf(Path("/"), Path("/"), ["^/$"], []);
    assert(!checkStartLocation(allowed).hasValue, "a root inside the include set must run");

    auto refused = startConf(Path("/"), Path("/"), ["^/foo$"], []);
    auto refusal = checkStartLocation(refused);
    assert(refusal.hasValue, "a root outside the include set must refuse");
    assert(refusal.orElse("") == "workarea '/' is forbidden (startLocation.filter.include). Refusing to start.",
            refusal.orElse(""));
}

@("the shipped anchored example refuses the root and allows a lookalike") unittest {
    auto refused = startConf(Path("/foo"), Path("/"), [], ["^/foo$"]);
    auto refusal = checkStartLocation(refused);
    assert(refusal.hasValue, "/foo must be refused");
    assert(refusal.orElse("") == "workarea '/foo' is forbidden (startLocation.filter.exclude[0]). Refusing to start.",
            refusal.orElse(""));

    auto allowed = startConf(Path("/foobar"), Path("/"), [], ["^/foo$"]);
    assert(!checkStartLocation(allowed).hasValue,
            "the anchored pattern must not match the lookalike /foobar");
}

@("an empty configured subject is skipped, not replaced by the CWD") unittest {
    bool called;

    auto refusal = evaluateSubject("workarea", Path(""), (string resolvedPath,
            out string deniedBy) @safe { called = true; return false; });
    assert(!refusal.hasValue, "an empty subject must not refuse");
    assert(!called, "an empty subject must never reach the filter");
}

@("a not-yet-created workarea matches its ancestor plus remainder") unittest {
    import std.string : indexOf;

    import llm.test_util : testArea;

    auto area = testArea("start_location_missing_workarea");
    scope (exit)
        area.cleanup();

    auto conf = startConf(area.workArea ~ "nope/deeper", Path("/"), [], [""]);
    auto refusal = checkStartLocation(conf);
    assert(refusal.hasValue, "an exclude-all filter must refuse the workarea");
    assert(refusal.orElse("").indexOf("nope/deeper") != -1,
            "the message must quote the fallback path: " ~ refusal.orElse(""));
    assert(refusal.orElse("").indexOf("cannot be resolved") == -1,
            "the ancestor fallback is not a resolution failure: " ~ refusal.orElse(""));
}

@("a symlinked workarea is matched under its resolved target") unittest {
    import std.file : mkdir, symlink;
    import std.string : indexOf;

    import llm.test_util : testArea;

    auto area = testArea("start_location_symlink_workarea");
    scope (exit)
        area.cleanup();

    auto target = area.workArea ~ "real";
    mkdir(target.toString);
    auto link = area.workArea ~ "link";
    symlink(target.toString, link.toString);

    auto conf = startConf(link, Path("/"), [], [""]);
    auto refusal = checkStartLocation(conf);
    assert(refusal.hasValue, "an exclude-all filter must refuse the workarea");

    int err;
    auto resolvedTarget = resolveSubject(AbsolutePath(target.toString), err).orElse("");
    assert(resolvedTarget.length != 0, "the symlink target must resolve");
    assert(refusal.orElse("").indexOf(resolvedTarget) != -1,
            "the message must quote the resolved target: " ~ refusal.orElse(""));
    assert(refusal.orElse("").indexOf(link.toString) == -1,
            "the message must not quote the unresolved link: " ~ refusal.orElse(""));
}

@("a dangling symlink root is matched under its own name") unittest {
    import std.file : symlink;
    import std.path : baseName;
    import std.string : indexOf, split;

    import llm.test_util : testArea;

    auto area = testArea("start_location_dead_link");
    scope (exit)
        area.cleanup();

    // The target never existed, so realpath reports ENOENT and reveals nothing
    // about the link; the ancestor fallback matches the link's own name.
    auto link = (area.workArea ~ "deadroot").toString;
    symlink((area.workArea ~ "phantom").toString, link);

    int err;
    auto expected = resolveSubject(AbsolutePath(link), err).orElse("");
    assert(err == 0, "a successful resolution must not report an errno");
    assert(baseName(expected) == "deadroot",
            "a dangling link resolves to ancestor plus its own name: " ~ expected);

    auto refusal = checkStartLocation(startConf(Path(link), Path("/"), [], [""]));
    assert(refusal.hasValue, "a dangling symlink root must still be refused by a deny-all rule");

    auto message = refusal.orElse("");
    auto quoted = split(message, "'");
    assert(quoted.length >= 3, message);
    assert(quoted[1] == expected, "the link is matched under its own name: " ~ message);
    assert(message.indexOf("phantom") == -1, "the dead target must not appear: " ~ message);
}

@("the decision follows the filesystem state at call time") unittest {
    import std.file : mkdirRecurse, symlink;
    import std.string : indexOf;

    import llm.test_util : testArea;

    auto area = testArea("start_location_no_cache");
    scope (exit)
        area.cleanup();

    auto forbidden = (area.workArea ~ "forbidden").toString;
    mkdirRecurse(forbidden);
    int err;
    auto canonicalForbidden = resolveSubject(AbsolutePath(forbidden), err).orElse("");
    assert(canonicalForbidden.length != 0, "the forbidden root must resolve");
    assert(err == 0, "a successful resolution must not report an errno");

    // The subject does not exist yet, so it is matched lexically and the rule for
    // the forbidden root cannot fire.
    auto subject = (area.workArea ~ "subject").toString;
    auto conf = startConf(Path(subject), Path("/"), [], ["/forbidden$"]);
    assert(!checkStartLocation(conf).hasValue,
            "a not-yet-created subject is not the forbidden root");

    // Same config value, later tree: the check is not memoized, so a later call is
    // a pure function of the tree at call time and sees the link.
    symlink(forbidden, subject);
    auto refusal = checkStartLocation(conf);
    assert(refusal.hasValue, "a link to the forbidden root is refused when the check runs");
    assert(refusal.orElse("").indexOf(canonicalForbidden) != -1,
            "the resolved target is quoted: " ~ refusal.orElse(""));
}

@("an unresolvable workarea refuses with the errno name") unittest {
    import std.file : symlink;
    import std.string : indexOf;

    import llm.test_util : testArea;

    auto area = testArea("start_location_unresolvable_workarea");
    scope (exit)
        area.cleanup();

    auto first = area.workArea ~ "loopA";
    auto second = area.workArea ~ "loopB";
    symlink(second.toString, first.toString);
    symlink(first.toString, second.toString);

    auto conf = startConf(first, Path("/"), [], ["^/$"]);
    auto refusal = checkStartLocation(conf);
    assert(refusal.hasValue, "a symlink loop must refuse");
    assert(refusal.orElse("")
            .indexOf("cannot be resolved (startLocation.realpath: ELOOP)") != -1,
            refusal.orElse(""));
}

@("a throwing predicate refuses instead of allowing") unittest {
    import std.string : indexOf;

    import llm.test_util : testArea;

    // A nested (context-taking) function: `&throwing` must be a delegate, and a
    // delegate literal that only throws infers void.
    bool throwing(string resolvedPath, out string deniedBy) @safe {
        throw new Exception("the filter match threw");
    }

    auto area = testArea("start_location_throwing_predicate");
    scope (exit)
        area.cleanup();

    auto refusal = evaluateSubject("workarea", area.workArea, &throwing);
    assert(refusal.hasValue, "a throwing match must refuse");
    assert(refusal.orElse("").indexOf("(startLocation.filter)") != -1, refusal.orElse(""));
}

@("equal workarea and dataDir are refused once") unittest {
    import std.algorithm.searching : startsWith;
    import std.string : indexOf;

    auto conf = startConf(Path("/"), Path("/"), [], ["^/$"]);
    auto refusal = checkStartLocation(conf);
    assert(refusal.hasValue, "the same forbidden path in both subjects must refuse");
    assert(refusal.orElse("").startsWith("workarea '/"), refusal.orElse(""));
    assert(refusal.orElse("").indexOf("dataDir") == -1,
            "equal subjects report one message: " ~ refusal.orElse(""));

    // An equal pair is allowed, so the same path passes when it is not forbidden:
    // the subject is evaluated twice, not rejected as ambiguous.
    auto allowed = startConf(Path("/"), Path("/"), ["^/$"], []);
    assert(!checkStartLocation(allowed).hasValue, "an equal, allowed pair must run");
}

@("the quiet form decides the same way and stays silent on success") unittest {
    auto refused = startConf(Path("/"), Path("/"), [], ["^/$"]);
    auto refusal = checkStartLocation(refused, trace: false);
    assert(refusal.hasValue, "trace: false must not weaken the check");
    assert(refusal.orElse("") == "workarea '/' is forbidden (startLocation.filter.exclude[0]). Refusing to start.",
            refusal.orElse(""));

    auto allowed = startConf(Path("/"), Path("/"), ["^/$"], []);
    assert(!checkStartLocation(allowed, trace: false).hasValue,
            "the quiet form must not refuse an allowed root");
}

@("the reporter answers whether the caller must abort") unittest {
    assert(!reportStartLocationRefusal(none!string), "no refusal must not abort");

    auto refusal = some!string(
            "workarea '/x' is forbidden (startLocation.filter). Refusing to start.");
    assert(reportStartLocationRefusal(refusal), "a refusal must abort the process");
}

@("a startLocation block leaves an absent toolLimits.filesystem at allow-all") unittest {
    import std.file : mkdirRecurse;
    import std.stdio : File;
    import std.string : indexOf;

    import llm.test_util : testArea;

    // The production attach point: readConfig compiles the per-call holder from
    // toolLimits alone, so a startLocation block cannot switch it on.
    auto area = testArea("start_location_independence");
    scope (exit)
        area.cleanup();

    auto workArea = (area.workArea ~ "independence").toString;
    mkdirRecurse(workArea);
    auto configFile = (area.workArea ~ "test.yaml").toString;
    File(configFile, "w").write("workArea: " ~ workArea ~ `
startLocation:
  filter:
    exclude: ['/independence$']
codeModels:
  - modelName: test
    display: test42
    server:
      url: http://localhost:8080
`);

    auto conf = readConfig(Path(configFile), silent: true, noCwdConfig: true,
            trustedConfig: false, includeSystemConfig: false);

    assert(conf.startLocation.filterRuntime.enabled,
            "readConfig must attach the compiled start-location holder");
    assert(!conf.toolLimits.filesystemFilterRuntime.enabled,
            "a startLocation block must not switch on the per-call filter");
    assert(conf.toolLimits.filesystemFilterRuntime.allows(PathCategory.read, AbsolutePath(workArea)),
            "the absent toolLimits.filesystem still allows the start-forbidden root");
    assert(conf.toolLimits.filesystemFilterRuntime.allows(PathCategory.write,
            AbsolutePath(workArea)), "writes to the start-forbidden root are allowed per call");

    auto refusal = checkStartLocation(conf);
    assert(refusal.hasValue, "the startup rule refuses that same root");
    assert(refusal.orElse("").indexOf("startLocation.filter.exclude[0]") != -1, refusal.orElse(""));
}

@("the startup check allows while the per-call filter denies everything") unittest {
    // A deny-all per-call filter must not turn the startup check into a refusal,
    // and the startup rules must not relax the per-call filter.
    ToolLimits limits;
    limits.filesystem.read = CategoryFilter([], [""]); // the deny-all idiom
    limits.filesystem.write = CategoryFilter([], [""]);
    limits.filesystemFilterRuntime = buildFilesystemFilterRuntime(limits);

    auto conf = startConf(Path("/"), Path("/"), [], ["^/forbidden$"]);
    conf.toolLimits = limits;

    assert(!checkStartLocation(conf).hasValue,
            "the startup check must never consult toolLimits.filesystem");
    assert(!conf.toolLimits.filesystemFilterRuntime.allows(PathCategory.read,
            AbsolutePath("/anything")), "the per-call filter still denies every read");
    assert(!conf.toolLimits.filesystemFilterRuntime.allows(PathCategory.write,
            AbsolutePath("/anything")), "the per-call filter still denies every write");
}

@("the startup check refuses while the per-call filter allows everything") unittest {
    import std.string : indexOf;

    // The refusal comes from the startup rules alone, and it names no other
    // mechanism.
    ToolLimits limits;
    limits.filesystemFilterRuntime = buildFilesystemFilterRuntime(limits);

    auto conf = startConf(Path("/"), Path("/"), [], ["^/$"]);
    conf.toolLimits = limits;

    auto refusal = checkStartLocation(conf);
    assert(refusal.hasValue, "the startup check refuses on its own rules");
    assert(refusal.orElse("").indexOf("startLocation.filter.exclude[0]") != -1,
            "the refusal names the start-location key: " ~ refusal.orElse(""));
    assert(refusal.orElse("").indexOf("toolLimits") == -1,
            "the two mechanisms share no error text: " ~ refusal.orElse(""));
    assert(conf.toolLimits.filesystemFilterRuntime.allows(PathCategory.read,
            AbsolutePath("/")), "the per-call filter still allows every read");
    assert(conf.toolLimits.filesystemFilterRuntime.allows(PathCategory.write,
            AbsolutePath("/")), "the per-call filter still allows every write");
}
