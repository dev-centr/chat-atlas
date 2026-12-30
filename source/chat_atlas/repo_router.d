/// Multi-repo chained 2-tier vector router for org-wide workspaces on disk.
///
/// Architecture:
///   Stage 1 (Coarse org/summary DB routing): `coarse_repos.hybridvs` indexes repo/subsystem
///     summaries + session rollups with `repo_id`, `target_db`, `collection`, `span_ref`, and
///     cross-repo `contract_hints`.
///   Stage 2 (Capped parallel fan-out): queries ONLY top-N matched per-repo fine vector shards
///     (`shards/<repo_slug>.hybridvs`) plus any explicitly passed `inbox_repos` concurrently.
///   Stage 3 (Coarse-to-fine deduplication & packing): merges hits by score/recency, drops
///     duplicate summary paraphrases when an overlapping fine/raw span exists, and packs one
///     compact cited bundle within `token_budget`.
module chat_atlas.repo_router;

import std.algorithm : canFind, endsWith, max, min, sort, startsWith;
import std.array : appender, join;
import std.conv : to;
import std.datetime.systime : Clock;
import std.digest.sha : sha256Of, toHexString;
import std.file : dirEntries, exists, getSize, isDir, mkdirRecurse, readText, SpanMode, timeLastModified, write;
import std.format : format;
import std.json;
import std.math : exp;
import std.parallelism : parallel;
import std.range : iota;
import std.path : baseName, buildPath, dirName, extension;
import std.string : indexOf, splitLines, strip, toLower;

import chat_atlas.connectors : chatAtlasDataDir;
import chat_atlas.embedder : EmbedDim, EmbedderConfig, embedLocalDense, embedText;
import chat_atlas.indexer : catalogDbPath, loadAtlasConfig;
import chat_atlas.sqlite_dyn : SQLITE_OPEN_READONLY, SqliteDb;
import vector_store.flat : FlatIndex, Storage;

struct RepoFileState
{
    long mtime;
    long size;
    string contentHash;
}

struct CoarseRepoEntry
{
    string repoId;
    string slug;
    string org;
    string repoPath;
    string targetDb;
    string collection; // "summary" | "code" | "docs" | "chat"
    string spanRef;
    string summary;
    string[] contractHints;
    long updatedAt;
    bool dirty;
}

struct FineChunkMeta
{
    string chunkId;
    string repoId;
    string collection; // "code" | "docs" | "chat" | "summary"
    string spanRef; // relPath:start-end or session_id
    string parentSummaryId;
    long updatedAt;
    string snippet;
}

struct RepoIndexOptions
{
    string dataDir; // Override root; defaults to `chatAtlasDataDir()`
    string org; // Optional org filter when scanning a host root
    size_t maxRepos = 64;
    bool force;
    bool includeChatCatalog = true;
}

struct RepoIndexReport
{
    string indexDir;
    size_t reposDiscovered;
    size_t reposIndexed;
    size_t reposSkippedClean;
    size_t filesIndexed;
    size_t chunksIndexed;
    size_t dirtyReposRemaining;
    string[] indexedRepoIds;
    string[] skippedRepoIds;
}

struct ChainSearchOptions
{
    string dataDir; // Override root; defaults to `chatAtlasDataDir()`
    size_t topRepos = 3; // Hard fan-out cap for semantic picks
    string[] inboxRepos; // Recently-touched / inbox-referenced repos (always included)
    size_t tokenBudget = 2000;
    size_t perRepoTopK = 12;
    bool followContracts = true;
}

struct RoutedRepo
{
    string repoId;
    string targetDb;
    double coarseScore;
    string reason; // "coarse_vector" | "inbox_ref" | "contract_hint"
    bool dirty;
    string[] contractHints;
}

struct ChainedHit
{
    string chunkId;
    string repoId;
    string collection; // "code" | "docs" | "chat" | "summary"
    string spanRef;
    string parentSummaryId;
    string coarseSummary;
    string snippet;
    double score;
    long updatedAt;
    string tier; // "fine" | "coarse"
    string whyMatched;
}

struct ChainSearchResult
{
    string query;
    RoutedRepo[] stage1Repos;
    string[] prunedRepos;
    size_t shardsQueried;
    size_t shardsSkipped;
    size_t rawHitCount;
    size_t dedupedSummariesDropped;
    size_t tokensUsedEst;
    size_t tokenBudget;
    double latencyMs;
    ChainedHit[] hits;
    string bundle;
}

string repoIndexDirPath(string dataDirOverride = "") @trusted
{
    auto root = dataDirOverride.length ? dataDirOverride : chatAtlasDataDir();
    return buildPath(root, "repo_index");
}

private string coarseReposIndexPath(string indexDir) @safe
{
    return buildPath(indexDir, "coarse_repos.hybridvs");
}

private string coarseReposMetaPath(string indexDir) @safe
{
    return buildPath(indexDir, "coarse_repos_meta.json");
}

private string repoShardsDir(string indexDir) @safe
{
    return buildPath(indexDir, "shards");
}

private string repoStateDir(string indexDir) @safe
{
    return buildPath(indexDir, "repo_state");
}

private string dirtyMarkersPath(string indexDir) @safe
{
    return buildPath(indexDir, "dirty_repos.json");
}

private string repoSlug(string repoId) @safe
{
    auto buf = appender!string;
    bool prevDash = true;
    foreach (char c; repoId)
    {
        char ch = (c >= 'A' && c <= 'Z') ? cast(char)(c + 32) : c;
        if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9'))
        {
            buf.put(ch);
            prevDash = false;
        }
        else if (!prevDash)
        {
            buf.put('-');
            prevDash = true;
        }
    }
    auto s = buf.data;
    while (s.length && s[$ - 1] == '-')
        s = s[0 .. $ - 1];
    return s.length ? s : "repo";
}

private string sha16(const(char)[] s) @trusted
{
    auto hex = sha256Of(s).toHexString().idup;
    return hex.length >= 16 ? hex[0 .. 16].toLower() : hex.toLower();
}

private string compactSnippet(const(char)[] text, size_t maxLen = 320) @safe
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
    return buf.data.strip;
}

private bool isRepoMarkerDir(string dir) @trusted
{
    foreach (marker; [".git", "dub.sdl", "dub.json", "package.json", "Cargo.toml", "pyproject.toml", "go.mod"])
        if (exists(buildPath(dir, marker)))
            return true;
    return false;
}

private bool isSkippedDirName(string name) @safe
{
    switch (name.toLower())
    {
    case ".git":
    case ".dub":
    case "node_modules":
    case "target":
    case "build":
    case "dist":
    case ".worktrees":
    case ".forks":
    case ".next":
    case ".cache":
    case "__pycache__":
        return true;
    default:
        return false;
    }
}

