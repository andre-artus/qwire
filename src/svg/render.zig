//! The build stage: styled tree → `Drawing`. Units and percentages resolved, viewBox and
//! preserveAspectRatio applied, `use` instantiated, shapes turned into path data, paint
//! servers resolved, markers placed, clip paths built, text laid out (text.zig).

const std = @import("std");
const win = @import("win");
const css = @import("css");
const diag = @import("diag");
const draw = @import("draw");
const font = @import("font");
const names = @import("names.zig");
const attrs = @import("attrs.zig");
const document = @import("document.zig");
const style_mod = @import("style.zig");
const text = @import("text.zig");
const filters = @import("filters.zig");
const Document = document.Document;
const Style = style_mod.Style;
const Tag = names.Tag;
const Matrix = draw.Matrix;
const Point = draw.Point;
const Rect = draw.Rect;
const Length = css.Length;

pub const Options = struct {
    theme: style_mod.Theme = .{},
    /// The viewport in CSS px; null uses the document's intrinsic size.
    viewport: ?[2]f32 = null,
    diagnostics: ?*diag.Diagnostics = null,
    /// Checked between elements; set it from another thread to stop building.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Loads external files (`<image href="photo.png">`). Without one, only data URIs work:
    /// the library never touches the file system or network itself.
    resolver: ?Resolver = null,
    /// What `text-rendering: auto` means: false draws text as DirectWrite renders it (hinted,
    /// as browsers do on Windows); true draws glyphs as plain outlines, as resvg does.
    outline_text: bool = false,
};

pub const Resolver = struct {
    context: ?*anyopaque = null,
    /// The bytes `href` refers to (allocated with `gpa`; the caller frees them), or null.
    read: *const fn (context: ?*anyopaque, href: []const u8, gpa: std.mem.Allocator) ?[]u8,
};

pub const Error = error{ OutOfMemory, Canceled, LimitExceeded } || font.Fonts.Error;

pub fn build(doc: *const Document, gpa: std.mem.Allocator, fonts: *font.Fonts, wic: ?*win.wic.Factory, options: Options) Error!draw.Drawing {
    const size = options.viewport orelse intrinsicSize(doc);
    var d: draw.Drawing = .init(gpa);
    errdefer d.deinit();
    d.width = size[0];
    d.height = size[1];

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var styler = try style_mod.Styler.init(doc, gpa, scratch.allocator(), options.theme, size, options.diagnostics);
    defer styler.deinit();

    var b: Builder = .{
        .doc = doc,
        .gpa = gpa,
        .styler = &styler,
        .fonts = fonts,
        .d = &d,
        .scratch = scratch.allocator(),
        .diags = options.diagnostics,
        .cancel = options.cancel,
        .viewport = size,
        .initial_viewport = size,
        .wic = wic,
        .resolver = options.resolver,
        .outline_text = options.outline_text,
    };
    defer b.pb.deinit(gpa);
    styler.font_unit = .{ .ctx = &b, .measure = Builder.fontUnit };
    const initial = styler.initial();
    try b.renderRoot(doc.root, &initial, .identity);
    return d;
}

/// CSS px from width/height, else the viewBox, else 300 × 150 (SVG 2 §8.2, CSS 2 §10.3.2).
pub fn intrinsicSize(doc: *const Document) [2]f32 {
    const root = doc.root;
    return sizeFromAttrs(doc.attr(root, "width"), doc.attr(root, "height"), doc.attr(root, "viewBox"));
}

/// `intrinsicSize` from the root's raw attribute values (shared with `probe.zig`).
pub fn sizeFromAttrs(width: ?[]const u8, height: ?[]const u8, view_box: ?[]const u8) [2]f32 {
    const w = absoluteLengthAttr(width);
    const h = absoluteLengthAttr(height);
    const vb = if (view_box) |v| attrs.parseViewBox(v) else null;
    if (w != null and h != null) return .{ w.?, h.? };
    if (vb) |box| if (box.w > 0 and box.h > 0) {
        if (w) |ww| return .{ ww, ww * box.h / box.w };
        if (h) |hh| return .{ hh * box.w / box.h, hh };
        return .{ box.w, box.h };
    };
    return .{ w orelse 300, h orelse 150 };
}

fn absoluteLengthAttr(value: ?[]const u8) ?f32 {
    const v = value orelse return null;
    const l = attrs.parseLength(v) orelse return null;
    const px = style_mod.absoluteLength(l, 16, 16) orelse return null;
    return if (px > 0) px else null;
}

/// A fill or stroke standing for context-fill or context-stroke: the paint with the style,
/// bounding box, element and transform of the context element it came from.
pub const ContextPaint = struct {
    paint: style_mod.Paint,
    style: *const Style,
    bbox: ?Rect,
    el: u32,
    m: Matrix,
};

pub const PaintContext = struct {
    fill: ?ContextPaint,
    stroke: ?ContextPaint,
};

