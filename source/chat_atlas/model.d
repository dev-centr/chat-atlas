/// Domain models, search query/hit structs, and JSON codecs for Chat Atlas.
module chat_atlas.model;

import std.json;

enum SearchMode : string
{
    hybrid = "hybrid",
    keyword = "keyword",
    semantic = "semantic",
}

struct ChatMessage
{
    string id;
    string role; // user | assistant | system | tool
    string text;
    long timestamp; // Unix epoch seconds
}

struct ChatSession
{
    string sessionId;
    string harness; // e.g. "antigravity", "cursor", "grok-bot", "hermes", ...
    string harnessLabel;
    string workspace;
    string title;
    long updatedAt; // Unix epoch seconds
    string sourcePath;
    ChatMessage[] messages;
}

struct ConnectorInfo
{
    string id;
    string label;
    string category; // "harness" | "service" | "custom"
    bool detected;
    size_t sourceCount;
    string[] paths;
    string notes;
}

struct SearchQuery
{
    string query;
    SearchMode mode = SearchMode.hybrid;
    string harness;
    int sinceDays = 0; // 0 = all time
    size_t limit = 20;
}

struct SearchHit
{
    string sessionId;
    string harness;
    string harnessLabel;
    string title;
    string workspace;
    string sourcePath;
    long updatedAt;
    string snippet;
    double score;
    string whyMatched; // e.g. "fts5+vector+recency" | "fts5-offload:hermes"
}

struct IndexStats
{
    size_t sessionCount;
    size_t messageCount;
    size_t summaryCount;
    size_t shardCount;
    string dataDir;
    long lastIndexedAt;
}

JSONValue hitToJson(const ref SearchHit h) @safe
{
    JSONValue j;
    j["session_id"] = h.sessionId;
    j["harness"] = h.harness;
    j["harness_label"] = h.harnessLabel;
    j["title"] = h.title;
    j["workspace"] = h.workspace;
    j["source_path"] = h.sourcePath;
    j["updated_at"] = h.updatedAt;
    j["snippet"] = h.snippet;
    j["score"] = h.score;
    j["why_matched"] = h.whyMatched;
    return j;
}

SearchHit hitFromJson(JSONValue j) @trusted
{
    SearchHit h;
    if ("session_id" in j) h.sessionId = j["session_id"].str;
    if ("harness" in j) h.harness = j["harness"].str;
    if ("harness_label" in j) h.harnessLabel = j["harness_label"].str;
    if ("title" in j) h.title = j["title"].str;
    if ("workspace" in j) h.workspace = j["workspace"].str;
    if ("source_path" in j) h.sourcePath = j["source_path"].str;
    if ("updated_at" in j && j["updated_at"].type == JSONType.integer)
        h.updatedAt = j["updated_at"].integer;
    if ("snippet" in j) h.snippet = j["snippet"].str;
    if ("score" in j)
        h.score = j["score"].type == JSONType.float_ ? j["score"].floating : cast(double) j["score"].integer;
    if ("why_matched" in j) h.whyMatched = j["why_matched"].str;
    return h;
}

JSONValue statsToJson(IndexStats s) @safe
{
    JSONValue j;
    j["sessions"] = cast(long) s.sessionCount;
    j["messages"] = cast(long) s.messageCount;
    j["summaries"] = cast(long) s.summaryCount;
    j["shards"] = cast(long) s.shardCount;
    j["data_dir"] = s.dataDir;
    j["last_indexed_at"] = s.lastIndexedAt;
    return j;
}

JSONValue connectorToJson(const ref ConnectorInfo c) @safe
{
    JSONValue j;
    j["id"] = c.id;
    j["label"] = c.label;
    j["category"] = c.category;
    j["detected"] = c.detected;
    j["source_count"] = cast(long) c.sourceCount;
    JSONValue[] arr;
    foreach (p; c.paths)
        arr ~= JSONValue(p);
    j["paths"] = arr;
    j["notes"] = c.notes;
    return j;
}
