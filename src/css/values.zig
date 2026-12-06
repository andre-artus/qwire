//! Values: colours (CSS Color 4/5 subset), lengths, numbers.

const std = @import("std");
const tok = @import("tokenizer.zig");
const Token = tok.Token;
const ColorScheme = @import("media.zig").ColorScheme;

/// sRGB with straight alpha, 0..1.
pub const Rgba = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1,

    pub fn rgb8(r: u8, g: u8, b: u8) Rgba {
        return .{ .r = @as(f32, @floatFromInt(r)) / 255, .g = @as(f32, @floatFromInt(g)) / 255, .b = @as(f32, @floatFromInt(b)) / 255 };
    }
};

pub const Color = union(enum) {
    rgba: Rgba,
    current_color,
};

/// Skips whitespace tokens.
pub fn nonWs(tokens: []const Token) Iter {
    return .{ .tokens = tokens };
}

pub const Iter = struct {
    tokens: []const Token,
    i: usize = 0,
    pub fn next(it: *Iter) ?Token {
        while (it.i < it.tokens.len) {
            const t = it.tokens[it.i];
            it.i += 1;
            if (t.kind != .whitespace) return t;
        }
        return null;
    }
    pub fn peek(it: *Iter) ?Token {
        var c = it.*;
        return c.next();
    }
    pub fn done(it: *Iter) bool {
        return it.peek() == null;
    }
};

/// Parses a whole value as a colour. `light-dark(a, b)` resolves with `scheme`.
pub fn parseColor(tokens: []const Token, scheme: ColorScheme) ?Color {
    return parseColorDepth(tokens, scheme, 32);
}

fn parseColorDepth(tokens: []const Token, scheme: ColorScheme, depth: u32) ?Color {
    var it = nonWs(tokens);
    const c = colorAt(&it, scheme, depth) orelse return null;
    if (!it.done()) return null;
    return c;
}

fn colorAt(it: *Iter, scheme: ColorScheme, depth: u32) ?Color {
    const t = it.next() orelse return null;
    switch (t.kind) {
        .hash => return if (parseHex(t.text)) |c| .{ .rgba = c } else null,
        .ident => {
            if (t.isIdent("currentcolor")) return .current_color;
            if (t.isIdent("transparent")) return .{ .rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0 } };
            return if (namedColor(t.text)) |c| .{ .rgba = c } else null;
        },
        .function => {
            const start = it.i; // first token after the function token
            const close = closeOf(it.tokens, start - 1) orelse return null;
            const args = it.tokens[start..close];
            it.i = close + 1;
            if (t.isFunction("rgb") or t.isFunction("rgba")) return if (rgbFn(args)) |c| .{ .rgba = c } else null;
            if (t.isFunction("hsl") or t.isFunction("hsla")) return if (hslFn(args)) |c| .{ .rgba = c } else null;
            if (t.isFunction("light-dark")) {
                // Cap nested `light-dark(...)` recursion to prevent stack overflow.
                if (depth == 0) return null;
                const comma = topLevelComma(args) orelse return null;
                const chosen = if (scheme == .dark) args[comma + 1 ..] else args[0..comma];
                return parseColorDepth(chosen, scheme, depth - 1);
            }
            return null;
        },
        else => return null,
    }
}

/// Index of the token closing the function or paren at `open`.
pub fn closeOf(tokens: []const Token, open: usize) ?usize {
    var d: usize = 0;
    var i = open;
    while (i < tokens.len) : (i += 1) switch (tokens[i].kind) {
        .function, .lparen, .lbracket, .lbrace => d += 1,
        .rparen, .rbracket, .rbrace => {
            d -= 1;
            if (d == 0) return i;
        },
        else => {},
    };
    return null;
}

pub fn topLevelComma(tokens: []const Token) ?usize {
    var d: usize = 0;
    for (tokens, 0..) |t, i| switch (t.kind) {
        .function, .lparen, .lbracket, .lbrace => d += 1,
        .rparen, .rbracket, .rbrace => d -|= 1,
        .comma => if (d == 0) return i,
        else => {},
    };
    return null;
}

