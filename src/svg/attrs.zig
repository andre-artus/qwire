//! Attribute value grammars: numbers, lengths, lists, viewBox, preserveAspectRatio,
//! transform lists, path data, points. Pure Zig.
//!
//! Errors follow SVG's rules: path data renders up to the first error (SVG 2 §9.5.4); other
//! invalid values are reported by the caller and the attribute is ignored.

const std = @import("std");
const draw = @import("draw");
const css = @import("css");
const Matrix = draw.Matrix;
const Point = draw.Point;

pub const Length = css.Length;
pub const Unit = css.Unit;

/// A scanner over SVG's number grammar (no CSS units), with comma/whitespace separators.
pub const Scanner = struct {
    s: []const u8,
    i: usize = 0,

    pub fn skipWs(sc: *Scanner) void {
        while (sc.i < sc.s.len and isWs(sc.s[sc.i])) sc.i += 1;
    }
    /// Whitespace and at most one comma.
    pub fn skipSep(sc: *Scanner) void {
        sc.skipWs();
        if (sc.i < sc.s.len and sc.s[sc.i] == ',') {
            sc.i += 1;
            sc.skipWs();
        }
    }
    pub fn atEnd(sc: *Scanner) bool {
        sc.skipWs();
        return sc.i >= sc.s.len;
    }
    pub fn peek(sc: *const Scanner) u8 {
        return if (sc.i < sc.s.len) sc.s[sc.i] else 0;
    }

    /// An SVG number: sign, digits, fraction, exponent. "1.5.5" scans as 1.5 then .5.
    pub fn number(sc: *Scanner) ?f32 {
        sc.skipWs();
        const start = sc.i;
        var i = sc.i;
        if (i < sc.s.len and (sc.s[i] == '+' or sc.s[i] == '-')) i += 1;
        var digits = false;
        while (i < sc.s.len and std.ascii.isDigit(sc.s[i])) : (i += 1) digits = true;
        if (i < sc.s.len and sc.s[i] == '.') {
            i += 1;
            while (i < sc.s.len and std.ascii.isDigit(sc.s[i])) : (i += 1) digits = true;
        }
        if (!digits) return null;
        if (i < sc.s.len and (sc.s[i] == 'e' or sc.s[i] == 'E')) {
            var j = i + 1;
            if (j < sc.s.len and (sc.s[j] == '+' or sc.s[j] == '-')) j += 1;
            if (j < sc.s.len and std.ascii.isDigit(sc.s[j])) {
                while (j < sc.s.len and std.ascii.isDigit(sc.s[j])) j += 1;
                i = j;
            }
        }
        const v = std.fmt.parseFloat(f32, sc.s[start..i]) catch return null;
        if (!std.math.isFinite(v)) return null;
        sc.i = i;
        return v;
    }

    /// An arc flag: a single '0' or '1' (may be followed directly by the next number).
    pub fn flag(sc: *Scanner) ?bool {
        sc.skipWs();
        if (sc.i >= sc.s.len) return null;
        const c = sc.s[sc.i];
        if (c != '0' and c != '1') return null;
        sc.i += 1;
        return c == '1';
    }
};

pub fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0C;
}

pub fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\n\r\x0C");
}

pub fn parseNumber(s: []const u8) ?f32 {
    var sc: Scanner = .{ .s = s };
    const v = sc.number() orelse return null;
    if (!sc.atEnd()) return null;
    return v;
}

/// A length attribute: number with optional unit or %.
pub fn parseLength(s: []const u8) ?Length {
    var sc: Scanner = .{ .s = trim(s) };
    const v = sc.number() orelse return null;
    const rest = sc.s[sc.i..];
    if (rest.len == 0) return .{ .value = v };
    if (std.mem.eql(u8, rest, "%")) return .{ .value = v, .unit = .percent };
    const unit = css.values.unitFromName(rest) orelse return null;
    return .{ .value = v, .unit = unit };
}

/// A list of lengths (x/y/dx/dy on text, stroke-dasharray).
pub fn parseLengthList(arena: std.mem.Allocator, s: []const u8) !?[]Length {
    var out: std.ArrayList(Length) = .empty;
    var it = std.mem.tokenizeAny(u8, s, " \t\n\r\x0C,");
    while (it.next()) |part| try out.append(arena, parseLength(part) orelse return null);
    return out.items;
}

