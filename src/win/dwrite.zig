//! DirectWrite bindings (dwrite.h, dwrite_2.h): font collections, faces, fallback.

const std = @import("std");
const base = @import("base.zig");
const d2d = @import("d2d.zig");
const GUID = base.GUID;
const HRESULT = base.HRESULT;
const BOOL = base.BOOL;
const Pad = base.Pad;
const Self = base.Self;
const IUnknownVtbl = base.IUnknownVtbl;

pub const Error = error{DirectWriteFailed};

pub fn check(hr: HRESULT) Error!void {
    if (!base.succeeded(hr)) return error.DirectWriteFailed;
}

pub const FACTORY_TYPE_SHARED = 0;
pub const FONT_STRETCH_NORMAL = 5;
pub const FONT_STYLE_NORMAL = 0;
pub const FONT_STYLE_OBLIQUE = 1;
pub const FONT_STYLE_ITALIC = 2;
pub const READING_DIRECTION_LEFT_TO_RIGHT = 0;
pub const READING_DIRECTION_RIGHT_TO_LEFT = 1;

pub const FontMetrics = extern struct {
    design_units_per_em: u16,
    ascent: u16,
    descent: u16,
    line_gap: i16,
    cap_height: u16,
    x_height: u16,
    underline_position: i16,
    underline_thickness: u16,
    strikethrough_position: i16,
    strikethrough_thickness: u16,
};

/// DWRITE_FONT_METRICS1 (IDWriteFontFace1, Windows 8+).
pub const FontMetrics1 = extern struct {
    base: FontMetrics,
    glyph_box_left: i16,
    glyph_box_top: i16,
    glyph_box_right: i16,
    glyph_box_bottom: i16,
    subscript_position_x: i16,
    subscript_position_y: i16,
    subscript_size_x: i16,
    subscript_size_y: i16,
    superscript_position_x: i16,
    superscript_position_y: i16,
    superscript_size_x: i16,
    superscript_size_y: i16,
    has_typographic_metrics: BOOL,
};

pub const GlyphMetrics = extern struct {
    left_side_bearing: i32,
    advance_width: u32,
    right_side_bearing: i32,
    top_side_bearing: i32,
    advance_height: u32,
    bottom_side_bearing: i32,
    vertical_origin_y: i32,
};

pub extern "dwrite" fn DWriteCreateFactory(factory_type: u32, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT;

/// IDWriteFactory2 (Windows 8.1+): adds the system font fallback.
pub const Factory2 = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        GetSystemFontCollection: *const fn (Self, *?*FontCollection, BOOL) callconv(.winapi) HRESULT, // 3
        _p4: [8]Pad, // 4 CreateCustomFontCollection .. 11 CreateMonitorRenderingParams
        CreateCustomRenderingParams: *const fn (Self, f32, f32, f32, u32, u32, *?*anyopaque) callconv(.winapi) HRESULT, // 12
        _p13: [8]Pad, // 13 CreateGdiCompatibleTextLayout .. 20 CreateEllipsisTrimmingSign
        CreateTextAnalyzer: *const fn (Self, *?*TextAnalyzer) callconv(.winapi) HRESULT, // 21
        _p22: [3]Pad, // 22 CreateNumberSubstitution .. 24 IDWriteFactory1::GetEudcFontCollection
        CreateCustomRenderingParams1: *const fn (Self, f32, f32, f32, f32, u32, u32, *?*anyopaque) callconv(.winapi) HRESULT, // 25
        GetSystemFontFallback: *const fn (Self, *?*FontFallback) callconv(.winapi) HRESULT, // 26
    },
    /// IDWriteRenderingParams that draw glyphs as plain outlines: no hinting, no text gamma
    /// or contrast (DWRITE_RENDERING_MODE_OUTLINE), so text matches filled geometry.
    pub fn outlineRenderingParams(self: *Factory2) Error!*anyopaque {
        var out: ?*anyopaque = null;
        // IDWriteFactory1's version also sets the grayscale enhanced contrast (to none).
        try check(self.vtbl.CreateCustomRenderingParams1(self, 1.0, 0.0, 0.0, 0.0, 0, 6, &out));
        return out.?;
    }
    pub fn createTextAnalyzer(self: *Factory2) Error!*TextAnalyzer {
        var out: ?*TextAnalyzer = null;
        try check(self.vtbl.CreateTextAnalyzer(self, &out));
        return out.?;
    }
    pub const iid = GUID.parse("0439fc60-ca44-4994-8dee-3a9af7b732ec");

    /// The shared factory, or null if this Windows lacks IDWriteFactory2.
    pub fn create() Error!*Factory2 {
        var out: ?*anyopaque = null;
        try check(DWriteCreateFactory(FACTORY_TYPE_SHARED, &iid, &out));
        return @ptrCast(@alignCast(out.?));
    }
    pub fn systemFontCollection(self: *Factory2) Error!*FontCollection {
        var out: ?*FontCollection = null;
        try check(self.vtbl.GetSystemFontCollection(self, &out, base.FALSE));
        return out.?;
    }
    pub fn systemFontFallback(self: *Factory2) Error!*FontFallback {
        var out: ?*FontFallback = null;
        try check(self.vtbl.GetSystemFontFallback(self, &out));
        return out.?;
    }
};

