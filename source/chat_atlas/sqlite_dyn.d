/// Dynamic SQLite3 loader (`winsqlite3.dll` on Windows, `libsqlite3` on POSIX)
/// with FTS5 support and safe read-only / snapshot opening for live harness DBs.
module chat_atlas.sqlite_dyn;

import std.conv : to;
import std.exception : enforce;
import std.file : copy, exists, getSize, mkdirRecurse, remove, rmdirRecurse;
import std.path : baseName, buildPath;
import std.string : toStringz;
import std.uuid : randomUUID;

enum int SQLITE_OK = 0;
enum int SQLITE_BUSY = 5;
enum int SQLITE_LOCKED = 6;
enum int SQLITE_ROW = 100;
enum int SQLITE_DONE = 101;
enum int SQLITE_OPEN_READONLY = 0x00000001;
enum int SQLITE_OPEN_READWRITE = 0x00000002;
enum int SQLITE_OPEN_CREATE = 0x00000004;

struct sqlite3;
struct sqlite3_stmt;

private extern (C) @nogc nothrow
{
    alias FnOpenV2 = int function(const(char)* filename, sqlite3** ppDb, int flags, const(char)* zVfs);
    alias FnClose = int function(sqlite3* db);
    alias FnBusyTimeout = int function(sqlite3* db, int ms);
    alias FnExec = int function(sqlite3* db, const(char)* sql, void* cb, void* arg, char** errmsg);
    alias FnFree = void function(void* p);
    alias FnErrmsg = const(char)* function(sqlite3* db);
    alias FnPrepareV2 = int function(sqlite3* db, const(char)* zSql, int nByte, sqlite3_stmt** ppStmt, const(char)** pzTail);
    alias FnStep = int function(sqlite3_stmt* pStmt);
    alias FnReset = int function(sqlite3_stmt* pStmt);
    alias FnFinalize = int function(sqlite3_stmt* pStmt);
    alias FnBindText = int function(sqlite3_stmt* pStmt, int idx, const(char)* val, int nBytes, size_t dtor);
    alias FnBindInt64 = int function(sqlite3_stmt* pStmt, int idx, long val);
    alias FnColCount = int function(sqlite3_stmt* pStmt);
    alias FnColText = const(char)* function(sqlite3_stmt* pStmt, int col);
    alias FnColBytes = int function(sqlite3_stmt* pStmt, int col);
    alias FnColInt64 = long function(sqlite3_stmt* pStmt, int col);
    alias FnColDouble = double function(sqlite3_stmt* pStmt, int col);
    alias FnLastInsertId = long function(sqlite3* db);
}

private __gshared bool gLoaded;
private __gshared FnOpenV2 pOpenV2;
private __gshared FnClose pClose;
private __gshared FnBusyTimeout pBusyTimeout;
private __gshared FnExec pExec;
private __gshared FnFree pFree;
private __gshared FnErrmsg pErrmsg;
private __gshared FnPrepareV2 pPrepareV2;
private __gshared FnStep pStep;
private __gshared FnReset pReset;
private __gshared FnFinalize pFinalize;
private __gshared FnBindText pBindText;
private __gshared FnBindInt64 pBindInt64;
private __gshared FnColCount pColCount;
private __gshared FnColText pColText;
private __gshared FnColBytes pColBytes;
private __gshared FnColInt64 pColInt64;
private __gshared FnColDouble pColDouble;
private __gshared FnLastInsertId pLastInsertId;

