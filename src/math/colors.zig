//! Fixed colour parsing for LaTeX math (`\color`, `\textcolor`, `\colorbox`, `\fcolorbox`).
//!
//! Supports standard xcolor / dvipsnames colours, CSS named colours, `#RGB`/`#RRGGBB`/`#RGBA`/
//! `#RRGGBBAA`, `rgb(...)`, and xcolor models (`HTML`, `rgb`, `RGB`, `gray`).

const std = @import("std");
const draw = @import("draw");
const css = @import("css");

pub const Color = draw.Color;

const Entry = struct { name: []const u8, hex: u24 };

/// Standard xcolor base names + dvipsnames (case-insensitive fallback after exact match).
const xcolor_names = [_]Entry{
    // xcolor base 19
    .{ .name = "red", .hex = 0xFF0000 },
    .{ .name = "green", .hex = 0x00FF00 },
    .{ .name = "blue", .hex = 0x0000FF },
    .{ .name = "cyan", .hex = 0x00FFFF },
    .{ .name = "magenta", .hex = 0xFF00FF },
    .{ .name = "yellow", .hex = 0xFFFF00 },
    .{ .name = "black", .hex = 0x000000 },
    .{ .name = "gray", .hex = 0x808080 },
    .{ .name = "white", .hex = 0xFFFFFF },
    .{ .name = "darkgray", .hex = 0x404040 },
    .{ .name = "lightgray", .hex = 0xBFBFBF },
    .{ .name = "brown", .hex = 0xBF8040 },
    .{ .name = "lime", .hex = 0xBFFF00 },
    .{ .name = "olive", .hex = 0x808000 },
    .{ .name = "orange", .hex = 0xFF8000 },
    .{ .name = "pink", .hex = 0xFFBFBF },
    .{ .name = "purple", .hex = 0xBF0040 },
    .{ .name = "teal", .hex = 0x008080 },
    .{ .name = "violet", .hex = 0x800080 },
    // Common dvipsnames / KaTeX extras
    .{ .name = "apricot", .hex = 0xFBB982 },
    .{ .name = "aquamarine", .hex = 0x00B5BE },
    .{ .name = "bittersweet", .hex = 0xC04F17 },
    .{ .name = "bluegreen", .hex = 0x00B3B8 },
    .{ .name = "blueviolet", .hex = 0x473992 },
    .{ .name = "brickred", .hex = 0xB6321C },
    .{ .name = "burntorange", .hex = 0xF7921D },
    .{ .name = "cadetblue", .hex = 0x74729A },
    .{ .name = "carnationpink", .hex = 0xF282B4 },
    .{ .name = "cerulean", .hex = 0x00A2E3 },
    .{ .name = "cornflowerblue", .hex = 0x41B0E4 },
    .{ .name = "dandelion", .hex = 0xFDBC42 },
    .{ .name = "darkorchid", .hex = 0xA4538A },
    .{ .name = "emerald", .hex = 0x00A99D },
    .{ .name = "forestgreen", .hex = 0x009B55 },
    .{ .name = "fuchsia", .hex = 0x8C368C },
    .{ .name = "goldenrod", .hex = 0xFFDF42 },
    .{ .name = "greenyellow", .hex = 0xDFE674 },
    .{ .name = "junglegreen", .hex = 0x00A99A },
    .{ .name = "lavender", .hex = 0xF49EC4 },
    .{ .name = "limegreen", .hex = 0x8DC73E },
    .{ .name = "mahogany", .hex = 0xA9341F },
    .{ .name = "maroon", .hex = 0xAF3235 },
    .{ .name = "melon", .hex = 0xF89E7B },
    .{ .name = "midnightblue", .hex = 0x006795 },
    .{ .name = "mulberry", .hex = 0xA93C93 },
    .{ .name = "navyblue", .hex = 0x006EB8 },
    .{ .name = "olivegreen", .hex = 0x3C8031 },
    .{ .name = "orangered", .hex = 0xED135A },
    .{ .name = "orchid", .hex = 0xAF72B0 },
    .{ .name = "peach", .hex = 0xF7965A },
    .{ .name = "periwinkle", .hex = 0x7977B8 },
    .{ .name = "pinegreen", .hex = 0x008B72 },
    .{ .name = "plum", .hex = 0x92268F },
    .{ .name = "processblue", .hex = 0x00B0F0 },
    .{ .name = "rawsienna", .hex = 0x974006 },
    .{ .name = "redorange", .hex = 0xF26035 },
    .{ .name = "redviolet", .hex = 0xA1246B },
    .{ .name = "rhodamine", .hex = 0xEF559F },
    .{ .name = "royalblue", .hex = 0x0071BC },
    .{ .name = "royalpurple", .hex = 0x613F99 },
    .{ .name = "rubinered", .hex = 0xED017D },
    .{ .name = "salmon", .hex = 0xF69289 },
    .{ .name = "seagreen", .hex = 0x3FBC9D },
    .{ .name = "sepia", .hex = 0x671800 },
    .{ .name = "skyblue", .hex = 0x46C5DD },
    .{ .name = "springgreen", .hex = 0xC6DC67 },
    .{ .name = "tan", .hex = 0xDA9D76 },
    .{ .name = "tealblue", .hex = 0x00AEB3 },
    .{ .name = "thistle", .hex = 0xD883B7 },
    .{ .name = "turquoise", .hex = 0x00B4CE },
    .{ .name = "violetred", .hex = 0xEF58A0 },
    .{ .name = "wildstrawberry", .hex = 0xEE2967 },
    .{ .name = "yellowgreen", .hex = 0x98CC70 },
    .{ .name = "yelloworange", .hex = 0xFAA21A },
};

