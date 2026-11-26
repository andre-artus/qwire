//! SVG text layout (SVG 2 §11, simplified): characters collected from `text`/`tspan`,
//! white space collapsed as browsers do, per-character font fallback (reported), shaping by
//! DirectWrite (kerning, ligatures, marks) over runs of one face and style, then SVG's
//! per-character x/y/dx/dy/rotate on the resulting clusters, text chunks with `text-anchor`,
//! baselines, glyph runs for fills and outlines for strokes, `paint-order` and clipping.
//!
//! `textPath` puts glyphs along a path: each glyph's midpoint at its distance along the path,
//! rotated to the tangent there; glyphs off either end aren't drawn (SVG 2 §11.8).
//!
//! Vertical text is laid out as horizontal text in a frame turned 90° clockwise: other
//! scripts come out sideways, and CJK characters are drawn upright with DirectWrite's
//! sideways glyph runs (vertical advances and forms), all on the central baseline.
//!
//! Not yet: textPath
//! `method="stretch"`. Each is reported when it occurs.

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
    /// The textPath the character is on (index into Layout.paths), if any.
    path: ?u16 = null,
    /// The first character of a textPath: starts a chunk at distance 0 along the path.
    path_start: bool = false,
    /// Off the path's ends (or on an invalid path): not drawn.
    hidden: bool = false,
    // after layout
    face: *font.Face = undefined,
    /// The glyphs of this character's cluster: `Layout.glyphs[g0..][0..gn]`. Only the first
    /// character of a cluster (a ligature, a base with marks) has any; the rest have gn = 0.
    g0: u32 = 0,
    gn: u32 = 0,
    /// The cluster's advance (0 for characters inside a cluster).
    advance: f32 = 0,
    /// textLength: spacing added after this character, and the horizontal scale of its
    /// glyphs (lengthAdjust="spacingAndGlyphs"; `advance` is already scaled).
    extra: f32 = 0,
    stretch: f32 = 1,
    /// Sized by a textLength already (an inner one wins over an ancestor's).
    sized: bool = false,
    /// Resolved bidi embedding level: odd is right to left.
    level: u8 = 0,
    /// Vertical text: drawn upright (CJK), not sideways.
    upright: bool = false,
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

