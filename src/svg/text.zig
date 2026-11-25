//! SVG text layout (SVG 2 §11, simplified): characters collected from `text`/`tspan`,
//! white space collapsed as browsers do, per-character font fallback (reported), shaping by
//! DirectWrite (kerning, ligatures, marks) over runs of one face and style, then SVG's
//! per-character x/y/dx/dy/rotate on the resulting clusters, text chunks with `text-anchor`,
//! baselines, glyph runs for fills and outlines for strokes, `paint-order` and clipping.
//!
//! Not yet: bidirectional reordering, `textPath`, vertical text, `textLength`, text
//! decoration. Each is reported when it occurs.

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
    /// baseline-shift accumulated from the enclosing tspans (positive up).
    shift: Shift = .{},
    // after layout
    face: *font.Face = undefined,
    /// The glyphs of this character's cluster: `Layout.glyphs[g0..][0..gn]`. Only the first
    /// character of a cluster (a ligature, a base with marks) has any; the rest have gn = 0.
    g0: u32 = 0,
    gn: u32 = 0,
    /// The cluster's advance (0 for characters inside a cluster).
    advance: f32 = 0,
    px: f32 = 0,
    py: f32 = 0,
    /// Vertical shift from baseline alignment, already in py.
    chunk: u32 = 0,
};

/// Nested baseline-shift: lengths in px, and sub/super as sums of the font sizes they were
/// set at (resolved with the font's sub/superscript offsets once the face is known).
const Shift = struct {
    px: f32 = 0,
    sub: f32 = 0,
    super: f32 = 0,

    fn with(s: Shift, st: *const Style) Shift {
        var r = s;
        switch (st.baseline_shift) {
            .baseline => {},
            .sub => r.sub += st.font_size,
            .super => r.super += st.font_size,
            .length => |l| r.px += if (l.unit == .percent) l.value / 100 * st.font_size else (style_mod.absoluteLength(l, st.font_size, 16) orelse 0),
        }
        return r;
    }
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
    glyphs: []const u16,
    /// Shaped advances (DIPs).
    advances: []const f32,
    offsets: []const draw.GlyphOffset,
    bbox: ?Rect,
};