private string collectionForExt(string ext) @safe
{
    switch (ext.toLower())
    {
    case ".md":
    case ".adoc":
    case ".txt":
        return "docs";
    case ".d":
    case ".ts":
    case ".tsx":
    case ".js":
    case ".jsx":
    case ".rs":
    case ".go":
    case ".py":
    case ".proto":
    case ".sql":
    case ".sdl":
    case ".kdl":
    case ".json":
    case ".json5":
    case ".toml":
    case ".yml":
    case ".yaml":
    case ".css":
    case ".html":
        return "code";
    default:
        return "";
    }
}

private string[] extractContractHints(const(char)[] text, string selfRepoId) @safe
{
    string[] hints;
    bool[string] seen;
    void add(const(char)[] h)
    {
        auto s = h.strip.idup;
        if (!s.length || s.length > 96 || s == selfRepoId || s in seen)
            return;
        seen[s] = true;
        hints ~= s;
    }

    foreach (rawLine; text.splitLines())
    {
        auto line = rawLine.strip;
        if (!line.length)
            continue;
        auto low = line.toLower();
        // D / Node / Rust / GitHub cross-repo contracts
        if (low.startsWith("dependency ") || low.startsWith("import ") || low.canFind("github.com/")
            || low.canFind(`\\.\pipe\`) || low.startsWith("service ") || low.startsWith("interface "))
        {
            if (line.canFind("github.com/"))
            {
                auto p = line.indexOf("github.com/");
                auto tail = line[p + "github.com/".length .. $];
                size_t end = 0;
                while (end < tail.length && tail[end] != '"' && tail[end] != '\'' && tail[end] != ' '
                        && tail[end] != ')' && tail[end] != ',' && tail[end] != ';')
                    end++;
                auto slug = tail[0 .. end];
                if (slug.endsWith(".git"))
                    slug = slug[0 .. $ - 4];
                if (slug.canFind('/'))
                    add(slug);
            }
            if (line.canFind(`\\.\pipe\`))
            {
                auto p = line.indexOf(`\\.\pipe\`);
                auto tail = line[p .. $];
                size_t end = 0;
                while (end < tail.length && tail[end] != '"' && tail[end] != '`' && tail[end] != ' ')
                    end++;
                add(tail[0 .. end]);
            }
            if (low.startsWith("dependency \""))
            {
                auto q1 = line.indexOf('"');
                auto q2 = line.indexOf('"', q1 + 1);
                if (q2 > q1 + 1)
                    add("dep:" ~ line[q1 + 1 .. q2]);
            }
        }
        if (hints.length >= 20)
            break;
    }
    return hints;
}

private void discoverRepos(string rootDir, string orgFilter, size_t maxRepos,
    ref string[] repoPaths, ref string[] repoIds, ref string[] repoOrgs) @trusted
{
    if (!exists(rootDir) || !isDir(rootDir))
        return;

    auto rootBase = baseName(rootDir);
    // Case 1: rootDir itself is a repo
    if (isRepoMarkerDir(rootDir))
    {
        auto parentOrg = orgFilter.length ? orgFilter : baseName(dirName(rootDir));
        repoPaths ~= rootDir;
        repoIds ~= parentOrg ~ "/" ~ rootBase;
        repoOrgs ~= parentOrg;
        return;
    }

    try
    {
        foreach (de; dirEntries(rootDir, SpanMode.shallow))
        {
            if (repoPaths.length >= maxRepos)
                break;
            if (!de.isDir)
                continue;
            auto name = baseName(de.name);
            if (isSkippedDirName(name))
                continue;

            if (isRepoMarkerDir(de.name))
            {
                auto orgName = orgFilter.length ? orgFilter : rootBase;
                repoPaths ~= de.name;
                repoIds ~= orgName ~ "/" ~ name;
                repoOrgs ~= orgName;
            }
            else if (!orgFilter.length || name.toLower() == orgFilter.toLower())
            {
                // Treat subdirectory as org folder (e.g. Z:\code\github.com\<org>\<repo>)
                try
                {
                    foreach (sub; dirEntries(de.name, SpanMode.shallow))
                    {
                        if (repoPaths.length >= maxRepos)
                            break;
                        if (!sub.isDir)
                            continue;
                        auto rname = baseName(sub.name);
                        if (isSkippedDirName(rname))
                            continue;
                        if (isRepoMarkerDir(sub.name))
                        {
                            repoPaths ~= sub.name;
                            repoIds ~= name ~ "/" ~ rname;
                            repoOrgs ~= name;
                        }
                    }
                }
                catch (Exception)
                {
                }
            }
        }
    }
    catch (Exception)
    {
    }
}

private void collectRepoFiles(string repoPath, string relPrefix, size_t depth, ref string[] outRelPaths) @trusted
{
    if (depth > 6 || outRelPaths.length >= 250)
        return;
    try
    {
        foreach (de; dirEntries(repoPath, SpanMode.shallow))
        {
            if (outRelPaths.length >= 250)
                break;
            auto name = baseName(de.name);
            if (de.isDir)
            {
                if (!isSkippedDirName(name))
                    collectRepoFiles(de.name, relPrefix.length ? relPrefix ~ "/" ~ name : name, depth + 1, outRelPaths);
                continue;
            }
            auto col = collectionForExt(extension(name));
            if (!col.length)
                continue;
            try
            {
                if (getSize(de.name) > 256 * 1024)
                    continue;
            }
            catch (Exception)
            {
                continue;
            }
            outRelPaths ~= relPrefix.length ? relPrefix ~ "/" ~ name : name;
        }
    }
    catch (Exception)
    {
    }
}

private RepoFileState[string] loadRepoState(string statePath) @trusted
{
    RepoFileState[string] st;
    if (!exists(statePath))
        return st;
    try
    {
        auto j = parseJSON(readText(statePath));
        if (j.type != JSONType.object)
            return st;
        foreach (k, v; j.object)
        {
            if (v.type != JSONType.object)
                continue;
            RepoFileState fs;
            if ("mtime" in v && v["mtime"].type == JSONType.integer) fs.mtime = v["mtime"].integer;
            if ("size" in v && v["size"].type == JSONType.integer) fs.size = v["size"].integer;
            if ("hash" in v && v["hash"].type == JSONType.string) fs.contentHash = v["hash"].str;
            st[k] = fs;
        }
    }
    catch (Exception)
    {
    }
    return st;
}

