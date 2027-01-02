/**
 * Native Win32 ClearType DIB/GDI host for ChatAtlas (`WINDOWS_GUI` subsystem,
 * zero console flash, live smooth resize, DPI scaling, cached GDI text metrics,
 * and ScrollView thumb overlays).
 */
module chat_atlas.win32_host;

version (Windows):

import core.sys.windows.windows;
import core.sync.mutex : Mutex;
import std.algorithm : max, min;
import std.math : ceil, floor, sqrt;
import std.utf : toUTF16, toUTF16z;

import dew;
import dui;
import dui.window.frame_pacer : Win32FramePacer, WM_APP_FRAME_TICK;
import dui.window.single_instance : bringWindowToForegroundAndPulse;
import dui.window.theme_queue : ThemeTransitionCoordinator;
import chat_atlas.ui_kit;

/// Shared single-instance identifiers and activation message for the Chat Atlas GUI.
/// Scoped to the exact version string so different versions may run side by side.
enum string chatAtlasWindowClass = "DesktopToolingChatAtlasWnd";
enum string chatAtlasGuiMutex = `Local\DevCentr.ChatAtlas.Gui`;
enum UINT WM_APP_ACTIVATE_INSTANCE = WM_APP + 2;
enum size_t chatAtlasCopyDataTag = 0x4341544C; // "CATL"

string chatAtlasSanitizeVersion(string appVersion) @safe pure nothrow
{
    import std.string : strip;

    const trimmed = appVersion.strip;
    if (!trimmed.length)
        return null;
    char[] buf;
    buf.reserve(trimmed.length);
    foreach (char c; trimmed)
    {
        const bool ok = (c >= 'A' && c <= 'Z')
            || (c >= 'a' && c <= 'z')
            || (c >= '0' && c <= '9')
            || c == '.' || c == '_' || c == '+' || c == '-';
        buf ~= ok ? c : '_';
    }
    return buf.idup;
}

string chatAtlasVersionedMutex(string appVersion) @safe pure nothrow
{
    const tok = chatAtlasSanitizeVersion(appVersion);
    return tok.length ? (chatAtlasGuiMutex ~ ".v" ~ tok) : chatAtlasGuiMutex;
}

string chatAtlasVersionedWindowClass(string appVersion) @safe pure nothrow
{
    const tok = chatAtlasSanitizeVersion(appVersion);
    return tok.length ? (chatAtlasWindowClass ~ "_v" ~ tok) : chatAtlasWindowClass;
}

private enum UINT WM_RBUTTONUP_ = 0x0205;
private enum UINT WM_CONTEXTMENU_ = 0x007B;
private enum UINT WM_DPICHANGED_ = 0x02E0;
private enum UINT WM_COPYDATA_ = 0x004A;
private enum UINT WM_APP_RUNQUEUE = WM_APP + 1;
private enum UINT_PTR TIMER_ANIM = 1;
private enum UINT_PTR TIMER_TICK = 2;
private enum int CLEARTYPE_NATURAL_QUALITY_ = 6;
private enum WPARAM VK_OEM_PLUS_ = 0xBB;
private enum WPARAM VK_OEM_MINUS_ = 0xBD;

pragma(lib, "user32");
pragma(lib, "gdi32");
pragma(lib, "advapi32");

extern (Windows) nothrow @nogc
{
    alias SetDpiCtxFn = BOOL function(HANDLE);
    alias GetDpiForWindowFn = UINT function(HWND);
    LONG RegGetValueW(HKEY, LPCWSTR, LPCWSTR, DWORD, LPDWORD, PVOID, LPDWORD);
    BOOL SetProcessDPIAware();
    ulong GetTickCount64();
    BOOL GetTextExtentExPointW(HDC, LPCWSTR, int, int, LPINT, LPINT, LPSIZE);
}

private struct NamedFontEntry
{
    char[64] fam = 0;
    ubyte famLen;
    int px;
    bool bold;
    HFONT font;
}

private __gshared NamedFontEntry[64] gNamedFontCache;
private __gshared size_t gNamedFontCount;
private __gshared HFONT[2][257] gDefaultFontCache;
private __gshared HDC gMeasureDc;
private __gshared float gMeasureScale = 1.0f;
private __gshared const(char)[] gDefaultUiFont;

private const(char)[] resolveDefaultUiFont() @trusted @nogc nothrow
{
    if (gDefaultUiFont.length)
        return gDefaultUiFont;
    gDefaultUiFont = "Segoe UI";
    return gDefaultUiFont;
}

private HFONT fontFor(int px, bool bold, const(char)[] family = null) @trusted @nogc nothrow
{
    if (px < 1)
        px = 1;
    if (px > 512)
        px = 512;
    if (!family.length && px <= 256)
    {
        auto cached = gDefaultFontCache[px][bold ? 1 : 0];
        if (cached !is null)
            return cached;
        auto defName = resolveDefaultUiFont();
        wchar[64] wbuf = 0;
        const wn = utf8ToUtf16(defName, wbuf[0 .. $ - 1]);
        wbuf[wn] = 0;
        auto f = CreateFontW(-px, 0, 0, 0, bold ? FW_SEMIBOLD : FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET,
            OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_NATURAL_QUALITY_, DEFAULT_PITCH | FF_SWISS,
            wbuf.ptr);
        gDefaultFontCache[px][bold ? 1 : 0] = f;
        return f;
    }
    auto fam = family.length ? family : resolveDefaultUiFont();
    if (fam.length > 63)
        fam = fam[0 .. 63];
    foreach (i; 0 .. gNamedFontCount)
    {
        ref e = gNamedFontCache[i];
        if (e.px == px && e.bold == bold && e.famLen == fam.length && e.fam[0 .. e.famLen] == fam)
            return e.font;
    }
    wchar[64] wbuf = 0;
    const wn = utf8ToUtf16(fam, wbuf[0 .. $ - 1]);
    wbuf[wn] = 0;
    auto f = CreateFontW(-px, 0, 0, 0, bold ? FW_SEMIBOLD : FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET,
        OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_NATURAL_QUALITY_, DEFAULT_PITCH | FF_DONTCARE,
        wbuf.ptr);
    if (gNamedFontCount < gNamedFontCache.length)
    {
        ref e = gNamedFontCache[gNamedFontCount++];
        e.famLen = cast(ubyte) fam.length;
        e.fam[0 .. fam.length] = fam[];
        e.px = px;
        e.bold = bold;
        e.font = f;
    }
    return f;
}

