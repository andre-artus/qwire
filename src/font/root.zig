//! Font access through DirectWrite: family lookup with a generic-family table, per-character
//! fallback that reports every substitution, glyph metrics and outlines, raw table access
//! (for the OpenType MATH reader).
//!
//! `Fonts` is created by the host and shared; its caches are guarded by a lock, so documents
//! can be built on several threads at once.

const std = @import("std");
const win = @import("win");
const diag = @import("diag");
const draw = @import("draw");
const dw = win.dwrite;
pub const math_table = @import("math_table.zig");
pub const MathTable = math_table.MathTable;

pub const Style = enum(u8) { normal, italic, oblique };

/// What a CSS generic family means on this machine. Host-overridable.
pub const GenericFamilies = struct {
    serif: []const u8 = "Times New Roman",
    sans_serif: []const u8 = "Arial",
    monospace: []const u8 = "Consolas",
    cursive: []const u8 = "Comic Sans MS",
    fantasy: []const u8 = "Impact",
    system_ui: []const u8 = "Segoe UI",
    math: []const u8 = "Cambria Math",

    pub fn lookup(g: GenericFamilies, name: []const u8) ?[]const u8 {
        const map = .{
            .{ "serif", "serif" },            .{ "sans-serif", "sans_serif" }, .{ "monospace", "monospace" },
            .{ "cursive", "cursive" },        .{ "fantasy", "fantasy" },       .{ "system-ui", "system_ui" },
            .{ "math", "math" },              .{ "ui-serif", "serif" },        .{ "ui-sans-serif", "sans_serif" },
            .{ "ui-monospace", "monospace" },
        };
        inline for (map) |m| if (std.ascii.eqlIgnoreCase(name, m[0])) return @field(g, m[1]);
        return null;
    }
};

pub const Options = struct {
    /// An IDWriteFactory (any version ≥ 2) the host already has; null creates the shared one.
    dwrite: ?*anyopaque = null,
    generic: GenericFamilies = .{},
    /// The family used when none of a font-family list is installed.
    default_family: []const u8 = "Times New Roman",
    /// Families tried, in order, before the system fallback when a font lacks a character
    /// (substitutions from them are still reported). Families not installed are skipped.
    fallback: []const []const u8 = &.{},
    /// Family names that stand for another installed family ({ name, installed }), e.g. a
    /// family renamed between releases. Matched ignoring case.
    aliases: []const [2][]const u8 = &.{},
    /// Font files (paths) the host brings: their families are found before installed ones.
    /// Needs Windows 10 1703; files that can't be read are skipped.
    font_files: []const []const u8 = &.{},
};

/// A resolved font: one face of one family, at a weight and style.
pub const Face = struct {
    font: *dw.Font,
    face: *dw.FontFace,
    /// The family name as installed.
    family: []const u8,
    metrics: dw.FontMetrics,
    /// Subscript and superscript baseline offsets from the font (OS/2), in design units,
    /// positive up; estimated (-0.2 em, +0.4 em... as browsers do) if the font lacks them.
    subscript_y: i32 = 0,
    superscript_y: i32 = 0,

    pub fn has(f: *const Face, cp: u21) bool {
        return f.font.hasCharacter(cp);
    }
    /// Design units to DIPs at `size`.
    pub fn scale(f: *const Face, size: f32) f32 {
        return size / @as(f32, @floatFromInt(f.metrics.design_units_per_em));
    }

    pub fn glyphIndex(f: *const Face, cp: u32) dw.Error!u16 {
        var out: [1]u16 = .{0};
        try f.face.glyphIndices(&.{cp}, &out);
        return out[0];
    }

    pub const GlyphBox = struct {
        /// Horizontal advance in design units.
        advance: i32,
        /// Ink ascent above the baseline in design units (can be negative if wholly below).
        ascent: i32,
        /// Ink descent below the baseline in design units (positive downward; can be negative if wholly above).
        descent: i32,
        left_side_bearing: i32,
        right_side_bearing: i32,
    };

    pub fn glyphBox(f: *const Face, gid: u16) dw.Error!GlyphBox {
        var m: [1]dw.GlyphMetrics = undefined;
        try f.face.designGlyphMetrics(&.{gid}, &m);
        const g = m[0];
        const ascent: i32 = g.vertical_origin_y - g.top_side_bearing;
        const adv_h: i32 = @intCast(g.advance_height);
        const descent: i32 = adv_h - g.bottom_side_bearing - g.vertical_origin_y;
        return .{
            .advance = @intCast(g.advance_width),
            .ascent = ascent,
            .descent = descent,
            .left_side_bearing = g.left_side_bearing,
            .right_side_bearing = g.right_side_bearing,
        };
    }
};

extern "kernel32" fn AcquireSRWLockExclusive(*SRWLock) callconv(.winapi) void;
extern "kernel32" fn ReleaseSRWLockExclusive(*SRWLock) callconv(.winapi) void;
const SRWLock = extern struct { ptr: ?*anyopaque = null };

const FaceKey = struct { family: []const u8, weight: u16, style: Style };

