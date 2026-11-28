module llm.tool_call.io.tests;

version (unittest) {
    import std.file : readText, mkdirRecurse;
    import std.stdio : File;
    import std.conv : to;
    import std.algorithm : canFind, startsWith;
    import std.array : empty, join;
    import std.json : parseJSON, JSONType, JSONValue, JSONOptions;
    import std.string : splitLines;
    import std.typecons : Nullable;

    import my.path : AbsolutePath;

    import llm.config : VisionModelConfig, ToolLimits, PathCategory,
        FilesystemLimits, buildFilesystemFilterRuntime;
    import llm.test_util : TestArea, testArea;
    import std.regex : Regex;
    import llm.tool_call.io.grep : NativeGrepOps, NativeGrepRequest, NativeGrepRequestPlan,
        compileNativeGrepRequest, defaultNativeGrepOps, runNativeGrep, runNativeGrepWithOps;
    import llm.tool_call.io.diff;
    import llm.tool_call.io.search;
    import llm.tool_call.io.diagnostic;
    import llm.tool_call.io.edit_engine;
    import llm.tool_call.io.edit_dispatch;
    import llm.tool_call.io.edit_tool;
    import llm.tool_call.io.functions;
    import llm.tool_call.io;

    // Mock FileContext for integration tests
    class TestFileContext : FileContext {
        TestArea area;
        ToolLimits limits_;

        this(TestArea area) {
            this.area = area;
            limits_ = ToolLimits();
        }

        /// Install a configured ToolLimits. Callers that set
        /// `limits.filesystem.*` must follow with
        /// `tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);`
        /// so the compiled holder matches the raw patterns.
        void setFilesystemFilter(ToolLimits limits) {
            limits_ = limits;
        }

        void teardown() {
            area.cleanup();
        }

        override bool isPathInsideWorkArea(AbsolutePath path) {
            auto p = path.toString;
            auto w = area.workArea.toString;
            return p.startsWith(w) && (p.length == w.length || p[w.length] == '/');
        }

        override AbsolutePath workArea() {
            return area.workArea;
        }

        override ToolLimits getToolLimits() {
            return limits_;
        }

        mixin FileDirtyTracking;
    }

    void createTestFile(TestFileContext ctx, string relativePath, string content) {
        assert(!relativePath.startsWith("/"), "relativePath must not be absolute: " ~ relativePath);
        auto fullPath = (ctx.workArea ~ relativePath).AbsolutePath;
        mkdirRecurse(fullPath.dirName.toString);
        auto f = File(fullPath.toString, "w");
        f.write(content);
    }

    string readTestFile(TestFileContext ctx, string relativePath) {
        auto fullPath = (ctx.workArea ~ relativePath).AbsolutePath;
        return readText(fullPath.toString);
    }

    TestFileContext makeTestContext(string testName, string file = __FILE__, uint line = __LINE__) {
        return new TestFileContext(testArea(testName, file, line));
    }

    /// Build a valid facade-test plan while keeping display roots caller-relative.
    private NativeGrepRequestPlan nativeGrepFacadePlan(string pattern, long maxResults,
            bool recursive = true, string glob = "*", string requestedPath = ".") {
        NativeGrepRequest request;
        request.path = requestedPath;
        request.pattern = pattern;
        request.maxResults = maxResults;
        request.recursive = recursive;
        request.glob = glob;
        auto compiled = compileNativeGrepRequest(request);
        assert(compiled.valid, compiled.error);
        return compiled.plan;
    }

    /// Count default native grep operations for facade tests.
    /// Individual delegates can be replaced to inject failures.
    private struct NativeGrepFacadeSpies {
        NativeGrepOps defaults;
        NativeGrepOps spy;
        string[] enumerated;
        string[] opened;
        size_t readCalls;
        size_t matcherCalls;
        size_t closes;
    }

    private void buildNativeGrepFacadeSpies(ref NativeGrepFacadeSpies s) {
        import std.regex : Regex;

        s.defaults = defaultNativeGrepOps();
        s.spy.enumerate = (string p) {
            s.enumerated ~= p;
            return s.defaults.enumerate(p);
        };
        s.spy.open = (string p) { s.opened ~= p; return s.defaults.open(p); };
        s.spy.read = (ref File f, ubyte[] b) {
            ++s.readCalls;
            return s.defaults.read(f, b);
        };
        s.spy.close = (ref File f) { ++s.closes; s.defaults.close(f); };
        s.spy.matches = (string line, ref Regex!char pattern) {
            ++s.matcherCalls;
            return s.defaults.matches(line, pattern);
        };
    }
}

@("parseEditMode parses mode names case-insensitively and throws on unknown modes")
unittest {
    assert(parseEditMode("replace") == EditMode.replace);
    assert(parseEditMode("remove") == EditMode.remove);
    assert(parseEditMode("append") == EditMode.append);
    assert(parseEditMode("insert-after") == EditMode.insert_after);
    assert(parseEditMode("insert-before") == EditMode.insert_before);
    assert(parseEditMode("REPLACE") == EditMode.replace); // case-insensitive
    assert(parseEditMode("Remove") == EditMode.remove); // case-insensitive

    bool threw = false;
    try {
        parseEditMode("invalid");
    } catch (Exception) {
        threw = true;
    }
    assert(threw, "should throw on invalid mode");
}

@("findMarkerLine returns the first substring match index with start offset and endExclusive scope")
unittest {
    string[] lines = ["hello world", "foo bar", "hello again"];

    // Exact substring match
    assert(findMarkerLine(lines, "hello world") == 0);

    // Substring match (marker is part of line)
    assert(findMarkerLine(lines, "world") == 0);
    assert(findMarkerLine(lines, "foo") == 1);

    // Multiple matches - should return first (index 0)
    assert(findMarkerLine(lines, "hello") == 0);

    // Case-sensitive: "Foo" does not match "foo"
    assert(findMarkerLine(lines, "Foo") == -1);
    assert(findMarkerLine(lines, "HELLO") == -1);

    // Not found
    assert(findMarkerLine(lines, "xyz") == -1);

    // Empty marker throws exception
    {
        bool threw = false;
        try {
            findMarkerLine(lines, "");
        } catch (Exception) {
            threw = true;
        }
        assert(threw, "empty marker should throw");
    }

    // Empty lines array
    assert(findMarkerLine(cast(string[])[], "xyz") == -1);

    // start offset: search begins at the given index
    assert(findMarkerLine(lines, "hello", 1) == 2); // second "hello" at index 2
    assert(findMarkerLine(lines, "world", 1) == -1); // only at index 0, skipped
    assert(findMarkerLine(lines, "foo", 2) == -1); // at index 1, skipped
    assert(findMarkerLine(lines, "hello", 3) == -1); // start beyond matches
    assert(findMarkerLine(lines, "hello", 100) == -1); // start beyond end
    assert(findMarkerLine(lines, "foo", 0) == 1); // start=0 behaves like default

    // endExclusive: search stops before the given index (scope support)
    assert(findMarkerLine(lines, "hello", 0, 1) == 0); // in [0, 1)
    assert(findMarkerLine(lines, "hello", 0, 2) == 0); // in [0, 2)
    assert(findMarkerLine(lines, "hello", 1, 2) == -1); // match at 2, excluded
    assert(findMarkerLine(lines, "hello", 1, 3) == 2); // match at 2, included
    assert(findMarkerLine(lines, "foo", 0, 1) == -1); // foo at 1, excluded
    assert(findMarkerLine(lines, "foo", 1, 2) == 1); // foo at 1, included
    assert(findMarkerLine(lines, "hello", 2, 2) == -1); // empty range
    assert(findMarkerLine(lines, "hello", 3, 2) == -1); // start > end
    assert(findMarkerLine(lines, "hello", 0, 100) == 0); // end beyond file clamps
}

@(
        "findNthMarkerLine and countMarkerOccurrences find the nth occurrence and count with range limits")
unittest {
    string[] lines = ["a", "b", "a", "c", "a"];

    // findNthMarkerLine: Nth occurrence, 1-based
    assert(findNthMarkerLine(lines, "a", 1) == 0);
    assert(findNthMarkerLine(lines, "a", 2) == 2);
    assert(findNthMarkerLine(lines, "a", 3) == 4);
    assert(findNthMarkerLine(lines, "a", 4) == -1); // only 3 occurrences
    assert(findNthMarkerLine(lines, "zzz", 1) == -1); // not found at all

    assert(countMarkerOccurrences(lines, "a") == 3);
    assert(countMarkerOccurrences(lines, "b") == 1);
    assert(countMarkerOccurrences(lines, "zzz") == 0);
    assert(countMarkerOccurrences(cast(string[])[], "a") == 0);

    // Range-limited variants (scope support)
    assert(findNthMarkerLine(lines, "a", 2, 1, 4) == -1); // only 1 "a" in [1, 4)
    assert(findNthMarkerLine(lines, "a", 1, 1, 4) == 2); // 1st "a" in [1, 4)
    assert(findNthMarkerLine(lines, "a", 3, 1, 4) == -1); // only 1 in [1, 4)
    assert(findNthMarkerLine(lines, "a", 2, 0, 3) == 2); // 2nd "a" at index 2
    assert(countMarkerOccurrences(lines, "a", 1, 4) == 1);
    assert(countMarkerOccurrences(lines, "a", 0, 3) == 2);
    assert(countMarkerOccurrences(lines, "a", 5, 100) == 0); // start beyond end
    assert(countMarkerOccurrences(lines, "a", 0, 100) == 3); // clamps to file
}

@("findCodeBlock finds the first trimmed-equality block with whitespace and CRLF tolerance and comment false-positive prevention")
unittest {
    // findCodeBlock: exact/whitespace/tab tolerance
    {
        string[] fileLines = ["foo", "bar", "baz"];
        string[] searchLines = ["foo", "bar"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(result.found);
        assert(result.start == 0);
        assert(result.end == 2);
    }

    // Whitespace tolerance via strip
    {
        string[] fileLines = ["    foo", "  bar  ", "baz"];
        string[] searchLines = ["foo", "bar"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(result.found);
        assert(result.start == 0);
        assert(result.end == 2);
    }

    // findCodeBlock: tabs/spaces tolerance & comment avoidance
    {
        string[] fileLines = ["\t\tfoo", "\tbar"];
        string[] searchLines = ["foo", "bar"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(result.found);
        assert(result.start == 0);
        assert(result.end == 2);
    }

    // Comment false positive prevention: "// call fooBar()" should NOT match "foo"
    {
        string[] fileLines = ["// call fooBar()", "other"];
        string[] searchLines = ["foo"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(!result.found);
    }

    // === Not found ===
    {
        string[] fileLines = ["hello", "world"];
        string[] searchLines = ["foo"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(!result.found);
    }

    // === First match when multiple matches exist ===
    {
        string[] fileLines = ["foo", "bar", "foo", "bar", "extra"];
        string[] searchLines = ["foo", "bar"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(result.found);
        assert(result.start == 0);
        assert(result.end == 2);
    }

    // findCodeBlock: empty/whitespace/multi-line/anchor checks
    {
        auto result = findCodeBlock(["foo"], cast(string[])[]);
        assert(!result.found);
    }

    // All-empty search block returns not found
    {
        auto result = findCodeBlock(["foo"], ["", "  ", "\t"]);
        assert(!result.found);
    }

    // Leading empty lines in search content
    {
        string[] fileLines = ["foo", "bar"];
        string[] searchLines = ["", "", "foo", "bar"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(result.found);
        assert(result.start == 0);
        assert(result.end == 2);
    }

    // Multi-line search block matching
    {
        string[] fileLines = ["function foo() {", "    return bar;", "}"];
        string[] searchLines = ["function foo() {", "    return bar;", "}"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(result.found);
        assert(result.start == 0);
        assert(result.end == 3);
    }

    // Empty search lines in middle (flexible)
    {
        string[] fileLines = ["function foo() {", "    return bar;", "}"];
        string[] searchLines = [
            "function foo() {", "", "    return bar;", "", "}"
        ];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(result.found);
        assert(result.start == 0);
        assert(result.end == 3);
    }

    // === Match not at start of file ===
    {
        string[] fileLines = ["header", "foo", "bar", "footer"];
        string[] searchLines = ["foo", "bar"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(result.found);
        assert(result.start == 1);
        assert(result.end == 3);
    }

    // === Single-line search block ===
    {
        string[] fileLines = ["hello", "world", "foo"];
        string[] searchLines = ["world"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(result.found);
        assert(result.start == 1);
        assert(result.end == 2);
    }

    // === Empty file lines ===
    {
        auto result = findCodeBlock(cast(string[])[], ["foo"]);
        assert(!result.found);
    }
    // === Search block longer than file ===
    {
        string[] fileLines = ["foo"];
        string[] searchLines = ["foo", "bar", "baz"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(!result.found);
    }

    // === Anchor at end of file with trailing search lines ===
    {
        string[] fileLines = ["header", "anchor"];
        string[] searchLines = ["anchor", "trailing"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(!result.found);
    }

    // === CRLF line endings tolerance ===
    {
        string[] fileLines = ["foo\r", "bar\r"];
        string[] searchLines = ["foo", "bar"];
        auto result = findCodeBlock(fileLines, searchLines);
        assert(result.found);
        assert(result.start == 0);
        assert(result.end == 2);
    }

    // === start offset: search begins at the given file line ===
    {
        string[] fileLines = ["foo", "bar", "foo", "bar", "end"];
        string[] searchLines = ["foo", "bar"];
        auto result = findCodeBlock(fileLines, searchLines, 2);
        assert(result.found);
        assert(result.start == 2);
        assert(result.end == 4);
    }

    // === start offset skips earlier matches ===
    {
        string[] fileLines = ["foo", "bar", "foo", "bar"];
        string[] searchLines = ["foo", "bar"];
        auto result = findCodeBlock(fileLines, searchLines, 1);
        assert(result.found);
        assert(result.start == 2);
        assert(result.end == 4);
    }

    // === start offset beyond all matches ===
    {
        string[] fileLines = ["foo", "bar", "baz"];
        string[] searchLines = ["foo"];
        auto result = findCodeBlock(fileLines, searchLines, 3);
        assert(!result.found);
    }

    // === start offset at end of file ===
    {
        string[] fileLines = ["foo"];
        string[] searchLines = ["foo"];
        auto result = findCodeBlock(fileLines, searchLines, 1);
        assert(!result.found);
    }
}

@(
        "findNthCodeBlock finds the nth non-overlapping block and countCodeBlockOccurrences counts by anchor within range")
unittest {
    string[] fileLines = ["foo", "bar", "foo", "bar", "foo", "bar", "end"];
    string[] searchLines = ["foo", "bar"];
    // findNthCodeBlock: Nth non-overlapping occurrence, 1-based
    assert(findNthCodeBlock(fileLines, searchLines, 1).found);
    assert(findNthCodeBlock(fileLines, searchLines, 1).start == 0);
    assert(findNthCodeBlock(fileLines, searchLines, 2).found);
    assert(findNthCodeBlock(fileLines, searchLines, 2).start == 2);
    assert(findNthCodeBlock(fileLines, searchLines, 3).found);
    assert(findNthCodeBlock(fileLines, searchLines, 3).start == 4);
    assert(!findNthCodeBlock(fileLines, searchLines, 4).found); // only 3

    // countCodeBlockOccurrences
    assert(countCodeBlockOccurrences(fileLines, searchLines) == 3);
    assert(countCodeBlockOccurrences(["foo", "bar", "end"], searchLines) == 1);
    assert(countCodeBlockOccurrences(["foo", "end"], searchLines) == 0);
    assert(countCodeBlockOccurrences(cast(string[])[], searchLines) == 0);

    // Range-limited variants (scope support): only the anchor is constrained
    assert(findCodeBlock(fileLines, searchLines, 0, 4).found);
    assert(findCodeBlock(fileLines, searchLines, 0, 4).start == 0);
    assert(findCodeBlock(fileLines, searchLines, 2, 4).found);
    assert(findCodeBlock(fileLines, searchLines, 2, 4).start == 2);
    assert(!findCodeBlock(fileLines, searchLines, 3, 4).found); // anchor at 4 excluded
    assert(findCodeBlock(fileLines, searchLines, 4, 7).found); // anchor at 4 ok
    assert(!findCodeBlock(fileLines, searchLines, 4, 4).found); // empty range
    assert(!findCodeBlock(fileLines, searchLines, 6, 2).found); // start > end
    // A block whose anchor is in range may extend past the end
    assert(findCodeBlock(fileLines, searchLines, 0, 1).found);
    assert(findCodeBlock(fileLines, searchLines, 0, 1).end == 2);

    assert(findNthCodeBlock(fileLines, searchLines, 1, 2, 6).found);
    assert(findNthCodeBlock(fileLines, searchLines, 1, 2, 6).start == 2);
    assert(findNthCodeBlock(fileLines, searchLines, 2, 2, 6).found);
    assert(findNthCodeBlock(fileLines, searchLines, 2, 2, 6).start == 4);
    assert(!findNthCodeBlock(fileLines, searchLines, 3, 2, 6).found); // only 2 in range
    assert(countCodeBlockOccurrences(fileLines, searchLines, 2, 6) == 2);
    assert(countCodeBlockOccurrences(fileLines, searchLines, 0, 3) == 2); // anchors at 0 and 2
    assert(countCodeBlockOccurrences(fileLines, searchLines, 6, 100) == 0);
}

@(
        "editFileInMemory applies each mode in memory and reports the net linesChanged without mutating the input")
unittest {
    // === replace: 3-line block replaced with 2-line content -> linesChanged = -1 ===
    {
        string[] fileLines = ["a", "b", "c", "d", "e", "f"];
        auto res = editFileInMemory(fileLines, EditMode.replace, "x\ny", EditTarget(2, 5, 3, 3));
        assert(res.lines == ["a", "b", "x", "y", "f"], res.lines.to!string);
        assert(res.linesChanged == -1, res.linesChanged.to!string);
    }

    // remove: verifies deletion and linesChanged update
    {
        string[] fileLines = ["a", "b", "c", "d", "e", "f", "g"];
        auto res = editFileInMemory(fileLines, EditMode.remove, "", EditTarget(1, 6, 2, 5));
        assert(res.lines == ["a", "g"], res.lines.to!string);
        assert(res.linesChanged == -5, res.linesChanged.to!string);
    }

    // append: verifies content insertion and linesChanged update
    {
        string[] fileLines = ["a", "b", "c"];
        auto res = editFileInMemory(fileLines, EditMode.append, "x\ny", EditTarget(1, 1, 2, 1));
        assert(res.lines == ["a", "b", "x", "y", "c"], res.lines.to!string);
        assert(res.linesChanged == 2, res.linesChanged.to!string);
    }

    // insert_after: alias for append
    {
        string[] fileLines = ["a", "b", "c"];
        auto res = editFileInMemory(fileLines, EditMode.insert_after, "x", EditTarget(1, 1, 2, 1));
        assert(res.lines == ["a", "b", "x", "c"], res.lines.to!string);
        assert(res.linesChanged == 1, res.linesChanged.to!string);
    }

    // === insert_before: content inserted before line -> linesChanged = contentLineCount ===
    {
        string[] fileLines = ["a", "b", "c"];
        auto res = editFileInMemory(fileLines, EditMode.insert_before, "x\ny",
                EditTarget(1, 1, 2, 1));
        assert(res.lines == ["a", "x", "y", "b", "c"], res.lines.to!string);
        assert(res.linesChanged == 2, res.linesChanged.to!string);
    }

    // === content preserved exactly: leading/trailing whitespace and tabs kept ===
    {
        string[] fileLines = ["one", "two"];
        auto res = editFileInMemory(fileLines, EditMode.replace,
                "  indented\tline\n\t\ttabbed\n", EditTarget(0, 1, 1, 1));
        assert(res.lines == ["  indented\tline", "\t\ttabbed", "two"], res.lines.to!string);
        assert(res.linesChanged == 1, res.linesChanged.to!string);
    }

    // === newline-only content means one blank line, not zero lines ===
    {
        string[] fileLines = ["a", "b"];
        auto res = editFileInMemory(fileLines, EditMode.replace, "\n", EditTarget(0, 1, 1, 1));
        assert(res.lines == ["", "b"], res.lines.to!string);
        assert(res.linesChanged == 0, res.linesChanged.to!string);
    }

    // === two newlines also mean one blank line (last newline terminates it) ===
    {
        string[] fileLines = ["a", "b"];
        auto res = editFileInMemory(fileLines, EditMode.replace, "\n\n", EditTarget(0, 1, 1, 1));
        assert(res.lines == ["", "b"], res.lines.to!string);
        assert(res.linesChanged == 0, res.linesChanged.to!string);
    }

    // === newline-only content in append mode inserts a blank line ===
    {
        string[] fileLines = ["a", "b"];
        auto res = editFileInMemory(fileLines, EditMode.append, "\n", EditTarget(1, 1, 2, 1));
        assert(res.lines == ["a", "b", ""], res.lines.to!string);
        assert(res.linesChanged == 1, res.linesChanged.to!string);
    }

    // === CRLF line endings in content are split correctly ===
    {
        string[] fileLines = ["a", "b"];
        auto res = editFileInMemory(fileLines, EditMode.replace, "x\r\ny", EditTarget(0, 1, 1, 1));
        assert(res.lines == ["x", "y", "b"], res.lines.to!string);
        assert(res.linesChanged == 1, res.linesChanged.to!string);
    }

    // === empty file: replace [0,0) with content ===
    {
        auto res = editFileInMemory(cast(string[])[], EditMode.replace, "a\nb",
                EditTarget(0, 0, 0, 0));
        assert(res.lines == ["a", "b"], res.lines.to!string);
        assert(res.linesChanged == 2, res.linesChanged.to!string);
    }

    // === empty file: append with startLine=0 creates content ===
    {
        auto res = editFileInMemory(cast(string[])[], EditMode.append, "a",
                EditTarget(0, 0, 0, 0));
        assert(res.lines == ["a"], res.lines.to!string);
        assert(res.linesChanged == 1, res.linesChanged.to!string);
    }

    // === empty file: insert_before with startLine=0 creates content ===
    {
        auto res = editFileInMemory(cast(string[])[], EditMode.insert_before,
                "a", EditTarget(0, 0, 0, 0));
        assert(res.lines == ["a"], res.lines.to!string);
        assert(res.linesChanged == 1, res.linesChanged.to!string);
    }

    // === empty file: remove [0,0) is a no-op ===
    {
        auto res = editFileInMemory(cast(string[])[], EditMode.remove, "", EditTarget(0, 0, 0, 0));
        assert(res.lines.length == 0, res.lines.to!string);
        assert(res.linesChanged == 0, res.linesChanged.to!string);
    }

    // === single-line file: replace ===
    {
        string[] fileLines = ["only"];
        auto res = editFileInMemory(fileLines, EditMode.replace, "a\nb", EditTarget(0, 1, 1, 1));
        assert(res.lines == ["a", "b"], res.lines.to!string);
        assert(res.linesChanged == 1, res.linesChanged.to!string);
    }

    // === single-line file: remove ===
    {
        string[] fileLines = ["only"];
        auto res = editFileInMemory(fileLines, EditMode.remove, "", EditTarget(0, 1, 1, 1));
        assert(res.lines.length == 0, res.lines.to!string);
        assert(res.linesChanged == -1, res.linesChanged.to!string);
    }

    // === single-line file: append ===
    {
        string[] fileLines = ["only"];
        auto res = editFileInMemory(fileLines, EditMode.append, "a", EditTarget(0, 0, 1, 1));
        assert(res.lines == ["only", "a"], res.lines.to!string);
        assert(res.linesChanged == 1, res.linesChanged.to!string);
    }

    // === append at end of file (anchor = last line) ===
    {
        string[] fileLines = ["a", "b", "c"];
        auto res = editFileInMemory(fileLines, EditMode.append, "d", EditTarget(2, 2, 3, 1));
        assert(res.lines == ["a", "b", "c", "d"], res.lines.to!string);
        assert(res.linesChanged == 1, res.linesChanged.to!string);
    }

    // === append with startLine == file length also appends at end ===
    {
        string[] fileLines = ["a", "b", "c"];
        auto res = editFileInMemory(fileLines, EditMode.append, "d", EditTarget(3, 3, 4, 1));
        assert(res.lines == ["a", "b", "c", "d"], res.lines.to!string);
        assert(res.linesChanged == 1, res.linesChanged.to!string);
    }

    // === insert_before at start of file ===
    {
        string[] fileLines = ["a", "b"];
        auto res = editFileInMemory(fileLines, EditMode.insert_before, "x",
                EditTarget(0, 0, 1, 1));
        assert(res.lines == ["x", "a", "b"], res.lines.to!string);
        assert(res.linesChanged == 1, res.linesChanged.to!string);
    }

    // === remove mode with non-empty content throws ===
    {
        bool threw = false;
        try {
            editFileInMemory(["a", "b"], EditMode.remove, "not empty", EditTarget(0, 1, 1, 1));
        } catch (Exception e) {
            threw = true;
            assert(e.msg.canFind("empty"), e.msg);
        }
        assert(threw, "remove mode with non-empty content must throw");
    }

    // === replace with empty content deletes the range ===
    {
        string[] fileLines = ["a", "b", "c", "d"];
        auto res = editFileInMemory(fileLines, EditMode.replace, "", EditTarget(1, 3, 2, 2));
        assert(res.lines == ["a", "d"], res.lines.to!string);
        assert(res.linesChanged == -2, res.linesChanged.to!string);
    }

    // === matched target is echoed in the result ===
    {
        string[] fileLines = ["a", "b", "c"];
        auto res = editFileInMemory(fileLines, EditMode.replace, "x", EditTarget(1, 2, 2, 1));
        assert(res.matched.startLine == 1, res.matched.startLine.to!string);
        assert(res.matched.endLine == 2, res.matched.endLine.to!string);
        assert(res.matched.matchedAt == 2, res.matched.matchedAt.to!string);
        assert(res.matched.matchedLines == 1, res.matched.matchedLines.to!string);
    }

    // === invalid range: endLine < startLine throws ===
    {
        bool threw = false;
        try {
            editFileInMemory(["a", "b"], EditMode.replace, "x", EditTarget(2, 1, 1, 1));
        } catch (Exception) {
            threw = true;
        }
        assert(threw, "endLine < startLine must throw");
    }

    // === invalid range: endLine beyond file length throws ===
    {
        bool threw = false;
        try {
            editFileInMemory(["a", "b"], EditMode.remove, "", EditTarget(0, 5, 1, 1));
        } catch (Exception) {
            threw = true;
        }
        assert(threw, "endLine beyond file length must throw");
    }

    // === invalid range: negative startLine throws ===
    {
        bool threw = false;
        try {
            editFileInMemory(["a", "b"], EditMode.append, "x", EditTarget(-1, 0, 1, 1));
        } catch (Exception) {
            threw = true;
        }
        assert(threw, "negative startLine must throw");
    }

    // === original fileLines array is not mutated ===
    {
        string[] fileLines = ["a", "b", "c", "d"];
        string[] original = fileLines.dup;
        editFileInMemory(fileLines, EditMode.replace, "x\ny", EditTarget(1, 3, 2, 2));
        assert(fileLines == original, "original fileLines must not be mutated");
    }
}

@("edit dispatch echoes the exact consumed pre-edit target lines in replacedLines")
unittest {
    // === full echo: byLine replace consumes exactly the 3 old lines ===
    {
        string[] fileLines = ["a", "b", "c", "d", "e", "f"];
        auto outcome = executeByLine(fileLines, EditMode.replace, "x\ny", 3, 3, false);
        assert(outcome.replacedLines == ["c", "d", "e"], outcome.replacedLines.to!string);
        assert(outcome.replacedTotal == 3, outcome.replacedTotal.to!string);
    }

    // === byMarker single occurrence with count=2 consumes marker + next line ===
    {
        string[] fileLines = ["head", "m", "old1", "tail"];
        auto outcome = executeByMarker(fileLines, EditMode.replace, "X", ["X"],
                1, "m", 2, false, 1, 0, fileLines.length, -1, -1);
        assert(outcome.replacedLines == ["m", "old1"], outcome.replacedLines.to!string);
        assert(outcome.replacedTotal == 2, outcome.replacedTotal.to!string);
    }

    // === byContent single occurrence consumes the full matched block ===
    {
        string[] fileLines = ["head", "b", "c", "tail"];
        auto outcome = executeByContent(fileLines, EditMode.replace, "X",
                ["X"], "b\nc", 0, false, 1, 0, fileLines.length, -1, -1);
        assert(outcome.replacedLines == ["b", "c"], outcome.replacedLines.to!string);
        assert(outcome.replacedTotal == 2, outcome.replacedTotal.to!string);
    }

    // === replaceAll over 2 byMarker occurrences accumulates both blocks in order ===
    {
        string[] fileLines = ["m", "old1", "m", "old2", "tail"];
        auto outcome = executeByMarker(fileLines, EditMode.replace, "X", ["X"],
                1, "m", 2, true, 1, 0, fileLines.length, -1, -1);
        assert(outcome.replacedLines == ["m", "old1", "m", "old2"],
                outcome.replacedLines.to!string);
        assert(outcome.replacedTotal == 4, outcome.replacedTotal.to!string);
    }

    // === replaceAll over 2 byContent blocks accumulates both blocks in order ===
    {
        string[] fileLines = ["head", "b", "c", "mid", "b", "c", "tail"];
        auto outcome = executeByContent(fileLines, EditMode.replace, "X",
                ["X"], "b\nc", 0, true, 1, 0, fileLines.length, -1, -1);
        assert(outcome.replacedLines == ["b", "c", "b", "c"], outcome.replacedLines.to!string);
        assert(outcome.replacedTotal == 4, outcome.replacedTotal.to!string);
    }

    // === insert modes consume nothing ===
    {
        string[] fileLines = ["a", "b", "c"];
        auto ins = executeByLine(fileLines, EditMode.insert_after, "x", 2, 0, false);
        assert(ins.replacedLines.empty, ins.replacedLines.to!string);
        assert(ins.replacedTotal == 0, ins.replacedTotal.to!string);
    }

    // === no-targeting append-at-EOF shape consumes nothing ===
    {
        string[] fileLines = ["a", "b"];
        auto outcome = editFileUnifiedMemory(fileLines, EditMode.append, "x");
        assert(outcome.replacedLines.empty, outcome.replacedLines.to!string);
        assert(outcome.replacedTotal == 0, outcome.replacedTotal.to!string);
    }

    // === byLine off-by-one over-consumption is visible in replacedLines ===
    // (the struct-closing brace was eaten)
    {
        string[] fileLines = ["a", "b", "c", "d", "}"];
        auto outcome = executeByLine(fileLines, EditMode.replace, "REPL", 4, 2, false);
        assert(outcome.replacedLines == ["d", "}"], outcome.replacedLines.to!string);
        assert(outcome.replacedTotal == 2, outcome.replacedTotal.to!string);
    }

    // === dispatch carries the FULL lines; elision is a tool render concern ===
    {
        string[] fileLines = [
            "l1", "l2", "l3", "l4", "l5", "l6", "l7", "l8", "l9", "l10",
            "l11", "l12", "l13", "l14"
        ];
        auto outcome = executeByLine(fileLines, EditMode.replace, "x", 2, 12, false);
        assert(outcome.replacedLines.length == 12, outcome.replacedLines.length.to!string);
        assert(outcome.replacedTotal == 12, outcome.replacedTotal.to!string);
    }
}

@("EditException keeps kind and message and editErrorKindToken maps every kind to its exact token")
unittest {
    struct KindToken {
        EditErrorKind kind;
        string token;
    }

    foreach (pair; [
        KindToken(EditErrorKind.fragmentGuard, "fragment_guard"),
        KindToken(EditErrorKind.autoCountRequired, "auto_count_required"),
        KindToken(EditErrorKind.ambiguousTargeting, "ambiguous_targeting"),
        KindToken(EditErrorKind.missingTargeting, "missing_targeting"),
        KindToken(EditErrorKind.staleBylineTarget, "stale_byline_target"),
        KindToken(EditErrorKind.searchNotFound, "search_not_found"),
        KindToken(EditErrorKind.matchIndexOutOfBounds, "match_index_oob"),
        KindToken(EditErrorKind.rangeOutOfBounds, "range_oob"),
        KindToken(EditErrorKind.invalidParameter, "invalid_parameter"),
    ]) {
        auto wording = "completely unrelated wording (" ~ pair.token ~ ")";
        auto e = new EditException(pair.kind, wording);
        assert(e.kind == pair.kind, pair.token);
        assert(e.msg == wording, pair.token);
        assert(editErrorKindToken(pair.kind) == pair.token, pair.token);
    }
}

@(
        "selected expected edit failures preserve their kind and token pairs without message classification")
unittest {
    struct Correction {
        string origin;
        EditErrorKind kind;
        string token;
    }

    foreach (c; [
        Correction("remove with non-empty content", EditErrorKind.invalidParameter,
                "invalid_parameter"),
        Correction("fragmentOk with a non-replace mode",
                EditErrorKind.invalidParameter, "invalid_parameter"),
        Correction("fragmentOk without marker targeting",
                EditErrorKind.invalidParameter, "invalid_parameter"),
        Correction("multi-line marker exceeding maxMarkerLines",
                EditErrorKind.invalidParameter, "invalid_parameter"),
        Correction("byLine verifyContent mismatch",
                EditErrorKind.staleBylineTarget, "stale_byline_target"),
    ]) {
        auto e = new EditException(c.kind, "unrelated wording");
        assert(e.kind == c.kind, c.origin);
        assert(editErrorKindToken(e.kind) == c.token, c.origin);
    }
}

@("zero and negative matchIndex reject with invalidParameter")
unittest {
    foreach (badIndex; [0L, -3L]) {
        bool threw = false;
        try {
            editFileUnifiedMemory(["a"], EditMode.replace, "x", marker: "a", matchIndex: badIndex);
        } catch (EditException e) {
            threw = true;
            assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        }
        assert(threw, badIndex.to!string);
    }
}

@("remove with non-empty content rejects with invalidParameter and its exact message")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.remove, "x", marker: "a");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        assert(e.msg == "parameter mode is 'remove' but content is not empty", e.msg);
    }
    assert(threw);
}

@("replaceAll with append, insert_after, or insert_before rejects with invalidParameter")
unittest {
    foreach (mode; [
        EditMode.append, EditMode.insert_after, EditMode.insert_before
    ]) {
        bool threw = false;
        try {
            editFileUnifiedMemory(["a"], mode, "x", marker: "a", replaceAll: true);
        } catch (EditException e) {
            threw = true;
            assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        }
        assert(threw, mode.to!string);
    }
}

@(
        "supplied scopeStart of zero or below -1 rejects with invalidParameter while -1 leaves the bound omitted")
unittest {
    foreach (badStart; [0L, -2L]) {
        bool threw = false;
        try {
            editFileUnifiedMemory(["a"], EditMode.replace, "x", marker: "a", scopeStart: badStart);
        } catch (EditException e) {
            threw = true;
            assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        }
        assert(threw, badStart.to!string);

        threw = false;
        try {
            resolveScope(badStart, -1, 1);
        } catch (EditException e) {
            threw = true;
            assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        }
        assert(threw, badStart.to!string);
    }
    auto res = editFileUnifiedMemory(["a"], EditMode.replace, "x", marker: "a", scopeStart: -1);
    assert(res.lines == ["x"], res.lines.to!string);
}

@(
        "supplied scopeEnd of zero or below -1 rejects with invalidParameter while -1 leaves the bound omitted")
unittest {
    foreach (badEnd; [0L, -2L]) {
        bool threw = false;
        try {
            editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", marker: "b", scopeEnd: badEnd);
        } catch (EditException e) {
            threw = true;
            assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        }
        assert(threw, badEnd.to!string);

        threw = false;
        try {
            resolveScope(-1, badEnd, 2);
        } catch (EditException e) {
            threw = true;
            assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        }
        assert(threw, badEnd.to!string);
    }
    auto res = editFileUnifiedMemory(["a", "b"], EditMode.replace, "x",
            marker: "b", scopeEnd: -1);
    assert(res.lines == ["a", "x"], res.lines.to!string);
}

@("reversed supplied scope bounds reject with invalidParameter and its exact message")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", marker: "a",
                scopeStart: 10, scopeEnd: 5);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        assert(e.msg == "parameter scopeStart (10) must be <= scopeEnd (5)", e.msg);
    }
    assert(threw);
}

@("fragmentOk with a non-replace mode rejects with invalidParameter before zero-targeting handling")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.append, "x", fragmentOk: true);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
    }
    assert(threw);

    struct ModeContent {
        EditMode mode;
        string content;
    }

    foreach (mc; [
        ModeContent(EditMode.remove, ""), ModeContent(EditMode.insert_after,
                "x"), ModeContent(EditMode.insert_before, "x"),
    ]) {
        threw = false;
        try {
            editFileUnifiedMemory(["a"], mc.mode, mc.content, marker: "a", fragmentOk: true);
        } catch (EditException e) {
            threw = true;
            assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        }
        assert(threw, mc.mode.to!string);
    }
}

@("every non-append mode without targeting rejects with missingTargeting while append succeeds")
unittest {
    struct ModeContent {
        EditMode mode;
        string content;
    }

    foreach (mc; [
        ModeContent(EditMode.replace, "x"),
        ModeContent(EditMode.insert_after, "x"),
        ModeContent(EditMode.insert_before, "x"), ModeContent(EditMode.remove, ""),
    ]) {
        bool threw = false;
        try {
            editFileUnifiedMemory(["a"], mc.mode, mc.content);
        } catch (EditException e) {
            threw = true;
            assert(e.kind == EditErrorKind.missingTargeting, e.msg);
        }
        assert(threw, mc.mode.to!string);
    }
    auto res = editFileUnifiedMemory(["a"], EditMode.append, "x");
    assert(res.lines == ["a", "x"], res.lines.to!string);
}

@("multiple targeting parameters reject with ambiguousTargeting and name every provided method")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", startLine: 1, marker: "a");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.ambiguousTargeting, e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", marker: "a", searchContent: "a");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.ambiguousTargeting, e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", startLine: 1,
                marker: "a", searchContent: "a");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.ambiguousTargeting, e.msg);
        assert(e.msg.canFind("startLine, marker, searchContent"), e.msg);
    }
    assert(threw);
}