/// IDWriteFactory4 (Windows 10 1607): colour glyphs of every kind.
pub const Factory4 = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [37]Pad, // 3 .. 39
        TranslateColorGlyphRun: *const fn (Self, d2d.Point2F, *const d2d.GlyphRun, ?*const anyopaque, u32, u32, ?*const d2d.Matrix3x2F, u32, *?*ColorGlyphRunEnumerator1) callconv(.winapi) HRESULT, // 40
    },
    pub const iid = GUID.parse("4b0b5bd3-0797-4549-8ac5-fe915cc53856");
};

/// DWRITE_GLYPH_IMAGE_FORMATS.
pub const GLYPH_IMAGE_TRUETYPE: u32 = 1;
pub const GLYPH_IMAGE_CFF: u32 = 2;
pub const GLYPH_IMAGE_COLR: u32 = 4;
pub const GLYPH_IMAGE_SVG: u32 = 8;
pub const GLYPH_IMAGE_PNG: u32 = 16;
pub const GLYPH_IMAGE_JPEG: u32 = 32;
pub const GLYPH_IMAGE_TIFF: u32 = 64;
pub const GLYPH_IMAGE_PREMULTIPLIED_B8G8R8A8: u32 = 128;
pub const E_NOCOLOR: HRESULT = base.hresult(0x8898500C);

/// DWRITE_COLOR_GLYPH_RUN1: one layer of a colour glyph run.
pub const ColorGlyphRun1 = extern struct {
    glyph_run: d2d.GlyphRun,
    description: ?*anyopaque,
    baseline_x: f32,
    baseline_y: f32,
    run_color: extern struct { r: f32, g: f32, b: f32, a: f32 },
    /// 0xFFFF: the text's own brush.
    palette_index: u16,
    // DWRITE_COLOR_GLYPH_RUN1 extends DWRITE_COLOR_GLYPH_RUN (88 bytes with its padding).
    _pad: [6]u8 = undefined,
    format: u32,
    measuring_mode: u32,
};

pub const ColorGlyphRunEnumerator1 = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        MoveNext: *const fn (Self, *BOOL) callconv(.winapi) HRESULT, // 3
        _p4: Pad, // 4 GetCurrentRun (DWRITE_COLOR_GLYPH_RUN)
        GetCurrentRun1: *const fn (Self, *?*const ColorGlyphRun1) callconv(.winapi) HRESULT, // 5
    },
};

/// IDWriteFontFace2 (for IsColorFont).
pub const FontFace2 = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [27]Pad, // 3 .. 29
        IsColorFont: *const fn (Self) callconv(.winapi) BOOL, // 30
    },
    pub const iid = GUID.parse("d8b768ff-64bc-4e66-982b-ec8e87f693f7");
};

