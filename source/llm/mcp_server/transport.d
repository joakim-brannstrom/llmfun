/// Stdio transport for MCP JSON-RPC over newline-delimited stdio.
/// Uses unbuffered POSIX reads from the fd to avoid the classic poll/FILE
/// buffering race: when the C FILE buffer eagerly reads multiple lines,
/// poll(2) sees an empty kernel buffer and returns 0, causing the actor
/// to stall on already-available data. Bypassing FILE fixes this and also
/// means readMessage() never blocks in the actor loop (the actor only
/// calls it after hasData() confirms a complete line is available).
module llm.mcp_server.transport;

import std.stdio : stdout;
import std.string : indexOf, stripRight;

import core.atomic : atomicExchange, atomicLoad, atomicStore;
import core.sys.posix.fcntl : F_GETFL, F_SETFL, O_NONBLOCK, fcntl;
import core.sys.posix.poll : POLLIN, POLLHUP, POLLERR, poll, pollfd;
import core.sys.posix.unistd : read, write;

interface Transport {
    /// Read the next JSON message string from the transport.
    /// Skips blank lines. Throws `EOFException` on end of stream.
    string readMessage();

    /// Write a JSON message string to the transport.
    /// A write error marks the transport closed (client fd path) or propagates
    /// to the caller (server stdout path).
    void writeMessage(string jsonMessage);

    /// Close the transport. Idempotent -- subsequent calls are no-ops.
    void close();

    /// Whether the transport has been closed.
    bool closed();

    /// Whether a message is immediately available to read without blocking.
    /// Used by the actor event loop to poll the transport for input while
    /// waiting for control messages.
    bool hasData();
}

/// Thrown when the transport reaches end of input stream.
class EOFException : Exception {
    this(string file = __FILE__, size_t line = __LINE__) pure @safe {
        super("End of input stream", file, line);
    }
}

/// Transport that reads JSON messages from an fd and writes to an fd.
/// Uses direct fd reads with a pending buffer so that poll-like
/// availability checks are always accurate -- no hidden FILE buffer.
///
/// The default fds 0/1 are the MCP-server path: writes go through stdout and
/// close() leaves the fds open. Any other fd pair is caller-owned: writes go
/// through write(2) on the write fd and close() closes both fds.
class StdioTransport : Transport {
private:
    // Cross-thread eof/shutdown flag (the one shared mutable field):
    // written by close() on the writer/server side and by _tryRead() on the
    // reader side (EOF or fd error), read by closed()/hasData()/readMessage()
    // on the reader side. Access only via atomicStore/atomicLoad.
    shared bool _closed = false;
    // Set once close() closed the caller-owned fds; a separate flag because
    // _closed is also set by EOF and write errors before close() runs.
    shared bool _fdsClosed = false;
    int _readFd;
    int _writeFd;
    size_t _maxLineBytes;
    bool _serverPath;
    char[] _buf; // accumulated raw bytes from the fd
    // Bytes in _buf after the last newline: the line being assembled. Kept
    // up to date per read chunk so the line cap and the complete-line check
    // never rescan the buffer (removing leading complete lines does not
    // change the trailing line).
    size_t _lineLen;

    enum Kibi = 1024;
    enum ReadChunkSize = 4 * Kibi; // 4096; typical MCP message fits in one chunk

    /// An inbound line above the cap is a connection failure: warn once, mark
    /// the transport closed and drop the buffered data.
    void _failLineCap() @system {
        if (!atomicExchange(&_closed, true)) {
            import logger = std.logger;

            logger.warningf("MCP inbound line exceeds %s bytes; closing transport", _maxLineBytes);
        }
        _buf = null;
        _lineLen = 0;
    }

    /// Whether _buf contains a complete line (terminated by \n).
    bool _hasCompleteLine() @safe {
        return _lineLen < _buf.length;
    }

