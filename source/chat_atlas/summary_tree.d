/// Incremental append-only hierarchical summary tree (L0–L3) with lazy chunk rollup,
/// stale ancestor propagation, bottom-up refresh, exact-identifier preservation,
/// dated contradiction retention, coarse-to-fine descent retrieval, and benchmark harness.
///
/// Storage layout (plain files under `<dataDir>/summary_tree/`):
///   - `nodes.json`           — schema, owner, chunk_size, nodes[]
///   - `embeddings.hybridvs`  — `vector-store-dlang` FlatIndex (sq8) sidecar
module chat_atlas.summary_tree;

import std.algorithm : canFind, max, min, sort, startsWith;
import std.array : appender, join;
import std.conv : to;
import std.datetime.date : DateTime;
import std.datetime.systime : Clock, SysTime;
import std.datetime.timezone : UTC;
import std.digest.sha : sha256Of, toHexString;
import std.file : exists, mkdirRecurse, readText, write;
import std.format : format;
import std.json;
import std.math : sqrt;
import std.path : baseName, buildPath;
import std.string : indexOf, splitLines, strip, toLower;

import chat_atlas.connectors : chatAtlasDataDir;
import chat_atlas.embedder : EmbedDim, EmbedderConfig, embedLocalDense, embedText;
import chat_atlas.sqlite_dyn : SQLITE_OPEN_READONLY, SqliteDb;
import chat_atlas.indexer : catalogDbPath, loadAtlasConfig;
import vector_store.flat : FlatIndex, Storage;
import vector_store.metric : cosineSimilarity;

enum uint SummaryTreeSchemaVersion = 1;
enum size_t DefaultChunkSize = 6;
enum size_t DefaultL1TargetWords = 200;

struct SourceSpan
{
    long firstTs;
    long lastTs;

    void include(long ts) @safe @nogc pure nothrow
    {
        if (ts <= 0)
            return;
        if (firstTs == 0 || ts < firstTs)
            firstTs = ts;
        if (lastTs == 0 || ts > lastTs)
            lastTs = ts;
    }

    void includeSpan(SourceSpan other) @safe @nogc pure nothrow
    {
        include(other.firstTs);
        include(other.lastTs);
    }
}

struct SummaryNode
{
    string id;
    ubyte level; // 0=raw, 1=chunk summary, 2=topic/repo summary, 3=owner/org root
    string text;
    string[] childIds;
    string[] parentIds;
    long embeddingIndex = -1;
    SourceSpan sourceSpan;
    bool stale;
    bool closed = true; // Only meaningful for L1 chunks; false while accepting new L0 items
    string repoId;
    string topic;
    string sessionId;
    string sourcePath;
    long updatedAt;
    string[] identifiers;
    string contentHash;
}

struct RefreshReport
{
    size_t refreshedL1;
    size_t refreshedL2;
    size_t refreshedL3;
    size_t skippedClean;
    string[] refreshedIds;
    string[] skippedIds;

    size_t totalRefreshed() const @safe @nogc pure nothrow
    {
        return refreshedL1 + refreshedL2 + refreshedL3;
    }
}

struct TreeBuildOptions
{
    string dataDir; // Override root; defaults to `chatAtlasDataDir()`
    long sinceEpoch; // 0 = all sessions
    size_t chunkSize = DefaultChunkSize;
    string owner = "default";
    bool closeAllChunks = true; // True for historical completed sessions; false keeps tail open
    bool force;
}

struct TreeBuildReport
{
    string storeDir;
    size_t addedL0;
    size_t skippedExistingL0;
    size_t createdL1;
    size_t refreshedNodes;
    size_t openChunks;
    size_t totalL0;
    size_t totalL1;
    size_t totalL2;
    size_t totalL3;
    size_t staleCount;
}

struct TreeQueryOptions
{
    size_t beam = 3;
    double weakThreshold = 0.08;
    double strongThreshold = 0.78;
    bool includeStale = true;
}

struct TraversalStep
{
    string nodeId;
    string parentId;
    ubyte level;
    double score;
    double cosine;
    double lexicalBoost;
    string decision; // "seed" | "descend" | "stop_strong" | "stop_leaf" | "stop_no_children" | "pruned_weak" | "pruned_beam"
    string repoId;
    string topic;
    bool stale;
    string excerpt;
}

struct TraversalPath
{
    TraversalStep[] steps;
    string finalNodeId;
    ubyte finalLevel;
    double finalScore;
    string stoppedReason;
}

struct TreeQueryResult
{
    string query;
    TraversalPath[] paths;
    TraversalStep[] visited;
    size_t nodesScored;
    size_t charsRead;
    double latencyMs;
}

struct BenchmarkCase
{
    string id;
    string query;
    string[] expectedTokens; // Substrings that must appear in retrieved text/path
    ubyte targetLevel; // 0=deep raw leaf, 1=chunk, 2=topic/contradiction
    string category; // "exact_id" | "contradiction" | "macro_topic" | "incident"
}

struct StrategyMetrics
{
    string strategy; // "layered_l3_l0" | "flat_l1" | "flat_l0"
    size_t caseCount;
    double recallAtK;
    double top1Accuracy;
    double avgCharsRead;
    double avgTokensRead;
    double avgNodesScored;
    double avgLatencyMs;
}

struct BenchmarkCaseResult
{
    string id;
    string category;
    bool layeredHit;
    bool flatL1Hit;
    bool flatL0Hit;
    size_t layeredChars;
    size_t flatL1Chars;
    size_t flatL0Chars;
    size_t layeredNodesScored;
}

struct BenchmarkReport
{
    size_t nodeCountL0;
    size_t nodeCountL1;
    size_t nodeCountL2;
    size_t nodeCountL3;
    size_t beam;
    double weakThreshold;
    double strongThreshold;
    StrategyMetrics layered;
    StrategyMetrics flatL1;
    StrategyMetrics flatL0;
    BenchmarkCaseResult[] cases;
}

string summaryTreeDirPath(string dataDirOverride = "") @trusted
{
    auto root = dataDirOverride.length ? dataDirOverride : chatAtlasDataDir();
    return buildPath(root, "summary_tree");
}

string summaryNodesPath(string storeDir) @safe
{
    return buildPath(storeDir, "nodes.json");
}

string summaryEmbeddingsPath(string storeDir) @safe
{
    return buildPath(storeDir, "embeddings.hybridvs");
}

/// Format unix epoch seconds as ISO date `YYYY-MM-DD` (UTC).
string formatDateUtc(long epochSec) @safe
{
    if (epochSec <= 0)
        return "undated";
    try
    {
        auto dt = cast(DateTime) SysTime.fromUnixTime(epochSec, UTC());
        return format("%04d-%02d-%02d", dt.year, cast(int) dt.month, dt.day);
    }
    catch (Exception)
    {
        return "undated";
    }
}

private string sha16(const(char)[] s) @trusted
{
    auto hex = sha256Of(s).toHexString().idup;
    return hex.length >= 16 ? hex[0 .. 16].toLower() : hex.toLower();
}

private string slugify(const(char)[] raw, size_t maxLen = 40) @safe
{
    auto buf = appender!string;
    bool prevDash = true;
    foreach (char c; raw)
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
        if (buf.data.length >= maxLen)
            break;
    }
    auto s = buf.data;
    while (s.length && s[$ - 1] == '-')
        s = s[0 .. $ - 1];
    return s.length ? s : "general";
}

private string compactOneLine(const(char)[] text, size_t maxLen = 180) @safe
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

private string trimPunct(string tok) @safe
{
    while (tok.length && (tok[0] == '(' || tok[0] == '[' || tok[0] == '{'
            || tok[0] == '"' || tok[0] == '\'' || tok[0] == '`' || tok[0] == '<'))
        tok = tok[1 .. $];
    while (tok.length && (tok[$ - 1] == ')' || tok[$ - 1] == ']' || tok[$ - 1] == '}'
            || tok[$ - 1] == '"' || tok[$ - 1] == '\'' || tok[$ - 1] == '`'
            || tok[$ - 1] == ',' || tok[$ - 1] == ';' || tok[$ - 1] == '.' || tok[$ - 1] == ':'
            || tok[$ - 1] == '>'))
        tok = tok[0 .. $ - 1];
    return tok;
}

private bool isHexChar(char c) @safe @nogc pure nothrow
{
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}

private bool isGitSha(string tok) @safe @nogc pure nothrow
{
    if (tok.length < 7 || tok.length > 40)
        return false;
    bool hasDigit;
    bool hasAlpha;
    foreach (c; tok)
    {
        if (!isHexChar(c))
            return false;
        if (c >= '0' && c <= '9')
            hasDigit = true;
        else
            hasAlpha = true;
    }
    return hasDigit && hasAlpha;
}

private bool isIsoDate(string tok) @safe @nogc pure nothrow
{
    if (tok.length < 10)
        return false;
    const sep = tok[4];
    if ((sep != '-' && sep != '/') || tok[7] != sep)
        return false;
    foreach (idx; [0, 1, 2, 3, 5, 6, 8, 9])
        if (tok[idx] < '0' || tok[idx] > '9')
            return false;
    return true;
}

private bool isIdentifierToken(string tok) @safe
{
    if (tok.length < 3 || tok.length > 160)
        return false;
    if (isIsoDate(tok))
        return true;
    if (isGitSha(tok))
        return true;
    // Paths (Windows or POSIX or relative with known separator)
    if (tok.canFind('/') || tok.canFind('\\'))
    {
        if (tok.startsWith("http://") || tok.startsWith("https://"))
            return true;
        if (tok.canFind('.') || tok.canFind(':') || tok.length >= 8)
            return true;
    }
    // Issue / PR / ticket IDs (#2399, repo#123, REQ-12)
    if (tok.startsWith("#") && tok.length >= 2 && tok[1] >= '0' && tok[1] <= '9')
        return true;
    if (tok.canFind('#'))
    {
        auto p = tok.indexOf('#');
        if (p > 0 && p + 1 < tok.length && tok[p + 1] >= '0' && tok[p + 1] <= '9')
            return true;
    }
    // CLI flags and dotted file names
    if (tok.startsWith("--") && tok.length >= 4)
        return true;
    if (tok.canFind('.') && !tok.startsWith("."))
    {
        foreach (ext; [".d", ".ts", ".tsx", ".js", ".rs", ".go", ".py", ".adoc", ".md",
                ".json", ".json5", ".kdl", ".sdl", ".sql", ".sqlite", ".hybridvs", ".yml", ".yaml", ".toml", ".exe"])
            if (tok.toLower().canFind(ext))
                return true;
    }
    // Prefixed IDs (l0:, l1:, sha, uppercase CODE-123)
    if (tok.startsWith("l0:") || tok.startsWith("l1:") || tok.startsWith("l2:") || tok.startsWith("l3:"))
        return true;
    if (tok.canFind('-'))
    {
        bool hasUpperPrefix;
        bool hasDigitSuffix;
        auto dash = tok.indexOf('-');
        if (dash >= 2 && dash + 1 < tok.length)
        {
            hasUpperPrefix = tok[0] >= 'A' && tok[0] <= 'Z' && tok[1] >= 'A' && tok[1] <= 'Z';
            hasDigitSuffix = tok[dash + 1] >= '0' && tok[dash + 1] <= '9';
            if (hasUpperPrefix && hasDigitSuffix)
                return true;
        }
    }
    return false;
}