pub const Fonts = struct {
    gpa: std.mem.Allocator,
    factory: *dw.Factory2,
    collection: *dw.FontCollection,
    /// The host's font files (Options.font_files), searched first.
    private: ?*dw.FontCollection = null,
    fallback: *dw.FontFallback,
    analyzer: *dw.TextAnalyzer,
    options: Options,
    lock: SRWLock = .{},
    arena: std.heap.ArenaAllocator,
    /// Lower-cased requested family + weight + style → face (null: not installed).
    faces: std.HashMapUnmanaged(FaceKey, ?*Face, FaceKeyContext, 80) = .empty,
    /// Faces chosen by the system fallback, keyed by their IDWriteFontFace. (They're used as
    /// returned: looking them up again by family name can give another face. Cambria Math,
    /// for one, reports the family name "Cambria".)
    fallback_faces: std.AutoHashMapUnmanaged(usize, *Face) = .empty,
    /// Variable font instances (font-variation-settings), keyed by a hash of the base face
    /// and the axis values. They share the base face's IDWriteFont.
    variations: std.AutoHashMapUnmanaged(u64, *Face) = .empty,
    /// Faces known to have no variations (their instances are themselves).
    static_faces: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// Cached OpenType `MATH` tables (null if the face has no MATH table), keyed by IDWriteFontFace.
    math_tables: std.AutoHashMapUnmanaged(usize, ?*MathTable) = .empty,

    pub const Error = dw.Error || error{OutOfMemory};

    pub fn init(gpa: std.mem.Allocator, options: Options) Error!Fonts {
        const factory: *dw.Factory2 = if (options.dwrite) |f| blk: {
            break :blk win.base.query(dw.Factory2, f) orelse return error.DirectWriteFailed;
        } else try dw.Factory2.create();
        errdefer win.release(factory);
        const collection = try factory.systemFontCollection();
        errdefer win.release(collection);
        const fallback = try factory.systemFontFallback();
        errdefer win.release(fallback);
        const analyzer = try factory.createTextAnalyzer();
        errdefer win.release(analyzer);
        const private = try privateCollection(gpa, factory, options.font_files);
        return .{ .gpa = gpa, .factory = factory, .collection = collection, .private = private, .fallback = fallback, .analyzer = analyzer, .options = options, .arena = .init(gpa) };
    }

    /// A collection of the given font files, or null (none given, none readable, or a
    /// Windows without font sets).
    fn privateCollection(gpa: std.mem.Allocator, factory: *dw.Factory2, files: []const []const u8) Error!?*dw.FontCollection {
        if (files.len == 0) return null;
        const f5 = win.base.query(dw.Factory5, factory) orelse return null;
        defer win.release(f5);
        var builder: ?*dw.FontSetBuilder1 = null;
        if (!win.base.succeeded(f5.vtbl.CreateFontSetBuilder(f5, &builder)) or builder == null) return null;
        defer win.release(builder.?);
        var added: usize = 0;
        for (files) |path| {
            const w = try win.base.wide(gpa, path);
            defer gpa.free(w);
            var file: ?*dw.FontFile = null;
            if (!win.base.succeeded(f5.vtbl.CreateFontFileReference(f5, w, null, &file)) or file == null) continue;
            defer win.release(file.?);
            if (win.base.succeeded(builder.?.vtbl.AddFontFile(builder.?, file.?))) added += 1;
        }
        if (added == 0) return null;
        var set: ?*dw.FontSet = null;
        if (!win.base.succeeded(builder.?.vtbl.CreateFontSet(builder.?, &set)) or set == null) return null;
        defer win.release(set.?);
        var coll: ?*dw.FontCollection = null;
        if (!win.base.succeeded(f5.vtbl.CreateFontCollectionFromFontSet(f5, set.?, &coll))) return null;
        return coll;
    }

    pub fn deinit(self: *Fonts) void {
        var it = self.faces.valueIterator();
        while (it.next()) |v| if (v.*) |f| releaseFace(f);
        var it2 = self.fallback_faces.valueIterator();
        while (it2.next()) |v| releaseFace(v.*);
        var it3 = self.variations.valueIterator();
        while (it3.next()) |v| win.release(v.*.face);
        self.math_tables.deinit(self.gpa);
        self.variations.deinit(self.gpa);
        self.static_faces.deinit(self.gpa);
        self.fallback_faces.deinit(self.gpa);
        self.faces.deinit(self.gpa);
        win.release(self.analyzer);
        win.release(self.fallback);
        if (self.private) |p| win.release(p);
        win.release(self.collection);
        win.release(self.factory);
        self.arena.deinit();
        self.* = undefined;
    }

    fn releaseFace(f: *Face) void {
        win.release(f.face);
        win.release(f.font);
    }

    /// The face for one family name (a generic keyword is mapped first), or null if not
    /// installed. Cached.
    pub fn family(self: *Fonts, name: []const u8, weight: u16, style: Style) Error!?*Face {
        var real = self.options.generic.lookup(name) orelse name;
        for (self.options.aliases) |al| if (std.ascii.eqlIgnoreCase(al[0], real)) {
            real = al[1];
            break;
        };
        AcquireSRWLockExclusive(&self.lock);
        defer ReleaseSRWLockExclusive(&self.lock);
        var lower_buf: [128]u8 = undefined;
        const lower = std.ascii.lowerString(lower_buf[0..@min(real.len, lower_buf.len)], real[0..@min(real.len, lower_buf.len)]);
        const key: FaceKey = .{ .family = lower, .weight = weight, .style = style };
        if (self.faces.get(key)) |v| return v;
        const a = self.arena.allocator();
        const face = try self.load(real, weight, style);
        // Release COM refs if caching the newly loaded face fails with OOM.
        errdefer if (face) |f| {
            win.release(f.face);
            win.release(f.font);
        };
        try self.faces.put(self.gpa, .{ .family = try a.dupe(u8, lower), .weight = weight, .style = style }, face);
        return face;
    }

    fn load(self: *Fonts, name: []const u8, weight: u16, style: Style) Error!?*Face {
        const w = try win.base.wide(self.gpa, name);
        defer self.gpa.free(w);
        const fam = (if (self.private) |p| try p.findFamily(w) else null) orelse
            try self.collection.findFamily(w) orelse return null;
        defer win.release(fam);
        var font = try fam.firstMatchingFont(weight, dw.FONT_STRETCH_NORMAL, styleValue(style));
        // CSS font matching: oblique tries oblique faces, then italic ones, and only then a
        // synthesised slant (DirectWrite synthesises before taking an italic face).
        if (style == .oblique and font.simulations() & 2 != 0) {
            const italic = fam.firstMatchingFont(weight, dw.FONT_STRETCH_NORMAL, dw.FONT_STYLE_ITALIC) catch |e| {
                // Release `font` if looking up the italic fallback fails.
                win.release(font);
                return e;
            };
            if (italic.style() == dw.FONT_STYLE_ITALIC and italic.simulations() & 2 == 0) {
                win.release(font);
                font = italic;
            } else win.release(italic);
        }
        return try self.makeFace(font);
    }

    /// Takes ownership of `font`.
    fn makeFace(self: *Fonts, font: *dw.Font) Error!*Face {
        errdefer win.release(font);
        const face = try font.createFace();
        errdefer win.release(face);
        const fam = try font.family();
        defer win.release(fam);
        const a = self.arena.allocator();
        const fname = try fam.name(a);
        const f = try a.create(Face);
        f.* = .{ .font = font, .face = face, .family = fname, .metrics = face.metrics() };
        const em: i32 = f.metrics.design_units_per_em;
        f.subscript_y = -@divTrunc(em, 5);
        f.superscript_y = @divTrunc(em * 2, 5);
        if (win.base.query(dw.FontFace1, face)) |f1| {
            defer win.release(f1);
            var m1: dw.FontMetrics1 = undefined;
            f1.vtbl.GetMetrics(f1, &m1);
            // DirectWrite reports both with y up (OS/2 stores the subscript offset downward).
            if (m1.subscript_position_y != 0) f.subscript_y = m1.subscript_position_y;
            if (m1.superscript_position_y != 0) f.superscript_y = m1.superscript_position_y;
        }
        return f;
    }

    pub const Axis = dw.FontAxisValue;

    pub fn tag(comptime t: *const [4]u8) u32 {
        return dw.featureTag(t);
    }

    /// What CSS sets on a variable font's axes by itself (CSS Fonts 4 §7.1): weight, width,
    /// slant or italic, and optical size from the font size.
    pub const AutoAxes = struct {
        weight: f32 = 400,
        /// font-stretch, as a percentage.
        stretch: f32 = 100,
        style: Style = .normal,
        /// font-optical-sizing: auto (the font size in CSS px); null for none.
        optical_size: ?f32 = null,
    };

    /// The instance of `base` (a variable font) for the CSS font properties (`auto`, on the
    /// axes it has) and font-variation-settings (`axes`, which win). `base` itself for a
    /// font without variations, or where DirectWrite can't make instances (before Windows
    /// 10 1709).
    pub fn variation(self: *Fonts, base: *Face, auto: AutoAxes, axes: []const Axis) Error!*Face {
        AcquireSRWLockExclusive(&self.lock);
        defer ReleaseSRWLockExclusive(&self.lock);
        if (self.static_faces.contains(@intFromPtr(base))) return base;
        var h = std.hash.Wyhash.init(@intFromPtr(base));
        // Hash AutoAxes and Axis fields explicitly rather than raw struct bytes so uninitialized
        // padding in `AutoAxes` (enum/optional) never causes cache misses and IDWriteFontFace5 leaks.
        const normF32 = struct {
            fn f(v: f32) u32 {
                return @bitCast(if (v == 0) @as(f32, 0) else v);
            }
        }.f;
        h.update(std.mem.asBytes(&normF32(auto.weight)));
        h.update(std.mem.asBytes(&normF32(auto.stretch)));
        const style_b: u8 = @intFromEnum(auto.style);
        h.update(&.{ style_b, if (auto.optical_size != null) @as(u8, 1) else 0 });
        if (auto.optical_size) |os| h.update(std.mem.asBytes(&normF32(os)));
        for (axes) |ax| {
            h.update(std.mem.asBytes(&ax.tag));
            h.update(std.mem.asBytes(&normF32(ax.value)));
        }
        const key = h.final();
        if (self.variations.get(key)) |f| return f;
        const f5 = win.base.query(dw.FontFace5, base.face) orelse {
            try self.static_faces.put(self.gpa, @intFromPtr(base), {});
            return base;
        };
        defer win.release(f5);
        if (f5.vtbl.HasVariations(f5) == 0) {
            try self.static_faces.put(self.gpa, @intFromPtr(base), {});
            return base;
        }
        var res: ?*dw.FontResource = null;
        if (!win.base.succeeded(f5.vtbl.GetFontResource(f5, &res)) or res == null) return base;
        defer win.release(res.?);
        var list: [48]Axis = undefined;
        const n = f5.vtbl.GetFontAxisValueCount(f5);
        if (n > 32) return base;
        try dw.check(f5.vtbl.GetFontAxisValues(f5, &list, n));
        var len: usize = n;
        // (The face's, not the font's: for variable fonts DirectWrite keeps a synthesised
        // slant on the face only.)
        var simulations = base.face.vtbl.GetSimulations(base.face);
        // The axes the font really varies (DirectWrite lists registered axes it lacks too).
        var variable: [32]u32 = undefined;
        var nv: usize = 0;
        const rn = res.?.vtbl.GetFontAxisCount(res.?);
        if (rn <= 32) {
            var defaults: [32]Axis = undefined;
            if (win.base.succeeded(res.?.vtbl.GetDefaultFontAxisValues(res.?, &defaults, rn))) {
                for (0..rn) |k| if (res.?.vtbl.GetFontAxisAttributes(res.?, @intCast(k)) & 1 != 0) {
                    variable[nv] = defaults[k].tag;
                    nv += 1;
                };
            }
        }
        // The automatic axes, where the font has them; a real axis replaces DirectWrite's
        // synthetic bold or oblique.
        for (list[0..len]) |*cur| {
            if (std.mem.indexOfScalar(u32, variable[0..nv], cur.tag) == null) continue;
            if (cur.tag == tag("wght")) {
                cur.value = auto.weight;
                simulations &= ~@as(u32, 1);
            } else if (cur.tag == tag("wdth")) {
                cur.value = auto.stretch;
            } else if (cur.tag == tag("opsz")) {
                if (auto.optical_size) |o| cur.value = o;
            } else if (cur.tag == tag("ital")) {
                cur.value = if (auto.style == .italic) 1 else 0;
                if (auto.style == .italic) simulations &= ~@as(u32, 2);
            } else if (cur.tag == tag("slnt")) {
                // CSS oblique is 14° clockwise; slnt counts counter-clockwise.
                cur.value = if (auto.style == .normal) 0 else -14;
                if (auto.style != .normal) simulations &= ~@as(u32, 2);
            }
        }
        for (axes) |ax| {
            for (list[0..len]) |*cur| {
                if (cur.tag == ax.tag) {
                    cur.value = ax.value;
                    break;
                }
            } else if (len < list.len) {
                list[len] = ax;
                len += 1;
            }
        }
        var out: ?*dw.FontFace5 = null;
        try dw.check(res.?.vtbl.CreateFontFace(res.?, simulations, &list, @intCast(len), &out));
        const face: *dw.FontFace = @ptrCast(out.?);
        errdefer win.release(face);
        const f = try self.arena.allocator().create(Face);
        f.* = base.*;
        f.face = face;
        f.metrics = face.metrics();
        try self.variations.put(self.gpa, key, f);
        return f;
    }

    /// The first installed family of a font-family list; families that aren't installed are
    /// reported (once per list position by the caller's diagnostics). Falls back to the
    /// default family.
    pub fn match(self: *Fonts, list: []const []const u8, weight: u16, style: Style, diags: ?*diag.Diagnostics, loc: diag.Location) Error!*Face {
        for (list, 0..) |name, i| {
            if (try self.family(name, weight, style)) |f| {
                if (i > 0) {
                    // Earlier ones weren't installed: say which, once.
                    for (list[0..i]) |missing| diag.reportFallback(diags, .missing_font, loc, "font '{s}' is not installed", .{missing}, "using '{s}'", .{f.family});
                }
                return f;
            }
        }
        const dflt = try self.family(self.options.default_family, weight, style) orelse
            try self.family("Arial", weight, style) orelse
            try self.family("Segoe UI", weight, style) orelse return error.DirectWriteFailed;
        if (list.len > 0) {
            for (list) |missing| diag.reportFallback(diags, .missing_font, loc, "font '{s}' is not installed", .{missing}, "using '{s}'", .{dflt.family});
        }
        return dflt;
    }

    /// A face that has `cp`, starting from `base` (returned if it has it). Null if no
    /// installed font has the character.
    /// `locale` (BCP 47, e.g. "ja") steers the system fallback to the right regional glyph
    /// forms; null means en-us.
    pub fn faceFor(self: *Fonts, base: *Face, cp: u21, weight: u16, style: Style, locale: ?[]const u8) Error!?*Face {
        if (base.has(cp)) return base;
        for (self.options.fallback) |name| {
            const f = try self.family(name, weight, style) orelse continue;
            if (f.has(cp)) return f;
        }
        // Then the default family, as browsers do before the system's fallback.
        if (try self.family(self.options.default_family, weight, style)) |f| if (f.has(cp)) return f;
        var wlocale: ?[:0]u16 = null;
        defer if (wlocale) |w| self.gpa.free(w);
        if (locale) |l| if (l.len > 0) {
            wlocale = try win.base.wide(self.gpa, l);
        };
        var buf: [2]u16 = undefined;
        const n: u32 = if (cp >= 0x10000) blk: {
            const v = cp - 0x10000;
            buf[0] = @intCast(0xD800 + (v >> 10));
            buf[1] = @intCast(0xDC00 + (v & 0x3FF));
            break :blk 2;
        } else blk: {
            buf[0] = @intCast(cp);
            break :blk 1;
        };
        const wfam = try win.base.wide(self.gpa, base.family);
        defer self.gpa.free(wfam);
        var src = dw.TextAnalysisSource.init(buf[0..n]);
        if (wlocale) |w| src.locale = w;
        AcquireSRWLockExclusive(&self.lock);
        defer ReleaseSRWLockExclusive(&self.lock);
        const m = try self.fallback.map(&src, 0, n, self.collection, wfam, weight, styleValue(style));
        const font = m.font orelse return null;
        if (!font.hasCharacter(cp)) {
            win.release(font);
            return null;
        }
        const probe = font.createFace() catch |e| {
            win.release(font);
            return e;
        };
        // Keep `probe` alive across the cache lookup so its COM pointer cannot be reused mid-check.
        defer win.release(probe);
        const key = @intFromPtr(probe);
        if (self.fallback_faces.get(key)) |f| {
            win.release(font);
            return f;
        }
        const f = try self.makeFace(font);
        errdefer {
            win.release(f.face);
            win.release(f.font);
        }
        try self.fallback_faces.put(self.gpa, key, f);
        return f;
    }

    /// The parsed OpenType `MATH` table (and `GSUB` for `ssty`/`dtls`/`flac`) of `face`,
    /// or null if the face has no valid MATH table. Cached in `self.arena`.
    pub fn mathTable(self: *Fonts, face: *const Face) Error!?*const MathTable {
        AcquireSRWLockExclusive(&self.lock);
        defer ReleaseSRWLockExclusive(&self.lock);
        const key = @intFromPtr(face.face);
        if (self.math_tables.get(key)) |cached| return cached;
        const a = self.arena.allocator();
        const raw_math = try face.face.table("MATH") orelse {
            try self.math_tables.put(self.gpa, key, null);
            return null;
        };
        defer raw_math.release();
        const math_bytes = try a.dupe(u8, raw_math.data);
        var gsub_bytes: ?[]u8 = null;
        if (try face.face.table("GSUB")) |raw_gsub| {
            defer raw_gsub.release();
            gsub_bytes = try a.dupe(u8, raw_gsub.data);
        }
        const parsed = MathTable.parse(math_bytes, gsub_bytes) orelse {
            try self.math_tables.put(self.gpa, key, null);
            return null;
        };
        const ptr = try a.create(MathTable);
        ptr.* = parsed;
        try self.math_tables.put(self.gpa, key, ptr);
        return ptr;
    }
};

