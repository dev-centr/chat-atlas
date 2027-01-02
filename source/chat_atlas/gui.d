/// Standalone Dew/DUI GUI + headless `--self-test` for Chat Atlas.
module chat_atlas.gui;

import core.thread : Thread;
import std.algorithm : max, min;
import std.array : appender;
import std.conv : to;
import std.file : exists, mkdirRecurse;
import std.path : buildPath;
import std.stdio : stderr, writefln;
import std.string : splitLines, strip;

import dew;
import dew.inspect : auditLayout, LayoutIssueKind;
import dui;
import dui.navigation.deep_link : DeepLinkController;
import dui.overlays.menu : buildContextMenu, ContextMenuItem, measureContextMenuSize, setContextMenuPresenter;
import dui.updates_diagnostics;
import app_essentials;

import chat_atlas.connectors;
import chat_atlas.indexer;
import chat_atlas.model;
import chat_atlas.search;
import chat_atlas.summary_tree;
import chat_atlas.ui_kit;
import chat_atlas.ui_kit : ButtonWrap, ClickRow, LongCol;

enum string atlasVersion = import("VERSION").strip;

enum Screen : ubyte
{
    search,
    tree,
    connectors,
    settings,
}

struct GuiState
{
    Screen screen = Screen.search;
    State!string queryText = State!string("");
    State!string modeText = State!string("hybrid");
    State!string harnessFilter = State!string("");
    State!int sinceDays = State!int(14);
    State!int tick = State!int(0);
    SearchHit[] hits;
    ConnectorInfo[] connectors;
    IndexStats stats;
    ChatSession selectedSession;
    string selectedSessionId;
    string statusLine = "Ready";
    bool indexingBusy;
    bool isDark = true;
    AppEssentials essentials;
    DeepLinkController deepLink;
    State!bool updAutoCheck = State!bool(true);
    State!bool updVerboseLogs = State!bool(false);
    State!string updFeedback = State!string("");
    ContextMenuItem[] activeContextMenuItems;
    // Summary Tree Browser state
    SummaryTreeStore treeStore;
    bool treeLoaded;
    State!string treeQueryText = State!string("");
    int treeLevelFilter = -1; // -1 = all, 0..3 = single level zoom
    string selectedTreeNodeId;
    TreeQueryResult treeSearchResult;
    string treeStatusLine = "Summary tree ready.";
    bool treeBusy;
}

private void initEssentials(ref GuiState st) @trusted
{
    if (st.essentials !is null)
        return;
    auto dataRoot = chatAtlasDataDir();
    if (!exists(dataRoot))
        mkdirRecurse(dataRoot);
    BuildInfo binfo;
    binfo.appId = "chat-atlas";
    binfo.appName = "DevCentr ChatSearch";
    binfo.appVersion = atlasVersion;
    binfo.toolkit = "D + dui / dew / tgc";
    binfo.repoSlug = "dev-centr/chat-atlas";
    binfo.wingetId = "DevCentr.ChatAtlas";
    binfo.issuesUrl = "https://github.com/dev-centr/chat-atlas/issues";
    binfo.logsDir = buildPath(dataRoot, "logs");
    binfo.configDir = dataRoot;
    binfo.dataDir = dataRoot;
    st.essentials = new AppEssentials(binfo, false);
    auto snap = st.essentials.snapshot();
    st.updAutoCheck = snap.autoCheckEnabled;
    st.updVerboseLogs = snap.verboseLogging;
}

private void refreshData(ref GuiState st, bool runQuery = true) @trusted
{
    st.stats = readStats();
    st.connectors = loadConnectorsSnapshot(true);
    if (runQuery)
    {
        SearchQuery sq;
        sq.query = st.queryText.value;
        auto m = st.modeText.value;
        if (m == "keyword")
            sq.mode = SearchMode.keyword;
        else if (m == "semantic")
            sq.mode = SearchMode.semantic;
        else
            sq.mode = SearchMode.hybrid;
        sq.harness = st.harnessFilter.value;
        sq.sinceDays = st.sinceDays.value;
        sq.limit = 40;
        st.hits = executeSearch(sq);
        if (st.hits.length)
        {
            bool found;
            foreach (ref h; st.hits)
                if (h.sessionId == st.selectedSessionId)
                {
                    found = true;
                    break;
                }
            if (!found)
            {
                st.selectedSessionId = st.hits[0].sessionId;
                st.selectedSession = loadSession(st.selectedSessionId);
            }
        }
        else
        {
            st.selectedSession = ChatSession.init;
        }
        st.statusLine = st.hits.length.to!string ~ " result(s) across "
            ~ st.stats.sessionCount.to!string ~ " sessions ("
            ~ st.stats.shardCount.to!string ~ " shards)";
    }
}

private string[] wrapLinesForBox(const(char)[] text, size_t maxChars, size_t maxLines = 12) @safe
{
    if (!text.length)
        return null;
    if (maxChars < 16)
        maxChars = 16;
    string[] lines;
    auto cur = appender!string;
    foreach (char raw; text)
    {
        char ch = (raw == '\r' || raw == '\n' || raw == '\t') ? ' ' : raw;
        if (ch == ' ' && cur.data.length == 0)
            continue;
        cur.put(ch);
        if (cur.data.length >= maxChars)
        {
            lines ~= cur.data;
            cur = appender!string;
            if (lines.length >= maxLines)
                break;
        }
    }
    if (cur.data.length && lines.length < maxLines)
        lines ~= cur.data.strip;
    return lines;
}