/// Extract exact verbatim identifiers (file paths, git SHAs, ticket IDs, dates, flags, backticked symbols).
string[] extractExactIdentifiers(const(char)[] text, size_t maxCount = 32) @safe
{
    string[] out_;
    bool[string] seen;

    void push(string tok)
    {
        auto t = trimPunct(tok);
        if (!t.length || t.length > 160)
            return;
        if (t in seen)
            return;
        seen[t] = true;
        out_ ~= t;
    }

    // First capture backticked spans (verbatim symbols/commands like `view-check`)
    size_t i = 0;
    while (i < text.length && out_.length < maxCount)
    {
        if (text[i] == '`')
        {
            auto end = i + 1;
            while (end < text.length && text[end] != '`' && text[end] != '\n' && end - i < 80)
                end++;
            if (end < text.length && text[end] == '`')
            {
                auto inner = text[i + 1 .. end].idup.strip;
                if (inner.length >= 2 && !inner.canFind("   "))
                    push(inner);
                i = end + 1;
                continue;
            }
        }
        i++;
    }

    // Whitespace token scan for paths, SHAs, dates, ticket refs
    auto tokBuf = appender!string;
    void flush()
    {
        if (!tokBuf.data.length)
            return;
        auto raw = trimPunct(tokBuf.data);
        tokBuf = appender!string;
        if (out_.length < maxCount && isIdentifierToken(raw))
            push(raw);
    }

    foreach (char ch; text)
    {
        if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' || ch == ',' || ch == ';')
            flush();
        else
            tokBuf.put(ch);
    }
    flush();
    return out_;
}

private string[] splitSentences(const(char)[] text) @safe
{
    string[] out_;
    auto cur = appender!string;
    foreach (size_t i, char ch; text)
    {
        if (ch == '\r')
            continue;
        if (ch == '\n')
        {
            auto s = cur.data.strip;
            if (s.length)
                out_ ~= s;
            cur = appender!string;
            continue;
        }
        cur.put(ch);
        if ((ch == '.' || ch == '!' || ch == '?') && i + 1 < text.length && text[i + 1] == ' ' && cur.data.length >= 24)
        {
            auto s = cur.data.strip;
            if (s.length)
                out_ ~= s;
            cur = appender!string;
        }
    }
    auto tail = cur.data.strip;
    if (tail.length)
        out_ ~= tail;
    return out_;
}

private size_t countWords(const(char)[] text) @safe @nogc pure nothrow
{
    size_t n;
    bool inWord;
    foreach (char ch; text)
    {
        const ws = ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n';
        if (ws)
            inWord = false;
        else if (!inWord)
        {
            inWord = true;
            n++;
        }
    }
    return n;
}

