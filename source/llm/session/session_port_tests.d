/// Active-session port adapter tests using real temporary session files.
module llm.session.session_port_tests;

version (unittest) {
    import std.digest : toHexString;
    import std.digest.sha : sha256Of;
    import std.file : exists, mkdir, readText, rmdir, write;
    import std.json : JSONType, JSONValue, parseJSON;
    import std.string : representation;
    import std.path : baseName;

    import my.optional : hasValue, orElse;
    import my.path : Path;

    import llm.app_agent.session_port_adapter : SessionPortAdapter;
    import llm.session.store : SessionStore;
    import llm.session.types : Sha256, SessionId, SessionMeta, isValidId;
    import llm.test_util : testArea;

    JSONValue sessionMessage(string role, string content, bool userQuery = false) {
        JSONValue message;
        message["role"] = role;
        message["content"] = content;
        if (userQuery) {
            message["save_data"] = JSONValue(["user": JSONValue(true)]);
        }
        return message;
    }
}

@("active saves strip system entries without mutating input and preserve canonical headers")
unittest {
    auto tmpDir = testArea("session_port_roundtrip");
    scope (exit)
        tmpDir.cleanup();

    auto port = new SessionPortAdapter(tmpDir.Path);
    auto fresh = port.createFresh();
    assert(fresh.ok, fresh.error);
    assert(fresh.meta.messageCount == 0);
    assert(fresh.requested.absolutePath == fresh.meta.descriptor.absolutePath);
    assert(isValidId(SessionId(fresh.requested.sessionId)));
    assert(exists(fresh.requested.absolutePath));

    auto document = fresh.document;
    document["messages"].array ~= sessionMessage("system", "do not persist");
    document["messages"].array ~= sessionMessage("user", "real query", true);
    document["messages"].array ~= sessionMessage("assistant", "answer");
    document["messages"].array ~= sessionMessage("user", "harness nudge");

    auto current = fresh.meta;
    current.extra = JSONValue([
        "next_turn_id": JSONValue(9),
        "vendor_header": JSONValue(["nested": JSONValue("keep")])
    ]);

    auto callerDocument = document.toString();
    auto saved = port.save(fresh.requested, current, document);
    assert(saved.ok, saved.error);
    assert(saved.changed);
    assert(saved.meta.messageCount == 3);
    assert(saved.meta.userMessageCount == 2);
    assert(saved.meta.preview == "real query");
    assert(saved.meta.extra["next_turn_id"].integer == 9);
    assert(document.toString() == callerDocument,
            "the adapter must not strip the caller's document in place");
    assert(document["messages"].array.length == 4);

    auto loaded = port.load(fresh.requested);
    assert(loaded.ok, loaded.error);
    assert(loaded.requested.sessionId == fresh.requested.sessionId);
    assert(loaded.requested.absolutePath == fresh.requested.absolutePath);
    assert(loaded.document.type == JSONType.object);
    assert(loaded.document["messages"].array.length == 3);
    foreach (message; loaded.document["messages"].array) {
        assert(message["role"].str != "system");
    }
    assert(loaded.document["next_turn_id"].integer == 9);
    assert(loaded.document["vendor_header"]["nested"].str == "keep");
    assert(loaded.meta.messageCount == saved.meta.messageCount);
    assert(loaded.meta.userMessageCount == saved.meta.userMessageCount);
    assert(loaded.meta.preview == saved.meta.preview);
    assert(loaded.meta.updatedAt == saved.meta.updatedAt);
    assert(!exists(fresh.requested.absolutePath ~ ".tmp"));

    auto canonical = parseJSON(readText(fresh.requested.absolutePath));
    assert(canonical["next_turn_id"].integer == 9);
    assert(canonical["vendor_header"]["nested"].str == "keep");
    assert(canonical["messages"].array.length == 3);

    auto renamed = port.renameActive(fresh.requested, "  Renamed session  ");
    assert(renamed.ok, renamed.error);
    assert(renamed.changed);
    assert(renamed.meta.title == "Renamed session");
    assert(renamed.meta.updatedAt == saved.meta.updatedAt);

    auto renamedLoad = port.load(fresh.requested);
    assert(renamedLoad.ok, renamedLoad.error);
    assert(renamedLoad.meta.title == "Renamed session");
    assert(renamedLoad.document["next_turn_id"].integer == 9);
    assert(renamedLoad.document["vendor_header"]["nested"].str == "keep");
    assert(renamedLoad.document["messages"].array.length == 3);
}

