/// FreeCLI entrypoint for DevCentr Chat Atlas (`search`, `index`, `connectors`, `serve`, `show`, `status`, `gui`).
module app;

import tgc.gcobj;

import std.algorithm : startsWith;
import std.conv : to;
import std.json;
import std.stdio : stdout, stderr, writeln, writefln;
import std.string : splitLines, strip;

import chat_atlas;
import chat_atlas.console_attach;

private enum string helpText = `chat-atlas — Hybrid FTS5 + two-tier chained vector search across AI harnesses & chat services

Usage:
  chat-atlas [command] [options]

Commands:
  gui [--query=...]     Launch the standalone Dew/DUI search interface (default when no args)
  search <query>        Query indexed chats (--mode=hybrid|keyword|semantic, --harness=<id>, --since=<Nd|Nh>, --limit=<N>, --json)
  index                 Incrementally harvest read-only harness logs/DBs (--full, --harness=<id>)
  connectors            List detected local harnesses, chat services, and custom connectors.kdl entries
  serve                 Run Named Pipe (\\.\pipe\devcentr-chat-atlas-v1) / Unix socket daemon
  show <session_id>     Show messages for a session (--json)
  status                Show catalog statistics and shard counts (--json)

Flags:
  --self-test           Run headless Dew/DUI layout audit across screens and viewports
  --version             Print version and exit
  --help, -h            Show this help message`;

private int parseSinceDays(string raw) @safe
{
    if (!raw.length)
        return 0;
    try
    {
        if (raw[$ - 1] == 'h' || raw[$ - 1] == 'H')
        {
            const h = raw[0 .. $ - 1].to!int;
            return h <= 24 ? 1 : ((h + 23) / 24);
        }
        if (raw[$ - 1] == 'd' || raw[$ - 1] == 'D')
            return raw[0 .. $ - 1].to!int;
        return raw.to!int;
    }
    catch (Exception)
    {
        return 0;
    }
}

struct ParsedCliArgs
{
    bool asJson;
    bool fullIndex;
    string modeStr = "hybrid";
    string harness;
    int sinceDays;
    size_t limit = 20;
    bool helpWanted;
    string[] posArgs;
}

ParsedCliArgs parseCliArgs(string[] rest) @safe
{
    ParsedCliArgs p;
    for (size_t i = 0; i < rest.length; i++)
    {
        auto arg = rest[i];
        if (arg == "--json")
            p.asJson = true;
        else if (arg == "--full")
            p.fullIndex = true;
        else if (arg == "--help" || arg == "-h")
            p.helpWanted = true;
        else if (arg.startsWith("--mode="))
            p.modeStr = arg["--mode=".length .. $];
        else if (arg == "--mode" && i + 1 < rest.length)
            p.modeStr = rest[++i];
        else if (arg.startsWith("--harness="))
            p.harness = arg["--harness=".length .. $];
        else if (arg == "--harness" && i + 1 < rest.length)
            p.harness = rest[++i];
        else if (arg.startsWith("--since="))
            p.sinceDays = parseSinceDays(arg["--since=".length .. $]);
        else if (arg == "--since" && i + 1 < rest.length)
            p.sinceDays = parseSinceDays(rest[++i]);
        else if (arg.startsWith("--limit="))
        {
            try
                p.limit = arg["--limit=".length .. $].to!size_t;
            catch (Exception)
            {
            }
        }
        else if ((arg == "--limit" || arg == "-n") && i + 1 < rest.length)
        {
            try
                p.limit = rest[++i].to!size_t;
            catch (Exception)
            {
            }
        }
        else
            p.posArgs ~= arg;
    }
    return p;
}

version (unittest)
{
    unittest
    {
        assert(parseSinceDays("14d") == 14);
        assert(parseSinceDays("24h") == 1);
        auto v = embedLocalDense("vibrato button mismatch light mode dark mode");
        assert(v.length == EmbedDim);
        assert(classifyHitRatioTest());

        auto p = parseCliArgs(["vibrato", "--limit", "3", "--mode", "semantic", "--harness", "gemini", "--since", "7d", "--json"]);
        assert(p.posArgs == ["vibrato"]);
        assert(p.limit == 3);
        assert(p.modeStr == "semantic");
        assert(p.harness == "gemini");
        assert(p.sinceDays == 7);
        assert(p.asJson);
    }

    private bool classifyHitRatioTest() @safe
    {
        auto v1 = embedLocalDense("vibrato settings cog button text mismatch");
        auto v2 = embedLocalDense("vibrato settings cog button sizing mismatched");
        double dot = 0;
        foreach (i; 0 .. EmbedDim)
            dot += v1[i] * v2[i];
        return dot > 0.45;
    }
}