fn styleValue(s: Style) u32 {
    return switch (s) {
        .normal => dw.FONT_STYLE_NORMAL,
        .italic => dw.FONT_STYLE_ITALIC,
        .oblique => dw.FONT_STYLE_OBLIQUE,
    };
}

const FaceKeyContext = struct {
    pub fn hash(_: FaceKeyContext, k: FaceKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(k.family);
        h.update(std.mem.asBytes(&k.weight));
        h.update(std.mem.asBytes(&k.style));
        return h.final();
    }
    pub fn eql(_: FaceKeyContext, a: FaceKey, b: FaceKey) bool {
        return a.weight == b.weight and a.style == b.style and std.mem.eql(u8, a.family, b.family);
    }
};

pub const ShapeOptions = struct {
    /// BCP 47 language (xml:lang), for language-specific shaping; null means en-us.
    locale: ?[]const u8 = null,
    kerning: bool = true,
    /// Standard and contextual ligatures (CSS turns them off when letter-spacing is set).
    ligatures: bool = true,
    rtl: bool = false,
    /// Upright glyphs in vertical text: vertical advances and forms (the `vert` feature).
    sideways: bool = false,
    /// font-variant: small-caps (the font's `smcp` feature).
    small_caps: bool = false,
};

/// Shaped text: glyphs with their advances and offsets (DIPs at the given size), and for each
/// UTF-16 unit of the input, the index of the first glyph of the cluster it belongs to.
pub const Shaped = struct {
    glyphs: []u16,
    advances: []f32,
    offsets: []win.d2d.GlyphOffset,
    clusters: []u32,
};