pub fn parseHex(h: []const u8) ?Rgba {
    var v: [8]u8 = undefined;
    for (h, 0..) |c, i| {
        if (i >= 8) return null;
        v[i] = std.fmt.charToDigit(c, 16) catch return null;
    }
    const f = struct {
        fn one(x: u8) f32 {
            return @as(f32, @floatFromInt(x * 17)) / 255;
        }
        fn two(a: u8, b: u8) f32 {
            return @as(f32, @floatFromInt(a * 16 + b)) / 255;
        }
    };
    return switch (h.len) {
        3 => .{ .r = f.one(v[0]), .g = f.one(v[1]), .b = f.one(v[2]) },
        4 => .{ .r = f.one(v[0]), .g = f.one(v[1]), .b = f.one(v[2]), .a = f.one(v[3]) },
        6 => .{ .r = f.two(v[0], v[1]), .g = f.two(v[2], v[3]), .b = f.two(v[4], v[5]) },
        8 => .{ .r = f.two(v[0], v[1]), .g = f.two(v[2], v[3]), .b = f.two(v[4], v[5]), .a = f.two(v[6], v[7]) },
        else => null,
    };
}

/// Splits colour function arguments: legacy comma syntax or modern space syntax with
/// an optional "/ alpha". Returns the components (3 or 4) or null.
fn components(args: []const Token, out: *[4]Token) ?[]Token {
    var n: usize = 0;
    var it = nonWs(args);
    const has_comma = topLevelComma(args) != null;
    var slash = false;
    var expect_sep = false;
    while (it.next()) |t| {
        if (has_comma) {
            if (expect_sep) {
                if (t.kind != .comma) return null;
                expect_sep = false;
                continue;
            }
        } else if (t.isDelim('/')) {
            if (n != 3 or slash) return null;
            slash = true;
            continue;
        }
        if (n == 4) return null;
        if (t.kind != .number and t.kind != .percentage and !(t.kind == .ident and t.isIdent("none")) and t.kind != .dimension) return null;
        out[n] = t;
        n += 1;
        expect_sep = has_comma;
    }
    if (n == 4 and !has_comma and !slash) return null;
    if (n < 3) return null;
    return out[0..n];
}

fn clamp01(x: f32) f32 {
    return std.math.clamp(x, 0, 1);
}

fn alphaOf(t: Token) ?f32 {
    return switch (t.kind) {
        .number => clamp01(@floatCast(t.number)),
        .percentage => clamp01(@as(f32, @floatCast(t.number)) / 100),
        .ident => 0, // none
        else => null,
    };
}

fn rgbFn(args: []const Token) ?Rgba {
    var buf: [4]Token = undefined;
    const c = components(args, &buf) orelse return null;
    // The legacy, comma-separated syntax takes all numbers or all percentages (CSS Color 4
    // §5.1); only the modern one mixes them (and allows `none`).
    const legacy = for (args) |t| {
        if (t.kind == .comma) break true;
    } else false;
    if (legacy) for (c[1..3]) |t| if (t.kind != c[0].kind or t.kind == .ident) return null;
    var rgb: [3]f32 = undefined;
    for (c[0..3], 0..) |t, i| rgb[i] = switch (t.kind) {
        .number => clamp01(@as(f32, @floatCast(t.number)) / 255),
        .percentage => clamp01(@as(f32, @floatCast(t.number)) / 100),
        .ident => 0,
        else => return null,
    };
    return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2], .a = if (c.len == 4) alphaOf(c[3]) orelse return null else 1 };
}

fn hslFn(args: []const Token) ?Rgba {
    var buf: [4]Token = undefined;
    const c = components(args, &buf) orelse return null;
    const h: f32 = switch (c[0].kind) {
        .number => @floatCast(c[0].number),
        .dimension => blk: {
            const v: f32 = @floatCast(c[0].number);
            if (std.ascii.eqlIgnoreCase(c[0].text, "deg")) break :blk v;
            if (std.ascii.eqlIgnoreCase(c[0].text, "rad")) break :blk std.math.radiansToDegrees(v);
            if (std.ascii.eqlIgnoreCase(c[0].text, "grad")) break :blk v * 0.9;
            if (std.ascii.eqlIgnoreCase(c[0].text, "turn")) break :blk v * 360;
            return null;
        },
        .ident => 0,
        else => return null,
    };
    const pct = struct {
        fn f(t: Token) ?f32 {
            return switch (t.kind) {
                .percentage, .number => clamp01(@as(f32, @floatCast(t.number)) / 100),
                .ident => 0,
                else => null,
            };
        }
    }.f;
    const s = pct(c[1]) orelse return null;
    const l = pct(c[2]) orelse return null;
    // Reject non-finite hue/sat/lightness (e.g. `@floatCast` overflow to +/-inf) before `@mod(h, 360)` produces NaN.
    if (!std.math.isFinite(h) or !std.math.isFinite(s) or !std.math.isFinite(l)) return null;
    // CSS Color 4 §7.1 hslToRgb.
    const hue = @mod(h, 360);
    const k = struct {
        fn f(n: f32, hh: f32, ss: f32, ll: f32) f32 {
            const kk = @mod(n + hh / 30, 12);
            const a = ss * @min(ll, 1 - ll);
            return ll - a * @max(-1, @min(@min(kk - 3, 9 - kk), 1));
        }
    }.f;
    return .{ .r = k(0, hue, s, l), .g = k(8, hue, s, l), .b = k(4, hue, s, l), .a = if (c.len == 4) alphaOf(c[3]) orelse return null else 1 };
}