void ensureSqliteLoaded() @trusted
{
    if (gLoaded)
        return;
    void* mod = null;
    version (Windows)
    {
        import core.sys.windows.windows : LoadLibraryA, GetProcAddress;

        foreach (name; ["winsqlite3.dll", "sqlite3.dll"])
        {
            mod = LoadLibraryA(name.ptr);
            if (mod !is null)
                break;
        }
        enforce(mod !is null, "Failed to load winsqlite3.dll or sqlite3.dll");
        T sym(T)(const(char)* n)
        {
            return cast(T) GetProcAddress(mod, n);
        }
    }
    else
    {
        import core.sys.posix.dlfcn : dlopen, dlsym, RTLD_LAZY;

        version (OSX)
            immutable cands = ["libsqlite3.dylib", "/usr/lib/libsqlite3.dylib"];
        else
            immutable cands = ["libsqlite3.so.0", "libsqlite3.so"];
        foreach (name; cands)
        {
            mod = dlopen(name.ptr, RTLD_LAZY);
            if (mod !is null)
                break;
        }
        enforce(mod !is null, "Failed to load libsqlite3");
        T sym(T)(const(char)* n)
        {
            return cast(T) dlsym(mod, n);
        }
    }

    pOpenV2 = sym!FnOpenV2("sqlite3_open_v2");
    pClose = sym!FnClose("sqlite3_close_v2");
    if (pClose is null)
        pClose = sym!FnClose("sqlite3_close");
    pBusyTimeout = sym!FnBusyTimeout("sqlite3_busy_timeout");
    pExec = sym!FnExec("sqlite3_exec");
    pFree = sym!FnFree("sqlite3_free");
    pErrmsg = sym!FnErrmsg("sqlite3_errmsg");
    pPrepareV2 = sym!FnPrepareV2("sqlite3_prepare_v2");
    pStep = sym!FnStep("sqlite3_step");
    pReset = sym!FnReset("sqlite3_reset");
    pFinalize = sym!FnFinalize("sqlite3_finalize");
    pBindText = sym!FnBindText("sqlite3_bind_text");
    pBindInt64 = sym!FnBindInt64("sqlite3_bind_int64");
    pColCount = sym!FnColCount("sqlite3_column_count");
    pColText = sym!FnColText("sqlite3_column_text");
    pColBytes = sym!FnColBytes("sqlite3_column_bytes");
    pColInt64 = sym!FnColInt64("sqlite3_column_int64");
    pColDouble = sym!FnColDouble("sqlite3_column_double");
    pLastInsertId = sym!FnLastInsertId("sqlite3_last_insert_rowid");

    enforce(pOpenV2 !is null && pPrepareV2 !is null && pStep !is null, "Incomplete sqlite3 exports");
    gLoaded = true;
}

final class SqliteDb
{
    sqlite3* handle;
    private string tempCopyDir;

    this(string path, int flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) @trusted
    {
        ensureSqliteLoaded();
        const rc = pOpenV2(path.toStringz, &handle, flags, null);
        if (rc != SQLITE_OK)
        {
            const msg = handle !is null ? errMsg() : "rc=" ~ rc.to!string;
            close();
            enforce(false, "sqlite3_open_v2 failed for " ~ path ~ ": " ~ msg);
        }
        pBusyTimeout(handle, 2500);
    }

    private this() @safe
    {
    }

    /// Safely open another harness's SQLite database without blocking or mutating it.
    /// Attempts direct READONLY first; if SQLITE_BUSY/LOCKED or probing fails,
    /// copies DB + `-wal`/`-shm` into an ephemeral scratch folder and opens the copy.
    static SqliteDb openForeignReadOnly(string path) @trusted
    {
        ensureSqliteLoaded();
        sqlite3* h = null;
        const rc = pOpenV2(path.toStringz, &h, SQLITE_OPEN_READONLY, null);
        if (rc == SQLITE_OK && h !is null)
        {
            pBusyTimeout(h, 800);
            sqlite3_stmt* probe = null;
            const prc = pPrepareV2(h, "SELECT count(*) FROM sqlite_master".ptr, -1, &probe, null);
            if (prc == SQLITE_OK)
            {
                const src = pStep(probe);
                pFinalize(probe);
                if (src == SQLITE_ROW || src == SQLITE_DONE)
                {
                    auto db = new SqliteDb();
                    db.handle = h;
                    return db;
                }
            }
            if (probe !is null)
                pFinalize(probe);
            pClose(h);
        }
        else if (h !is null)
        {
            pClose(h);
        }

        // Snapshot copy fallback when locked/WAL-busy (never copy multi-hundred-MB DBs like Cursor 11 GB state.vscdb)
        try
        {
            if (getSize(path) > 128UL * 1024 * 1024)
            {
                // Try URI immutable read-only open before skipping
                auto uri = "file:" ~ path ~ "?mode=ro&immutable=1";
                sqlite3* ih = null;
                if (pOpenV2(uri.toStringz, &ih, SQLITE_OPEN_READONLY | 0x00000040, null) == SQLITE_OK && ih !is null)
                {
                    auto db = new SqliteDb();
                    db.handle = ih;
                    return db;
                }
                if (ih !is null)
                    pClose(ih);
                enforce(false, "Foreign DB >128MB is locked and cannot be snapshotted safely");
            }
        }
        catch (Exception e)
        {
            throw e;
        }

        import std.file : tempDir;

        auto tmpDir = buildPath(tempDir(), "chat-atlas-snap-" ~ randomUUID().toString);
        mkdirRecurse(tmpDir);
        auto dst = buildPath(tmpDir, baseName(path));
        copy(path, dst);
        foreach (ext; ["-wal", "-shm"])
        {
            if (exists(path ~ ext))
                copy(path ~ ext, dst ~ ext);
        }
        auto db = new SqliteDb(dst, SQLITE_OPEN_READONLY);
        db.tempCopyDir = tmpDir;
        return db;
    }