size_t utf8ToUtf16(const(char)[] s, wchar[] outBuf) @trusted @nogc nothrow
{
    size_t o;
    size_t i;
    while (i < s.length && o + 2 < outBuf.length)
    {
        uint c = cast(ubyte) s[i];
        uint cp;
        size_t len = 1;
        if (c < 0x80)
            cp = c;
        else if ((c & 0xE0) == 0xC0 && i + 1 < s.length)
        {
            cp = ((c & 0x1F) << 6) | (s[i + 1] & 0x3F);
            len = 2;
        }
        else if ((c & 0xF0) == 0xE0 && i + 2 < s.length)
        {
            cp = ((c & 0x0F) << 12) | ((s[i + 1] & 0x3F) << 6) | (s[i + 2] & 0x3F);
            len = 3;
        }
        else if ((c & 0xF8) == 0xF0 && i + 3 < s.length)
        {
            cp = ((c & 0x07) << 18) | ((s[i + 1] & 0x3F) << 12) | ((s[i + 2] & 0x3F) << 6) | (s[i + 3] & 0x3F);
            len = 4;
        }
        else
            cp = 0xFFFD;
        i += len;
        if (cp >= 0x10000)
        {
            cp -= 0x10000;
            outBuf[o++] = cast(wchar)(0xD800 + (cp >> 10));
            outBuf[o++] = cast(wchar)(0xDC00 + (cp & 0x3FF));
        }
        else
            outBuf[o++] = cast(wchar) cp;
    }
    return o;
}

private struct GdiMeasureCacheEntry
{
    ulong hash;
    uint len;
    int physPx;
    bool bold;
    ubyte fontLen;
    char[48] fontBuf;
    char[96] textBuf;
    int cx = 0;
}

private __gshared HBITMAP gMeasureDib;
private __gshared HGDIOBJ gMeasureOldBmp;

private __gshared GdiMeasureCacheEntry[2048] gMeasureCache;

private ulong fnv1aMeasure(const(char)[] text, int physPx, bool bold, const(char)[] fontFamily) @trusted @nogc nothrow
{
    ulong h = 14695981039346656037UL;
    foreach (c; text)
    {
        h ^= cast(ubyte) c;
        h *= 1099511628211UL;
    }
    h ^= 0xFF;
    h *= 1099511628211UL;
    foreach (c; fontFamily)
    {
        h ^= cast(ubyte) c;
        h *= 1099511628211UL;
    }
    h ^= cast(ulong) physPx * 1315423911UL + (bold ? 0x9E3779B97F4A7C15UL : 0UL);
    return h | 1UL;
}

float gdiTextMeasureWithFont(const(char)[] text, float fontSize, bool bold, const(char)[] fontFamily) @trusted @nogc nothrow
{
    if (!text.length)
        return 0;
    if (gMeasureDc is null)
        return defaultTextMeasure(text, fontSize, bold);
    const s = gMeasureScale > 0 ? gMeasureScale : 1.0f;
    const physPx = max(1, cast(int)(fontSize * s + 0.5f));
    const bool cacheable = text.length <= 96 && fontFamily.length <= 48;
    ulong h = 0;
    size_t slot = 0;
    if (cacheable)
    {
        h = fnv1aMeasure(text, physPx, bold, fontFamily);
        slot = cast(size_t)(h & (gMeasureCache.length - 1));
        auto e = &gMeasureCache[slot];
        if (e.hash == h && e.len == text.length && e.physPx == physPx && e.bold == bold
            && e.fontLen == fontFamily.length
            && e.fontBuf[0 .. e.fontLen] == fontFamily
            && e.textBuf[0 .. e.len] == text)
            return (cast(float) e.cx) / s;
    }
    wchar[4096] buf = void;
    const n = utf8ToUtf16(text, buf[]);
    if (!n)
        return 0;
    SelectObject(gMeasureDc, fontFor(physPx, bold, fontFamily));
    SIZE sz;
    if (!GetTextExtentExPointW(gMeasureDc, buf.ptr, cast(int) n, 0, null, null, &sz))
        return defaultTextMeasure(text, fontSize, bold);
    const res = (cast(float) sz.cx) / s;
    if (cacheable)
    {
        auto e = &gMeasureCache[slot];
        e.hash = h;
        e.len = cast(uint) text.length;
        e.physPx = physPx;
        e.bold = bold;
        e.fontLen = cast(ubyte) fontFamily.length;
        if (fontFamily.length)
            e.fontBuf[0 .. fontFamily.length] = fontFamily[];
        e.textBuf[0 .. text.length] = text[];
        e.cx = sz.cx;
    }
    return res;
}

float gdiTextMeasure(const(char)[] text, float fontSize, bool bold) @trusted @nogc nothrow
{
    return gdiTextMeasureWithFont(text, fontSize, bold, null);
}

void installGdiTextMeasure() @trusted
{
    if (gMeasureDc is null)
    {
        gMeasureDc = CreateCompatibleDC(null);
        if (gMeasureDc !is null && gMeasureDib is null)
        {
            BITMAPINFO bi;
            bi.bmiHeader.biSize = BITMAPINFOHEADER.sizeof;
            bi.bmiHeader.biWidth = 1;
            bi.bmiHeader.biHeight = -1;
            bi.bmiHeader.biPlanes = 1;
            bi.bmiHeader.biBitCount = 32;
            bi.bmiHeader.biCompression = BI_RGB;
            void* p;
            gMeasureDib = CreateDIBSection(gMeasureDc, &bi, DIB_RGB_COLORS, &p, null, 0);
            if (gMeasureDib !is null)
                gMeasureOldBmp = SelectObject(gMeasureDc, gMeasureDib);
        }
    }
    setTextMeasure(&gdiTextMeasure);
    setTextMeasureWithFont(&gdiTextMeasureWithFont);
}

