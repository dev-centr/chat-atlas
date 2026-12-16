/// SQLite FTS5 catalog + L0/L1/L2 summaries + two-tier chained FlatIndex vector store
/// (`coarse.hybridvs` -> `shards/<harness>.hybridvs`) + optional `connectors.kdl`.
module chat_atlas.indexer;

import std.algorithm : canFind, map, max, min, sort, startsWith;
import std.array : appender, join;
import std.conv : to;
import std.datetime.systime : Clock;
import std.digest.sha : sha256Of, toHexString;
import std.file : dirEntries, exists, getSize, isDir, mkdirRecurse, readText, remove, SpanMode, timeLastModified, write;
import std.json;
import std.path : baseName, buildPath;
import std.string : indexOf, splitLines, strip, toLower;

import chat_atlas.connectors;
import chat_atlas.embedder;
import chat_atlas.model;
import chat_atlas.sqlite_dyn;
import vector_store.flat : FlatIndex, Storage;

struct IndexOptions
{
    bool full;
    string onlyHarness;
}

struct CoarseMetaEntry
{
    string sessionId;
    string harness;
    string harnessLabel;
    string title;
    string workspace;
    string sourcePath;
    long updatedAt;
    string l0;
}

struct FineMetaEntry
{
    string sessionId;
    string harness;
    long msgIdx;
    string role;
    long updatedAt;
    string snippet;
}

struct CustomConnectorSpec
{
    string id;
    string label;
    string category = "custom";
    string path;
    string ext = "*.json";
}

struct AtlasConfig
{
    EmbedderConfig embedder;
    CustomConnectorSpec[] customConnectors;
}

private string parseKdlAttr(string line, string key) @safe
{
    auto pat = key ~ "=\"";
    auto idx = line.indexOf(pat);
    if (idx < 0)
        return "";
    auto start = idx + pat.length;
    auto end = line.indexOf('"', start);
    if (end <= start)
        return "";
    return line[start .. end];
}

private string parseKdlPositional(string line) @safe
{
    auto q1 = line.indexOf('"');
    if (q1 < 0)
        return "";
    auto eqBefore = q1 > 0 && line[q1 - 1] == '=';
    if (eqBefore)
        return "";
    auto q2 = line.indexOf('"', q1 + 1);
    if (q2 <= q1)
        return "";
    return line[q1 + 1 .. q2];
}

AtlasConfig loadAtlasConfig() @trusted
{
    AtlasConfig cfg;
    auto p = buildPath(chatAtlasDataDir(), "connectors.kdl");
    if (!exists(p))
        return cfg;
    try
    {
        foreach (rawLine; readText(p).splitLines())
        {
            auto line = rawLine.strip;
            if (!line.length || line.startsWith("//") || line.startsWith("#"))
                continue;
            if (line.startsWith("embedder"))
            {
                auto ep = parseKdlAttr(line, "endpoint");
                auto m = parseKdlAttr(line, "model");
                auto ak = parseKdlAttr(line, "api_key");
                if (ep.length)
                    cfg.embedder.httpEndpoint = ep;
                if (m.length)
                    cfg.embedder.model = m;
                if (ak.length)
                    cfg.embedder.apiKey = ak;
            }
            else if (line.startsWith("connector"))
            {
                CustomConnectorSpec c;
                c.id = parseKdlPositional(line);
                if (!c.id.length)
                    c.id = parseKdlAttr(line, "id");
                c.label = parseKdlAttr(line, "label");
                if (!c.label.length)
                    c.label = c.id;
                c.category = parseKdlAttr(line, "category");
                if (!c.category.length)
                    c.category = "custom";
                c.path = parseKdlAttr(line, "path");
                auto ext = parseKdlAttr(line, "ext");
                if (ext.length)
                    c.ext = ext;
                if (c.id.length && c.path.length)
                    cfg.customConnectors ~= c;
            }
        }
    }
    catch (Exception)
    {
    }
    return cfg;
}

string catalogDbPath() @trusted
{
    return buildPath(chatAtlasDataDir(), "catalog.sqlite");
}

string shardsDirPath() @trusted
{
    return buildPath(chatAtlasDataDir(), "shards");
}

string coarseIndexPath() @trusted
{
    return buildPath(chatAtlasDataDir(), "coarse.hybridvs");
}