/// A textPath's geometry: a polyline in the text's user space, with cumulative lengths.
const TextPath = struct {
    points: []const draw.Point = &.{},
    /// Distance along the path at each point.
    cum: []const f32 = &.{},
    /// True where a new subpath starts (no length is walked across the jump).
    jump: []const bool = &.{},
    length: f32 = 0,
    start_offset: f32 = 0,
    /// The y of the current text position where the textPath starts (dy and baseline shifts
    /// are offsets from it, across the path).
    y0: f32 = 0,

    const At = struct { p: draw.Point, t: draw.Point };

    /// The point and unit tangent at distance `d`, or null off the ends.
    fn at(tp: *const TextPath, d: f32) ?At {
        if (tp.points.len < 2 or d < 0 or d > tp.length) return null;
        var lo: usize = 0;
        var hi: usize = tp.cum.len - 1;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (tp.cum[mid] <= d) lo = mid else hi = mid;
        }
        // Skip zero-length (jump) segments.
        var i = lo;
        while (i + 1 < tp.points.len and (tp.jump[i + 1] or tp.cum[i + 1] == tp.cum[i])) : (i += 1) {}
        if (i + 1 >= tp.points.len) i = lo;
        const a = tp.points[i];
        const b = tp.points[i + 1];
        const seg = tp.cum[i + 1] - tp.cum[i];
        const t = if (seg > 0) std.math.clamp((d - tp.cum[i]) / seg, 0, 1) else 0;
        const v = b.sub(a);
        const len = v.length();
        const tan: draw.Point = if (len > 0) v.scale(1 / len) else .{ .x = 1, .y = 0 };
        return .{ .p = a.add(v.scale(t)), .t = tan };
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

/// An element's textLength: its characters [start, end) span `length`.
const LengthAdjust = struct {
    start: usize,
    end: usize,
    length: f32,
    glyphs: bool,
};

const Layout = struct {
    chars: []Char,
    glyphs: []const u16,
    /// Shaped advances (DIPs).
    advances: []const f32,
    offsets: []const draw.GlyphOffset,
    bbox: ?Rect,
};

fn isPathTag(t: @import("names.zig").Tag) bool {
    return switch (t) {
        .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => true,
        else => false,
    };
}

const Collector = struct {
    b: *Builder,
    chars: std.ArrayList(Char) = .empty,
    lists: std.ArrayList(PosLists) = .empty,
    /// The last kept character was a collapsible space (or we're at the start).
    after_space: bool = true,
    truncated: bool = false,
    paths: std.ArrayList(TextPath) = .empty,
    /// textLength ranges, innermost first.
    lengths: std.ArrayList(LengthAdjust) = .empty,
    current_path: ?u16 = null,
    path_start_pending: bool = false,

    fn add(c: *Collector, el: u32, s: *const Style, shift: Shift) build_mod.Error!void {
        const b = c.b;
        const start = c.chars.items.len;
        const list_index = c.lists.items.len;
        try c.lists.append(b.scratch, .{ .start = start, .end = start });
        var it = b.doc.children(el);
        while (it.next()) |child| {
            switch (b.doc.tag(child)) {
                .text_node => try c.text(b.doc.text(child), child, s, shift),
                .tspan, .a => {
                    if (!b.passesConditions(child)) continue; // systemLanguage and the like
                    const cs = try b.scratch.create(Style);
                    cs.* = try b.styler.compute(child, s);
                    if (!cs.display) continue;
                    try c.add(child, cs, shift.with(cs));
                },
                .textPath => {
                    if (c.current_path != null) {
                        b.reportOnce(.invalid_value, b.doc.location(child), "nested-textPath", "<textPath> inside another <textPath> is ignored (it must be a direct child of <text>)", .{});
                        continue;
                    }
                    const cs = try b.scratch.create(Style);
                    cs.* = try b.styler.compute(child, s);
                    if (!cs.display) continue;
                    const tp = try c.pathFor(child, cs);
                    // Without a path (reported) its text isn't drawn, and it takes no part in
                    // the layout: the text around it stays one chunk. As in resvg, white space
                    // collapses with its text in place, and only that white space remains.
                    if (tp.points.len == 0) {
                        const first_char = c.chars.items.len;
                        const first_list = c.lists.items.len;
                        try c.add(child, cs, shift.with(cs));
                        var keep = first_char;
                        for (c.chars.items[first_char..]) |ch| if (ch.cp == ' ') {
                            c.chars.items[keep] = ch;
                            keep += 1;
                        };
                        c.chars.items.len = keep;
                        for (c.lists.items[first_list..]) |*pl| pl.* = .{ .start = keep, .end = keep };
                        continue;
                    }
                    try c.paths.append(b.scratch, tp);
                    const saved = c.current_path;
                    c.current_path = @intCast(c.paths.items.len - 1);
                    c.path_start_pending = true;
                    try c.add(child, cs, shift.with(cs));
                    c.current_path = saved;
                    c.path_start_pending = false;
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
        try c.textLength(el, s, start, end);
        // Positioning attributes of this element (resolved with its own style); a textPath
        // has none.
        if (b.doc.tag(el) == .textPath) return;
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
    }

    fn textLength(c: *Collector, el: u32, s: *const Style, start: usize, end: usize) build_mod.Error!void {
        const b = c.b;
        const v = b.doc.attr(el, "textLength") orelse return;
        const l = attrs.parseLength(v) orelse {
            diag.report(b.diags, .invalid_value, b.doc.location(el), "invalid textLength=\"{s}\"; ignored", .{v});
            return;
        };
        if (l.value < 0) {
            diag.report(b.diags, .invalid_value, b.doc.location(el), "negative textLength=\"{s}\"; ignored", .{v});
            return;
        }
        const adjust = attrs.trim(b.doc.attr(el, "lengthAdjust") orelse "spacing");
        const glyphs = std.mem.eql(u8, adjust, "spacingAndGlyphs");
        if (!glyphs and !std.mem.eql(u8, adjust, "spacing"))
            diag.report(b.diags, .invalid_value, b.doc.location(el), "invalid lengthAdjust=\"{s}\"; using spacing", .{adjust});
        if (end > start) try c.lengths.append(b.scratch, .{ .start = start, .end = end, .length = b.length(l, .x, s), .glyphs = glyphs });
    }

    /// The geometry of a textPath: its `path` attribute (SVG 2) or the shape `href` refers
    /// to, in the text's user space (with the shape's transform), flattened. An invalid
    /// reference gives an empty path: its text isn't drawn (SVG 2 §11.8.1).
    fn pathFor(c: *Collector, el: u32, s: *const Style) build_mod.Error!TextPath {
        const b = c.b;
        b.pb.reset();
        var m: draw.Matrix = .identity;
        var from_attr = false;
        if (b.doc.attr(el, "path")) |d| {
            const r = attrs.parsePath(b.gpa, d, &b.pb, b.doc.limits.max_path_commands) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.LimitExceeded => return .{},
            };
            // Path data is used up to its first error, like a <path>; only a path attribute
            // that yields nothing falls back to href (SVG 2 §11.8.1).
            _ = r;
            from_attr = b.pb.verbs.items.len > 0;
            if (!from_attr) b.pb.reset();
        }
        if (!from_attr) {
            const target = b.doc.href(el) orelse {
                const v = b.doc.attr(el, "href") orelse "";
                diag.reportFallback(b.diags, .reference, b.doc.location(el), "<textPath> refers to '{s}', which doesn't exist", .{v}, "its text isn't drawn", .{});
                return .{};
            };
            if (!isPathTag(b.doc.tag(target))) {
                diag.reportFallback(b.diags, .reference, b.doc.location(el), "<textPath> refers to a <{s}>, not a shape", .{b.doc.localName(target)}, "its text isn't drawn", .{});
                return .{};
            }
            const ts = try b.styler.originalStyle(target);
            if (!try b.shapePath(target, ts)) return .{};
            m = b.transformAttr(target, ts);
        }
        if (b.doc.attr(el, "method")) |v| if (std.mem.eql(u8, attrs.trim(v), "stretch"))
            b.reportOnceText(el, "textPath-stretch", "textPath method=\"stretch\" is not supported; glyphs are placed as for align");

        // Flatten: lines as they are, curves in 24 steps each.
        var pts: std.ArrayList(draw.Point) = .empty;
        var jumps: std.ArrayList(bool) = .empty;
        const verbs = b.pb.verbs.items;
        const ps = b.pb.points.items;
        var pi: usize = 0;
        var cur: draw.Point = .{ .x = 0, .y = 0 };
        var start: draw.Point = cur;
        for (verbs) |v| switch (v) {
            .move => {
                cur = ps[pi];
                start = cur;
                pi += 1;
                try pts.append(b.scratch, m.apply(cur));
                try jumps.append(b.scratch, true);
            },
            .line => {
                cur = ps[pi];
                pi += 1;
                try pts.append(b.scratch, m.apply(cur));
                try jumps.append(b.scratch, false);
            },
            .quad, .cubic => {
                const n: usize = if (v == .quad) 2 else 3;
                const q = ps[pi..][0..n];
                const steps = 24;
                for (1..steps + 1) |k| {
                    const t = @as(f32, @floatFromInt(k)) / steps;
                    const p = if (v == .quad) draw.geometry.quadAt(cur, q[0], q[1], t) else draw.geometry.cubicAt(cur, q[0], q[1], q[2], t);
                    try pts.append(b.scratch, m.apply(p));
                    try jumps.append(b.scratch, false);
                }
                cur = q[n - 1];
                pi += n;
            },
            .close => {
                cur = start;
                try pts.append(b.scratch, m.apply(cur));
                try jumps.append(b.scratch, false);
            },
        };
        if (b.doc.attr(el, "side")) |v| if (std.mem.eql(u8, attrs.trim(v), "right")) {
            std.mem.reverse(draw.Point, pts.items);
            // After reversing, a jump marks the point before which the subpath started.
            const j = jumps.items;
            std.mem.reverse(bool, j);
            var k: usize = j.len;
            while (k > 1) : (k -= 1) j[k - 1] = j[k - 2];
            if (j.len > 0) j[0] = true;
        };
        const cum = try b.scratch.alloc(f32, pts.items.len);
        var total: f32 = 0;
        for (pts.items, 0..) |p, k| {
            if (k > 0 and !jumps.items[k]) total += p.sub(pts.items[k - 1]).length();
            cum[k] = total;
        }
        var start_offset: f32 = 0;
        if (b.doc.attr(el, "startOffset")) |v| {
            if (attrs.parseLength(v)) |l| {
                start_offset = if (l.unit == .percent) l.value / 100 * total else b.length(l, .other, s);
            } else diag.report(b.diags, .invalid_value, b.doc.location(el), "invalid startOffset=\"{s}\"; using 0", .{v});
        }
        return .{ .points = pts.items, .cum = cum, .jump = jumps.items, .length = total, .start_offset = start_offset };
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
            try c.chars.append(b.scratch, .{ .cp = cp, .style = s, .el = el, .shift = shift, .path = c.current_path, .path_start = c.path_start_pending });
            c.path_start_pending = false;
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

    // Vertical text: positions into the frame turned 90° clockwise (inline along its x).
    const vertical = root_style.vertical;
    if (vertical) for (chars) |*ch| {
        const gx = ch.x;
        const gdx = ch.dx;
        ch.x = ch.y;
        ch.y = if (gx) |v| -v else null;
        ch.dx = ch.dy;
        ch.dy = -gdx;
    };

    // Chunks: absolute positions and textPath edges start new ones (SVG 2 §11.8.3).
    {
        var chunk: u32 = 0;
        for (chars, 0..) |*ch, i| {
            const left_path = i > 0 and chars[i - 1].path != null and ch.path == null;
            if (i > 0 and (ch.x != null or (ch.y != null and ch.path == null) or ch.path_start or left_path)) chunk += 1;
            ch.chunk = chunk;
        }
    }
    // Bidi levels, each chunk a paragraph in the text's direction.
    {
        var cs: usize = 0;
        while (cs < chars.len) {
            var ce = cs + 1;
            while (ce < chars.len and chars[ce].chunk == chars[cs].chunk) ce += 1;
            try bidiLevels(b, chars[cs..ce], root_style.rtl);
            cs = ce;
        }
    }

    // Fonts and glyphs.
    var face_cache: std.AutoHashMapUnmanaged(usize, *font.Face) = .empty;
    for (chars) |*ch| {
        const st = ch.style;
        ch.upright = vertical and isUpright(ch.cp);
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
        // A variable font: the instance for the font properties and font-variation-settings.
        {
            var axes: [16]font.Fonts.Axis = undefined;
            const n = @min(st.font_variations.len, axes.len);
            for (st.font_variations[0..n], 0..) |v, k| axes[k] = .{ .tag = std.mem.readInt(u32, &v.tag, .little), .value = v.value };
            face = try b.fonts.variation(face, .{
                .weight = @floatFromInt(st.font_weight),
                .stretch = st.font_stretch,
                .style = st.font_style,
                .optical_size = st.font_size,
            }, axes[0..n]);
        }
        ch.face = face;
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
        // Optional ligatures go when letters are spaced apart (CSS Text 3 §8.2), which
        // letter-spacing doesn't do in cursive scripts.
        const cursive = for (run) |ch| {
            if (isCursive(ch.cp)) break true;
        } else false;
        const shaped = try font.shape(b.fonts, b.scratch, run[0].face, units.items, st.font_size, .{ .ligatures = st.letter_spacing == 0 or cursive, .kerning = st.kerning, .locale = st.lang, .rtl = run[0].level & 1 == 1, .sideways = run[0].upright, .small_caps = st.small_caps });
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

    // textLength: spacing spreads the difference over the gaps between clusters;
    // spacingAndGlyphs scales the clusters' advances (and their glyphs, when drawn).
    for (c.lengths.items) |la| {
        if (la.start >= chars.len) continue;
        const range = chars[la.start..@min(la.end, chars.len)];
        var advances_sum: f32 = 0;
        var spacing: f32 = 0;
        var n: usize = 0;
        for (range) |ch| if (ch.gn > 0 and !ch.sized) {
            advances_sum += ch.advance;
            spacing += ch.extra + letterSpacing(&ch) + (if (ch.cp == ' ') ch.style.word_spacing else 0);
            n += 1;
        };
        if (n == 0) continue;
        if (la.glyphs) {
            if (!(advances_sum > 0)) continue;
            const k = @max(la.length - spacing, 0) / advances_sum;
            if (!(k >= 0.001)) continue; // glyphs squeezed to nothing: left as they are
            for (range) |*ch| if (ch.gn > 0 and !ch.sized) {
                ch.advance *= k;
                ch.stretch *= k;
            };
        } else if (n > 1) {
            const gap = (la.length - advances_sum - spacing) / @as(f32, @floatFromInt(n - 1));
            var k: usize = 0;
            for (range) |*ch| if (ch.gn > 0 and !ch.sized) {
                k += 1;
                if (k < n) ch.extra += gap;
            };
        }
        for (range) |*ch| ch.sized = true;
    }

    // Positions and chunks. Along a textPath, x is the distance along the path and y the
    // offset across it; chunks are finished (anchored, and mapped onto their path) as they
    // close, so text after a textPath can continue from where the path text ended.
    // Each chunk is laid out in visual order (bidi reordering), dx/dy applying per character
    // as it's reached.
    const paths = c.paths.items;
    var x: f32 = 0;
    var y: f32 = 0;
    var before_path: draw.Point = .{ .x = 0, .y = 0 };
    var prev_end: ?draw.Point = null;
    var order: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    while (i < chars.len) {
        var e = i + 1;
        while (e < chars.len and chars[e].chunk == chars[i].chunk) e += 1;
        const first = &chars[i];
        if (i > 0 and chars[i - 1].path != null and first.path == null) {
            // Continue where the path text ended, or, if none of it was drawn, where the
            // text was before the textPath.
            const p = prev_end orelse before_path;
            x = p.x;
            y = p.y;
        }
        if (first.path_start) {
            before_path = .{ .x = x, .y = y };
            x = 0;
            paths[first.path.?].y0 = y;
        }
        if (first.x) |v| x = v;
        // On a path, x is a distance along it and only dy moves across it: absolute y is
        // ignored (SVG 2 §11.8.3).
        if (first.y) |v| if (first.path == null) {
            y = v;
        };
        const chunk = chars[i..e];
        // The anchor point: the chunk's start position, moved by its first dx.
        const anchor = x + chunk[0].dx;
        try visualOrder(b.scratch, chunk, &order);
        // The chunk is laid out in visual order, then each character moves by the dx and dy
        // accumulated up to it in logical order (SVG 2 §11.8.3, "apply dx and dy"; browsers
        // and resvg agree). px and py hold the shifts meanwhile.
        var sx: f32 = 0;
        var sy: f32 = 0;
        for (chunk) |*ch| {
            sx += ch.dx;
            sy += ch.dy;
            ch.px = sx;
            ch.py = sy;
        }
        for (order.items) |k| {
            const ch = &chunk[k];
            ch.px += x;
            ch.py += y + baselineShift(ch, root_style, vertical);
            // letter-spacing applies per cluster (typographic character unit).
            if (ch.gn > 0) x += ch.advance + letterSpacing(ch) + ch.extra;
            if (ch.cp == ' ') x += ch.style.word_spacing;
        }
        x += sx;
        y += sy;
        prev_end = finishChunk(chunk, paths, anchor);
        // Path text comes out in user space: back into the turned frame for vertical text.
        if (vertical and chunk[0].path != null) {
            for (chunk) |*ch| {
                const gx = ch.px;
                ch.px = ch.py;
                ch.py = -gx;
                if (ch.rotate) |ang| ch.rotate = ang - 90;
            }
            if (prev_end) |pe| prev_end = .{ .x = pe.y, .y = -pe.x };
        }
        i = e;
    }

    var box: ?Rect = null;
    for (chars) |ch| {
        if (ch.hidden) continue;
        const sc = ch.face.scale(ch.style.font_size);
        const asc = @as(f32, @floatFromInt(ch.face.metrics.ascent)) * sc;
        const desc = @as(f32, @floatFromInt(ch.face.metrics.descent)) * sc;
        box = Rect.unite(box, .{ .x = ch.px, .y = ch.py - asc, .w = ch.advance, .h = asc + desc });
    }
    if (vertical) if (box) |bx| {
        box = bx.transform(Matrix.rotate(90));
    };
    return .{ .chars = chars, .glyphs = glyphs.items, .advances = advances.items, .offsets = offsets.items, .bbox = box };
}

/// Applies text-anchor to a chunk (the anchor of its first character) and, for a chunk on a
/// textPath, maps it onto the path. Returns where path text ended (for text after it).
fn finishChunk(chunk: []Char, paths: []TextPath, anchor: f32) ?draw.Point {
    if (chunk.len == 0) return null;
    const first = chunk[0];
    // SVG 2 §11.10.1: the rendered text's start, middle or end goes on the anchor point (its
    // extent, as browsers measure it: dx can pull a later glyph before the first).
    var lo: f32 = std.math.inf(f32);
    var hi: f32 = -std.math.inf(f32);
    for (chunk) |ch| if (ch.gn > 0) {
        lo = @min(lo, ch.px);
        hi = @max(hi, ch.px + ch.advance);
    };
    if (!(hi >= lo)) {
        lo = anchor;
        hi = anchor;
    }
    const shift: f32 = switch (first.style.text_anchor) {
        .start => anchor - (if (first.style.rtl) hi else lo),
        .middle => anchor - (lo + hi) / 2,
        .end => anchor - (if (first.style.rtl) lo else hi),
    };
    for (chunk) |*ch| ch.px += shift;
    const pi = first.path orelse return null;
    const tp = &paths[pi];
    var end: ?draw.Point = null;
    for (chunk) |*ch| {
        // The glyph's midpoint goes on the path; across the path, dy and baseline shifts.
        const along = tp.start_offset + ch.px + ch.advance / 2;
        const off = ch.py - tp.y0;
        const at = tp.at(along) orelse {
            ch.hidden = true;
            continue;
        };
        const normal: draw.Point = .{ .x = -at.t.y, .y = at.t.x };
        const origin = at.p.sub(at.t.scale(ch.advance / 2)).add(normal.scale(off));
        ch.px = origin.x;
        ch.py = origin.y;
        const angle = std.math.radiansToDegrees(std.math.atan2(at.t.y, at.t.x));
        ch.rotate = angle + (ch.rotate orelse 0);
        if (ch.rotate.? == 0) ch.rotate = 1e-6; // keep path glyphs in runs of their own
        end = origin.add(at.t.scale(ch.advance));
    }
    return end;
}

/// letter-spacing after a cluster: none in cursive scripts, where it would break the joins
/// (CSS Text 3 §8.2.1, as browsers do).
fn letterSpacing(ch: *const Char) f32 {
    return if (isCursive(ch.cp)) 0 else ch.style.letter_spacing;
}

/// Characters of the cursive scripts CSS Text 3 names (§8.2.1) and their kin: Arabic, Syriac,
/// N'Ko, Mandaic, Mongolian, Phags-pa, Hanifi Rohingya, Adlam, Manichaean, Psalter Pahlavi,
/// Sogdian and Old Uyghur.
fn isCursive(cp: u21) bool {
    const ranges = [_][2]u21{
        .{ 0x0600, 0x06FF }, .{ 0x0700, 0x074F }, .{ 0x0750, 0x077F }, .{ 0x07C0, 0x07FF },
        .{ 0x0840, 0x085F }, .{ 0x0860, 0x086F }, .{ 0x0870, 0x08FF }, .{ 0x1800, 0x18AF },
        .{ 0xA840, 0xA87F }, .{ 0xFB50, 0xFDFF }, .{ 0xFE70, 0xFEFF }, .{ 0x10AC0, 0x10AFF },
        .{ 0x10B80, 0x10BAF }, .{ 0x10D00, 0x10D3F }, .{ 0x10EC0, 0x10EFF }, .{ 0x10F30, 0x10FAF },
        .{ 0x11660, 0x1167F }, .{ 0x1E900, 0x1E95F },
    };
    for (ranges) |r| if (cp >= r[0] and cp <= r[1]) return true;
    return false;
}

/// Whether `c` can be shaped in the same run as the run starting at `start`.
fn sameRun(start: Char, c: Char) bool {
    // (font-kerning: none switches `kern` off in every script, as browsers do; DirectWrite's
    // Arabic shaper applies it regardless.)
    // Shaping runs break where shaping's inputs change, and at chunks (an absolute x or y:
    // browsers don't kern across them). Relative positions (dx, dy, rotate) apply to the
    // shaped result, as browsers do, so "Te" keeps its kerning under dx.
    if (c.face != start.face or c.level != start.level or c.upright != start.upright) return false;
    if (c.chunk != start.chunk) return false;
    const a = start.style;
    const b = c.style;
    return a.font_size == b.font_size and (a.letter_spacing == 0) == (b.letter_spacing == 0) and
        a.kerning == b.kerning and a.small_caps == b.small_caps and std.mem.eql(u8, a.lang, b.lang);
}

/// Resolves the bidi levels of a chunk (one paragraph). Skipped (all 0) for left-to-right
/// text with no right-to-left characters.
fn bidiLevels(b: *Builder, chunk: []Char, rtl: bool) build_mod.Error!void {
    var needed = rtl;
    for (chunk) |ch| {
        if (isRtl(ch.cp) or ch.style.bidi_override) needed = true;
    }
    if (!needed) return;
    var units: std.ArrayList(u16) = .empty;
    const first_unit = try b.scratch.alloc(u32, chunk.len);
    for (chunk, 0..) |ch, k| {
        first_unit[k] = @intCast(units.items.len);
        if (ch.cp >= 0x10000) {
            const v = ch.cp - 0x10000;
            try units.appendSlice(b.scratch, &.{ @intCast(0xD800 + (v >> 10)), @intCast(0xDC00 + (v & 0x3FF)) });
        } else try units.append(b.scratch, @intCast(ch.cp));
    }
    const levels = try font.bidiLevels(b.fonts, b.scratch, units.items, rtl);
    const para: u8 = @intFromBool(rtl);
    for (chunk, 0..) |*ch, k| {
        ch.level = levels[first_unit[k]];
        // bidi-override: an embedding of the element's own direction, every character in it.
        if (ch.style.bidi_override) {
            const want_odd = ch.style.rtl;
            ch.level = if ((para & 1 == 1) == want_odd) para + 2 else para + 1;
        }
    }
}

/// The visual order of a chunk's characters (UAX #9 rule L2): from the highest level down to
/// the lowest odd one, every run at that level or above is reversed.
fn visualOrder(a: std.mem.Allocator, chunk: []const Char, out: *std.ArrayList(usize)) build_mod.Error!void {
    out.clearRetainingCapacity();
    for (0..chunk.len) |k| try out.append(a, k);
    var max: u8 = 0;
    var min_odd: u8 = 255;
    for (chunk) |ch| {
        max = @max(max, ch.level);
        if (ch.level & 1 == 1) min_odd = @min(min_odd, ch.level);
    }
    if (max == 0 or min_odd == 255) return;
    const o = out.items;
    var lvl = max;
    while (lvl >= min_odd) : (lvl -= 1) {
        var k: usize = 0;
        while (k < o.len) {
            if (chunk[o[k]].level < lvl) {
                k += 1;
                continue;
            }
            var j = k;
            while (j < o.len and chunk[o[j]].level >= lvl) j += 1;
            std.mem.reverse(usize, o[k..j]);
            k = j;
        }
        if (lvl == 0) break;
    }
}

/// Characters drawn upright in vertical text (Unicode Vertical_Orientation U or Tu, roughly):
/// CJK ideographs, kana, Hangul, Bopomofo, CJK symbols and punctuation, full-width forms,
/// emoji.
fn isUpright(cp: u21) bool {
    return (cp >= 0x1100 and cp <= 0x11FF) or (cp >= 0x2E80 and cp <= 0x2FFF) or
        (cp >= 0x3000 and cp <= 0x9FFF) or (cp >= 0xA960 and cp <= 0xA97F) or
        (cp >= 0xAC00 and cp <= 0xD7FF) or (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE10 and cp <= 0xFE1F) or (cp >= 0xFE30 and cp <= 0xFE4F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F000 and cp <= 0x1FAFF) or (cp >= 0x20000 and cp <= 0x3FFFF);
}

/// Strong right-to-left characters (Hebrew, Arabic, Syriac, Thaana, N'Ko and their forms).
fn isRtl(cp: u21) bool {
    return (cp >= 0x0590 and cp <= 0x08FF) or (cp >= 0xFB1D and cp <= 0xFDFF) or (cp >= 0xFE70 and cp <= 0xFEFF) or (cp >= 0x10800 and cp <= 0x10FFF) or (cp >= 0x1E800 and cp <= 0x1EFFF);
}

/// The vertical offset (y down) of a character's glyph from the text's position: the chosen
/// baseline is put on the position, then baseline-shift moves it.
fn baselineShift(ch: *const Char, text_style: *const Style, vertical: bool) f32 {
    const st = ch.style;
    const f = ch.face;
    const sc = f.scale(st.font_size);
    const asc = @as(f32, @floatFromInt(f.metrics.ascent)) * sc;
    const desc = @as(f32, @floatFromInt(f.metrics.descent)) * sc;
    const xh = @as(f32, @floatFromInt(f.metrics.x_height)) * sc;
    // alignment-baseline wins over dominant-baseline (resvg and browsers apply it on <text>
    // too, though SVG 1.1 lists only tspan and the like).
    var baseline = if (st.alignment_baseline != .auto) st.alignment_baseline else if (st.dominant_baseline != .auto) st.dominant_baseline else text_style.dominant_baseline;
    // Vertical text sits on the central baseline (CSS Writing Modes §4.2). DirectWrite's
    // sideways runs centre upright glyphs on it already.
    if (vertical and baseline == .auto) baseline = if (ch.upright) .alphabetic else .central;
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
    if (chars[i].hidden) return j;
    if (chars[i].rotate != null and chars[i].rotate.? != 0) return j;
    while (j < chars.len) : (j += 1) {
        const a = chars[j - 1];
        const c = chars[j];
        if (c.face != a.face or c.style != a.style or c.py != a.py or c.chunk != a.chunk or c.hidden or c.stretch != a.stretch or c.level != a.level or c.upright != a.upright) break;
        if (c.rotate != null and c.rotate.? != 0) break;
    }
    return j;
}

pub fn render(b: *Builder, el: u32, s: *const Style, m: Matrix) build_mod.Error!void {
    const lay = try layout(b, el, s);
    if (lay.chars.len == 0) return;
    // The frame glyphs are laid out in (turned for vertical text).
    const fm = if (s.vertical) m.pre(Matrix.rotate(90)) else m;
    // Underlines and overlines go under the text, line-through over it (CSS Text Decoration).
    try decorations(b, lay, el, s, m, fm, .under);
    const a = b.alloc();
    var i: usize = 0;
    while (i < lay.chars.len) {
        const j = runEnd(lay.chars, i);
        const run = lay.chars[i..j];
        i = j;
        const st = run[0].style;
        if (!st.visible or run[0].hidden) continue;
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
        // A right-to-left run is drawn from its right end, glyphs in logical order going left.
        const rtl = run[0].level & 1 == 1;
        var gi: usize = 0;
        for (run, 0..) |ch, k| {
            if (ch.gn == 0) continue;
            // Where the next cluster in this run starts (its left edge, or for right-to-left
            // text its right edge): the advances must reach it.
            var next: ?f32 = null;
            for (run[k + 1 ..]) |nx| if (nx.gn > 0) {
                next = if (rtl) nx.px + nx.advance else nx.px;
                break;
            };
            var x = if (rtl) ch.px + ch.advance else ch.px;
            for (0..ch.gn) |q| {
                const src = ch.g0 + q;
                glyph_ids[gi] = lay.glyphs[src];
                offsets[gi] = lay.offsets[src];
                // In user space, then into the run's space (scaled by its stretch).
                var adv = lay.advances[src] * ch.stretch;
                if (q + 1 == ch.gn) {
                    if (next) |np| adv = if (rtl) x - np else np - x;
                }
                advances[gi] = adv / ch.stretch;
                x += if (rtl) -adv else adv;
                gi += 1;
            }
        }
        var origin: draw.Point = .{ .x = run[0].px + if (rtl) run[0].advance else 0, .y = run[0].py };
        var tm = fm;
        const rotated = run[0].rotate != null and run[0].rotate.? != 0;
        if (rotated or run[0].stretch != 1) {
            // The glyphs' own space: rotated about, and stretched from, the left edge.
            tm = fm.pre(Matrix.translate(run[0].px, run[0].py));
            if (rotated) tm = tm.pre(Matrix.rotate(run[0].rotate.?));
            if (run[0].stretch != 1) tm = tm.pre(Matrix.scale(run[0].stretch, 1));
            origin = .{ .x = if (rtl) run[0].advance / run[0].stretch else 0, .y = 0 };
        }
        for (st.paint_order) |item| switch (item) {
            .fill => if (try b.paintFor(st.fill, st, lay.bbox, el, m)) |user_paint| {
                const paint = try b.localPaint(user_paint, m, tm);
                const face_index = try b.d.addFace(run[0].face.face);
                const ri = try b.d.addRun(.{ .face = face_index, .em_size = st.font_size, .origin = origin, .glyphs = glyph_ids, .advances = advances, .offsets = offsets, .rtl = rtl, .sideways = run[0].upright });
                const outline = switch (st.text_rendering) {
                    .auto => b.outline_text,
                    .outline => true,
                    .hinted => false,
                };
                try b.d.add(.{ .glyphs = .{ .run = ri, .paint = paint, .opacity = st.fill_opacity, .transform = tm, .outline = outline } });
            },
            .stroke => if (st.stroke != .none) {
                b.pb.reset();
                try font.outline(run[0].face.face, st.font_size, glyph_ids, advances, offsets, b.gpa, &b.pb, Matrix.translate(origin.x, origin.y), .{ .rtl = rtl, .sideways = run[0].upright });
                if (b.pb.verbs.items.len == 0) continue;
                const path = try b.pb.finish(a, .nonzero);
                const pi = try b.d.addPath(path);
                try b.strokePath(pi, path, st, lay.bbox, el, tm);
            },
            .markers => {},
        };
    }
    try decorations(b, lay, el, s, m, fm, .over);
}

fn hasDecorator(list: []const style_mod.Decorator, st: *const Style) bool {
    for (list) |d| if (d.style == st) return true;
    return false;
}

/// Draws text decorations: per character in its own position (so they follow dx/dy, rotate
/// and textPath), merged into one rectangle along straight stretches. Lines a <text>'s
/// ancestors declare are painted like the text; a tspan's like that tspan. Position and
/// thickness come from each character's font.
fn decorations(b: *Builder, lay: Layout, el: u32, s: *const Style, m: Matrix, fm: Matrix, layer: enum { under, over }) build_mod.Error!void {
    const outside = s.decorations.len - @intFromBool(s.text_decoration.any());
    var seen: std.ArrayList(style_mod.Decorator) = .empty;
    var first_index: std.ArrayList(usize) = .empty;
    for (lay.chars) |ch| for (ch.style.decorations, 0..) |d, k| {
        if (hasDecorator(seen.items, d.style)) continue;
        try seen.append(b.scratch, d);
        try first_index.append(b.scratch, k);
    };
    for (seen.items, first_index.items) |dec, k| {
        const paint_style: *const Style = if (k < outside) s else dec.style;
        const kinds: []const enum { under, over, through } = if (layer == .under) &.{ .under, .over } else &.{.through};
        for (kinds) |kind| {
            const on = switch (kind) {
                .under => dec.lines.underline,
                .over => dec.lines.overline,
                .through => dec.lines.line_through,
            };
            if (!on) continue;
            b.pb.reset();
            // A pending straight stretch: from x0 to x1 at baseline y (unrotated).
            var pending: ?struct { x0: f32, x1: f32, y: f32, top: f32, h: f32 } = null;
            for (lay.chars) |ch| {
                if (ch.hidden or ch.gn == 0 or !hasDecorator(ch.style.decorations, dec.style)) continue;
                const f = ch.face;
                const sc = f.scale(ch.style.font_size);
                const met = f.metrics;
                const pos: f32 = switch (kind) {
                    .under => @floatFromInt(met.underline_position),
                    .over => @floatFromInt(met.ascent),
                    .through => @floatFromInt(met.strikethrough_position),
                };
                const thick_units: f32 = @floatFromInt(if (kind == .through) met.strikethrough_thickness else met.underline_thickness);
                const h = @max(thick_units, 1) * sc;
                const top = -pos * sc - h / 2;
                var w = ch.advance + letterSpacing(&ch) + ch.extra;
                if (ch.cp == ' ') w += ch.style.word_spacing;
                const rotated = ch.rotate != null and ch.rotate.? != 0;
                if (!rotated) {
                    if (pending) |*p| {
                        if (p.y == ch.py and p.top == top and p.h == h) {
                            if (@abs(p.x1 - ch.px) < 0.01) {
                                p.x1 = ch.px + w;
                                continue;
                            }
                            // Right-to-left text: the next character is to the left.
                            if (@abs(ch.px + w - p.x0) < 0.01) {
                                p.x0 = ch.px;
                                continue;
                            }
                        }
                        try decorationRect(b, Matrix.translate(0, p.y), p.x0, p.x1 - p.x0, p.top, p.h);
                    }
                    pending = .{ .x0 = ch.px, .x1 = ch.px + w, .y = ch.py, .top = top, .h = h };
                } else {
                    if (pending) |p| try decorationRect(b, Matrix.translate(0, p.y), p.x0, p.x1 - p.x0, p.top, p.h);
                    pending = null;
                    try decorationRect(b, Matrix.translate(ch.px, ch.py).pre(Matrix.rotate(ch.rotate.?)), 0, w, top, h);
                }
            }
            if (pending) |p| try decorationRect(b, Matrix.translate(0, p.y), p.x0, p.x1 - p.x0, p.top, p.h);
            if (b.pb.verbs.items.len == 0 or !paint_style.visible) continue;
            const path = try b.pb.finish(b.alloc(), .nonzero);
            const pi = try b.d.addPath(path);
            for (paint_style.paint_order) |item| switch (item) {
                .fill => if (try b.paintFor(paint_style.fill, paint_style, lay.bbox, el, m)) |user_paint| {
                    const paint = try b.localPaint(user_paint, m, fm);
                    try b.d.add(.{ .fill = .{ .path = pi, .paint = paint, .opacity = paint_style.fill_opacity, .transform = fm } });
                },
                .stroke => if (paint_style.stroke != .none) try b.strokePath(pi, path, paint_style, lay.bbox, el, fm),
                .markers => {},
            };
        }
    }
}

fn decorationRect(b: *Builder, t: Matrix, x: f32, w: f32, top: f32, h: f32) build_mod.Error!void {
    const pts = [4]draw.Point{ .{ .x = x, .y = top }, .{ .x = x + w, .y = top }, .{ .x = x + w, .y = top + h }, .{ .x = x, .y = top + h } };
    try b.pb.moveTo(b.gpa, t.apply(pts[0]));
    for (pts[1..]) |p| try b.pb.lineTo(b.gpa, t.apply(p));
    try b.pb.close(b.gpa);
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
        if (ch.cp == ' ' or ch.gn == 0 or ch.hidden or !ch.style.visible) continue;
        var m = (if (s.vertical) Matrix.rotate(90) else Matrix.identity).pre(Matrix.translate(ch.px, ch.py));
        if (ch.rotate) |r| m = m.pre(Matrix.rotate(r));
        if (ch.stretch != 1) m = m.pre(Matrix.scale(ch.stretch, 1));
        const g = lay.glyphs[ch.g0..][0..ch.gn];
        const adv = lay.advances[ch.g0..][0..ch.gn];
        const off = lay.offsets[ch.g0..][0..ch.gn];
        const rtl = ch.level & 1 == 1;
        if (rtl) {
            var w: f32 = 0;
            for (adv) |v| w += v;
            m = m.pre(Matrix.translate(w, 0));
        }
        try font.outline(ch.face.face, ch.style.font_size, g, adv, off, b.gpa, &all, m, .{ .rtl = rtl, .sideways = ch.upright });
    }
    if (all.verbs.items.len == 0) return null;
    return try b.d.addPath(try all.finish(b.alloc(), s.clip_rule));
}

test "visual order reverses right-to-left runs, nested levels included" {
    const st: Style = .{};
    var chars: [6]Char = undefined;
    const levels = [_]u8{ 0, 1, 1, 2, 2, 0 }; // a, two RTL letters, two digits inside them, b
    for (&chars, levels) |*c, l| c.* = .{ .cp = 'x', .style = &st, .el = 0, .level = l };
    var order: std.ArrayList(usize) = .empty;
    defer order.deinit(std.testing.allocator);
    try visualOrder(std.testing.allocator, &chars, &order);
    // Level 2 is reversed, then levels >= 1 together: the digits keep their order.
    try std.testing.expectEqualSlices(usize, &.{ 0, 3, 4, 2, 1, 5 }, order.items);
}