/// Shapes `text` in one face with DirectWrite (script itemization, kerning, ligatures, mark
/// positioning). Results are allocated in `arena`.
///
/// Combining marks are put in canonical order first (Unicode §3.11, stable by combining
/// class), as HarfBuzz does and DirectWrite doesn't: a mark written after a class-233 double
/// diacritic but belonging below the base stacks below it as in browsers. `clusters` stay
/// indexed by the caller's code units.
pub fn shape(fonts: *Fonts, arena: std.mem.Allocator, face: *const Face, text: []const u16, size: f32, options: ShapeOptions) (dw.Error || error{OutOfMemory})!Shaped {
    var i: usize = 0;
    var reordered: ?[]u16 = null;
    var moved: []u32 = &.{}; // moved[new position] = original position
    while (i < text.len) {
        if (combiningClass(text[i]) == 0) {
            i += 1;
            continue;
        }
        var e = i + 1;
        while (e < text.len and combiningClass(text[e]) != 0) e += 1;
        if (e - i > 1 and !inOrder(text[i..e])) {
            if (reordered == null) {
                reordered = try arena.dupe(u16, text);
                moved = try arena.alloc(u32, text.len);
                for (moved, 0..) |*m, k| m.* = @intCast(k);
            }
            // Insertion sort: sequences are short, and it's stable.
            const t = reordered.?[i..e];
            const m = moved[i..e];
            for (1..t.len) |a| {
                var k = a;
                while (k > 0 and combiningClass(t[k - 1]) > combiningClass(t[k])) : (k -= 1) {
                    std.mem.swap(u16, &t[k - 1], &t[k]);
                    std.mem.swap(u32, &m[k - 1], &m[k]);
                }
            }
        }
        i = e;
    }
    const units = reordered orelse return shapeOrdered(fonts, arena, face, text, size, options);
    var out = try shapeOrdered(fonts, arena, face, units, size, options);
    const clusters = try arena.alloc(u32, text.len);
    for (moved, 0..) |orig, k| clusters[orig] = out.clusters[k];
    out.clusters = clusters;
    return out;
}

