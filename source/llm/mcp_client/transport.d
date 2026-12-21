/// Client-side stdio transport construction over a child's fds (with the
/// inbound line cap) and the in-process test transport.
module llm.mcp_client.transport;

import llm.mcp_server.transport : EOFException, StdioTransport, Transport;

/// Cap on one inbound JSON-RPC line (4 MiB): a longer line fails the client
/// connection instead of growing the buffer without bound.
enum size_t maxInboundLineBytes = 4 * 1024 * 1024;

/// Client-owned stdio transport over the child's fds, with the line cap.
StdioTransport makeClientTransport(int readFd, int writeFd) @system {
    return new StdioTransport(readFd, writeFd, maxInboundLineBytes);
}

version (unittest) {
    /// In-process transport: writeMessage feeds the delegate (e.g.
    /// MCPServer.handleMessage); a non-null reply is queued for
    /// hasData()/readMessage(). With no reply queued (or after close())
    /// readMessage throws EOFException.
    class InProcessTransport : Transport {
    private:
        string delegate(string) handler_;
        string[] queue_;
        bool closed_;

    public:
        this(string delegate(string) handler) {
            handler_ = handler;
        }

        string readMessage() {
            if (closed_ || queue_.length == 0)
                throw new EOFException();
            auto message = queue_[0];
            queue_ = queue_[1 .. $];
            return message;
        }

        void writeMessage(string jsonMessage) {
            if (closed_ || handler_ is null)
                return;
            auto reply = handler_(jsonMessage);
            if (reply !is null)
                queue_ ~= reply;
        }

        void close() {
            closed_ = true;
            queue_ = null;
        }

        bool closed() @safe {
            return closed_;
        }

        bool hasData() @safe {
            return !closed_ && queue_.length > 0;
        }
    }
}

@("makeClientTransport builds a client-owned transport that closes both fds")
unittest {
    import core.sys.posix.fcntl : F_GETFD, fcntl;
    import core.sys.posix.unistd : pipe, posixClose = close;

    assert(maxInboundLineBytes == 4 * 1024 * 1024);
    int[2] inPipe;
    int[2] outPipe;
    assert(pipe(inPipe) == 0, "pipe failed");
    assert(pipe(outPipe) == 0, "pipe failed");
    scope (exit) {
        posixClose(inPipe[1]);
        posixClose(outPipe[0]);
    }

    auto transport = makeClientTransport(inPipe[0], outPipe[1]);
    assert(!transport.closed());
    transport.close();
    assert(transport.closed());
    assert(fcntl(inPipe[0], F_GETFD) == -1, "the client transport closes the read fd");
    assert(fcntl(outPipe[1], F_GETFD) == -1, "the client transport closes the write fd");
    transport.close(); // idempotent: the fds are not closed twice
}

@("over caller-owned fds a line above maxInboundLineBytes arrives whole (maxLineBytes 0 = no cap)")
unittest {
    import core.sys.posix.unistd : pipe, posixClose = close, write;
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;

    int[2] inPipe;
    int[2] outPipe;
    assert(pipe(inPipe) == 0, "pipe failed");
    assert(pipe(outPipe) == 0, "pipe failed");
    scope (exit) {
        posixClose(inPipe[1]);
        posixClose(outPipe[0]);
    }

    auto payload = new char[maxInboundLineBytes + 4096];
    payload[] = 'a';
    payload[0 .. 5] = "BEGIN";
    payload[$ - 3 .. $] = "END";
    auto message = payload.idup;

    auto writer = new Thread({
        size_t offset;
        while (offset < message.length) {
            auto n = write(inPipe[1], message.ptr + offset, message.length - offset);
            if (n <= 0)
                break;
            offset += cast(size_t) n;
        }
        auto newline = '\n';
        write(inPipe[1], &newline, 1);
    });
    writer.start();
    scope (exit)
        writer.join();

    // No maxLineBytes argument: the same cap-free default the server path uses.
    auto transport = new StdioTransport(inPipe[0], outPipe[1]);
    auto deadline = MonoTime.currTime() + 10.seconds;
    while (!transport.hasData() && MonoTime.currTime() < deadline)
        Thread.sleep(1.msecs);
    assert(transport.hasData(), "the large line did not arrive within the deadline");
    auto got = transport.readMessage();
    assert(got.length == message.length, "the line must arrive whole");
    assert(got == message, "the line content must be intact");
    transport.close();
}

@("a client line above maxLineBytes turns the transport closed and unreadable")
unittest {
    import core.sys.posix.unistd : pipe, posixClose = close, write;

    int[2] inPipe;
    int[2] outPipe;
    assert(pipe(inPipe) == 0 && pipe(outPipe) == 0, "pipe failed");
    scope (exit) {
        posixClose(inPipe[1]);
        posixClose(outPipe[0]);
    }
    auto transport = new StdioTransport(inPipe[0], outPipe[1], 16);
    scope (exit)
        transport.close();

    auto exact = "0123456789abcdef"; // 16 bytes: at the cap, accepted
    assert(write(inPipe[1], exact.ptr, exact.length) == cast(ptrdiff_t) exact.length);
    assert(write(inPipe[1], "\n".ptr, 1) == 1);
    assert(transport.hasData());
    assert(transport.readMessage() == exact);

    auto over = "0123456789abcdefX"; // 17 bytes without a newline
    assert(write(inPipe[1], over.ptr, over.length) == cast(ptrdiff_t) over.length);
    assert(!transport.hasData(), "a line above the cap must not report data");
    assert(transport.closed(), "a line above the cap must close the transport");
    bool threw;
    try {
        transport.readMessage();
    } catch (EOFException e) {
        threw = true;
    }
    assert(threw, "reading a capped transport must throw EOFException");
}