@(
        "replaceAll with byLine targeting rejects with invalidParameter and its exact message before matchIndex validation")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", startLine: 1, replaceAll: true);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        assert(e.msg == "replaceAll is not supported with byLine targeting (there is no search pattern)",
                e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", startLine: 1,
                replaceAll: true, matchIndex: 2);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        assert(e.msg.canFind("replaceAll is not supported with byLine"), e.msg);
    }
    assert(threw);
}

@("matchIndex above one with replaceAll rejects with invalidParameter")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", marker: "a",
                replaceAll: true, matchIndex: 2);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
    }
    assert(threw);
}

@("fragmentOk without marker targeting rejects with invalidParameter for byLine and byContent")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", startLine: 1, fragmentOk: true);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", searchContent: "b",
                fragmentOk: true);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
    }
    assert(threw);
}

@(
        "expected render: non-search kinds keep exactly error/ok, their token, and never call a diagnostic builder")
unittest {
    string[] fileLines = ["a", "b"];
    auto params = UnifiedEditFileParams(path: "f.txt", content: "x", mode: "replace",
            marker: "a", searchContent: "a");

    size_t builderCalls = 0;
    EditDiagnosticOps diagnostics;
    diagnostics.marker = (string[] fileLines, string target, long scopeStart, long scopeEnd) {
        ++builderCalls;
        return JSONValue.emptyObject;
    };
    diagnostics.block = diagnostics.marker;

    const triggers = [
        EditErrorKind.fragmentGuard: "the edit was refused before any change (use fragmentOk=true to edit inside a larger code block)",
        EditErrorKind.autoCountRequired: "pass count=N (with a startLine inside a larger code block) to replace only the block's lines",
        EditErrorKind.ambiguousTargeting: "ambiguous targeting: multiple targeting parameters provided (startLine, marker)",
        EditErrorKind.missingTargeting: "no targeting method specified. Provide exactly one of: startLine (byLine), marker (byMarker), or searchContent (byContent)",
        EditErrorKind.staleBylineTarget: "Path 'f.txt' was modified by a successful edit earlier in this session; line numbers may be stale — re-read it with readFile, then retry with fresh startLine/count, or switch to byMarker/byContent targeting.",
        EditErrorKind.rangeOutOfBounds: "byContent target at line 1 with count 5 exceeds file length",
        EditErrorKind.invalidParameter: "explicit count is not supported with replaceAll and byContent; each occurrence replaces the full matched block (omit count, or use byMarker with count for fixed-size blocks)",
    ];
    foreach (kind, trigger; triggers) {
        auto rendered = renderExpectedEditFailure(new EditException(kind,
                trigger), fileLines, params, diagnostics);
        assert(rendered.body.object.length == 2, trigger);
        assert(rendered.body["ok"].boolean == false, trigger);
        assert(rendered.body["error"].str == trigger, trigger);
        assert(!("errorType" in rendered.body), trigger);
        assert(!("diagnostic" in rendered.body) && !("suggestion" in rendered.body), trigger);
        assert(rendered.errorType == editErrorKindToken(kind), trigger);
    }
    assert(builderCalls == 0);
}

@(
        "unexpected render: generic failures keep exactly error/ok with the other token regardless of message wording")
unittest {
    const phrases = [
        "marker 'a' not found in file",
        "marker 'a' not found in file within scope up to line 1",
        "search block not found in file",
        "search block not found in file within scope [1, 2]",
        "matchIndex=2 but only 1 occurrence of marker 'a' was found",
        "matchIndex=3 but only 2 occurrences of the search block were found",
        "marker at line 3 with count 5 exceeds file length",
        "byContent target at line 2 with count 5 exceeds file length",
        "endLine 6 exceeds file length 5", "startLine 4 exceeds file length 3",
        "searchContent must contain at least one non-empty line (all lines are empty or whitespace)",
        "explicit count is not supported with replaceAll and byContent; each occurrence replaces the full matched block (omit count, or use byMarker with count for fixed-size blocks)",
        "parameter mode is 'remove' but content is not empty",
        "the edit was refused before any change (use fragmentOk=true to edit inside a larger code block)",
        "pass count=N (with a startLine inside a larger code block) to replace only the block's lines",
        "ambiguous targeting: multiple targeting parameters provided (startLine, marker)",
        "no targeting method specified. Provide exactly one of: startLine (byLine), marker (byMarker), or searchContent (byContent)",
        "Path 'a.md' was modified by a successful edit earlier in this session; line numbers may be stale — re-read it with readFile, then retry with fresh startLine/count, or switch to byMarker/byContent targeting.",
        "findCodeBlock returned zero-length match",
    ];
    foreach (phrase; phrases) {
        auto rendered = renderUnexpectedEditFailure(new Exception(phrase));
        assert(rendered.body.object.length == 2, phrase);
        assert(rendered.body["ok"].boolean == false, phrase);
        assert(rendered.body["error"].str == phrase, phrase);
        assert(rendered.errorType == "other", phrase);
        assert(!("errorType" in rendered.body), phrase);
        assert(!("diagnostic" in rendered.body) && !("suggestion" in rendered.body), phrase);
    }
}

@(
        "expected render: marker and block targeting select their diagnostic and suggestion for both search kinds")
unittest {
    string[] fileLines = ["a", "b"];

    foreach (kind; [
        EditErrorKind.searchNotFound, EditErrorKind.matchIndexOutOfBounds
    ]) {
        // Marker targeting: the marker spy is the only builder invoked and
        // receives the marker plus the params scope untouched.
        {
            size_t markerCalls = 0;
            size_t blockCalls = 0;
            string markerTarget;
            long markerScopeStart;
            long markerScopeEnd;
            EditDiagnosticOps diagnostics;
            diagnostics.marker = (string[] fileLines, string target, long scopeStart, long scopeEnd) {
                ++markerCalls;
                markerTarget = target;
                markerScopeStart = scopeStart;
                markerScopeEnd = scopeEnd;
                auto d = JSONValue.emptyObject;
                d["which"] = "marker-spy";
                return d;
            };
            diagnostics.block = (string[] fileLines, string target, long scopeStart, long scopeEnd) {
                ++blockCalls;
                auto d = JSONValue.emptyObject;
                d["which"] = "block-spy";
                return d;
            };
            auto params = UnifiedEditFileParams(path: "f.txt", content: "x",
                    mode: "replace", marker: "a", scopeStart: 2, scopeEnd: 3);
            auto rendered = renderExpectedEditFailure(new EditException(kind,
                    "miss"), fileLines, params, diagnostics);
            assert(rendered.body.object.length == 4, rendered.body.toString);
            assert(rendered.body["diagnostic"]["which"].str == "marker-spy");
            assert(rendered.body["suggestion"].str == (kind == EditErrorKind.searchNotFound ? "re-read the file to find the exact marker text, then retry with a marker that exists in the file" : "lower matchIndex to the reported occurrence count, or use replaceAll=true (with default matchIndex=1) to target every occurrence"));
            assert(rendered.body["error"].str == "miss");
            assert(rendered.body["ok"].boolean == false);
            assert(rendered.errorType == editErrorKindToken(kind));
            assert(!("errorType" in rendered.body));
            assert(markerCalls == 1 && blockCalls == 0);
            assert(markerTarget == "a");
            assert(markerScopeStart == 2 && markerScopeEnd == 3);
        }

        // Block targeting invokes only the block spy and selects the block suggestion.
        {
            size_t markerCalls = 0;
            size_t blockCalls = 0;
            string blockTarget;
            EditDiagnosticOps diagnostics;
            diagnostics.marker = (string[] fileLines, string target, long scopeStart, long scopeEnd) {
                ++markerCalls;
                auto d = JSONValue.emptyObject;
                d["which"] = "marker-spy";
                return d;
            };
            diagnostics.block = (string[] fileLines, string target, long scopeStart, long scopeEnd) {
                ++blockCalls;
                blockTarget = target;
                auto d = JSONValue.emptyObject;
                d["which"] = "block-spy";
                return d;
            };
            auto params = UnifiedEditFileParams(path: "f.txt", content: "x",
                    mode: "replace", searchContent: "a\nb", scopeStart: 2, scopeEnd: 3);
            auto rendered = renderExpectedEditFailure(new EditException(kind,
                    "miss"), fileLines, params, diagnostics);
            assert(rendered.body.object.length == 4, rendered.body.toString);
            assert(rendered.body["diagnostic"]["which"].str == "block-spy");
            assert(rendered.body["suggestion"].str == (kind == EditErrorKind.searchNotFound ? "re-read the file to verify exact content, then adjust your search block" : "lower matchIndex to the reported occurrence count, or use replaceAll=true (with default matchIndex=1) to target every occurrence"));
            assert(rendered.body["error"].str == "miss");
            assert(rendered.body["ok"].boolean == false);
            assert(rendered.errorType == editErrorKindToken(kind));
            assert(!("errorType" in rendered.body));
            assert(markerCalls == 0 && blockCalls == 1);
            assert(blockTarget == "a\nb");
        }
    }
}

@(
        "expected render: a throwing diagnostic builder propagates and the exception renders as other with two keys")
unittest {
    EditDiagnosticOps diagnostics;
    diagnostics.marker = (string[] fileLines, string target, long scopeStart, long scopeEnd) {
        throw new Exception("marker spy exploded ('not found', matchIndex=2)");
    };
    diagnostics.block = diagnostics.marker;
    auto params = UnifiedEditFileParams(path: "f.txt", content: "x", mode: "replace", marker: "a");

    // Builder failures propagate to the boundary, which reroutes them
    // before serialization or logging.
    bool threw = false;
    try {
        renderExpectedEditFailure(new EditException(EditErrorKind.searchNotFound,
                "search block not found in file"), ["a"], params, diagnostics);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("exploded"), e.msg);

        // Error-like builder messages still render through the generic path without diagnostics.
        auto rerouted = renderUnexpectedEditFailure(e);
        assert(rerouted.body.object.length == 2);
        assert(rerouted.body["ok"].boolean == false);
        assert(rerouted.body["error"].str == "marker spy exploded ('not found', matchIndex=2)");
        assert(rerouted.errorType == "other");
        assert(!("errorType" in rerouted.body));
        assert(!("diagnostic" in rerouted.body) && !("suggestion" in rerouted.body));
    }
    assert(threw);
}

@("boundary: typed failures serialize and log exactly once with the rendered token while success and non-search kinds stay minimal")
unittest {
    auto ctx = makeTestContext("edit_render_boundary");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\n");

    size_t serializeCalls = 0;
    JSONOptions lastOptions;
    size_t logCalls = 0;
    string[] loggedTokens;
    EditToolOps ops;
    ops.serializeFailure = (JSONValue body, JSONOptions options) {
        ++serializeCalls;
        lastOptions = options;
        return
        body.toString(options);
    };
    ops.logFailure = (string errorType) { ++logCalls; loggedTokens ~= errorType; };

    // A real byContent miss: kind-driven search rendering at the boundary.
    auto result = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", searchContent: "zzz"), ops);
    assert(!result.success);
    auto json = parseJSON(result.msg);
    assert(!json["ok"].boolean);
    assert(json["error"].str == "search block not found in file");
    assert(json["diagnostic"].type == JSONType.object);
    assert(json["suggestion"].str
            == "re-read the file to verify exact content, then adjust your search block");
    assert(!("errorType" in json));
    assert(serializeCalls == 1);
    assert(lastOptions == JSONOptions.doNotEscapeSlashes);
    assert(logCalls == 1);
    assert(loggedTokens == ["search_not_found"]);

    auto okResult = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", marker: "a"), ops);
    assert(okResult.success);
    assert(serializeCalls == 1);
    assert(logCalls == 1);

    auto invalid = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", searchContent: "a", matchIndex: 0), ops);
    assert(!invalid.success);
    auto invalidJson = parseJSON(invalid.msg);
    assert(invalidJson["ok"].boolean == false);
    assert(invalidJson.object.length == 2, invalid.msg);
    assert(invalidJson["error"].str.canFind("matchIndex"), invalid.msg);
    assert(!("diagnostic" in invalidJson) && !("suggestion" in invalidJson));
    assert(loggedTokens == ["search_not_found", "invalid_parameter"]);
}

@("unexpected render: error-like wording keeps other with exactly error/ok")
unittest {
    // Error-like wording must not trigger structured diagnostics or expose
    // the internal error token in the response body.
    const messages = [
        "the edit was refused before any change", "pass count=",
        "ambiguous targeting", "no targeting method specified",
        "line numbers may be stale", "not found", "matchIndex=",
        "exceeds file length", "must be", "may NOT", "cannot be used",
        "cannot be combined", "not supported", "must not be empty", "must contain",
    ];
    foreach (msg; messages) {
        auto rendered = renderUnexpectedEditFailure(new Exception(msg));
        assert(rendered.errorType == "other", msg);
        assert(rendered.body.object.length == 2, msg);
        assert(rendered.body["ok"].boolean == false, msg);
        assert(rendered.body["error"].str == msg, msg);
        assert(!("errorType" in rendered.body), msg);
        assert(!("diagnostic" in rendered.body) && !("suggestion" in rendered.body), msg);
    }
}

@(
        "expected render: every kind keeps its token with unrelated wording; only search kinds augment diagnostics")
unittest {
    string[] fileLines = ["a", "b"];
    size_t markerCalls;
    size_t blockCalls;
    EditDiagnosticOps diagnostics;
    diagnostics.marker = (string[] fileLines, string target, long scopeStart, long scopeEnd) {
        ++markerCalls;
        auto d = JSONValue.emptyObject;
        d["which"] = "marker-spy";
        return d;
    };
    diagnostics.block = (string[] fileLines, string target, long scopeStart, long scopeEnd) {
        ++blockCalls;
        auto d = JSONValue.emptyObject;
        d["which"] = "block-spy";
        return d;
    };

    // Unrelated messages ensure classification does not inspect error text.
    const unrelated = [
        EditErrorKind.fragmentGuard: "granite petals linger 41",
        EditErrorKind.autoCountRequired: "amber ferrets wander 12",
        EditErrorKind.ambiguousTargeting: "cobalt meadows drift 7",
        EditErrorKind.missingTargeting: "tundra lanterns hum 9",
        EditErrorKind.staleBylineTarget: "vellum cranes tilt 3",
        EditErrorKind.searchNotFound: "peppermint satellites gleam 6",
        EditErrorKind.matchIndexOutOfBounds: "orchard anchors mumble 8",
        EditErrorKind.rangeOutOfBounds: "basalt compasses simmer 5",
        EditErrorKind.invalidParameter: "cedar kettles sparkle 2",
    ];

    // Search kinds: kind/parameter-driven diagnostics survive unrelated
    // wording - marker targeting selects the marker diagnostic, block
    // targeting the block diagnostic.
    foreach (kind; [
        EditErrorKind.searchNotFound, EditErrorKind.matchIndexOutOfBounds
    ]) {
        auto markerParams = UnifiedEditFileParams(path: "f.txt", content: "x",
                mode: "replace", marker: "a", scopeStart: 2, scopeEnd: 3);
        auto rendered = renderExpectedEditFailure(new EditException(kind,
                unrelated[kind]), fileLines, markerParams, diagnostics);
        assert(rendered.body.object.length == 4, kind.to!string);
        assert(rendered.body["ok"].boolean == false, kind.to!string);
        assert(rendered.body["error"].str == unrelated[kind], kind.to!string);
        assert(rendered.body["diagnostic"]["which"].str == "marker-spy", kind.to!string);
        assert(rendered.errorType == editErrorKindToken(kind), kind.to!string);
        assert(!("errorType" in rendered.body), kind.to!string);

        auto blockParams = UnifiedEditFileParams(path: "f.txt", content: "x",
                mode: "replace", searchContent: "a\nb");
        auto blockRendered = renderExpectedEditFailure(new EditException(kind,
                unrelated[kind]), fileLines, blockParams, diagnostics);
        assert(blockRendered.body.object.length == 4, kind.to!string);
        assert(blockRendered.body["diagnostic"]["which"].str == "block-spy", kind.to!string);
        assert(blockRendered.errorType == editErrorKindToken(kind), kind.to!string);
        assert(!("errorType" in blockRendered.body), kind.to!string);
    }

    foreach (kind; [
        EditErrorKind.fragmentGuard, EditErrorKind.autoCountRequired,
        EditErrorKind.ambiguousTargeting, EditErrorKind.missingTargeting,
        EditErrorKind.staleBylineTarget, EditErrorKind.rangeOutOfBounds,
        EditErrorKind.invalidParameter
    ]) {
        auto params = UnifiedEditFileParams(path: "f.txt", content: "x", mode: "replace",
                marker: "a", searchContent: "a");
        auto rendered = renderExpectedEditFailure(new EditException(kind,
                unrelated[kind]), fileLines, params, diagnostics);
        assert(rendered.body.object.length == 2, kind.to!string);
        assert(rendered.body["ok"].boolean == false, kind.to!string);
        assert(rendered.body["error"].str == unrelated[kind], kind.to!string);
        assert(rendered.errorType == editErrorKindToken(kind), kind.to!string);
        assert(!("errorType" in rendered.body), kind.to!string);
        assert(!("diagnostic" in rendered.body) && !("suggestion" in rendered.body),
                kind.to!string);
    }
    assert(markerCalls == 2 && blockCalls == 2);
}

@("expected render: non-search kinds ignore message wording and never build diagnostics")
unittest {
    string[] fileLines = ["a", "b"];
    size_t markerCalls;
    size_t blockCalls;
    EditDiagnosticOps diagnostics;
    diagnostics.marker = (string[] fileLines, string target, long scopeStart, long scopeEnd) {
        ++markerCalls;
        return JSONValue.emptyObject;
    };
    diagnostics.block = diagnostics.marker;

    auto params = UnifiedEditFileParams(path: "f.txt", content: "x", mode: "replace",
            marker: "a", searchContent: "a");
    const triggers = [
        "marker 'zzz' not found in file",
        "matchIndex=3 but only 2 occurrences of marker 'a' were found",
        "pass count=3 to replace 3 lines starting at the marker",
        "parameter matchIndex 0 must be >= 1",
        "matchIndex > 1 cannot be combined with replaceAll",
        "replaceAll is not supported with byLine targeting",
        "parameter mode is 'remove' but content is not empty",
        "marker must not exceed 20 lines (got 21)",
    ];
    foreach (kind; [
        EditErrorKind.fragmentGuard, EditErrorKind.autoCountRequired,
        EditErrorKind.ambiguousTargeting, EditErrorKind.missingTargeting,
        EditErrorKind.staleBylineTarget, EditErrorKind.rangeOutOfBounds,
        EditErrorKind.invalidParameter
    ]) {
        foreach (trigger; triggers) {
            auto rendered = renderExpectedEditFailure(new EditException(kind,
                    trigger), fileLines, params, diagnostics);
            assert(rendered.body.object.length == 2, kind.to!string ~ ": " ~ trigger);
            assert(rendered.body["error"].str == trigger, kind.to!string ~ ": " ~ trigger);
            assert(rendered.errorType == editErrorKindToken(kind), kind.to!string ~ ": " ~ trigger);
            assert(!("errorType" in rendered.body), kind.to!string ~ ": " ~ trigger);
            assert(!("diagnostic" in rendered.body)
                    && !("suggestion" in rendered.body), kind.to!string ~ ": " ~ trigger);
        }
    }
    assert(markerCalls == 0 && blockCalls == 0);
}

@("boundary: remove with non-empty content logs invalid_parameter")
unittest {
    auto ctx = makeTestContext("remove_nonempty_content_token");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\n");

    string[] loggedTokens;
    auto ops = defaultEditToolOps();
    ops.logFailure = (string errorType) { loggedTokens ~= errorType; };

    auto result = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "remove", marker: "a"), ops);
    assert(!result.success, result.msg);
    auto json = parseJSON(result.msg);
    assert(json.object.length == 2, result.msg);
    assert(json["ok"].boolean == false, result.msg);
    assert(json["error"].str == "parameter mode is 'remove' but content is not empty", result.msg);
    assert(!("errorType" in json), result.msg);
    assert(!("diagnostic" in json) && !("suggestion" in json), result.msg);
    assert(loggedTokens == ["invalid_parameter"], loggedTokens.to!string);
}

@("boundary: fragmentOk with a non-replace mode logs invalid_parameter")
unittest {
    auto ctx = makeTestContext("fragment_mode_token");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\n");

    string[] loggedTokens;
    auto ops = defaultEditToolOps();
    ops.logFailure = (string errorType) { loggedTokens ~= errorType; };

    const message = "fragmentOk is only valid with replace mode (replace or replaceAll); it has no effect with remove (whole lines are deleted) or insert modes (the marker line is kept)";

    // Zero-target append: the valid no-targeting append shape, refused only
    // because fragmentOk is set - the fragmentOk check precedes it.
    auto append = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "append", fragmentOk: true), ops);
    assert(!append.success, append.msg);
    auto appendJson = parseJSON(append.msg);
    assert(appendJson.object.length == 2, append.msg);
    assert(appendJson["ok"].boolean == false, append.msg);
    assert(appendJson["error"].str == message, append.msg);
    assert(!("errorType" in appendJson), append.msg);
    assert(!("diagnostic" in appendJson) && !("suggestion" in appendJson), append.msg);
    assert(loggedTokens == ["invalid_parameter"], loggedTokens.to!string);

    auto insert = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "insert_after", marker: "a", fragmentOk: true), ops);
    assert(!insert.success, insert.msg);
    auto insertJson = parseJSON(insert.msg);
    assert(insertJson.object.length == 2, insert.msg);
    assert(insertJson["error"].str == message, insert.msg);
    assert(!("errorType" in insertJson), insert.msg);
    assert(loggedTokens == ["invalid_parameter", "invalid_parameter"], loggedTokens.to!string);
}

@("boundary: fragmentOk without marker targeting logs invalid_parameter")
unittest {
    auto ctx = makeTestContext("fragment_target_token");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\n");

    string[] loggedTokens;
    auto ops = defaultEditToolOps();
    ops.logFailure = (string errorType) { loggedTokens ~= errorType; };

    const message = "fragmentOk is only valid with marker (byMarker) targeting; it has no effect with startLine (byLine) or searchContent (byContent) targeting";

    auto byLine = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", startLine: 1, count: 1, fragmentOk: true), ops);
    assert(!byLine.success, byLine.msg);
    auto byLineJson = parseJSON(byLine.msg);
    assert(byLineJson.object.length == 2, byLine.msg);
    assert(byLineJson["error"].str == message, byLine.msg);
    assert(!("errorType" in byLineJson), byLine.msg);
    assert(loggedTokens == ["invalid_parameter"], loggedTokens.to!string);

    auto byContent = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", searchContent: "b", fragmentOk: true), ops);
    assert(!byContent.success, byContent.msg);
    auto byContentJson = parseJSON(byContent.msg);
    assert(byContentJson.object.length == 2, byContent.msg);
    assert(byContentJson["error"].str == message, byContent.msg);
    assert(!("errorType" in byContentJson), byContent.msg);
    assert(loggedTokens == ["invalid_parameter", "invalid_parameter"], loggedTokens.to!string);
}

@("boundary: an oversized multi-line marker logs invalid_parameter")
unittest {
    auto ctx = makeTestContext("oversized_marker_token");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\n");

    string[] loggedTokens;
    auto ops = defaultEditToolOps();
    ops.logFailure = (string errorType) { loggedTokens ~= errorType; };

    string[] tooLong;
    foreach (i; 0 .. 21)
        tooLong ~= "m" ~ i.to!string;

    auto result = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", marker: tooLong.join("\n")), ops);
    assert(!result.success, result.msg);
    auto json = parseJSON(result.msg);
    assert(json.object.length == 2, result.msg);
    assert(json["ok"].boolean == false, result.msg);
    assert(json["error"].str == "marker must not exceed 20 lines (got 21)", result.msg);
    assert(!("errorType" in json), result.msg);
    assert(!("diagnostic" in json) && !("suggestion" in json), result.msg);
    assert(loggedTokens == ["invalid_parameter"], loggedTokens.to!string);
}

@("boundary: a byLine verifyContent mismatch logs stale_byline_target")
unittest {
    auto ctx = makeTestContext("stale_target_token");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\n");

    string[] loggedTokens;
    auto ops = defaultEditToolOps();
    ops.logFailure = (string errorType) { loggedTokens ~= errorType; };

    auto result = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", startLine: 1, count: 1, verifyContent: "b"), ops);
    assert(!result.success, result.msg);
    auto json = parseJSON(result.msg);
    assert(json.object.length == 2, result.msg);
    assert(json["ok"].boolean == false, result.msg);
    assert(json["error"].str == "byLine verifyContent mismatch: expected target lines to match verifyContent, but found different content. Actual content:\na\n\nExpected verifyContent:\nb\n\nSuggestion: re-read the file to get current line numbers, or use byMarker/byContent targeting which searches for content rather than relying on line numbers.",
            result.msg);
    assert(!("errorType" in json), result.msg);
    assert(!("diagnostic" in json) && !("suggestion" in json), result.msg);
    assert(loggedTokens == ["stale_byline_target"], loggedTokens.to!string);
}

@("log helpers sanitize paths, resolve targeting methods, and format scope text")
unittest {
    // Structured logging helpers.
    assert(sanitizeLogPath("a/b/c.txt") == "a/b/c.txt");
    assert(sanitizeLogPath("./a/b.txt") == "a/b.txt");
    assert(sanitizeLogPath("../secret/../x.txt") == "secret/x.txt");
    assert(sanitizeLogPath("/etc/passwd") == "etc/passwd");
    assert(sanitizeLogPath("") == "(workarea)");
    assert(sanitizeLogPath("../..") == "(workarea)");

    assert(targetingMethodOf(UnifiedEditFileParams("p.txt", "x", "replace",
            startLine: 1, count: 1)) == "byLine");
    assert(targetingMethodOf(UnifiedEditFileParams("p.txt", "x", "replace",
            marker: "m")) == "byMarker");
    assert(targetingMethodOf(UnifiedEditFileParams("p.txt", "x", "replace",
            searchContent: "s")) == "byContent");
    assert(targetingMethodOf(UnifiedEditFileParams("p.txt", "x", "replace")) == "none");
    assert(targetingMethodOf(UnifiedEditFileParams("p.txt", "x", "replace")) == "none");
    assert(targetingMethodOf(UnifiedEditFileParams("p.txt", "x", "append")) == "append_eof");
    assert(targetingMethodOf(UnifiedEditFileParams("p.txt", "x", "insert_after")) == "none");
    assert(targetingMethodOf(UnifiedEditFileParams("p.txt", "x", "replace",
            startLine: 1, marker: "m")) == "none");

    assert(targetingMethodOf(UnifiedEditFileParams("p.txt", "x", "replace",
            marker: "m", scopeStart: 5, scopeEnd: 10)) == "byMarker");

    // Scope helpers.
    assert(scopeDescription(10, 20) == "within scope [10, 20]");
    assert(scopeDescription(10, -1) == "within scope from line 10");
    assert(scopeDescription(-1, 20) == "within scope up to line 20");
    assert(scopeDescription(-1, -1) == "");
    assert(appendScope("marker 'x' not found in file", -1, -1) == "marker 'x' not found in file");
    assert(appendScope("marker 'x' not found in file", 10,
            20) == "marker 'x' not found in file within scope [10, 20]");
    assert(scopeLogValue(10, 20) == "10-20");
    assert(scopeLogValue(10, -1) == "from-10");
    assert(scopeLogValue(-1, 20) == "up-to-20");
    assert(scopeLogValue(-1, -1) == "none");
}

@("editFile @ParamDescription texts state the actual line-granular semantics")
unittest {
    import std.algorithm : canFind;
    import llm.tool_call : ParamDescription;

    string descOf(string member)() {
        foreach (a; __traits(getAttributes, __traits(getMember, UnifiedEditFileParams, member)))
            static if (is(typeof(a) == ParamDescription))
                return a.value;
        assert(false, "no @ParamDescription on " ~ member);
    }

    assert(descOf!"marker".canFind("line-granular"));
    assert(descOf!"searchContent".canFind("trimmed equality"));
    assert(descOf!"mode".canFind("KEPT"));
    assert(descOf!"count".canFind("pass count=") && descOf!"count".canFind("multi-line marker"));
    assert(descOf!"replaceAll".canFind("line-granular"));
}