private string[] uniqueTokens(const(char)[] text) @safe
{
    static immutable string[24] stopWords = [
        "the", "and", "for", "that", "this", "with", "from", "have",
        "was", "were", "are", "but", "not", "you", "your", "our",
        "into", "about", "what", "when", "which", "will", "would", "can",
    ];
    string[] out_;
    bool[string] seen;
    char[64] buf = void;
    size_t len;

    void flush()
    {
        if (len < 3)
        {
            len = 0;
            return;
        }
        auto t = buf[0 .. len].idup;
        len = 0;
        foreach (sw; stopWords)
            if (t == sw)
                return;
        if (t !in seen)
        {
            seen[t] = true;
            out_ ~= t;
        }
    }

    foreach (char raw; text)
    {
        char ch = (raw >= 'A' && raw <= 'Z') ? cast(char)(raw + 32) : raw;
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
    return out_;
}

private bool containsNegationOrDecisionShift(string lower) @safe
{
    foreach (kw; ["never ", "do not ", "don't ", "avoid ", "deprecated", "replaced",
            "switched", "moved ", "renamed", "instead of", "no longer", "disabled", "disable ",
            "superseded", "revert", "reverted", "changed from", "changed to", "now uses", "now use"])
        if (lower.canFind(kw))
            return true;
    return false;
}

private int polarityOf(string lower) @safe
{
    foreach (neg; ["never ", "do not ", "don't ", "disabled", "disable ", "no longer",
            "deprecated", "remove ", "removed", "local-only", "forbidden", "avoid ", "skip "])
        if (lower.canFind(neg))
            return -1;
    foreach (pos; ["always ", "enabled", "enable ", "use ", "uses ", "default ",
            "require ", "required", "keep ", "push ", "switched to", "now uses"])
        if (lower.canFind(pos))
            return 1;
    return 0;
}

struct ContradictionPair
{
    string olderDate;
    string olderChildId;
    string olderFact;
    string newerDate;
    string newerChildId;
    string newerFact;
    string sharedKey;
}

/// Detect contradictions across chronologically ordered L1 child summaries.
/// Looks for opposing polarity or explicit supersession markers sharing topical tokens.
ContradictionPair[] detectContradictions(const(SummaryNode)[] children) @safe
{
    if (children.length < 2)
        return null;

    struct Fact
    {
        string dateStr;
        long ts;
        string childId;
        string sentence;
        string lower;
        int polarity;
        bool hasShift;
        string[] keys;
    }

    Fact[] facts;
    foreach (ref ch; children)
    {
        auto dstr = formatDateUtc(ch.sourceSpan.lastTs > 0 ? ch.sourceSpan.lastTs : ch.updatedAt);
        auto ts = ch.sourceSpan.lastTs > 0 ? ch.sourceSpan.lastTs : ch.updatedAt;
        foreach (s; splitSentences(ch.text))
        {
            if (s.startsWith("Refs:") || s.length < 18)
                continue;
            auto low = s.toLower();
            const pol = polarityOf(low);
            const shf = containsNegationOrDecisionShift(low);
            if (pol == 0 && !shf)
                continue;
            auto toks = uniqueTokens(low);
            if (toks.length < 2)
                continue;
            facts ~= Fact(dstr, ts, ch.id, compactOneLine(s, 180), low, pol, shf, toks);
        }
    }

    ContradictionPair[] pairs;
    bool[string] seenPair;
    foreach (i; 0 .. facts.length)
    {
        foreach (j; i + 1 .. facts.length)
        {
            if (facts[i].childId == facts[j].childId)
                continue;
            // Ensure chronological order (older = i, newer = j)
            auto older = facts[i];
            auto newer = facts[j];
            if (newer.ts > 0 && older.ts > 0 && newer.ts < older.ts)
            {
                auto tmp = older;
                older = newer;
                newer = tmp;
            }
            if (older.lower == newer.lower)
                continue;

            // Measure topical overlap on non-generic tokens
            string[] sharedKeys;
            foreach (a; older.keys)
                foreach (b; newer.keys)
                    if (a == b && a.length >= 4)
                    {
                        sharedKeys ~= a;
                        break;
                    }
            if (sharedKeys.length < 2)
                continue;

            const opposed = (older.polarity != 0 && newer.polarity != 0 && older.polarity != newer.polarity);
            const explicitShift = newer.hasShift;
            if (!opposed && !explicitShift)
                continue;

            auto key = older.childId ~ "|" ~ newer.childId;
            if (key in seenPair)
                continue;
            seenPair[key] = true;
            pairs ~= ContradictionPair(
                older.dateStr, older.childId, older.sentence,
                newer.dateStr, newer.childId, newer.sentence,
                sharedKeys[0 .. min(sharedKeys.length, cast(size_t) 3)].join(", ")
            );
            if (pairs.length >= 4)
                return pairs;
        }
    }
    return pairs;
}

/// Build bounded L1 summary (~200 words) from L0 children, preserving exact identifiers verbatim.
string summarizeL1Chunk(const(SummaryNode)[] l0Children, string repoId, string topic,
    size_t targetWords = DefaultL1TargetWords, out string[] extractedIds) @safe
{
    if (!l0Children.length)
        return "";

    SourceSpan span;
    string[] allIds;
    bool[string] seenId;
    void addIds(const(string)[] ids)
    {
        foreach (id; ids)
        {
            if (id !in seenId)
            {
                seenId[id] = true;
                allIds ~= id;
            }
        }
    }

    struct ScoredLine
    {
        size_t order;
        double weight;
        string text;
        string dateTag;
    }

    ScoredLine[] candidates;
    size_t order;
    foreach (idx, ref ch; l0Children)
    {
        span.includeSpan(ch.sourceSpan);
        span.include(ch.updatedAt);
        auto childDate = formatDateUtc(ch.sourceSpan.lastTs > 0 ? ch.sourceSpan.lastTs : ch.updatedAt);
        auto ids = extractExactIdentifiers(ch.text, 16);
        addIds(ids);
        addIds(ch.identifiers);

        auto sents = splitSentences(ch.text);
        if (!sents.length)
            continue;
        foreach (si, sent; sents)
        {
            auto low = sent.toLower();
            double w = 1.0;
            if (idx == 0 && si == 0)
                w += 3.0; // Lead intent
            if (idx + 1 == l0Children.length && si + 1 == sents.length)
                w += 3.0; // Final outcome
            if (containsNegationOrDecisionShift(low) || low.canFind("decided") || low.canFind("fixed")
                || low.canFind("error") || low.canFind("commit") || low.canFind("sha"))
                w += 2.5;
            w += cast(double) extractExactIdentifiers(sent, 8).length * 1.6;
            candidates ~= ScoredLine(order++, w, compactOneLine(sent, 240), childDate);
        }
    }

    candidates.sort!((a, b) => a.weight > b.weight || (a.weight == b.weight && a.order < b.order));
    ScoredLine[] picked;
    size_t wordsUsed = 0;
    const bodyBudget = targetWords > 40 ? targetWords - 35 : targetWords;
    foreach (cand; candidates)
    {
        const cw = countWords(cand.text);
        if (picked.length && wordsUsed + cw > bodyBudget)
            continue;
        picked ~= cand;
        wordsUsed += cw;
        if (wordsUsed >= bodyBudget)
            break;
    }
    picked.sort!((a, b) => a.order < b.order);

    auto hdr = appender!string;
    auto spanStr = formatDateUtc(span.firstTs);
    if (span.lastTs > span.firstTs && formatDateUtc(span.lastTs) != spanStr)
        spanStr ~= ".." ~ formatDateUtc(span.lastTs);
    hdr.put("[");
    hdr.put(spanStr);
    hdr.put("] ");
    if (repoId.length)
    {
        hdr.put(repoId);
        if (topic.length)
            hdr.put(" / ");
    }
    if (topic.length)
        hdr.put(topic);
    hdr.put(": ");

    foreach (i, p; picked)
    {
        if (i > 0)
            hdr.put(" ");
        hdr.put(p.text);
    }

    // Preserve any exact identifier not already verbatim in the chosen prose
    auto bodyNow = hdr.data;
    string[] missingIds;
    foreach (id; allIds)
    {
        if (!bodyNow.canFind(id))
            missingIds ~= id;
        if (missingIds.length >= 16)
            break;
    }
    if (missingIds.length)
    {
        hdr.put(" Refs: ");
        hdr.put(missingIds.join(", "));
    }

    extractedIds = allIds;
    return hdr.data;
}

/// Synthesize an L2 topic/repo summary from chronologically ordered L1 children,
/// keeping contradictions dated (newer fact wins at parent level, older stays reachable below).
string summarizeL2Topic(const(SummaryNode)[] l1Children, string repoId, string topic,
    out string[] extractedIds) @safe
{
    if (!l1Children.length)
        return "";

    size_t[] order;
    order.length = l1Children.length;
    foreach (i; 0 .. l1Children.length)
        order[i] = i;
    order.sort!((ia, ib) => l1Children[ia].sourceSpan.lastTs < l1Children[ib].sourceSpan.lastTs
        || (l1Children[ia].sourceSpan.lastTs == l1Children[ib].sourceSpan.lastTs && l1Children[ia].id < l1Children[ib].id));
    SummaryNode[] ordered;
    ordered.reserve(order.length);
    foreach (oi; order)
        ordered ~= SummaryNode(
            l1Children[oi].id, l1Children[oi].level, l1Children[oi].text,
            l1Children[oi].childIds.dup, l1Children[oi].parentIds.dup,
            l1Children[oi].embeddingIndex, l1Children[oi].sourceSpan,
            l1Children[oi].stale, l1Children[oi].closed,
            l1Children[oi].repoId, l1Children[oi].topic, l1Children[oi].sessionId,
            l1Children[oi].sourcePath, l1Children[oi].updatedAt,
            l1Children[oi].identifiers.dup, l1Children[oi].contentHash
        );

    SourceSpan span;
    string[] allIds;
    bool[string] seenId;
    void addIds(const(string)[] ids)
    {
        foreach (id; ids)
        {
            if (id !in seenId)
            {
                seenId[id] = true;
                allIds ~= id;
            }
        }
    }

    foreach (ref ch; ordered)
    {
        span.includeSpan(ch.sourceSpan);
        span.include(ch.updatedAt);
        addIds(ch.identifiers);
        addIds(extractExactIdentifiers(ch.text, 16));
    }

    auto contradictions = detectContradictions(ordered);
    auto buf = appender!string;
    auto spanStr = formatDateUtc(span.firstTs);
    if (span.lastTs > span.firstTs && formatDateUtc(span.lastTs) != spanStr)
        spanStr ~= ".." ~ formatDateUtc(span.lastTs);

    buf.put("[" ~ spanStr ~ "] ");
    buf.put(repoId.length ? repoId : "workspace");
    if (topic.length)
    {
        buf.put(" — ");
        buf.put(topic);
    }
    buf.put(" (" ~ ordered.length.to!string ~ " chunk(s)): ");

    if (contradictions.length)
    {
        // Newer fact wins at parent level; older stays explicitly dated + linked below.
        foreach (i, cp; contradictions)
        {
            if (i > 0)
                buf.put(" | ");
            buf.put("[" ~ cp.newerDate ~ "] Current: " ~ cp.newerFact);
            buf.put(" (supersedes [" ~ cp.olderDate ~ "] Earlier: " ~ cp.olderFact
                ~ " @ " ~ cp.olderChildId ~ ")");
        }
    }
    else
    {
        // Lead with the newest chunk summary and include earlier anchor if distinct
        auto latest = ordered[$ - 1];
        buf.put(compactOneLine(latest.text, 520));
        if (ordered.length >= 2)
        {
            buf.put(" | Earlier: ");
            buf.put(compactOneLine(ordered[0].text, 240));
        }
    }

    // Preserve up to 14 key identifiers verbatim
    auto soFar = buf.data;
    string[] missing;
    foreach (id; allIds)
    {
        if (!soFar.canFind(id))
            missing ~= id;
        if (missing.length >= 14)
            break;
    }
    if (missing.length)
        buf.put(" Refs: " ~ missing.join(", "));

    extractedIds = allIds;
    return buf.data;
}

/// Short L3 owner/org root rollup linking L2 nodes (designed to fit cheaply at session start).
string summarizeL3Owner(const(SummaryNode)[] l2Children, string owner, out string[] extractedIds) @safe
{
    SourceSpan span;
    string[] allIds;
    bool[string] seenId;
    foreach (ref ch; l2Children)
    {
        span.includeSpan(ch.sourceSpan);
        span.include(ch.updatedAt);
        foreach (id; ch.identifiers)
        {
            if (id !in seenId && allIds.length < 24)
            {
                seenId[id] = true;
                allIds ~= id;
            }
        }
    }
    auto buf = appender!string;
    buf.put("Owner " ~ (owner.length ? owner : "default") ~ " rollup");
    if (span.firstTs > 0)
        buf.put(" [" ~ formatDateUtc(span.firstTs) ~ ".." ~ formatDateUtc(span.lastTs) ~ "]");
    buf.put(" — " ~ l2Children.length.to!string ~ " workstream(s): ");
    size_t[] order;
    order.length = l2Children.length;
    foreach (i; 0 .. l2Children.length)
        order[i] = i;
    order.sort!((ia, ib) => l2Children[ia].sourceSpan.lastTs > l2Children[ib].sourceSpan.lastTs
        || (l2Children[ia].sourceSpan.lastTs == l2Children[ib].sourceSpan.lastTs && l2Children[ia].id < l2Children[ib].id));
    foreach (i, oi; order)
    {
        auto ch = l2Children[oi];
        if (i >= 12)
            break;
        if (i > 0)
            buf.put(" ; ");
        auto label = ch.topic.length ? ch.topic : ch.repoId;
        buf.put(label ~ ": " ~ compactOneLine(ch.text, 120));
    }
    extractedIds = allIds;
    return buf.data;
}

final class SummaryTreeStore
{
    string storeDir;
    string owner = "default";
    size_t chunkSize = DefaultChunkSize;
    SummaryNode[] nodes;
    size_t[string] indexById;
    FlatIndex embeddings;
    string[] embeddingRowIds;
    EmbedderConfig embedCfg;

    this(string storeDir = "", string owner = "default", size_t chunkSize = DefaultChunkSize) @trusted
    {
        this.storeDir = storeDir.length ? storeDir : summaryTreeDirPath();
        this.owner = owner.length ? owner : "default";
        this.chunkSize = chunkSize > 0 ? chunkSize : DefaultChunkSize;
        this.embeddings = FlatIndex(EmbedDim, Storage.sq8);
    }

    static SummaryTreeStore load(string storeDir = "", EmbedderConfig ecfg = EmbedderConfig.init) @trusted
    {
        auto dir = storeDir.length ? storeDir : summaryTreeDirPath();
        auto store = new SummaryTreeStore(dir);
        store.embedCfg = ecfg;
        auto np = summaryNodesPath(dir);
        if (!exists(np))
            return store;

        auto root = parseJSON(readText(np));
        if (root.type != JSONType.object)
            return store;
        if ("owner" in root && root["owner"].type == JSONType.string)
            store.owner = root["owner"].str;
        if ("chunk_size" in root && root["chunk_size"].type == JSONType.integer && root["chunk_size"].integer > 0)
            store.chunkSize = cast(size_t) root["chunk_size"].integer;
        if ("embedding_row_ids" in root && root["embedding_row_ids"].type == JSONType.array)
            foreach (el; root["embedding_row_ids"].array)
                if (el.type == JSONType.string)
                    store.embeddingRowIds ~= el.str;
        if ("nodes" in root && root["nodes"].type == JSONType.array)
        {
            foreach (el; root["nodes"].array)
            {
                auto n = nodeFromJson(el);
                if (!n.id.length)
                    continue;
                store.indexById[n.id] = store.nodes.length;
                store.nodes ~= n;
            }
        }
        store.rebuildParentLinks();

        auto ep = summaryEmbeddingsPath(dir);
        if (exists(ep))
        {
            try
            {
                store.embeddings = FlatIndex.load(ep);
            }
            catch (Exception)
            {
                store.embeddings = FlatIndex(EmbedDim, Storage.sq8);
            }
        }
        return store;
    }

    void save() @trusted
    {
        if (!exists(storeDir))
            mkdirRecurse(storeDir);

        JSONValue root;
        root["schema_version"] = cast(long) SummaryTreeSchemaVersion;
        root["owner"] = owner;
        root["chunk_size"] = cast(long) chunkSize;
        JSONValue rowArr = JSONValue.emptyArray;
        foreach (rid; embeddingRowIds)
            rowArr.array ~= JSONValue(rid);
        root["embedding_row_ids"] = rowArr;
        JSONValue arr = JSONValue.emptyArray;
        foreach (ref n; nodes)
            arr.array ~= nodeToJson(n);
        root["nodes"] = arr;

        write(summaryNodesPath(storeDir), root.toPrettyString());
        embeddings.save(summaryEmbeddingsPath(storeDir));
    }

    SummaryNode* findNode(string id) @safe nothrow
    {
        if (auto p = id in indexById)
            return &nodes[*p];
        return null;
    }

    const(SummaryNode)* findNode(string id) const @safe nothrow
    {
        if (auto p = id in indexById)
            return &nodes[*p];
        return null;
    }

    private size_t upsertNode(SummaryNode n) @safe
    {
        if (auto p = n.id in indexById)
        {
            nodes[*p] = n;
            return *p;
        }
        const idx = nodes.length;
        indexById[n.id] = idx;
        nodes ~= n;
        return idx;
    }

    private void linkChild(string parentId, string childId) @safe
    {
        auto par = findNode(parentId);
        auto chi = findNode(childId);
        if (par is null || chi is null)
            return;
        if (!par.childIds.canFind(childId))
            par.childIds ~= childId;
        if (!chi.parentIds.canFind(parentId))
            chi.parentIds ~= parentId;
    }

    void rebuildParentLinks() @safe
    {
        foreach (ref n; nodes)
            n.parentIds = null;
        foreach (ref par; nodes)
            foreach (cid; par.childIds)
                if (auto chi = findNode(cid))
                    if (!chi.parentIds.canFind(par.id))
                        chi.parentIds ~= par.id;
    }

    /// Embed or re-embed a single node's vector inside the `embeddings.hybridvs` sidecar.
    private void embedNode(string nodeId) @trusted
    {
        auto n = findNode(nodeId);
        if (n is null || !n.text.length)
            return;
        auto vec = embedText(n.text, embedCfg);
        if (n.embeddingIndex >= 0 && cast(size_t) n.embeddingIndex < embeddings.count)
        {
            const base = cast(size_t) n.embeddingIndex * embeddings.dim;
            foreach (i; 0 .. embeddings.dim)
                embeddings.vectors[base + i] = vec[i];
        }
        else
        {
            n.embeddingIndex = cast(long) embeddings.count;
            embeddings.add(vec);
            embeddingRowIds ~= n.id;
        }
    }

    private float[] vectorFor(const ref SummaryNode n) const @trusted
    {
        if (n.embeddingIndex >= 0 && cast(size_t) n.embeddingIndex < embeddings.count && embeddings.dim == EmbedDim)
        {
            const base = cast(size_t) n.embeddingIndex * embeddings.dim;
            return embeddings.vectors[base .. base + embeddings.dim].dup;
        }
        return embedLocalDense(n.text);
    }

    /// Ensure L2 and L3 parent nodes exist for `(repoId, topic)`.
    private string ensureL2(string repoId, string topic) @safe
    {
        auto key = (repoId.length ? repoId : "workspace") ~ ":" ~ (topic.length ? topic : "general");
        auto id = "l2:" ~ slugify(repoId.length ? repoId : "workspace", 24) ~ ":" ~ slugify(topic.length ? topic : "general", 32);
        if (findNode(id) is null)
        {
            SummaryNode n;
            n.id = id;
            n.level = 2;
            n.repoId = repoId;
            n.topic = topic;
            n.stale = true;
            n.closed = false;
            n.updatedAt = Clock.currTime.toUnixTime!long();
            n.text = key;
            upsertNode(n);
        }
        auto l3Id = ensureL3();
        linkChild(l3Id, id);
        return id;
    }

    private string ensureL3() @safe
    {
        auto id = "l3:" ~ slugify(owner, 32);
        if (findNode(id) is null)
        {
            SummaryNode n;
            n.id = id;
            n.level = 3;
            n.repoId = "org";
            n.topic = owner;
            n.stale = true;
            n.closed = false;
            n.updatedAt = Clock.currTime.toUnixTime!long();
            n.text = "Owner " ~ owner ~ " rollup";
            upsertNode(n);
        }
        return id;
    }

    /// Mark a node's ancestors as `stale` without rewriting them eagerly.
    size_t markStaleUpward(string nodeId) @safe
    {
        size_t marked;
        string[] stack = [nodeId];
        bool[string] visited;
        while (stack.length)
        {
            auto cur = stack[$ - 1];
            stack.length--;
            auto n = findNode(cur);
            if (n is null)
                continue;
            foreach (pid; n.parentIds)
            {
                if (pid in visited)
                    continue;
                visited[pid] = true;
                if (auto p = findNode(pid))
                {
                    p.stale = true;
                    marked++;
                    stack ~= pid;
                }
            }
        }
        return marked;
    }

    /// Append an immutable L0 node (never rewrites an existing L0 id).
    /// Attaches it to the open L1 chunk for `(repoId, topic)` and lazily closes the chunk
    /// once `childIds.length >= chunkSize` (or `closeChunkNow`).
    /// Returns true if newly inserted, false if ID already existed (strictly immutable).
    bool appendL0(string id, string text, long timestamp, string repoId, string topic,
        string sessionId = "", string sourcePath = "", bool closeChunkNow = false) @trusted
    {
        if (findNode(id) !is null)
            return false; // L0 items are strictly immutable

        SummaryNode l0;
        l0.id = id;
        l0.level = 0;
        l0.text = text;
        l0.sourceSpan = SourceSpan(timestamp, timestamp);
        l0.stale = false;
        l0.closed = true;
        l0.repoId = repoId;
        l0.topic = topic;
        l0.sessionId = sessionId;
        l0.sourcePath = sourcePath;
        l0.updatedAt = timestamp > 0 ? timestamp : Clock.currTime.toUnixTime!long();
        l0.identifiers = extractExactIdentifiers(text, 24);
        l0.contentHash = sha16(text);
        upsertNode(l0);
        embedNode(l0.id);

        auto l2Id = ensureL2(repoId, topic);

        // Locate existing open L1 chunk for (repoId, topic)
        string openL1Id;
        foreach (ref cand; nodes)
        {
            if (cand.level == 1 && !cand.closed && cand.repoId == repoId && cand.topic == topic)
            {
                openL1Id = cand.id;
                break;
            }
        }

        if (!openL1Id.length)
        {
            size_t chunkNum = 1;
            foreach (ref cand; nodes)
                if (cand.level == 1 && cand.repoId == repoId && cand.topic == topic)
                    chunkNum++;
            openL1Id = "l1:" ~ slugify(repoId.length ? repoId : "workspace", 20)
                ~ ":" ~ slugify(topic.length ? topic : "general", 24)
                ~ ":c" ~ format("%03d", chunkNum);
            SummaryNode l1;
            l1.id = openL1Id;
            l1.level = 1;
            l1.repoId = repoId;
            l1.topic = topic;
            l1.sessionId = sessionId;
            l1.sourcePath = sourcePath;
            l1.closed = false;
            l1.stale = true;
            l1.sourceSpan = l0.sourceSpan;
            l1.updatedAt = l0.updatedAt;
            l1.text = "[open chunk " ~ openL1Id ~ "] awaiting threshold";
            upsertNode(l1);
        }

        linkChild(openL1Id, l0.id);
        linkChild(l2Id, openL1Id);

        auto l1p = findNode(openL1Id);
        l1p.sourceSpan.includeSpan(l0.sourceSpan);
        l1p.updatedAt = max(l1p.updatedAt, l0.updatedAt);
        l1p.stale = true;

        if (closeChunkNow || l1p.childIds.length >= chunkSize)
            l1p.closed = true;

        markStaleUpward(openL1Id);
        return true;
    }

    /// Close all open L1 chunks (e.g., end of session/day) and mark ancestors stale.
    size_t closeOpenChunks() @safe
    {
        size_t closedCount;
        foreach (ref n; nodes)
        {
            if (n.level == 1 && !n.closed && n.childIds.length > 0)
            {
                n.closed = true;
                n.stale = true;
                markStaleUpward(n.id);
                closedCount++;
            }
        }
        return closedCount;
    }

    /// Update a non-L0 node's text (or force-flag any node's descendants stale) to simulate/trigger
    /// incremental child revision and propagate `stale` flags upward to ancestors.
    /// Rejects rewriting L0 raw text to enforce immutability.
    bool reviseNodeAndMarkStale(string nodeId, string newText) @trusted
    {
        auto n = findNode(nodeId);
        if (n is null || n.level == 0)
            return false;
        n.text = newText;
        n.identifiers = extractExactIdentifiers(newText, 24);
        n.contentHash = sha16(newText);
        n.updatedAt = Clock.currTime.toUnixTime!long();
        n.stale = false;
        embedNode(nodeId);
        markStaleUpward(nodeId);
        return true;
    }

    /// Explicitly mark a node (e.g., after an L1 append/edit) and all ancestors stale.
    bool flagStale(string nodeId) @safe
    {
        auto n = findNode(nodeId);
        if (n is null)
            return false;
        n.stale = true;
        markStaleUpward(nodeId);
        return true;
    }

    /// Lazily rewrite ONLY stale parents bottom-up (L1 -> L2 -> L3).
    /// Clean nodes are skipped completely. Open L1 chunks below `chunkSize` remain deferred
    /// unless `includeOpenChunks = true`.
    RefreshReport refreshStaleNodes(bool includeOpenChunks = false) @trusted
    {
        RefreshReport rep;
        foreach (ubyte lvl; 1 .. 4)
        {
            string[] targetIds;
            foreach (ref n; nodes)
            {
                if (n.level != lvl)
                    continue;
                if (!n.stale)
                {
                    rep.skippedClean++;
                    rep.skippedIds ~= n.id;
                    continue;
                }
                if (lvl == 1 && !n.closed && !includeOpenChunks)
                {
                    rep.skippedClean++;
                    rep.skippedIds ~= n.id;
                    continue;
                }
                targetIds ~= n.id;
            }

            foreach (nid; targetIds)
            {
                auto n = findNode(nid);
                if (n is null)
                    continue;
                SummaryNode[] kids;
                SourceSpan span;
                foreach (cid; n.childIds)
                    if (auto cp = findNode(cid))
                    {
                        kids ~= *cp;
                        span.includeSpan(cp.sourceSpan);
                        span.include(cp.updatedAt);
                    }
                if (!kids.length)
                {
                    n.stale = false;
                    continue;
                }

                string[] extracted;
                string newText;
                if (lvl == 1)
                    newText = summarizeL1Chunk(kids, n.repoId, n.topic, DefaultL1TargetWords, extracted);
                else if (lvl == 2)
                    newText = summarizeL2Topic(kids, n.repoId, n.topic, extracted);
                else
                    newText = summarizeL3Owner(kids, owner, extracted);

                n.text = newText;
                n.identifiers = extracted;
                n.sourceSpan = span;
                n.updatedAt = max(n.updatedAt, span.lastTs);
                n.contentHash = sha16(n.childIds.join("|") ~ "\n" ~ newText);
                n.stale = false;
                embedNode(nid);

                rep.refreshedIds ~= nid;
                if (lvl == 1)
                    rep.refreshedL1++;
                else if (lvl == 2)
                    rep.refreshedL2++;
                else
                    rep.refreshedL3++;
            }
        }
        return rep;
    }

    size_t countLevel(ubyte lvl) const @safe @nogc pure nothrow
    {
        size_t c;
        foreach (ref n; nodes)
            if (n.level == lvl)
                c++;
        return c;
    }

    size_t countStale() const @safe @nogc pure nothrow
    {
        size_t c;
        foreach (ref n; nodes)
            if (n.stale)
                c++;
        return c;
    }

    size_t countOpenChunks() const @safe @nogc pure nothrow
    {
        size_t c;
        foreach (ref n; nodes)
            if (n.level == 1 && !n.closed)
                c++;
        return c;
    }

    /// Collect all L0 leaf nodes reachable below `nodeId` (capped at `maxLeaves`).
    SummaryNode[] collectLeaves(string nodeId, size_t maxLeaves = 24) const @safe
    {
        SummaryNode[] leaves;
        bool[string] seen;
        string[] stack = [nodeId];
        while (stack.length && leaves.length < maxLeaves)
        {
            auto curId = stack[$ - 1];
            stack.length--;
            if (curId in seen)
                continue;
            seen[curId] = true;
            auto cur = findNode(curId);
            if (cur is null)
                continue;
            if (cur.level == 0)
            {
                leaves ~= SummaryNode(
                    cur.id, cur.level, cur.text, cur.childIds.dup, cur.parentIds.dup,
                    cur.embeddingIndex, cur.sourceSpan, cur.stale, cur.closed,
                    cur.repoId, cur.topic, cur.sessionId, cur.sourcePath,
                    cur.updatedAt, cur.identifiers.dup, cur.contentHash
                );
                continue;
            }
            foreach_reverse (cid; cur.childIds)
                stack ~= cid;
        }
        return leaves;
    }

    /// Return exact-identifier lexical boost in [0, 0.55] so verbatim SHAs/paths/IDs never lose to paraphrase.
    private double scoreNode(const ref SummaryNode n, const(float)[] qvec, const(string)[] qIds,
        const(string)[] qTerms, out double cosOut, out double lexOut) const @trusted
    {
        auto nvec = vectorFor(n);
        cosOut = cast(double) cosineSimilarity(qvec, nvec);
        double lex = 0.0;
        auto low = n.text.toLower();
        foreach (id; qIds)
        {
            if (n.text.canFind(id) || n.identifiers.canFind(id))
                lex += 0.35;
        }
        size_t matchedTerms;
        foreach (t; qTerms)
            if (low.canFind(t))
                matchedTerms++;
        if (qTerms.length)
            lex += 0.22 * (cast(double) matchedTerms / cast(double) qTerms.length);
        lexOut = min(0.65, lex);
        return cosOut + lexOut;
    }

    /// Coarse-to-fine descent retrieval:
    ///   1. Score all L3 and L2 nodes (few nodes).
    ///   2. Take top `beam` clearing `weakThreshold` at highest matching level.
    ///   3. Descend into children, re-scoring and keeping top `beam`.
    ///   4. Stop at `strongThreshold` or L0, returning full traversal paths.
    TreeQueryResult query(string queryText, TreeQueryOptions opts = TreeQueryOptions.init) const @trusted
    {
        import std.datetime.stopwatch : StopWatch, AutoStart;

        auto sw = StopWatch(AutoStart.yes);
        TreeQueryResult res;
        res.query = queryText;
        if (!queryText.strip.length || !nodes.length)
            return res;

        const beam = opts.beam > 0 ? opts.beam : 3;
        auto qvec = embedText(queryText, embedCfg);
        auto qIds = extractExactIdentifiers(queryText, 12);
        auto qTerms = uniqueTokens(queryText);

        bool[string] scoredSet;
        size_t charsRead;
        void accountNode(const(SummaryNode)* np)
        {
            if (np is null || (np.id in scoredSet))
                return;
            scoredSet[np.id] = true;
            charsRead += np.text.length;
        }

        // Step 1: Score all L3 and L2 nodes
        struct Candidate
        {
            const(SummaryNode)* node;
            double score;
            double cosine;
            double lex;
            TraversalStep[] pathSoFar;
        }

        Candidate[] l3Cands;
        Candidate[] l2Cands;
        foreach (ref n; nodes)
        {
            if (n.level != 3 && n.level != 2)
                continue;
            if (!opts.includeStale && n.stale)
                continue;
            accountNode(&n);
            double cs, lx;
            const sc = scoreNode(n, qvec, qIds, qTerms, cs, lx);
            TraversalStep step = TraversalStep(n.id, "", n.level, sc, cs, lx, "seed",
                n.repoId, n.topic, n.stale, compactOneLine(n.text, 140));
            if (n.level == 3)
                l3Cands ~= Candidate(&n, sc, cs, lx, [step]);
            else
                l2Cands ~= Candidate(&n, sc, cs, lx, [step]);
        }

        l3Cands.sort!((a, b) => a.score > b.score || (a.score == b.score && a.node.id < b.node.id));
        l2Cands.sort!((a, b) => a.score > b.score || (a.score == b.score && a.node.id < b.node.id));

        // Pick highest level clearing weak threshold (keep L2 candidates scored for visibility + fallback)
        Candidate[] frontier;
        foreach (c; l3Cands)
        {
            auto st = c.pathSoFar[0];
            if (c.score >= opts.weakThreshold && frontier.length < beam)
            {
                st.decision = "descend";
                c.pathSoFar[0] = st;
                frontier ~= c;
            }
            else
                st.decision = c.score >= opts.weakThreshold ? "pruned_beam" : "pruned_weak";
            res.visited ~= st;
        }

        // Seed L2 candidates directly when L3 had no hit clearing weak threshold or when L2 directly matches well
        if (!frontier.length)
        {
            foreach (c; l2Cands)
            {
                auto st = c.pathSoFar[0];
                if (c.score >= opts.weakThreshold && frontier.length < beam)
                {
                    st.decision = "descend";
                    c.pathSoFar[0] = st;
                    frontier ~= c;
                }
                else
                    st.decision = c.score >= opts.weakThreshold ? "pruned_beam" : "pruned_weak";
                res.visited ~= st;
            }
        }
        else
        {
            // Expand L3 -> L2 once while also letting strong L2 nodes survive even if L3 text was brief
            Candidate[] nextFrontier;
            bool[string] seenL2;
            foreach (parent; frontier)
            {
                foreach (cid; parent.node.childIds)
                {
                    auto cp = findNode(cid);
                    if (cp is null || (!opts.includeStale && cp.stale))
                        continue;
                    seenL2[cid] = true;
                    accountNode(cp);
                    double cs, lx;
                    const sc = scoreNode(*cp, qvec, qIds, qTerms, cs, lx);
                    auto st = TraversalStep(cp.id, parent.node.id, cp.level, sc, cs, lx, "seed",
                        cp.repoId, cp.topic, cp.stale, compactOneLine(cp.text, 140));
                    auto path = parent.pathSoFar.dup ~ st;
                    nextFrontier ~= Candidate(cp, sc, cs, lx, path);
                }
            }
            nextFrontier.sort!((a, b) => a.score > b.score || (a.score == b.score && a.node.id < b.node.id));
            Candidate[] keptL2;
            foreach (ref c; nextFrontier)
            {
                auto st = c.pathSoFar[$ - 1];
                if (c.score >= opts.weakThreshold && keptL2.length < beam)
                {
                    st.decision = c.score >= opts.strongThreshold ? "stop_strong" : "descend";
                    c.pathSoFar[$ - 1] = st;
                    keptL2 ~= c;
                }
                else
                    st.decision = c.score >= opts.weakThreshold ? "pruned_beam" : "pruned_weak";
                res.visited ~= st;
            }
            frontier = keptL2;
        }

        // Step 3-4: Iteratively descend down to L1 -> L0 (stopping on strong threshold or L0)
        TraversalPath[] completed;
        while (frontier.length)
        {
            Candidate[] nextLevel;
            foreach (cand; frontier)
            {
                auto lastStep = cand.pathSoFar[$ - 1];
                const isRootBypass = cand.node.level == 3;
                if (!isRootBypass && (cand.score >= opts.strongThreshold && cand.node.level <= 1))
                {
                    lastStep.decision = "stop_strong";
                    cand.pathSoFar[$ - 1] = lastStep;
                    completed ~= TraversalPath(cand.pathSoFar, cand.node.id, cand.node.level, cand.score, "strong_threshold");
                    continue;
                }
                if (cand.node.level == 0)
                {
                    lastStep.decision = "stop_leaf";
                    cand.pathSoFar[$ - 1] = lastStep;
                    completed ~= TraversalPath(cand.pathSoFar, cand.node.id, 0, cand.score, "leaf");
                    continue;
                }
                if (!cand.node.childIds.length)
                {
                    lastStep.decision = "stop_no_children";
                    cand.pathSoFar[$ - 1] = lastStep;
                    completed ~= TraversalPath(cand.pathSoFar, cand.node.id, cand.node.level, cand.score, "no_children");
                    continue;
                }

                Candidate[] localKids;
                foreach (cid; cand.node.childIds)
                {
                    auto cp = findNode(cid);
                    if (cp is null || (!opts.includeStale && cp.stale))
                        continue;
                    accountNode(cp);
                    double cs, lx;
                    const sc = scoreNode(*cp, qvec, qIds, qTerms, cs, lx);
                    auto st = TraversalStep(cp.id, cand.node.id, cp.level, sc, cs, lx, "seed",
                        cp.repoId, cp.topic, cp.stale, compactOneLine(cp.text, 140));
                    localKids ~= Candidate(cp, sc, cs, lx, cand.pathSoFar.dup ~ st);
                }
                localKids.sort!((a, b) => a.score > b.score || (a.score == b.score && a.node.id < b.node.id));

                size_t keptForParent;
                foreach (ref kc; localKids)
                {
                    auto st = kc.pathSoFar[$ - 1];
                    if (kc.score >= opts.weakThreshold && keptForParent < beam)
                    {
                        st.decision = kc.node.level == 0 ? "stop_leaf"
                            : (kc.score >= opts.strongThreshold && kc.node.level <= 1 ? "stop_strong" : "descend");
                        kc.pathSoFar[$ - 1] = st;
                        nextLevel ~= kc;
                        keptForParent++;
                    }
                    else
                    {
                        st.decision = kc.score >= opts.weakThreshold ? "pruned_beam" : "pruned_weak";
                    }
                    res.visited ~= st;
                }
                if (keptForParent == 0)
                {
                    lastStep.decision = "stop_no_children";
                    cand.pathSoFar[$ - 1] = lastStep;
                    completed ~= TraversalPath(cand.pathSoFar, cand.node.id, cand.node.level, cand.score, "children_below_weak");
                }
            }

            if (!nextLevel.length)
                break;
            nextLevel.sort!((a, b) => a.score > b.score || (a.score == b.score && a.node.id < b.node.id));
            if (nextLevel.length > beam)
            {
                foreach (ref dropped; nextLevel[beam .. $])
                {
                    auto st = dropped.pathSoFar[$ - 1];
                    st.decision = "pruned_beam";
                    res.visited ~= st;
                }
                nextLevel.length = beam;
            }
            frontier = nextLevel;
        }

        // Fallback when nothing cleared weak threshold at L3/L2: return top L2 as weak hint
        if (!completed.length && l2Cands.length)
        {
            auto best = l2Cands[0];
            best.pathSoFar[0].decision = "stop_no_children";
            completed ~= TraversalPath(best.pathSoFar, best.node.id, best.node.level, best.score, "weak_fallback");
        }

        completed.sort!((a, b) => a.finalScore > b.finalScore || (a.finalScore == b.finalScore && a.finalNodeId < b.finalNodeId));
        res.paths = completed;
        res.nodesScored = scoredSet.length;
        res.charsRead = charsRead;
        res.latencyMs = cast(double) sw.peek().total!"usecs" / 1000.0;
        return res;
    }

    /// Flat brute-force baseline over all nodes of `targetLevel` (used by benchmark).
    TreeQueryResult queryFlatLevel(string queryText, ubyte targetLevel, size_t topK = 3) const @trusted
    {
        import std.datetime.stopwatch : StopWatch, AutoStart;

        auto sw = StopWatch(AutoStart.yes);
        TreeQueryResult res;
        res.query = queryText;
        auto qvec = embedText(queryText, embedCfg);
        auto qIds = extractExactIdentifiers(queryText, 12);
        auto qTerms = uniqueTokens(queryText);

        struct FlatHit
        {
            const(SummaryNode)* node;
            double score;
            double cos;
            double lex;
        }

        FlatHit[] all;
        size_t charsRead;
        foreach (ref n; nodes)
        {
            if (n.level != targetLevel)
                continue;
            charsRead += n.text.length;
            double cs, lx;
            const sc = scoreNode(n, qvec, qIds, qTerms, cs, lx);
            all ~= FlatHit(&n, sc, cs, lx);
        }
        all.sort!((a, b) => a.score > b.score || (a.score == b.score && a.node.id < b.node.id));
        const take = min(topK, all.length);
        foreach (h; all[0 .. take])
        {
            auto step = TraversalStep(h.node.id, "", targetLevel, h.score, h.cos, h.lex,
                targetLevel == 0 ? "stop_leaf" : "stop_strong",
                h.node.repoId, h.node.topic, h.node.stale, compactOneLine(h.node.text, 140));
            res.paths ~= TraversalPath([step], h.node.id, targetLevel, h.score, "flat");
            res.visited ~= step;
        }
        res.nodesScored = all.length;
        res.charsRead = charsRead;
        res.latencyMs = cast(double) sw.peek().total!"usecs" / 1000.0;
        return res;
    }
}

private string repoIdFromWorkspace(string workspace, string harness) @safe
{
    auto ws = workspace.strip;
    if (!ws.length)
        return harness.length ? harness : "general";
    auto norm = ws;
    while (norm.length > 1 && (norm[$ - 1] == '/' || norm[$ - 1] == '\\'))
        norm = norm[0 .. $ - 1];
    // Extract trailing `owner/repo` when path contains github.com / gitlab.com, else basename
    foreach (host; ["github.com\\", "github.com/", "gitlab.com\\", "gitlab.com/"])
    {
        auto p = norm.toLower().indexOf(host);
        if (p >= 0)
        {
            auto tail = norm[p + host.length .. $];
            auto buf = appender!string;
            foreach (c; tail)
                buf.put(c == '\\' ? '/' : c);
            return buf.data;
        }
    }
    return baseName(norm);
}

/// Build or incrementally append the L0–L3 summary tree from ChatAtlas `catalog.sqlite`.
TreeBuildReport buildTreeFromCatalog(TreeBuildOptions opts = TreeBuildOptions.init) @trusted
{
    auto storeDir = summaryTreeDirPath(opts.dataDir);
    auto cfg = loadAtlasConfig();
    auto store = opts.force ? new SummaryTreeStore(storeDir, opts.owner, opts.chunkSize)
        : SummaryTreeStore.load(storeDir, cfg.embedder);
    if (opts.owner.length)
        store.owner = opts.owner;
    if (opts.chunkSize > 0)
        store.chunkSize = opts.chunkSize;

    TreeBuildReport rep;
    rep.storeDir = storeDir;
    const beforeL1 = store.countLevel(1);

    auto dbPath = opts.dataDir.length ? buildPath(opts.dataDir, "catalog.sqlite") : catalogDbPath();
    if (exists(dbPath))
    {
        auto db = new SqliteDb(dbPath, SQLITE_OPEN_READONLY);
        scope (exit)
            db.close();

        string sql = `SELECT m.session_id, m.msg_idx, m.role, m.text, COALESCE(NULLIF(m.timestamp, 0), s.updated_at),
                s.harness, s.workspace, s.title, s.source_path
            FROM messages m
            JOIN sessions s ON s.session_id = m.session_id`;
        if (opts.sinceEpoch > 0)
            sql ~= " WHERE COALESCE(NULLIF(m.timestamp, 0), s.updated_at) >= ?1";
        sql ~= " ORDER BY s.workspace, s.title, m.session_id, m.msg_idx ASC;";

        auto st = db.prepare(sql);
        scope (exit)
            st.finalize();
        if (opts.sinceEpoch > 0)
            st.bindLong(1, opts.sinceEpoch);

        while (st.stepRow())
        {
            auto sid = st.colText(0);
            auto midx = st.colLong(1);
            auto role = st.colText(2);
            auto txt = st.colText(3);
            auto ts = st.colLong(4);
            auto harness = st.colText(5);
            auto ws = st.colText(6);
            auto title = st.colText(7);
            auto sp = st.colText(8);

            auto repoId = repoIdFromWorkspace(ws, harness);
            auto topic = title.length ? compactOneLine(title, 64) : repoId;
            auto l0Id = "l0:" ~ sha16(sid ~ ":" ~ midx.to!string ~ ":" ~ role ~ ":" ~ ts.to!string);
            auto formatted = "[" ~ role ~ "] " ~ (txt.length > 4000 ? txt[0 .. 4000] : txt);
            if (store.appendL0(l0Id, formatted, ts, repoId, topic, sid, sp, false))
                rep.addedL0++;
            else
                rep.skippedExistingL0++;
        }
    }

    if (opts.closeAllChunks)
        store.closeOpenChunks();

    auto rrep = store.refreshStaleNodes(false);
    store.save();

    rep.createdL1 = store.countLevel(1) >= beforeL1 ? (store.countLevel(1) - beforeL1) : 0;
    rep.refreshedNodes = rrep.totalRefreshed();
    rep.openChunks = store.countOpenChunks();
    rep.totalL0 = store.countLevel(0);
    rep.totalL1 = store.countLevel(1);
    rep.totalL2 = store.countLevel(2);
    rep.totalL3 = store.countLevel(3);
    rep.staleCount = store.countStale();
    return rep;
}

/// Deterministic fixture corpus for repeatable benchmark & regression checks.
SummaryTreeStore buildFixtureTree(string storeDir, out BenchmarkCase[] cases) @trusted
{
    auto store = new SummaryTreeStore(storeDir, "ryan", 3);
    long t0 = 1796083200; // 2026-12-01T00:00:00Z

    struct RawSeed
    {
        string id;
        long offsetDays;
        string repo;
        string topic;
        string text;
    }

    static immutable RawSeed[] seeds = [
        // Topic 1: view-check rename & SHA
        RawSeed("l0:vc-01", 0, "dev-centr/chat-atlas", "view-check-rename",
            "User asked to audit layout validation helper before release in source/chat_atlas/gui.d."),
        RawSeed("l0:vc-02", 1, "dev-centr/chat-atlas", "view-check-rename",
            "Renamed view-check to layout-audit in commit SHA a7f3c91 touching source/chat_atlas/gui.d and help.kdl."),
        RawSeed("l0:vc-03", 1, "dev-centr/chat-atlas", "view-check-rename",
            "Verified --self-test passed with 0 layout issues after commit a7f3c91 on 2026-12-02."),
        RawSeed("l0:vc-04", 2, "dev-centr/chat-atlas", "view-check-rename",
            "Documented layout-audit flag in CHANGELOG.adoc and closed tracking issue #418."),
        // Topic 2: worktree placement (includes dated contradiction!)
        RawSeed("l0:wt-01", 0, "dev-centr/agent-rules", "worktree-placement",
            "2026-12-01 decision: always use CODE_ROOT/.worktrees for temporary git worktrees across repos."),
        RawSeed("l0:wt-02", 1, "dev-centr/agent-rules", "worktree-placement",
            "Ran into colliding repo names inside CODE_ROOT/.worktrees during parallel agent waves."),
        RawSeed("l0:wt-03", 1, "dev-centr/agent-rules", "worktree-placement",
            "Checked git-worktrees skill docs and Rundock card teardown ordering."),
        RawSeed("l0:wt-04", 5, "dev-centr/agent-rules", "worktree-placement",
            "2026-12-06 decision: switched worktree placement to org-scoped .worktrees/<repo>-<purpose-slug>, never use CODE_ROOT/.worktrees."),
        RawSeed("l0:wt-05", 5, "dev-centr/agent-rules", "worktree-placement",
            "Updated skills/git-worktrees/SKILL.md and commit 9d42e18 to enforce org-scoped worktrees."),
        // Topic 3: quota exhaustion window
        RawSeed("l0:qt-01", 2, "dev-centr/agent-bus", "quota-resume",
            "Worker pool ran heavy sweeps across 14 repos on 2026-12-03 morning."),
        RawSeed("l0:qt-02", 2, "dev-centr/agent-bus", "quota-resume",
            "Quota run out at 2026-12-03T14:22Z on shared 5-hour rolling window; paused workers cleanly."),
        RawSeed("l0:qt-03", 3, "dev-centr/agent-bus", "quota-resume",
            "Added agent-bus quota-resume trigger referencing session UUID b8e4-9102 and checkpoint file state/resume.kdl."),
        // Topic 4: Windows PATH truncation
        RawSeed("l0:wp-01", 3, "dev-centr/harness", "windows-path-safety",
            "Explorer truncated User PATH at 2047 characters dropping ldc2 and dub from child processes."),
        RawSeed("l0:wp-02", 4, "dev-centr/harness", "windows-path-safety",
            "Added startup comparison of process PATH against Registry Machine+User PATH in src/path_guard.d."),
        RawSeed("l0:wp-03", 4, "dev-centr/harness", "windows-path-safety",
            "Linked reference doc windows-path-truncation in UI warning banner commit 3c7b881."),
        // Topic 5: Named Pipe IPC
        RawSeed("l0:ip-01", 1, "dev-centr/chat-atlas", "named-pipe-ipc",
            "Designed NDJSON IPC endpoint \\\\.\\pipe\\devcentr-chat-atlas-v1 in source/chat_atlas/ipc.d."),
        RawSeed("l0:ip-02", 2, "dev-centr/chat-atlas", "named-pipe-ipc",
            "Implemented ping, status, search, reindex, get_session, list_connectors, and shutdown handlers."),
        RawSeed("l0:ip-03", 2, "dev-centr/chat-atlas", "named-pipe-ipc",
            "Tested concurrent client reconnects using WaitNamedPipeW with 2000ms timeout."),
        // Topic 6: SQLite FTS5 offload
        RawSeed("l0:ft-01", 4, "dev-centr/chat-atlas", "sqlite-fts5-offload",
            "Opened Hermes state.db and Grok Bot session_search.sqlite strictly read-only in sqlite_dyn.d."),
        RawSeed("l0:ft-02", 4, "dev-centr/chat-atlas", "sqlite-fts5-offload",
            "Used temp snapshot copy fallback for locked WAL DBs below 128MB cap; URI immutable above 128MB."),
        RawSeed("l0:ft-03", 5, "dev-centr/chat-atlas", "sqlite-fts5-offload",
            "Verified bm25 RRF fusion boosts fresh hits with 14-day exponential recency decay."),
        // Topic 7: Vibrato UI alignment
        RawSeed("l0:vb-01", 6, "dev-centr/vibrato", "vibrato-button-sizing",
            "Reported button sizing mismatch between light mode and dark mode settings cog in Vibrato."),
        RawSeed("l0:vb-02", 6, "dev-centr/vibrato", "vibrato-button-sizing",
            "Root cause traced to ButtonWrap intrinsic width calculation and stale DUI padding tokens."),
        RawSeed("l0:vb-03", 7, "dev-centr/vibrato", "vibrato-button-sizing",
            "Fixed in commit f04e6a2 and bumped dui to 0.8.5 with cross-stack staggered theme transitions."),
        // Topic 8: Packaging & Homebrew/WinGet
        RawSeed("l0:pk-01", 7, "dev-centr/chat-atlas", "packaging-release",
            "Configured Ibex installer.kdl with Start Menu shortcut Chat Atlas and WinGet id DevCentr.ChatAtlas."),
        RawSeed("l0:pk-02", 8, "dev-centr/chat-atlas", "packaging-release",
            "Added packaging/generate-homebrew-formula.sh emitting SHA256SUMS formulas for dev-centr/homebrew-tap."),
        RawSeed("l0:pk-03", 8, "dev-centr/chat-atlas", "packaging-release",
            "Verified release workflow uses actions/checkout@v5 and GitHub Free org-secret public-repo guard."),
    ];

    foreach (idx, s; seeds)
    {
        // Realistic multi-line harness transcript/tool-output turn (~1.1 KB at L0)
        // so bounded L1 summaries (~200 words) genuinely compress raw L0 transcripts.
        auto rawVerbosity = s.text ~ "\n"
            ~ "[tool-log] workspace=Z:\\code\\github.com\\" ~ s.repo
            ~ " topic=" ~ s.topic
            ~ " turn=" ~ (idx + 1).to!string
            ~ " status=ok duration_ms=142 stdout=\"checked build inputs, verified cache entries, "
            ~ "evaluated dependency graph nodes, inspected diagnostic output lines, confirmed no unrelated files modified, "
            ~ "recorded checkpoint state and elapsed runner metrics for session replay and audit trail. "
            ~ "Completed verification pass over compiler warnings, linker diagnostics, manifest versions, dependency locks, "
            ~ "module imports, formatting rules, encoding checks, and clean staging tree boundaries across repository folders. "
            ~ "No regressions observed during incremental pass; retained structured summary metadata and child pointers for later lookup.\"";
        store.appendL0(s.id, rawVerbosity, t0 + s.offsetDays * 86_400L, s.repo, s.topic, s.topic, "fixture:" ~ s.repo, false);
    }
    store.closeOpenChunks();
    store.refreshStaleNodes(false);

    cases = [
        BenchmarkCase("q1", "which SHA renamed view-check", ["a7f3c91"], 0, "exact_id"),
        BenchmarkCase("q2", "what did we decide about worktree placement", ["org-scoped", ".worktrees/"], 2, "contradiction"),
        BenchmarkCase("q3", "when did the quota run out", ["2026-12-03T14:22Z"], 0, "incident"),
        BenchmarkCase("q4", "which commit fixed Windows PATH truncation UI banner", ["3c7b881"], 0, "exact_id"),
        BenchmarkCase("q5", "what named pipe does chat-atlas expose", ["devcentr-chat-atlas-v1"], 1, "exact_id"),
        BenchmarkCase("q6", "how are locked SQLite WAL DBs above 128MB opened", ["immutable"], 0, "exact_id"),
        BenchmarkCase("q7", "what commit fixed Vibrato settings cog button mismatch", ["f04e6a2"], 0, "exact_id"),
        BenchmarkCase("q8", "where is the Homebrew formula generator script", ["generate-homebrew-formula.sh"], 1, "exact_id"),
        BenchmarkCase("q9", "which issue tracked layout-audit docs", ["#418"], 0, "exact_id"),
        BenchmarkCase("q10", "which session UUID is referenced by quota-resume", ["b8e4-9102"], 0, "exact_id"),
    ];
    return store;
}

private bool resultContainsAny(const(SummaryTreeStore) store, const ref TreeQueryResult res, const(string)[] tokens) @safe
{
    foreach (ref p; res.paths)
    {
        foreach (ref st; p.steps)
        {
            if (auto np = store.findNode(st.nodeId))
            {
                auto low = np.text.toLower();
                foreach (tok; tokens)
                    if (low.canFind(tok.toLower()))
                        return true;
            }
        }
    }
    return false;
}

private bool top1ContainsAny(const(SummaryTreeStore) store, const ref TreeQueryResult res, const(string)[] tokens) @safe
{
    if (!res.paths.length)
        return false;
    foreach (ref st; res.paths[0].steps)
    {
        if (auto np = store.findNode(st.nodeId))
        {
            auto low = np.text.toLower();
            foreach (tok; tokens)
                if (low.canFind(tok.toLower()))
                    return true;
        }
    }
    return false;
}

/// Run reproducible comparison: layered L3->L0 descent vs flat L1 vs flat L0.
BenchmarkReport runTreeBenchmark(const(SummaryTreeStore) store, const(BenchmarkCase)[] cases,
    TreeQueryOptions opts = TreeQueryOptions.init) @trusted
{
    BenchmarkReport rep;
    rep.nodeCountL0 = store.countLevel(0);
    rep.nodeCountL1 = store.countLevel(1);
    rep.nodeCountL2 = store.countLevel(2);
    rep.nodeCountL3 = store.countLevel(3);
    rep.beam = opts.beam > 0 ? opts.beam : 3;
    rep.weakThreshold = opts.weakThreshold;
    rep.strongThreshold = opts.strongThreshold;

    rep.layered.strategy = "layered_l3_l0";
    rep.flatL1.strategy = "flat_l1";
    rep.flatL0.strategy = "flat_l0";
    const n = cases.length;
    rep.layered.caseCount = n;
    rep.flatL1.caseCount = n;
    rep.flatL0.caseCount = n;
    if (!n)
        return rep;

    double lHit = 0, lTop1 = 0, lChars = 0, lNodes = 0, lMs = 0;
    double f1Hit = 0, f1Top1 = 0, f1Chars = 0, f1Nodes = 0, f1Ms = 0;
    double f0Hit = 0, f0Top1 = 0, f0Chars = 0, f0Nodes = 0, f0Ms = 0;

    foreach (ref c; cases)
    {
        auto lr = store.query(c.query, opts);
        auto r1 = store.queryFlatLevel(c.query, 1, opts.beam);
        auto r0 = store.queryFlatLevel(c.query, 0, opts.beam);

        const lh = resultContainsAny(store, lr, c.expectedTokens);
        const h1 = resultContainsAny(store, r1, c.expectedTokens);
        const h0 = resultContainsAny(store, r0, c.expectedTokens);

        lHit += lh ? 1.0 : 0.0;
        f1Hit += h1 ? 1.0 : 0.0;
        f0Hit += h0 ? 1.0 : 0.0;

        lTop1 += top1ContainsAny(store, lr, c.expectedTokens) ? 1.0 : 0.0;
        f1Top1 += top1ContainsAny(store, r1, c.expectedTokens) ? 1.0 : 0.0;
        f0Top1 += top1ContainsAny(store, r0, c.expectedTokens) ? 1.0 : 0.0;

        lChars += lr.charsRead;
        f1Chars += r1.charsRead;
        f0Chars += r0.charsRead;

        lNodes += lr.nodesScored;
        f1Nodes += r1.nodesScored;
        f0Nodes += r0.nodesScored;

        lMs += lr.latencyMs;
        f1Ms += r1.latencyMs;
        f0Ms += r0.latencyMs;

        rep.cases ~= BenchmarkCaseResult(c.id, c.category, lh, h1, h0,
            lr.charsRead, r1.charsRead, r0.charsRead, lr.nodesScored);
    }

    const dn = cast(double) n;
    rep.layered.recallAtK = lHit / dn;
    rep.layered.top1Accuracy = lTop1 / dn;
    rep.layered.avgCharsRead = lChars / dn;
    rep.layered.avgTokensRead = (lChars / dn) / 4.0;
    rep.layered.avgNodesScored = lNodes / dn;
    rep.layered.avgLatencyMs = lMs / dn;

    rep.flatL1.recallAtK = f1Hit / dn;
    rep.flatL1.top1Accuracy = f1Top1 / dn;
    rep.flatL1.avgCharsRead = f1Chars / dn;
    rep.flatL1.avgTokensRead = (f1Chars / dn) / 4.0;
    rep.flatL1.avgNodesScored = f1Nodes / dn;
    rep.flatL1.avgLatencyMs = f1Ms / dn;

    rep.flatL0.recallAtK = f0Hit / dn;
    rep.flatL0.top1Accuracy = f0Top1 / dn;
    rep.flatL0.avgCharsRead = f0Chars / dn;
    rep.flatL0.avgTokensRead = (f0Chars / dn) / 4.0;
    rep.flatL0.avgNodesScored = f0Nodes / dn;
    rep.flatL0.avgLatencyMs = f0Ms / dn;
    return rep;
}

// ---------------------------------------------------------------------------
// JSON codecs
// ---------------------------------------------------------------------------

JSONValue nodeToJson(const ref SummaryNode n) @safe
{
    JSONValue j;
    j["id"] = n.id;
    j["level"] = cast(long) n.level;
    j["text"] = n.text;
    JSONValue[] cids;
    foreach (c; n.childIds)
        cids ~= JSONValue(c);
    j["child_ids"] = cids;
    JSONValue[] pids;
    foreach (p; n.parentIds)
        pids ~= JSONValue(p);
    j["parent_ids"] = pids;
    j["embedding_index"] = n.embeddingIndex;
    JSONValue sp;
    sp["first"] = n.sourceSpan.firstTs;
    sp["last"] = n.sourceSpan.lastTs;
    j["source_span"] = sp;
    j["stale"] = n.stale;
    j["closed"] = n.closed;
    j["repo_id"] = n.repoId;
    j["topic"] = n.topic;
    j["session_id"] = n.sessionId;
    j["source_path"] = n.sourcePath;
    j["updated_at"] = n.updatedAt;
    JSONValue[] ids;
    foreach (x; n.identifiers)
        ids ~= JSONValue(x);
    j["identifiers"] = ids;
    j["content_hash"] = n.contentHash;
    return j;
}

SummaryNode nodeFromJson(JSONValue j) @trusted
{
    SummaryNode n;
    if (j.type != JSONType.object)
        return n;
    if ("id" in j && j["id"].type == JSONType.string) n.id = j["id"].str;
    if ("level" in j && j["level"].type == JSONType.integer) n.level = cast(ubyte) j["level"].integer;
    if ("text" in j && j["text"].type == JSONType.string) n.text = j["text"].str;
    if ("child_ids" in j && j["child_ids"].type == JSONType.array)
        foreach (c; j["child_ids"].array)
            if (c.type == JSONType.string)
                n.childIds ~= c.str;
    if ("parent_ids" in j && j["parent_ids"].type == JSONType.array)
        foreach (p; j["parent_ids"].array)
            if (p.type == JSONType.string)
                n.parentIds ~= p.str;
    if ("embedding_index" in j && j["embedding_index"].type == JSONType.integer)
        n.embeddingIndex = j["embedding_index"].integer;
    if ("source_span" in j && j["source_span"].type == JSONType.object)
    {
        auto sp = j["source_span"];
        if ("first" in sp && sp["first"].type == JSONType.integer) n.sourceSpan.firstTs = sp["first"].integer;
        if ("last" in sp && sp["last"].type == JSONType.integer) n.sourceSpan.lastTs = sp["last"].integer;
    }
    if ("stale" in j && (j["stale"].type == JSONType.true_ || j["stale"].type == JSONType.false_))
        n.stale = j["stale"].boolean;
    if ("closed" in j && (j["closed"].type == JSONType.true_ || j["closed"].type == JSONType.false_))
        n.closed = j["closed"].boolean;
    if ("repo_id" in j && j["repo_id"].type == JSONType.string) n.repoId = j["repo_id"].str;
    if ("topic" in j && j["topic"].type == JSONType.string) n.topic = j["topic"].str;
    if ("session_id" in j && j["session_id"].type == JSONType.string) n.sessionId = j["session_id"].str;
    if ("source_path" in j && j["source_path"].type == JSONType.string) n.sourcePath = j["source_path"].str;
    if ("updated_at" in j && j["updated_at"].type == JSONType.integer) n.updatedAt = j["updated_at"].integer;
    if ("identifiers" in j && j["identifiers"].type == JSONType.array)
        foreach (x; j["identifiers"].array)
            if (x.type == JSONType.string)
                n.identifiers ~= x.str;
    if ("content_hash" in j && j["content_hash"].type == JSONType.string) n.contentHash = j["content_hash"].str;
    return n;
}

JSONValue buildReportToJson(const ref TreeBuildReport r) @safe
{
    JSONValue j;
    j["store_dir"] = r.storeDir;
    j["added_l0"] = cast(long) r.addedL0;
    j["skipped_existing_l0"] = cast(long) r.skippedExistingL0;
    j["created_l1"] = cast(long) r.createdL1;
    j["refreshed_nodes"] = cast(long) r.refreshedNodes;
    j["open_chunks"] = cast(long) r.openChunks;
    j["total_l0"] = cast(long) r.totalL0;
    j["total_l1"] = cast(long) r.totalL1;
    j["total_l2"] = cast(long) r.totalL2;
    j["total_l3"] = cast(long) r.totalL3;
    j["stale_count"] = cast(long) r.staleCount;
    return j;
}

JSONValue refreshReportToJson(const ref RefreshReport r) @safe
{
    JSONValue j;
    j["refreshed_l1"] = cast(long) r.refreshedL1;
    j["refreshed_l2"] = cast(long) r.refreshedL2;
    j["refreshed_l3"] = cast(long) r.refreshedL3;
    j["total_refreshed"] = cast(long) r.totalRefreshed();
    j["skipped_clean"] = cast(long) r.skippedClean;
    JSONValue[] rids;
    foreach (id; r.refreshedIds)
        rids ~= JSONValue(id);
    j["refreshed_ids"] = rids;
    return j;
}

JSONValue traversalStepToJson(const ref TraversalStep s) @safe
{
    JSONValue j;
    j["node_id"] = s.nodeId;
    j["parent_id"] = s.parentId;
    j["level"] = cast(long) s.level;
    j["score"] = s.score;
    j["cosine"] = s.cosine;
    j["lexical_boost"] = s.lexicalBoost;
    j["decision"] = s.decision;
    j["repo_id"] = s.repoId;
    j["topic"] = s.topic;
    j["stale"] = s.stale;
    j["excerpt"] = s.excerpt;
    return j;
}

JSONValue treeQueryResultToJson(const ref TreeQueryResult r) @safe
{
    JSONValue j;
    j["query"] = r.query;
    j["nodes_scored"] = cast(long) r.nodesScored;
    j["chars_read"] = cast(long) r.charsRead;
    j["tokens_read_est"] = cast(double) r.charsRead / 4.0;
    j["latency_ms"] = r.latencyMs;
    JSONValue[] paths;
    foreach (ref p; r.paths)
    {
        JSONValue jp;
        jp["final_node_id"] = p.finalNodeId;
        jp["final_level"] = cast(long) p.finalLevel;
        jp["final_score"] = p.finalScore;
        jp["stopped_reason"] = p.stoppedReason;
        JSONValue[] steps;
        foreach (ref st; p.steps)
            steps ~= traversalStepToJson(st);
        jp["steps"] = steps;
        paths ~= jp;
    }
    j["paths"] = paths;
    JSONValue[] vis;
    foreach (ref st; r.visited)
        vis ~= traversalStepToJson(st);
    j["visited"] = vis;
    return j;
}

private JSONValue strategyToJson(const ref StrategyMetrics m) @safe
{
    JSONValue j;
    j["strategy"] = m.strategy;
    j["case_count"] = cast(long) m.caseCount;
    j["recall_at_k"] = m.recallAtK;
    j["top1_accuracy"] = m.top1Accuracy;
    j["avg_chars_read"] = m.avgCharsRead;
    j["avg_tokens_read"] = m.avgTokensRead;
    j["avg_nodes_scored"] = m.avgNodesScored;
    j["avg_latency_ms"] = m.avgLatencyMs;
    return j;
}

JSONValue benchmarkReportToJson(const ref BenchmarkReport r) @safe
{
    JSONValue j;
    j["nodes_l0"] = cast(long) r.nodeCountL0;
    j["nodes_l1"] = cast(long) r.nodeCountL1;
    j["nodes_l2"] = cast(long) r.nodeCountL2;
    j["nodes_l3"] = cast(long) r.nodeCountL3;
    j["beam"] = cast(long) r.beam;
    j["weak_threshold"] = r.weakThreshold;
    j["strong_threshold"] = r.strongThreshold;
    j["layered_l3_l0"] = strategyToJson(r.layered);
    j["flat_l1"] = strategyToJson(r.flatL1);
    j["flat_l0"] = strategyToJson(r.flatL0);
    JSONValue[] cs;
    foreach (ref c; r.cases)
    {
        JSONValue jc;
        jc["id"] = c.id;
        jc["category"] = c.category;
        jc["layered_hit"] = c.layeredHit;
        jc["flat_l1_hit"] = c.flatL1Hit;
        jc["flat_l0_hit"] = c.flatL0Hit;
        jc["layered_chars"] = cast(long) c.layeredChars;
        jc["flat_l1_chars"] = cast(long) c.flatL1Chars;
        jc["flat_l0_chars"] = cast(long) c.flatL0Chars;
        jc["layered_nodes_scored"] = cast(long) c.layeredNodesScored;
        cs ~= jc;
    }
    j["cases"] = cs;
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
        // Exact identifier extraction: paths, SHAs, dates, ticket IDs, flags
        auto ids = extractExactIdentifiers(
            "Fixed in commit a7f3c91 touching source/chat_atlas/gui.d and C:\\work\\app.sdl on 2026-12-03 (#2399, --json, `view-check`)."
        );
        assert(ids.canFind("a7f3c91"));
        assert(ids.canFind("source/chat_atlas/gui.d"));
        assert(ids.canFind("2026-12-03"));
        assert(ids.canFind("#2399"));
        assert(ids.canFind("--json"));
        assert(ids.canFind("view-check"));
    }

    unittest
    {
        // Incremental chunking, L0 immutability, stale propagation, lazy bottom-up refresh
        auto dir = buildPath(tempDir(), "chat-atlas-tree-test-" ~ randomUUID().toString);
        scope (exit)
            if (exists(dir))
                rmdirRecurse(dir);

        auto store = new SummaryTreeStore(dir, "ryan", 3);
        long t = 1796083200;

        // Add 2 L0 items into topic A (< chunkSize 3) => chunk stays open & unsummarized
        assert(store.appendL0("l0:a1", "Alpha step one touching src/alpha.d commit 12ab34c.", t, "org/a", "alpha"));
        assert(!store.appendL0("l0:a1", "REWRITE ATTEMPT", t + 1, "org/a", "alpha")); // L0 immutable
        assert(store.findNode("l0:a1").text.canFind("Alpha step one"));
        assert(store.appendL0("l0:a2", "Alpha step two referencing #101.", t + 10, "org/a", "alpha"));
        assert(store.countOpenChunks() == 1);

        // Refresh ignores open chunk below threshold
        auto rep0 = store.refreshStaleNodes(false);
        assert(rep0.refreshedL1 == 0);

        // 3rd L0 closes the chunk
        assert(store.appendL0("l0:a3", "Alpha step three completed on 2026-12-02.", t + 20, "org/a", "alpha"));
        assert(store.countOpenChunks() == 0);

        // Add a closed chunk for topic B
        assert(store.appendL0("l0:b1", "Beta initial commit dead1234 in beta/main.d.", t + 30, "org/b", "beta", "", "", true));
        auto rep1 = store.refreshStaleNodes(false);
        assert(rep1.refreshedL1 == 2);
        assert(rep1.refreshedL2 == 2);
        assert(rep1.refreshedL3 == 1);

        // Verify exact identifiers preserved verbatim in L1
        auto l1a = store.findNode("l1:org-a:alpha:c001");
        assert(l1a !is null);
        assert(l1a.text.canFind("12ab34c"));
        assert(l1a.text.canFind("src/alpha.d"));
        assert(l1a.text.canFind("#101"));

        // Capture topic B text; revise only topic A L1 => only A's ancestors go stale and refresh
        auto l1b = store.findNode("l1:org-b:beta:c001");
        assert(l1b !is null);
        auto l2bBefore = store.findNode("l2:org-b:beta").text;
        assert(store.reviseNodeAndMarkStale(l1a.id, "Alpha revised commit 99ff001 on 2026-12-04."));
        assert(store.findNode("l2:org-a:alpha").stale);
        assert(store.findNode("l3:ryan").stale);
        assert(!store.findNode("l2:org-b:beta").stale);
        assert(!store.findNode(l1b.id).stale);

        auto rep2 = store.refreshStaleNodes(false);
        assert(rep2.refreshedL1 == 0);
        assert(rep2.refreshedL2 == 1);
        assert(rep2.refreshedL3 == 1);
        assert(rep2.skippedClean >= 3);
        assert(store.findNode("l2:org-b:beta").text == l2bBefore);

        // L0 immutability check through reviseNodeAndMarkStale
        assert(!store.reviseNodeAndMarkStale("l0:a1", "nope"));

        // Save + reload round-trip
        store.save();
        auto loaded = SummaryTreeStore.load(dir);
        assert(loaded.countLevel(0) == 4);
        assert(loaded.countLevel(1) == 2);
        assert(loaded.countLevel(2) == 2);
        assert(loaded.countLevel(3) == 1);
        assert(loaded.embeddings.count == loaded.nodes.length);
    }

    unittest
    {
        // Contradiction retention with dates + coarse-to-fine traversal path + benchmark
        auto dir = buildPath(tempDir(), "chat-atlas-bench-test-" ~ randomUUID().toString);
        scope (exit)
            if (exists(dir))
                rmdirRecurse(dir);

        BenchmarkCase[] cases;
        auto store = buildFixtureTree(dir, cases);

        // Contradiction retained on worktree-placement L2 node (newer wins, older preserved w/ date)
        auto wtL2 = store.findNode("l2:dev-centr-agent-rules:worktree-placement");
        assert(wtL2 !is null);
        assert(wtL2.text.canFind("org-scoped"), "Newer fact should appear in L2: " ~ wtL2.text);
        assert(wtL2.text.canFind("CODE_ROOT/.worktrees"), "Older fact should stay reachable in L2: " ~ wtL2.text);
        assert(wtL2.text.canFind("supersedes") || wtL2.text.canFind("2026-12-01"), "Date/supersession missing: " ~ wtL2.text);

        // Coarse-to-fine descent returns full traversal path (not just leaf)
        TreeQueryOptions qopts;
        qopts.beam = 3;
        qopts.weakThreshold = 0.05;
        qopts.strongThreshold = 0.99; // force descent to L0
        auto qr = store.query("which SHA renamed view-check", qopts);
        assert(qr.paths.length > 0);
        assert(qr.paths[0].steps.length >= 2, "Expected multi-level path, got " ~ qr.paths[0].steps.length.to!string);
        assert(qr.paths[0].steps[0].level == 3);

        // Benchmark produces valid metrics across all 3 strategies using default query thresholds
        auto brep = runTreeBenchmark(store, cases, TreeQueryOptions.init);
        assert(brep.layered.caseCount == cases.length);
        assert(brep.layered.recallAtK >= 0.7, format("layered recall too low: %.2f (flatL1=%.2f, flatL0=%.2f)",
            brep.layered.recallAtK, brep.flatL1.recallAtK, brep.flatL0.recallAtK));
        assert(brep.flatL0.avgCharsRead > 0);
        assert(brep.layered.avgCharsRead < brep.flatL0.avgCharsRead,
            format("expected layered chars %.0f < flatL0 %.0f", brep.layered.avgCharsRead, brep.flatL0.avgCharsRead));
        assert(brep.layered.avgNodesScored < brep.flatL0.avgNodesScored,
            format("expected layered nodes scored %.1f < flatL0 %.1f", brep.layered.avgNodesScored, brep.flatL0.avgNodesScored));
    }
}
