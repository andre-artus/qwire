//! Plays a `Drawing` onto an ID2D1DeviceContext.

const std = @import("std");
const win = @import("win");
const d2d = win.d2d;
const dr = @import("drawing.zig");
const g = @import("geometry.zig");
const filter = @import("filter.zig");
const diag = @import("diag");

pub const Error = d2d.Error || error{ OutOfMemory, DeadlineExceeded };

/// How carefully to draw.
pub const Quality = enum {
    /// Everything as specified.
    normal,
    /// Fast and approximate, for previews such as a thumbnail's first pass: filter effects
    /// are skipped (the filtered content is drawn as it is) and blend modes draw as normal.
    /// Never fails where `normal` would succeed.
    draft,
};

/// Caps on what one draw may cost; 0 means no cap.
pub const Limits = struct {
    /// A filter whose region covers more device pixels than this is drawn as in `draft`
    /// (and reported).
    max_filter_area_px: f64 = 0,
    /// A filter with a blur (or morphology) radius larger than this, in device pixels, is
    /// drawn as in `draft` (and reported).
    max_blur_radius_px: f32 = 0,
    /// Stop with `error.DeadlineExceeded` once drawing has taken this long. Checked between
    /// commands, so one costly command can overrun it.
    deadline_ns: u64 = 0,
};

pub const Options = struct {
    quality: Quality = .normal,
    limits: Limits = .{},
    /// Where limits that were hit are reported.
    diagnostics: ?*diag.Diagnostics = null,
};

/// Device-independent resources (geometries, stroke styles) for one factory. Kept in the
/// Drawing so later draws reuse them; dropped if the drawing is drawn with another factory.
pub const Cache = struct {
    factory: ?*d2d.Factory1 = null,
    paths: []?*d2d.Geometry = &.{},
    strokes: []?*d2d.StrokeStyle = &.{},
    clips: []?*d2d.Geometry = &.{},

    pub fn deinit(self: *Cache, gpa: std.mem.Allocator) void {
        for (self.paths) |x| if (x) |p| win.release(p);
        for (self.strokes) |x| if (x) |p| win.release(p);
        for (self.clips) |x| if (x) |p| win.release(p);
        gpa.free(self.paths);
        gpa.free(self.strokes);
        gpa.free(self.clips);
        if (self.factory) |f| win.release(f);
        self.* = .{};
    }

    fn prepare(self: *Cache, gpa: std.mem.Allocator, factory: *d2d.Factory1, d: *const dr.Drawing) !void {
        if (self.factory != factory or self.paths.len != d.paths.items.len or
            self.strokes.len != d.strokes.items.len or self.clips.len != d.clips.items.len)
        {
            self.deinit(gpa);
            self.factory = win.addRef(factory);
            self.paths = try gpa.alloc(?*d2d.Geometry, d.paths.items.len);
            @memset(self.paths, null);
            self.strokes = try gpa.alloc(?*d2d.StrokeStyle, d.strokes.items.len);
            @memset(self.strokes, null);
            self.clips = try gpa.alloc(?*d2d.Geometry, d.clips.items.len);
            @memset(self.clips, null);
        }
    }
};

pub fn toD2D(m: g.Matrix) d2d.Matrix3x2F {
    return .{ .m11 = m.a, .m12 = m.b, .m21 = m.c, .m22 = m.d, .dx = m.e, .dy = m.f };
}

fn pt(p: g.Point) d2d.Point2F {
    return .{ .x = p.x, .y = p.y };
}

fn color(c: dr.Color) d2d.ColorF {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
}

/// A Direct2D path geometry from path data.
pub fn createGeometry(factory: *d2d.Factory1, p: g.Path) Error!*d2d.Geometry {
    const geo = try factory.createPathGeometry();
    errdefer win.release(geo);
    const sink = try geo.open();
    defer win.release(sink);
    sink.setFillMode(if (p.rule == .evenodd) d2d.FILL_MODE_ALTERNATE else d2d.FILL_MODE_WINDING);
    var pi: usize = 0;
    var in_figure = false;
    for (p.verbs) |v| switch (v) {
        .move => {
            if (in_figure) sink.endFigure(false);
            sink.beginFigure(pt(p.points[pi]), true);
            in_figure = true;
            pi += 1;
        },
        .line => {
            sink.addLine(pt(p.points[pi]));
            pi += 1;
        },
        .quad => {
            sink.addQuadraticBezier(.{ .p1 = pt(p.points[pi]), .p2 = pt(p.points[pi + 1]) });
            pi += 2;
        },
        .cubic => {
            sink.addBezier(.{ .p1 = pt(p.points[pi]), .p2 = pt(p.points[pi + 1]), .p3 = pt(p.points[pi + 2]) });
            pi += 3;
        },
        .close => {
            if (in_figure) sink.endFigure(true);
            in_figure = false;
        },
    };
    if (in_figure) sink.endFigure(false);
    try sink.close();
    return geo.geometry();
}

const Shared = struct {
    saved_params: ?*anyopaque = null,
    outline_params: ?*anyopaque = null,
    outline_checked: bool = false,
    dwrite4: ?*win.dwrite.Factory4 = null,
    dwrite4_checked: bool = false,
    /// Per-face colour-font cache (0 = unknown, 1 = monochrome, 2 = colour font).
    face_color: [64]u8 = @splat(0),

    fn deinit(sh: *Shared) void {
        if (sh.outline_params) |p| win.release(p);
        if (sh.dwrite4) |f| win.release(f);
        sh.outline_params = null;
        sh.dwrite4 = null;
    }

    fn textParams(sh: *Shared, outline: bool) ?*anyopaque {
        if (!outline) return sh.saved_params;
        if (!sh.outline_checked) {
            sh.outline_checked = true;
            sh.outline_params = outlineParams();
        }
        return sh.outline_params;
    }

    fn isColorFace(sh: *Shared, face_idx: u32, face: *anyopaque) bool {
        if (face_idx < sh.face_color.len and sh.face_color[face_idx] != 0)
            return sh.face_color[face_idx] == 2;
        const is_color = blk: {
            const face2 = win.base.query(win.dwrite.FontFace2, face) orelse break :blk false;
            defer win.release(face2);
            break :blk face2.vtbl.IsColorFont(face2) != 0;
        };
        if (face_idx < sh.face_color.len) sh.face_color[face_idx] = if (is_color) 2 else 1;
        return is_color;
    }

    fn getDWrite4(sh: *Shared) ?*win.dwrite.Factory4 {
        if (!sh.dwrite4_checked) {
            sh.dwrite4_checked = true;
            if (win.dwrite.Factory2.create()) |f| {
                defer win.release(f);
                sh.dwrite4 = win.base.query(win.dwrite.Factory4, f);
            } else |_| {}
        }
        return sh.dwrite4;
    }
};