@(
        "integration: editFile byMarker replace with a multi-line marker behaves identically (texts changed, semantics not)")
unittest {
    auto ctx = makeTestContext("edit_marker_multiline_nf1");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "begin\nend\nafter\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X\nY", mode: "replace", marker: "begin\nend"));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "X\nY\nafter\n", content);
}

@("byLine replace replaces the correct lines with correct match metadata")
unittest {
    // === byLine + replace: replaces correct lines, returns correct metadata ===
    string[] fileLines = ["a", "b", "c", "d", "e"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X\nY", startLine: 2, count: 2);
    assert(res.lines == ["a", "X", "Y", "d", "e"], res.lines.to!string);
    assert(res.matched.matchedAt == 2);
    assert(res.matched.matchedLines == 2);
    assert(res.linesChanged == 0, res.linesChanged.to!string);
    assert(res.operations == 1);
    assert(!res.autoCountUsed);
}

@("byLine replace with identical content is an exact no-op (noOp + note)")
unittest {
    // === byLine + replace where the new content equals the replaced text: the
    // composed result is element-wise identical to the input, so it is an
    // exact no-op. Detection is sequence equality on the composed lines,
    // never the linesChanged net delta (which is 0 for real changes too:
    // replacing N lines with N different lines). ===
    string[] fileLines = ["a", "b", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "b", startLine: 2, count: 1);
    assert(res.lines == ["a", "b", "c"], res.lines.to!string);
    assert(res.linesChanged == 0, res.linesChanged.to!string);
    assert(res.noOp, "identical-content replace must set noOp");
}

@("replace with equal line count but DIFFERENT lines has linesChanged == 0 without noOp")
unittest {
    // === counterexample: the net line-count delta is neither necessary nor
    // sufficient for a no-op. ===
    string[] fileLines = ["a", "b", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "x\ny", startLine: 1, count: 2);
    assert(res.lines == ["x", "y", "c"], res.lines.to!string);
    assert(res.linesChanged == 0, res.linesChanged.to!string);
    assert(!res.noOp, "a real change must never be flagged as a no-op");
}

@("remove of consumed lines is not flagged as a no-op")
unittest {
    // A remove that consumes lines is never element-wise equal to the input.
    string[] fileLines = ["a", "b", "c", "d"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.remove, "", startLine: 2, count: 2);
    assert(res.lines == ["a", "d"], res.lines.to!string);
    assert(res.linesChanged == -2, res.linesChanged.to!string);
    assert(!res.noOp);
}

@("insert modes never set noOp, even when nothing is inserted (empty content)")
unittest {
    // Insert with empty content consumes nothing (no old-vs-new text pair to
    // compare), so it is excluded from no-op detection: nothing is consumed
    // and the no-op is self-evident from linesChanged == 0. A flag there
    // would be a special case with no audit value.
    string[] fileLines = ["a", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.append, "");
    assert(res.lines == ["a", "b"], res.lines.to!string);
    assert(res.linesChanged == 0, res.linesChanged.to!string);
    assert(!res.noOp, "insert with empty content is excluded from noOp");

    auto res2 = editFileUnifiedMemory(fileLines, EditMode.insert_before, "", startLine: 1);
    assert(res2.lines == ["a", "b"], res2.lines.to!string);
    assert(!res2.noOp, "insert with empty content is excluded from noOp");

    auto res3 = editFileUnifiedMemory(fileLines, EditMode.insert_after, "X", startLine: 1);
    assert(res3.lines == ["a", "X", "b"], res3.lines.to!string);
    assert(!res3.noOp, "insert modes never set noOp");
}

@("insert_after content's first line duplicating the kept anchor warns (anchorDuplicate)")
unittest {
    // === byMarker insert_after keeps the marker line as the anchor; when the
    // content's FIRST line equals it, the anchor text appears twice. Warn
    // only: the edit is never mutated (no magic stripping). ===
    string[] fileLines = ["m", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_after, " m\nX", marker: "m");
    // Trimmed equality on both sides: content " m" matches anchor "m".
    assert(res.anchorDuplicate, "boundary duplication must warn");
    // The composed lines keep the raw content lines (only the comparison
    // trims): content " m" stays " m" in the result.
    // The composed lines keep the raw content lines (only the comparison
    // trims): content " m" stays " m" in the result.
    assert(res.lines == ["m", " m", "X", "b"], res.lines.to!string);
    assert(!res.noOp, "insert modes never set noOp");
}

@("insert_before content's last line duplicating the kept anchor warns (anchorDuplicate)")
unittest {
    // === byMarker insert_before mirror: the content's LAST line is compared
    // against the kept anchor line. ===
    string[] fileLines = ["a", "m"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_before, "X\nm", marker: "m");
    assert(res.anchorDuplicate, "boundary duplication must warn");
    assert(res.lines == ["a", "X", "m", "m"], res.lines.to!string);
    assert(!res.noOp, "insert modes never set noOp");
}

@("byContent insert_after content's first line duplicating the block's last line warns")
unittest {
    // === byContent insert_after anchors on the matched block's LAST line; a
    // duplicated content first line warns the same way as byMarker. ===
    string[] fileLines = ["head", "foo", "bar", "tail"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_after,
            "bar\nbaz", searchContent: "foo\nbar");
    assert(res.anchorDuplicate, "boundary duplication must warn");
    assert(res.lines == ["head", "foo", "bar", "bar", "baz", "tail"], res.lines.to!string);
}

@("byContent insert_before content's last line duplicating the block's first line warns")
unittest {
    // === byContent insert_before mirror: anchors on the block's FIRST line. ===
    string[] fileLines = ["head", "foo", "bar", "tail"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_before,
            "baz\nfoo", searchContent: "foo\nbar");
    assert(res.anchorDuplicate, "boundary duplication must warn");
    assert(res.lines == ["head", "baz", "foo", "foo", "bar", "tail"], res.lines.to!string);
}

@("non-duplicating inserts stay silent (no anchorDuplicate flag or note)")
unittest {
    // === Only the content's boundary line is compared against the anchor:
    // a later interior duplicate does NOT warn, and ordinary inserts are
    // never flagged. ===
    string[] fileLines = ["m", "b"];

    // Interior duplication: content's SECOND line equals the anchor — the
    // first line does not, so no warning.
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_after, "X\nm", marker: "m");
    assert(!res.anchorDuplicate, "only the boundary line is compared");
    assert(res.lines == ["m", "X", "m", "b"], res.lines.to!string);

    // Ordinary insert, nothing in common with the anchor.
    auto res2 = editFileUnifiedMemory(fileLines, EditMode.insert_after, "X", marker: "m");
    assert(!res2.anchorDuplicate, "ordinary inserts must stay silent");
    assert(res2.lines == ["m", "X", "b"], res2.lines.to!string);

    // byContent insert with no boundary duplication.
    string[] fileLines2 = ["head", "foo", "bar"];
    auto res3 = editFileUnifiedMemory(fileLines2, EditMode.insert_after,
            "new\nlines", searchContent: "foo\nbar");
    assert(!res3.anchorDuplicate, "ordinary inserts must stay silent");
    assert(res3.lines == ["head", "foo", "bar", "new", "lines"], res3.lines.to!string);
}

@("targeted append (insert_after's alias) warns on anchor duplication like insert_after")
unittest {
    // === append shares the engine's insert_after case, so a marker-anchored
    // append with a duplicating content boundary line warns the same way. ===
    string[] fileLines = ["m", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.append, "m\nX", marker: "m");
    assert(res.anchorDuplicate, "append is insert_after's alias and must warn");
    assert(res.lines == ["m", "m", "X", "b"], res.lines.to!string);
    assert(!res.noOp, "insert modes never set noOp");
}

@("byMarker replaceAll with identical content at every occurrence is an exact no-op")
unittest {
    // The replaceAll loop's composed result must be compared against the
    // ORIGINAL lines (the appender output), not just per occurrence.
    string[] fileLines = ["m", "keep", "m"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "m", marker: "m",
            replaceAll: true);
    assert(res.lines == ["m", "keep", "m"], res.lines.to!string);
    assert(res.linesChanged == 0, res.linesChanged.to!string);
    assert(res.operations == 2, res.operations.to!string);
    assert(res.noOp, "replaceAll composing an identical file must set noOp");
}

@("byContent replace with count omitted and identical content: noOp coexists with autoCount")
unittest {
    // autoCount (count auto-derived from the matched block size) and noOp CAN
    // coexist: a byContent replace with count omitted whose content equals the
    // matched block. Both flags are set; the shared `note` slot is combined at
    // the tool layer (engine-level note stays the autoCount derivation note).
    string[] fileLines = ["head", "foo", "bar", "tail"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "foo\nbar",
            searchContent: "foo\nbar");
    assert(res.lines == ["head", "foo", "bar", "tail"], res.lines.to!string);
    assert(res.linesChanged == 0, res.linesChanged.to!string);
    assert(res.autoCountUsed, "count auto-derived from the matched block size");
    assert(res.noOp, "identical-content replace must set noOp");
}

@("byMarker replace with multi-line content and explicit count replaces that many lines")
unittest {
    string[] fileLines = ["a", "marker", "b", "c", "d"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X\nY\nZ",
            marker: "marker", count: 3);
    assert(res.lines == ["a", "X", "Y", "Z", "d"], res.lines.to!string);
    assert(res.matched.matchedAt == 2);
    assert(res.matched.matchedLines == 3, res.matched.matchedLines.to!string);
    assert(!res.autoCountUsed);
    assert(res.note.empty);
    assert(res.linesChanged == 0, res.linesChanged.to!string);
}

@("byMarker replace with single-line content and no count defaults to count=1")
unittest {
    // === byMarker + replace + single-line content + no count → count=1 ===
    string[] fileLines = ["a", "marker", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X", marker: "marker");
    assert(res.lines == ["a", "X", "b"], res.lines.to!string);
    assert(res.matched.matchedLines == 1);
    assert(!res.autoCountUsed);
}

@("byMarker replace with multi-line content and explicit count=1 replaces only the anchor line")
unittest {
    // === byMarker + replace + multi-line content + explicit count=1 ===
    string[] fileLines = ["a", "marker", "b", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X\nY",
            marker: "marker", count: 1);
    assert(res.lines == ["a", "X", "Y", "b", "c"], res.lines.to!string);
    assert(res.matched.matchedLines == 1);
    assert(!res.autoCountUsed);
}

@("byMarker replace with explicit count larger than the content replaces that many lines")
unittest {
    // === byMarker + replace + explicit count > content lines ===
    string[] fileLines = ["a", "marker", "b", "c", "d"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X", marker: "marker", count: 3);
    assert(res.lines == ["a", "X", "d"], res.lines.to!string);
    assert(res.linesChanged == -2, res.linesChanged.to!string);
    assert(res.matched.matchedLines == 3);
}

@("byMarker replace with multi-line content and no count errors with auto-count guidance")
unittest {
    // The missing-count error takes precedence over a potential EOF range failure.
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "marker", "b"], EditMode.replace, "X\nY\nZ", marker: "marker");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("marker matches 1 line but content has 3 lines"), e.msg);
        assert(e.msg.canFind("pass count=3"), e.msg);
    }
    assert(threw, "multi-line replacement without count must throw");
}

@(
        "a marker of exactly maxMarkerLines succeeds while max+1 lines reject with invalidParameter and its exact message")
unittest {
    string[] markerLines;
    foreach (i; 0 .. 20)
        markerLines ~= "m" ~ i.to!string;
    string[] fileLines = ["head"] ~ markerLines ~ ["tail"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X", marker: markerLines.join(
            "\n"));
    assert(res.lines == ["head", "X", "tail"], res.lines.to!string);
    assert(res.autoCountUsed, res.note);

    string[] tooLong;
    foreach (i; 0 .. 21)
        tooLong ~= "m" ~ i.to!string;
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace, "X", marker: tooLong.join("\n"));
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        assert(e.msg == "marker must not exceed 20 lines (got 21)", e.msg);
    }
    assert(threw);
}

@("single-line marker with multi-line replace content and omitted count rejects with autoCountRequired and its exact guidance")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "marker", "b"], EditMode.replace, "X\nY\nZ", marker: "marker");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.autoCountRequired, e.msg);
        assert(e.msg == "marker matches 1 line but content has 3 lines; pass count=3 to replace 3 lines starting at the marker, or use a multi-line marker to auto-size the target",
                e.msg);
    }
    assert(threw);
}

@("byMarker replaceAll misses reject with searchNotFound with and without scope text")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "X", marker: "zzz", replaceAll: true);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.searchNotFound, e.msg);
        assert(e.msg == "marker 'zzz' not found in file", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "marker", "b"], EditMode.replace, "X",
                marker: "marker", replaceAll: true, scopeStart: 1, scopeEnd: 1);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.searchNotFound, e.msg);
        assert(e.msg == "marker 'marker' not found in file within scope [1, 1]", e.msg);
    }
    assert(threw);
}

@(
        "byMarker single and multi-line default-path misses reject with searchNotFound including scope text")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "X", marker: "zzz");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.searchNotFound, e.msg);
        assert(e.msg == "marker 'zzz' not found in file", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "foo", "bar", "b"], EditMode.replace,
                "X", marker: "foo\nnope");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.searchNotFound, e.msg);
        assert(e.msg == "marker 'foo' (+1 more lines) not found in file", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "m", "b"], EditMode.replace, "X", marker: "m", scopeEnd: 1);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.searchNotFound, e.msg);
        assert(e.msg == "marker 'm' not found in file within scope up to line 1", e.msg);
    }
    assert(threw);
}

@("byMarker matchIndex beyond the available occurrences rejects with matchIndexOutOfBounds for zero and some occurrences")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "X", marker: "zzz", matchIndex: 2);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.matchIndexOutOfBounds, e.msg);
        assert(e.msg == "matchIndex=2 but only 0 occurrences of marker 'zzz' were found", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "m", "m"], EditMode.replace, "X", marker: "m", matchIndex: 3);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.matchIndexOutOfBounds, e.msg);
        assert(e.msg == "matchIndex=3 but only 2 occurrences of marker 'm' were found", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "foo", "bar", "b"], EditMode.replace, "X",
                marker: "foo\nbar", matchIndex: 2);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.matchIndexOutOfBounds, e.msg);
        assert(e.msg == "matchIndex=2 but only 1 occurrence of marker 'foo' (+1 more lines) was found",
                e.msg);
    }
    assert(threw);
}

@(
        "byMarker replaceAll with a real match whose target count exceeds the file rejects with rangeOutOfBounds")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "m"], EditMode.replace, "X", marker: "m",
                count: 5, replaceAll: true);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "marker at line 2 with count 5 exceeds file length", e.msg);
    }
    assert(threw);
}

@(
        "byMarker default and nth-occurrence target counts that exceed the file reject with rangeOutOfBounds")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "m"], EditMode.replace, "X", marker: "m", count: 5);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "marker at line 2 with count 5 exceeds file length", e.msg);
    }
    assert(threw);

    // nth-occurrence path (matchIndex=2): the marker at line 3 with count 4
    // would reach past the 3-line file.
    threw = false;
    try {
        editFileUnifiedMemory(["m", "x", "m"], EditMode.replace, "X", marker: "m",
                count: 4, matchIndex: 2);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "marker at line 3 with count 4 exceeds file length", e.msg);
    }
    assert(threw);
}

@(
        "byMarker fragment-guard refusals reject with fragmentGuard for single and replaceAll while fragmentOk succeeds")
unittest {
    string[] fileLines = ["int config = compute(a, b, c, d);", "end"];

    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace,
                "int config = compute(x, y);", marker: "compute(a, b, c, d)");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.fragmentGuard, e.msg);
        assert(e.msg.canFind("matched as a strict substring inside longer line(s)"), e.msg);
        assert(e.msg.canFind("line 1: 'int config = compute(a, b, c, d);'"), e.msg);
    }
    assert(threw);

    string[] multiFrag = ["x compute1 y", "compute1", "end"];
    threw = false;
    try {
        editFileUnifiedMemory(multiFrag, EditMode.replace, "Z", marker: "compute1",
                replaceAll: true);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.fragmentGuard, e.msg);
        assert(e.msg.canFind("line 1: 'x compute1 y'"), e.msg);
    }
    assert(threw);

    auto res = editFileUnifiedMemory(fileLines, EditMode.replace,
            "int config = compute(x, y);", marker: "compute(a, b, c, d)", fragmentOk: true);
    assert(res.lines == ["int config = compute(x, y);", "end"], res.lines.to!string);
    assert(res.fragmentLinesReplaced == 1, res.fragmentLinesReplaced.to!string);

    auto resAll = editFileUnifiedMemory(multiFrag, EditMode.replace, "Z",
            marker: "compute1", replaceAll: true, fragmentOk: true);
    assert(resAll.lines == ["Z", "Z", "end"], resAll.lines.to!string);
    // Only the first occurrence is a fragment: the second match IS the whole
    // line, so it contributes no fragment line.
    assert(resAll.fragmentLinesReplaced == 1, resAll.fragmentLinesReplaced.to!string);
}

@("findFragmentLines internal array mismatch raises a generic exception")
unittest {
    bool threw = false;
    bool typed = false;
    try {
        findFragmentLines(["a"], [], 1);
    } catch (EditException e) {
        typed = true;
    } catch (Exception e) {
        threw = true;
        assert(e.msg == "findFragmentLines: 1 match lines but 0 verified marker lines", e.msg);
    }
    assert(threw && !typed);
}

@(
        "whitespace-only byContent blocks reject with invalidParameter while empty searchContent stays missingTargeting")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "X", searchContent: " \n\t ");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        assert(e.msg == "searchContent must contain at least one non-empty line (all lines are empty or whitespace)",
                e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "X", searchContent: "   ");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        assert(e.msg == "searchContent must contain at least one non-empty line (all lines are empty or whitespace)",
                e.msg);
    }
    assert(threw);

    // An empty string remains a missing-target failure.
    threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "X", searchContent: "");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.missingTargeting, e.msg);
        assert(e.msg.canFind("no targeting method specified"), e.msg);
    }
    assert(threw);
}

@(
        "byContent replaceAll with a positive explicit count rejects with invalidParameter while an omitted count succeeds")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "foo", "b", "foo"], EditMode.replace, "X",
                searchContent: "foo", replaceAll: true, count: 1);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        assert(e.msg == "explicit count is not supported with replaceAll and byContent; each occurrence replaces the full matched block (omit count, or use byMarker with count for fixed-size blocks)",
                e.msg);
    }
    assert(threw);

    auto res = editFileUnifiedMemory(["a", "foo", "b", "foo"],
            EditMode.replace, "X", searchContent: "foo", replaceAll: true);
    assert(res.lines == ["a", "X", "b", "X"], res.lines.to!string);
    assert(res.operations == 2, res.operations.to!string);
}

@("byContent replaceAll misses reject with searchNotFound with and without scope text")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "X", searchContent: "zzz",
                replaceAll: true);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.searchNotFound, e.msg);
        assert(e.msg == "search block not found in file", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "foo", "b"], EditMode.replace, "X",
                searchContent: "zzz", replaceAll: true, scopeStart: 2, scopeEnd: 3);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.searchNotFound, e.msg);
        assert(e.msg == "search block not found in file within scope [2, 3]", e.msg);
    }
    assert(threw);
}

@("byContent single and default-path misses reject with searchNotFound including scope text")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "X", searchContent: "zzz");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.searchNotFound, e.msg);
        assert(e.msg == "search block not found in file", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "foo", "bar", "b"], EditMode.replace, "X",
                searchContent: "foo\nnope");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.searchNotFound, e.msg);
        assert(e.msg == "search block not found in file", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "foo", "b"], EditMode.replace, "X",
                searchContent: "zzz", scopeEnd: 1);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.searchNotFound, e.msg);
        assert(e.msg == "search block not found in file within scope up to line 1", e.msg);
    }
    assert(threw);
}

@("byContent matchIndex beyond the available occurrences rejects with matchIndexOutOfBounds for zero and some occurrences")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "X", searchContent: "zzz",
                matchIndex: 2);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.matchIndexOutOfBounds, e.msg);
        assert(e.msg == "matchIndex=2 but only 0 occurrences of the search block were found", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "foo", "b", "foo"], EditMode.replace, "X",
                searchContent: "foo", matchIndex: 3);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.matchIndexOutOfBounds, e.msg);
        assert(e.msg == "matchIndex=3 but only 2 occurrences of the search block were found", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "foo", "b"], EditMode.replace, "X",
                searchContent: "foo", matchIndex: 2);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.matchIndexOutOfBounds, e.msg);
        assert(e.msg == "matchIndex=2 but only 1 occurrence of the search block was found", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["foo", "b", "foo"], EditMode.replace, "X",
                searchContent: "foo", matchIndex: 2, scopeStart: 2, scopeEnd: 3);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.matchIndexOutOfBounds, e.msg);
        assert(e.msg == "matchIndex=2 but only 1 occurrence of the search block was found within scope [2, 3]",
                e.msg);
    }
    assert(threw);
}

@(
        "byContent replace with an explicit count beyond the file rejects with rangeOutOfBounds and the exact message")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "foo", "b"], EditMode.replace, "X",
                searchContent: "foo", count: 5);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "byContent target at line 2 with count 5 exceeds file length", e.msg);
    }
    assert(threw);

    auto res = editFileUnifiedMemory(["a", "foo", "b"], EditMode.replace, "X",
            searchContent: "foo", count: 2);
    assert(res.lines == ["a", "X"], res.lines.to!string);
}

@("byContent replace finds the block by trimmed equality")
unittest {
    // === byContent + replace: block found by trimmed equality ===
    string[] fileLines = ["a", "foo() {", "  bar();", "}", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "new()",
            searchContent: "foo() {\n  bar();\n}");
    assert(res.lines == ["a", "new()", "b"], res.lines.to!string);
    assert(res.matched.matchedAt == 2);
    assert(res.matched.matchedLines == 3, res.matched.matchedLines.to!string);
}

@("byContent replaceAll replaces every non-overlapping occurrence")
unittest {
    // === byContent + replaceAll: all occurrences replaced, non-overlapping ===
    string[] fileLines = ["x", "foo", "y", "foo", "z"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "bar",
            searchContent: "foo", replaceAll: true);
    assert(res.lines == ["x", "bar", "y", "bar", "z"], res.lines.to!string);
    assert(res.operations == 2, res.operations.to!string);
    assert(res.matched.matchedAt == 2);
}

@("byContent replaceAll never re-matches replacement text that contains the pattern")
unittest {
    // === byContent + replaceAll is non-overlapping: replacement content that
    // contains the search pattern is not re-matched ===
    string[] fileLines = ["a", "b", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "b\nx",
            searchContent: "b", replaceAll: true);
    assert(res.lines == ["a", "b", "x", "c"], res.lines.to!string);
    assert(res.operations == 1, res.operations.to!string);
}

@("byMarker replaceAll replaces each marker line")
unittest {
    // === byMarker + replaceAll: each marker line replaced ===
    string[] fileLines = ["a", "marker", "b", "marker", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X", marker: "marker",
            replaceAll: true);
    assert(res.lines == ["a", "X", "b", "X", "c"], res.lines.to!string);
    assert(res.operations == 2);
    assert(res.matched.matchedAt == 2);
}

@("byMarker replace with a single-line fragment marker is refused without fragmentOk and reports the replaced lines with it")
unittest {
    // === byMarker + replace: the marker matched as a strict substring inside
    // a longer line, so a whole-line replace would destroy the rest of that
    // line (13-line config.d incident). Refused before any change by default;
    // with fragmentOk=true the WHOLE line is replaced and the count is echoed. ===
    string[] fileLines = ["int config = compute(a, b, c, d);", "end"];
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace,
                "int config = compute(x, y);", marker: "compute(a, b, c, d)");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("matched as a strict substring inside longer line"), e.msg);
        assert(e.msg.canFind("line 1: 'int config = compute(a, b, c, d);'"), e.msg);
        assert(e.msg.canFind("fragmentOk=true"), e.msg);
    }
    assert(threw, "fragment marker replace must be refused by default");

    auto res = editFileUnifiedMemory(fileLines, EditMode.replace,
            "int config = compute(x, y);", marker: "compute(a, b, c, d)", fragmentOk: true);
    assert(res.lines == ["int config = compute(x, y);", "end"], res.lines.to!string);
    assert(res.fragmentLinesReplaced == 1, res.fragmentLinesReplaced.to!string);
}

@("byMarker replace with a multi-line marker whose verified trailing line strictly contains its marker line is refused")
unittest {
    // === multi-line marker: both lines are verified as substrings; the
    // trailing file line is strictly longer than its marker line, so the text
    // outside the trailing match is destroyed by the replace. Exact equality
    // (anchor and trailing line) is NOT a fragment: the edit proceeds. ===
    string[] fileLines = ["begin foo bar", "end baz qux", "after"];
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace, "X\nY", marker: "foo\nend");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("matched as a strict substring inside longer line"), e.msg);
        assert(e.msg.canFind("line 1: 'begin foo bar'"), e.msg);
        assert(e.msg.canFind("line 2: 'end baz qux'"), e.msg); // both offending lines listed
    }
    assert(threw, "multi-line fragment marker replace must be refused");

    auto res = editFileUnifiedMemory(["foo", "end", "after"], EditMode.replace,
            "X\nY", marker: "foo\nend");
    assert(res.lines == ["X", "Y", "after"], res.lines.to!string);
    assert(res.fragmentLinesReplaced == 0, res.fragmentLinesReplaced.to!string);
}

@("fragmentOk with byContent, byLine, or non-replace modes errors as invalid")
unittest {
    // === Validity mirror of resolveTargeting: fragmentOk acknowledges a
    // byMarker replace-only hazard, so it must be rejected with the other
    // targeting methods and with the modes it has no effect in. ===
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", searchContent: "b",
                fragmentOk: true);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("fragmentOk"), e.msg);
        assert(e.msg.canFind("byContent"), e.msg);
    }
    assert(threw, "fragmentOk with byContent must error");

    threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", startLine: 1, fragmentOk: true);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("fragmentOk"), e.msg);
        assert(e.msg.canFind("byLine"), e.msg);
    }
    assert(threw, "fragmentOk with byLine must error");

    threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.append, "x", marker: "b", fragmentOk: true);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("fragmentOk"), e.msg);
        assert(e.msg.canFind("replace mode"), e.msg);
    }
}

@("fragmentOk with append and no targeting is rejected instead of silently appending")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.append, "x", fragmentOk: true);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("fragmentOk is only valid with replace mode"), e.msg);
    }
    assert(threw, "fragmentOk with append and no targeting must error");
}

@(
        "byLine + replaceAll + fragmentOk surfaces the replaceAll contradiction, not the fragmentOk error")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", startLine: 1,
                count: 1, replaceAll: true, fragmentOk: true);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("replaceAll is not supported with byLine"), e.msg);
    }
    assert(threw, "byLine + replaceAll + fragmentOk must surface the replaceAll error");
}

@("fragmentOk with replace and no targeting keeps the no-targeting error")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", fragmentOk: true);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("no targeting method specified"), e.msg);
    }
    assert(threw, "fragmentOk with replace and no targeting must keep the no-targeting error");
}

@("byMarker matchIndex=2 refused when the targeted occurrence is a fragment")
unittest {
    // === Single-occurrence path with matchIndex > 1: occurrence 1 is an exact
    // match, occurrence 2 is a fragment - the guard refuses and reports the
    // occurrence-2 line (the replaceAll variant is covered above). ===
    string[] fileLines = ["foo", "pre foo post"];
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace, "X", marker: "foo", matchIndex: 2);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("matched as a strict substring inside longer line"), e.msg);
        assert(e.msg.canFind("line 2: 'pre foo post'"), e.msg);
    }
    assert(threw, "matchIndex=2 onto a fragment occurrence must be refused");
}

@("byMarker replaceAll sums fragmentLinesReplaced and refuses on the first offending occurrence")
unittest {
    // === replaceAll with fragmentOk=true: the guard is checked per occurrence
    // and the per-match counts are SUMMED into the echo. The guard fires on the
    // FIRST offending match: occurrence 1 is an exact match, occurrence 2 is a
    // fragment - the whole edit is still refused. ===
    string[] fileLines = ["pre foo post", "mid", "pre foo again post"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X", marker: "foo",
            replaceAll: true, fragmentOk: true);
    assert(res.lines == ["X", "mid", "X"], res.lines.to!string);
    assert(res.operations == 2, res.operations.to!string);
    assert(res.fragmentLinesReplaced == 2, res.fragmentLinesReplaced.to!string);

    string[] mixed = ["foo", "pre foo post"];
    bool threw = false;
    try {
        editFileUnifiedMemory(mixed, EditMode.replace, "X", marker: "foo", replaceAll: true);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("line 2: 'pre foo post'"), e.msg);
    }
    assert(threw, "replaceAll must refuse on the first offending occurrence");
}

@("integration: the config.d-style fragment incident is refused without fragmentOk and the whole line is replaced with it")
unittest {
    // === 13-line config.d incident end-to-end: marker "computeValue" matched
    // as a strict substring inside the long signature line; count=13 would
    // replace the whole file from that line down. Refused without fragmentOk
    // (nothing written); with it the WHOLE line is replaced and the remainder
    // is intact. dryRun previews get the same refusal. ===
    auto ctx = makeTestContext("fragment_incident");
    scope (exit)
        ctx.teardown;

    string[] configLines = [
        "module my.config;", "import std.stdio;",
        "int computeValue(int alpha, int beta, int gamma, int delta) {",
        "    return alpha + beta + gamma + delta;", "}", "", "void main() {",
        "    import std.conv : to;", "    const total = computeValue(1, 2, 3, 4);",
        "    writeln(total.to!string);", "}", "", "int helper(int a, int b) {",
        "    return a * b;", "}", "// end of file",
    ];
    createTestFile(ctx, "config.d", configLines.join("\n") ~ "\n");

    auto refused = editFile(ctx, UnifiedEditFileParams(path: "config.d", content: "int computeValue(int x, int y) {",
            mode: "replace", marker: "computeValue", count: 13));
    assert(!refused.success, refused.msg);
    assert(refused.msg.canFind("matched as a strict substring inside longer line"), refused.msg);
    assert(refused.msg.canFind("line 3: 'int computeValue(int alpha"), refused.msg);
    assert(refused.msg.canFind("fragmentOk=true"), refused.msg);
    assert(readTestFile(ctx, "config.d") == configLines.join("\n") ~ "\n",
            "refused edit must not write");

    auto dryRun = editFile(ctx, UnifiedEditFileParams(path: "config.d", content: "int computeValue(int x, int y) {",
            mode: "replace", marker: "computeValue", count: 13, dryRun: true));
    assert(!dryRun.success, dryRun.msg);
    assert(dryRun.msg.canFind("matched as a strict substring inside longer line"), dryRun.msg);
    assert(readTestFile(ctx, "config.d") == configLines.join("\n") ~ "\n",
            "dryRun refusal must not write");

    auto ok = editFile(ctx, UnifiedEditFileParams(path: "config.d", content: "int computeValue(int x, int y) {",
            mode: "replace", marker: "computeValue", count: 13, fragmentOk: true));
    assert(ok.success, ok.msg);
    auto json = parseJSON(ok.msg);
    assert(json["fragmentLinesReplaced"].integer == 1, ok.msg);
    assert(readTestFile(ctx,
            "config.d") == "module my.config;\nimport std.stdio;\nint computeValue(int x, int y) {\n// end of file\n",
            readTestFile(ctx, "config.d"));
}

@("append with byMarker keeps the marker line and inserts after it")
unittest {
    // === append with byMarker keeps the marker line ===
    string[] fileLines = ["a", "marker", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.append, "X", marker: "marker");
    assert(res.lines == ["a", "marker", "X", "b"], res.lines.to!string);
    assert(res.matched.matchedAt == 2);
}

@("insert_before with byContent inserts before the matched block")
unittest {
    // === insert_before with byContent inserts before the matched block ===
    string[] fileLines = ["a", "foo", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_before, "X", searchContent: "foo");
    assert(res.lines == ["a", "X", "foo", "b"], res.lines.to!string);
}

@("remove with byContent deletes the matched block")
unittest {
    // === remove with byContent deletes the matched block ===
    string[] fileLines = ["a", "foo", "bar", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.remove, "", searchContent: "foo\nbar");
    assert(res.lines == ["a", "b"], res.lines.to!string);
    assert(res.linesChanged == -2);
}

@("byContent with explicit count extends the replaced range")
unittest {
    string[] fileLines = ["a", "foo", "bar", "baz", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X",
            searchContent: "foo", count: 3);
    assert(res.lines == ["a", "X", "b"], res.lines.to!string);
    assert(res.matched.matchedLines == 3);
}

