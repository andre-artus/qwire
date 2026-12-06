//! Points, matrices, rectangles and path data: plain Zig, no Windows types.

const std = @import("std");

pub const Point = struct {
    x: f32,
    y: f32,

    pub fn add(a: Point, b: Point) Point {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
    pub fn sub(a: Point, b: Point) Point {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
    pub fn scale(a: Point, k: f32) Point {
        return .{ .x = a.x * k, .y = a.y * k };
    }
    pub fn length(a: Point) f32 {
        return @sqrt(a.x * a.x + a.y * a.y);
    }
    pub fn eql(a: Point, b: Point) bool {
        return a.x == b.x and a.y == b.y;
    }
};

/// An affine transform in SVG's notation: x' = a·x + c·y + e, y' = b·x + d·y + f.
/// (Direct2D's m11, m12, m21, m22, dx, dy are a, b, c, d, e, f.)
pub const Matrix = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    e: f32 = 0,
    f: f32 = 0,

    pub const identity: Matrix = .{};

    pub fn translate(x: f32, y: f32) Matrix {
        return .{ .e = x, .f = y };
    }
    pub fn scale(x: f32, y: f32) Matrix {
        return .{ .a = x, .d = y };
    }
    pub fn rotate(degrees: f32) Matrix {
        const r = std.math.degreesToRadians(degrees);
        const cs = @cos(r);
        const sn = @sin(r);
        return .{ .a = cs, .b = sn, .c = -sn, .d = cs };
    }
    pub fn skewX(degrees: f32) Matrix {
        return .{ .c = @tan(std.math.degreesToRadians(degrees)) };
    }
    pub fn skewY(degrees: f32) Matrix {
        return .{ .b = @tan(std.math.degreesToRadians(degrees)) };
    }

    /// `self` applied first, then `then`. (SVG's `transform="A B"` is `B.then(A)`... use
    /// `pre` for the SVG order.)
    pub fn then(self: Matrix, next: Matrix) Matrix {
        return .{
            .a = self.a * next.a + self.b * next.c,
            .b = self.a * next.b + self.b * next.d,
            .c = self.c * next.a + self.d * next.c,
            .d = self.c * next.b + self.d * next.d,
            .e = self.e * next.a + self.f * next.c + next.e,
            .f = self.e * next.b + self.f * next.d + next.f,
        };
    }

    /// `inner` applied first, then `self`: the order of nested SVG transforms, where
    /// `parent.pre(child)` maps child coordinates to the parent's.
    pub fn pre(self: Matrix, inner: Matrix) Matrix {
        return inner.then(self);
    }

    pub fn apply(m: Matrix, p: Point) Point {
        return .{ .x = m.a * p.x + m.c * p.y + m.e, .y = m.b * p.x + m.d * p.y + m.f };
    }
    pub fn applyVector(m: Matrix, p: Point) Point {
        return .{ .x = m.a * p.x + m.c * p.y, .y = m.b * p.x + m.d * p.y };
    }
    pub fn determinant(m: Matrix) f32 {
        return m.a * m.d - m.b * m.c;
    }
    pub fn invert(m: Matrix) ?Matrix {
        const det = m.determinant();
        if (det == 0 or !std.math.isFinite(det)) return null;
        const k = 1 / det;
        return .{
            .a = m.d * k,
            .b = -m.b * k,
            .c = -m.c * k,
            .d = m.a * k,
            .e = (m.c * m.f - m.d * m.e) * k,
            .f = (m.b * m.e - m.a * m.f) * k,
        };
    }
    pub fn isIdentity(m: Matrix) bool {
        return std.meta.eql(m, identity);
    }
    pub fn isFinite(m: Matrix) bool {
        inline for (.{ m.a, m.b, m.c, m.d, m.e, m.f }) |v| if (!std.math.isFinite(v)) return false;
        return true;
    }
    /// The scale factor for lengths that aren't axis-aligned (SVG's normalized diagonal).
    pub fn meanScale(m: Matrix) f32 {
        return @sqrt(@abs(m.determinant()));
    }
};

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn right(r: Rect) f32 {
        return r.x + r.w;
    }
    pub fn bottom(r: Rect) f32 {
        return r.y + r.h;
    }
    pub fn isEmpty(r: Rect) bool {
        return !(r.w > 0 and r.h > 0);
    }
    pub fn unite(a: ?Rect, b: Rect) Rect {
        const r = a orelse return b;
        const x0 = @min(r.x, b.x);
        const y0 = @min(r.y, b.y);
        return .{ .x = x0, .y = y0, .w = @max(r.right(), b.right()) - x0, .h = @max(r.bottom(), b.bottom()) - y0 };
    }
    /// The bounding box of this rectangle transformed by `m`.
    pub fn transform(r: Rect, m: Matrix) Rect {
        const pts = [_]Point{
            m.apply(.{ .x = r.x, .y = r.y }),
            m.apply(.{ .x = r.right(), .y = r.y }),
            m.apply(.{ .x = r.x, .y = r.bottom() }),
            m.apply(.{ .x = r.right(), .y = r.bottom() }),
        };
        var x0 = pts[0].x;
        var y0 = pts[0].y;
        var x1 = x0;
        var y1 = y0;
        for (pts[1..]) |p| {
            x0 = @min(x0, p.x);
            y0 = @min(y0, p.y);
            x1 = @max(x1, p.x);
            y1 = @max(y1, p.y);
        }
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }
};