private void saveRepoState(string statePath, const(RepoFileState[string]) st) @trusted
{
    JSONValue j = JSONValue.emptyObject;
    foreach (k, ref v; st)
    {
        JSONValue fv;
        fv["mtime"] = v.mtime;
        fv["size"] = v.size;
        fv["hash"] = v.contentHash;
        j[k] = fv;
    }
    write(statePath, j.toString());
}

private bool[string] loadDirtySet(string indexDir) @trusted
{
    bool[string] d;
    auto p = dirtyMarkersPath(indexDir);
    if (!exists(p))
        return d;
    try
    {
        auto j = parseJSON(readText(p));
        if (j.type == JSONType.array)
            foreach (el; j.array)
                if (el.type == JSONType.string)
                    d[el.str] = true;
    }
    catch (Exception)
    {
    }
    return d;
}

private void saveDirtySet(string indexDir, const(bool[string]) d) @trusted
{
    if (!exists(indexDir))
        mkdirRecurse(indexDir);
    JSONValue arr = JSONValue.emptyArray;
    foreach (k, v; d)
        if (v)
            arr.array ~= JSONValue(k);
    write(dirtyMarkersPath(indexDir), arr.toString());
}

/// Mark a repo dirty (e.g. from a file watcher or mailbox delta hook) so the next
/// `indexOrgWorkspace` pass re-indexes it and `chainSearch` surfaces its dirty status.
void markRepoDirty(string repoId, string dataDirOverride = "") @trusted
{
    auto indexDir = repoIndexDirPath(dataDirOverride);
    auto d = loadDirtySet(indexDir);
    d[repoId] = true;
    saveDirtySet(indexDir, d);

    // Also update coarse_repos_meta.json flag in place if present
    auto mp = coarseReposMetaPath(indexDir);
    if (exists(mp))
    {
        try
        {
            auto arr = parseJSON(readText(mp));
            if (arr.type == JSONType.array)
            {
                bool touched;
                foreach (ref el; arr.array)
                {
                    if (el.type == JSONType.object && "repo_id" in el && el["repo_id"].str == repoId)
                    {
                        el["dirty"] = true;
                        touched = true;
                    }
                }
                if (touched)
                    write(mp, arr.toPrettyString());
            }
        }
        catch (Exception)
        {
        }
    }
}

private string[] chunkTextLines(const(char)[] text, size_t maxChars = 1100, out size_t[] startLines, out size_t[] endLines) @safe
{
    string[] chunks;
    auto lines = text.splitLines();
    if (!lines.length)
        return null;
    auto buf = appender!string;
    size_t sLine = 1;
    foreach (idx, ln; lines)
    {
        if (buf.data.length && buf.data.length + ln.length + 1 > maxChars)
        {
            chunks ~= buf.data;
            startLines ~= sLine;
            endLines ~= idx;
            buf = appender!string;
            sLine = idx + 1;
        }
        if (buf.data.length)
            buf.put('\n');
        buf.put(ln);
    }
    if (buf.data.length)
    {
        chunks ~= buf.data;
        startLines ~= sLine;
        endLines ~= lines.length;
    }
    return chunks;
}

