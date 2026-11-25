//! `<filter>` elements → `draw.Filter`: the filter region, primitive subregions, inputs and
//! results, units (filterUnits, primitiveUnits), colour spaces, and each primitive's
//! parameters (Filter Effects 1).

const std = @import("std");
const css = @import("css");
const diag = @import("diag");
const draw = @import("draw");
const attrs = @import("attrs.zig");
const style_mod = @import("style.zig");
const build_mod = @import("render.zig");
const Builder = build_mod.Builder;
const Style = style_mod.Style;
const Rect = draw.Rect;
const F = draw.filter;

pub const Outcome = union(enum) {
    /// Draw the element without a filter (bad reference; reported).
    unfiltered,
    /// Don't draw the element (an empty or disabled filter, as the spec says).
    hidden,
    filter: u32,
};

const Ctx = struct {
    b: *Builder,
    filter_el: u32,
    bbox: ?Rect,
    region: Rect,
    obb_primitives: bool,
    names: std.StringHashMapUnmanaged(u32) = .empty,
    prims: std.ArrayList(F.Primitive) = .empty,

    fn a(c: *Ctx) std.mem.Allocator {
        return c.b.alloc();
    }

    fn num(c: *Ctx, el: u32, name: []const u8, default: f32) f32 {
        const v = c.b.doc.attr(el, name) orelse return default;
        return attrs.parseNumber(v) orelse blk: {
            diag.report(c.b.diags, .invalid_value, c.b.loc(el), "invalid {s}=\"{s}\" on <{s}>; using {d}", .{ name, v, c.b.doc.localName(el), default });
            break :blk default;
        };
    }

    /// "a [b]": one or two numbers (the second defaults to the first). Anything else is
    /// reported and the default is used, as browsers and resvg do.
    fn pair(c: *Ctx, el: u32, name: []const u8, default: f32) ?[2]f32 {
        const v = c.b.doc.attr(el, name) orelse return .{ default, default };
        if (parsePair(v)) |p| return p;
        diag.report(c.b.diags, .invalid_value, c.b.loc(el), "invalid {s}=\"{s}\" on <{s}>; using {d}", .{ name, v, c.b.doc.localName(el), default });
        return .{ default, default };
    }

    /// Lengths in primitive units: user units, or fractions of the bounding box.
    fn lenX(c: *const Ctx, v: f32) f32 {
        return if (c.obb_primitives) v * (if (c.bbox) |bb| bb.w else 0) else v;
    }
    fn lenY(c: *const Ctx, v: f32) f32 {
        return if (c.obb_primitives) v * (if (c.bbox) |bb| bb.h else 0) else v;
    }
    fn posX(c: *const Ctx, v: f32) f32 {
        return if (c.obb_primitives) (if (c.bbox) |bb| bb.x + v * bb.w else 0) else v;
    }
    fn posY(c: *const Ctx, v: f32) f32 {
        return if (c.obb_primitives) (if (c.bbox) |bb| bb.y + v * bb.h else 0) else v;
    }

    fn input(c: *Ctx, el: u32, name: []const u8) F.Input {
        const v = attrs.trim(c.b.doc.attr(el, name) orelse return c.previous());
        if (std.mem.eql(u8, v, "SourceGraphic")) return .source_graphic;
        if (std.mem.eql(u8, v, "SourceAlpha")) return .source_alpha;
        if (std.mem.eql(u8, v, "BackgroundImage") or std.mem.eql(u8, v, "BackgroundAlpha") or std.mem.eql(u8, v, "FillPaint") or std.mem.eql(u8, v, "StrokePaint")) {
            c.b.reportOnce(.unsupported, c.b.loc(el), v, "filter input {s} is not supported; transparent instead", .{v});
            return .transparent;
        }
        if (c.names.get(v)) |i| return .{ .result = i };
        // A reference to a result that doesn't exist (yet) means the default input.
        return c.previous();
    }

    fn previous(c: *const Ctx) F.Input {
        return if (c.prims.items.len == 0) .source_graphic else .{ .result = @intCast(c.prims.items.len - 1) };
    }

    /// The default subregion (Filter Effects §9.3): the union of the inputs' subregions;
    /// the filter region for primitives without inputs or with a source input.
    fn defaultRegion(c: *Ctx, el: u32) Rect {
        const tag = c.b.doc.tag(el);
        switch (tag) {
            // feTile is special: it replicates its input over the whole region.
            .feFlood, .feTurbulence, .feImage, .feTile => return c.region,
            .feMerge => {
                var acc: ?Rect = null;
                var it = c.b.doc.children(el);
                while (it.next()) |n| if (c.b.doc.tag(n) == .feMergeNode) {
                    const r = c.inputRegion(c.input(n, "in")) orelse return c.region;
                    acc = Rect.unite(acc, r);
                };
                return acc orelse c.region;
            },
            else => {},
        }
        const r1 = c.inputRegion(c.input(el, "in")) orelse return c.region;
        const two = switch (tag) {
            .feComposite, .feBlend, .feDisplacementMap => true,
            else => false,
        };
        if (!two) return r1;
        const r2 = c.inputRegion(c.input(el, "in2")) orelse return c.region;
        return Rect.unite(r1, r2);
    }

    fn inputRegion(c: *const Ctx, in: F.Input) ?Rect {
        return switch (in) {
            .result => |i| c.prims.items[i].region,
            else => null,
        };
    }

    /// The subregion of a primitive (Filter Effects §9.3).
    fn subregion(c: *Ctx, el: u32, s: *const Style) Rect {
        var r = c.defaultRegion(el);
        const fields = [_]struct { name: []const u8, axis: Builder.Axis }{
            .{ .name = "x", .axis = .x }, .{ .name = "y", .axis = .y }, .{ .name = "width", .axis = .x }, .{ .name = "height", .axis = .y },
        };
        var vals: [4]?f32 = .{ null, null, null, null };
        for (fields, 0..) |f, i| {
            const v = c.b.doc.attr(el, f.name) orelse continue;
            const l = attrs.parseLength(v) orelse continue;
            if (c.obb_primitives) {
                const frac = if (l.unit == .percent) l.value / 100 else l.value;
                const bb = c.bbox orelse continue;
                vals[i] = switch (i) {
                    0 => bb.x + frac * bb.w,
                    1 => bb.y + frac * bb.h,
                    2 => frac * bb.w,
                    else => frac * bb.h,
                };
            } else vals[i] = c.b.length(l, f.axis, s);
        }
        if (vals[0]) |x| r.x = x;
        if (vals[1]) |y| r.y = y;
        if (vals[2]) |w| r.w = w;
        if (vals[3]) |h| r.h = h;
        // Results never extend past the filter region.
        const x0 = @max(r.x, c.region.x);
        const y0 = @max(r.y, c.region.y);
        const x1 = @min(r.right(), c.region.right());
        const y1 = @min(r.bottom(), c.region.bottom());
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }

    fn color(s: *const Style, c: css.Color, opacity: f32) F.Color {
        const rgba = s.resolve(c);
        return .{ .r = rgba.r, .g = rgba.g, .b = rgba.b, .a = rgba.a * opacity };
    }

    fn add(c: *Ctx, el: u32, region: Rect, linear: bool, op: F.Op) !void {
        try c.prims.append(c.a(), .{ .region = region, .linear = linear, .op = op });
        if (c.b.doc.attr(el, "result")) |name| {
            const n = attrs.trim(name);
            if (n.len > 0) try c.names.put(c.b.scratch, n, @intCast(c.prims.items.len - 1));
        }
    }
};

