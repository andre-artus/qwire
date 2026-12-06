//! A host's stylesheet for the SVGs it shows: the page an SVG sits on, written as CSS.
//!
//!     :root {
//!         --accent: light-dark(#1b5e8a, #6cb6ff);
//!         --diagram-fill: light-dark(#dcebf6, #1f364d);
//!     }
//!     body { color: var(--ink, #1f262e); background-color: light-dark(#fbfaf7, #12161c); }
//!
//! `HostStyle.evaluate` runs such sheets through qwire's CSS engine for one colour scheme
//! (`@media (prefers-color-scheme)`, `light-dark()`, `var()` and the cascade all apply) and
//! returns what an SVG can use: the `:root` custom properties as host variables (an SVG reads
//! them with `var(--accent)`), the text colour (its `currentColor`) and the page background.
//! `theme()` turns the result into a `Theme` for `Document.build`.
//!
//! Only `:root`/`html` and `body` are looked at; other rules are ignored without a word, so
//! one stylesheet can also style a host's own page (mdview's `mdview.css`).

const std = @import("std");
const css = @import("css");
const diag = @import("diag");
const draw = @import("draw");
const style = @import("style.zig");

const Token = css.Token;
const Color = draw.Color;
const Theme = style.Theme;

pub const HostStyle = struct {
    arena: std.heap.ArenaAllocator,
    /// `:root` custom properties, serialized back to CSS text (`light-dark()` and other
    /// functions are kept as written, so the SVG resolves them for its own scheme).
    variables: []const Theme.Variable = &.{},
    /// `color` on `:root`/`html` or `body`: the SVG's `currentColor`.
    color: ?Color = null,
    /// `background-color` (or a plain-colour `background`) on `:root`/`html` or `body`.
    background: ?Color = null,
    /// `color-scheme: light` or `dark` on `:root`/`html` or `body`: the host should show the
    /// SVG in that scheme whatever the app's own. Null for `normal`, `light dark` or nothing.
    color_scheme: ?css.ColorScheme = null,
    /// Problems found, in source order of the sheets.
    issues: []const Issue = &.{},

    pub const Source = struct {
        /// For messages, e.g. "vecta.css".
        name: []const u8,
        bytes: []const u8,
    };

    pub const Issue = struct {
        /// Index into the `sources` given to `evaluate`.
        source: usize,
        kind: diag.Kind,
        location: diag.Location,
        message: []const u8,
    };

    /// Evaluates `sources` (lowest precedence first) for `scheme`. Never fails on bad CSS:
    /// what can't be used is reported in `issues` and skipped.
    pub fn evaluate(gpa: std.mem.Allocator, sources: []const Source, scheme: css.ColorScheme) error{OutOfMemory}!HostStyle {
        var self: HostStyle = .{ .arena = .init(gpa) };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();

        var issues: std.ArrayList(Issue) = .empty;
        var sheets: std.ArrayList(css.Stylesheet) = .empty;
        var sheet_source: std.ArrayList(usize) = .empty;
        for (sources, 0..) |src, i| {
            var d: diag.Diagnostics = .init(gpa);
            defer d.deinit();
            const bytes = try a.dupe(u8, src.bytes);
            const sheet = css.parseStylesheet(a, bytes, .{ .diagnostics = &d }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try issues.append(a, .{ .source = i, .kind = .limit, .location = .unknown, .message = "stylesheet too large" });
                    continue;
                },
            };
            for (d.items.items) |it| try issues.append(a, .{ .source = i, .kind = it.kind, .location = it.location, .message = try a.dupe(u8, it.message) });
            try sheets.append(a, sheet);
            try sheet_source.append(a, i);
        }
        if (sheets.items.len > 0) {
            const rules = try css.RuleSet.init(a, sheets.items, .{ .color_scheme = scheme, .width = 1200, .height = 900 });
            var ev: Eval = .{ .a = a, .gpa = gpa, .rules = &rules, .scheme = scheme, .out = &self, .issues = &issues, .source = if (sources.len > 0) sources.len - 1 else 0 };
            defer ev.scratch.deinit(gpa);
            try ev.run();
        }
        self.issues = issues.items;
        return self;
    }

    pub fn deinit(self: *HostStyle) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// A theme for `Document.build`: `scheme` (or the sheet's forced `color-scheme`), the
    /// sheet's colour or `default_color`, and the sheet's variables (borrowed from `self`).
    pub fn theme(self: *const HostStyle, scheme: css.ColorScheme, default_color: Color) Theme {
        return .{
            .color_scheme = self.color_scheme orelse scheme,
            .current_color = self.color orelse default_color,
            .variables = self.variables,
        };
    }
};