/// Incrementally index an org/multi-repo workspace into:
///   - `coarse_repos.hybridvs` + `coarse_repos_meta.json` (Stage 1 router)
///   - `shards/<repo_slug>.hybridvs` + `<repo_slug>_meta.json` (Stage 2 fine shards)
RepoIndexReport indexOrgWorkspace(string rootDir, RepoIndexOptions opts = RepoIndexOptions.init) @trusted
{
    auto indexDir = repoIndexDirPath(opts.dataDir);
    auto shardsDir = repoShardsDir(indexDir);
    auto stDir = repoStateDir(indexDir);
    mkdirRecurse(shardsDir);
    mkdirRecurse(stDir);

    auto cfg = loadAtlasConfig();
    auto dirtySet = loadDirtySet(indexDir);

    // Load prior coarse metadata so untouched repos retain their Stage 1 summary entries
    CoarseRepoEntry[string] priorCoarse;
    if (!opts.force && exists(coarseReposMetaPath(indexDir)))
    {
        try
        {
            auto arr = parseJSON(readText(coarseReposMetaPath(indexDir)));
            if (arr.type == JSONType.array)
                foreach (el; arr.array)
                {
                    auto ce = coarseFromJson(el);
                    if (ce.repoId.length)
                        priorCoarse[ce.repoId] = ce;
                }
        }
        catch (Exception)
        {
        }
    }

    string[] repoPaths, repoIds, repoOrgs;
    discoverRepos(rootDir, opts.org, opts.maxRepos > 0 ? opts.maxRepos : 64, repoPaths, repoIds, repoOrgs);

    RepoIndexReport rep;
    rep.indexDir = indexDir;
    rep.reposDiscovered = repoPaths.length;

    // Optional chat session rollups keyed by trailing repo name
    struct ChatRollup
    {
        string sessionId;
        string title;
        string snippet;
        long updatedAt;
    }

    ChatRollup[][string] chatByRepo;
    if (opts.includeChatCatalog)
    {
        auto dbp = opts.dataDir.length ? buildPath(opts.dataDir, "catalog.sqlite") : catalogDbPath();
        if (exists(dbp))
        {
            try
            {
                auto db = new SqliteDb(dbp, SQLITE_OPEN_READONLY);
                scope (exit)
                    db.close();
                auto st = db.prepare("SELECT session_id, workspace, title, l1_summary, updated_at FROM sessions ORDER BY updated_at DESC LIMIT 400;");
                scope (exit)
                    st.finalize();
                while (st.stepRow())
                {
                    auto ws = st.colText(1).toLower();
                    if (!ws.length)
                        continue;
                    auto key = baseName(ws);
                    chatByRepo[key] ~= ChatRollup(st.colText(0), st.colText(2), st.colText(3), st.colLong(4));
                }
            }
            catch (Exception)
            {
            }
        }
    }

    CoarseRepoEntry[] finalCoarse;
    foreach (ri, rpath; repoPaths)
    {
        auto rid = repoIds[ri];
        auto orgName = repoOrgs[ri];
        auto slug = repoSlug(rid);
        auto shardPath = buildPath(shardsDir, slug ~ ".hybridvs");
        auto shardMetaPath = buildPath(shardsDir, slug ~ "_meta.json");
        auto statePath = buildPath(stDir, slug ~ ".json");

        string[] relFiles;
        collectRepoFiles(rpath, "", 0, relFiles);
        relFiles.sort();

        auto oldState = opts.force ? (RepoFileState[string]).init : loadRepoState(statePath);
        RepoFileState[string] newState;
        bool changed = opts.force || !exists(shardPath) || !exists(shardMetaPath) || (rid in dirtySet);
        if (oldState.length != relFiles.length)
            changed = true;

        long latestMtime = 0;
        string[string] loadedTexts;
        foreach (rel; relFiles)
        {
            auto abs = buildPath(rpath, rel);
            long mt = 0, sz = 0;
            try
            {
                mt = timeLastModified(abs).toUnixTime!long();
                sz = cast(long) getSize(abs);
            }
            catch (Exception)
            {
                continue;
            }
            latestMtime = max(latestMtime, mt);
            auto prev = rel in oldState;
            if (prev !is null && prev.mtime == mt && prev.size == sz && !opts.force)
            {
                newState[rel] = *prev;
            }
            else
            {
                string txt;
                try
                {
                    txt = readText(abs);
                }
                catch (Exception)
                {
                    continue;
                }
                auto hsh = sha16(txt);
                newState[rel] = RepoFileState(mt, sz, hsh);
                loadedTexts[rel] = txt;
                if (prev is null || prev.contentHash != hsh)
                    changed = true;
            }
        }

        if (!changed)
        {
            if (auto pc = rid in priorCoarse)
            {
                auto ce = *pc;
                ce.dirty = false;
                finalCoarse ~= ce;
                rep.reposSkippedClean++;
                rep.skippedRepoIds ~= rid;
                continue;
            }
        }

        // Re-index this repo's fine shard
        auto fineIdx = FlatIndex(EmbedDim, Storage.sq8);
        JSONValue fineMeta = JSONValue.emptyArray;
        string[] allHints;
        bool[string] seenHint;
        auto sumBuf = appender!string;
        sumBuf.put("repo: " ~ rid);
        string primarySpan = "README";
        bool gotReadme;

        foreach (rel; relFiles)
        {
            auto abs = buildPath(rpath, rel);
            string txt;
            if (auto lt = rel in loadedTexts)
                txt = *lt;
            else
            {
                try
                {
                    txt = readText(abs);
                }
                catch (Exception)
                {
                    continue;
                }
            }
            rep.filesIndexed++;
            auto col = collectionForExt(extension(rel));
            foreach (h; extractContractHints(txt, rid))
                if (h !in seenHint && allHints.length < 24)
                {
                    seenHint[h] = true;
                    allHints ~= h;
                }

            if (!gotReadme && (rel.toLower().startsWith("readme") || rel.toLower().startsWith("dub.sdl")
                    || rel.toLower().startsWith("package.json") || rel.toLower().startsWith("cargo.toml")))
            {
                primarySpan = rel;
                if (rel.toLower().startsWith("readme"))
                    gotReadme = true;
                sumBuf.put(" | " ~ rel ~ ": " ~ compactSnippet(txt, 260));
            }
            else if (sumBuf.data.length < 700)
            {
                sumBuf.put(" | " ~ rel);
            }

            size_t[] sl, el;
            auto chunks = chunkTextLines(txt, 1100, sl, el);
            const capChunks = min(chunks.length, cast(size_t) 12);
            auto fState = rel in newState;
            const mts = fState !is null ? fState.mtime : latestMtime;
            foreach (ci; 0 .. capChunks)
            {
                auto spanRef = rel ~ ":" ~ sl[ci].to!string ~ "-" ~ el[ci].to!string;
                auto cid = slug ~ ":" ~ sha16(spanRef ~ ":" ~ chunks[ci]);
                auto vec = embedText(rid ~ " " ~ rel ~ " " ~ chunks[ci], cfg.embedder);
                fineIdx.add(vec);
                JSONValue fm;
                fm["chunk_id"] = cid;
                fm["repo_id"] = rid;
                fm["collection"] = col;
                fm["span_ref"] = spanRef;
                fm["parent_summary_id"] = "summary:" ~ slug;
                fm["updated_at"] = mts;
                fm["snippet"] = compactSnippet(chunks[ci], 340);
                fineMeta.array ~= fm;
                rep.chunksIndexed++;
            }
        }

        // Attach matching chat rollups to this repo shard as `collection: "chat"`
        auto rNameLow = baseName(rpath).toLower();
        if (auto rolls = rNameLow in chatByRepo)
        {
            foreach (cr; (*rolls)[0 .. min(rolls.length, cast(size_t) 10)])
            {
                auto cid = slug ~ ":chat:" ~ sha16(cr.sessionId);
                fineIdx.add(embedText(rid ~ " " ~ cr.title ~ " " ~ cr.snippet, cfg.embedder));
                JSONValue fm;
                fm["chunk_id"] = cid;
                fm["repo_id"] = rid;
                fm["collection"] = "chat";
                fm["span_ref"] = "session:" ~ cr.sessionId;
                fm["parent_summary_id"] = "summary:" ~ slug;
                fm["updated_at"] = cr.updatedAt;
                fm["snippet"] = compactSnippet(cr.title ~ " — " ~ cr.snippet, 300);
                fineMeta.array ~= fm;
                rep.chunksIndexed++;
                if (sumBuf.data.length < 950)
                    sumBuf.put(" | chat: " ~ compactSnippet(cr.title, 80));
            }
        }

        if (allHints.length)
            sumBuf.put(" | contracts: " ~ allHints.join(", "));

        fineIdx.save(shardPath);
        write(shardMetaPath, fineMeta.toString());
        saveRepoState(statePath, newState);
        dirtySet.remove(rid);

        CoarseRepoEntry ce;
        ce.repoId = rid;
        ce.slug = slug;
        ce.org = orgName;
        ce.repoPath = rpath;
        ce.targetDb = shardPath;
        ce.collection = "summary";
        ce.spanRef = primarySpan;
        ce.summary = sumBuf.data;
        ce.contractHints = allHints;
        ce.updatedAt = latestMtime > 0 ? latestMtime : Clock.currTime.toUnixTime!long();
        ce.dirty = false;
        finalCoarse ~= ce;

        rep.reposIndexed++;
        rep.indexedRepoIds ~= rid;
    }

    // Build Stage 1 coarse index across all active repos
    auto coarseIdx = FlatIndex(EmbedDim, Storage.sq8);
    JSONValue coarseMeta = JSONValue.emptyArray;
    foreach (ref ce; finalCoarse)
    {
        coarseIdx.add(embedText(ce.repoId ~ " " ~ ce.summary ~ " " ~ ce.contractHints.join(" "), cfg.embedder));
        coarseMeta.array ~= coarseToJson(ce);
    }
    coarseIdx.save(coarseReposIndexPath(indexDir));
    write(coarseReposMetaPath(indexDir), coarseMeta.toPrettyString());
    saveDirtySet(indexDir, dirtySet);
    rep.dirtyReposRemaining = dirtySet.length;
    return rep;
}