@("document revisions match persisted bytes across writes and clones without entering headers")
unittest {
    Sha256 digest(string bytes) {
        return Sha256(bytes.representation.sha256Of.toHexString.idup);
    }

    auto tmpDir = testArea("session_document_revisions");
    scope (exit)
        tmpDir.cleanup();

    auto port = new SessionPortAdapter(tmpDir.Path);
    auto fresh = port.createFresh();
    assert(fresh.ok, fresh.error);
    auto originalBytes = readText(fresh.requested.absolutePath);
    assert(fresh.meta.documentRevision.length == 64);
    assert(fresh.meta.documentRevision == digest(originalBytes));
    assert("documentRevision" !in parseJSON(originalBytes).object);

    auto document = fresh.document;
    document["messages"].array ~= sessionMessage("user", "persisted query", true);
    auto saved = port.save(fresh.requested, fresh.meta, document);
    assert(saved.ok, saved.error);
    auto messageBytes = readText(fresh.requested.absolutePath);
    assert(saved.meta.documentRevision == digest(messageBytes));
    assert(saved.meta.documentRevision != fresh.meta.documentRevision);

    auto headerMeta = saved.meta;
    headerMeta.extra = JSONValue([
        "vendor_header": JSONValue("header only edit")
    ]);
    auto headerSaved = port.save(fresh.requested, headerMeta, document);
    assert(headerSaved.ok, headerSaved.error);
    auto headerBytes = readText(fresh.requested.absolutePath);
    assert(headerSaved.meta.documentRevision == digest(headerBytes));
    assert(headerSaved.meta.documentRevision != saved.meta.documentRevision);

    auto renamed = port.renameActive(fresh.requested, "Revision rename");
    assert(renamed.ok, renamed.error);
    auto renamedBytes = readText(fresh.requested.absolutePath);
    assert(renamed.meta.documentRevision == digest(renamedBytes));
    assert(renamed.meta.documentRevision != headerSaved.meta.documentRevision);
    auto loaded = port.load(fresh.requested);
    assert(loaded.ok && loaded.meta.documentRevision == renamed.meta.documentRevision);

    auto store = new SessionStore(tmpDir.Path);
    auto listed = store.list();
    bool listedRevision;
    foreach (meta; listed) {
        if (meta.id.get == fresh.requested.sessionId) {
            listedRevision = meta.documentRevision == renamed.meta.documentRevision;
        }
    }
    assert(listedRevision);

    auto cloned = store.clone(SessionId(fresh.requested.sessionId));
    assert(hasValue(cloned));
    auto cloneMeta = orElse(cloned, SessionMeta.init);
    auto clonePath = store.filePathFor(cloneMeta.id).toString;
    assert(cloneMeta.documentRevision == digest(readText(clonePath)));
    assert(cloneMeta.id.get != fresh.requested.sessionId);
    assert(readText(fresh.requested.absolutePath) == renamedBytes);
}

@("a document revision is distinct from a string and does not convert implicitly")
unittest {
    static assert(!is(Sha256 == string));
    static assert(!is(Sha256 : string));
    assert(Sha256.init.length == 0);
}

@("a failed active save preserves the file, old metadata, and the caller dirty state")
unittest {
    auto tmpDir = testArea("session_port_save_failure");
    scope (exit)
        tmpDir.cleanup();

    auto port = new SessionPortAdapter(tmpDir.Path);
    auto fresh = port.createFresh();
    assert(fresh.ok, fresh.error);

    auto current = fresh.meta;
    current.extra = JSONValue([
        "next_turn_id": JSONValue(4),
        "nested": JSONValue(["value": JSONValue(4)])
    ]);
    auto document = fresh.document;
    document["messages"].array ~= sessionMessage("user", "unsaved query", true);

    auto originalBytes = readText(fresh.requested.absolutePath);
    mkdir(fresh.requested.absolutePath ~ ".tmp");

    bool dirty = true;
    auto saved = port.save(fresh.requested, current, document);
    if (saved.ok && saved.changed) {
        current = saved.meta;
        dirty = false;
    }

    assert(!saved.ok);
    assert(!saved.changed);
    assert(saved.error.length > 0);
    assert(dirty, "a failed save must remain retryable by the caller");
    assert(current.messageCount == 0);
    assert(current.updatedAt == fresh.meta.updatedAt);
    assert(saved.meta.messageCount == current.messageCount);
    assert(saved.meta.updatedAt == current.updatedAt);
    assert(saved.meta.documentRevision == current.documentRevision);
    assert(current.documentRevision == fresh.meta.documentRevision);
    assert(saved.meta.extra.toString() == current.extra.toString());
    assert(readText(fresh.requested.absolutePath) == originalBytes);

    auto returnedExtra = saved.meta.extra.toString();
    current.extra["nested"]["value"] = JSONValue(7);
    assert(saved.meta.extra.toString() == returnedExtra,
            "caller metadata changes must not alter the failed-save result");
    saved.meta.extra["nested"]["value"] = JSONValue(9);
    assert(current.extra["nested"]["value"].integer == 7,
            "result metadata changes must not alter caller metadata");
}

