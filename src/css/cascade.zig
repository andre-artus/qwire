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
    /// Full declaration index within a rule (u32 avoids u16 overflow on rules with >= 65536 declarations).
    decl_index: u32 = 0,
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
                try out.append(gpa, .{
                    .declaration = d,
                    .key = makeKey(d.important, false, e.selector.specificity, e.order, @intCast(@min(k, std.math.maxInt(u16)))),
                    .decl_index = @intCast(k),
                });
            }
        }
    }
    for (inline_style, 0..) |*d, k| {
        try out.append(gpa, .{
            .declaration = d,
            .key = makeKey(d.important, true, 0, 0, @intCast(@min(k, std.math.maxInt(u16)))),
            .decl_index = @intCast(k),
        });
    }
    std.sort.pdq(Applied, out.items, {}, struct {
        fn lt(_: void, a: Applied, b: Applied) bool {
            if (a.key != b.key) return a.key < b.key;
            return a.decl_index < b.decl_index;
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
    /// cascade order). Collapses winners first and resolves same-element references lazily with
    /// cycle detection (CSS Variables §3): forward references work, invalid overrides do not
    /// leak lower-specificity values, and cycles become guaranteed-invalid (rather than
    /// inheriting the parent's value).
    pub fn derive(arena: std.mem.Allocator, parent: ?*const Variables, decls: []const *const Declaration, limits: Limits) error{OutOfMemory}!*const Variables {
        if (decls.len == 0) {
            if (parent) |p| return p;
        }
        const v = try arena.create(Variables);
        v.* = .{};
        if (parent) |p| v.map = try p.map.clone(arena);

        // Collapse cascade winners on this element first so invalid later overrides cannot leak earlier ones.
        var raw_own: std.StringHashMapUnmanaged([]const Token) = .empty;
        for (decls) |d| try raw_own.put(arena, d.name, d.value);

        const State = enum(u8) { visiting, resolved, invalid };
        var states: std.StringHashMapUnmanaged(State) = .empty;

        const Resolver = struct {
            arena: std.mem.Allocator,
            parent: ?*const Variables,
            raw_own: *const std.StringHashMapUnmanaged([]const Token),
            out: *Variables,
            states: *std.StringHashMapUnmanaged(State),
            limits: Limits,

            const Lookup = union(enum) {
                ok: []const Token,
                missing,
                cycle,
            };

            fn resolveName(r: *@This(), name: []const u8, depth: u32, budget: *usize) error{OutOfMemory}!Lookup {
                if (r.states.get(name)) |st| return switch (st) {
                    .visiting => .cycle,
                    .resolved => if (r.out.map.get(name)) |val| .{ .ok = val } else .missing,
                    .invalid => .missing,
                };
                const raw = r.raw_own.get(name) orelse {
                    if (r.parent) |p| if (p.get(name)) |val| return .{ .ok = val };
                    return .missing;
                };
                if (!hasVar(raw)) {
                    try r.out.map.put(r.arena, name, raw);
                    try r.states.put(r.arena, name, .resolved);
                    return .{ .ok = raw };
                }
                if (depth == 0) {
                    _ = r.out.map.remove(name);
                    try r.states.put(r.arena, name, .invalid);
                    return .missing;
                }
                try r.states.put(r.arena, name, .visiting);
                var buf: std.ArrayList(Token) = .empty;
                var local_budget = budget.*;
                const res = try r.expandTokens(raw, &buf, depth - 1, &local_budget);
                budget.* = local_budget;
                switch (res) {
                    .ok => {
                        const trimmed = parser.trimWs(buf.items);
                        try r.out.map.put(r.arena, name, trimmed);
                        try r.states.put(r.arena, name, .resolved);
                        return .{ .ok = trimmed };
                    },
                    .cycle => {
                        // Guaranteed-invalid on cycle: remove any inherited value too.
                        _ = r.out.map.remove(name);
                        try r.states.put(r.arena, name, .invalid);
                        return .cycle;
                    },
                    .missing => {
                        // Invalid var() on this element makes the property guaranteed-invalid.
                        _ = r.out.map.remove(name);
                        try r.states.put(r.arena, name, .invalid);
                        return .missing;
                    },
                }
            }

            const ExpandStatus = enum { ok, missing, cycle };

            fn expandTokens(r: *@This(), tokens: []const Token, out: *std.ArrayList(Token), depth: u32, budget: *usize) error{OutOfMemory}!ExpandStatus {
                if (depth == 0) return .missing;
                var i: usize = 0;
                while (i < tokens.len) {
                    const t = tokens[i];
                    if (!t.isFunction("var")) {
                        if (budget.* == 0) return .missing;
                        budget.* -= 1;
                        try out.append(r.arena, t);
                        i += 1;
                        continue;
                    }
                    const close = sel.matchingParen(tokens, i);
                    if (close >= tokens.len) return .missing;
                    const args = parser.trimWs(tokens[i + 1 .. close]);
                    if (args.len == 0 or args[0].kind != .ident or !std.mem.startsWith(u8, args[0].text, "--")) return .missing;
                    var fallback: ?[]const Token = null;
                    var k: usize = 1;
                    while (k < args.len and args[k].kind == .whitespace) k += 1;
                    if (k < args.len) {
                        if (args[k].kind != .comma) return .missing;
                        fallback = parser.trimWs(args[k + 1 ..]);
                    }
                    switch (try r.resolveName(args[0].text, depth, budget)) {
                        .ok => |val| {
                            if (val.len > budget.*) return .missing;
                            budget.* -= val.len;
                            try out.appendSlice(r.arena, val);
                        },
                        .cycle => return .cycle,
                        .missing => {
                            if (fallback) |fb| {
                                const fb_res = try r.expandTokens(fb, out, depth - 1, budget);
                                if (fb_res != .ok) return fb_res;
                            } else return .missing;
                        },
                    }
                    i = close + 1;
                }
                return .ok;
            }
        };

        var resolver: Resolver = .{
            .arena = arena,
            .parent = parent,
            .raw_own = &raw_own,
            .out = v,
            .states = &states,
            .limits = limits,
        };
        var it = raw_own.keyIterator();
        while (it.next()) |name_ptr| {
            var budget = limits.max_tokens;
            _ = try resolver.resolveName(name_ptr.*, limits.max_depth, &budget);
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

test "Batch D: custom property forward refs, invalid override, child cycle, nth-child overflow, and nesting caps" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Forward same-element reference and invalid override not leaking earlier declaration.
    const d1 = try parser.parseDeclarations(a, "--a: var(--b); --b: #123456; --c: blue; --c: var(--missing)", .{});
    var p1: [4]*const Declaration = undefined;
    for (d1, 0..) |*d, i| p1[i] = d;
    const v1 = try Variables.derive(a, null, &p1, .{});
    try testing.expectEqualStrings("123456", v1.get("--a").?[0].text);
    try testing.expect(v1.get("--c") == null);

    // 2. Child self-cycle becomes guaranteed-invalid instead of inheriting parent's value.
    const d2 = try parser.parseDeclarations(a, "--a: var(--a)", .{});
    var p2 = [_]*const Declaration{&d2[0]};
    const v2 = try Variables.derive(a, v1, &p2, .{});
    try testing.expect(v2.get("--a") == null);

    // 3. :nth-child extreme i32 bounds do not overflow.
    const nth1: sel.Nth = .{ .a = 2, .b = std.math.minInt(i32) };
    try testing.expect(!nth1.matches(1));
    const nth2: sel.Nth = .{ .a = -1, .b = std.math.minInt(i32) };
    try testing.expect(!nth2.matches(1));

    // 4. Deeply nested @media, :not(), and light-dark() hit limits cleanly without stack overflow.
    var nested_media: std.ArrayList(u8) = .empty;
    for (0..80) |_| try nested_media.appendSlice(a, "@media all { ");
    try nested_media.appendSlice(a, "rect { fill: red; }");
    for (0..80) |_| try nested_media.appendSlice(a, " }");
    try testing.expectError(error.LimitExceeded, parser.parseStylesheet(a, nested_media.items, .{}));

    var nested_not: std.ArrayList(u8) = .empty;
    for (0..80) |_| try nested_not.appendSlice(a, ":not(");
    try nested_not.appendSlice(a, "rect");
    for (0..80) |_| try nested_not.appendSlice(a, ")");
    const not_toks = try parser.parseValue(a, nested_not.items);
    var fail: sel.Failure = .{};
    try testing.expectError(error.InvalidSelector, sel.parseList(a, nested_not.items, not_toks, &fail));

    var nested_ld: std.ArrayList(u8) = .empty;
    for (0..50) |_| try nested_ld.appendSlice(a, "light-dark(");
    try nested_ld.appendSlice(a, "red");
    for (0..50) |_| try nested_ld.appendSlice(a, ", blue)");
    const ld_toks = try parser.parseValue(a, nested_ld.items);
    const vals = @import("values.zig");
    try testing.expect(vals.parseColor(ld_toks, .light) == null);

    // 5. Non-finite hsl() angle returns null rather than NaN.
    const hsl_toks = try parser.parseValue(a, "hsl(1e309deg 50% 50%)");
    try testing.expect(vals.parseColor(hsl_toks, .light) == null);
}
