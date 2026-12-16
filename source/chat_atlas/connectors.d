/// Non-disruptive read-only connectors for local AI coding harnesses,
/// regional global harnesses, chat services (local + exports), and `connectors.kdl`.
module chat_atlas.connectors;

import std.algorithm : canFind, endsWith, startsWith, sort;
import std.array : appender;
import std.conv : to;
import std.datetime.systime : SysTime, Clock;
import std.file : dirEntries, DirEntry, exists, getSize, readText, SpanMode, timeLastModified, isDir;
import std.json;
import std.path : baseName, buildPath, dirName, expandTilde, extension;
import std.process : environment;
import std.string : indexOf, splitLines, strip, toLower;

import chat_atlas.model;
import chat_atlas.sqlite_dyn;

struct HarvestResult
{
    ConnectorInfo[] connectors;
    ChatSession[] sessions;
}

string homeDirPath() @trusted
{
    version (Windows)
    {
        auto h = environment.get("USERPROFILE", "");
        if (!h.length)
            h = environment.get("HOMEDRIVE", "C:") ~ environment.get("HOMEPATH", "");
        return h;
    }
    else
        return expandTilde("~");
}

string appDataDir() @trusted
{
    version (Windows)
        return environment.get("APPDATA", buildPath(homeDirPath(), "AppData", "Roaming"));
    else version (OSX)
        return buildPath(homeDirPath(), "Library", "Application Support");
    else
        return buildPath(homeDirPath(), ".config");
}

string localAppDataDir() @trusted
{
    version (Windows)
        return environment.get("LOCALAPPDATA", buildPath(homeDirPath(), "AppData", "Local"));
    else
        return buildPath(homeDirPath(), ".local", "share");
}

string chatAtlasDataDir() @trusted
{
    version (Windows)
        return buildPath(localAppDataDir(), "DevCentr", "ChatAtlas");
    else
        return buildPath(localAppDataDir(), "devcentr", "chat-atlas");
}

private string[] existingDirs(const(string)[] cands) @trusted
{
    string[] out_;
    foreach (c; cands)
    {
        if (c.length && exists(c))
            out_ ~= c;
    }
    return out_;
}

private long fileEpoch(string path) @trusted
{
    try
        return timeLastModified(path).toUnixTime!long();
    catch (Exception)
        return Clock.currTime.toUnixTime!long();
}

private string safeReadText(string path, size_t maxBytes = 12 * 1024 * 1024) @trusted
{
    try
    {
        if (!exists(path))
            return "";
        if (getSize(path) > maxBytes)
            return "";
        return readText(path);
    }
    catch (Exception)
        return "";
}

private string jsonStr(JSONValue v, string key, string def = "") @trusted
{
    if (v.type == JSONType.object && key in v)
    {
        auto x = v[key];
        if (x.type == JSONType.string)
            return x.str;
        if (x.type == JSONType.integer)
            return x.integer.to!string;
    }
    return def;
}

private string extractAnyText(JSONValue v, int depth = 0) @trusted
{
    if (depth > 5)
        return "";
    if (v.type == JSONType.string)
        return v.str;
    if (v.type == JSONType.array)
    {
        auto ap = appender!string();
        foreach (item; v.array)
        {
            auto t = extractAnyText(item, depth + 1);
            if (t.length)
            {
                if (ap.data.length)
                    ap.put("\n");
                ap.put(t);
            }
        }
        return ap.data;
    }
    if (v.type == JSONType.object)
    {
        foreach (k; ["text", "content", "message", "value", "prompt", "response", "rawText"])
        {
            if (k in v)
            {
                auto t = extractAnyText(v[k], depth + 1);
                if (t.length)
                    return t;
            }
        }
        if ("parts" in v)
            return extractAnyText(v["parts"], depth + 1);
    }
    return "";
}

private long parseTimestampFlexible(JSONValue v, long fallback) @trusted
{
    if (v.type == JSONType.integer)
    {
        auto t = v.integer;
        if (t > 10_000_000_000L)
            t /= 1000;
        return t > 0 ? t : fallback;
    }
    if (v.type == JSONType.float_)
    {
        auto t = cast(long) v.floating;
        if (t > 10_000_000_000L)
            t /= 1000;
        return t > 0 ? t : fallback;
    }
    if (v.type == JSONType.string && v.str.length >= 10)
    {
        try
        {
            auto iso = v.str;
            if (iso.length >= 19 && iso[10] == 'T')
                return SysTime.fromISOExtString(iso.length > 20 ? iso[0 .. 19] ~ "Z" : iso).toUnixTime!long();
        }
        catch (Exception)
        {
        }
    }
    return fallback;
}

