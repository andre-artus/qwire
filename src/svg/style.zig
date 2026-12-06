//! Computed style: presentation attributes, stylesheets and `style` attributes through the
//! CSS cascade, inheritance, custom properties, and theming (`color-scheme`, `light-dark()`,
//! `prefers-color-scheme`, `currentColor`, host variables).
//!
//! Which declarations apply to an element doesn't depend on its parent, so it's computed once
//! per element; computed values do depend on the parent, and are computed during the build
//! walk, so `use` instances inherit from the `use` element as SVG requires.

const std = @import("std");
const css = @import("css");
const diag = @import("diag");
const draw = @import("draw");
const font = @import("font");
const names = @import("names.zig");
const attrs = @import("attrs.zig");
const document = @import("document.zig");
const Document = document.Document;
const Property = names.Property;
const Token = css.Token;
const Length = css.Length;

pub const Theme = struct {
    /// Answers `prefers-color-scheme` and `light-dark()` for elements whose `color-scheme`
    /// allows it.
    color_scheme: css.ColorScheme = .light,
    /// The initial value of `color`, so `currentColor` matches the host's text.
    current_color: draw.Color = .black,
    /// Host custom properties (`--accent` → `#4493f8`), visible to `var()` everywhere.
    variables: []const Variable = &.{},

    pub const Variable = struct { name: []const u8, value: []const u8 };
};

pub const PaintFallback = union(enum) { none, color: css.Color };

pub const Paint = union(enum) {
    none,
    color: css.Color,
    url: struct { id: []const u8, fallback: ?PaintFallback },
    /// SVG 2 context paint: the fill or stroke of the context element (the shape a marker
    /// is on, or the <use> an element is instanced by). Resolved by the builder.
    context_fill,
    context_stroke,
};

pub const PaintOrderItem = enum(u2) { fill, stroke, markers };

pub const FilterFunction = enum { blur, brightness, contrast, drop_shadow, grayscale, hue_rotate, invert, opacity, saturate, sepia };

pub const FilterItem = union(enum) {
    url: []const u8,
    /// The arguments are resolved when the filter is built (they may use em, mm...).
    function: struct { kind: FilterFunction, args: []const Token },
};

/// A `filter` value: url() references and filter functions. Null if invalid (an unknown
/// function makes the whole value invalid, so the property is ignored).
fn filterList(arena: std.mem.Allocator, t: []const Token) !?[]const FilterItem {
    var out: std.ArrayList(FilterItem) = .empty;
    var i: usize = 0;
    while (i < t.len) {
        const x = t[i];
        switch (x.kind) {
            .whitespace => i += 1,
            .url => {
                try out.append(arena, .{ .url = attrs.parseIri(x.text) orelse return null });
                i += 1;
            },
            .function => {
                const close = css.values.closeOf(t, i) orelse return null;
                if (x.isFunction("url")) {
                    try out.append(arena, .{ .url = urlRef(t[i .. close + 1]) orelse return null });
                } else {
                    var name: [16]u8 = undefined;
                    if (x.text.len > name.len) return null;
                    for (x.text, 0..) |ch, k| name[k] = if (ch == '-') '_' else std.ascii.toLower(ch);
                    const kind = std.meta.stringToEnum(FilterFunction, name[0..x.text.len]) orelse return null;
                    try out.append(arena, .{ .function = .{ .kind = kind, .args = css.parser.trimWs(t[i + 1 .. close]) } });
                }
                i = close + 1;
            },
            else => return null,
        }
    }
    if (out.items.len == 0) return null;
    return out.items;
}

pub const Baseline = enum(u8) { auto, alphabetic, ideographic, middle, central, mathematical, hanging, text_bottom, text_top };

pub const BaselineShift = union(enum) { baseline, sub, super, length: Length };

pub const Overflow = enum(u8) { visible, hidden };

pub const TextRendering = enum { auto, outline, hinted };

pub const FontVariation = struct { tag: [4]u8, value: f32 };

pub const DecorationLines = packed struct {
    underline: bool = false,
    overline: bool = false,
    line_through: bool = false,

    pub fn any(l: DecorationLines) bool {
        return l.underline or l.overline or l.line_through;
    }
};

/// An element's text-decoration: its lines and its computed style (their paint).
pub const Decorator = struct {
    lines: DecorationLines,
    style: *const Style,
};