/// IDWriteFontFile and IDWriteFontSet: only passed along here.
pub const FontFile = extern struct { vtbl: *const IUnknownVtbl };
pub const FontSet = extern struct { vtbl: *const IUnknownVtbl };

/// IDWriteFactory5 (Windows 10 1703): font collections made from font files.
pub const Factory5 = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [4]Pad, // 3 GetSystemFontCollection .. 6 CreateFontFileReference's neighbours
        CreateFontFileReference: *const fn (Self, base.WSTR, ?*const anyopaque, *?*FontFile) callconv(.winapi) HRESULT, // 7
        _p8: [29]Pad, // 8 .. 36
        CreateFontCollectionFromFontSet: *const fn (Self, *FontSet, *?*FontCollection) callconv(.winapi) HRESULT, // 37 (IDWriteFontCollection1)
        _p38: [5]Pad, // 38 .. 42
        CreateFontSetBuilder: *const fn (Self, *?*FontSetBuilder1) callconv(.winapi) HRESULT, // 43
    },
    pub const iid = GUID.parse("958db99a-be2a-4f09-af7d-65189803d1d3");
};

/// IDWriteFontSetBuilder1.
pub const FontSetBuilder1 = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [3]Pad, // 3 AddFontFaceReference (2), 5 AddFontSet
        CreateFontSet: *const fn (Self, *?*FontSet) callconv(.winapi) HRESULT, // 6
        AddFontFile: *const fn (Self, *FontFile) callconv(.winapi) HRESULT, // 7
    },
};

pub const FontCollection = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: Pad, // 3 GetFontFamilyCount
        GetFontFamily: *const fn (Self, u32, *?*FontFamily) callconv(.winapi) HRESULT, // 4
        FindFamilyName: *const fn (Self, base.WSTR, *u32, *BOOL) callconv(.winapi) HRESULT, // 5
    },
    /// The family with this name (case-insensitive), or null if it isn't installed.
    pub fn findFamily(self: *FontCollection, name: base.WSTR) Error!?*FontFamily {
        var index: u32 = 0;
        var exists: BOOL = 0;
        try check(self.vtbl.FindFamilyName(self, name, &index, &exists));
        if (exists == 0) return null;
        var out: ?*FontFamily = null;
        try check(self.vtbl.GetFontFamily(self, index, &out));
        return out;
    }
};

pub const FontFamily = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [3]Pad, // 3 GetFontCollection, 4 GetFontCount, 5 GetFont
        GetFamilyNames: *const fn (Self, *?*LocalizedStrings) callconv(.winapi) HRESULT, // 6
        GetFirstMatchingFont: *const fn (Self, u32, u32, u32, *?*Font) callconv(.winapi) HRESULT, // 7
    },
    pub fn firstMatchingFont(self: *FontFamily, weight: u32, stretch: u32, style: u32) Error!*Font {
        var out: ?*Font = null;
        try check(self.vtbl.GetFirstMatchingFont(self, weight, stretch, style, &out));
        return out.?;
    }
    /// The family name in en-us (or the first locale), as UTF-8.
    pub fn name(self: *FontFamily, gpa: std.mem.Allocator) (Error || error{OutOfMemory})![]u8 {
        var out: ?*LocalizedStrings = null;
        try check(self.vtbl.GetFamilyNames(self, &out));
        defer base.release(out.?);
        return out.?.get(gpa);
    }
};

