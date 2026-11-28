module llm.tool_call.io;

import logger = std.logger;
import std.algorithm : map, filter, startsWith, count, joiner, endsWith, splitter, min;
import std.array : empty, appender, array, join;
import std.conv : to, text;
import std.exception : enforce;
import std.file : readText, exists, mkdirRecurse, remove, dirEntries, SpanMode;
import std.json : JSONValue, parseJSON, JSONOptions, JSONType;
import std.path : relativePath;
import std.process : execute;
import std.range : enumerate;
import std.regex : Regex, regex;
import std.stdio : File;
import std.string : splitLines, indexOf, strip, split, replace, toLower, chomp;
import std.sumtype : match;

import my.path : AbsolutePath;

import llm.config : ToolLimits;
import llm.tool_call : Context;

interface FileContext : Context {
    bool isPathInsideWorkArea(AbsolutePath path);
    AbsolutePath workArea();
    ToolLimits getToolLimits();

    /// Session-scoped file dirtiness tracking: editFile/writeFile
    /// call markDirty(path) on success (non-dryRun); readFile calls observe
    /// on success. A byLine edit on a dirty path fails loudly, forcing a
    /// re-read first. State is bounded: oldest clean entries are evicted,
    /// dirty entries are never evicted.
    void markDirty(AbsolutePath path);
    void observe(AbsolutePath path);
    bool isDirty(AbsolutePath path);
    /// Content hash at last observation; -1 when never observed (the
    /// best-effort staleness cross-check skips such paths).
    long observedHash(AbsolutePath path);
}

mixin template FileDirtyTracking() {
    import logger = std.logger;
    import llm.utility : computeContentHash;
    import llm.tool_call.io : sanitizeLogPath;

    private {
        long[AbsolutePath] dirtyHash; // computeContentHash at last observation
        bool[AbsolutePath] dirty; // dirtied since last observation
        AbsolutePath[] dirtyOrder; // insertion order, for clean-entry eviction
        bool[AbsolutePath] inOrder; // dirtyOrder membership (no duplicates)
    }

    private void update(AbsolutePath path) {
        import std.file : readText;

        try {
            dirtyHash[path] = computeContentHash(readText(path.toString));
        } catch (Exception e) {
            // The file may have vanished mid-session; keep the dirty flag but
            // no snapshot — the best-effort cross-check skips paths without
            // one.
            dirtyHash.remove(path);
            logger.tracef("read failed for %s: %s", sanitizeLogPath(path.toString), e.msg);
        }
        if (path !in inOrder) {
            inOrder[path] = true;
            dirtyOrder ~= path;
        }
    }

    override void markDirty(AbsolutePath path) {
        update(path);
        dirty[path] = true;
        maybeEvictDirtyEntries;
    }

    override void observe(AbsolutePath path) {
        update(path);
        dirty.remove(path);
        maybeEvictDirtyEntries;
    }

    override bool isDirty(AbsolutePath path) {
        return (path in dirty) !is null;
    }

    override long observedHash(AbsolutePath path) {
        auto p = path in dirtyHash;
        return p ? *p : -1;
    }

    /// Bounded state: evict the oldest CLEAN entries only - a dirty entry is
    /// never evicted (that would re-enable stale byLine targeting).
    private void maybeEvictDirtyEntries() {
        import std.algorithm : countUntil;

        enum maxTrackedFiles = 256;

        if (dirtyOrder.length < maxTrackedFiles)
            return;

        // TODO: use a map with time instead of the order array, making
        // eviction O(1). Also evict a few extra entries so a full cache does
        // not need eviction on every operation.
        while (dirtyOrder.length > (maxTrackedFiles - 10)) {
            auto idx = dirtyOrder.countUntil!(p => (p in dirty) is null);
            if (idx == -1)
                return; // every tracked entry is dirty: keep them all
            const victim = dirtyOrder[idx];
            foreach (i; idx .. dirtyOrder.length - 1)
                dirtyOrder[i] = dirtyOrder[i + 1];
            dirtyOrder = dirtyOrder[0 .. $ - 1];
            dirtyHash.remove(victim);
            inOrder.remove(victim);
        }
    }
}