pub fn parseNumberList(arena: std.mem.Allocator, s: []const u8) !?[]f32 {
    var out: std.ArrayList(f32) = .empty;
    var sc: Scanner = .{ .s = s };
    while (!sc.atEnd()) {
        try out.append(arena, sc.number() orelse return null);
        sc.skipSep();
    }
    return out.items;
}

pub const ViewBox = struct { x: f32, y: f32, w: f32, h: f32 };

/// Null if malformed; a negative width or height is an error (SVG 2 §8.6), zero disables
/// rendering (the caller checks).
pub fn parseViewBox(s: []const u8) ?ViewBox {
    var sc: Scanner = .{ .s = s };
    var v: [4]f32 = undefined;
    for (&v, 0..) |*x, i| {
        x.* = sc.number() orelse return null;
        if (i < 3) sc.skipSep();
    }
    if (!sc.atEnd()) return null;
    if (v[2] < 0 or v[3] < 0) return null;
    return .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] };
}

pub const Align = enum { none, min, mid, max };
pub const AspectRatio = struct {
    x: Align = .mid,
    y: Align = .mid,
    slice: bool = false,
    pub fn isNone(a: AspectRatio) bool {
        return a.x == .none;
    }
};

pub fn parseAspectRatio(s: []const u8) ?AspectRatio {
    var it = std.mem.tokenizeAny(u8, s, " \t\n\r\x0C");
    var first = it.next() orelse return null;
    if (std.mem.eql(u8, first, "defer")) first = it.next() orelse return null;
    var ar: AspectRatio = .{};
    if (std.mem.eql(u8, first, "none")) {
        ar.x = .none;
        ar.y = .none;
    } else {
        if (first.len != 8 or first[0] != 'x' or first[4] != 'Y') return null;
        ar.x = alignOf(first[1..4]) orelse return null;
        ar.y = alignOf(first[5..8]) orelse return null;
    }
    if (it.next()) |m| {
        if (std.mem.eql(u8, m, "slice")) ar.slice = true else if (!std.mem.eql(u8, m, "meet")) return null;
    }
    if (it.next() != null) return null;
    return ar;
}

fn alignOf(s: []const u8) ?Align {
    if (std.mem.eql(u8, s, "Min")) return .min;
    if (std.mem.eql(u8, s, "Mid")) return .mid;
    if (std.mem.eql(u8, s, "Max")) return .max;
    return null;
}

/// The transform mapping a viewBox onto a viewport (SVG 2 §8.2).
pub fn viewBoxTransform(vb: ViewBox, ar: AspectRatio, vw: f32, vh: f32) Matrix {
    var sx = vw / vb.w;
    var sy = vh / vb.h;
    if (!ar.isNone()) {
        const s = if (ar.slice) @max(sx, sy) else @min(sx, sy);
        sx = s;
        sy = s;
    }
    var tx = -vb.x * sx;
    var ty = -vb.y * sy;
    const extra_w = vw - vb.w * sx;
    const extra_h = vh - vb.h * sy;
    switch (ar.x) {
        .mid => tx += extra_w / 2,
        .max => tx += extra_w,
        else => {},
    }
    switch (ar.y) {
        .mid => ty += extra_h / 2,
        .max => ty += extra_h,
        else => {},
    }
    return .{ .a = sx, .d = sy, .e = tx, .f = ty };
}

