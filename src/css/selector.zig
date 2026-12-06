//! Selectors (Selectors Level 4 subset): parsing, specificity, matching.
//!
//! Matching works on any element tree through a context with these methods (elements are
//! `u32` indices):
//!
//!     localName(el) []const u8         id(el) ?[]const u8
//!     hasClass(el, name) bool          attribute(el, name) ?[]const u8
//!     parent(el) ?u32                  previousSibling(el) ?u32   (element siblings)
//!     nextSibling(el) ?u32

const std = @import("std");
const tok = @import("tokenizer.zig");
const Token = tok.Token;

pub const AttrOp = enum(u8) { exists, equals, includes, dash, prefix, suffix, substring };

pub const AttrSelector = struct {
    name: []const u8,
    op: AttrOp = .exists,
    value: []const u8 = "",
    case_insensitive: bool = false,
};

pub const Pseudo = union(enum) {
    root,
    first_child,
    last_child,
    only_child,
    empty,
    nth_child: Nth,
    nth_last_child: Nth,
    not: []const Complex,
    /// User-action and link states (:hover, :focus, :visited...): never match a static
    /// document. Pseudo-elements (::before) likewise.
    never,
};

/// an+b
pub const Nth = struct {
    a: i32,
    b: i32,
    pub fn matches(n: Nth, index: i32) bool {
        // index is 1-based; is there k >= 0 with a·k + b = index?
        // Compute in i64 so `index - minInt(i32)` and `minInt(i32) / -1` cannot overflow i32.
        if (n.a == 0) return index == n.b;
        const diff: i64 = @as(i64, index) - @as(i64, n.b);
        const a64: i64 = n.a;
        return @rem(diff, a64) == 0 and @divTrunc(diff, a64) >= 0;
    }
};

pub const Compound = struct {
    /// Type selector; null for `*` or none.
    type_name: ?[]const u8 = null,
    ids: []const []const u8 = &.{},
    classes: []const []const u8 = &.{},
    attributes: []const AttrSelector = &.{},
    pseudos: []const Pseudo = &.{},
};

pub const Combinator = enum(u8) { descendant, child, next_sibling, subsequent_sibling };

pub const Complex = struct {
    /// Left to right.
    compounds: []const Compound,
    /// `combinators[i]` joins compounds[i] and compounds[i + 1].
    combinators: []const Combinator,
    specificity: u32,

    pub fn rightmost(c: Complex) Compound {
        return c.compounds[c.compounds.len - 1];
    }
};

pub fn specificityOf(a: u32, b: u32, c: u32) u32 {
    return @as(u32, @min(a, 255)) << 16 | @as(u32, @min(b, 255)) << 8 | @as(u32, @min(c, 255));
}

pub const ParseError = error{ OutOfMemory, InvalidSelector, UnsupportedSelector };

/// What went wrong, for the diagnostic.
pub const Failure = struct {
    message: []const u8 = "",
    offset: u32 = 0,
};

/// Parses a selector list. `src` is the source the tokens came from (for an+b).
pub fn parseList(arena: std.mem.Allocator, src: []const u8, tokens: []const Token, failure: *Failure) ParseError![]const Complex {
    var p: Parser = .{ .arena = arena, .src = src, .tokens = tokens, .failure = failure };
    return p.list(tokens.len);
}

const max_selector_depth: u32 = 64;