@("empty content in replace mode deletes the targeted line")
unittest {
    string[] fileLines = ["a", "marker", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "", marker: "marker");
    assert(res.lines == ["a", "b"], res.lines.to!string);
    assert(res.linesChanged == -1);
}

@("ambiguous targeting with multiple methods errors naming both")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", startLine: 1, marker: "a");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("ambiguous"), e.msg);
        assert(e.msg.canFind("startLine") && e.msg.canFind("marker"), e.msg);
    }
    assert(threw);
}

@("missing targeting method errors out")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("no targeting method"), e.msg);
    }
    assert(threw);
}

@("append with no targeting appends at the end with matchedAt one past the last line")
unittest {
    // === append with NO targeting: appends at the end of the file ===
    // Zero targeting + mode=append is a pure insertion one past the last
    // line. matchedAt is the 1-based line where the new content starts
    // (fileLines.length + 1) - deliberately DIVERGENT from byLine, which at
    // EOF (startLine == file length) reports the ANCHOR line (length); the
    // difference is documented in editFile's @Function description.
    string[] fileLines = ["a", "b", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.append, "X");
    assert(res.lines == ["a", "b", "c", "X"], res.lines.to!string);
    assert(res.matched.matchedAt == 4, res.matched.to!string);
    assert(res.matched.matchedLines == 1, res.matched.to!string);
    assert(res.linesChanged == 1, res.linesChanged.to!string);
    assert(!res.autoCountUsed);
}

@("byLine append at EOF reports the anchor line as matchedAt")
unittest {
    string[] fileLines = ["a", "b", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.append, "X", startLine: 3);
    assert(res.lines == ["a", "b", "c", "X"], res.lines.to!string);
    assert(res.matched.matchedAt == 3, res.matched.to!string);
}

@("append with no targeting on an empty file inserts at line 1")
unittest {
    auto res = editFileUnifiedMemory([], EditMode.append, "X");
    assert(res.lines == ["X"], res.lines.to!string);
    assert(res.matched.matchedAt == 1, res.matched.to!string);
    assert(res.linesChanged == 1, res.linesChanged.to!string);
}

@("no targeting with non-append modes fails with the use mode=append hint")
unittest {
    foreach (mode; [
        EditMode.replace, EditMode.insert_after, EditMode.insert_before,
        EditMode.remove
    ]) {
        bool threw = false;
        try {
            editFileUnifiedMemory(["a"], mode, mode == EditMode.remove ? "" : "x");
        } catch (Exception e) {
            threw = true;
            assert(e.msg.canFind("no targeting method"), e.msg);
            assert(e.msg.canFind("mode=append with no targeting"), e.msg);
        }
        assert(threw);
    }
}

@("byMarker not found errors out")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", marker: "zzz");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("not found"), e.msg);
    }
    assert(threw);
}

@("byContent not found errors out")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", searchContent: "zzz");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("not found"), e.msg);
    }
    assert(threw);
}

@("replaceAll with byLine targeting is not supported")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", startLine: 1,
                count: 1, replaceAll: true);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("replaceAll"), e.msg);
    }
    assert(threw);
}

@("replaceAll with insert modes is not supported")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.append, "x", marker: "a", replaceAll: true);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("replaceAll"), e.msg);
    }
    assert(threw);
}

@("matchIndex=2 targets the second occurrence with byMarker")
unittest {
    string[] fileLines = ["a", "b", "a", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "a", matchIndex: 2);
    assert(res.lines == ["a", "b", "x", "c"], res.lines.to!string);
    assert(res.matched.matchedAt == 3, res.matched.matchedAt.to!string);
    assert(res.matched.matchedLines == 1);
}

@("matchIndex=3 targets the third occurrence with byContent")
unittest {
    string[] fileLines = ["foo", "bar", "foo", "bar", "foo", "bar", "end"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X",
            searchContent: "foo\nbar", matchIndex: 3);
    assert(res.lines == ["foo", "bar", "foo", "bar", "X", "end"], res.lines.to!string);
    assert(res.matched.matchedAt == 5, res.matched.matchedAt.to!string);
    assert(res.matched.matchedLines == 2);
}

@("matchIndex out of range with byMarker reports the actual occurrence count")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b", "a"], EditMode.replace, "x", marker: "a", matchIndex: 3);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("matchIndex=3") && e.msg.canFind("2 occurrences"), e.msg);
    }
    assert(threw);
}

@("matchIndex out of range with byContent reports the actual occurrence count")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["foo", "bar", "foo"], EditMode.replace, "x",
                searchContent: "foo\nbar", matchIndex: 2);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("matchIndex=2") && e.msg.canFind("1 occurrence"), e.msg);
    }
    assert(threw);
}

@("matchIndex greater than 1 combined with replaceAll is rejected")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "a"], EditMode.replace, "x", marker: "a",
                replaceAll: true, matchIndex: 2);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("matchIndex") && e.msg.canFind("replaceAll"), e.msg);
    }
    assert(threw);
}

@("byLine replaceAll error takes precedence over a matchIndex violation")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", startLine: 1,
                count: 1, replaceAll: true, matchIndex: 2);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("replaceAll is not supported with byLine"), e.msg);
    }
    assert(threw);
}

@("matchIndex is ignored with byLine targeting")
unittest {
    string[] fileLines = ["a", "b", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "x",
            startLine: 2, count: 1, matchIndex: 2);
    assert(res.lines == ["a", "x", "c"], res.lines.to!string);
    assert(res.matched.matchedAt == 2);
}

@("scope finds a byMarker inside the scope range")
unittest {
    string[] fileLines = ["a", "target", "c", "d"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "target",
            scopeStart: 2, scopeEnd: 3);
    assert(res.lines == ["a", "x", "c", "d"], res.lines.to!string);
    assert(res.matched.matchedAt == 2, res.matched.matchedAt.to!string);
}

@("byMarker outside the scope range is not found with a scope-mentioning error")
unittest {
    string[] fileLines = ["target", "b", "c", "d"];
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "target",
                scopeStart: 2, scopeEnd: 4);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("not found"), e.msg);
        assert(e.msg.canFind("within scope [2, 4]"), e.msg);
    }
    assert(threw);
}

@("byMarker after scopeEnd is not found")
unittest {
    string[] fileLines = ["a", "b", "c", "target"];
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "target",
                scopeStart: 1, scopeEnd: 3);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("within scope [1, 3]"), e.msg);
    }
    assert(threw);
}

@("scopeStart alone searches from that line to EOF")
unittest {
    string[] fileLines = ["target", "b", "c", "target2"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "target2",
            scopeStart: 4);
    assert(res.lines == ["target", "b", "c", "x"], res.lines.to!string);
    assert(res.matched.matchedAt == 4, res.matched.matchedAt.to!string);
}

@("scopeEnd alone searches from line 1 to that line")
unittest {
    string[] fileLines = ["a", "target", "c", "target2"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "target",
            scopeEnd: 2);
    assert(res.lines == ["a", "x", "c", "target2"], res.lines.to!string);
    assert(res.matched.matchedAt == 2, res.matched.matchedAt.to!string);
}

@("scope finds a byContent block inside the scope range")
unittest {
    string[] fileLines = ["foo", "bar", "baz", "end"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X",
            searchContent: "bar\nbaz", scopeStart: 2, scopeEnd: 3);
    assert(res.lines == ["foo", "X", "end"], res.lines.to!string);
    assert(res.matched.matchedAt == 2, res.matched.matchedAt.to!string);
}

@("byContent block outside the scope range is not found with a scope-mentioning error")
unittest {
    string[] fileLines = ["foo", "bar", "baz", "end"];
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace, "X", searchContent: "foo\nbar",
                scopeStart: 2, scopeEnd: 4);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("not found"), e.msg);
        assert(e.msg.canFind("within scope [2, 4]"), e.msg);
    }
    assert(threw);
}

@("a block anchored inside the scope may extend past scopeEnd")
unittest {
    string[] fileLines = ["foo", "bar", "baz", "qux", "end"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X",
            searchContent: "bar\nbaz\nqux", scopeStart: 2, scopeEnd: 2);
    assert(res.lines == ["foo", "X", "end"], res.lines.to!string);
    assert(res.matched.matchedAt == 2, res.matched.matchedAt.to!string);
    assert(res.matched.matchedLines == 3, res.matched.matchedLines.to!string);
}

@("scopeEnd beyond EOF clamps to the file end")
unittest {
    string[] fileLines = ["a", "target", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "target",
            scopeStart: 1, scopeEnd: 100);
    assert(res.lines == ["a", "x", "c"], res.lines.to!string);
    assert(res.matched.matchedAt == 2);
}

@("scopeStart beyond EOF is not found with a scope-mentioning error")
unittest {
    string[] fileLines = ["a", "b", "c"];
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "b",
                scopeStart: 10, scopeEnd: 20);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("not found"), e.msg);
        assert(e.msg.canFind("within scope [10, 20]"), e.msg);
    }
    assert(threw);
}

@("empty file with a scope is not found with a scope-mentioning error")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(cast(string[])[], EditMode.replace, "x", marker: "b",
                scopeStart: 1, scopeEnd: 5);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("not found"), e.msg);
        assert(e.msg.canFind("within scope [1, 5]"), e.msg);
    }
    assert(threw);
}

@("scopeStart greater than scopeEnd is a validation error")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", marker: "a",
                scopeStart: 10, scopeEnd: 5);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("scopeStart") && e.msg.canFind("<= scopeEnd"), e.msg);
    }
    assert(threw);
}

@("scopeStart below 1 is a validation error")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", marker: "a", scopeStart: 0);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("scopeStart 0 must be >= 1"), e.msg);
    }
    assert(threw);
}

@("scopeEnd below 1 is a validation error")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", marker: "a", scopeEnd: 0);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("scopeEnd 0 must be >= 1"), e.msg);
    }
    assert(threw);
}

@("scope is ignored with byLine targeting")
unittest {
    string[] fileLines = ["a", "b", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "x",
            startLine: 2, count: 1, scopeStart: 1, scopeEnd: 1);
    assert(res.lines == ["a", "x", "c"], res.lines.to!string);
    assert(res.matched.matchedAt == 2);
}

@("scope plus matchIndex targets the nth occurrence within the scope")
unittest {
    string[] fileLines = ["a", "a", "a", "a"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "a",
            matchIndex: 2, scopeStart: 2, scopeEnd: 4);
    assert(res.lines == ["a", "a", "x", "a"], res.lines.to!string);
    assert(res.matched.matchedAt == 3, res.matched.matchedAt.to!string);
}

@("scope plus matchIndex out of range counts only in-scope occurrences")
unittest {
    string[] fileLines = ["a", "a", "a", "a"];
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "a",
                matchIndex: 4, scopeStart: 2, scopeEnd: 3);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("matchIndex=4") && e.msg.canFind("2 occurrences"), e.msg);
        assert(e.msg.canFind("within scope [2, 3]"), e.msg);
    }
    assert(threw);
}

@("scope plus replaceAll replaces only the in-scope occurrences")
unittest {
    string[] fileLines = ["a", "a", "a", "a", "a"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "a",
            replaceAll: true, scopeStart: 2, scopeEnd: 3);
    assert(res.lines == ["a", "x", "x", "a", "a"], res.lines.to!string);
    assert(res.matched.matchedAt == 2, res.matched.matchedAt.to!string);
    assert(res.operations == 2, res.operations.to!string);
}

@("scope plus replaceAll with no in-scope occurrences is not found")
unittest {
    string[] fileLines = ["a", "b", "a"]; // marker only on lines 1 and 3
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "a",
                replaceAll: true, scopeStart: 2, scopeEnd: 2);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("not found"), e.msg);
        assert(e.msg.canFind("within scope [2, 2]"), e.msg);
    }
    assert(threw);
}

@("scope plus byContent replaceAll replaces only the in-scope blocks")
unittest {
    string[] fileLines = ["foo", "bar", "foo", "bar", "foo", "bar", "end"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X",
            searchContent: "foo\nbar", replaceAll: true, scopeStart: 3, scopeEnd: 5);
    assert(res.lines == ["foo", "bar", "X", "X", "end"], res.lines.to!string);
    assert(res.operations == 2, res.operations.to!string); // anchors at lines 3 and 5
}

@("scope plus byContent replaceAll on an empty file is not found")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(cast(string[])[], EditMode.replace, "x",
                searchContent: "foo", replaceAll: true, scopeStart: 1, scopeEnd: 5);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("not found"), e.msg);
    }
    assert(threw);
}

@("scope plus append anchors inside the scope and inserts after it")
unittest {
    string[] fileLines = ["a", "target", "c", "target2"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.append, "x", marker: "target",
            scopeStart: 2, scopeEnd: 2);
    assert(res.lines == ["a", "target", "x", "c", "target2"], res.lines.to!string);
    assert(res.matched.matchedAt == 2, res.matched.matchedAt.to!string);
}

@("scope plus byContent matchIndex targets the nth block within the scope")
unittest {
    string[] fileLines = ["foo", "bar", "foo", "bar", "foo", "bar", "end"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X",
            searchContent: "foo\nbar", matchIndex: 2, scopeStart: 3, scopeEnd: 7);
    assert(res.lines == ["foo", "bar", "foo", "bar", "X", "end"], res.lines.to!string);
    assert(res.matched.matchedAt == 5, res.matched.matchedAt.to!string);
    assert(res.matched.matchedLines == 2);
}

@("scope plus byMarker remove deletes only the in-scope line")
unittest {
    string[] fileLines = ["a", "marker", "c", "marker", "e"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.remove, "", marker: "marker",
            scopeStart: 2, scopeEnd: 2);
    assert(res.lines == ["a", "c", "marker", "e"], res.lines.to!string);
    assert(res.matched.matchedAt == 2, res.matched.matchedAt.to!string);
    assert(res.linesChanged == -1);
}

@("scope plus insert_before inserts before the in-scope marker")
unittest {
    string[] fileLines = ["a", "target", "c", "target2"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_before, "x",
            marker: "target", scopeStart: 2, scopeEnd: 2);
    assert(res.lines == ["a", "x", "target", "c", "target2"], res.lines.to!string);
    assert(res.matched.matchedAt == 2, res.matched.matchedAt.to!string);
}

@("byMarker with explicit count greater than 1 may extend past scopeEnd per the anchor rule")
unittest {
    // Scoping constrains the marker anchor, not the explicit replacement range.
    string[] fileLines = ["a", "target", "c", "d", "e"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "x\ny\nz",
            marker: "target", scopeStart: 2, scopeEnd: 2, count: 3);
    assert(res.lines == ["a", "x", "y", "z", "e"], res.lines.to!string);
    assert(res.matched.matchedAt == 2, res.matched.matchedAt.to!string);
    assert(res.matched.matchedLines == 3, res.matched.matchedLines.to!string);
    assert(!res.autoCountUsed);
}

@("matchIndex with append mode targets the nth occurrence")
unittest {
    string[] fileLines = ["a", "b", "a", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.append, "x", marker: "a", matchIndex: 2);
    assert(res.lines == ["a", "b", "a", "x", "c"], res.lines.to!string);
    assert(res.matched.matchedAt == 3, res.matched.matchedAt.to!string);
}

@("matchIndex=1 default targets the first match")
unittest {
    string[] fileLines = ["a", "b", "a"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "x", marker: "a", matchIndex: 1);
    assert(res.lines == ["x", "b", "a"], res.lines.to!string);
    assert(res.matched.matchedAt == 1);
}

@("remove mode with non-empty content errors out")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.remove, "not empty", marker: "a");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("remove"), e.msg);
    }
    assert(threw);
}

@("byLine replace without a count errors out")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", startLine: 1);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("count"), e.msg);
    }
    assert(threw);
}

@("byLine append on an empty file inserts at the start")
unittest {
    auto res = editFileUnifiedMemory(cast(string[])[], EditMode.append, "a\nb", startLine: 1);
    assert(res.lines == ["a", "b"], res.lines.to!string);
    assert(res.linesChanged == 2);
}

@("marker diagnostics report the closest match with line, text, and searched lines")
unittest {
    auto diag = buildMarkerDiagnostic(["hello world", "foo bar"], "hello worl");
    assert(diag["closestMatch"]["atLine"].integer == 1, diag.toString);
    assert(diag["closestMatch"]["matchedText"].str == "hello worl", diag.toString);
    assert(diag["searchedLines"].integer == 2, diag.toString);
}

@("block diagnostics report the closest match with mismatch detail")
unittest {
    auto diag = buildBlockDiagnostic([
        "a", "int total = x + y + z;", "int avg = total / 3;", "b"
    ], "int total = x + y;\nint avg = total / 3;");
    assert(diag["closestMatch"]["atLine"].integer == 2, diag.toString);
    assert(diag["closestMatch"]["mismatchAt"].str.canFind("expected"), diag.toString);
    assert(diag["closestMatch"]["matchedLines"].array.length >= 1, diag.toString);
}

@("marker diagnostics respect scope with clamped effective range")
unittest {
    auto diag = buildMarkerDiagnostic(["hello world", "foo bar",
        "hello world"], "hello worl", scopeStart: 2, scopeEnd: 3);
    assert(diag["scope"]["start"].integer == 2, diag.toString);
    assert(diag["scope"]["end"].integer == 3, diag.toString);
    assert(diag["searchedLines"].integer == 2, diag.toString);
    assert(diag["closestMatch"]["atLine"].integer == 3, diag.toString);
    // Clamp: scopeEnd beyond EOF reports effective range
    auto diag2 = buildMarkerDiagnostic(["hello world"], "hello worl",
            scopeStart: 1, scopeEnd: 100);
    assert(diag2["scope"]["end"].integer == 1, diag2.toString);
    // Clamp: scopeStart beyond EOF reports an empty effective range
    // (start = one past the last line, end = last line, searchedLines = 0)
    auto diag3 = buildMarkerDiagnostic(["hello world"], "hello worl",
            scopeStart: 10, scopeEnd: 20);
    assert(diag3["scope"]["start"].integer == 2, diag3.toString);
    assert(diag3["scope"]["end"].integer == 1, diag3.toString);
    assert(diag3["searchedLines"].integer == 0, diag3.toString);
}

@("block diagnostics respect scope with no closest match outside it")
unittest {
    auto diag = buildBlockDiagnostic(["foo", "bar", "baz", "end"], "foo\nbar",
            scopeStart: 3, scopeEnd: 4);
    assert(diag["scope"]["start"].integer == 3, diag.toString);
    assert(diag["searchedLines"].integer == 2, diag.toString);
    // No closestMatch: the anchor "foo" is not inside the scope
    assert(!("closestMatch" in diag), diag.toString);
}

@("escapeInvisibleChars renders tab as \\t and NBSP/BOM as \\uXXXX, leaving plain text raw")
unittest {
    assert(escapeInvisibleChars("a\tb") == "a\\tb");
    assert(escapeInvisibleChars("a\u00a0b") == "a\\u00a0b");
    assert(escapeInvisibleChars("\ufeffBOM") == "\\ufeffBOM");
    assert(escapeInvisibleChars("plain text") == "plain text");
    assert(escapeInvisibleChars("") == "");
}

@(
        "differOnlyByInvisibleChars is false for equal strings and visible differences, true for invisible-only ones")
unittest {
    assert(!differOnlyByInvisibleChars("same", "same"));
    assert(!differOnlyByInvisibleChars("alpha", "beta"));
    assert(!differOnlyByInvisibleChars("a\tb", "a\tc"));
    assert(differOnlyByInvisibleChars("x\u00a0y", "xy")); // NBSP-only
    assert(differOnlyByInvisibleChars("x\u200by", "xy")); // zero-width space
}

@("block diagnostics flag NBSP-only mismatches with the invisible-characters phrase")
unittest {
    auto diag = buildBlockDiagnostic(["a", "int total = x\u00a0+ y;", "b"], "int total = x + y;");
    const m = diag["closestMatch"]["mismatchAt"].str;
    assert(m.canFind("differ only by invisible characters"), diag.toString);
    assert(m.canFind("\\u00a0"), diag.toString); // escaped rendering
    assert(m.canFind("expected 'int total = x + y;'"), diag.toString);
    assert(m.canFind("but found 'int total = x\\u00a0+ y;'"), diag.toString);
}

@("block diagnostics for a real text mismatch carry no invisible-characters phrase")
unittest {
    auto diag = buildBlockDiagnostic([
        "int total = x + y;", "int avg = total / 2;"
    ], "int total = x + y;\nint avg = total / 3;");
    const m = diag["closestMatch"]["mismatchAt"].str;
    assert(m.canFind("expected"), diag.toString);
    assert(!m.canFind("invisible"), diag.toString);
}

@("byContent append anchors after the matched block")
unittest {
    string[] fileLines = ["a", "foo", "bar", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.append, "X", searchContent: "foo\nbar");
    assert(res.lines == ["a", "foo", "bar", "X", "b"], res.lines.to!string);
    assert(res.matched.matchedAt == 2);
}

@("byContent insert_after alias anchors after the block")
unittest {
    string[] fileLines = ["a", "foo", "bar", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_after, "X",
            searchContent: "foo\nbar");
    assert(res.lines == ["a", "foo", "bar", "X", "b"], res.lines.to!string);
}

@("byContent append on a block ending at EOF appends at the end")
unittest {
    string[] fileLines = ["a", "foo", "bar"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.append, "X", searchContent: "foo\nbar");
    assert(res.lines == ["a", "foo", "bar", "X"], res.lines.to!string);
}

@("byContent replaceAll rejects an explicit count")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "foo", "b"], EditMode.replace, "x",
                searchContent: "foo", count: 2, replaceAll: true);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("count"), e.msg);
    }
    assert(threw);
}

@("autoCountUsed is set for byContent auto-derived and replaceAll counts, not explicit ones")
unittest {
    string[] fileLines = ["a", "foo", "bar", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X", searchContent: "foo\nbar");
    assert(res.autoCountUsed, "count derived from block size");
    auto res2 = editFileUnifiedMemory(fileLines, EditMode.replace, "X",
            searchContent: "foo\nbar", count: 2);
    assert(!res2.autoCountUsed, "explicit count");
    auto res3 = editFileUnifiedMemory(fileLines, EditMode.replace, "X",
            searchContent: "foo", replaceAll: true);
    assert(res3.autoCountUsed, "replaceAll uses block size");
}

@("explicit startLine 0 is invalid, not treated as absent")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", startLine: 0);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("startLine") && e.msg.canFind("> 0"), e.msg);
    }
    assert(threw);
}

@("explicit startLine 0 with a marker is ambiguous, not ignored")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", startLine: 0, marker: "a");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("ambiguous"), e.msg);
    }
    assert(threw);
}

@("matchIndex 0 is invalid")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", marker: "a", matchIndex: 0);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("matchIndex") && e.msg.canFind(">= 1"), e.msg);
    }
    assert(threw);
}

@("byLine remove deletes the line range")
unittest {
    string[] fileLines = ["a", "b", "c", "d", "e"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.remove, "", startLine: 2, count: 2);
    assert(res.lines == ["a", "d", "e"], res.lines.to!string);
    assert(res.matched.matchedAt == 2);
    assert(res.matched.matchedLines == 2);
    assert(res.linesChanged == -2, res.linesChanged.to!string);
    assert(res.operations == 1);
    assert(!res.autoCountUsed);
}

@("byLine insert_before inserts content before the line")
unittest {
    string[] fileLines = ["a", "b", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_before, "X\nY", startLine: 2);
    assert(res.lines == ["a", "X", "Y", "b", "c"], res.lines.to!string);
    assert(res.linesChanged == 2, res.linesChanged.to!string);
    assert(res.matched.matchedAt == 2);
    assert(res.matched.matchedLines == 1);
}

@("byLine insert_after inserts content after the line")
unittest {
    string[] fileLines = ["a", "b", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_after, "X", startLine: 2);
    assert(res.lines == ["a", "b", "X", "c"], res.lines.to!string);
    assert(res.linesChanged == 1, res.linesChanged.to!string);
    assert(res.matched.matchedAt == 2);
}

@(
        "byMarker remove with a single-line marker and no count auto-derives to 1 without the auto-count flag")
unittest {
    // === REMOVE mode is unchanged by the auto-count rule: it has no
    // content-line-count auto-derive branch (and requires empty content), so a
    // single-line marker with remove and count<1 falls through to targetCount=1
    // without setting autoCountUsed. ===
    string[] fileLines = ["a", "marker", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.remove, "", marker: "marker");
    assert(res.lines == ["a", "b"], res.lines.to!string);
    assert(res.linesChanged == -1, res.linesChanged.to!string);
    assert(res.matched.matchedAt == 2);
    assert(res.matched.matchedLines == 1);
    assert(!res.autoCountUsed);
    assert(res.note.empty);
}

@("byMarker insert_before inserts content before the marker line")
unittest {
    string[] fileLines = ["a", "marker", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_before, "X", marker: "marker");
    assert(res.lines == ["a", "X", "marker", "b"], res.lines.to!string);
    assert(res.matched.matchedAt == 2);
    assert(res.matched.matchedLines == 1);
}

@("byMarker insert_after inserts content after the marker line")
unittest {
    string[] fileLines = ["a", "marker", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_after, "X", marker: "marker");
    assert(res.lines == ["a", "marker", "X", "b"], res.lines.to!string);
    assert(res.matched.matchedAt == 2);
    assert(res.matched.matchedLines == 1);
}

@("duplicate markers target the first by default")
unittest {
    string[] fileLines = ["x", "marker", "marker", "z"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X", marker: "marker");
    assert(res.lines == ["x", "X", "marker", "z"], res.lines.to!string);
    assert(res.matched.matchedAt == 2, res.matched.matchedAt.to!string);
}

@("duplicate blocks target the first by default")
unittest {
    string[] fileLines = ["a", "foo", "b", "foo", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace, "X", searchContent: "foo");
    assert(res.lines == ["a", "X", "b", "foo", "c"], res.lines.to!string);
    assert(res.matched.matchedAt == 2, res.matched.matchedAt.to!string);
}

@("empty file with byMarker is not found")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(cast(string[])[], EditMode.replace, "x", marker: "m");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("not found"), e.msg);
    }
    assert(threw);
}

@("empty file with byContent is not found")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(cast(string[])[], EditMode.replace, "x", searchContent: "m");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("not found"), e.msg);
    }
    assert(threw);
}

@("empty file with byLine insert_before creates content at the start")
unittest {
    auto res = editFileUnifiedMemory(cast(string[])[], EditMode.insert_before, "a", startLine: 1);
    assert(res.lines == ["a"], res.lines.to!string);
    assert(res.linesChanged == 1, res.linesChanged.to!string);
}

@("single-line file byMarker replace with single-line content works")
unittest {
    auto res = editFileUnifiedMemory(["only"], EditMode.replace, "X", marker: "only");
    assert(res.lines == ["X"], res.lines.to!string);
    assert(!res.autoCountUsed);
    assert(res.matched.matchedAt == 1);
}

@(
        "single-line file byMarker replace with multi-line content and no count errors with auto-count guidance")
unittest {
    // === Same hard-error as the larger files: the auto-count block runs
    // before the EOF check, so the guidance fires on a single-line file too. ===
    bool threw = false;
    try {
        editFileUnifiedMemory(["only"], EditMode.replace, "X\nY", marker: "only");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("marker matches 1 line but content has 2 lines"), e.msg);
        assert(e.msg.canFind("pass count=2"), e.msg);
    }
    assert(threw, "over-consumption shape must hard-error");
}

@("single-line file byContent replace works")
unittest {
    auto res = editFileUnifiedMemory(["only"], EditMode.replace, "X", searchContent: "only");
    assert(res.lines == ["X"], res.lines.to!string);
    assert(res.matched.matchedAt == 1);
    assert(res.matched.matchedLines == 1);
}

@("single-line file byLine remove clears the file")
unittest {
    auto res = editFileUnifiedMemory(["only"], EditMode.remove, "", startLine: 1, count: 1);
    assert(res.lines.length == 0, res.lines.to!string);
    assert(res.linesChanged == -1, res.linesChanged.to!string);
}

@("multi-line content is preserved exactly through the unified path")
unittest {
    string[] fileLines = ["a", "marker", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.replace,
            "  keep\tindent\n\t\ttab", marker: "marker", count: 1);
    assert(res.lines == ["a", "  keep\tindent", "\t\ttab", "b"], res.lines.to!string);
    assert(!res.autoCountUsed);
}

@("byContent append with explicit count still anchors after the whole block")
unittest {
    string[] fileLines = ["a", "foo", "bar", "baz", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.append, "X",
            searchContent: "foo\nbar\nbaz", count: 1);
    assert(res.lines == ["a", "foo", "bar", "baz", "X", "b"], res.lines.to!string);
    assert(res.matched.matchedLines == 3, res.matched.matchedLines.to!string);
}

@("byContent insert_before with explicit count anchors before the block")
unittest {
    string[] fileLines = ["a", "foo", "bar", "baz", "b"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_before, "X",
            searchContent: "foo\nbar\nbaz", count: 1);
    assert(res.lines == ["a", "X", "foo", "bar", "baz", "b"], res.lines.to!string);
    assert(res.matched.matchedLines == 3, res.matched.matchedLines.to!string);
}

@("byMarker insert modes ignore an explicit count")
unittest {
    string[] fileLines = ["a", "marker", "b", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.append, "X", marker: "marker", count: 3);
    assert(res.lines == ["a", "marker", "X", "b", "c"], res.lines.to!string);
    assert(res.matched.matchedLines == 1, res.matched.matchedLines.to!string);
}

@("byLine insert modes ignore an explicit count")
unittest {
    string[] fileLines = ["a", "b", "c"];
    auto res = editFileUnifiedMemory(fileLines, EditMode.insert_after, "X",
            startLine: 2, count: 3);
    assert(res.lines == ["a", "b", "X", "c"], res.lines.to!string);
    assert(res.matched.matchedLines == 1);
}

@("unifiedDiffLines produces the exact golden diff for a fixed replacement")
unittest {
    // dfmt off
    const oldLines = ["a", "b", "c", "d", "e", ""];
    const newLines = ["a", "b", "c", "d", "e", "f"];
    assert(unifiedDiffLines(oldLines, newLines) == q{@@ -3,4 +3,4 @@
 c
 d
 e
-
+f}, unifiedDiffLines(oldLines, newLines));
    // dfmt on
}

@("unifiedDiffLines for a new file shows an empty old range in the header")
unittest {
    // dfmt off
    assert(unifiedDiffLines([], ["one", "two"]) == q{@@ -0,0 +1,2 @@
+one
+two}, unifiedDiffLines([], ["one", "two"]));
    // dfmt on
}

@("unifiedDiffLines for an emptied file shows an empty new range in the header")
unittest {
    // dfmt off
    assert(unifiedDiffLines(["one", "two"], []) == q{@@ -1,2 +0,0 @@
-one
-two}, unifiedDiffLines(["one", "two"], []));
    // dfmt on
}

@("unifiedDiffLines splits changes separated by a long common run into two hunks")
unittest {
    // dfmt off
    const oldLines = ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l"];
    const newLines = ["a", "B", "c", "d", "e", "f", "g", "h", "i", "J", "k", "l"];
    assert(unifiedDiffLines(oldLines, newLines) == q{@@ -1,5 +1,5 @@
 a
-b
+B
 c
 d
 e
@@ -7,6 +7,6 @@
 g
 h
 i
-j
+J
 k
 l}, unifiedDiffLines(oldLines, newLines));
    // dfmt on
}

@("unifiedDiffLines is deterministic")
unittest {
    const oldLines = ["x", "y", "z"];
    const newLines = ["x", "w", "z"];
    assert(unifiedDiffLines(oldLines, newLines) == unifiedDiffLines(oldLines, newLines));
}

@("integration: editFile byLine replace writes the file and returns match metadata")
unittest {
    auto ctx = makeTestContext("edit_byline_replace");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\nd\ne\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X\nY", mode: "replace", startLine: 2, count: 2));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["ok"].boolean);
    assert(json["matchedAt"].integer == 2, result.msg);
    assert(json["matchedLines"].integer == 2, result.msg);
    assert(json["linesChanged"].integer == 0, result.msg);
    assert(json["operations"].integer == 1, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nX\nY\nd\ne\n", content);
}

@("integration: editFile byMarker replace rewrites the marker line")
unittest {
    auto ctx = makeTestContext("edit_marker_replace");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nhello world\nline3\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "replaced", mode: "replace", marker: "hello world"));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "line1\nreplaced\nline3\n", content);
}

@("integration: editFile byMarker remove deletes the marker line")
unittest {
    auto ctx = makeTestContext("edit_marker_remove");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nhello world\nline3\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "", mode: "remove", marker: "hello world"));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "line1\nline3\n", content);
}

@("integration: editFile byMarker insert_before inserts before the marker line")
unittest {
    auto ctx = makeTestContext("edit_marker_insertbefore");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nhello world\nline3\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "inserted", mode: "insert-before", marker: "hello world"));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "line1\ninserted\nhello world\nline3\n", content);
}

@("integration: editFile byMarker insert_after inserts after the marker line")
unittest {
    auto ctx = makeTestContext("edit_marker_insertafter");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nhello world\nline3\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "inserted", mode: "insert-after", marker: "hello world"));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "line1\nhello world\ninserted\nline3\n", content);
}