pub const Builder = struct {
    doc: *const Document,
    /// For the scratch path builder (paths are copied into the drawing's arena).
    gpa: std.mem.Allocator,
    styler: *style_mod.Styler,
    fonts: *font.Fonts,
    d: *draw.Drawing,
    scratch: std.mem.Allocator,
    diags: ?*diag.Diagnostics,
    cancel: ?*const std.atomic.Value(bool),
    /// The nearest viewport's size, for percentages.
    viewport: [2]f32,
    initial_viewport: [2]f32,
    pb: draw.PathBuilder = .{},
    wic: ?*win.wic.Factory = null,
    resolver: ?Resolver = null,
    /// Elements being instantiated (use, markers, clip paths, gradients): cycle detection.
    active: std.AutoHashMapUnmanaged(u32, void) = .empty,
    use_instances: u32 = 0,
    /// SVG documents inside <image> nest this deep at most (an image of itself recurses).
    image_depth: u32 = 0,
    /// What context-fill and context-stroke mean here (inside a marker or a <use>).
    context: ?PaintContext = null,
    /// text-rendering: auto draws outlines (Options.outline_text).
    outline_text: bool = false,
    reported: std.StringHashMapUnmanaged(void) = .empty,

    pub fn alloc(b: *Builder) std.mem.Allocator {
        return b.d.allocator();
    }

    pub fn loc(b: *const Builder, el: u32) diag.Location {
        return b.doc.location(el);
    }

    pub fn reportOnce(b: *Builder, kind: diag.Kind, l: diag.Location, key: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (b.reported.contains(key)) return;
        b.reported.put(b.scratch, b.scratch.dupe(u8, key) catch return, {}) catch return;
        diag.report(b.diags, kind, l, fmt, args);
    }

    pub fn reportOnceText(b: *Builder, el: u32, key: []const u8, comptime msg: []const u8) void {
        b.reportOnce(.unsupported, b.loc(el), key, msg, .{});
    }

    // ------------------------------------------------------------ lengths

    pub const Axis = enum { x, y, other };

    pub fn length(b: *const Builder, l: Length, axis: Axis, s: *const Style) f32 {
        // ch and ex from the font itself (CSS Values 4): the advance of "0", the x-height.
        if (b.styler.fontLength(l, s)) |v| return v;
        const vw = b.viewport[0];
        const vh = b.viewport[1];
        return switch (l.unit) {
            .percent => l.value / 100 * switch (axis) {
                .x => vw,
                .y => vh,
                .other => @sqrt((vw * vw + vh * vh) / 2),
            },
            .vw => l.value / 100 * b.initial_viewport[0],
            .vh => l.value / 100 * b.initial_viewport[1],
            .vmin => l.value / 100 * @min(b.initial_viewport[0], b.initial_viewport[1]),
            .vmax => l.value / 100 * @max(b.initial_viewport[0], b.initial_viewport[1]),
            else => l.value,
        };
    }

    /// 1ch (the advance of "0") or 1ex (the x-height) in the style's first available font;
    /// null if there's no font to measure.
    fn fontUnit(ctx: *const anyopaque, ch: bool, s: *const Style) ?f32 {
        const b: *const Builder = @ptrCast(@alignCast(ctx));
        const face = b.fonts.match(s.font_family, s.font_weight, s.font_style, null, .unknown) catch return null;
        if (!ch) return @as(f32, @floatFromInt(face.metrics.x_height)) * face.scale(s.font_size);
        var gid: [1]u16 = undefined;
        var adv: [1]f32 = undefined;
        font.glyphs(face, &.{'0'}, s.font_size, &gid, &adv) catch return null;
        return if (gid[0] != 0) adv[0] else null;
    }

    /// A length attribute, or `default` if absent or invalid (invalid is reported).
    pub fn lengthAttr(b: *Builder, el: u32, name: []const u8, axis: Axis, s: *const Style, default: f32) f32 {
        const v = b.doc.attr(el, name) orelse return default;
        const l = attrs.parseLength(v) orelse {
            diag.report(b.diags, .invalid_value, b.loc(el), "invalid {s}=\"{s}\" on <{s}>; ignored", .{ name, v, b.doc.localName(el) });
            return default;
        };
        return b.length(l, axis, s);
    }

    pub fn transformAttr(b: *Builder, el: u32, s: *const Style) Matrix {
        const m = b.rawTransform(el, s);
        const o = s.transform_origin orelse return m;
        if (m.isIdentity()) return m;
        // transform-box: view-box (the default for SVG elements): percentages of the viewport.
        const ox = b.length(o[0], .x, s);
        const oy = b.length(o[1], .y, s);
        return Matrix.translate(ox, oy).pre(m).pre(Matrix.translate(-ox, -oy));
    }

    fn rawTransform(b: *Builder, el: u32, s: *const Style) Matrix {
        if (s.transform) |t| return t; // the CSS property overrides the attribute
        const name = switch (b.doc.tag(el)) {
            .linearGradient, .radialGradient => "gradientTransform",
            .pattern => "patternTransform",
            else => "transform",
        };
        const v = b.doc.attr(el, name) orelse return .identity;
        const m = attrs.parseTransform(v) orelse {
            diag.report(b.diags, .invalid_value, b.loc(el), "invalid {s}=\"{s}\"; ignored", .{ name, v });
            return .identity;
        };
        if (!m.isFinite()) return .identity;
        return m;
    }

    // ------------------------------------------------------------ the walk

    fn checkCancel(b: *Builder) Error!void {
        if (b.cancel) |c| if (c.load(.monotonic)) return error.Canceled;
    }

    fn renderRoot(b: *Builder, root: u32, initial: *const Style, outer: Matrix) Error!void {
        if (!b.passesConditions(root)) return;
        const s = try b.styler.compute(root, initial);
        b.styler.root_font_size = s.font_size;
        if (!s.display) return;
        // A width or height of zero disables rendering (negative ones are errors, ignored).
        for ([_][]const u8{ "width", "height" }) |name| {
            if (b.doc.attr(root, name)) |v| if (attrs.parseLength(v)) |l| if (l.value == 0) return;
        }
        const size = b.viewport;
        var m: Matrix = .identity;
        if (b.doc.attr(root, "viewBox")) |v| {
            if (attrs.parseViewBox(v)) |vb| {
                if (vb.w == 0 or vb.h == 0) return; // rendering disabled
                const ar = b.aspectRatio(root);
                m = attrs.viewBoxTransform(vb, ar, size[0], size[1]);
                b.viewport = .{ vb.w, vb.h };
            } else diag.report(b.diags, .invalid_value, b.loc(root), "invalid viewBox=\"{s}\"; ignored", .{v});
        }
        // background-color on the root paints its canvas (CSS: the root element's
        // background), under everything, outside its transform.
        if (s.background) |bg| {
            const c = s.resolve(bg);
            if (c.a > 0) {
                const g = b.gpa;
                b.pb.reset();
                try b.pb.moveTo(g, .{ .x = 0, .y = 0 });
                try b.pb.lineTo(g, .{ .x = size[0], .y = 0 });
                try b.pb.lineTo(g, .{ .x = size[0], .y = size[1] });
                try b.pb.lineTo(g, .{ .x = 0, .y = size[1] });
                try b.pb.close(g);
                const pi = try b.d.addPath(try b.pb.finish(b.alloc(), .nonzero));
                try b.d.add(.{ .fill = .{ .path = pi, .paint = .{ .solid = .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a } }, .transform = outer } });
            }
        }
        // SVG 2: the root's transform applies in the parent's space, outside the viewBox. The
        // outermost <svg> has a CSS box: transform-origin defaults to its centre, and
        // percentages are of its size (not the viewBox's).
        var rt = b.rawTransform(root, &s);
        if (!rt.isIdentity()) {
            const half = css.values.Length{ .value = 50, .unit = .percent };
            const o = s.transform_origin orelse .{ half, half };
            const ox = if (o[0].unit == .percent) o[0].value / 100 * size[0] else b.length(o[0], .x, &s);
            const oy = if (o[1].unit == .percent) o[1].value / 100 * size[1] else b.length(o[1], .y, &s);
            rt = Matrix.translate(ox, oy).pre(rt).pre(Matrix.translate(-ox, -oy));
        }
        m = outer.pre(rt.pre(m));
        const grouped = try b.pushGroup(root, &s, m);
        try b.renderChildren(root, &s, m);
        if (grouped) try b.d.add(.pop);
    }

    pub fn aspectRatio(b: *Builder, el: u32) attrs.AspectRatio {
        const v = b.doc.attr(el, "preserveAspectRatio") orelse return .{};
        return attrs.parseAspectRatio(v) orelse {
            diag.report(b.diags, .invalid_value, b.loc(el), "invalid preserveAspectRatio=\"{s}\"; using xMidYMid meet", .{v});
            return .{};
        };
    }

    pub fn renderChildren(b: *Builder, el: u32, s: *const Style, m: Matrix) Error!void {
        var it = b.doc.children(el);
        while (it.next()) |c| try b.renderElement(c, s, m);
    }

    pub fn renderElement(b: *Builder, el: u32, parent: *const Style, ctm: Matrix) Error!void {
        try b.checkCancel();
        const tag = b.doc.tag(el);
        switch (tag) {
            .text_node => return,
            .unknown => {
                const name = b.doc.localName(el);
                b.reportOnce(.unsupported, b.loc(el), name, "element <{s}> is not supported; not rendered", .{name});
                return;
            },
            .foreignObject => {
                b.reportOnce(.unsupported, b.loc(el), "foreignObject", "<foreignObject> is not supported; not rendered", .{});
                return;
            },
            .tspan, .textPath, .tref => return, // only inside <text>
            .filter, .feBlend, .feColorMatrix, .feComponentTransfer, .feComposite, .feConvolveMatrix, .feDiffuseLighting, .feDisplacementMap, .feDropShadow, .feFlood, .feGaussianBlur, .feImage, .feMerge, .feMorphology, .feOffset, .feSpecularLighting, .feTile, .feTurbulence => return,
            else => if (tag.isNeverRendered()) return,
        }
        if (!b.passesConditions(el)) return;
        const s = try b.styler.compute(el, parent);
        if (!s.display) return;
        const m = ctm.pre(b.transformAttr(el, &s));
        if (!m.isFinite()) return;

        // Filter first (it decides whether the element is drawn at all), applied inside the
        // group: filter, then clipping, masking and opacity (Filter Effects §5).
        var filter_index: ?u32 = null;
        if (s.filter.len > 0) switch (try filters.buildList(b, s.filter, el, &s)) {
            .unfiltered => {},
            .hidden => return,
            .filter => |fi| filter_index = fi,
        };
        var mask_plan: ?MaskPlan = null;
        if (s.mask) |mid| switch (try b.planMask(mid, el, &s)) {
            .unmasked => {},
            .hidden => return,
            .mask => |mp| mask_plan = mp,
        };
        // Nesting, outside in: blending, group (opacity, clip), mask, filter. (On error the
        // whole drawing is discarded, so the closing commands needn't be deferred.)
        const blended = s.blend_mode != .normal;
        if (blended) try b.d.add(.{ .push_blend = .{ .mode = s.blend_mode } });
        const grouped = try b.pushGroup(el, &s, m);
        if (mask_plan) |mp| try b.d.add(.{ .push_mask = .{ .mask = mp.index, .transform = m } });
        if (filter_index) |fi| try b.d.add(.{ .push_filter = .{ .filter = fi, .transform = m } });
        try b.renderContent(el, tag, &s, m);
        if (filter_index != null) try b.d.add(.pop_filter);
        if (mask_plan) |mp| {
            try b.d.add(.mask_content);
            try b.renderMaskContent(mp, m);
            try b.d.add(.pop_mask);
        }
        if (grouped) try b.d.add(.pop);
        if (blended) try b.d.add(.pop_blend);
    }

    fn renderContent(b: *Builder, el: u32, tag: Tag, s_: *const Style, m: Matrix) Error!void {
        const s = s_.*;

        switch (tag) {
            .svg => try b.renderViewport(el, &s, m, null, null),
            .g, .a => try b.renderChildren(el, &s, m),
            .@"switch" => {
                var it = b.doc.children(el);
                while (it.next()) |c| {
                    const ct = b.doc.tag(c);
                    if (ct == .text_node or ct == .unknown or ct.isNeverRendered()) continue;
                    if (b.passesConditions(c)) {
                        try b.renderElement(c, &s, m);
                        break;
                    }
                }
            },
            .use => try b.renderUse(el, &s, m),
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => try b.renderShape(el, &s, m),
            .text => try text.render(b, el, &s, m),
            .image => try b.renderImage(el, &s, m),
            else => {},
        }
    }

    // ------------------------------------------------------------ masks

    pub const MaskPlan = struct {
        index: u32,
        el: u32,
        /// maskContentUnits: identity, or the bounding-box mapping.
        content: Matrix,
        user: u32,
        user_style: *const Style,
        region: Rect,
    };

    const MaskOutcome = union(enum) { unmasked, hidden, mask: MaskPlan };

    fn planMask(b: *Builder, id: []const u8, user: u32, user_style: *const Style) Error!MaskOutcome {
        const el = b.doc.byId(id) orelse {
            diag.reportFallback(b.diags, .reference, b.loc(user), "mask '#{s}' doesn't exist", .{id}, "drawn unmasked", .{});
            return .unmasked;
        };
        if (b.doc.tag(el) != .mask) {
            diag.reportFallback(b.diags, .reference, b.loc(user), "'#{s}' is a <{s}>, not a <mask>", .{ id, b.doc.localName(el) }, "drawn unmasked", .{});
            return .unmasked;
        }
        if (b.active.contains(el)) {
            // Circular references are errors (SVG 2) with no defined outcome: drawn unmasked,
            // as Edge and resvg do (Firefox doesn't draw the element; all three draw a
            // directly self-masked element unmasked).
            diag.reportFallback(b.diags, .reference, b.loc(user), "mask '#{s}' refers to itself", .{id}, "drawn unmasked", .{});
            return .unmasked;
        }
        const ms = try b.styler.originalStyle(el);
        const bbox = try b.bboxOf(user, user_style);
        const obb = !std.mem.eql(u8, attrs.trim(b.doc.attr(el, "maskUnits") orelse ""), "userSpaceOnUse");
        const defaults = [_][]const u8{ "-10%", "-10%", "120%", "120%" };
        const fields = [_][]const u8{ "x", "y", "width", "height" };
        var v: [4]f32 = undefined;
        for (fields, 0..) |n, i| {
            const raw = b.doc.attr(el, n) orelse defaults[i];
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
            } else v[i] = b.length(l, if (i % 2 == 0) .x else .y, ms);
        }
        if (!(v[2] > 0) or !(v[3] > 0)) return .hidden;
        var content: Matrix = .identity;
        if (std.mem.eql(u8, attrs.trim(b.doc.attr(el, "maskContentUnits") orelse ""), "objectBoundingBox")) {
            const bb = bbox orelse return .hidden;
            if (!(bb.w > 0) or !(bb.h > 0)) return .hidden;
            content = .{ .a = bb.w, .d = bb.h, .e = bb.x, .f = bb.y };
        }
        const region: Rect = .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] };
        const index = try b.d.addMask(.{
            .region = region,
            .luminance = !ms.mask_alpha,
            .linear = ms.linear_interpolation,
        });
        return .{ .mask = .{ .index = index, .el = el, .content = content, .user = user, .user_style = user_style, .region = region } };
    }

    /// Whether following `mask` on <mask> elements from `id` reaches a mask being drawn.
    fn maskChainLoops(b: *Builder, id: []const u8) bool {
        var cur = id;
        var steps: usize = 0;
        while (steps < 64) : (steps += 1) {
            const el = b.doc.byId(cur) orelse return false;
            if (b.doc.tag(el) != .mask) return false;
            if (b.active.contains(el)) return true;
            const ms = b.styler.originalStyle(el) catch return false;
            cur = ms.mask orelse return false;
        }
        return true;
    }

    /// The mask's own drawing, in the masked element's user space. A `mask` on the <mask>
    /// element masks this drawing in turn.
    fn renderMaskContent(b: *Builder, plan: MaskPlan, m: Matrix) Error!void {
        if (!try b.enter(plan.el)) return;
        defer b.leave(plan.el);
        const ms = try b.styler.originalStyle(plan.el);
        var nested: ?MaskPlan = null;
        if (ms.mask) |mid| if (b.maskChainLoops(mid)) {
            // As resvg does: a mask's `mask` that leads back to a mask in use is dropped.
            diag.reportFallback(b.diags, .reference, b.loc(plan.el), "mask '#{s}' on this mask leads back to it", .{mid}, "ignored", .{});
        } else switch (try b.planMask(mid, plan.user, plan.user_style)) {
            .unmasked => {},
            .hidden => return,
            .mask => |mp| nested = mp,
        };
        // The mask region, clipped exactly in user space (the player's crop is only the
        // device-space bounding box, too large when rotated).
        const clip = try b.rectClip(plan.region);
        try b.d.add(.{ .push = .{ .clip = clip, .transform = m } });
        defer b.d.add(.pop) catch {};
        if (nested) |n| try b.d.add(.{ .push_mask = .{ .mask = n.index, .transform = m } });
        try b.renderChildren(plan.el, ms, m.pre(plan.content));
        if (nested) |n| {
            try b.d.add(.mask_content);
            try b.renderMaskContent(n, m);
            try b.d.add(.pop_mask);
        }
    }

    /// systemLanguage / requiredExtensions (SVG 2 §5.8.4). requiredFeatures is ignored (always true in SVG 2).
    pub fn passesConditions(b: *Builder, el: u32) bool {
        if (b.doc.attr(el, "requiredExtensions")) |v| if (attrs.trim(v).len > 0) return false;
        if (b.doc.attr(el, "systemLanguage")) |v| {
            var it = std.mem.tokenizeAny(u8, v, ", \t\n\r");
            while (it.next()) |lang| {
                if (std.ascii.eqlIgnoreCase(lang, "en") or std.ascii.startsWithIgnoreCase(lang, "en-")) return true;
            }
            return false;
        }
        return true;
    }

    /// Pushes a layer for opacity and clip-path when the element needs one.
    fn pushGroup(b: *Builder, el: u32, s: *const Style, m: Matrix) Error!bool {
        var clip: ?u32 = null;
        if (s.clip_path) |id| {
            clip = b.buildClip(id, el, s) catch |e| switch (e) {
                error.InvalidReference => null,
                else => |x| return x,
            };
        }
        if (s.opacity >= 1 and clip == null and !s.isolate) return false;
        try b.d.add(.{ .push = .{ .opacity = s.opacity, .clip = clip, .transform = m } });
        return true;
    }

    // ------------------------------------------------------------ viewports and use

    fn renderViewport(b: *Builder, el: u32, s: *const Style, m: Matrix, w_override: ?f32, h_override: ?f32) Error!void {
        const x = if (b.doc.tag(el) == .symbol) 0 else b.lengthAttr(el, "x", .x, s, 0);
        const y = if (b.doc.tag(el) == .symbol) 0 else b.lengthAttr(el, "y", .y, s, 0);
        const w = w_override orelse b.lengthAttr(el, "width", .x, s, b.viewport[0]);
        const h = h_override orelse b.lengthAttr(el, "height", .y, s, b.viewport[1]);
        if (!(w > 0) or !(h > 0)) return;
        var inner = m.pre(Matrix.translate(x, y));
        var vp: [2]f32 = .{ w, h };
        if (b.doc.attr(el, "viewBox")) |v| {
            if (attrs.parseViewBox(v)) |vb| {
                if (vb.w == 0 or vb.h == 0) return;
                inner = inner.pre(attrs.viewBoxTransform(vb, b.aspectRatio(el), w, h));
                vp = .{ vb.w, vb.h };
            } else diag.report(b.diags, .invalid_value, b.loc(el), "invalid viewBox=\"{s}\"; ignored", .{v});
        }
        // Nested viewports clip unless overflow is visible (UA stylesheet: overflow hidden).
        const clip_it = (s.overflow orelse .hidden) == .hidden;
        if (clip_it) {
            const clip = try b.rectClip(.{ .x = x, .y = y, .w = w, .h = h });
            try b.d.add(.{ .push = .{ .clip = clip, .transform = m } });
        }
        const saved = b.viewport;
        b.viewport = vp;
        defer b.viewport = saved;
        try b.renderChildren(el, s, inner);
        if (clip_it) try b.d.add(.pop);
    }

    fn rectClip(b: *Builder, r: Rect) Error!u32 {
        const a = b.alloc();
        const g = b.gpa;
        b.pb.reset();
        try b.pb.moveTo(g, .{ .x = r.x, .y = r.y });
        try b.pb.lineTo(g, .{ .x = r.right(), .y = r.y });
        try b.pb.lineTo(g, .{ .x = r.right(), .y = r.bottom() });
        try b.pb.lineTo(g, .{ .x = r.x, .y = r.bottom() });
        try b.pb.close(g);
        const p = try b.d.addPath(try b.pb.finish(a, .nonzero));
        const items = try a.alloc(draw.ClipItem, 1);
        items[0] = .{ .path = p };
        return b.d.addClip(.{ .items = items });
    }

    pub fn enter(b: *Builder, el: u32) Error!bool {
        const gop = try b.active.getOrPut(b.scratch, el);
        if (gop.found_existing) {
            diag.reportFallback(b.diags, .reference, b.loc(el), "reference cycle through <{s}>", .{b.doc.localName(el)}, "not rendered", .{});
            return false;
        }
        return true;
    }
    pub fn leave(b: *Builder, el: u32) void {
        _ = b.active.remove(el);
    }

    /// Whether `target` (what <use> `use_el` instances), or anything it instances in turn
    /// through other <use> elements, contains `use_el`.
    fn useLoops(b: *Builder, use_el: u32, target: u32) Error!bool {
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        var todo: std.ArrayList(u32) = .empty;
        try todo.append(b.scratch, target);
        var steps: usize = 0;
        while (todo.pop()) |n| {
            steps += 1;
            if (steps > 10000) return false;
            if ((try seen.getOrPut(b.scratch, n)).found_existing) continue;
            // n contains use_el: an ancestor of it, or itself.
            var a: ?u32 = use_el;
            while (a) |x| : (a = b.doc.parent(x)) if (x == n) return true;
            // Uses inside n lead on.
            var stack: std.ArrayList(u32) = .empty;
            try stack.append(b.scratch, n);
            while (stack.pop()) |d| {
                if (b.doc.tag(d) == .use) if (b.doc.href(d)) |h| try todo.append(b.scratch, h);
                var it = b.doc.children(d);
                while (it.next()) |ch| try stack.append(b.scratch, ch);
            }
        }
        return false;
    }

    fn renderUse(b: *Builder, el: u32, s: *const Style, m: Matrix) Error!void {
        const target = b.doc.href(el) orelse {
            const v = b.doc.attr(el, "href") orelse "";
            diag.reportFallback(b.diags, .reference, b.loc(el), "<use> refers to '{s}', which doesn't exist", .{v}, "not rendered", .{});
            return;
        };
        b.use_instances += 1;
        if (b.use_instances > b.doc.limits.max_use_instances) {
            if (b.use_instances == b.doc.limits.max_use_instances + 1)
                diag.report(b.diags, .limit, b.loc(el), "more than {d} <use> instances; the rest are skipped", .{b.doc.limits.max_use_instances});
            return;
        }
        // A <use> whose target is itself, contains it or leads back to it through other
        // uses is in error and draws nothing (SVG 2 §5.6.1, as browsers do).
        if (try b.useLoops(el, target)) {
            diag.reportFallback(b.diags, .reference, b.loc(el), "<use> refers to an element that contains it (a cycle)", .{}, "not rendered", .{});
            return;
        }
        // A cycle reaches this same <use> again (directly or through its target's subtree).
        if (!try b.enter(el)) return;
        defer b.leave(el);
        // The <use> is the context element of what it instances (its bounding box is
        // needed only by paint servers).
        const saved_context = b.context;
        defer b.context = saved_context;
        const use_box = if (s.fill == .url or s.stroke == .url) try b.bboxOf(el, s) else null;
        const context: PaintContext = .{ .fill = b.contextPaint(s.fill, s, use_box, el, m), .stroke = b.contextPaint(s.stroke, s, use_box, el, m) };
        b.context = context;
        const x = b.lengthAttr(el, "x", .x, s, 0);
        const y = b.lengthAttr(el, "y", .y, s, 0);
        const m2 = m.pre(Matrix.translate(x, y));
        const w: ?f32 = if (b.doc.attr(el, "width") != null) b.lengthAttr(el, "width", .x, s, 0) else null;
        const h: ?f32 = if (b.doc.attr(el, "height") != null) b.lengthAttr(el, "height", .y, s, 0) else null;
        switch (b.doc.tag(target)) {
            .symbol => {
                const ts = try b.styler.compute(target, s);
                if (!ts.display) return;
                const tm = m2.pre(b.transformAttr(target, &ts));
                const grouped = try b.pushGroup(target, &ts, tm);
                defer if (grouped) b.d.add(.pop) catch {};
                try b.renderViewport(target, &ts, tm, w orelse b.viewport[0], h orelse b.viewport[1]);
            },
            .svg => {
                const ts = try b.styler.compute(target, s);
                if (!ts.display) return;
                const tm = m2.pre(b.transformAttr(target, &ts));
                const grouped = try b.pushGroup(target, &ts, tm);
                defer if (grouped) b.d.add(.pop) catch {};
                try b.renderViewport(target, &ts, tm, w, h);
            },
            else => try b.renderElement(target, s, m2),
        }
    }

    // ------------------------------------------------------------ images

    fn renderImage(b: *Builder, el: u32, s: *const Style, m: Matrix) Error!void {
        const href = attrs.trim(b.doc.attr(el, "href") orelse return);
        var loaded = try b.loadImage(el, href) orelse return;
        defer loaded.deinit(b.gpa);
        const frame = b.imageFrame(el, s, loaded.size());
        if (!(frame.w > 0) or !(frame.h > 0) or !s.visible) return;
        try b.placeLoaded(&loaded, el, frame, b.aspectRatio(el), s.pixelated, m);
    }

    /// The rectangle an <image> occupies: x, y, width, height, with an auto width or height
    /// following the image's intrinsic size and aspect ratio (SVG 2).
    fn imageFrame(b: *Builder, el: u32, s: *const Style, intrinsic: [2]f32) Rect {
        const iw = intrinsic[0];
        const ih = intrinsic[1];
        const has_w = b.doc.attr(el, "width") != null;
        const has_h = b.doc.attr(el, "height") != null;
        var w = b.lengthAttr(el, "width", .x, s, iw);
        var h = b.lengthAttr(el, "height", .y, s, ih);
        // Guard against zero intrinsic dimensions so `w * ih / iw` and `h * iw / ih` do not produce NaN/Inf.
        if (has_w and !has_h) h = if (iw > 0) w * ih / iw else 0;
        if (has_h and !has_w) w = if (ih > 0) h * iw / ih else 0;
        return .{ .x = b.lengthAttr(el, "x", .x, s, 0), .y = b.lengthAttr(el, "y", .y, s, 0), .w = w, .h = h };
    }

    /// The bounding box of an <image>: its frame (loading the image only for an auto size).
    fn imageBBox(b: *Builder, el: u32, s: *const Style) Error!?Rect {
        if (b.doc.attr(el, "width") != null and b.doc.attr(el, "height") != null)
            return b.imageFrame(el, s, .{ 0, 0 });
        const href = attrs.trim(b.doc.attr(el, "href") orelse return null);
        var loaded = try b.loadImage(el, href) orelse return null;
        defer loaded.deinit(b.gpa);
        return b.imageFrame(el, s, loaded.size());
    }

    pub const Loaded = union(enum) {
        raster: win.wic.Pixels,
        /// A parsed SVG document (its own arena).
        svg: document.Document,

        pub fn deinit(l: *Loaded, gpa: std.mem.Allocator) void {
            switch (l.*) {
                .raster => |*p| p.deinit(gpa),
                .svg => |*d| d.deinit(),
            }
        }
        pub fn size(l: *const Loaded) [2]f32 {
            return switch (l.*) {
                .raster => |p| .{ @floatFromInt(p.width), @floatFromInt(p.height) },
                .svg => |*d| intrinsicSize(d),
            };
        }
    };

    /// Draws a loaded image into `frame` (user space) with preserveAspectRatio.
    pub fn placeLoaded(b: *Builder, l: *Loaded, el: u32, frame: Rect, ar: attrs.AspectRatio, nearest: bool, m: Matrix) Error!void {
        switch (l.*) {
            .raster => |px| try b.placeImage(px, frame, ar, nearest, m),
            .svg => |*doc| try b.placeSvg(doc, el, frame, ar, m),
        }
    }

    /// An SVG document as an image: built into this drawing by a builder of its own (same
    /// fonts, theme and resolver), its intrinsic size fitted into the frame, clipped to it.
    fn placeSvg(b: *Builder, doc: *const Document, el: u32, frame: Rect, ar: attrs.AspectRatio, m: Matrix) Error!void {
        const size = intrinsicSize(doc);
        if (!(frame.w > 0) or !(frame.h > 0) or !(size[0] > 0) or !(size[1] > 0)) return;
        var scratch: std.heap.ArenaAllocator = .init(b.gpa);
        defer scratch.deinit();
        var styler = try style_mod.Styler.init(doc, b.gpa, scratch.allocator(), b.styler.theme, size, b.diags);
        defer styler.deinit();
        var sub: Builder = .{
            .doc = doc,
            .gpa = b.gpa,
            .styler = &styler,
            .fonts = b.fonts,
            .d = b.d,
            .scratch = scratch.allocator(),
            .diags = b.diags,
            .cancel = b.cancel,
            .viewport = size,
            .initial_viewport = size,
            .wic = b.wic,
            .resolver = b.resolver,
            .outline_text = b.outline_text,
            .image_depth = b.image_depth + 1,
        };
        defer sub.pb.deinit(b.gpa);
        const fit = attrs.viewBoxTransform(.{ .x = 0, .y = 0, .w = size[0], .h = size[1] }, ar, frame.w, frame.h);
        const outer = m.pre(Matrix.translate(frame.x, frame.y)).pre(fit);
        const clip = try b.rectClip(frame);
        try b.d.add(.{ .push = .{ .clip = clip, .transform = m } });
        const initial = styler.initial();
        try sub.renderRoot(doc.root, &initial, outer);
        try b.d.add(.pop);
        _ = el;
    }

    /// Loads the image `href` refers to (a data URI, or a file through the host's resolver):
    /// a raster image decoded by WIC, or an SVG document. Null (reported) if it can't be.
    pub fn loadImage(b: *Builder, el: u32, href: []const u8) Error!?Loaded {
        if (href.len == 0) return null;
        var owned: ?[]u8 = null;
        defer if (owned) |o| b.gpa.free(o);
        var bytes: []const u8 = undefined;
        if (std.ascii.startsWithIgnoreCase(href, "data:")) {
            const comma = std.mem.indexOfScalar(u8, href, ',') orelse {
                diag.report(b.diags, .invalid_value, b.loc(el), "malformed data URI in <{s}>; not rendered", .{b.doc.localName(el)});
                return null;
            };
            const meta = href[5..comma];
            const payload = href[comma + 1 ..];
            if (std.ascii.endsWithIgnoreCase(meta, ";base64")) {
                // Base64 with any whitespace removed.
                const clean = try b.scratch.alloc(u8, payload.len);
                var n: usize = 0;
                for (payload) |c| if (!attrs.isWs(c)) {
                    clean[n] = c;
                    n += 1;
                };
                const trimmed = std.mem.trimEnd(u8, clean[0..n], "=");
                const len = std.base64.standard_no_pad.Decoder.calcSizeForSlice(trimmed) catch {
                    diag.report(b.diags, .invalid_value, b.loc(el), "invalid base64 in a data URI; not rendered", .{});
                    return null;
                };
                const out = try b.scratch.alloc(u8, len);
                std.base64.standard_no_pad.Decoder.decode(out, trimmed) catch {
                    diag.report(b.diags, .invalid_value, b.loc(el), "invalid base64 in a data URI; not rendered", .{});
                    return null;
                };
                bytes = out;
            } else bytes = try percentDecode(b.scratch, payload);
        } else {
            // As in browsers, an SVG used as an image loads nothing external (this also ends
            // an image that refers to its own file).
            if (b.image_depth > 0) {
                diag.reportFallback(b.diags, .host, b.loc(el), "external image '{s}' inside an SVG image", .{href}, "not loaded (SVG images load nothing external)", .{});
                return null;
            }
            const r = b.resolver orelse {
                diag.reportFallback(b.diags, .host, b.loc(el), "external image '{s}'", .{href}, "not loaded (the host gave no resolver)", .{});
                return null;
            };
            owned = r.read(r.context, href, b.gpa) orelse {
                diag.reportFallback(b.diags, .reference, b.loc(el), "image '{s}' couldn't be loaded", .{href}, "not rendered", .{});
                return null;
            };
            bytes = owned.?;
        }
        // svgz: gzip-compressed SVG.
        if (bytes.len > 10 and bytes[0] == 0x1f and bytes[1] == 0x8b) {
            var in: std.Io.Reader = .fixed(bytes);
            var gz: std.compress.flate.Decompress = .init(&in, .gzip, &.{});
            bytes = gz.reader.allocRemaining(b.scratch, .limited(b.doc.limits.max_bytes)) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    diag.reportFallback(b.diags, .invalid_value, b.loc(el), "image is gzip-compressed but can't be decompressed ({t})", .{e}, "not rendered", .{});
                    return null;
                },
            };
        }
        if (looksLikeSvg(bytes)) {
            if (b.image_depth >= 4) {
                diag.reportFallback(b.diags, .limit, b.loc(el), "SVG images nested more than 4 deep (an image of itself?)", .{}, "not rendered", .{});
                return null;
            }
            const doc = document.Document.parse(b.gpa, bytes, .{ .limits = b.doc.limits, .diagnostics = b.diags }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    diag.reportFallback(b.diags, .invalid_value, b.loc(el), "image '{s}' is not a valid SVG document", .{if (href.len > 60) href[0..60] else href}, "not rendered", .{});
                    return null;
                },
            };
            return .{ .svg = doc };
        }
        const wic = b.wic orelse {
            b.reportOnce(.host, b.loc(el), "no-wic", "images can't be decoded: WIC is unavailable (COM not initialised?); not rendered", .{});
            return null;
        };
        return .{ .raster = wic.decode(b.gpa, bytes, 64 * 1024 * 1024) catch |e| {
            diag.reportFallback(b.diags, .invalid_value, b.loc(el), "image can't be decoded ({t})", .{e}, "not rendered", .{});
            return null;
        } };
    }

    /// Draws decoded pixels into `frame` (user space) with preserveAspectRatio, clipped to
    /// the frame when they overflow it (slice).
    pub fn placeImage(b: *Builder, px: win.wic.Pixels, frame: Rect, ar: attrs.AspectRatio, nearest: bool, m: Matrix) Error!void {
        const iw: f32 = @floatFromInt(px.width);
        const ih: f32 = @floatFromInt(px.height);
        if (!(frame.w > 0) or !(frame.h > 0) or px.width == 0 or px.height == 0) return;
        const vbt = attrs.viewBoxTransform(.{ .x = 0, .y = 0, .w = iw, .h = ih }, ar, frame.w, frame.h);
        const dest = (Rect{ .x = 0, .y = 0, .w = iw, .h = ih }).transform(vbt);
        const placed: Rect = .{ .x = dest.x + frame.x, .y = dest.y + frame.y, .w = dest.w, .h = dest.h };
        const pixels = try b.alloc().dupe(u8, px.data);
        const ii = try b.d.addImage(.{ .width = px.width, .height = px.height, .pixels = pixels });
        const overflows = placed.x < frame.x - 0.01 or placed.y < frame.y - 0.01 or placed.right() > frame.right() + 0.01 or placed.bottom() > frame.bottom() + 0.01;
        if (overflows) {
            const clip = try b.rectClip(frame);
            try b.d.add(.{ .push = .{ .clip = clip, .transform = m } });
        }
        try b.d.add(.{ .image = .{ .image = ii, .dest = placed, .nearest = nearest, .transform = m } });
        if (overflows) try b.d.add(.pop);
    }

    // ------------------------------------------------------------ shapes

    /// The shape's geometry in user units into `b.pb` (reset first). False if it draws nothing.
    pub fn shapePath(b: *Builder, el: u32, s: *const Style) Error!bool {
        const a = b.gpa;
        b.pb.reset();
        switch (b.doc.tag(el)) {
            .path => {
                const d = b.doc.attr(el, "d") orelse return false;
                const r = attrs.parsePath(a, d, &b.pb, b.doc.limits.max_path_commands) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.LimitExceeded => {
                        diag.report(b.diags, .limit, b.loc(el), "path has more than {d} commands; not rendered", .{b.doc.limits.max_path_commands});
                        return false;
                    },
                };
                if (r.error_at) |at| {
                    const snippet = d[at..@min(d.len, at + 12)];
                    diag.reportFallback(b.diags, .syntax, b.loc(el), "error in path data at offset {d} ('{s}')", .{ at, snippet }, "drawn up to there", .{});
                }
            },
            .rect => {
                const x = b.lengthAttr(el, "x", .x, s, 0);
                const y = b.lengthAttr(el, "y", .y, s, 0);
                const w = b.lengthAttr(el, "width", .x, s, 0);
                const h = b.lengthAttr(el, "height", .y, s, 0);
                if (w < 0 or h < 0) diag.report(b.diags, .invalid_value, b.loc(el), "negative width or height on <rect>; not rendered", .{});
                if (!(w > 0) or !(h > 0)) return false;
                const rx_attr = b.doc.attr(el, "rx") != null;
                const ry_attr = b.doc.attr(el, "ry") != null;
                var rx = b.lengthAttr(el, "rx", .x, s, 0);
                var ry = b.lengthAttr(el, "ry", .y, s, 0);
                if (rx_attr and !ry_attr) ry = rx;
                if (ry_attr and !rx_attr) rx = ry;
                rx = std.math.clamp(rx, 0, w / 2);
                ry = std.math.clamp(ry, 0, h / 2);
                if (rx > 0 and ry > 0) {
                    try b.pb.moveTo(a, .{ .x = x + rx, .y = y });
                    try b.pb.lineTo(a, .{ .x = x + w - rx, .y = y });
                    try b.pb.arcTo(a, rx, ry, 0, false, true, .{ .x = x + w, .y = y + ry });
                    try b.pb.lineTo(a, .{ .x = x + w, .y = y + h - ry });
                    try b.pb.arcTo(a, rx, ry, 0, false, true, .{ .x = x + w - rx, .y = y + h });
                    try b.pb.lineTo(a, .{ .x = x + rx, .y = y + h });
                    try b.pb.arcTo(a, rx, ry, 0, false, true, .{ .x = x, .y = y + h - ry });
                    try b.pb.lineTo(a, .{ .x = x, .y = y + ry });
                    try b.pb.arcTo(a, rx, ry, 0, false, true, .{ .x = x + rx, .y = y });
                } else {
                    try b.pb.moveTo(a, .{ .x = x, .y = y });
                    try b.pb.lineTo(a, .{ .x = x + w, .y = y });
                    try b.pb.lineTo(a, .{ .x = x + w, .y = y + h });
                    try b.pb.lineTo(a, .{ .x = x, .y = y + h });
                }
                try b.pb.close(a);
            },
            .circle, .ellipse => {
                const cx = b.lengthAttr(el, "cx", .x, s, 0);
                const cy = b.lengthAttr(el, "cy", .y, s, 0);
                var rx: f32 = undefined;
                var ry: f32 = undefined;
                if (b.doc.tag(el) == .circle) {
                    rx = b.lengthAttr(el, "r", .other, s, 0);
                    ry = rx;
                } else {
                    rx = b.lengthAttr(el, "rx", .x, s, -1);
                    ry = b.lengthAttr(el, "ry", .y, s, -1);
                    // SVG 2: missing or negative (invalid) means auto: the other radius.
                    if (rx < 0) rx = ry;
                    if (ry < 0) ry = rx;
                }
                if (rx < 0 or ry < 0) diag.report(b.diags, .invalid_value, b.loc(el), "negative radius on <{s}>; not rendered", .{b.doc.localName(el)});
                if (!(rx > 0) or !(ry > 0)) return false;
                try ellipse(&b.pb, a, cx, cy, rx, ry);
            },
            .line => {
                try b.pb.moveTo(a, .{ .x = b.lengthAttr(el, "x1", .x, s, 0), .y = b.lengthAttr(el, "y1", .y, s, 0) });
                try b.pb.lineTo(a, .{ .x = b.lengthAttr(el, "x2", .x, s, 0), .y = b.lengthAttr(el, "y2", .y, s, 0) });
            },
            .polyline, .polygon => {
                const v = b.doc.attr(el, "points") orelse return false;
                const r = try attrs.parsePoints(b.scratch, v);
                if (!r.ok) diag.reportFallback(b.diags, .syntax, b.loc(el), "error in points", .{}, "drawn up to there", .{});
                if (r.points.len < 2) return false;
                try b.pb.moveTo(a, r.points[0]);
                for (r.points[1..]) |p| try b.pb.lineTo(a, p);
                if (b.doc.tag(el) == .polygon) try b.pb.close(a);
            },
            else => return false,
        }
        return b.pb.verbs.items.len > 0;
    }

    fn renderShape(b: *Builder, el: u32, s: *const Style, m: Matrix) Error!void {
        if (!try b.shapePath(el, s)) return;
        const a = b.alloc();
        const path = try b.pb.finish(a, s.fill_rule);
        const pi = try b.d.addPath(path);
        const bbox = path.bounds();
        for (s.paint_order) |item| switch (item) {
            .fill => if (s.visible) {
                if (try b.paintFor(s.fill, s, bbox, el, m)) |paint| {
                    try b.d.add(.{ .fill = .{ .path = pi, .paint = paint, .opacity = s.fill_opacity, .transform = m } });
                }
            },
            .stroke => if (s.visible) try b.strokePath(pi, path, s, bbox, el, m),
            .markers => switch (b.doc.tag(el)) {
                .path, .line, .polyline, .polygon => try b.renderMarkers(el, path, bbox, s, m),
                else => {},
            },
        };
    }

    /// Adds a stroke command for path `pi` if the style strokes. Shared with text.
    pub fn strokePath(b: *Builder, pi: u32, path: draw.Path, s: *const Style, bbox: ?Rect, el: u32, m: Matrix) Error!void {
        if (s.stroke == .none) return;
        const width = b.length(s.stroke_width, .other, s);
        if (!(width > 0)) return;
        const paint = try b.paintFor(s.stroke, s, bbox, el, m) orelse return;
        var stroke: draw.Stroke = .{
            .width = width,
            .cap = s.stroke_linecap,
            .join = s.stroke_linejoin,
            .miter_limit = s.stroke_miterlimit,
            .non_scaling = s.non_scaling_stroke,
        };
        if (s.stroke_dasharray) |da| {
            var sum: f32 = 0;
            const n = if (da.len % 2 == 1) da.len * 2 else da.len;
            const dashes = try b.alloc().alloc(f32, n);
            for (dashes, 0..) |*x, i| {
                x.* = b.length(da[i % da.len], .other, s);
                sum += x.*;
            }
            if (sum > 0 and std.math.isFinite(sum)) {
                stroke.dashes = dashes;
                stroke.dash_offset = b.length(s.stroke_dashoffset, .other, s);
            }
        }
        const si = try b.d.addStroke(stroke);
        try b.d.add(.{ .stroke = .{ .path = pi, .paint = paint, .opacity = s.stroke_opacity, .stroke = si, .transform = m } });
        // Zero-length subpaths with round or square caps draw a dot (SVG 2 §13.6.5);
        // Direct2D draws nothing for them.
        if (stroke.cap != .butt) try b.zeroLengthCaps(path, stroke, paint, s, m);
    }

    fn zeroLengthCaps(b: *Builder, path: draw.Path, stroke: draw.Stroke, paint: draw.Paint, s: *const Style, m: Matrix) Error!void {
        var pi: usize = 0;
        var vi: usize = 0;
        while (vi < path.verbs.len) {
            if (path.verbs[vi] != .move) {
                vi += 1;
                continue;
            }
            const start = path.points[pi];
            var all_same = true;
            var segs: usize = 0;
            var k = vi + 1;
            var q = pi + 1;
            while (k < path.verbs.len and path.verbs[k] != .move) : (k += 1) {
                const n: usize = switch (path.verbs[k]) {
                    .line => 1,
                    .quad => 2,
                    .cubic => 3,
                    else => 0,
                };
                for (path.points[q..][0..n]) |p| if (!p.eql(start)) {
                    all_same = false;
                };
                if (path.verbs[k] != .close) segs += 1;
                q += n;
            }
            if (all_same and (segs > 0 or (k > vi + 1 and path.verbs[vi + 1] == .close))) {
                const a = b.alloc();
                const g = b.gpa;
                const r = stroke.width / 2;
                b.pb.reset();
                if (stroke.cap == .round) {
                    try ellipse(&b.pb, g, start.x, start.y, r, r);
                } else {
                    try b.pb.moveTo(g, .{ .x = start.x - r, .y = start.y - r });
                    try b.pb.lineTo(g, .{ .x = start.x + r, .y = start.y - r });
                    try b.pb.lineTo(g, .{ .x = start.x + r, .y = start.y + r });
                    try b.pb.lineTo(g, .{ .x = start.x - r, .y = start.y + r });
                    try b.pb.close(g);
                }
                const dot = try b.d.addPath(try b.pb.finish(a, .nonzero));
                try b.d.add(.{ .fill = .{ .path = dot, .paint = paint, .opacity = s.stroke_opacity, .transform = m } });
            }
            vi = k;
            pi = q;
        }
    }

    // ------------------------------------------------------------ paint servers

    /// A fill or stroke as the context paint for what's inside a marker or <use>: a context
    /// paint itself resolves against the enclosing context now.
    fn contextPaint(b: *Builder, p: style_mod.Paint, s: *const Style, bbox: ?Rect, el: u32, m: Matrix) ?ContextPaint {
        return switch (p) {
            .context_fill => if (b.context) |c| c.fill else null,
            .context_stroke => if (b.context) |c| c.stroke else null,
            else => .{ .paint = p, .style = s, .bbox = bbox, .el = el, .m = m },
        };
    }

    /// A paint made for drawing with `from` re-expressed for drawing with `to` (gradients
    /// and patterns get the difference in their own transform).
    pub fn localPaint(b: *Builder, p: draw.Paint, from: Matrix, to: Matrix) Error!draw.Paint {
        if (std.meta.eql(from, to)) return p;
        const inv = to.invert() orelse return p;
        const diff = inv.pre(from);
        switch (p) {
            .solid => return p,
            .gradient => |i| {
                var g = b.d.gradients.items[i];
                g.transform = diff.pre(g.transform);
                return .{ .gradient = try b.d.addGradient(g) };
            },
            .pattern => |i| {
                var pt = b.d.patterns.items[i];
                pt.transform = diff.pre(pt.transform);
                return .{ .pattern = try b.d.addPattern(pt) };
            },
        }
    }

    /// The paint for a fill or stroke drawn with transform `m`, or null to draw nothing.
    pub fn paintFor(b: *Builder, p: style_mod.Paint, s: *const Style, bbox: ?Rect, el: u32, m: Matrix) Error!?draw.Paint {
        switch (p) {
            .none => return null,
            .context_fill, .context_stroke => {
                // The context element's paint, in its user space and bounding box.
                const c = b.context orelse return null;
                const cp = (if (p == .context_fill) c.fill else c.stroke) orelse return null;
                const paint = try b.paintFor(cp.paint, cp.style, cp.bbox, cp.el, cp.m) orelse return null;
                return try b.localPaint(paint, cp.m, m);
            },
            .color => |c| {
                const rgba = s.resolve(c);
                if (rgba.a <= 0) return null;
                return .{ .solid = .{ .r = rgba.r, .g = rgba.g, .b = rgba.b, .a = rgba.a } };
            },
            .url => |u| {
                const fallback = struct {
                    fn f(s_: *const Style, fb: ?style_mod.PaintFallback) ?draw.Paint {
                        const x = fb orelse return null;
                        return switch (x) {
                            .none => null,
                            .color => |c| blk: {
                                const rgba = s_.resolve(c);
                                break :blk .{ .solid = .{ .r = rgba.r, .g = rgba.g, .b = rgba.b, .a = rgba.a } };
                            },
                        };
                    }
                }.f;
                const target = b.doc.byId(u.id) orelse {
                    diag.reportFallback(b.diags, .reference, b.loc(el), "paint server '#{s}' doesn't exist", .{u.id}, "{s}", .{if (u.fallback != null) "using the fallback colour" else "drawn as none"});
                    return fallback(s, u.fallback);
                };
                switch (b.doc.tag(target)) {
                    .linearGradient, .radialGradient => return b.gradient(target, bbox, el) catch |e| switch (e) {
                        error.InvalidReference => fallback(s, u.fallback),
                        else => |x| return x,
                    },
                    .pattern => return b.pattern(target, bbox) catch |e| switch (e) {
                        error.InvalidReference => fallback(s, u.fallback),
                        else => |x| return x,
                    },
                    else => {
                        diag.reportFallback(b.diags, .reference, b.loc(el), "'#{s}' is a <{s}>, not a paint server", .{ u.id, b.doc.localName(target) }, "drawn as none", .{});
                        return fallback(s, u.fallback);
                    },
                }
            },
        }
    }

    /// An attribute looked up along a gradient's href chain. Geometry attributes (x1, cx...)
    /// only come from gradients of the same kind as `start`; gradientUnits, gradientTransform
    /// and spreadMethod come from either kind (SVG 2 §14.2, §14.3).
    fn chainAttr(b: *Builder, start: u32, name: []const u8) ?struct { value: []const u8, el: u32 } {
        const shared = std.mem.eql(u8, name, "gradientUnits") or std.mem.eql(u8, name, "gradientTransform") or
            std.mem.eql(u8, name, "spreadMethod") or std.mem.eql(u8, name, "patternUnits") or std.mem.eql(u8, name, "patternTransform");
        const kind = b.doc.tag(start);
        var el = start;
        var depth: u32 = 0;
        while (depth < 32) : (depth += 1) {
            if (shared or b.doc.tag(el) == kind) {
                if (b.doc.attr(el, name)) |v| return .{ .value = v, .el = el };
            }
            const next = b.doc.href(el) orelse return null;
            if (next == start) return null;
            switch (b.doc.tag(next)) {
                .linearGradient, .radialGradient, .pattern => el = next,
                else => return null,
            }
        }
        return null;
    }

    fn gradient(b: *Builder, el: u32, bbox: ?Rect, user: u32) (Error || error{InvalidReference})!?draw.Paint {
        if (!try b.enter(el)) return error.InvalidReference;
        defer b.leave(el);
        // Stops: from the first gradient in the chain that has any.
        var stops_el = el;
        var depth: u32 = 0;
        while (depth < 32) : (depth += 1) {
            if (b.hasStops(stops_el)) break;
            const next = b.doc.href(stops_el) orelse break;
            if (next == el) break;
            switch (b.doc.tag(next)) {
                .linearGradient, .radialGradient => stops_el = next,
                else => break,
            }
        }
        var stops: std.ArrayList(draw.Stop) = .empty;
        var last_offset: f32 = 0;
        var it = b.doc.children(stops_el);
        while (it.next()) |c| {
            if (b.doc.tag(c) != .stop) continue;
            if (stops.items.len >= b.doc.limits.max_gradient_stops) break;
            const st = try b.styler.originalStyle(c);
            var offset: f32 = 0;
            if (b.doc.attr(c, "offset")) |v| {
                if (attrs.parseLength(v)) |l| {
                    offset = if (l.unit == .percent) l.value / 100 else if (l.unit == .none) l.value else 0;
                }
            }
            offset = std.math.clamp(offset, 0, 1);
            offset = @max(offset, last_offset);
            last_offset = offset;
            const rgba = st.resolve(st.stop_color);
            try stops.append(b.alloc(), .{ .offset = offset, .color = .{ .r = rgba.r, .g = rgba.g, .b = rgba.b, .a = rgba.a * st.stop_opacity } });
        }
        if (stops.items.len == 0) return null;
        if (stops.items.len == 1) return .{ .solid = stops.items[0].color };

        const obb = if (b.chainAttr(el, "gradientUnits")) |u| !std.mem.eql(u8, attrs.trim(u.value), "userSpaceOnUse") else true;
        var units: Matrix = .identity;
        if (obb) {
            // Without a box to map to, the paint can't apply: the fallback colour is used
            // if one's given (as browsers do), else nothing (SVG 2 §14.2).
            const box = bbox orelse return error.InvalidReference;
            if (!(box.w > 0) or !(box.h > 0)) return error.InvalidReference;
            units = .{ .a = box.w, .d = box.h, .e = box.x, .f = box.y };
        }
        var gt: Matrix = .identity;
        if (b.chainAttr(el, "gradientTransform")) |t| {
            gt = attrs.parseTransform(t.value) orelse blk: {
                diag.report(b.diags, .invalid_value, b.loc(t.el), "invalid gradientTransform; ignored", .{});
                break :blk .identity;
            };
            // A non-invertible transform collapses the gradient to nothing (undefined in the
            // spec); draw it untransformed instead, as resvg does, and say so.
            if (gt.invert() == null) {
                diag.reportFallback(b.diags, .invalid_value, b.loc(t.el), "gradientTransform=\"{s}\" can't be inverted", .{attrs.trim(t.value)}, "ignored", .{});
                gt = .identity;
            }
        }
        // transform-origin (CSS Transforms: it applies to gradientTransform too), in the
        // gradient's own coordinates as browsers read it: for objectBoundingBox, numbers are
        // fractions of the box and percentages of it.
        const gst = try b.styler.originalStyle(el);
        if (gst.transform_origin) |o| if (!gt.isIdentity()) {
            const ox = if (!obb) b.length(o[0], .x, gst) else if (o[0].unit == .percent) o[0].value / 100 else o[0].value;
            const oy = if (!obb) b.length(o[1], .y, gst) else if (o[1].unit == .percent) o[1].value / 100 else o[1].value;
            gt = Matrix.translate(ox, oy).pre(gt).pre(Matrix.translate(-ox, -oy));
        };
        const spread: draw.Spread = if (b.chainAttr(el, "spreadMethod")) |sm| (if (std.mem.eql(u8, attrs.trim(sm.value), "reflect")) .reflect else if (std.mem.eql(u8, attrs.trim(sm.value), "repeat")) .repeat else .pad) else .pad;
        const st = try b.styler.originalStyle(el);
        const coord = struct {
            fn f(bb: *Builder, e: u32, name: []const u8, default: []const u8, is_obb: bool, axis: Axis, s_: *const Style) f32 {
                const v = if (bb.chainAttr(e, name)) |x| x.value else default;
                const l = attrs.parseLength(v) orelse attrs.parseLength(default).?;
                if (is_obb) return if (l.unit == .percent) l.value / 100 else (style_mod.absoluteLength(l, s_.font_size, 16) orelse l.value);
                return bb.length(l, axis, s_);
            }
        }.f;
        var g: draw.Gradient = .{
            .kind = if (b.doc.tag(el) == .linearGradient) .linear else .radial,
            .p1 = undefined,
            .p2 = undefined,
            .spread = spread,
            .transform = units.pre(gt),
            .stops = stops.items,
        };
        if (g.kind == .linear) {
            g.p1 = .{ .x = coord(b, el, "x1", "0%", obb, .x, st), .y = coord(b, el, "y1", "0%", obb, .y, st) };
            g.p2 = .{ .x = coord(b, el, "x2", "100%", obb, .x, st), .y = coord(b, el, "y2", "0%", obb, .y, st) };
        } else {
            const cx = coord(b, el, "cx", "50%", obb, .x, st);
            const cy = coord(b, el, "cy", "50%", obb, .y, st);
            const r = coord(b, el, "r", "50%", obb, .other, st);
            if (!(r > 0)) return .{ .solid = stops.items[stops.items.len - 1].color };
            const fx = if (b.chainAttr(el, "fx") != null) coord(b, el, "fx", "50%", obb, .x, st) else cx;
            const fy = if (b.chainAttr(el, "fy") != null) coord(b, el, "fy", "50%", obb, .y, st) else cy;
            var fr: f32 = 0;
            if (b.chainAttr(el, "fr")) |a| {
                fr = coord(b, el, "fr", "0%", obb, .other, st);
                if (fr < 0) {
                    diag.reportFallback(b.diags, .invalid_value, b.loc(a.el), "negative fr on a radial gradient", .{}, "using 0", .{});
                    fr = 0;
                }
            }
            // SVG 2: the gradient runs from the focal circle (fx, fy, fr) to the end circle
            // (cx, cy, r), whatever their placement (a focal circle reaching outside gives a
            // cone, nothing painted beyond it).
            g.p1 = .{ .x = cx, .y = cy };
            g.p2 = .{ .x = fx, .y = fy };
            g.r = r;
            g.fr = fr;
        }
        _ = user;
        return .{ .gradient = try b.d.addGradient(g) };
    }

    /// A <pattern> as a paint: its tile's drawing, placed and repeated (SVG 2 §14.3).
    fn pattern(b: *Builder, el: u32, bbox: ?Rect) (Error || error{InvalidReference})!?draw.Paint {
        if (!try b.enter(el)) return error.InvalidReference;
        defer b.leave(el);
        const st = try b.styler.originalStyle(el);

        // The tile, in user space (patternUnits) or bounding-box fractions.
        const obb = if (b.chainAttr(el, "patternUnits")) |u| !std.mem.eql(u8, attrs.trim(u.value), "userSpaceOnUse") else true;
        var v: [4]f32 = .{ 0, 0, 0, 0 };
        for ([_][]const u8{ "x", "y", "width", "height" }, 0..) |name, i| {
            const a = b.chainAttr(el, name) orelse continue;
            const l = attrs.parseLength(a.value) orelse {
                diag.report(b.diags, .invalid_value, b.loc(a.el), "invalid {s}=\"{s}\" on <pattern>; using 0", .{ name, a.value });
                continue;
            };
            if (obb) {
                const frac = if (l.unit == .percent) l.value / 100 else l.value;
                v[i] = frac;
            } else v[i] = b.length(l, if (i % 2 == 0) .x else .y, st);
        }
        if (obb) {
            // As for gradients: the fallback colour, if any.
            const box = bbox orelse return error.InvalidReference;
            if (!(box.w > 0) or !(box.h > 0)) return error.InvalidReference;
            v = .{ box.x + v[0] * box.w, box.y + v[1] * box.h, v[2] * box.w, v[3] * box.h };
        }
        if (!(v[2] > 0) or !(v[3] > 0)) return null; // disables the paint (none)

        var pt: Matrix = .identity;
        if (b.chainAttr(el, "patternTransform")) |t| {
            pt = attrs.parseTransform(t.value) orelse blk: {
                diag.report(b.diags, .invalid_value, b.loc(t.el), "invalid patternTransform; ignored", .{});
                break :blk .identity;
            };
            if (pt.invert() == null) {
                diag.reportFallback(b.diags, .invalid_value, b.loc(t.el), "patternTransform=\"{s}\" can't be inverted", .{attrs.trim(t.value)}, "ignored", .{});
                pt = .identity;
            }
        }
        if (st.transform) |css_t| pt = css_t; // the CSS transform property overrides the attribute
        if (st.transform_origin) |o| if (!pt.isIdentity()) {
            const ox = b.length(o[0], .x, st);
            const oy = b.length(o[1], .y, st);
            pt = Matrix.translate(ox, oy).pre(pt).pre(Matrix.translate(-ox, -oy));
        };

        // The content's coordinate system within the tile.
        var content: Matrix = .identity;
        if (b.chainAttr(el, "viewBox")) |vba| {
            const vb = attrs.parseViewBox(vba.value) orelse return null;
            if (vb.w == 0 or vb.h == 0) return null;
            const ar: attrs.AspectRatio = if (b.chainAttr(el, "preserveAspectRatio")) |a| attrs.parseAspectRatio(a.value) orelse .{} else .{};
            content = attrs.viewBoxTransform(vb, ar, v[2], v[3]);
        } else if (b.chainAttr(el, "patternContentUnits")) |u| if (std.mem.eql(u8, attrs.trim(u.value), "objectBoundingBox")) {
            const box = bbox orelse return null;
            content = Matrix.scale(box.w, box.h);
        };

        // The children: of this pattern, or the first in the href chain that has any.
        var content_el = el;
        var depth: u32 = 0;
        while (depth < 32 and !b.hasGraphics(content_el)) : (depth += 1) {
            const next = b.doc.href(content_el) orelse break;
            if (b.doc.tag(next) != .pattern or next == el) break;
            content_el = next;
        }

        // Render the tile into a command list of its own.
        const saved = b.d.commands;
        b.d.commands = .empty;
        errdefer b.d.commands = saved;
        const cs = try b.styler.originalStyle(content_el);
        try b.renderChildren(content_el, cs, content);
        const cmds = b.d.commands.items;
        b.d.commands = saved;
        return .{ .pattern = try b.d.addPattern(.{
            .width = v[2],
            .height = v[3],
            .transform = pt.pre(Matrix.translate(v[0], v[1])),
            .commands = cmds,
        }) };
    }

    fn hasGraphics(b: *Builder, el: u32) bool {
        var it = b.doc.children(el);
        while (it.next()) |c| {
            const t = b.doc.tag(c);
            if (t != .text_node and !t.isNeverRendered() and t != .unknown) return true;
        }
        return false;
    }

    fn hasStops(b: *Builder, el: u32) bool {
        var it = b.doc.children(el);
        while (it.next()) |c| if (b.doc.tag(c) == .stop) return true;
        return false;
    }

    // ------------------------------------------------------------ clip paths

    /// The bounding box of an element's geometry in its own user space (fill area, without
    /// its transform). Null for elements without geometry.
    pub fn bboxOf(b: *Builder, el: u32, s: *const Style) Error!?Rect {
        // Respect cancellation during recursive bounding-box walks as well as rendering.
        try b.checkCancel();
        const tag = b.doc.tag(el);
        if (tag.isShape()) {
            if (!try b.shapePath(el, s)) return null;
            return (draw.Path{ .verbs = b.pb.verbs.items, .points = b.pb.points.items }).bounds();
        }
        switch (tag) {
            .g, .a, .svg, .@"switch", .clipPath => {
                var acc: ?Rect = null;
                var it = b.doc.children(el);
                while (it.next()) |c| {
                    const ct = b.doc.tag(c);
                    if (ct == .text_node or ct.isNeverRendered()) continue;
                    const cs = try b.styler.compute(c, s);
                    if (!cs.display) continue;
                    if (try b.bboxOf(c, &cs)) |r| acc = Rect.unite(acc, r.transform(b.transformAttr(c, &cs)));
                }
                return acc;
            },
            .use => {
                const target = b.doc.href(el) orelse return null;
                // Enforce `max_use_instances` inside `bboxOf` so exponential `<use>` DAGs cannot hang before rendering.
                b.use_instances += 1;
                if (b.use_instances > b.doc.limits.max_use_instances) return null;
                if (!try b.enter(target)) return null;
                defer b.leave(target);
                const ts = try b.styler.compute(target, s);
                const r = try b.bboxOf(target, &ts) orelse return null;
                const off = Matrix.translate(b.lengthAttr(el, "x", .x, s, 0), b.lengthAttr(el, "y", .y, s, 0));
                return r.transform(off.pre(b.transformAttr(target, &ts)));
            },
            .text => return text.bbox(b, el, s),
            .image => return b.imageBBox(el, s),
            else => return null,
        }
    }

    pub const ClipError = Error || error{InvalidReference};

    /// Builds the clip for `clip-path: url(#id)` on `user`, in `user`'s coordinate system
    /// (including its transform).
    fn buildClip(b: *Builder, id: []const u8, user: u32, user_style: *const Style) ClipError!?u32 {
        const el = b.doc.byId(id) orelse {
            diag.reportFallback(b.diags, .reference, b.loc(user), "clip-path refers to '#{s}', which doesn't exist", .{id}, "drawn unclipped", .{});
            return error.InvalidReference;
        };
        if (b.doc.tag(el) != .clipPath) {
            diag.reportFallback(b.diags, .reference, b.loc(user), "clip-path refers to a <{s}>, not a <clipPath>", .{b.doc.localName(el)}, "drawn unclipped", .{});
            return error.InvalidReference;
        }
        if (!try b.enter(el)) return error.InvalidReference;
        defer b.leave(el);
        const cs = try b.styler.originalStyle(el);
        // The clipPath's transform is in the user space of the element being clipped, so it
        // applies outside the objectBoundingBox mapping.
        var base = b.transformAttr(el, cs);
        if (b.doc.attr(el, "clipPathUnits")) |u| if (std.mem.eql(u8, attrs.trim(u), "objectBoundingBox")) {
            const box = try b.bboxOf(user, user_style) orelse return try b.d.addClip(.{ .items = &.{} });
            base = base.pre(Matrix{ .a = box.w, .d = box.h, .e = box.x, .f = box.y });
        };
        var items: std.ArrayList(draw.ClipItem) = .empty;
        var it = b.doc.children(el);
        while (it.next()) |c| try b.clipChild(c, cs, base, &items);
        var parent: ?u32 = null;
        if (cs.clip_path) |pid| parent = b.buildClip(pid, user, user_style) catch |e| switch (e) {
            error.InvalidReference => null,
            else => |x| return x,
        };
        return try b.d.addClip(.{ .items = items.items, .parent = parent });
    }

    fn clipChild(b: *Builder, c: u32, parent: *const Style, base: Matrix, items: *std.ArrayList(draw.ClipItem)) Error!void {
        const tag = b.doc.tag(c);
        if (tag == .text_node or tag.isNeverRendered()) return;
        const s = try b.styler.compute(c, parent);
        if (!s.display or !s.visible) return;
        const m = base.pre(b.transformAttr(c, &s));
        // The child's own clip-path, in its user space (like any element's): what it adds
        // to the clip is clipped by it.
        var own: ?u32 = null;
        if (s.clip_path) |id| own = b.buildClip(id, c, &s) catch |e| switch (e) {
            error.InvalidReference => null,
            else => |x| return x,
        };
        const first_item = items.items.len;
        defer if (own) |ci| for (items.items[first_item..]) |*item| {
            if (item.clip == null) {
                item.clip = ci;
                item.clip_transform = m;
            }
        };
        switch (tag) {
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => {
                if (!try b.shapePath(c, &s)) return;
                const p = try b.d.addPath(try b.pb.finish(b.alloc(), s.clip_rule));
                try items.append(b.alloc(), .{ .path = p, .transform = m });
            },
            .text => {
                if (try text.outlinePath(b, c, &s)) |p| try items.append(b.alloc(), .{ .path = p, .transform = m });
            },
            .use => {
                const target = b.doc.href(c) orelse return;
                if (!try b.enter(target)) return;
                defer b.leave(target);
                const off = m.pre(Matrix.translate(b.lengthAttr(c, "x", .x, &s, 0), b.lengthAttr(c, "y", .y, &s, 0)));
                switch (b.doc.tag(target)) {
                    .path, .rect, .circle, .ellipse, .line, .polyline, .polygon, .text => try b.clipChild(target, &s, off, items),
                    else => diag.report(b.diags, .invalid_value, b.loc(c), "<use> inside <clipPath> must refer to a shape or text; ignored", .{}),
                }
            },
            else => diag.report(b.diags, .invalid_value, b.loc(c), "<{s}> isn't allowed in <clipPath>; ignored", .{b.doc.localName(c)}),
        }
    }

    // ------------------------------------------------------------ markers

    const Vertex = struct { p: Point, in_dir: ?Point, out_dir: ?Point };

    fn renderMarkers(b: *Builder, shape: u32, path: draw.Path, bbox: ?Rect, s: *const Style, m: Matrix) Error!void {
        if (s.marker_start == null and s.marker_mid == null and s.marker_end == null) return;
        // The shape is the markers' context element.
        const saved_context = b.context;
        defer b.context = saved_context;
        // (Built apart from b.context: the stroke may read the enclosing context's fill.)
        const context: PaintContext = .{ .fill = b.contextPaint(s.fill, s, bbox, shape, m), .stroke = b.contextPaint(s.stroke, s, bbox, shape, m) };
        b.context = context;
        var verts: std.ArrayList(Vertex) = .empty;
        try markerVertices(b.scratch, path, &verts);
        if (verts.items.len == 0) return;
        const sw = b.length(s.stroke_width, .other, s);
        for (verts.items, 0..) |v, i| {
            const id = if (i == 0) s.marker_start else if (i == verts.items.len - 1) s.marker_end else s.marker_mid;
            const mid = id orelse continue;
            const el = b.doc.byId(mid) orelse {
                b.reportOnce(.reference, .unknown, mid, "marker '#{s}' doesn't exist; not drawn", .{mid});
                continue;
            };
            if (b.doc.tag(el) != .marker) {
                b.reportOnce(.reference, b.loc(el), mid, "'#{s}' is not a <marker>; not drawn", .{mid});
                continue;
            }
            try b.renderMarker(el, v, i == 0, sw, m);
        }
    }

    fn renderMarker(b: *Builder, el: u32, v: Vertex, is_start: bool, stroke_width: f32, m: Matrix) Error!void {
        if (!try b.enter(el)) return;
        defer b.leave(el);
        const ms = try b.styler.originalStyle(el);
        const mw = b.lengthAttr(el, "markerWidth", .x, ms, 3);
        const mh = b.lengthAttr(el, "markerHeight", .y, ms, 3);
        if (!(mw > 0) or !(mh > 0)) return;
        var angle: f32 = 0;
        const orient = attrs.trim(b.doc.attr(el, "orient") orelse "0");
        if (std.mem.eql(u8, orient, "auto") or std.mem.eql(u8, orient, "auto-start-reverse")) {
            angle = vertexAngle(v);
            if (is_start and std.mem.eql(u8, orient, "auto-start-reverse")) angle += 180;
        } else {
            angle = parseAngle(orient) orelse blk: {
                diag.report(b.diags, .invalid_value, b.loc(el), "invalid orient=\"{s}\"; using 0", .{orient});
                break :blk 0;
            };
        }
        const scale = if (std.mem.eql(u8, attrs.trim(b.doc.attr(el, "markerUnits") orelse "strokeWidth"), "userSpaceOnUse")) 1 else stroke_width;
        var vbt: Matrix = .identity;
        var vp: [2]f32 = .{ mw, mh };
        if (b.doc.attr(el, "viewBox")) |vbs| {
            if (attrs.parseViewBox(vbs)) |vb| {
                if (vb.w == 0 or vb.h == 0) return;
                vbt = attrs.viewBoxTransform(vb, b.aspectRatio(el), mw, mh);
                vp = .{ vb.w, vb.h };
            }
        }
        const ref = vbt.apply(.{ .x = b.lengthAttr(el, "refX", .x, ms, 0), .y = b.lengthAttr(el, "refY", .y, ms, 0) });
        const outer = m.pre(Matrix.translate(v.p.x, v.p.y)).pre(Matrix.rotate(angle)).pre(Matrix.scale(scale, scale)).pre(Matrix.translate(-ref.x, -ref.y));
        const clip_it = (ms.overflow orelse .hidden) == .hidden;
        if (clip_it) {
            const clip = try b.rectClip(.{ .x = 0, .y = 0, .w = mw, .h = mh });
            try b.d.add(.{ .push = .{ .clip = clip, .transform = outer } });
        }
        const saved = b.viewport;
        b.viewport = vp;
        defer b.viewport = saved;
        try b.renderChildren(el, ms, outer.pre(vbt));
        if (clip_it) try b.d.add(.pop);
    }
};

