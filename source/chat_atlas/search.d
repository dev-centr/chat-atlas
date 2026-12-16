/// Hybrid FTS5 + two-tier chained FlatIndex search engine + non-disruptive live FTS5 offload
/// for Hermes (`state.db`) and Grok Bot (`session_search.sqlite`) + RRF fusion & recency weighting.
module chat_atlas.search;

import std.algorithm : canFind, max, min, sort;
import std.array : appender, join;
import std.conv : to;
import std.datetime.systime : Clock;
import std.file : exists, readText;
import std.json;
import std.math : exp;
import std.path : buildPath;
import std.string : indexOf, strip, toLower;

import chat_atlas.connectors;
import chat_atlas.embedder;
import chat_atlas.indexer;
import chat_atlas.model;
import chat_atlas.sqlite_dyn;
import vector_store.flat : FlatIndex;

private string buildFtsMatchQuery(string q) @safe
{
    string[] terms;
    char[64] buf = void;
    size_t len;

    void flush()
    {
        if (!len)
            return;
        auto tok = buf[0 .. len].idup;
        len = 0;
        if (tok.length >= 2)
            terms ~= "\"" ~ tok ~ "\"*";
        else
            terms ~= "\"" ~ tok ~ "\"";
    }

    foreach (char raw; q)
    {
        char ch = raw;
        if (ch >= 'A' && ch <= 'Z')
            ch = cast(char)(ch + 32);
        const ok = (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_';
        if (ok)
        {
            if (len < buf.length)
                buf[len++] = ch;
        }
        else
            flush();
    }
    flush();

    if (!terms.length)
        return "";
    // OR between terms lets multi-keyword queries ("vibrato mismatch button cog") recall cleanly
    // while BM25 ranks documents matching more terms much higher.
    return terms.join(" OR ");
}

private struct AccumHit
{
    SearchHit hit;
    double rrfScore = 0;
    double vecScore = 0;
    bool hasFts;
    bool hasVec;
    bool hasOffload;
    string offloadTag;
}

private void addFtsHits(SqliteDb db, const ref SearchQuery sq, long cutoffEpoch, ref AccumHit[string] accum) @trusted
{
    auto ftsQ = buildFtsMatchQuery(sq.query);
    if (!ftsQ.length)
        return;

    string sql = `SELECT m.session_id, s.harness, s.harness_label, s.title, s.workspace, s.source_path, s.updated_at,
        snippet(messages_fts, 5, '[', ']', '...', 24) AS snip,
        bm25(messages_fts, 3.0, 1.5, 0.5, 1.0) AS rank_score
        FROM messages_fts m
        JOIN sessions s ON s.session_id = m.session_id
        WHERE messages_fts MATCH ?1`;
    if (sq.harness.length)
        sql ~= " AND s.harness = ?2";
    if (cutoffEpoch > 0)
        sql ~= " AND s.updated_at >= ?3";
    sql ~= " ORDER BY rank_score ASC LIMIT 120;";

    auto st = db.prepare(sql);
    scope (exit)
        st.finalize();
    st.bind(1, ftsQ);
    if (sq.harness.length)
        st.bind(2, sq.harness);
    if (cutoffEpoch > 0)
        st.bindLong(3, cutoffEpoch);

    size_t rank;
    while (st.stepRow())
    {
        rank++;
        auto sid = st.colText(0);
        auto rrf = 1.0 / (50.0 + cast(double) rank);
        if (auto p = sid in accum)
        {
            p.rrfScore += rrf * 1.15;
            p.hasFts = true;
            if (!p.hit.snippet.length)
                p.hit.snippet = st.colText(7);
        }
        else
        {
            AccumHit ah;
            ah.hit.sessionId = sid;
            ah.hit.harness = st.colText(1);
            ah.hit.harnessLabel = st.colText(2);
            ah.hit.title = st.colText(3);
            ah.hit.workspace = st.colText(4);
            ah.hit.sourcePath = st.colText(5);
            ah.hit.updatedAt = st.colLong(6);
            ah.hit.snippet = st.colText(7);
            ah.rrfScore = rrf * 1.15;
            ah.hasFts = true;
            accum[sid] = ah;
        }
    }
}

private void addTwoTierVectorHits(const ref SearchQuery sq, long cutoffEpoch, const ref EmbedderConfig ecfg,
    ref AccumHit[string] accum) @trusted
{
    if (!exists(coarseIndexPath()) || !exists(coarseMetaPath()))
        return;

    auto qvec = embedText(sq.query, ecfg);
    auto coarseIdx = FlatIndex.load(coarseIndexPath());
    auto coarseMeta = parseJSON(readText(coarseMetaPath()));
    if (coarseMeta.type != JSONType.array || coarseIdx.count == 0)
        return;

    // Tier 1: find top-K coarse sessions across harnesses
    auto coarseHits = coarseIdx.searchTopK(qvec, min(coarseIdx.count, cast(size_t) 48));
    bool[string] candidateHarnesses;
    double[string] sessionCoarseScore;

    foreach (rank, ch; coarseHits)
    {
        if (ch.index >= coarseMeta.array.length)
            continue;
        auto meta = coarseMeta.array[ch.index];
        auto sid = meta["session_id"].str;
        auto har = meta["harness"].str;
        auto upd = meta["updated_at"].integer;
        if (sq.harness.length && har != sq.harness)
            continue;
        if (cutoffEpoch > 0 && upd > 0 && upd < cutoffEpoch)
            continue;

        candidateHarnesses[har] = true;
        sessionCoarseScore[sid] = ch.score;

        const rrf = 0.55 / (50.0 + cast(double)(rank + 1));
        if (auto p = sid in accum)
        {
            p.rrfScore += rrf;
            p.vecScore = max(p.vecScore, cast(double) ch.score);
            p.hasVec = true;
        }
        else
        {
            AccumHit ah;
            ah.hit.sessionId = sid;
            ah.hit.harness = har;
            ah.hit.harnessLabel = ("harness_label" in meta) ? meta["harness_label"].str : har;
            ah.hit.title = ("title" in meta) ? meta["title"].str : sid;
            ah.hit.workspace = ("workspace" in meta) ? meta["workspace"].str : "";
            ah.hit.sourcePath = ("source_path" in meta) ? meta["source_path"].str : "";
            ah.hit.updatedAt = upd;
            ah.hit.snippet = ("l0" in meta) ? meta["l0"].str : "";
            ah.rrfScore = rrf;
            ah.vecScore = cast(double) ch.score;
            ah.hasVec = true;
            accum[sid] = ah;
        }
    }

    if (sq.harness.length)
        candidateHarnesses[sq.harness] = true;

    // Tier 2: drill into chained per-harness shards/*.hybridvs for message-level semantic precision
    struct FineCandidate
    {
        string sid;
        string har;
        string snippet;
        long updatedAt;
        double score;
    }

    FineCandidate[] fineAll;
    foreach (har, _; candidateHarnesses)
    {
        auto sp = buildPath(shardsDirPath(), har ~ ".hybridvs");
        auto mp = buildPath(shardsDirPath(), har ~ "_meta.json");
        if (!exists(sp) || !exists(mp))
            continue;
        try
        {
            auto fidx = FlatIndex.load(sp);
            auto fmeta = parseJSON(readText(mp));
            if (fmeta.type != JSONType.array || fidx.count == 0)
                continue;
            auto fhits = fidx.searchTopK(qvec, min(fidx.count, cast(size_t) 64));
            foreach (fh; fhits)
            {
                if (fh.index >= fmeta.array.length)
                    continue;
                auto fe = fmeta.array[fh.index];
                auto upd = fe["updated_at"].integer;
                if (cutoffEpoch > 0 && upd > 0 && upd < cutoffEpoch)
                    continue;
                auto sid = fe["session_id"].str;
                double combined = cast(double) fh.score;
                if (auto cs = sid in sessionCoarseScore)
                    combined = combined * 0.75 + (*cs) * 0.25;
                fineAll ~= FineCandidate(sid, har, fe["snippet"].str, upd, combined);
            }
        }
        catch (Exception)
        {
        }
    }

    fineAll.sort!((a, b) => a.score > b.score);
    bool[string] seenSid;
    size_t rank;
    foreach (fc; fineAll)
    {
        if (fc.sid in seenSid)
            continue;
        seenSid[fc.sid] = true;
        rank++;
        const rrf = 1.10 / (50.0 + cast(double) rank);
        if (auto p = fc.sid in accum)
        {
            p.rrfScore += rrf;
            p.vecScore = max(p.vecScore, fc.score);
            p.hasVec = true;
            if (!p.hasFts && fc.snippet.length)
                p.hit.snippet = fc.snippet;
        }
        else if (fc.sid in sessionCoarseScore || sq.mode == SearchMode.semantic)
        {
            AccumHit ah;
            ah.hit.sessionId = fc.sid;
            ah.hit.harness = fc.har;
            ah.hit.harnessLabel = fc.har;
            ah.hit.title = fc.sid;
            ah.hit.updatedAt = fc.updatedAt;
            ah.hit.snippet = fc.snippet;
            ah.rrfScore = rrf;
            ah.vecScore = fc.score;
            ah.hasVec = true;
            accum[fc.sid] = ah;
        }
        if (rank >= 80)
            break;
    }
}

/// Non-disruptive read-only FTS5 offload directly against Hermes (`state.db` `messages_fts`)
/// and Grok Bot (`session_search.sqlite` `session_docs_fts`) so brand-new unindexed messages also match.
private void addLiveHarnessOffload(const ref SearchQuery sq, long cutoffEpoch, ref AccumHit[string] accum) @trusted
{
    auto ftsQ = buildFtsMatchQuery(sq.query);
    if (!ftsQ.length)
        return;

    // 1. Hermes native FTS5 offload
    if (!sq.harness.length || sq.harness == "hermes")
    {
        foreach (cand; [
            buildPath(localAppDataDir(), "hermes", "state.db"),
            buildPath(homeDirPath(), ".hermes", "state.db"),
        ])
        {
            if (!exists(cand))
                continue;
            try
            {
                auto db = SqliteDb.openForeignReadOnly(cand);
                scope (exit)
                    db.close();
                auto st = db.prepare(`SELECT m.session_id, COALESCE(s.title, m.session_id), COALESCE(s.source, ''),
                    COALESCE(m.timestamp, s.started_at, 0), substr(m.content, 1, 220)
                    FROM messages_fts mf
                    JOIN messages m ON m.rowid = mf.rowid
                    LEFT JOIN sessions s ON s.id = m.session_id
                    WHERE messages_fts MATCH ?1 LIMIT 20;`);
                scope (exit)
                    st.finalize();
                st.bind(1, ftsQ);
                size_t r;
                while (st.stepRow())
                {
                    r++;
                    auto sid = "hermes:" ~ st.colText(0);
                    auto upd = st.colLong(3);
                    if (cutoffEpoch > 0 && upd > 0 && upd < cutoffEpoch)
                        continue;
                    if (auto p = sid in accum)
                    {
                        p.hasOffload = true;
                        p.offloadTag = "hermes";
                        p.rrfScore += 0.45 / (50.0 + r);
                    }
                    else
                    {
                        AccumHit ah;
                        ah.hit.sessionId = sid;
                        ah.hit.harness = "hermes";
                        ah.hit.harnessLabel = "Hermes";
                        ah.hit.title = st.colText(1);
                        ah.hit.workspace = st.colText(2);
                        ah.hit.sourcePath = cand;
                        ah.hit.updatedAt = upd;
                        ah.hit.snippet = st.colText(4);
                        ah.rrfScore = 0.85 / (50.0 + r);
                        ah.hasOffload = true;
                        ah.offloadTag = "hermes";
                        accum[sid] = ah;
                    }
                }
            }
            catch (Exception)
            {
            }
            break;
        }
    }

    // 2. Grok Bot native FTS5 offload
    if (!sq.harness.length || sq.harness == "grok-bot")
    {
        foreach (cand; [
            buildPath(homeDirPath(), ".grok", "sessions", "session_search.sqlite"),
            buildPath(homeDirPath(), ".grok", "session_search.sqlite"),
            buildPath(localAppDataDir(), "grok-bot", "session_search.sqlite"),
            buildPath(appDataDir(), "grok-bot", "session_search.sqlite"),
        ])
        {
            if (!exists(cand))
                continue;
            try
            {
                auto db = SqliteDb.openForeignReadOnly(cand);
                scope (exit)
                    db.close();
                auto st = db.prepare(`SELECT d.session_id, d.title, d.cwd, d.updated_at,
                    substr(snippet(session_docs_fts, 1, '[', ']', '...', 24), 1, 220)
                    FROM session_docs_fts f
                    JOIN session_docs d ON d.rowid = f.rowid
                    WHERE session_docs_fts MATCH ?1 LIMIT 20;`);
                scope (exit)
                    st.finalize();
                st.bind(1, ftsQ);
                size_t r;
                while (st.stepRow())
                {
                    r++;
                    auto sid = "grok-bot:" ~ st.colText(0);
                    auto upd = st.colLong(3);
                    if (upd > 10_000_000_000L)
                        upd /= 1000;
                    if (cutoffEpoch > 0 && upd > 0 && upd < cutoffEpoch)
                        continue;
                    if (auto p = sid in accum)
                    {
                        p.hasOffload = true;
                        p.offloadTag = "grok-bot";
                        p.rrfScore += 0.45 / (50.0 + r);
                    }
                    else
                    {
                        AccumHit ah;
                        ah.hit.sessionId = sid;
                        ah.hit.harness = "grok-bot";
                        ah.hit.harnessLabel = "Grok Bot";
                        ah.hit.title = st.colText(1).length ? st.colText(1) : st.colText(0);
                        ah.hit.workspace = st.colText(2);
                        ah.hit.sourcePath = cand;
                        ah.hit.updatedAt = upd;
                        ah.hit.snippet = st.colText(4);
                        ah.rrfScore = 0.85 / (50.0 + r);
                        ah.hasOffload = true;
                        ah.offloadTag = "grok-bot";
                        accum[sid] = ah;
                    }
                }
            }
            catch (Exception)
            {
            }
            break;
        }
    }
}

SearchHit[] executeSearch(SearchQuery sq) @trusted
{
    if (sq.limit == 0)
        sq.limit = 20;
    const nowEpoch = Clock.currTime.toUnixTime!long();
    const cutoffEpoch = sq.sinceDays > 0 ? (nowEpoch - cast(long) sq.sinceDays * 86_400L) : 0L;
    auto cfg = loadAtlasConfig();

    // Empty query returns recent sessions ordered by updatedAt DESC.
    if (!sq.query.strip.length)
    {
        if (!exists(catalogDbPath()))
            return null;
        auto db = openCatalog(false);
        scope (exit)
            db.close();
        string sql = "SELECT session_id, harness, harness_label, title, workspace, source_path, updated_at, l0_summary FROM sessions WHERE 1=1";
        if (sq.harness.length)
            sql ~= " AND harness = ?1";
        if (cutoffEpoch > 0)
            sql ~= " AND updated_at >= ?2";
        sql ~= " ORDER BY updated_at DESC LIMIT ?3;";
        auto st = db.prepare(sql);
        scope (exit)
            st.finalize();
        if (sq.harness.length)
            st.bind(1, sq.harness);
        if (cutoffEpoch > 0)
            st.bindLong(2, cutoffEpoch);
        st.bindLong(3, cast(long) sq.limit);
        SearchHit[] recent;
        while (st.stepRow())
        {
            recent ~= SearchHit(st.colText(0), st.colText(1), st.colText(2), st.colText(3),
                st.colText(4), st.colText(5), st.colLong(6), st.colText(7), 1.0, "recent");
        }
        return recent;
    }

    AccumHit[string] accum;

    if (exists(catalogDbPath()) && (sq.mode == SearchMode.hybrid || sq.mode == SearchMode.keyword))
    {
        try
        {
            auto db = openCatalog(false);
            scope (exit)
                db.close();
            addFtsHits(db, sq, cutoffEpoch, accum);
        }
        catch (Exception)
        {
        }
    }

    if (sq.mode == SearchMode.hybrid || sq.mode == SearchMode.semantic)
    {
        addTwoTierVectorHits(sq, cutoffEpoch, cfg.embedder, accum);
    }

    if (sq.mode == SearchMode.hybrid || sq.mode == SearchMode.keyword)
    {
        addLiveHarnessOffload(sq, cutoffEpoch, accum);
    }

    SearchHit[] results;
    results.reserve(accum.length);
    foreach (_, ref ah; accum)
    {
        const ageDays = ah.hit.updatedAt > 0
            ? max(0.0, cast(double)(nowEpoch - ah.hit.updatedAt) / 86_400.0)
            : 30.0;
        const recencyBoost = 1.0 + 0.35 * exp(-ageDays / 14.0);
        const multiTermMatchBoost = ah.hasFts && ah.hasVec ? 1.20 : 1.0;
        ah.hit.score = (ah.rrfScore + max(0.0, ah.vecScore) * 0.015) * recencyBoost * multiTermMatchBoost;

        string[] why;
        if (ah.hasFts)
            why ~= "fts5";
        if (ah.hasVec)
            why ~= "vector-chain";
        if (ah.hasOffload)
            why ~= "offload:" ~ ah.offloadTag;
        if (ageDays <= 14.0)
            why ~= "recency";
        ah.hit.whyMatched = why.join("+");
        results ~= ah.hit;
    }

    results.sort!((a, b) => a.score > b.score || (a.score == b.score && a.updatedAt > b.updatedAt));
    if (results.length > sq.limit)
        results.length = sq.limit;
    return results;
}
