//! SVG text layout (SVG 2 §11, simplified): characters collected from `text`/`tspan`,
//! white space collapsed as browsers do, per-character x/y/dx/dy/rotate, text chunks with
//! `text-anchor`, baselines, per-character font fallback (reported), glyph runs for fills
//! and outlines for strokes, `paint-order` and clipping.
//!
//! Not yet: shaping (kerning, ligatures, complex scripts, bidi), `textPath`, vertical text,
//! `textLength`, text decoration. Each is reported when it occurs.

const std = @import("std");
const css = @import("css");
const diag = @import("diag");
const draw = @import("draw");
const font = @import("font");
const attrs = @import("attrs.zig");
const style_mod = @import("style.zig");
const build_mod = @import("render.zig");
const Builder = build_mod.Builder;
const Style = style_mod.Style;
const Matrix = draw.Matrix;
const Rect = draw.Rect;

const Char = struct {
    cp: u21,
    style: *const Style,
    el: u32,
    x: ?f32 = null,
    y: ?f32 = null,
    dx: f32 = 0,
    dy: f32 = 0,
    rotate: ?f32 = null,
    // after layout
    face: *font.Face = undefined,
    glyph: u16 = 0,
    advance: f32 = 0,
    px: f32 = 0,
    py: f32 = 0,
    /// Vertical shift from baseline alignment, already in py.
    chunk: u32 = 0,
};

const PosLists = struct {
    start: usize,
    end: usize,
    x: []const f32 = &.{},
    y: []const f32 = &.{},
    dx: []const f32 = &.{},
    dy: []const f32 = &.{},
    rotate: []const f32 = &.{},
};

const Layout = struct {
    chars: []Char,
    bbox: ?Rect,
};

const Collector = struct {
    b: *Builder,
    chars: std.ArrayList(Char) = .empty,
    lists: std.ArrayList(PosLists) = .empty,
    /// The last kept character was a collapsible space (or we're at the start).
    after_space: bool = true,
    truncated: bool = false,

    fn add(c: *Collector, el: u32, s: *const Style) build_mod.Error!void {
        const b = c.b;
        const start = c.chars.items.len;
        const list_index = c.lists.items.len;
        try c.lists.append(b.scratch, .{ .start = start, .end = start });
        var it = b.doc.children(el);
        while (it.next()) |child| {
            switch (b.doc.tag(child)) {
                .text_node => try c.text(b.doc.text(child), child, s),
                .tspan, .a, .textPath => {
                    if (b.doc.tag(child) == .textPath)
                        b.reportOnceText(child, "textPath", "<textPath> is not supported yet; its text is drawn in a straight line");
                    const cs = try b.scratch.create(Style);
                    cs.* = try b.styler.compute(child, s);
                    if (!cs.display) continue;
                    try c.add(child, cs);
                },
                else => {},
            }
        }
        const end = c.chars.items.len;
        c.lists.items[list_index].end = end;
        // Positioning attributes of this element (resolved with its own style).
        var pl = &c.lists.items[list_index];
        pl.x = try c.list(el, "x", .x, s);
        pl.y = try c.list(el, "y", .y, s);
        pl.dx = try c.list(el, "dx", .x, s);
        pl.dy = try c.list(el, "dy", .y, s);
        if (b.doc.attr(el, "rotate")) |v| {
            pl.rotate = (try attrs.parseNumberList(b.scratch, v)) orelse blk: {
                diag.report(b.diags, .invalid_value, b.doc.location(el), "invalid rotate list; ignored", .{});
                break :blk &.{};
            };
        }
        if (b.doc.attr(el, "textLength") != null)
            b.reportOnceText(el, "textLength", "textLength is not supported yet; text drawn at its natural length");
    }

    fn list(c: *Collector, el: u32, name: []const u8, axis: Builder.Axis, s: *const Style) build_mod.Error![]const f32 {
        const b = c.b;
        const v = b.doc.attr(el, name) orelse return &.{};
        const lens = (try attrs.parseLengthList(b.scratch, v)) orelse {
            diag.report(b.diags, .invalid_value, b.doc.location(el), "invalid {s} list on <{s}>; ignored", .{ name, b.doc.localName(el) });
            return &.{};
        };
        const out = try b.scratch.alloc(f32, lens.len);
        for (lens, 0..) |l, i| out[i] = b.length(l, axis, s);
        return out;
    }

    fn text(c: *Collector, t: []const u8, el: u32, s: *const Style) build_mod.Error!void {
        const b = c.b;
        var view = std.unicode.Utf8View.init(t) catch std.unicode.Utf8View.initUnchecked(t);
        var it = view.iterator();
        while (it.nextCodepoint()) |cp0| {
            var cp = cp0;
            if (cp == '\n' or cp == '\r' or cp == '\t') cp = ' ';
            if (!s.preserve_space) {
                if (cp == ' ') {
                    if (c.after_space) continue;
                    c.after_space = true;
                } else c.after_space = false;
            }
            if (c.chars.items.len >= b.doc.limits.max_text_length) {
                if (!c.truncated) diag.report(b.diags, .limit, b.doc.location(el), "more than {d} characters of text; the rest are skipped", .{b.doc.limits.max_text_length});
                c.truncated = true;
                return;
            }
            try c.chars.append(b.scratch, .{ .cp = cp, .style = s, .el = el });
        }
    }
};