pub fn namedColor(name: []const u8) ?Rgba {
    var lower: [32]u8 = undefined;
    if (name.len > lower.len) return null;
    const rgb = named_colors.get(std.ascii.lowerString(&lower, name)) orelse return null;
    return Rgba.rgb8(@intCast(rgb >> 16), @intCast((rgb >> 8) & 0xFF), @intCast(rgb & 0xFF));
}

/// CSS Color 4 named colours.
const named_colors = std.StaticStringMap(u24).initComptime(.{
    .{ "aliceblue", 0xF0F8FF },         .{ "antiquewhite", 0xFAEBD7 },         .{ "aqua", 0x00FFFF },
    .{ "aquamarine", 0x7FFFD4 },        .{ "azure", 0xF0FFFF },                .{ "beige", 0xF5F5DC },
    .{ "bisque", 0xFFE4C4 },            .{ "black", 0x000000 },                .{ "blanchedalmond", 0xFFEBCD },
    .{ "blue", 0x0000FF },              .{ "blueviolet", 0x8A2BE2 },           .{ "brown", 0xA52A2A },
    .{ "burlywood", 0xDEB887 },         .{ "cadetblue", 0x5F9EA0 },            .{ "chartreuse", 0x7FFF00 },
    .{ "chocolate", 0xD2691E },         .{ "coral", 0xFF7F50 },                .{ "cornflowerblue", 0x6495ED },
    .{ "cornsilk", 0xFFF8DC },          .{ "crimson", 0xDC143C },              .{ "cyan", 0x00FFFF },
    .{ "darkblue", 0x00008B },          .{ "darkcyan", 0x008B8B },             .{ "darkgoldenrod", 0xB8860B },
    .{ "darkgray", 0xA9A9A9 },          .{ "darkgreen", 0x006400 },            .{ "darkgrey", 0xA9A9A9 },
    .{ "darkkhaki", 0xBDB76B },         .{ "darkmagenta", 0x8B008B },          .{ "darkolivegreen", 0x556B2F },
    .{ "darkorange", 0xFF8C00 },        .{ "darkorchid", 0x9932CC },           .{ "darkred", 0x8B0000 },
    .{ "darksalmon", 0xE9967A },        .{ "darkseagreen", 0x8FBC8F },         .{ "darkslateblue", 0x483D8B },
    .{ "darkslategray", 0x2F4F4F },     .{ "darkslategrey", 0x2F4F4F },        .{ "darkturquoise", 0x00CED1 },
    .{ "darkviolet", 0x9400D3 },        .{ "deeppink", 0xFF1493 },             .{ "deepskyblue", 0x00BFFF },
    .{ "dimgray", 0x696969 },           .{ "dimgrey", 0x696969 },              .{ "dodgerblue", 0x1E90FF },
    .{ "firebrick", 0xB22222 },         .{ "floralwhite", 0xFFFAF0 },          .{ "forestgreen", 0x228B22 },
    .{ "fuchsia", 0xFF00FF },           .{ "gainsboro", 0xDCDCDC },            .{ "ghostwhite", 0xF8F8FF },
    .{ "gold", 0xFFD700 },              .{ "goldenrod", 0xDAA520 },            .{ "gray", 0x808080 },
    .{ "green", 0x008000 },             .{ "greenyellow", 0xADFF2F },          .{ "grey", 0x808080 },
    .{ "honeydew", 0xF0FFF0 },          .{ "hotpink", 0xFF69B4 },              .{ "indianred", 0xCD5C5C },
    .{ "indigo", 0x4B0082 },            .{ "ivory", 0xFFFFF0 },                .{ "khaki", 0xF0E68C },
    .{ "lavender", 0xE6E6FA },          .{ "lavenderblush", 0xFFF0F5 },        .{ "lawngreen", 0x7CFC00 },
    .{ "lemonchiffon", 0xFFFACD },      .{ "lightblue", 0xADD8E6 },            .{ "lightcoral", 0xF08080 },
    .{ "lightcyan", 0xE0FFFF },         .{ "lightgoldenrodyellow", 0xFAFAD2 }, .{ "lightgray", 0xD3D3D3 },
    .{ "lightgreen", 0x90EE90 },        .{ "lightgrey", 0xD3D3D3 },            .{ "lightpink", 0xFFB6C1 },
    .{ "lightsalmon", 0xFFA07A },       .{ "lightseagreen", 0x20B2AA },        .{ "lightskyblue", 0x87CEFA },
    .{ "lightslategray", 0x778899 },    .{ "lightslategrey", 0x778899 },       .{ "lightsteelblue", 0xB0C4DE },
    .{ "lightyellow", 0xFFFFE0 },       .{ "lime", 0x00FF00 },                 .{ "limegreen", 0x32CD32 },
    .{ "linen", 0xFAF0E6 },             .{ "magenta", 0xFF00FF },              .{ "maroon", 0x800000 },
    .{ "mediumaquamarine", 0x66CDAA },  .{ "mediumblue", 0x0000CD },           .{ "mediumorchid", 0xBA55D3 },
    .{ "mediumpurple", 0x9370DB },      .{ "mediumseagreen", 0x3CB371 },       .{ "mediumslateblue", 0x7B68EE },
    .{ "mediumspringgreen", 0x00FA9A }, .{ "mediumturquoise", 0x48D1CC },      .{ "mediumvioletred", 0xC71585 },
    .{ "midnightblue", 0x191970 },      .{ "mintcream", 0xF5FFFA },            .{ "mistyrose", 0xFFE4E1 },
    .{ "moccasin", 0xFFE4B5 },          .{ "navajowhite", 0xFFDEAD },          .{ "navy", 0x000080 },
    .{ "oldlace", 0xFDF5E6 },           .{ "olive", 0x808000 },                .{ "olivedrab", 0x6B8E23 },
    .{ "orange", 0xFFA500 },            .{ "orangered", 0xFF4500 },            .{ "orchid", 0xDA70D6 },
    .{ "palegoldenrod", 0xEEE8AA },     .{ "palegreen", 0x98FB98 },            .{ "paleturquoise", 0xAFEEEE },
    .{ "palevioletred", 0xDB7093 },     .{ "papayawhip", 0xFFEFD5 },           .{ "peachpuff", 0xFFDAB9 },
    .{ "peru", 0xCD853F },              .{ "pink", 0xFFC0CB },                 .{ "plum", 0xDDA0DD },
    .{ "powderblue", 0xB0E0E6 },        .{ "purple", 0x800080 },               .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xFF0000 },               .{ "rosybrown", 0xBC8F8F },            .{ "royalblue", 0x4169E1 },
    .{ "saddlebrown", 0x8B4513 },       .{ "salmon", 0xFA8072 },               .{ "sandybrown", 0xF4A460 },
    .{ "seagreen", 0x2E8B57 },          .{ "seashell", 0xFFF5EE },             .{ "sienna", 0xA0522D },
    .{ "silver", 0xC0C0C0 },            .{ "skyblue", 0x87CEEB },              .{ "slateblue", 0x6A5ACD },
    .{ "slategray", 0x708090 },         .{ "slategrey", 0x708090 },            .{ "snow", 0xFFFAFA },
    .{ "springgreen", 0x00FF7F },       .{ "steelblue", 0x4682B4 },            .{ "tan", 0xD2B48C },
    .{ "teal", 0x008080 },              .{ "thistle", 0xD8BFD8 },              .{ "tomato", 0xFF6347 },
    .{ "turquoise", 0x40E0D0 },         .{ "violet", 0xEE82EE },               .{ "wheat", 0xF5DEB3 },
    .{ "white", 0xFFFFFF },             .{ "whitesmoke", 0xF5F5F5 },           .{ "yellow", 0xFFFF00 },
    .{ "yellowgreen", 0x9ACD32 },
});