string coarseMetaPath() @trusted
{
    return buildPath(chatAtlasDataDir(), "coarse_meta.json");
}

SqliteDb openCatalog(bool readWrite = true) @trusted
{
    auto dir = chatAtlasDataDir();
    if (readWrite && !exists(dir))
        mkdirRecurse(dir);
    auto db = new SqliteDb(catalogDbPath(),
        readWrite ? (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) : SQLITE_OPEN_READONLY);
    if (readWrite)
    {
        db.exec(`PRAGMA journal_mode=WAL;
PRAGMA synchronous=NORMAL;
CREATE TABLE IF NOT EXISTS sessions (
    session_id TEXT PRIMARY KEY,
    harness TEXT NOT NULL,
    harness_label TEXT NOT NULL,
    workspace TEXT,
    title TEXT,
    updated_at INTEGER,
    source_path TEXT,
    msg_count INTEGER,
    l0_summary TEXT,
    l1_summary TEXT,
    l2_summary TEXT
);
CREATE INDEX IF NOT EXISTS idx_sessions_harness_upd ON sessions(harness, updated_at DESC);
CREATE TABLE IF NOT EXISTS messages (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id TEXT NOT NULL,
    msg_idx INTEGER NOT NULL,
    role TEXT,
    text TEXT NOT NULL,
    timestamp INTEGER
);
CREATE INDEX IF NOT EXISTS idx_messages_session ON messages(session_id, msg_idx);
CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
    session_id UNINDEXED,
    harness UNINDEXED,
    title,
    workspace,
    role,
    text,
    tokenize='porter unicode61'
);
CREATE TABLE IF NOT EXISTS summaries (
    session_id TEXT NOT NULL,
    level INTEGER NOT NULL,
    summary TEXT NOT NULL,
    PRIMARY KEY(session_id, level)
);
CREATE TABLE IF NOT EXISTS source_state (
    source_key TEXT PRIMARY KEY,
    harness TEXT,
    content_hash TEXT,
    updated_at INTEGER
);
CREATE TABLE IF NOT EXISTS meta (
    key TEXT PRIMARY KEY,
    value TEXT
);`);
    }
    return db;
}

private string compactSnippet(const(char)[] text, size_t maxLen = 220) @safe
{
    auto buf = appender!string;
    bool prevSpace = true;
    foreach (char ch; text)
    {
        if (ch == '\r' || ch == '\n' || ch == '\t' || ch == ' ')
        {
            if (!prevSpace)
            {
                buf.put(' ');
                prevSpace = true;
            }
        }
        else
        {
            buf.put(ch);
            prevSpace = false;
        }
        if (buf.data.length >= maxLen)
            break;
    }
    auto s = buf.data.strip;
    if (text.length > maxLen && s.length + 3 <= maxLen + 4)
        s ~= "...";
    return s;
}

/// Deterministic L0 / L1 / L2 multi-resolution summary hierarchy from session metadata + turns.
private void buildSummaries(const ref ChatSession s, out string l0, out string l1, out string l2) @safe
{
    auto title = s.title.length ? s.title : s.sessionId;
    l0 = "[" ~ s.harnessLabel ~ "] " ~ compactSnippet(title, 120);

    string firstUser;
    string lastUser;
    string lastAssistant;
    foreach (m; s.messages)
    {
        auto r = m.role.toLower();
        if (r == "user" || r == "human" || r == "prompt")
        {
            if (!firstUser.length)
                firstUser = compactSnippet(m.text, 180);
            lastUser = compactSnippet(m.text, 160);
        }
        else if (r == "assistant" || r == "model" || r == "response" || r == "message" || r == "transcript")
        {
            lastAssistant = compactSnippet(m.text, 160);
        }
    }
    if (!firstUser.length && s.messages.length)
        firstUser = compactSnippet(s.messages[0].text, 180);

    auto b1 = appender!string;
    b1.put(title);
    if (s.workspace.length)
    {
        b1.put(" | ws: ");
        b1.put(s.workspace);
    }
    if (firstUser.length)
    {
        b1.put(" | intent: ");
        b1.put(firstUser);
    }
    if (lastUser.length && lastUser != firstUser)
    {
        b1.put(" | latest: ");
        b1.put(lastUser);
    }
    l1 = compactSnippet(b1.data, 480);

    auto b2 = appender!string;
    b2.put(l1);
    if (lastAssistant.length)
    {
        b2.put(" | outcome: ");
        b2.put(lastAssistant);
    }
    size_t added;
    foreach (m; s.messages)
    {
        if (added >= 6)
            break;
        auto sn = compactSnippet(m.text, 220);
        if (!sn.length)
            continue;
        b2.put("\n");
        b2.put(m.role);
        b2.put(": ");
        b2.put(sn);
        added++;
    }
    l2 = b2.data.length > 2048 ? b2.data[0 .. 2048] : b2.data;
}