fn layout(b: *Builder, el: u32, s: *const Style) build_mod.Error!Layout {
    var c: Collector = .{ .b = b };
    const root_style = try b.scratch.create(Style);
    root_style.* = s.*;
    try c.add(el, root_style);
    var chars = c.chars.items;
    // Trailing collapsible space.
    if (chars.len > 0 and chars[chars.len - 1].cp == ' ' and !chars[chars.len - 1].style.preserve_space) chars = chars[0 .. chars.len - 1];

    // Positioning lists, ancestors first so descendants override.
    for (c.lists.items) |pl| {
        const end = @min(pl.end, chars.len);
        if (pl.start >= end) continue;
        const range = chars[pl.start..end];
        for (range, 0..) |*ch, i| {
            if (i < pl.x.len) ch.x = pl.x[i];
            if (i < pl.y.len) ch.y = pl.y[i];
            if (i < pl.dx.len) ch.dx = pl.dx[i];
            if (i < pl.dy.len) ch.dy = pl.dy[i];
            if (pl.rotate.len > 0) ch.rotate = pl.rotate[@min(i, pl.rotate.len - 1)];
        }
    }

    // Fonts and glyphs.
    var face_cache: std.AutoHashMapUnmanaged(usize, *font.Face) = .empty;
    var reported: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (chars) |*ch| {
        const st = ch.style;
        if (st.vertical) b.reportOnceText(el, "vertical", "vertical writing-mode is not supported yet; drawn horizontally");
        const base = face_cache.get(@intFromPtr(st)) orelse blk: {
            const f = try b.fonts.match(st.font_family, st.font_weight, st.font_style, b.diags, b.doc.location(el));
            try face_cache.put(b.scratch, @intFromPtr(st), f);
            break :blk f;
        };
        var face = base;
        if (!base.has(ch.cp) and ch.cp != ' ') {
            const key = @as(u64, ch.cp) << 32 | @as(u64, @truncate(@intFromPtr(base) >> 4));
            if (try b.fonts.faceFor(base, ch.cp, st.font_weight, st.font_style)) |sub| {
                face = sub;
                if (!reported.contains(key)) {
                    try reported.put(b.scratch, key, {});
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(ch.cp, &buf) catch 0;
                    diag.reportFallback(b.diags, .font_substitution, b.doc.location(ch.el), "'{s}' has no {s} (U+{X:0>4})", .{ base.family, buf[0..n], ch.cp }, "drawn with {s}", .{sub.family});
                }
            } else if (!reported.contains(key)) {
                try reported.put(b.scratch, key, {});
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(ch.cp, &buf) catch 0;
                diag.reportFallback(b.diags, .missing_font, b.doc.location(ch.el), "no installed font has {s} (U+{X:0>4})", .{ buf[0..n], ch.cp }, "drawn as a missing-glyph box", .{});
            }
        }
        ch.face = face;
        var g: [1]u16 = undefined;
        var adv: [1]f32 = undefined;
        try font.glyphs(face, &.{ch.cp}, st.font_size, &g, &adv);
        ch.glyph = g[0];
        ch.advance = adv[0];
    }

    // Positions and chunks.
    var x: f32 = 0;
    var y: f32 = 0;
    var chunk: u32 = 0;
    for (chars, 0..) |*ch, i| {
        if (i > 0 and (ch.x != null or ch.y != null)) chunk += 1;
        if (ch.x) |v| x = v;
        if (ch.y) |v| y = v;
        x += ch.dx;
        y += ch.dy;
        ch.px = x;
        ch.py = y + baselineShift(ch, s);
        ch.chunk = chunk;
        x += ch.advance + ch.style.letter_spacing;
        if (ch.cp == ' ') x += ch.style.word_spacing;
    }
    // text-anchor per chunk (the anchor of the chunk's first character).
    var i: usize = 0;
    while (i < chars.len) {
        var j = i;
        while (j < chars.len and chars[j].chunk == chars[i].chunk) j += 1;
        const first = chars[i];
        const last = chars[j - 1];
        const width = last.px + last.advance - first.px;
        const shift: f32 = switch (first.style.text_anchor) {
            .start => if (first.style.rtl) -width else 0,
            .middle => -width / 2,
            .end => if (first.style.rtl) 0 else -width,
        };
        for (chars[i..j]) |*ch| ch.px += shift;
        i = j;
    }

    var box: ?Rect = null;
    for (chars) |ch| {
        const sc = ch.face.scale(ch.style.font_size);
        const asc = @as(f32, @floatFromInt(ch.face.metrics.ascent)) * sc;
        const desc = @as(f32, @floatFromInt(ch.face.metrics.descent)) * sc;
        box = Rect.unite(box, .{ .x = ch.px, .y = ch.py - asc, .w = ch.advance, .h = asc + desc });
    }
    return .{ .chars = chars, .bbox = box };
}