pub const LocalizedStrings = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: Pad, // 3 GetCount
        FindLocaleName: *const fn (Self, base.WSTR, *u32, *BOOL) callconv(.winapi) HRESULT, // 4
        _p5: [2]Pad, // 5 GetLocaleNameLength, 6 GetLocaleName
        GetStringLength: *const fn (Self, u32, *u32) callconv(.winapi) HRESULT, // 7
        GetString: *const fn (Self, u32, [*]u16, u32) callconv(.winapi) HRESULT, // 8
    },
    pub fn get(self: *LocalizedStrings, gpa: std.mem.Allocator) (Error || error{OutOfMemory})![]u8 {
        var index: u32 = 0;
        var exists: BOOL = 0;
        _ = self.vtbl.FindLocaleName(self, base.L("en-us"), &index, &exists);
        if (exists == 0) index = 0;
        var len: u32 = 0;
        try check(self.vtbl.GetStringLength(self, index, &len));
        const buf = try gpa.alloc(u16, len + 1);
        defer gpa.free(buf);
        try check(self.vtbl.GetString(self, index, buf.ptr, len + 1));
        return base.narrow(gpa, buf[0..len]);
    }
};

pub const Font = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        GetFontFamily: *const fn (Self, *?*FontFamily) callconv(.winapi) HRESULT, // 3
        GetWeight: *const fn (Self) callconv(.winapi) u32, // 4
        GetStretch: *const fn (Self) callconv(.winapi) u32, // 5
        GetStyle: *const fn (Self) callconv(.winapi) u32, // 6
        _p7: [3]Pad, // 7 IsSymbolFont, 8 GetFaceNames, 9 GetInformationalStrings
        GetSimulations: *const fn (Self) callconv(.winapi) u32, // 10
        _p11: Pad, // 11 GetMetrics
        HasCharacter: *const fn (Self, u32, *BOOL) callconv(.winapi) HRESULT, // 12
        CreateFontFace: *const fn (Self, *?*FontFace) callconv(.winapi) HRESULT, // 13
    },
    pub fn family(self: *Font) Error!*FontFamily {
        var out: ?*FontFamily = null;
        try check(self.vtbl.GetFontFamily(self, &out));
        return out.?;
    }
    pub fn weight(self: *Font) u32 {
        return self.vtbl.GetWeight(self);
    }
    pub fn style(self: *Font) u32 {
        return self.vtbl.GetStyle(self);
    }
    /// DWRITE_FONT_SIMULATIONS: 1 = bold, 2 = oblique (synthesised by DirectWrite).
    pub fn simulations(self: *Font) u32 {
        return self.vtbl.GetSimulations(self);
    }
    pub fn hasCharacter(self: *Font, cp: u32) bool {
        var b: BOOL = 0;
        if (!base.succeeded(self.vtbl.HasCharacter(self, cp, &b))) return false;
        return b != 0;
    }
    pub fn createFace(self: *Font) Error!*FontFace {
        var out: ?*FontFace = null;
        try check(self.vtbl.CreateFontFace(self, &out));
        return out.?;
    }
};

