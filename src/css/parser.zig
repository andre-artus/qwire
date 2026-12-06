//! Stylesheets and declaration lists (CSS Syntax Level 3 §5, simplified to what a static
//! renderer needs): style rules, `@media` (nested), declarations with `!important`.
//! Everything else is skipped and reported.

const std = @import("std");
const diag = @import("diag");
const tok = @import("tokenizer.zig");
const sel = @import("selector.zig");
const media = @import("media.zig");
const Token = tok.Token;

pub const Declaration = struct {
    /// Lower-cased, except custom properties (`--name`), which are case-sensitive.
    name: []const u8,
    /// The value without surrounding whitespace and without `!important`.
    value: []const Token,
    important: bool = false,
    location: diag.Location = .unknown,

    pub fn isCustom(d: Declaration) bool {
        return std.mem.startsWith(u8, d.name, "--");
    }
};

pub const StyleRule = struct {
    selectors: []const sel.Complex,
    declarations: []const Declaration,
};

pub const MediaRule = struct {
    query: media.QueryList,
    rules: []const Rule,
};

pub const Rule = union(enum) {
    style: StyleRule,
    media: MediaRule,
};

pub const Stylesheet = struct {
    rules: []const Rule,
};

pub const Options = struct {
    diagnostics: ?*diag.Diagnostics = null,
    /// Where the source starts in the enclosing file (a `<style>` element's text, a `style`
    /// attribute), so diagnostics point at the right line.
    location: diag.Location = .{ .line = 1, .column = 1 },
    max_tokens: usize = 1_000_000,
    max_rules: usize = 100_000,
};

pub const Error = error{ OutOfMemory, LimitExceeded };

/// Parses a stylesheet. Invalid rules are dropped and reported; the rest is kept.
pub fn parseStylesheet(arena: std.mem.Allocator, src: []const u8, options: Options) Error!Stylesheet {
    const tokens = try tok.tokenize(arena, src, options.max_tokens);
    var p: Parser = .{ .arena = arena, .src = src, .tokens = tokens, .options = options };
    const rules = try p.ruleList(0, tokens.len, true);
    return .{ .rules = rules };
}

/// Parses a declaration list, as in a `style` attribute.
pub fn parseDeclarations(arena: std.mem.Allocator, src: []const u8, options: Options) Error![]const Declaration {
    const tokens = try tok.tokenize(arena, src, options.max_tokens);
    var p: Parser = .{ .arena = arena, .src = src, .tokens = tokens, .options = options };
    return p.declarationList(0, tokens.len);
}

/// Parses a single property value (e.g. a presentation attribute) into tokens without
/// surrounding whitespace.
/// A value too long to tokenize gives an empty (invalid) value.
pub fn parseValue(arena: std.mem.Allocator, src: []const u8) error{OutOfMemory}![]const Token {
    const tokens = tok.tokenize(arena, src, 100_000) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LimitExceeded => return &.{},
    };
    return trimWs(tokens);
}

pub fn trimWs(t: []const Token) []const Token {
    var a: usize = 0;
    var b = t.len;
    while (a < b and t[a].kind == .whitespace) a += 1;
    while (b > a and t[b - 1].kind == .whitespace) b -= 1;
    return t[a..b];
}