final class GdiBackend : RenderBackend
{
    HDC target;
    ColorRgba clearColor = ColorRgba.rgb(250, 250, 252);
    ThumbRect[] delegate() overlays;
    ColorRgba overlayColor = ColorRgba.rgba(140, 140, 155, 160);
    float overlayScale = 1.0f;

    HDC memDc;
    HBITMAP dib;
    HGDIOBJ oldBmp;
    uint* bits;
    uint width, height;

    private struct Clip
    {
        int x0, y0, x1, y1;
    }

    private Clip[32] clips;
    private int clipDepth;
    private int savedDcs;
    private bool gdiPending;
    private float rrX = float.nan, rrY, rrW, rrH, rrR;
    private POINT[256] pathPts;
    private float[256] pathFltX;
    private float[256] pathFltY;
    private size_t pathLen;

    this() @trusted
    {
        memDc = CreateCompatibleDC(null);
    }

    ~this() @trusted
    {
        shutdown();
    }

    private static uint pack(ColorRgba c) @safe @nogc pure nothrow
    {
        return (cast(uint) c.r << 16) | (cast(uint) c.g << 8) | cast(uint) c.b;
    }

    override void resize(uint w, uint h) @trusted
    {
        if (w == 0 || h == 0 || (w == width && h == height && bits !is null))
            return;
        if (dib !is null)
        {
            SelectObject(memDc, oldBmp);
            DeleteObject(dib);
            dib = null;
        }
        BITMAPINFO bi;
        bi.bmiHeader.biSize = BITMAPINFOHEADER.sizeof;
        bi.bmiHeader.biWidth = cast(int) w;
        bi.bmiHeader.biHeight = -cast(int) h;
        bi.bmiHeader.biPlanes = 1;
        bi.bmiHeader.biBitCount = 32;
        bi.bmiHeader.biCompression = BI_RGB;
        void* p;
        dib = CreateDIBSection(memDc, &bi, DIB_RGB_COLORS, &p, null, 0);
        bits = cast(uint*) p;
        oldBmp = SelectObject(memDc, dib);
        width = w;
        height = h;
    }

    override void shutdown() @trusted
    {
        if (dib !is null)
        {
            SelectObject(memDc, oldBmp);
            DeleteObject(dib);
            dib = null;
        }
        if (memDc !is null)
        {
            DeleteDC(memDc);
            memDc = null;
        }
    }

    override void present(ref DisplayList list, uint w, uint h) @trusted
    {
        resize(w, h);
        if (bits is null)
            return;
        clipDepth = 0;
        clips[clipDepth++] = Clip(0, 0, cast(int) width, cast(int) height);
        bits[0 .. cast(size_t) width * height] = pack(clearColor);
        SetBkMode(memDc, TRANSPARENT);
        SetTextAlign(memDc, TA_BASELINE | TA_LEFT | TA_NOUPDATECP);
        rrX = float.nan;

        foreach (ref cmd; list.cmds)
        {
            final switch (cmd.op)
            {
            case DrawOp.FillRect:
                flushGdi();
                coverRect(cmd.x, cmd.y, cmd.w, cmd.h, 0, 0, cmd.color);
                rrX = float.nan;
                break;
            case DrawOp.FillRoundedRect:
                flushGdi();
                coverRect(cmd.x, cmd.y, cmd.w, cmd.h, cmd.param, 0, cmd.color);
                rrX = cmd.x; rrY = cmd.y; rrW = cmd.w; rrH = cmd.h; rrR = cmd.param;
                break;
            case DrawOp.StrokeRect:
                {
                    flushGdi();
                    float r = 0;
                    if (rrX == rrX && near(rrX, cmd.x) && near(rrY, cmd.y) && near(rrW, cmd.w) && near(rrH, cmd.h))
                        r = rrR;
                    coverRect(cmd.x, cmd.y, cmd.w, cmd.h, r, cmd.param > 0 ? cmd.param : 1, cmd.color);
                }
                break;
            case DrawOp.FillCircle:
                flushGdi();
                coverRect(cmd.x - cmd.param, cmd.y - cmd.param, cmd.param * 2, cmd.param * 2, cmd.param, 0, cmd.color);
                break;
            case DrawOp.StrokeCircle:
                flushGdi();
                drawLineAA(cmd.x - cmd.w, cmd.y, cmd.x + cmd.w, cmd.y, 1, cmd.color);
                break;
            case DrawOp.Line:
                flushGdi();
                drawLineAA(cmd.x, cmd.y, cmd.w, cmd.h, cmd.param > 0 ? cmd.param : 1.5f, cmd.color);
                break;
            case DrawOp.TextRun:
                drawText(cmd);
                break;
            case DrawOp.ClipPush:
                pushClip(cast(int) cmd.x, cast(int) cmd.y, cast(int)(cmd.x + cmd.w + 0.999f),
                    cast(int)(cmd.y + cmd.h + 0.999f));
                break;
            case DrawOp.ClipPop:
                popClip();
                break;
            case DrawOp.PathBegin:
                pathLen = 0;
                break;
            case DrawOp.PathMoveTo:
            case DrawOp.PathLineTo:
            case DrawOp.PathQuadTo:
            case DrawOp.PathCubicTo:
                if (pathLen < pathPts.length)
                {
                    pathFltX[pathLen] = cmd.x;
                    pathFltY[pathLen] = cmd.y;
                    pathPts[pathLen++] = POINT(cast(int)(cmd.x + 0.5f), cast(int)(cmd.y + 0.5f));
                }
                break;
            case DrawOp.PathClose:
                if (pathLen > 1 && pathLen < pathPts.length)
                {
                    pathFltX[pathLen] = pathFltX[0];
                    pathFltY[pathLen] = pathFltY[0];
                    pathPts[pathLen++] = pathPts[0];
                }
                break;
            case DrawOp.PathFill:
                drawPath(cmd);
                break;
            case DrawOp.PathStroke:
                flushGdi();
                drawPathStrokeAA(cmd.param > 0 ? cmd.param : 1.5f, cmd.color);
                break;
            case DrawOp.ImageBlit:
                break;
            case DrawOp.GlassRegion:
                break;
            }
        }
        while (clipDepth > 1)
            popClip();
        if (overlays !is null)
        {
            flushGdi();
            foreach (t; overlays())
                coverRect(t.x * overlayScale, t.y * overlayScale, t.w * overlayScale,
                    t.h * overlayScale, t.w * overlayScale * 0.5f, 0, overlayColor);
        }
        flushGdi();
        if (target !is null)
            BitBlt(target, 0, 0, cast(int) width, cast(int) height, memDc, 0, 0, SRCCOPY);
    }