pub const FontFace = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [3]Pad, // 3 GetType, 4 GetFiles, 5 GetIndex
        GetSimulations: *const fn (Self) callconv(.winapi) u32, // 6
        _p7: Pad, // 7 IsSymbolFont
        GetMetrics: *const fn (Self, *FontMetrics) callconv(.winapi) void, // 8
        GetGlyphCount: *const fn (Self) callconv(.winapi) u16, // 9
        GetDesignGlyphMetrics: *const fn (Self, [*]const u16, u32, [*]GlyphMetrics, BOOL) callconv(.winapi) HRESULT, // 10
        GetGlyphIndices: *const fn (Self, [*]const u32, u32, [*]u16) callconv(.winapi) HRESULT, // 11
        TryGetFontTable: *const fn (Self, u32, *?[*]const u8, *u32, *?*anyopaque, *BOOL) callconv(.winapi) HRESULT, // 12
        ReleaseFontTable: *const fn (Self, ?*anyopaque) callconv(.winapi) void, // 13
        GetGlyphRunOutline: *const fn (Self, f32, [*]const u16, ?[*]const f32, ?[*]const d2d.GlyphOffset, u32, BOOL, BOOL, *anyopaque) callconv(.winapi) HRESULT, // 14
    },
    pub fn metrics(self: *FontFace) FontMetrics {
        var m: FontMetrics = undefined;
        self.vtbl.GetMetrics(self, &m);
        return m;
    }
    pub fn glyphIndices(self: *FontFace, codepoints: []const u32, out: []u16) Error!void {
        std.debug.assert(out.len >= codepoints.len);
        try check(self.vtbl.GetGlyphIndices(self, codepoints.ptr, @intCast(codepoints.len), out.ptr));
    }
    pub fn designGlyphMetrics(self: *FontFace, glyphs: []const u16, out: []GlyphMetrics) Error!void {
        std.debug.assert(out.len >= glyphs.len);
        try check(self.vtbl.GetDesignGlyphMetrics(self, glyphs.ptr, @intCast(glyphs.len), out.ptr, base.FALSE));
    }
    /// Glyph outlines in DIPs (y down, origin on the baseline) into an
    /// ID2D1SimplifiedGeometrySink (`sink`).
    pub fn glyphRunOutline(self: *FontFace, em_size: f32, glyphs: []const u16, advances: ?[]const f32, offsets: ?[]const d2d.GlyphOffset, sideways: bool, rtl: bool, sink: *anyopaque) Error!void {
        try check(self.vtbl.GetGlyphRunOutline(
            self,
            em_size,
            glyphs.ptr,
            if (advances) |a| a.ptr else null,
            if (offsets) |o| o.ptr else null,
            @intCast(glyphs.len),
            @intFromBool(sideways),
            @intFromBool(rtl),
            sink,
        ));
    }

    /// A raw OpenType table. Call `release` on the result when done.
    pub const Table = struct {
        face: *FontFace,
        data: []const u8,
        context: ?*anyopaque,
        pub fn release(t: Table) void {
            t.face.vtbl.ReleaseFontTable(t.face, t.context);
        }
    };
    pub fn table(self: *FontFace, tag: *const [4]u8) Error!?Table {
        const t: u32 = @as(u32, tag[0]) | @as(u32, tag[1]) << 8 | @as(u32, tag[2]) << 16 | @as(u32, tag[3]) << 24;
        var data: ?[*]const u8 = null;
        var size: u32 = 0;
        var ctx: ?*anyopaque = null;
        var exists: BOOL = 0;
        try check(self.vtbl.TryGetFontTable(self, t, &data, &size, &ctx, &exists));
        if (exists == 0) return null;
        return .{ .face = self, .data = data.?[0..size], .context = ctx };
    }
};

/// IDWriteFontFace1: only GetMetrics (with sub/superscript positions).
/// DWRITE_FONT_AXIS_VALUE: an OpenType variation axis tag (as a little-endian u32, like
/// feature tags) and its value.
pub const FontAxisValue = extern struct { tag: u32, value: f32 };

/// IDWriteFontFace5 (Windows 10 1709): variable font axis values.
pub const FontFace5 = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [50]Pad, // 3 .. 52 (IDWriteFontFace .. IDWriteFontFace4)
        GetFontAxisValueCount: *const fn (Self) callconv(.winapi) u32, // 53
        GetFontAxisValues: *const fn (Self, [*]FontAxisValue, u32) callconv(.winapi) HRESULT, // 54
        HasVariations: *const fn (Self) callconv(.winapi) BOOL, // 55
        GetFontResource: *const fn (Self, *?*FontResource) callconv(.winapi) HRESULT, // 56
    },
    pub const iid = GUID.parse("98eff3a5-b667-479a-b145-e2fa5b9fdc29");
};

/// IDWriteFontResource: a font file's face, from which instances with any axis values are
/// made.
pub const FontResource = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [2]Pad, // 3 GetFontFile, 4 GetFontFaceIndex
        GetFontAxisCount: *const fn (Self) callconv(.winapi) u32, // 5
        GetDefaultFontAxisValues: *const fn (Self, [*]FontAxisValue, u32) callconv(.winapi) HRESULT, // 6
        _p7: Pad, // 7 GetFontAxisRanges
        /// DWRITE_FONT_AXIS_ATTRIBUTES: 1 = variable, 2 = hidden.
        GetFontAxisAttributes: *const fn (Self, u32) callconv(.winapi) u32, // 8
        _p9: [4]Pad, // 9 GetAxisNames .. 12 HasVariations
        CreateFontFace: *const fn (Self, u32, [*]const FontAxisValue, u32, *?*FontFace5) callconv(.winapi) HRESULT, // 13
    },
};