// ---------------------------------------------------------------------------
// Individual Non-Disruptive Harvesters
// ---------------------------------------------------------------------------

private void harvestAntigravity(ref ChatSession[] sessions, ref ConnectorInfo info) @trusted
{
    auto brainRoot = buildPath(homeDirPath(), ".gemini", "antigravity", "brain");
    info.id = "antigravity";
    info.label = "Antigravity";
    info.category = "harness";
    if (!exists(brainRoot))
        return;
    info.detected = true;
    info.paths ~= brainRoot;

    try
    {
        foreach (DirEntry dir; dirEntries(brainRoot, SpanMode.shallow))
        {
            if (!dir.isDir)
                continue;
            const convId = baseName(dir.name);
            auto logPath = buildPath(dir.name, ".system_generated", "logs", "transcript.jsonl");
            auto fullLogPath = buildPath(dir.name, ".system_generated", "logs", "transcript_full.jsonl");
            string chosen = exists(logPath) ? logPath : (exists(fullLogPath) ? fullLogPath : "");

            ChatSession s;
            s.sessionId = "antigravity:" ~ convId;
            s.harness = "antigravity";
            s.harnessLabel = "Antigravity";
            s.sourcePath = chosen.length ? chosen : dir.name;
            s.updatedAt = fileEpoch(s.sourcePath);

            if (chosen.length)
            {
                info.sourceCount++;
                foreach (line; safeReadText(chosen, 12 * 1024 * 1024).splitLines())
                {
                    if (s.messages.length >= 40)
                        break;
                    auto t = line.strip;
                    if (!t.length)
                        continue;
                    const isUser = t.canFind(`"USER_INPUT"`) || t.canFind(`"user_request"`) || t.canFind(`"role":"user"`);
                    if (t.length > 131_072 && !isUser)
                        continue;
                    if (!isUser && !t.canFind(`"PLANNER_RESPONSE"`) && !t.canFind(`"NOTIFY_USER"`)
                        && !t.canFind(`"TASK_BOUNDARY"`))
                        continue;
                    if (t.length > 65_536)
                        t = t[0 .. 65_536];
                    try
                    {
                        auto j = parseJSON(t);
                        auto role = jsonStr(j, "role", jsonStr(j, "type", jsonStr(j, "author", "event")));
                        auto txt = extractAnyText(j);
                        if (!txt.length)
                        {
                            foreach (k; ["content", "text", "user_request", "message", "summary"])
                            {
                                if (k in j)
                                {
                                    txt = extractAnyText(j[k]);
                                    if (txt.length)
                                        break;
                                }
                            }
                        }
                        if (!txt.length && "request" in j)
                            txt = extractAnyText(j["request"]);
                        if (txt.length)
                        {
                            if (txt.length > 4000)
                                txt = txt[0 .. 4000];
                            if (!s.title.length && (isUser || role == "user" || txt.length > 10))
                                s.title = txt.length > 96 ? txt[0 .. 96] : txt;
                            long msgTs = s.updatedAt;
                            if ("created_at" in j)
                                msgTs = parseTimestampFlexible(j["created_at"], s.updatedAt);
                            else if ("timestamp" in j)
                                msgTs = parseTimestampFlexible(j["timestamp"], s.updatedAt);
                            s.messages ~= ChatMessage(convId ~ ":" ~ s.messages.length.to!string, role, txt, msgTs);
                        }
                    }
                    catch (Exception)
                    {
                    }
                }
            }

            // Also ingest markdown artifacts in conversation folder if any
            foreach (DirEntry md; dirEntries(dir.name, "*.md", SpanMode.shallow))
            {
                info.sourceCount++;
                auto body_ = safeReadText(md.name, 512 * 1024);
                if (body_.length)
                    s.messages ~= ChatMessage(baseName(md.name), "artifact", body_, fileEpoch(md.name));
            }
            if (!s.title.length)
                s.title = "Antigravity " ~ convId;
            if (s.messages.length)
                sessions ~= s;
        }
    }
    catch (Exception)
    {
    }
}

