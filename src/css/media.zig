//! Media queries (Media Queries Level 4 subset): media types, `not`/`only`, `and`,
//! `prefers-color-scheme`, width/height (min-, max- and range syntax), `orientation`.

const std = @import("std");
const tok = @import("tokenizer.zig");
const Token = tok.Token;

pub const ColorScheme = enum(u8) { light, dark };

/// What queries are evaluated against.
pub const Env = struct {
    color_scheme: ColorScheme = .light,
    /// Viewport size in CSS px.
    width: f32 = 300,
    height: f32 = 150,
};

pub const Feature = union(enum) {
    color_scheme: ColorScheme,
    /// `(prefers-color-scheme)` alone: true for any scheme.
    any_color_scheme,
    width: Range,
    height: Range,
    orientation_portrait: bool,
    /// Parsed but unknown: never matches (the query then fails, per spec).
    unknown,
};

pub const Range = struct {
    min: f32 = -std.math.inf(f32),
    max: f32 = std.math.inf(f32),
    min_inclusive: bool = true,
    max_inclusive: bool = true,
    fn contains(r: Range, v: f32) bool {
        const lo = if (r.min_inclusive) v >= r.min else v > r.min;
        const hi = if (r.max_inclusive) v <= r.max else v < r.max;
        return lo and hi;
    }
};

pub const Query = struct {
    negated: bool = false,
    /// false for `print` and unknown media types.
    media_type_matches: bool = true,
    features: []const Feature = &.{},

    pub fn matches(q: Query, env: Env) bool {
        var ok = q.media_type_matches;
        if (ok) for (q.features) |f| if (!featureMatches(f, env)) {
            ok = false;
            break;
        };
        return ok != q.negated;
    }
};

pub const QueryList = struct {
    queries: []const Query = &.{},
    /// Names of unknown features or types, for the diagnostic.
    unknown: []const []const u8 = &.{},

    /// An empty list matches everything.
    pub fn matches(l: QueryList, env: Env) bool {
        if (l.queries.len == 0) return true;
        for (l.queries) |q| if (q.matches(env)) return true;
        return false;
    }
};

fn featureMatches(f: Feature, env: Env) bool {
    return switch (f) {
        .color_scheme => |s| s == env.color_scheme,
        .any_color_scheme => true,
        .width => |r| r.contains(env.width),
        .height => |r| r.contains(env.height),
        .orientation_portrait => |p| (env.height >= env.width) == p,
        .unknown => false,
    };
}

/// Parses a media query list from an @media prelude. Malformed queries become "not all".
pub fn parse(arena: std.mem.Allocator, tokens: []const Token) error{OutOfMemory}!QueryList {
    var queries: std.ArrayList(Query) = .empty;
    var unknown: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= tokens.len) : (i += 1) {
        if (i == tokens.len or (tokens[i].kind == .comma and depthAt(tokens, i) == 0)) {
            const part = trim(tokens[start..i]);
            if (part.len > 0 or tokens.len > 0) {
                try queries.append(arena, parseQuery(arena, part, &unknown) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Invalid => .{ .media_type_matches = false }, // "not all"
                });
            }
            start = i + 1;
        }
    }
    return .{ .queries = queries.items, .unknown = unknown.items };
}

fn depthAt(tokens: []const Token, i: usize) usize {
    var d: usize = 0;
    for (tokens[0..i]) |t| switch (t.kind) {
        .lparen, .function => d += 1,
        .rparen => d -|= 1,
        else => {},
    };
    return d;
}

fn trim(t: []const Token) []const Token {
    var a: usize = 0;
    var b = t.len;
    while (a < b and t[a].kind == .whitespace) a += 1;
    while (b > a and t[b - 1].kind == .whitespace) b -= 1;
    return t[a..b];
}