pub const FontFace1 = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [15]Pad, // 3 GetType .. 17 GetGdiCompatibleGlyphMetrics
        GetMetrics: *const fn (Self, *FontMetrics1) callconv(.winapi) void, // 18
    },
    pub const iid = GUID.parse("a71efdb4-9fdb-4838-ad90-cfc3be8c3daf");
};

pub const FontFallback = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        MapCharacters: *const fn (Self, *TextAnalysisSource, u32, u32, ?*FontCollection, ?base.WSTR, u32, u32, u32, *u32, *?*Font, *f32) callconv(.winapi) HRESULT, // 3
    },
    pub const Mapping = struct { length: u32, font: ?*Font, scale: f32 };
    /// The font to use for text[pos..] starting from the base family, and how many UTF-16
    /// units it covers. `font` is null when no font has the characters.
    pub fn map(self: *FontFallback, source: *TextAnalysisSource, pos: u32, len: u32, collection: ?*FontCollection, family: ?base.WSTR, weight: u32, style: u32) Error!Mapping {
        var mapped: u32 = 0;
        var font: ?*Font = null;
        var scale: f32 = 1;
        try check(self.vtbl.MapCharacters(self, source, pos, len, collection, family, weight, style, FONT_STRETCH_NORMAL, &mapped, &font, &scale));
        return .{ .length = mapped, .font = font, .scale = scale };
    }
};

/// IDWriteTextAnalysisSource implemented in Zig over a fixed UTF-16 string: the input
/// DirectWrite's fallback and analyzers read text from. Lives on the stack; its reference
/// count is ignored (DirectWrite doesn't keep it past the call).
pub const TextAnalysisSource = extern struct {
    vtbl: *const Vtbl = &vtable,
    text: [*]const u16,
    len: u32,
    locale: base.WSTR = base.L("en-us"),
    /// The paragraph's base direction (for AnalyzeBidi).
    rtl: BOOL = base.FALSE,

    const Vtbl = extern struct {
        unk: IUnknownVtbl,
        GetTextAtPosition: *const fn (*TextAnalysisSource, u32, *?[*]const u16, *u32) callconv(.winapi) HRESULT,
        GetTextBeforePosition: *const fn (*TextAnalysisSource, u32, *?[*]const u16, *u32) callconv(.winapi) HRESULT,
        GetParagraphReadingDirection: *const fn (*TextAnalysisSource) callconv(.winapi) u32,
        GetLocaleName: *const fn (*TextAnalysisSource, u32, *u32, *?base.WSTR) callconv(.winapi) HRESULT,
        GetNumberSubstitution: *const fn (*TextAnalysisSource, u32, *u32, *?*anyopaque) callconv(.winapi) HRESULT,
    };
    pub const iid = GUID.parse("688e1a58-5094-47c8-adc8-fbcea60ae92b");

    const vtable: Vtbl = .{
        .unk = .{ .QueryInterface = queryInterface, .AddRef = addRef, .Release = releaseFn },
        .GetTextAtPosition = getTextAtPosition,
        .GetTextBeforePosition = getTextBeforePosition,
        .GetParagraphReadingDirection = getParagraphReadingDirection,
        .GetLocaleName = getLocaleName,
        .GetNumberSubstitution = getNumberSubstitution,
    };

    pub fn init(text: []const u16) TextAnalysisSource {
        return .{ .text = text.ptr, .len = @intCast(text.len) };
    }

    fn queryInterface(self: Self, riid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
        if (std.meta.eql(riid.*, iid) or std.meta.eql(riid.*, base.IID_IUnknown)) {
            out.* = self;
            return base.S_OK;
        }
        out.* = null;
        return base.E_NOINTERFACE;
    }
    fn addRef(_: Self) callconv(.winapi) u32 {
        return 1;
    }
    fn releaseFn(_: Self) callconv(.winapi) u32 {
        return 1;
    }
    fn getTextAtPosition(self: *TextAnalysisSource, pos: u32, text: *?[*]const u16, len: *u32) callconv(.winapi) HRESULT {
        if (pos >= self.len) {
            text.* = null;
            len.* = 0;
        } else {
            text.* = self.text + pos;
            len.* = self.len - pos;
        }
        return base.S_OK;
    }
    fn getTextBeforePosition(self: *TextAnalysisSource, pos: u32, text: *?[*]const u16, len: *u32) callconv(.winapi) HRESULT {
        if (pos == 0 or pos > self.len) {
            text.* = null;
            len.* = 0;
        } else {
            text.* = self.text;
            len.* = pos;
        }
        return base.S_OK;
    }
    fn getParagraphReadingDirection(self: *TextAnalysisSource) callconv(.winapi) u32 {
        return if (self.rtl != 0) READING_DIRECTION_RIGHT_TO_LEFT else READING_DIRECTION_LEFT_TO_RIGHT;
    }
    fn getLocaleName(self: *TextAnalysisSource, pos: u32, len: *u32, locale: *?base.WSTR) callconv(.winapi) HRESULT {
        len.* = if (pos < self.len) self.len - pos else 0;
        locale.* = self.locale;
        return base.S_OK;
    }
    fn getNumberSubstitution(self: *TextAnalysisSource, pos: u32, len: *u32, sub: *?*anyopaque) callconv(.winapi) HRESULT {
        len.* = if (pos < self.len) self.len - pos else 0;
        sub.* = null;
        return base.S_OK;
    }
};