// ---------------------------------------------------------------- lengths

pub const Unit = enum(u8) {
    none, // a plain number (SVG user units)
    px,
    em,
    ex,
    rem,
    ch,
    pt,
    pc,
    in,
    cm,
    mm,
    q,
    percent,
    vw,
    vh,
    vmin,
    vmax,
};

pub const Length = struct {
    value: f32,
    unit: Unit = .none,

    pub const zero: Length = .{ .value = 0 };

    pub fn px(v: f32) Length {
        return .{ .value = v, .unit = .px };
    }
};

pub fn unitFromName(name: []const u8) ?Unit {
    const map = std.StaticStringMap(Unit).initComptime(.{
        .{ "px", .px }, .{ "em", .em }, .{ "ex", .ex }, .{ "rem", .rem },   .{ "ch", .ch },
        .{ "pt", .pt }, .{ "pc", .pc }, .{ "in", .in }, .{ "cm", .cm },     .{ "mm", .mm },
        .{ "q", .q },   .{ "vw", .vw }, .{ "vh", .vh }, .{ "vmin", .vmin }, .{ "vmax", .vmax },
    });
    var lower: [8]u8 = undefined;
    if (name.len > lower.len) return null;
    return map.get(std.ascii.lowerString(&lower, name));
}

/// A length token: number (user units), percentage or dimension.
pub fn lengthOf(t: Token) ?Length {
    const v: f32 = @floatCast(t.number);
    if (!std.math.isFinite(v)) return null;
    return switch (t.kind) {
        .number => .{ .value = v },
        .percentage => .{ .value = v, .unit = .percent },
        .dimension => .{ .value = v, .unit = unitFromName(t.text) orelse return null },
        else => null,
    };
}

