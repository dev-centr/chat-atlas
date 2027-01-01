/// Named Pipe (`\\.\pipe\devcentr-chat-atlas-v1`) on Windows and Unix domain socket on POSIX
/// for local & cross-app NDJSON IPC (`ping`, `status`, `search`, `reindex`, `get_session`, `list_connectors`, `shutdown`).
module chat_atlas.ipc;

import core.thread : Thread;
import std.algorithm : min;
import std.conv : to;
import std.file : exists, mkdirRecurse, remove;
import std.json;
import std.path : buildPath, dirName;
import std.string : splitLines, strip;

import chat_atlas.connectors;
import chat_atlas.indexer;
import chat_atlas.model;
import chat_atlas.search;

enum string pipeName = `\\.\pipe\devcentr-chat-atlas-v1`;

string unixSocketPath() @trusted
{
    return buildPath(chatAtlasDataDir(), "chat-atlas.sock");
}

/// True when a live `chat-atlas serve` already answers ping on the IPC endpoint.
bool serveAlreadyRunning() @trusted
{
    JSONValue req;
    req["method"] = "ping";
    return sendIpcRequest(req, 400).length > 0;
}

version (Windows)
{
    import core.sys.windows.windows;

    private enum DWORD ERROR_ALREADY_EXISTS_ = 183;
    private __gshared HANDLE serveMutex = null;

    extern (Windows) nothrow
    {
        HANDLE CreateMutexW(LPSECURITY_ATTRIBUTES, BOOL, LPCWSTR);
    }

    /// Claim the per-user serve mutex. False means another daemon already owns it.
    bool claimServeSingleton() @trusted
    {
        import std.utf : toUTF16z;

        if (serveAlreadyRunning())
            return false;
        auto name = "Local\\DevCentr.ChatAtlas.Serve".toUTF16z;
        serveMutex = CreateMutexW(null, TRUE, name);
        if (serveMutex is null || serveMutex == INVALID_HANDLE_VALUE)
            return false;
        if (GetLastError() == ERROR_ALREADY_EXISTS_)
        {
            CloseHandle(serveMutex);
            serveMutex = null;
            return false;
        }
        return true;
    }
}
else
{
    private __gshared int serveLockFd = -1;

    bool claimServeSingleton() @trusted
    {
        import core.sys.posix.fcntl : open, O_CREAT, O_RDWR;
        import core.sys.posix.unistd : close;
        import std.conv : octal;
        import std.string : toStringz;

        auto dir = chatAtlasDataDir();
        if (!exists(dir))
            mkdirRecurse(dir);
        if (serveAlreadyRunning())
            return false;

        auto lockPath = buildPath(dir, "chat-atlas-serve.lock");
        serveLockFd = open(lockPath.toStringz, O_CREAT | O_RDWR, octal!644);
        if (serveLockFd < 0)
            return false;
        if (flock(serveLockFd, LOCK_EX | LOCK_NB) != 0)
        {
            close(serveLockFd);
            serveLockFd = -1;
            return false;
        }
        return true;
    }

    private enum LOCK_EX = 2;
    private enum LOCK_NB = 4;
    extern (C) int flock(int, int) nothrow @nogc;
}

private int serveAlreadyRunningExit() @trusted
{
    import std.stdio : writeln;
    writeln("chat-atlas serve is already running");
    return 0;
}