// ---------------------------------------------------------------- shaping

pub const ScriptAnalysis = extern struct { script: u16 = 0, shapes: u32 = 0 };
pub const FontFeature = extern struct { tag: u32, parameter: u32 };
pub const TypographicFeatures = extern struct { features: [*]const FontFeature, count: u32 };
pub const E_NOT_SUFFICIENT_BUFFER = base.hresult(0x8007007A);

pub fn featureTag(comptime t: *const [4]u8) u32 {
    return @as(u32, t[0]) | @as(u32, t[1]) << 8 | @as(u32, t[2]) << 16 | @as(u32, t[3]) << 24;
}

/// IDWriteTextAnalyzer: script itemization, glyph shaping and placement.
pub const TextAnalyzer = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        AnalyzeScript: *const fn (Self, *TextAnalysisSource, u32, u32, *TextAnalysisSink) callconv(.winapi) HRESULT, // 3
        AnalyzeBidi: *const fn (Self, *TextAnalysisSource, u32, u32, *TextAnalysisSink) callconv(.winapi) HRESULT, // 4
        _p5: [2]Pad, // 5 AnalyzeNumberSubstitution, 6 AnalyzeLineBreakpoints
        GetGlyphs: *const fn (
            Self,
            [*]const u16, // text
            u32, // text length
            *FontFace,
            BOOL, // sideways
            BOOL, // right to left
            *const ScriptAnalysis,
            ?base.WSTR, // locale
            ?*anyopaque, // number substitution
            ?[*]const *const TypographicFeatures,
            ?[*]const u32, // feature range lengths
            u32, // feature ranges
            u32, // max glyph count
            [*]u16, // cluster map
            [*]u16, // text props
            [*]u16, // glyph indices
            [*]u16, // glyph props
            *u32, // actual glyph count
        ) callconv(.winapi) HRESULT, // 7
        GetGlyphPlacements: *const fn (
            Self,
            [*]const u16, // text
            [*]const u16, // cluster map
            [*]u16, // text props
            u32, // text length
            [*]const u16, // glyph indices
            [*]const u16, // glyph props
            u32, // glyph count
            *FontFace,
            f32, // em size
            BOOL, // sideways
            BOOL, // right to left
            *const ScriptAnalysis,
            ?base.WSTR, // locale
            ?[*]const *const TypographicFeatures,
            ?[*]const u32, // feature range lengths
            u32, // feature ranges
            [*]f32, // advances
            [*]d2d.GlyphOffset, // offsets
        ) callconv(.winapi) HRESULT, // 8
    },
};