private Widget renderUpdatesPane(ref GuiState st) @trusted
{
    initEssentials(st);
    auto snap = st.essentials.snapshot();
    if (snap.autoCheckEnabled != st.updAutoCheck.value)
        st.essentials.setAutoCheck(st.updAutoCheck.value);
    if (snap.verboseLogging != st.updVerboseLogs.value)
        st.essentials.setVerboseLogging(st.updVerboseLogs.value);

    UpdatesDiagnosticsModel m;
    m.appName = snap.appName;
    m.currentVersion = snap.currentVersion;
    m.buildId = snap.buildId;
    m.installChannel = snap.installChannel;
    m.updatePolicy = snap.updatePolicy;
    m.updateStatus = snap.updateStatus;
    m.statusMessage = snap.statusMessage;
    m.latestVersion = snap.latestVersion;
    m.managedCommand = snap.managedCommand;
    m.releaseNotesUrl = snap.releaseNotesUrl;
    m.canApply = snap.canApply;
    m.busy = snap.busy;
    m.osVersion = snap.osVersion;
    m.toolkit = snap.toolkit;
    m.daemonStatus = snap.daemonStatus;
    m.configDir = snap.configDir;
    m.dataDir = snap.dataDir;
    m.executablePath = snap.executablePath;
    m.logFilePath = snap.logFilePath;
    m.logsDir = snap.logsDir;
    m.feedbackMessage = st.updFeedback.value;

    UpdatesDiagnosticsActions acts;
    auto ess = st.essentials;
    auto sp = &st;
    acts.onCheckForUpdates = () @trusted {
        auto ust = ess.checkForUpdates();
        sp.updFeedback = ust.statusMessage;
    };
    acts.onInstallUpdate = () @trusted { ess.installUpdate(); };
    acts.onCopyDebugInfo = () @trusted {
        sp.updFeedback = ess.copyDebugInfo() ? "Copied redacted debug info." : "Copy unavailable.";
    };
    acts.onExportDebugDump = () @trusted {
        sp.updFeedback = "Exported debug dump to " ~ ess.exportDebugDumpFile();
    };
    acts.onOpenLogFile = () @trusted { ess.openLogFile(); };
    acts.onOpenLogsFolder = () @trusted { ess.openLogsFolder(); };

    return ScrollArea_("settings-scroll",
        VStack(
            HStack(
                Label("Settings & Diagnostics", LabelStyle.title1),
                Spacer(),
                StyledButton("Back to Search", ButtonVariant.secondary, () @safe {
                    sp.screen = Screen.search;
                    sp.tick = sp.tick.value + 1;
                }),
            ).width(Length.percent(100)),
            UpdatesDiagnosticsSection(m, acts, st.updAutoCheck, st.updVerboseLogs, &st.deepLink),
        ).spacing(12).padding(16).width(Length.percent(100)).alignItems(AlignItems.Stretch));
}

private Widget renderConnectorsPane(ref GuiState st, float viewW) @trusted
{
    auto sp = &st;
    const maxLineChars = max(cast(size_t) 36, cast(size_t)((viewW - 140) / 8.0f));
    Widget[] rows;
    foreach (ref c; st.connectors)
    {
        auto cid = c.id;
        auto badgeTxt = c.detected ? ("Detected (" ~ c.sourceCount.to!string ~ ")") : "Not detected";
        Widget[] pathNodes;
        foreach (p; c.paths)
            foreach (ln; wrapLinesForBox(p, maxLineChars, 2))
                pathNodes ~= Label(ln, LabelStyle.caption);

        Widget cardBody = VStack([
            HStack(
                Label(c.label, LabelStyle.headline),
                Badge(c.category, c.detected ? BadgeVariant.accent : BadgeVariant.secondary),
                Spacer(),
                Label(badgeTxt, LabelStyle.caption),
                StyledButton("Filter", ButtonVariant.secondary, () @safe {
                    sp.harnessFilter = cid;
                    sp.screen = Screen.search;
                    refreshData(*sp, true);
                    sp.tick = sp.tick.value + 1;
                }),
            ).spacing(8).alignItems(AlignItems.Center).width(Length.percent(100)),
        ] ~ pathNodes).spacing(4).padding(10).width(Length.percent(100)).alignItems(AlignItems.Stretch);

        rows ~= hintSurface(cardBody, SurfaceRole.card, false, 8).width(Length.percent(100));
    }

    return ScrollArea_("connectors-scroll",
        VStack(
            HStack(
                Label("Connectors (" ~ st.connectors.length.to!string ~ " harnesses & chat services)", LabelStyle.title2),
                Spacer(),
                StyledButton("Refresh", ButtonVariant.secondary, () @safe {
                    sp.connectors = loadConnectorsSnapshot(true);
                    sp.tick = sp.tick.value + 1;
                }),
            ).width(Length.percent(100)).alignItems(AlignItems.Center),
            LongCol(rows, 8f),
        ).spacing(10).padding(16).width(Length.percent(100)).alignItems(AlignItems.Stretch));
}

private void ensureTreeLoaded(ref GuiState st) @trusted
{
    if (st.treeLoaded && st.treeStore !is null)
        return;
    st.treeStore = SummaryTreeStore.load();
    st.treeLoaded = true;
    updateTreeStatus(st);
    if (!st.selectedTreeNodeId.length && st.treeStore.nodes.length)
    {
        foreach_reverse (ubyte lvl; 0 .. 4)
        {
            foreach (ref n; st.treeStore.nodes)
                if (n.level == lvl)
                {
                    st.selectedTreeNodeId = n.id;
                    return;
                }
        }
    }
}