private void harvestCursorAndGrokCode(ref ChatSession[] sessions, ref ConnectorInfo info) @trusted
{
    info.id = "cursor";
    info.label = "Cursor (Grok Code)";
    info.category = "harness";
    auto globalDb = buildPath(appDataDir(), "Cursor", "User", "globalStorage", "state.vscdb");
    auto wsRoot = buildPath(appDataDir(), "Cursor", "User", "workspaceStorage");
    auto projTranscripts = buildPath(homeDirPath(), ".cursor", "projects");

    auto paths = existingDirs([globalDb, wsRoot, projTranscripts]);
    if (!paths.length)
        return;
    info.detected = true;
    info.paths = paths;

    // 1. Agent transcripts JSONL under ~/.cursor/projects/*/agent-transcripts/*/*.jsonl (newest 120)
    if (exists(projTranscripts))
    {
        try
        {
            struct DatedFile
            {
                string path;
                long ts;
            }

            DatedFile[] files;
            foreach (DirEntry e; dirEntries(projTranscripts, "*.jsonl", SpanMode.depth))
            {
                if (!e.name.canFind("agent-transcripts"))
                    continue;
                files ~= DatedFile(e.name, fileEpoch(e.name));
            }
            files.sort!((a, b) => a.ts > b.ts);
            if (files.length > 120)
                files.length = 120;

            foreach (df; files)
            {
                info.sourceCount++;
                ChatSession s;
                s.sessionId = "cursor-tr:" ~ baseName(df.path);
                s.harness = "cursor";
                s.harnessLabel = "Cursor (Grok Code)";
                s.sourcePath = df.path;
                s.updatedAt = df.ts;
                foreach (line; safeReadText(df.path, 1024 * 1024).splitLines())
                {
                    if (s.messages.length >= 30)
                        break;
                    auto t = line.strip;
                    if (!t.length || t.length > 32_768)
                        continue;
                    try
                    {
                        auto j = parseJSON(t);
                        auto role = jsonStr(j, "role", "message");
                        auto txt = extractAnyText(j);
                        if (txt.length)
                        {
                            if (txt.length > 3000)
                                txt = txt[0 .. 3000];
                            if (!s.title.length)
                                s.title = txt.length > 96 ? txt[0 .. 96] : txt;
                            s.messages ~= ChatMessage(s.messages.length.to!string, role, txt, s.updatedAt);
                        }
                    }
                    catch (Exception)
                    {
                    }
                }
                if (!s.title.length)
                    s.title = baseName(df.path);
                if (s.messages.length)
                    sessions ~= s;
            }
        }
        catch (Exception)
        {
        }
    }

    // 2. Cursor state.vscdb (B-tree range queries avoid full table scan on multi-GB DBs)
    if (exists(globalDb))
    {
        info.sourceCount++;
        try
        {
            auto db = SqliteDb.openForeignReadOnly(globalDb);
            scope (exit)
                db.close();
            ChatSession[string] byComposer;
            foreach (sqlQuery; [
                "SELECT key, value FROM cursorDiskKV WHERE key >= 'composerData:' AND key < 'composerData;' AND length(value) <= 65536 LIMIT 300;",
                "SELECT key, value FROM cursorDiskKV WHERE key >= 'bubbleId:' AND key < 'bubbleId;' AND length(value) <= 32768 LIMIT 1200;",
            ])
            {
                auto st = db.prepare(sqlQuery);
                scope (exit)
                    st.finalize();
                while (st.stepRow())
                {
                    auto k = st.colText(0);
                    auto v = st.colText(1);
                    if (!v.length)
                        continue;
                    try
                    {
                        auto j = parseJSON(v);
                        if (k.startsWith("composerData:"))
                        {
                            auto cid = k["composerData:".length .. $];
                            auto p = cid in byComposer;
                            if (p is null)
                            {
                                byComposer[cid] = ChatSession("cursor:" ~ cid, "cursor", "Cursor (Grok Code)", "",
                                    jsonStr(j, "name", jsonStr(j, "text", "Cursor session " ~ cid)),
                                    parseTimestampFlexible("lastUpdatedAt" in j ? j["lastUpdatedAt"] : JSONValue(0), fileEpoch(globalDb)),
                                    globalDb, null);
                            }
                        }
                        else if (k.startsWith("bubbleId:"))
                        {
                            auto rest = k["bubbleId:".length .. $];
                            const colon = rest.indexOf(':');
                            if (colon <= 0)
                                continue;
                            auto cid = rest[0 .. colon];
                            auto bid = rest[colon + 1 .. $];
                            auto txt = extractAnyText(j);
                            if (!txt.length)
                                continue;
                            if (txt.length > 3000)
                                txt = txt[0 .. 3000];
                            if (cid !in byComposer)
                                byComposer[cid] = ChatSession("cursor:" ~ cid, "cursor", "Cursor (Grok Code)", "",
                                    "Cursor " ~ cid, fileEpoch(globalDb), globalDb, null);
                            if (byComposer[cid].messages.length < 30)
                            {
                                auto role = ("type" in j && j["type"].type == JSONType.integer && j["type"].integer == 1)
                                    ? "user" : "assistant";
                                byComposer[cid].messages ~= ChatMessage(bid, role, txt,
                                    parseTimestampFlexible("createdAt" in j ? j["createdAt"] : JSONValue(0), byComposer[cid].updatedAt));
                            }
                        }
                    }
                    catch (Exception)
                    {
                    }
                }
            }
            foreach (_, ref s; byComposer)
                if (s.messages.length)
                    sessions ~= s;
        }
        catch (Exception)
        {
        }
    }
}