pub const Verb = enum(u8) { move, line, quad, cubic, close };

pub const FillRule = enum(u8) { nonzero, evenodd };

/// Path data: verbs with their points (move/line: 1, quad: 2, cubic: 3, close: 0).
/// Every figure starts with `move`.
pub const Path = struct {
    verbs: []const Verb,
    points: []const Point,
    rule: FillRule = .nonzero,

    pub fn isEmpty(p: Path) bool {
        return p.verbs.len == 0;
    }

    /// The exact bounding box of the geometry (curve extrema, not control points), or null for
    /// an empty path.
    pub fn bounds(p: Path) ?Rect {
        var b: Bounds = .{};
        var pi: usize = 0;
        var cur: Point = .{ .x = 0, .y = 0 };
        for (p.verbs) |v| switch (v) {
            .move, .line => {
                cur = p.points[pi];
                b.add(cur);
                pi += 1;
            },
            .quad => {
                const c = p.points[pi];
                const e = p.points[pi + 1];
                b.add(e);
                // Extremum where the derivative is zero: t = (p0 - p1) / (p0 - 2p1 + p2).
                inline for (.{ "x", "y" }) |axis| {
                    const den = @field(cur, axis) - 2 * @field(c, axis) + @field(e, axis);
                    if (den != 0) {
                        const t = (@field(cur, axis) - @field(c, axis)) / den;
                        if (t > 0 and t < 1) b.add(quadAt(cur, c, e, t));
                    }
                }
                cur = e;
                pi += 2;
            },
            .cubic => {
                const c1 = p.points[pi];
                const c2 = p.points[pi + 1];
                const e = p.points[pi + 2];
                b.add(e);
                inline for (.{ "x", "y" }) |axis| {
                    const p0 = @field(cur, axis);
                    const p1 = @field(c1, axis);
                    const p2 = @field(c2, axis);
                    const p3 = @field(e, axis);
                    // Derivative coefficients: a t² + b t + c.
                    const qa = -p0 + 3 * p1 - 3 * p2 + p3;
                    const qb = 2 * (p0 - 2 * p1 + p2);
                    const qc = p1 - p0;
                    var roots: [2]f32 = undefined;
                    for (solveQuadratic(qa, qb, qc, &roots)) |t| {
                        if (t > 0 and t < 1) b.add(cubicAt(cur, c1, c2, e, t));
                    }
                }
                cur = e;
                pi += 3;
            },
            .close => {},
        };
        return b.rect();
    }
};