private void updateTreeStatus(ref GuiState st) @safe
{
    if (st.treeStore is null || !st.treeStore.nodes.length)
    {
        st.treeStatusLine = "No summary tree nodes yet. Click Build Tree.";
        return;
    }
    st.treeStatusLine = "L3=" ~ st.treeStore.countLevel(3).to!string
        ~ " L2=" ~ st.treeStore.countLevel(2).to!string
        ~ " L1=" ~ st.treeStore.countLevel(1).to!string
        ~ " L0=" ~ st.treeStore.countLevel(0).to!string
        ~ " · stale=" ~ st.treeStore.countStale().to!string
        ~ (st.treeSearchResult.paths.length ? (" · " ~ st.treeSearchResult.paths.length.to!string ~ " matching path(s)") : "");
}

private void runTreeSearch(ref GuiState st) @trusted
{
    ensureTreeLoaded(st);
    if (!st.treeQueryText.value.strip.length)
    {
        st.treeSearchResult = TreeQueryResult.init;
        updateTreeStatus(st);
        return;
    }
    TreeQueryOptions qopts;
    qopts.beam = 3;
    qopts.weakThreshold = 0.06;
    qopts.strongThreshold = 0.80;
    st.treeSearchResult = st.treeStore.query(st.treeQueryText.value, qopts);
    if (st.treeSearchResult.paths.length)
        st.selectedTreeNodeId = st.treeSearchResult.paths[0].finalNodeId;
    updateTreeStatus(st);
}

private struct TreeDisplayItem
{
    const(SummaryNode)* node;
    size_t depth;
}

private TreeDisplayItem[] collectTreeDisplayItems(const(SummaryTreeStore) store, int levelFilter, size_t maxItems = 200) @trusted
{
    TreeDisplayItem[] out_;
    if (store is null || !store.nodes.length)
        return out_;
    if (levelFilter >= 0)
    {
        foreach (ref n; store.nodes)
            if (n.level == cast(ubyte) levelFilter && out_.length < maxItems)
                out_ ~= TreeDisplayItem(&n, 0);
        return out_;
    }
    bool[string] seen;
    void walk(string id, size_t depth)
    {
        if (out_.length >= maxItems || id in seen)
            return;
        auto np = store.findNode(id);
        if (np is null)
            return;
        seen[id] = true;
        out_ ~= TreeDisplayItem(np, depth);
        foreach (cid; np.childIds)
            walk(cid, depth + 1);
    }

    foreach (ref n; store.nodes)
        if (n.level == 3)
            walk(n.id, 0);
    foreach (ref n; store.nodes)
        if (n.level == 2 && !(n.id in seen))
            walk(n.id, 0);
    foreach (ref n; store.nodes)
        if (!(n.id in seen) && out_.length < maxItems)
            out_ ~= TreeDisplayItem(&n, 0);
    return out_;
}