private void harvestGrokBot(ref ChatSession[] sessions, ref ConnectorInfo info) @trusted
{
    info.id = "grok-bot";
    info.label = "Grok Bot";
    info.category = "harness";
    auto grokDir = buildPath(homeDirPath(), ".grok");
    if (!exists(grokDir))
        return;
    info.detected = true;
    info.paths ~= grokDir;

    auto searchDb = buildPath(grokDir, "sessions", "session_search.sqlite");
    if (exists(searchDb))
    {
        info.sourceCount++;
        try
        {
            auto db = SqliteDb.openForeignReadOnly(searchDb);
            scope (exit)
                db.close();
            auto st = db.prepare("SELECT session_id, cwd, updated_at, title, content FROM session_docs ORDER BY updated_at DESC LIMIT 2000;");
            scope (exit)
                st.finalize();
            while (st.stepRow())
            {
                const sid = st.colText(0);
                const cwd = st.colText(1);
                const upd = st.colLong(2);
                const title = st.colText(3);
                const content = st.colText(4);
                const ts = upd > 10_000_000_000L ? upd / 1000 : upd;
                ChatSession s;
                s.sessionId = "grok-bot:" ~ sid;
                s.harness = "grok-bot";
                s.harnessLabel = "Grok Bot";
                s.workspace = cwd;
                s.title = title.length ? title : ("Grok Bot " ~ sid);
                s.updatedAt = ts > 0 ? ts : fileEpoch(searchDb);
                s.sourcePath = searchDb;
                if (content.length)
                    s.messages ~= ChatMessage(sid, "transcript", content, s.updatedAt);
                if (s.messages.length)
                    sessions ~= s;
            }
        }
        catch (Exception)
        {
        }
    }
}

private void harvestOpenCode(ref ChatSession[] sessions, ref ConnectorInfo info) @trusted
{
    info.id = "opencode";
    info.label = "OpenCode";
    info.category = "harness";
    auto dbPath = buildPath(homeDirPath(), ".local", "share", "opencode", "opencode.db");
    if (!exists(dbPath))
        return;
    info.detected = true;
    info.paths ~= dbPath;
    info.sourceCount++;

    try
    {
        auto db = SqliteDb.openForeignReadOnly(dbPath);
        scope (exit)
            db.close();
        ChatSession[string] mapSessions;
        foreach (tbl; ["session", "session_v2"])
        {
            try
            {
                auto st = db.prepare("SELECT id, title, directory, time_updated FROM " ~ tbl ~ " LIMIT 2000;");
                scope (exit)
                    st.finalize();
                while (st.stepRow())
                {
                    const sid = st.colText(0);
                    auto upd = st.colLong(3);
                    if (upd > 10_000_000_000L)
                        upd /= 1000;
                    mapSessions[sid] = ChatSession("opencode:" ~ sid, "opencode", "OpenCode",
                        st.colText(2), st.colText(1).length ? st.colText(1) : sid, upd > 0 ? upd : fileEpoch(dbPath), dbPath, null);
                }
                break;
            }
            catch (Exception)
            {
            }
        }
        foreach (ptbl; ["part", "session_part"])
        {
            try
            {
                auto st = db.prepare("SELECT session_id, message_id, data, time_created FROM " ~ ptbl ~ " ORDER BY time_created ASC LIMIT 8000;");
                scope (exit)
                    st.finalize();
                while (st.stepRow())
                {
                    const sid = st.colText(0);
                    auto mid = st.colText(1);
                    auto data = st.colText(2);
                    auto ts = st.colLong(3);
                    if (ts > 10_000_000_000L)
                        ts /= 1000;
                    string txt;
                    try
                    {
                        auto j = parseJSON(data);
                        txt = extractAnyText(j);
                    }
                    catch (Exception)
                    {
                        txt = data;
                    }
                    if (!txt.length)
                        continue;
                    if (sid !in mapSessions)
                        mapSessions[sid] = ChatSession("opencode:" ~ sid, "opencode", "OpenCode", "", sid, fileEpoch(dbPath), dbPath, null);
                    mapSessions[sid].messages ~= ChatMessage(mid, "message", txt, ts);
                }
                break;
            }
            catch (Exception)
            {
            }
        }
        foreach (_, ref s; mapSessions)
            if (s.messages.length)
                sessions ~= s;
    }
    catch (Exception)
    {
    }
}