/// IDWriteTextAnalysisSink implemented in Zig: collects script runs from AnalyzeScript and
/// resolved levels from AnalyzeBidi.
/// Lives on the stack; reference counting is ignored.
pub const TextAnalysisSink = extern struct {
    vtbl: *const Vtbl = &vtable,
    runs: *std.ArrayList(Run),
    gpa: *const std.mem.Allocator,
    bidi: ?*std.ArrayList(BidiRun) = null,
    failed: bool = false,

    pub const Run = struct { start: u32, len: u32, analysis: ScriptAnalysis };
    pub const BidiRun = struct { start: u32, len: u32, level: u8 };

    const Vtbl = extern struct {
        unk: IUnknownVtbl,
        SetScriptAnalysis: *const fn (*TextAnalysisSink, u32, u32, *const ScriptAnalysis) callconv(.winapi) HRESULT,
        SetLineBreakpoints: *const fn (*TextAnalysisSink, u32, u32, *const anyopaque) callconv(.winapi) HRESULT,
        SetBidiLevel: *const fn (*TextAnalysisSink, u32, u32, u8, u8) callconv(.winapi) HRESULT,
        SetNumberSubstitution: *const fn (*TextAnalysisSink, u32, u32, ?*anyopaque) callconv(.winapi) HRESULT,
    };
    pub const iid = GUID.parse("5810cd44-0ca0-4701-b3fa-bec5182ae4f6");

    const vtable: Vtbl = .{
        .unk = .{ .QueryInterface = qi, .AddRef = one, .Release = one },
        .SetScriptAnalysis = setScript,
        .SetLineBreakpoints = ignore3,
        .SetBidiLevel = setBidi,
        .SetNumberSubstitution = ignoreNum,
    };
    fn qi(self: Self, riid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
        if (std.meta.eql(riid.*, iid) or std.meta.eql(riid.*, base.IID_IUnknown)) {
            out.* = self;
            return base.S_OK;
        }
        out.* = null;
        return base.E_NOINTERFACE;
    }
    fn one(_: Self) callconv(.winapi) u32 {
        return 1;
    }
    fn setScript(self: *TextAnalysisSink, pos: u32, len: u32, a: *const ScriptAnalysis) callconv(.winapi) HRESULT {
        self.runs.append(self.gpa.*, .{ .start = pos, .len = len, .analysis = a.* }) catch {
            self.failed = true;
            return base.E_OUTOFMEMORY;
        };
        return base.S_OK;
    }
    fn ignore3(_: *TextAnalysisSink, _: u32, _: u32, _: *const anyopaque) callconv(.winapi) HRESULT {
        return base.S_OK;
    }
    fn setBidi(self: *TextAnalysisSink, pos: u32, len: u32, _: u8, resolved: u8) callconv(.winapi) HRESULT {
        const list = self.bidi orelse return base.S_OK;
        list.append(self.gpa.*, .{ .start = pos, .len = len, .level = resolved }) catch {
            self.failed = true;
            return base.E_OUTOFMEMORY;
        };
        return base.S_OK;
    }
    fn ignoreNum(_: *TextAnalysisSink, _: u32, _: u32, _: ?*anyopaque) callconv(.winapi) HRESULT {
        return base.S_OK;
    }
};

test "layouts" {
    try std.testing.expectEqual(8, @sizeOf(ScriptAnalysis));
    try std.testing.expectEqual(48, @sizeOf(FontMetrics1));
    try std.testing.expectEqual(20, @sizeOf(FontMetrics));
    try std.testing.expectEqual(28, @sizeOf(GlyphMetrics));
}