private Widget renderSummaryTreePane(ref GuiState st, ref DuiApp app, float viewW) @trusted
{
    ensureTreeLoaded(st);
    auto sp = &st;
    auto ap = &app;

    // Collect illuminated nodes from active search paths & selected node's child_ids
    bool[string] childHighlight;
    const(SummaryNode)* selNode = st.selectedTreeNodeId.length ? st.treeStore.findNode(st.selectedTreeNodeId) : null;
    if (selNode !is null)
        foreach (cid; selNode.childIds)
            childHighlight[cid] = true;

    double[string] matchedScore;
    bool[string] branchLit;
    foreach (ref pth; st.treeSearchResult.paths)
        foreach (ref step; pth.steps)
        {
            branchLit[step.nodeId] = true;
            if (auto prev = step.nodeId in matchedScore)
            {
                if (step.score > *prev)
                    *prev = step.score;
            }
            else
                matchedScore[step.nodeId] = step.score;
        }

    Widget[] zoomBtns;
    const(char)[][] zoomLbls;
    void addZoom(string lbl, int lvl)
    {
        zoomBtns ~= StyledButton(lbl, st.treeLevelFilter == lvl ? ButtonVariant.accent : ButtonVariant.secondary, () @safe {
            sp.treeLevelFilter = lvl;
            sp.tick = sp.tick.value + 1;
        });
        zoomLbls ~= lbl;
    }
    addZoom("All Levels", -1);
    addZoom("L3 Root", 3);
    addZoom("L2 Topics", 2);
    addZoom("L1 Chunks", 1);
    addZoom("L0 Raw", 0);

    const leftWidth = max(260f, viewW * 0.44f);
    const rightWidth = max(280f, viewW - leftWidth - 52f);
    const leftChars = max(cast(size_t) 24, cast(size_t)((leftWidth - 56f) / 7.8f));
    const rightChars = max(cast(size_t) 30, cast(size_t)((rightWidth - 56f) / 7.8f));

    auto items = collectTreeDisplayItems(st.treeStore, st.treeLevelFilter, 200);
    Widget[] treeRows;
    foreach (ref item; items)
    {
        auto n = item.node;
        auto nid = n.id;
        const selected = nid == st.selectedTreeNodeId;
        const isChild = (nid in childHighlight) !is null;
        const isMatch = (nid in branchLit) !is null;

        string indentPrefix;
        foreach (_; 0 .. min(item.depth, cast(size_t) 3))
            indentPrefix ~= "· ";

        Widget[] hdrItems;
        hdrItems ~= Badge("L" ~ n.level.to!string, selected || isMatch ? BadgeVariant.accent : BadgeVariant.secondary);
        if (n.stale)
            hdrItems ~= Badge("stale", BadgeVariant.secondary);
        if (isChild)
            hdrItems ~= Badge("child", BadgeVariant.accent);
        if (isMatch)
            hdrItems ~= Badge("match", BadgeVariant.accent);
        auto shortId = n.topic.length ? n.topic : nid;
        hdrItems ~= Label(indentPrefix ~ shortId, LabelStyle.headline);

        Widget[] colItems;
        colItems ~= HStack(hdrItems).spacing(6).alignItems(AlignItems.Center).width(Length.percent(100));
        auto metaLine = formatDateUtc(n.sourceSpan.firstTs) ~ " · "
            ~ n.repoId ~ (n.childIds.length ? (" · " ~ n.childIds.length.to!string ~ " child(ren)") : " · leaf");
        foreach (ln; wrapLinesForBox(metaLine, leftChars, 1))
            colItems ~= Label(ln, LabelStyle.caption);
        foreach (ln; wrapLinesForBox(n.text, leftChars, 2))
            colItems ~= Label(ln, LabelStyle.caption);

        treeRows ~= ClickRow(
            VStack(colItems).spacing(2).width(Length.percent(100)).alignItems(AlignItems.Stretch),
            selected || isChild || isMatch,
            () @safe {
                sp.selectedTreeNodeId = nid;
                sp.tick = sp.tick.value + 1;
            });
    }
    if (!treeRows.length)
        treeRows ~= Label("Tree is empty. Click Build Tree to index catalog sessions.", LabelStyle.caption);

    Widget[] detailNodes;
    if (selNode !is null)
    {
        Widget[] headBadges;
        headBadges ~= Badge("L" ~ selNode.level.to!string, BadgeVariant.accent);
        if (selNode.stale)
            headBadges ~= Badge("stale", BadgeVariant.secondary);
        if (selNode.parentIds.length)
        {
            auto pid = selNode.parentIds[0];
            headBadges ~= StyledButton("Up to Parent", ButtonVariant.secondary, () @safe {
                sp.selectedTreeNodeId = pid;
                sp.tick = sp.tick.value + 1;
            });
        }
        detailNodes ~= HStack(headBadges).spacing(6).alignItems(AlignItems.Center).width(Length.percent(100));
        foreach (ln; wrapLinesForBox(selNode.id, rightChars, 2))
            detailNodes ~= Label(ln, LabelStyle.title3);
        auto meta = (selNode.repoId.length ? selNode.repoId : "workspace")
            ~ " · " ~ (selNode.topic.length ? selNode.topic : "general")
            ~ " · " ~ formatDateUtc(selNode.sourceSpan.firstTs)
            ~ ".." ~ formatDateUtc(selNode.sourceSpan.lastTs);
        foreach (ln; wrapLinesForBox(meta, rightChars, 2))
            detailNodes ~= Label(ln, LabelStyle.caption);

        Widget[] txtLines;
        foreach (ln; wrapLinesForBox(selNode.text, rightChars, 14))
            txtLines ~= Label(ln, LabelStyle.body);
        detailNodes ~= hintSurface(
            VStack(txtLines).spacing(3).padding(10).width(Length.percent(100)).alignItems(AlignItems.Stretch),
            SurfaceRole.card, false, 6).width(Length.percent(100));

        if (selNode.identifiers.length)
        {
            detailNodes ~= Label("Verbatim identifiers", LabelStyle.headline);
            string idLine;
            foreach (idx, idv; selNode.identifiers)
            {
                if (idx >= 12)
                    break;
                if (idx > 0)
                    idLine ~= ", ";
                idLine ~= idv;
            }
            foreach (ln; wrapLinesForBox(idLine, rightChars, 3))
                detailNodes ~= Label(ln, LabelStyle.caption);
        }

        if (selNode.childIds.length)
        {
            detailNodes ~= Label("Child pointers (" ~ selNode.childIds.length.to!string ~ ")", LabelStyle.headline);
            Widget[] cBtns;
            const(char)[][] cLbls;
            foreach (i, cid; selNode.childIds)
            {
                if (i >= 10)
                    break;
                auto targetId = cid;
                auto lbl = cid.length > 26 ? cid[0 .. 26] : cid;
                cBtns ~= StyledButton(lbl, ButtonVariant.accent, () @safe {
                    sp.selectedTreeNodeId = targetId;
                    sp.tick = sp.tick.value + 1;
                });
                cLbls ~= lbl;
            }
            detailNodes ~= ButtonWrap(cBtns, cLbls, rightWidth - 36f);
        }

        if (st.treeSearchResult.paths.length)
        {
            detailNodes ~= Label("Matching traversal paths", LabelStyle.headline);
            foreach (pi, ref pth; st.treeSearchResult.paths)
            {
                if (pi >= 3)
                    break;
                string chainTxt;
                foreach (si, ref stp; pth.steps)
                {
                    if (si > 0)
                        chainTxt ~= " -> ";
                    chainTxt ~= "L" ~ stp.level.to!string ~ ":" ~ (stp.topic.length ? stp.topic : stp.nodeId);
                }
                Widget[] pLines;
                foreach (ln; wrapLinesForBox(chainTxt ~ " (stop=" ~ pth.stoppedReason ~ ")", rightChars, 2))
                    pLines ~= Label(ln, LabelStyle.caption);
                detailNodes ~= hintSurface(
                    VStack(pLines).spacing(2).padding(8).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                    SurfaceRole.card, false, 6).width(Length.percent(100));
            }
        }

        if (selNode.level > 0)
        {
            auto leaves = st.treeStore.collectLeaves(selNode.id, 10);
            if (leaves.length)
            {
                detailNodes ~= Label("Raw L0 leaf excerpts (" ~ leaves.length.to!string ~ ")", LabelStyle.headline);
                foreach (ref lf; leaves)
                {
                    Widget[] lLines;
                    lLines ~= Label(lf.id ~ " · " ~ formatDateUtc(lf.sourceSpan.firstTs), LabelStyle.caption);
                    foreach (ln; wrapLinesForBox(lf.text, rightChars, 4))
                        lLines ~= Label(ln, LabelStyle.body);
                    detailNodes ~= hintSurface(
                        VStack(lLines).spacing(2).padding(8).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                        SurfaceRole.card, false, 6).width(Length.percent(100));
                }
            }
        }
    }
    else
    {
        detailNodes ~= Label("Select a summary tree node to inspect its child_ids and raw L0 excerpts.", LabelStyle.caption);
    }

    auto staleLbl = "Refresh (" ~ st.treeStore.countStale().to!string ~ ")";
    auto topRow = HStack(
        hintSurface(
            boundTextField(st.treeQueryText, "Search summary tree (e.g. view-check SHA, worktree decision)...")
                .width(Length.percent(100))
                .height(34),
            SurfaceRole.none, false, 6).width(Length.px(max(140f, viewW - 430f))).flexGrow(1),
        StyledButton("Search", ButtonVariant.accent, () @safe {
            runTreeSearch(*sp);
            sp.tick = sp.tick.value + 1;
        }),
        StyledButton(st.treeBusy ? "Building..." : "Build Tree", ButtonVariant.secondary, () @trusted {
            if (sp.treeBusy)
                return;
            sp.treeBusy = true;
            sp.treeStatusLine = "Building incremental L0-L3 summary tree...";
            sp.tick = sp.tick.value + 1;
            ap.requestRebuild();
            auto thr = new Thread(() @trusted {
                try
                {
                    buildTreeFromCatalog(TreeBuildOptions.init);
                    sp.treeStore = SummaryTreeStore.load();
                    sp.treeLoaded = true;
                    sp.treeBusy = false;
                    updateTreeStatus(*sp);
                }
                catch (Exception e)
                {
                    sp.treeBusy = false;
                    sp.treeStatusLine = "Build failed: " ~ e.msg;
                }
                sp.tick = sp.tick.value + 1;
                ap.requestRebuild();
            });
            thr.isDaemon = true;
            thr.start();
        }),
        StyledButton(staleLbl, ButtonVariant.secondary, () @trusted {
            if (sp.treeStore is null)
                return;
            auto rep = sp.treeStore.refreshStaleNodes(false);
            sp.treeStore.save();
            sp.treeStatusLine = "Refreshed " ~ rep.totalRefreshed().to!string ~ " stale node(s); skipped " ~ rep.skippedClean.to!string ~ " clean.";
            sp.tick = sp.tick.value + 1;
        }),
    ).spacing(8).paddingXY(14, 8).alignItems(AlignItems.Center).width(Length.percent(100));

    auto zoomBar = VStack(
        ButtonWrap(zoomBtns, zoomLbls, viewW - 36f),
        Label(st.treeStatusLine, LabelStyle.caption),
    ).spacing(4).paddingXY(14, 4).width(Length.percent(100)).alignItems(AlignItems.Stretch);

    auto split = HStack(
        hintSurface(
            ScrollArea_("tree-scroll", LongCol(treeRows, 4f)).padding(6),
            SurfaceRole.sidebar, false, 8)
            .width(Length.px(leftWidth))
            .height(Length.percent(100))
            .clipContent(true),
        hintSurface(
            ScrollArea_("tree-detail-scroll", LongCol(detailNodes, 6f)).padding(10),
            SurfaceRole.card, false, 8)
            .width(Length.px(rightWidth))
            .flexGrow(1)
            .height(Length.percent(100))
            .clipContent(true),
    ).spacing(10).paddingXY(14, 8).flexGrow(1).width(Length.percent(100)).alignItems(AlignItems.Stretch);

    return VStack(topRow, zoomBar, split)
        .spacing(4).flexGrow(1).width(Length.percent(100)).alignItems(AlignItems.Stretch);
}

