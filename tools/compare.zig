//! Image comparison for the test runner: per-pixel difference with a tolerance for
//! anti-aliasing, a structural similarity score, and a difference image.

const std = @import("std");
const draw = @import("draw");

pub const Result = struct {
    /// Pixels whose largest channel difference exceeds the tolerance (or outside the overlap).
    differing: u64,
    total: u64,
    /// Largest channel difference seen (0..255).
    max_diff: u8,
    /// Mean SSIM over 8×8 windows of luminance (1 = identical).
    ssim: f32,
    same_size: bool,

    pub fn ratio(r: Result) f32 {
        if (r.total == 0) return 0;
        return @as(f32, @floatFromInt(r.differing)) / @as(f32, @floatFromInt(r.total));
    }
};

/// Composites premultiplied BGRA over white and returns the RGB channel.
fn over(p: []const u8, i: usize, c: usize) i32 {
    const a: i32 = p[i + 3];
    return @as(i32, p[i + c]) + (255 - a);
}

fn luma(p: []const u8, i: usize) f32 {
    return 0.299 * @as(f32, @floatFromInt(over(p, i, 2))) + 0.587 * @as(f32, @floatFromInt(over(p, i, 1))) + 0.114 * @as(f32, @floatFromInt(over(p, i, 0)));
}

/// Compares two premultiplied BGRA images (composited over white, so transparent and white
/// compare equal; references from browsers may or may not keep transparency).
/// If `diff_out` is non-null it receives a difference image the size of `a`.
pub fn compare(gpa: std.mem.Allocator, a: draw.Pixmap, b: draw.Pixmap, tolerance: u8, diff_out: ?*?draw.Pixmap) !Result {
    const w = @max(a.width, b.width);
    const h = @max(a.height, b.height);
    var r: Result = .{ .differing = 0, .total = @as(u64, w) * h, .max_diff = 0, .ssim = 1, .same_size = a.width == b.width and a.height == b.height };
    var diff: ?draw.Pixmap = null;
    if (diff_out != null) {
        diff = .{ .width = w, .height = h, .data = try gpa.alloc(u8, @as(usize, w) * h * 4) };
    }
    for (0..h) |y| for (0..w) |x| {
        const in_a = x < a.width and y < a.height;
        const in_b = x < b.width and y < b.height;
        var d: u8 = 255;
        var gray: u8 = 255;
        if (in_a and in_b) {
            const ia = (y * a.width + x) * 4;
            const ib = (y * b.width + x) * 4;
            var m: i32 = 0;
            for (0..3) |c| m = @max(m, @as(i32, @intCast(@abs(over(a.data, ia, c) - over(b.data, ib, c)))));
            d = @intCast(@min(255, m));
            gray = @intFromFloat(@min(255, 255 - (255 - luma(a.data, ia)) * 0.25));
        }
        r.max_diff = @max(r.max_diff, d);
        const differs = d > tolerance;
        if (differs) r.differing += 1;
        if (diff) |*df| {
            const o = (y * w + x) * 4;
            if (differs) {
                df.data[o..][0..4].* = .{ 0, 0, 255, 255 }; // red (BGRA)
            } else {
                df.data[o..][0..4].* = .{ gray, gray, gray, 255 };
            }
        }
    };
    if (r.same_size) r.ssim = ssim(a, b);
    if (diff_out) |o| o.* = diff;
    return r;
}

/// Mean SSIM of luminance over non-overlapping 8×8 windows.
fn ssim(a: draw.Pixmap, b: draw.Pixmap) f32 {
    const c1: f32 = (0.01 * 255) * (0.01 * 255);
    const c2: f32 = (0.03 * 255) * (0.03 * 255);
    var sum: f64 = 0;
    var n: u64 = 0;
    var y: usize = 0;
    while (y + 8 <= a.height) : (y += 8) {
        var x: usize = 0;
        while (x + 8 <= a.width) : (x += 8) {
            var ma: f32 = 0;
            var mb: f32 = 0;
            for (0..8) |dy| for (0..8) |dx| {
                const i = ((y + dy) * a.width + x + dx) * 4;
                ma += luma(a.data, i);
                mb += luma(b.data, i);
            };
            ma /= 64;
            mb /= 64;
            var va: f32 = 0;
            var vb: f32 = 0;
            var cov: f32 = 0;
            for (0..8) |dy| for (0..8) |dx| {
                const i = ((y + dy) * a.width + x + dx) * 4;
                const la = luma(a.data, i) - ma;
                const lb = luma(b.data, i) - mb;
                va += la * la;
                vb += lb * lb;
                cov += la * lb;
            };
            va /= 63;
            vb /= 63;
            cov /= 63;
            sum += ((2 * ma * mb + c1) * (2 * cov + c2)) / ((ma * ma + mb * mb + c1) * (va + vb + c2));
            n += 1;
        }
    }
    return if (n == 0) 1 else @floatCast(sum / @as(f64, @floatFromInt(n)));
}

test "identical images" {
    const gpa = std.testing.allocator;
    var data: [256]u8 = undefined;
    for (0..64) |i| data[i * 4 ..][0..4].* = .{ 10, 20, 30, 255 };
    const p: draw.Pixmap = .{ .width = 8, .height = 8, .data = &data };
    const r = try compare(gpa, p, p, 0, null);
    try std.testing.expectEqual(0, r.differing);
    try std.testing.expectApproxEqAbs(1, r.ssim, 1e-4);
}

test "different sizes and a differing pixel" {
    const gpa = std.testing.allocator;
    var a_data: [16]u8 = @splat(255);
    var b_data: [24]u8 = @splat(255);
    b_data[0] = 0;
    const a: draw.Pixmap = .{ .width = 2, .height = 2, .data = &a_data };
    const b: draw.Pixmap = .{ .width = 3, .height = 2, .data = &b_data };
    var diff: ?draw.Pixmap = null;
    const r = try compare(gpa, a, b, 8, &diff);
    defer if (diff) |*d| d.deinit(gpa);
    try std.testing.expect(!r.same_size);
    try std.testing.expectEqual(3, r.differing); // one pixel + the extra column
}