pub const Style = struct {
    // ---- inherited
    fill: Paint = .{ .color = .{ .rgba = .{ .r = 0, .g = 0, .b = 0 } } },
    fill_opacity: f32 = 1,
    fill_rule: draw.FillRule = .nonzero,
    stroke: Paint = .none,
    stroke_width: Length = .{ .value = 1 },
    stroke_opacity: f32 = 1,
    stroke_linecap: draw.LineCap = .butt,
    stroke_linejoin: draw.LineJoin = .miter,
    stroke_miterlimit: f32 = 4,
    stroke_dasharray: ?[]const Length = null,
    stroke_dashoffset: Length = .{ .value = 0 },
    color: css.Rgba = .{ .r = 0, .g = 0, .b = 0 },
    /// The computed `color-scheme`: which schemes the element supports.
    scheme_light: bool = true,
    scheme_dark: bool = false,
    /// The used scheme, for `light-dark()`.
    scheme: css.ColorScheme = .light,
    visible: bool = true,
    font_family: []const []const u8 = &.{},
    /// xml:lang / lang (inherited): the language, for font fallback and shaping.
    lang: []const u8 = "",
    font_size: f32 = 16,
    font_weight: u16 = 400,
    /// font-stretch as a percentage (variable fonts' width axis).
    font_stretch: f32 = 100,
    font_style: font.Style = .normal,
    text_anchor: enum(u8) { start, middle, end } = .start,
    letter_spacing: f32 = 0,
    word_spacing: f32 = 0,
    paint_order: [3]PaintOrderItem = .{ .fill, .stroke, .markers },
    clip_rule: draw.FillRule = .nonzero,
    marker_start: ?[]const u8 = null,
    marker_mid: ?[]const u8 = null,
    marker_end: ?[]const u8 = null,
    dominant_baseline: Baseline = .auto,
    preserve_space: bool = false,
    vertical: bool = false,
    rtl: bool = false,
    /// unicode-bidi: bidi-override (the element's text takes its `direction` as is).
    bidi_override: bool = false,
    crisp_edges: bool = false,
    /// `image-rendering: pixelated` (or optimizeSpeed, crisp-edges): nearest-neighbour.
    pixelated: bool = false,
    /// `font-kerning: none` turns kerning off.
    kerning: bool = true,
    /// text-rendering: geometricPrecision (outline glyphs) or optimizeLegibility/Speed
    /// (hinted); auto leaves it to the host (BuildOptions.outline_text).
    text_rendering: TextRendering = .auto,
    /// font-variant: small-caps.
    small_caps: bool = false,
    /// font-variation-settings: axis tags and values for variable fonts.
    font_variations: []const FontVariation = &.{},
    /// color-interpolation-filters: linearRGB (initial) or sRGB.
    linear_filters: bool = true,
    /// color-interpolation: sRGB (initial) or linearRGB (masks compute luminance with it).
    linear_interpolation: bool = false,
    /// Text decorations in effect: each element with `text-decoration` adds its lines,
    /// painted with its own fill and stroke (CSS propagates them to descendants' text).
    decorations: []const Decorator = &.{},
    // ---- not inherited
    /// This element's own `text-decoration` lines.
    text_decoration: DecorationLines = .{},
    /// mix-blend-mode.
    blend_mode: draw.filter.BlendMode = .normal,
    /// background-color (used on the outermost <svg>: its canvas).
    background: ?css.Color = null,
    /// `isolation: isolate`: the element is a group its children's blending stays inside.
    isolate: bool = false,
    opacity: f32 = 1,
    display: bool = true,
    overflow: ?Overflow = null,
    clip_path: ?[]const u8 = null,
    mask: ?[]const u8 = null,
    /// The `filter` chain: url(#id) references and CSS filter functions, applied in order.
    filter: []const FilterItem = &.{},
    /// `mask-type: alpha` (otherwise luminance).
    mask_alpha: bool = false,
    flood_color: css.Color = .{ .rgba = .{ .r = 0, .g = 0, .b = 0 } },
    flood_opacity: f32 = 1,
    lighting_color: css.Color = .{ .rgba = .{ .r = 1, .g = 1, .b = 1 } },
    stop_color: css.Color = .{ .rgba = .{ .r = 0, .g = 0, .b = 0 } },
    stop_opacity: f32 = 1,
    baseline_shift: BaselineShift = .baseline,
    alignment_baseline: Baseline = .auto,
    non_scaling_stroke: bool = false,
    /// The CSS `transform` property (the attribute is handled by the builder).
    transform: ?draw.Matrix = null,
    /// `transform-origin` (null: 0 0, the SVG default).
    transform_origin: ?[2]Length = null,
    /// Custom properties in scope.
    vars: ?*const css.Variables = null,

    /// Resets the non-inherited properties to their initial values (for a child).
    fn inheritFrom(parent: *const Style) Style {
        var s = parent.*;
        const initial: Style = .{};
        inline for (.{ "text_decoration", "background", "blend_mode", "isolate", "opacity", "display", "overflow", "clip_path", "mask", "mask_alpha", "filter", "flood_color", "flood_opacity", "lighting_color", "stop_color", "stop_opacity", "baseline_shift", "alignment_baseline", "non_scaling_stroke", "transform", "transform_origin" }) |f| {
            @field(s, f) = @field(initial, f);
        }
        return s;
    }

    /// `css.Color` to RGBA, with `currentColor` resolved against this element.
    pub fn resolve(s: *const Style, c: css.Color) css.Rgba {
        return switch (c) {
            .rgba => |x| x,
            .current_color => s.color,
        };
    }
};

const Source = struct {
    tokens: []const Token,
    location: diag.Location,
};

/// The presentation attributes and cascaded declarations of one element, in application
/// order (later wins).
const Declared = struct {
    custom: []const *const css.Declaration,
    props: []const struct { prop: Property, src: Source, shorthand: Shorthand },

    const Shorthand = enum { none, font, marker };
};