/// The vertical offset of a character's glyph from the text's baseline.
fn baselineShift(ch: *const Char, text_style: *const Style) f32 {
    const st = ch.style;
    const f = ch.face;
    const sc = f.scale(st.font_size);
    const asc = @as(f32, @floatFromInt(f.metrics.ascent)) * sc;
    const desc = @as(f32, @floatFromInt(f.metrics.descent)) * sc;
    const xh = @as(f32, @floatFromInt(f.metrics.x_height)) * sc;
    const baseline = if (st.alignment_baseline != .auto) st.alignment_baseline else if (st.dominant_baseline != .auto) st.dominant_baseline else text_style.dominant_baseline;
    var dy: f32 = switch (baseline) {
        .auto, .alphabetic => 0,
        .middle => xh / 2,
        .central => (asc - desc) / 2,
        .mathematical => asc / 2,
        .hanging => asc * 0.8,
        .text_top => asc,
        .text_bottom, .ideographic => -desc,
    };
    switch (st.baseline_shift) {
        .baseline => {},
        .sub => dy -= st.font_size * 0.2,
        .super => dy += st.font_size * 0.4,
        .length => |l| dy += if (l.unit == .percent) l.value / 100 * st.font_size else (style_mod.absoluteLength(l, st.font_size, 16) orelse 0),
    }
    return -dy;
}

/// A run of characters drawn together: same face, style and baseline, no rotation.
fn runEnd(chars: []const Char, i: usize) usize {
    var j = i + 1;
    if (chars[i].rotate != null and chars[i].rotate.? != 0) return j;
    while (j < chars.len) : (j += 1) {
        const a = chars[j - 1];
        const c = chars[j];
        if (c.face != a.face or c.style != a.style or c.py != a.py or c.chunk != a.chunk) break;
        if (c.rotate != null and c.rotate.? != 0) break;
    }
    return j;
}

pub fn render(b: *Builder, el: u32, s: *const Style, m: Matrix) build_mod.Error!void {
    const lay = try layout(b, el, s);
    if (lay.chars.len == 0) return;
    const a = b.alloc();
    var i: usize = 0;
    while (i < lay.chars.len) {
        const j = runEnd(lay.chars, i);
        const run = lay.chars[i..j];
        i = j;
        const st = run[0].style;
        if (!st.visible) continue;
        // Skip runs of spaces only.
        var all_space = true;
        for (run) |ch| if (ch.cp != ' ') {
            all_space = false;
        };
        if (all_space) continue;

        const glyph_ids = try a.alloc(u16, run.len);
        const advances = try a.alloc(f32, run.len);
        for (run, 0..) |ch, k| {
            glyph_ids[k] = ch.glyph;
            advances[k] = if (k + 1 < run.len) run[k + 1].px - ch.px else ch.advance;
        }
        var origin: draw.Point = .{ .x = run[0].px, .y = run[0].py };
        var tm = m;
        if (run[0].rotate) |r| if (r != 0) {
            tm = m.pre(Matrix.translate(origin.x, origin.y)).pre(Matrix.rotate(r));
            origin = .{ .x = 0, .y = 0 };
        };
        for (st.paint_order) |item| switch (item) {
            .fill => if (try b.paintFor(st.fill, st, lay.bbox, el)) |paint| {
                const face_index = try b.d.addFace(run[0].face.face);
                const ri = try b.d.addRun(.{ .face = face_index, .em_size = st.font_size, .origin = origin, .glyphs = glyph_ids, .advances = advances });
                try b.d.add(.{ .glyphs = .{ .run = ri, .paint = paint, .opacity = st.fill_opacity, .transform = tm } });
            },
            .stroke => if (st.stroke != .none) {
                b.pb.reset();
                try font.outline(run[0].face.face, st.font_size, glyph_ids, advances, &.{}, b.gpa, &b.pb, Matrix.translate(origin.x, origin.y));
                if (b.pb.verbs.items.len == 0) continue;
                const path = try b.pb.finish(a, .nonzero);
                const pi = try b.d.addPath(path);
                try b.strokePath(pi, path, st, lay.bbox, el, tm);
            },
            .markers => {},
        };
    }
}

pub fn bbox(b: *Builder, el: u32, s: *const Style) build_mod.Error!?Rect {
    return (try layout(b, el, s)).bbox;
}

/// All glyph outlines of a text element as one path (for clipping), or null if empty.
pub fn outlinePath(b: *Builder, el: u32, s: *const Style) build_mod.Error!?u32 {
    const lay = try layout(b, el, s);
    var all: draw.PathBuilder = .{};
    defer all.deinit(b.gpa);
    for (lay.chars) |ch| {
        if (ch.cp == ' ' or !ch.style.visible) continue;
        var m = Matrix.translate(ch.px, ch.py);
        if (ch.rotate) |r| m = m.pre(Matrix.rotate(r));
        try font.outline(ch.face.face, ch.style.font_size, &.{ch.glyph}, &.{ch.advance}, &.{}, b.gpa, &all, m);
    }
    if (all.verbs.items.len == 0) return null;
    return try b.d.addPath(try all.finish(b.alloc(), s.clip_rule));
}