private string[] normTokens(const(char)[] text) @safe
{
    string[] out_;
    bool[string] seen;
    char[64] buf = void;
    size_t len;
    void flush()
    {
        if (len >= 3)
        {
            auto t = buf[0 .. len].idup;
            if (t !in seen)
            {
                seen[t] = true;
                out_ ~= t;
            }
        }
        len = 0;
    }

    foreach (char raw; text)
    {
        char ch = (raw >= 'A' && raw <= 'Z') ? cast(char)(raw + 32) : raw;
        if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_')
        {
            if (len < buf.length)
                buf[len++] = ch;
        }
        else
            flush();
    }
    flush();
    return out_;
}

private double tokenJaccard(const(string)[] a, const(string)[] b) @safe
{
    if (!a.length || !b.length)
        return 0.0;
    bool[string] sb;
    foreach (t; b)
        sb[t] = true;
    size_t inter;
    foreach (t; a)
        if (t in sb)
            inter++;
    const un = a.length + b.length - inter;
    return un > 0 ? cast(double) inter / cast(double) un : 0.0;
}

private bool spanOverlaps(string a, string b) @safe
{
    if (!a.length || !b.length)
        return false;
    if (a == b)
        return true;
    // Compare file base before `:line`
    auto ca = a.indexOf(':');
    auto cb = b.indexOf(':');
    auto fa = ca >= 0 ? a[0 .. ca] : a;
    auto fb = cb >= 0 ? b[0 .. cb] : b;
    return fa.length && fa == fb && (ca < 0 || cb < 0);
}

/// Execute automated 3-stage chained 2-tier retrieval:
///   Stage 1: Route through `coarse_repos.hybridvs` + `inboxRepos` + contract hints.
///   Stage 2: Parallel fan-out ONLY into selected `<repo_slug>.hybridvs` shards (hard-capped).
///   Stage 3: Merge, deduplicate overlapping summary paraphrases so exact fine spans win, pack within budget.
ChainSearchResult chainSearch(string query, ChainSearchOptions opts = ChainSearchOptions.init) @trusted
{
    import std.datetime.stopwatch : AutoStart, StopWatch;

    auto sw = StopWatch(AutoStart.yes);
    ChainSearchResult res;
    res.query = query;
    res.tokenBudget = opts.tokenBudget > 0 ? opts.tokenBudget : 2000;
    auto indexDir = repoIndexDirPath(opts.dataDir);
    if (!exists(coarseReposIndexPath(indexDir)) || !exists(coarseReposMetaPath(indexDir)))
        return res;

    auto cfg = loadAtlasConfig();
    auto qvec = embedText(query, cfg.embedder);
    auto qlow = query.toLower();
    auto qtoks = normTokens(query);
    auto nowEpoch = Clock.currTime.toUnixTime!long();

    auto coarseIdx = FlatIndex.load(coarseReposIndexPath(indexDir));
    auto coarseArr = parseJSON(readText(coarseReposMetaPath(indexDir)));
    if (coarseArr.type != JSONType.array || coarseIdx.count == 0)
        return res;

    CoarseRepoEntry[] entries;
    CoarseRepoEntry[string] entryById;
    foreach (el; coarseArr.array)
    {
        auto ce = coarseFromJson(el);
        entries ~= ce;
        entryById[ce.repoId] = ce;
    }

    // ---- Stage 1: Coarse routing ----
    auto topN = opts.topRepos > 0 ? opts.topRepos : 3;
    auto coarseHits = coarseIdx.searchTopK(qvec, coarseIdx.count);

    struct RankedRepo
    {
        CoarseRepoEntry entry;
        double score;
    }

    RankedRepo[] ranked;
    foreach (ch; coarseHits)
    {
        if (ch.index >= entries.length)
            continue;
        auto ce = entries[ch.index];
        double sc = cast(double) ch.score;
        auto sumLow = (ce.repoId ~ " " ~ ce.summary).toLower();
        foreach (t; qtoks)
            if (sumLow.canFind(t))
                sc += 0.08;
        foreach (h; ce.contractHints)
            if (h.length >= 4 && qlow.canFind(h.toLower()))
                sc += 0.14;
        ranked ~= RankedRepo(ce, sc);
    }
    ranked.sort!((a, b) => a.score > b.score || (a.score == b.score && a.entry.repoId < b.entry.repoId));

    RoutedRepo[] selected;
    bool[string] selectedSet;

    // Semantic top-N (hard fan-out cap!)
    foreach (ref rr; ranked)
    {
        if (selected.length >= topN)
            break;
        selectedSet[rr.entry.repoId] = true;
        selected ~= RoutedRepo(rr.entry.repoId, rr.entry.targetDb, rr.score, "coarse_vector", rr.entry.dirty, rr.entry.contractHints);
    }

    // Explicitly passed inbox-referenced / recently-touched repos ALWAYS included
    foreach (iref; opts.inboxRepos)
    {
        auto trimmed = iref.strip;
        if (!trimmed.length)
            continue;
        if (trimmed in selectedSet)
            continue;
        if (auto cep = trimmed in entryById)
        {
            selectedSet[trimmed] = true;
            selected ~= RoutedRepo(cep.repoId, cep.targetDb, 1.0, "inbox_ref", cep.dirty, cep.contractHints);
        }
        else
        {
            // Match by short repo name suffix if org wasn't passed
            foreach (ref ce; entries)
                if (ce.repoId.toLower().endsWith("/" ~ trimmed.toLower()) && !(ce.repoId in selectedSet))
                {
                    selectedSet[ce.repoId] = true;
                    selected ~= RoutedRepo(ce.repoId, ce.targetDb, 1.0, "inbox_ref", ce.dirty, ce.contractHints);
                    break;
                }
        }
    }

    // Record pruned repos so callers see what was skipped cleanly
    foreach (ref rr; ranked)
        if (!(rr.entry.repoId in selectedSet))
            res.prunedRepos ~= rr.entry.repoId;

    res.stage1Repos = selected;
    res.shardsQueried = selected.length;
    res.shardsSkipped = res.prunedRepos.length;

    // ---- Stage 2: Capped parallel fan-out into selected per-repo fine shards ----
    auto shardOutputs = new ChainedHit[][selected.length];
    auto perK = opts.perRepoTopK > 0 ? opts.perRepoTopK : 12;

    if (selected.length > 1)
    {
        // Each worker writes exclusively to its own `shardOutputs[i]` slot with local reads.
        foreach (i; parallel(iota(selected.length)))
            shardOutputs[i] = queryOneShard(selected[i], entryById.get(selected[i].repoId, CoarseRepoEntry.init),
                qvec, qtoks, perK, nowEpoch);
    }
    else if (selected.length == 1)
    {
        shardOutputs[0] = queryOneShard(selected[0], entryById.get(selected[0].repoId, CoarseRepoEntry.init),
            qvec, qtoks, perK, nowEpoch);
    }

    // ---- Stage 3: Merge, deduplicate overlapping summary/raw spans, pack budget ----
    ChainedHit[] merged;
    foreach (ref rr; selected)
    {
        auto ce = entryById.get(rr.repoId, CoarseRepoEntry.init);
        merged ~= ChainedHit(
            "summary:" ~ ce.slug,
            rr.repoId,
            "summary",
            ce.spanRef,
            "",
            ce.summary,
            ce.summary,
            rr.coarseScore * 0.85,
            ce.updatedAt,
            "coarse",
            "stage1:" ~ rr.reason
        );
    }
    foreach (so; shardOutputs)
        merged ~= so;
    res.rawHitCount = merged.length;

    // Sort: higher score first; on close ties, prefer fine/raw spans over coarse summaries!
    merged.sort!((a, b) {
        if (a.tier != b.tier && (a.score - b.score < 0.08 && b.score - a.score < 0.08))
            return a.tier == "fine";
        if (a.score != b.score)
            return a.score > b.score;
        return a.updatedAt > b.updatedAt;
    });

    // Deduplicate: keep fine/raw hits; suppress coarse/summary paraphrases that overlap an already-kept fine hit
    // or another summary covering the same repo/span/tokens so 4 paraphrases never crowd out exact raw spans!
    ChainedHit[] kept;
    string[][] keptToks;
    foreach (ref h; merged)
    {
        auto htoks = normTokens(h.snippet);
        bool drop;
        foreach (ki, ref existing; kept)
        {
            const sameRepo = existing.repoId == h.repoId;
            if (!sameRepo)
                continue;
            const ovSpan = spanOverlaps(existing.spanRef, h.spanRef);
            const jac = tokenJaccard(keptToks[ki], htoks);

            if (h.tier == "coarse" && existing.tier == "fine")
            {
                // Fine/raw span already covers this repo; drop duplicate summary paraphrase
                drop = true;
                res.dedupedSummariesDropped++;
                break;
            }
            if (h.tier == "coarse" && existing.tier == "coarse" && (ovSpan || jac >= 0.45))
            {
                drop = true;
                res.dedupedSummariesDropped++;
                break;
            }
            if (h.tier == "fine" && existing.tier == "coarse")
            {
                // Replace coarse summary with exact fine span (preserve coarseSummary pointer)
                h.coarseSummary = existing.snippet;
                existing = h;
                keptToks[ki] = htoks;
                res.dedupedSummariesDropped++;
                drop = true;
                break;
            }
            if (h.tier == "fine" && existing.tier == "fine" && ovSpan && jac >= 0.65)
            {
                drop = true;
                break;
            }
        }
        if (!drop)
        {
            kept ~= h;
            keptToks ~= htoks;
        }
    }

    // Also allow distinct fine hits even after dropping duplicate summaries; pack strictly to tokenBudget
    auto bundle = appender!string;
    bundle.put("# Chained Search: " ~ query ~ "\n");
    bundle.put("Routed repos (" ~ res.stage1Repos.length.to!string ~ "/"
        ~ (res.stage1Repos.length + res.prunedRepos.length).to!string ~ "): ");
    string[] rLabels;
    foreach (ref rr; res.stage1Repos)
        rLabels ~= rr.repoId ~ " [" ~ rr.reason ~ (rr.dirty ? ",dirty" : "") ~ "]";
    bundle.put(rLabels.join(", ") ~ "\n");

    size_t usedChars = bundle.data.length;
    const budgetChars = res.tokenBudget * 4;
    foreach (ref h; kept)
    {
        auto entryTxt = format("\n- [%s | %s | %.3f] %s (%s)\n  %s\n",
            h.repoId, h.collection, h.score, h.spanRef, h.tier, h.snippet);
        if (res.hits.length > 0 && usedChars + entryTxt.length > budgetChars)
            continue;
        bundle.put(entryTxt);
        usedChars += entryTxt.length;
        res.hits ~= h;
    }

    res.tokensUsedEst = (usedChars + 3) / 4;
    res.bundle = bundle.data;
    res.latencyMs = cast(double) sw.peek().total!"usecs" / 1000.0;
    return res;
}