const State = struct {
    d: *dr.Drawing,
    dc: *d2d.DeviceContext,
    factory: *d2d.Factory1,
    base: g.Matrix,
    gpa: std.mem.Allocator,
    /// The commands being played (the drawing's, or a pattern tile's).
    cmds: []const dr.Command,
    aux: *Aux = undefined,
    level: usize = 0,
    shared: *Shared,
    opts: *const Options,
    /// QueryPerformanceCounter tick to stop at (0: none).
    deadline: i64 = 0,
    /// Cached last solid brush for `dc` (reused across consecutive same-colour draws).
    solid_brush: ?*d2d.Brush = null,
    solid_color: dr.Color = .{ .r = -1, .g = -1, .b = -1, .a = -1 },
    solid_opacity: f32 = -1,
    /// Whether `dc` currently has outline text rendering params active (avoids redundant
    /// SetTextRenderingParams calls, which force Direct2D to rebuild text state per call).
    outline_active: bool = false,
    params_dirty: bool = false,

    fn checkDeadline(s: *const State) Error!void {
        if (s.deadline == 0) return;
        var now: i64 = 0;
        _ = win.base.QueryPerformanceCounter(&now);
        if (now >= s.deadline) return error.DeadlineExceeded;
    }

    /// Whether blended content and backdrop filters get their backdrop (not in draft).
    fn needsBackdrop(s: *const State, from: usize, to: usize) bool {
        return s.opts.quality == .normal and hasDirectBlend(s, from, to);
    }

    /// Whether to apply the filter, or draw its content as it is (draft, or over a limit).
    fn filterAllowed(s: *const State, fg: dr.Command.FilterGroup) bool {
        return s.filterAllowedInner(fg, true);
    }

    fn filterAllowedQuiet(s: *const State, fg: dr.Command.FilterGroup) bool {
        return s.filterAllowedInner(fg, false);
    }

    fn filterAllowedInner(s: *const State, fg: dr.Command.FilterGroup, report: bool) bool {
        if (s.opts.quality == .draft) return false;
        const lim = s.opts.limits;
        if (lim.max_filter_area_px == 0 and lim.max_blur_radius_px == 0) return true;
        const f = s.d.filters.items[fg.filter];
        const k = fg.transform.then(s.base).meanScale();
        if (lim.max_filter_area_px > 0) {
            const area = @as(f64, f.region.w * k) * @as(f64, f.region.h * k);
            if (area > lim.max_filter_area_px) {
                if (report) diag.reportFallback(s.opts.diagnostics, .limit, .unknown, "filter region of {d:.0} device pixels is over the limit of {d:.0}", .{ area, lim.max_filter_area_px }, "drawn without the filter", .{});
                return false;
            }
        }
        if (lim.max_blur_radius_px > 0) for (f.primitives) |p| {
            const r: f32 = switch (p.op) {
                .blur => |b| @max(b.sx, b.sy),
                .morphology => |m| @max(m.rx, m.ry),
                else => continue,
            } * k;
            if (r > lim.max_blur_radius_px) {
                if (report) diag.reportFallback(s.opts.diagnostics, .limit, .unknown, "filter radius of {d:.1} device pixels is over the limit of {d:.1}", .{ r, lim.max_blur_radius_px }, "drawn without the filter", .{});
                return false;
            }
        };
        return true;
    }

    fn fork(s: *const State) State {
        var sub = s.*;
        sub.solid_brush = null;
        sub.solid_opacity = -1;
        sub.outline_active = false;
        sub.params_dirty = false;
        return sub;
    }

    fn setOutline(s: *State, outline: bool) void {
        if (outline == s.outline_active) return;
        s.outline_active = outline;
        s.params_dirty = true;
        s.dc.setTextRenderingParams(s.shared.textParams(outline));
    }

    fn releaseSolidBrush(s: *State) void {
        if (s.solid_brush) |b| win.release(b);
        s.solid_brush = null;
        s.solid_opacity = -1;
    }

    fn path(s: *State, i: u32) Error!*d2d.Geometry {
        if (s.d.cache.paths[i]) |x| return x;
        const geo = try createGeometry(s.factory, s.d.paths.items[i]);
        s.d.cache.paths[i] = geo;
        return geo;
    }

    fn strokeStyle(s: *State, i: u32) Error!*d2d.StrokeStyle {
        if (s.d.cache.strokes[i]) |x| return x;
        const st = s.d.strokes.items[i];
        const cap: u32 = switch (st.cap) {
            .butt => d2d.CAP_STYLE_FLAT,
            .round => d2d.CAP_STYLE_ROUND,
            .square => d2d.CAP_STYLE_SQUARE,
        };
        var props: d2d.StrokeStyleProperties1 = .{
            .start_cap = cap,
            .end_cap = cap,
            .dash_cap = cap,
            .line_join = switch (st.join) {
                .miter => d2d.LINE_JOIN_MITER_OR_BEVEL, // SVG's miter falls back to bevel past the limit
                .round => d2d.LINE_JOIN_ROUND,
                .bevel => d2d.LINE_JOIN_BEVEL,
            },
            .miter_limit = st.miter_limit,
        };
        // Direct2D dash lengths are in multiples of the stroke width.
        var dashes: [64]f32 = undefined;
        const n = @min(st.dashes.len, dashes.len);
        if (n > 0 and st.width > 0) {
            for (st.dashes[0..n], 0..) |len, k| dashes[k] = len / st.width;
            props.dash_style = d2d.DASH_STYLE_CUSTOM;
            props.dash_offset = st.dash_offset / st.width;
        }
        const style = try s.factory.createStrokeStyle(props, if (props.dash_style == d2d.DASH_STYLE_CUSTOM) dashes[0..n] else &.{});
        s.d.cache.strokes[i] = style;
        return style;
    }

    fn clip(s: *State, i: u32) Error!*d2d.Geometry {
        if (s.d.cache.clips[i]) |x| return x;
        const c = s.d.clips.items[i];
        var acc: ?*d2d.Geometry = null;
        errdefer if (acc) |a| win.release(a);
        for (c.items) |item| {
            var geo = try s.factory.createTransformedGeometry(try s.path(item.path), toD2D(item.transform));
            var geo_owned = true;
            // Release `geo` if intersecting with `item.clip` or unioning with `acc` fails.
            errdefer if (geo_owned) win.release(geo);
            if (item.clip) |ci| {
                const own = try s.factory.createTransformedGeometry(try s.clip(ci), toD2D(item.clip_transform));
                defer win.release(own);
                const whole = geo;
                const intersected = try combine(s.factory, whole, own, d2d.COMBINE_MODE_INTERSECT);
                win.release(whole);
                geo = intersected;
            }
            if (acc) |a| {
                const merged = try combine(s.factory, a, geo, d2d.COMBINE_MODE_UNION);
                win.release(a);
                win.release(geo);
                geo_owned = false;
                acc = merged;
            } else {
                geo_owned = false;
                acc = geo;
            }
        }
        if (acc == null) acc = try emptyGeometry(s.factory); // no items: clips everything
        if (c.parent) |parent| {
            const pg = try s.clip(parent);
            const a = acc.?;
            defer win.release(a);
            acc = try combine(s.factory, a, pg, d2d.COMBINE_MODE_INTERSECT);
        }
        s.d.cache.clips[i] = acc.?;
        return acc.?;
    }

    /// What a brush paints: the device-space bounds, and the transform of the drawing call
    /// (for gradients Direct2D can't draw, made as an image of exactly that area).
    const Area = struct { bounds: d2d.RectF, world: g.Matrix };

    fn brush(s: *State, paint: dr.Paint, opacity: f32, extra: g.Matrix) Error!*d2d.Brush {
        return s.brushFor(paint, opacity, extra, null);
    }

    fn brushFor(s: *State, paint: dr.Paint, opacity: f32, extra: g.Matrix, area: ?Area) Error!*d2d.Brush {
        switch (paint) {
            .solid => |c| {
                if (s.solid_brush) |b| {
                    if (s.solid_opacity == opacity and std.meta.eql(s.solid_color, c))
                        return win.addRef(b);
                    win.release(b);
                    s.solid_brush = null;
                }
                const b = try s.dc.createSolidBrush(color(c), opacity);
                s.solid_brush = b;
                s.solid_color = c;
                s.solid_opacity = opacity;
                return win.addRef(b);
            },
            .pattern => |pi| {
                const pat = s.d.patterns.items[pi];
                if (!(pat.width > 0) or !(pat.height > 0)) return s.dc.createSolidBrush(.{ .r = 0, .g = 0, .b = 0, .a = 0 }, 0);
                const rec = try s.aux.get(s.dc, s.level) orelse return s.dc.createSolidBrush(.{ .r = 0, .g = 0, .b = 0, .a = 0 }, 0);
                // The tile's drawing in pattern space, then repeated by an image brush.
                var sub = s.fork();
                defer sub.releaseSolidBrush();
                sub.cmds = pat.commands;
                sub.base = .identity;
                const list = try recordRange(&sub, rec, 0, pat.commands.len, s.aux, s.level);
                defer win.release(list);
                return s.dc.createImageBrush(list.image(), .{
                    .source = .{ .left = 0, .top = 0, .right = pat.width, .bottom = pat.height },
                }, .{ .opacity = opacity, .transform = toD2D(pat.transform.then(extra)) });
            },
            .gradient => |gi| {
                const gr = s.d.gradients.items[gi];
                if (gr.kind == .radial and needsConical(gr)) {
                    if (area) |ar| return s.conicalBrush(gr, opacity, gr.transform.then(extra).then(ar.world), ar);
                }
                var stops: [256]d2d.GradientStop = undefined;
                const n = @min(gr.stops.len, stops.len);
                for (gr.stops[0..n], 0..) |st, k| stops[k] = .{ .position = st.offset, .color = color(st.color) };
                const coll = try s.dc.createGradientStops(stops[0..n], switch (gr.spread) {
                    .pad => d2d.EXTEND_MODE_CLAMP,
                    .reflect => d2d.EXTEND_MODE_MIRROR,
                    .repeat => d2d.EXTEND_MODE_WRAP,
                });
                defer win.release(coll);
                const bp: d2d.BrushProperties = .{ .opacity = opacity, .transform = toD2D(gr.transform.then(extra)) };
                return switch (gr.kind) {
                    .linear => s.dc.createLinearGradientBrush(.{ .start = pt(gr.p1), .end = pt(gr.p2) }, bp, coll),
                    .radial => s.dc.createRadialGradientBrush(.{
                        .center = pt(gr.p1),
                        .origin_offset = pt(gr.p2.sub(gr.p1)),
                        .radius_x = gr.r,
                        .radius_y = gr.r,
                    }, bp, coll),
                };
            },
        }
    }

    /// An SVG 2 radial gradient Direct2D's brush can't draw (a focal radius, or the focal
    /// point on or outside the end circle): evaluated for each pixel of the area, as an
    /// image brush. `to_device` maps gradient space to device pixels.
    fn conicalBrush(s: *State, gr: dr.Gradient, opacity: f32, to_device: g.Matrix, area: Area) Error!*d2d.Brush {
        const clear = d2d.ColorF{ .r = 0, .g = 0, .b = 0, .a = 0 };
        const inv = to_device.invert() orelse return s.dc.createSolidBrush(clear, 0);
        const lim: f32 = 32768;
        const x0 = @floor(std.math.clamp(area.bounds.left, -lim, lim));
        const y0 = @floor(std.math.clamp(area.bounds.top, -lim, lim));
        const x1 = @ceil(std.math.clamp(area.bounds.right, -lim, lim));
        const y1 = @ceil(std.math.clamp(area.bounds.bottom, -lim, lim));
        if (!(x1 > x0) or !(y1 > y0)) return s.dc.createSolidBrush(clear, 0);
        // At most 2048 pixels a side (larger areas are sampled more coarsely).
        const step = @max(1, @max(x1 - x0, y1 - y0) / 2048);
        const pw: u32 = @intFromFloat(@ceil((x1 - x0) / step));
        const ph: u32 = @intFromFloat(@ceil((y1 - y0) / step));
        const lut = gradientLut(gr);
        const pixels = try s.gpa.alloc(u8, @as(usize, pw) * ph * 4);
        defer s.gpa.free(pixels);
        for (0..ph) |j| for (0..pw) |i| {
            const dp: g.Point = .{ .x = x0 + (@as(f32, @floatFromInt(i)) + 0.5) * step, .y = y0 + (@as(f32, @floatFromInt(j)) + 0.5) * step };
            // Clamp spreadT to [0, 1] and reject non-finite values so `@intFromFloat` cannot panic on NaN/Inf.
            const c: [4]u8 = if (conicalT(gr, inv.apply(dp))) |t| blk: {
                const u = std.math.clamp(spreadT(gr.spread, t), 0, 1);
                break :blk lut[@intFromFloat(@round(u * (lut_size - 1)))];
            } else .{ 0, 0, 0, 0 };
            @memcpy(pixels[(j * pw + i) * 4 ..][0..4], &c);
        };
        const bmp = try s.dc.createBitmapFrom(.{ .width = pw, .height = ph }, pixels, pw * 4);
        defer win.release(bmp);
        // Bitmap pixels to device pixels, then to the drawing call's coordinates.
        const world_inv = area.world.invert() orelse return s.dc.createSolidBrush(clear, 0);
        const bt = g.Matrix.scale(step, step).then(g.Matrix.translate(x0, y0)).then(world_inv);
        return s.dc.createImageBrush(@ptrCast(bmp), .{
            .source = .{ .left = 0, .top = 0, .right = @floatFromInt(pw), .bottom = @floatFromInt(ph) },
            .extend_x = d2d.EXTEND_MODE_CLAMP,
            .extend_y = d2d.EXTEND_MODE_CLAMP,
        }, .{ .opacity = opacity, .transform = toD2D(bt) });
    }

    /// Draws a run in a colour font as its layers (COLR outlines in their colours, bitmap
    /// and SVG glyphs; outline layers with the text's brush). False if it has no colour
    /// glyphs (or Windows can't tell), to be drawn as usual.
    fn drawColorGlyphs(s: *State, face_idx: u32, origin: d2d.Point2F, run: *const d2d.GlyphRun, text_brush: *d2d.Brush, opacity: f32, world: g.Matrix) Error!bool {
        if (!s.shared.isColorFace(face_idx, run.font_face)) return false;
        const f4 = s.shared.getDWrite4() orelse return false;
        const formats = win.dwrite.GLYPH_IMAGE_TRUETYPE | win.dwrite.GLYPH_IMAGE_CFF | win.dwrite.GLYPH_IMAGE_COLR |
            win.dwrite.GLYPH_IMAGE_SVG | win.dwrite.GLYPH_IMAGE_PNG | win.dwrite.GLYPH_IMAGE_JPEG |
            win.dwrite.GLYPH_IMAGE_TIFF | win.dwrite.GLYPH_IMAGE_PREMULTIPLIED_B8G8R8A8;
        const wm = toD2D(world);
        var it: ?*win.dwrite.ColorGlyphRunEnumerator1 = null;
        const hr = f4.vtbl.TranslateColorGlyphRun(f4, origin, run, null, formats, 0, &wm, 0, &it);
        if (hr == win.dwrite.E_NOCOLOR or !win.base.succeeded(hr) or it == null) return false;
        defer win.release(it.?);
        const dc4 = win.base.query(d2d.DeviceContext4, s.dc);
        defer if (dc4) |x| win.release(x);
        while (true) {
            var more: win.base.BOOL = 0;
            if (!win.base.succeeded(it.?.vtbl.MoveNext(it.?, &more)) or more == 0) break;
            var cur: ?*const win.dwrite.ColorGlyphRun1 = null;
            if (!win.base.succeeded(it.?.vtbl.GetCurrentRun1(it.?, &cur)) or cur == null) break;
            const layer = cur.?;
            const at: d2d.Point2F = .{ .x = layer.baseline_x, .y = layer.baseline_y };
            // The format is a set of flags (a COLR layer is TrueType outlines plus COLR).
            const fmt = layer.format;
            if (fmt == 0) continue; // no image (DirectWrite reports such a run first)
            const bitmaps = win.dwrite.GLYPH_IMAGE_PNG | win.dwrite.GLYPH_IMAGE_JPEG | win.dwrite.GLYPH_IMAGE_TIFF | win.dwrite.GLYPH_IMAGE_PREMULTIPLIED_B8G8R8A8;
            if (fmt & win.dwrite.GLYPH_IMAGE_SVG != 0) {
                if (dc4) |x| x.vtbl.DrawSvgGlyphRun(x, at, &layer.glyph_run, text_brush, null, 0, 0);
            } else if (fmt & bitmaps != 0) {
                if (dc4) |x| x.vtbl.DrawColorBitmapGlyphRun(x, fmt & bitmaps, at, &layer.glyph_run, 0, 0);
            } else if (fmt & win.dwrite.GLYPH_IMAGE_COLR != 0 and layer.palette_index != 0xFFFF) {
                const c = layer.run_color;
                const lb = try s.dc.createSolidBrush(.{ .r = c.r, .g = c.g, .b = c.b, .a = c.a }, opacity);
                defer win.release(lb);
                s.dc.drawGlyphRun(at, &layer.glyph_run, lb);
            } else s.dc.drawGlyphRun(at, &layer.glyph_run, text_brush);
        }
        return true;
    }

    fn setTransform(s: *State, m: g.Matrix) void {
        s.dc.setTransform(toD2D(m.then(s.base)));
    }
};