const Bounds = struct {
    x0: f32 = std.math.inf(f32),
    y0: f32 = std.math.inf(f32),
    x1: f32 = -std.math.inf(f32),
    y1: f32 = -std.math.inf(f32),
    fn add(b: *Bounds, p: Point) void {
        b.x0 = @min(b.x0, p.x);
        b.y0 = @min(b.y0, p.y);
        b.x1 = @max(b.x1, p.x);
        b.y1 = @max(b.y1, p.y);
    }
    fn rect(b: Bounds) ?Rect {
        if (b.x0 > b.x1) return null;
        return .{ .x = b.x0, .y = b.y0, .w = b.x1 - b.x0, .h = b.y1 - b.y0 };
    }
};

pub fn quadAt(p0: Point, p1: Point, p2: Point, t: f32) Point {
    const u = 1 - t;
    return .{
        .x = u * u * p0.x + 2 * u * t * p1.x + t * t * p2.x,
        .y = u * u * p0.y + 2 * u * t * p1.y + t * t * p2.y,
    };
}

pub fn cubicAt(p0: Point, p1: Point, p2: Point, p3: Point, t: f32) Point {
    const u = 1 - t;
    const a = u * u * u;
    const b = 3 * u * u * t;
    const c = 3 * u * t * t;
    const d = t * t * t;
    return .{
        .x = a * p0.x + b * p1.x + c * p2.x + d * p3.x,
        .y = a * p0.y + b * p1.y + c * p2.y + d * p3.y,
    };
}

fn solveQuadratic(a: f32, b: f32, c: f32, out: *[2]f32) []const f32 {
    if (@abs(a) < 1e-12) {
        if (@abs(b) < 1e-12) return out[0..0];
        out[0] = -c / b;
        return out[0..1];
    }
    const disc = b * b - 4 * a * c;
    if (disc < 0) return out[0..0];
    const s = @sqrt(disc);
    out[0] = (-b + s) / (2 * a);
    out[1] = (-b - s) / (2 * a);
    return out[0..2];
}