    /// Non-blocking read from _readFd into _buf. Returns true if new data
    /// was appended, false on EOF, EAGAIN, or error.
    /// Logs unexpected errors and marks the transport closed so the
    /// caller does not spin on a broken fd. A line above _maxLineBytes is a
    /// connection failure, whether it is still unterminated or its newline
    /// arrives in the same chunk that crosses the cap.
    bool _tryRead() @system {
        char[ReadChunkSize] tmp;
        auto n = read(_readFd, tmp.ptr, tmp.length);
        if (n > 0) {
            auto chunk = tmp[0 .. n];
            // Walk the chunk once: every newline completes a line (checked
            // against the cap), the bytes after the last one join the line
            // still being assembled.
            size_t start;
            foreach (i, c; chunk) {
                if (c != '\n')
                    continue;
                if (_maxLineBytes > 0 && _lineLen + (i - start) > _maxLineBytes) {
                    _failLineCap();
                    return false;
                }
                _lineLen = 0;
                start = i + 1;
            }
            _lineLen += chunk.length - start;
            if (_maxLineBytes > 0 && _lineLen > _maxLineBytes) {
                _failLineCap();
                return false;
            }
            _buf ~= chunk;
            return true;
        } else if (n == 0) {
            atomicStore(_closed, true);
        } else {
            // n < 0: EAGAIN / EWOULDBLOCK and EINTR are normal for a
            // non-blocking fd. Anything else is a real error.
            import core.stdc.errno : EAGAIN, EINTR, errno;

            if (errno != EAGAIN && errno != EINTR) {
                import logger = std.logger;

                logger.warning("Unexpected read error on stdin fd: errno=", errno);
                atomicStore(_closed, true);
            }
        }
        return false;
    }

    /// Extract the next complete line from _buf, stripping the trailing
    /// newline and an optional carriage return. The caller guarantees
    /// _hasCompleteLine() is true.
    string _extractLine() {
        auto nl = indexOf(_buf, '\n');
        auto raw = _buf[0 .. nl];
        if (raw.length > 0 && raw[$ - 1] == '\r')
            raw = raw[0 .. $ - 1];
        _buf = _buf[nl + 1 .. $];
        return raw.idup;
    }

public:
    /// readFd/writeFd: 0/1 is the MCP-server path (writes go through stdout,
    /// close() leaves the fds open). Any other pair is caller-owned: close()
    /// closes both fds. maxLineBytes == 0: no cap; > 0: a line over the cap
    /// fails the connection.
    this(int readFd = 0, int writeFd = 1, size_t maxLineBytes = 0) @system {
        _readFd = readFd;
        _writeFd = writeFd;
        _maxLineBytes = maxLineBytes;
        _serverPath = readFd == 0 && writeFd == 1;
        // Make the fd non-blocking so _tryRead() never stalls the actor.
        auto flags = fcntl(_readFd, F_GETFL);
        fcntl(_readFd, F_SETFL, flags | O_NONBLOCK);
    }

    bool closed() @safe {
        return atomicLoad(_closed);
    }

    /// Fast, non-blocking check: returns true when a complete line is
    /// buffered or can be read from the fd without blocking. Loops
    /// _tryRead() until EAGAIN so that large messages (> ReadChunkSize)
    /// are fully drained in one pass instead of incurring a 10 ms
    /// receiveTimeout cycle between chunks.

    bool hasData() @system {
        // After draining, _tryRead may have set _closed on error; partial data
        // (no \n) is discarded — MCP messages are always newline-terminated.
        if (_hasCompleteLine())
            return true;
        if (atomicLoad(_closed))
            return false;
        // Drain all available kernel data without blocking.
        while (_tryRead()) {
            if (_hasCompleteLine())
                return true;
        }
        return _hasCompleteLine();
    }