/// Whether a radial gradient is beyond Direct2D's brush: that draws a zero focal radius with
/// the focal point strictly inside the circle (where SVG 1.1 and 2 agree).
fn needsConical(gr: dr.Gradient) bool {
    if (gr.fr > 0) return true;
    const d = gr.p2.sub(gr.p1);
    return @sqrt(d.x * d.x + d.y * d.y) >= gr.r * 0.999;
}

/// The gradient position at gradient-space point `p` (SVG 2 / canvas two-circle radial
/// gradient): the largest t whose circle, interpolated from the focal circle (t = 0) to the
/// end circle (t = 1) with a radius of at least 0, passes through p; null if none does.
fn conicalT(gr: dr.Gradient, p: g.Point) ?f32 {
    const cd = gr.p1.sub(gr.p2);
    const dr_ = gr.r - gr.fr;
    const e = p.sub(gr.p2);
    const a = cd.x * cd.x + cd.y * cd.y - dr_ * dr_;
    const b = e.x * cd.x + e.y * cd.y + gr.fr * dr_;
    const c = e.x * e.x + e.y * e.y - gr.fr * gr.fr;
    if (@abs(a) < 1e-9) {
        if (@abs(b) < 1e-12) return null;
        const t = c / (2 * b);
        return if (std.math.isFinite(t) and gr.fr + t * dr_ >= 0) t else null;
    }
    const disc = b * b - a * c;
    if (!std.math.isFinite(disc) or disc < 0) return null;
    const sq = @sqrt(disc);
    const t1 = (b + sq) / a;
    const t2 = (b - sq) / a;
    const hi = @max(t1, t2);
    const lo = @min(t1, t2);
    if (std.math.isFinite(hi) and gr.fr + hi * dr_ >= 0) return hi;
    if (std.math.isFinite(lo) and gr.fr + lo * dr_ >= 0) return lo;
    return null;
}