pub const Styler = struct {
    doc: *const Document,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    theme: Theme,
    diags: ?*diag.Diagnostics,
    rules: css.RuleSet,
    declared: []?Declared,
    root_vars: ?*const css.Variables,
    reported: std.StringHashMapUnmanaged(void) = .empty,
    applied: std.ArrayList(css.cascade.Applied) = .empty,
    /// Styles in the original tree (for gradients, clip paths, markers), memoised.
    original: []?*const Style,
    viewport: [2]f32,
    /// The root element's font size (rem), known once the root is computed.
    root_font_size: f32 = 16,
    /// Measures 1ch or 1ex in a style's font; without it they're half an em.
    font_unit: ?FontUnit = null,

    pub const FontUnit = struct {
        ctx: *const anyopaque,
        measure: *const fn (ctx: *const anyopaque, ch: bool, s: *const Style) ?f32,
    };

    /// A font-relative or absolute length (CSS Values 4 §6): em, ex and ch in `s`'s font.
    pub fn fontLength(self: *const Styler, l: Length, s: *const Style) ?f32 {
        if (l.unit == .ch or l.unit == .ex) if (self.font_unit) |fu| if (fu.measure(fu.ctx, l.unit == .ch, s)) |u| return l.value * u;
        return absoluteLength(l, s.font_size, self.root_font_size);
    }

    pub fn init(doc: *const Document, gpa: std.mem.Allocator, arena: std.mem.Allocator, theme: Theme, viewport: [2]f32, diags: ?*diag.Diagnostics) !Styler {
        const declared = try arena.alloc(?Declared, doc.count());
        @memset(declared, null);
        const original = try arena.alloc(?*const Style, doc.count());
        @memset(original, null);
        var root_vars: ?*const css.Variables = null;
        if (theme.variables.len > 0) {
            const v = try arena.create(css.Variables);
            v.* = .{};
            for (theme.variables) |hv| {
                const name = if (std.mem.startsWith(u8, hv.name, "--")) hv.name else try std.fmt.allocPrint(arena, "--{s}", .{hv.name});
                try v.map.put(arena, name, try css.parseValue(arena, hv.value));
            }
            root_vars = v;
        }
        return .{
            .doc = doc,
            .gpa = gpa,
            .arena = arena,
            .theme = theme,
            .diags = diags,
            .rules = try css.RuleSet.init(arena, doc.stylesheets.items, .{ .color_scheme = theme.color_scheme, .width = viewport[0], .height = viewport[1] }),
            .declared = declared,
            .root_vars = root_vars,
            .original = original,
            .viewport = viewport,
        };
    }

    pub fn deinit(self: *Styler) void {
        self.applied.deinit(self.gpa);
    }

    /// The style of the root's parent: initial values with the theme applied.
    pub fn initial(self: *const Styler) Style {
        const c = self.theme.current_color;
        return .{ .color = .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a }, .vars = self.root_vars };
    }

    /// The style of `el` in the original tree (its real ancestors).
    pub fn originalStyle(self: *Styler, el: u32) error{OutOfMemory}!*const Style {
        if (self.original[el]) |s| return s;
        const parent_style: Style = if (self.doc.parent(el)) |p| (try self.originalStyle(p)).* else self.initial();
        const s = try self.arena.create(Style);
        s.* = try self.compute(el, &parent_style);
        self.original[el] = s;
        return s;
    }

    fn reportOnce(self: *Styler, kind: diag.Kind, loc: diag.Location, key: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (self.reported.contains(key)) return;
        self.reported.put(self.arena, self.arena.dupe(u8, key) catch return, {}) catch return;
        diag.report(self.diags, kind, loc, fmt, args);
    }

    fn declare(self: *Styler, el: u32) error{OutOfMemory}!Declared {
        if (self.declared[el]) |d| return d;
        const a = self.arena;
        var custom: std.ArrayList(*const css.Declaration) = .empty;
        var props: std.ArrayList(@typeInfo(@FieldType(Declared, "props")).pointer.child) = .empty;
        const loc = self.doc.location(el);

        // 1. Presentation attributes (lowest precedence, SVG 2 §6.6).
        for (self.doc.attributesOf(el)) |at| {
            if (at.ns == .xml and std.mem.eql(u8, at.name, "space")) {
                const v = attrs.trim(at.value);
                const ws = if (std.mem.eql(u8, v, "preserve")) "pre" else "normal";
                try props.append(a, .{ .prop = .white_space, .src = .{ .tokens = try css.parseValue(a, ws), .location = loc }, .shorthand = .none });
                continue;
            }
            if (at.ns != .none) continue;
            const p = Property.fromName(at.name) orelse continue;
            if (!p.isPresentationAttribute()) continue;
            try props.append(a, .{ .prop = p, .src = .{ .tokens = try css.parseValue(a, at.value), .location = loc }, .shorthand = .none });
        }

        // 2. Stylesheets and the style attribute, in cascade order.
        var inline_decls: []const css.Declaration = &.{};
        if (self.doc.attr(el, "style")) |st| {
            inline_decls = css.parseDeclarations(a, st, .{ .diagnostics = self.diags, .location = loc }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.LimitExceeded => &.{},
            };
        }
        try css.cascade.collect(self.gpa, &self.rules, self.doc.selectorContext(), el, inline_decls, &self.applied);
        for (self.applied.items) |ap| {
            const d = ap.declaration;
            if (d.isCustom()) {
                try custom.append(a, d);
                continue;
            }
            const src: Source = .{ .tokens = d.value, .location = d.location };
            if (std.mem.eql(u8, d.name, "font")) {
                try props.append(a, .{ .prop = .font, .src = src, .shorthand = .font });
            } else if (std.mem.eql(u8, d.name, "marker")) {
                try props.append(a, .{ .prop = .marker, .src = src, .shorthand = .marker });
            } else if (Property.fromName(d.name)) |p| {
                try props.append(a, .{ .prop = p, .src = src, .shorthand = .none });
            } else if (!ignorable.has(d.name)) {
                self.reportOnce(.unsupported, d.location, d.name, "CSS property '{s}' is not supported; ignored", .{d.name});
            }
        }
        const result: Declared = .{ .custom = custom.items, .props = props.items };
        self.declared[el] = result;
        return result;
    }

    /// Computes the style of `el` as a child of `parent`.
    pub fn compute(self: *Styler, el: u32, parent: *const Style) error{OutOfMemory}!Style {
        var s = Style.inheritFrom(parent);
        const d = try self.declare(el);
        s.vars = try css.Variables.derive(self.arena, parent.vars, d.custom, .{});
        if (self.doc.xmlAttr(el, "lang") orelse self.doc.attr(el, "lang")) |l| s.lang = attrs.trim(l);

        // Winners per property (last declaration wins); shorthands expand in place.
        var win: [@typeInfo(Property).@"enum".field_names.len]?Source = @splat(null);
        for (d.props) |p| switch (p.shorthand) {
            .none => win[@backingInt(p.prop)] = p.src,
            .marker => {
                win[@backingInt(Property.marker_start)] = p.src;
                win[@backingInt(Property.marker_mid)] = p.src;
                win[@backingInt(Property.marker_end)] = p.src;
            },
            .font => win[@backingInt(Property.font)] = p.src,
        };

        // Apply `color-scheme` and compute `s.scheme` before `.color` so `color: light-dark(...)`
        // on the same element sees the element's own `color-scheme` (CSS Color Adjust §2.1).
        if (win[@backingInt(Property.color_scheme)]) |src| try self.apply(&s, parent, .color_scheme, src);
        s.scheme = if (s.scheme_dark and (self.theme.color_scheme == .dark or !s.scheme_light)) .dark else .light;
        // Properties other values depend on go next.
        const first = [_]Property{ .color_scheme, .font, .font_size, .font_family, .font_weight, .font_style, .color };
        for (first[1..]) |p| if (win[@backingInt(p)]) |src| try self.apply(&s, parent, p, src);
        for (win, 0..) |maybe, i| {
            const p: Property = @fromBackingInt(@intCast(i));
            if (std.mem.indexOfScalar(Property, &first, p) != null) continue;
            if (maybe) |src| try self.apply(&s, parent, p, src);
        }
        if (s.text_decoration.any()) {
            const own = try self.arena.create(Style);
            own.* = s;
            const list = try self.arena.alloc(Decorator, parent.decorations.len + 1);
            @memcpy(list[0..parent.decorations.len], parent.decorations);
            list[parent.decorations.len] = .{ .lines = s.text_decoration, .style = own };
            s.decorations = list;
        }
        return s;
    }

    fn apply(self: *Styler, s: *Style, parent: *const Style, p: Property, src: Source) error{OutOfMemory}!void {
        var tokens = src.tokens;
        if (css.cascade.hasVar(tokens)) {
            tokens = try css.cascade.substitute(self.arena, tokens, s.vars, .{}) orelse {
                diag.reportFallback(self.diags, .invalid_value, src.location, "var() in '{s}' refers to an undefined custom property", .{cssName(p)}, "the property is unset", .{});
                return self.cssWide(s, parent, p, .unset);
            };
        }
        if (css.values.parseIdent(tokens)) |kw| {
            if (std.ascii.eqlIgnoreCase(kw, "inherit")) return self.cssWide(s, parent, p, .inherit);
            if (std.ascii.eqlIgnoreCase(kw, "initial")) return self.cssWide(s, parent, p, .initial);
            if (std.ascii.eqlIgnoreCase(kw, "unset") or std.ascii.eqlIgnoreCase(kw, "revert") or std.ascii.eqlIgnoreCase(kw, "revert-layer")) return self.cssWide(s, parent, p, .unset);
        }
        if (!try self.applyValue(s, parent, p, tokens, src.location)) {
            diag.report(self.diags, .invalid_value, src.location, "invalid value for '{s}'; ignored", .{cssName(p)});
        }
    }

    fn cssWide(self: *Styler, s: *Style, parent: *const Style, p: Property, kind: enum { inherit, initial, unset }) void {
        const from_parent = kind == .inherit or (kind == .unset and p.inherited());
        const initial_style = self.initial();
        const src_style: *const Style = if (from_parent) parent else &initial_style;
        switch (p) {
            inline else => |tag| {
                const field = comptime styleField(tag);
                if (field.len > 0) @field(s, field) = @field(src_style, field);
            },
        }
        // overflow left unset means the UA default (hidden on viewport elements, else
        // visible); inheriting takes the parent's value, which for a parent without one is
        // visible (the root, groups).
        if (p == .overflow and from_parent and s.overflow == null) s.overflow = .visible;
    }

    /// Returns false if the value is invalid for the property.
    fn applyValue(self: *Styler, s: *Style, parent: *const Style, p: Property, t: []const Token, loc: diag.Location) error{OutOfMemory}!bool {
        const ident = css.values.parseIdent(t);
        switch (p) {
            .fill => s.fill = paintValue(t, s.scheme) orelse return false,
            .stroke => s.stroke = paintValue(t, s.scheme) orelse return false,
            .fill_opacity => s.fill_opacity = opacityValue(t) orelse return false,
            .stroke_opacity => s.stroke_opacity = opacityValue(t) orelse return false,
            .opacity => s.opacity = opacityValue(t) orelse return false,
            .stop_opacity => s.stop_opacity = opacityValue(t) orelse return false,
            .flood_opacity => s.flood_opacity = opacityValue(t) orelse return false,
            .fill_rule => s.fill_rule = fillRule(ident) orelse return false,
            .clip_rule => s.clip_rule = fillRule(ident) orelse return false,
            .stroke_width => {
                const l = css.values.parseLength(t) orelse return false;
                if (l.value < 0) return false;
                s.stroke_width = l;
            },
            .stroke_linecap => s.stroke_linecap = std.meta.stringToEnum(draw.LineCap, ident orelse return false) orelse return false,
            .stroke_linejoin => {
                const v = ident orelse return false;
                s.stroke_linejoin = if (std.mem.eql(u8, v, "miter")) .miter else if (std.mem.eql(u8, v, "round")) .round else if (std.mem.eql(u8, v, "bevel")) .bevel else if (std.mem.eql(u8, v, "miter-clip") or std.mem.eql(u8, v, "arcs")) blk: {
                    diag.reportFallback(self.diags, .approximation, loc, "stroke-linejoin: {s}", .{v}, "drawn as miter", .{});
                    break :blk .miter;
                } else return false;
            },
            .stroke_miterlimit => {
                const v = css.values.parseNumber(t) orelse return false;
                if (v < 1) return false;
                s.stroke_miterlimit = v;
            },
            .stroke_dasharray => s.stroke_dasharray = (try dashArray(self.arena, t)) orelse return false,
            .stroke_dashoffset => s.stroke_dashoffset = css.values.parseLength(t) orelse return false,
            .color => {
                const c = css.values.parseColor(t, s.scheme) orelse return false;
                s.color = switch (c) {
                    .rgba => |x| x,
                    .current_color => parent.color,
                };
            },
            .color_scheme => {
                var light = false;
                var dark = false;
                var it = css.values.nonWs(t);
                while (it.next()) |x| {
                    if (x.kind != .ident) return false;
                    if (x.isIdent("normal")) {
                        light = true;
                    } else if (x.isIdent("light")) light = true else if (x.isIdent("dark")) dark = true else if (!x.isIdent("only")) {}
                }
                if (!light and !dark) return false;
                s.scheme_light = light;
                s.scheme_dark = dark;
            },
            .visibility => {
                const v = ident orelse return false;
                s.visible = if (std.mem.eql(u8, v, "visible")) true else if (std.mem.eql(u8, v, "hidden") or std.mem.eql(u8, v, "collapse")) false else return false;
            },
            .display => s.display = !std.mem.eql(u8, ident orelse "inline", "none"),
            .overflow => {
                const v = ident orelse return false;
                s.overflow = if (std.mem.eql(u8, v, "visible") or std.mem.eql(u8, v, "auto")) .visible else if (std.mem.eql(u8, v, "hidden") or std.mem.eql(u8, v, "scroll") or std.mem.eql(u8, v, "clip")) .hidden else return false;
            },
            .font_family => s.font_family = try fontFamilies(self.arena, t) orelse return false,
            .font_size => s.font_size = fontSize(self, t, parent) orelse return false,
            .font_weight => s.font_weight = fontWeight(t, parent.font_weight) orelse return false,
            .font_style => s.font_style = fontStyle(t) orelse return false,
            .font => return self.fontShorthand(s, parent, t),
            .text_anchor => {
                const v = ident orelse return false;
                s.text_anchor = std.meta.stringToEnum(@TypeOf(s.text_anchor), v) orelse return false;
            },
            .letter_spacing => s.letter_spacing = spacing(self, t, s) orelse return false,
            .word_spacing => s.word_spacing = spacing(self, t, s) orelse return false,
            .paint_order => s.paint_order = paintOrder(t) orelse return false,
            .marker_start => s.marker_start = markerRef(t) orelse return false,
            .marker_mid => s.marker_mid = markerRef(t) orelse return false,
            .marker_end => s.marker_end = markerRef(t) orelse return false,
            .marker => {
                const r = markerRef(t) orelse return false;
                s.marker_start = r;
                s.marker_mid = r;
                s.marker_end = r;
            },
            .dominant_baseline => s.dominant_baseline = baseline(ident orelse return false) orelse return false,
            .alignment_baseline => s.alignment_baseline = baseline(ident orelse return false) orelse return false,
            .baseline_shift => s.baseline_shift = if (ident) |v| (if (std.mem.eql(u8, v, "sub")) .sub else if (std.mem.eql(u8, v, "super")) .super else if (std.mem.eql(u8, v, "baseline")) .baseline else return false) else .{ .length = css.values.parseLength(t) orelse return false },
            .white_space => {
                const v = ident orelse return false;
                s.preserve_space = std.mem.eql(u8, v, "pre") or std.mem.eql(u8, v, "pre-wrap") or std.mem.eql(u8, v, "break-spaces");
            },
            .writing_mode => {
                const v = ident orelse return false;
                s.vertical = std.mem.startsWith(u8, v, "vertical") or std.mem.startsWith(u8, v, "tb");
            },
            .direction => s.rtl = std.mem.eql(u8, ident orelse return false, "rtl"),
            .shape_rendering => s.crisp_edges = std.mem.eql(u8, ident orelse return false, "crispEdges"),
            .clip_path => s.clip_path = if (ident != null and std.mem.eql(u8, ident.?, "none")) null else (urlRef(t) orelse {
                self.reportOnce(.unsupported, loc, "clip-path-shape", "clip-path shapes are not supported; drawn unclipped", .{});
                return true;
            }),
            .mask => s.mask = if (ident != null and std.mem.eql(u8, ident.?, "none")) null else (urlRef(t) orelse {
                self.reportOnce(.unsupported, loc, "mask-image", "mask images are not supported; drawn unmasked", .{});
                return true;
            }),
            .filter => {
                if (ident != null and std.mem.eql(u8, ident.?, "none")) {
                    s.filter = &.{};
                    return true;
                }
                s.filter = (try filterList(self.arena, t)) orelse return false;
            },
            .stop_color => s.stop_color = css.values.parseColor(t, s.scheme) orelse return false,
            .flood_color => s.flood_color = css.values.parseColor(t, s.scheme) orelse return false,
            .lighting_color => s.lighting_color = css.values.parseColor(t, s.scheme) orelse return false,
            .color_interpolation_filters => {
                const v = ident orelse return false;
                if (std.mem.eql(u8, v, "sRGB")) {
                    s.linear_filters = false;
                } else if (std.mem.eql(u8, v, "linearRGB") or std.mem.eql(u8, v, "auto")) {
                    s.linear_filters = true;
                } else return false;
            },
            .vector_effect => {
                const v = ident orelse return false;
                s.non_scaling_stroke = std.mem.eql(u8, v, "non-scaling-stroke");
            },
            .transform => s.transform = if (ident != null and std.mem.eql(u8, ident.?, "none")) null else cssTransform(t) orelse return false,
            .font_variation_settings => s.font_variations = (try fontVariations(self.arena, t)) orelse return false,
            .background_color => s.background = if (ident != null and std.ascii.eqlIgnoreCase(ident.?, "transparent")) null else css.values.parseColor(t, s.scheme) orelse return false,
            .mix_blend_mode => s.blend_mode = blendMode(ident orelse return false) orelse return false,
            .isolation => {
                const v = ident orelse return false;
                if (!std.mem.eql(u8, v, "auto") and !std.mem.eql(u8, v, "isolate")) return false;
                s.isolate = std.mem.eql(u8, v, "isolate");
            },
            .transform_origin => s.transform_origin = transformOrigin(t) orelse return false,
            .text_decoration => s.text_decoration = decorationLines(t) orelse return false,
            .clip => self.reportOnce(.unsupported, loc, "clip", "the 'clip' property is not supported; ignored", .{}),
            // Accepted, no effect on a static render (or handled elsewhere).
            .image_rendering => {
                const v = ident orelse return false;
                s.pixelated = std.mem.eql(u8, v, "pixelated") or std.mem.eql(u8, v, "optimizeSpeed") or std.mem.eql(u8, v, "crisp-edges") or std.mem.eql(u8, v, "optimize-contrast");
            },
            .font_kerning => {
                const v = ident orelse return false;
                if (!std.mem.eql(u8, v, "auto") and !std.mem.eql(u8, v, "normal") and !std.mem.eql(u8, v, "none")) return false;
                s.kerning = !std.mem.eql(u8, v, "none");
            },
            .mask_type => {
                const v = ident orelse return false;
                if (!std.mem.eql(u8, v, "alpha") and !std.mem.eql(u8, v, "luminance")) return false;
                s.mask_alpha = std.mem.eql(u8, v, "alpha");
            },
            .color_interpolation => {
                const v = ident orelse return false;
                if (std.mem.eql(u8, v, "linearRGB")) {
                    s.linear_interpolation = true;
                } else if (std.mem.eql(u8, v, "sRGB") or std.mem.eql(u8, v, "auto")) {
                    s.linear_interpolation = false;
                } else return false;
            },
            .unicode_bidi => s.bidi_override = std.mem.eql(u8, ident orelse return false, "bidi-override") or std.mem.eql(u8, ident.?, "isolate-override"),
            .font_stretch => s.font_stretch = fontStretch(t) orelse return false,
            .text_rendering => {
                const v = ident orelse return false;
                s.text_rendering = if (std.mem.eql(u8, v, "auto")) .auto else if (std.mem.eql(u8, v, "geometricPrecision")) .outline else if (std.mem.eql(u8, v, "optimizeLegibility") or std.mem.eql(u8, v, "optimizeSpeed")) .hinted else return false;
            },
            .font_variant => {
                const v = ident orelse return false;
                if (std.mem.eql(u8, v, "small-caps")) {
                    s.small_caps = true;
                } else if (std.mem.eql(u8, v, "normal")) {
                    s.small_caps = false;
                } else return false;
            },
        }
        return true;
    }

    fn paintValue(t: []const Token, scheme: css.ColorScheme) ?Paint {
        var it = css.values.nonWs(t);
        const first = it.peek() orelse return null;
        if (first.isIdent("none") and t.len == 1) return .none;
        if ((first.isIdent("context-fill") or first.isIdent("context-stroke")) and css.parser.trimWs(t).len == 1)
            return if (first.isIdent("context-fill")) .context_fill else .context_stroke;
        if (first.kind == .url or first.isFunction("url")) {
            const id = urlRef(t[0..urlEnd(t)]) orelse return null;
            const rest = css.parser.trimWs(t[urlEnd(t)..]);
            var fallback: ?PaintFallback = null;
            if (rest.len > 0) {
                if (css.values.parseIdent(rest)) |kw| {
                    if (std.mem.eql(u8, kw, "none")) fallback = .none;
                }
                if (fallback == null) fallback = .{ .color = css.values.parseColor(rest, scheme) orelse return null };
            }
            return .{ .url = .{ .id = id, .fallback = fallback } };
        }
        return .{ .color = css.values.parseColor(t, scheme) orelse return null };
    }

    fn fontShorthand(self: *Styler, s: *Style, parent: *const Style, t: []const Token) !bool {
        // [style] [variant] [weight] [stretch] size[/line-height] family
        var i: usize = 0;
        const toks = css.parser.trimWs(t);
        var style: font.Style = .normal;
        var weight: u16 = 400;
        var small_caps = false;
        while (i < toks.len) : (i += 1) {
            const x = toks[i];
            if (x.kind == .whitespace) continue;
            if (x.kind == .ident) {
                if (fontStyle(toks[i .. i + 1])) |fs| {
                    style = fs;
                    continue;
                }
                if (x.isIdent("normal")) continue;
                if (x.isIdent("small-caps")) {
                    small_caps = true;
                    continue;
                }
                if (fontWeight(toks[i .. i + 1], parent.font_weight)) |w| {
                    weight = w;
                    continue;
                }
                if (fontSize(self, toks[i .. i + 1], parent) == null) return false;
            }
            if (x.kind == .number and x.number >= 1 and x.number <= 1000) {
                weight = @intFromFloat(x.number);
                continue;
            }
            break;
        }
        if (i >= toks.len) return false;
        const size = fontSize(self, toks[i .. i + 1], parent) orelse return false;
        i += 1;
        // Skip /line-height (bounds-check before advancing so `font: 12px /` cannot panic OOB).
        while (i < toks.len and toks[i].kind == .whitespace) i += 1;
        if (i < toks.len and toks[i].isDelim('/')) {
            i += 1;
            while (i < toks.len and toks[i].kind == .whitespace) i += 1;
            if (i >= toks.len) return false;
            i += 1;
        }
        if (i >= toks.len) return false;
        const fams = try fontFamilies(self.arena, toks[i..]) orelse return false;
        s.font_style = style;
        s.font_weight = weight;
        s.small_caps = small_caps;
        // A shorthand resets its other subproperties too (CSS Fonts 4 §2.8).
        s.kerning = true;
        s.font_stretch = 100;
        s.font_variations = &.{};
        s.font_size = size;
        s.font_family = fams;
        return true;
    }
};