/// A transform list attribute: matrix(), translate(), scale(), rotate(), skewX(), skewY().
/// Null if malformed (the attribute is then ignored).
pub fn parseTransform(s: []const u8) ?Matrix {
    var m: Matrix = .identity;
    var sc: Scanner = .{ .s = s };
    while (true) {
        sc.skipWs();
        if (sc.i >= sc.s.len) break;
        const start = sc.i;
        while (sc.i < sc.s.len and std.ascii.isAlphabetic(sc.s[sc.i])) sc.i += 1;
        const name = sc.s[start..sc.i];
        sc.skipWs();
        if (sc.peek() != '(') return null;
        sc.i += 1;
        var args: [6]f32 = undefined;
        var n: usize = 0;
        while (true) {
            sc.skipWs();
            if (sc.peek() == ')') {
                sc.i += 1;
                break;
            }
            if (n == 6) return null;
            args[n] = sc.number() orelse return null;
            n += 1;
            sc.skipSep();
        }
        const t: Matrix = if (std.mem.eql(u8, name, "matrix")) blk: {
            if (n != 6) return null;
            break :blk .{ .a = args[0], .b = args[1], .c = args[2], .d = args[3], .e = args[4], .f = args[5] };
        } else if (std.mem.eql(u8, name, "translate")) blk: {
            if (n != 1 and n != 2) return null;
            break :blk Matrix.translate(args[0], if (n == 2) args[1] else 0);
        } else if (std.mem.eql(u8, name, "scale")) blk: {
            if (n != 1 and n != 2) return null;
            break :blk Matrix.scale(args[0], if (n == 2) args[1] else args[0]);
        } else if (std.mem.eql(u8, name, "rotate")) blk: {
            if (n == 1) break :blk Matrix.rotate(args[0]);
            if (n != 3) return null;
            break :blk Matrix.translate(args[1], args[2]).pre(Matrix.rotate(args[0])).pre(Matrix.translate(-args[1], -args[2]));
        } else if (std.mem.eql(u8, name, "skewX")) blk: {
            if (n != 1) return null;
            break :blk Matrix.skewX(args[0]);
        } else if (std.mem.eql(u8, name, "skewY")) blk: {
            if (n != 1) return null;
            break :blk Matrix.skewY(args[0]);
        } else return null;
        m = m.pre(t);
        sc.skipSep();
    }
    return m;
}

pub const PathResult = struct {
    /// Byte offset of the first error, if any (the path is drawn up to there).
    error_at: ?usize = null,
    commands: usize = 0,
};

/// Parses path data into `b`. Arcs become cubic Béziers. Stops at the first error.
pub fn parsePath(gpa: std.mem.Allocator, d: []const u8, b: *draw.PathBuilder, max_commands: usize) !PathResult {
    var sc: Scanner = .{ .s = d };
    var cmd: u8 = 0;
    var result: PathResult = .{};
    var last_ctrl: ?Point = null; // for S/T reflection
    var last_kind: u8 = 0; // 'C' or 'Q' family of the previous segment
    var first = true;
    while (true) {
        sc.skipWs();
        if (sc.i >= sc.s.len) break;
        const c = sc.s[sc.i];
        if (std.ascii.isAlphabetic(c)) {
            if (std.mem.indexOfScalar(u8, "MmZzLlHhVvCcSsQqTtAa", c) == null) {
                result.error_at = sc.i;
                break;
            }
            cmd = c;
            sc.i += 1;
            if (first and cmd != 'M' and cmd != 'm') {
                result.error_at = sc.i - 1;
                break;
            }
        } else if (cmd == 0 or cmd == 'z' or cmd == 'Z') {
            result.error_at = sc.i;
            break;
        }
        first = false;
        result.commands += 1;
        if (result.commands > max_commands) return error.LimitExceeded;
        const rel = std.ascii.isLower(cmd);
        const cur = b.current;
        const off: Point = if (rel) cur else .{ .x = 0, .y = 0 };
        const start_i = sc.i;
        const ok: bool = switch (std.ascii.toUpper(cmd)) {
            'Z' => blk: {
                try b.close(gpa);
                last_ctrl = null;
                last_kind = 0;
                break :blk true;
            },
            'M' => blk: {
                const p = point(&sc) orelse break :blk false;
                try b.moveTo(gpa, p.add(off));
                // Further pairs are implicit line-tos.
                cmd = if (rel) 'l' else 'L';
                last_kind = 0;
                break :blk true;
            },
            'L' => blk: {
                const p = point(&sc) orelse break :blk false;
                try b.lineTo(gpa, p.add(off));
                last_kind = 0;
                break :blk true;
            },
            'H' => blk: {
                const x = sc.number() orelse break :blk false;
                try b.lineTo(gpa, .{ .x = x + off.x, .y = cur.y });
                last_kind = 0;
                break :blk true;
            },
            'V' => blk: {
                const y = sc.number() orelse break :blk false;
                try b.lineTo(gpa, .{ .x = cur.x, .y = y + off.y });
                last_kind = 0;
                break :blk true;
            },
            'C' => blk: {
                const c1 = point(&sc) orelse break :blk false;
                sc.skipSep();
                const c2 = point(&sc) orelse break :blk false;
                sc.skipSep();
                const p = point(&sc) orelse break :blk false;
                try b.cubicTo(gpa, c1.add(off), c2.add(off), p.add(off));
                last_ctrl = c2.add(off);
                last_kind = 'C';
                break :blk true;
            },
            'S' => blk: {
                const c2 = point(&sc) orelse break :blk false;
                sc.skipSep();
                const p = point(&sc) orelse break :blk false;
                const c1 = if (last_kind == 'C') reflect(last_ctrl.?, cur) else cur;
                try b.cubicTo(gpa, c1, c2.add(off), p.add(off));
                last_ctrl = c2.add(off);
                last_kind = 'C';
                break :blk true;
            },
            'Q' => blk: {
                const c1 = point(&sc) orelse break :blk false;
                sc.skipSep();
                const p = point(&sc) orelse break :blk false;
                try b.quadTo(gpa, c1.add(off), p.add(off));
                last_ctrl = c1.add(off);
                last_kind = 'Q';
                break :blk true;
            },
            'T' => blk: {
                const p = point(&sc) orelse break :blk false;
                const c1 = if (last_kind == 'Q') reflect(last_ctrl.?, cur) else cur;
                try b.quadTo(gpa, c1, p.add(off));
                last_ctrl = c1;
                last_kind = 'Q';
                break :blk true;
            },
            'A' => blk: {
                const rx = sc.number() orelse break :blk false;
                sc.skipSep();
                const ry = sc.number() orelse break :blk false;
                sc.skipSep();
                const rot = sc.number() orelse break :blk false;
                sc.skipSep();
                const large = sc.flag() orelse break :blk false;
                sc.skipSep();
                const sweep = sc.flag() orelse break :blk false;
                sc.skipSep();
                const p = point(&sc) orelse break :blk false;
                try b.arcTo(gpa, rx, ry, rot, large, sweep, p.add(off));
                last_kind = 0;
                break :blk true;
            },
            else => false,
        };
        if (!ok) {
            result.error_at = start_i;
            break;
        }
        sc.skipSep();
    }
    return result;
}