fn spreadT(spread: dr.Spread, t: f32) f32 {
    // Guard non-finite `t` so `@floor(inf)` cannot produce NaN in `.repeat`/`.reflect`.
    if (!std.math.isFinite(t)) return 0;
    const res = switch (spread) {
        .pad => std.math.clamp(t, 0, 1),
        .repeat => t - @floor(t),
        .reflect => blk: {
            const m = t - 2 * @floor(t / 2);
            break :blk if (m > 1) 2 - m else m;
        },
    };
    return if (std.math.isFinite(res)) std.math.clamp(res, 0, 1) else 0;
}

const lut_size = 1024;

/// Premultiplied BGRA colours of a gradient's stops at lut_size positions over [0, 1]
/// (interpolated in sRGB between straight colours, as Direct2D's stops are).
fn gradientLut(gr: dr.Gradient) [lut_size][4]u8 {
    var out: [lut_size][4]u8 = undefined;
    const stops = gr.stops;
    for (&out, 0..) |*px, k| {
        const t: f32 = @as(f32, @floatFromInt(k)) / (lut_size - 1);
        var col = stops[stops.len - 1].color;
        if (t <= stops[0].offset) {
            col = stops[0].color;
        } else for (stops[1..], 1..) |st, n| {
            if (t <= st.offset) {
                const prev = stops[n - 1];
                const span = st.offset - prev.offset;
                const f = if (span > 0) (t - prev.offset) / span else 1;
                col = .{
                    .r = prev.color.r + (st.color.r - prev.color.r) * f,
                    .g = prev.color.g + (st.color.g - prev.color.g) * f,
                    .b = prev.color.b + (st.color.b - prev.color.b) * f,
                    .a = prev.color.a + (st.color.a - prev.color.a) * f,
                };
                break;
            }
        }
        const a = std.math.clamp(col.a, 0, 1);
        px.* = .{
            @intFromFloat(@round(std.math.clamp(col.b, 0, 1) * a * 255)),
            @intFromFloat(@round(std.math.clamp(col.g, 0, 1) * a * 255)),
            @intFromFloat(@round(std.math.clamp(col.r, 0, 1) * a * 255)),
            @intFromFloat(@round(a * 255)),
        };
    }
    return out;
}