fn cssName(p: Property) []const u8 {
    return switch (p) {
        inline else => |tag| comptime blk: {
            const n = @tagName(tag);
            var buf: [n.len]u8 = undefined;
            for (n, 0..) |c, i| buf[i] = if (c == '_') '-' else c;
            const final = buf;
            break :blk &final;
        },
    };
}

/// The Style field a property sets (for inherit/initial), or "" for properties without one.
fn styleField(comptime p: Property) []const u8 {
    return switch (p) {
        .transform_origin => "transform_origin",
        .fill, .fill_opacity, .fill_rule, .stroke, .stroke_width, .stroke_opacity, .stroke_linecap, .stroke_linejoin, .stroke_miterlimit, .stroke_dasharray, .stroke_dashoffset, .color, .font_family, .font_size, .font_weight, .font_style, .text_anchor, .letter_spacing, .word_spacing, .paint_order, .clip_rule, .marker_start, .marker_mid, .marker_end, .dominant_baseline, .opacity, .overflow, .clip_path, .mask, .filter, .stop_color, .stop_opacity, .baseline_shift, .alignment_baseline, .transform => @tagName(p),
        .visibility => "visible",
        .display => "display",
        .white_space => "preserve_space",
        .vector_effect => "non_scaling_stroke",
        .writing_mode => "vertical",
        .direction => "rtl",
        .shape_rendering => "crisp_edges",
        .image_rendering => "pixelated",
        .font_kerning => "kerning",
        .text_decoration => "text_decoration",
        .font_variation_settings => "font_variations",
        .font_stretch => "font_stretch",
        .font_variant => "small_caps",
        .text_rendering => "text_rendering",
        .mix_blend_mode => "blend_mode",
        .background_color => "background",
        .isolation => "isolate",
        .color_interpolation_filters => "linear_filters",
        .color_interpolation => "linear_interpolation",
        .mask_type => "mask_alpha",
        .flood_color => "flood_color",
        .flood_opacity => "flood_opacity",
        .lighting_color => "lighting_color",
        else => "",
    };
}