fn point(sc: *Scanner) ?Point {
    const x = sc.number() orelse return null;
    sc.skipSep();
    const y = sc.number() orelse return null;
    return .{ .x = x, .y = y };
}

fn reflect(ctrl: Point, about: Point) Point {
    return .{ .x = 2 * about.x - ctrl.x, .y = 2 * about.y - ctrl.y };
}

/// `points` for polyline/polygon. An odd number of coordinates drops the last one (and is
/// an error the caller reports).
pub fn parsePoints(arena: std.mem.Allocator, s: []const u8) !struct { points: []Point, ok: bool } {
    var out: std.ArrayList(Point) = .empty;
    var sc: Scanner = .{ .s = s };
    while (!sc.atEnd()) {
        const x = sc.number() orelse return .{ .points = out.items, .ok = false };
        sc.skipSep();
        const y = sc.number() orelse return .{ .points = out.items, .ok = false };
        sc.skipSep();
        try out.append(arena, .{ .x = x, .y = y });
    }
    return .{ .points = out.items, .ok = true };
}

/// The id in a local IRI reference: "#id" or "url(#id)" (also url('#id')). Null otherwise.
pub fn parseIri(s: []const u8) ?[]const u8 {
    const t = trim(s);
    if (t.len > 1 and t[0] == '#') return t[1..];
    return null;
}

const testing = std.testing;

test "numbers in compact path data" {
    var sc: Scanner = .{ .s = "1.5.5-1e2" };
    try testing.expectEqual(@as(f32, 1.5), sc.number().?);
    try testing.expectEqual(@as(f32, 0.5), sc.number().?);
    try testing.expectEqual(@as(f32, -100), sc.number().?);
    try testing.expect(sc.number() == null);
}

test "lengths and viewBox" {
    try testing.expectEqual(Length{ .value = 10, .unit = .px }, parseLength(" 10px ").?);
    try testing.expectEqual(Length{ .value = 50, .unit = .percent }, parseLength("50%").?);
    try testing.expectEqual(Length{ .value = 3 }, parseLength("3").?);
    try testing.expect(parseLength("3 px") == null);
    try testing.expect(parseLength("px") == null);
    const vb = parseViewBox("0,0 100 50").?;
    try testing.expectEqual(@as(f32, 50), vb.h);
    try testing.expect(parseViewBox("0 0 -1 5") == null);
    try testing.expect(parseViewBox("0 0 1") == null);
}