const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    tokens: []const Token,
    i: usize = 0,
    failure: *Failure,
    depth: u32 = 0,

    fn fail(p: *Parser, comptime e: ParseError, msg: []const u8) ParseError {
        p.failure.* = .{ .message = msg, .offset = if (p.i < p.tokens.len) p.tokens[p.i].offset else if (p.tokens.len > 0) p.tokens[p.tokens.len - 1].offset else 0 };
        return e;
    }

    fn skipWs(p: *Parser, end: usize) void {
        while (p.i < end and p.tokens[p.i].kind == .whitespace) p.i += 1;
    }

    fn list(p: *Parser, end: usize) ParseError![]const Complex {
        var out: std.ArrayList(Complex) = .empty;
        while (true) {
            p.skipWs(end);
            try out.append(p.arena, try p.complex(end));
            p.skipWs(end);
            if (p.i >= end) break;
            if (p.tokens[p.i].kind != .comma) return p.fail(error.InvalidSelector, "expected ',' between selectors");
            p.i += 1;
        }
        return out.items;
    }

    fn complex(p: *Parser, end: usize) ParseError!Complex {
        var compounds: std.ArrayList(Compound) = .empty;
        var combinators: std.ArrayList(Combinator) = .empty;
        var spec_a: u32 = 0;
        var spec_b: u32 = 0;
        var spec_c: u32 = 0;
        while (true) {
            const c = try p.compound(end, &spec_a, &spec_b, &spec_c);
            try compounds.append(p.arena, c);
            // Combinator?
            const had_ws = p.i < end and p.tokens[p.i].kind == .whitespace;
            p.skipWs(end);
            if (p.i >= end or p.tokens[p.i].kind == .comma) break;
            const t = p.tokens[p.i];
            const comb: Combinator = if (t.isDelim('>')) .child else if (t.isDelim('+')) .next_sibling else if (t.isDelim('~')) .subsequent_sibling else if (had_ws) .descendant else return p.fail(error.InvalidSelector, "unexpected token in selector");
            if (comb != .descendant) {
                p.i += 1;
                p.skipWs(end);
            }
            try combinators.append(p.arena, comb);
        }
        return .{ .compounds = compounds.items, .combinators = combinators.items, .specificity = specificityOf(spec_a, spec_b, spec_c) };
    }

    fn compound(p: *Parser, end: usize, a: *u32, b: *u32, c: *u32) ParseError!Compound {
        var out: Compound = .{};
        var ids: std.ArrayList([]const u8) = .empty;
        var classes: std.ArrayList([]const u8) = .empty;
        var attrs: std.ArrayList(AttrSelector) = .empty;
        var pseudos: std.ArrayList(Pseudo) = .empty;
        const start = p.i;

        // Type or universal, with an optional namespace prefix (ignored: SVG documents put
        // everything in the SVG namespace).
        if (p.i < end) {
            const t = p.tokens[p.i];
            if (t.kind == .ident or t.isDelim('*')) {
                p.i += 1;
                if (p.i + 1 < end and p.tokens[p.i].isDelim('|') and (p.tokens[p.i + 1].kind == .ident or p.tokens[p.i + 1].isDelim('*'))) {
                    p.i += 1;
                    const n = p.tokens[p.i];
                    p.i += 1;
                    if (n.kind == .ident) {
                        out.type_name = n.text;
                        c.* += 1;
                    }
                } else if (t.kind == .ident) {
                    out.type_name = t.text;
                    c.* += 1;
                }
            }
        }

        while (p.i < end) {
            const t = p.tokens[p.i];
            switch (t.kind) {
                .hash => {
                    if (!t.id) return p.fail(error.InvalidSelector, "invalid ID selector");
                    try ids.append(p.arena, t.text);
                    a.* += 1;
                    p.i += 1;
                },
                .delim => if (t.isDelim('.')) {
                    p.i += 1;
                    if (p.i >= end or p.tokens[p.i].kind != .ident) return p.fail(error.InvalidSelector, "expected a class name after '.'");
                    try classes.append(p.arena, p.tokens[p.i].text);
                    b.* += 1;
                    p.i += 1;
                } else break,
                .lbracket => {
                    try attrs.append(p.arena, try p.attribute(end));
                    b.* += 1;
                },
                .colon => {
                    p.i += 1;
                    if (p.i < end and p.tokens[p.i].kind == .colon) {
                        // Pseudo-element: never matches (nothing generates content here).
                        p.i += 1;
                        if (p.i < end and (p.tokens[p.i].kind == .ident or p.tokens[p.i].kind == .function)) {
                            if (p.tokens[p.i].kind == .function) p.i = matchingParen(p.tokens, p.i) + 1 else p.i += 1;
                        } else return p.fail(error.InvalidSelector, "expected a pseudo-element name");
                        try pseudos.append(p.arena, .never);
                        c.* += 1;
                        continue;
                    }
                    try pseudos.append(p.arena, try p.pseudo(end, a, b, c));
                },
                else => break,
            }
        }
        if (p.i == start) return p.fail(error.InvalidSelector, "expected a selector");
        out.ids = ids.items;
        out.classes = classes.items;
        out.attributes = attrs.items;
        out.pseudos = pseudos.items;
        return out;
    }

    fn attribute(p: *Parser, end: usize) ParseError!AttrSelector {
        const close = matchingParen(p.tokens, p.i);
        if (close >= end) return p.fail(error.InvalidSelector, "unclosed '['");
        p.i += 1;
        p.skipWs(close);
        if (p.i >= close or p.tokens[p.i].kind != .ident) return p.fail(error.InvalidSelector, "expected an attribute name");
        var sel: AttrSelector = .{ .name = p.tokens[p.i].text };
        p.i += 1;
        // Namespace prefix: [xlink|href]
        if (p.i + 1 < close and p.tokens[p.i].isDelim('|') and p.tokens[p.i + 1].kind == .ident) {
            sel.name = p.tokens[p.i + 1].text;
            p.i += 2;
        }
        p.skipWs(close);
        if (p.i < close) {
            const t = p.tokens[p.i];
            if (t.isDelim('=')) {
                sel.op = .equals;
                p.i += 1;
            } else if (t.kind == .delim and p.i + 1 < close and p.tokens[p.i + 1].isDelim('=')) {
                sel.op = switch (t.text[0]) {
                    '~' => .includes,
                    '|' => .dash,
                    '^' => .prefix,
                    '$' => .suffix,
                    '*' => .substring,
                    else => return p.fail(error.InvalidSelector, "unknown attribute operator"),
                };
                p.i += 2;
            } else return p.fail(error.InvalidSelector, "expected an attribute operator");
            p.skipWs(close);
            if (p.i >= close or (p.tokens[p.i].kind != .ident and p.tokens[p.i].kind != .string)) return p.fail(error.InvalidSelector, "expected an attribute value");
            sel.value = p.tokens[p.i].text;
            p.i += 1;
            p.skipWs(close);
            if (p.i < close and p.tokens[p.i].kind == .ident) {
                if (p.tokens[p.i].isIdent("i")) sel.case_insensitive = true else if (!p.tokens[p.i].isIdent("s")) return p.fail(error.InvalidSelector, "unknown attribute selector flag");
                p.i += 1;
                p.skipWs(close);
            }
            if (p.i != close) return p.fail(error.InvalidSelector, "unexpected token in attribute selector");
        }
        p.i = close + 1;
        return sel;
    }

    fn pseudo(p: *Parser, end: usize, a: *u32, b: *u32, c: *u32) ParseError!Pseudo {
        if (p.i >= end) return p.fail(error.InvalidSelector, "expected a pseudo-class name");
        const t = p.tokens[p.i];
        if (t.kind == .ident) {
            p.i += 1;
            b.* += 1;
            const simple = std.StaticStringMap(Pseudo).initComptime(.{
                .{ "root", .root },
                .{ "first-child", .first_child },
                .{ "last-child", .last_child },
                .{ "only-child", .only_child },
                .{ "empty", .empty },
                .{ "hover", .never },
                .{ "active", .never },
                .{ "focus", .never },
                .{ "focus-within", .never },
                .{ "focus-visible", .never },
                .{ "visited", .never },
                .{ "target", .never },
                .{ "link", .never },
                .{ "any-link", .never },
            });
            var lower: [32]u8 = undefined;
            if (t.text.len <= lower.len) {
                if (simple.get(std.ascii.lowerString(&lower, t.text))) |ps| return ps;
            }
            // Legacy single-colon pseudo-elements.
            for ([_][]const u8{ "before", "after", "first-line", "first-letter" }) |pe| if (t.isIdent(pe)) {
                b.* -= 1;
                c.* += 1;
                return .never;
            };
            p.i -= 1;
            return p.fail(error.UnsupportedSelector, "unsupported pseudo-class");
        }
        if (t.kind == .function) {
            const close = matchingParen(p.tokens, p.i);
            if (close >= end) return p.fail(error.InvalidSelector, "unclosed '('");
            defer p.i = close + 1;
            if (t.isFunction("nth-child") or t.isFunction("nth-last-child")) {
                const inner_start = if (p.i + 1 < p.tokens.len) p.tokens[p.i + 1].offset else p.tokens[close].offset;
                const nth = parseNth(p.src[inner_start..p.tokens[close].offset]) orelse return p.fail(error.InvalidSelector, "invalid an+b");
                b.* += 1;
                return if (t.isFunction("nth-child")) .{ .nth_child = nth } else .{ .nth_last_child = nth };
            }
            if (t.isFunction("not")) {
                // Cap `:not(...)` nesting depth to prevent stack overflow on pathological selectors.
                if (p.depth >= max_selector_depth) return p.fail(error.InvalidSelector, "selector nesting too deep");
                var sub: Parser = .{ .arena = p.arena, .src = p.src, .tokens = p.tokens, .i = p.i + 1, .failure = p.failure, .depth = p.depth + 1 };
                const inner = try sub.list(close);
                // Specificity of :not() is that of its most specific argument.
                var best: u32 = 0;
                for (inner) |x| best = @max(best, x.specificity);
                a.* += best >> 16;
                b.* += (best >> 8) & 0xFF;
                c.* += best & 0xFF;
                return .{ .not = inner };
            }
            return p.fail(error.UnsupportedSelector, "unsupported pseudo-class function");
        }
        return p.fail(error.InvalidSelector, "expected a pseudo-class name");
    }
};