fn inOrder(marks: []const u16) bool {
    for (marks[1..], 0..) |c, k| if (combiningClass(marks[k]) > combiningClass(c)) return false;
    return true;
}

/// Canonical combining class (UnicodeData.txt) for the general-purpose combining blocks:
/// diacritical marks (U+0300, U+1AB0, U+1DC0), marks for symbols (U+20D0) and half marks
/// (U+FE20). Other scripts' marks are left in order (0) for DirectWrite's script shapers.
fn combiningClass(c: u16) u8 {
    return switch (c) {
        0x0300...0x0314, 0x033D...0x0344, 0x0346, 0x034A...0x034C, 0x0350...0x0352, 0x0357, 0x035B, 0x0363...0x036F => 230,
        0x0315, 0x031A, 0x0358 => 232,
        0x0316...0x0319, 0x031C...0x0320, 0x0323...0x0326, 0x0329...0x0333, 0x0339...0x033C, 0x0347...0x0349, 0x034D, 0x034E, 0x0353...0x0356, 0x0359, 0x035A => 220,
        0x031B => 216,
        0x0321, 0x0322, 0x0327, 0x0328 => 202,
        0x0334...0x0338 => 1,
        0x0345 => 240,
        0x035C, 0x035F, 0x0362 => 233,
        0x035D, 0x035E, 0x0360, 0x0361 => 234,
        0x1AB0...0x1AB4, 0x1ABB, 0x1ABC, 0x1AC1, 0x1AC2, 0x1AC5...0x1AC9, 0x1ACB...0x1ACE => 230,
        0x1AB5...0x1ABA, 0x1ABD, 0x1ABF, 0x1AC0, 0x1AC3, 0x1AC4, 0x1ACA => 220,
        0x1DC0, 0x1DC1, 0x1DC3...0x1DC9, 0x1DCB, 0x1DCC, 0x1DD1...0x1DF5, 0x1DFB, 0x1DFE => 230,
        0x1DC2, 0x1DCA, 0x1DCF, 0x1DF9, 0x1DFD, 0x1DFF => 220,
        0x1DCD => 234,
        0x1DCE => 214,
        0x1DD0 => 202,
        0x1DF6 => 232,
        0x1DF7, 0x1DF8 => 228,
        0x1DFA => 218,
        0x1DFC => 233,
        0x20D0, 0x20D1, 0x20D4...0x20D7, 0x20DB, 0x20DC, 0x20E1, 0x20E7, 0x20E9, 0x20F0 => 230,
        0x20D2, 0x20D3, 0x20D8...0x20DA, 0x20E5, 0x20E6, 0x20EA, 0x20EB => 1,
        0x20E8, 0x20EC...0x20EF => 220,
        0xFE20...0xFE26, 0xFE2E, 0xFE2F => 230,
        0xFE27...0xFE2D => 220,
        else => 0,
    };
}