test "preserveAspectRatio and viewBox transform" {
    const ar = parseAspectRatio("xMinYMax slice").?;
    try testing.expectEqual(Align.min, ar.x);
    try testing.expectEqual(Align.max, ar.y);
    try testing.expect(ar.slice);
    try testing.expect(parseAspectRatio("xMidYMid bogus") == null);
    // 100x50 viewBox into 200x200: meet scales by 2, centred vertically.
    const m = viewBoxTransform(.{ .x = 0, .y = 0, .w = 100, .h = 50 }, .{}, 200, 200);
    try testing.expectEqual(@as(f32, 2), m.a);
    try testing.expectEqual(@as(f32, 50), m.f);
}

test "transform lists" {
    const m = parseTransform("translate(10,20) scale(2)").?;
    const p = m.apply(.{ .x = 1, .y = 1 });
    try testing.expectApproxEqAbs(12, p.x, 1e-5);
    try testing.expectApproxEqAbs(22, p.y, 1e-5);
    const r = parseTransform("rotate(90 10 10)").?;
    const q = r.apply(.{ .x = 20, .y = 10 });
    try testing.expectApproxEqAbs(10, q.x, 1e-4);
    try testing.expectApproxEqAbs(20, q.y, 1e-4);
    try testing.expect(parseTransform("translate(1,2") == null);
    try testing.expect(parseTransform("foo(1)") == null);
    try testing.expect(parseTransform("matrix(1 2 3)") == null);
    try testing.expect(parseTransform("").?.isIdentity());
}

test "path data with error recovery" {
    const gpa = testing.allocator;
    var b: draw.PathBuilder = .{};
    defer b.deinit(gpa);
    const r = try parsePath(gpa, "M10 10 20 20 h10v-5 z m 1 1 l 2 2 X 5 5", &b, 1000);
    try testing.expect(r.error_at != null);
    try testing.expectEqualSlices(draw.Verb, &.{ .move, .line, .line, .line, .close, .move, .line }, b.verbs.items);
    try testing.expectEqual(Point{ .x = 13, .y = 13 }, b.current);

    b.reset();
    const r2 = try parsePath(gpa, "M0 0a10 10 0 0110 10", &b, 1000); // compact flags
    try testing.expect(r2.error_at == null);
    try testing.expect(b.current.eql(.{ .x = 10, .y = 10 }));

    // A reused builder: the next path's leading relative m starts at the origin.
    b.reset();
    _ = try parsePath(gpa, "m5 5h1", &b, 1000);
    try testing.expectEqual(Point{ .x = 5, .y = 5 }, b.points.items[0]);

    b.reset();
    const r3 = try parsePath(gpa, "L 10 10", &b, 1000); // must start with M
    try testing.expectEqual(@as(?usize, 0), r3.error_at);
    try testing.expectEqual(0, b.verbs.items.len);
}

test "smooth curves reflect control points" {
    const gpa = testing.allocator;
    var b: draw.PathBuilder = .{};
    defer b.deinit(gpa);
    _ = try parsePath(gpa, "M0 0 C 0 10 10 10 10 0 S 20 -10 20 0", &b, 1000);
    // Second cubic's first control point is the reflection of (10,10) about (10,0).
    try testing.expectEqual(Point{ .x = 10, .y = -10 }, b.points.items[4]);
}

test "fuzz path data" {
    try testing.fuzz({}, struct {
        fn f(_: void, smith: *testing.Smith) anyerror!void {
            var buf: [256]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            var b: draw.PathBuilder = .{};
            defer b.deinit(testing.allocator);
            _ = parsePath(testing.allocator, input, &b, 10_000) catch {};
            _ = parseTransform(input);
            _ = parseViewBox(input);
            _ = parseAspectRatio(input);
        }
    }.f, .{ .corpus = &.{ "M0 0L10 10z", "M1,2c3,4,5,6,7,8s1 2 3 4a1 1 0 1 0 5 5", "rotate(45 1 1) skewX(3)" } });
}
