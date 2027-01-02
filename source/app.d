/// FreeCLI entrypoint for DevCentr Chat Atlas (`search`, `index`, `tree`, `repo-index`, `chain-search`, `connectors`, `serve`, `show`, `status`, `gui`).
module app;

import tgc.gcobj;

import std.algorithm : startsWith;
import std.array : join;
import std.conv : to;
import std.datetime.systime : Clock;
import std.json;
import std.stdio : stdout, stderr, writeln, writefln;
import std.string : splitLines, strip;

import chat_atlas;
import chat_atlas.console_attach;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : runCliWithLaunchWindow, runServiceWithLaunchWindow;

private enum string helpText = `chat-atlas — Hybrid FTS5 + two-tier chained vector search across AI harnesses & chat services

Usage:
  chat-atlas [command] [options]

Commands:
  gui [--query=...]     Launch the standalone Dew/DUI search interface (default when no args)
  search <query>        Query indexed chats (--mode=hybrid|keyword|semantic, --harness=<id>, --since=<Nd|Nh>, --limit=<N>, --json)
  index                 Incrementally harvest read-only harness logs/DBs (--full, --harness=<id>)
  tree <sub> [args]     L0-L3 hierarchical summary tree (build | query | show | stale | bench)
    tree build          [--since=<Nd|Nh>] [--chunk-size=N] [--owner=...] [--open-tail] [--full] [--data-dir=...] [--json]
    tree query <q>      [--beam=K] [--weak=T] [--strong=T] [--data-dir=...] [--json]
    tree show <node_id> [--data-dir=...] [--json]
    tree stale          [--refresh] [--data-dir=...] [--json]
    tree bench          [--use-store] [--beam=K] [--weak=T] [--strong=T] [--data-dir=...] [--json]
  repo-index <root_dir> Index multi-repo org workspace into coarse + per-repo shards (--org=..., --max-repos=N, --full, --data-dir=..., --json)
  chain-search <query>  2-tier chained vector search (--top-repos=N, --inbox-repo=<id>..., --token-budget=N, --data-dir=..., --json)
  connectors            List detected local harnesses, chat services, and custom connectors.kdl entries
  serve                 Run Named Pipe (\\.\pipe\devcentr-chat-atlas-v1) / Unix socket daemon (one instance)
  register-search       Register ChatSearch as a FreeCLI UniSearch handler (search chat, search agent chat)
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
    bool refreshStale;
    bool openTail;
    bool useStore;
    string modeStr = "hybrid";
    string harness;
    string dataDir;
    string org;
    string owner = "default";
    int sinceDays;
    size_t limit = 20;
    size_t chunkSize = DefaultChunkSize;
    size_t beam = 3;
    double weakThreshold = 0.08;
    double strongThreshold = 0.78;
    size_t maxRepos = 64;
    size_t topRepos = 3;
    size_t tokenBudget = 2000;
    string[] inboxRepos;
    bool helpWanted;
    string[] posArgs;
}

private size_t parseSizeFlag(string s, size_t fallback) @safe
{
    try
        return s.to!size_t;
    catch (Exception)
        return fallback;
}

private double parseDoubleFlag(string s, double fallback) @safe
{
    try
        return s.to!double;
    catch (Exception)
        return fallback;
}

ParsedCliArgs parseCliArgs(string[] rest) @safe
{
    ParsedCliArgs p;
    for (size_t i = 0; i < rest.length; i++)
    {
        auto arg = rest[i];
        if (arg == "--json")
            p.asJson = true;
        else if (arg == "--full" || arg == "--force")
            p.fullIndex = true;
        else if (arg == "--refresh")
            p.refreshStale = true;
        else if (arg == "--open-tail")
            p.openTail = true;
        else if (arg == "--use-store")
            p.useStore = true;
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
        else if (arg.startsWith("--data-dir="))
            p.dataDir = arg["--data-dir=".length .. $];
        else if (arg == "--data-dir" && i + 1 < rest.length)
            p.dataDir = rest[++i];
        else if (arg.startsWith("--org="))
            p.org = arg["--org=".length .. $];
        else if (arg == "--org" && i + 1 < rest.length)
            p.org = rest[++i];
        else if (arg.startsWith("--owner="))
            p.owner = arg["--owner=".length .. $];
        else if (arg == "--owner" && i + 1 < rest.length)
            p.owner = rest[++i];
        else if (arg.startsWith("--since="))
            p.sinceDays = parseSinceDays(arg["--since=".length .. $]);
        else if (arg == "--since" && i + 1 < rest.length)
            p.sinceDays = parseSinceDays(rest[++i]);
        else if (arg.startsWith("--limit="))
            p.limit = parseSizeFlag(arg["--limit=".length .. $], p.limit);
        else if ((arg == "--limit" || arg == "-n") && i + 1 < rest.length)
            p.limit = parseSizeFlag(rest[++i], p.limit);
        else if (arg.startsWith("--chunk-size="))
            p.chunkSize = parseSizeFlag(arg["--chunk-size=".length .. $], p.chunkSize);
        else if (arg == "--chunk-size" && i + 1 < rest.length)
            p.chunkSize = parseSizeFlag(rest[++i], p.chunkSize);
        else if (arg.startsWith("--beam="))
            p.beam = parseSizeFlag(arg["--beam=".length .. $], p.beam);
        else if (arg == "--beam" && i + 1 < rest.length)
            p.beam = parseSizeFlag(rest[++i], p.beam);
        else if (arg.startsWith("--weak="))
            p.weakThreshold = parseDoubleFlag(arg["--weak=".length .. $], p.weakThreshold);
        else if (arg == "--weak" && i + 1 < rest.length)
            p.weakThreshold = parseDoubleFlag(rest[++i], p.weakThreshold);
        else if (arg.startsWith("--strong="))
            p.strongThreshold = parseDoubleFlag(arg["--strong=".length .. $], p.strongThreshold);
        else if (arg == "--strong" && i + 1 < rest.length)
            p.strongThreshold = parseDoubleFlag(rest[++i], p.strongThreshold);
        else if (arg.startsWith("--max-repos="))
            p.maxRepos = parseSizeFlag(arg["--max-repos=".length .. $], p.maxRepos);
        else if (arg == "--max-repos" && i + 1 < rest.length)
            p.maxRepos = parseSizeFlag(rest[++i], p.maxRepos);
        else if (arg.startsWith("--top-repos="))
            p.topRepos = parseSizeFlag(arg["--top-repos=".length .. $], p.topRepos);
        else if (arg == "--top-repos" && i + 1 < rest.length)
            p.topRepos = parseSizeFlag(rest[++i], p.topRepos);
        else if (arg.startsWith("--token-budget="))
            p.tokenBudget = parseSizeFlag(arg["--token-budget=".length .. $], p.tokenBudget);
        else if (arg == "--token-budget" && i + 1 < rest.length)
            p.tokenBudget = parseSizeFlag(rest[++i], p.tokenBudget);
        else if (arg.startsWith("--inbox-repo="))
            p.inboxRepos ~= arg["--inbox-repo=".length .. $];
        else if (arg == "--inbox-repo" && i + 1 < rest.length)
            p.inboxRepos ~= rest[++i];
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

        auto pt = parseCliArgs(["query", "worktree", "--beam", "4", "--weak=0.12", "--strong", "0.85", "--chunk-size=5", "--refresh", "--json"]);
        assert(pt.posArgs == ["query", "worktree"]);
        assert(pt.beam == 4);
        assert(pt.weakThreshold > 0.11 && pt.weakThreshold < 0.13);
        assert(pt.strongThreshold > 0.84 && pt.strongThreshold < 0.86);
        assert(pt.chunkSize == 5);
        assert(pt.refreshStale);
        assert(pt.asJson);

        auto pr = parseCliArgs(["IPC bug", "--top-repos", "2", "--inbox-repo", "dev-centr/agent-bus", "--inbox-repo=dev-centr/chat-atlas", "--token-budget=1200", "--json"]);
        assert(pr.posArgs == ["IPC bug"]);
        assert(pr.topRepos == 2);
        assert(pr.inboxRepos == ["dev-centr/agent-bus", "dev-centr/chat-atlas"]);
        assert(pr.tokenBudget == 1200);
        assert(pr.asJson);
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
        if (args[1] == "gui")
            return runChatAtlasCli(args);

        CliLaunchSpec spec;
        spec.toolName = "Chat Atlas";
        spec.designatedGuiTitle = "DevCentr Chat Atlas";
        if (args[1] == "serve")
            return runServiceWithLaunchWindow(spec, () => runChatAtlasCli(args));
        return runCliWithLaunchWindow(spec, () => runChatAtlasCli(args));
    }

int runChatAtlasCli(string[] args)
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
        if (cmd == "tree")
        {
            if (!posArgs.length)
            {
                stderr.writeln("Usage: chat-atlas tree <build|query|show|stale|bench> [options]");
                return 2;
            }
            auto sub = posArgs[0];
            auto subArgs = posArgs.length > 1 ? posArgs[1 .. $] : null;
            if (sub == "build")
            {
                TreeBuildOptions opts;
                opts.dataDir = parsed.dataDir;
                opts.chunkSize = parsed.chunkSize;
                opts.owner = parsed.owner;
                opts.force = parsed.fullIndex;
                opts.closeAllChunks = !parsed.openTail;
                if (sinceDays > 0)
                    opts.sinceEpoch = Clock.currTime.toUnixTime!long() - cast(long) sinceDays * 86_400L;
                auto rep = buildTreeFromCatalog(opts);
                if (asJson)
                    writeln(buildReportToJson(rep).toPrettyString());
                else
                    writefln("Summary tree updated in %s | +%d L0 (%d existing) | L3=%d L2=%d L1=%d L0=%d | open=%d stale=%d refreshed=%d",
                        rep.storeDir, rep.addedL0, rep.skippedExistingL0,
                        rep.totalL3, rep.totalL2, rep.totalL1, rep.totalL0,
                        rep.openChunks, rep.staleCount, rep.refreshedNodes);
                return 0;
            }
            if (sub == "query")
            {
                if (!subArgs.length)
                {
                    stderr.writeln("Usage: chat-atlas tree query \"<query>\" [--beam K] [--weak T] [--strong T] [--json]");
                    return 2;
                }
                auto store = SummaryTreeStore.load(summaryTreeDirPath(parsed.dataDir));
                TreeQueryOptions qopts;
                qopts.beam = parsed.beam;
                qopts.weakThreshold = parsed.weakThreshold;
                qopts.strongThreshold = parsed.strongThreshold;
                auto res = store.query(subArgs.join(" "), qopts);
                if (asJson)
                    writeln(treeQueryResultToJson(res).toPrettyString());
                else
                {
                    writefln("Query: %s | scored=%d chars=%d (~%d tokens) latency=%.2fms",
                        res.query, res.nodesScored, res.charsRead, (res.charsRead + 3) / 4, res.latencyMs);
                    foreach (i, ref pth; res.paths)
                    {
                        writefln("\nPath %d [%.3f, stop=%s]:", i + 1, pth.finalScore, pth.stoppedReason);
                        foreach (ref st; pth.steps)
                            writefln("  L%d [%.3f] (%s) %s — %s", st.level, st.score, st.decision, st.nodeId, st.excerpt);
                    }
                }
                return 0;
            }
            if (sub == "show")
            {
                if (!subArgs.length)
                {
                    stderr.writeln("Usage: chat-atlas tree show <node_id> [--json]");
                    return 2;
                }
                auto store = SummaryTreeStore.load(summaryTreeDirPath(parsed.dataDir));
                auto np = store.findNode(subArgs[0]);
                if (np is null)
                {
                    stderr.writefln("Node not found: %s", subArgs[0]);
                    return 1;
                }
                if (asJson)
                {
                    auto j = nodeToJson(*np);
                    JSONValue leaves = JSONValue.emptyArray;
                    if (np.level > 0)
                        foreach (ref lf; store.collectLeaves(np.id, 16))
                            leaves.array ~= nodeToJson(lf);
                    j["raw_leaves"] = leaves;
                    writeln(j.toPrettyString());
                }
                else
                {
                    writefln("%s [L%d | stale=%s | %s / %s | %s..%s]",
                        np.id, np.level, np.stale ? "yes" : "no", np.repoId, np.topic,
                        formatDateUtc(np.sourceSpan.firstTs), formatDateUtc(np.sourceSpan.lastTs));
                    writeln(np.text);
                    if (np.childIds.length)
                        writefln("children: %s", np.childIds.join(", "));
                    if (np.identifiers.length)
                        writefln("identifiers: %s", np.identifiers.join(", "));
                }
                return 0;
            }
            if (sub == "stale")
            {
                auto store = SummaryTreeStore.load(summaryTreeDirPath(parsed.dataDir));
                if (parsed.refreshStale)
                {
                    auto rrep = store.refreshStaleNodes(false);
                    store.save();
                    if (asJson)
                        writeln(refreshReportToJson(rrep).toPrettyString());
                    else
                        writefln("Refreshed L1=%d L2=%d L3=%d (skipped %d clean)",
                            rrep.refreshedL1, rrep.refreshedL2, rrep.refreshedL3, rrep.skippedClean);
                }
                else
                {
                    SummaryNode[] staleNodes;
                    foreach (ref n; store.nodes)
                        if (n.stale)
                            staleNodes ~= n;
                    if (asJson)
                    {
                        JSONValue j;
                        j["stale_count"] = cast(long) staleNodes.length;
                        JSONValue arr = JSONValue.emptyArray;
                        foreach (ref n; staleNodes)
                            arr.array ~= nodeToJson(n);
                        j["nodes"] = arr;
                        writeln(j.toPrettyString());
                    }
                    else
                    {
                        writefln("Stale nodes: %d", staleNodes.length);
                        foreach (ref n; staleNodes)
                            writefln("  L%d %s (%s / %s)", n.level, n.id, n.repoId, n.topic);
                    }
                }
                return 0;
            }
            if (sub == "bench")
            {
                BenchmarkCase[] cases;
                SummaryTreeStore store;
                if (parsed.useStore)
                {
                    store = SummaryTreeStore.load(summaryTreeDirPath(parsed.dataDir));
                    // Synthesize generic self-queries from stored L0 nodes when benchmarking live store
                    size_t added;
                    foreach (ref n; store.nodes)
                    {
                        if (n.level == 0 && n.identifiers.length && added < 12)
                        {
                            auto tok = n.identifiers[0];
                            cases ~= BenchmarkCase("live-" ~ (added + 1).to!string,
                                n.topic ~ " " ~ tok, [tok], 0, "live");
                            added++;
                        }
                    }
                }
                else
                {
                    store = buildFixtureTree("", cases);
                }
                TreeQueryOptions qopts;
                qopts.beam = parsed.beam;
                qopts.weakThreshold = parsed.weakThreshold;
                qopts.strongThreshold = parsed.strongThreshold;
                auto brep = runTreeBenchmark(store, cases, qopts);
                if (asJson)
                    writeln(benchmarkReportToJson(brep).toPrettyString());
                else
                {
                    writefln("Summary Tree Benchmark (L3=%d L2=%d L1=%d L0=%d, cases=%d, beam=%d)",
                        brep.nodeCountL3, brep.nodeCountL2, brep.nodeCountL1, brep.nodeCountL0,
                        cases.length, brep.beam);
                    foreach (m; [brep.layered, brep.flatL1, brep.flatL0])
                        writefln("  %-14s recall=%.2f top1=%.2f avg_chars=%.0f avg_tokens=%.0f scored=%.1f latency=%.2fms",
                            m.strategy, m.recallAtK, m.top1Accuracy, m.avgCharsRead, m.avgTokensRead,
                            m.avgNodesScored, m.avgLatencyMs);
                }
                return 0;
            }
            stderr.writefln("Unknown tree subcommand '%s'. Expected build|query|show|stale|bench.", sub);
            return 2;
        }
        if (cmd == "repo-index")
        {
            if (!posArgs.length)
            {
                stderr.writeln("Usage: chat-atlas repo-index <root_dir> [--org=...] [--max-repos=N] [--full] [--json]");
                return 2;
            }
            RepoIndexOptions opts;
            opts.dataDir = parsed.dataDir;
            opts.org = parsed.org;
            opts.maxRepos = parsed.maxRepos;
            opts.force = parsed.fullIndex;
            auto rep = indexOrgWorkspace(posArgs[0], opts);
            if (asJson)
                writeln(repoIndexReportToJson(rep).toPrettyString());
            else
                writefln("Indexed %d/%d repos (%d skipped clean), %d files, %d chunks in %s",
                    rep.reposIndexed, rep.reposDiscovered, rep.reposSkippedClean,
                    rep.filesIndexed, rep.chunksIndexed, rep.indexDir);
            return 0;
        }
        if (cmd == "chain-search")
        {
            if (!posArgs.length)
            {
                stderr.writeln("Usage: chat-atlas chain-search \"<query>\" [--top-repos=N] [--inbox-repo=<id>...] [--token-budget=N] [--json]");
                return 2;
            }
            ChainSearchOptions opts;
            opts.dataDir = parsed.dataDir;
            opts.topRepos = parsed.topRepos;
            opts.inboxRepos = parsed.inboxRepos;
            opts.tokenBudget = parsed.tokenBudget;
            auto res = chainSearch(posArgs.join(" "), opts);
            if (asJson)
                writeln(chainSearchResultToJson(res).toPrettyString());
            else
            {
                writeln(res.bundle);
                writefln("Stats: shards=%d queried / %d skipped | raw=%d | deduped_summaries=%d | tokens~%d/%d | %.2fms",
                    res.shardsQueried, res.shardsSkipped, res.rawHitCount,
                    res.dedupedSummariesDropped, res.tokensUsedEst, res.tokenBudget, res.latencyMs);
            }
            return 0;
        }
        if (cmd == "register-search")
        {
            import std.file : exists, mkdirRecurse, write;
            import std.path : buildPath;
            import std.process : environment;

            version (Windows)
            {
                auto base = environment.get("LOCALAPPDATA", "");
                if (!base.length) base = environment.get("USERPROFILE", ".");
                auto hDir = buildPath(base, "FreeCLI", "UniSearch", "handlers.d");
            }
            else
            {
                auto base = environment.get("XDG_CONFIG_HOME", "");
                if (!base.length) base = buildPath(environment.get("HOME", "."), ".config");
                auto hDir = buildPath(base, "freecli", "unisearch", "handlers.d");
            }
            if (!exists(hDir))
                mkdirRecurse(hDir);
            const manifestPath = buildPath(hDir, "chatsearch.kdl");
            const kdl = `// Registered by chatsearch register-search (FreeCLI UniSearch drop-in)
handler "chat" "chatsearch" {
    display-name "ChatSearch"
    command "chatsearch"
    args "search"
    intent "Search across all indexed chat providers."
}
handler "agent/chat" "chatsearch" {
    display-name "ChatSearch (agent harnesses)"
    command "chatsearch"
    args "search"
    intent "Search across all AI coding agent harness chats."
}
`;
            write(manifestPath, kdl);
            if (asJson)
                writeln(JSONValue(["ok": JSONValue(true), "manifest": JSONValue(manifestPath), "namespaces": JSONValue(["chat", "agent/chat"])]).toString());
            else
                writefln("Registered ChatSearch with UniSearch (chat, agent/chat): %s", manifestPath);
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