@("integration: editFile byMarker with multi-line content requires an explicit count")
unittest {
    auto ctx = makeTestContext("edit_marker_autocount");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nmarker\nline3\nline4\nline5\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "newA\nnewB\nnewC",
            mode: "replace", marker: "marker", count: 3));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["matchedLines"].integer == 3, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "line1\nnewA\nnewB\nnewC\nline5\n", content);
}

@("integration: editFile byMarker explicit count=1 replaces only the marker line")
unittest {
    auto ctx = makeTestContext("edit_marker_count1");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nmarker\nline3\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "newA\nnewB\nnewC",
            mode: "replace", marker: "marker", count: 1));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "line1\nnewA\nnewB\nnewC\nline3\n", content);
}

@(
        "integration: editFile byMarker with multi-line content and no count errors with auto-count guidance")
unittest {
    // === Tool-level mirror of the engine-level hard-error: the auto-count
    // block runs before any EOF check, so the guidance fires instead of a
    // generic exceeds-file-length error. ===
    auto ctx = makeTestContext("edit_marker_autocount_oob");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nmarker\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "newA\nnewB\nnewC", mode: "replace", marker: "marker"));
    assert(!result.success, result.msg);
    assert(result.msg.canFind("marker matches 1 line but content has 3 lines"), result.msg);
    assert(result.msg.canFind("pass count=3"), result.msg);
}

@("integration: editFile byMarker not found returns a failure JSON with diagnostic")
unittest {
    auto ctx = makeTestContext("edit_marker_notfound");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nline2\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", marker: "notfound"));
    assert(!result.success);

    auto json = parseJSON(result.msg);
    assert(json.object.length == 4, result.msg);
    assert(json["ok"].boolean == false, result.msg);
    assert(json["error"].str == "marker 'notfound' not found in file", result.msg);
    assert(json["suggestion"].str
            == "re-read the file to find the exact marker text, then retry with a marker that exists in the file",
            result.msg);
    assert(json["diagnostic"]["searchedLines"].integer == 2, result.msg);
    assert(json["diagnostic"]["closestMatch"]["atLine"].integer == 1, result.msg);
    assert(json["diagnostic"]["closestMatch"]["matchedText"].str == "n", result.msg);
    assert(!("errorType" in json), result.msg);
}

@("integration: editFile empty marker is a targeting error")
unittest {
    auto ctx = makeTestContext("edit_marker_empty");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", marker: ""));
    assert(!result.success);
    assert(result.msg.canFind("targeting"), result.msg);
}

@("integration: editFile ambiguous targeting is an error")
unittest {
    auto ctx = makeTestContext("edit_ambiguous");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", startLine: 1, marker: "line1"));
    assert(!result.success);
    assert(result.msg.canFind("ambiguous"), result.msg);
}

@("integration: editFile byContent replace rewrites the first matching block only")
unittest {
    auto ctx = makeTestContext("edit_content_single");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nfunction foo() {\n    return 1;\n}\nline5\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "function bar() {\n    return 2;\n}",
            mode: "replace", searchContent: "function foo() {\n    return 1;\n}"));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["matchedAt"].integer == 2, result.msg);
    assert(json["matchedLines"].integer == 3, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content.canFind("function bar()"), content);
    assert(content.canFind("return 2"), content);
    assert(!content.canFind("function foo()"), content);
}

@("integration: editFile byContent matches through trimmed equality across indentation")
unittest {
    auto ctx = makeTestContext("edit_content_trimmed");
    scope (exit)
        ctx.teardown;

    // File has 4-space indentation
    createTestFile(ctx, "test.txt", "    int x = 1;\n    int y = 2;\n");

    // Search with tab indentation - should still match via trimmed equality
    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "    int x = 100;",
            mode: "replace", searchContent: "\tint x = 1;"));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content.canFind("int x = 100"), content);
}

@("integration: editFile byContent not found returns a failure JSON with diagnostic")
unittest {
    auto ctx = makeTestContext("edit_content_notfound");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nline2\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "replacement", mode: "replace", searchContent: "notfound"));
    assert(!result.success);

    auto json = parseJSON(result.msg);
    assert(json.object.length == 4, result.msg);
    assert(json["ok"].boolean == false, result.msg);
    assert(json["error"].str == "search block not found in file", result.msg);
    assert(json["suggestion"].str == "re-read the file to verify exact content, then adjust your search block",
            result.msg);
    assert(json["diagnostic"]["searchLines"].array.length == 1, result.msg);
    assert(json["diagnostic"]["searchedLines"].integer == 2, result.msg);
    assert(!("closestMatch" in json["diagnostic"]), result.msg);
    assert(!("errorType" in json), result.msg);
}

@("integration: editFile empty searchContent is a targeting error")
unittest {
    auto ctx = makeTestContext("edit_content_empty");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "replacement", mode: "replace", searchContent: ""));
    assert(!result.success);
    assert(result.msg.canFind("targeting"), result.msg);
}

@("integration: editFile byContent replaceAll rewrites every occurrence")
unittest {
    auto ctx = makeTestContext("edit_content_all");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "foo\nbar\nfoo\nbaz\nfoo\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "replaced",
            mode: "replace", searchContent: "foo", replaceAll: true));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["operations"].integer == 3, json["operations"].integer.to!string);
    assert(json["matchedAt"].integer == 1, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "replaced\nbar\nreplaced\nbaz\nreplaced\n", content);
}

@("integration: editFile byMarker replaceAll rewrites every marker line")
unittest {
    auto ctx = makeTestContext("edit_marker_all");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nmarker\nb\nmarker\nc\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", marker: "marker", replaceAll: true));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["operations"].integer == 2, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nX\nb\nX\nc\n", content);
}

@("integration: editFile byContent replaceAll with zero matches is an error")
unittest {
    auto ctx = makeTestContext("edit_content_all_zero");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nline2\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "replacement",
            mode: "replace", searchContent: "notfound", replaceAll: true));
    assert(!result.success);
    assert(result.msg.canFind("not found"), result.msg);
}

@("integration: editFile replaceAll with byLine is not supported")
unittest {
    auto ctx = makeTestContext("edit_byline_all");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", startLine: 1, count: 1, replaceAll: true));
    assert(!result.success);
    assert(result.msg.canFind("replaceAll"), result.msg);
}

@("integration: editFile dryRun leaves the file untouched and returns the preview")
unittest {
    auto ctx = makeTestContext("edit_dryrun");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nhello world\nline3\n");

    string original = readTestFile(ctx, "test.txt");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "replaced",
            mode: "replace", marker: "hello world", dryRun: true));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == original, content);

    auto json = parseJSON(result.msg);
    assert(json["preview"].str.canFind("replaced"), result.msg);
    assert(json["matchedAt"].integer == 2, result.msg);
}

@("integration: editFile dryRun with multi-line content previews all inserted lines")
unittest {
    auto ctx = makeTestContext("edit_dryrun_fields");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nhello world\nline3\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "new1\nnew2",
            mode: "replace", marker: "hello world", count: 1, dryRun: true));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["preview"].str.canFind("new1"), result.msg);
    assert(json["preview"].str.canFind("new2"), result.msg);
    assert(json["matchedAt"].integer == 2, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "line1\nhello world\nline3\n", content);
}

@("integration: editFile byLine dryRun previews without modifying the file")
unittest {
    auto ctx = makeTestContext("edit_byline_dryrun");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", startLine: 2, count: 1, dryRun: true));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["preview"].str.canFind("X"), result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nb\nc\n", content);
}

@("integration: editFile includeDiff returns a unified diff of the edit")
unittest {
    auto ctx = makeTestContext("edit_includediff");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\nd\ne\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", startLine: 2, count: 1, includeDiff: true));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["ok"].boolean, result.msg);
    const diff = json["diff"].str;
    assert(diff.canFind("@@"), result.msg);
    assert(diff.canFind("-b"), result.msg);
    assert(diff.canFind("+X"), result.msg);
}

@("integration: editFile includeDiff with dryRun previews the same diff")
unittest {
    auto ctx = makeTestContext("edit_includediff_dryrun");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", startLine: 2, count: 1, includeDiff: true, dryRun: true));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["diff"].str == "@@ -1,3 +1,3 @@\n a\n-b\n+X\n c", json["diff"].str);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nb\nc\n", content);
}

@("integration: editFile without includeDiff has no diff field in the result")
unittest {
    auto ctx = makeTestContext("edit_no_includediff");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", startLine: 2, count: 1));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["ok"].boolean, result.msg);
    assert("diff" !in json, result.msg);
}

@("integration: editFile noOp with includeDiff returns an empty diff string")
unittest {
    // A no-op edit has no changed lines, so the unified diff is empty even
    // when includeDiff asks for one; the field is still present.
    auto ctx = makeTestContext("edit_noop_includediff");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "b\n",
            mode: "replace", startLine: 2, count: 1, includeDiff: true));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["ok"].boolean, json.toString);
    assert(json["noOp"].boolean, json.toString);
    assert("diff" in json, json.toString);
    assert(json["diff"].str == "", json.toString);
    assert(readTestFile(ctx, "test.txt") == "a\nb\nc\n", "no-op never writes");
}

@("integration: editFile byLine append inserts after the line")
unittest {
    auto ctx = makeTestContext("edit_byline_append");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "append", startLine: 2));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nb\nX\nc\n", content);
}

@("integration: editFile byContent explicit count extends the replaced range")
unittest {
    auto ctx = makeTestContext("edit_content_count");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "1\nfoo\nbar\nbaz\n5\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", searchContent: "foo", count: 3));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["matchedLines"].integer == 3, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "1\nX\n5\n", content);
}

@("integration: matchIndex=2 replaces the second occurrence")
unittest {
    auto ctx = makeTestContext("edit_matchindex");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\na\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", marker: "a", matchIndex: 2));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["matchedAt"].integer == 2, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nx\n", content);
}

@(
        "integration: matchIndex out of range reports the occurrence count with diagnostic and suggestion")
unittest {
    auto ctx = makeTestContext("edit_matchindex_oob");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", marker: "a", matchIndex: 3));
    assert(!result.success);
    assert(result.msg.canFind("matchIndex=3") && result.msg.canFind("1 occurrence"), result.msg);

    // The failure JSON carries the diagnostic field promised by the tool
    // description (closest-match info for the marker) plus a suggestion.
    auto json = parseJSON(result.msg);
    assert(json["ok"].type == JSONType.false_, result.msg);
    assert(json["diagnostic"].type == JSONType.object, result.msg);
    assert(json["suggestion"].type == JSONType.string, result.msg);
}

@("integration: byContent matchIndex out of range reports the occurrence count in the JSON error")
unittest {
    auto ctx = makeTestContext("edit_matchindex_content_oob");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "foo\nbar\nfoo\nend\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", searchContent: "foo\nbar", matchIndex: 3));
    assert(!result.success);
    assert(result.msg.canFind("matchIndex=3") && result.msg.canFind("1 occurrence"), result.msg);

    auto json = parseJSON(result.msg);
    assert(json["ok"].type == JSONType.false_, result.msg);
    assert(json["diagnostic"].type == JSONType.object, result.msg);
    assert(json["suggestion"].type == JSONType.string, result.msg);
}

@("integration: matchIndex greater than 1 with replaceAll is rejected")
unittest {
    auto ctx = makeTestContext("edit_matchindex_replaceall");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\na\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "x",
            mode: "replace", marker: "a", replaceAll: true, matchIndex: 2));
    assert(!result.success);
    assert(result.msg.canFind("matchIndex") && result.msg.canFind("replaceAll"), result.msg);
}

@("integration: matchIndex=2 replaces the second block with byContent")
unittest {
    auto ctx = makeTestContext("edit_matchindex_content");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "foo\nbar\nfoo\nbar\nend\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", searchContent: "foo\nbar", matchIndex: 2));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["matchedAt"].integer == 3, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "foo\nbar\nX\nend\n", content);
}

@("integration: matchIndex is ignored with byLine targeting")
unittest {
    auto ctx = makeTestContext("edit_matchindex_bline");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", startLine: 2, count: 1, matchIndex: 2));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["matchedAt"].integer == 2, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nx\nc\n", content);
}

@("integration: byMarker targets the first of duplicate markers")
unittest {
    auto ctx = makeTestContext("edit_marker_duplicates");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "x\nmarker\nmarker\nz\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", marker: "marker"));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["matchedAt"].integer == 2, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "x\nX\nmarker\nz\n", content);
}

@("integration: empty file byLine append creates content preserving the no-trailing-newline state")
unittest {
    auto ctx = makeTestContext("edit_empty_append");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "a\nb", mode: "append", startLine: 1));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nb", content);
}

@("integration: single-line file byLine replace works")
unittest {
    auto ctx = makeTestContext("edit_single_line");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "only\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", startLine: 1, count: 1));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "X\n", content);
}

@("integration: trailing-newline state is preserved and the dryRun preview matches exact bytes")
unittest {
    auto ctx = makeTestContext("edit_no_trailing_nl");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb"); // NO trailing newline

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", startLine: 2, count: 1, dryRun: true));
    assert(result.success, result.msg);
    auto json = parseJSON(result.msg);
    assert(json["preview"].str == "a\nX", json["preview"].str);

    result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", startLine: 2, count: 1));
    assert(result.success, result.msg);
    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nX", content);
}

@("integration: byContent append inserts after the whole matched block")
unittest {
    auto ctx = makeTestContext("edit_content_append");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nfoo\nbar\nb\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "append", searchContent: "foo\nbar"));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nfoo\nbar\nX\nb\n", content);
}

@("integration: append with no targeting appends at the end preserving the trailing newline")
unittest {
    auto ctx = makeTestContext("edit_append_no_targeting");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "append"));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["ok"].type == JSONType.true_, result.msg);
    assert(json["matchedAt"].integer == 3, result.msg);
    assert(json["matchedLines"].integer == 1, result.msg);
    assert(json["linesChanged"].integer == 1, result.msg);
    assert(json["operations"].integer == 1, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nb\nX\n", content);
}

@("editFile linesChanged field")
unittest {
    // Integration test: linesChanged is the signed net line-count change (new
    // total minus old total) in the success JSON for grow (positive), shrink
    // (negative), and no-op (0) edits; the value comes from the actual line
    // counts, not the engine's own accounting.
    auto ctx = makeTestContext("edit_lineschanged");
    scope (exit)
        ctx.teardown;

    // Grow: 2 lines added -> linesChanged = +2.
    createTestFile(ctx, "grow.txt", "a\nb\n");
    auto result = editFile(ctx, UnifiedEditFileParams(path: "grow.txt",
            content: "x\ny", mode: "append"));
    assert(result.success, result.msg);
    auto json = parseJSON(result.msg);
    assert(json["linesChanged"].integer == 2, result.msg);
    assert(json["matchedAt"].integer == 3, result.msg);
    assert(json["matchedLines"].integer == 1, result.msg);
    assert(json["operations"].integer == 1, result.msg);

    // Shrink: 3 lines removed -> linesChanged = -3.
    createTestFile(ctx, "shrink.txt", "a\nb\nc\nd\ne\nf\n");
    result = editFile(ctx, UnifiedEditFileParams(path: "shrink.txt", content: "",
            mode: "remove", startLine: 2, count: 3));
    assert(result.success, result.msg);
    json = parseJSON(result.msg);
    assert(json["linesChanged"].integer == -3, result.msg);

    // No-op: replace with identical content -> linesChanged = 0.
    createTestFile(ctx, "noop.txt", "a\nb\nc\n");
    result = editFile(ctx, UnifiedEditFileParams(path: "noop.txt", content: "b",
            mode: "replace", startLine: 2, count: 1));
    assert(result.success, result.msg);
    json = parseJSON(result.msg);
    assert(json["linesChanged"].integer == 0, result.msg);
}

@("integration: byContent replaceAll with an explicit count is rejected")
unittest {
    auto ctx = makeTestContext("edit_content_all_count");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "foo\nbar\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "x",
            mode: "replace", searchContent: "foo", count: 2, replaceAll: true));
    assert(!result.success);
    assert(result.msg.canFind("count"), result.msg);
}

@("integration: matchIndex 0 is invalid")
unittest {
    auto ctx = makeTestContext("edit_matchindex_zero");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "replace", marker: "a", matchIndex: 0));
    assert(!result.success);
    assert(result.msg.canFind("matchIndex"), result.msg);
}

@("integration: workarea confinement rejects an absolute path")
unittest {
    auto ctx = makeTestContext("workarea");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "/etc/passwd",
            content: "x", mode: "replace", marker: "marker"));
    assert(!result.success);
    assert(result.msg.canFind("absolute"), result.msg);
}

@("integration: workarea confinement rejects path traversal")
unittest {
    auto ctx = makeTestContext("workarea_traversal");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "../test.txt",
            content: "x", mode: "replace", marker: "marker"));
    assert(!result.success);
    assert(result.msg.canFind("workarea") || result.msg.canFind("outside"), result.msg);
}

@("integration: editFile with an invalid mode errors")
unittest {
    auto ctx = makeTestContext("invalidmode");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "x", mode: "invalid-mode", marker: "line1"));
    assert(!result.success);
    assert(result.msg.canFind("invalid"), result.msg);
}

@("integration: editFile with whitespace-only searchContent errors")
unittest {
    auto ctx = makeTestContext("whitespaceonly");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "replacement", mode: "replace", searchContent: "   \n\n   "));
    assert(!result.success);
    assert(result.msg.canFind("non-empty"), result.msg);
}

@("integration: editFile remove mode with non-empty content errors")
unittest {
    auto ctx = makeTestContext("remove_content");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "not empty", mode: "remove", marker: "line1"));
    assert(!result.success);
    assert(result.msg.canFind("remove"), result.msg);
}

@("integration: editFile with a nonexistent path errors")
unittest {
    auto ctx = makeTestContext("missing_path");
    scope (exit)
        ctx.teardown;

    auto result = editFile(ctx, UnifiedEditFileParams(path: "nonexistent.txt",
            content: "x", mode: "replace", marker: "marker"));
    assert(!result.success);
}

@("integration: editFile scope finds a byMarker within the scope")
unittest {
    auto ctx = makeTestContext("scope_marker_in");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nmarker\nb\nmarker\nc\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", marker: "marker", scopeStart: 2, scopeEnd: 3));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["matchedAt"].integer == 2, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nX\nb\nmarker\nc\n", content);
}

@("integration: editFile scope not-found outside the scope mentions the scope in the error and diagnostic, file untouched")
unittest {
    auto ctx = makeTestContext("scope_marker_out");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nmarker\nb\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", marker: "marker", scopeStart: 3, scopeEnd: 3));
    assert(!result.success, result.msg);
    assert(result.msg.canFind("not found"), result.msg);
    assert(result.msg.canFind("within scope [3, 3]"), result.msg);

    auto json = parseJSON(result.msg);
    assert(json["diagnostic"]["scope"]["start"].integer == 3, result.msg);
    assert(json["diagnostic"]["scope"]["end"].integer == 3, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nmarker\nb\n", content);
}

@("integration: editFile scope replaces the in-scope byContent block")
unittest {
    auto ctx = makeTestContext("scope_content");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "foo\nbar\nfoo\nbar\nend\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", searchContent: "foo\nbar", scopeStart: 3, scopeEnd: 4));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["matchedAt"].integer == 3, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "foo\nbar\nX\nend\n", content);
}

@("integration: editFile scope is ignored for byLine")
unittest {
    auto ctx = makeTestContext("scope_byline_ignored");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", startLine: 2, count: 1, scopeStart: 1, scopeEnd: 1));
    assert(result.success, result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == "a\nX\nc\n", content);
}

@("integration: editFile scope inverted range is a validation error")
unittest {
    auto ctx = makeTestContext("scope_invalid");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", marker: "b", scopeStart: 5, scopeEnd: 2));
    assert(!result.success);
    assert(result.msg.canFind("scopeStart"), result.msg);
}

@("integration: editFile scope plus dryRun previews without modifying the file")
unittest {
    auto ctx = makeTestContext("scope_dryrun");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nmarker\nb\nmarker\nc\n");
    string original = readTestFile(ctx, "test.txt");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", marker: "marker", scopeStart: 2, scopeEnd: 2, dryRun: true));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["matchedAt"].integer == 2, result.msg);
    assert(json["preview"].str == "a\nX\nb\nmarker\nc\n", result.msg);

    auto content = readTestFile(ctx, "test.txt");
    assert(content == original, content); // dryRun never writes
}

@("byLine with verifyContent match: the edit proceeds and linesChanged reflects the replacement")
unittest {
    string[] fileLines = ["header", "line1", "line2", "line3", "footer"];
    auto outcome = executeByLine(fileLines, EditMode.replace, "new", 2, 2, false, "line1\nline2");
    assert(outcome.lines == ["header", "new", "line3", "footer"], outcome.lines.to!string);
    assert(outcome.linesChanged == -1); // 1 content line replaces 2 lines
}

@("byLine with verifyContent mismatch throws with the actual and expected content in the error")
unittest {
    string[] fileLines = ["header", "line1", "line2", "line3", "footer"];
    bool threw = false;
    try {
        executeByLine(fileLines, EditMode.replace, "new", 2, 2, false, "wrong content");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("verifyContent mismatch"), e.msg);
        assert(e.msg.canFind("line1"), e.msg); // actual content in error
        assert(e.msg.canFind("wrong content"), e.msg); // expected in error
    }
    assert(threw);
}

@(
        "byLine verifyContent mismatch differing only by invisible characters appends the invisible-char note")
unittest {
    string[] fileLines = ["header", "li\u00a0ne1", "line2", "line3", "footer"];
    bool threw = false;
    try {
        executeByLine(fileLines, EditMode.replace, "new", 2, 1, false, "line1");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("verifyContent mismatch"), e.msg);
        assert(e.msg.canFind("differ only by invisible characters"), e.msg);
        assert(e.msg.canFind("\\u00a0"), e.msg); // escaped rendering in the note
    }
    assert(threw);
}

@("byLine verifyContent mismatch with visible differences has no invisible-char note")
unittest {
    string[] fileLines = ["header", "line1", "line2", "line3", "footer"];
    bool threw = false;
    try {
        executeByLine(fileLines, EditMode.replace, "new", 2, 1, false, "wrong content");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("verifyContent mismatch"), e.msg);
        assert(!e.msg.canFind("invisible"), e.msg);
    }
    assert(threw);
}

@("byLine verifyContent with startLine past the file end throws beyond end of file")
unittest {
    string[] fileLines = ["header"];
    bool threw = false;
    try {
        executeByLine(fileLines, EditMode.replace, "new", 100, 1, false, "target");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("verifyContent mismatch"), e.msg);
        assert(e.msg.canFind("beyond end of file"), e.msg);
    }
    assert(threw);
}

@("byLine zero and negative startLine reject with invalidParameter and its exact message")
unittest {
    foreach (badStart; [0L, -5L]) {
        bool threw = false;
        try {
            editFileUnifiedMemory(["a", "b"], EditMode.replace, "x",
                    startLine: badStart, count: 1);
        } catch (EditException e) {
            threw = true;
            assert(e.kind == EditErrorKind.invalidParameter, e.msg);
            assert(e.msg == "parameter startLine " ~ badStart.to!string ~ " must be > 0", e.msg);
        }
        assert(threw, badStart.to!string);
    }
}

@("byLine replace and remove with count below 1 reject with invalidParameter and the full guidance")
unittest {
    foreach (mode; [EditMode.replace, EditMode.remove]) {
        foreach (badCount; [0L, -2L]) {
            bool threw = false;
            try {
                editFileUnifiedMemory(["a", "b"], mode, mode == EditMode.remove
                        ? "" : "x", startLine: 1, count: badCount);
            } catch (EditException e) {
                threw = true;
                assert(e.kind == EditErrorKind.invalidParameter, e.msg);
                assert(e.msg == "parameter count must be >= 1 for byLine " ~ mode.to!string ~ " mode. Specify how many lines to replace starting at startLine. Alternatively, use marker (byMarker) or searchContent (byContent) targeting to auto-detect the target range.",
                        e.msg);
            }
            assert(threw, mode.to!string ~ " " ~ badCount.to!string);
        }
    }
}

@(
        "direct executeByLine replaceAll call rejects with invalidParameter and the public path keeps the same message")
unittest {
    bool threw = false;
    try {
        executeByLine(["a"], EditMode.replace, "x", 1, 1, true);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        assert(e.msg == "replaceAll is not supported with byLine targeting (there is no search pattern)",
                e.msg);
    }
    assert(threw);

    // The public path applies the same guard before reaching executeByLine.
    threw = false;
    try {
        editFileUnifiedMemory(["a"], EditMode.replace, "x", startLine: 1,
                count: 1, replaceAll: true);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.invalidParameter, e.msg);
        assert(e.msg == "replaceAll is not supported with byLine targeting (there is no search pattern)",
                e.msg);
    }
    assert(threw);
}

@(
        "byLine verifyContent mismatch rejects with staleBylineTarget for visible and invisible-character variants")
unittest {
    string[] fileLines = ["header", "line1", "line2", "line3", "footer"];
    bool threw = false;
    try {
        executeByLine(fileLines, EditMode.replace, "new", 2, 2, false, "wrong content");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.staleBylineTarget, e.msg);
        assert(e.msg.canFind("byLine verifyContent mismatch"), e.msg);
        assert(e.msg.canFind("Actual content:\nline1\nline2"), e.msg);
        assert(e.msg.canFind("Expected verifyContent:\nwrong content"), e.msg);
    }
    assert(threw);

    string[] nbspLines = ["header", "li\u00a0ne1", "line2", "line3", "footer"];
    threw = false;
    try {
        executeByLine(nbspLines, EditMode.replace, "new", 2, 1, false, "line1");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.staleBylineTarget, e.msg);
        assert(e.msg.canFind("differ only by invisible characters"), e.msg);
    }
    assert(threw);
}

@("byLine replace accepts end-at-EOF ranges and rejects out-of-file ranges with rangeOutOfBounds and the exact endLine message")
unittest {
    auto res = editFileUnifiedMemory(["a", "b", "c", "d", "e"],
            EditMode.replace, "X", startLine: 4, count: 2);
    assert(res.lines == ["a", "b", "c", "X"], res.lines.to!string);
    assert(res.matched.matchedLines == 2, res.matched.matchedLines.to!string);

    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b", "c", "d", "e"], EditMode.replace, "X",
                startLine: 6, count: 1);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "endLine 6 exceeds file length 5", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "b", "c", "d", "e"], EditMode.replace, "X",
                startLine: 3, count: 10);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "endLine 12 exceeds file length 5", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory([], EditMode.replace, "X", startLine: 1, count: 1);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "endLine 1 exceeds file length 0", e.msg);
    }
    assert(threw);
}

@("byLine remove accepts end-at-EOF ranges and rejects out-of-file ranges with rangeOutOfBounds and the exact endLine message")
unittest {
    auto res = editFileUnifiedMemory(["a", "b", "c", "d", "e"],
            EditMode.remove, "", startLine: 4, count: 2);
    assert(res.lines == ["a", "b", "c"], res.lines.to!string);
    assert(res.matched.matchedLines == 2, res.matched.matchedLines.to!string);

    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.remove, "", startLine: 5, count: 1);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "endLine 5 exceeds file length 2", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory(["a", "b", "c", "d", "e"], EditMode.remove, "",
                startLine: 2, count: 9);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "endLine 10 exceeds file length 5", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        editFileUnifiedMemory([], EditMode.remove, "", startLine: 1, count: 1);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "endLine 1 exceeds file length 0", e.msg);
    }
    assert(threw);
}

@("byLine append and insert_after accept exact EOF and empty files and reject one past EOF with the exact 0-based startLine message")
unittest {
    auto res = editFileUnifiedMemory(["a", "b", "c"], EditMode.append, "X",
            startLine: 4, count: long.max);
    assert(res.lines == ["a", "b", "c", "X"], res.lines.to!string);
    auto resAfter = editFileUnifiedMemory(["a", "b", "c"],
            EditMode.insert_after, "X", startLine: 4, count: long.max);
    assert(resAfter.lines == ["a", "b", "c", "X"], resAfter.lines.to!string);

    auto resEmpty = editFileUnifiedMemory([], EditMode.append, "X", startLine: 1);
    assert(resEmpty.lines == ["X"], resEmpty.lines.to!string);
    auto resEmptyAfter = editFileUnifiedMemory([], EditMode.insert_after, "X", startLine: 1);
    assert(resEmptyAfter.lines == ["X"], resEmptyAfter.lines.to!string);

    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b", "c"], EditMode.insert_after, "X",
                startLine: 5, count: long.max);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "startLine 4 exceeds file length 3", e.msg);
    }
    assert(threw);
}

@("byLine insert_before accepts exact EOF and empty files and rejects one past EOF with the exact 0-based startLine message")
unittest {
    auto res = editFileUnifiedMemory(["a", "b", "c"], EditMode.insert_before,
            "X", startLine: 4, count: long.max);
    assert(res.lines == ["a", "b", "c", "X"], res.lines.to!string);
    auto resEmpty = editFileUnifiedMemory([], EditMode.insert_before, "X", startLine: 1);
    assert(resEmpty.lines == ["X"], resEmpty.lines.to!string);

    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b", "c"], EditMode.insert_before, "X", startLine: 5);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "startLine 4 exceeds file length 3", e.msg);
    }
    assert(threw);
}

@("byLine verifyContent precedence over range failures, clipped match, and input non-mutation")
unittest {
    // Verification mismatches yield staleBylineTarget before range validation.
    bool threw = false;
    try {
        executeByLine(["a", "b", "c"], EditMode.replace, "x", 2, 10, false, "wrong");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.staleBylineTarget, e.msg);
    }
    assert(threw);

    threw = false;
    try {
        executeByLine(["a", "b", "c"], EditMode.replace, "x", 2, 10, false, "b\nc");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "endLine 11 exceeds file length 3", e.msg);
    }
    assert(threw);

    threw = false;
    try {
        executeByLine(["header", "li\u00a0ne1"], EditMode.replace, "x", 2, 10, false, "line1");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.staleBylineTarget, e.msg);
        assert(e.msg.canFind("differ only by invisible characters"), e.msg);
    }
    assert(threw);

    threw = false;
    try {
        executeByLine(["header"], EditMode.replace, "x", 100, 1, false, "target");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.staleBylineTarget, e.msg);
        assert(e.msg.canFind("(line 100 is beyond end of file at line 1)"), e.msg);
    }
    assert(threw);

    string[] original = ["a", "b", "c"];
    threw = false;
    try {
        executeByLine(original, EditMode.replace, "x", 2, 10, false, "wrong");
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.staleBylineTarget, e.msg);
    }
    assert(threw);
    assert(original == ["a", "b", "c"], original.to!string);
}

@(
        "unrepresentable byLine end throws the typed overflow message while the boundary case keeps the endLine message")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b", "c"], EditMode.replace, "X",
                startLine: long.max, count: 2);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "byLine range overflow: startLine 9223372036854775807 with count 2 exceeds the representable range for file length 3",
                e.msg);
    }
    assert(threw);

    // A representable end uses the endLine error at the overflow boundary.
    threw = false;
    try {
        editFileUnifiedMemory(["a", "b", "c"], EditMode.replace, "X",
                startLine: long.max, count: 1);
    } catch (EditException e) {
        threw = true;
        assert(e.kind == EditErrorKind.rangeOutOfBounds, e.msg);
        assert(e.msg == "endLine 9223372036854775807 exceeds file length 3", e.msg);
    }
    assert(threw);
}

@("integration: byLine out-of-file range failure leaves the file unchanged")
unittest {
    auto ctx = makeTestContext("edit_byline_range_nofilewrite");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", startLine: 2, count: 9));
    assert(!result.success, result.msg);
    assert(readTestFile(ctx, "test.txt") == "a\nb\nc\n", readTestFile(ctx, "test.txt"));
}

@("direct malformed EditTarget calls raise generic engine exceptions")
unittest {
    bool threw = false;
    bool typed = false;
    try {
        editFileInMemory(["a"], EditMode.replace, "x", EditTarget(0, 5, 1, 1));
    } catch (EditException e) {
        typed = true;
    } catch (Exception e) {
        threw = true;
        assert(e.msg == "endLine 5 exceeds file length 1", e.msg);
    }
    assert(threw && !typed);

    threw = false;
    typed = false;
    try {
        editFileInMemory(["a", "b", "c"], EditMode.insert_after, "x", EditTarget(4, 4, 5, 1));
    } catch (EditException e) {
        typed = true;
    } catch (Exception e) {
        threw = true;
        assert(e.msg == "startLine 4 exceeds file length 3", e.msg);
    }
    assert(threw && !typed);
}

@("linesChanged in editFileUnifiedMemory outcome")
unittest {
    // Replace: contentLineCount=3, matchedLines=2 -> linesChanged=1
    auto outcome = editFileUnifiedMemory(["a", "b", "c", "d"],
            EditMode.replace, "X\nY\nZ", startLine: 2, count: 2);
    assert(outcome.linesChanged == 1);
    // Append: contentLineCount=2 -> linesChanged=2
    auto outcome2 = editFileUnifiedMemory(["a", "b", "c"], EditMode.append, "X\nY", startLine: 2);
    assert(outcome2.linesChanged == 2);
    // Remove: contentLineCount=0, matchedLines=1 -> linesChanged=-1
    auto outcome3 = editFileUnifiedMemory(["a", "b", "c"], EditMode.remove, "",
            startLine: 2, count: 1);
    assert(outcome3.linesChanged == -1);
    // Insert before: contentLineCount=2 -> linesChanged=2
    auto outcome4 = editFileUnifiedMemory(["a", "b", "c"],
            EditMode.insert_before, "X\nY", startLine: 2);
    assert(outcome4.linesChanged == 2);
}