private string sessionContentHash(const ref ChatSession s) @trusted
{
    auto b = appender!string;
    b.put(s.title);
    b.put("\n");
    b.put(s.workspace);
    b.put("\n");
    b.put(s.updatedAt.to!string);
    foreach (m; s.messages)
    {
        b.put("\n");
        b.put(m.role);
        b.put(":");
        b.put(m.text);
    }
    return sha256Of(b.data).toHexString().idup;
}

private void harvestCustomConnectors(const AtlasConfig cfg, ref ChatSession[] sessions, ref ConnectorInfo[] infos) @trusted
{
    foreach (spec; cfg.customConnectors)
    {
        ConnectorInfo ci;
        ci.id = spec.id;
        ci.label = spec.label;
        ci.category = spec.category;
        if (exists(spec.path))
        {
            ci.detected = true;
            ci.paths = [spec.path];
            if (isDir(spec.path))
            {
                try
                {
                    size_t cap;
                    foreach (f; dirEntries(spec.path, spec.ext, SpanMode.depth))
                    {
                        if (cap++ > 200)
                            break;
                        string txt;
                        try
                        {
                            if (getSize(f.name) <= 2 * 1024 * 1024)
                                txt = readText(f.name);
                        }
                        catch (Exception)
                        {
                        }
                        if (!txt.length)
                            continue;
                        ci.sourceCount++;
                        long ts = Clock.currTime.toUnixTime!long();
                        try
                        {
                            ts = timeLastModified(f.name).toUnixTime!long();
                        }
                        catch (Exception)
                        {
                        }
                        sessions ~= ChatSession(spec.id ~ ":" ~ baseName(f.name), spec.id, spec.label,
                            "", spec.label ~ " — " ~ baseName(f.name), ts, f.name,
                            [ChatMessage("0", "transcript", txt, ts)]);
                    }
                }
                catch (Exception)
                {
                }
            }
            else
            {
                try
                {
                    if (getSize(spec.path) <= 4 * 1024 * 1024)
                    {
                        auto txt = readText(spec.path);
                        if (txt.length)
                        {
                            ci.sourceCount = 1;
                            auto ts = timeLastModified(spec.path).toUnixTime!long();
                            sessions ~= ChatSession(spec.id ~ ":" ~ baseName(spec.path), spec.id, spec.label,
                                "", spec.label ~ " — " ~ baseName(spec.path), ts, spec.path,
                                [ChatMessage("0", "transcript", txt, ts)]);
                        }
                    }
                }
                catch (Exception)
                {
                }
            }
        }
        infos ~= ci;
    }
}