int main(string[] args)
    {
        attachParentConsoleIfAny();

        if (args.length <= 1)
            return launchGui();

        string cmd = args[1];
        if (cmd == "--version" || cmd == "-V")
        {
            writefln("DevCentr Chat Atlas %s", atlasVersion);
            return 0;
        }
        if (cmd == "--help" || cmd == "-h" || cmd == "help")
        {
            writeln(helpText);
            return 0;
        }
        if (cmd == "--self-test")
            return runSelfTest();

        auto parsed = parseCliArgs(args[2 .. $]);
        if (parsed.helpWanted)
        {
            writeln(helpText);
            return 0;
        }
        const asJson = parsed.asJson;
        const fullIndex = parsed.fullIndex;
        const modeStr = parsed.modeStr;
        const harness = parsed.harness;
        const sinceDays = parsed.sinceDays;
        const limit = parsed.limit;
        auto posArgs = parsed.posArgs;

        if (cmd == "gui")
        {
            return launchGui(posArgs.length ? posArgs[0] : "");
        }
        if (cmd == "serve")
        {
            return runIpcServer();
        }
        if (cmd == "index")
        {
            IndexOptions opts;
            opts.full = fullIndex;
            opts.onlyHarness = harness;
            auto st = rebuildIndex(opts);
            if (asJson)
                writeln(statsToJson(st).toPrettyString());
            else
                writefln("Indexed %d sessions, %d messages, %d summaries (%d shards) in %s",
                    st.sessionCount, st.messageCount, st.summaryCount, st.shardCount, st.dataDir);
            return 0;
        }
        if (cmd == "status")
        {
            auto st = readStats();
            if (asJson)
                writeln(statsToJson(st).toPrettyString());
            else
                writefln("Sessions: %d | Messages: %d | Summaries: %d | Shards: %d | Data: %s",
                    st.sessionCount, st.messageCount, st.summaryCount, st.shardCount, st.dataDir);
            return 0;
        }
        if (cmd == "connectors")
        {
            auto conns = loadConnectorsSnapshot(true);
            if (asJson)
            {
                JSONValue arr = JSONValue.emptyArray;
                foreach (ref c; conns)
                    arr.array ~= connectorToJson(c);
                writeln(arr.toPrettyString());
            }
            else
            {
                foreach (ref c; conns)
                    writefln("[%-8s] %-28s %-8s %s",
                        c.detected ? "DETECTED" : "absent", c.label, c.id,
                        c.paths.length ? c.paths[0] : "");
            }
            return 0;
        }
        if (cmd == "show")
        {
            if (!posArgs.length)
            {
                stderr.writeln("Usage: chat-atlas show <session_id>");
                return 2;
            }
            auto s = loadSession(posArgs[0]);
            if (asJson)
            {
                JSONValue js;
                js["session_id"] = s.sessionId;
                js["harness"] = s.harness;
                js["title"] = s.title;
                js["workspace"] = s.workspace;
                js["source_path"] = s.sourcePath;
                JSONValue msgs = JSONValue.emptyArray;
                foreach (ref m; s.messages)
                {
                    JSONValue jm;
                    jm["role"] = m.role;
                    jm["text"] = m.text;
                    jm["timestamp"] = m.timestamp;
                    msgs.array ~= jm;
                }
                js["messages"] = msgs;
                writeln(js.toPrettyString());
            }
            else
            {
                writefln("%s [%s] — %s", s.title, s.harnessLabel, s.sourcePath);
                foreach (ref m; s.messages)
                    writefln("\n[%s]\n%s", m.role, m.text);
            }
            return 0;
        }
        if (cmd == "search")
        {
            SearchQuery sq;
            if (posArgs.length)
            {
                import std.array : join;
                sq.query = posArgs.join(" ");
            }
            if (modeStr == "keyword")
                sq.mode = SearchMode.keyword;
            else if (modeStr == "semantic")
                sq.mode = SearchMode.semantic;
            else
                sq.mode = SearchMode.hybrid;
            sq.harness = harness;
            sq.sinceDays = sinceDays;
            sq.limit = limit;

            auto hits = executeSearch(sq);
            if (asJson)
            {
                JSONValue arr = JSONValue.emptyArray;
                foreach (ref h; hits)
                    arr.array ~= hitToJson(h);
                writeln(arr.toPrettyString());
            }
            else
            {
                if (!hits.length)
                    writeln("No matches found.");
                foreach (i, ref h; hits)
                {
                    writefln("%2d. [%.3f] [%s] %s (%s)", i + 1, h.score, h.harness, h.title, h.sessionId);
                    if (h.snippet.length)
                        writefln("    %s", h.snippet);
                    if (h.sourcePath.length)
                        writefln("    source: %s", h.sourcePath);
                }
            }
            return 0;
        }

        stderr.writefln("Unknown command '%s'. Run `chat-atlas --help`.", cmd);
        return 2;
    }