@("empty-line symmetric matching: a file blank line is skipped when absent from the search")
unittest {
    string[] fileLines = ["foo", "", "bar"];
    string[] searchLines = ["foo", "bar"];
    auto result = findCodeBlock(fileLines, searchLines);
    assert(result.found);
    assert(result.start == 0);
    assert(result.end == 3); // range includes the empty line
}

@("empty-line symmetric matching: a search blank line is skipped when absent from the file")
unittest {
    string[] fileLines = ["foo", "bar"];
    string[] searchLines = ["foo", "", "bar"];
    auto result = findCodeBlock(fileLines, searchLines);
    assert(result.found);
    assert(result.start == 0);
    assert(result.end == 2);
}

@("empty-line symmetric matching: blank lines in both match")
unittest {
    string[] fileLines = ["foo", "", "bar"];
    string[] searchLines = ["foo", "", "bar"];
    auto result = findCodeBlock(fileLines, searchLines);
    assert(result.found);
    assert(result.start == 0);
    assert(result.end == 3);
}

// === empty-line symmetric matching — asymmetric blanks ===
@("empty-line symmetric matching: asymmetric blank lines are all skipped")
unittest {
    string[] fileLines = ["foo", "", "", "bar"];
    string[] searchLines = ["foo", "", "bar"];
    auto result = findCodeBlock(fileLines, searchLines);
    assert(result.found);
    assert(result.start == 0);
    assert(result.end == 4); // range includes both empty lines
}

@("empty-line symmetric matching: a non-empty mismatch after skipped blanks fails")
unittest {
    string[] fileLines = ["foo", "", "wrong", "bar"];
    string[] searchLines = ["foo", "bar"];
    auto result = findCodeBlock(fileLines, searchLines);
    assert(!result.found); // "wrong" != "bar" — no false match
}

@("multi-line marker success: a 2-line marker is replaced with auto-count and matchedLines 2")
unittest {
    string[] fileLines = [
        "header", "void setTimer(int ms) {", "    // TODO: implement",
        "    timer = null;", "footer"
    ];
    auto outcome = editFileUnifiedMemory(fileLines, EditMode.replace,
            "void setTimer(int ms) {\n    timer = new Timer(ms);\n    timer.start();",
            marker: "void setTimer(int ms) {\n    // TODO: implement");
    // Auto-count from marker line count (2): replaces 2 lines with 3 → net +1 line
    assert(outcome.lines == [
        "header", "void setTimer(int ms) {", "    timer = new Timer(ms);",
        "    timer.start();", "    timer = null;", "footer"
    ], outcome.lines.to!string);
    assert(outcome.matched.matchedAt == 2);
    assert(outcome.matched.matchedLines == 2); // matched 2 marker lines
    assert(outcome.linesChanged == 1); // 3 content lines replace 2 matched lines
}

@(
        "multi-line marker partial fail: a mismatching second line continues the search and ends not found")
unittest {
    string[] fileLines = ["a", "foo", "bar", "foo", "baz", "end"];
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace, "X", marker: "foo\nwrong");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("not found"), e.msg);
    }
    assert(threw);
}

@("multi-line marker not found: the first anchor line is never found")
unittest {
    string[] fileLines = ["a", "b", "c"];
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace, "X", marker: "zzz\nyyy");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("not found"), e.msg);
    }
    assert(threw);
}

@("multi-line marker replaceAll replaces only the full-anchor positions")
unittest {
    // Three "foo" lines, but only two have the matching second line "bar".
    // The middle "foo" has "baz" as the next line, so it is skipped.
    string[] fileLines = ["foo", "bar", "foo", "baz", "foo", "bar", "end"];
    auto outcome = editFileUnifiedMemory(fileLines, EditMode.replace, "X\nY",
            marker: "foo\nbar", replaceAll: true);
    assert(outcome.lines == ["X", "Y", "foo", "baz", "X", "Y", "end"], outcome.lines.to!string);
    assert(outcome.operations == 2);
}

@("multi-line marker with scope limits the anchor search to the scope")
unittest {
    // "foo\nbar" appears at lines 1-2 and 4-5. scopeStart=3, scopeEnd=5
    // restricts the anchor search to [2..5) (0-based), so only the second
    // occurrence (anchor at line 4, 0-based index 3) is targeted.
    string[] fileLines = ["foo", "bar", "header", "foo", "bar", "end"];
    auto outcome = editFileUnifiedMemory(fileLines, EditMode.replace, "X\nY",
            marker: "foo\nbar", scopeStart: 3, scopeEnd: 5);
    assert(outcome.lines == ["foo", "bar", "header", "X", "Y", "end"], outcome.lines.to!string);
    assert(outcome.matched.matchedAt == 4);
}

@("multi-line marker over 20 lines is rejected")
unittest {
    import std.algorithm : map;
    import std.array : join;
    import std.range : iota;

    // Build a 21-line marker (each line is unique)
    auto longMarker = iota(1, 22).map!(i => "line " ~ i.to!string).join("\n");
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "X", marker: longMarker);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("exceeds") || e.msg.canFind("20 lines")
                || e.msg.canFind("marker"), e.msg);
    }
    assert(threw);
}

@("auto-count note describes the marker line count auto-count")
unittest {
    string[] fileLines = ["a", "step1", "    // details", "b"];
    auto outcome = editFileUnifiedMemory(fileLines, EditMode.replace,
            "new line", marker: "step1\n    // details");
    assert(outcome.autoCountUsed);
    assert(outcome.note.canFind("marker line count"), outcome.note);
    assert(outcome.matched.matchedLines == 2);
}

@(
        "byMarker replace with single-line marker and multi-line content without count errors with auto-count guidance")
unittest {
    // Count is not inferred from replacement content because that could consume untargeted lines.
    string[] fileLines = ["a", "marker", "old1", "old2", "b"];
    bool threw = false;
    try {
        editFileUnifiedMemory(fileLines, EditMode.replace, "new1\nnew2", marker: "marker");
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("marker matches 1 line but content has 2 lines"), e.msg);
        assert(e.msg.canFind("pass count=2"), e.msg);
        assert(e.msg.canFind("multi-line marker"), e.msg);
    }
    assert(threw, "over-consumption shape must hard-error");
}

@("byLine without count errors with a suggestion to use byMarker or byContent")
unittest {
    bool threw = false;
    try {
        editFileUnifiedMemory(["a", "b"], EditMode.replace, "x", startLine: 1);
    } catch (Exception e) {
        threw = true;
        assert(e.msg.canFind("count must be >= 1"), e.msg);
        assert(e.msg.canFind("Specify how many lines"), e.msg);
        assert(e.msg.canFind("byMarker"), e.msg);
        assert(e.msg.canFind("byContent"), e.msg);
    }
    assert(threw);
}

@("multi-line marker with an explicit count has autoCountUsed false and no note")
unittest {
    string[] fileLines = ["a", "step1", "    // details", "extra", "b"];
    auto outcome = editFileUnifiedMemory(fileLines, EditMode.replace, "X\nY",
            marker: "step1\n    // details", count: 3);
    assert(!outcome.autoCountUsed);
    assert(outcome.note.empty);
    assert(outcome.matched.matchedLines == 3);
}

// Direct state-machine tests below use TestFileContext (which mixes in
// FileDirtyTracking); the end-to-end tests drive the tools themselves so the
// observable behavior (dirty enforcement, error message, clearing) is covered.

@("a fresh context starts with empty dirty-tracking state")
unittest {
    auto ctx = makeTestContext("dirty_fresh_empty");
    scope (exit)
        ctx.teardown;

    import llm.tool_call.utility : pathToWorkarea;

    auto p = pathToWorkarea(ctx, "a.md", PathCategory.read).path;
    assert(!ctx.isDirty(p), "fresh context: nothing is dirty");
    assert(ctx.observedHash(p) == -1, "fresh context: no snapshot recorded");
}

@("dirty tracking keys are canonical AbsolutePath, so relative and ./ spellings share one entry")
unittest {
    auto ctx = makeTestContext("dirty_canonical_key");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "a.md", "hello\n");

    import llm.tool_call.utility : pathToWorkarea;

    auto viaRelative = pathToWorkarea(ctx, "a.md", PathCategory.read).path;
    auto viaExplicit = pathToWorkarea(ctx, "./a.md", PathCategory.read).path;
    assert(viaRelative == viaExplicit, "AbsolutePath normalizes './a.md'");

    ctx.observe(viaRelative);
    import llm.utility : computeContentHash;

    assert(ctx.observedHash(viaExplicit) == computeContentHash("hello\n"),
            "both spellings share one snapshot entry");
    ctx.markDirty(viaExplicit);
    assert(ctx.isDirty(viaRelative), "both spellings share one dirty entry");
}

@("markDirty flags the path and records the snapshot, observe clears the flag and refreshes it")
unittest {
    auto ctx = makeTestContext("dirty_mark_observe");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");

    import llm.tool_call.utility : pathToWorkarea;

    auto p = pathToWorkarea(ctx, "test.txt", PathCategory.read).path;
    ctx.markDirty(p);
    assert(ctx.isDirty(p), "markDirty sets the flag");
    import llm.utility : computeContentHash;

    assert(ctx.observedHash(p) == computeContentHash("line1\n"), "markDirty records the snapshot");

    ctx.observe(p);
    assert(!ctx.isDirty(p), "observe clears the flag");
    assert(ctx.observedHash(p) == computeContentHash("line1\n"), "observe records the snapshot");
}

@("dirty eviction drops only the oldest clean entries and never evicts dirty entries")
unittest {
    // The tracked state is bounded; eviction drops the OLDEST CLEAN
    // entries only, and dirty entries are never evicted.
    auto ctx = makeTestContext("dirty_eviction");
    scope (exit)
        ctx.teardown;

    import llm.tool_call.utility : pathToWorkarea;
    import llm.utility : computeContentHash;

    AbsolutePath[] cleanPaths;
    AbsolutePath[] dirtyPaths;

    foreach (i; 0 .. 250) {
        auto name = "clean" ~ i.to!string ~ ".txt";
        createTestFile(ctx, name, "y\n");
        auto p = pathToWorkarea(ctx, name, PathCategory.read).path;
        ctx.observe(p);
        cleanPaths ~= p;
    }
    foreach (i; 0 .. 10) {
        auto name = "dirty" ~ i.to!string ~ ".txt";
        createTestFile(ctx, name, "x\n");
        auto p = pathToWorkarea(ctx, name, PathCategory.read).path;
        ctx.markDirty(p);
        dirtyPaths ~= p;
    }
    foreach (i; 0 .. 10) {
        auto name = "late" ~ i.to!string ~ ".txt";
        createTestFile(ctx, name, "y\n");
        auto p = pathToWorkarea(ctx, name, PathCategory.read).path;
        ctx.observe(p);
        cleanPaths ~= p;
    }

    foreach (i; 0 .. 20)
        assert(ctx.observedHash(cleanPaths[i]) == -1, i.to!string ~ " oldest clean entries evicted");
    foreach (i; 20 .. 260)
        assert(ctx.observedHash(cleanPaths[i]) == computeContentHash("y\n"),
                i.to!string ~ " got " ~ ctx.observedHash(cleanPaths[i])
                    .to!string ~ " want " ~ computeContentHash("y\n")
                    .to!string ~ " newer clean entries kept");
    foreach (p; dirtyPaths) {
        assert(ctx.isDirty(p), "dirty entries are never evicted");
        assert(ctx.observedHash(p) == computeContentHash("x\n"), "dirty snapshot intact");
    }
}

@("integration: removeFile on a directory without recursive fails with the directory error")
unittest {
    import llm.tool_call.io.functions : RemoveFileParams, removeFile;

    auto ctx = makeTestContext("remove_dir_no_recursive");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "nested/inner/file.txt", "x\n");

    auto result = removeFile(ctx, RemoveFileParams(path: "nested"));
    assert(!result.success);
    assert(result.msg == "error: path is a directory; remove_file deletes files only — pass recursive=true to delete the directory tree",
            result.msg);
}

@("integration: removeFile with recursive removes a nested directory tree")
unittest {
    import llm.tool_call.io.functions : RemoveFileParams, removeFile;
    import std.file : exists;

    auto ctx = makeTestContext("remove_dir_recursive");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "nested/inner/file.txt", "x\n");
    auto dir = (ctx.workArea ~ "nested").AbsolutePath;
    assert(dir.exists);

    auto result = removeFile(ctx, RemoveFileParams(path: "nested", recursive: true));
    assert(result.success, result.msg);
    assert(result.msg == "OK", result.msg);
    assert(!dir.exists, "tree gone");
}

@("integration: removeFile with recursive=true on a regular file still deletes the file")
unittest {
    import llm.tool_call.io.functions : RemoveFileParams, removeFile;
    import std.file : exists;

    auto ctx = makeTestContext("remove_file_recursive");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "x\n");
    auto f = (ctx.workArea ~ "test.txt").AbsolutePath;

    auto result = removeFile(ctx, RemoveFileParams(path: "test.txt", recursive: true));
    assert(result.success, result.msg);
    assert(!f.exists, "file deleted either way");
}

@("integration: removeFile on a regular file deletes it (no regression)")
unittest {
    import llm.tool_call.io.functions : RemoveFileParams, removeFile;
    import std.file : exists;

    auto ctx = makeTestContext("remove_file_plain");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "x\n");
    auto f = (ctx.workArea ~ "test.txt").AbsolutePath;

    auto result = removeFile(ctx, RemoveFileParams(path: "test.txt"));
    assert(result.success, result.msg);
    assert(result.msg == "OK", result.msg);
    assert(!f.exists, "file deleted");
}

@("integration: removeFile nonexistent-path error unchanged")
unittest {
    import llm.tool_call.io.functions : RemoveFileParams, removeFile;

    auto ctx = makeTestContext("remove_nonexistent");
    scope (exit)
        ctx.teardown;

    auto result = removeFile(ctx, RemoveFileParams(path: "missing.txt"));
    assert(!result.success);
    assert(result.msg.canFind("missing.txt") && result.msg.canFind("do not exist"), result.msg);
}

@(
        "integration: removeFile with recursive unlinks a symlink inside the tree and the outside target survives")
unittest {
    import llm.tool_call.io.functions : RemoveFileParams, removeFile;
    import std.file : exists, mkdirRecurse, rmdirRecurse, symlink, write;

    auto ctx = makeTestContext("remove_tree_inner_symlink");
    scope (exit)
        ctx.teardown;

    // target the tree's symlink points at; not under workArea, so only the
    // test itself may clean it up
    auto outsideDir = ctx.workArea.toString ~ "_outside";
    mkdirRecurse(outsideDir);
    scope (exit)
        rmdirRecurse(outsideDir);
    write(outsideDir ~ "/canary.txt", "keep");

    createTestFile(ctx, "nested/inner.txt", "x\n");
    symlink(outsideDir, (ctx.workArea ~ "nested/link").toString);

    auto result = removeFile(ctx, RemoveFileParams(path: "nested", recursive: true));
    assert(result.success, result.msg);
    assert(!exists((ctx.workArea ~ "nested").toString), "tree gone");
    assert(exists(outsideDir ~ "/canary.txt"), "rmdirRecurse must not follow the symlink");
}

@("integration: removeFile on a symlink path fails and the outside target survives")
unittest {
    import llm.tool_call.io.functions : RemoveFileParams, removeFile;
    import std.file : exists, mkdirRecurse, rmdirRecurse, symlink, write;

    auto ctx = makeTestContext("remove_symlink_path");
    scope (exit)
        ctx.teardown;

    auto outsideDir = ctx.workArea.toString ~ "_outside";
    mkdirRecurse(outsideDir);
    scope (exit)
        rmdirRecurse(outsideDir);
    write(outsideDir ~ "/canary.txt", "keep");
    symlink(outsideDir ~ "/canary.txt", (ctx.workArea ~ "link.txt").toString);

    auto result = removeFile(ctx, RemoveFileParams(path: "link.txt"));
    assert(!result.success);
    assert(result.msg.canFind("symlink"), result.msg);
    assert(exists(outsideDir ~ "/canary.txt"), "target file must survive");
    assert(exists((ctx.workArea ~ "link.txt").toString), "the link itself stays");
}

@(
        "integration: removeFile through a symlinked directory component is rejected and the outside target survives")
unittest {
    import llm.tool_call.io.functions : RemoveFileParams, removeFile;
    import std.file : exists, mkdirRecurse, rmdirRecurse, symlink, write;

    auto ctx = makeTestContext("remove_symlink_component");
    scope (exit)
        ctx.teardown;

    auto outsideDir = ctx.workArea.toString ~ "_outside";
    mkdirRecurse(outsideDir);
    scope (exit)
        rmdirRecurse(outsideDir);
    write(outsideDir ~ "/canary.txt", "keep");
    write(outsideDir ~ "/real.txt", "x\n"); // the file visible through the link
    symlink(outsideDir, (ctx.workArea ~ "dlink").toString);

    auto result = removeFile(ctx, RemoveFileParams(path: "dlink/real.txt"));
    assert(!result.success);
    assert(result.msg.canFind("symlink"), result.msg);
    assert(exists(outsideDir ~ "/real.txt"), "the outside target must survive");
    assert(exists(outsideDir ~ "/canary.txt"), "untouched sibling must survive");
    assert(exists((ctx.workArea ~ "dlink").toString), "the symlink itself stays");
}

@("pathToWorkarea rejects a dangling symlinked directory component with the clean error, and accepts a path whose parent directories do not exist yet")
unittest {
    import llm.tool_call.utility : pathToWorkarea;
    import std.file : exists, rmdirRecurse, symlink;

    auto ctx = makeTestContext("pathtoworkarea_dangling_and_new_dirs");
    scope (exit)
        ctx.teardown;

    // A dangling symlinked component (link exists, target does not) must get
    // the clean PathCheckResult error, not an isSymlink FileException.
    symlink(ctx.workArea.toString ~ "_no_such_dir", (ctx.workArea ~ "dlink").toString);
    auto rejected = pathToWorkarea(ctx, "dlink/real.txt", PathCategory.read);
    assert(!rejected.valid);
    assert(rejected.errorMsg.canFind("symlink"), rejected.errorMsg);

    // A path whose parent directories do not exist yet is accepted - writeFile
    // relies on this and mkdirRecurse creates them after the guard.
    auto fresh = pathToWorkarea(ctx, "newdir/sub/file.txt", PathCategory.read);
    assert(fresh.valid, fresh.errorMsg);
    assert(!exists((ctx.workArea ~ "newdir").toString), "pre-condition: parents absent");
}

@(
        "end-to-end: a successful edit marks dirty, a stale byLine fails with re-read guidance, readFile clears it")
unittest {
    import llm.tool_call.io.functions : ReadFileParams, readFile;

    auto ctx = makeTestContext("dirty_stale_byline");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nline2\nline3\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", marker: "line1"));
    assert(result.success, result.msg);

    auto stale = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "Y",
            mode: "replace", startLine: 1, count: 1));
    assert(!stale.success, stale.msg);
    auto staleJson = parseJSON(stale.msg);
    assert(staleJson.object.length == 2, stale.msg);
    assert(staleJson["ok"].boolean == false, stale.msg);
    assert(staleJson["error"].str == staleBylineTargetError("test.txt"), stale.msg);
    assert(!("errorType" in staleJson), stale.msg);

    auto read = readFile(ctx, ReadFileParams(path: "test.txt", startLine: 1, count: 5));
    assert(read.success, read.msg);

    auto retry = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "Y",
            mode: "replace", startLine: 1, count: 1));
    assert(retry.success, retry.msg);
}

@("end-to-end: a dryRun does not mark dirty, so the following byLine succeeds")
unittest {
    auto ctx = makeTestContext("dirty_dryrun_no_mark");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");

    auto dry = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", marker: "line1", dryRun: true));
    assert(dry.success, dry.msg);

    auto after = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", startLine: 1, count: 1));
    assert(after.success, after.msg);
}

@("end-to-end: a failed edit does not mark dirty, so the following byLine succeeds")
unittest {
    auto ctx = makeTestContext("dirty_failed_no_mark");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");

    auto failed = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", marker: "nope"));
    assert(!failed.success, failed.msg);

    auto after = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", startLine: 1, count: 1));
    assert(after.success, after.msg);
}

@(
        "end-to-end: an external write is caught by the snapshot cross-check, readFile refresh lets the retry succeed")
unittest {
    import std.file : write;

    import llm.tool_call.io.functions : ReadFileParams, readFile;
    import llm.tool_call.utility : pathToWorkarea;

    auto ctx = makeTestContext("dirty_external_write");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nline2\n");

    // Record the snapshot without going through the tools (as readFile does).
    auto p = pathToWorkarea(ctx, "test.txt", PathCategory.read).path;
    ctx.observe(p);

    // External (non-context) write: the content changes, so the hash
    // cross-check catches it.
    write(p.toString, "line1\nline2\nexternal\n");

    auto stale = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", startLine: 1, count: 1));
    assert(!stale.success, stale.msg);
    auto staleJson = parseJSON(stale.msg);
    assert(staleJson.object.length == 2, stale.msg);
    assert(staleJson["ok"].boolean == false, stale.msg);
    assert(staleJson["error"].str == staleBylineTargetError("test.txt"), stale.msg);
    assert(!("errorType" in staleJson), stale.msg);

    auto read = readFile(ctx, ReadFileParams(path: "test.txt", startLine: 1, count: 5));
    assert(read.success, read.msg);

    auto retry = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "X",
            mode: "replace", startLine: 1, count: 1));
    assert(retry.success, retry.msg);
}

@(
        "a file removed outside the tools is not flagged stale, the existence check reports the real problem")
unittest {
    import std.file : remove;

    import llm.tool_call.utility : pathToWorkarea;

    auto ctx = makeTestContext("dirty_removed_external");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\n");
    auto p = pathToWorkarea(ctx, "test.txt", PathCategory.read).path;
    ctx.observe(p);

    remove(p.toString);

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", startLine: 1, count: 1));
    assert(!result.success, result.msg);
    assert(!result.msg.canFind("stale"), result.msg);
}

@(
        "dirty path: the typed stale failure keeps its token, body, and message without probing, writing, or state changes")
unittest {
    import llm.utility : computeContentHash;
    import llm.tool_call.utility : pathToWorkarea;

    auto ctx = makeTestContext("stale_dirty_path");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nline2\n");
    auto p = pathToWorkarea(ctx, "test.txt", PathCategory.read).path;
    ctx.markDirty(p);

    // The on-disk bytes still match the recorded snapshot: if the boundary
    // consulted the hash probe instead of trusting the dirty flag, the probe
    // would report no mismatch and the edit below would wrongly succeed.
    assert(ctx.observedHash(p) == computeContentHash(readText(p.toString)),
            "pre-condition: snapshot matches on-disk bytes");

    string[] loggedTokens;
    auto ops = defaultEditToolOps();
    ops.logFailure = (string errorType) { loggedTokens ~= errorType; };

    const before = readTestFile(ctx, "test.txt");
    auto stale = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "Y", mode: "replace", startLine: 1, count: 1), ops);
    assert(!stale.success, stale.msg);
    auto json = parseJSON(stale.msg);
    assert(json.object.length == 2, stale.msg);
    assert(json["ok"].boolean == false, stale.msg);
    assert(json["error"].str == staleBylineTargetError("test.txt"), stale.msg);
    assert(!("errorType" in json), stale.msg);
    assert(!("diagnostic" in json) && !("suggestion" in json), stale.msg);
    assert(loggedTokens == ["stale_byline_target"], loggedTokens.to!string);

    assert(readTestFile(ctx, "test.txt") == before, "file bytes unchanged");
    assert(ctx.isDirty(p), "dirty flag survives the refusal");
    assert(ctx.observedHash(p) == computeContentHash("line1\nline2\n"), "snapshot unchanged");

    // readFile clears the flag; the retry succeeds through the public path.
    auto read = readFile(ctx, ReadFileParams(path: "test.txt", startLine: 1, count: 5));
    assert(read.success, read.msg);

    auto retry = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "Y",
            mode: "replace", startLine: 1, count: 1));
    assert(retry.success, retry.msg);
}

@(
        "hash mismatch: a deterministic per-call probe renders the identical stale failure without writing or state changes")
unittest {
    import llm.utility : computeContentHash;
    import llm.tool_call.utility : pathToWorkarea;

    auto ctx = makeTestContext("stale_hash_mismatch");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nline2\n");
    auto p = pathToWorkarea(ctx, "test.txt", PathCategory.read).path;
    ctx.observe(p);

    string[] loggedTokens;
    auto ops = defaultEditToolOps();
    ops.logFailure = (string errorType) { loggedTokens ~= errorType; };
    // Deterministic mismatch: the injected probe always reports content
    // different from the snapshot, with no real external write involved.
    ops.currentHash = (string path) => computeContentHash("changed externally\n");

    const before = readTestFile(ctx, "test.txt");
    auto stale = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", startLine: 1, count: 1), ops);
    assert(!stale.success, stale.msg);
    auto json = parseJSON(stale.msg);
    assert(json.object.length == 2, stale.msg);
    assert(json["ok"].boolean == false, stale.msg);
    assert(json["error"].str == staleBylineTargetError("test.txt"), stale.msg);
    assert(!("errorType" in json), stale.msg);
    assert(!("diagnostic" in json) && !("suggestion" in json), stale.msg);
    assert(loggedTokens == ["stale_byline_target"], loggedTokens.to!string);

    assert(readTestFile(ctx, "test.txt") == before, "file bytes unchanged");
    assert(!ctx.isDirty(p), "a refused mismatch must not mark dirty");
    assert(ctx.observedHash(p) == computeContentHash("line1\nline2\n"), "snapshot unchanged");
}

@(
        "throwing probe: the failed cross-check is skipped and the normal edit succeeds with no failure token")
unittest {
    import llm.tool_call.utility : pathToWorkarea;

    auto ctx = makeTestContext("stale_hash_probe_throw");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "line1\nline2\n");
    auto p = pathToWorkarea(ctx, "test.txt", PathCategory.read).path;
    ctx.observe(p);

    string[] loggedTokens;
    auto ops = defaultEditToolOps();
    ops.logFailure = (string errorType) { loggedTokens ~= errorType; };
    // Hash-probe failures are skipped even when their messages resemble user errors.
    ops.currentHash = (string path) {
        throw new Exception("hash probe exploded: marker dependency 'not found'");
    };

    auto result = editFileWithOps(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X", mode: "replace", startLine: 1, count: 1), ops);
    assert(result.success, result.msg);
    auto json = parseJSON(result.msg);
    assert(json["ok"].boolean == true, result.msg);
    assert(!("error" in json) && !("diagnostic" in json) && !("suggestion" in json), result.msg);
    assert(loggedTokens.length == 0, "no failure token may be logged: " ~ loggedTokens.to!string);

    assert(readTestFile(ctx, "test.txt") == "X\nline2\n", "the edit was written");
    assert(ctx.isDirty(p), "a successful edit marks the path dirty");
}

@(
        "integration: editFile echoes replaced lines elided past 11 (11 lines render untruncated), identically under dryRun")
unittest {
    auto ctx = makeTestContext("editreplaced");
    scope (exit)
        ctx.teardown;

    string content;
    for (int i = 1; i <= 12; i++)
        content ~= "old" ~ i.to!string ~ "\n";
    content ~= "tail\n";
    createTestFile(ctx, "test.txt", content);

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "new1\nnew2\n",
            mode: "replace", startLine: 1, count: 12, dryRun: true));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["replacedTruncated"].boolean, json.toString);
    assert(json["replacedTotal"].integer == 12, json.toString);
    auto rep = json["replaced"].array;
    assert(rep.length == 11, json.toString); // first 5 + marker + last 5
    assert(rep[0].str == "old1", json.toString);
    assert(rep[4].str == "old5", json.toString);
    assert(rep[5].str == "… (12 lines replaced; first 5 and last 5 shown)", json.toString);
    assert(rep[10].str == "old12", json.toString);
}

@(
        "integration: editFile reports noOp for an identical-content replace under dryRun, file untouched")
unittest {
    // The no-op detection compares the composed preview against the original
    // lines in memory, so it behaves identically with dryRun=true (nothing is
    // written either way).
    auto ctx = makeTestContext("editnoop");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "b\n", mode: "replace", startLine: 2, count: 1, dryRun: true));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["ok"].boolean, json.toString);
    assert(json["noOp"].boolean, json.toString);
    assert(json["note"].str.canFind("no change"), json.toString);
    assert(json["linesChanged"].integer == 0, json.toString);
    assert(readTestFile(ctx, "test.txt") == "a\nb\nc\n", "dryRun never writes");
}

@("integration: editFile combines the noOp note with the autoCount note when both apply")
unittest {
    // byContent replace with count omitted whose content equals the matched
    // block: autoCountUsed=true AND noOp=true. The shared `note` slot must
    // carry BOTH messages (auto-count derivation first, no-op explanation
    // appended), never clobber one with the other.
    auto ctx = makeTestContext("editnoopnote");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "head\nfoo\nbar\ntail\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "foo\nbar\n", mode: "replace", searchContent: "foo\nbar"));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["ok"].boolean, json.toString);
    assert(json["noOp"].boolean, json.toString);
    assert(json["autoCountUsed"].boolean, json.toString);
    const note = json["note"].str;
    assert(note.canFind("auto-derived"), note);
    assert(note.canFind("no change"), note);
}

@(
        "integration: editFile warns on insert-mode anchor duplication (byMarker insert_after), file shows the duplication")
unittest {
    auto ctx = makeTestContext("editanchordup");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "m\nb\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "m\nX", mode: "insert_after", marker: "m"));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["ok"].boolean, json.toString);
    assert(json["anchorDuplicate"].boolean, json.toString);
    const note = json["note"].str;
    assert(note.canFind("appears twice"), note);
    assert(note.canFind("duplicates"), note);
    {
        import std.array : replace;

        const actual = readTestFile(ctx, "test.txt");
        assert(actual == "m\nm\nX\nb\n", actual.replace("\n", "<NL>"));
    }
}

@("integration: editFile warns on insert-mode anchor duplication under dryRun without writing")
unittest {
    auto ctx = makeTestContext("editanchordupdry");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "m\nb\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X\nm", mode: "insert_before", marker: "m", dryRun: true));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["ok"].boolean, json.toString);
    assert(json["anchorDuplicate"].boolean, json.toString);
    assert(json["note"].str.canFind("appears twice"), json.toString);
    assert(readTestFile(ctx, "test.txt") == "m\nb\n", "dryRun never writes");
}

@("integration: editFile echoes replaced lines untruncated at 11 or fewer, absent for insert")
unittest {
    auto ctx = makeTestContext("editreplacedsmall");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "a\nb\nc\nd\ne\nf\n");

    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "X\nY\n", mode: "replace", startLine: 3, count: 3));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    auto rep = json["replaced"].array;
    assert(rep.length == 3, json.toString); // no elision at <= 11 lines
    assert(rep[0].str == "c", json.toString);
    assert(rep[2].str == "e", json.toString);
    assert("replacedTotal" !in json, json.toString); // replacedTotal only with elision
    assert("replacedTruncated" !in json, json.toString); // no elision at <= 11 lines

    // Boundary: exactly 11 replaced lines render untruncated (11 rendered
    // entries are not fewer than the total, so there is nothing to elide)
    createTestFile(ctx, "test11.txt", "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11\n");
    auto r11 = editFile(ctx, UnifiedEditFileParams(path: "test11.txt", content: "n1\nn2\nn3\nn4\nn5\nn6\nn7\nn8\nn9\nn10\nn11\n",
            mode: "replace", startLine: 1, count: 11));
    assert(r11.success, r11.msg);
    auto j11 = parseJSON(r11.msg);
    auto rep11 = j11["replaced"].array;
    assert(rep11.length == 11, j11.toString);
    assert(rep11[0].str == "l1", j11.toString);
    assert(rep11[10].str == "l11", j11.toString);
    assert("replacedTotal" !in j11, j11.toString);
    assert("replacedTruncated" !in j11, j11.toString);

    // Refresh the stale-byLine snapshot: the replace above marked the file dirty
    readFile(ctx, ReadFileParams(path: "test.txt", startLine: 1, count: 5));

    // Insert modes consume nothing: no replaced field at all
    auto ins = editFile(ctx, UnifiedEditFileParams(path: "test.txt", content: "Z\n",
            mode: "insert_after", startLine: 1));
    assert(ins.success, ins.msg);
    auto insJson = parseJSON(ins.msg);
    assert("replaced" !in insJson, ins.msg);
    assert("replacedTotal" !in insJson, ins.msg);
    assert("replacedTruncated" !in insJson, ins.msg);
}