fn parseQuery(arena: std.mem.Allocator, tokens: []const Token, unknown: *std.ArrayList([]const u8)) error{ OutOfMemory, Invalid }!Query {
    var q: Query = .{};
    var features: std.ArrayList(Feature) = .empty;
    var i: usize = 0;
    var expect_and = false;
    while (i < tokens.len) {
        const t = tokens[i];
        if (t.kind == .whitespace) {
            i += 1;
            continue;
        }
        if (t.kind == .ident) {
            if (t.isIdent("and")) {
                if (!expect_and) return error.Invalid;
                expect_and = false;
            } else if (expect_and) {
                return error.Invalid;
            } else if (t.isIdent("not") and i == firstNonWs(tokens)) {
                q.negated = true;
            } else if (t.isIdent("only") and i == firstNonWs(tokens)) {
                // no effect
            } else if (t.isIdent("all") or t.isIdent("screen")) {
                expect_and = true;
            } else if (t.isIdent("print")) {
                q.media_type_matches = false;
                expect_and = true;
            } else {
                try unknown.append(arena, t.text);
                q.media_type_matches = false;
                expect_and = true;
            }
            i += 1;
            continue;
        }
        if (t.kind == .lparen) {
            if (expect_and) return error.Invalid;
            const close = closeParen(tokens, i) orelse return error.Invalid;
            const f = try parseFeature(trim(tokens[i + 1 .. close]));
            if (f == .unknown) try unknown.append(arena, featureName(tokens[i + 1 .. close]));
            try features.append(arena, f);
            expect_and = true;
            i = close + 1;
            continue;
        }
        return error.Invalid;
    }
    q.features = features.items;
    return q;
}

fn firstNonWs(tokens: []const Token) usize {
    for (tokens, 0..) |t, i| if (t.kind != .whitespace) return i;
    return tokens.len;
}

fn closeParen(tokens: []const Token, open: usize) ?usize {
    var d: usize = 0;
    for (tokens[open..], open..) |t, i| switch (t.kind) {
        .lparen, .function => d += 1,
        .rparen => {
            d -= 1;
            if (d == 0) return i;
        },
        else => {},
    };
    return null;
}

fn featureName(t: []const Token) []const u8 {
    for (t) |x| if (x.kind == .ident) return x.text;
    return "?";
}

/// A length in px (media queries resolve em/rem against the initial 16px).
fn lengthPx(t: Token) ?f32 {
    const v: f32 = @floatCast(t.number);
    return switch (t.kind) {
        .number => if (v == 0) 0 else null,
        .dimension => if (std.ascii.eqlIgnoreCase(t.text, "px")) v else if (std.ascii.eqlIgnoreCase(t.text, "em") or std.ascii.eqlIgnoreCase(t.text, "rem")) v * 16 else if (std.ascii.eqlIgnoreCase(t.text, "pt")) v * 4.0 / 3.0 else if (std.ascii.eqlIgnoreCase(t.text, "in")) v * 96 else if (std.ascii.eqlIgnoreCase(t.text, "cm")) v * 96 / 2.54 else if (std.ascii.eqlIgnoreCase(t.text, "mm")) v * 96 / 25.4 else null,
        else => null,
    };
}

fn parseFeature(t: []const Token) error{Invalid}!Feature {
    var parts: [5]Token = undefined;
    var n: usize = 0;
    for (t) |x| {
        if (x.kind == .whitespace) continue;
        if (n == parts.len) return .unknown;
        parts[n] = x;
        n += 1;
    }
    if (n == 0 or parts[0].kind != .ident) {
        // Range syntax with the value first: (600px <= width)
        if (n == 3 and parts[2].kind == .ident) return rangeFeature(parts[2].text, parts[1], parts[0], true);
        if (n == 4 and parts[3].kind == .ident) return rangeFeatureTwo(parts[3].text, parts[1], parts[2], parts[0], true);
        return .unknown;
    }
    const name = parts[0].text;
    if (n == 1) {
        if (std.ascii.eqlIgnoreCase(name, "prefers-color-scheme")) return .any_color_scheme;
        return .unknown;
    }
    if (parts[1].kind == .colon and n == 3) {
        const v = parts[2];
        if (std.ascii.eqlIgnoreCase(name, "prefers-color-scheme")) {
            if (v.isIdent("dark")) return .{ .color_scheme = .dark };
            if (v.isIdent("light")) return .{ .color_scheme = .light };
            return .unknown;
        }
        if (std.ascii.eqlIgnoreCase(name, "orientation")) {
            if (v.isIdent("portrait")) return .{ .orientation_portrait = true };
            if (v.isIdent("landscape")) return .{ .orientation_portrait = false };
            return .unknown;
        }
        const px = lengthPx(v) orelse return .unknown;
        const Map = struct { n: []const u8, f: enum { w, h }, k: enum { eq, min, max } };
        for ([_]Map{
            .{ .n = "width", .f = .w, .k = .eq },       .{ .n = "min-width", .f = .w, .k = .min },
            .{ .n = "max-width", .f = .w, .k = .max },  .{ .n = "height", .f = .h, .k = .eq },
            .{ .n = "min-height", .f = .h, .k = .min }, .{ .n = "max-height", .f = .h, .k = .max },
        }) |m| if (std.ascii.eqlIgnoreCase(name, m.n)) {
            const r: Range = switch (m.k) {
                .eq => .{ .min = px, .max = px },
                .min => .{ .min = px },
                .max => .{ .max = px },
            };
            return if (m.f == .w) .{ .width = r } else .{ .height = r };
        };
        return .unknown;
    }
    // Range syntax: (width >= 600px)
    if (n >= 3) return rangeFeatureOps(name, parts[1..n]);
    return .unknown;
}

