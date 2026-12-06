//! Rendering to pixels on a WARP (software Direct3D) device: the same Direct2D pipeline as
//! on a GPU, but independent of the GPU and its driver. For tests, the CLI, and hosts that
//! want pixels.

const std = @import("std");
const win = @import("win");
const d2d = win.d2d;
const dr = @import("drawing.zig");
const g = @import("geometry.zig");
const player = @import("player.zig");

pub const Pixmap = win.wic.Pixels;

pub const Error = d2d.Error || error{ OutOfMemory, LimitExceeded, DeadlineExceeded };

pub const RenderOptions = struct {
    /// Cleared to this first (transparent if null).
    background: ?dr.Color = null,
    /// Quality, limits and where hit limits are reported.
    draw: player.Options = .{},
};

pub const Renderer = struct {
    d3d: *anyopaque,
    factory: *d2d.Factory1,
    device: *d2d.Device,
    dc: *d2d.DeviceContext,
    /// The target and read-back bitmaps of the last render, kept while the size repeats.
    target: ?*d2d.Bitmap1 = null,
    readback: ?*d2d.Bitmap1 = null,
    size: d2d.SizeU = .{ .width = 0, .height = 0 },

    pub const Options = struct {
        /// WARP (default) or the hardware GPU.
        warp: bool = true,
    };

    pub fn init(options: Options) Error!Renderer {
        var d3d: ?*anyopaque = null;
        try d2d.check(d2d.D3D11CreateDevice(
            null,
            if (options.warp) d2d.D3D_DRIVER_TYPE_WARP else d2d.D3D_DRIVER_TYPE_HARDWARE,
            null,
            d2d.D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            null,
            0,
            d2d.D3D11_SDK_VERSION,
            &d3d,
            null,
            null,
        ));
        errdefer win.release(d3d.?);
        const dxgi = queryRaw(d3d.?, &d2d.IID_IDXGIDevice) orelse return error.Direct2DFailed;
        defer win.release(dxgi);
        const factory = try d2d.Factory1.create(false);
        errdefer win.release(factory);
        const device = try factory.createDevice(dxgi);
        errdefer win.release(device);
        const dc = try device.createDeviceContext();
        return .{ .d3d = d3d.?, .factory = factory, .device = device, .dc = dc };
    }

    pub fn deinit(self: *Renderer) void {
        if (self.target) |t| win.release(t);
        if (self.readback) |r| win.release(r);
        win.release(self.dc);
        win.release(self.device);
        win.release(self.factory);
        win.release(self.d3d);
        self.* = undefined;
    }

    /// Draws `drawing` into a new `width` × `height` premultiplied BGRA pixmap, through
    /// `transform`, over `background` (transparent if null).
    pub fn render(self: *Renderer, gpa: std.mem.Allocator, drawing: *dr.Drawing, width: u32, height: u32, transform: g.Matrix, background: ?dr.Color) Error!Pixmap {
        if (width == 0 or height == 0 or width > 16384 or height > 16384) return error.LimitExceeded;
        const row = @as(usize, width) * 4;
        const data = try gpa.alloc(u8, row * height);
        errdefer gpa.free(data);
        try self.renderInto(drawing, data, row, width, height, transform, .{ .background = background });
        return .{ .width = width, .height = height, .data = data };
    }

    /// Draws `drawing` into the caller's premultiplied BGRA buffer: `height` rows of
    /// `width * 4` bytes, each starting `stride` bytes after the previous. The renderer
    /// keeps its bitmaps while the size stays the same, so a run of same-size renders
    /// (thumbnails) allocates nothing per render.
    pub fn renderInto(self: *Renderer, drawing: *dr.Drawing, out: []u8, stride: usize, width: u32, height: u32, transform: g.Matrix, options: RenderOptions) Error!void {
        if (width == 0 or height == 0 or width > 16384 or height > 16384) return error.LimitExceeded;
        const row = @as(usize, width) * 4;
        if (stride < row or out.len < stride * (height - 1) + row) return error.LimitExceeded;
        const size: d2d.SizeU = .{ .width = width, .height = height };
        // Recreate whenever either bitmap is missing (e.g. after a partial resize failure) so `readback.?` cannot panic.
        if (self.target == null or self.readback == null or self.size.width != width or self.size.height != height) {
            if (self.target) |t| win.release(t);
            if (self.readback) |r| win.release(r);
            self.target = null;
            self.readback = null;
            self.size = .{ .width = 0, .height = 0 };
            const new_target = try self.dc.createBitmap(size, .{ .options = d2d.BITMAP_OPTIONS_TARGET });
            errdefer win.release(new_target);
            const new_readback = try self.dc.createBitmap(size, .{ .options = d2d.BITMAP_OPTIONS_CPU_READ | d2d.BITMAP_OPTIONS_CANNOT_DRAW });
            self.target = new_target;
            self.readback = new_readback;
            self.size = size;
        }
        const target = self.target.?;
        const readback = self.readback.?;

        self.dc.setTarget(target.image());
        defer self.dc.setTarget(null);
        self.dc.setDpi(96);
        self.dc.beginDraw();
        const bg = options.background;
        self.dc.clear(if (bg) |c| .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a } else .{ .r = 0, .g = 0, .b = 0, .a = 0 });
        drawing.drawWith(self.dc, transform, options.draw) catch |e| {
            self.dc.endDraw() catch {};
            return e;
        };
        try self.dc.endDraw();

        try readback.copyFrom(target);
        const mapped = try readback.map();
        defer readback.unmap();
        for (0..height) |y| @memcpy(out[y * stride ..][0..row], mapped.bits[y * mapped.pitch ..][0..row]);
    }
};

fn queryRaw(obj: *anyopaque, iid: *const win.GUID) ?*anyopaque {
    const vt = @as(*const *const win.base.IUnknownVtbl, @ptrCast(@alignCast(obj))).*;
    var out: ?*anyopaque = null;
    if (!win.base.succeeded(vt.QueryInterface(obj, iid, &out))) return null;
    return out;
}

test "render a red square on WARP" {
    const gpa = std.testing.allocator;
    var r = try Renderer.init(.{});
    defer r.deinit();
    var d: dr.Drawing = .init(gpa);
    defer d.deinit();
    var b: g.PathBuilder = .{};
    const a = d.allocator();
    try b.moveTo(a, .{ .x = 2, .y = 2 });
    try b.lineTo(a, .{ .x = 8, .y = 2 });
    try b.lineTo(a, .{ .x = 8, .y = 8 });
    try b.lineTo(a, .{ .x = 2, .y = 8 });
    try b.close(a);
    const p = try d.addPath(try b.finish(a, .nonzero));
    try d.add(.{ .fill = .{ .path = p, .paint = .{ .solid = .{ .r = 1, .g = 0, .b = 0 } } } });
    var px = try r.render(gpa, &d, 10, 10, .identity, null);
    defer px.deinit(gpa);
    const at = struct {
        fn f(pm: Pixmap, x: usize, y: usize) [4]u8 {
            return pm.data[(y * pm.width + x) * 4 ..][0..4].*;
        }
    }.f;
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, at(px, 5, 5)); // BGRA
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, at(px, 0, 0));
}