@(
        "integration: byContent insert with duplication combines the autoCount note with the anchorDuplicate note")
unittest {
    auto ctx = makeTestContext("editanchordupbycontent");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "test.txt", "head\nfoo\nbar\ntail\n");

    // byContent insert_after with count omitted: autoCountUsed=true (the count
    // is auto-derived from the matched block) AND anchorDuplicate=true (the
    // content's first line "bar" equals the matched block's last line "bar").
    // The shared `note` slot must carry BOTH messages (auto-count derivation
    // first, anchor-duplication appended), never clobber one with the other.
    auto result = editFile(ctx, UnifiedEditFileParams(path: "test.txt",
            content: "bar\nbaz", mode: "insert_after", searchContent: "foo\nbar"));
    assert(result.success, result.msg);

    auto json = parseJSON(result.msg);
    assert(json["ok"].boolean, json.toString);
    assert(json["autoCountUsed"].boolean, json.toString);
    assert(json["anchorDuplicate"].boolean, json.toString);
    const note = json["note"].str;
    assert(note.canFind("auto-derived"), note);
    assert(note.canFind("appears twice"), note);
}

@(
        "integration: shallow list_directory skips entries failing the read filter and counts only visible entries in total")
unittest {
    import llm.tool_call.io.functions : ListDirectoryParams, listDirectory;
    import std.algorithm : canFind;

    auto ctx = makeTestContext("fs_filter_list_shallow");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "d/a.txt", "a\n");
    createTestFile(ctx, "d/skip/hidden.txt", "h\n");

    ToolLimits tl;
    tl.filesystem.read = FilesystemLimits.CategoryFilter([], ["/skip(/|$)"]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);

    auto listing = listDirectory(ctx, ListDirectoryParams(path: "d"));
    assert(listing.success, listing.msg);
    auto json = parseJSON(listing.msg);
    // only a.txt is visible: the excluded dir is absent, not counted,
    // and consumes no page slot
    assert(json["total"].integer == 1, json.toString);
    assert(json["startIndex"].integer == 1, json.toString);
    assert(json["endIndex"].integer == 1, json.toString);
    auto entries = json["entries"].array;
    assert(entries.length == 1, json.toString);
    assert(entries[0]["path"].str == "d/a.txt", json.toString);
    assert(entries[0]["type"].str == "file", json.toString);
    assert(!listing.msg.canFind("skip"), listing.msg);
}

@("over-limit shallow list_directory returns a page of exactly maxDirEntries entries with correct total, startIndex and endIndex; at the limit it returns all entries with endIndex == total")
unittest {
    import llm.tool_call.io.functions : ListDirectoryParams, listDirectory;
    import std.algorithm : canFind;

    auto ctx = makeTestContext("listcap_shallow");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "d/a.txt", "a\n");
    createTestFile(ctx, "d/b.txt", "b\n");
    createTestFile(ctx, "d/c.txt", "c\n");

    ToolLimits tl;
    tl.maxDirEntries = 2;
    ctx.setFilesystemFilter(tl);
    auto listing = listDirectory(ctx, ListDirectoryParams(path: "d"));
    assert(listing.success, listing.msg);
    auto json = parseJSON(listing.msg);
    assert(json["total"].integer == 3, json.toString);
    assert(json["startIndex"].integer == 1, json.toString);
    assert(json["endIndex"].integer == 2, json.toString);
    auto entries = json["entries"].array;
    assert(entries.length == 2, json.toString);
    // item shape: files carry type + size (which file lands on the page is
    // readdir-order dependent, so check shape, not identity)
    assert(entries[0]["type"].str == "file", json.toString);
    assert(entries[0]["size"].integer >= 0, json.toString);

    ToolLimits tl2;
    tl2.maxDirEntries = 3;
    ctx.setFilesystemFilter(tl2);
    auto ok = listDirectory(ctx, ListDirectoryParams(path: "d"));
    assert(ok.success, ok.msg);
    auto json2 = parseJSON(ok.msg);
    assert(json2["total"].integer == 3, json2.toString);
    assert(json2["endIndex"].integer == 3, json2.toString);
    assert(json2["entries"].array.length == 3, json2.toString);
    assert(ok.msg.canFind("a.txt"), ok.msg);
    assert(ok.msg.canFind("b.txt"), ok.msg);
    assert(ok.msg.canFind("c.txt"), ok.msg);
}

@("recursive list_directory counts subdirectories and files against the page and returns page 1 with the exact total for an over-limit tree")
unittest {
    import llm.tool_call.io.functions : ListDirectoryParams, listDirectory;

    auto ctx = makeTestContext("listcap_recursive");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "a.txt", "a\n");
    createTestFile(ctx, "sub/c.txt", "c\n");

    // SpanMode.depth is depth-first POST-order: a subdirectory's contents
    // come before the subdirectory's own entry (sibling order is readdir
    // order, so only the sub vs sub/c.txt relation is asserted).
    ToolLimits tl;
    tl.maxDirEntries = 3;
    ctx.setFilesystemFilter(tl);
    auto ok = listDirectory(ctx, ListDirectoryParams(path: ".", recursive: true));
    assert(ok.success, ok.msg);
    auto json = parseJSON(ok.msg);
    assert(json["total"].integer == 3, json.toString);
    assert(json["endIndex"].integer == 3, json.toString);
    auto entries = json["entries"].array;
    assert(entries.length == 3, json.toString);
    // post-order: "sub/c.txt" (a sub's content) precedes "sub" (the sub itself)
    long subPos = -1, subcPos = -1;
    foreach (i, e; entries) {
        if (subPos < 0 && e["path"].str == "sub")
            subPos = i;
        if (subcPos < 0 && e["path"].str == "sub/c.txt")
            subcPos = i;
    }
    assert(subcPos >= 0 && subPos >= 0, json.toString);
    assert(subcPos < subPos, json.toString);

    ToolLimits tl2;
    tl2.maxDirEntries = 2;
    ctx.setFilesystemFilter(tl2);
    auto listing = listDirectory(ctx, ListDirectoryParams(path: ".", recursive: true));
    assert(listing.success, listing.msg);
    auto json2 = parseJSON(listing.msg);
    assert(json2["total"].integer == 3, json2.toString);
    assert(json2["startIndex"].integer == 1, json2.toString);
    assert(json2["endIndex"].integer == 2, json2.toString);
    assert(json2["entries"].array.length == 2, json2.toString);
}

@(
        "page 2 of list_directory continues from endIndex + 1 and reaches endIndex == total on the last page")
unittest {
    import llm.tool_call.io.functions : ListDirectoryParams, listDirectory;
    import std.algorithm : canFind;

    auto ctx = makeTestContext("listpage_p2");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "d/a.txt", "a\n");
    createTestFile(ctx, "d/b.txt", "b\n");
    createTestFile(ctx, "d/c.txt", "c\n");

    ToolLimits tl;
    tl.maxDirEntries = 2;
    ctx.setFilesystemFilter(tl);
    auto call1 = listDirectory(ctx, ListDirectoryParams(path: "d"));
    assert(call1.success, call1.msg);
    auto json1 = parseJSON(call1.msg);
    assert(json1["total"].integer == 3, json1.toString);
    assert(json1["startIndex"].integer == 1, json1.toString);
    assert(json1["endIndex"].integer == 2, json1.toString);
    assert(json1["entries"].array.length == 2, json1.toString);

    // page 2 starts where page 1 ended: startIndex = endIndex + 1
    auto call2 = listDirectory(ctx, ListDirectoryParams(path: "d", startIndex: 3));
    assert(call2.success, call2.msg);
    auto json2 = parseJSON(call2.msg);
    assert(json2["total"].integer == 3, json2.toString);
    assert(json2["startIndex"].integer == 3, json2.toString);
    assert(json2["endIndex"].integer == 3, json2.toString); // == total: last page
    auto entries2 = json2["entries"].array;
    assert(entries2.length == 1, json2.toString);

    // the two pages are disjoint (page 1 has 2 entries, page 2 has 1, all from d/)
    // and together cover all three names
    auto p2 = entries2[0]["path"].str;
    assert(!call1.msg.canFind(p2), "page 2 entry already on page 1: " ~ p2);
    auto both = call1.msg ~ call2.msg;
    assert(both.canFind("a.txt"), both);
    assert(both.canFind("b.txt"), both);
    assert(both.canFind("c.txt"), both);
}

@("list_directory with startIndex beyond total succeeds with empty entries and endIndex 0")
unittest {
    import llm.tool_call.io.functions : ListDirectoryParams, listDirectory;

    auto ctx = makeTestContext("listpage_pastend");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "d/a.txt", "a\n");
    createTestFile(ctx, "d/b.txt", "b\n");
    createTestFile(ctx, "d/c.txt", "c\n");

    ToolLimits tl;
    tl.maxDirEntries = 2;
    ctx.setFilesystemFilter(tl);
    auto call = listDirectory(ctx, ListDirectoryParams(path: "d", startIndex: 99));
    assert(call.success, call.msg);
    auto json = parseJSON(call.msg);
    assert(json["total"].integer == 3, json.toString); // unchanged by the paging
    assert(json["startIndex"].integer == 99, json.toString);
    assert(json["endIndex"].integer == 0, json.toString); // empty page
    assert(json["entries"].array.length == 0, json.toString);
}

@("list_directory rejects startIndex 0 with the parameter error")
unittest {
    import llm.tool_call.io.functions : ListDirectoryParams, listDirectory;

    auto ctx = makeTestContext("listpage_start0");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "d/a.txt", "a\n");
    createTestFile(ctx, "d/b.txt", "b\n");
    createTestFile(ctx, "d/c.txt", "c\n");

    ToolLimits tl;
    tl.maxDirEntries = 2;
    ctx.setFilesystemFilter(tl);
    auto call = listDirectory(ctx, ListDirectoryParams(path: "d", startIndex: 0));
    assert(!call.success, call.msg);
    assert(
            call.msg == "error: parameter 'startIndex' is 0 but must be > 0 (1-based index of the first entry to return)",
            call.msg);
}

@(
        "list_directory rejects a count above the configured limit and returns a short page for a count below it")
unittest {
    import llm.tool_call.io.functions : ListDirectoryParams, listDirectory;

    auto ctx = makeTestContext("listpage_count");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "d/a.txt", "a\n");
    createTestFile(ctx, "d/b.txt", "b\n");
    createTestFile(ctx, "d/c.txt", "c\n");

    ToolLimits tl;
    tl.maxDirEntries = 2;
    ctx.setFilesystemFilter(tl);
    auto over = listDirectory(ctx, ListDirectoryParams(path: "d", count: 5));
    assert(!over.success, over.msg);
    assert(over.msg == "error: tried to access 5 entries but the per-call cap is 2 (parameter 'count'). List in chunks with startIndex, e.g. startIndex=1 count=2, then startIndex=3, and so on.",
            over.msg);

    auto shortPage = listDirectory(ctx, ListDirectoryParams(path: "d", count: 1));
    assert(shortPage.success, shortPage.msg);
    auto json = parseJSON(shortPage.msg);
    assert(json["total"].integer == 3, json.toString);
    assert(json["startIndex"].integer == 1, json.toString);
    assert(json["endIndex"].integer == 1, json.toString); // startIndex + count - 1 < total
    assert(json["entries"].array.length == 1, json.toString);
}

@("list_directory on an empty directory succeeds with total 0 and endIndex 0")
unittest {
    import llm.tool_call.io.functions : ListDirectoryParams, listDirectory;

    auto ctx = makeTestContext("listpage_empty");
    scope (exit)
        ctx.teardown;

    mkdirRecurse((ctx.workArea ~ "empty").AbsolutePath.toString);

    ToolLimits tl;
    tl.maxDirEntries = 2;
    ctx.setFilesystemFilter(tl);
    auto call = listDirectory(ctx, ListDirectoryParams(path: "empty"));
    assert(call.success, call.msg);
    auto json = parseJSON(call.msg);
    assert(json["total"].integer == 0, json.toString);
    assert(json["startIndex"].integer == 1, json.toString);
    assert(json["endIndex"].integer == 0, json.toString);
    assert(json["entries"].array.length == 0, json.toString);
}

@("list_directory falls back to the default page cap when maxDirEntries is zero or negative")
unittest {
    import llm.tool_call.io.functions : ListDirectoryParams, listDirectory;

    auto ctx = makeTestContext("listpage_capfallback");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "d/a.txt", "a\n");
    createTestFile(ctx, "d/b.txt", "b\n");
    createTestFile(ctx, "d/c.txt", "c\n");

    // a 0 cap would otherwise hit the count < 1 error: success with all 3
    // entries is the observable proof of the fallback
    ToolLimits tl;
    tl.maxDirEntries = 0;
    ctx.setFilesystemFilter(tl);
    auto z = listDirectory(ctx, ListDirectoryParams(path: "d"));
    assert(z.success, z.msg);
    auto jsonz = parseJSON(z.msg);
    assert(jsonz["entries"].array.length == 3, jsonz.toString);
    assert(jsonz["endIndex"].integer == 3, jsonz.toString);

    ToolLimits tl2;
    tl2.maxDirEntries = -1;
    ctx.setFilesystemFilter(tl2);
    auto n = listDirectory(ctx, ListDirectoryParams(path: "d"));
    assert(n.success, n.msg);
    auto jsonn = parseJSON(n.msg);
    assert(jsonn["entries"].array.length == 3, jsonn.toString);
    assert(jsonn["endIndex"].integer == 3, jsonn.toString);
}

@("list_directory treats omitted, zero, and negative counts as the configured limit")
unittest {
    import llm.tool_call.io.functions : ListDirectoryParams, listDirectory;

    auto ctx = makeTestContext("listpage_countsentinel");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "d/a.txt", "a\n");
    createTestFile(ctx, "d/b.txt", "b\n");
    createTestFile(ctx, "d/c.txt", "c\n");

    ToolLimits tl;
    tl.maxDirEntries = 2;
    ctx.setFilesystemFilter(tl);
    auto omitted = listDirectory(ctx, ListDirectoryParams(path: "d"));
    assert(omitted.success, omitted.msg);
    auto json1 = parseJSON(omitted.msg);
    assert(json1["entries"].array.length == 2, json1.toString);
    assert(json1["endIndex"].integer == 2, json1.toString);

    auto explicit0 = listDirectory(ctx, ListDirectoryParams(path: "d", count: 0));
    assert(explicit0.success, explicit0.msg);
    auto json2 = parseJSON(explicit0.msg);
    assert(json2["entries"].array.length == 2, json2.toString); // same page size as the omitted call
    assert(json2["endIndex"].integer == 2, json2.toString);

    auto negative = listDirectory(ctx, ListDirectoryParams(path: "d", count: -1));
    assert(negative.success, negative.msg);
    auto json3 = parseJSON(negative.msg);
    assert(json3["entries"].array.length == 2, json3.toString);
    assert(json3["endIndex"].integer == 2, json3.toString);
}

@("list_directory generated schema describes directory and pagination parameters")
unittest {
    import std.algorithm : canFind;
    import std.traits : hasUDA;

    import llm.tool_call : ParamOptional, toParams;
    import llm.tool_call.io.functions : ListDirectoryParams;

    const schema = toParams!ListDirectoryParams;
    assert(schema.length == 4, schema.length.to!string);
    assert(schema[0].name == "path" && schema[0].required, schema[0].name);
    assert(schema[1].name == "recursive" && !schema[1].required, schema[1].name);
    assert(schema[2].name == "startIndex" && !schema[2].required, schema[2].name);
    assert(schema[3].name == "count" && !schema[3].required, schema[3].name);
    assert(schema[0].desc.canFind("Path to the directory"), schema[0].desc);
    assert(schema[1].desc.canFind("includes descendants"), schema[1].desc);
    assert(schema[1].desc.canFind("immediate entries only"), schema[1].desc);
    assert(schema[2].desc.canFind("1-based index of the first entry"), schema[2].desc);
    assert(schema[3].desc.canFind("Page size"), schema[3].desc);
    assert(schema[3].desc.canFind("non-positive values use the configured maximum"), schema[3].desc);
    assert(schema[3].desc.canFind("values above it are rejected"), schema[3].desc);
    foreach (param; schema)
        assert(!param.desc.empty, param.name ~ " needs a schema description");

    const defaults = ListDirectoryParams.init;
    assert(defaults.path is null && !defaults.recursive
            && defaults.startIndex == 1 && defaults.count == 0);
    assert(!hasUDA!(__traits(getMember, ListDirectoryParams, "path"), ParamOptional));
    assert(hasUDA!(__traits(getMember, ListDirectoryParams, "recursive"), ParamOptional));
    assert(hasUDA!(__traits(getMember, ListDirectoryParams, "startIndex"), ParamOptional));
    assert(hasUDA!(__traits(getMember, ListDirectoryParams, "count"), ParamOptional));
}

@("list_directory description covers output and pagination semantics")
unittest {
    import std.algorithm : canFind;

    import llm.tool_call : Function;
    import llm.tool_call.io.functions : listDirectory;

    string desc;
    foreach (a; __traits(getAttributes, listDirectory))
        static if (is(typeof(a) == Function))
            desc = a.desc;
    assert(!desc.empty, "listDirectory must carry a @Function description");

    assert(desc.canFind("paginated path/type records"), desc);
    assert(desc.canFind("size for files"), desc);
    assert(desc.canFind("up to count entries starting at startIndex"), desc);
    assert(desc.canFind("total, startIndex and endIndex"), desc);
    assert(desc.canFind("startIndex = endIndex + 1"), desc);
    assert(desc.canFind("endIndex == total or entries is empty"), desc);
    assert(!desc.canFind("native"), desc);
    assert(!desc.canFind("grep_files"), desc);
}

@(
        "integration: write_file into an excluded path is rejected by the configured filesystem filter (write)")
unittest {
    import llm.tool_call.io.functions : WriteFileParams, writeFile;
    import std.file : exists;

    auto ctx = makeTestContext("fs_filter_write_excluded");
    scope (exit)
        ctx.teardown;

    ToolLimits tl;
    tl.filesystem.read = FilesystemLimits.CategoryFilter([], [".*\\.git.*"]);
    tl.filesystem.write = FilesystemLimits.CategoryFilter([], [".*\\.git.*"]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);

    auto result = writeFile(ctx, WriteFileParams(".git/config", "x"));
    assert(!result.success, result.msg);
    assert(result.msg.canFind("rejected by the configured filesystem filter (write)"), result.msg);
    const absTarget = (ctx.workArea ~ ".git/config").AbsolutePath.toString;
    assert(result.msg.canFind(absTarget), result.msg);
    assert(!(ctx.workArea ~ ".git").AbsolutePath.exists, "nothing was created");
}

@("integration: read_file succeeds under a read-allow-all configuration while write is filtered")
unittest {
    import llm.tool_call.io.functions : ReadFileParams, WriteFileParams, readFile, writeFile;
    import std.algorithm : canFind;

    auto ctx = makeTestContext("fs_filter_read_allow_all");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "a.txt", "hello\n");

    ToolLimits tl;
    tl.filesystem.write = FilesystemLimits.CategoryFilter([], [".*\\.git.*"]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);

    auto r = readFile(ctx, ReadFileParams("a.txt", 1, 10));
    assert(r.success, r.msg);
    assert(r.msg.canFind("hello"), r.msg);

    auto w = writeFile(ctx, WriteFileParams(".git/config", "x"));
    assert(!w.success, w.msg);
    assert(w.msg.canFind("rejected by the configured filesystem filter (write)"), w.msg);
}

@(
        "integration: a path outside the workarea is still rejected by the containment check, not the filter")
unittest {
    import llm.tool_call.io.functions : WriteFileParams, writeFile;

    auto ctx = makeTestContext("fs_filter_containment_layering");
    scope (exit)
        ctx.teardown;

    ToolLimits tl;
    tl.filesystem.read = FilesystemLimits.CategoryFilter([], [".*\\.git.*"]);
    tl.filesystem.write = FilesystemLimits.CategoryFilter([], [".*\\.git.*"]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);

    auto result = writeFile(ctx, WriteFileParams("../outside.txt", "x"));
    assert(!result.success, result.msg);
    // Containment beats the filter: the containment error wins, the filter runs last.
    assert(result.msg == "error: path '../outside.txt' must be inside the allowed workarea",
            result.msg);
}

@("integration: with no filesystem configuration the io tools behave exactly as before")
unittest {
    import llm.tool_call.io.functions : ReadFileParams, WriteFileParams, readFile, writeFile;
    import std.algorithm : canFind;

    auto ctx = makeTestContext("fs_filter_default_noop");
    scope (exit)
        ctx.teardown;

    // Default ToolLimits(): the runtime holder is disabled, so every check is
    // a no-op.
    auto w = writeFile(ctx, WriteFileParams("a.txt", "hello\n"));
    assert(w.success, w.msg);
    assert(w.msg == "OK", w.msg);

    auto r = readFile(ctx, ReadFileParams("a.txt", 1, 10));
    assert(r.success, r.msg);
    assert(r.msg.canFind("hello"), r.msg);

    auto miss = readFile(ctx, ReadFileParams("missing.txt", 1, 10));
    assert(!miss.success, miss.msg);
    assert(miss.msg.canFind("error: path 'missing.txt' do not exist"), miss.msg);
}

@("integration: recursive list_directory omits entries failing the read filter and recursive remove_file refuses the whole call")
unittest {
    import llm.tool_call.io.functions : ListDirectoryParams, RemoveFileParams,
        listDirectory, removeFile;
    import std.file : exists;
    import std.algorithm : canFind;

    auto ctx = makeTestContext("fs_filter_list_remove");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "keep.txt", "k\n");
    createTestFile(ctx, "skip/inner.txt", "s\n");

    ToolLimits tl;
    // The pattern must match the excluded directory itself as well as its
    // contents ("/skip/" alone would match only the children - the dir
    // entry's name has no trailing slash).
    tl.filesystem.read = FilesystemLimits.CategoryFilter([], ["/skip(/|$)"]);
    tl.filesystem.write = FilesystemLimits.CategoryFilter([], ["/skip(/|$)"]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);

    auto listing = listDirectory(ctx, ListDirectoryParams(path: ".", recursive: true));
    assert(listing.success, listing.msg);
    auto json = parseJSON(listing.msg);
    // the excluded subtree is absent, not counted in total, and consumes
    // no page slot
    assert(json["total"].integer == 1, json.toString);
    assert(json["endIndex"].integer == 1, json.toString);
    auto entries = json["entries"].array;
    assert(entries.length == 1, json.toString);
    assert(entries[0]["path"].str == "keep.txt", json.toString);
    assert(!listing.msg.canFind("skip"), listing.msg);

    auto result = removeFile(ctx, RemoveFileParams(path: ".", recursive: true));
    assert(!result.success, result.msg);
    assert(result.msg.canFind("recursive remove refused"), result.msg);
    assert(result.msg.canFind("/skip/"), result.msg);
    assert(result.msg.canFind("nothing was deleted"), result.msg);
    assert((ctx.workArea ~ "keep.txt").AbsolutePath.exists, "nothing was deleted");
    assert((ctx.workArea ~ "skip/inner.txt").AbsolutePath.exists,
            "the excluded subtree still exists");
}

// Native grep_files facade (runNativeGrep / runNativeGrepWithOps)

@("native_grep facade renders the full mixed-tree search exactly")
unittest {
    auto ctx = makeTestContext("native_grep_facade_full");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "a/0.d", "hit-zero\n");
    createTestFile(ctx, "a.d", "hit-a\n");
    createTestFile(ctx, "b.d", "hit-b\n");
    createTestFile(ctx, "z/c.d", "hit-c\n");
    createTestFile(ctx, "z0.d", "hit-z0\n");

    auto plan = nativeGrepFacadePlan("hit", 20);
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, ctx.workArea, plan, spies.spy);

    assert(result.success, result.msg);
    assert(result.msg == "./a/0.d:1:hit-zero\n./a.d:1:hit-a\n./b.d:1:hit-b"
            ~ "\n./z/c.d:1:hit-c\n./z0.d:1:hit-z0", result.msg);
    assert(spies.enumerated == [
        ctx.workArea.toString, ctx.workArea.toString ~ "/a",
        ctx.workArea.toString ~ "/z"
    ], spies.enumerated.join(","));
    assert(spies.opened == [
        ctx.workArea.toString ~ "/a/0.d", ctx.workArea.toString ~ "/a.d",
        ctx.workArea.toString ~ "/b.d", ctx.workArea.toString ~ "/z/c.d",
        ctx.workArea.toString ~ "/z0.d"
    ], spies.opened.join(","));
    assert(spies.matcherCalls == 5, spies.matcherCalls.to!string);
    assert(spies.closes == 5, spies.closes.to!string);
}

@("native_grep facade cap 1 keeps the payload and stops all later operations")
unittest {
    auto ctx = makeTestContext("native_grep_facade_cap1");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "a/0.d", "hit-zero\nmore hit\n");
    createTestFile(ctx, "a.d", "hit-a\n");
    createTestFile(ctx, "b.d", "hit-b\n");
    createTestFile(ctx, "z/c.d", "hit-c\n");
    createTestFile(ctx, "z0.d", "hit-z0\n");

    auto plan = nativeGrepFacadePlan("hit", 1);
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, ctx.workArea, plan, spies.spy);

    assert(result.success, result.msg);
    assert(result.msg == "./a/0.d:1:hit-zero", result.msg);
    // The cap stop permits only the already-acquired shallow batches.
    // No later enumeration, open, read, or matcher call may occur.
    assert(spies.enumerated == [
        ctx.workArea.toString, ctx.workArea.toString ~ "/a"
    ], spies.enumerated.join(","));
    assert(spies.opened == [ctx.workArea.toString ~ "/a/0.d"], spies.opened.join(","));
    assert(spies.matcherCalls == 1, spies.matcherCalls.to!string);
    assert(spies.readCalls == 2, spies.readCalls.to!string);
    assert(spies.closes == 1, spies.closes.to!string);
}

@(
        "native_grep facade intermediate cap keeps the payload and ignores later malformed and throwing entries")
unittest {
    auto ctx = makeTestContext("native_grep_facade_cap3");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "a/0.d", "hit-zero\n");
    createTestFile(ctx, "a.d", "hit-a\n");
    createTestFile(ctx, "b.d", "hit-b\n");
    // Reaching the third match at b.d must leave these later entries untouched.
    createTestFile(ctx, "z/c.d", "\xFF\xFE malformed\n");
    createTestFile(ctx, "z0.d", "hit-z0\n");

    auto plan = nativeGrepFacadePlan("hit", 3);
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);
    bool openedZ0;
    spies.spy.open = (string p) {
        if (p.canFind("z0.d")) {
            openedZ0 = true;
            throw new Exception("late open boom secret");
        }
        spies.opened ~= p;
        return spies.defaults.open(p);
    };
    bool readZ;
    spies.spy.read = (ref File f, ubyte[] b) {
        ++spies.readCalls;
        if (f.name.canFind("z/c.d")) {
            readZ = true;
            throw new Exception("late read boom secret");
        }
        return spies.defaults.read(f, b);
    };

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, ctx.workArea, plan, spies.spy);

    assert(result.success, result.msg);
    assert(result.msg == "./a/0.d:1:hit-zero\n./a.d:1:hit-a\n./b.d:1:hit-b", result.msg);
    assert(!openedZ0 && !readZ, "reaching the cap must prevent every later open and read");
    assert(spies.enumerated == [
        ctx.workArea.toString, ctx.workArea.toString ~ "/a"
    ], spies.enumerated.join(","));
    assert(spies.matcherCalls == 3, spies.matcherCalls.to!string);
    assert(spies.readCalls == 6, spies.readCalls.to!string);
    assert(spies.closes == 3, spies.closes.to!string);
}

@(
        "native_grep facade empty tree, glob-only, filter-only, and binary-only searches return exact empty success")
unittest {
    auto emptyCtx = makeTestContext("native_grep_facade_empty_tree");
    scope (exit)
        emptyCtx.teardown;
    {
        auto plan = nativeGrepFacadePlan("hit", 20);
        FileContext baseCtx = emptyCtx;
        const result = runNativeGrep(baseCtx, emptyCtx.workArea, plan);
        assert(result.success, result.msg);
        assert(result.msg.empty, result.msg);
    }

    auto globCtx = makeTestContext("native_grep_facade_glob_only");
    scope (exit)
        globCtx.teardown;
    createTestFile(globCtx, "a.d", "hit\n");
    createTestFile(globCtx, "b.txt", "hit\n");
    {
        auto plan = nativeGrepFacadePlan("hit", 20, true, "*.md");
        FileContext baseCtx = globCtx;
        const result = runNativeGrep(baseCtx, globCtx.workArea, plan);
        assert(result.success, result.msg);
        assert(result.msg.empty, result.msg);
    }

    auto filterCtx = makeTestContext("native_grep_facade_filter_only");
    scope (exit)
        filterCtx.teardown;
    createTestFile(filterCtx, "a.d", "hit\n");
    createTestFile(filterCtx, "b.d", "hit\n");
    {
        ToolLimits tl;
        tl.filesystem.read = FilesystemLimits.CategoryFilter([], ["/"]);
        tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
        filterCtx.setFilesystemFilter(tl);
        auto plan = nativeGrepFacadePlan("hit", 20);
        FileContext baseCtx = filterCtx;
        const result = runNativeGrep(baseCtx, filterCtx.workArea, plan);
        assert(result.success, result.msg);
        assert(result.msg.empty, result.msg);
    }

    auto binaryCtx = makeTestContext("native_grep_facade_binary_only");
    scope (exit)
        binaryCtx.teardown;
    createTestFile(binaryCtx, "blob.d", "\x00hit\n");
    {
        NativeGrepFacadeSpies spies;
        buildNativeGrepFacadeSpies(spies);
        auto plan = nativeGrepFacadePlan("hit", 20);
        FileContext baseCtx = binaryCtx;
        const result = runNativeGrepWithOps(baseCtx, binaryCtx.workArea, plan, spies.spy);
        assert(result.success, result.msg);
        assert(result.msg.empty, result.msg);
        assert(spies.matcherCalls == 0, spies.matcherCalls.to!string);
        assert(spies.closes == 1, spies.closes.to!string);
    }
}

@("native_grep facade direct-file root renders the normalized display root exactly")
unittest {
    auto ctx = makeTestContext("native_grep_facade_direct_file");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "note.txt", "hit one\nhit two\nfiller\n");

    auto plan = nativeGrepFacadePlan("hit", 20, true, "*", "./note.txt");
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);
    const root = (ctx.workArea ~ "note.txt").AbsolutePath;

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, root, plan, spies.spy);
    assert(result.success, result.msg);
    assert(result.msg == "note.txt:1:hit one\nnote.txt:2:hit two", result.msg);
    assert(spies.opened == [root.toString], spies.opened.join(","));
    assert(spies.matcherCalls == 3, spies.matcherCalls.to!string);

    // Denying the direct-file root returns empty success without another open.
    ToolLimits tl;
    tl.filesystem.read = FilesystemLimits.CategoryFilter([], ["/note\\.txt$"]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);
    const denied = runNativeGrepWithOps(baseCtx, root, plan, spies.spy);
    assert(denied.success, denied.msg);
    assert(denied.msg.empty, denied.msg);
    assert(spies.opened == [root.toString], spies.opened.join(","));
}

@("native_grep facade unsupported and missing roots report sanitized display-root errors")
unittest {
    version (Posix) {
        auto ctx = makeTestContext("native_grep_facade_unsupported_root");
        scope (exit)
            ctx.teardown;
        createTestFile(ctx, "real.txt", "hit\n");
        createTestFile(ctx, "real-dir/inside.txt", "hit\n");

        import core.sys.posix.sys.stat : mkfifo, S_IFIFO;
        import std.file : symlink;
        import std.string : toStringz;

        const fifoPath = (ctx.workArea ~ "pipe").AbsolutePath.toString;
        assert(mkfifo(toStringz(fifoPath), cast(uint)(S_IFIFO | 384)) == 0);
        symlink("real.txt", (ctx.workArea ~ "file-link").AbsolutePath.toString);
        symlink("real-dir", (ctx.workArea ~ "dir-link").AbsolutePath.toString);

        FileContext baseCtx = ctx;
        void assertUnsupported(string name) {
            auto plan = nativeGrepFacadePlan("hit", 20, true, "*", "./" ~ name);
            const result = runNativeGrep(baseCtx, (ctx.workArea ~ name).AbsolutePath, plan);
            assert(!result.success, result.msg);
            assert(result.msg == "error: path '" ~ name ~ "': regular file or directory required",
                    result.msg);
        }

        assertUnsupported("pipe");
        assertUnsupported("file-link");
        assertUnsupported("dir-link");
        assertUnsupported("missing");
    }
}

@("native_grep facade non-recursive plans open immediate children only")
unittest {
    auto ctx = makeTestContext("native_grep_facade_nonrecursive");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "top.d", "hit\n");
    createTestFile(ctx, "sub/inner.d", "hit\n");
    createTestFile(ctx, "sub/deep/deeper.d", "hit\n");

    auto plan = nativeGrepFacadePlan("hit", 20, false);
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, ctx.workArea, plan, spies.spy);

    assert(result.success, result.msg);
    assert(result.msg == "./top.d:1:hit", result.msg);
    assert(spies.enumerated == [ctx.workArea.toString], spies.enumerated.join(","));
    assert(spies.opened == [ctx.workArea.toString ~ "/top.d"], spies.opened.join(","));
    assert(spies.matcherCalls == 1, spies.matcherCalls.to!string);
}

