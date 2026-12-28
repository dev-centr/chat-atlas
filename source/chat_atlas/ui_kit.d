/// Responsive layout, ScrollArea, ClickRow, and ButtonWrap helpers for Chat Atlas.
module chat_atlas.ui_kit;

import dui;
import std.algorithm : max, min;

private __gshared float gContentWidth = 960;

struct ScrollArea
{
    string key;
    NodeId id;
}

private __gshared ScrollArea[] gScrollAreas;
private __gshared float[string] gScrollOffsets;

void beginKitBuild(float contentWidth) @trusted nothrow
{
    gContentWidth = contentWidth > 200 ? contentWidth : 200;
    gScrollAreas.length = 0;
}

float contentWidth() @trusted nothrow
{
    return gContentWidth;
}

float scrollOffset(string key) @trusted nothrow
{
    try
        return gScrollOffsets.get(key, 0f);
    catch (Exception)
        return 0f;
}

void setScrollOffset(string key, float v) @trusted nothrow
{
    try
        gScrollOffsets[key] = v < 0 ? 0 : v;
    catch (Exception)
    {
    }
}

private struct Sz
{
    float w = 0;
    float h = 0;
}

private bool isStackKind(NodeKind k) @safe @nogc pure nothrow
{
    return k == NodeKind.VStack || k == NodeKind.HStack || k == NodeKind.Container;
}

private bool isVerticalKind(NodeKind k) @safe @nogc pure nothrow
{
    return k == NodeKind.VStack || k == NodeKind.Container || k == NodeKind.ScrollView
        || k == NodeKind.Canvas || k == NodeKind.Custom;
}

void fixIntrinsicSizes(ref NodeStore store, NodeId root) @trusted
{
    if (!root.valid)
        return;
    fixNode(store, root, NodeKind.Container, false, true);
}

private Sz fixNode(ref NodeStore s, NodeId id, NodeKind parentKind, bool parentStretch, bool isRoot) @trusted
{
    ref Node n = s[id];
    float sumW = 0, sumH = 0, maxW = 0, maxH = 0;
    size_t count;
    for (auto c = n.firstChild; c.valid && count < 128; c = s[c].nextSibling)
    {
        const cs = fixNode(s, c, n.kind, n.alignItems == AlignItems.Stretch, false);
        sumW += cs.w;
        sumH += cs.h;
        maxW = max(maxW, cs.w);
        maxH = max(maxH, cs.h);
        count++;
    }
    const gaps = count > 1 ? n.spacing * (count - 1) : 0;
    Sz r;
    final switch (n.kind)
    {
    case NodeKind.Text:
    case NodeKind.Button:
    case NodeKind.TextField:
    case NodeKind.CheckBox:
        {
            auto label = n.text.length ? n.text : n.placeholder;
            r.w = measureText(label, n.fontSize, n.bold, n.fontFamily) + n.padX * 2;
            if (n.kind == NodeKind.Button || n.kind == NodeKind.TextField)
                r.w += 16;
            if (n.kind == NodeKind.CheckBox)
                r.w += n.fontSize + 8;
            r.h = n.fontSize * (n.bold ? 1.4f : 1.25f) + n.padY * 2;
        }
        break;
    case NodeKind.Icon:
        r.w = n.iconSize + n.padX * 2;
        r.h = n.iconSize + n.padY * 2;
        break;
    case NodeKind.Spacer:
    case NodeKind.MeshView:
        break;
    case NodeKind.HStack:
        r.w = sumW + gaps + n.padX * 2;
        r.h = maxH + n.padY * 2;
        break;
    case NodeKind.VStack:
    case NodeKind.Container:
    case NodeKind.ScrollView:
    case NodeKind.Canvas:
    case NodeKind.Custom:
        r.w = maxW + n.padX * 2;
        r.h = sumH + gaps + n.padY * 2;
        if (n.kind == NodeKind.ScrollView)
            r.h = 0;
        break;
    }

    if (n.width.kind == Length.Kind.Px)
        r.w = n.width.value;
    if (n.height.kind == Length.Kind.Px)
        r.h = n.height.value;

    if (!isRoot && isStackKind(n.kind))
    {
        const parentVertical = isVerticalKind(parentKind);
        if (n.height.kind == Length.Kind.Auto
            && !(n.flexGrow > 0 && parentVertical)
            && !(parentKind == NodeKind.HStack && parentStretch))
            n.height = Length.px(r.h);
        if (n.width.kind == Length.Kind.Auto && parentKind == NodeKind.HStack && n.flexGrow <= 0)
            n.width = Length.px(r.w);
    }
    return r;
}

