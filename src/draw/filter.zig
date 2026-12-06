//! Filters: SVG filter primitives as plain data (in the filtered element's user space), and
//! their translation into a Direct2D effect graph.
//!
//! The filtered content is recorded in device space, so the graph runs at device resolution
//! (sharp at any zoom): user-space parameters are scaled by the element's transform. For
//! rotated or skewed transforms that's an approximation for anisotropic parameters.

const std = @import("std");
const win = @import("win");
const d2d = win.d2d;
const g = @import("geometry.zig");
const Rect = g.Rect;
const Matrix = g.Matrix;

pub const Color = struct { r: f32, g: f32, b: f32, a: f32 = 1 };

pub const Input = union(enum) {
    source_graphic,
    source_alpha,
    /// The result of an earlier primitive (its index).
    result: u32,
    /// The element's fill or stroke paint flooding the filter region (Filter.fill/stroke).
    fill_paint,
    stroke_paint,
    /// The backdrop under the filter region (everything drawn before the element in its
    /// isolated group), and its alpha. The player supplies it.
    background_image,
    background_alpha,
    /// An input without content.
    transparent,
};

pub const CompositeOp = enum(u8) { over, in, out, atop, xor, lighter, arithmetic };

/// CSS blend modes: normal is a source-over composite, plus-lighter a Direct2D plus
/// composite, the rest map to Direct2D's Blend effect.
pub const BlendMode = enum(u8) { normal, multiply, screen, darken, lighten, overlay, color_dodge, color_burn, hard_light, soft_light, difference, exclusion, hue, saturation, color, luminosity, plus_lighter };

pub const TransferFunc = union(enum) {
    identity,
    table: []const f32,
    discrete: []const f32,
    linear: struct { slope: f32, intercept: f32 },
    gamma: struct { amplitude: f32, exponent: f32, offset: f32 },
};

pub const Light = union(enum) {
    distant: struct { azimuth: f32, elevation: f32 },
    point: struct { x: f32, y: f32, z: f32 },
    spot: struct { x: f32, y: f32, z: f32, px: f32, py: f32, pz: f32, exponent: f32, cone: ?f32 },
};

pub const Op = union(enum) {
    blur: struct { in: Input, sx: f32, sy: f32 },
    offset: struct { in: Input, dx: f32, dy: f32 },
    flood: struct { color: Color },
    composite: struct { in: Input, in2: Input, op: CompositeOp, k: [4]f32 = .{ 0, 0, 0, 0 } },
    merge: struct { inputs: []const Input },
    blend: struct { in: Input, in2: Input, mode: BlendMode },
    /// SVG layout: 4 rows of 5 (r, g, b, a, offset), on unpremultiplied colour.
    color_matrix: struct { in: Input, m: [20]f32 },
    transfer: struct { in: Input, funcs: [4]TransferFunc },
    morphology: struct { in: Input, dilate: bool, rx: f32, ry: f32 },
    /// Tiles the part of `in` inside `in_region` (user space).
    tile: struct { in: Input, in_region: Rect },
    turbulence: struct { fx: f32, fy: f32, octaves: u32, seed: i32, stitch: bool, fractal: bool },
    displacement: struct { in: Input, in2: Input, scale: f32, x_channel: u32, y_channel: u32 },
    convolve: struct { in: Input, order_x: u32, order_y: u32, kernel: []const f32, divisor: f32, bias: f32, target_x: i32, target_y: i32, preserve_alpha: bool, wrap: bool },
    lighting: struct { in: Input, specular: bool, surface_scale: f32, constant: f32, exponent: f32, color: Color, light: Light },
    /// feImage: a drawing (an image placed in the subregion, or a referenced element), in the
    /// filtered element's user space. The player records it and passes it in.
    image: struct { commands: []const @import("drawing.zig").Command },
};

pub const Primitive = struct {
    /// The primitive subregion (user space); the result is clipped to it.
    region: Rect,
    /// color-interpolation-filters: linearRGB (the default) or sRGB.
    linear: bool = true,
    op: Op,
};