/// A closed path geometry with no figures. (Direct2D fails EndDraw, or crashes in
/// CombineWithGeometry, on a path geometry that was never opened and closed.)
fn emptyGeometry(factory: *d2d.Factory1) Error!*d2d.Geometry {
    const geo = try factory.createPathGeometry();
    errdefer win.release(geo);
    const sink = try geo.open();
    defer win.release(sink);
    try sink.close();
    return geo.geometry();
}

fn combine(factory: *d2d.Factory1, a: *d2d.Geometry, b: *d2d.Geometry, mode: u32) Error!*d2d.Geometry {
    const out = try factory.createPathGeometry();
    errdefer win.release(out);
    const sink = try out.open();
    defer win.release(sink);
    try a.combine(b, mode, sink);
    try sink.close();
    return out.geometry();
}

pub fn play(d: *dr.Drawing, dc: *d2d.DeviceContext, transform: g.Matrix) Error!void {
    return playWith(d, dc, transform, .{});
}

pub fn playWith(d: *dr.Drawing, dc: *d2d.DeviceContext, transform: g.Matrix, options: Options) Error!void {
    const factory = dc.factory();
    defer win.release(factory);
    const gpa = d.arena.child_allocator;
    try d.cache.prepare(gpa, factory, d);

    const saved_transform = dc.getTransform();
    const saved_text_aa = dc.textAntialiasMode();
    const saved_params = dc.textRenderingParams();
    defer if (saved_params) |p| win.release(p);

    // ClearType is wrong for transformed or composited text.
    if (saved_text_aa != d2d.TEXT_ANTIALIAS_MODE_GRAYSCALE) dc.setTextAntialiasMode(d2d.TEXT_ANTIALIAS_MODE_GRAYSCALE);

    var aux: Aux = .{};
    defer aux.deinit();
    var shared: Shared = .{ .saved_params = saved_params };
    defer shared.deinit();
    var s: State = .{ .d = d, .dc = dc, .factory = factory, .base = transform, .gpa = gpa, .cmds = d.commands.items, .shared = &shared, .opts = &options };
    if (options.limits.deadline_ns > 0) {
        var now: i64 = 0;
        var freq: i64 = 0;
        _ = win.base.QueryPerformanceCounter(&now);
        _ = win.base.QueryPerformanceFrequency(&freq);
        const ticks: f64 = @as(f64, @floatFromInt(options.limits.deadline_ns)) * @as(f64, @floatFromInt(freq)) / 1e9;
        s.deadline = now + @as(i64, @intFromFloat(@min(ticks, 9e18)));
    }
    defer {
        s.releaseSolidBrush();
        dc.setTransform(saved_transform);
        if (saved_text_aa != d2d.TEXT_ANTIALIAS_MODE_GRAYSCALE) dc.setTextAntialiasMode(saved_text_aa);
        if (s.params_dirty) dc.setTextRenderingParams(saved_params);
    }
    try playRange(&s, 0, d.commands.items.len, &aux, 0);
}

fn needsArea(d: *const dr.Drawing, paint: dr.Paint) bool {
    return switch (paint) {
        .gradient => |gi| blk: {
            const gr = d.gradients.items[gi];
            break :blk gr.kind == .radial and needsConical(gr);
        },
        else => false,
    };
}

/// Device contexts for recording filtered content, one per nesting level (a context that is
/// recording can't record another list at the same time).
const Aux = struct {
    dcs: [8]?*d2d.DeviceContext = @splat(null),
    fn get(self: *Aux, main: *d2d.DeviceContext, level: usize) Error!?*d2d.DeviceContext {
        if (level >= self.dcs.len) return null;
        if (self.dcs[level]) |x| return x;
        const dev = main.device();
        defer win.release(dev);
        const c = try dev.createDeviceContext();
        c.setTextAntialiasMode(d2d.TEXT_ANTIALIAS_MODE_GRAYSCALE);
        self.dcs[level] = c;
        return c;
    }
    fn deinit(self: *Aux) void {
        for (self.dcs) |x| if (x) |c| win.release(c);
    }
};