IndexStats rebuildIndex(IndexOptions opts = IndexOptions.init) @trusted
{
    auto cfg = loadAtlasConfig();
    auto harvest = harvestAll(opts.onlyHarness);
    if (!opts.onlyHarness.length)
        harvestCustomConnectors(cfg, harvest.sessions, harvest.connectors);
    else
    {
        foreach (spec; cfg.customConnectors)
            if (spec.id == opts.onlyHarness)
                harvestCustomConnectors(AtlasConfig(cfg.embedder, [spec]), harvest.sessions, harvest.connectors);
    }

    auto db = openCatalog(true);
    scope (exit)
        db.close();

    // Save connectors snapshot in meta
    JSONValue cj = JSONValue.emptyArray;
    foreach (c; harvest.connectors)
        cj.array ~= connectorToJson(c);
    {
        auto st = db.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES('connectors', ?1);");
        scope (exit)
            st.finalize();
        st.bind(1, cj.toString());
        st.stepDone();
    }

    if (opts.full && !opts.onlyHarness.length)
    {
        db.exec("DELETE FROM sessions; DELETE FROM messages; DELETE FROM messages_fts; DELETE FROM summaries; DELETE FROM source_state;");
    }

    // Load prior hashes so incremental indexing skips unchanged sessions
    string[string] oldHashes;
    if (!opts.full)
    {
        auto st = db.prepare("SELECT source_key, content_hash FROM source_state;");
        scope (exit)
            st.finalize();
        while (st.stepRow())
            oldHashes[st.colText(0)] = st.colText(1);
    }

    db.exec("BEGIN IMMEDIATE;");
    bool rolledBack;
    scope (failure)
    {
        if (!rolledBack)
        {
            rolledBack = true;
            try
                db.exec("ROLLBACK;");
            catch (Exception)
            {
            }
        }
    }

    auto stDelMsg = db.prepare("DELETE FROM messages WHERE session_id = ?1;");
    scope (exit)
        stDelMsg.finalize();
    auto stDelFts = db.prepare("DELETE FROM messages_fts WHERE session_id = ?1;");
    scope (exit)
        stDelFts.finalize();
    auto stInsSess = db.prepare(`INSERT OR REPLACE INTO sessions
        (session_id, harness, harness_label, workspace, title, updated_at, source_path, msg_count, l0_summary, l1_summary, l2_summary)
        VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11);`);
    scope (exit)
        stInsSess.finalize();
    auto stInsMsg = db.prepare("INSERT INTO messages(session_id, msg_idx, role, text, timestamp) VALUES(?1, ?2, ?3, ?4, ?5);");
    scope (exit)
        stInsMsg.finalize();
    auto stInsFts = db.prepare("INSERT INTO messages_fts(session_id, harness, title, workspace, role, text) VALUES(?1, ?2, ?3, ?4, ?5, ?6);");
    scope (exit)
        stInsFts.finalize();
    auto stInsSum = db.prepare("INSERT OR REPLACE INTO summaries(session_id, level, summary) VALUES(?1, ?2, ?3);");
    scope (exit)
        stInsSum.finalize();
    auto stInsState = db.prepare("INSERT OR REPLACE INTO source_state(source_key, harness, content_hash, updated_at) VALUES(?1, ?2, ?3, ?4);");
    scope (exit)
        stInsState.finalize();

    bool[string] dirtyHarnesses;
    foreach (ref s; harvest.sessions)
    {
        if (!s.sessionId.length || !s.messages.length)
            continue;
        auto hsh = sessionContentHash(s);
        if (auto p = s.sessionId in oldHashes)
        {
            if (*p == hsh)
                continue;
        }
        dirtyHarnesses[s.harness] = true;

        string l0, l1, l2;
        buildSummaries(s, l0, l1, l2);

        stDelMsg.reset();
        stDelMsg.bind(1, s.sessionId);
        stDelMsg.stepDone();

        stDelFts.reset();
        stDelFts.bind(1, s.sessionId);
        stDelFts.stepDone();

        stInsSess.reset();
        stInsSess.bind(1, s.sessionId);
        stInsSess.bind(2, s.harness);
        stInsSess.bind(3, s.harnessLabel.length ? s.harnessLabel : s.harness);
        stInsSess.bind(4, s.workspace);
        stInsSess.bind(5, s.title.length ? s.title : s.sessionId);
        stInsSess.bindLong(6, s.updatedAt);
        stInsSess.bind(7, s.sourcePath);
        stInsSess.bindLong(8, cast(long) s.messages.length);
        stInsSess.bind(9, l0);
        stInsSess.bind(10, l1);
        stInsSess.bind(11, l2);
        stInsSess.stepDone();

        foreach (lvl, sumText; [l0, l1, l2])
        {
            stInsSum.reset();
            stInsSum.bind(1, s.sessionId);
            stInsSum.bindLong(2, cast(long) lvl);
            stInsSum.bind(3, sumText);
            stInsSum.stepDone();
        }

        foreach (idx, ref m; s.messages)
        {
            auto ts = m.timestamp > 0 ? m.timestamp : s.updatedAt;
            stInsMsg.reset();
            stInsMsg.bind(1, s.sessionId);
            stInsMsg.bindLong(2, cast(long) idx);
            stInsMsg.bind(3, m.role.length ? m.role : "message");
            stInsMsg.bind(4, m.text);
            stInsMsg.bindLong(5, ts);
            stInsMsg.stepDone();

            stInsFts.reset();
            stInsFts.bind(1, s.sessionId);
            stInsFts.bind(2, s.harness);
            stInsFts.bind(3, s.title);
            stInsFts.bind(4, s.workspace);
            stInsFts.bind(5, m.role.length ? m.role : "message");
            stInsFts.bind(6, m.text);
            stInsFts.stepDone();
        }

        stInsState.reset();
        stInsState.bind(1, s.sessionId);
        stInsState.bind(2, s.harness);
        stInsState.bind(3, hsh);
        stInsState.bindLong(4, s.updatedAt);
        stInsState.stepDone();
    }

    const nowEpoch = Clock.currTime.toUnixTime!long();
    {
        auto st = db.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES('last_indexed_at', ?1);");
        scope (exit)
            st.finalize();
        st.bind(1, nowEpoch.to!string);
        st.stepDone();
    }
    db.exec("COMMIT;");

    // Build / refresh Tier-1 Coarse Vector Index + Tier-2 per-harness Shards
    auto sdir = shardsDirPath();
    if (!exists(sdir))
        mkdirRecurse(sdir);

    auto coarseIdx = FlatIndex(EmbedDim, Storage.sq8);
    JSONValue coarseMeta = JSONValue.emptyArray;
    string[] allHarnesses;
    bool[string] seenH;
    {
        auto st = db.prepare(`SELECT session_id, harness, harness_label, title, workspace, source_path, updated_at, l0_summary, l1_summary
            FROM sessions ORDER BY updated_at DESC;`);
        scope (exit)
            st.finalize();
        while (st.stepRow())
        {
            auto sid = st.colText(0);
            auto har = st.colText(1);
            auto hlabel = st.colText(2);
            auto title = st.colText(3);
            auto ws = st.colText(4);
            auto sp = st.colText(5);
            auto upd = st.colLong(6);
            auto l0 = st.colText(7);
            auto l1 = st.colText(8);

            if (har !in seenH)
            {
                seenH[har] = true;
                allHarnesses ~= har;
            }
            auto vec = embedText(title ~ " " ~ ws ~ " " ~ l1, cfg.embedder);
            coarseIdx.add(vec);

            JSONValue entry;
            entry["session_id"] = sid;
            entry["harness"] = har;
            entry["harness_label"] = hlabel;
            entry["title"] = title;
            entry["workspace"] = ws;
            entry["source_path"] = sp;
            entry["updated_at"] = upd;
            entry["l0"] = l0;
            coarseMeta.array ~= entry;
        }
    }
    coarseIdx.save(coarseIndexPath());
    write(coarseMetaPath(), coarseMeta.toString());

    foreach (har; allHarnesses)
    {
        auto shardPath = buildPath(sdir, har ~ ".hybridvs");
        auto metaPath = buildPath(sdir, har ~ "_meta.json");
        if (!opts.full && (har !in dirtyHarnesses) && exists(shardPath) && exists(metaPath))
            continue;

        auto fineIdx = FlatIndex(EmbedDim, Storage.sq8);
        JSONValue fineMeta = JSONValue.emptyArray;
        auto st = db.prepare(`SELECT m.session_id, m.msg_idx, m.role, m.text, COALESCE(NULLIF(m.timestamp, 0), s.updated_at), s.title
            FROM messages m
            JOIN sessions s ON s.session_id = m.session_id
            WHERE s.harness = ?1
            ORDER BY m.session_id, m.msg_idx;`);
        scope (exit)
            st.finalize();
        st.bind(1, har);
        while (st.stepRow())
        {
            auto sid = st.colText(0);
            auto midx = st.colLong(1);
            auto role = st.colText(2);
            auto txt = st.colText(3);
            auto ts = st.colLong(4);
            auto title = st.colText(5);
            auto clipTxt = txt.length > 2500 ? txt[0 .. 2500] : txt;
            fineIdx.add(embedText(title ~ " " ~ clipTxt, cfg.embedder));

            JSONValue fe;
            fe["session_id"] = sid;
            fe["harness"] = har;
            fe["msg_idx"] = midx;
            fe["role"] = role;
            fe["updated_at"] = ts;
            fe["snippet"] = compactSnippet(txt, 220);
            fineMeta.array ~= fe;
        }
        fineIdx.save(shardPath);
        write(metaPath, fineMeta.toString());
    }

    return readStats();
}