private ChainedHit[] queryOneShard(const RoutedRepo rr, const CoarseRepoEntry ce,
    const(float)[] qvec, const(string)[] qtoks, size_t perK, long nowEpoch) @trusted
{
    ChainedHit[] hits;
    auto sp = rr.targetDb;
    if (!sp.length || !exists(sp))
        return hits;
    auto metaPath = sp[0 .. $ - ".hybridvs".length] ~ "_meta.json";
    if (!exists(metaPath))
        return hits;

    try
    {
        auto idx = FlatIndex.load(sp);
        auto arr = parseJSON(readText(metaPath));
        if (arr.type != JSONType.array || idx.count == 0)
            return hits;
        auto fhits = idx.searchTopK(qvec, min(idx.count, perK));
        foreach (fh; fhits)
        {
            if (fh.index >= arr.array.length)
                continue;
            auto fm = arr.array[fh.index];
            auto snip = ("snippet" in fm && fm["snippet"].type == JSONType.string) ? fm["snippet"].str : "";
            auto spanRef = ("span_ref" in fm && fm["span_ref"].type == JSONType.string) ? fm["span_ref"].str : "";
            auto col = ("collection" in fm && fm["collection"].type == JSONType.string) ? fm["collection"].str : "code";
            auto cid = ("chunk_id" in fm && fm["chunk_id"].type == JSONType.string) ? fm["chunk_id"].str : "";
            auto psid = ("parent_summary_id" in fm && fm["parent_summary_id"].type == JSONType.string) ? fm["parent_summary_id"].str : "";
            auto upd = ("updated_at" in fm && fm["updated_at"].type == JSONType.integer) ? fm["updated_at"].integer : 0L;

            auto low = (spanRef ~ " " ~ snip).toLower();
            size_t matched;
            foreach (t; qtoks)
                if (low.canFind(t))
                    matched++;
            const lex = qtoks.length ? 0.25 * (cast(double) matched / cast(double) qtoks.length) : 0.0;
            const ageDays = upd > 0 ? max(0.0, cast(double)(nowEpoch - upd) / 86_400.0) : 30.0;
            const recBoost = 1.0 + 0.15 * exp(-ageDays / 21.0);
            const score = (cast(double) fh.score + lex) * recBoost;
            hits ~= ChainedHit(cid, rr.repoId, col, spanRef, psid, ce.summary, snip, score, upd, "fine",
                "stage2:" ~ col ~ (matched ? "+lex" : ""));
        }
    }
    catch (Exception)
    {
    }
    return hits;
}