    /// Read the next non-blank JSON line. In the actor loop this is only
    /// called after hasData() confirms availability, so it extracts
    /// immediately. When called standalone (e.g. tests) it does a
    /// short poll-and-read until a line arrives or EOF occurs.
    string readMessage() @system {
        for (;;) {
            if (_hasCompleteLine()) {
                auto msg = _extractLine();
                auto trimmed = msg.stripRight();
                if (trimmed.length > 0)
                    return trimmed;
                // Blank line -- drain any further kernel data before
                // looping so we don't fall into the poll wait below.
                while (_tryRead()) {
                }
                continue;
            }
            if (atomicLoad(_closed))
                throw new EOFException();

            // No complete line yet. In the actor loop this path is never
            // reached (hasData() is called first). For standalone callers
            // we wait briefly and retry so we don't busy-spin.
            pollfd[1] fds;
            fds[0].fd = _readFd;
            fds[0].events = POLLIN;
            fds[0].revents = 0;
            poll(fds.ptr, 1, 100); // 100 ms timeout
            _tryRead();
        }
    }

    void writeMessage(string jsonMessage) @system {
        if (_serverPath) {
            stdout.writeln(jsonMessage);
            stdout.flush();
            return;
        }
        if (atomicLoad(_closed))
            return;
        // write(2) loop on the caller-owned fd: partial writes and EINTR are
        // retried; any other failure (EPIPE included) closes the transport.
        auto line = jsonMessage ~ "\n";
        size_t offset;
        while (offset < line.length) {
            auto n = write(_writeFd, line.ptr + offset, line.length - offset);
            if (n > 0) {
                offset += cast(size_t) n;
                continue;
            }
            import core.stdc.errno : EINTR, errno;
            import logger = std.logger;

            if (n < 0 && errno == EINTR)
                continue;
            logger.warning("MCP transport write failed: errno=", n < 0 ? errno : 0);
            atomicStore(_closed, true);
            return;
        }
    }

    void close() @system {
        if (_serverPath) {
            atomicStore(_closed, true);
            stdout.flush();
            // No fd close -- the process owns stdin. Setting _closed is
            // enough: hasData() returns false, and readMessage() throws
            // EOFException on next call if the buffer is drained.
            return;
        }
        if (atomicExchange(&_fdsClosed, true))
            return; // already closed: never close the same fds twice
        atomicStore(_closed, true);
        import core.sys.posix.unistd : posixClose = close;

        auto writeFd = _writeFd;
        auto readFd = _readFd;
        _writeFd = -1;
        _readFd = -1;
        if (writeFd >= 0)
            posixClose(writeFd);
        if (readFd >= 0 && readFd != writeFd)
            posixClose(readFd);
    }
}

/// Cross-thread visibility of the close flag (the one documented thread-using
/// unittest exception to the no-thread test convention): a close() performed
/// on a writer thread must be observed by the reader side (closed()/hasData())
/// as eof-equivalent -- no data, so the reader actor treats it as end of
/// stream. Needs no fd I/O: the ctor only pins _readFd = 0, and hasData() checks
/// _closed before touching the fd.
@("StdioTransport: writer-thread close() is observed by the reader side as eof-equivalent")
unittest {
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;

    auto t = new StdioTransport();
    auto writer = new Thread({ t.close(); });
    writer.start();
    auto deadline = MonoTime.currTime() + 5.seconds;
    while (!t.closed() && MonoTime.currTime() < deadline)
        Thread.sleep(1.msecs);
    assert(t.closed()); // reader side observes the writer-side close
    assert(!t.hasData()); // and treats it as eof-equivalent (no data)
}

@(
        "default StdioTransport construction keeps the server path: no line cap, close() leaves fds 0/1 open")
unittest {
    import core.sys.posix.fcntl : F_GETFD, fcntl;

    auto t = new StdioTransport();
    assert(t._readFd == 0 && t._writeFd == 1, "defaults must keep the stdin/stdout server path");
    assert(t._maxLineBytes == 0, "the server path has no inbound line cap");
    auto stdinFlags = fcntl(0, F_GETFD);
    auto stdoutFlags = fcntl(1, F_GETFD);
    t.close();
    assert(t.closed());
    assert(fcntl(0, F_GETFD) == stdinFlags,
            "close() must leave stdin as it found it on the server path");
    assert(fcntl(1, F_GETFD) == stdoutFlags,
            "close() must leave stdout as it found it on the server path");
}