pub fn parseLength(tokens: []const Token) ?Length {
    var it = nonWs(tokens);
    const t = it.next() orelse return null;
    if (!it.done()) return null;
    return lengthOf(t);
}

pub fn parseNumber(tokens: []const Token) ?f32 {
    var it = nonWs(tokens);
    const t = it.next() orelse return null;
    if (!it.done() or t.kind != .number) return null;
    const v: f32 = @floatCast(t.number);
    return if (std.math.isFinite(v)) v else null;
}

/// A single identifier value, or null.
pub fn parseIdent(tokens: []const Token) ?[]const u8 {
    var it = nonWs(tokens);
    const t = it.next() orelse return null;
    if (!it.done() or t.kind != .ident) return null;
    return t.text;
}

const testing = std.testing;

fn color(src: []const u8, scheme: ColorScheme) !?Color {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const toks = try tok.tokenize(arena.allocator(), src, 1000);
    return parseColor(toks, scheme);
}

fn expectRgba(want: Rgba, got: ?Color) !void {
    const c = (got orelse return error.TestExpectedColor).rgba;
    try testing.expectApproxEqAbs(want.r, c.r, 0.003);
    try testing.expectApproxEqAbs(want.g, c.g, 0.003);
    try testing.expectApproxEqAbs(want.b, c.b, 0.003);
    try testing.expectApproxEqAbs(want.a, c.a, 0.003);
}

test "colours" {
    try expectRgba(Rgba.rgb8(255, 0, 0), try color("red", .light));
    try expectRgba(Rgba.rgb8(255, 0, 0), try color("RED", .light));
    try expectRgba(Rgba.rgb8(0x11, 0x22, 0x33), try color("#123", .light));
    try expectRgba(.{ .r = 0x11.0 / 255.0, .g = 0x22.0 / 255.0, .b = 0x33.0 / 255.0, .a = 0x44.0 / 255.0 }, try color("#11223344", .light));
    try expectRgba(Rgba.rgb8(10, 20, 30), try color("rgb(10, 20, 30)", .light));
    try expectRgba(.{ .r = 1, .g = 0, .b = 0, .a = 0.5 }, try color("rgba(255,0,0,.5)", .light));
    try expectRgba(.{ .r = 1, .g = 0, .b = 0, .a = 0.5 }, try color("rgb(100% 0% 0% / 50%)", .light));
    try expectRgba(Rgba.rgb8(0, 128, 0), try color("hsl(120, 100%, 25.1%)", .light));
    try expectRgba(Rgba.rgb8(0, 0, 255), try color("hsl(240deg 100% 50%)", .light));
    try expectRgba(Rgba.rgb8(255, 255, 255), try color("light-dark(white, black)", .light));
    try expectRgba(Rgba.rgb8(0, 0, 0), try color("light-dark(white, black)", .dark));
    try expectRgba(Rgba.rgb8(0x0d, 0x11, 0x17), try color("light-dark(rgb(1,2,3), #0d1117)", .dark));
    try testing.expectEqual(Color.current_color, (try color("currentColor", .light)).?);
    try testing.expect(try color("rgb(1,2)", .light) == null);
    try testing.expect(try color("rgb(1 2 3 4)", .light) == null);
    try testing.expect(try color("#12", .light) == null);
    try testing.expect(try color("notacolor", .light) == null);
    try testing.expect(try color("red blue", .light) == null);
}

test "lengths" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const toks = try tok.tokenize(arena.allocator(), "2.5em", 100);
    const l = parseLength(toks).?;
    try testing.expectEqual(Unit.em, l.unit);
    try testing.expectEqual(@as(f32, 2.5), l.value);
}