@(
        "a completed line above maxLineBytes closes the transport even when its newline arrives in the crossing chunk")
unittest {
    import core.sys.posix.unistd : pipe, posixClose = close, write;

    // Same chunk: 17 content bytes plus the newline in one write.
    int[2] inPipe;
    int[2] outPipe;
    assert(pipe(inPipe) == 0 && pipe(outPipe) == 0, "pipe failed");
    scope (exit) {
        posixClose(inPipe[1]);
        posixClose(outPipe[0]);
    }
    auto transport = new StdioTransport(inPipe[0], outPipe[1], 16);
    scope (exit)
        transport.close();

    auto over = "0123456789abcdefX\n";
    assert(write(inPipe[1], over.ptr, over.length) == cast(ptrdiff_t) over.length);
    assert(!transport.hasData(), "a completed over-cap line must not report data");
    assert(transport.closed(), "a completed over-cap line must close the transport");
    bool threw;
    try {
        transport.readMessage();
    } catch (EOFException e) {
        threw = true;
    }
    assert(threw, "reading a capped transport must throw EOFException");

    // Split across two chunks: the newline arrives with the byte that pushes
    // the line over the cap.
    int[2] inPipe2;
    int[2] outPipe2;
    assert(pipe(inPipe2) == 0 && pipe(outPipe2) == 0, "pipe failed");
    scope (exit) {
        posixClose(inPipe2[1]);
        posixClose(outPipe2[0]);
    }
    auto split = new StdioTransport(inPipe2[0], outPipe2[1], 16);
    scope (exit)
        split.close();

    auto head = "0123456789"; // 10 bytes, under the cap
    assert(write(inPipe2[1], head.ptr, head.length) == cast(ptrdiff_t) head.length);
    assert(!split.hasData());
    auto tail = "abcdefX\n"; // 7 more bytes + newline: 17 bytes total
    assert(write(inPipe2[1], tail.ptr, tail.length) == cast(ptrdiff_t) tail.length);
    assert(!split.hasData(), "an over-cap line completed by the next chunk must not report data");
    assert(split.closed(), "an over-cap line completed by the next chunk must close the transport");
}

@("client writeMessage writes the message and exactly one newline")
unittest {
    import core.sys.posix.unistd : pipe, posixClose = close, read;

    int[2] inPipe;
    int[2] outPipe;
    assert(pipe(inPipe) == 0 && pipe(outPipe) == 0, "pipe failed");
    scope (exit) {
        posixClose(inPipe[1]);
        posixClose(outPipe[0]);
    }

    auto transport = new StdioTransport(inPipe[0], outPipe[1]);
    transport.writeMessage(`{"ok":1}`);
    transport.close();

    char[16] buf;
    auto n = read(outPipe[0], buf.ptr, buf.length);
    assert(n == 9, "writeMessage must append exactly one newline");
    assert(buf[0 .. 9] == `{"ok":1}` ~ "\n");
}

@("a write error on the client transport marks it closed and close() still releases the fds")
unittest {
    import core.sys.posix.unistd : pipe;

    int[2] badPipe;
    assert(pipe(badPipe) == 0, "pipe failed");
    // Writing to the read end of a pipe fails with EBADF (no SIGPIPE involved).
    auto transport = new StdioTransport(badPipe[1], badPipe[0]);
    assert(!transport.closed());
    transport.writeMessage("hello");
    assert(transport.closed(), "a write error must mark the transport closed");
    transport.close(); // closes both fds even though _closed was already set
}

@("InProcessTransport drives MCPServer.handleMessage through initialize and tools/list")
unittest {
    import std.json : parseJSON;

    import llm.mcp_server : MCPServer;
    import my.filter : ReFilter;

    auto server = new MCPServer(ReFilter.init);
    auto transport = new InProcessTransport((string message) => server.handleMessage(message));
    assert(!transport.hasData());

    transport.writeMessage(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`);
    assert(transport.hasData());
    auto initReply = parseJSON(transport.readMessage());
    assert(initReply["id"].integer == 1);
    assert(initReply["result"]["protocolVersion"].str == "2024-11-05");
    assert(!transport.hasData());

    // A notification has no reply, so nothing is queued.
    transport.writeMessage(`{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}`);
    assert(!transport.hasData());

    transport.writeMessage(`{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}`);
    assert(transport.hasData());
    auto listReply = parseJSON(transport.readMessage());
    assert(listReply["id"].integer == 2);
    assert(listReply["result"]["tools"].array.length > 0);

    transport.close();
    assert(transport.closed());
    assert(!transport.hasData(), "a closed in-process transport has no data");
    bool threw;
    try {
        transport.readMessage();
    } catch (EOFException e) {
        threw = true;
    }
    assert(threw, "a closed in-process transport throws EOFException");
}