fn shapeOrdered(fonts: *Fonts, arena: std.mem.Allocator, face: *const Face, text: []const u16, size: f32, options: ShapeOptions) (dw.Error || error{OutOfMemory})!Shaped {
    var out: Shaped = .{ .glyphs = &.{}, .advances = &.{}, .offsets = &.{}, .clusters = try arena.alloc(u32, text.len) };
    if (text.len == 0) return out;

    // Script runs.
    var runs: std.ArrayList(dw.TextAnalysisSink.Run) = .empty;
    defer runs.deinit(fonts.gpa);
    var source = dw.TextAnalysisSource.init(text);
    var sink: dw.TextAnalysisSink = .{ .runs = &runs, .gpa = &fonts.gpa };
    if (!win.base.succeeded(fonts.analyzer.vtbl.AnalyzeScript(fonts.analyzer, &source, 0, @intCast(text.len), &sink)) or sink.failed or runs.items.len == 0) {
        runs.clearRetainingCapacity();
        try runs.append(fonts.gpa, .{ .start = 0, .len = @intCast(text.len), .analysis = .{} });
    }

    // A feature list replaces DirectWrite's defaults entirely, so when one is needed it
    // lists the defaults too, with only the requested ones switched off.
    var feature_list: [12]dw.FontFeature = undefined;
    var nf: u32 = 0;
    if (!options.kerning or !options.ligatures or options.small_caps) {
        const lig: u32 = @intFromBool(options.ligatures);
        const features = [_]struct { tag: u32, on: u32 }{
            .{ .tag = dw.featureTag("ccmp"), .on = 1 },   .{ .tag = dw.featureTag("locl"), .on = 1 },
            .{ .tag = dw.featureTag("rlig"), .on = 1 },   .{ .tag = dw.featureTag("calt"), .on = 1 },
            .{ .tag = dw.featureTag("mark"), .on = 1 },   .{ .tag = dw.featureTag("mkmk"), .on = 1 },
            .{ .tag = dw.featureTag("rclt"), .on = 1 },   .{ .tag = dw.featureTag("kern"), .on = @intFromBool(options.kerning) },
            .{ .tag = dw.featureTag("liga"), .on = lig }, .{ .tag = dw.featureTag("clig"), .on = lig },
        };
        for (features) |f| {
            feature_list[nf] = .{ .tag = f.tag, .parameter = f.on };
            nf += 1;
        }
        if (options.small_caps) {
            feature_list[nf] = .{ .tag = dw.featureTag("smcp"), .parameter = 1 };
            nf += 1;
        }
    }
    const tf: dw.TypographicFeatures = .{ .features = &feature_list, .count = nf };
    const tf_ptrs = [_]*const dw.TypographicFeatures{&tf};

    var all_glyphs: std.ArrayList(u16) = .empty;
    var all_advances: std.ArrayList(f32) = .empty;
    var all_offsets: std.ArrayList(win.d2d.GlyphOffset) = .empty;
    var locale_buf: ?[:0]u16 = null;
    defer if (locale_buf) |w| fonts.gpa.free(w);
    if (options.locale) |l| if (l.len > 0) {
        locale_buf = try win.base.wide(fonts.gpa, l);
    };
    const locale: [*:0]const u16 = if (locale_buf) |w| w.ptr else win.L("en-us");
    source.locale = locale;
    for (runs.items) |run| {
        const t = text[run.start..][0..run.len];
        const n: u32 = run.len;
        const cmap = try fonts.gpa.alloc(u16, n);
        defer fonts.gpa.free(cmap);
        const tprops = try fonts.gpa.alloc(u16, n);
        defer fonts.gpa.free(tprops);
        var max: u32 = n * 3 / 2 + 16;
        var gids: []u16 = &.{};
        var gprops: []u16 = &.{};
        defer fonts.gpa.free(gids);
        defer fonts.gpa.free(gprops);
        var count: u32 = 0;
        const range_len = [_]u32{n};
        while (true) {
            gids = try fonts.gpa.realloc(gids, max);
            gprops = try fonts.gpa.realloc(gprops, max);
            const hr = fonts.analyzer.vtbl.GetGlyphs(fonts.analyzer, t.ptr, n, face.face, @intFromBool(options.sideways), @intFromBool(options.rtl), &run.analysis, locale, null, if (nf > 0) &tf_ptrs else null, if (nf > 0) &range_len else null, if (nf > 0) 1 else 0, max, cmap.ptr, tprops.ptr, gids.ptr, gprops.ptr, &count);
            if (hr == dw.E_NOT_SUFFICIENT_BUFFER and max < 1 << 20) {
                max *= 2;
                continue;
            }
            try dw.check(hr);
            break;
        }
        const adv = try fonts.gpa.alloc(f32, count);
        defer fonts.gpa.free(adv);
        const off = try fonts.gpa.alloc(win.d2d.GlyphOffset, count);
        defer fonts.gpa.free(off);
        try dw.check(fonts.analyzer.vtbl.GetGlyphPlacements(fonts.analyzer, t.ptr, cmap.ptr, tprops.ptr, n, gids.ptr, gprops.ptr, count, face.face, size, @intFromBool(options.sideways), @intFromBool(options.rtl), &run.analysis, locale, if (nf > 0) &tf_ptrs else null, if (nf > 0) &range_len else null, if (nf > 0) 1 else 0, adv.ptr, off.ptr));
        const base_index: u32 = @intCast(all_glyphs.items.len);
        for (cmap, 0..) |c, k| out.clusters[run.start + k] = base_index + c;
        try all_glyphs.appendSlice(arena, gids[0..count]);
        try all_advances.appendSlice(arena, adv);
        try all_offsets.appendSlice(arena, off);
    }
    out.glyphs = all_glyphs.items;
    out.advances = all_advances.items;
    out.offsets = all_offsets.items;
    return out;
}

/// Resolved bidi embedding levels (Unicode Bidirectional Algorithm, by DirectWrite) for each
/// UTF-16 unit of a paragraph with the given base direction.
pub fn bidiLevels(fonts: *Fonts, arena: std.mem.Allocator, text: []const u16, rtl: bool) error{OutOfMemory}![]u8 {
    const out = try arena.alloc(u8, text.len);
    @memset(out, @intFromBool(rtl));
    if (text.len == 0) return out;
    var runs: std.ArrayList(dw.TextAnalysisSink.Run) = .empty;
    defer runs.deinit(fonts.gpa);
    var levels: std.ArrayList(dw.TextAnalysisSink.BidiRun) = .empty;
    defer levels.deinit(fonts.gpa);
    var source = dw.TextAnalysisSource.init(text);
    source.rtl = @intFromBool(rtl);
    var sink: dw.TextAnalysisSink = .{ .runs = &runs, .gpa = &fonts.gpa, .bidi = &levels };
    if (!win.base.succeeded(fonts.analyzer.vtbl.AnalyzeBidi(fonts.analyzer, &source, 0, @intCast(text.len), &sink)) or sink.failed) {
        if (sink.failed) return error.OutOfMemory;
        return out;
    }
    for (levels.items) |r| {
        if (r.start >= text.len) continue;
        @memset(out[r.start..@min(text.len, r.start + r.len)], r.level);
    }
    return out;
}

/// Glyph indices and advances (in DIPs at `size`) for code points in one face.
pub fn glyphs(face: *const Face, cps: []const u32, size: f32, out_glyphs: []u16, out_advances: []f32) dw.Error!void {
    try face.face.glyphIndices(cps, out_glyphs);
    var metrics: [64]dw.GlyphMetrics = undefined;
    var i: usize = 0;
    while (i < cps.len) {
        const n = @min(metrics.len, cps.len - i);
        try face.face.designGlyphMetrics(out_glyphs[i..][0..n], metrics[0..n]);
        for (metrics[0..n], 0..) |m, k| out_advances[i + k] = @as(f32, @floatFromInt(m.advance_width)) * face.scale(size);
        i += n;
    }
}