IndexStats readStats() @trusted
{
    IndexStats stats;
    stats.dataDir = chatAtlasDataDir();
    if (!exists(catalogDbPath()))
        return stats;
    try
    {
        auto db = openCatalog(false);
        scope (exit)
            db.close();
        stats.sessionCount = cast(size_t) queryScalarLong(db, "SELECT COUNT(*) FROM sessions;");
        stats.messageCount = cast(size_t) queryScalarLong(db, "SELECT COUNT(*) FROM messages;");
        stats.summaryCount = cast(size_t) queryScalarLong(db, "SELECT COUNT(*) FROM summaries;");
        try
        {
            auto st = db.prepare("SELECT value FROM meta WHERE key = 'last_indexed_at';");
            scope (exit)
                st.finalize();
            if (st.stepRow())
                stats.lastIndexedAt = st.colText(0).to!long;
        }
        catch (Exception)
        {
        }
    }
    catch (Exception)
    {
    }
    auto sdir = shardsDirPath();
    if (exists(sdir))
    {
        try
        {
            foreach (f; dirEntries(sdir, "*.hybridvs", SpanMode.shallow))
                stats.shardCount++;
        }
        catch (Exception)
        {
        }
    }
    return stats;
}

private long queryScalarLong(SqliteDb db, string sql) @trusted
{
    auto st = db.prepare(sql);
    scope (exit)
        st.finalize();
    if (st.stepRow())
        return st.colLong(0);
    return 0;
}