private void harvestHermes(ref ChatSession[] sessions, ref ConnectorInfo info) @trusted
{
    info.id = "hermes";
    info.label = "Hermes";
    info.category = "harness";
    auto cands = existingDirs([
        buildPath(localAppDataDir(), "hermes", "state.db"),
        buildPath(homeDirPath(), ".hermes", "state.db"),
    ]);
    if (!cands.length)
        return;
    info.detected = true;
    info.paths = cands;
    auto dbPath = cands[0];
    info.sourceCount++;

    try
    {
        auto db = SqliteDb.openForeignReadOnly(dbPath);
        scope (exit)
            db.close();
        ChatSession[string] mapS;
        try
        {
            auto st = db.prepare("SELECT id, source, title, started_at FROM sessions LIMIT 2000;");
            scope (exit)
                st.finalize();
            while (st.stepRow())
            {
                const sid = st.colText(0);
                mapS[sid] = ChatSession("hermes:" ~ sid, "hermes", "Hermes", st.colText(1),
                    st.colText(2).length ? st.colText(2) : ("Hermes " ~ sid),
                    st.colLong(3) > 0 ? st.colLong(3) : fileEpoch(dbPath), dbPath, null);
            }
        }
        catch (Exception)
        {
        }
        try
        {
            auto st = db.prepare("SELECT id, session_id, role, content, timestamp FROM messages ORDER BY timestamp ASC LIMIT 8000;");
            scope (exit)
                st.finalize();
            while (st.stepRow())
            {
                const sid = st.colText(1);
                auto content = st.colText(3);
                if (!content.length)
                    continue;
                if (sid !in mapS)
                    mapS[sid] = ChatSession("hermes:" ~ sid, "hermes", "Hermes", "", sid, fileEpoch(dbPath), dbPath, null);
                mapS[sid].messages ~= ChatMessage(st.colText(0), st.colText(2), content, st.colLong(4));
            }
        }
        catch (Exception)
        {
        }
        foreach (_, ref s; mapS)
            if (s.messages.length)
                sessions ~= s;
    }
    catch (Exception)
    {
    }
}

private void harvestCodexAndClaude(ref ChatSession[] sessions, ref ConnectorInfo codexInfo, ref ConnectorInfo claudeInfo) @trusted
{
    codexInfo.id = "codex";
    codexInfo.label = "Codex CLI / Desktop";
    codexInfo.category = "harness";
    auto codexSessions = buildPath(homeDirPath(), ".codex", "sessions");
    auto codexHist = buildPath(homeDirPath(), ".codex", "history.jsonl");
    auto cp = existingDirs([codexSessions, codexHist]);
    if (cp.length)
    {
        codexInfo.detected = true;
        codexInfo.paths = cp;
        if (exists(codexSessions))
        {
            try
            {
                foreach (DirEntry e; dirEntries(codexSessions, "*.jsonl", SpanMode.depth))
                {
                    codexInfo.sourceCount++;
                    ChatSession s;
                    s.sessionId = "codex:" ~ baseName(e.name);
                    s.harness = "codex";
                    s.harnessLabel = "Codex CLI / Desktop";
                    s.sourcePath = e.name;
                    s.updatedAt = fileEpoch(e.name);
                    foreach (line; safeReadText(e.name).splitLines())
                    {
                        if (!line.strip.length)
                            continue;
                        try
                        {
                            auto j = parseJSON(line);
                            auto txt = extractAnyText(j);
                            if (txt.length)
                            {
                                if (!s.title.length)
                                    s.title = txt.length > 96 ? txt[0 .. 96] : txt;
                                s.messages ~= ChatMessage(s.messages.length.to!string, jsonStr(j, "type", "event"), txt, s.updatedAt);
                            }
                        }
                        catch (Exception)
                        {
                        }
                    }
                    if (!s.title.length)
                        s.title = baseName(e.name);
                    if (s.messages.length)
                        sessions ~= s;
                }
            }
            catch (Exception)
            {
            }
        }
    }

    claudeInfo.id = "claude";
    claudeInfo.label = "Claude Code / Desktop";
    claudeInfo.category = "harness";
    auto claudeProj = buildPath(homeDirPath(), ".claude", "projects");
    auto claudeDesk = buildPath(appDataDir(), "Claude");
    auto clp = existingDirs([claudeProj, claudeDesk]);
    if (clp.length)
    {
        claudeInfo.detected = true;
        claudeInfo.paths = clp;
        if (exists(claudeProj))
        {
            try
            {
                foreach (DirEntry e; dirEntries(claudeProj, "*.jsonl", SpanMode.depth))
                {
                    claudeInfo.sourceCount++;
                    ChatSession s;
                    s.sessionId = "claude:" ~ baseName(e.name);
                    s.harness = "claude";
                    s.harnessLabel = "Claude Code / Desktop";
                    s.sourcePath = e.name;
                    s.updatedAt = fileEpoch(e.name);
                    foreach (line; safeReadText(e.name).splitLines())
                    {
                        if (!line.strip.length)
                            continue;
                        try
                        {
                            auto j = parseJSON(line);
                            auto txt = extractAnyText(j);
                            if (txt.length)
                            {
                                if (!s.title.length)
                                    s.title = txt.length > 96 ? txt[0 .. 96] : txt;
                                s.messages ~= ChatMessage(s.messages.length.to!string, jsonStr(j, "type", "message"), txt, s.updatedAt);
                            }
                        }
                        catch (Exception)
                        {
                        }
                    }
                    if (!s.title.length)
                        s.title = baseName(e.name);
                    if (s.messages.length)
                        sessions ~= s;
                }
            }
            catch (Exception)
            {
            }
        }
    }
}