/// CSS properties that don't affect a static SVG render: not reported.
const ignorable = std.StaticStringMap(void).initComptime(.{
    .{ "cursor", {} },                 .{ "pointer-events", {} },          .{ "user-select", {} },           .{ "-webkit-user-select", {} },
    .{ "-moz-user-select", {} },       .{ "-ms-user-select", {} },         .{ "transition", {} },            .{ "animation", {} },
    .{ "line-height", {} },            .{ "box-sizing", {} },              .{ "will-change", {} },           .{ "touch-action", {} },
    .{ "speak", {} },                  .{ "enable-background", {} },       .{ "content", {} },               .{ "outline", {} },
    .{ "-webkit-font-smoothing", {} }, .{ "-moz-osx-font-smoothing", {} }, .{ "font-feature-settings", {} }, .{ "font-variant-ligatures", {} },
    .{ "font-variant-numeric", {} },   .{ "font-optical-sizing", {} },     .{ "text-align", {} },            .{ "vertical-align", {} },
    .{ "background", {} },             .{ "border", {} },                  .{ "margin", {} },
    .{ "padding", {} },                .{ "width", {} },                   .{ "height", {} },                .{ "position", {} },
    .{ "z-index", {} },                .{ "max-width", {} },               .{ "text-shadow", {} },           .{ "box-shadow", {} },
    .{ "white-space-collapse", {} },
});