private Widget renderSearchPane(ref GuiState st, ref DuiApp app, float viewW) @trusted
{
    auto sp = &st;
    auto ap = &app;

    // Mode + Recency chips
    Widget[] filterBtns;
    const(char)[][] filterLbls;

    void addChip(string lbl, bool active, ClickHandler cb)
    {
        filterBtns ~= StyledButton(lbl, active ? ButtonVariant.accent : ButtonVariant.secondary, cb);
        filterLbls ~= lbl;
    }

    foreach (m; ["hybrid", "keyword", "semantic"])
    {
        auto modeVal = m;
        auto titleLbl = m == "hybrid" ? "Hybrid" : (m == "keyword" ? "Keyword" : "Semantic");
        addChip(titleLbl, st.modeText.value == modeVal, () @safe {
            sp.modeText = modeVal;
            refreshData(*sp, true);
            sp.tick = sp.tick.value + 1;
        });
    }
    static immutable int[5] daysOpts = [1, 7, 14, 30, 0];
    static immutable string[5] daysLabels = ["24h", "7d", "14d", "30d", "All"];
    foreach (idx, dVal; daysOpts)
    {
        const dv = dVal;
        addChip(daysLabels[idx], st.sinceDays.value == dv, () @safe {
            sp.sinceDays = dv;
            refreshData(*sp, true);
            sp.tick = sp.tick.value + 1;
        });
    }
    addChip("Any Harness", st.harnessFilter.value.length == 0, () @safe {
        sp.harnessFilter = "";
        refreshData(*sp, true);
        sp.tick = sp.tick.value + 1;
    });
    foreach (c; st.connectors)
    {
        if (!c.detected)
            continue;
        auto hid = c.id;
        addChip(c.id, st.harnessFilter.value == hid, () @safe {
            sp.harnessFilter = hid;
            refreshData(*sp, true);
            sp.tick = sp.tick.value + 1;
        });
    }

    const leftWidth = max(250f, viewW * 0.42f);
    const rightWidth = max(280f, viewW - leftWidth - 52f);
    const leftChars = max(cast(size_t) 24, cast(size_t)((leftWidth - 48f) / 7.8f));
    const rightChars = max(cast(size_t) 30, cast(size_t)((rightWidth - 56f) / 7.8f));

    Widget[] hitRows;
    foreach (ref h; st.hits)
    {
        auto sid = h.sessionId;
        const selected = sid == st.selectedSessionId;
        Widget[] colItems;
        foreach (ln; wrapLinesForBox(h.title.length ? h.title : sid, leftChars, 2))
            colItems ~= Label(ln, LabelStyle.headline);
        colItems ~= Label(h.harnessLabel ~ " · " ~ h.whyMatched, LabelStyle.caption);
        if (h.snippet.length)
            foreach (ln; wrapLinesForBox(h.snippet, leftChars, 2))
                colItems ~= Label(ln, LabelStyle.caption);

        hitRows ~= ClickRow(
            VStack(colItems).spacing(2).width(Length.percent(100)).alignItems(AlignItems.Stretch),
            selected,
            () @safe {
                sp.selectedSessionId = sid;
                sp.selectedSession = loadSession(sid);
                sp.tick = sp.tick.value + 1;
            });
    }
    if (!hitRows.length)
        hitRows ~= Label("No matches yet. Click Reindex or adjust filters.", LabelStyle.caption);

    Widget[] msgNodes;
    if (st.selectedSession.sessionId.length)
    {
        msgNodes ~= HStack(
            VStack(
                Label(st.selectedSession.title.length ? st.selectedSession.title : st.selectedSession.sessionId, LabelStyle.title3),
                Label(st.selectedSession.harnessLabel ~ " · " ~ to!string(st.selectedSession.messages.length) ~ " turns", LabelStyle.caption),
            ).spacing(2).flexGrow(1).alignItems(AlignItems.Stretch),
            StyledButton("Copy Context", ButtonVariant.secondary, () @trusted {
                import app_essentials : copyTextToClipboard;
                auto b = appender!string;
                b.put("# " ~ sp.selectedSession.title ~ " (" ~ sp.selectedSession.harnessLabel ~ ")\n");
                foreach (m; sp.selectedSession.messages)
                    b.put("\n[" ~ m.role ~ "]\n" ~ m.text ~ "\n");
                copyTextToClipboard(b.data);
                sp.statusLine = "Copied session context to clipboard.";
                sp.tick = sp.tick.value + 1;
            }),
        ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center);

        if (st.selectedSession.sourcePath.length)
            foreach (ln; wrapLinesForBox("Source: " ~ st.selectedSession.sourcePath, rightChars, 2))
                msgNodes ~= Label(ln, LabelStyle.caption);

        size_t shown;
        foreach (ref m; st.selectedSession.messages)
        {
            if (shown++ >= 60)
                break;
            Widget[] turnLines;
            turnLines ~= Label(m.role, LabelStyle.headline);
            foreach (ln; wrapLinesForBox(m.text, rightChars, 6))
                turnLines ~= Label(ln, LabelStyle.body);
            msgNodes ~= hintSurface(
                VStack(turnLines).spacing(3).padding(8).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                SurfaceRole.card, false, 6).width(Length.percent(100));
        }
    }
    else
    {
        msgNodes ~= Label("Select a search result to inspect the full conversation.", LabelStyle.caption);
    }

    auto searchRow = HStack(
        hintSurface(
            boundTextField(st.queryText, "Search all agent chats (e.g. vibrato mismatch button cog)...")
                .width(Length.percent(100))
                .height(34),
            SurfaceRole.none, false, 6).width(Length.px(max(160f, viewW - 236f))).flexGrow(1),
        StyledButton("Search", ButtonVariant.accent, () @safe {
            refreshData(*sp, true);
            sp.tick = sp.tick.value + 1;
        }),
        StyledButton(st.indexingBusy ? "Indexing..." : "Reindex", ButtonVariant.secondary, () @trusted {
            if (sp.indexingBusy)
                return;
            sp.indexingBusy = true;
            sp.statusLine = "Indexing local harnesses...";
            sp.tick = sp.tick.value + 1;
            ap.requestRebuild();
            auto thr = new Thread(() @trusted {
                try
                {
                    rebuildIndex(IndexOptions.init);
                    sp.indexingBusy = false;
                    refreshData(*sp, true);
                }
                catch (Exception e)
                {
                    sp.indexingBusy = false;
                    sp.statusLine = "Index failed: " ~ e.msg;
                }
                sp.tick = sp.tick.value + 1;
                ap.requestRebuild();
            });
            thr.isDaemon = true;
            thr.start();
        }),
    ).spacing(8).paddingXY(14, 8).alignItems(AlignItems.Center).width(Length.percent(100));

    auto chipsBar = VStack(
        ButtonWrap(filterBtns, filterLbls, viewW - 36f),
        Label(st.statusLine, LabelStyle.caption),
    ).spacing(4).paddingXY(14, 4).width(Length.percent(100)).alignItems(AlignItems.Stretch);

    auto split = HStack(
        hintSurface(
            ScrollArea_("results-scroll", LongCol(hitRows, 4f)).padding(6),
            SurfaceRole.sidebar, false, 8)
            .width(Length.px(leftWidth))
            .height(Length.percent(100))
            .clipContent(true),
        hintSurface(
            ScrollArea_("detail-scroll", LongCol(msgNodes, 6f)).padding(10),
            SurfaceRole.card, false, 8)
            .width(Length.px(rightWidth))
            .flexGrow(1)
            .height(Length.percent(100))
            .clipContent(true),
    ).spacing(10).paddingXY(14, 8).flexGrow(1).width(Length.percent(100)).alignItems(AlignItems.Stretch);

    return VStack(searchRow, chipsBar, split)
        .spacing(4).flexGrow(1).width(Length.percent(100)).alignItems(AlignItems.Stretch);
}