    private static bool near(float a, float b) @safe @nogc pure nothrow
    {
        const d = a - b;
        return d < 0.6f && d > -0.6f;
    }

    private void flushGdi() @trusted @nogc nothrow
    {
        if (gdiPending)
        {
            GdiFlush();
            gdiPending = false;
        }
    }

    private void pushClip(int x0, int y0, int x1, int y1) @trusted @nogc nothrow
    {
        const prev = clips[clipDepth - 1];
        const next = Clip(max(prev.x0, x0), max(prev.y0, y0), min(prev.x1, x1), min(prev.y1, y1));
        if (clipDepth < clips.length)
            clips[clipDepth++] = next;
        SaveDC(memDc);
        savedDcs++;
        IntersectClipRect(memDc, next.x0, next.y0, next.x1, next.y1);
    }

    private void popClip() @trusted @nogc nothrow
    {
        if (clipDepth > 1)
            clipDepth--;
        if (savedDcs > 0)
        {
            RestoreDC(memDc, -1);
            savedDcs--;
            SetBkMode(memDc, TRANSPARENT);
            SetTextAlign(memDc, TA_BASELINE | TA_LEFT | TA_NOUPDATECP);
        }
    }

    private void blend(size_t idx, ColorRgba c, float cov) @trusted @nogc nothrow
    {
        const a = cast(int)(c.a * cov + 0.5f);
        if (a <= 0)
            return;
        if (a >= 255)
        {
            bits[idx] = pack(c);
            return;
        }
        const d = bits[idx];
        const dr = (d >> 16) & 0xFF, dg = (d >> 8) & 0xFF, db = d & 0xFF;
        const r = (c.r * a + dr * (255 - a)) / 255;
        const g = (c.g * a + dg * (255 - a)) / 255;
        const b = (c.b * a + db * (255 - a)) / 255;
        bits[idx] = (r << 16) | (g << 8) | b;
    }

    private void coverRect(float x, float y, float w, float h, float r, float ring, ColorRgba c) @trusted @nogc nothrow
    {
        if (w <= 0 || h <= 0 || c.a == 0)
            return;
        r = max(0f, min(r, min(w, h) * 0.5f));
        const cl = clips[clipDepth - 1];
        const x0 = max(cl.x0, cast(int) x);
        const y0 = max(cl.y0, cast(int) y);
        const x1 = min(cl.x1, cast(int)(x + w + 0.999f));
        const y1 = min(cl.y1, cast(int)(y + h + 0.999f));
        if (x0 >= x1 || y0 >= y1)
            return;

        if (ring <= 0 && r <= 0.5f && c.a == 255)
        {
            const fx0 = max(x0, cast(int)(x + 0.5f));
            const fx1 = min(x1, cast(int)(x + w + 0.5f));
            const fy0 = max(y0, cast(int)(y + 0.5f));
            const fy1 = min(y1, cast(int)(y + h + 0.5f));
            if (fx0 < fx1 && fy0 < fy1)
            {
                const packed = pack(c);
                foreach (py; fy0 .. fy1)
                {
                    const size_t row = cast(size_t) py * width;
                    bits[row + fx0 .. row + fx1] = packed;
                }
                return;
            }
        }
        const ir = max(0f, r - ring);
        foreach (py; y0 .. y1)
        {
            const fy = py + 0.5f;
            const size_t row = cast(size_t) py * width;
            foreach (px; x0 .. x1)
            {
                const fx = px + 0.5f;
                float cov = rrCoverage(fx, fy, x, y, w, h, r);
                if (ring > 0)
                    cov -= rrCoverage(fx, fy, x + ring, y + ring, w - ring * 2, h - ring * 2, ir);
                if (cov > 0.002f)
                    blend(row + px, c, cov > 1 ? 1 : cov);
            }
        }
    }

    private static float rrCoverage(float fx, float fy, float x, float y, float w, float h, float r) @safe @nogc pure nothrow
    {
        if (w <= 0 || h <= 0)
            return 0;
        float cx = clamp01(fx - x + 0.5f) * clamp01(x + w - fx + 0.5f);
        float cy = clamp01(fy - y + 0.5f) * clamp01(y + h - fy + 0.5f);
        float cov = cx * cy;
        if (r <= 0.5f || cov <= 0)
            return cov;
        const ccx = fx < x + r ? x + r : (fx > x + w - r ? x + w - r : fx);
        const ccy = fy < y + r ? y + r : (fy > y + h - r ? y + h - r : fy);
        if (ccx == fx || ccy == fy)
            return cov;
        const dx = fx - ccx, dy = fy - ccy;
        return min(cov, clamp01(r - sqrt(dx * dx + dy * dy) + 0.5f));
    }