fn rangeFeatureOps(name: []const u8, rest: []const Token) Feature {
    // rest: op [=] value
    if (rest.len == 2) return rangeFeature(name, rest[0], rest[1], false);
    if (rest.len == 3) return rangeFeatureTwo(name, rest[0], rest[1], rest[2], false);
    return .unknown;
}

fn rangeFeatureTwo(name: []const u8, op1: Token, op2: Token, value: Token, reversed: bool) Feature {
    if (!op2.isDelim('=')) return .unknown;
    if (op1.isDelim('<')) return makeRange(name, if (reversed) .ge else .le, value);
    if (op1.isDelim('>')) return makeRange(name, if (reversed) .le else .ge, value);
    return .unknown;
}

fn rangeFeature(name: []const u8, op: Token, value: Token, reversed: bool) Feature {
    if (op.isDelim('<')) return makeRange(name, if (reversed) .gt else .lt, value);
    if (op.isDelim('>')) return makeRange(name, if (reversed) .lt else .gt, value);
    if (op.isDelim('=')) return makeRange(name, .eq, value);
    return .unknown;
}

fn makeRange(name: []const u8, op: enum { lt, le, gt, ge, eq }, value: Token) Feature {
    const px = lengthPx(value) orelse return .unknown;
    const r: Range = switch (op) {
        .lt => .{ .max = px, .max_inclusive = false },
        .le => .{ .max = px },
        .gt => .{ .min = px, .min_inclusive = false },
        .ge => .{ .min = px },
        .eq => .{ .min = px, .max = px },
    };
    if (std.ascii.eqlIgnoreCase(name, "width")) return .{ .width = r };
    if (std.ascii.eqlIgnoreCase(name, "height")) return .{ .height = r };
    return .unknown;
}

const testing = std.testing;

fn check(src: []const u8, env: Env) !bool {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const toks = try tok.tokenize(arena.allocator(), src, 1000);
    const l = try parse(arena.allocator(), toks);
    return l.matches(env);
}

test "media queries" {
    const dark: Env = .{ .color_scheme = .dark, .width = 800, .height = 600 };
    const light: Env = .{ .color_scheme = .light, .width = 400, .height = 600 };
    try testing.expect(try check("(prefers-color-scheme: dark)", dark));
    try testing.expect(!try check("(prefers-color-scheme: dark)", light));
    try testing.expect(try check("screen and (prefers-color-scheme: light)", light));
    try testing.expect(!try check("print", light));
    try testing.expect(try check("not print", light));
    try testing.expect(try check("(min-width: 600px)", dark));
    try testing.expect(!try check("(min-width: 600px)", light));
    try testing.expect(try check("(width >= 600px)", dark));
    try testing.expect(try check("(400px <= width)", light));
    try testing.expect(try check("(orientation: portrait)", light));
    try testing.expect(try check("print, (prefers-color-scheme: dark)", dark));
    try testing.expect(!try check("(unknown-feature: 1)", dark));
    try testing.expect(!try check("screen and and", dark));
    try testing.expect(try check("", dark));
}