Widget buildAtlasRoot(ref GuiState st, ref DuiApp app) @trusted
{
    const vw = app.dew.width > 0 ? app.dew.width : 1200f;
    beginKitBuild(vw);

    auto sp = &st;
    auto ap = &app;
    auto topBar = WindowTitleBar(
        WindowChromeMode.native_,
        [
            Label("Chat Atlas", LabelStyle.title3),
            Label(atlasVersion, LabelStyle.caption),
        ],
        [
            StyledButton("Search", st.screen == Screen.search ? ButtonVariant.accent : ButtonVariant.secondary, () @safe {
                sp.screen = Screen.search;
                sp.tick = sp.tick.value + 1;
            }),
            StyledButton("Summary Tree", st.screen == Screen.tree ? ButtonVariant.accent : ButtonVariant.secondary, () @safe {
                sp.screen = Screen.tree;
                ensureTreeLoaded(*sp);
                sp.tick = sp.tick.value + 1;
            }),
            StyledButton("Connectors", st.screen == Screen.connectors ? ButtonVariant.accent : ButtonVariant.secondary, () @safe {
                sp.screen = Screen.connectors;
                sp.connectors = loadConnectorsSnapshot(true);
                sp.tick = sp.tick.value + 1;
            }),
            StyledButton("Settings", st.screen == Screen.settings ? ButtonVariant.accent : ButtonVariant.secondary, () @safe {
                sp.screen = Screen.settings;
                sp.tick = sp.tick.value + 1;
            }),
            StyledButton(st.isDark ? "Light" : "Dark", ButtonVariant.secondary, () @safe {
                sp.isDark = !sp.isDark;
                ap.theme.setMode(sp.isDark ? ThemeMode.dark : ThemeMode.light);
                ap.requestRebuild();
            }),
        ],
        WindowControlActions.init,
        44f
    );

    Widget body;
    final switch (st.screen)
    {
    case Screen.search:
        body = renderSearchPane(st, app, vw);
        break;
    case Screen.tree:
        body = renderSummaryTreePane(st, app, vw);
        break;
    case Screen.connectors:
        body = renderConnectorsPane(st, vw);
        break;
    case Screen.settings:
        body = renderUpdatesPane(st);
        break;
    }

    // Bind hidden tick so background updates trigger rebuild reliably.
    if (st.tick.value < 0)
        body = VStack(body).width(Length.percent(100));

    return VStack(topBar, body)
        .spacing(0).width(Length.percent(100)).height(Length.percent(100)).alignItems(AlignItems.Stretch);
}