    private void drawLineAA(float x0, float y0, float x1, float y1, float strokeW, ColorRgba c) @trusted @nogc nothrow
    {
        if (c.a == 0)
            return;
        const halfW = max(0.5f, strokeW * 0.5f);
        const pad = halfW + 1.5f;
        const cl = clips[clipDepth - 1];
        const bx0 = max(cl.x0, cast(int)(min(x0, x1) - pad));
        const by0 = max(cl.y0, cast(int)(min(y0, y1) - pad));
        const bx1 = min(cl.x1, cast(int)(max(x0, x1) + pad + 1));
        const by1 = min(cl.y1, cast(int)(max(y0, y1) + pad + 1));
        const dx = x1 - x0, dy = y1 - y0;
        const len2 = dx * dx + dy * dy;
        foreach (py; by0 .. by1)
        {
            const fy = py + 0.5f;
            const size_t row = cast(size_t) py * width;
            foreach (px; bx0 .. bx1)
            {
                const fx = px + 0.5f;
                const t = len2 > 0 ? clamp01(((fx - x0) * dx + (fy - y0) * dy) / len2) : 0f;
                const cx = x0 + t * dx - fx, cy = y0 + t * dy - fy;
                const cov = clamp01(halfW + 0.5f - sqrt(cx * cx + cy * cy));
                if (cov > 0.002f)
                    blend(row + px, c, cov);
            }
        }
    }

    private void drawPathStrokeAA(float strokeW, ColorRgba c) @trusted @nogc nothrow
    {
        if (pathLen < 2)
            return;
        foreach (i; 1 .. pathLen)
            drawLineAA(pathFltX[i - 1], pathFltY[i - 1], pathFltX[i], pathFltY[i], strokeW, c);
    }

    private static float clamp01(float v) @safe @nogc pure nothrow
    {
        return v < 0 ? 0 : (v > 1 ? 1 : v);
    }

    private void drawText(ref DrawCmd cmd) @trusted nothrow
    {
        if (!cmd.text.length)
            return;
        if (clipDepth > 0)
        {
            const cl = clips[clipDepth - 1];
            const bx = cast(int) floor(cmd.x + 0.5f);
            const baseline = cast(int) floor(cmd.y + 0.5f);
            const approxAscent = max(8, cast(int)(cmd.fontSize * 1.4f + 2));
            const approxDescent = max(4, cast(int)(cmd.fontSize * 0.5f + 2));
            if (bx >= cl.x1 || baseline + approxDescent < cl.y0 || baseline - approxAscent > cl.y1)
                return;
        }
        wchar[4096] buf = void;
        const n = utf8ToUtf16(cmd.text, buf[]);
        SelectObject(memDc, fontFor(cast(int)(cmd.fontSize + 0.5f), cmd.bold, cmd.fontFamily));
        SetTextColor(memDc, RGB(cmd.color.r, cmd.color.g, cmd.color.b));
        TextOutW(memDc, cast(int) floor(cmd.x + 0.5f), cast(int) floor(cmd.y + 0.5f), buf.ptr, cast(int) n);
        gdiPending = true;
    }

    private void drawPath(ref DrawCmd cmd) @trusted @nogc nothrow
    {
        if (pathLen < 2)
            return;
        const col = RGB(cmd.color.r, cmd.color.g, cmd.color.b);
        auto pen = CreatePen(PS_SOLID, max(1, cast(int)(cmd.param + 0.5f)), col);
        auto oldPen = SelectObject(memDc, pen);
        if (cmd.op == DrawOp.PathFill)
        {
            auto br = CreateSolidBrush(col);
            auto oldBr = SelectObject(memDc, br);
            Polygon(memDc, pathPts.ptr, cast(int) pathLen);
            SelectObject(memDc, oldBr);
            DeleteObject(br);
        }
        else
            Polyline(memDc, pathPts.ptr, cast(int) pathLen);
        SelectObject(memDc, oldPen);
        DeleteObject(pen);
        gdiPending = true;
    }
}

bool systemPrefersDark() @trusted nothrow
{
    DWORD value = 1;
    DWORD size = DWORD.sizeof;
    enum RRF_RT_REG_DWORD = 0x00000010;
    auto rc = RegGetValueW(HKEY_CURRENT_USER,
        "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"w.ptr,
        "AppsUseLightTheme"w.ptr, RRF_RT_REG_DWORD, null, &value, &size);
    return rc == ERROR_SUCCESS && value == 0;
}

private __gshared Win32HostWindow gWin32Host;

final class Win32HostWindow
{
    HWND hwnd;
    DuiApp* app;
    GdiBackend backend;
    Win32FramePacer framePacer;
    ThemeTransitionCoordinator themeQueue;
    float scale = 1.0f;
    float lastX = -1, lastY = -1;
    bool buttonHeld;
    NodeId downNode;
    int dispatchDepth;
    ulong lastFrameTick;
    wchar pendingHigh;
    Mutex qLock;
    void delegate()[] queue;
    bool delegate(KeyEvent) @safe onKeyPre;
    void delegate() onTick;
    void delegate(bool dark) onSystemTheme;
    void delegate() onActivateInstance;
    void delegate(string query) onLaunchQuery;

    this(DuiApp* appPtr) @trusted
    {
        app = appPtr;
        backend = new GdiBackend();
        qLock = new Mutex();
        gWin32Host = this;
    }

    float effectiveScale() const @safe @nogc pure nothrow
    {
        const z = app !is null && app.dew.userZoom > 0 ? app.dew.userZoom : 1.0f;
        return scale * z;
    }