const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    tokens: []const Token,
    options: Options,
    rule_count: usize = 0,
    media_depth: u32 = 0,

    const max_media_depth: u32 = 64;

    fn location(p: *const Parser, offset: u32) diag.Location {
        var line = p.options.location.line;
        var col = p.options.location.column;
        for (p.src[0..@min(offset, p.src.len)]) |c| {
            if (c == '\n') {
                line += 1;
                col = 1;
            } else col += 1;
        }
        return .{ .line = line, .column = col };
    }

    fn report(p: *const Parser, kind: diag.Kind, offset: u32, comptime fmt: []const u8, args: anytype) void {
        diag.report(p.options.diagnostics, kind, p.location(offset), fmt, args);
    }

    fn ruleList(p: *Parser, start: usize, end: usize, top: bool) Error![]const Rule {
        var rules: std.ArrayList(Rule) = .empty;
        var i = start;
        while (i < end) {
            const t = p.tokens[i];
            switch (t.kind) {
                .whitespace => i += 1,
                .cdo, .cdc => {
                    if (top) {
                        i += 1;
                    } else i = try p.qualifiedRule(i, end, &rules);
                },
                .at_keyword => i = try p.atRule(i, end, &rules),
                else => i = try p.qualifiedRule(i, end, &rules),
            }
        }
        return rules.items;
    }

    /// Finds the end of the prelude: the index of `{` or `;` at depth 0 (or `end`).
    fn preludeEnd(p: *const Parser, start: usize, end: usize, stop_at_semicolon: bool) usize {
        var i = start;
        while (i < end) {
            switch (p.tokens[i].kind) {
                .lbrace => return i,
                .semicolon => if (stop_at_semicolon) return i,
                .lparen, .lbracket, .function => {
                    i = @min(end, sel.matchingParen(p.tokens, i) + 1);
                    continue;
                },
                else => {},
            }
            i += 1;
        }
        return end;
    }

    fn blockEnd(p: *const Parser, open: usize, end: usize) usize {
        return @min(end, sel.matchingParen(p.tokens, open));
    }

    fn atRule(p: *Parser, at: usize, end: usize, rules: *std.ArrayList(Rule)) Error!usize {
        const name = p.tokens[at].text;
        const pe = p.preludeEnd(at + 1, end, true);
        if (pe >= end or p.tokens[pe].kind == .semicolon) {
            // Statement at-rule: @import, @charset, @namespace.
            if (!std.ascii.eqlIgnoreCase(name, "charset") and !std.ascii.eqlIgnoreCase(name, "namespace")) {
                p.report(.unsupported, p.tokens[at].offset, "@{s} is not supported", .{name});
            }
            return pe + 1;
        }
        const close = p.blockEnd(pe, end);
        if (std.ascii.eqlIgnoreCase(name, "media")) {
            // Cap nested `@media` depth to prevent stack overflow on adversarial stylesheets.
            if (p.media_depth >= max_media_depth) {
                p.report(.limit, p.tokens[at].offset, "@media nesting depth exceeds {d}", .{max_media_depth});
                return error.LimitExceeded;
            }
            const q = try media.parse(p.arena, trimWs(p.tokens[at + 1 .. pe]));
            for (q.unknown) |u| p.report(.unsupported, p.tokens[at].offset, "media feature or type '{s}' is not supported; the query doesn't match", .{u});
            p.media_depth += 1;
            defer p.media_depth -= 1;
            const inner = try p.ruleList(pe + 1, close, false);
            try rules.append(p.arena, .{ .media = .{ .query = q, .rules = inner } });
        } else {
            p.report(.unsupported, p.tokens[at].offset, "@{s} is not supported", .{name});
        }
        return close + 1;
    }

    fn qualifiedRule(p: *Parser, start: usize, end: usize, rules: *std.ArrayList(Rule)) Error!usize {
        const pe = p.preludeEnd(start, end, false);
        if (pe >= end) {
            p.report(.syntax, p.tokens[start].offset, "rule without a '{{' block ignored", .{});
            return end;
        }
        const close = p.blockEnd(pe, end);
        p.rule_count += 1;
        if (p.rule_count > p.options.max_rules) {
            p.report(.limit, p.tokens[start].offset, "more than {d} CSS rules; the rest are ignored", .{p.options.max_rules});
            return error.LimitExceeded;
        }
        var failure: sel.Failure = .{};
        const prelude = trimWs(p.tokens[start..pe]);
        const selectors = sel.parseList(p.arena, p.src, prelude, &failure) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidSelector => {
                p.report(.syntax, failure.offset, "invalid selector '{s}' ({s}); rule ignored", .{ p.textOf(prelude), failure.message });
                return close + 1;
            },
            error.UnsupportedSelector => {
                p.report(.unsupported, failure.offset, "selector '{s}': {s}; rule ignored", .{ p.textOf(prelude), failure.message });
                return close + 1;
            },
        };
        const decls = try p.declarationList(pe + 1, close);
        try rules.append(p.arena, .{ .style = .{ .selectors = selectors, .declarations = decls } });
        return close + 1;
    }

    fn textOf(p: *const Parser, t: []const Token) []const u8 {
        if (t.len == 0) return "";
        const a = t[0].offset;
        // The end of the last token: the start of the next token, or the end of the source.
        const idx = (@intFromPtr(&t[t.len - 1]) - @intFromPtr(p.tokens.ptr)) / @sizeOf(Token);
        const b = if (idx + 1 < p.tokens.len) p.tokens[idx + 1].offset else @as(u32, @intCast(p.src.len));
        return p.src[a..@max(a, @min(b, p.src.len))];
    }

    fn declarationList(p: *Parser, start: usize, end: usize) Error![]const Declaration {
        var decls: std.ArrayList(Declaration) = .empty;
        var i = start;
        while (i < end) {
            const t = p.tokens[i];
            switch (t.kind) {
                .whitespace, .semicolon => i += 1,
                .ident => {
                    // Up to the next ';' at depth 0.
                    var j = i;
                    while (j < end and p.tokens[j].kind != .semicolon) {
                        if (p.tokens[j].kind == .lparen or p.tokens[j].kind == .lbracket or p.tokens[j].kind == .function or p.tokens[j].kind == .lbrace) {
                            j = @min(end, sel.matchingParen(p.tokens, j) + 1);
                        } else j += 1;
                    }
                    if (try p.declaration(i, j)) |d| try decls.append(p.arena, d);
                    i = j + 1;
                },
                .at_keyword => {
                    p.report(.unsupported, t.offset, "@{s} inside a declaration block ignored", .{t.text});
                    i = p.preludeEnd(i + 1, end, true);
                    if (i < end and p.tokens[i].kind == .lbrace) i = p.blockEnd(i, end);
                    i += 1;
                },
                else => {
                    // Junk (or nested rules): skip to the next ';'.
                    p.report(.syntax, t.offset, "unexpected token in declaration list; skipped to the next ';'", .{});
                    while (i < end and p.tokens[i].kind != .semicolon) {
                        if (p.tokens[i].kind == .lbrace or p.tokens[i].kind == .lparen or p.tokens[i].kind == .lbracket or p.tokens[i].kind == .function) {
                            i = @min(end, sel.matchingParen(p.tokens, i) + 1);
                        } else i += 1;
                    }
                },
            }
        }
        return decls.items;
    }

    fn declaration(p: *Parser, start: usize, end: usize) Error!?Declaration {
        const name_tok = p.tokens[start];
        var i = start + 1;
        while (i < end and p.tokens[i].kind == .whitespace) i += 1;
        if (i >= end or p.tokens[i].kind != .colon) {
            p.report(.syntax, name_tok.offset, "expected ':' after '{s}'; declaration ignored", .{name_tok.text});
            return null;
        }
        var value = trimWs(p.tokens[i + 1 .. end]);
        var important = false;
        // Trailing "! important".
        if (value.len >= 2) {
            const last = value[value.len - 1];
            var k = value.len - 2;
            while (k > 0 and value[k].kind == .whitespace) k -= 1;
            if (last.isIdent("important") and value[k].isDelim('!')) {
                important = true;
                value = trimWs(value[0..k]);
            }
        }
        const custom = std.mem.startsWith(u8, name_tok.text, "--");
        const name = if (custom) name_tok.text else try std.ascii.allocLowerString(p.arena, name_tok.text);
        if (value.len == 0 and !custom) {
            p.report(.syntax, name_tok.offset, "empty value for '{s}'; declaration ignored", .{name});
            return null;
        }
        return .{ .name = name, .value = value, .important = important, .location = p.location(name_tok.offset) };
    }
};