/// Builds `Path`s; the slices are allocated in `gpa` (normally an arena).
pub const PathBuilder = struct {
    verbs: std.ArrayList(Verb) = .empty,
    points: std.ArrayList(Point) = .empty,
    /// The start of the current figure (where `close` returns to), and the current point.
    start: Point = .{ .x = 0, .y = 0 },
    current: Point = .{ .x = 0, .y = 0 },
    open: bool = false,

    pub fn deinit(self: *PathBuilder, gpa: std.mem.Allocator) void {
        self.verbs.deinit(gpa);
        self.points.deinit(gpa);
    }
    pub fn reset(self: *PathBuilder) void {
        self.verbs.clearRetainingCapacity();
        self.points.clearRetainingCapacity();
        // A new path starts at the origin: its first `m` is absolute even though relative.
        self.start = .{ .x = 0, .y = 0 };
        self.current = .{ .x = 0, .y = 0 };
        self.open = false;
    }

    pub fn moveTo(self: *PathBuilder, gpa: std.mem.Allocator, p: Point) !void {
        try self.verbs.append(gpa, .move);
        try self.points.append(gpa, p);
        self.start = p;
        self.current = p;
        self.open = true;
    }
    /// A segment command with no current figure starts one at the current point (SVG: after
    /// `z`, the next segment starts where the figure started).
    fn ensureFigure(self: *PathBuilder, gpa: std.mem.Allocator) !void {
        if (!self.open) try self.moveTo(gpa, self.current);
    }
    pub fn lineTo(self: *PathBuilder, gpa: std.mem.Allocator, p: Point) !void {
        try self.ensureFigure(gpa);
        try self.verbs.append(gpa, .line);
        try self.points.append(gpa, p);
        self.current = p;
    }
    pub fn quadTo(self: *PathBuilder, gpa: std.mem.Allocator, c: Point, p: Point) !void {
        try self.ensureFigure(gpa);
        try self.verbs.append(gpa, .quad);
        try self.points.appendSlice(gpa, &.{ c, p });
        self.current = p;
    }
    pub fn cubicTo(self: *PathBuilder, gpa: std.mem.Allocator, c1: Point, c2: Point, p: Point) !void {
        try self.ensureFigure(gpa);
        try self.verbs.append(gpa, .cubic);
        try self.points.appendSlice(gpa, &.{ c1, c2, p });
        self.current = p;
    }
    pub fn close(self: *PathBuilder, gpa: std.mem.Allocator) !void {
        if (!self.open) return;
        try self.verbs.append(gpa, .close);
        self.current = self.start;
        self.open = false;
    }

    /// SVG's elliptical arc (endpoint parameterization, SVG 2 §9.5 and Appendix B.2) as up to
    /// four cubic Béziers.
    pub fn arcTo(self: *PathBuilder, gpa: std.mem.Allocator, rx_in: f32, ry_in: f32, x_rotation: f32, large_arc: bool, sweep: bool, p: Point) !void {
        const p0 = self.current;
        if (p0.eql(p)) return; // B.2.5: identical endpoints draw nothing
        var rx = @abs(rx_in);
        var ry = @abs(ry_in);
        if (rx == 0 or ry == 0) return self.lineTo(gpa, p);

        const phi = std.math.degreesToRadians(@mod(x_rotation, 360));
        const cos_phi: f32 = @cos(phi);
        const sin_phi: f32 = @sin(phi);
        const cos_phi64: f64 = cos_phi;
        const sin_phi64: f64 = sin_phi;
        // Step 1: (x1', y1') — compute in f64 to avoid f32 underflow/overflow on extreme radii.
        const dx2: f64 = (@as(f64, p0.x) - @as(f64, p.x)) / 2.0;
        const dy2: f64 = (@as(f64, p0.y) - @as(f64, p.y)) / 2.0;
        const x1p: f64 = cos_phi64 * dx2 + sin_phi64 * dy2;
        const y1p: f64 = -sin_phi64 * dx2 + cos_phi64 * dy2;
        var rx64: f64 = rx;
        var ry64: f64 = ry;
        // Correct out-of-range radii (B.2.5 step 3).
        const lambda = (x1p * x1p) / (rx64 * rx64) + (y1p * y1p) / (ry64 * ry64);
        if (!std.math.isFinite(lambda)) return self.lineTo(gpa, p);
        if (lambda > 1.0) {
            const s = @sqrt(lambda);
            rx64 *= s;
            ry64 *= s;
        }
        // Step 2: centre (cx', cy').
        const rx2 = rx64 * rx64;
        const ry2 = ry64 * ry64;
        const x1p2 = x1p * x1p;
        const y1p2 = y1p * y1p;
        const num = rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2;
        const den = rx2 * y1p2 + ry2 * x1p2;
        var coef: f64 = if (den == 0 or !std.math.isFinite(num / den)) 0 else @sqrt(@max(0.0, num / den));
        if (large_arc == sweep) coef = -coef;
        const cxp = coef * (rx64 * y1p / ry64);
        const cyp = coef * -(ry64 * x1p / rx64);
        // Step 3: centre (cx, cy).
        const cx: f32 = @floatCast(cos_phi64 * cxp - sin_phi64 * cyp + (@as(f64, p0.x) + @as(f64, p.x)) / 2.0);
        const cy: f32 = @floatCast(sin_phi64 * cxp + cos_phi64 * cyp + (@as(f64, p0.y) + @as(f64, p.y)) / 2.0);
        // Step 4: angles.
        const ux: f32 = @floatCast((x1p - cxp) / rx64);
        const uy: f32 = @floatCast((y1p - cyp) / ry64);
        const vx: f32 = @floatCast((-x1p - cxp) / rx64);
        const vy: f32 = @floatCast((-y1p - cyp) / ry64);
        const theta1 = vectorAngle(1, 0, ux, uy);
        var dtheta = vectorAngle(ux, uy, vx, vy);
        if (!std.math.isFinite(theta1) or !std.math.isFinite(dtheta)) return self.lineTo(gpa, p);
        if (!sweep and dtheta > 0) dtheta -= 2 * std.math.pi;
        if (sweep and dtheta < 0) dtheta += 2 * std.math.pi;
        rx = @floatCast(rx64);
        ry = @floatCast(ry64);
        if (!std.math.isFinite(rx) or !std.math.isFinite(ry) or !std.math.isFinite(cx) or !std.math.isFinite(cy)) {
            return self.lineTo(gpa, p);
        }

        const segments: usize = @intFromFloat(@max(1, @min(16, @ceil(@abs(dtheta) / (@as(f32, std.math.pi) / 2) - 0.001))));
        const delta = dtheta / @as(f32, @floatFromInt(segments));
        const k = 4.0 / 3.0 * @tan(delta / 4);
        var t = theta1;
        for (0..segments) |i| {
            const c0 = @cos(t);
            const s0 = @sin(t);
            const t1 = t + delta;
            const c1 = @cos(t1);
            const s1 = @sin(t1);
            const e1 = Point{ .x = c0 - k * s0, .y = s0 + k * c0 };
            const e2 = Point{ .x = c1 + k * s1, .y = s1 - k * c1 };
            const e3 = Point{ .x = c1, .y = s1 };
            const map = struct {
                fn f(q: Point, rx_: f32, ry_: f32, cp: f32, sp: f32, cx_: f32, cy_: f32) Point {
                    const x = q.x * rx_;
                    const y = q.y * ry_;
                    return .{ .x = cp * x - sp * y + cx_, .y = sp * x + cp * y + cy_ };
                }
            }.f;
            // Land exactly on the endpoint to avoid drift.
            const end = if (i + 1 == segments) p else map(e3, rx, ry, cos_phi, sin_phi, cx, cy);
            try self.cubicTo(gpa, map(e1, rx, ry, cos_phi, sin_phi, cx, cy), map(e2, rx, ry, cos_phi, sin_phi, cx, cy), end);
            t = t1;
        }
    }

    /// The path built so far, with copies of the data in `gpa`.
    pub fn finish(self: *PathBuilder, gpa: std.mem.Allocator, rule: FillRule) !Path {
        return .{
            .verbs = try gpa.dupe(Verb, self.verbs.items),
            .points = try gpa.dupe(Point, self.points.items),
            .rule = rule,
        };
    }
};