// ---------------------------------------------------------------------------
// JSON codecs
// ---------------------------------------------------------------------------

private JSONValue coarseToJson(const ref CoarseRepoEntry e) @safe
{
    JSONValue j;
    j["repo_id"] = e.repoId;
    j["slug"] = e.slug;
    j["org"] = e.org;
    j["repo_path"] = e.repoPath;
    j["target_db"] = e.targetDb;
    j["collection"] = e.collection;
    j["span_ref"] = e.spanRef;
    j["summary"] = e.summary;
    JSONValue[] hs;
    foreach (h; e.contractHints)
        hs ~= JSONValue(h);
    j["contract_hints"] = hs;
    j["updated_at"] = e.updatedAt;
    j["dirty"] = e.dirty;
    return j;
}

private CoarseRepoEntry coarseFromJson(JSONValue j) @trusted
{
    CoarseRepoEntry e;
    if (j.type != JSONType.object)
        return e;
    if ("repo_id" in j && j["repo_id"].type == JSONType.string) e.repoId = j["repo_id"].str;
    if ("slug" in j && j["slug"].type == JSONType.string) e.slug = j["slug"].str;
    if ("org" in j && j["org"].type == JSONType.string) e.org = j["org"].str;
    if ("repo_path" in j && j["repo_path"].type == JSONType.string) e.repoPath = j["repo_path"].str;
    if ("target_db" in j && j["target_db"].type == JSONType.string) e.targetDb = j["target_db"].str;
    if ("collection" in j && j["collection"].type == JSONType.string) e.collection = j["collection"].str;
    if ("span_ref" in j && j["span_ref"].type == JSONType.string) e.spanRef = j["span_ref"].str;
    if ("summary" in j && j["summary"].type == JSONType.string) e.summary = j["summary"].str;
    if ("contract_hints" in j && j["contract_hints"].type == JSONType.array)
        foreach (h; j["contract_hints"].array)
            if (h.type == JSONType.string)
                e.contractHints ~= h.str;
    if ("updated_at" in j && j["updated_at"].type == JSONType.integer) e.updatedAt = j["updated_at"].integer;
    if ("dirty" in j && (j["dirty"].type == JSONType.true_ || j["dirty"].type == JSONType.false_))
        e.dirty = j["dirty"].boolean;
    return e;
}

JSONValue repoIndexReportToJson(const ref RepoIndexReport r) @safe
{
    JSONValue j;
    j["index_dir"] = r.indexDir;
    j["repos_discovered"] = cast(long) r.reposDiscovered;
    j["repos_indexed"] = cast(long) r.reposIndexed;
    j["repos_skipped_clean"] = cast(long) r.reposSkippedClean;
    j["files_indexed"] = cast(long) r.filesIndexed;
    j["chunks_indexed"] = cast(long) r.chunksIndexed;
    j["dirty_repos_remaining"] = cast(long) r.dirtyReposRemaining;
    JSONValue[] iids;
    foreach (id; r.indexedRepoIds)
        iids ~= JSONValue(id);
    j["indexed_repo_ids"] = iids;
    JSONValue[] sids;
    foreach (id; r.skippedRepoIds)
        sids ~= JSONValue(id);
    j["skipped_repo_ids"] = sids;
    return j;
}