fn opacityValue(t: []const Token) ?f32 {
    var it = css.values.nonWs(t);
    const x = it.next() orelse return null;
    if (!it.done()) return null;
    const v: f32 = switch (x.kind) {
        .number => @floatCast(x.number),
        .percentage => @as(f32, @floatCast(x.number)) / 100,
        else => return null,
    };
    return std.math.clamp(v, 0, 1);
}

fn fillRule(ident: ?[]const u8) ?draw.FillRule {
    const v = ident orelse return null;
    if (std.mem.eql(u8, v, "nonzero")) return .nonzero;
    if (std.mem.eql(u8, v, "evenodd")) return .evenodd;
    return null;
}

fn dashArray(arena: std.mem.Allocator, t: []const Token) !??[]const Length {
    if (css.values.parseIdent(t)) |v| return if (std.mem.eql(u8, v, "none")) @as(?[]const Length, null) else null;
    var out: std.ArrayList(Length) = .empty;
    var it = css.values.nonWs(t);
    var expect_value = true;
    while (it.next()) |x| {
        if (x.kind == .comma) {
            if (expect_value) return null;
            expect_value = true;
            continue;
        }
        const l = css.values.lengthOf(x) orelse return null;
        if (l.value < 0) return null;
        try out.append(arena, l);
        expect_value = false;
    }
    if (out.items.len == 0) return null;
    return @as(?[]const Length, out.items);
}

fn fontFamilies(arena: std.mem.Allocator, t: []const Token) !?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    for (t) |x| switch (x.kind) {
        .comma => {
            if (cur.items.len > 0) try out.append(arena, try arena.dupe(u8, std.mem.trim(u8, cur.items, " ")));
            cur = .empty;
        },
        .string => try cur.appendSlice(arena, x.text),
        .ident => {
            if (cur.items.len > 0) try cur.append(arena, ' ');
            try cur.appendSlice(arena, x.text);
        },
        .whitespace => {},
        else => return null,
    };
    if (cur.items.len > 0) try out.append(arena, try arena.dupe(u8, std.mem.trim(u8, cur.items, " ")));
    if (out.items.len == 0) return null;
    return out.items;
}

