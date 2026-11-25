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
};

/// A resolved font: one face of one family, at a weight and style.
pub const Face = struct {
    font: *dw.Font,
    face: *dw.FontFace,
    /// The family name as installed.
    family: []const u8,
    metrics: dw.FontMetrics,

    pub fn has(f: *const Face, cp: u21) bool {
        return f.font.hasCharacter(cp);
    }
    /// Design units to DIPs at `size`.
    pub fn scale(f: *const Face, size: f32) f32 {
        return size / @as(f32, @floatFromInt(f.metrics.design_units_per_em));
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
    fallback: *dw.FontFallback,
    options: Options,
    lock: SRWLock = .{},
    arena: std.heap.ArenaAllocator,
    /// Lower-cased requested family + weight + style → face (null: not installed).
    faces: std.HashMapUnmanaged(FaceKey, ?*Face, FaceKeyContext, 80) = .empty,

    pub const Error = dw.Error || error{OutOfMemory};

    pub fn init(gpa: std.mem.Allocator, options: Options) Error!Fonts {
        const factory: *dw.Factory2 = if (options.dwrite) |f| blk: {
            break :blk win.base.query(dw.Factory2, f) orelse return error.DirectWriteFailed;
        } else try dw.Factory2.create();
        errdefer win.release(factory);
        const collection = try factory.systemFontCollection();
        errdefer win.release(collection);
        const fallback = try factory.systemFontFallback();
        return .{ .gpa = gpa, .factory = factory, .collection = collection, .fallback = fallback, .options = options, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Fonts) void {
        var it = self.faces.valueIterator();
        while (it.next()) |v| if (v.*) |f| releaseFace(f);
        self.faces.deinit(self.gpa);
        win.release(self.fallback);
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
        const real = self.options.generic.lookup(name) orelse name;
        AcquireSRWLockExclusive(&self.lock);
        defer ReleaseSRWLockExclusive(&self.lock);
        var lower_buf: [128]u8 = undefined;
        const lower = std.ascii.lowerString(lower_buf[0..@min(real.len, lower_buf.len)], real[0..@min(real.len, lower_buf.len)]);
        const key: FaceKey = .{ .family = lower, .weight = weight, .style = style };
        if (self.faces.get(key)) |v| return v;
        const a = self.arena.allocator();
        const face = try self.load(real, weight, style);
        try self.faces.put(self.gpa, .{ .family = try a.dupe(u8, lower), .weight = weight, .style = style }, face);
        return face;
    }

    fn load(self: *Fonts, name: []const u8, weight: u16, style: Style) Error!?*Face {
        const w = try win.base.wide(self.gpa, name);
        defer self.gpa.free(w);
        const fam = try self.collection.findFamily(w) orelse return null;
        defer win.release(fam);
        const font = try fam.firstMatchingFont(weight, dw.FONT_STRETCH_NORMAL, styleValue(style));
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
    pub fn faceFor(self: *Fonts, base: *Face, cp: u21, weight: u16, style: Style) Error!?*Face {
        if (base.has(cp)) return base;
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
        const name = blk: {
            var src = dw.TextAnalysisSource.init(buf[0..n]);
            AcquireSRWLockExclusive(&self.lock);
            defer ReleaseSRWLockExclusive(&self.lock);
            const m = try self.fallback.map(&src, 0, n, self.collection, wfam, weight, styleValue(style));
            const font = m.font orelse return null;
            defer win.release(font);
            if (!font.hasCharacter(cp)) return null;
            const fam = try font.family();
            defer win.release(fam);
            break :blk try fam.name(self.gpa);
        };
        defer self.gpa.free(name);
        const f = try self.family(name, weight, style) orelse return null;
        return if (f.has(cp)) f else null;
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
pub fn outline(face: *dw.FontFace, size: f32, glyph_ids: []const u16, advances: []const f32, offsets: []const win.d2d.GlyphOffset, gpa: std.mem.Allocator, b: *draw.PathBuilder, m: draw.Matrix) (dw.Error || error{OutOfMemory})!void {
    if (glyph_ids.len == 0) return;
    var ctx: OutlineSink.Ctx = .{ .b = b, .gpa = gpa, .m = m };
    var sink: OutlineSink = .{ .ctx = &ctx };
    try face.glyphRunOutline(size, glyph_ids, advances, if (offsets.len == 0) null else offsets, &sink);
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
    const sub = (try fonts.faceFor(arial, 0x2220, 400, .normal)).?;
    try std.testing.expect(sub.has(0x2220));
    try std.testing.expect(!std.mem.eql(u8, sub.family, "Arial"));

    var d: diag.Diagnostics = .init(gpa);
    defer d.deinit();
    const m = try fonts.match(&.{ "Nope", "sans-serif" }, 400, .normal, &d, .unknown);
    try std.testing.expectEqualStrings("Arial", m.family);
    try std.testing.expect(d.has(.missing_font));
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
    try outline(f.face, 20, &g, &adv, &.{}, gpa, &b, .identity);
    const bounds = (draw.Path{ .verbs = b.verbs.items, .points = b.points.items }).bounds().?;
    try std.testing.expect(bounds.y < 0); // above the baseline
    try std.testing.expect(bounds.h > 10);
}