/// Outline rendering params from the shared DirectWrite factory, or null (defaults).
fn outlineParams() ?*anyopaque {
    const f = win.dwrite.Factory2.create() catch return null;
    defer win.release(f);
    return f.outlineRenderingParams() catch null;
}

fn matchingPop(cmds: []const dr.Command, open: usize) usize {
    var depth: usize = 0;
    var i = open;
    while (i < cmds.len) : (i += 1) switch (cmds[i]) {
        .push_filter => depth += 1,
        .pop_filter => {
            depth -= 1;
            if (depth == 0) return i;
        },
        else => {},
    };
    return cmds.len;
}

/// Index of `mask_content` and `pop_mask` for the `push_mask` at `open`.
fn maskParts(cmds: []const dr.Command, open: usize) [2]usize {
    var depth: usize = 0;
    var content: usize = cmds.len;
    var i = open;
    while (i < cmds.len) : (i += 1) switch (cmds[i]) {
        .push_mask => depth += 1,
        .mask_content => if (depth == 1) {
            content = i;
        },
        .pop_mask => {
            depth -= 1;
            if (depth == 0) return .{ content, i };
        },
        else => {},
    };
    return .{ @min(content, cmds.len), cmds.len };
}

/// Plays commands [from, to) into a new command list on an auxiliary context.
fn recordRange(s: *State, rec: *d2d.DeviceContext, from: usize, to: usize, aux: *Aux, level: usize) Error!*d2d.CommandList {
    return recordOver(s, rec, null, from, to, aux, level);
}

/// recordRange over an image (device space) drawn first.
fn recordOver(s: *State, rec: *d2d.DeviceContext, under: ?*d2d.Image, from: usize, to: usize, aux: *Aux, level: usize) Error!*d2d.CommandList {
    const list = try rec.createCommandList();
    errdefer win.release(list);
    rec.setTarget(list.image());
    rec.beginDraw();
    if (under) |img| {
        rec.setTransform(.identity);
        rec.drawImage(img);
    }
    var sub = s.fork();
    defer {
        if (sub.params_dirty) rec.setTextRenderingParams(s.shared.saved_params);
        sub.releaseSolidBrush();
    }
    sub.dc = rec;
    if (s.shared.saved_params) |p| rec.setTextRenderingParams(p);
    const recorded = playRange(&sub, from, to, aux, level + 1);
    rec.endDraw() catch {};
    rec.setTarget(null);
    try recorded;
    try list.close();
    return list;
}

/// A filter's result, and what has to stay alive until it's drawn.
const FilterRun = struct {
    output: *d2d.Image,
    /// The device transform to draw `output` with.
    rest: g.Matrix,
    graph: filter.Graph,
    lists: std.ArrayList(*d2d.CommandList) = .empty,
    gpa: std.mem.Allocator,

    fn deinit(r: *FilterRun) void {
        for (r.lists.items) |l| win.release(l);
        r.lists.deinit(r.gpa);
        r.graph.release();
    }
};

/// Runs the filter of the `push_filter` group whose content is [from, to): the content and
/// the drawings it needs are recorded on `rec`, and the effect graph built on the main
/// context. `background` is the backdrop (device space), for BackgroundImage.
fn runFilter(s: *State, rec: *d2d.DeviceContext, fg: dr.Command.FilterGroup, from: usize, to: usize, aux: *Aux, level: usize, background: ?*d2d.Image) Error!FilterRun {
    // The filter works in the filtered element's user space. Under rotation or skew its
    // regions aren't device rectangles, so it runs in that space scaled to device
    // resolution (`fs`), and the result is drawn through the rest (`rest`).
    const full = fg.transform.then(s.base);
    var fs = full;
    var rest: g.Matrix = .identity;
    var fsub = s.fork();
    defer fsub.releaseSolidBrush();
    if (@abs(full.b) > 1e-6 or @abs(full.c) > 1e-6) aligned: {
        const sx = @sqrt(full.a * full.a + full.b * full.b);
        const sy = @sqrt(full.c * full.c + full.d * full.d);
        const user = fg.transform.invert() orelse break :aligned;
        if (!(sx > 0) or !(sy > 0)) break :aligned;
        fs = g.Matrix.scale(sx, sy);
        rest = full.pre(g.Matrix.scale(1 / sx, 1 / sy));
        fsub.base = user.then(fs);
    }
    var run: FilterRun = .{ .output = undefined, .rest = rest, .graph = .{ .dc = s.dc, .gpa = s.gpa, .m = fs }, .gpa = s.gpa };
    errdefer run.deinit();
    const flt = &s.d.filters.items[fg.filter];
    // The content, in that space (release COM list if `run.lists.append` fails with OOM).
    const list = try recordRange(&fsub, rec, from, to, aux, level);
    run.lists.append(s.gpa, list) catch |e| {
        win.release(list);
        return e;
    };
    // Drawings in the filtered element's user space: feImage, the paint floods.
    const drawing = struct {
        fn f(st: *State, r: *FilterRun, re: *d2d.DeviceContext, sub0: State, cmds: []const dr.Command, base: g.Matrix, ax: *Aux, lvl: usize) Error!?*d2d.Image {
            if (cmds.len == 0) return null;
            var sub = sub0;
            sub.cmds = cmds;
            sub.base = base;
            const l = try recordRange(&sub, re, 0, cmds.len, ax, lvl);
            r.lists.append(st.gpa, l) catch |e| {
                win.release(l);
                return e;
            };
            return l.image();
        }
    }.f;
    var images: [64]?*d2d.Image = @splat(null);
    for (flt.primitives, 0..) |p, k| {
        if (k >= images.len) break;
        if (p.op != .image) continue;
        images[k] = try drawing(s, &run, rec, fsub, p.op.image.commands, fs, aux, level);
    }
    const fill = try drawing(s, &run, rec, fsub, flt.fill, fs, aux, level);
    const stroke = try drawing(s, &run, rec, fsub, flt.stroke, fs, aux, level);
    // The backdrop in the filter's space.
    var bg = background;
    if (background) |b| if (!std.meta.eql(rest, g.Matrix.identity)) {
        const inv = rest.invert() orelse g.Matrix.identity;
        const l = try recordImages(rec, null, b, inv);
        run.lists.append(s.gpa, l) catch |e| {
            win.release(l);
            return e;
        };
        bg = l.image();
    };
    run.output = try run.graph.build(flt, list.image(), .{ .images = &images, .fill = fill, .stroke = stroke, .background = bg });
    return run;
}