    ~this() @trusted
    {
        close();
    }

    void close() @trusted
    {
        if (handle !is null)
        {
            pClose(handle);
            handle = null;
        }
        if (tempCopyDir.length && exists(tempCopyDir))
        {
            try
                rmdirRecurse(tempCopyDir);
            catch (Exception)
            {
            }
            tempCopyDir = null;
        }
    }

    string errMsg() const @trusted
    {
        if (handle is null || pErrmsg is null)
            return "";
        import std.string : fromStringz;
        auto s = pErrmsg(cast(sqlite3*) handle);
        return s !is null ? fromStringz(s).idup : "";
    }

    void exec(string sql) @trusted
    {
        char* err = null;
        const rc = pExec(handle, sql.toStringz, null, null, &err);
        if (rc != SQLITE_OK)
        {
            string msg;
            if (err !is null)
            {
                import std.string : fromStringz;
                msg = fromStringz(err).idup;
                if (pFree !is null)
                    pFree(err);
            }
            else
                msg = errMsg();
            enforce(false, "SQLite exec failed (" ~ rc.to!string ~ "): " ~ msg);
        }
    }

    long lastInsertRowId() const @trusted @nogc nothrow
    {
        return handle !is null && pLastInsertId !is null ? pLastInsertId(cast(sqlite3*) handle) : 0;
    }

    Stmt prepare(string sql) @trusted
    {
        return Stmt(this, sql);
    }
}

struct Stmt
{
    private sqlite3_stmt* stmt;
    private SqliteDb db;

    this(SqliteDb db, string sql) @trusted
    {
        this.db = db;
        const rc = pPrepareV2(db.handle, sql.toStringz, cast(int) sql.length, &stmt, null);
        enforce(rc == SQLITE_OK && stmt !is null,
            "SQLite prepare failed (" ~ rc.to!string ~ "): " ~ db.errMsg() ~ " SQL=" ~ sql);
    }

    ~this() @trusted
    {
        finalize();
    }

    void finalize() @trusted
    {
        if (stmt !is null)
        {
            pFinalize(stmt);
            stmt = null;
        }
    }

    void reset() @trusted
    {
        if (stmt !is null)
            pReset(stmt);
    }

    void bind(int idx, const(char)[] text) @trusted
    {
        enum size_t SQLITE_TRANSIENT_VAL = cast(size_t) -1;
        const ptr = text.length ? text.ptr : "".ptr;
        const rc = pBindText(stmt, idx, ptr, cast(int) text.length, SQLITE_TRANSIENT_VAL);
        enforce(rc == SQLITE_OK, "bind text failed");
    }

    void bindLong(int idx, long v) @trusted
    {
        const rc = pBindInt64(stmt, idx, v);
        enforce(rc == SQLITE_OK, "bind int64 failed");
    }

    bool stepRow() @trusted
    {
        const rc = pStep(stmt);
        if (rc == SQLITE_ROW)
            return true;
        if (rc == SQLITE_DONE)
            return false;
        enforce(false, "SQLite step failed (" ~ rc.to!string ~ "): " ~ db.errMsg());
        return false;
    }

    void stepDone() @trusted
    {
        const rc = pStep(stmt);
        enforce(rc == SQLITE_DONE || rc == SQLITE_ROW,
            "SQLite stepDone failed (" ~ rc.to!string ~ "): " ~ db.errMsg());
    }

    string colText(int col) const @trusted
    {
        auto p = pColText(cast(sqlite3_stmt*) stmt, col);
        if (p is null)
            return "";
        const n = pColBytes(cast(sqlite3_stmt*) stmt, col);
        return n > 0 ? p[0 .. n].idup : "";
    }

    long colLong(int col) const @trusted
    {
        return pColInt64(cast(sqlite3_stmt*) stmt, col);
    }

    double colDouble(int col) const @trusted
    {
        return pColDouble(cast(sqlite3_stmt*) stmt, col);
    }
}

unittest
{
    auto db = new SqliteDb(":memory:");
    db.exec("CREATE VIRTUAL TABLE docs USING fts5(title, body);");
    auto ins = db.prepare("INSERT INTO docs(title, body) VALUES (?1, ?2);");
    ins.bind(1, "Vibrato UI");
    ins.bind(2, "Button sizing mismatch between light mode and dark mode cog");
    ins.stepDone();
    ins.finalize();

    auto q = db.prepare("SELECT title, bm25(docs) FROM docs WHERE docs MATCH ?1;");
    q.bind(1, "mismatch");
    assert(q.stepRow());
    assert(q.colText(0) == "Vibrato UI");
    q.finalize();
}