const testing = std.testing;

test "stylesheet with media and important" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d: diag.Diagnostics = .init(testing.allocator);
    defer d.deinit();
    const sheet = try parseStylesheet(arena.allocator(),
        \\<!-- -->
        \\rect, .a > b { fill: red; stroke : blue !important }
        \\@media (prefers-color-scheme: dark) { rect { fill: white } }
        \\@import url(x.css);
        \\p:has(a) { color: red }
        \\q { color red; color: blue }
    , .{ .diagnostics = &d });
    try testing.expectEqual(3, sheet.rules.len);
    const r0 = sheet.rules[0].style;
    try testing.expectEqual(2, r0.selectors.len);
    try testing.expectEqual(2, r0.declarations.len);
    try testing.expectEqualStrings("stroke", r0.declarations[1].name);
    try testing.expect(r0.declarations[1].important);
    try testing.expectEqual(1, r0.declarations[1].value.len);
    try testing.expectEqual(1, sheet.rules[1].media.rules.len);
    const r2 = sheet.rules[2].style;
    try testing.expectEqual(1, r2.declarations.len); // "color red" dropped
    try testing.expectEqual(3, d.count()); // @import, :has, missing colon
    try testing.expectEqual(@as(u32, 4), d.items.items[0].location.line);
}

test "style attribute declarations" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const decls = try parseDeclarations(arena.allocator(), "fill:red;STROKE-width: 2px ; --Accent: #fff; ;", .{});
    try testing.expectEqual(3, decls.len);
    try testing.expectEqualStrings("stroke-width", decls[1].name);
    try testing.expectEqualStrings("--Accent", decls[2].name);
}

test "fuzz stylesheet parser" {
    try testing.fuzz({}, struct {
        fn f(_: void, smith: *testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var d: diag.Diagnostics = .init(testing.allocator);
            defer d.deinit();
            _ = parseStylesheet(arena.allocator(), input, .{ .diagnostics = &d }) catch {};
            _ = parseDeclarations(arena.allocator(), input, .{ .diagnostics = &d }) catch {};
        }
    }.f, .{ .corpus = &.{ "a{b:c}", "@media (x){a{b:c!important}}", "a:not(.b) > c ~ d + e [f^=g]{}" } });
}