/// A command list of `under` (device space) with `over` drawn on it through `over_t`.
fn recordImages(rec: *d2d.DeviceContext, under: ?*d2d.Image, over: *d2d.Image, over_t: g.Matrix) Error!*d2d.CommandList {
    const list = try rec.createCommandList();
    errdefer win.release(list);
    rec.setTarget(list.image());
    rec.beginDraw();
    if (under) |u| {
        rec.setTransform(.identity);
        rec.drawImage(u);
    }
    rec.setTransform(toD2D(over_t));
    rec.drawImage(over);
    rec.endDraw() catch {};
    rec.setTarget(null);
    try list.close();
    return list;
}

/// The `pop` for the `push` at `open`.
fn matchingGroupPop(cmds: []const dr.Command, open: usize) usize {
    var depth: usize = 0;
    var i = open;
    while (i < cmds.len) : (i += 1) switch (cmds[i]) {
        .push => depth += 1,
        .pop => {
            depth -= 1;
            if (depth == 0) return i;
        },
        else => {},
    };
    return cmds.len;
}

fn matchingBlendPop(cmds: []const dr.Command, open: usize) usize {
    var depth: usize = 0;
    var i = open;
    while (i < cmds.len) : (i += 1) switch (cmds[i]) {
        .push_blend => depth += 1,
        .pop_blend => {
            depth -= 1;
            if (depth == 0) return i;
        },
        else => {},
    };
    return cmds.len;
}

/// Whether [from, to) has content at its own level (not inside a nested group) that needs
/// the backdrop: blended content, or an *allowed* filter using BackgroundImage.
/// Checking `filterAllowedQuiet` here keeps `playRange` <-> `playBlended` from recursing infinitely
/// when a backdrop filter is rejected by quality/size limits.
fn hasDirectBlend(s: *const State, from: usize, to: usize) bool {
    var depth: usize = 0;
    for (s.cmds[from..to]) |c| switch (c) {
        .push_blend => {
            if (depth == 0) return true;
            depth += 1;
        },
        .push_filter => |fg| {
            if (depth == 0 and s.d.filters.items[fg.filter].background and s.filterAllowedQuiet(fg)) return true;
            depth += 1;
        },
        .push, .push_mask => depth += 1,
        .pop, .pop_filter, .pop_mask, .pop_blend => depth -|= 1,
        else => {},
    };
    return false;
}

/// A group with blended content: played in segments. Each blended element is recorded, as is
/// everything before it (over the result so far), and the two are blended; what follows
/// the last one is drawn over the result as usual.
fn playBlended(s: *State, from: usize, to: usize, aux: *Aux, level: usize) Error!void {
    const dc = s.dc;
    const cmds = s.cmds;
    const rec = try aux.get(dc, level);
    var lists: std.ArrayList(*d2d.CommandList) = .empty;
    defer {
        for (lists.items) |l| win.release(l);
        lists.deinit(s.gpa);
    }
    var graph: filter.Graph = .{ .dc = dc, .gpa = s.gpa, .m = s.base };
    defer graph.release();
    var runs: std.ArrayList(FilterRun) = .empty;
    defer {
        for (runs.items) |*r| r.deinit();
        runs.deinit(s.gpa);
    }
    var acc: ?*d2d.Image = null;
    var seg = from;
    var depth: usize = 0;
    var i = from;
    while (i < to) : (i += 1) switch (cmds[i]) {
        .push_blend => |bl| {
            if (depth > 0) {
                depth += 1;
                continue;
            }
            const close = @min(matchingBlendPop(cmds, i), to);
            defer {
                seg = @min(close + 1, to);
                i = close;
            }
            const r = rec orelse {
                // Nested too deep: drawn with normal blending.
                try playRange(s, seg, i, aux, level);
                try playRange(s, i + 1, close, aux, level);
                continue;
            };
            const back = try recordOver(s, r, acc, seg, i, aux, level);
            lists.append(s.gpa, back) catch |e| {
                win.release(back);
                return e;
            };
            const src = try recordRange(s, r, i + 1, close, aux, level);
            lists.append(s.gpa, src) catch |e| {
                win.release(src);
                return e;
            };
            acc = try graph.blend(src.image(), back.image(), bl.mode);
        },
        .push_filter => |fg| {
            if (depth > 0 or !s.d.filters.items[fg.filter].background or !s.filterAllowed(fg)) {
                depth += 1;
                continue;
            }
            // A filter using the backdrop: it gets everything before it, and its result
            // goes over that as usual.
            const close = @min(matchingPop(cmds, i), to);
            defer {
                seg = @min(close + 1, to);
                i = close;
            }
            const r = rec orelse {
                try playRange(s, seg, i, aux, level);
                try playRange(s, i + 1, close, aux, level); // too deep: unfiltered
                continue;
            };
            const back = try recordOver(s, r, acc, seg, i, aux, level);
            lists.append(s.gpa, back) catch |e| {
                win.release(back);
                return e;
            };
            var fr = try runFilter(s, r, fg, i + 1, close, aux, level, back.image());
            runs.append(s.gpa, fr) catch |e| {
                fr.deinit();
                return e;
            };
            const run = &runs.items[runs.items.len - 1];
            const both = try recordImages(r, back.image(), run.output, run.rest);
            lists.append(s.gpa, both) catch |e| {
                win.release(both);
                return e;
            };
            acc = both.image();
        },
        .push, .push_mask => depth += 1,
        .pop, .pop_filter, .pop_mask, .pop_blend => depth -|= 1,
        else => {},
    };
    if (acc) |img| {
        dc.setTransform(.identity);
        dc.drawImage(img);
    }
    if (seg < to) try playRange(s, seg, to, aux, level);
}