/// An attribute on the filter or, through `href`, on the filter it refers to.
fn filterAttr(b: *Builder, el: u32, name: []const u8) ?[]const u8 {
    var cur = el;
    var depth: u32 = 0;
    while (depth < 16) : (depth += 1) {
        if (b.doc.attr(cur, name)) |v| return v;
        const next = b.doc.href(cur) orelse return null;
        if (b.doc.tag(next) != .filter or next == el) return null;
        cur = next;
    }
    return null;
}

pub fn build(b: *Builder, id: []const u8, user: u32, user_style: *const Style) build_mod.Error!Outcome {
    const el = b.doc.byId(id) orelse {
        diag.reportFallback(b.diags, .reference, b.loc(user), "filter '#{s}' doesn't exist", .{id}, "not rendered", .{});
        return .hidden;
    };
    if (b.doc.tag(el) != .filter) {
        diag.reportFallback(b.diags, .reference, b.loc(user), "'#{s}' is a <{s}>, not a <filter>", .{ id, b.doc.localName(el) }, "not rendered", .{});
        return .hidden;
    }
    const fs = try b.styler.originalStyle(el);
    const bbox = try b.bboxOf(user, user_style);

    // The filter region.
    const obb = !std.mem.eql(u8, attrs.trim(filterAttr(b, el, "filterUnits") orelse ""), "userSpaceOnUse");
    var region: Rect = undefined;
    const defaults = [_][]const u8{ "-10%", "-10%", "120%", "120%" };
    const names = [_][]const u8{ "x", "y", "width", "height" };
    var v: [4]f32 = undefined;
    for (names, 0..) |n, i| {
        const raw = filterAttr(b, el, n) orelse defaults[i];
        const l = attrs.parseLength(raw) orelse attrs.parseLength(defaults[i]).?;
        if (obb) {
            const bb = bbox orelse return .hidden;
            const frac = if (l.unit == .percent) l.value / 100 else l.value;
            v[i] = switch (i) {
                0 => bb.x + frac * bb.w,
                1 => bb.y + frac * bb.h,
                2 => frac * bb.w,
                else => frac * bb.h,
            };
        } else v[i] = b.length(l, if (i % 2 == 0) .x else .y, fs);
    }
    region = .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] };
    if (!(region.w > 0) or !(region.h > 0)) return .hidden; // disabled: not rendered

    // Primitives: from this filter, or the first filter in the href chain that has any.
    var prim_parent = el;
    var depth: u32 = 0;
    while (depth < 16 and firstPrimitive(b, prim_parent) == null) : (depth += 1) {
        const next = b.doc.href(prim_parent) orelse break;
        if (b.doc.tag(next) != .filter or next == el) break;
        prim_parent = next;
    }

    var c: Ctx = .{
        .b = b,
        .filter_el = el,
        .bbox = bbox,
        .region = region,
        .obb_primitives = std.mem.eql(u8, attrs.trim(filterAttr(b, el, "primitiveUnits") orelse ""), "objectBoundingBox"),
    };
    var it = b.doc.children(prim_parent);
    while (it.next()) |p| {
        if (try primitive(&c, p) == .invalid) return .hidden;
    }
    if (c.prims.items.len == 0) return .hidden; // an empty filter makes the element transparent
    return .{ .filter = try b.d.addFilter(.{ .region = region, .primitives = c.prims.items }) };
}