// ---------------------------------------------------------------- outlines

/// ID2D1SimplifiedGeometrySink implemented in Zig: collects glyph outlines into a path.
const OutlineSink = extern struct {
    vtbl: *const win.d2d.SimplifiedGeometrySinkVtbl = &vtable,
    ctx: *Ctx,

    const Ctx = struct {
        b: *draw.PathBuilder,
        gpa: std.mem.Allocator,
        m: draw.Matrix,
        failed: bool = false,
    };

    const vtable: win.d2d.SimplifiedGeometrySinkVtbl = .{
        .unk = .{ .QueryInterface = qi, .AddRef = addRef, .Release = rel },
        .SetFillMode = setFillMode,
        .SetSegmentFlags = setSegmentFlags,
        .BeginFigure = beginFigure,
        .AddLines = addLines,
        .AddBeziers = addBeziers,
        .EndFigure = endFigure,
        .Close = close,
    };
    fn self_(p: *anyopaque) *OutlineSink {
        return @ptrCast(@alignCast(p));
    }
    fn qi(p: *anyopaque, _: *const win.GUID, out: *?*anyopaque) callconv(.winapi) win.HRESULT {
        out.* = p;
        return win.base.S_OK;
    }
    fn addRef(_: *anyopaque) callconv(.winapi) u32 {
        return 1;
    }
    fn rel(_: *anyopaque) callconv(.winapi) u32 {
        return 1;
    }
    fn setFillMode(_: *anyopaque, _: u32) callconv(.winapi) void {}
    fn setSegmentFlags(_: *anyopaque, _: u32) callconv(.winapi) void {}
    fn pt(c: *Ctx, p: win.d2d.Point2F) draw.Point {
        return c.m.apply(.{ .x = p.x, .y = p.y });
    }
    fn beginFigure(p: *anyopaque, start: win.d2d.Point2F, _: u32) callconv(.winapi) void {
        const c = self_(p).ctx;
        c.b.moveTo(c.gpa, pt(c, start)) catch {
            c.failed = true;
        };
    }
    fn addLines(p: *anyopaque, points: [*]const win.d2d.Point2F, n: u32) callconv(.winapi) void {
        const c = self_(p).ctx;
        for (points[0..n]) |q| c.b.lineTo(c.gpa, pt(c, q)) catch {
            c.failed = true;
        };
    }
    fn addBeziers(p: *anyopaque, bs: [*]const win.d2d.BezierSegment, n: u32) callconv(.winapi) void {
        const c = self_(p).ctx;
        for (bs[0..n]) |bz| c.b.cubicTo(c.gpa, pt(c, bz.p1), pt(c, bz.p2), pt(c, bz.p3)) catch {
            c.failed = true;
        };
    }
    fn endFigure(p: *anyopaque, end: u32) callconv(.winapi) void {
        const c = self_(p).ctx;
        if (end == win.d2d.FIGURE_END_CLOSED) c.b.close(c.gpa) catch {
            c.failed = true;
        };
    }
    fn close(_: *anyopaque) callconv(.winapi) win.HRESULT {
        return win.base.S_OK;
    }
};

/// Appends the outlines of a glyph run (origin at (0,0) on the baseline, y down) to `b`,
/// transformed by `m`.
pub const OutlineOptions = struct {
    /// A right-to-left run: the origin is its right end and glyphs advance leftward.
    rtl: bool = false,
    /// Glyphs turned 90° for vertical text.
    sideways: bool = false,
};

pub fn outline(face: *dw.FontFace, size: f32, glyph_ids: []const u16, advances: []const f32, offsets: []const win.d2d.GlyphOffset, gpa: std.mem.Allocator, b: *draw.PathBuilder, m: draw.Matrix, options: OutlineOptions) (dw.Error || error{OutOfMemory})!void {
    if (glyph_ids.len == 0) return;
    var ctx: OutlineSink.Ctx = .{ .b = b, .gpa = gpa, .m = m };
    var sink: OutlineSink = .{ .ctx = &ctx };
    try face.glyphRunOutline(size, glyph_ids, advances, if (offsets.len == 0) null else offsets, options.sideways, options.rtl, &sink);
    if (ctx.failed) return error.OutOfMemory;
}

test "generic families" {
    const g: GenericFamilies = .{};
    try std.testing.expectEqualStrings("Arial", g.lookup("Sans-Serif").?);
    try std.testing.expect(g.lookup("Arial") == null);
}

test "find installed fonts and fall back per character" {
    const gpa = std.testing.allocator;
    var fonts = try Fonts.init(gpa, .{});
    defer fonts.deinit();
    const arial = (try fonts.family("Arial", 400, .normal)).?;
    try std.testing.expectEqualStrings("Arial", arial.family);
    try std.testing.expect(try fonts.family("No Such Font Family", 400, .normal) == null);
    // Arial lacks ∠ (fonts.md); the fallback finds a font that has it.
    try std.testing.expect(!arial.has(0x2220));
    const sub = (try fonts.faceFor(arial, 0x2220, 400, .normal, null)).?;
    try std.testing.expect(sub.has(0x2220));
    try std.testing.expect(!std.mem.eql(u8, sub.family, "Arial"));

    var d: diag.Diagnostics = .init(gpa);
    defer d.deinit();
    const m = try fonts.match(&.{ "Nope", "sans-serif" }, 400, .normal, &d, .unknown);
    try std.testing.expectEqualStrings("Arial", m.family);
    try std.testing.expect(d.has(.missing_font));
}

test "fallback for a symbol in a bold face" {
    const gpa = std.testing.allocator;
    var fonts = try Fonts.init(gpa, .{});
    defer fonts.deinit();
    const cambria = (try fonts.family("Cambria", 700, .normal)).?;
    try std.testing.expect(!cambria.has(0x2218)); // ∘
    // DirectWrite picks Cambria Math, which reports the family name "Cambria": the face must
    // be used as returned, not looked up again by name (that gives Cambria Bold, without ∘).
    const sub = (try fonts.faceFor(cambria, 0x2218, 700, .normal, null)).?;
    try std.testing.expect(sub.has(0x2218));
}

