//! The cascade: which declarations apply to an element, in what order; and custom
//! properties with `var()` substitution (CSS Variables Level 1).
//!
//! The host owns its property set: it applies the returned declarations in order (later
//! wins), after its own lowest-precedence sources (SVG presentation attributes), and turns
//! token values into computed values itself. Unknown property names are the host's to report.

const std = @import("std");
const diag = @import("diag");
const tok = @import("tokenizer.zig");
const sel = @import("selector.zig");
const media = @import("media.zig");
const parser = @import("parser.zig");
const Token = tok.Token;
const Declaration = parser.Declaration;

/// A style rule's selector, flattened from the stylesheets with media already evaluated.
const Entry = struct {
    selector: *const sel.Complex,
    declarations: []const Declaration,
    order: u32,
};

/// The rules of a set of stylesheets that apply under one media environment, ready for
/// matching. Build once per document and environment.
pub const RuleSet = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(arena: std.mem.Allocator, sheets: []const parser.Stylesheet, env: media.Env) error{OutOfMemory}!RuleSet {
        var rs: RuleSet = .{};
        var order: u32 = 0;
        for (sheets) |*s| try rs.addRules(arena, s.rules, env, &order);
        return rs;
    }

    fn addRules(rs: *RuleSet, arena: std.mem.Allocator, rules: []const parser.Rule, env: media.Env, order: *u32) error{OutOfMemory}!void {
        for (rules) |*r| switch (r.*) {
            .style => |*s| {
                for (s.selectors) |*x| {
                    try rs.entries.append(arena, .{ .selector = x, .declarations = s.declarations, .order = order.* });
                }
                order.* += 1;
            },
            .media => |*m| if (m.query.matches(env)) try rs.addRules(arena, m.rules, env, order),
        };
    }

    pub fn isEmpty(rs: *const RuleSet) bool {
        return rs.entries.items.len == 0;
    }
};

pub const Applied = struct {
    declaration: *const Declaration,
    /// Sort key: importance and origin, then specificity, then source order.
    key: u64,
};

/// Collects the declarations that apply to `el` (from `rules`, then `inline_style`), sorted
/// so that applying them in order gives the cascaded value. `out` is cleared first.
pub fn collect(
    gpa: std.mem.Allocator,
    rules: *const RuleSet,
    ctx: anytype,
    el: u32,
    inline_style: []const Declaration,
    out: *std.ArrayList(Applied),
) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    for (rules.entries.items) |e| {
        if (!quickReject(e.selector, ctx, el) and sel.matches(e.selector, ctx, el)) {
            for (e.declarations, 0..) |*d, k| {
                try out.append(gpa, .{ .declaration = d, .key = makeKey(d.important, false, e.selector.specificity, e.order, @intCast(k)) });
            }
        }
    }
    for (inline_style, 0..) |*d, k| {
        try out.append(gpa, .{ .declaration = d, .key = makeKey(d.important, true, 0, 0, @intCast(k)) });
    }
    std.sort.pdq(Applied, out.items, {}, struct {
        fn lt(_: void, a: Applied, b: Applied) bool {
            return a.key < b.key;
        }
    }.lt);
}

fn makeKey(important: bool, is_inline: bool, specificity: u32, order: u32, index: u16) u64 {
    // Precedence (CSS Cascade 4 §6): normal author < normal inline < important author < important inline.
    const level: u64 = (if (important) @as(u64, 2) else 0) + (if (is_inline) @as(u64, 1) else 0);
    return level << 62 | @as(u64, specificity & 0xFFFFFF) << 38 | @as(u64, order & 0x3FFFFF) << 16 | index;
}

/// Cheap test on the rightmost compound before full matching.
fn quickReject(s: *const sel.Complex, ctx: anytype, el: u32) bool {
    const c = s.rightmost();
    if (c.type_name) |t| if (!std.mem.eql(u8, t, ctx.localName(el))) return true;
    if (c.ids.len > 0) {
        const id = ctx.id(el) orelse return true;
        if (!std.mem.eql(u8, id, c.ids[0])) return true;
    }
    return false;
}

// ---------------------------------------------------------------- custom properties

/// Custom properties of one element: its own plus those inherited. Immutable once built,
/// so children share their parent's when they declare none.
pub const Variables = struct {
    map: std.StringHashMapUnmanaged([]const Token) = .empty,

    pub fn get(v: *const Variables, name: []const u8) ?[]const Token {
        return v.map.get(name);
    }

    /// A child's variables: the parent's, overridden by `decls` (custom properties only, in
    /// cascade order). Values containing var() are substituted against the parent's (CSS
    /// Variables §2.3), so cycles can't occur; an invalid value makes the property unset
    /// (here: inherited).
    pub fn derive(arena: std.mem.Allocator, parent: ?*const Variables, decls: []const *const Declaration, limits: Limits) error{OutOfMemory}!*const Variables {
        if (decls.len == 0) {
            if (parent) |p| return p;
        }
        const v = try arena.create(Variables);
        v.* = .{};
        if (parent) |p| v.map = try p.map.clone(arena);
        for (decls) |d| {
            if (hasVar(d.value)) {
                const sub = try substitute(arena, d.value, v, limits) orelse continue;
                try v.map.put(arena, d.name, sub);
            } else try v.map.put(arena, d.name, d.value);
        }
        return v;
    }
};

pub const Limits = struct {
    /// Total tokens a substitution may produce (guards against exponential expansion).
    max_tokens: usize = 10_000,
    max_depth: u32 = 32,
};

pub fn hasVar(tokens: []const Token) bool {
    for (tokens) |t| if (t.isFunction("var")) return true;
    return false;
}