fn parsePair(v: []const u8) ?[2]f32 {
    var sc: attrs.Scanner = .{ .s = v };
    const x = sc.number() orelse return null;
    sc.skipSep();
    if (sc.atEnd()) return .{ x, x };
    const y = sc.number() orelse return null;
    if (!sc.atEnd()) return null;
    return .{ x, y };
}

fn firstPrimitive(b: *Builder, el: u32) ?u32 {
    var it = b.doc.children(el);
    while (it.next()) |c| if (isPrimitive(b.doc.tag(c))) return c;
    return null;
}

fn isPrimitive(t: @import("names.zig").Tag) bool {
    return switch (t) {
        .feBlend, .feColorMatrix, .feComponentTransfer, .feComposite, .feConvolveMatrix, .feDiffuseLighting, .feDisplacementMap, .feDropShadow, .feFlood, .feGaussianBlur, .feImage, .feMerge, .feMorphology, .feOffset, .feSpecularLighting, .feTile, .feTurbulence => true,
        else => false,
    };
}

const Parsed = enum { ok, skipped, invalid };

fn primitive(c: *Ctx, el: u32) build_mod.Error!Parsed {
    const b = c.b;
    const tag = b.doc.tag(el);
    if (!isPrimitive(tag)) return .skipped;
    const s = try b.styler.originalStyle(el);
    const region = c.subregion(el, s);
    const lin = s.linear_filters;
    switch (tag) {
        .feGaussianBlur => {
            const sd = c.pair(el, "stdDeviation", 0) orelse return .invalid;
            // Negative values disable the blur (the result is the input).
            const sx = if (sd[0] < 0 or sd[1] < 0) 0 else c.lenX(sd[0]);
            const sy = if (sd[0] < 0 or sd[1] < 0) 0 else c.lenY(sd[1]);
            try c.add(el, region, lin, .{ .blur = .{ .in = c.input(el, "in"), .sx = sx, .sy = sy } });
        },
        .feOffset => try c.add(el, region, lin, .{ .offset = .{ .in = c.input(el, "in"), .dx = c.lenX(c.num(el, "dx", 0)), .dy = c.lenY(c.num(el, "dy", 0)) } }),
        .feFlood => try c.add(el, region, lin, .{ .flood = .{ .color = Ctx.color(s, s.flood_color, s.flood_opacity) } }),
        .feComposite => {
            const op_s = attrs.trim(b.doc.attr(el, "operator") orelse "over");
            const op: F.CompositeOp = std.meta.stringToEnum(F.CompositeOp, op_s) orelse .over;
            try c.add(el, region, lin, .{ .composite = .{
                .in = c.input(el, "in"),
                .in2 = c.input(el, "in2"),
                .op = op,
                .k = .{ c.num(el, "k1", 0), c.num(el, "k2", 0), c.num(el, "k3", 0), c.num(el, "k4", 0) },
            } });
        },
        .feMerge => {
            var inputs: std.ArrayList(F.Input) = .empty;
            var it = b.doc.children(el);
            while (it.next()) |n| if (b.doc.tag(n) == .feMergeNode) try inputs.append(c.a(), c.input(n, "in"));
            try c.add(el, region, lin, .{ .merge = .{ .inputs = inputs.items } });
        },
        .feBlend => {
            const mode_s = attrs.trim(b.doc.attr(el, "mode") orelse "normal");
            var buf: [32]u8 = undefined;
            const n = @min(mode_s.len, buf.len);
            for (mode_s[0..n], 0..) |ch, i| buf[i] = if (ch == '-') '_' else ch;
            const mode = std.meta.stringToEnum(F.BlendMode, buf[0..n]) orelse .normal;
            try c.add(el, region, lin, .{ .blend = .{ .in = c.input(el, "in"), .in2 = c.input(el, "in2"), .mode = mode } });
        },
        .feColorMatrix => try c.add(el, region, lin, .{ .color_matrix = .{ .in = c.input(el, "in"), .m = colorMatrix(c, el) } }),
        .feComponentTransfer => {
            var funcs: [4]F.TransferFunc = .{ .identity, .identity, .identity, .identity };
            var it = b.doc.children(el);
            while (it.next()) |f| {
                const ch: usize = switch (b.doc.tag(f)) {
                    .feFuncR => 0,
                    .feFuncG => 1,
                    .feFuncB => 2,
                    .feFuncA => 3,
                    else => continue,
                };
                funcs[ch] = try transferFunc(c, f);
            }
            try c.add(el, region, lin, .{ .transfer = .{ .in = c.input(el, "in"), .funcs = funcs } });
        },
        .feMorphology => {
            const r = c.pair(el, "radius", 0) orelse return .invalid;
            const dilate = std.mem.eql(u8, attrs.trim(b.doc.attr(el, "operator") orelse "erode"), "dilate");
            try c.add(el, region, lin, .{ .morphology = .{ .in = c.input(el, "in"), .dilate = dilate, .rx = c.lenX(r[0]), .ry = c.lenY(r[1]) } });
        },
        .feTile => {
            const in = c.input(el, "in");
            const in_region = switch (in) {
                .result => |i| c.prims.items[i].region,
                else => c.region,
            };
            try c.add(el, region, lin, .{ .tile = .{ .in = in, .in_region = in_region } });
        },
        .feTurbulence => {
            const f = c.pair(el, "baseFrequency", 0) orelse return .invalid;
            if (f[0] < 0 or f[1] < 0) return .invalid;
            const kind = attrs.trim(b.doc.attr(el, "type") orelse "turbulence");
            try c.add(el, region, lin, .{
                .turbulence = .{
                    // Base frequency is per user unit; with objectBoundingBox primitive units, per bbox.
                    .fx = if (c.obb_primitives) f[0] / @max(1e-6, (c.bbox orelse Rect{ .x = 0, .y = 0, .w = 1, .h = 1 }).w) else f[0],
                    .fy = if (c.obb_primitives) f[1] / @max(1e-6, (c.bbox orelse Rect{ .x = 0, .y = 0, .w = 1, .h = 1 }).h) else f[1],
                    .octaves = @intFromFloat(std.math.clamp(@trunc(c.num(el, "numOctaves", 1)), 0, 16)),
                    // The spec's reference code converts the seed to an integer by truncation.
                    .seed = @intFromFloat(@trunc(std.math.clamp(c.num(el, "seed", 0), -1e9, 1e9))),
                    .stitch = std.mem.eql(u8, attrs.trim(b.doc.attr(el, "stitchTiles") orelse ""), "stitch"),
                    .fractal = std.mem.eql(u8, kind, "fractalNoise"),
                },
            });
        },
        .feDisplacementMap => {
            const ch = struct {
                fn f(v: ?[]const u8) u32 {
                    const t = attrs.trim(v orelse "A");
                    return if (std.mem.eql(u8, t, "R")) 0 else if (std.mem.eql(u8, t, "G")) 1 else if (std.mem.eql(u8, t, "B")) 2 else 3;
                }
            }.f;
            try c.add(el, region, lin, .{ .displacement = .{
                .in = c.input(el, "in"),
                .in2 = c.input(el, "in2"),
                .scale = c.lenX(c.num(el, "scale", 0)),
                .x_channel = ch(b.doc.attr(el, "xChannelSelector")),
                .y_channel = ch(b.doc.attr(el, "yChannelSelector")),
            } });
        },
        .feConvolveMatrix => {
            const order = c.pair(el, "order", 3) orelse return .invalid;
            if (order[0] < 1 or order[1] < 1 or order[0] != @floor(order[0]) or order[1] != @floor(order[1])) return .invalid;
            const ox: u32 = @intFromFloat(order[0]);
            const oy: u32 = @intFromFloat(order[1]);
            const kernel = (try attrs.parseNumberList(c.a(), b.doc.attr(el, "kernelMatrix") orelse "")) orelse return .invalid;
            if (kernel.len != ox * oy) return .invalid;
            var sum: f32 = 0;
            for (kernel) |k| sum += k;
            var divisor = c.num(el, "divisor", if (sum == 0) 1 else sum);
            if (divisor == 0) divisor = 1;
            const tx = c.num(el, "targetX", @floor(@as(f32, @floatFromInt(ox)) / 2));
            const ty = c.num(el, "targetY", @floor(@as(f32, @floatFromInt(oy)) / 2));
            if (tx < 0 or ty < 0 or tx >= @as(f32, @floatFromInt(ox)) or ty >= @as(f32, @floatFromInt(oy))) return .invalid;
            const edge = attrs.trim(b.doc.attr(el, "edgeMode") orelse "duplicate");
            try c.add(el, region, lin, .{ .convolve = .{
                .in = c.input(el, "in"),
                .order_x = ox,
                .order_y = oy,
                .kernel = kernel,
                .divisor = divisor,
                .bias = c.num(el, "bias", 0),
                .target_x = @intFromFloat(tx),
                .target_y = @intFromFloat(ty),
                .preserve_alpha = std.mem.eql(u8, attrs.trim(b.doc.attr(el, "preserveAlpha") orelse "false"), "true"),
                .wrap = !std.mem.eql(u8, edge, "none"),
            } });
        },
        .feDiffuseLighting, .feSpecularLighting => {
            const specular = tag == .feSpecularLighting;
            var light: ?F.Light = null;
            var it = b.doc.children(el);
            while (it.next()) |l| switch (b.doc.tag(l)) {
                .feDistantLight => {
                    light = .{ .distant = .{ .azimuth = c.num(l, "azimuth", 0), .elevation = c.num(l, "elevation", 0) } };
                    break;
                },
                .fePointLight => {
                    light = .{ .point = .{ .x = c.posX(c.num(l, "x", 0)), .y = c.posY(c.num(l, "y", 0)), .z = c.lenX(c.num(l, "z", 0)) } };
                    break;
                },
                .feSpotLight => {
                    const cone: ?f32 = if (b.doc.attr(l, "limitingConeAngle") != null) @abs(c.num(l, "limitingConeAngle", 90)) else null;
                    light = .{ .spot = .{
                        .x = c.posX(c.num(l, "x", 0)),
                        .y = c.posY(c.num(l, "y", 0)),
                        .z = c.lenX(c.num(l, "z", 0)),
                        .px = c.posX(c.num(l, "pointsAtX", 0)),
                        .py = c.posY(c.num(l, "pointsAtY", 0)),
                        .pz = c.lenX(c.num(l, "pointsAtZ", 0)),
                        .exponent = c.num(l, "specularExponent", 1),
                        .cone = cone,
                    } };
                    break;
                },
                else => {},
            };
            const lt = light orelse return .invalid;
            try c.add(el, region, lin, .{ .lighting = .{
                .in = c.input(el, "in"),
                .specular = specular,
                .surface_scale = c.num(el, "surfaceScale", 1),
                .constant = c.num(el, if (specular) "specularConstant" else "diffuseConstant", 1),
                .exponent = std.math.clamp(c.num(el, "specularExponent", 1), 1, 128),
                .color = Ctx.color(s, s.lighting_color, 1),
                .light = lt,
            } });
        },
        .feDropShadow => {
            // Expanded: alpha of `in` → blur → offset → coloured → under `in`.
            const in = c.input(el, "in");
            const sd = c.pair(el, "stdDeviation", 2) orelse return .invalid;
            const first: u32 = @intCast(c.prims.items.len);
            var alpha_m: [20]f32 = @splat(0);
            alpha_m[18] = 1;
            try c.prims.append(c.a(), .{ .region = region, .linear = lin, .op = .{ .color_matrix = .{ .in = in, .m = alpha_m } } });
            try c.prims.append(c.a(), .{ .region = region, .linear = lin, .op = .{ .blur = .{ .in = .{ .result = first }, .sx = if (sd[0] < 0) 0 else c.lenX(sd[0]), .sy = if (sd[1] < 0) 0 else c.lenY(sd[1]) } } });
            try c.prims.append(c.a(), .{ .region = region, .linear = lin, .op = .{ .offset = .{ .in = .{ .result = first + 1 }, .dx = c.lenX(c.num(el, "dx", 2)), .dy = c.lenY(c.num(el, "dy", 2)) } } });
            try c.prims.append(c.a(), .{ .region = region, .linear = lin, .op = .{ .flood = .{ .color = Ctx.color(s, s.flood_color, s.flood_opacity) } } });
            try c.prims.append(c.a(), .{ .region = region, .linear = lin, .op = .{ .composite = .{ .in = .{ .result = first + 3 }, .in2 = .{ .result = first + 2 }, .op = .in } } });
            const inputs = try c.a().alloc(F.Input, 2);
            inputs[0] = .{ .result = first + 4 };
            inputs[1] = in;
            try c.add(el, region, lin, .{ .merge = .{ .inputs = inputs } });
        },
        .feImage => {
            b.reportOnce(.unsupported, b.loc(el), "feImage", "<feImage> is not supported yet; transparent instead", .{});
            try c.add(el, region, lin, .{ .merge = .{ .inputs = &.{} } });
        },
        else => return .skipped,
    }
    return .ok;
}

