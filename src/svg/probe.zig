//! A quick look at an SVG's size without parsing it: reads only up to the root `<svg>`
//! start tag (skipping the XML declaration, comments, processing instructions and a
//! DOCTYPE), so a host can lay out a placeholder of the right shape before the real parse.
//! The size rules are `Document.intrinsicSize`'s: width/height, else the viewBox, else
//! 300 × 150, with no styling.

const std = @import("std");
const attrs = @import("attrs.zig");
const render = @import("render.zig");

pub const ViewBox = attrs.ViewBox;

pub const Probe = struct {
    /// CSS px, as `Document.intrinsicSize` would give.
    width: f32,
    height: f32,
    /// The root's viewBox, if it has a valid one.
    view_box: ?ViewBox,
    /// Neither width/height nor a viewBox gave a size: 300 × 150 is SVG's default, not
    /// the picture's real shape.
    default_size: bool,
};

/// The size the root `<svg>` start tag declares, or null when `bytes` doesn't start with
/// SVG markup (or not UTF-8), the start tag isn't complete within `bytes`, or a size
/// attribute uses an entity reference. Hosts may pass just the first few KB of a file.
pub fn probeSize(bytes: []const u8) ?Probe {
    var p: Parser = .{ .s = bytes };
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) p.i = 3;
    if (bytes.len >= 2 and (bytes[0] == 0xFF or bytes[0] == 0xFE)) return null; // UTF-16
    while (true) {
        p.skipSpace();
        if (p.startsWith("<?")) {
            p.skipPast("?>") orelse return null;
        } else if (p.startsWith("<!--")) {
            p.skipPast("-->") orelse return null;
        } else if (p.startsWith("<!DOCTYPE") or p.startsWith("<!doctype")) {
            p.skipDoctype() orelse return null;
        } else if (p.startsWith("<")) {
            p.i += 1;
            return p.rootTag();
        } else return null;
    }
}

const Parser = struct {
    s: []const u8,
    i: usize = 0,

    fn startsWith(p: *const Parser, lit: []const u8) bool {
        return std.mem.startsWith(u8, p.s[p.i..], lit);
    }
    fn skipSpace(p: *Parser) void {
        while (p.i < p.s.len and isSpace(p.s[p.i])) p.i += 1;
    }
    fn skipPast(p: *Parser, lit: []const u8) ?void {
        const at = std.mem.indexOfPos(u8, p.s, p.i, lit) orelse return null;
        p.i = at + lit.len;
    }
    /// `<!DOCTYPE ... [ internal subset ] >`: the subset may contain `>` inside markup
    /// declarations, comments and quoted strings.
    fn skipDoctype(p: *Parser) ?void {
        var depth: usize = 0;
        var quote: u8 = 0;
        while (p.i < p.s.len) : (p.i += 1) {
            const c = p.s[p.i];
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (p.startsWith("<!--")) {
                p.skipPast("-->") orelse return null;
                p.i -= 1;
            } else switch (c) {
                '"', '\'' => quote = c,
                '[' => depth += 1,
                ']' => depth -|= 1,
                '>' => if (depth == 0) {
                    p.i += 1;
                    return;
                },
                else => {},
            }
        }
        return null;
    }
    fn name(p: *Parser) []const u8 {
        const start = p.i;
        while (p.i < p.s.len and !isSpace(p.s[p.i]) and p.s[p.i] != '>' and p.s[p.i] != '/' and p.s[p.i] != '=') p.i += 1;
        return p.s[start..p.i];
    }
    fn rootTag(p: *Parser) ?Probe {
        const tag = p.name();
        const local = if (std.mem.lastIndexOfScalar(u8, tag, ':')) |c| tag[c + 1 ..] else tag;
        if (!std.mem.eql(u8, local, "svg")) return null;
        var width: ?[]const u8 = null;
        var height: ?[]const u8 = null;
        var view_box: ?[]const u8 = null;
        while (true) {
            p.skipSpace();
            if (p.i >= p.s.len) return null;
            if (p.s[p.i] == '>' or p.startsWith("/>")) break;
            const attr = p.name();
            if (attr.len == 0) return null;
            p.skipSpace();
            if (p.i >= p.s.len or p.s[p.i] != '=') return null;
            p.i += 1;
            p.skipSpace();
            if (p.i >= p.s.len) return null;
            const q = p.s[p.i];
            if (q != '"' and q != '\'') return null;
            const end = std.mem.indexOfScalarPos(u8, p.s, p.i + 1, q) orelse return null;
            const value = p.s[p.i + 1 .. end];
            p.i = end + 1;
            const slot: ?*?[]const u8 = if (std.mem.eql(u8, attr, "width")) &width else if (std.mem.eql(u8, attr, "height")) &height else if (std.mem.eql(u8, attr, "viewBox")) &view_box else null;
            if (slot) |sl| {
                if (std.mem.indexOfScalar(u8, value, '&') != null) return null;
                sl.* = value;
            }
        }
        const size = render.sizeFromAttrs(width, height, view_box);
        const vb = if (view_box) |v| attrs.parseViewBox(v) else null;
        const sized = width != null or height != null or (vb != null and vb.?.w > 0 and vb.?.h > 0);
        return .{ .width = size[0], .height = size[1], .view_box = vb, .default_size = !sized };
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

test "probeSize reads the root tag's size" {
    const t = std.testing;
    const a = probeSize("<svg xmlns='http://www.w3.org/2000/svg' width='120' height=\"80\"><rect/></svg>").?;
    try t.expectEqual(@as(f32, 120), a.width);
    try t.expectEqual(@as(f32, 80), a.height);
    try t.expect(!a.default_size);

    // viewBox only, after a BOM, declaration, comment and a DOCTYPE with an internal subset.
    const b = probeSize("\xEF\xBB\xBF<?xml version=\"1.0\"?>\n<!-- a > b -->\n<!DOCTYPE svg [ <!ENTITY e \"<x>\"> ]>\n<svg viewBox=\"0 0 40 10\" >").?;
    try t.expectEqual(@as(f32, 40), b.width);
    try t.expectEqual(@as(f32, 10), b.height);
    try t.expectEqual(@as(f32, 40), b.view_box.?.w);

    // Width plus viewBox: the height follows the aspect ratio; units are converted.
    const c = probeSize("<svg:svg xmlns:svg='http://www.w3.org/2000/svg' width='3in' viewBox='0 0 2 1'/>").?;
    try t.expectEqual(@as(f32, 288), c.width);
    try t.expectEqual(@as(f32, 144), c.height);

    const d = probeSize("<svg>").?;
    try t.expect(d.default_size);
    try t.expectEqual(@as(f32, 300), d.width);
}

test "probeSize gives up on what it can't read" {
    const t = std.testing;
    try t.expect(probeSize("<svg width='10' hei") == null); // truncated
    try t.expect(probeSize("<html><svg width='1' height='1'/></html>") == null);
    try t.expect(probeSize("hello") == null);
    try t.expect(probeSize("<svg width='&w;' height='1'>") == null);
    try t.expect(probeSize("\xFF\xFE<\x00s\x00") == null);
}