    bool create(string title, float logicalW = 1180, float logicalH = 760, string appVersion = null) @trusted
    {
        const effClass = chatAtlasVersionedWindowClass(appVersion);
        auto u32 = LoadLibraryW("user32.dll"w.ptr);
        if (u32 !is null)
        {
            if (auto fn = cast(SetDpiCtxFn) GetProcAddress(u32, "SetProcessDpiAwarenessContext"))
                fn(cast(HANDLE) -4);
            else
                SetProcessDPIAware();
        }
        installGdiTextMeasure();
        auto hInst = GetModuleHandleW(null);
        WNDCLASSEXW wc;
        wc.cbSize = WNDCLASSEXW.sizeof;
        wc.style = CS_HREDRAW | CS_VREDRAW | CS_DBLCLKS;
        wc.lpfnWndProc = &wndProc;
        wc.hInstance = hInst;
        wc.hCursor = LoadCursorW(null, IDC_ARROW);
        auto hIconBig = cast(HICON) LoadImageW(hInst, cast(LPCWSTR) 1, IMAGE_ICON,
            GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON), 0);
        auto hIconSmall = cast(HICON) LoadImageW(hInst, cast(LPCWSTR) 1, IMAGE_ICON,
            GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), 0);
        if (hIconBig is null)
            hIconBig = LoadIconW(null, IDI_APPLICATION);
        wc.hIcon = hIconBig;
        wc.hIconSm = hIconSmall !is null ? hIconSmall : hIconBig;
        wc.lpszClassName = effClass.toUTF16z;
        RegisterClassExW(&wc);

        const sysScale = 1.0f;
        RECT wa;
        SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
        const ww = min(cast(int)(logicalW * sysScale), wa.right - wa.left);
        const wh = min(cast(int)(logicalH * sysScale), wa.bottom - wa.top);
        const x = wa.left + (wa.right - wa.left - ww) / 2;
        const y = wa.top + (wa.bottom - wa.top - wh) / 2;
        hwnd = CreateWindowExW(0, effClass.toUTF16z, title.toUTF16z, WS_OVERLAPPEDWINDOW,
            x, y, ww, wh, null, null, hInst, null);
        if (hwnd is null)
            return false;
        if (hIconBig !is null)
            SendMessageW(hwnd, WM_SETICON, ICON_BIG, cast(LPARAM) hIconBig);
        if (hIconSmall !is null)
            SendMessageW(hwnd, WM_SETICON, ICON_SMALL, cast(LPARAM) hIconSmall);
        scale = dpiFor(hwnd) / 96.0f;
        gMeasureScale = effectiveScale();
        backend.overlayScale = effectiveScale();
        backend.overlays = null; // DUI ScrollbarController paints single native scrollbar
        app.dew.backend = backend;
        syncSize();
        framePacer = new Win32FramePacer();
        framePacer.attach(cast(void*) hwnd);
        themeQueue = new ThemeTransitionCoordinator(
            cast(void*) hwnd,
            (bool targetDark, float lerpMs) @trusted {
                if (app !is null)
                {
                    const float dur = app.anims.reducedMotion ? 0f : lerpMs;
                    app.theme.setMode(targetDark ? ThemeMode.dark : ThemeMode.light, dur);
                    app.dew.windowBackground = app.theme.current.colors.windowBackground;
                }
                if (onSystemTheme !is null)
                    onSystemTheme(targetDark);
                if (framePacer !is null)
                    framePacer.setActive(true);
                invalidate();
            });
        if (app !is null)
            themeQueue.setCurrentDark(app.theme.mode == ThemeMode.dark);
        SetTimer(hwnd, TIMER_TICK, 500, null);
        return true;
    }

    private static float dpiFor(HWND h) @trusted nothrow
    {
        auto u32 = GetModuleHandleW("user32.dll"w.ptr);
        if (u32 !is null)
            if (auto fn = cast(GetDpiForWindowFn) GetProcAddress(u32, "GetDpiForWindow"))
                if (const d = fn(h))
                    return cast(float) d;
        return 96.0f;
    }

    void syncSize() @trusted
    {
        if (hwnd is null || app is null)
            return;
        RECT cr;
        GetClientRect(hwnd, &cr);
        const pw = max(1, cr.right - cr.left);
        const ph = max(1, cr.bottom - cr.top);
        gMeasureScale = effectiveScale();
        backend.overlayScale = effectiveScale();
        app.dew.syncFromFramebuffer(pw, ph, ScaleFactor(scale, scale));
        app.requestRebuild();
    }

    void invalidate() @trusted nothrow
    {
        if (hwnd !is null)
            InvalidateRect(hwnd, null, FALSE);
    }

    void show() @trusted
    {
        ShowWindow(hwnd, SW_SHOWNORMAL);
        UpdateWindow(hwnd);
    }

    int run() @trusted
    {
        MSG msg;
        while (GetMessageW(&msg, null, 0, 0) > 0)
        {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        return cast(int) msg.wParam;
    }

    private void layoutForInput() @trusted
    {
        if (app.needsRebuild)
        {
            gMeasureScale = effectiveScale();
            app.rebuild();
            fixIntrinsicSizes(app.dew.ui.store, app.dew.root);
            layoutTree(app.dew.ui.store, app.dew.root, app.dew.width, app.dew.height);
            if (clampScrollAreas(app.dew.ui.store))
                layoutTree(app.dew.ui.store, app.dew.root, app.dew.width, app.dew.height);
            app.markLayoutValid();
            if (lastX >= 0)
                app.pointer(mouseMove(lastX, lastY));
        }
    }

    private void paint() @trusted
    {
        PAINTSTRUCT ps;
        auto dc = BeginPaint(hwnd, &ps);
        scope (exit)
            EndPaint(hwnd, &ps);
        if (dispatchDepth > 0)
        {
            if (backend.bits !is null)
                BitBlt(dc, 0, 0, cast(int) backend.width, cast(int) backend.height, backend.memDc, 0, 0, SRCCOPY);
            return;
        }
        layoutForInput();
        const t = GetTickCount64();
        const dt = lastFrameTick ? cast(float)(t - lastFrameTick) : 16f;
        lastFrameTick = t;
        backend.clearColor = app.theme.current.colors.windowBackground;
        backend.overlayColor = app.theme.current.colors.tertiaryLabel;
        backend.overlayScale = effectiveScale();
        backend.target = dc;
        app.frame(app.theme.animating ? (dt > 64 ? 64 : dt) : 0);
        backend.target = null;
    }

    private void onPointer(PointerEvent ev) @trusted
    {
        layoutForInput();
        lastX = ev.x;
        lastY = ev.y;
        const prevHover = app.hoveredNode;
        if (ev.phase == PointerPhase.Down)
            downNode = hitTestBox(app.dew.ui.store, app.dew.root, ev.x, ev.y);
        dispatchDepth++;
        scope (exit)
            dispatchDepth--;
        app.pointer(ev);
        if (ev.phase == PointerPhase.Up)
        {
            auto hit = hitTestBox(app.dew.ui.store, app.dew.root, ev.x, ev.y);
            if (hit.valid && hit == downNode)
            {
                auto kind = app.dew.ui.store[hit].kind;
                auto click = app.dew.ui.store[hit].onClick;
                if (kind != NodeKind.Button && kind != NodeKind.CheckBox && click !is null)
                    click();
            }
            downNode = NodeId.init;
            app.requestRebuild();
            invalidate();
        }
        else if (ev.phase == PointerPhase.Down || app.hoveredNode != prevHover)
            invalidate();
    }

    private static NodeId hitTestBox(ref NodeStore store, NodeId id, float px, float py) @safe @nogc nothrow
    {
        if (!id.valid)
            return NodeId.init;
        ref Node n = store[id];
        const inside = px >= n.x && py >= n.y && px <= n.x + n.w && py <= n.y + n.h;
        if (!inside && (n.clipContent || n.kind == NodeKind.ScrollView))
            return NodeId.init;
        NodeId found;
        for (auto ch = n.firstChild; ch.valid; ch = store[ch].nextSibling)
        {
            auto sub = hitTestBox(store, ch, px, py);
            if (sub.valid)
                found = sub;
        }
        if (found.valid)
            return found;
        if (inside && (n.focusable || n.onClick !is null))
            return id;
        return NodeId.init;
    }

    private void onKey(KeyEvent ev) @trusted
    {
        layoutForInput();
        dispatchDepth++;
        scope (exit)
            dispatchDepth--;
        if (onKeyPre !is null && onKeyPre(ev))
        {
            app.requestRebuild();
            invalidate();
            return;
        }
        app.key(ev);
        app.requestRebuild();
        invalidate();
    }

    private void pasteClipboard() @trusted
    {
        import std.utf : toUTF8;
        import std.conv : to;

        if (!IsClipboardFormatAvailable(CF_UNICODETEXT) || !OpenClipboard(hwnd))
            return;
        string text;
        {
            scope (exit)
                CloseClipboard();
            auto h = GetClipboardData(CF_UNICODETEXT);
            if (h is null)
                return;
            auto p = cast(wchar*) GlobalLock(h);
            if (p is null)
                return;
            size_t n;
            while (p[n] != 0)
                n++;
            text = toUTF8(p[0 .. n]);
            GlobalUnlock(h);
        }
        dispatchDepth++;
        scope (exit)
            dispatchDepth--;
        foreach (dchar c; text)
        {
            if (c == '\r')
                continue;
            if (c == '\n')
                app.key(keyDown("Enter"));
            else if (c >= 32)
                app.key(keyDown(to!string(c)));
        }
        app.requestRebuild();
        invalidate();
    }

    private static string keyName(WPARAM wp) @safe @nogc pure nothrow
    {
        switch (wp)
        {
        case VK_RETURN: return "Enter";
        case VK_BACK: return "Backspace";
        case VK_DELETE: return "Delete";
        case VK_TAB: return "Tab";
        case VK_ESCAPE: return "Escape";
        case VK_LEFT: return "ArrowLeft";
        case VK_RIGHT: return "ArrowRight";
        case VK_UP: return "ArrowUp";
        case VK_DOWN: return "ArrowDown";
        case VK_HOME: return "Home";
        case VK_END: return "End";
        default:
            if (wp >= 'A' && wp <= 'Z')
            {
                static immutable string[26] letters = [
                    "A","B","C","D","E","F","G","H","I","J","K","L","M",
                    "N","O","P","Q","R","S","T","U","V","W","X","Y","Z"
                ];
                return letters[wp - 'A'];
            }
            return null;
        }
    }

    package LRESULT handle(UINT msg, WPARAM wp, LPARAM lp) @trusted
    {
        if (themeQueue !is null && themeQueue.handleWin32Message(msg, cast(size_t) wp, cast(ptrdiff_t) lp))
            return 0;
        switch (msg)
        {
        case WM_PAINT:
            paint();
            if (themeQueue !is null && app !is null)
                themeQueue.updateAnimationState(app.theme.animating);
            return 0;
        case WM_APP_FRAME_TICK:
            if (framePacer !is null)
                framePacer.acknowledgeTick();
            if (app !is null)
            {
                const bool moreApp = app.tickAnimations();
                if (app.theme.animating)
                    app.dew.windowBackground = app.theme.current.colors.windowBackground;
                if (moreApp || app.hasActiveAnimations())
                    invalidate();
                else if (framePacer !is null)
                    framePacer.setActive(false);
                if (themeQueue !is null)
                    themeQueue.updateAnimationState(app.theme.animating);
            }
            return 0;
        case WM_ERASEBKGND:
            return 1;
        case WM_SIZE:
            if (app !is null && wp != SIZE_MINIMIZED)
            {
                syncSize();
                invalidate();
            }
            return 0;
        case WM_DPICHANGED_:
            {
                scale = HIWORD(wp) / 96.0f;
                auto r = cast(RECT*) lp;
                SetWindowPos(hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top,
                    SWP_NOZORDER | SWP_NOACTIVATE);
                syncSize();
                invalidate();
            }
            return 0;
        case WM_SETCURSOR:
            if (LOWORD(lp) == HTCLIENT && app !is null)
            {
                POINT pt;
                GetCursorPos(&pt);
                ScreenToClient(hwnd, &pt);
                const eff = effectiveScale();
                LPCWSTR cur = IDC_ARROW;
                final switch (app.hoveredCursor(pt.x / eff, pt.y / eff))
                {
                case CursorShape.Default: cur = IDC_ARROW; break;
                case CursorShape.IBeam: cur = IDC_IBEAM; break;
                case CursorShape.Pointer:
                case CursorShape.Grab:
                case CursorShape.Grabbing: cur = IDC_HAND; break;
                case CursorShape.ResizeEW: cur = IDC_SIZEWE; break;
                case CursorShape.ResizeNS:
                case CursorShape.ScrollNS:
                case CursorShape.ScrollN:
                case CursorShape.ScrollS: cur = IDC_SIZENS; break;
                case CursorShape.ScrollAll: cur = cast(LPCWSTR) 32646; break;
                }
                SetCursor(LoadCursorW(null, cur));
                return 1;
            }
            break;
        case WM_MOUSEMOVE:
            {
                const eff = effectiveScale();
                onPointer(mouseMove(cast(short) LOWORD(lp) / eff, cast(short) HIWORD(lp) / eff, buttonHeld));
            }
            return 0;
        case WM_LBUTTONDOWN:
        case WM_LBUTTONDBLCLK:
            SetCapture(hwnd);
            buttonHeld = true;
            {
                const eff = effectiveScale();
                onPointer(mouseDown(cast(short) LOWORD(lp) / eff, cast(short) HIWORD(lp) / eff));
            }
            return 0;
        case WM_LBUTTONUP:
            ReleaseCapture();
            buttonHeld = false;
            {
                const eff = effectiveScale();
                onPointer(mouseUp(cast(short) LOWORD(lp) / eff, cast(short) HIWORD(lp) / eff));
            }
            return 0;
        case WM_RBUTTONUP_:
            {
                const eff = effectiveScale();
                const lx = cast(short) LOWORD(lp) / eff;
                const ly = cast(short) HIWORD(lp) / eff;
                layoutForInput();
                if (app.contextMenu(lx, ly))
                    invalidate();
            }
            return 0;
        case WM_CONTEXTMENU_:
            if (cast(LPARAM) lp == -1)
            {
                layoutForInput();
                float lx = lastX >= 0 ? lastX : 120f;
                float ly = lastY >= 0 ? lastY : 120f;
                if (app.dew.focused.valid && app.dew.focused.index < app.dew.ui.store.length)
                {
                    ref fn = app.dew.ui.store[app.dew.focused];
                    lx = fn.x + fn.w * 0.5f;
                    ly = fn.y + fn.h * 0.5f;
                }
                if (app.contextMenu(lx, ly))
                    invalidate();
            }
            return 0;
        case WM_MOUSEWHEEL:
            {
                const ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
                const delta = cast(short) HIWORD(wp);
                if (ctrl)
                {
                    app.dew.setUserZoom(app.dew.userZoom + (delta > 0 ? 0.1f : -0.1f));
                    syncSize();
                    invalidate();
                    return 0;
                }
                POINT pt = POINT(cast(short) LOWORD(lp), cast(short) HIWORD(lp));
                ScreenToClient(hwnd, &pt);
                const eff = effectiveScale();
                layoutForInput();
                if (app.wheel(wheelEvent(pt.x / eff, pt.y / eff, 0, delta / 120.0f)))
                {
                    invalidate();
                }
            }
            return 0;
        case WM_KEYDOWN:
        case WM_SYSKEYDOWN:
            {
                const ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
                const shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
                const alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
                if (ctrl && !alt && wp == 'V')
                {
                    pasteClipboard();
                    return 0;
                }
                auto name = keyName(wp);
                if (name !is null)
                {
                    KeyEvent ev;
                    ev.key = name;
                    ev.phase = (lp & (1 << 30)) ? KeyPhase.Repeat : KeyPhase.Down;
                    ev.shift = shift;
                    ev.ctrl = ctrl;
                    ev.alt = alt;
                    onKey(ev);
                    return 0;
                }
            }
            break;
        case WM_CHAR:
            {
                if ((GetKeyState(VK_CONTROL) & 0x8000) != 0)
                    return 0;
                const wc = cast(wchar) wp;
                if (wc >= 0xD800 && wc < 0xDC00)
                {
                    pendingHigh = wc;
                    return 0;
                }
                dchar c = wc;
                if (wc >= 0xDC00 && wc < 0xE000 && pendingHigh)
                {
                    c = 0x10000 + ((pendingHigh - 0xD800) << 10) + (wc - 0xDC00);
                    pendingHigh = 0;
                }
                if (c < 32 || c == 127)
                    return 0;
                import std.conv : to;
                dispatchDepth++;
                scope (exit)
                    dispatchDepth--;
                app.textInput(textInput(to!string(c)));
                app.requestRebuild();
                invalidate();
            }
            return 0;
        case WM_COPYDATA_:
            if (onLaunchQuery !is null && lp != 0)
            {
                auto cds = cast(const(COPYDATASTRUCT)*) lp;
                if (cds.dwData == chatAtlasCopyDataTag && cds.cbData > 0 && cds.lpData !is null)
                {
                    auto payload = (cast(const(char)*) cds.lpData)[0 .. cds.cbData].idup;
                    onLaunchQuery(payload);
                    return 1;
                }
            }
            return 0;
        case WM_APP_ACTIVATE_INSTANCE:
            if (onActivateInstance !is null)
                onActivateInstance();
            else
                bringWindowToForegroundAndPulse(cast(void*) hwnd,
                    app !is null ? app.theme.current.colors.accent : ColorRgba(56, 189, 248, 255));
            return 1;
        case WM_SETTINGCHANGE:
            if (themeQueue !is null)
                themeQueue.handleSystemSettingChange(cast(ptrdiff_t) lp, systemPrefersDark());
            else if (onSystemTheme !is null)
                onSystemTheme(systemPrefersDark());
            break;
        case WM_GETMINMAXINFO:
            {
                auto mmi = cast(MINMAXINFO*) lp;
                mmi.ptMinTrackSize.x = cast(int)(640 * scale);
                mmi.ptMinTrackSize.y = cast(int)(460 * scale);
            }
            return 0;
        case WM_CLOSE:
            DestroyWindow(hwnd);
            return 0;
        case WM_DESTROY:
            if (themeQueue !is null)
            {
                themeQueue.detach();
                themeQueue = null;
            }
            if (framePacer !is null)
            {
                framePacer.stop();
                framePacer = null;
            }
            KillTimer(hwnd, TIMER_TICK);
            PostQuitMessage(0);
            return 0;
        default:
            break;
        }
        return DefWindowProcW(hwnd, msg, wp, lp);
    }
}

private extern (Windows) LRESULT wndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) nothrow
{
    try
    {
        auto host = gWin32Host;
        if (host !is null && (host.hwnd is null || host.hwnd == hwnd))
        {
            if (host.hwnd is null)
                host.hwnd = hwnd;
            return host.handle(msg, wp, lp);
        }
    }
    catch (Throwable)
    {
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}