/// Sanitize a path parameter for log output: never log absolute paths or
/// parent-traversal segments, only the workarea-relative form.
string sanitizeLogPath(string path) @safe {
    import std.algorithm : among;
    import std.path : pathSplitter, dirSeparator;

    if (path.empty)
        return "(workarea)";
    const norm = path.pathSplitter.filter!(a => !a.among(".", "..", "/")).join(dirSeparator);
    return norm.empty ? "(workarea)" : norm;
}

/// True when the file's last byte is '\n'. Used to preserve trailing-newline
/// state across edits and to make dryRun previews byte-accurate.
bool fileEndsWithNewline(string path) {
    import std.file : read;

    auto data = cast(ubyte[]) read(path);
    return data.length > 0 && data[$ - 1] == '\n';
}

void writeLines(AbsolutePath path, string[] lines, bool lastLineNoNewline = false) {
    auto f = File(path.toString, "w");
    foreach (i, line; lines) {
        if (lastLineNoNewline && i == lines.length - 1)
            f.write(line);
        else
            f.writeln(line);
    }
}

/// Edit mode for the file-editing tools: replace, remove, append,
/// insert_before, insert_after.
enum EditMode {
    replace,
    remove,
    append,
    insert_before,
    insert_after
}

/// Expected failure categories for the file-editing tools.
/// Invalid path/mode failures have separate pre-dispatch results.
/// Generic exceptions use "other".
enum EditErrorKind {
    fragmentGuard,
    autoCountRequired,
    ambiguousTargeting,
    missingTargeting,
    staleBylineTarget,
    searchNotFound,
    matchIndexOutOfBounds,
    rangeOutOfBounds,
    invalidParameter
}

/// Expected user-facing edit failure with a stable category fixed at the throw origin.
/// Programmer-contract, I/O, and runtime failures retain plain Exception.
final class EditException : Exception {
    const EditErrorKind kind;

    /// Params:
    ///     kind = stable failure category.
    ///     msg = message forwarded unchanged to Exception.
    this(EditErrorKind kind, string msg, string file = __FILE__, size_t line = __LINE__) @safe {
        super(msg, file, line);
        this.kind = kind;
    }
}

/// Map a failure kind to its stable structured-log token.
/// The final switch requires every enum member to have an explicit mapping.
string editErrorKindToken(EditErrorKind kind) @safe pure {
    final switch (kind) {
    case EditErrorKind.fragmentGuard:
        return "fragment_guard";
    case EditErrorKind.autoCountRequired:
        return "auto_count_required";
    case EditErrorKind.ambiguousTargeting:
        return "ambiguous_targeting";
    case EditErrorKind.missingTargeting:
        return "missing_targeting";
    case EditErrorKind.staleBylineTarget:
        return "stale_byline_target";
    case EditErrorKind.searchNotFound:
        return "search_not_found";
    case EditErrorKind.matchIndexOutOfBounds:
        return "match_index_oob";
    case EditErrorKind.rangeOutOfBounds:
        return "range_oob";
    case EditErrorKind.invalidParameter:
        return "invalid_parameter";
    }
}

/**
 * Parse a mode string into an EditMode enum value.
 * Accepts both kebab-case (e.g. "insert-before").
 * Normalizes input by removing hyphens and converting to lowercase before matching.
 * Throws on invalid mode.
 */
EditMode parseEditMode(string modeStr) @safe {
    try {
        return replace(modeStr, "-", "_").toLower.to!EditMode;
    } catch (Exception e) {
        logger.info(e.msg);
    }
    throw new Exception("Invalid edit mode '" ~ modeStr
            ~ "'. Valid modes: replace, remove, append, insert_before, insert_after");
}