pub const Mask = struct {
    /// The mask region (user space of the masked element); nothing shows outside it.
    region: Rect,
    /// Luminance (the default) or alpha (`mask-type: alpha`).
    luminance: bool = true,
    /// color-interpolation: linearRGB computes luminance from linear values.
    linear: bool = false,
};

pub const Filter = struct {
    /// The filter region (user space).
    region: Rect,
    primitives: []const Primitive,
    /// FillPaint and StrokePaint: drawings of the paints flooding the region (user space).
    fill: []const @import("drawing.zig").Command = &.{},
    stroke: []const @import("drawing.zig").Command = &.{},
    /// Whether BackgroundImage or BackgroundAlpha is used (the player then supplies the
    /// backdrop).
    background: bool = false,
};

/// Images the player supplies for a filter, besides its source: feImage drawings (by
/// primitive), the paint floods and the backdrop (device space, as the source).
pub const Extras = struct {
    images: []const ?*d2d.Image = &.{},
    fill: ?*d2d.Image = null,
    stroke: ?*d2d.Image = null,
    background: ?*d2d.Image = null,
};

// ------------------------------------------------------------------ the effect graph

pub const Error = d2d.Error || error{OutOfMemory};

const Result = struct { img: *d2d.Image, linear: bool };

/// Builds the effect graph for `f` over `source` (recorded in device space) and returns its
/// output image. Every object created is kept in `owned` (release with `release`).
pub const Graph = struct {
    dc: *d2d.DeviceContext,
    gpa: std.mem.Allocator,
    m: Matrix,
    owned: std.ArrayList(*d2d.Image) = .empty,
    effects: std.ArrayList(*d2d.Effect) = .empty,

    pub fn release(self: *Graph) void {
        for (self.owned.items) |x| win.release(x);
        for (self.effects.items) |x| win.release(x);
        self.owned.deinit(self.gpa);
        self.effects.deinit(self.gpa);
    }

    fn effect(self: *Graph, clsid: *const win.GUID) Error!*d2d.Effect {
        const e = try self.dc.createEffect(clsid);
        errdefer win.release(e);
        try self.effects.append(self.gpa, e);
        return e;
    }

/// `src` blended onto `back` with a CSS blend mode (feBlend, mix-blend-mode).
    pub fn blend(self: *Graph, src: *d2d.Image, back: *d2d.Image, mode: BlendMode) Error!*d2d.Image {
        if (mode == .normal or mode == .plus_lighter) {
            const e = try self.effect(&d2d.CLSID.Composite);
            e.setInput(0, back);
            e.setInput(1, src);
            if (mode == .plus_lighter) try e.set(0, @as(u32, 9)); // D2D1_COMPOSITE_MODE_PLUS
            return self.out(e);
        }
        const e = try self.effect(&d2d.CLSID.Blend);
        e.setInput(0, back); // destination (background)
        e.setInput(1, src); // source
        try e.set(0, @as(u32, switch (mode) {
            .multiply => 0,
            .screen => 1,
            .darken => 2,
            .lighten => 3,
            .color_burn => 5,
            .color_dodge => 9,
            .overlay => 11,
            .soft_light => 12,
            .hard_light => 13,
            .difference => 18,
            .exclusion => 19,
            .hue => 20,
            .saturation => 21,
            .color => 22,
            .luminosity => 23,
            .normal, .plus_lighter => unreachable,
        }));
        return self.out(e);
    }

    /// An image's alpha alone (black, with its alpha).
    fn alphaOf(self: *Graph, img: *d2d.Image) Error!*d2d.Image {
        var m: [20]f32 = @splat(0);
        m[18] = 1; // alpha row: a' = a
        return self.colorMatrix(img, m);
    }

    fn out(self: *Graph, e: *d2d.Effect) Error!*d2d.Image {
        const img = e.output();
        errdefer win.release(img);
        try self.owned.append(self.gpa, img);
        return img;
    }

    fn deviceRect(self: *Graph, r: Rect) d2d.Vector4 {
        const t = r.transform(self.m);
        return .{ .x = t.x, .y = t.y, .z = t.right(), .w = t.bottom() };
    }

    fn scaleX(self: *Graph) f32 {
        return @sqrt(self.m.a * self.m.a + self.m.b * self.m.b);
    }
    fn scaleY(self: *Graph) f32 {
        return @sqrt(self.m.c * self.m.c + self.m.d * self.m.d);
    }

    fn crop(self: *Graph, img: *d2d.Image, r: Rect) Error!*d2d.Image {
        const e = try self.effect(&d2d.CLSID.Crop);
        e.setInput(0, img);
        try e.set(0, self.deviceRect(r));
        return self.out(e);
    }

    /// An empty (transparent) image: a crop of nothing.
    fn transparent(self: *Graph) Error!*d2d.Image {
        const e = try self.effect(&d2d.CLSID.Flood);
        try e.set(0, d2d.Vector4{ .x = 0, .y = 0, .z = 0, .w = 0 });
        return self.out(e);
    }

    /// sRGB ↔ linearRGB on the colour channels (a lookup table; alpha untouched).
    fn convert(self: *Graph, img: *d2d.Image, to_linear: bool) Error!*d2d.Image {
        var table: [256]f32 = undefined;
        for (&table, 0..) |*v, i| {
            const c: f32 = @as(f32, @floatFromInt(i)) / 255;
            v.* = if (to_linear) srgbToLinear(c) else linearToSrgb(c);
        }
        const e = try self.effect(&d2d.CLSID.TableTransfer);
        e.setInput(0, img);
        try e.setSlice(0, &table);
        try e.setSlice(2, &table);
        try e.setSlice(4, &table);
        try e.set(7, @as(i32, 1)); // alpha disabled
        return self.out(e);
    }

    fn colorMatrix(self: *Graph, img: *d2d.Image, m: [20]f32) Error!*d2d.Image {
        // Direct2D: row vector [r g b a 1] times a 5×4 matrix; SVG: 4 rows of 5.
        var dm: [20]f32 = undefined;
        for (0..4) |out_c| {
            for (0..5) |in_c| dm[in_c * 4 + out_c] = m[out_c * 5 + in_c];
        }
        const e = try self.effect(&d2d.CLSID.ColorMatrix);
        e.setInput(0, img);
        try e.set(0, dm);
        try e.set(2, @as(i32, 1)); // clamp output
        return self.out(e);
    }

    /// `img` over transparent black covering `r`: Direct2D effects only produce pixels
    /// where their input has any, but filter primitives work on every pixel of the region
    /// (lighting, colour matrix offsets and transfer functions change transparent pixels too).
    fn pad(self: *Graph, img: *d2d.Image, r: Rect) Error!*d2d.Image {
        const clear = try self.crop(try self.transparent(), r);
        const e = try self.effect(&d2d.CLSID.Composite);
        e.setInput(0, clear);
        e.setInput(1, img);
        return self.out(e);
    }

    pub fn build(self: *Graph, f: *const Filter, raw_source: *d2d.Image, extras: Extras) Error!*d2d.Image {
        const images = extras.images;
        // The source graphic is clipped to the filter region (the spec's offscreen is that
        // size): primitives near its edge see transparency beyond it.
        const source = try self.crop(try self.pad(raw_source, f.region), f.region);
        var results: std.ArrayList(Result) = .empty;
        defer results.deinit(self.gpa);
        var alpha: ?*d2d.Image = null;
        var last: Result = .{ .img = source, .linear = false };
        // The backdrop, like the source, within the filter region.
        const background = if (extras.background) |bg| try self.crop(try self.pad(bg, f.region), f.region) else null;
        var bg_alpha: ?*d2d.Image = null;

        for (f.primitives) |p| {
            const ctx: InCtx = .{
                .graph = self,
                .results = results.items,
                .source = source,
                .alpha = &alpha,
                .linear = p.linear,
                .fill = extras.fill,
                .stroke = extras.stroke,
                .background = background,
                .bg_alpha = &bg_alpha,
            };
            const img: *d2d.Image = switch (p.op) {
                .blur => |o| blk: {
                    const in = try ctx.get(o.in);
                    const sx = o.sx * self.scaleX();
                    const sy = o.sy * self.scaleY();
                    if (!(sx > 0) and !(sy > 0)) break :blk in;
                    if (@abs(sx - sy) < 0.01) {
                        const e = try self.effect(&d2d.CLSID.GaussianBlur);
                        e.setInput(0, in);
                        try e.set(0, sx);
                        try e.set(1, @as(u32, 2)); // quality
                        break :blk try self.out(e);
                    }
                    var cur = in;
                    for ([_]struct { s: f32, angle: f32 }{ .{ .s = sx, .angle = 0 }, .{ .s = sy, .angle = 90 } }) |pass| {
                        if (!(pass.s > 0)) continue;
                        const e = try self.effect(&d2d.CLSID.DirectionalBlur);
                        e.setInput(0, cur);
                        try e.set(0, pass.s);
                        try e.set(1, pass.angle);
                        try e.set(2, @as(u32, 2));
                        cur = try self.out(e);
                    }
                    break :blk cur;
                },
                .offset => |o| blk: {
                    const in = try ctx.get(o.in);
                    const v = self.m.applyVector(.{ .x = o.dx, .y = o.dy });
                    const e = try self.effect(&d2d.CLSID.AffineTransform2D);
                    e.setInput(0, in);
                    try e.set(2, d2d.Matrix3x2F{ .dx = v.x, .dy = v.y });
                    break :blk try self.out(e);
                },
                .flood => |o| blk: {
                    var c = o.color;
                    if (p.linear) {
                        c.r = srgbToLinear(c.r);
                        c.g = srgbToLinear(c.g);
                        c.b = srgbToLinear(c.b);
                    }
                    const e = try self.effect(&d2d.CLSID.Flood);
                    try e.set(0, d2d.Vector4{ .x = c.r * c.a, .y = c.g * c.a, .z = c.b * c.a, .w = c.a });
                    break :blk try self.out(e);
                },
                .composite => |o| blk: {
                    const a = try ctx.get(o.in);
                    const b = try ctx.get(o.in2);
                    if (o.op == .arithmetic) {
                        const e = try self.effect(&d2d.CLSID.ArithmeticComposite);
                        e.setInput(0, b); // destination
                        e.setInput(1, a); // source
                        // Direct2D: k1*A*B + k2*A + k3*B + k4 with A input 0 (here `in2`): so
                        // SVG's k2 (for `in`) and k3 (for `in2`) trade places.
                        try e.set(0, d2d.Vector4{ .x = o.k[0], .y = o.k[2], .z = o.k[1], .w = o.k[3] });
                        try e.set(1, @as(i32, 1)); // clamp
                        break :blk try self.out(e);
                    }
                    const e = try self.effect(&d2d.CLSID.Composite);
                    e.setInput(0, b);
                    e.setInput(1, a);
                    try e.set(0, @as(u32, switch (o.op) {
                        .over => 0,
                        .in => 2,
                        .out => 4,
                        .atop => 6,
                        .xor => 8,
                        .lighter => 9,
                        .arithmetic => unreachable,
                    }));
                    break :blk try self.out(e);
                },
                .merge => |o| blk: {
                    if (o.inputs.len == 0) break :blk try self.transparent();
                    const e = try self.effect(&d2d.CLSID.Composite);
                    try e.setInputCount(@intCast(o.inputs.len));
                    for (o.inputs, 0..) |in, k| e.setInput(@intCast(k), try ctx.get(in));
                    break :blk try self.out(e);
                },
                .blend => |o| try self.blend(try ctx.get(o.in), try ctx.get(o.in2), o.mode),
                .color_matrix => |o| try self.colorMatrix(try ctx.get(o.in), o.m),
                .transfer => |o| blk: {
                    var cur = try ctx.get(o.in);
                    // One effect per channel, alpha first: with alpha still 0 the colour
                    // channels' results would be lost to premultiplication.
                    for ([_]u2{ 3, 0, 1, 2 }) |ch| {
                        const func = o.funcs[ch];
                        if (func == .identity) continue;
                        cur = try self.transfer(cur, ch, func);
                    }
                    break :blk cur;
                },
                .morphology => |o| blk: {
                    const in = try ctx.get(o.in);
                    const rx = o.rx * self.scaleX();
                    const ry = o.ry * self.scaleY();
                    if (!std.math.isFinite(rx) or !std.math.isFinite(ry) or !(rx > 0) or !(ry > 0)) break :blk in;
                    // Direct2D's kernel is at most 100 pixels wide: larger ones are made of
                    // passes (kernels of w1 and w2 make one of w1 + w2 - 1). Clamp both axes
                    // to a finite cap to prevent `@intFromFloat` panics and unbounded COM chains.
                    const r = p.region.transform(self.m);
                    const cap_x = if (std.math.isFinite(r.w) and r.w >= 0) @ceil(r.w * 2) + 2 else @as(f32, 4096);
                    const cap_y = if (std.math.isFinite(r.h) and r.h >= 0) @ceil(r.h * 2) + 2 else @as(f32, 4096);
                    var ext_x: u32 = @intFromFloat(std.math.clamp(@min(@round(rx * 2), cap_x), 0, 4096));
                    var ext_y: u32 = @intFromFloat(std.math.clamp(@min(@round(ry * 2), cap_y), 0, 4096));
                    if (ext_x == 0 and ext_y == 0) break :blk in;
                    var cur = in;
                    while (true) {
                        const wx = @min(ext_x, 98);
                        const wy = @min(ext_y, 98);
                        const e = try self.effect(&d2d.CLSID.Morphology);
                        e.setInput(0, cur);
                        try e.set(0, @as(u32, if (o.dilate) 1 else 0));
                        // (@min with 98 narrows the type: the property must be a u32.)
                        try e.set(1, @as(u32, wx) + 1);
                        try e.set(2, @as(u32, wy) + 1);
                        cur = try self.out(e);
                        ext_x -= wx;
                        ext_y -= wy;
                        if (ext_x == 0 and ext_y == 0) break;
                    }
                    break :blk cur;
                },
                .tile => |o| blk: {
                    const in = try ctx.get(o.in);
                    const e = try self.effect(&d2d.CLSID.Tile);
                    e.setInput(0, in);
                    try e.set(0, self.deviceRect(o.in_region));
                    break :blk try self.out(e);
                },
                .turbulence => |o| blk: {
                    if (o.octaves == 0) {
                        // No octaves: the noise sums to zero (turbulence) or 0.5 (fractal).
                        const v: f32 = if (o.fractal) 0.5 else 0;
                        const e = try self.effect(&d2d.CLSID.Flood);
                        try e.set(0, d2d.Vector4{ .x = v * v, .y = v * v, .z = v * v, .w = v });
                        break :blk try self.out(e);
                    }
                    // Generated in user space scaled to device size, then moved into place.
                    const r = p.region.transform(self.m);
                    const sx = self.scaleX();
                    const sy = self.scaleY();
                    // Guard singular transforms (`sx == 0` / `sy == 0`) so `o.fx / sx` does not pass Inf/NaN to Direct2D.
                    const fx = if (sx > 0 and std.math.isFinite(o.fx / sx)) o.fx / sx else 0;
                    const fy = if (sy > 0 and std.math.isFinite(o.fy / sy)) o.fy / sy else 0;
                    const e = try self.effect(&d2d.CLSID.Turbulence);
                    try e.set(0, d2d.Vector2{ .x = r.x - self.m.e, .y = r.y - self.m.f });
                    try e.set(1, d2d.Vector2{ .x = @max(1, r.w), .y = @max(1, r.h) });
                    try e.set(2, d2d.Vector2{ .x = fx, .y = fy });
                    try e.set(3, @max(1, o.octaves));
                    try e.set(4, o.seed);
                    try e.set(5, @as(u32, if (o.fractal) 0 else 1));
                    try e.set(6, @as(i32, @intFromBool(o.stitch)));
                    const noise = try self.out(e);
                    const t = try self.effect(&d2d.CLSID.AffineTransform2D);
                    t.setInput(0, noise);
                    try t.set(2, d2d.Matrix3x2F{ .dx = self.m.e, .dy = self.m.f });
                    break :blk try self.out(t);
                },
                .displacement => |o| blk: {
                    const e = try self.effect(&d2d.CLSID.DisplacementMap);
                    e.setInput(0, try ctx.get(o.in));
                    // The map is read un-premultiplied (Filter Effects §15.13): a
                    // half-transparent red displaces as opaque red does.
                    const u = try self.effect(&d2d.CLSID.UnPremultiply);
                    u.setInput(0, try ctx.get(o.in2));
                    e.setInput(1, try self.out(u));
                    try e.set(0, o.scale * (self.scaleX() + self.scaleY()) / 2);
                    try e.set(1, o.x_channel);
                    try e.set(2, o.y_channel);
                    break :blk try self.out(e);
                },
                .convolve => |o| blk: {
                    const e = try self.effect(&d2d.CLSID.ConvolveMatrix);
                    e.setInput(0, try ctx.get(o.in));
                    try e.set(2, o.order_x);
                    try e.set(3, o.order_y);
                    // Both apply the kernel rotated by 180° (true convolution).
                    try e.setSlice(4, o.kernel);
                    try e.set(5, o.divisor);
                    try e.set(6, o.bias);
                    try e.set(7, d2d.Vector2{
                        // Direct2D centres the kernel on its middle, between pixels for an even
                        // size; SVG puts the target pixel there.
                        .x = @as(f32, @floatFromInt(o.order_x - 1)) / 2 - @as(f32, @floatFromInt(o.target_x)),
                        .y = @as(f32, @floatFromInt(o.order_y - 1)) / 2 - @as(f32, @floatFromInt(o.target_y)),
                    });
                    try e.set(8, @as(i32, @intFromBool(o.preserve_alpha)));
                    try e.set(9, @as(u32, if (o.wrap) 1 else 0));
                    try e.set(10, @as(i32, 1));
                    break :blk try self.out(e);
                },
                .lighting => |o| try self.lighting(try ctx.get(o.in), o, p.linear),
                .image => blk: {
                    const idx = results.items.len;
                    const img = (if (idx < images.len) images[idx] else null) orelse break :blk try self.transparent();
                    // Images are sRGB; convert if the primitive works in linearRGB.
                    break :blk if (p.linear) try self.convert(img, true) else img;
                },
            };
            const cropped = try self.crop(img, p.region);
            last = .{ .img = cropped, .linear = p.linear };
            try results.append(self.gpa, last);
        }
        var final = last.img;
        if (last.linear) final = try self.convert(final, false);
        return self.crop(final, f.region);
    }

    /// `content` shown through `mask_img` (both device space).
    pub fn masked(self: *Graph, content: *d2d.Image, mask_img: *d2d.Image, mask: *const Mask) Error!*d2d.Image {
        var m_img = mask_img;
        if (mask.luminance) {
            if (mask.linear) m_img = try self.convert(m_img, true);
            // Luminance of the premultiplied colour is luminance × alpha: apply the matrix to
            // the stored values as they are (straight mode skips un-premultiplying).
            var m: [20]f32 = @splat(0);
            m[15] = 0.2125;
            m[16] = 0.7154;
            m[17] = 0.0721;
            var dm: [20]f32 = undefined;
            for (0..4) |out_c| {
                for (0..5) |in_c| dm[in_c * 4 + out_c] = m[out_c * 5 + in_c];
            }
            const e = try self.effect(&d2d.CLSID.ColorMatrix);
            e.setInput(0, m_img);
            try e.set(0, dm);
            try e.set(1, @as(u32, 2)); // straight
            try e.set(2, @as(i32, 1));
            m_img = try self.out(e);
        }
        m_img = try self.crop(m_img, mask.region);
        const e = try self.effect(&d2d.CLSID.Composite);
        e.setInput(0, content);
        e.setInput(1, m_img);
        try e.set(0, @as(u32, 3)); // destination in: content × mask alpha
        return self.out(e);
    }

    fn transfer(self: *Graph, img: *d2d.Image, ch: u32, func: TransferFunc) Error!*d2d.Image {
        switch (func) {
            .identity => return img,
            .table, .discrete => |values_in| {
                if (values_in.len == 0) return img;
                // Direct2D wants at least two entries; one value is a constant.
                const pair_buf = [2]f32{ values_in[0], values_in[0] };
                const values: []const f32 = if (values_in.len == 1) &pair_buf else values_in;
                const e = try self.effect(if (func == .table) &d2d.CLSID.TableTransfer else &d2d.CLSID.DiscreteTransfer);
                e.setInput(0, img);
                for (0..4) |c| {
                    if (c == ch) {
                        try e.setSlice(@intCast(c * 2), values);
                    } else try e.set(@intCast(c * 2 + 1), @as(i32, 1)); // disabled
                }
                try e.set(8, @as(i32, 1));
                return self.out(e);
            },
            .linear => |l| {
                const e = try self.effect(&d2d.CLSID.LinearTransfer);
                e.setInput(0, img);
                for (0..4) |c| {
                    if (c == ch) {
                        try e.set(@intCast(c * 3), l.intercept);
                        try e.set(@intCast(c * 3 + 1), l.slope);
                    } else try e.set(@intCast(c * 3 + 2), @as(i32, 1));
                }
                try e.set(12, @as(i32, 1));
                return self.out(e);
            },
            .gamma => |gm| {
                const e = try self.effect(&d2d.CLSID.GammaTransfer);
                e.setInput(0, img);
                for (0..4) |c| {
                    if (c == ch) {
                        try e.set(@intCast(c * 4), gm.amplitude);
                        try e.set(@intCast(c * 4 + 1), gm.exponent);
                        try e.set(@intCast(c * 4 + 2), gm.offset);
                    } else try e.set(@intCast(c * 4 + 3), @as(i32, 1));
                }
                try e.set(16, @as(i32, 1));
                return self.out(e);
            },
        }
    }

    fn lighting(self: *Graph, in: *d2d.Image, o: @FieldType(Op, "lighting"), linear: bool) Error!*d2d.Image {
        var c = o.color;
        if (linear) {
            c.r = srgbToLinear(c.r);
            c.g = srgbToLinear(c.g);
            c.b = srgbToLinear(c.b);
        }
        const color: d2d.Vector3 = .{ .x = c.r, .y = c.g, .z = c.b };
        const s = (self.scaleX() + self.scaleY()) / 2;
        const pos = struct {
            fn f(gr: *Graph, x: f32, y: f32, z: f32, sc: f32) d2d.Vector3 {
                const q = gr.m.apply(.{ .x = x, .y = y });
                return .{ .x = q.x, .y = q.y, .z = z * sc };
            }
        }.f;
        const e: *d2d.Effect = switch (o.light) {
            .distant => |l| blk: {
                const e = try self.effect(if (o.specular) &d2d.CLSID.DistantSpecular else &d2d.CLSID.DistantDiffuse);
                try e.set(0, l.azimuth);
                try e.set(1, l.elevation);
                if (o.specular) {
                    try e.set(2, o.exponent);
                    try e.set(3, o.constant);
                    try e.set(4, o.surface_scale);
                    try e.set(5, color);
                } else {
                    try e.set(2, o.constant);
                    try e.set(3, o.surface_scale);
                    try e.set(4, color);
                }
                break :blk e;
            },
            .point => |l| blk: {
                const e = try self.effect(if (o.specular) &d2d.CLSID.PointSpecular else &d2d.CLSID.PointDiffuse);
                try e.set(0, pos(self, l.x, l.y, l.z, s));
                if (o.specular) {
                    try e.set(1, o.exponent);
                    try e.set(2, o.constant);
                    try e.set(3, o.surface_scale);
                    try e.set(4, color);
                } else {
                    try e.set(1, o.constant);
                    try e.set(2, o.surface_scale);
                    try e.set(3, color);
                }
                break :blk e;
            },
            .spot => |l| blk: {
                const e = try self.effect(if (o.specular) &d2d.CLSID.SpotSpecular else &d2d.CLSID.SpotDiffuse);
                try e.set(0, pos(self, l.x, l.y, l.z, s));
                try e.set(1, pos(self, l.px, l.py, l.pz, s));
                try e.set(2, l.exponent);
                try e.set(3, l.cone orelse 90);
                if (o.specular) {
                    try e.set(4, o.exponent);
                    try e.set(5, o.constant);
                    try e.set(6, o.surface_scale);
                    try e.set(7, color);
                } else {
                    try e.set(4, o.constant);
                    try e.set(5, o.surface_scale);
                    try e.set(6, color);
                }
                break :blk e;
            },
        };
        e.setInput(0, in);
        const lit = try self.out(e);
        if (!o.specular) return lit;
        // Direct2D's specular result is straight alpha (alpha the largest channel); SVG's
        // values are premultiplied as they stand. UnPremultiply reinterprets them so.
        const u = try self.effect(&d2d.CLSID.UnPremultiply);
        u.setInput(0, lit);
        return self.out(u);
    }
};