/// Computed font-size in px.
/// font-size: relative units refer to the parent's font (CSS Fonts 4 §2.5).
fn fontSize(self: *const Styler, t: []const Token, parent_style: *const Style) ?f32 {
    const parent = parent_style.font_size;
    if (css.values.parseIdent(t)) |v| {
        const map = std.StaticStringMap(f32).initComptime(.{
            .{ "xx-small", 9 }, .{ "x-small", 10 },  .{ "small", 13 },     .{ "medium", 16 }, .{ "large", 18 },
            .{ "x-large", 24 }, .{ "xx-large", 32 }, .{ "xxx-large", 48 },
        });
        if (map.get(v)) |px| return px;
        if (std.mem.eql(u8, v, "larger")) return parent * 1.2;
        if (std.mem.eql(u8, v, "smaller")) return parent / 1.2;
        return null;
    }
    const l = css.values.parseLength(t) orelse return null;
    if (l.value < 0) return null;
    return self.fontLength(l, parent_style) orelse switch (l.unit) {
        .percent => parent * l.value / 100,
        else => null,
    };
}

/// A length that doesn't depend on the viewport: px, physical units, em/ex/rem/ch.
pub fn absoluteLength(l: Length, font_size: f32, root_font_size: f32) ?f32 {
    return switch (l.unit) {
        .none, .px => l.value,
        .pt => l.value * 4.0 / 3.0,
        .pc => l.value * 16,
        .in => l.value * 96,
        .cm => l.value * 96 / 2.54,
        .mm => l.value * 96 / 25.4,
        .q => l.value * 96 / 101.6,
        .em => l.value * font_size,
        .ex => l.value * font_size / 2,
        .ch => l.value * font_size / 2,
        .rem => l.value * root_font_size,
        else => null,
    };
}

fn fontWeight(t: []const Token, parent: u16) ?u16 {
    if (css.values.parseIdent(t)) |v| {
        if (std.mem.eql(u8, v, "normal")) return 400;
        if (std.mem.eql(u8, v, "bold")) return 700;
        if (std.mem.eql(u8, v, "bolder")) return if (parent < 350) 400 else if (parent < 550) 700 else 900;
        if (std.mem.eql(u8, v, "lighter")) return if (parent < 550) 100 else if (parent < 750) 400 else 700;
        return null;
    }
    const n = css.values.parseNumber(t) orelse return null;
    if (n < 1 or n > 1000) return null;
    return @intFromFloat(n);
}

fn fontStyle(t: []const Token) ?font.Style {
    var it = css.values.nonWs(t);
    const x = it.next() orelse return null;
    if (x.isIdent("normal")) return if (it.done()) .normal else null;
    if (x.isIdent("italic")) return if (it.done()) .italic else null;
    if (x.isIdent("oblique")) return .oblique;
    return null;
}

/// letter-spacing, word-spacing: normal, a length, or (CSS Text 4) a percentage of the font
/// size.
fn spacing(self: *const Styler, t: []const Token, s: *const Style) ?f32 {
    const font_size = s.font_size;
    if (css.values.parseIdent(t)) |v| return if (std.mem.eql(u8, v, "normal")) 0 else null;
    const l = css.values.parseLength(t) orelse return null;
    if (l.unit == .percent) return l.value / 100 * font_size;
    return self.fontLength(l, s);
}

/// font-stretch: a keyword or a percentage.
fn fontStretch(t: []const Token) ?f32 {
    if (css.values.parseIdent(t)) |v| {
        const map = std.StaticStringMap(f32).initComptime(.{
            .{ "ultra-condensed", 50 }, .{ "extra-condensed", 62.5 }, .{ "condensed", 75 },   .{ "semi-condensed", 87.5 },
            .{ "normal", 100 },         .{ "semi-expanded", 112.5 },  .{ "expanded", 125 },    .{ "extra-expanded", 150 },
            .{ "ultra-expanded", 200 },
        });
        return map.get(v);
    }
    var it = css.values.nonWs(t);
    const x = it.next() orelse return null;
    if (x.kind != .percentage or x.number < 0 or !it.done()) return null;
    return @floatCast(x.number);
}

/// font-variation-settings: `normal`, or a comma-separated list of a four-character string
/// and a number.
fn fontVariations(a: std.mem.Allocator, t: []const Token) !?[]const FontVariation {
    var out: std.ArrayList(FontVariation) = .empty;
    var it = css.values.nonWs(t);
    if (it.peek()) |first| if (first.isIdent("normal")) {
        _ = it.next();
        return if (it.done()) &.{} else null;
    };
    while (true) {
        const tag = it.next() orelse return null;
        if (tag.kind != .string or tag.text.len != 4) return null;
        for (tag.text) |ch| if (ch < 0x20 or ch > 0x7E) return null;
        const num = it.next() orelse return null;
        if (num.kind != .number) return null;
        try out.append(a, .{ .tag = tag.text[0..4].*, .value = @floatCast(num.number) });
        const sep = it.next() orelse break;
        if (sep.kind != .comma) return null;
    }
    return out.items;
}

/// A CSS <blend-mode> (or plus-lighter).
fn blendMode(v: []const u8) ?draw.filter.BlendMode {
    var buf: [16]u8 = undefined;
    if (v.len > buf.len) return null;
    for (v, 0..) |ch, k| buf[k] = if (ch == '-') '_' else if (ch == '_') return null else ch;
    return std.meta.stringToEnum(draw.filter.BlendMode, buf[0..v.len]);
}

/// `text-decoration` lines: `none` or a space-separated set of underline, overline and
/// line-through (blink is accepted and ignored).
fn decorationLines(t: []const Token) ?DecorationLines {
    var l: DecorationLines = .{};
    var it = css.values.nonWs(t);
    var n: usize = 0;
    while (it.next()) |x| : (n += 1) {
        if (x.isIdent("none") and n == 0 and it.done()) return .{};
        if (x.isIdent("underline")) {
            l.underline = true;
        } else if (x.isIdent("overline")) {
            l.overline = true;
        } else if (x.isIdent("line-through")) {
            l.line_through = true;
        } else if (!x.isIdent("blink")) return null;
    }
    return if (n == 0) null else l;
}

fn paintOrder(t: []const Token) ?[3]PaintOrderItem {
    var order: [3]PaintOrderItem = undefined;
    var n: usize = 0;
    var it = css.values.nonWs(t);
    while (it.next()) |x| {
        if (x.isIdent("normal") and n == 0 and it.done()) return .{ .fill, .stroke, .markers };
        const item: PaintOrderItem = if (x.isIdent("fill")) .fill else if (x.isIdent("stroke")) .stroke else if (x.isIdent("markers")) .markers else return null;
        if (std.mem.indexOfScalar(PaintOrderItem, order[0..n], item) != null) return null;
        order[n] = item;
        n += 1;
        if (n > 3) return null;
    }
    if (n == 0) return null;
    // Missing items follow in their default order.
    for ([_]PaintOrderItem{ .fill, .stroke, .markers }) |item| {
        if (std.mem.indexOfScalar(PaintOrderItem, order[0..n], item) == null) {
            order[n] = item;
            n += 1;
        }
    }
    return order;
}