fn playRange(s: *State, from: usize, to: usize, aux: *Aux, level: usize) Error!void {
    const d = s.d;
    const dc = s.dc;
    const cmds = s.cmds;
    s.aux = aux;
    s.level = level;
    if (s.needsBackdrop(from, to)) return playBlended(s, from, to, aux, level);
    var depth: u32 = 0;
    defer while (depth > 0) : (depth -= 1) dc.popLayer();
    var i = from;
    while (i < to) : (i += 1) {
        try s.checkDeadline();
        switch (cmds[i]) {
            .fill => |f| {
                const geo = try s.path(f.path);
                const area: ?State.Area = if (needsArea(d, f.paint)) blk: {
                    const world = f.transform.then(s.base);
                    break :blk .{ .bounds = geo.bounds(toD2D(world)) catch .infinite, .world = world };
                } else null;
                const b = try s.brushFor(f.paint, f.opacity, .identity, area);
                defer win.release(b);
                s.setTransform(f.transform);
                dc.fillGeometry(geo, b);
            },
            .stroke => |st| {
                const stroke = d.strokes.items[st.stroke];
                const style = try s.strokeStyle(st.stroke);
                if (stroke.non_scaling) {
                    // Stroke in the drawing's coordinates: transform the geometry, not the pen.
                    const geo = try s.factory.createTransformedGeometry(try s.path(st.path), toD2D(st.transform));
                    defer win.release(geo);
                    const area: ?State.Area = if (needsArea(d, st.paint)) .{
                        .bounds = geo.widenedBounds(stroke.width, style, toD2D(s.base)) catch .infinite,
                        .world = s.base,
                    } else null;
                    const b = try s.brushFor(st.paint, st.opacity, st.transform, area);
                    defer win.release(b);
                    s.setTransform(.identity);
                    dc.drawGeometry(geo, b, stroke.width, style);
                } else {
                    const geo = try s.path(st.path);
                    const area: ?State.Area = if (needsArea(d, st.paint)) blk: {
                        const world = st.transform.then(s.base);
                        break :blk .{ .bounds = geo.widenedBounds(stroke.width, style, toD2D(world)) catch .infinite, .world = world };
                    } else null;
                    const b = try s.brushFor(st.paint, st.opacity, .identity, area);
                    defer win.release(b);
                    s.setTransform(st.transform);
                    dc.drawGeometry(geo, b, stroke.width, style);
                }
            },
            .glyphs => |gl| {
                const run = d.runs.items[gl.run];
                s.setTransform(gl.transform);
                s.setOutline(gl.outline);
                const glyph_run: d2d.GlyphRun = .{
                    .font_face = d.faces.items[run.face],
                    .font_em_size = run.em_size,
                    .glyph_count = @intCast(run.glyphs.len),
                    .glyph_indices = run.glyphs.ptr,
                    .glyph_advances = run.advances.ptr,
                    .glyph_offsets = if (run.offsets.len == 0) null else run.offsets.ptr,
                    .is_sideways = @intFromBool(run.sideways),
                    .bidi_level = @intFromBool(run.rtl),
                };
                const world = gl.transform.then(s.base);
                const area: ?State.Area = if (needsArea(d, gl.paint)) .{
                    .bounds = dc.glyphRunWorldBounds(pt(run.origin), &glyph_run) catch .infinite,
                    .world = world,
                } else null;
                const b = try s.brushFor(gl.paint, gl.opacity, .identity, area);
                defer win.release(b);
                if (!try s.drawColorGlyphs(run.face, pt(run.origin), &glyph_run, b, gl.opacity, world))
                    dc.drawGlyphRun(pt(run.origin), &glyph_run, b);
            },
            .image => |im| {
                const img = d.images.items[im.image];
                if (img.width == 0 or img.height == 0) continue;
                const bmp = try dc.createBitmapFrom(.{ .width = img.width, .height = img.height }, img.pixels, img.width * 4);
                defer win.release(bmp);
                s.setTransform(im.transform);
                dc.drawBitmap(bmp, .{ .left = im.dest.x, .top = im.dest.y, .right = im.dest.right(), .bottom = im.dest.bottom() }, im.opacity, im.nearest);
            },
            .push => |grp| {
                s.setTransform(grp.transform);
                var params: d2d.LayerParameters1 = .{ .opacity = grp.opacity };
                if (grp.clip) |c| {
                    const geo = try s.clip(c);
                    params.geometric_mask = geo;
                    params.content_bounds = geo.bounds(null) catch .infinite;
                }
                // A group is isolated: blended content in it blends with the group's own
                // content only, so it's played as a group of its own.
                const close = @min(matchingGroupPop(cmds, i), to);
                if (s.needsBackdrop(i + 1, close)) {
                    dc.pushLayer(params);
                    defer dc.popLayer();
                    defer i = close;
                    try playRange(s, i + 1, close, aux, level);
                    s.aux = aux;
                    s.level = level;
                    continue;
                }
                dc.pushLayer(params);
                depth += 1;
            },
            .pop => if (depth > 0) {
                dc.popLayer();
                depth -= 1;
            },
            .push_filter => |fg| {
                const close = @min(matchingPop(cmds, i), to);
                defer i = close;
                if (!s.filterAllowed(fg)) {
                    try playRange(s, i + 1, close, aux, level);
                    s.aux = aux;
                    s.level = level;
                    continue;
                }
                const rec = try aux.get(dc, level) orelse {
                    // Nested too deep: draw the content unfiltered.
                    try playRange(s, i + 1, close, aux, level);
                    continue;
                };
                // (A filter using the backdrop is played by playBlended; here it has none.)
                var run = try runFilter(s, rec, fg, i + 1, close, aux, level, null);
                defer run.deinit();
                dc.setTransform(toD2D(run.rest));
                dc.drawImage(run.output);
            },
            .pop_filter => {},
            .push_mask => |mg| {
                const parts = maskParts(cmds, i);
                const content_end = @min(parts[0], to);
                const close = @min(parts[1], to);
                defer i = close;
                const rec = try aux.get(dc, level) orelse {
                    try playRange(s, i + 1, content_end, aux, level); // too deep: unmasked
                    continue;
                };
                const content = try recordRange(s, rec, i + 1, content_end, aux, level);
                defer win.release(content);
                const mask_list = try recordRange(s, rec, @min(content_end + 1, close), close, aux, level);
                defer win.release(mask_list);
                var graph: filter.Graph = .{ .dc = dc, .gpa = s.gpa, .m = mg.transform.then(s.base) };
                defer graph.release();
                const output = try graph.masked(content.image(), mask_list.image(), &d.masks.items[mg.mask]);
                dc.setTransform(.identity);
                dc.drawImage(output);
            },
            .mask_content, .pop_mask => {},
            // Reached only when the blend can't be done (nesting too deep): normal blending.
            .push_blend, .pop_blend => {},
        }
    }
}

pub fn record(d: *dr.Drawing, dc: *d2d.DeviceContext, transform: g.Matrix) Error!*d2d.CommandList {
    const list = try dc.createCommandList();
    errdefer win.release(list);
    const old = dc.target();
    defer {
        dc.setTarget(old);
        if (old) |o| win.release(o);
    }
    dc.setTarget(list.image());
    dc.beginDraw();
    play(d, dc, transform) catch |e| {
        dc.endDraw() catch {};
        return e;
    };
    try dc.endDraw();
    try list.close();
    return list;
}