/// Replaces every var(--name, fallback) in `tokens`. Null if a reference can't be resolved
/// (no such variable and no fallback): the declaration is then invalid at computed-value time.
pub fn substitute(arena: std.mem.Allocator, tokens: []const Token, vars: ?*const Variables, limits: Limits) error{OutOfMemory}!?[]const Token {
    var out: std.ArrayList(Token) = .empty;
    var budget = limits.max_tokens;
    const ok = try substituteInto(arena, tokens, vars, &out, limits.max_depth, &budget);
    if (!ok) return null;
    return parser.trimWs(out.items);
}

fn substituteInto(arena: std.mem.Allocator, tokens: []const Token, vars: ?*const Variables, out: *std.ArrayList(Token), depth: u32, budget: *usize) error{OutOfMemory}!bool {
    if (depth == 0) return false;
    var i: usize = 0;
    while (i < tokens.len) {
        const t = tokens[i];
        if (!t.isFunction("var")) {
            if (budget.* == 0) return false;
            budget.* -= 1;
            try out.append(arena, t);
            i += 1;
            continue;
        }
        const close = sel.matchingParen(tokens, i);
        if (close >= tokens.len) return false;
        const args = parser.trimWs(tokens[i + 1 .. close]);
        if (args.len == 0 or args[0].kind != .ident or !std.mem.startsWith(u8, args[0].text, "--")) return false;
        var fallback: ?[]const Token = null;
        var k: usize = 1;
        while (k < args.len and args[k].kind == .whitespace) k += 1;
        if (k < args.len) {
            if (args[k].kind != .comma) return false;
            fallback = parser.trimWs(args[k + 1 ..]);
        }
        const value = if (vars) |v| v.get(args[0].text) else null;
        if (value) |val| {
            if (!try substituteInto(arena, val, vars, out, depth - 1, budget)) return false;
        } else if (fallback) |fb| {
            if (!try substituteInto(arena, fb, vars, out, depth - 1, budget)) return false;
        } else return false;
        i = close + 1;
    }
    return true;
}

const testing = std.testing;

const Tree = struct {
    names: []const []const u8,
    parents: []const ?u32,
    pub fn localName(t: Tree, el: u32) []const u8 {
        return t.names[el];
    }
    pub fn id(_: Tree, _: u32) ?[]const u8 {
        return null;
    }
    pub fn hasClass(_: Tree, _: u32, _: []const u8) bool {
        return false;
    }
    pub fn attribute(_: Tree, _: u32, _: []const u8) ?[]const u8 {
        return null;
    }
    pub fn parent(t: Tree, el: u32) ?u32 {
        return t.parents[el];
    }
    pub fn previousSibling(_: Tree, _: u32) ?u32 {
        return null;
    }
    pub fn nextSibling(_: Tree, _: u32) ?u32 {
        return null;
    }
    pub fn isEmpty(_: Tree, _: u32) bool {
        return true;
    }
};

test "cascade order: specificity, order, inline, important, media" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sheet = try parser.parseStylesheet(a,
        \\svg rect { fill: blue }
        \\rect { fill: red; stroke: green !important }
        \\@media (prefers-color-scheme: dark) { svg rect { fill: white } }
    , .{});
    const inline_decls = try parser.parseDeclarations(a, "fill: yellow; stroke: black", .{});
    const tree: Tree = .{ .names = &.{ "svg", "rect" }, .parents = &.{ null, 0 } };
    var out: std.ArrayList(Applied) = .empty;

    const light = try RuleSet.init(a, &.{sheet}, .{ .color_scheme = .light });
    try collect(a, &light, tree, 1, inline_decls, &out);
    // Winners are the last declaration of each property.
    var fill: []const u8 = "";
    var stroke: []const u8 = "";
    for (out.items) |x| {
        if (std.mem.eql(u8, x.declaration.name, "fill")) fill = x.declaration.value[0].text;
        if (std.mem.eql(u8, x.declaration.name, "stroke")) stroke = x.declaration.value[0].text;
    }
    try testing.expectEqualStrings("yellow", fill); // inline beats rules
    try testing.expectEqualStrings("green", stroke); // important rule beats inline

    const dark = try RuleSet.init(a, &.{sheet}, .{ .color_scheme = .dark });
    try collect(a, &dark, tree, 1, &.{}, &out);
    for (out.items) |x| if (std.mem.eql(u8, x.declaration.name, "fill")) {
        fill = x.declaration.value[0].text;
    };
    try testing.expectEqualStrings("white", fill); // later rule with equal specificity wins
}

test "var() substitution with fallback, inheritance, cycles" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root_decls = try parser.parseDeclarations(a, "--accent: #4493f8; --a: var(--b); --b: var(--a)", .{});
    var ptrs: [3]*const Declaration = undefined;
    for (root_decls, 0..) |*d, i| ptrs[i] = d;
    const root = try Variables.derive(a, null, &ptrs, .{});
    try testing.expect(root.get("--accent") != null);
    try testing.expect(root.get("--a") == null); // --b undefined at that point: invalid
    const child = try Variables.derive(a, root, &.{}, .{});
    try testing.expectEqual(root, child); // shared

    const v1 = try parser.parseValue(a, "var(--accent)");
    const s1 = (try substitute(a, v1, child, .{})).?;
    try testing.expectEqualStrings("4493f8", s1[0].text);
    const v2 = try parser.parseValue(a, "var(--missing, var(--accent, red))");
    const s2 = (try substitute(a, v2, child, .{})).?;
    try testing.expectEqualStrings("4493f8", s2[0].text);
    const v3 = try parser.parseValue(a, "var(--missing)");
    try testing.expect(try substitute(a, v3, child, .{}) == null);
}
