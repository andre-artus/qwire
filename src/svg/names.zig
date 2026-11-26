//! Element and property names, resolved to enums at parse time.

const std = @import("std");

pub const Tag = enum(u8) {
    unknown,
    /// A text node (its text is the element's single attribute value).
    text_node,
    svg,
    g,
    defs,
    use,
    symbol,
    @"switch",
    a,
    path,
    rect,
    circle,
    ellipse,
    line,
    polyline,
    polygon,
    text,
    tspan,
    textPath,
    tref,
    linearGradient,
    radialGradient,
    stop,
    pattern,
    clipPath,
    mask,
    marker,
    image,
    style,
    title,
    desc,
    metadata,
    filter,
    foreignObject,
    script,
    view,
    cursor,
    font,
    hatch,
    meshgradient,
    animate,
    animateMotion,
    animateTransform,
    set,
    mpath,
    // Filter primitives: recognised so the diagnostic names them; rendering is tier 2.
    feBlend,
    feColorMatrix,
    feComponentTransfer,
    feComposite,
    feConvolveMatrix,
    feDiffuseLighting,
    feDisplacementMap,
    feDropShadow,
    feFlood,
    feGaussianBlur,
    feImage,
    feMerge,
    feMorphology,
    feOffset,
    feSpecularLighting,
    feTile,
    feTurbulence,
    feFuncR,
    feFuncG,
    feFuncB,
    feFuncA,
    feMergeNode,
    feDistantLight,
    fePointLight,
    feSpotLight,

    pub fn fromName(name: []const u8) Tag {
        return std.meta.stringToEnum(Tag, name) orelse .unknown;
    }

    pub fn isShape(t: Tag) bool {
        return switch (t) {
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => true,
            else => false,
        };
    }
    /// Elements drawn where they appear in the tree (graphics and containers).
    pub fn isRenderable(t: Tag) bool {
        return switch (t) {
            .svg, .g, .use, .@"switch", .a, .text, .image => true,
            else => t.isShape(),
        };
    }
    /// Never rendered directly; only through references or not at all.
    pub fn isNeverRendered(t: Tag) bool {
        return switch (t) {
            .defs, .symbol, .linearGradient, .radialGradient, .stop, .pattern, .clipPath, .mask, .marker, .style, .title, .desc, .metadata, .filter, .script, .view, .cursor, .font, .hatch, .meshgradient, .animate, .animateMotion, .animateTransform, .set, .mpath => true,
            .feFuncR, .feFuncG, .feFuncB, .feFuncA, .feMergeNode, .feDistantLight, .fePointLight, .feSpotLight => true,
            else => false,
        };
    }
};

/// Style properties the SVG library understands (CSS properties and presentation attributes).
pub const Property = enum(u8) {
    // inherited
    fill,
    fill_opacity,
    fill_rule,
    stroke,
    stroke_width,
    stroke_opacity,
    stroke_linecap,
    stroke_linejoin,
    stroke_miterlimit,
    stroke_dasharray,
    stroke_dashoffset,
    color,
    color_scheme,
    visibility,
    font_family,
    font_size,
    font_weight,
    font_style,
    font_stretch,
    font_variant,
    font,
    text_anchor,
    letter_spacing,
    word_spacing,
    paint_order,
    clip_rule,
    marker_start,
    marker_mid,
    marker_end,
    marker,
    dominant_baseline,
    white_space,
    direction,
    writing_mode,
    shape_rendering,
    text_rendering,
    image_rendering,
    color_interpolation,
    color_interpolation_filters,
    font_kerning,
    font_variation_settings,
    // not inherited
    opacity,
    /// Not inherited, but propagated: see `Style.decorations`.
    text_decoration,
    /// On the outermost <svg>: paints its canvas.
    background_color,
    display,
    overflow,
    clip_path,
    clip,
    mask,
    mask_type,
    filter,
    stop_color,
    stop_opacity,
    flood_color,
    flood_opacity,
    lighting_color,
    transform,
    transform_origin,
    baseline_shift,
    alignment_baseline,
    vector_effect,
    mix_blend_mode,
    isolation,
    unicode_bidi,

    pub fn fromName(name: []const u8) ?Property {
        var buf: [32]u8 = undefined;
        if (name.len > buf.len) return null;
        for (name, 0..) |c, i| {
            if (c == '_') return null;
            buf[i] = if (c == '-') '_' else c;
        }
        return std.meta.stringToEnum(Property, buf[0..name.len]);
    }

    pub fn inherited(p: Property) bool {
        return @backingInt(p) < @backingInt(Property.opacity);
    }

    /// Whether the property may be written as an attribute (`fill="red"`). SVG 2 makes most
    /// properties presentation attributes; `transform` is handled separately (its attribute
    /// grammar differs from the CSS property).
    pub fn isPresentationAttribute(p: Property) bool {
        return switch (p) {
            // CSS Compositing: mix-blend-mode and isolation have no presentation attributes.
            // Nor font-kerning and font-variation-settings (not in SVG 2's list).
            .font, .marker, .transform, .white_space, .mix_blend_mode, .isolation, .font_kerning, .font_variation_settings, .background_color => false,
            else => true,
        };
    }
};

test "names" {
    try std.testing.expectEqual(Tag.linearGradient, Tag.fromName("linearGradient"));
    try std.testing.expectEqual(Tag.unknown, Tag.fromName("lineargradient"));
    try std.testing.expectEqual(Property.stroke_dasharray, Property.fromName("stroke-dasharray").?);
    try std.testing.expect(Property.fromName("stroke_dasharray") == null);
    try std.testing.expect(Property.fill.inherited());
    try std.testing.expect(!Property.opacity.inherited());
}