private void harvestDevCentrHarness(ref ChatSession[] sessions, ref ConnectorInfo info) @trusted
{
    info.id = "devcentr-vibrato";
    info.label = "DevCentr Vibrato / Harness";
    info.category = "harness";
    auto roots = existingDirs([
        buildPath(homeDirPath(), ".dev-center"),
        buildPath(localAppDataDir(), "DevCentr"),
    ]);
    if (!roots.length)
        return;
    info.detected = true;
    info.paths = roots;
    foreach (r; roots)
    {
        try
        {
            foreach (DirEntry e; dirEntries(r, "chat.jsonl", SpanMode.depth))
            {
                info.sourceCount++;
                ChatSession s;
                s.sessionId = "devcentr:" ~ baseName(dirName(e.name));
                s.harness = "devcentr-vibrato";
                s.harnessLabel = "DevCentr Vibrato / Harness";
                s.sourcePath = e.name;
                s.updatedAt = fileEpoch(e.name);
                foreach (line; safeReadText(e.name).splitLines())
                {
                    if (!line.strip.length)
                        continue;
                    try
                    {
                        auto j = parseJSON(line);
                        auto txt = extractAnyText(j);
                        if (txt.length)
                        {
                            if (!s.title.length)
                                s.title = txt.length > 96 ? txt[0 .. 96] : txt;
                            s.messages ~= ChatMessage(s.messages.length.to!string, jsonStr(j, "role", "message"), txt, s.updatedAt);
                        }
                    }
                    catch (Exception)
                    {
                    }
                }
                if (s.messages.length)
                    sessions ~= s;
            }
        }
        catch (Exception)
        {
        }
    }
}

private void harvestGeminiLocalAndExports(ref ChatSession[] sessions, ref ConnectorInfo info) @trusted
{
    info.id = "gemini";
    info.label = "Gemini Chat (Local & Exports)";
    info.category = "service";
    auto geminiTmp = buildPath(homeDirPath(), ".gemini", "tmp");
    auto dlDir = buildPath(homeDirPath(), "Downloads");
    info.paths = existingDirs([geminiTmp, dlDir]);
    info.detected = info.paths.length > 0;

    if (exists(geminiTmp))
    {
        try
        {
            foreach (DirEntry e; dirEntries(geminiTmp, "*.json", SpanMode.depth))
            {
                if (!e.name.canFind("chats") && !baseName(e.name).startsWith("session-"))
                    continue;
                info.sourceCount++;
                auto raw = safeReadText(e.name);
                if (!raw.length)
                    continue;
                ChatSession s;
                s.sessionId = "gemini-cli:" ~ baseName(e.name);
                s.harness = "gemini";
                s.harnessLabel = "Gemini Chat (Local & Exports)";
                s.sourcePath = e.name;
                s.updatedAt = fileEpoch(e.name);
                try
                {
                    auto j = parseJSON(raw);
                    auto txt = extractAnyText(j);
                    if (txt.length)
                    {
                        s.title = txt.length > 96 ? txt[0 .. 96] : txt;
                        s.messages ~= ChatMessage("0", "chat", txt, s.updatedAt);
                    }
                }
                catch (Exception)
                {
                }
                if (s.messages.length)
                    sessions ~= s;
            }
        }
        catch (Exception)
        {
        }
    }

    if (exists(dlDir))
    {
        try
        {
            foreach (DirEntry e; dirEntries(dlDir, "*.md", SpanMode.shallow))
            {
                auto bn = baseName(e.name);
                if (!bn.startsWith("Gemini-"))
                    continue;
                info.sourceCount++;
                auto txt = safeReadText(e.name, 4 * 1024 * 1024);
                if (!txt.length)
                    continue;
                ChatSession s;
                s.sessionId = "gemini-export:" ~ bn;
                s.harness = "gemini";
                s.harnessLabel = "Gemini Chat (Local & Exports)";
                s.title = bn;
                s.sourcePath = e.name;
                s.updatedAt = fileEpoch(e.name);
                s.messages ~= ChatMessage("0", "export", txt, s.updatedAt);
                sessions ~= s;
            }
        }
        catch (Exception)
        {
        }
    }
}