fn fromHex24(h: u24) Color {
    return Color.rgb8(@intCast((h >> 16) & 0xFF), @intCast((h >> 8) & 0xFF), @intCast(h & 0xFF));
}

/// Parses a colour string, optionally with an xcolor model (`HTML`, `rgb`, `RGB`, `gray`).
pub fn parse(raw: []const u8, model: ?[]const u8) ?Color {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;

    if (model) |m_raw| {
        const m = std.mem.trim(u8, m_raw, " \t\r\n");
        if (std.mem.eql(u8, m, "HTML") or std.mem.eql(u8, m, "html")) {
            const h = if (s[0] == '#') s[1..] else s;
            const c = css.values.parseHex(h) orelse return null;
            return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
        }
        if (std.mem.eql(u8, m, "rgb")) return parseRgbCommas(s, 1.0);
        if (std.mem.eql(u8, m, "RGB")) return parseRgbCommas(s, 255.0);
        if (std.mem.eql(u8, m, "cmyk") or std.mem.eql(u8, m, "CMYK")) return parseCmykCommas(s);
        if (std.mem.eql(u8, m, "gray")) {
            const v = std.fmt.parseFloat(f32, s) catch return null;
            const g = std.math.clamp(v, 0, 1);
            return .{ .r = g, .g = g, .b = g };
        }
        if (std.mem.eql(u8, m, "Gray")) {
            const v = std.fmt.parseFloat(f32, s) catch return null;
            const g = std.math.clamp(v / 15.0, 0, 1);
            return .{ .r = g, .g = g, .b = g };
        }
        if (std.ascii.eqlIgnoreCase(m, "named")) return parse(s, null);
        return null;
    }

    if (s[0] == '#') {
        const c = css.values.parseHex(s[1..]) orelse return null;
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
    }
    // KaTeX allows 6-digit bare hex without `#` in some places if all hex digits and not a name.
    if (std.ascii.startsWithIgnoreCase(s, "rgb(") and s[s.len - 1] == ')') {
        return parseRgbCommas(s[4 .. s.len - 1], 255.0);
    }
    if (std.ascii.eqlIgnoreCase(s, "transparent")) return Color.transparent;

    // CSS named colours (KaTeX's colour names match CSS, e.g. green=#008000, purple=#800080,
    // teal=#008080, orange=#ffa500), with xcolor extras for names CSS lacks (e.g. BrickRed).
    if (css.values.namedColor(s)) |c| return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
    for (xcolor_names) |e| {
        if (std.ascii.eqlIgnoreCase(s, e.name)) return fromHex24(e.hex);
    }
    if (s.len == 6 or s.len == 3) {
        if (css.values.parseHex(s)) |c| return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
    }
    return null;
}

fn parseRgbCommas(s: []const u8, scale: f32) ?Color {
    var it = std.mem.splitScalar(u8, s, ',');
    var vals: [3]f32 = undefined;
    for (0..3) |i| {
        const part = std.mem.trim(u8, it.next() orelse return null, " \t\r\n");
        const v = std.fmt.parseFloat(f32, part) catch return null;
        vals[i] = std.math.clamp(v / scale, 0, 1);
    }
    if (it.next() != null) return null;
    return .{ .r = vals[0], .g = vals[1], .b = vals[2] };
}

fn parseCmykCommas(s: []const u8) ?Color {
    var it = std.mem.splitScalar(u8, s, ',');
    var vals: [4]f32 = undefined;
    var max_v: f32 = 0;
    for (0..4) |i| {
        const part = std.mem.trim(u8, it.next() orelse return null, " \t\r\n");
        vals[i] = std.fmt.parseFloat(f32, part) catch return null;
        max_v = @max(max_v, vals[i]);
    }
    if (it.next() != null) return null;
    const scale: f32 = if (max_v > 1.0) 100.0 else 1.0;
    const c = std.math.clamp(vals[0] / scale, 0, 1);
    const m = std.math.clamp(vals[1] / scale, 0, 1);
    const y = std.math.clamp(vals[2] / scale, 0, 1);
    const k = std.math.clamp(vals[3] / scale, 0, 1);
    return .{
        .r = (1.0 - c) * (1.0 - k),
        .g = (1.0 - m) * (1.0 - k),
        .b = (1.0 - y) * (1.0 - k),
    };
}

test "parse colours" {
    const r = parse("red", null).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1), r.r, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), r.g, 1e-4);
    const h = parse("#0f0", null).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1), h.g, 1e-4);
    const x = parse("BrickRed", null).?;
    try std.testing.expect(x.r > 0.6);
    const m = parse("0.5, 0.25, 1.0", "rgb").?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), m.r, 1e-4);
    try std.testing.expect(parse("notacolor", null) == null);
}