ConnectorInfo[] loadConnectorsSnapshot(bool refreshIfMissing = true) @trusted
{
    if (exists(catalogDbPath()))
    {
        try
        {
            auto db = openCatalog(false);
            scope (exit)
                db.close();
            auto st = db.prepare("SELECT value FROM meta WHERE key = 'connectors';");
            scope (exit)
                st.finalize();
            if (st.stepRow())
            {
                auto arr = parseJSON(st.colText(0));
                if (arr.type == JSONType.array)
                {
                    ConnectorInfo[] out_;
                    foreach (el; arr.array)
                    {
                        ConnectorInfo c;
                        if ("id" in el) c.id = el["id"].str;
                        if ("label" in el) c.label = el["label"].str;
                        if ("category" in el) c.category = el["category"].str;
                        if ("detected" in el) c.detected = el["detected"].boolean;
                        if ("source_count" in el) c.sourceCount = cast(size_t) el["source_count"].integer;
                        if ("notes" in el) c.notes = el["notes"].str;
                        if ("paths" in el && el["paths"].type == JSONType.array)
                            foreach (p; el["paths"].array)
                                c.paths ~= p.str;
                        out_ ~= c;
                    }
                    if (out_.length)
                        return out_;
                }
            }
        }
        catch (Exception)
        {
        }
    }
    if (!refreshIfMissing)
        return null;
    auto h = harvestAll();
    auto cfg = loadAtlasConfig();
    ChatSession[] dummy;
    harvestCustomConnectors(cfg, dummy, h.connectors);
    return h.connectors;
}

ChatSession loadSession(string sessionId) @trusted
{
    ChatSession s;
    s.sessionId = sessionId;
    if (!exists(catalogDbPath()))
        return s;
    try
    {
        auto db = openCatalog(false);
        scope (exit)
            db.close();
        {
            auto st = db.prepare("SELECT harness, harness_label, workspace, title, updated_at, source_path FROM sessions WHERE session_id = ?1;");
            scope (exit)
                st.finalize();
            st.bind(1, sessionId);
            if (st.stepRow())
            {
                s.harness = st.colText(0);
                s.harnessLabel = st.colText(1);
                s.workspace = st.colText(2);
                s.title = st.colText(3);
                s.updatedAt = st.colLong(4);
                s.sourcePath = st.colText(5);
            }
        }
        {
            auto st = db.prepare("SELECT msg_idx, role, text, timestamp FROM messages WHERE session_id = ?1 ORDER BY msg_idx ASC LIMIT 400;");
            scope (exit)
                st.finalize();
            st.bind(1, sessionId);
            while (st.stepRow())
                s.messages ~= ChatMessage(st.colLong(0).to!string, st.colText(1), st.colText(2), st.colLong(3));
        }
    }
    catch (Exception)
    {
    }
    return s;
}