const Eval = struct {
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    rules: *const css.RuleSet,
    scheme: css.ColorScheme,
    out: *HostStyle,
    issues: *std.ArrayList(Issue),
    /// Declarations carry no sheet, so problems found while evaluating are put on the last.
    source: usize,
    scratch: std.ArrayList(css.cascade.Applied) = .empty,

    const Issue = HostStyle.Issue;

    fn run(ev: *Eval) error{OutOfMemory}!void {
        // :root custom properties, exported as host variables.
        const root_vars = try ev.customs(El.root, null);
        var vars: std.ArrayList(Theme.Variable) = .empty;
        var it = root_vars.map.iterator();
        while (it.next()) |kv| {
            const text = try serializeTokens(ev.a, kv.value_ptr.*);
            if (text.len > 0) try vars.append(ev.a, .{ .name = kv.key_ptr.*, .value = text });
        }
        std.mem.sort(Theme.Variable, vars.items, {}, struct {
            fn lt(_: void, x: Theme.Variable, y: Theme.Variable) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
        ev.out.variables = vars.items;

        // Properties, :root first, then body (which wins, as it is nearer the content).
        try ev.apply(El.root, root_vars);
        const body_vars = try ev.customs(El.body, root_vars);
        try ev.apply(El.body, body_vars);
    }

    fn customs(ev: *Eval, el: u32, parent: ?*const css.Variables) error{OutOfMemory}!*const css.Variables {
        try css.cascade.collect(ev.gpa, ev.rules, DocTree{}, el, &.{}, &ev.scratch);
        var decls: std.ArrayList(*const css.Declaration) = .empty;
        defer decls.deinit(ev.gpa);
        for (ev.scratch.items) |ap| if (ap.declaration.isCustom()) try decls.append(ev.gpa, ap.declaration);
        return css.Variables.derive(ev.a, parent, decls.items, .{});
    }

    fn apply(ev: *Eval, el: u32, vars: *const css.Variables) error{OutOfMemory}!void {
        try css.cascade.collect(ev.gpa, ev.rules, DocTree{}, el, &.{}, &ev.scratch);
        // Apply `color-scheme` first so `light-dark(...)` in `color`/`background` on the same element
        // (and subsequent `body` declarations) sees the declared scheme.
        for (ev.scratch.items) |ap| {
            const d = ap.declaration;
            if (!std.mem.eql(u8, d.name, "color-scheme")) continue;
            const toks = if (css.cascade.hasVar(d.value))
                (try css.cascade.substitute(ev.a, d.value, vars, .{})) orelse {
                    try ev.issue(.invalid_value, d.location, "unresolved var() in '{s}'", .{d.name});
                    continue;
                }
            else
                d.value;
            if (!validScheme(toks)) {
                try ev.issue(.invalid_value, d.location, "invalid value for 'color-scheme' (normal, light, dark or only)", .{});
                continue;
            }
            ev.out.color_scheme = parseScheme(toks);
        }
        const effective_scheme = ev.out.color_scheme orelse ev.scheme;
        for (ev.scratch.items) |ap| {
            const d = ap.declaration;
            if (d.isCustom()) continue;
            const known = std.mem.eql(u8, d.name, "color") or std.mem.eql(u8, d.name, "background-color") or
                std.mem.eql(u8, d.name, "background");
            if (!known) continue; // the host's own page properties: not ours to judge
            const toks = if (css.cascade.hasVar(d.value))
                (try css.cascade.substitute(ev.a, d.value, vars, .{})) orelse {
                    try ev.issue(.invalid_value, d.location, "unresolved var() in '{s}'", .{d.name});
                    continue;
                }
            else
                d.value;
            const c = parseColor(toks, effective_scheme, ev.out.color) orelse {
                try ev.issue(.invalid_value, d.location, "invalid colour for '{s}'", .{d.name});
                continue;
            };
            if (std.mem.eql(u8, d.name, "color")) ev.out.color = c else ev.out.background = c;
        }
    }

    fn issue(ev: *Eval, kind: diag.Kind, loc: diag.Location, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try ev.issues.append(ev.a, .{ .source = ev.source, .kind = kind, .location = loc, .message = try std.fmt.allocPrint(ev.a, fmt, args) });
    }
};

// ---------------------------------------------------------------- the host's tree

const El = struct {
    const root: u32 = 0;
    const body: u32 = 1;
};

/// A two-element document, html > body, for selector matching.
const DocTree = struct {
    pub fn localName(_: DocTree, el: u32) []const u8 {
        return if (el == El.root) "html" else "body";
    }
    pub fn id(_: DocTree, _: u32) ?[]const u8 {
        return null;
    }
    pub fn hasClass(_: DocTree, _: u32, _: []const u8) bool {
        return false;
    }
    pub fn attribute(_: DocTree, _: u32, _: []const u8) ?[]const u8 {
        return null;
    }
    pub fn parent(_: DocTree, el: u32) ?u32 {
        return if (el == El.root) null else El.root;
    }
    pub fn previousSibling(_: DocTree, _: u32) ?u32 {
        return null;
    }
    pub fn nextSibling(_: DocTree, _: u32) ?u32 {
        return null;
    }
    pub fn isEmpty(_: DocTree, _: u32) bool {
        return false;
    }
};

// ---------------------------------------------------------------- values

/// A colour; `currentColor` is the colour so far (black when there is none yet).
fn parseColor(toks: []const Token, scheme: css.ColorScheme, current: ?Color) ?Color {
    const col = css.values.parseColor(toks, scheme) orelse return null;
    return switch (col) {
        .rgba => |c| .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a },
        .current_color => current orelse Color.black,
    };
}

/// `normal`, or any of `light`, `dark` and `only`.
fn validScheme(toks: []const Token) bool {
    var any = false;
    for (toks) |t| {
        if (t.kind == .whitespace) continue;
        if (!(t.isIdent("normal") or t.isIdent("light") or t.isIdent("dark") or t.isIdent("only"))) return false;
        any = true;
    }
    return any;
}

fn parseScheme(toks: []const Token) ?css.ColorScheme {
    var light = false;
    var dark = false;
    for (toks) |t| {
        if (t.isIdent("light")) light = true;
        if (t.isIdent("dark")) dark = true;
    }
    if (light and !dark) return .light;
    if (dark and !light) return .dark;
    return null;
}

/// Writes tokens back as CSS text, for a host variable's value.
fn serializeTokens(a: std.mem.Allocator, toks: []const Token) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var buf: [64]u8 = undefined;
    // Escape quotes and backslashes inside string/url tokens and preserve url()/bracket/punctuation tokens.
    const appendQuoted = struct {
        fn f(alloc: std.mem.Allocator, dst: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
            try dst.append(alloc, '"');
            for (text) |ch| {
                if (ch == '"' or ch == '\\') try dst.append(alloc, '\\');
                try dst.append(alloc, ch);
            }
            try dst.append(alloc, '"');
        }
    }.f;
    for (toks) |t| switch (t.kind) {
        .whitespace => try out.append(a, ' '),
        .ident => try out.appendSlice(a, t.text),
        .hash => {
            try out.append(a, '#');
            try out.appendSlice(a, t.text);
        },
        .string => try appendQuoted(a, &out, t.text),
        .url => {
            try out.appendSlice(a, "url(");
            try appendQuoted(a, &out, t.text);
            try out.append(a, ')');
        },
        .number => try out.appendSlice(a, std.fmt.bufPrint(&buf, "{d}", .{t.number}) catch ""),
        .percentage => try out.appendSlice(a, std.fmt.bufPrint(&buf, "{d}%", .{t.number}) catch ""),
        .dimension => try out.appendSlice(a, std.fmt.bufPrint(&buf, "{d}{s}", .{ t.number, t.text }) catch ""),
        .function => {
            try out.appendSlice(a, t.text);
            try out.append(a, '(');
        },
        .comma => try out.append(a, ','),
        .colon => try out.append(a, ':'),
        .semicolon => try out.append(a, ';'),
        .lparen => try out.append(a, '('),
        .rparen => try out.append(a, ')'),
        .lbracket => try out.append(a, '['),
        .rbracket => try out.append(a, ']'),
        .lbrace => try out.append(a, '{'),
        .rbrace => try out.append(a, '}'),
        .delim => try out.appendSlice(a, t.text),
        else => {},
    };
    return std.mem.trim(u8, out.items, " \t");
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn variable(s: *const HostStyle, name: []const u8) ?[]const u8 {
    for (s.variables) |v| if (std.mem.eql(u8, v.name, name)) return v.value;
    return null;
}

fn expectColor(want: [3]u8, got: ?Color) !void {
    const c = got orelse return error.TestExpectedColor;
    try testing.expectApproxEqAbs(@as(f32, @floatFromInt(want[0])) / 255, c.r, 0.005);
    try testing.expectApproxEqAbs(@as(f32, @floatFromInt(want[1])) / 255, c.g, 0.005);
    try testing.expectApproxEqAbs(@as(f32, @floatFromInt(want[2])) / 255, c.b, 0.005);
}

const project_css =
    \\:root {
    \\    --accent: light-dark(#1b5e8a, #6cb6ff);
    \\    --ink: light-dark(#1f262e, #dce3ea);
    \\    --paper: light-dark(#fbfaf7, #12161c);
    \\    --diagram-fill: light-dark(#dcebf6, #1f364d);
    \\}
    \\@media (prefers-color-scheme: dark) { :root { --diagram-grid: #2b3644; } }
    \\@media (prefers-color-scheme: light) { :root { --diagram-grid: #d9e2ec; } }
    \\body {
    \\    font-family: Cambria, Georgia, serif;
    \\    max-width: 780px;
    \\    color: var(--ink);
    \\    background-color: var(--paper);
    \\}
    \\h1, h2 { color: var(--accent); }
;

test "variables, light-dark(), @media and body colours, in both schemes" {
    var light = try HostStyle.evaluate(testing.allocator, &.{.{ .name = "vecta.css", .bytes = project_css }}, .light);
    defer light.deinit();
    try testing.expectEqual(@as(usize, 0), light.issues.len);
    try testing.expectEqual(@as(usize, 5), light.variables.len);
    try testing.expectEqualStrings("light-dark(#1b5e8a, #6cb6ff)", variable(&light, "--accent").?);
    try testing.expectEqualStrings("#d9e2ec", variable(&light, "--diagram-grid").?);
    try expectColor(.{ 0x1f, 0x26, 0x2e }, light.color);
    try expectColor(.{ 0xfb, 0xfa, 0xf7 }, light.background);
    try testing.expectEqual(@as(?css.ColorScheme, null), light.color_scheme);

    var dark = try HostStyle.evaluate(testing.allocator, &.{.{ .name = "vecta.css", .bytes = project_css }}, .dark);
    defer dark.deinit();
    try testing.expectEqualStrings("#2b3644", variable(&dark, "--diagram-grid").?);
    try expectColor(.{ 0xdc, 0xe3, 0xea }, dark.color);
    try expectColor(.{ 0x12, 0x16, 0x1c }, dark.background);

    const t = dark.theme(.dark, Color.white);
    try testing.expectEqual(css.ColorScheme.dark, t.color_scheme);
    try testing.expectEqual(dark.variables.len, t.variables.len);
}

test "a later sheet overrides an earlier one" {
    const extra =
        \\:root { --accent: light-dark(#6d3b8e, #c89ef2); }
        \\:root { color-scheme: dark; }
    ;
    var s = try HostStyle.evaluate(testing.allocator, &.{
        .{ .name = "base.css", .bytes = project_css },
        .{ .name = "extra.css", .bytes = extra },
    }, .light);
    defer s.deinit();
    try testing.expectEqualStrings("light-dark(#6d3b8e, #c89ef2)", variable(&s, "--accent").?);
    try testing.expectEqual(@as(?css.ColorScheme, .dark), s.color_scheme);
    try testing.expectEqual(css.ColorScheme.dark, s.theme(.light, Color.black).color_scheme);
}

test "bad values are reported and skipped; other properties are ignored" {
    var s = try HostStyle.evaluate(testing.allocator, &.{.{ .name = "bad.css", .bytes = "body { color: var(--nope); background: notacolor; display: flex; color-scheme: sideways; }" }}, .light);
    defer s.deinit();
    try testing.expectEqual(@as(usize, 3), s.issues.len);
    try testing.expectEqual(@as(?css.ColorScheme, null), s.color_scheme);
    try testing.expectEqual(diag.Kind.invalid_value, s.issues[0].kind);
    try testing.expectEqual(@as(usize, 0), s.issues[0].source);
    try testing.expectEqual(@as(?Color, null), s.color);
    try testing.expectEqual(@as(?Color, null), s.background);
}

test "no sources: nothing set" {
    var s = try HostStyle.evaluate(testing.allocator, &.{}, .dark);
    defer s.deinit();
    try testing.expectEqual(@as(usize, 0), s.variables.len);
    try testing.expectEqual(Color.black, s.theme(.dark, Color.black).current_color);
}

test "Batch D: color-scheme applies to light-dark() on same element and serializeTokens preserves url/brackets/escapes" {
    const css_src =
        \\:root {
        \\  --img: url("a\"b\\c.png");
        \\  --arr: [foo: bar];
        \\  color: light-dark(#111111, #eeeeee);
        \\  color-scheme: dark;
        \\}
    ;
    var s = try HostStyle.evaluate(testing.allocator, &.{.{ .name = "t.css", .bytes = css_src }}, .light);
    defer s.deinit();
    try testing.expectEqual(@as(?css.ColorScheme, .dark), s.color_scheme);
    try testing.expect(s.color != null);
    try testing.expect(s.color.?.r > 0.9); // picked #eeeeee (dark branch) even though declared before color-scheme
    try testing.expectEqualStrings("url(\"a\\\"b\\\\c.png\")", variable(&s, "--img").?);
    try testing.expectEqualStrings("[foo: bar]", variable(&s, "--arr").?);
}