private void registerGenericHarnessAndServices(ref ChatSession[] sessions, ref ConnectorInfo[] infos) @trusted
{
    struct ProbeSpec
    {
        string id;
        string label;
        string category;
        string[] candidateDirs;
        string extGlob;
    }

    auto h = homeDirPath();
    auto appd = appDataDir();
    auto lappd = localAppDataDir();
    auto dl = buildPath(h, "Downloads");

    ProbeSpec[] specs = [
        ProbeSpec("windsurf", "Windsurf (Codeium)", "harness", [buildPath(appd, "Windsurf"), buildPath(h, ".codeium", "windsurf")], "*.jsonl"),
        ProbeSpec("cline", "Cline", "harness", [buildPath(appd, "Code", "User", "globalStorage", "saoudrizwan.claude-dev"), buildPath(appd, "Cursor", "User", "globalStorage", "saoudrizwan.claude-dev")], "*.json"),
        ProbeSpec("roo-code", "Roo Code", "harness", [buildPath(appd, "Code", "User", "globalStorage", "rooveterinaryinc.roo-cline"), buildPath(appd, "Cursor", "User", "globalStorage", "rooveterinaryinc.roo-cline")], "*.json"),
        ProbeSpec("copilot", "GitHub Copilot Chat", "harness", [buildPath(appd, "Code", "User", "globalStorage", "github.copilot-chat")], "*.json"),
        ProbeSpec("aider", "Aider", "harness", [buildPath(h, ".aider")], "*.md"),
        ProbeSpec("continue", "Continue.dev", "harness", [buildPath(h, ".continue", "sessions")], "*.json"),
        ProbeSpec("zed", "Zed AI", "harness", [buildPath(lappd, "Zed", "conversations"), buildPath(h, ".local", "share", "zed", "conversations")], "*.json"),
        ProbeSpec("goose", "Block Goose", "harness", [buildPath(h, ".config", "goose", "sessions"), buildPath(appd, "Block", "goose", "sessions")], "*.jsonl"),
        ProbeSpec("kiro", "Kiro", "harness", [buildPath(appd, "Kiro")], "*.json"),
        ProbeSpec("trae", "Trae (ByteDance)", "harness", [buildPath(appd, "Trae"), buildPath(h, ".trae")], "*.json"),
        ProbeSpec("qwen-code", "Qwen Code / Tongyi Lingma", "harness", [buildPath(h, ".qwen"), buildPath(h, ".lingma")], "*.json"),
        ProbeSpec("marscode", "MarsCode / Doubao", "harness", [buildPath(h, ".marscode"), buildPath(appd, "MarsCode")], "*.json"),
        ProbeSpec("comate", "Baidu Comate", "harness", [buildPath(h, ".comate")], "*.json"),
        ProbeSpec("deepseek-cli", "DeepSeek CLI", "harness", [buildPath(h, ".deepseek")], "*.json"),
        ProbeSpec("amp", "Sourcegraph Amp", "harness", [buildPath(lappd, "amp"), buildPath(h, ".local", "share", "amp")], "*.json"),
        ProbeSpec("t3", "T3 Code", "harness", [buildPath(h, ".t3")], "*.json"),
        ProbeSpec("pi", "Pi Coding Agent", "harness", [buildPath(h, ".pi")], "*.json"),
        ProbeSpec("chatgpt-export", "ChatGPT (Exports)", "service", [buildPath(dl, "ChatGPT"), buildPath(dl, "chatgpt-export")], "*.json"),
        ProbeSpec("claude-web-export", "Claude.ai (Exports)", "service", [buildPath(dl, "Claude"), buildPath(dl, "claude-export")], "*.json"),
        ProbeSpec("grok-web-export", "Grok.com (Exports)", "service", [buildPath(dl, "Grok")], "*.json"),
        ProbeSpec("deepseek-chat", "DeepSeek Chat (Exports)", "service", [buildPath(dl, "DeepSeek")], "*.json"),
        ProbeSpec("perplexity-export", "Perplexity (Exports)", "service", [buildPath(dl, "Perplexity")], "*.md"),
        ProbeSpec("mistral-export", "Mistral Le Chat (Exports)", "service", [buildPath(dl, "Mistral")], "*.json"),
        ProbeSpec("kimi-export", "Kimi / Moonshot (Exports)", "service", [buildPath(dl, "Kimi")], "*.json"),
        ProbeSpec("qwen-chat-export", "Qwen Chat (Exports)", "service", [buildPath(dl, "Qwen")], "*.json"),
        ProbeSpec("lm-studio", "LM Studio", "service", [buildPath(h, ".lmstudio", "conversations")], "*.json"),
        ProbeSpec("open-webui", "Open WebUI / Local", "service", [buildPath(h, ".open-webui")], "*.json"),
        ProbeSpec("jan", "Jan AI", "service", [buildPath(h, "jan", "threads")], "*.jsonl"),
    ];

    foreach (sp; specs)
    {
        ConnectorInfo ci;
        ci.id = sp.id;
        ci.label = sp.label;
        ci.category = sp.category;
        ci.paths = existingDirs(sp.candidateDirs);
        ci.detected = ci.paths.length > 0;
        foreach (d; ci.paths)
        {
            if (!isDir(d))
                continue;
            try
            {
                size_t cap;
                foreach (DirEntry f; dirEntries(d, sp.extGlob, SpanMode.depth))
                {
                    if (cap++ > 150)
                        break;
                    auto txt = safeReadText(f.name, 1024 * 1024);
                    if (!txt.length)
                        continue;
                    ci.sourceCount++;
                    ChatSession s;
                    s.sessionId = sp.id ~ ":" ~ baseName(f.name);
                    s.harness = sp.id;
                    s.harnessLabel = sp.label;
                    s.title = sp.label ~ " — " ~ baseName(f.name);
                    s.sourcePath = f.name;
                    s.updatedAt = fileEpoch(f.name);
                    s.messages ~= ChatMessage("0", "transcript", txt, s.updatedAt);
                    sessions ~= s;
                }
            }
            catch (Exception)
            {
            }
        }
        infos ~= ci;
    }

    // Also include single-file aider history if present
    auto aiderHist = buildPath(h, ".aider.chat.history.md");
    if (exists(aiderHist))
    {
        auto txt = safeReadText(aiderHist, 4 * 1024 * 1024);
        if (txt.length)
            sessions ~= ChatSession("aider:home", "aider", "Aider", h, "Aider Global History",
                fileEpoch(aiderHist), aiderHist, [ChatMessage("0", "history", txt, fileEpoch(aiderHist))]);
    }
}