Widget ScrollArea_(string key, Widget content) @trusted
{
    auto sv = ScrollView(content)
        .anchorId("scroll:" ~ key)
        .middleClickScroll(true)
        .clipContent(true)
        .flexGrow(1)
        .width(Length.percent(100))
        .alignItems(AlignItems.Stretch);
    gScrollAreas ~= ScrollArea(key, sv.id);
    return sv;
}

bool wheelScroll(ref NodeStore store, float x, float y, float deltaY) @trusted
{
    ScrollArea best;
    float bestArea = float.max;
    foreach (a; gScrollAreas)
    {
        if (!a.id.valid || a.id.index >= store.length)
            continue;
        ref Node n = store[a.id];
        if (x < n.x || y < n.y || x > n.x + n.w || y > n.y + n.h)
            continue;
        const area = n.w * n.h;
        if (area < bestArea)
        {
            bestArea = area;
            best = a;
        }
    }
    if (!best.id.valid)
        return false;
    ref Node sv = store[best.id];
    const cur = scrollOffset(best.key);
    const maxOff = max(0f, contentExtent(store, best.id) - sv.h);
    float next = cur + deltaY;
    if (next < 0)
        next = 0;
    if (next > maxOff)
        next = maxOff;
    if (next == cur)
        return false;
    setScrollOffset(best.key, next);
    return true;
}

bool clampScrollAreas(ref NodeStore store) @trusted
{
    bool changed;
    foreach (a; gScrollAreas)
    {
        if (!a.id.valid || a.id.index >= store.length)
            continue;
        ref Node sv = store[a.id];
        const maxOff = max(0f, contentExtent(store, a.id) - sv.h);
        if (sv.scrollY > maxOff)
        {
            sv.scrollY = maxOff;
            setScrollOffset(a.key, maxOff);
            changed = true;
        }
    }
    return changed;
}

float contentExtent(ref NodeStore store, NodeId id) @trusted
{
    ref Node sv = store[id];
    float bottom = sv.y;
    for (auto c = sv.firstChild; c.valid; c = store[c].nextSibling)
        bottom = max(bottom, store[c].y + store[c].h);
    return bottom + sv.scrollY - sv.y + sv.padding;
}

struct ThumbRect
{
    float x, y, w, h;
}

ThumbRect[] scrollThumbs(ref NodeStore store) @trusted
{
    ThumbRect[] r;
    foreach (a; gScrollAreas)
    {
        if (!a.id.valid || a.id.index >= store.length)
            continue;
        ref Node n = store[a.id];
        const total = contentExtent(store, a.id);
        if (total <= n.h + 1 || n.h <= 0)
            continue;
        const frac = n.h / total;
        const th = max(24f, n.h * frac);
        const off = scrollOffset(a.key);
        const ty = n.y + (n.h - th) * (off / (total - n.h));
        r ~= ThumbRect(n.x + n.w - 6, ty, 4, th);
    }
    return r;
}

Widget ClickRow(Widget content, bool selected, ClickHandler onClick) @trusted
{
    auto row = HStack(content).paddingXY(10, 6).spacing(8).alignItems(AlignItems.Center)
        .width(Length.percent(100)).focusable().onClick(onClick);
    return hintSurface(row, selected ? SurfaceRole.listRowSelected : SurfaceRole.listRow, false, 6);
}

Widget LongCol(Widget[] rows, float spacingPx = 6f) @trusted
{
    if (rows.length <= 100)
        return VStack(rows).spacing(spacingPx).alignItems(AlignItems.Stretch).width(Length.percent(100));
    Widget[] chunks;
    for (size_t i = 0; i < rows.length; i += 100)
    {
        const end = min(i + 100, rows.length);
        chunks ~= VStack(rows[i .. end]).spacing(spacingPx).alignItems(AlignItems.Stretch).width(Length.percent(100));
    }
    return VStack(chunks).spacing(spacingPx).alignItems(AlignItems.Stretch).width(Length.percent(100));
}

Widget ButtonWrap(Widget[] buttons, const(char)[][] labels, float maxWidth) @trusted
{
    const limit = maxWidth > 160 ? maxWidth : 160;
    Widget[] rows;
    Widget[] cur;
    float used = 0;
    foreach (i, b; buttons)
    {
        const w = (i < labels.length ? measureText(labels[i], 13, false) : 76) + 38;
        if (cur.length && used + w > limit)
        {
            rows ~= HStack(cur).spacing(6).alignItems(AlignItems.Center);
            cur = null;
            used = 0;
        }
        cur ~= b;
        used += w + 6;
    }
    if (cur.length)
        rows ~= HStack(cur).spacing(6).alignItems(AlignItems.Center);
    if (rows.length == 1)
        return rows[0];
    return VStack(rows).spacing(6).alignItems(AlignItems.Start).width(Length.percent(100));
}