/// Index of the token closing the block opened at `open` ((, [, { or a function), or
/// tokens.len if unclosed.
pub fn matchingParen(tokens: []const Token, open: usize) usize {
    var depth: usize = 0;
    var i = open;
    while (i < tokens.len) : (i += 1) {
        switch (tokens[i].kind) {
            .lparen, .lbracket, .lbrace, .function => depth += 1,
            .rparen, .rbracket, .rbrace => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return tokens.len;
}

/// "odd", "even", "3", "2n+1", "-n + 3", "n".
pub fn parseNth(text: []const u8) ?Nth {
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    for (text) |ch| {
        if (std.ascii.isWhitespace(ch)) continue;
        if (n >= buf.len) return null;
        buf[n] = std.ascii.toLower(ch);
        n += 1;
    }
    const s = buf[0..n];
    if (std.mem.eql(u8, s, "odd")) return .{ .a = 2, .b = 1 };
    if (std.mem.eql(u8, s, "even")) return .{ .a = 2, .b = 0 };
    if (std.mem.indexOfScalar(u8, s, 'n')) |ni| {
        const a_text = s[0..ni];
        const a: i32 = if (a_text.len == 0 or std.mem.eql(u8, a_text, "+")) 1 else if (std.mem.eql(u8, a_text, "-")) -1 else std.fmt.parseInt(i32, a_text, 10) catch return null;
        const rest = s[ni + 1 ..];
        const b: i32 = if (rest.len == 0) 0 else blk: {
            if (rest[0] != '+' and rest[0] != '-') return null;
            break :blk std.fmt.parseInt(i32, rest, 10) catch return null;
        };
        return .{ .a = a, .b = b };
    }
    return .{ .a = 0, .b = std.fmt.parseInt(i32, s, 10) catch return null };
}

// ---------------------------------------------------------------- matching

pub fn matches(sel: *const Complex, ctx: anytype, el: u32) bool {
    return matchAt(sel, sel.compounds.len - 1, ctx, el);
}

pub fn matchesAny(list: []const Complex, ctx: anytype, el: u32) bool {
    for (list) |*s| if (matches(s, ctx, el)) return true;
    return false;
}

fn matchAt(sel: *const Complex, i: usize, ctx: anytype, el: u32) bool {
    if (!matchCompound(&sel.compounds[i], ctx, el)) return false;
    if (i == 0) return true;
    switch (sel.combinators[i - 1]) {
        .child => return if (ctx.parent(el)) |p| matchAt(sel, i - 1, ctx, p) else false,
        .descendant => {
            var p = ctx.parent(el);
            while (p) |x| : (p = ctx.parent(x)) if (matchAt(sel, i - 1, ctx, x)) return true;
            return false;
        },
        .next_sibling => return if (ctx.previousSibling(el)) |s| matchAt(sel, i - 1, ctx, s) else false,
        .subsequent_sibling => {
            var s = ctx.previousSibling(el);
            while (s) |x| : (s = ctx.previousSibling(x)) if (matchAt(sel, i - 1, ctx, x)) return true;
            return false;
        },
    }
}

fn matchCompound(c: *const Compound, ctx: anytype, el: u32) bool {
    if (c.type_name) |t| if (!std.mem.eql(u8, t, ctx.localName(el))) return false;
    for (c.ids) |id| {
        const v = ctx.id(el) orelse return false;
        if (!std.mem.eql(u8, v, id)) return false;
    }
    for (c.classes) |cl| if (!ctx.hasClass(el, cl)) return false;
    for (c.attributes) |a| if (!matchAttribute(a, ctx.attribute(el, a.name))) return false;
    for (c.pseudos) |ps| if (!matchPseudo(ps, ctx, el)) return false;
    return true;
}

fn eqlCase(a: []const u8, b: []const u8, ci: bool) bool {
    return if (ci) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

fn matchAttribute(a: AttrSelector, value: ?[]const u8) bool {
    const v = value orelse return false;
    const ci = a.case_insensitive;
    return switch (a.op) {
        .exists => true,
        .equals => eqlCase(v, a.value, ci),
        .includes => blk: {
            if (a.value.len == 0) break :blk false;
            var it = std.mem.tokenizeAny(u8, v, " \t\n\r\x0C");
            while (it.next()) |w| if (eqlCase(w, a.value, ci)) break :blk true;
            break :blk false;
        },
        .dash => eqlCase(v, a.value, ci) or (v.len > a.value.len and v[a.value.len] == '-' and eqlCase(v[0..a.value.len], a.value, ci)),
        .prefix => a.value.len > 0 and v.len >= a.value.len and eqlCase(v[0..a.value.len], a.value, ci),
        .suffix => a.value.len > 0 and v.len >= a.value.len and eqlCase(v[v.len - a.value.len ..], a.value, ci),
        .substring => a.value.len > 0 and (if (ci) std.ascii.findIgnoreCase(v, a.value) != null else std.mem.indexOf(u8, v, a.value) != null),
    };
}

fn matchPseudo(ps: Pseudo, ctx: anytype, el: u32) bool {
    return switch (ps) {
        .root => ctx.parent(el) == null,
        .first_child => ctx.previousSibling(el) == null,
        .last_child => ctx.nextSibling(el) == null,
        .only_child => ctx.previousSibling(el) == null and ctx.nextSibling(el) == null,
        .empty => ctx.isEmpty(el),
        .nth_child => |n| n.matches(position(ctx, el, false)),
        .nth_last_child => |n| n.matches(position(ctx, el, true)),
        .not => |list| !matchesAny(list, ctx, el),
        .never => false,
    };
}

fn position(ctx: anytype, el: u32, from_end: bool) i32 {
    var n: i32 = 1;
    var s = if (from_end) ctx.nextSibling(el) else ctx.previousSibling(el);
    while (s) |x| : (s = if (from_end) ctx.nextSibling(x) else ctx.previousSibling(x)) n += 1;
    return n;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A tiny tree for tests: (name, id, class, parent).
const TestTree = struct {
    nodes: []const struct { name: []const u8, id: ?[]const u8 = null, class: []const u8 = "", parent: ?u32 = null },

    pub fn localName(t: TestTree, el: u32) []const u8 {
        return t.nodes[el].name;
    }
    pub fn id(t: TestTree, el: u32) ?[]const u8 {
        return t.nodes[el].id;
    }
    pub fn hasClass(t: TestTree, el: u32, name: []const u8) bool {
        var it = std.mem.tokenizeScalar(u8, t.nodes[el].class, ' ');
        while (it.next()) |c| if (std.mem.eql(u8, c, name)) return true;
        return false;
    }
    pub fn attribute(t: TestTree, el: u32, name: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, name, "class")) return t.nodes[el].class;
        if (std.mem.eql(u8, name, "id")) return t.nodes[el].id;
        return null;
    }
    pub fn parent(t: TestTree, el: u32) ?u32 {
        return t.nodes[el].parent;
    }
    pub fn previousSibling(t: TestTree, el: u32) ?u32 {
        var i = el;
        while (i > 0) {
            i -= 1;
            if (t.nodes[i].parent == t.nodes[el].parent) return i;
        }
        return null;
    }
    pub fn nextSibling(t: TestTree, el: u32) ?u32 {
        var i = el + 1;
        while (i < t.nodes.len) : (i += 1) if (t.nodes[i].parent == t.nodes[el].parent) return i;
        return null;
    }
    pub fn isEmpty(t: TestTree, el: u32) bool {
        for (t.nodes) |n| if (n.parent == el) return false;
        return true;
    }
};

const tree: TestTree = .{
    .nodes = &.{
        .{ .name = "svg" }, // 0
        .{ .name = "g", .class = "layer a", .parent = 0 }, // 1
        .{ .name = "rect", .id = "r1", .parent = 1 }, // 2
        .{ .name = "circle", .class = "dot", .parent = 1 }, // 3
        .{ .name = "rect", .class = "dot big", .parent = 1 }, // 4
        .{ .name = "text", .parent = 0 }, // 5
    },
};

fn parseOne(arena: std.mem.Allocator, src: []const u8) !Complex {
    const toks = try tok.tokenize(arena, src, 1000);
    var f: Failure = .{};
    const list = try parseList(arena, src, toks, &f);
    return list[0];
}

test "specificity" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(specificityOf(1, 1, 1), (try parseOne(a, "rect#r1.dot")).specificity);
    try testing.expectEqual(specificityOf(0, 0, 2), (try parseOne(a, "g rect")).specificity);
    try testing.expectEqual(specificityOf(0, 1, 1), (try parseOne(a, "rect:not(.dot)")).specificity);
    try testing.expectEqual(specificityOf(0, 0, 0), (try parseOne(a, "*")).specificity);
}

test "matching combinators and pseudo-classes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { sel: []const u8, el: u32, want: bool };
    for ([_]Case{
        .{ .sel = "rect", .el = 2, .want = true },
        .{ .sel = "svg rect", .el = 2, .want = true },
        .{ .sel = "svg > rect", .el = 2, .want = false },
        .{ .sel = "g.layer > .dot", .el = 3, .want = true },
        .{ .sel = ".dot.big", .el = 4, .want = true },
        .{ .sel = ".dot.big", .el = 3, .want = false },
        .{ .sel = "#r1 + circle", .el = 3, .want = true },
        .{ .sel = "#r1 ~ rect", .el = 4, .want = true },
        .{ .sel = "rect:first-child", .el = 2, .want = true },
        .{ .sel = "rect:last-child", .el = 4, .want = true },
        .{ .sel = ":nth-child(2)", .el = 3, .want = true },
        .{ .sel = ":nth-child(odd)", .el = 4, .want = true },
        .{ .sel = "rect:not(.big)", .el = 2, .want = true },
        .{ .sel = "rect:not(.big)", .el = 4, .want = false },
        .{ .sel = "[class~=big]", .el = 4, .want = true },
        .{ .sel = "[class^=do]", .el = 3, .want = true },
        .{ .sel = ":root", .el = 0, .want = true },
        .{ .sel = "rect:hover", .el = 2, .want = false },
        .{ .sel = "svg|rect", .el = 2, .want = true },
    }) |c| {
        const s = try parseOne(a, c.sel);
        testing.expectEqual(c.want, matches(&s, tree, c.el)) catch |e| {
            std.debug.print("selector {s} on {d}\n", .{ c.sel, c.el });
            return e;
        };
    }
}

test "invalid and unsupported selectors are reported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "a,,b", ".", "[x", "a > > b", ":nth-child(x)" }) |src| {
        const toks = try tok.tokenize(a, src, 100);
        var f: Failure = .{};
        try testing.expectError(error.InvalidSelector, parseList(a, src, toks, &f));
    }
    const toks = try tok.tokenize(a, ":has(a)", 100);
    var f: Failure = .{};
    try testing.expectError(error.UnsupportedSelector, parseList(a, ":has(a)", toks, &f));
}

test "nth parsing" {
    try testing.expectEqual(Nth{ .a = 2, .b = 1 }, parseNth("2n+1").?);
    try testing.expectEqual(Nth{ .a = -1, .b = 3 }, parseNth(" -n + 3 ").?);
    try testing.expectEqual(Nth{ .a = 0, .b = 5 }, parseNth("5").?);
    try testing.expectEqual(Nth{ .a = 1, .b = 0 }, parseNth("n").?);
    try testing.expect(parseNth("2x") == null);
    try testing.expect((Nth{ .a = -1, .b = 3 }).matches(2));
    try testing.expect(!(Nth{ .a = -1, .b = 3 }).matches(4));
}