const InCtx = struct {
    graph: *Graph,
    results: []const Result,
    source: *d2d.Image,
    alpha: *?*d2d.Image,
    linear: bool,
    fill: ?*d2d.Image,
    stroke: ?*d2d.Image,
    background: ?*d2d.Image,
    bg_alpha: *?*d2d.Image,

    /// An input in the primitive's colour space.
    fn get(c: InCtx, in: Input) Error!*d2d.Image {
        var r: Result = switch (in) {
            .source_graphic => .{ .img = c.source, .linear = false },
            .source_alpha => blk: {
                if (c.alpha.* == null) c.alpha.* = try c.graph.alphaOf(c.source);
                // Alpha alone is the same in either colour space.
                break :blk .{ .img = c.alpha.*.?, .linear = c.linear };
            },
            .fill_paint => .{ .img = c.fill orelse return c.graph.transparent(), .linear = false },
            .stroke_paint => .{ .img = c.stroke orelse return c.graph.transparent(), .linear = false },
            .background_image => .{ .img = c.background orelse return c.graph.transparent(), .linear = false },
            .background_alpha => blk: {
                const bg = c.background orelse return c.graph.transparent();
                if (c.bg_alpha.* == null) c.bg_alpha.* = try c.graph.alphaOf(bg);
                break :blk .{ .img = c.bg_alpha.*.?, .linear = c.linear };
            },
            .result => |i| if (i < c.results.len) c.results[i] else return c.graph.transparent(),
            .transparent => return c.graph.transparent(),
        };
        if (r.linear != c.linear) r = .{ .img = try c.graph.convert(r.img, c.linear), .linear = c.linear };
        return r.img;
    }
};

pub fn srgbToLinear(c: f32) f32 {
    return if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
}

pub fn linearToSrgb(c: f32) f32 {
    return if (c <= 0.0031308) c * 12.92 else 1.055 * std.math.pow(f32, c, 1.0 / 2.4) - 0.055;
}

test "colour space round trip" {
    for ([_]f32{ 0, 0.02, 0.5, 1 }) |v| try std.testing.expectApproxEqAbs(v, linearToSrgb(srgbToLinear(v)), 1e-5);
}