fn vectorAngle(ux: f32, uy: f32, vx: f32, vy: f32) f32 {
    const dot = ux * vx + uy * vy;
    const len = @sqrt(ux * ux + uy * uy) * @sqrt(vx * vx + vy * vy);
    var a = std.math.acos(std.math.clamp(dot / len, -1, 1));
    if (ux * vy - uy * vx < 0) a = -a;
    return a;
}

const testing = std.testing;

/// How content of one size is placed in a target rectangle (CSS object-fit; SVG
/// preserveAspectRatio with xMidYMid).
pub const Fit = enum {
    /// Scaled uniformly to fit inside, centred (letterboxed): `meet`.
    contain,
    /// Scaled uniformly to cover the target, centred; the overflow is the caller's to clip:
    /// `slice`.
    cover,
    /// Scaled to the target's width and height separately: `none`.
    stretch,
    /// Unscaled, centred.
    center,
};

/// The transform that places content of `src_w` × `src_h` (for a Drawing: its `width` ×
/// `height`) into `dst` with `fit`. Empty sizes give a transform that scales to nothing.
pub fn fitTransform(src_w: f32, src_h: f32, dst: Rect, fit: Fit) Matrix {
    if (!(src_w > 0 and src_h > 0)) return .{ .a = 0, .d = 0, .e = dst.x, .f = dst.y };
    var sx = dst.w / src_w;
    var sy = dst.h / src_h;
    switch (fit) {
        .contain => sx = @min(sx, sy),
        .cover => sx = @max(sx, sy),
        .stretch => {},
        .center => sx = 1,
    }
    if (fit != .stretch) sy = sx;
    return .{
        .a = sx,
        .d = sy,
        .e = dst.x + (dst.w - src_w * sx) / 2,
        .f = dst.y + (dst.h - src_h * sy) / 2,
    };
}