JSONValue chainSearchResultToJson(const ref ChainSearchResult r) @safe
{
    JSONValue j;
    j["query"] = r.query;
    j["shards_queried"] = cast(long) r.shardsQueried;
    j["shards_skipped"] = cast(long) r.shardsSkipped;
    j["raw_hit_count"] = cast(long) r.rawHitCount;
    j["deduped_summaries_dropped"] = cast(long) r.dedupedSummariesDropped;
    j["tokens_used_est"] = cast(long) r.tokensUsedEst;
    j["token_budget"] = cast(long) r.tokenBudget;
    j["latency_ms"] = r.latencyMs;
    JSONValue[] s1;
    foreach (ref rr; r.stage1Repos)
    {
        JSONValue jr;
        jr["repo_id"] = rr.repoId;
        jr["target_db"] = rr.targetDb;
        jr["coarse_score"] = rr.coarseScore;
        jr["reason"] = rr.reason;
        jr["dirty"] = rr.dirty;
        JSONValue[] hs;
        foreach (h; rr.contractHints)
            hs ~= JSONValue(h);
        jr["contract_hints"] = hs;
        s1 ~= jr;
    }
    j["stage1_repos"] = s1;
    JSONValue[] pr;
    foreach (p; r.prunedRepos)
        pr ~= JSONValue(p);
    j["pruned_repos"] = pr;
    JSONValue[] hs;
    foreach (ref h; r.hits)
    {
        JSONValue jh;
        jh["chunk_id"] = h.chunkId;
        jh["repo_id"] = h.repoId;
        jh["collection"] = h.collection;
        jh["span_ref"] = h.spanRef;
        jh["parent_summary_id"] = h.parentSummaryId;
        jh["tier"] = h.tier;
        jh["score"] = h.score;
        jh["updated_at"] = h.updatedAt;
        jh["why_matched"] = h.whyMatched;
        jh["snippet"] = h.snippet;
        if (h.coarseSummary.length)
            jh["coarse_summary"] = h.coarseSummary;
        hs ~= jh;
    }
    j["hits"] = hs;
    j["bundle"] = r.bundle;
    return j;
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------
version (unittest)
{
    import std.file : rmdirRecurse, tempDir;
    import std.uuid : randomUUID;

    unittest
    {
        auto base = buildPath(tempDir(), "chat-atlas-router-test-" ~ randomUUID().toString);
        auto wsRoot = buildPath(base, "org");
        auto dataDir = buildPath(base, "data");
        scope (exit)
            if (exists(base))
                rmdirRecurse(base);

        // Create 5 synthetic repos under org/
        void mkRepo(string name, string readme, string codeFile, string code)
        {
            auto rdir = buildPath(wsRoot, name);
            mkdirRecurse(buildPath(rdir, "source"));
            write(buildPath(rdir, "dub.sdl"), "name \"" ~ name ~ "\"\n");
            write(buildPath(rdir, "README.md"), readme);
            write(buildPath(rdir, "source", codeFile), code);
        }

        mkRepo("alpha-pipe", "# Alpha Pipe\nNamed pipe IPC server.\n", "pipe.d",
            "module pipe;\n// endpoint \\\\.\\pipe\\devcentr-alpha-v1\nvoid servePipe() { /* ERROR_PIPE_BUSY retry */ }\n");
        mkRepo("beta-billing", "# Beta Billing\nInvoice calculation engine.\n", "invoice.d",
            "module invoice;\n// tax rate ledger export csv\nvoid computeTaxLedger() {}\n");
        mkRepo("gamma-audio", "# Gamma Audio\nDSP equalizer filter bank.\n", "dsp.d",
            "module dsp;\n// biquad lowpass crossover frequency\nvoid processSamples() {}\n");
        mkRepo("delta-fonts", "# Delta Fonts\nWoff2 font subsetting CLI.\n", "fonts.d",
            "module fonts;\n// glyph shaping kerning table\nvoid subsetFont() {}\n");
        mkRepo("epsilon-inbox", "# Epsilon Inbox\nCross-repo mailbox contract.\n", "inbox.d",
            "module inbox;\nimport github.com/org/alpha-pipe;\n// subscriber queue delta ACK token Z99-DELTA\nvoid deliverDelta() {}\n");

        RepoIndexOptions iopts;
        iopts.dataDir = dataDir;
        iopts.includeChatCatalog = false;
        auto rep1 = indexOrgWorkspace(wsRoot, iopts);
        assert(rep1.reposDiscovered == 5);
        assert(rep1.reposIndexed == 5);
        assert(rep1.reposSkippedClean == 0);

        // Incremental pass with zero edits skips all 5 repos
        auto rep2 = indexOrgWorkspace(wsRoot, iopts);
        assert(rep2.reposIndexed == 0);
        assert(rep2.reposSkippedClean == 5);

        // Edit one file in beta-billing => only beta-billing re-indexed!
        write(buildPath(wsRoot, "beta-billing", "source", "invoice.d"),
            "module invoice;\n// updated vat ledger export csv 2026-12-30\nvoid computeVatLedger() {}\n");
        auto rep3 = indexOrgWorkspace(wsRoot, iopts);
        assert(rep3.reposIndexed == 1);
        assert(rep3.reposSkippedClean == 4);
        assert(rep3.indexedRepoIds == ["org/beta-billing"]);

        // Explicit dirty mark hook flips coarse metadata flag
        markRepoDirty("org/gamma-audio", dataDir);
        auto rep4 = indexOrgWorkspace(wsRoot, iopts);
        assert(rep4.reposIndexed == 1);
        assert(rep4.indexedRepoIds == ["org/gamma-audio"]);

        // Hard fan-out cap: topRepos=2 across 5 repos queries ONLY 2 semantic picks (+1 unrelated inbox_ref = 3)
        ChainSearchOptions copts;
        copts.dataDir = dataDir;
        copts.topRepos = 2;
        copts.inboxRepos = ["org/delta-fonts"];
        copts.tokenBudget = 1500;
        auto cres = chainSearch("ERROR_PIPE_BUSY named pipe server", copts);
        assert(cres.shardsQueried == 3, "Expected top 2 + 1 inbox = 3 shards, got " ~ cres.shardsQueried.to!string);
        assert(cres.shardsSkipped == 2);
        bool sawAlpha, sawInbox, sawEpsilonContract;
        foreach (ref rr; cres.stage1Repos)
        {
            if (rr.repoId == "org/alpha-pipe") sawAlpha = true;
            if (rr.repoId == "org/delta-fonts" && rr.reason == "inbox_ref") sawInbox = true;
            if (rr.repoId == "org/epsilon-inbox") sawEpsilonContract = true;
        }
        assert(sawAlpha, "alpha-pipe should be routed by Stage 1");
        assert(sawEpsilonContract, "epsilon-inbox should be routed via cross-repo contract hint to alpha-pipe");
        assert(sawInbox, "delta-fonts must be pinned via inboxRepos even though semantically unrelated");
        assert(cres.hits.length > 0);
        assert(cres.hits[0].tier == "fine", "Fine span must not be crowded out by coarse summary: " ~ cres.hits[0].tier);
        assert(cres.dedupedSummariesDropped >= 1, "Expected duplicate coarse summaries to be deduplicated");
        assert(cres.bundle.canFind("ERROR_PIPE_BUSY"));
        assert(cres.tokensUsedEst <= copts.tokenBudget + 120);
    }

    unittest
    {
        // Anti-summary-crowding test: 4 paraphrased coarse summaries vs 1 exact raw fine chunk
        auto base = buildPath(tempDir(), "chat-atlas-crowd-test-" ~ randomUUID().toString);
        auto wsRoot = buildPath(base, "org");
        auto dataDir = buildPath(base, "data");
        scope (exit)
            if (exists(base))
                rmdirRecurse(base);

        auto rdir = buildPath(wsRoot, "solo");
        mkdirRecurse(buildPath(rdir, "source"));
        write(buildPath(rdir, "dub.sdl"), "name \"solo\"\n");
        write(buildPath(rdir, "README.md"),
            "# Solo\nDatabase lock timeout handling and WAL retry policy summary.\n");
        write(buildPath(rdir, "source", "db.d"),
            "module db;\n// Exact fix: sqlite3_busy_timeout set to 4250ms in openCatalog()\nvoid openCatalog() {}\n");

        RepoIndexOptions iopts;
        iopts.dataDir = dataDir;
        iopts.includeChatCatalog = false;
        indexOrgWorkspace(wsRoot, iopts);

        // Inject 4 paraphrased duplicate coarse summary entries pointing at the same repo
        auto indexDir = repoIndexDirPath(dataDir);
        auto cmeta = parseJSON(readText(coarseReposMetaPath(indexDir)));
        auto cidx = FlatIndex.load(coarseReposIndexPath(indexDir));
        foreach (k; 0 .. 4)
        {
            JSONValue dup = parseJSON(cmeta.array[0].toString());
            dup["summary"] = "Paraphrase " ~ k.to!string ~ ": database lock timeout handling WAL retry policy 4250ms";
            cmeta.array ~= dup;
            cidx.add(embedLocalDense(dup["summary"].str));
        }
        write(coarseReposMetaPath(indexDir), cmeta.toPrettyString());
        cidx.save(coarseReposIndexPath(indexDir));

        ChainSearchOptions copts;
        copts.dataDir = dataDir;
        copts.topRepos = 3;
        auto res = chainSearch("sqlite3_busy_timeout 4250ms database lock", copts);
        assert(res.hits.length > 0);
        assert(res.hits[0].tier == "fine", "Exact fine span must win over 4 paraphrased summaries");
        assert(res.hits[0].snippet.canFind("4250ms"));
        size_t coarseCount;
        foreach (ref h; res.hits)
            if (h.tier == "coarse")
                coarseCount++;
        assert(coarseCount == 0, "Expected overlapping coarse summaries to be deduplicated when exact fine span exists");
    }
}