int runSelfTest() @trusted
{
    GuiState st;
    initEssentials(st);
    st.connectors = [
        ConnectorInfo("antigravity", "Antigravity", "harness", true, 3, [`C:\Users\demo\.gemini\antigravity`], ""),
        ConnectorInfo("cursor", "Cursor (Grok Code)", "harness", true, 2, [`C:\Users\demo\AppData\Roaming\Cursor`], ""),
        ConnectorInfo("gemini", "Gemini Chat (Local & Exports)", "service", true, 1, [`C:\Users\demo\Downloads\Gemini-Export.md`], ""),
    ];
    st.hits = [
        SearchHit("demo:1", "antigravity", "Antigravity", "Vibrato Dew/DUI mismatch & cog layout", "dev-centr",
            `C:\Users\demo\.gemini\antigravity\demo.jsonl`, 1797000000,
            "Button text & sizing mismatch in settings cog and light/dark mode toggles.", 0.94, "fts5+vector-chain+recency"),
    ];
    st.selectedSessionId = "demo:1";
    st.selectedSession = ChatSession("demo:1", "antigravity", "Antigravity", "dev-centr",
        "Vibrato Dew/DUI mismatch & cog layout", 1797000000, `C:\Users\demo\.gemini\antigravity\demo.jsonl`,
        [
            ChatMessage("0", "user", "Check light mode, dark mode, settings cog button mismatch in Vibrato.", 1797000000),
            ChatMessage("1", "assistant", "Found Chips/ButtonWrap intrinsic width clipping and fixed multi-pass VStack layout.", 1797000010),
        ]);
    st.statusLine = "1 result(s) across 1 sessions (1 shards)";

    BenchmarkCase[] benchCases;
    st.treeStore = buildFixtureTree("", benchCases);
    st.treeLoaded = true;
    st.treeQueryText = "which SHA renamed view-check";
    runTreeSearch(st);
    st.selectedTreeNodeId = "l2:dev-centr-chat-atlas:view-check-rename";

    DuiApp app;
    app.theme.setMode(ThemeMode.dark);
    auto sp = &st;
    auto ap = &app;
    app.init((ref UiBuilder ui) @trusted { return buildAtlasRoot(*sp, *ap); }, null);

    size_t issues;
    void checkScreen(string label, Screen scr, float w, float h, ThemeMode tm)
    {
        st.screen = scr;
        app.theme.setMode(tm);
        app.dew.syncFromFramebuffer(cast(uint) w, cast(uint) h, ScaleFactor(1, 1));
        app.requestRebuild();
        app.rebuild();
        fixIntrinsicSizes(app.dew.ui.store, app.dew.root);
        layoutTree(app.dew.ui.store, app.dew.root, app.dew.width, app.dew.height);
        app.frame(0);
        auto rep = auditLayout(app.dew.ui.store, app.dew.root, app.dew.list);
        size_t bad;
        foreach (iss; rep)
        {
            bad++;
            stderr.writefln("  LAYOUT ISSUE [%s]: %s (%s)", label, iss.detail, iss.kind);
        }
        issues += bad;
        writefln("%-5s %s (%sx%s, %d nodes)", bad == 0 ? "ok" : "FAIL", label, cast(int) w, cast(int) h, app.dew.ui.store.length);
    }

    writefln("DevCentr Chat Atlas %s self-test", atlasVersion);
    checkScreen("Search Dark", Screen.search, 1280, 800, ThemeMode.dark);
    checkScreen("Summary Tree Dark", Screen.tree, 1280, 800, ThemeMode.dark);
    checkScreen("Summary Tree Light", Screen.tree, 1280, 800, ThemeMode.light);
    checkScreen("Connectors Light", Screen.connectors, 1280, 800, ThemeMode.light);
    checkScreen("Settings Dark", Screen.settings, 1280, 800, ThemeMode.dark);
    checkScreen("Search Compact", Screen.search, 900, 600, ThemeMode.dark);
    checkScreen("Summary Tree Compact", Screen.tree, 900, 600, ThemeMode.dark);
    writefln("Self-test summary: %d layout issue(s)", issues);
    return issues == 0 ? 0 : 1;
}