@("corrupt loads leave their path untouched and recovery creates a distinct clean session")
unittest {
    auto tmpDir = testArea("session_port_corrupt_recovery");
    scope (exit)
        tmpDir.cleanup();

    auto port = new SessionPortAdapter(tmpDir.Path);
    auto original = port.createFresh();
    assert(original.ok, original.error);
    auto corruptDescriptor = original.requested;
    tmpDir.createFile(baseName(corruptDescriptor.absolutePath), "not valid json");
    auto corruptBytes = readText(corruptDescriptor.absolutePath);

    auto failed = port.load(corruptDescriptor);
    assert(!failed.ok);
    assert(failed.error.length > 0);
    assert(failed.requested.sessionId == corruptDescriptor.sessionId);
    assert(failed.requested.absolutePath == corruptDescriptor.absolutePath);
    assert(readText(corruptDescriptor.absolutePath) == corruptBytes);

    corruptDescriptor.writeBlocked = true;
    auto blockedMeta = original.meta;
    blockedMeta.extra = JSONValue([
        "next_turn_id": JSONValue(4),
        "nested": JSONValue(["value": JSONValue(4)])
    ]);
    auto rejected = port.save(corruptDescriptor, blockedMeta, original.document);
    assert(!rejected.ok);
    assert(!rejected.changed);
    assert(rejected.meta.extra.toString() == blockedMeta.extra.toString());
    assert(readText(corruptDescriptor.absolutePath) == corruptBytes);

    auto rejectedExtra = rejected.meta.extra.toString();
    blockedMeta.extra["nested"]["value"] = JSONValue(7);
    assert(rejected.meta.extra.toString() == rejectedExtra,
            "caller metadata changes must not alter a pre-write rejection");
    rejected.meta.extra["nested"]["value"] = JSONValue(9);
    assert(blockedMeta.extra["nested"]["value"].integer == 7,
            "pre-write rejection changes must not alter caller metadata");

    auto rejectedRename = port.renameActive(corruptDescriptor, "must not persist");
    assert(!rejectedRename.ok);
    assert(!rejectedRename.changed);
    assert(readText(corruptDescriptor.absolutePath) == corruptBytes);

    auto recovery = port.createFresh();
    assert(recovery.ok, recovery.error);
    assert(!recovery.requested.writeBlocked);
    assert(recovery.requested.sessionId != corruptDescriptor.sessionId);
    assert(recovery.requested.absolutePath != corruptDescriptor.absolutePath);
    assert(isValidId(SessionId(recovery.requested.sessionId)));
    assert(recovery.meta.messageCount == 0);
    assert(recovery.document["messages"].array.length == 0);
    assert(exists(recovery.requested.absolutePath));
    assert(readText(corruptDescriptor.absolutePath) == corruptBytes);

    auto recoveredLoad = port.load(recovery.requested);
    assert(recoveredLoad.ok, recoveredLoad.error);
    assert(recoveredLoad.meta.messageCount == 0);
}

@("fresh creation reports an I/O failure instead of returning a usable assignment")
unittest {
    auto tmpDir = testArea("session_port_create_failure");
    scope (exit)
        tmpDir.cleanup();

    import std.path : buildPath;

    auto chatDir = buildPath(tmpDir, "store");
    auto port = new SessionPortAdapter(Path(chatDir));
    rmdir(chatDir);
    write(chatDir, "a regular file blocks the session directory");

    auto created = port.createFresh();
    assert(!created.ok);
    assert(created.error.length > 0);
    assert(created.requested.sessionId.length == 0);
}