test "fitTransform contains, covers, stretches and centres" {
    const dst: Rect = .{ .x = 10, .y = 20, .w = 200, .h = 100 };
    const c = fitTransform(50, 50, dst, .contain);
    try std.testing.expectEqual(@as(f32, 2), c.a);
    try std.testing.expectEqual(@as(f32, 60), c.e); // 10 + (200 - 100) / 2
    try std.testing.expectEqual(@as(f32, 20), c.f);
    const v = fitTransform(50, 50, dst, .cover);
    try std.testing.expectEqual(@as(f32, 4), v.d);
    try std.testing.expectEqual(@as(f32, -30), v.f); // 20 + (100 - 200) / 2
    const s = fitTransform(50, 50, dst, .stretch);
    try std.testing.expectEqual(@as(f32, 4), s.a);
    try std.testing.expectEqual(@as(f32, 2), s.d);
    const n = fitTransform(50, 50, dst, .center);
    try std.testing.expectEqual(@as(f32, 1), n.a);
    try std.testing.expectEqual(@as(f32, 85), n.e);
    try std.testing.expectEqual(@as(f32, 0), fitTransform(0, 10, dst, .contain).a);
}

test "matrix composition and inverse" {
    const m = Matrix.translate(10, 0).pre(Matrix.scale(2, 2)); // scale, then translate
    const p = m.apply(.{ .x = 1, .y = 1 });
    try testing.expectApproxEqAbs(12, p.x, 1e-5);
    try testing.expectApproxEqAbs(2, p.y, 1e-5);
    const inv = m.invert().?;
    const q = inv.apply(p);
    try testing.expectApproxEqAbs(1, q.x, 1e-5);
    try testing.expectApproxEqAbs(1, q.y, 1e-5);
    try testing.expect(Matrix.scale(0, 1).invert() == null);
}

test "cubic bounds use extrema" {
    const gpa = testing.allocator;
    var b: PathBuilder = .{};
    defer b.deinit(gpa);
    try b.moveTo(gpa, .{ .x = 0, .y = 0 });
    try b.cubicTo(gpa, .{ .x = 0, .y = 100 }, .{ .x = 100, .y = 100 }, .{ .x = 100, .y = 0 });
    const r = (Path{ .verbs = b.verbs.items, .points = b.points.items }).bounds().?;
    try testing.expectApproxEqAbs(0, r.y, 1e-4);
    try testing.expectApproxEqAbs(75, r.h, 1e-3); // peak of the curve, not the control points
    try testing.expectApproxEqAbs(100, r.w, 1e-4);
}

test "half-circle arc ends on the endpoint, passes the top" {
    const gpa = testing.allocator;
    var b: PathBuilder = .{};
    defer b.deinit(gpa);
    try b.moveTo(gpa, .{ .x = 0, .y = 0 });
    try b.arcTo(gpa, 50, 50, 0, false, true, .{ .x = 100, .y = 0 });
    try testing.expect(b.current.eql(.{ .x = 100, .y = 0 }));
    const r = (Path{ .verbs = b.verbs.items, .points = b.points.items }).bounds().?;
    // Sweep flag 1 goes through negative y (clockwise in SVG's y-down coordinates).
    try testing.expectApproxEqAbs(-50, r.y, 0.05);
}

test "too-small arc radii are scaled up" {
    const gpa = testing.allocator;
    var b: PathBuilder = .{};
    defer b.deinit(gpa);
    try b.moveTo(gpa, .{ .x = 0, .y = 0 });
    try b.arcTo(gpa, 1, 1, 0, false, false, .{ .x = 100, .y = 0 });
    const r = (Path{ .verbs = b.verbs.items, .points = b.points.items }).bounds().?;
    try testing.expectApproxEqAbs(50, r.h, 0.05);
}