fn baseline(v: []const u8) ?Baseline {
    const map = std.StaticStringMap(Baseline).initComptime(.{
        .{ "auto", .auto },                 .{ "alphabetic", .alphabetic },       .{ "baseline", .alphabetic },
        .{ "ideographic", .ideographic },   .{ "middle", .middle },               .{ "central", .central },
        .{ "mathematical", .mathematical }, .{ "hanging", .hanging },             .{ "text-bottom", .text_bottom },
        .{ "text-top", .text_top },         .{ "text-after-edge", .text_bottom }, .{ "text-before-edge", .text_top },
        .{ "after-edge", .text_bottom },    .{ "before-edge", .text_top },        .{ "use-script", .auto },
        .{ "no-change", .auto },            .{ "reset-size", .auto },
    });
    return map.get(v);
}

fn urlEnd(t: []const Token) usize {
    var i: usize = 0;
    while (i < t.len and t[i].kind == .whitespace) i += 1;
    if (i >= t.len) return t.len;
    if (t[i].kind == .url) return i + 1;
    if (t[i].kind == .function) return (css.values.closeOf(t, i) orelse t.len - 1) + 1;
    return t.len;
}

/// url(#id) or url("#id"): the id.
pub fn urlRef(t: []const Token) ?[]const u8 {
    var it = css.values.nonWs(t);
    const x = it.next() orelse return null;
    if (x.kind == .url) {
        if (!it.done()) return null;
        return attrs.parseIri(x.text);
    }
    if (x.isFunction("url")) {
        const s = it.next() orelse return null;
        if (s.kind != .string) return null;
        const close = it.next() orelse return null;
        if (close.kind != .rparen or !it.done()) return null;
        return attrs.parseIri(s.text);
    }
    return null;
}

fn markerRef(t: []const Token) ?(?[]const u8) {
    if (css.values.parseIdent(t)) |v| return if (std.mem.eql(u8, v, "none")) @as(?[]const u8, null) else null;
    return @as(?[]const u8, urlRef(t) orelse return null);
}

/// `transform-origin`: one or two of keywords, lengths, percentages (a third, z, is ignored).
fn transformOrigin(t: []const Token) ?[2]Length {
    var vals: [3]Token = undefined;
    var n: usize = 0;
    var it = css.values.nonWs(t);
    while (it.next()) |v| {
        if (n == 3) return null;
        vals[n] = v;
        n += 1;
    }
    if (n == 0) return null;
    const pct = struct {
        fn f(v: f32) Length {
            return .{ .value = v, .unit = .percent };
        }
    }.f;
    var x: Length = pct(50);
    var y: Length = pct(50);
    var x_set = false;
    for (vals[0..@min(n, 2)], 0..) |v, i| {
        if (v.kind == .ident) {
            if (v.isIdent("left")) {
                x = pct(0);
                x_set = true;
            } else if (v.isIdent("right")) {
                x = pct(100);
                x_set = true;
            } else if (v.isIdent("top")) {
                y = pct(0);
            } else if (v.isIdent("bottom")) {
                y = pct(100);
            } else if (!v.isIdent("center")) return null;
            continue;
        }
        const l = css.values.lengthOf(v) orelse return null;
        if (i == 0 and !x_set) {
            x = l;
            x_set = true;
        } else y = l;
    }
    return .{ x, y };
}

/// The CSS transform property: functions with units (translate(10px), rotate(45deg)...).
fn cssTransform(t: []const Token) ?draw.Matrix {
    var m: draw.Matrix = .identity;
    var i: usize = 0;
    while (i < t.len) {
        if (t[i].kind == .whitespace) {
            i += 1;
            continue;
        }
        if (t[i].kind != .function) return null;
        const close = css.values.closeOf(t, i) orelse return null;
        var args: [6]f32 = undefined;
        var n: usize = 0;
        var it = css.values.nonWs(t[i + 1 .. close]);
        while (it.next()) |x| {
            if (x.kind == .comma) continue;
            if (n == 6) return null;
            const v: f32 = @floatCast(x.number);
            const arg: f32 = switch (x.kind) {
                .number => v,
                .dimension => blk: {
                    if (std.ascii.eqlIgnoreCase(x.text, "px")) break :blk v;
                    if (std.ascii.eqlIgnoreCase(x.text, "deg")) break :blk v;
                    if (std.ascii.eqlIgnoreCase(x.text, "rad")) break :blk std.math.radiansToDegrees(v);
                    if (std.ascii.eqlIgnoreCase(x.text, "turn")) break :blk v * 360;
                    if (std.ascii.eqlIgnoreCase(x.text, "grad")) break :blk v * 0.9;
                    return null;
                },
                else => return null,
            };
            // Reject non-finite transform arguments (e.g. `@floatCast` overflow to +/-inf) instead of polluting the matrix with NaN.
            if (!std.math.isFinite(arg)) return null;
            args[n] = arg;
            n += 1;
        }
        const name = t[i].text;
        const f: draw.Matrix = if (std.ascii.eqlIgnoreCase(name, "translate") and (n == 1 or n == 2)) draw.Matrix.translate(args[0], if (n == 2) args[1] else 0) else if (std.ascii.eqlIgnoreCase(name, "translatex") and n == 1) draw.Matrix.translate(args[0], 0) else if (std.ascii.eqlIgnoreCase(name, "translatey") and n == 1) draw.Matrix.translate(0, args[0]) else if (std.ascii.eqlIgnoreCase(name, "scale") and (n == 1 or n == 2)) draw.Matrix.scale(args[0], if (n == 2) args[1] else args[0]) else if (std.ascii.eqlIgnoreCase(name, "scalex") and n == 1) draw.Matrix.scale(args[0], 1) else if (std.ascii.eqlIgnoreCase(name, "scaley") and n == 1) draw.Matrix.scale(1, args[0]) else if (std.ascii.eqlIgnoreCase(name, "rotate") and n == 1) draw.Matrix.rotate(args[0]) else if (std.ascii.eqlIgnoreCase(name, "skewx") and n == 1) draw.Matrix.skewX(args[0]) else if (std.ascii.eqlIgnoreCase(name, "skewy") and n == 1) draw.Matrix.skewY(args[0]) else if (std.ascii.eqlIgnoreCase(name, "matrix") and n == 6) .{ .a = args[0], .b = args[1], .c = args[2], .d = args[3], .e = args[4], .f = args[5] } else return null;
        m = m.pre(f);
        i = close + 1;
    }
    return m;
}