private JSONValue handleRequestJson(const(char)[] rawLine, out bool shouldStop) @trusted
{
    shouldStop = false;
    JSONValue resp;
    resp["ok"] = false;
    try
    {
        auto req = parseJSON(rawLine);
        auto method = ("method" in req) ? req["method"].str : "ping";

        if (method == "ping")
        {
            resp["ok"] = true;
            resp["pong"] = true;
            resp["pipe"] = pipeName;
        }
        else if (method == "status")
        {
            resp["ok"] = true;
            resp["stats"] = statsToJson(readStats());
        }
        else if (method == "search")
        {
            SearchQuery sq;
            if ("query" in req) sq.query = req["query"].str;
            if ("harness" in req) sq.harness = req["harness"].str;
            if ("since_days" in req) sq.sinceDays = cast(int) req["since_days"].integer;
            if ("limit" in req) sq.limit = cast(size_t) req["limit"].integer;
            if ("mode" in req)
            {
                auto m = req["mode"].str;
                if (m == "keyword") sq.mode = SearchMode.keyword;
                else if (m == "semantic") sq.mode = SearchMode.semantic;
                else sq.mode = SearchMode.hybrid;
            }
            auto hits = executeSearch(sq);
            JSONValue arr = JSONValue.emptyArray;
            foreach (ref h; hits)
                arr.array ~= hitToJson(h);
            resp["ok"] = true;
            resp["hits"] = arr;
        }
        else if (method == "reindex")
        {
            IndexOptions opts;
            if ("full" in req) opts.full = req["full"].boolean;
            if ("harness" in req) opts.onlyHarness = req["harness"].str;
            auto st = rebuildIndex(opts);
            resp["ok"] = true;
            resp["stats"] = statsToJson(st);
        }
        else if (method == "get_session")
        {
            auto sid = ("session_id" in req) ? req["session_id"].str : "";
            auto sess = loadSession(sid);
            JSONValue js;
            js["session_id"] = sess.sessionId;
            js["harness"] = sess.harness;
            js["harness_label"] = sess.harnessLabel;
            js["workspace"] = sess.workspace;
            js["title"] = sess.title;
            js["updated_at"] = sess.updatedAt;
            js["source_path"] = sess.sourcePath;
            JSONValue msgs = JSONValue.emptyArray;
            foreach (ref m; sess.messages)
            {
                JSONValue jm;
                jm["id"] = m.id;
                jm["role"] = m.role;
                jm["text"] = m.text;
                jm["timestamp"] = m.timestamp;
                msgs.array ~= jm;
            }
            js["messages"] = msgs;
            resp["ok"] = true;
            resp["session"] = js;
        }
        else if (method == "list_connectors")
        {
            auto conns = loadConnectorsSnapshot(true);
            JSONValue arr = JSONValue.emptyArray;
            foreach (ref c; conns)
                arr.array ~= connectorToJson(c);
            resp["ok"] = true;
            resp["connectors"] = arr;
        }
        else if (method == "shutdown")
        {
            shouldStop = true;
            resp["ok"] = true;
            resp["stopping"] = true;
        }
        else
        {
            resp["error"] = "Unknown method: " ~ method;
        }
    }
    catch (Exception e)
    {
        resp["ok"] = false;
        resp["error"] = e.msg;
    }
    return resp;
}