@("native_grep facade late enumeration failure discards earlier matches")
unittest {
    auto ctx = makeTestContext("native_grep_facade_enum_fail");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "a/0.d", "hit-a\n");
    createTestFile(ctx, "boom/keep.txt", "unreachable\n");

    auto plan = nativeGrepFacadePlan("hit", 20);
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);
    spies.spy.enumerate = (string p) {
        spies.enumerated ~= p;
        if (p.canFind("/boom")) {
            throw new Exception("enumerate boom /abs secret");
        }
        return spies.defaults.enumerate(p);
    };

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, ctx.workArea, plan, spies.spy);

    assert(!result.success, result.msg);
    assert(result.msg == "error: directory enumeration failed for './boom'", result.msg);
    assert(!result.msg.canFind("hit-a") && !result.msg.canFind("secret"), result.msg);
}

@("native_grep facade late open failure discards earlier matches")
unittest {
    auto ctx = makeTestContext("native_grep_facade_open_fail");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "a.d", "hit-a\n");
    createTestFile(ctx, "b.d", "hit-b\n");

    auto plan = nativeGrepFacadePlan("hit", 20);
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);
    spies.spy.open = (string p) {
        if (p.canFind("/b.d")) {
            throw new Exception("open boom /abs secret");
        }
        spies.opened ~= p;
        return spies.defaults.open(p);
    };

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, ctx.workArea, plan, spies.spy);

    assert(!result.success, result.msg);
    assert(result.msg == "error: file open failed for './b.d'", result.msg);
    assert(!result.msg.canFind("hit-a") && !result.msg.canFind("secret"), result.msg);
    // Only a.d completed a scan. A failed open does not reach the guarded close.
    assert(spies.closes == 1, spies.closes.to!string);
}

@("native_grep facade late read failure discards earlier matches")
unittest {
    auto ctx = makeTestContext("native_grep_facade_read_fail");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "a.d", "hit-a\n");
    createTestFile(ctx, "b.d", "hit-b\n");

    auto plan = nativeGrepFacadePlan("hit", 20);
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);
    spies.spy.read = (ref File f, ubyte[] b) {
        ++spies.readCalls;
        if (f.name.canFind("/b.d")) {
            throw new Exception("read boom /abs secret");
        }
        return spies.defaults.read(f, b);
    };

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, ctx.workArea, plan, spies.spy);

    assert(!result.success, result.msg);
    assert(result.msg == "error: file read failed for './b.d'", result.msg);
    assert(!result.msg.canFind("hit-a") && !result.msg.canFind("secret"), result.msg);
    assert(spies.readCalls == 3, spies.readCalls.to!string);
    assert(spies.closes == 2, spies.closes.to!string);
}

@("native_grep facade late decode failure discards earlier matches")
unittest {
    auto ctx = makeTestContext("native_grep_facade_decode_fail");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "a.d", "hit-a\n");
    createTestFile(ctx, "b.d", "good\nhit-b\xFF\n");

    auto plan = nativeGrepFacadePlan("hit", 20);
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, ctx.workArea, plan, spies.spy);

    assert(!result.success, result.msg);
    assert(result.msg == "error: invalid UTF-8 in './b.d' at line 2", result.msg);
    assert(!result.msg.canFind("hit-a") && !result.msg.canFind("hit-b"), result.msg);
    assert(spies.closes == 2, spies.closes.to!string);
}

@("native_grep facade late regex failure discards earlier matches")
unittest {
    auto ctx = makeTestContext("native_grep_facade_regex_fail");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "a.d", "hit-a\n");
    createTestFile(ctx, "b.d", "hit-b\n");

    auto plan = nativeGrepFacadePlan("hit", 20);
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);
    spies.spy.matches = (string line, ref Regex!char pattern) {
        ++spies.matcherCalls;
        if (line.canFind("hit-b")) {
            throw new Exception("regex boom /abs secret");
        }
        return spies.defaults.matches(line, pattern);
    };

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, ctx.workArea, plan, spies.spy);

    assert(!result.success, result.msg);
    assert(result.msg == "error: regex evaluation failed in './b.d' at line 1", result.msg);
    assert(!result.msg.canFind("hit-a") && !result.msg.canFind("secret"), result.msg);
    assert(spies.closes == 2, spies.closes.to!string);
}

@("native_grep facade cap stop keeps its match when guarded close throws")
unittest {
    auto ctx = makeTestContext("native_grep_facade_cap_close");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "x.d", "hit\n");
    createTestFile(ctx, "y.d", "hit\n");

    auto plan = nativeGrepFacadePlan("hit", 1);
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);
    spies.spy.close = (ref File f) {
        ++spies.closes;
        throw new Exception("close boom /abs secret");
    };

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, ctx.workArea, plan, spies.spy);

    assert(result.success, result.msg);
    assert(result.msg == "./x.d:1:hit", result.msg);
    assert(spies.closes == 1, spies.closes.to!string);
}

@("native_grep facade rejects a non-positive plan cap before touching the filesystem")
unittest {
    auto ctx = makeTestContext("native_grep_facade_zero_cap");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "hit.d", "hit\n");

    auto plan = nativeGrepFacadePlan("hit", 0);
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);

    FileContext baseCtx = ctx;
    bool threw;
    try {
        runNativeGrepWithOps(baseCtx, ctx.workArea, plan, spies.spy);
    } catch (Error e) {
        threw = true;
        assert(e.msg == "grep_files plan requires maxResults >= 1", e.msg);
    }
    assert(threw, "a non-positive plan cap must fail before filesystem access");
    assert(spies.enumerated.empty && spies.opened.empty && spies.matcherCalls == 0
            && spies.closes == 0, "no filesystem operation may run for a non-positive cap");
}

@("integration: grep_files returns no result lines from files failing the read filter")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("fs_filter_grep");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "a.txt", "needle here\n");
    createTestFile(ctx, "skip/secret.txt", "needle hidden\n");

    ToolLimits tl;
    tl.filesystem.read = FilesystemLimits.CategoryFilter([], ["/skip/"]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);

    // Only the allowed file contributes a match with a normalized caller-relative path.
    auto mixed = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "needle"));
    assert(mixed.success, mixed.msg);
    assert(mixed.msg == "./a.txt:1:needle here", mixed.msg);

    // A match only in an excluded file returns empty success.
    auto only = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "hidden"));
    assert(only.success, only.msg);
    assert(only.msg == "", only.msg);
}

@("native_grep generated schema exposes the native grep_files contract")
unittest {
    import std.algorithm : canFind;
    import std.traits : hasUDA;

    import llm.tool_call : ParamOptional, toParams;

    const schema = toParams!GrepFilesParams;
    assert(schema.length == 6, schema.length.to!string);
    assert(schema[0].name == "path" && schema[0].required, schema[0].name);
    assert(schema[1].name == "pattern" && schema[1].required, schema[1].name);
    assert(schema[2].name == "maxResults" && !schema[2].required, schema[2].name);
    assert(schema[3].name == "glob" && !schema[3].required, schema[3].name);
    assert(schema[4].name == "recursive" && !schema[4].required, schema[4].name);
    assert(schema[5].name == "ignoreCase" && !schema[5].required, schema[5].name);
    assert(schema[0].desc.canFind("File or directory to search"), schema[0].desc);
    assert(schema[1].desc == "Regular expression to match against each complete line",
            schema[1].desc);
    assert(schema[2].desc.canFind("combined number of matching lines"), schema[2].desc);
    assert(schema[2].desc.canFind("across all files"), schema[2].desc);
    assert(schema[2].desc.canFind("minimum 1 and capped by the configured maximum"), schema[2].desc);
    assert(schema[3].desc.canFind("Root-relative glob"), schema[3].desc);
    assert(schema[3].desc.canFind("Wildcards match '/' and '.'"), schema[3].desc);
    assert(schema[3].desc.canFind("empty selects nothing"), schema[3].desc);
    assert(schema[3].desc.canFind("case-sensitive"), schema[3].desc);
    assert(schema[4].desc.canFind("non-symlink subdirectories"), schema[4].desc);
    assert(schema[4].desc.canFind("immediate regular-file children only when false"),
            schema[4].desc);
    assert(schema[5].desc.canFind("Case-insensitive regular-expression matching"), schema[5].desc);
    assert(schema[5].desc.canFind("does not change glob case sensitivity"), schema[5].desc);
    foreach (param; schema)
        assert(!param.desc.empty, param.name ~ " needs a schema description");

    // Field defaults and optionality behind the generated schema.
    const defaults = GrepFilesParams.init;
    assert(defaults.glob == "*" && defaults.recursive && !defaults.ignoreCase
            && defaults.maxResults == 20);
    assert(hasUDA!(__traits(getMember, GrepFilesParams, "glob"), ParamOptional));
    assert(hasUDA!(__traits(getMember, GrepFilesParams, "recursive"), ParamOptional));
    assert(hasUDA!(__traits(getMember, GrepFilesParams, "ignoreCase"), ParamOptional));
    assert(hasUDA!(__traits(getMember, GrepFilesParams, "maxResults"), ParamOptional));
    assert(!hasUDA!(__traits(getMember, GrepFilesParams, "path"), ParamOptional));
    assert(!hasUDA!(__traits(getMember, GrepFilesParams, "pattern"), ParamOptional));
}

@("native_grep description covers matching and output semantics")
unittest {
    import std.algorithm : canFind;

    import llm.tool_call : Function;

    string desc;
    foreach (a; __traits(getAttributes, grepFiles))
        static if (is(typeof(a) == Function))
            desc = a.desc;
    assert(!desc.empty, "grepFiles must carry a @Function description");

    assert(desc.canFind("regular files"), desc);
    assert(desc.canFind("selected by path and glob"), desc);
    assert(desc.canFind("path:line:text"), desc);
    assert(desc.canFind("1-based line numbers"), desc);
    assert(desc.canFind("deterministic traversal order"), desc);
    assert(desc.canFind("empty message"), desc);
}

@("native_grep public scalar limits stay exact and precede request compilation")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_limits");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "a.d", "hit\n");

    auto over = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "hit", maxResults: 1001));
    assert(!over.success, over.msg);
    assert(over.msg == "error: requested maxResults 1001 exceeds limit 1000", over.msg);

    auto zero = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "hit", maxResults: 0));
    assert(!zero.success, zero.msg);
    assert(zero.msg == "error: maxResults must be >= 1", zero.msg);

    // An over-limit cap wins over a malformed glob because scalar checks precede compilation.
    auto scalarWins = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "hit",
            glob: "src/[", maxResults: 1001));
    assert(!scalarWins.success, scalarWins.msg);
    assert(scalarWins.msg == "error: requested maxResults 1001 exceeds limit 1000", scalarWins.msg);
}

@("native_grep public adapter validates glob before regex and both before the root")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_precedence");
    scope (exit)
        ctx.teardown;

    // Invalid globs fail before root validation, so no filesystem operation can run.
    auto globFirst = grepFiles(ctx, GrepFilesParams(path: "missing-dir",
            pattern: "hit", glob: "src/[abc.d"));
    assert(!globFirst.success, globFirst.msg);
    assert(globFirst.msg == "error: invalid glob 'src/[abc.d': unmatched '['", globFirst.msg);

    // An invalid regex also fails before validation of the missing root.
    auto regexNext = grepFiles(ctx, GrepFilesParams(path: "missing-dir", pattern: "(unclosed"));
    assert(!regexNext.success, regexNext.msg);
    assert(regexNext.msg.startsWith("error: invalid regex '(unclosed': "), regexNext.msg);

    // When both are invalid, the glob error wins.
    auto globBeforeRegex = grepFiles(ctx, GrepFilesParams(path: "missing-dir",
            pattern: "(unclosed", glob: "src/{d,di"));
    assert(!globBeforeRegex.success, globBeforeRegex.msg);
    assert(globBeforeRegex.msg == "error: invalid glob 'src/{d,di': unmatched '{'",
            globBeforeRegex.msg);
}

@("native_grep public adapter preserves root-validation errors verbatim")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_roots");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "inside.d", "hit\n");

    auto absolute = grepFiles(ctx, GrepFilesParams(path: "/etc", pattern: "hit"));
    assert(!absolute.success, absolute.msg);
    assert(absolute.msg == "error: path '/etc' is an absolute path. Only relative paths are allowed",
            absolute.msg);

    auto outside = grepFiles(ctx, GrepFilesParams(path: "../escape.d", pattern: "hit"));
    assert(!outside.success, outside.msg);
    assert(outside.msg == "error: path '../escape.d' must be inside the allowed workarea",
            outside.msg);

    auto missing = grepFiles(ctx, GrepFilesParams(path: "no-such-dir", pattern: "hit"));
    assert(!missing.success, missing.msg);
    assert(missing.msg == "error: path 'no-such-dir' do not exist", missing.msg);
}

@("native_grep public adapter reports exact empty success without external failure modes")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_empty");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "a.txt", "nothing here\n");
    createTestFile(ctx, "blob.bin", "needle\0rest\n");

    // An ordinary no-match search returns empty success.
    auto noMatch = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "absent"));
    assert(noMatch.success, noMatch.msg);
    assert(noMatch.msg == "", noMatch.msg);

    // Binary-only candidates also return empty success.
    auto allBinary = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "needle"));
    assert(allBinary.success, allBinary.msg);
    assert(allBinary.msg == "", allBinary.msg);

    // An empty glob is valid and selects nothing.
    auto emptyGlob = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "nothing", glob: ""));
    assert(emptyGlob.success, emptyGlob.msg);
    assert(emptyGlob.msg == "", emptyGlob.msg);
}

@("native_grep public adapter renders native output and caps globally")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_basic");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "src/a.d", "needle top\n");
    createTestFile(ctx, "src/nested/leaf.d", "needle one\nno hit\nneedle two\n");
    createTestFile(ctx, "src/z/inner.d", "needle deep\n");

    // Cap 2 returns the first two records in traversal order.
    // The later match in z/inner.d stays omitted.
    const result = grepFiles(ctx, GrepFilesParams(path: "src", pattern: "needle", maxResults: 2));
    assert(result.success, result.msg);
    assert(result.msg == "src/a.d:1:needle top\nsrc/nested/leaf.d:1:needle one", result.msg);
    // Output uses caller-relative paths without absolute workarea or external-command artifacts.
    assert(!result.msg.canFind(ctx.workArea.toString), result.msg);
}

// Public grep_files output must match native traversal and rendering.

@("native_grep public glob patterns select exact path sets")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_glob_goldens");
    scope (exit)
        ctx.teardown;

    createTestFile(ctx, "parser.d", "g\n");
    createTestFile(ctx, "src/types.d", "g\n");
    createTestFile(ctx, "src/nested/leaf.d", "g\n");
    createTestFile(ctx, ".hidden.d", "g\n");
    createTestFile(ctx, ".config/ignored.d", "g\n");
    createTestFile(ctx, "src/UPPER.D", "g\n");
    createTestFile(ctx, "src/other.di", "g\n");

    void assertGlob(string glob, string expected) {
        const r = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "g", glob: glob));
        assert(r.success, glob ~ ": " ~ r.msg);
        assert(r.msg == expected, glob ~ ": " ~ r.msg);
    }

    // `*` includes dot-prefixed paths at every depth.
    // Nonmatching directories are still descended.
    assertGlob("*", "./.config/ignored.d:1:g\n./.hidden.d:1:g\n./parser.d:1:g"
            ~ "\n./src/UPPER.D:1:g\n./src/nested/leaf.d:1:g\n./src/other.di:1:g"
            ~ "\n./src/types.d:1:g");
    assertGlob("*.d", "./.config/ignored.d:1:g\n./.hidden.d:1:g\n./parser.d:1:g"
            ~ "\n./src/nested/leaf.d:1:g\n./src/types.d:1:g");
    // src/*.d is scoped to src descendants only.
    assertGlob("src/*.d", "./src/nested/leaf.d:1:g\n./src/types.d:1:g");
    // ** requires at least one '/' before the basename.
    assertGlob("**/*.d", "./.config/ignored.d:1:g\n./src/nested/leaf.d:1:g\n./src/types.d:1:g");
    assertGlob("src/*.{d,di}", "./src/nested/leaf.d:1:g\n./src/other.di:1:g\n./src/types.d:1:g");
    // A backslash is a separator exactly like '/'.
    assertGlob("src\\*.d", "./src/nested/leaf.d:1:g\n./src/types.d:1:g");
}

@("native_grep public glob case sensitivity stays fixed while ignoreCase drives the regex")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_glob_case");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "src/UPPER.D", "Case Mix\n");

    // ignoreCase affects only the regex, so the case-sensitive glob still misses .D.
    const noGlobMatch = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "case mix",
            glob: "*.d", ignoreCase: true));
    assert(noGlobMatch.success, noGlobMatch.msg);
    assert(noGlobMatch.msg == "", noGlobMatch.msg);

    const globMatch = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "case mix",
            glob: "*.D", ignoreCase: true));
    assert(globMatch.success, globMatch.msg);
    assert(globMatch.msg == "./src/UPPER.D:1:Case Mix", globMatch.msg);

    // Without ignoreCase the same case-variant regex matches nothing.
    const exactOnly = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "CASE MIX", glob: "*.D"));
    assert(exactOnly.success, exactOnly.msg);
    assert(exactOnly.msg == "", exactOnly.msg);
}

@("native_grep public malformed absolute and parent globs fail before filesystem access")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_glob_errors");
    scope (exit)
        ctx.teardown;

    void assertGlobError(string glob, string expected) {
        const r = grepFiles(ctx, GrepFilesParams(path: "missing-dir", pattern: "hit", glob: glob));
        assert(!r.success, glob ~ ": " ~ r.msg);
        assert(r.msg == expected, glob ~ ": " ~ r.msg);
    }

    assertGlobError("src/[abc.d", "error: invalid glob 'src/[abc.d': unmatched '['");
    assertGlobError("src/{d,di", "error: invalid glob 'src/{d,di': unmatched '{'");
    assertGlobError("src]/*.d", "error: invalid glob 'src]/*.d': unmatched ']'");

    const absolute = grepFiles(ctx, GrepFilesParams(path: "missing-dir",
            pattern: "hit", glob: "/src/*.d"));
    assert(!absolute.success, absolute.msg);
    assert(absolute.msg == "error: invalid glob '/src/*.d': must be root-relative", absolute.msg);

    const parent = grepFiles(ctx, GrepFilesParams(path: "missing-dir", pattern: "hit",
            glob: "src/.."));
    assert(!parent.success, parent.msg);
    assert(parent.msg == "error: invalid glob 'src/..': '..' segments are not allowed", parent.msg);
}

@("native_grep public direct-file root matches base-name globs only")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_direct_root");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "src/types.d", "g\n");

    // The base-name style glob selects the direct file.
    const base = grepFiles(ctx, GrepFilesParams(path: "src/types.d", pattern: "g"));
    assert(base.success, base.msg);
    assert(base.msg == "src/types.d:1:g", base.msg);

    const baseName = grepFiles(ctx, GrepFilesParams(path: "src/types.d",
            pattern: "g", glob: "types.d"));
    assert(baseName.success, baseName.msg);
    assert(baseName.msg == "src/types.d:1:g", baseName.msg);

    // Path-scoped and recursive globs cannot match a base name.
    const dirScoped = grepFiles(ctx, GrepFilesParams(path: "src/types.d",
            pattern: "g", glob: "src/*.d"));
    assert(dirScoped.success, dirScoped.msg);
    assert(dirScoped.msg == "", dirScoped.msg);

    const recursive = grepFiles(ctx, GrepFilesParams(path: "src/types.d",
            pattern: "g", glob: "**/*.d"));
    assert(recursive.success, recursive.msg);
    assert(recursive.msg == "", recursive.msg);
}

@("native_grep facade direct-file glob mismatch performs no content operation")
unittest {
    auto ctx = makeTestContext("native_grep_facade_direct_glob_mismatch");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "src/types.d", "hit\n");

    auto plan = nativeGrepFacadePlan("hit", 20, true, "src/*.d", "src/types.d");
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, (ctx.workArea ~ "src/types.d")
            .AbsolutePath, plan, spies.spy);

    assert(result.success, result.msg);
    assert(result.msg.empty, result.msg);
    assert(spies.enumerated.empty, spies.enumerated.join(","));
    assert(spies.opened.empty, spies.opened.join(","));
    assert(spies.readCalls == 0, spies.readCalls.to!string);
    assert(spies.matcherCalls == 0, spies.matcherCalls.to!string);
    assert(spies.closes == 0, spies.closes.to!string);
}

@(
        "native_grep public recursion flag selects immediate children and still descends nonmatching directories")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_recursion");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "top.d", "g\n");
    createTestFile(ctx, "sub/inner.d", "g\n");
    createTestFile(ctx, "sub/deep/deeper.d", "g\n");

    const flat = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "g", recursive: false));
    assert(flat.success, flat.msg);
    assert(flat.msg == "./top.d:1:g", flat.msg);

    const deep = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "g"));
    assert(deep.success, deep.msg);
    assert(deep.msg == "./sub/deep/deeper.d:1:g\n./sub/inner.d:1:g\n./top.d:1:g", deep.msg);
}

@("native_grep public filter policy denies files independently of their parent directory")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_filter_tree");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "denied/blocked.d", "g denied\n");
    createTestFile(ctx, "denied/allowed.d", "g allowed\n");
    createTestFile(ctx, "top.d", "g top\n");

    ToolLimits tl;
    tl.filesystem.read = FilesystemLimits.CategoryFilter([], [
        "/denied$", "/blocked\\.d$"
    ]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);

    const r = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "g"));
    assert(r.success, r.msg);
    assert(r.msg == "./denied/allowed.d:1:g allowed\n./top.d:1:g top", r.msg);
}

@(
        "native_grep facade denied malformed files are never opened while an allowed malformed sibling fails")
unittest {
    // A denied malformed file returns empty success without content operations.
    auto deniedCtx = makeTestContext("native_grep_facade_denied_malformed");
    scope (exit)
        deniedCtx.teardown;
    createTestFile(deniedCtx, "denied/bad.d", "\xFF\xFE malformed\n");

    ToolLimits denied;
    denied.filesystem.read = FilesystemLimits.CategoryFilter([], ["/denied/"]);
    denied.filesystemFilterRuntime = buildFilesystemFilterRuntime(denied);
    deniedCtx.setFilesystemFilter(denied);

    auto deniedPlan = nativeGrepFacadePlan("needle", 20);
    NativeGrepFacadeSpies deniedSpies;
    buildNativeGrepFacadeSpies(deniedSpies);

    FileContext deniedBase = deniedCtx;
    const deniedResult = runNativeGrepWithOps(deniedBase, deniedCtx.workArea,
            deniedPlan, deniedSpies.spy);
    assert(deniedResult.success, deniedResult.msg);
    assert(deniedResult.msg.empty, deniedResult.msg);
    assert(deniedSpies.opened.empty, deniedSpies.opened.join(","));
    assert(deniedSpies.matcherCalls == 0, deniedSpies.matcherCalls.to!string);

    // The allowed malformed sibling causes a failure while the denied file remains unopened.
    auto siblingCtx = makeTestContext("native_grep_facade_allowed_malformed");
    scope (exit)
        siblingCtx.teardown;
    createTestFile(siblingCtx, "denied/bad.d", "\xFF\xFE malformed\n");
    createTestFile(siblingCtx, "sibling.d", "needle\n\xFF trailing\n");

    ToolLimits allowed;
    allowed.filesystem.read = FilesystemLimits.CategoryFilter([], ["/denied/"]);
    allowed.filesystemFilterRuntime = buildFilesystemFilterRuntime(allowed);
    siblingCtx.setFilesystemFilter(allowed);

    auto siblingPlan = nativeGrepFacadePlan("needle", 20);
    NativeGrepFacadeSpies siblingSpies;
    buildNativeGrepFacadeSpies(siblingSpies);

    FileContext siblingBase = siblingCtx;
    const failed = runNativeGrepWithOps(siblingBase, siblingCtx.workArea,
            siblingPlan, siblingSpies.spy);
    assert(!failed.success, failed.msg);
    assert(failed.msg == "error: invalid UTF-8 in './sibling.d' at line 2", failed.msg);
    assert(siblingSpies.opened == [siblingCtx.workArea.toString ~ "/sibling.d"],
            siblingSpies.opened.join(","));
}

@("native_grep facade enumeration failure of a filter-denied directory remains fatal")
unittest {
    auto ctx = makeTestContext("native_grep_facade_denied_enum_fail");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "boom/keep.d", "hit\n");

    // Filter denial does not suppress an enumeration failure during descent.
    ToolLimits tl;
    tl.filesystem.read = FilesystemLimits.CategoryFilter([], ["/boom$"]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);

    auto plan = nativeGrepFacadePlan("hit", 20);
    NativeGrepFacadeSpies spies;
    buildNativeGrepFacadeSpies(spies);
    spies.spy.enumerate = (string p) {
        if (p.canFind("/boom"))
            throw new Exception("enumeration boom secret");
        spies.enumerated ~= p;
        return spies.defaults.enumerate(p);
    };

    FileContext baseCtx = ctx;
    const result = runNativeGrepWithOps(baseCtx, ctx.workArea, plan, spies.spy);

    assert(!result.success, result.msg);
    assert(result.msg == "error: directory enumeration failed for './boom'", result.msg);
}

@("native_grep public display paths normalize every caller root spelling")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_display_roots");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "a.d", "g\n");
    createTestFile(ctx, "src/a.d", "g\n");

    const dot = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "g"));
    assert(dot.success, dot.msg);
    assert(dot.msg == "./a.d:1:g\n./src/a.d:1:g", dot.msg);

    foreach (root; ["src", "src/", "src//", "./src", "src/nested/.."]) {
        const r = grepFiles(ctx, GrepFilesParams(path: root, pattern: "g"));
        assert(r.success, root ~ ": " ~ r.msg);
        assert(r.msg == "src/a.d:1:g", root ~ ": " ~ r.msg);
    }

    const direct = grepFiles(ctx, GrepFilesParams(path: "src//a.d", pattern: "g"));
    assert(direct.success, direct.msg);
    assert(direct.msg == "src/a.d:1:g", direct.msg);
}

@("native_grep public output keeps colons literal and filters on absolute paths")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_colons");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "weird:name.d", "key:value with g\n");

    const literal = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "g"));
    assert(literal.success, literal.msg);
    assert(literal.msg == "./weird:name.d:1:key:value with g", literal.msg);

    // Excludes use absolute candidate paths rather than rendered paths, including paths containing colons.
    createTestFile(ctx, "co:lon.d", "g colon\n");
    createTestFile(ctx, "plain.d", "g plain\n");
    ToolLimits tl;
    tl.filesystem.read = FilesystemLimits.CategoryFilter([], [
        "^\\./weird", "/co:lon\\.d$"
    ]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);

    const filtered = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "g"));
    assert(filtered.success, filtered.msg);
    assert(filtered.msg == "./plain.d:1:g plain\n./weird:name.d:1:key:value with g", filtered.msg);
}

@("native_grep public line semantics preserve complete physical line records")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_lines");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "cr.d", "needle\r");
    createTestFile(ctx, "lines.d", "needle\n  needle  \nneedle two needle\n");

    const r = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "needle"));
    assert(r.success, r.msg);
    assert(r.msg == "./cr.d:1:needle\r\n./lines.d:1:needle\n./lines.d:2:  needle  "
            ~ "\n./lines.d:3:needle two needle", r.msg);
}

@("native_grep public empty matching lines and final unterminated lines render exact records")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_empty_line");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "e.d", "\nneedle\n");
    createTestFile(ctx, "final.d", "filler\nneedle end");

    // An empty matching line renders an empty text field.
    const emptyLine = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "^$"));
    assert(emptyLine.success, emptyLine.msg);
    assert(emptyLine.msg == "./e.d:1:", emptyLine.msg);

    // A final unterminated line is still a searchable 1-based line.
    const finalLine = grepFiles(ctx, GrepFilesParams(path: "final.d", pattern: "needle"));
    assert(finalLine.success, finalLine.msg);
    assert(finalLine.msg == "final.d:2:needle end", finalLine.msg);
}

@("native_grep public cap keeps all records at the total and truncates below it")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_total_cap");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "c.d", "g one\ng two\ng three\n");

    const exact = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "g", maxResults: 3));
    assert(exact.success, exact.msg);
    assert(exact.msg == "./c.d:1:g one\n./c.d:2:g two\n./c.d:3:g three", exact.msg);

    const capped = grepFiles(ctx, GrepFilesParams(path: ".", pattern: "g", maxResults: 2));
    assert(capped.success, capped.msg);
    assert(capped.msg == "./c.d:1:g one\n./c.d:2:g two", capped.msg);
}

@("native_grep public adapter preserves root-filter denials verbatim")
unittest {
    import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

    auto ctx = makeTestContext("native_grep_public_root_filter");
    scope (exit)
        ctx.teardown;
    createTestFile(ctx, "secret/inside.d", "g\n");
    createTestFile(ctx, "locked.txt", "g\n");

    ToolLimits tl;
    tl.filesystem.read = FilesystemLimits.CategoryFilter([], [
        "/secret$", "/locked\\.txt$"
    ]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);

    const dirRoot = grepFiles(ctx, GrepFilesParams(path: "secret", pattern: "g"));
    assert(!dirRoot.success, dirRoot.msg);
    assert(dirRoot.msg == "error: path '" ~ (ctx.workArea ~ "secret")
            .AbsolutePath.toString ~ "' is rejected by the configured filesystem filter (read)",
            dirRoot.msg);

    const fileRoot = grepFiles(ctx, GrepFilesParams(path: "locked.txt", pattern: "g"));
    assert(!fileRoot.success, fileRoot.msg);
    assert(fileRoot.msg == "error: path '" ~ (ctx.workArea ~ "locked.txt")
            .AbsolutePath.toString ~ "' is rejected by the configured filesystem filter (read)",
            fileRoot.msg);
}

@("native_grep public adapter preserves root symlink and symlinked-parent errors verbatim")
unittest {
    version (Posix) {
        import std.file : symlink;

        import llm.tool_call.io.functions : GrepFilesParams, grepFiles;

        auto ctx = makeTestContext("native_grep_public_root_symlinks");
        scope (exit)
            ctx.teardown;
        createTestFile(ctx, "real-dir/inside.d", "g\n");
        createTestFile(ctx, "real.txt", "g\n");

        symlink("real.txt", (ctx.workArea ~ "file-link").AbsolutePath.toString);
        symlink("real-dir", (ctx.workArea ~ "link").AbsolutePath.toString);

        const rootLink = grepFiles(ctx, GrepFilesParams(path: "file-link", pattern: "g"));
        assert(!rootLink.success, rootLink.msg);
        assert(rootLink.msg == "error: path 'file-link' is a symlink. Symlinks are not allowed" ~ " to be read/write.",
                rootLink.msg);

        const parentLink = grepFiles(ctx, GrepFilesParams(path: "link/inside.d", pattern: "g"));
        assert(!parentLink.success, parentLink.msg);
        assert(parentLink.msg == "error: path '" ~ (ctx.workArea ~ "link")
                .AbsolutePath.toString ~ "' is a symlink. Read/write is not allowed from inside a symlink.",
                parentLink.msg);
    }
}

@("pathToWorkarea filter denial: valid=false, deniedByFilter=true, exact filter message")
unittest {
    import llm.tool_call.utility : pathToWorkarea;

    auto ctx = makeTestContext("pwa_filter_denial");
    scope (exit)
        ctx.teardown;

    ToolLimits tl;
    tl.filesystem.write = FilesystemLimits.CategoryFilter([], ["/\\.git/"]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);

    auto r = pathToWorkarea(ctx, ".git/config", PathCategory.write);
    assert(!r.valid, r.errorMsg);
    assert(r.deniedByFilter, r.errorMsg);
    const absTarget = (ctx.workArea ~ ".git/config").AbsolutePath.toString;
    assert(r.errorMsg == "error: path '" ~ absTarget
            ~ "' is rejected by the configured filesystem filter (write)", r.errorMsg);
}

@("pathToWorkarea containment failure with a filter configured leaves deniedByFilter=false")
unittest {
    import llm.tool_call.utility : pathToWorkarea;

    auto ctx = makeTestContext("pwa_filter_containment");
    scope (exit)
        ctx.teardown;

    ToolLimits tl;
    tl.filesystem.write = FilesystemLimits.CategoryFilter([], ["/\\.git/"]);
    tl.filesystemFilterRuntime = buildFilesystemFilterRuntime(tl);
    ctx.setFilesystemFilter(tl);

    auto r = pathToWorkarea(ctx, "../outside.txt", PathCategory.write);
    assert(!r.valid, r.errorMsg);
    assert(!r.deniedByFilter, r.errorMsg);
    assert(r.errorMsg == "error: path '../outside.txt' must be inside the allowed workarea",
            r.errorMsg);
}