fn colorMatrix(c: *Ctx, el: u32) [20]f32 {
    const identity: [20]f32 = .{ 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0 };
    const kind = attrs.trim(c.b.doc.attr(el, "type") orelse "matrix");
    const raw = c.b.doc.attr(el, "values");
    const vals = if (raw) |r| (attrs.parseNumberList(c.b.scratch, r) catch null) orelse null else null;
    if (std.mem.eql(u8, kind, "saturate")) {
        var sat: f32 = 1;
        if (vals) |v| if (v.len == 1) {
            sat = v[0];
        };
        sat = std.math.clamp(sat, 0, 1); // outside 0..1 is undefined; clamped as resvg does
        const s = sat;
        return .{
            0.213 + 0.787 * s, 0.715 - 0.715 * s, 0.072 - 0.072 * s, 0, 0,
            0.213 - 0.213 * s, 0.715 + 0.285 * s, 0.072 - 0.072 * s, 0, 0,
            0.213 - 0.213 * s, 0.715 - 0.715 * s, 0.072 + 0.928 * s, 0, 0,
            0,                 0,                 0,                 1, 0,
        };
    }
    if (std.mem.eql(u8, kind, "hueRotate")) {
        var deg: f32 = 0;
        if (vals) |v| if (v.len == 1) {
            deg = v[0];
        };
        const r = std.math.degreesToRadians(deg);
        const cs = @cos(r);
        const sn = @sin(r);
        return .{
            0.213 + cs * 0.787 - sn * 0.213, 0.715 - cs * 0.715 - sn * 0.715, 0.072 - cs * 0.072 + sn * 0.928, 0, 0,
            0.213 - cs * 0.213 + sn * 0.143, 0.715 + cs * 0.285 + sn * 0.140, 0.072 - cs * 0.072 - sn * 0.283, 0, 0,
            0.213 - cs * 0.213 - sn * 0.787, 0.715 - cs * 0.715 + sn * 0.715, 0.072 + cs * 0.928 + sn * 0.072, 0, 0,
            0,                               0,                               0,                               1, 0,
        };
    }
    if (std.mem.eql(u8, kind, "luminanceToAlpha")) {
        return .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0.2125, 0.7154, 0.0721, 0, 0 };
    }
    if (vals) |v| if (v.len == 20) {
        var m: [20]f32 = undefined;
        @memcpy(&m, v[0..20]);
        return m;
    };
    return identity;
}

fn transferFunc(c: *Ctx, el: u32) !F.TransferFunc {
    const kind = attrs.trim(c.b.doc.attr(el, "type") orelse "identity");
    if (std.mem.eql(u8, kind, "table") or std.mem.eql(u8, kind, "discrete")) {
        const vals = (try attrs.parseNumberList(c.a(), c.b.doc.attr(el, "tableValues") orelse "")) orelse &.{};
        if (vals.len == 0) return .identity;
        return if (kind[0] == 't') .{ .table = vals } else .{ .discrete = vals };
    }
    if (std.mem.eql(u8, kind, "linear")) return .{ .linear = .{ .slope = c.num(el, "slope", 1), .intercept = c.num(el, "intercept", 0) } };
    if (std.mem.eql(u8, kind, "gamma")) return .{ .gamma = .{ .amplitude = c.num(el, "amplitude", 1), .exponent = c.num(el, "exponent", 1), .offset = c.num(el, "offset", 0) } };
    return .identity;
}