const Collector = struct {
    b: *Builder,
    chars: std.ArrayList(Char) = .empty,
    lists: std.ArrayList(PosLists) = .empty,
    /// The last kept character was a collapsible space (or we're at the start).
    after_space: bool = true,
    truncated: bool = false,

    fn add(c: *Collector, el: u32, s: *const Style, shift: Shift) build_mod.Error!void {
        const b = c.b;
        const start = c.chars.items.len;
        const list_index = c.lists.items.len;
        try c.lists.append(b.scratch, .{ .start = start, .end = start });
        var it = b.doc.children(el);
        while (it.next()) |child| {
            switch (b.doc.tag(child)) {
                .text_node => try c.text(b.doc.text(child), child, s, shift),
                .tspan, .a, .textPath => {
                    if (b.doc.tag(child) == .textPath)
                        b.reportOnceText(child, "textPath", "<textPath> is not supported yet; its text is drawn in a straight line");
                    const cs = try b.scratch.create(Style);
                    cs.* = try b.styler.compute(child, s);
                    if (!cs.display) continue;
                    try c.add(child, cs, shift.with(cs));
                },
                .tref => {
                    const cs = try b.scratch.create(Style);
                    cs.* = try b.styler.compute(child, s);
                    if (!cs.display) continue;
                    try c.addTref(child, cs, shift.with(cs));
                },
                .title, .desc, .metadata => {},
                else => |t| if (t != .unknown or b.doc.localName(child).len > 0) {
                    const name = b.doc.localName(child);
                    b.reportOnce(.unsupported, b.doc.location(child), name, "<{s}> inside <text> is ignored", .{name});
                },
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

    /// <tref href="#id">: the character data of the referenced element (all its descendant
    /// text), with the tref's own style and positioning (SVG 1.1 §10.6).
    fn addTref(c: *Collector, el: u32, s: *const Style, shift: Shift) build_mod.Error!void {
        const b = c.b;
        const start = c.chars.items.len;
        const list_index = c.lists.items.len;
        try c.lists.append(b.scratch, .{ .start = start, .end = start });
        if (b.doc.href(el)) |target| {
            if (try b.enter(target)) {
                defer b.leave(target);
                try c.textOf(target, el, s, shift);
            }
        } else {
            const v = b.doc.attr(el, "href") orelse "";
            diag.reportFallback(b.diags, .reference, b.doc.location(el), "<tref> refers to '{s}', which doesn't exist", .{v}, "no text", .{});
        }
        c.lists.items[list_index].end = c.chars.items.len;
        var pl = &c.lists.items[list_index];
        pl.x = try c.list(el, "x", .x, s);
        pl.y = try c.list(el, "y", .y, s);
        pl.dx = try c.list(el, "dx", .x, s);
        pl.dy = try c.list(el, "dy", .y, s);
        if (b.doc.attr(el, "rotate")) |v| pl.rotate = (try attrs.parseNumberList(b.scratch, v)) orelse &.{};
    }

    fn textOf(c: *Collector, el: u32, origin: u32, s: *const Style, shift: Shift) build_mod.Error!void {
        var it = c.b.doc.children(el);
        while (it.next()) |child| {
            if (c.b.doc.tag(child) == .text_node) {
                try c.text(c.b.doc.text(child), origin, s, shift);
            } else try c.textOf(child, origin, s, shift);
        }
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

    fn text(c: *Collector, t: []const u8, el: u32, s: *const Style, shift: Shift) build_mod.Error!void {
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
            try c.chars.append(b.scratch, .{ .cp = cp, .style = s, .el = el, .shift = shift });
        }
    }
};

fn layout(b: *Builder, el: u32, s: *const Style) build_mod.Error!Layout {
    var c: Collector = .{ .b = b };
    const root_style = try b.scratch.create(Style);
    root_style.* = s.*;
    // baseline-shift doesn't apply to <text> itself (only to tspan and the like).
    try c.add(el, root_style, .{});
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
    for (chars) |*ch| {
        const st = ch.style;
        if (st.vertical) b.reportOnceText(el, "vertical", "vertical writing-mode is not supported yet; drawn horizontally");
        const base = face_cache.get(@intFromPtr(st)) orelse blk: {
            const f = try b.fonts.match(st.font_family, st.font_weight, st.font_style, b.diags, b.doc.location(el));
            try face_cache.put(b.scratch, @intFromPtr(st), f);
            break :blk f;
        };
        var face = base;
        // CSS font matching: each character tries the whole font-family list first (that's
        // what the author asked for, so no diagnostic), then the system fallback (reported).
        if (!base.has(ch.cp) and ch.cp != ' ') {
            for (st.font_family) |name| {
                const f = try b.fonts.family(name, st.font_weight, st.font_style) orelse continue;
                if (f.has(ch.cp)) {
                    face = f;
                    break;
                }
            }
        }
        if (!face.has(ch.cp) and ch.cp != ' ') {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(ch.cp, &buf) catch 0;
            if (try b.fonts.faceFor(base, ch.cp, st.font_weight, st.font_style, st.lang)) |sub| {
                face = sub;
                // Once per document for each font, character and substitute.
                const key = try std.fmt.allocPrint(b.scratch, "sub|{s}|{d}|{s}", .{ base.family, ch.cp, sub.family });
                if (!b.reported.contains(key)) {
                    try b.reported.put(b.scratch, key, {});
                    diag.reportFallback(b.diags, .font_substitution, b.doc.location(ch.el), "'{s}' has no {s} (U+{X:0>4})", .{ base.family, buf[0..n], ch.cp }, "drawn with {s}", .{sub.family});
                }
            } else {
                const key = try std.fmt.allocPrint(b.scratch, "missing|{d}", .{ch.cp});
                if (!b.reported.contains(key)) {
                    try b.reported.put(b.scratch, key, {});
                    diag.reportFallback(b.diags, .missing_font, b.doc.location(ch.el), "no installed font has {s} (U+{X:0>4})", .{ buf[0..n], ch.cp }, "drawn as a missing-glyph box", .{});
                }
            }
        }
        ch.face = face;
        if (isRtl(ch.cp)) b.reportOnceText(el, "bidi", "right-to-left text is not supported yet: drawn left to right, unreordered");
    }

    // Shaping: runs of one face and style with no explicit position inside them.
    var glyphs: std.ArrayList(u16) = .empty;
    var advances: std.ArrayList(f32) = .empty;
    var offsets: std.ArrayList(draw.GlyphOffset) = .empty;
    var units: std.ArrayList(u16) = .empty;
    var first_unit: std.ArrayList(u32) = .empty;
    var r: usize = 0;
    while (r < chars.len) {
        var e = r + 1;
        while (e < chars.len and sameRun(chars[r], chars[e])) e += 1;
        const run = chars[r..e];
        units.clearRetainingCapacity();
        first_unit.clearRetainingCapacity();
        for (run) |ch| {
            try first_unit.append(b.scratch, @intCast(units.items.len));
            var buf: [2]u16 = undefined;
            if (ch.cp >= 0x10000) {
                const v = ch.cp - 0x10000;
                buf = .{ @intCast(0xD800 + (v >> 10)), @intCast(0xDC00 + (v & 0x3FF)) };
                try units.appendSlice(b.scratch, &buf);
            } else try units.append(b.scratch, @intCast(ch.cp));
        }
        const st = run[0].style;
        const shaped = try font.shape(b.fonts, b.scratch, run[0].face, units.items, st.font_size, .{ .ligatures = st.letter_spacing == 0, .kerning = st.kerning, .locale = st.lang });
        const base: u32 = @intCast(glyphs.items.len);
        try glyphs.appendSlice(b.scratch, shaped.glyphs);
        try advances.appendSlice(b.scratch, shaped.advances);
        try offsets.appendSlice(b.scratch, shaped.offsets);
        // A character starts a cluster when its first unit maps to a new first glyph.
        for (run, 0..) |*ch, k| {
            const g = shaped.clusters[first_unit.items[k]];
            if (k > 0 and g == shaped.clusters[first_unit.items[k - 1]]) continue;
            var next_g: u32 = @intCast(shaped.glyphs.len);
            var n = k + 1;
            while (n < run.len) : (n += 1) {
                const gn = shaped.clusters[first_unit.items[n]];
                if (gn != g) {
                    next_g = gn;
                    break;
                }
            }
            ch.g0 = base + g;
            ch.gn = next_g -| g;
            var adv: f32 = 0;
            for (shaped.advances[g..][0..ch.gn]) |a| adv += a;
            ch.advance = adv;
        }
        r = e;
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
        ch.py = y + baselineShift(ch, root_style);
        ch.chunk = chunk;
        // letter-spacing applies per cluster (typographic character unit).
        if (ch.gn > 0) x += ch.advance + ch.style.letter_spacing;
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
    return .{ .chars = chars, .glyphs = glyphs.items, .advances = advances.items, .offsets = offsets.items, .bbox = box };
}

/// Whether `c` can be shaped in the same run as the run starting at `start`.
fn sameRun(start: Char, c: Char) bool {
    // Shaping runs break only where shaping's inputs change. Positions (x, y, dx, dy, rotate)
    // apply to the shaped result, as browsers do, so "Te" keeps its kerning under dx.
    if (c.face != start.face) return false;
    const a = start.style;
    const b = c.style;
    return a.font_size == b.font_size and (a.letter_spacing == 0) == (b.letter_spacing == 0) and
        a.kerning == b.kerning and std.mem.eql(u8, a.lang, b.lang);
}

/// Strong right-to-left characters (Hebrew, Arabic, Syriac, Thaana, N'Ko and their forms).
fn isRtl(cp: u21) bool {
    return (cp >= 0x0590 and cp <= 0x08FF) or (cp >= 0xFB1D and cp <= 0xFDFF) or (cp >= 0xFE70 and cp <= 0xFEFF) or (cp >= 0x10800 and cp <= 0x10FFF) or (cp >= 0x1E800 and cp <= 0x1EFFF);
}

/// The vertical offset (y down) of a character's glyph from the text's position: the chosen
/// baseline is put on the position, then baseline-shift moves it.
fn baselineShift(ch: *const Char, text_style: *const Style) f32 {
    const st = ch.style;
    const f = ch.face;
    const sc = f.scale(st.font_size);
    const asc = @as(f32, @floatFromInt(f.metrics.ascent)) * sc;
    const desc = @as(f32, @floatFromInt(f.metrics.descent)) * sc;
    const xh = @as(f32, @floatFromInt(f.metrics.x_height)) * sc;
    // alignment-baseline wins over dominant-baseline (resvg and browsers apply it on <text>
    // too, though SVG 1.1 lists only tspan and the like).
    const baseline = if (st.alignment_baseline != .auto) st.alignment_baseline else if (st.dominant_baseline != .auto) st.dominant_baseline else text_style.dominant_baseline;
    // How far the chosen baseline is above the alphabetic one.
    const above: f32 = switch (baseline) {
        .auto, .alphabetic => 0,
        .middle => xh / 2,
        .central => (asc - desc) / 2,
        .mathematical => asc / 2,
        .hanging => asc * 0.8,
        .text_top => asc,
        .text_bottom, .ideographic => -desc,
    };
    const em: f32 = @floatFromInt(f.metrics.design_units_per_em);
    const shift = ch.shift.px +
        ch.shift.super * @as(f32, @floatFromInt(f.superscript_y)) / em +
        ch.shift.sub * @as(f32, @floatFromInt(f.subscript_y)) / em;
    // Putting that baseline on the position moves the glyph down by `above`; a positive
    // shift moves it up.
    return above - shift;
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

        var count: usize = 0;
        for (run) |ch| count += ch.gn;
        if (count == 0) continue;
        const glyph_ids = try a.alloc(u16, count);
        const advances = try a.alloc(f32, count);
        const offsets = try a.alloc(draw.GlyphOffset, count);
        var gi: usize = 0;
        for (run, 0..) |ch, k| {
            if (ch.gn == 0) continue;
            // The next cluster in this run, whose position the advances must reach.
            var next_px: ?f32 = null;
            for (run[k + 1 ..]) |nx| if (nx.gn > 0) {
                next_px = nx.px;
                break;
            };
            var x = ch.px;
            for (0..ch.gn) |q| {
                const src = ch.g0 + q;
                glyph_ids[gi] = lay.glyphs[src];
                offsets[gi] = lay.offsets[src];
                var adv = lay.advances[src];
                if (q + 1 == ch.gn) {
                    if (next_px) |np| adv = np - x;
                }
                advances[gi] = adv;
                x += adv;
                gi += 1;
            }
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
                const ri = try b.d.addRun(.{ .face = face_index, .em_size = st.font_size, .origin = origin, .glyphs = glyph_ids, .advances = advances, .offsets = offsets });
                try b.d.add(.{ .glyphs = .{ .run = ri, .paint = paint, .opacity = st.fill_opacity, .transform = tm } });
            },
            .stroke => if (st.stroke != .none) {
                b.pb.reset();
                try font.outline(run[0].face.face, st.font_size, glyph_ids, advances, offsets, b.gpa, &b.pb, Matrix.translate(origin.x, origin.y));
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
        if (ch.cp == ' ' or ch.gn == 0 or !ch.style.visible) continue;
        var m = Matrix.translate(ch.px, ch.py);
        if (ch.rotate) |r| m = m.pre(Matrix.rotate(r));
        const g = lay.glyphs[ch.g0..][0..ch.gn];
        const adv = lay.advances[ch.g0..][0..ch.gn];
        const off = lay.offsets[ch.g0..][0..ch.gn];
        try font.outline(ch.face.face, ch.style.font_size, g, adv, off, b.gpa, &all, m);
    }
    if (all.verbs.items.len == 0) return null;
    return try b.d.addPath(try all.finish(b.alloc(), s.clip_rule));
}