HarvestResult harvestAll(string onlyHarness = "") @trusted
{
    HarvestResult res;
    ConnectorInfo ag, cur, dc, gb, oc, hm, cdx, cld, gem;

    void addIf(ref ConnectorInfo info, void delegate() dg)
    {
        dg();
        res.connectors ~= info;
    }

    if (!onlyHarness.length || onlyHarness == "antigravity")
        addIf(ag, () { harvestAntigravity(res.sessions, ag); });
    else
        res.connectors ~= ConnectorInfo("antigravity", "Antigravity", "harness");

    if (!onlyHarness.length || onlyHarness == "cursor")
        addIf(cur, () { harvestCursorAndGrokCode(res.sessions, cur); });
    else
        res.connectors ~= ConnectorInfo("cursor", "Cursor (Grok Code)", "harness");

    if (!onlyHarness.length || onlyHarness == "devcentr-vibrato")
        addIf(dc, () { harvestDevCentrHarness(res.sessions, dc); });
    else
        res.connectors ~= ConnectorInfo("devcentr-vibrato", "DevCentr Vibrato / Harness", "harness");

    if (!onlyHarness.length || onlyHarness == "grok-bot")
        addIf(gb, () { harvestGrokBot(res.sessions, gb); });
    else
        res.connectors ~= ConnectorInfo("grok-bot", "Grok Bot", "harness");

    if (!onlyHarness.length || onlyHarness == "opencode")
        addIf(oc, () { harvestOpenCode(res.sessions, oc); });
    else
        res.connectors ~= ConnectorInfo("opencode", "OpenCode", "harness");

    if (!onlyHarness.length || onlyHarness == "hermes")
        addIf(hm, () { harvestHermes(res.sessions, hm); });
    else
        res.connectors ~= ConnectorInfo("hermes", "Hermes", "harness");

    if (!onlyHarness.length || onlyHarness == "codex" || onlyHarness == "claude")
    {
        harvestCodexAndClaude(res.sessions, cdx, cld);
        res.connectors ~= cdx;
        res.connectors ~= cld;
    }

    if (!onlyHarness.length || onlyHarness == "gemini")
        addIf(gem, () { harvestGeminiLocalAndExports(res.sessions, gem); });

    if (!onlyHarness.length)
        registerGenericHarnessAndServices(res.sessions, res.connectors);

    return res;
}