version (Windows)
{
    import core.sys.windows.windows;

    private enum DWORD PIPE_ACCESS_DUPLEX_ = 0x00000003;
    private enum DWORD PIPE_TYPE_BYTE_ = 0x00000000;
    private enum DWORD PIPE_READMODE_BYTE_ = 0x00000000;
    private enum DWORD PIPE_WAIT_ = 0x00000000;
    private enum DWORD PIPE_UNLIMITED_INSTANCES_ = 255;
    private enum DWORD FILE_FLAG_FIRST_PIPE_INSTANCE_ = 0x00080000;
    private enum DWORD ERROR_PIPE_CONNECTED_ = 535;
    private enum DWORD ERROR_PIPE_BUSY_ = 231;

    extern (Windows) nothrow
    {
        HANDLE CreateNamedPipeW(LPCWSTR, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, LPSECURITY_ATTRIBUTES);
        BOOL ConnectNamedPipe(HANDLE, LPOVERLAPPED);
        BOOL DisconnectNamedPipe(HANDLE);
        BOOL FlushFileBuffers(HANDLE);
        BOOL WaitNamedPipeW(LPCWSTR, DWORD);
    }

    int runIpcServer() @trusted
    {
        import std.utf : toUTF16z;

        if (!claimServeSingleton())
            return serveAlreadyRunningExit();

        auto wpipe = pipeName.toUTF16z;
        bool stopRequested;
        bool firstPipe = true;
        while (!stopRequested)
        {
            DWORD openMode = PIPE_ACCESS_DUPLEX_;
            if (firstPipe)
                openMode |= FILE_FLAG_FIRST_PIPE_INSTANCE_;
            auto hPipe = CreateNamedPipeW(
                wpipe,
                openMode,
                PIPE_TYPE_BYTE_ | PIPE_READMODE_BYTE_ | PIPE_WAIT_,
                PIPE_UNLIMITED_INSTANCES_,
                65536,
                65536,
                0,
                null
            );
            firstPipe = false;
            if (hPipe == INVALID_HANDLE_VALUE)
                return 1;

            const connected = ConnectNamedPipe(hPipe, null) != 0
                || GetLastError() == ERROR_PIPE_CONNECTED_;
            if (!connected)
            {
                CloseHandle(hPipe);
                continue;
            }

            char[] reqBuf;
            char[4096] chunk = void;
            while (true)
            {
                DWORD got;
                if (!ReadFile(hPipe, chunk.ptr, chunk.length, &got, null) || got == 0)
                    break;
                auto slice = chunk[0 .. got];
                reqBuf ~= slice;
                bool hasNl;
                foreach (c; slice)
                    if (c == '\n')
                    {
                        hasNl = true;
                        break;
                    }
                if (hasNl || reqBuf.length > 262_144)
                    break;
            }

            auto line = (cast(string) reqBuf).strip;
            bool stopNow;
            auto resp = handleRequestJson(line, stopNow);
            if (stopNow)
                stopRequested = true;

            auto payload = resp.toString() ~ "\n";
            DWORD written;
            size_t off;
            while (off < payload.length)
            {
                DWORD put;
                const chunkLen = cast(DWORD) min(cast(size_t) 32768, payload.length - off);
                if (!WriteFile(hPipe, payload.ptr + off, chunkLen, &put, null))
                    break;
                off += put;
            }
            FlushFileBuffers(hPipe);
            DisconnectNamedPipe(hPipe);
            CloseHandle(hPipe);
        }
        return 0;
    }

    string sendIpcRequest(JSONValue req, int timeoutMs = 2000) @trusted
    {
        import std.utf : toUTF16z;

        auto wpipe = pipeName.toUTF16z;
        HANDLE hPipe = INVALID_HANDLE_VALUE;
        foreach (_; 0 .. 10)
        {
            hPipe = CreateFileW(wpipe, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, 0, null);
            if (hPipe != INVALID_HANDLE_VALUE)
                break;
            if (GetLastError() == ERROR_PIPE_BUSY_)
                WaitNamedPipeW(wpipe, cast(DWORD) timeoutMs);
            else
                break;
        }
        if (hPipe == INVALID_HANDLE_VALUE)
            return "";
        scope (exit)
            CloseHandle(hPipe);

        auto outStr = req.toString() ~ "\n";
        size_t off;
        while (off < outStr.length)
        {
            DWORD put;
            const n = cast(DWORD) min(cast(size_t) 32768, outStr.length - off);
            if (!WriteFile(hPipe, outStr.ptr + off, n, &put, null))
                return "";
            off += put;
        }
        FlushFileBuffers(hPipe);

        char[] respBuf;
        char[4096] chunk = void;
        while (true)
        {
            DWORD got;
            if (!ReadFile(hPipe, chunk.ptr, chunk.length, &got, null) || got == 0)
                break;
            respBuf ~= chunk[0 .. got];
            bool hasNl;
            foreach (c; chunk[0 .. got])
                if (c == '\n')
                {
                    hasNl = true;
                    break;
                }
            if (hasNl)
                break;
        }
        return (cast(string) respBuf).strip;
    }
}
else
{
    import std.socket;

    int runIpcServer() @trusted
    {
        if (!claimServeSingleton())
            return serveAlreadyRunningExit();

        auto sockPath = unixSocketPath();
        auto dir = dirName(sockPath);
        if (!exists(dir))
            mkdirRecurse(dir);
        if (exists(sockPath))
            remove(sockPath);

        auto listener = new Socket(AddressFamily.UNIX, SocketType.STREAM);
        scope (exit)
        {
            listener.close();
            if (exists(sockPath))
                remove(sockPath);
        }
        listener.bind(new UnixAddress(sockPath));
        listener.listen(16);

        bool stopRequested;
        while (!stopRequested)
        {
            auto client = listener.accept();
            scope (exit)
                client.close();
            char[4096] chunk = void;
            char[] reqBuf;
            while (true)
            {
                auto n = client.receive(chunk);
                if (n <= 0)
                    break;
                reqBuf ~= chunk[0 .. n];
                bool hasNl;
                foreach (c; chunk[0 .. n])
                    if (c == '\n')
                    {
                        hasNl = true;
                        break;
                    }
                if (hasNl)
                    break;
            }
            bool stopNow;
            auto resp = handleRequestJson((cast(string) reqBuf).strip, stopNow);
            if (stopNow)
                stopRequested = true;
            client.send(resp.toString() ~ "\n");
        }
        return 0;
    }

    string sendIpcRequest(JSONValue req, int timeoutMs = 2000) @trusted
    {
        auto sockPath = unixSocketPath();
        if (!exists(sockPath))
            return "";
        try
        {
            auto sock = new Socket(AddressFamily.UNIX, SocketType.STREAM);
            scope (exit)
                sock.close();
            sock.connect(new UnixAddress(sockPath));
            sock.send(req.toString() ~ "\n");
            char[4096] chunk = void;
            char[] buf;
            while (true)
            {
                auto n = sock.receive(chunk);
                if (n <= 0)
                    break;
                buf ~= chunk[0 .. n];
                bool hasNl;
                foreach (c; chunk[0 .. n])
                    if (c == '\n')
                    {
                        hasNl = true;
                        break;
                    }
                if (hasNl)
                    break;
            }
            return (cast(string) buf).strip;
        }
        catch (Exception)
        {
            return "";
        }
    }
}