int launchGui(string initialQuery = "") @trusted
{
    version (Windows)
    {
        version (ChatAtlasWindowed)
        {
            import chat_atlas.win32_host;
            import dui.window.single_instance : acquireSingleInstance, bringWindowToForegroundAndPulse;

            auto singleGuard = acquireSingleInstance(
                chatAtlasVersionedMutex(atlasVersion),
                chatAtlasVersionedWindowClass(atlasVersion),
                WM_APP_ACTIVATE_INSTANCE,
                initialQuery,
                chatAtlasCopyDataTag);
            if (singleGuard.alreadyRunning)
                return 0;
            scope (exit)
                singleGuard.release();

            GuiState st;
            st.queryText = initialQuery;
            st.isDark = systemPrefersDark();
            initEssentials(st);
            refreshData(st, true);

            DuiApp app;
            app.theme.reset(st.isDark ? ThemeMode.dark : ThemeMode.light);
            auto sp = &st;
            auto ap = &app;
            setContextMenuPresenter((float x, float y, ContextMenuItem[] items) @trusted {
                sp.activeContextMenuItems = items;
                float mw, mh;
                measureContextMenuSize(items, mw, mh);
                ap.overlays.openAtPoint("context-menu", x, y, mw, mh);
                ap.requestRebuild();
            });
            app.buildOverlay = (ref UiBuilder ui, float ow, float oh) @trusted {
                if (ap.overlays.activeId == "context-menu")
                {
                    return buildContextMenu(sp.activeContextMenuItems, () @safe {
                        ap.overlays.close();
                        ap.requestRebuild();
                    });
                }
                return Spacer(0);
            };
            app.init((ref UiBuilder ui) @trusted { return buildAtlasRoot(*sp, *ap); }, null);
            auto host = new Win32HostWindow(ap);
            host.onSystemTheme = (bool dark) @trusted {
                sp.isDark = dark;
                ap.requestRebuild();
                host.invalidate();
            };
            host.onLaunchQuery = (string query) @trusted {
                sp.queryText = query;
                sp.screen = Screen.search;
                refreshData(*sp, true);
                sp.tick = sp.tick.value + 1;
                ap.requestRebuild();
                host.invalidate();
            };
            host.onActivateInstance = () @trusted {
                bringWindowToForegroundAndPulse(cast(void*) host.hwnd, ap.theme.current.colors.accent);
            };
            host.onKeyPre = (KeyEvent ev) @safe {
                if (ev.phase == KeyPhase.Down && ev.key == "Enter" && (sp.screen == Screen.search || sp.screen == Screen.tree))
                {
                    () @trusted {
                        if (sp.screen == Screen.tree)
                            runTreeSearch(*sp);
                        else
                            refreshData(*sp, true);
                        sp.tick = sp.tick.value + 1;
                    }();
                    ap.requestRebuild();
                    return true;
                }
                return false;
            };
            if (!host.create("DevCentr ChatSearch", 1220, 780, atlasVersion))
                return 1;
            host.show();
            return host.run();
        }
        else
        {
            return runSelfTest();
        }
    }
    else
    {
        return runSelfTest();
    }
}