/// An angle in degrees: a number, or with deg/rad/grad/turn.
fn parseAngle(s: []const u8) ?f32 {
    var sc: attrs.Scanner = .{ .s = s };
    const v = sc.number() orelse return null;
    const unit = s[sc.i..];
    if (unit.len == 0 or std.mem.eql(u8, unit, "deg")) return v;
    if (std.mem.eql(u8, unit, "rad")) return std.math.radiansToDegrees(v);
    if (std.mem.eql(u8, unit, "grad")) return v * 0.9;
    if (std.mem.eql(u8, unit, "turn")) return v * 360;
    return null;
}

/// Whether bytes look like an SVG/XML document rather than a raster image.
fn looksLikeSvg(bytes: []const u8) bool {
    var s = bytes;
    if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) s = s[3..];
    s = std.mem.trimStart(u8, s, " \t\r\n");
    return std.mem.startsWith(u8, s, "<");
}

/// %XX escapes in a non-base64 data URI.
fn percentDecode(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '%') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |v| {
                try out.append(a, v);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(a, s[i]);
    }
    return out.items;
}

fn vertexAngle(v: Builder.Vertex) f32 {
    const deg = struct {
        fn f(p: Point) f32 {
            return std.math.radiansToDegrees(std.math.atan2(p.y, p.x));
        }
    }.f;
    if (v.in_dir != null and v.out_dir != null) {
        const a1 = deg(v.in_dir.?);
        var a2 = deg(v.out_dir.?);
        if (a2 - a1 > 180) a2 -= 360;
        if (a1 - a2 > 180) a2 += 360;
        return (a1 + a2) / 2;
    }
    if (v.out_dir) |o| return deg(o);
    if (v.in_dir) |i| return deg(i);
    return 0;
}

