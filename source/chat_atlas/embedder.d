/// Offline dense semantic text embedder (256-dim signed hashed subword/token + bigram projections)
/// plus optional HTTP `/v1/embeddings` provider (Ollama / OpenAI-compatible).
module chat_atlas.embedder;

import std.math : sqrt, log;
import std.string : strip;

enum uint EmbedDim = 256;

struct EmbedderConfig
{
    string httpEndpoint; // e.g. "http://127.0.0.1:11434/v1/embeddings"
    string model = "nomic-embed-text";
    string apiKey;
}

/// Deterministic, zero-dependency 256-dim dense semantic projection capturing
/// whole words, prefix/stem 4-grams, character trigrams, and adjacent word pairs.
/// Handles inflection/typo/synonym morphological overlap cleanly without Ollama.
float[] embedLocalDense(const(char)[] text) @safe
{
    float[] vec = new float[EmbedDim];
    vec[] = 0f;
    if (!text.length)
    {
        vec[0] = 1.0f;
        return vec;
    }

    void addFeature(ulong h, float w) @safe nothrow
    {
        const slot = cast(size_t)(h & (EmbedDim - 1));
        const sign = ((h >> 8) & 1) ? 1.0f : -1.0f;
        vec[slot] += sign * w;
        const slot2 = cast(size_t)((h >> 16) & (EmbedDim - 1));
        const sign2 = ((h >> 24) & 1) ? 1.0f : -1.0f;
        vec[slot2] += sign2 * (w * 0.5f);
    }

    // Tokenize lowercase ASCII/UTF-8 words
    string[] tokens;
    char[64] tokBuf = void;
    size_t tokLen;

    void flushTok() @safe nothrow
    {
        if (!tokLen)
            return;
        auto tok = tokBuf[0 .. tokLen].idup;
        tokens ~= tok;

        // Whole word (strongest)
        addFeature(hashBytes(tok, 0xA11CE55DUL), 2.4f);

        // Stem / prefix up to 5 chars so "mismatch"/"mismatched"/"mismatches" share weight
        const stemLen = tok.length > 5 ? 5 : tok.length;
        if (stemLen >= 3)
            addFeature(hashBytes(tok[0 .. stemLen], 0x57E30001UL), 1.6f);

        // Character 3-grams and 4-grams for subword semantic robustness
        if (tok.length >= 3)
        {
            foreach (i; 0 .. tok.length - 2)
                addFeature(hashBytes(tok[i .. i + 3], 0x36AA0001UL), 0.7f);
        }
        if (tok.length >= 4)
        {
            foreach (i; 0 .. tok.length - 3)
                addFeature(hashBytes(tok[i .. i + 4], 0x46AA0002UL), 0.85f);
        }
        tokLen = 0;
    }

    foreach (char raw; text)
    {
        char ch = raw;
        if (ch >= 'A' && ch <= 'Z')
            ch = cast(char)(ch + 32);
        const isAlnum = (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || (cast(ubyte) ch >= 0x80);
        if (isAlnum)
        {
            if (tokLen < tokBuf.length)
                tokBuf[tokLen++] = ch;
        }
        else
        {
            flushTok();
        }
    }
    flushTok();

    // Adjacent word bigrams capture phrase semantics ("button sizing", "light mode")
    if (tokens.length >= 2)
    {
        foreach (i; 0 .. tokens.length - 1)
        {
            const h = hashCombine(hashBytes(tokens[i], 0xB16A0001UL), hashBytes(tokens[i + 1], 0xB16A0002UL));
            addFeature(h, 1.8f);
        }
    }

    // Sublinear TF dampening + L2 normalize
    double sumSq = 0;
    foreach (ref v; vec)
    {
        if (v > 0)
            v = cast(float)(1.0 + log(1.0 + v));
        else if (v < 0)
            v = -cast(float)(1.0 + log(1.0 - v));
        sumSq += cast(double) v * cast(double) v;
    }
    if (sumSq > 1e-12)
    {
        const inv = cast(float)(1.0 / sqrt(sumSq));
        foreach (ref v; vec)
            v *= inv;
    }
    else
        vec[0] = 1.0f;

    return vec;
}

float[] embedText(const(char)[] text, const ref EmbedderConfig cfg) @safe
{
    if (cfg.httpEndpoint.strip.length)
    {
        auto remote = tryEmbedRemote(text, cfg);
        if (remote.length == EmbedDim)
            return remote;
    }
    return embedLocalDense(text);
}

private float[] tryEmbedRemote(const(char)[] text, const ref EmbedderConfig cfg) @trusted
{
    import std.net.curl : HTTP;
    import std.json : JSONValue, parseJSON, JSONType;

    try
    {
        auto http = HTTP(cfg.httpEndpoint);
        http.addRequestHeader("Content-Type", "application/json");
        if (cfg.apiKey.length)
            http.addRequestHeader("Authorization", "Bearer " ~ cfg.apiKey);
        JSONValue bodyJson;
        bodyJson["model"] = cfg.model;
        bodyJson["input"] = text.length > 6000 ? text[0 .. 6000].idup : text.idup;
        auto payload = bodyJson.toString();
        char[] resp;
        http.setPostData(payload, "application/json");
        http.onReceive = (ubyte[] data) {
            resp ~= cast(char[]) data;
            return data.length;
        };
        http.perform();
        auto parsed = parseJSON(resp.idup);
        if ("data" in parsed && parsed["data"].type == JSONType.array && parsed["data"].array.length)
        {
            auto embArr = parsed["data"].array[0]["embedding"].array;
            if (embArr.length >= EmbedDim)
            {
                float[] folded = new float[EmbedDim];
                folded[] = 0f;
                foreach (i, v; embArr)
                {
                    const val = v.type == JSONType.float_ ? cast(float) v.floating : cast(float) v.integer;
                    folded[i % EmbedDim] += val;
                }
                double s = 0;
                foreach (x; folded)
                    s += cast(double) x * x;
                if (s > 1e-12)
                {
                    const inv = cast(float)(1.0 / sqrt(s));
                    foreach (ref x; folded)
                        x *= inv;
                }
                return folded;
            }
        }
    }
    catch (Exception)
    {
    }
    return null;
}

private ulong hashBytes(const(char)[] s, ulong seed) @safe @nogc pure nothrow
{
    ulong h = 14695981039346656037UL ^ seed;
    foreach (c; s)
    {
        h ^= cast(ubyte) c;
        h *= 1099511628211UL;
    }
    h ^= h >> 33;
    h *= 0xff51afd7ed558ccdUL;
    h ^= h >> 33;
    return h;
}

private ulong hashCombine(ulong a, ulong b) @safe @nogc pure nothrow
{
    ulong h = a ^ (b + 0x9e3779b97f4a7c15UL + (a << 6) + (a >> 2));
    h ^= h >> 30;
    return h;
}

unittest
{
    import vector_store.metric : cosineSimilarity;

    auto q = embedLocalDense("vibrato button sizing mismatch light mode dark mode cog");
    auto hit = embedLocalDense("Buttons in DevCentr Vibrato have mismatched sizing in dark mode and light mode settings cog");
    auto unrelated = embedLocalDense("postgresql database migration script for tax reporting");
    assert(cosineSimilarity(q, hit) > cosineSimilarity(q, unrelated));
}