test "shaping applies kerning and ligatures" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var fonts = try Fonts.init(gpa, .{});
    defer fonts.deinit();
    const f = (try fonts.family("Cambria", 400, .normal)).?;
    const av = win.L("AV");
    const kerned = try shape(&fonts, arena.allocator(), f, av, 100, .{});
    const plain = try shape(&fonts, arena.allocator(), f, av, 100, .{ .kerning = false });
    try std.testing.expectEqual(2, kerned.glyphs.len);
    try std.testing.expect(kerned.advances[0] < plain.advances[0]); // "AV" is kerned tighter
    // Turning ligatures off (letter-spacing) must keep kerning.
    const kerned_nolig = try shape(&fonts, arena.allocator(), f, av, 100, .{ .ligatures = false });
    try std.testing.expectApproxEqAbs(kerned.advances[0], kerned_nolig.advances[0], 0.01);
    const fi = win.L("fi");
    const lig = try shape(&fonts, arena.allocator(), f, fi, 100, .{});
    const nolig = try shape(&fonts, arena.allocator(), f, fi, 100, .{ .ligatures = false });
    try std.testing.expectEqual(2, nolig.glyphs.len);
    if (lig.glyphs.len == 1) try std.testing.expectEqual(lig.clusters[0], lig.clusters[1]); // one cluster
}

test "sub- and superscript offsets come from the font" {
    const gpa = std.testing.allocator;
    var fonts = try Fonts.init(gpa, .{});
    defer fonts.deinit();
    const f = (try fonts.family("Arial", 400, .normal)).?;
    try std.testing.expect(f.subscript_y < 0); // below the baseline
    try std.testing.expect(f.superscript_y > 0); // above
}

test "glyph outline" {
    const gpa = std.testing.allocator;
    var fonts = try Fonts.init(gpa, .{});
    defer fonts.deinit();
    const f = (try fonts.family("Arial", 400, .normal)).?;
    var g: [1]u16 = undefined;
    var adv: [1]f32 = undefined;
    try glyphs(f, &.{'O'}, 20, &g, &adv);
    try std.testing.expect(adv[0] > 10 and adv[0] < 20);
    var b: draw.PathBuilder = .{};
    defer b.deinit(gpa);
    try outline(f.face, 20, &g, &adv, &.{}, gpa, &b, .identity, .{});
    const bounds = (draw.Path{ .verbs = b.verbs.items, .points = b.points.items }).bounds().?;
    try std.testing.expect(bounds.y < 0); // above the baseline
    try std.testing.expect(bounds.h > 10);
}

test "combining marks are shaped in canonical order" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var fonts = try Fonts.init(gpa, .{});
    defer fonts.deinit();
    const f = (try fonts.family("Segoe UI", 400, .normal)).?;
    // o, double rightwards arrow below (class 233), acute accent below (220): the arrow
    // shapes as if written last, so both orders give the same glyphs.
    const written = try shape(&fonts, arena.allocator(), f, win.L("o\u{362}\u{317}"), 100, .{});
    const canonical = try shape(&fonts, arena.allocator(), f, win.L("o\u{317}\u{362}"), 100, .{});
    try std.testing.expectEqualSlices(u16, canonical.glyphs, written.glyphs);
    try std.testing.expectEqual(3, written.clusters.len);
    try std.testing.expectEqual(written.clusters[0], written.clusters[2]); // one cluster
}

test "MATH table and glyph boxes on Cambria Math" {
    _ = math_table;
    const gpa = std.testing.allocator;
    var fonts = try Fonts.init(gpa, .{});
    defer fonts.deinit();
    const cm = (try fonts.family("Cambria Math", 400, .normal)).?;
    const mt = (try fonts.mathTable(cm)).?;
    // Sanity-check key constants in design units (Cambria Math is 2048 UPM).
    try std.testing.expect(mt.constants.script_percent_scale_down >= 60 and mt.constants.script_percent_scale_down <= 85);
    try std.testing.expect(mt.constants.script_script_percent_scale_down >= 45 and mt.constants.script_script_percent_scale_down <= 70);
    try std.testing.expect(mt.constants.axis_height > 0);
    try std.testing.expect(mt.constants.fraction_rule_thickness > 0);
    try std.testing.expect(mt.constants.radical_degree_bottom_raise_percent > 0);

    // Check glyph box against DirectWrite outline bounds for 'g' (has descent) and '(' (stretchy).
    for ([_]u32{ 'g', 'H', '(', 0x2211, 0x222B, 0x221A }) |cp| {
        const gid = try cm.glyphIndex(cp);
        try std.testing.expect(gid != 0);
        const gb = try cm.glyphBox(gid);
        const sz: f32 = 100;
        const sc = cm.scale(sz);
        var b: draw.PathBuilder = .{};
        defer b.deinit(gpa);
        const adv = [_]f32{@as(f32, @floatFromInt(gb.advance)) * sc};
        try outline(cm.face, sz, &.{gid}, &adv, &.{}, gpa, &b, .identity, .{});
        const ob = (draw.Path{ .verbs = b.verbs.items, .points = b.points.items }).bounds().?;
        // In outline coordinates y is down: top is -ascent, bottom is +descent.
        try std.testing.expectApproxEqAbs(-@as(f32, @floatFromInt(gb.ascent)) * sc, ob.y, 1.5);
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(gb.descent)) * sc, ob.bottom(), 1.5);
    }

    // Check vertical construction & assembly for '(' and horizontal for overbrace (U+23DE).
    var vbuf: [16]math_table.Variant = undefined;
    var pbuf: [16]math_table.Part = undefined;
    const lparen_gid = try cm.glyphIndex('(');
    const lcons = mt.construction(lparen_gid, true, &vbuf, &pbuf).?;
    try std.testing.expect(lcons.variants.len >= 3);
    try std.testing.expect(lcons.assembly != null);
    var placed: [32]math_table.PlacedPiece = undefined;
    const assembled = math_table.assembleGlyph(lcons.assembly.?, mt.minConnectorOverlap(), 8000, &placed).?;
    try std.testing.expect(assembled.advance >= 7999);

    // Check ssty alternate on italic 'x' (U+1D465).
    const x_gid = try cm.glyphIndex(0x1D465);
    const x_s1 = mt.scriptGlyph(x_gid, 1);
    const x_s2 = mt.scriptGlyph(x_gid, 2);
    try std.testing.expect(x_s1 != x_gid);
    try std.testing.expect(x_s2 != x_s1);
}