/// Marker positions with incoming and outgoing directions (SVG 2 §13.7.3).
fn markerVertices(arena: std.mem.Allocator, path: draw.Path, out: *std.ArrayList(Builder.Vertex)) !void {
    var pi: usize = 0;
    var cur: Point = .{ .x = 0, .y = 0 };
    var start: Point = cur;
    var start_index: usize = 0;
    for (path.verbs) |verb| switch (verb) {
        .move => {
            cur = path.points[pi];
            start = cur;
            pi += 1;
            start_index = out.items.len;
            try out.append(arena, .{ .p = cur, .in_dir = null, .out_dir = null });
        },
        .line, .quad, .cubic => {
            const n: usize = switch (verb) {
                .line => 1,
                .quad => 2,
                else => 3,
            };
            const pts = path.points[pi..][0..n];
            const end = pts[n - 1];
            // Directions: first/last control points that differ from the endpoints.
            var d0 = pts[0].sub(cur);
            if (d0.length() == 0) for (pts) |q| {
                if (!q.eql(cur)) {
                    d0 = q.sub(cur);
                    break;
                }
            };
            var d1 = end.sub(if (n >= 2) pts[n - 2] else cur);
            if (d1.length() == 0) d1 = end.sub(cur);
            if (out.items.len > 0) out.items[out.items.len - 1].out_dir = d0;
            try out.append(arena, .{ .p = end, .in_dir = d1, .out_dir = null });
            cur = end;
            pi += n;
        },
        .close => {
            // The closing segment back to the start, then the start vertex gets the closing
            // direction as its incoming one.
            const d = start.sub(cur);
            if (d.length() > 0) {
                if (out.items.len > 0) out.items[out.items.len - 1].out_dir = d;
                try out.append(arena, .{ .p = start, .in_dir = d, .out_dir = out.items[start_index].out_dir });
            } else if (out.items.len > 0) {
                out.items[out.items.len - 1].out_dir = out.items[start_index].out_dir;
            }
            out.items[start_index].in_dir = out.items[out.items.len - 1].in_dir;
            cur = start;
        },
    };
}

/// An ellipse as four cubic Béziers.
pub fn ellipse(pb: *draw.PathBuilder, a: std.mem.Allocator, cx: f32, cy: f32, rx: f32, ry: f32) !void {
    const k: f32 = 0.5522847498;
    try pb.moveTo(a, .{ .x = cx + rx, .y = cy });
    try pb.cubicTo(a, .{ .x = cx + rx, .y = cy + ry * k }, .{ .x = cx + rx * k, .y = cy + ry }, .{ .x = cx, .y = cy + ry });
    try pb.cubicTo(a, .{ .x = cx - rx * k, .y = cy + ry }, .{ .x = cx - rx, .y = cy + ry * k }, .{ .x = cx - rx, .y = cy });
    try pb.cubicTo(a, .{ .x = cx - rx, .y = cy - ry * k }, .{ .x = cx - rx * k, .y = cy - ry }, .{ .x = cx, .y = cy - ry });
    try pb.cubicTo(a, .{ .x = cx + rx * k, .y = cy - ry }, .{ .x = cx + rx, .y = cy - ry * k }, .{ .x = cx + rx, .y = cy });
    try pb.close(a);
}
