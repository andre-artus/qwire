//! Recursive-descent LaTeX math parser producing an `ast.Node` tree.
//!
//! Strict fail-closed: unknown commands, unsupported environments, unbalanced braces or
//! delimiters, and limit violations record diagnostics (with line/column spans) and return
//! an error.

const std = @import("std");
const diag = @import("diag");
const lexer = @import("lexer.zig");
const macros = @import("macros.zig");
const sym = @import("symbols.zig");
const colors = @import("colors.zig");
const ast = @import("ast.zig");

const Token = lexer.Token;
const Node = ast.Node;

pub const Error = error{ OutOfMemory, SyntaxError, Unsupported, LimitExceeded };

pub const Limits = struct {
    max_length: usize = 64 * 1024,
    max_tokens: usize = 32 * 1024,
    max_expansions: usize = 1000,
    max_depth: usize = 64,
    max_nodes: usize = 16 * 1024,
    max_matrix_cells: usize = 4096,
};

pub const Options = struct {
    macros: ?*const macros.Macros = null,
    diagnostics: ?*diag.Diagnostics = null,
    ignore_print_only: bool = false,
    limits: Limits = .{},
};

pub fn parse(arena: std.mem.Allocator, source: []const u8, options: Options) Error!*const Node {
    const toks = try lexer.tokenize(arena, source, .{
        .max_length = options.limits.max_length,
        .max_tokens = options.limits.max_tokens,
        .diagnostics = options.diagnostics,
    });
    const exp = try macros.Expander.init(arena, toks, options.macros, .{
        .max_expansions = options.limits.max_expansions,
        .diagnostics = options.diagnostics,
    });
    var p: Parser = .{
        .arena = arena,
        .exp = exp,
        .opts = options,
    };
    const root = try p.parseTopLevel();
    const tail = try p.exp.peek(true);
    if (tail.kind != .eof) {
        diag.report(p.opts.diagnostics, .syntax, tail.loc, "unexpected '{s}'", .{tail.text});
        return error.SyntaxError;
    }
    return root;
}

const Stop = enum { eof, rbrace, rbrace_peek, endgroup, right, end_env, dollar, rparen_math, of_kw, over_kw };

const Parser = struct {
    arena: std.mem.Allocator,
    exp: macros.Expander,
    opts: Options,
    depth: usize = 0,
    nodes: usize = 0,
    font: sym.FontStyle = .normal,
    cd_min_w_em: f32 = 2.2,
    cd_min_h_em: f32 = 1.9,
    /// Formula-scoped custom colours defined via `\definecolor{name}{model}{spec}`.
    custom_colors: std.StringHashMapUnmanaged(ast.Color) = .empty,

    fn allocNode(self: *Parser, n: Node) Error!*const Node {
        self.nodes += 1;
        if (self.nodes > self.opts.limits.max_nodes) {
            diag.report(self.opts.diagnostics, .limit, self.exp.peekRaw().loc, "formula node limit ({d}) exceeded", .{self.opts.limits.max_nodes});
            return error.LimitExceeded;
        }
        const ptr = try self.arena.create(Node);
        ptr.* = n;
        return ptr;
    }

    fn enter(self: *Parser, loc: diag.Location) Error!void {
        self.depth += 1;
        if (self.depth > self.opts.limits.max_depth) {
            diag.report(self.opts.diagnostics, .limit, loc, "nesting depth limit ({d}) exceeded", .{self.opts.limits.max_depth});
            return error.LimitExceeded;
        }
    }

    fn leave(self: *Parser) void {
        self.depth -= 1;
    }

    /// Parses top-level content, supporting optional top-level `\\` / `\newline` line breaks.
    fn parseTopLevel(self: *Parser) Error!*const Node {
        var rows: std.ArrayList(ast.Row) = .empty;
        var has_breaks = false;
        while (true) {
            var tag_node: ?*const Node = null;
            var tag_starred = false;
            var suppress = false;
            const list = try self.parseList(.eof, true, &tag_node, &tag_starred, &suppress);
            const t = try self.exp.peek(true);
            if (t.isCmd("\\") or t.isCmd("newline") or t.isCmd("cr")) {
                has_breaks = true;
                _ = try self.exp.next(true);
                const extra = try self.parseRowBreakTail(t);
                const cell = try self.allocNode(list);
                const cells = try self.arena.dupe(*const Node, &.{cell});
                try rows.append(self.arena, .{
                    .cells = cells,
                    .extra_gap_em = extra,
                    .tag = tag_node,
                    .tag_starred = tag_starred,
                    .suppress_number = suppress,
                });
                if ((try self.exp.peek(true)).kind == .eof) break;
                continue;
            }
            if (has_breaks or tag_node != null) {
                const cell = try self.allocNode(list);
                const cells = try self.arena.dupe(*const Node, &.{cell});
                try rows.append(self.arena, .{
                    .cells = cells,
                    .tag = tag_node,
                    .tag_starred = tag_starred,
                    .suppress_number = suppress,
                });
                const cols = try self.arena.dupe(ast.ColSpec, &.{.{ .align_kind = .center }});
                return self.allocNode(.{ .array = .{
                    .kind = .gather,
                    .cols = cols,
                    .rows = rows.items,
                    .display_cells = true,
                } });
            }
            return self.allocNode(list);
        }
        const cols = try self.arena.dupe(ast.ColSpec, &.{.{ .align_kind = .center }});
        return self.allocNode(.{ .array = .{
            .kind = .gather,
            .cols = cols,
            .rows = rows.items,
            .display_cells = true,
        } });
    }

    /// Parses a sequence of atoms/scripts until `stop` (or infix `\over`/`\atop`/`\choose`, or
    /// row/col separators when inside an array/top-level).
    fn parseList(
        self: *Parser,
        stop: Stop,
        allow_row_break: bool,
        row_tag: ?*?*const Node,
        row_tag_starred: ?*bool,
        row_suppress: ?*bool,
    ) Error!Node {
        const saved_font = self.font;
        const saved_cd_w = self.cd_min_w_em;
        const saved_cd_h = self.cd_min_h_em;
        const had_colors = self.custom_colors.count() > 0;
        const saved_colors = if (had_colors) try self.custom_colors.clone(self.arena) else null;
        defer {
            self.font = saved_font;
            self.cd_min_w_em = saved_cd_w;
            self.cd_min_h_em = saved_cd_h;
            if (saved_colors) |sc| {
                self.custom_colors = sc;
            } else if (!had_colors) {
                self.custom_colors = .empty;
            }
        }

        var items: std.ArrayList(Node) = .empty;
        var infix: ?struct {
            rule_em: ?f32,
            left: u21,
            right: u21,
            num_items: []const Node,
            loc: diag.Location,
        } = null;

        while (true) {
            const t = try self.exp.peek(true);
            if (t.kind == .eof) {
                if (stop == .eof) break;
                const expected: []const u8 = switch (stop) {
                    .rbrace, .rbrace_peek => "'}'",
                    .endgroup => "\\endgroup",
                    .right => "\\right",
                    .end_env => "\\end",
                    .dollar => "'$'",
                    .rparen_math => "\\)",
                    .of_kw => "\\of",
                    .over_kw => "\\over",
                    .eof => unreachable,
                };
                diag.report(self.opts.diagnostics, .syntax, t.loc, "unexpected end of formula, expected {s}", .{expected});
                return error.SyntaxError;
            }
            if (stop == .rbrace and (t.kind == .rbrace or t.isCmd("egroup"))) {
                _ = try self.exp.next(true);
                break;
            }
            // `.rbrace_peek` stops at `}` without consuming it so callers like `\substack` can
            // distinguish an inner `\\` row break from an outer `\\` following `}`.
            if (stop == .rbrace_peek and (t.kind == .rbrace or t.isCmd("egroup"))) break;
            if (stop == .endgroup and t.isCmd("endgroup")) {
                _ = try self.exp.next(true);
                break;
            }
            if (stop == .of_kw and t.isCmd("of")) {
                _ = try self.exp.next(true);
                break;
            }
            if (stop == .over_kw and t.isCmd("over")) {
                _ = try self.exp.next(true);
                break;
            }
            if (stop == .right and (t.isCmd("right") or t.isCmd("middle"))) break;
            if (stop == .end_env and (t.isCmd("end") or t.kind == .amp or t.isCmd("\\") or t.isCmd("cr") or t.isCmd("hline") or t.isCmd("hdashline"))) break;
            if (stop == .dollar and t.isChar('$')) {
                _ = try self.exp.next(true);
                break;
            }
            if (stop == .rparen_math and t.isCmd(")")) {
                _ = try self.exp.next(true);
                break;
            }
            if (allow_row_break and (t.isCmd("\\") or t.isCmd("newline") or t.isCmd("cr"))) break;

            if (t.kind == .rbrace) {
                diag.report(self.opts.diagnostics, .syntax, t.loc, "unmatched '}}'", .{});
                return error.SyntaxError;
            }
            if (t.kind == .amp) {
                diag.report(self.opts.diagnostics, .syntax, t.loc, "unexpected '&' outside alignment environment", .{});
                return error.SyntaxError;
            }

            // Infix fraction commands split the current group.
            if (t.kind == .command and isInfixFrac(t.text)) {
                if (infix != null) {
                    diag.report(self.opts.diagnostics, .syntax, t.loc, "ambiguous second infix fraction '\\{s}' in same group", .{t.text});
                    return error.SyntaxError;
                }
                _ = try self.exp.next(true);
                var rule_em: ?f32 = null;
                var ld: u21 = 0;
                var rd: u21 = 0;
                if (std.mem.eql(u8, t.text, "over")) {
                    rule_em = null;
                } else if (std.mem.eql(u8, t.text, "atop")) {
                    rule_em = 0;
                } else if (std.mem.eql(u8, t.text, "choose")) {
                    rule_em = 0;
                    ld = '(';
                    rd = ')';
                } else if (std.mem.eql(u8, t.text, "brace")) {
                    rule_em = 0;
                    ld = '{';
                    rd = '}';
                } else if (std.mem.eql(u8, t.text, "brack")) {
                    rule_em = 0;
                    ld = '[';
                    rd = ']';
                } else if (std.mem.eql(u8, t.text, "above")) {
                    rule_em = try self.parseDimensionEm(t.loc);
                } else if (std.mem.eql(u8, t.text, "overwithdelims")) {
                    ld = try self.parseDelimiter(t.loc);
                    rd = try self.parseDelimiter(t.loc);
                    rule_em = null;
                } else if (std.mem.eql(u8, t.text, "atopwithdelims")) {
                    ld = try self.parseDelimiter(t.loc);
                    rd = try self.parseDelimiter(t.loc);
                    rule_em = 0;
                } else if (std.mem.eql(u8, t.text, "abovewithdelims")) {
                    ld = try self.parseDelimiter(t.loc);
                    rd = try self.parseDelimiter(t.loc);
                    rule_em = try self.parseDimensionEm(t.loc);
                }
                infix = .{
                    .rule_em = rule_em,
                    .left = ld,
                    .right = rd,
                    .num_items = try self.arena.dupe(Node, items.items),
                    .loc = t.loc,
                };
                items.clearRetainingCapacity();
                continue;
            }

            // Formula-scoped `\definecolor{name}{model}{spec}`
            if (t.isCmd("definecolor")) {
                _ = try self.exp.next(true);
                const cname = std.mem.trim(u8, try self.parseRawBraceString(t.loc), " \t\r\n");
                const model = std.mem.trim(u8, try self.parseRawBraceString(t.loc), " \t\r\n");
                const spec = std.mem.trim(u8, try self.parseRawBraceString(t.loc), " \t\r\n");
                const col: ast.Color = blk: {
                    if (std.ascii.eqlIgnoreCase(model, "named")) {
                        if (self.custom_colors.get(spec)) |existing| break :blk existing;
                    }
                    break :blk colors.parse(spec, model) orelse {
                        diag.report(self.opts.diagnostics, .invalid_value, t.loc, "invalid colour definition '{s}' (model '{s}')", .{ spec, model });
                        return error.SyntaxError;
                    };
                };
                try self.custom_colors.put(self.arena, cname, col);
                continue;
            }

            // Scoped `\color{...}` wraps the rest of the current group.
            if (t.isCmd("color")) {
                _ = try self.exp.next(true);
                // Enforce nesting depth limit so repeated `\color{red}\color{red}...` cannot overflow the stack.
                try self.enter(t.loc);
                defer self.leave();
                const col = try self.parseColorArg(t.loc);
                const rest = try self.parseList(stop, allow_row_break, row_tag, row_tag_starred, row_suppress);
                const wrapped = Node{ .color = .{ .color = col, .body = try self.allocNode(rest) } };
                try items.append(self.arena, wrapped);
                // parseList already consumed the closing delimiter if any (e.g. rbrace/dollar)!
                return self.finishList(items.items, infix);
            }

            // Old-style font switches (`\bf`, `\rm`, `\it`, `\sf`, `\tt`, `\cal`, `\Bbb`, `\frak`).
            if (t.kind == .command) {
                if (oldFontSwitch(t.text)) |fs| {
                    _ = try self.exp.next(true);
                    self.font = fs;
                    continue;
                }
                // Row tags and numbering directives.
                if (std.mem.eql(u8, t.text, "tag")) {
                    _ = try self.exp.next(true);
                    var starred = false;
                    if ((try self.exp.peek(true)).isChar('*')) {
                        _ = try self.exp.next(true);
                        starred = true;
                    }
                    const arg = try self.allocNode(try self.parseTextCommand(t.loc, .rm));
                    if (row_tag) |rt| rt.* = arg;
                    if (row_tag_starred) |rs| rs.* = starred;
                    continue;
                }
                if (std.mem.eql(u8, t.text, "notag") or std.mem.eql(u8, t.text, "nonumber")) {
                    _ = try self.exp.next(true);
                    if (row_suppress) |rs| rs.* = true;
                    continue;
                }
                // Print-only commands.
                if (sym.print_only.has(t.text)) {
                    _ = try self.exp.next(true);
                    if (!self.opts.ignore_print_only) {
                        diag.report(self.opts.diagnostics, .unsupported, t.loc, "print-only command '\\{s}' (set ignore_print_only to ignore)", .{t.text});
                        return error.Unsupported;
                    }
                    try self.skipPrintOnlyArgs(t.text, t.loc);
                    continue;
                }
                // Style switches affect the rest of the group.
                if (styleSwitch(t.text)) |st| {
                    _ = try self.exp.next(true);
                    try items.append(self.arena, .{ .style = st });
                    continue;
                }
                if (sizeSwitch(t.text)) |sc| {
                    _ = try self.exp.next(true);
                    try items.append(self.arena, .{ .size = sc });
                    continue;
                }
            }

            const node = try self.parseAtomWithScripts();
            try items.append(self.arena, node);
        }

        return self.finishList(items.items, infix);
    }

    fn finishList(self: *Parser, items: []const Node, infix: anytype) Error!Node {
        if (infix) |inf| {
            const num = try self.allocNode(.{ .group = .{ .items = inf.num_items } });
            const den = try self.allocNode(.{ .group = .{ .items = try self.arena.dupe(Node, items) } });
            return .{ .frac = .{
                .num = num,
                .den = den,
                .rule_thickness_em = inf.rule_em,
                .left_delim = inf.left,
                .right_delim = inf.right,
            } };
        }
        return .{ .group = .{ .items = try self.arena.dupe(Node, items) } };
    }

    fn parseAtomWithScripts(self: *Parser) Error!Node {
        const t0 = try self.exp.peek(true);
        // Leading `^`, `_`, or `'` with an implicit empty base (`{}`).
        const base: Node = if (t0.kind == .sup or t0.kind == .sub or t0.isChar('\''))
            .{ .group = .{ .items = &.{} } }
        else
            try self.parseNucleus();

        var sup_node: ?*const Node = null;
        var sub_node: ?*const Node = null;
        var limits_mode: ast.LimitsMode = .auto;
        var primes: usize = 0;

        while (true) {
            const t = try self.exp.peek(true);
            if (t.isCmd("limits")) {
                _ = try self.exp.next(true);
                limits_mode = .limits;
                continue;
            }
            if (t.isCmd("nolimits")) {
                _ = try self.exp.next(true);
                limits_mode = .nolimits;
                continue;
            }
            if (t.isChar('\'')) {
                _ = try self.exp.next(true);
                primes += 1;
                continue;
            }
            if (t.kind == .sup) {
                _ = try self.exp.next(true);
                if (sup_node != null) {
                    diag.report(self.opts.diagnostics, .syntax, t.loc, "double superscript '^'", .{});
                    return error.SyntaxError;
                }
                sup_node = try self.parseGroupOrAtom(false);
                continue;
            }
            if (t.kind == .sub) {
                _ = try self.exp.next(true);
                if (sub_node != null) {
                    diag.report(self.opts.diagnostics, .syntax, t.loc, "double subscript '_'", .{});
                    return error.SyntaxError;
                }
                sub_node = try self.parseGroupOrAtom(false);
                continue;
            }
            break;
        }

        if (primes > 0) {
            var sup_items: std.ArrayList(Node) = .empty;
            for (0..primes) |_| {
                try sup_items.append(self.arena, .{ .symbol = .{ .cp = 0x2032, .class = .ord, .upright = true } });
            }
            if (sup_node) |sn| try sup_items.append(self.arena, sn.*);
            sup_node = try self.allocNode(.{ .group = .{ .items = sup_items.items } });
        }

        if (sup_node != null or sub_node != null or limits_mode != .auto) {
            // If base is a group with a single element that shouldn't lose its script, keep it.
            return .{ .scripts = .{
                .base = try self.allocNode(base),
                .sup = sup_node,
                .sub = sub_node,
                .limits_mode = limits_mode,
            } };
        }
        return base;
    }

    /// Parses one argument: either `{ ... }` or a single nucleus/atom.
    fn parseGroupOrAtom(self: *Parser, text_mode_ok: bool) Error!*const Node {
        _ = text_mode_ok;
        const t = try self.exp.peek(true);
        if (t.kind == .eof) {
            diag.report(self.opts.diagnostics, .syntax, t.loc, "missing argument", .{});
            return error.SyntaxError;
        }
        if (t.kind == .lbrace) {
            _ = try self.exp.next(true);
            try self.enter(t.loc);
            defer self.leave();
            const inner = try self.parseList(.rbrace, false, null, null, null);
            return self.allocNode(inner);
        }
        const n = try self.parseNucleus();
        return self.allocNode(n);
    }

    fn parseNucleus(self: *Parser) Error!Node {
        const t = try self.exp.next(true);
        switch (t.kind) {
            .eof => {
                diag.report(self.opts.diagnostics, .syntax, t.loc, "unexpected end of formula", .{});
                return error.SyntaxError;
            },
            .rbrace => {
                diag.report(self.opts.diagnostics, .syntax, t.loc, "unmatched '}}'", .{});
                return error.SyntaxError;
            },
            .lbrace => {
                try self.enter(t.loc);
                defer self.leave();
                return self.parseList(.rbrace, false, null, null, null);
            },
            .tilde => return .{ .space = .{ .em = 0.25 } },
            .char => {
                const s = sym.classifyChar(t.cp);
                return .{ .symbol = .{
                    .cp = s.cp,
                    .class = s.class,
                    .limits = s.limits,
                    .font = self.font,
                    .upright = s.upright,
                } };
            },
            .command => return self.parseCommand(t),
            else => {
                diag.report(self.opts.diagnostics, .syntax, t.loc, "unexpected token '{s}'", .{t.text});
                return error.SyntaxError;
            },
        }
    }

    fn parseCommand(self: *Parser, cmd: Token) Error!Node {
        const name = cmd.text;
        try self.enter(cmd.loc);
        defer self.leave();

        // Fractions
        if (std.mem.eql(u8, name, "frac") or std.mem.eql(u8, name, "dfrac") or std.mem.eql(u8, name, "tfrac")) {
            const num = try self.parseGroupOrAtom(false);
            const den = try self.parseGroupOrAtom(false);
            const st: ?ast.MathStyle = if (name[0] == 'd') .display else if (name[0] == 't') .text else null;
            return .{ .frac = .{ .num = num, .den = den, .style_override = st } };
        }
        if (std.mem.eql(u8, name, "cfrac")) {
            var align_k: ast.ColAlign = .center;
            if (try self.tryOptionalRaw()) |opt| {
                const s = std.mem.trim(u8, opt, " \t");
                if (std.mem.eql(u8, s, "l")) align_k = .left else if (std.mem.eql(u8, s, "r")) align_k = .right;
            }
            const num = try self.parseGroupOrAtom(false);
            const den = try self.parseGroupOrAtom(false);
            return .{ .frac = .{ .num = num, .den = den, .style_override = .display, .num_align = align_k } };
        }
        if (std.mem.eql(u8, name, "binom") or std.mem.eql(u8, name, "dbinom") or std.mem.eql(u8, name, "tbinom")) {
            const num = try self.parseGroupOrAtom(false);
            const den = try self.parseGroupOrAtom(false);
            const st: ?ast.MathStyle = if (name[0] == 'd') .display else if (name[0] == 't') .text else null;
            return .{ .frac = .{ .num = num, .den = den, .rule_thickness_em = 0, .left_delim = '(', .right_delim = ')', .style_override = st } };
        }
        if (std.mem.eql(u8, name, "genfrac")) {
            const ld = try self.parseDelimArg(cmd.loc);
            const rd = try self.parseDelimArg(cmd.loc);
            const rule_str = try self.parseRawBraceString(cmd.loc);
            const rule_em: ?f32 = if (std.mem.trim(u8, rule_str, " \t").len == 0) null else parseDimStrEm(rule_str) orelse 0;
            const style_str = std.mem.trim(u8, try self.parseRawBraceString(cmd.loc), " \t");
            const st: ?ast.MathStyle = if (std.mem.eql(u8, style_str, "0")) .display else if (std.mem.eql(u8, style_str, "1")) .text else if (std.mem.eql(u8, style_str, "2")) .script else if (std.mem.eql(u8, style_str, "3")) .scriptscript else null;
            const num = try self.parseGroupOrAtom(false);
            const den = try self.parseGroupOrAtom(false);
            return .{ .frac = .{ .num = num, .den = den, .rule_thickness_em = rule_em, .left_delim = ld, .right_delim = rd, .style_override = st } };
        }

        // Radicals (`\sqrt` and plain TeX `\root <deg> \of <body>`)
        if (std.mem.eql(u8, name, "sqrt")) {
            var deg: ?*const Node = null;
            if ((try self.exp.peek(true)).isChar('[')) {
                _ = try self.exp.next(true);
                deg = try self.parseBracketMath(cmd.loc);
            }
            const body = try self.parseGroupOrAtom(false);
            return .{ .radical = .{ .body = body, .degree = deg } };
        }
        if (std.mem.eql(u8, name, "root")) {
            const deg = try self.allocNode(try self.parseList(.of_kw, false, null, null, null));
            const body = try self.parseGroupOrAtom(false);
            return .{ .radical = .{ .body = body, .degree = deg } };
        }

        // Delimited \left ... \middle ... \right
        if (std.mem.eql(u8, name, "left")) {
            const ld = try self.parseDelimiter(cmd.loc);
            var parts: std.ArrayList(ast.DelimItem) = .empty;
            while (true) {
                const sub = try self.parseList(.right, false, null, null, null);
                try parts.append(self.arena, .{ .node = sub });
                const end_tok = try self.exp.next(true);
                if (end_tok.isCmd("middle")) {
                    const md = try self.parseDelimiter(end_tok.loc);
                    try parts.append(self.arena, .{ .middle = md });
                    continue;
                }
                if (!end_tok.isCmd("right")) {
                    diag.report(self.opts.diagnostics, .syntax, cmd.loc, "unclosed \\left without matching \\right", .{});
                    return error.SyntaxError;
                }
                const rd = try self.parseDelimiter(end_tok.loc);
                return .{ .delimited = .{ .left = ld, .right = rd, .items = parts.items } };
            }
        }
        if (std.mem.eql(u8, name, "right") or std.mem.eql(u8, name, "middle")) {
            diag.report(self.opts.diagnostics, .syntax, cmd.loc, "\\{s} without matching \\left", .{name});
            return error.SyntaxError;
        }

        // Explicit delimiter sizing (\big, \bigl, \bigm, \bigr, \Big, \bigg, \Bigg...)
        if (sizedDelimInfo(name)) |info| {
            const cp = try self.parseDelimiter(cmd.loc);
            return .{ .sized_delim = .{ .cp = cp, .size = info.size, .class = info.class } };
        }

        // Accents (single-char & stretchy)
        if (sym.accents.get(name)) |acc| {
            const base = try self.parseGroupOrAtom(false);
            return .{ .accent = .{ .base = base, .cp = acc.cp, .stretchy = acc.stretchy, .below = acc.below } };
        }
        if (std.mem.eql(u8, name, "overline") or std.mem.eql(u8, name, "underline") or std.mem.eql(u8, name, "underbar")) {
            const base = try self.parseGroupOrAtom(false);
            return .{ .over_under_line = .{ .base = base, .over = name[0] == 'o' } };
        }
        if (std.mem.eql(u8, name, "overset") or std.mem.eql(u8, name, "stackrel")) {
            const over = try self.parseGroupOrAtom(false);
            const base = try self.parseGroupOrAtom(false);
            return .{ .over_under_set = .{ .base = base, .over = over } };
        }
        if (std.mem.eql(u8, name, "underset")) {
            const under = try self.parseGroupOrAtom(false);
            const base = try self.parseGroupOrAtom(false);
            return .{ .over_under_set = .{ .base = base, .under = under } };
        }
        // Plain TeX `\buildrel <top> \over <base>` and `\skew <n> <acc> <base>`
        if (std.mem.eql(u8, name, "buildrel")) {
            const over = try self.allocNode(try self.parseList(.over_kw, false, null, null, null));
            const base = try self.parseGroupOrAtom(false);
            return .{ .over_under_set = .{ .base = base, .over = over } };
        }
        if (std.mem.eql(u8, name, "skew")) {
            _ = try self.parseGroupOrAtom(false); // skew amount (in mu)
            const body = try self.parseGroupOrAtom(false);
            return body.*;
        }

        // Extensible arrows
        if (xarrowCodepoint(name)) |cp| {
            var below: ?*const Node = null;
            if ((try self.exp.peek(true)).isChar('[')) {
                _ = try self.exp.next(true);
                below = try self.parseBracketMath(cmd.loc);
            }
            const above = try self.parseGroupOrAtom(false);
            return .{ .xarrow = .{ .cp = cp, .above = above, .below = below } };
        }

        // Font commands
        if (fontCommandStyle(name)) |fs| {
            const saved = self.font;
            self.font = fs;
            defer self.font = saved;
            const body = try self.parseGroupOrAtom(false);
            return body.*;
        }

        // Text commands (`\text`, `\textbf`, `\textit`, `\textrm`, `\textsf`, `\texttt`, `\textnormal`, `\hbox`, `\mbox`)
        if (textCommandStyle(name)) |ts| {
            return self.parseTextCommand(cmd.loc, ts);
        }

        // `\operatorname` / `\operatorname*`
        if (std.mem.eql(u8, name, "operatorname")) {
            var lim = false;
            if ((try self.exp.peek(true)).isChar('*')) {
                _ = try self.exp.next(true);
                lim = true;
            }
            const saved = self.font;
            self.font = .rm;
            defer self.font = saved;
            const body = try self.parseGroupOrAtom(false);
            return .{ .group = .{
                .items = try self.arena.dupe(Node, &.{body.*}),
                .class = .op,
                .limits = lim,
            } };
        }

        // `\pmb{...}` (poor man's bold)
        if (std.mem.eql(u8, name, "pmb")) {
            const saved = self.font;
            self.font = .bfit;
            defer self.font = saved;
            const body = try self.parseGroupOrAtom(false);
            return body.*;
        }

        // `\phase{...}` (phasor angle notation: ∠ + overbar)
        if (std.mem.eql(u8, name, "phase")) {
            const body = try self.parseGroupOrAtom(false);
            const angle_sym: Node = .{ .symbol = .{ .cp = 0x2220, .class = .open, .upright = true } };
            const over: Node = .{ .over_under_line = .{ .base = body, .over = true } };
            return .{ .group = .{ .items = try self.arena.dupe(Node, &.{ angle_sym, over }) } };
        }

        // `braket` helpers (`\bra`, `\ket`, `\braket`, `\set`, `\Bra`, `\Ket`, `\Braket`, `\Set`)
        if (std.mem.eql(u8, name, "bra") or std.mem.eql(u8, name, "ket") or std.mem.eql(u8, name, "braket") or std.mem.eql(u8, name, "set") or
            std.mem.eql(u8, name, "Bra") or std.mem.eql(u8, name, "Ket") or std.mem.eql(u8, name, "Braket") or std.mem.eql(u8, name, "Set"))
        {
            const body = try self.parseGroupOrAtom(false);
            const is_ket = std.mem.eql(u8, name, "ket") or std.mem.eql(u8, name, "Ket");
            const is_bra = std.mem.eql(u8, name, "bra") or std.mem.eql(u8, name, "Bra");
            const is_set = std.mem.eql(u8, name, "set") or std.mem.eql(u8, name, "Set");
            const ld: u21 = if (is_ket) '|' else if (is_set) '{' else 0x27E8;
            const rd: u21 = if (is_bra) '|' else if (is_set) '}' else 0x27E9;
            // Split top-level `|` separators into stretchy `\middle|` delimiters.
            var ditems: std.ArrayList(ast.DelimItem) = .empty;
            if (body.* == .group) {
                var seg: std.ArrayList(Node) = .empty;
                for (body.group.items) |it| {
                    if (it == .symbol and it.symbol.cp == '|') {
                        try ditems.append(self.arena, .{ .node = .{ .group = .{ .items = try self.arena.dupe(Node, seg.items) } } });
                        seg.clearRetainingCapacity();
                        try ditems.append(self.arena, .{ .middle = '|' });
                    } else {
                        try seg.append(self.arena, it);
                    }
                }
                try ditems.append(self.arena, .{ .node = .{ .group = .{ .items = try self.arena.dupe(Node, seg.items) } } });
            } else {
                try ditems.append(self.arena, .{ .node = body.* });
            }
            return .{ .delimited = .{
                .left = ld,
                .right = rd,
                .items = ditems.items,
            } };
        }

        // `\bgroup` opens a group closed by `\egroup` or `}`.
        if (std.mem.eql(u8, name, "bgroup")) {
            return self.parseList(.rbrace, false, null, null, null);
        }
        // `\begingroup ... \endgroup` scopes both font/style and macro definitions.
        if (std.mem.eql(u8, name, "begingroup")) {
            try self.exp.pushScope();
            defer self.exp.popScope();
            return self.parseList(.endgroup, false, null, null, null);
        }

        // Plain TeX brace-delimited matrices & alignments (`\matrix{...}`, `\pmatrix{...}`,
        // `\eqalign{...}`, `\displaylines{...}`, `\eqalignno{...}`, `\leqalignno{...}`, `\bordermatrix{...}`)
        if (std.mem.eql(u8, name, "matrix") or std.mem.eql(u8, name, "pmatrix") or
            std.mem.eql(u8, name, "eqalign") or std.mem.eql(u8, name, "displaylines") or
            std.mem.eql(u8, name, "eqalignno") or std.mem.eql(u8, name, "leqalignno") or
            std.mem.eql(u8, name, "bordermatrix"))
        {
            return self.parsePlainTeXArray(cmd.loc, name);
        }

        // In-group `\\` (outside arrays and top-level) is ignored in TeX/KaTeX.
        if (std.mem.eql(u8, name, "\\") or std.mem.eql(u8, name, "newline")) {
            _ = try self.parseRowBreakTail(cmd);
            return .{ .group = .{ .items = &.{} } };
        }

        // `\reflectbox{text}` and `\mathreflectbox{math}`
        if (std.mem.eql(u8, name, "reflectbox")) {
            const body = try self.allocNode(try self.parseTextCommand(cmd.loc, .normal));
            return .{ .reflect = body };
        }
        if (std.mem.eql(u8, name, "mathreflectbox")) {
            const body = try self.parseGroupOrAtom(false);
            return .{ .reflect = body };
        }

        // KaTeX colour shorthands (`\blue{...}`, `\red{...}`, `\green{...}`, ...)
        if (colorShorthand(name)) |col| {
            const body = try self.parseGroupOrAtom(false);
            return .{ .color = .{ .color = col, .body = body } };
        }

        // `\substack`
        if (std.mem.eql(u8, name, "substack")) {
            const open = try self.exp.next(true);
            if (open.kind != .lbrace) {
                diag.report(self.opts.diagnostics, .syntax, open.loc, "\\substack requires '{{...}}'", .{});
                return error.SyntaxError;
            }
            return self.parseSubstack(cmd.loc);
        }

        // `\sideset{left}{right}{op}`
        if (std.mem.eql(u8, name, "sideset")) {
            const left = try self.parseGroupOrAtom(false);
            const right = try self.parseGroupOrAtom(false);
            const base = try self.parseGroupOrAtom(false);
            var lsub: ?*const Node = null;
            var lsup: ?*const Node = null;
            var rsub: ?*const Node = null;
            var rsup: ?*const Node = null;
            extractScripts(left, &lsub, &lsup);
            extractScripts(right, &rsub, &rsup);
            return .{ .sideset = .{ .left_sub = lsub, .left_sup = lsup, .right_sub = rsub, .right_sup = rsup, .base = base } };
        }

        // `\mathchoice{D}{T}{S}{SS}`
        if (std.mem.eql(u8, name, "mathchoice")) {
            const d = try self.parseGroupOrAtom(false);
            const t = try self.parseGroupOrAtom(false);
            const s = try self.parseGroupOrAtom(false);
            const ss = try self.parseGroupOrAtom(false);
            return .{ .mathchoice = .{ .display = d, .text = t, .script = s, .scriptscript = ss } };
        }

        // Atom class overrides
        if (classOverride(name)) |cls| {
            const body = try self.parseGroupOrAtom(false);
            return .{ .group = .{ .items = try self.arena.dupe(Node, &.{body.*}), .class = cls } };
        }

        // Spacing commands
        if (spaceCommand(name)) |sp| return .{ .space = sp };
        if (std.mem.eql(u8, name, "kern") or std.mem.eql(u8, name, "hskip")) {
            const em = try self.parseDimensionEm(cmd.loc);
            return .{ .space = .{ .em = em } };
        }
        if (std.mem.eql(u8, name, "mkern") or std.mem.eql(u8, name, "mskip")) {
            const mu = try self.parseMuDimension(cmd.loc);
            return .{ .space = .{ .mu = mu } };
        }
        if (std.mem.eql(u8, name, "mspace")) {
            const s = try self.parseRawBraceString(cmd.loc);
            const trimmed = std.mem.trim(u8, s, " \t");
            if (trimmed.len >= 2 and std.ascii.eqlIgnoreCase(trimmed[trimmed.len - 2 ..], "mu")) {
                const mu = std.fmt.parseFloat(f32, std.mem.trim(u8, trimmed[0 .. trimmed.len - 2], " \t")) catch {
                    diag.report(self.opts.diagnostics, .invalid_value, cmd.loc, "invalid mu length '{s}' in \\mspace", .{s});
                    return error.SyntaxError;
                };
                return .{ .space = .{ .mu = mu } };
            }
            const em = parseDimStrEm(s) orelse {
                diag.report(self.opts.diagnostics, .invalid_value, cmd.loc, "invalid length '{s}' in \\mspace", .{s});
                return error.SyntaxError;
            };
            return .{ .space = .{ .em = em } };
        }
        if (std.mem.eql(u8, name, "hspace")) {
            if ((try self.exp.peek(true)).isChar('*')) _ = try self.exp.next(true);
            const s = try self.parseRawBraceString(cmd.loc);
            const em = parseDimStrEm(s) orelse {
                diag.report(self.opts.diagnostics, .invalid_value, cmd.loc, "invalid length '{s}' in \\hspace", .{s});
                return error.SyntaxError;
            };
            return .{ .space = .{ .em = em } };
        }

        // Phantom / smash / lap / raisebox / vcenter / rule
        if (std.mem.eql(u8, name, "phantom") or std.mem.eql(u8, name, "hphantom") or std.mem.eql(u8, name, "vphantom")) {
            const body = try self.parseGroupOrAtom(false);
            return .{ .phantom = .{ .body = body, .horiz = name[0] != 'v', .vert = name[0] != 'h' } };
        }
        if (std.mem.eql(u8, name, "smash")) {
            var top = true;
            var bot = true;
            if (try self.tryOptionalRaw()) |opt| {
                const s = std.mem.trim(u8, opt, " \t");
                if (std.mem.eql(u8, s, "t")) bot = false else if (std.mem.eql(u8, s, "b")) top = false;
            }
            const body = try self.parseGroupOrAtom(false);
            return .{ .smash = .{ .body = body, .top = top, .bottom = bot } };
        }
        if (std.mem.eql(u8, name, "rlap") or std.mem.eql(u8, name, "mathrlap")) {
            return .{ .lap = .{ .body = try self.parseGroupOrAtom(false), .align_kind = .right } };
        }
        if (std.mem.eql(u8, name, "llap") or std.mem.eql(u8, name, "mathllap")) {
            return .{ .lap = .{ .body = try self.parseGroupOrAtom(false), .align_kind = .left } };
        }
        if (std.mem.eql(u8, name, "clap") or std.mem.eql(u8, name, "mathclap")) {
            return .{ .lap = .{ .body = try self.parseGroupOrAtom(false), .align_kind = .center } };
        }
        if (std.mem.eql(u8, name, "raisebox")) {
            const s = try self.parseRawBraceString(cmd.loc);
            const em = parseDimStrEm(s) orelse 0;
            // Optional [height][depth] ignored
            _ = try self.tryOptionalRaw();
            _ = try self.tryOptionalRaw();
            const body = try self.parseGroupOrAtom(false);
            return .{ .raisebox = .{ .shift_em = em, .body = body } };
        }
        if (std.mem.eql(u8, name, "raise") or std.mem.eql(u8, name, "lower")) {
            const em = try self.parseDimensionEm(cmd.loc);
            const body = try self.parseGroupOrAtom(false);
            return .{ .raisebox = .{ .shift_em = if (name[0] == 'l') -em else em, .body = body } };
        }
        if (std.mem.eql(u8, name, "moveleft") or std.mem.eql(u8, name, "moveright")) {
            const em = try self.parseDimensionEm(cmd.loc);
            const body = try self.parseGroupOrAtom(false);
            const sp: Node = .{ .space = .{ .em = if (name[4] == 'l') -em else em } };
            return .{ .group = .{ .items = try self.arena.dupe(Node, &.{ sp, body.* }) } };
        }
        if (std.mem.eql(u8, name, "vcenter")) {
            return .{ .vcenter = try self.parseGroupOrAtom(false) };
        }
        if (std.mem.eql(u8, name, "rule")) {
            var raise: f32 = 0;
            if (try self.tryOptionalRaw()) |opt| raise = parseDimStrEm(opt) orelse 0;
            const w_str = try self.parseRawBraceString(cmd.loc);
            const h_str = try self.parseRawBraceString(cmd.loc);
            return .{ .rule = .{
                .raise_em = raise,
                .width_em = parseDimStrEm(w_str) orelse 0,
                .height_em = parseDimStrEm(h_str) orelse 0,
            } };
        }

        // Colours, boxes, cancels, \not
        if (std.mem.eql(u8, name, "textcolor")) {
            const col = try self.parseColorArg(cmd.loc);
            const body = try self.parseGroupOrAtom(false);
            return .{ .color = .{ .color = col, .body = body } };
        }
        if (std.mem.eql(u8, name, "colorbox")) {
            const bg = try self.parseColorArg(cmd.loc);
            const body = try self.allocNode(try self.parseTextCommand(cmd.loc, .normal));
            return .{ .colorbox = .{ .bg = bg, .body = body } };
        }
        if (std.mem.eql(u8, name, "fcolorbox")) {
            const border = try self.parseColorArg(cmd.loc);
            const bg = try self.parseColorArg(cmd.loc);
            const body = try self.allocNode(try self.parseTextCommand(cmd.loc, .normal));
            return .{ .colorbox = .{ .bg = bg, .border = border, .body = body } };
        }
        if (std.mem.eql(u8, name, "boxed") or std.mem.eql(u8, name, "fbox") or std.mem.eql(u8, name, "angl")) {
            const is_fbox = std.mem.eql(u8, name, "fbox");
            const body = if (is_fbox)
                try self.allocNode(try self.parseTextCommand(cmd.loc, .normal))
            else
                try self.parseGroupOrAtom(false);
            const kind: ast.BoxKind = if (std.mem.eql(u8, name, "angl")) .angl else if (is_fbox) .fbox else .boxed;
            return .{ .boxed = .{ .body = body, .kind = kind } };
        }
        if (std.mem.eql(u8, name, "cancel") or std.mem.eql(u8, name, "bcancel") or std.mem.eql(u8, name, "xcancel") or std.mem.eql(u8, name, "sout")) {
            const body = try self.parseGroupOrAtom(false);
            const kind: ast.CancelKind = if (name[0] == 'b') .down else if (name[0] == 'x') .cross else if (name[0] == 's') .strike else .up;
            return .{ .cancel = .{ .body = body, .kind = kind } };
        }
        if (std.mem.eql(u8, name, "cancelto")) {
            const to_val = try self.parseGroupOrAtom(false);
            const body = try self.parseGroupOrAtom(false);
            return .{ .cancel = .{ .body = body, .kind = .up_arrow, .to = to_val } };
        }
        if (std.mem.eql(u8, name, "not")) {
            const next_node = try self.parseGroupOrAtom(false);
            if (next_node.* == .symbol) {
                if (negatedCodepoint(next_node.symbol.cp)) |neg_cp| {
                    var s = next_node.symbol;
                    s.cp = neg_cp;
                    return .{ .symbol = s };
                }
            }
            return .{ .not = next_node };
        }

        // Environments
        if (std.mem.eql(u8, name, "begin")) {
            return self.parseEnvironment(cmd.loc);
        }
        if (std.mem.eql(u8, name, "end")) {
            diag.report(self.opts.diagnostics, .syntax, cmd.loc, "\\end without matching \\begin", .{});
            return error.SyntaxError;
        }

        // Named operators (`\sin`, `\lim`, ...)
        if (sym.named_ops.get(name)) |op| {
            return .{ .op_name = .{ .text = op.text, .limits = op.limits, .font = if (self.font == .bf or self.font == .bfit) .bf else .rm } };
        }

        // Standard symbol table
        if (sym.symbols.get(name)) |s| {
            return .{ .symbol = .{
                .cp = s.cp,
                .class = s.class,
                .limits = s.limits,
                .font = self.font,
                .upright = s.upright,
            } };
        }

        // `\leftroot{n}` and `\uproot{n}` (amsmath radical degree nudges)
        if (std.mem.eql(u8, name, "leftroot") or std.mem.eql(u8, name, "uproot")) {
            _ = try self.parseRawBraceString(cmd.loc);
            return .{ .group = .{ .items = &.{} } };
        }

        // Inline line-breaking hints (`\allowbreak`, `\nobreak`)
        if (std.mem.eql(u8, name, "allowbreak")) return .{ .line_break = .allow };
        if (std.mem.eql(u8, name, "nobreak")) return .{ .line_break = .nobreak };

        // AMScd sizing parameters (`\minCDarrowwidth`, `\minCDarrowheight`)
        if (std.mem.eql(u8, name, "minCDarrowwidth")) {
            self.cd_min_w_em = @max(0.5, try self.parseDimensionEm(cmd.loc));
            return .{ .group = .{ .items = &.{} } };
        }
        if (std.mem.eql(u8, name, "minCDarrowheight")) {
            self.cd_min_h_em = @max(0.5, try self.parseDimensionEm(cmd.loc));
            return .{ .group = .{ .items = &.{} } };
        }

        // Empty/noop sizing helpers
        if (std.mem.eql(u8, name, "relax") or std.mem.eql(u8, name, "strut") or std.mem.eql(u8, name, "mathstrut")) {
            if (std.mem.eql(u8, name, "relax")) return .{ .group = .{ .items = &.{} } };
            return .{ .phantom = .{ .body = try self.allocNode(.{ .symbol = .{ .cp = '(', .class = .ord } }), .horiz = false, .vert = true } };
        }

        diag.report(self.opts.diagnostics, .unsupported, cmd.loc, "unknown or unsupported command '\\{s}'", .{name});
        return error.Unsupported;
    }

    // ------------------------------------------------------------ Environments

    fn parseEnvironment(self: *Parser, loc: diag.Location) Error!Node {
        const env_name = std.mem.trim(u8, try self.parseRawBraceString(loc), " \t");
        if (std.mem.eql(u8, env_name, "CD")) {
            return self.parseCD(loc);
        }
        var kind: ast.ArrayKind = .array;
        var ld: u21 = 0;
        var rd: u21 = 0;
        var script_size = false;
        var display_cells = false;
        var numbered = false;
        var cols: std.ArrayList(ast.ColSpec) = .empty;

        if (std.mem.eql(u8, env_name, "array") or std.mem.eql(u8, env_name, "subarray")) {
            kind = if (env_name[0] == 's') .subarray else .array;
            script_size = kind == .subarray;
            // Optional vertical position [t]/[b]/[c]
            _ = try self.tryOptionalRaw();
            const spec = try self.parseRawBraceString(loc);
            try parseColSpec(self.arena, spec, &cols, self.opts.diagnostics, loc);
        } else if (std.mem.eql(u8, env_name, "matrix") or std.mem.eql(u8, env_name, "matrix*")) {
            kind = .matrix;
            try self.parseOptionalMatrixAlign(env_name, &cols);
        } else if (std.mem.eql(u8, env_name, "pmatrix") or std.mem.eql(u8, env_name, "pmatrix*")) {
            kind = .matrix;
            ld = '(';
            rd = ')';
            try self.parseOptionalMatrixAlign(env_name, &cols);
        } else if (std.mem.eql(u8, env_name, "bmatrix") or std.mem.eql(u8, env_name, "bmatrix*")) {
            kind = .matrix;
            ld = '[';
            rd = ']';
            try self.parseOptionalMatrixAlign(env_name, &cols);
        } else if (std.mem.eql(u8, env_name, "Bmatrix") or std.mem.eql(u8, env_name, "Bmatrix*")) {
            kind = .matrix;
            ld = '{';
            rd = '}';
            try self.parseOptionalMatrixAlign(env_name, &cols);
        } else if (std.mem.eql(u8, env_name, "vmatrix") or std.mem.eql(u8, env_name, "vmatrix*")) {
            kind = .matrix;
            ld = '|';
            rd = '|';
            try self.parseOptionalMatrixAlign(env_name, &cols);
        } else if (std.mem.eql(u8, env_name, "Vmatrix") or std.mem.eql(u8, env_name, "Vmatrix*")) {
            kind = .matrix;
            ld = 0x2016;
            rd = 0x2016;
            try self.parseOptionalMatrixAlign(env_name, &cols);
        } else if (std.mem.eql(u8, env_name, "smallmatrix")) {
            kind = .smallmatrix;
            script_size = true;
        } else if (std.mem.eql(u8, env_name, "cases") or std.mem.eql(u8, env_name, "dcases")) {
            kind = .cases;
            ld = '{';
            display_cells = env_name[0] == 'd';
            try cols.appendSlice(self.arena, &.{ .{ .align_kind = .left }, .{ .align_kind = .left } });
        } else if (std.mem.eql(u8, env_name, "rcases") or std.mem.eql(u8, env_name, "drcases")) {
            kind = .rcases;
            rd = '}';
            display_cells = env_name[0] == 'd';
            try cols.appendSlice(self.arena, &.{ .{ .align_kind = .left }, .{ .align_kind = .left } });
        } else if (std.mem.eql(u8, env_name, "aligned")) {
            kind = .aligned;
            display_cells = true;
            _ = try self.tryOptionalRaw();
        } else if (std.mem.eql(u8, env_name, "align") or std.mem.eql(u8, env_name, "align*")) {
            kind = .@"align";
            display_cells = true;
            numbered = env_name[env_name.len - 1] != '*';
        } else if (std.mem.eql(u8, env_name, "alignedat") or std.mem.eql(u8, env_name, "alignat") or std.mem.eql(u8, env_name, "alignat*")) {
            kind = if (std.mem.eql(u8, env_name, "alignedat")) .aligned else .@"align";
            display_cells = true;
            numbered = std.mem.eql(u8, env_name, "alignat");
            _ = try self.tryOptionalRaw();
            _ = try self.parseRawBraceString(loc); // column pair count
        } else if (std.mem.eql(u8, env_name, "gather") or std.mem.eql(u8, env_name, "gather*") or std.mem.eql(u8, env_name, "gathered")) {
            kind = .gather;
            display_cells = true;
            numbered = std.mem.eql(u8, env_name, "gather");
            if (std.mem.eql(u8, env_name, "gathered")) _ = try self.tryOptionalRaw();
        } else if (std.mem.eql(u8, env_name, "equation") or std.mem.eql(u8, env_name, "equation*")) {
            kind = .gather;
            display_cells = true;
            numbered = env_name[env_name.len - 1] != '*';
        } else if (std.mem.eql(u8, env_name, "split")) {
            kind = .split;
            display_cells = true;
        } else if (std.mem.eql(u8, env_name, "multline") or std.mem.eql(u8, env_name, "multline*")) {
            kind = .multline;
            display_cells = true;
            numbered = env_name[env_name.len - 1] != '*';
        } else if (std.mem.eql(u8, env_name, "eqnarray") or std.mem.eql(u8, env_name, "eqnarray*")) {
            kind = .eqnarray;
            display_cells = true;
            numbered = env_name[env_name.len - 1] != '*';
            try cols.appendSlice(self.arena, &.{ .{ .align_kind = .right }, .{ .align_kind = .center }, .{ .align_kind = .left } });
        } else {
            diag.report(self.opts.diagnostics, .unsupported, loc, "unsupported environment '{s}'", .{env_name});
            return error.Unsupported;
        }

        var rows: std.ArrayList(ast.Row) = .empty;
        var total_cells: usize = 0;
        var pending_hline: ast.LineStyle = .none;

        while (true) {
            // Leading \hline / \hdashline before a row
            while (true) {
                const p = try self.exp.peek(true);
                if (p.isCmd("hline")) {
                    _ = try self.exp.next(true);
                    pending_hline = .solid;
                } else if (p.isCmd("hdashline")) {
                    _ = try self.exp.next(true);
                    pending_hline = .dashed;
                } else break;
            }

            const p0 = try self.exp.peek(true);
            if (p0.isCmd("end")) {
                if (pending_hline != .none and rows.items.len > 0) {
                    rows.items[rows.items.len - 1].hline_after = pending_hline;
                }
                break;
            }
            if (p0.isCmd("intertext") or p0.isCmd("shortintertext")) {
                _ = try self.exp.next(true);
                const tnode = try self.allocNode(try self.parseTextCommand(p0.loc, .normal));
                const tcells = try self.arena.dupe(*const Node, &.{tnode});
                try rows.append(self.arena, .{ .cells = tcells, .suppress_number = true });
                continue;
            }

            var cells: std.ArrayList(*const Node) = .empty;
            var r_tag: ?*const Node = null;
            var r_tag_star = false;
            var r_suppress = false;
            var extra_gap: f32 = 0;

            while (true) {
                total_cells += 1;
                if (total_cells > self.opts.limits.max_matrix_cells) {
                    diag.report(self.opts.diagnostics, .limit, loc, "matrix cell limit ({d}) exceeded", .{self.opts.limits.max_matrix_cells});
                    return error.LimitExceeded;
                }
                const cell = try self.parseList(.end_env, false, &r_tag, &r_tag_star, &r_suppress);
                try cells.append(self.arena, try self.allocNode(cell));

                const sep = try self.exp.peek(true);
                if (sep.kind == .amp) {
                    _ = try self.exp.next(true);
                    continue;
                }
                if (sep.isCmd("\\") or sep.isCmd("cr")) {
                    _ = try self.exp.next(true);
                    extra_gap = try self.parseRowBreakTail(sep);
                    break;
                }
                if (sep.isCmd("hline") or sep.isCmd("hdashline") or sep.isCmd("end")) break;
                diag.report(self.opts.diagnostics, .syntax, sep.loc, "unexpected '{s}' in environment '{s}'", .{ sep.text, env_name });
                return error.SyntaxError;
            }

            try rows.append(self.arena, .{
                .cells = cells.items,
                .extra_gap_em = extra_gap,
                .hline_before = pending_hline,
                .tag = r_tag,
                .tag_starred = r_tag_star,
                .suppress_number = r_suppress,
            });
            pending_hline = .none;
        }

        // Consume `\end{env_name}`
        const end_cmd = try self.exp.next(true);
        std.debug.assert(end_cmd.isCmd("end"));
        const close_name = std.mem.trim(u8, try self.parseRawBraceString(end_cmd.loc), " \t");
        if (!std.mem.eql(u8, close_name, env_name)) {
            diag.report(self.opts.diagnostics, .syntax, end_cmd.loc, "\\begin{{{s}}} closed by \\end{{{s}}}", .{ env_name, close_name });
            return error.SyntaxError;
        }

        // Drop a trailing empty row caused by a trailing `\\` right before `\end{...}` (standard AMS/KaTeX).
        if (rows.items.len > 1) {
            const last = rows.items[rows.items.len - 1];
            if (last.cells.len == 1 and last.tag == null and last.hline_before == .none and isEmptyNode(last.cells[0])) {
                _ = rows.pop();
            }
        }

        return .{ .array = .{
            .kind = kind,
            .cols = cols.items,
            .rows = rows.items,
            .left_delim = ld,
            .right_delim = rd,
            .script_size = script_size,
            .display_cells = display_cells,
            .numbered = numbered,
        } };
    }

    fn parseCD(self: *Parser, loc: diag.Location) Error!Node {
        var rows: std.ArrayList(ast.CdRow) = .empty;
        var total_cells: usize = 0;

        while (true) {
            const p0 = try self.exp.peek(true);
            if (p0.kind == .eof) {
                diag.report(self.opts.diagnostics, .syntax, loc, "unclosed \\begin{{CD}}", .{});
                return error.SyntaxError;
            }
            if (p0.isCmd("end")) break;

            var raw_cells: std.ArrayList(ast.CdCell) = .empty;
            var has_vert = false;
            var has_horiz_or_node = false;

            while (true) {
                const t = try self.exp.peek(true);
                if (t.kind == .eof or t.isCmd("end") or t.isCmd("\\") or t.isCmd("cr")) break;
                total_cells += 1;
                if (total_cells > self.opts.limits.max_matrix_cells) {
                    diag.report(self.opts.diagnostics, .limit, t.loc, "CD cell limit exceeded", .{});
                    return error.LimitExceeded;
                }
                if (t.isChar('@')) {
                    _ = try self.exp.next(true);
                    const d = try self.exp.next(false);
                    if (d.isChar('>') or d.isChar('<')) {
                        const kind: ast.CdArrowKind = if (d.cp == '>') .right else .left;
                        const first = try self.parseCdDelimArg(d.cp, d.loc);
                        const second = try self.parseCdDelimArg(d.cp, d.loc);
                        try raw_cells.append(self.arena, .{ .arrow = .{ .kind = kind, .first = first, .second = second } });
                        has_horiz_or_node = true;
                    } else if (d.isChar('V') or d.isChar('A')) {
                        const kind: ast.CdArrowKind = if (d.cp == 'V') .down else .up;
                        const first = try self.parseCdDelimArg(d.cp, d.loc);
                        const second = try self.parseCdDelimArg(d.cp, d.loc);
                        try raw_cells.append(self.arena, .{ .arrow = .{ .kind = kind, .first = first, .second = second } });
                        has_vert = true;
                    } else if (d.isChar('=')) {
                        try raw_cells.append(self.arena, .{ .arrow = .{ .kind = .horiz_eq } });
                        has_horiz_or_node = true;
                    } else if (d.isChar('|') or d.isCmd("vert")) {
                        try raw_cells.append(self.arena, .{ .arrow = .{ .kind = .vert_eq } });
                        has_vert = true;
                    } else if (d.isChar('.')) {
                        try raw_cells.append(self.arena, .{ .arrow = .{ .kind = .empty } });
                    } else {
                        diag.report(self.opts.diagnostics, .syntax, d.loc, "invalid CD arrow '@{s}'", .{d.text});
                        return error.SyntaxError;
                    }
                } else {
                    const node = try self.parseCdNodeCell();
                    try raw_cells.append(self.arena, .{ .node = try self.allocNode(node) });
                    has_horiz_or_node = true;
                }
            }

            const sep = try self.exp.peek(true);
            if (sep.isCmd("\\") or sep.isCmd("cr")) {
                _ = try self.exp.next(true);
                _ = try self.parseRowBreakTail(sep);
            }

            if (raw_cells.items.len == 0) {
                if ((try self.exp.peek(true)).isCmd("end")) break;
                continue;
            }

            // Normalize cell columns so vertices & vertical arrows sit on even columns (0, 2, 4, ...)
            // and horizontal arrows sit on odd columns (1, 3, 5, ...).
            const is_vert_row = has_vert or (!has_horiz_or_node and (rows.items.len % 2 == 1));
            var grid_cells: std.ArrayList(ast.CdCell) = .empty;
            if (is_vert_row) {
                for (raw_cells.items, 0..) |cell, ci| {
                    if (ci > 0) try grid_cells.append(self.arena, .{ .arrow = .{ .kind = .empty } });
                    try grid_cells.append(self.arena, cell);
                }
            } else {
                for (raw_cells.items) |cell| {
                    switch (cell) {
                        .node => {
                            if (grid_cells.items.len % 2 == 1) {
                                try grid_cells.append(self.arena, .{ .arrow = .{ .kind = .empty } });
                            }
                            try grid_cells.append(self.arena, cell);
                        },
                        .arrow => {
                            if (grid_cells.items.len % 2 == 0) {
                                try grid_cells.append(self.arena, .{ .node = try self.allocNode(.{ .group = .{ .items = &.{} } }) });
                            }
                            try grid_cells.append(self.arena, cell);
                        },
                    }
                }
            }
            try rows.append(self.arena, .{ .cells = grid_cells.items, .is_vert = is_vert_row });
        }

        const end_cmd = try self.exp.next(true);
        std.debug.assert(end_cmd.isCmd("end"));
        const close_name = std.mem.trim(u8, try self.parseRawBraceString(end_cmd.loc), " \t");
        if (!std.mem.eql(u8, close_name, "CD")) {
            diag.report(self.opts.diagnostics, .syntax, end_cmd.loc, "\\begin{{CD}} closed by \\end{{{s}}}", .{close_name});
            return error.SyntaxError;
        }
        return .{ .cd = .{
            .rows = rows.items,
            .min_arrow_w_em = self.cd_min_w_em,
            .min_arrow_h_em = self.cd_min_h_em,
        } };
    }

    fn parseCdDelimArg(self: *Parser, delim: u21, loc: diag.Location) Error!?*const Node {
        var toks: std.ArrayList(Token) = .empty;
        var depth: usize = 0;
        while (true) {
            const t = self.exp.popRaw();
            if (t.kind == .eof) {
                diag.report(self.opts.diagnostics, .syntax, loc, "unterminated CD arrow label", .{});
                return error.SyntaxError;
            }
            if (t.kind == .lbrace) {
                depth += 1;
            } else if (t.kind == .rbrace) {
                depth -|= 1;
            } else if (depth == 0 and t.isChar(delim)) {
                break;
            }
            try toks.append(self.arena, t);
        }
        // Check if label is empty (whitespace only).
        var non_space = false;
        for (toks.items) |tk| if (tk.kind != .space) {
            non_space = true;
            break;
        };
        if (!non_space) return null;

        try self.enter(loc);
        defer self.leave();
        try toks.append(self.arena, .{ .kind = .eof, .loc = loc });
        var sub_exp = try macros.Expander.init(self.arena, toks.items, self.opts.macros, .{
            .diagnostics = self.opts.diagnostics,
            .max_expansions = self.exp.max_expansions,
            .max_stack = self.exp.max_stack,
        });
        // Share the parent macro expansion counter so `\xrightarrow[...]` cannot bypass `max_expansions`.
        sub_exp.expansions = self.exp.expansions;
        sub_exp.locals = try self.exp.locals.clone(self.arena);
        var sub_p: Parser = .{
            .arena = self.arena,
            .exp = sub_exp,
            .opts = self.opts,
            .depth = self.depth,
            .nodes = self.nodes,
            .font = self.font,
            .custom_colors = self.custom_colors,
        };
        const res = try sub_p.parseList(.eof, false, null, null, null);
        self.nodes = sub_p.nodes;
        self.exp.expansions = sub_p.exp.expansions;
        return self.allocNode(res);
    }

    fn parseCdNodeCell(self: *Parser) Error!Node {
        const saved_font = self.font;
        defer self.font = saved_font;
        var items: std.ArrayList(Node) = .empty;
        while (true) {
            const t = try self.exp.peek(true);
            if (t.kind == .eof or t.isChar('@') or t.isCmd("\\") or t.isCmd("cr") or t.isCmd("end")) break;
            if (t.kind == .command) {
                if (oldFontSwitch(t.text)) |fs| {
                    _ = try self.exp.next(true);
                    self.font = fs;
                    continue;
                }
                if (styleSwitch(t.text)) |st| {
                    _ = try self.exp.next(true);
                    try items.append(self.arena, .{ .style = st });
                    continue;
                }
                if (sizeSwitch(t.text)) |sc| {
                    _ = try self.exp.next(true);
                    try items.append(self.arena, .{ .size = sc });
                    continue;
                }
            }
            const node = try self.parseAtomWithScripts();
            try items.append(self.arena, node);
        }
        return .{ .group = .{ .items = try self.arena.dupe(Node, items.items) } };
    }

    fn parsePlainTeXArray(self: *Parser, loc: diag.Location, name: []const u8) Error!Node {
        var ld: u21 = 0;
        var rd: u21 = 0;
        var kind: ast.ArrayKind = .matrix;
        var display_cells = false;
        if (std.mem.eql(u8, name, "pmatrix")) {
            ld = '(';
            rd = ')';
        } else if (std.mem.eql(u8, name, "bordermatrix")) {
            ld = '(';
            rd = ')';
            if (try self.tryOptionalRaw()) |opt| {
                const s = std.mem.trim(u8, opt, " \t{}");
                if (s.len >= 2) {
                    ld = sym.delimiterCodepoint(s[0..1]) orelse '(';
                    rd = sym.delimiterCodepoint(s[1..2]) orelse ')';
                }
            }
        } else if (std.mem.eql(u8, name, "eqalign") or std.mem.eql(u8, name, "eqalignno") or std.mem.eql(u8, name, "leqalignno")) {
            kind = .aligned;
            display_cells = true;
        } else if (std.mem.eql(u8, name, "displaylines")) {
            kind = .gather;
            display_cells = true;
        }

        const open = try self.exp.next(true);
        if (open.kind != .lbrace) {
            diag.report(self.opts.diagnostics, .syntax, open.loc, "\\{s} requires '{{...}}'", .{name});
            return error.SyntaxError;
        }

        // Collect inner brace tokens cleanly, then parse rows delimited by `&` and `\\`/`\cr`.
        var rows: std.ArrayList(ast.Row) = .empty;
        var total_cells: usize = 0;
        while (true) {
            const p0 = try self.exp.peek(true);
            if (p0.kind == .rbrace or p0.isCmd("egroup")) {
                _ = try self.exp.next(true);
                break;
            }
            var cells: std.ArrayList(*const Node) = .empty;
            var extra_gap: f32 = 0;
            while (true) {
                total_cells += 1;
                if (total_cells > self.opts.limits.max_matrix_cells) {
                    diag.report(self.opts.diagnostics, .limit, loc, "matrix cell limit ({d}) exceeded", .{self.opts.limits.max_matrix_cells});
                    return error.LimitExceeded;
                }
                const cell = try self.parsePlainArrayCell();
                try cells.append(self.arena, try self.allocNode(cell));
                const sep = try self.exp.peek(true);
                if (sep.kind == .amp) {
                    _ = try self.exp.next(true);
                    continue;
                }
                if (sep.isCmd("\\") or sep.isCmd("cr")) {
                    _ = try self.exp.next(true);
                    extra_gap = try self.parseRowBreakTail(sep);
                    break;
                }
                if (sep.kind == .rbrace or sep.isCmd("egroup")) break;
                diag.report(self.opts.diagnostics, .syntax, sep.loc, "unexpected '{s}' in \\{s}", .{ sep.text, name });
                return error.SyntaxError;
            }
            try rows.append(self.arena, .{ .cells = cells.items, .extra_gap_em = extra_gap });
        }
        if (rows.items.len > 1) {
            const last = rows.items[rows.items.len - 1];
            if (last.cells.len == 1 and isEmptyNode(last.cells[0])) _ = rows.pop();
        }
        return .{ .array = .{
            .kind = kind,
            .cols = &.{},
            .rows = rows.items,
            .left_delim = ld,
            .right_delim = rd,
            .display_cells = display_cells,
        } };
    }

    fn parsePlainArrayCell(self: *Parser) Error!Node {
        const saved_font = self.font;
        const saved_cd_w = self.cd_min_w_em;
        const saved_cd_h = self.cd_min_h_em;
        const had_colors = self.custom_colors.count() > 0;
        const saved_colors = if (had_colors) try self.custom_colors.clone(self.arena) else null;
        defer {
            self.font = saved_font;
            self.cd_min_w_em = saved_cd_w;
            self.cd_min_h_em = saved_cd_h;
            if (saved_colors) |sc| {
                self.custom_colors = sc;
            } else if (!had_colors) {
                self.custom_colors = .empty;
            }
        }
        var items: std.ArrayList(Node) = .empty;
        while (true) {
            const t = try self.exp.peek(true);
            if (t.kind == .eof or t.kind == .rbrace or t.isCmd("egroup") or t.kind == .amp or t.isCmd("\\") or t.isCmd("cr")) break;
            if (t.kind == .command) {
                if (oldFontSwitch(t.text)) |fs| {
                    _ = try self.exp.next(true);
                    self.font = fs;
                    continue;
                }
                if (styleSwitch(t.text)) |st| {
                    _ = try self.exp.next(true);
                    try items.append(self.arena, .{ .style = st });
                    continue;
                }
                if (sizeSwitch(t.text)) |sc| {
                    _ = try self.exp.next(true);
                    try items.append(self.arena, .{ .size = sc });
                    continue;
                }
            }
            const node = try self.parseAtomWithScripts();
            try items.append(self.arena, node);
        }
        return .{ .group = .{ .items = try self.arena.dupe(Node, items.items) } };
    }

    fn parseSubstack(self: *Parser, loc: diag.Location) Error!Node {
        var rows: std.ArrayList(ast.Row) = .empty;
        while (true) {
            // Stop without consuming `}` so a `\\` outside `\substack{...}` is never mistaken for an inner row break.
            const cell = try self.parseList(.rbrace_peek, true, null, null, null);
            const t = try self.exp.peek(true);
            if (t.isCmd("\\") or t.isCmd("cr")) {
                _ = try self.exp.next(true);
                const extra = try self.parseRowBreakTail(t);
                const cells = try self.arena.dupe(*const Node, &.{try self.allocNode(cell)});
                try rows.append(self.arena, .{ .cells = cells, .extra_gap_em = extra });
                continue;
            }
            if (t.kind == .rbrace or t.isCmd("egroup")) _ = try self.exp.next(true);
            const cells = try self.arena.dupe(*const Node, &.{try self.allocNode(cell)});
            try rows.append(self.arena, .{ .cells = cells });
            break;
        }
        _ = loc;
        const cols = try self.arena.dupe(ast.ColSpec, &.{.{ .align_kind = .center }});
        return .{ .array = .{
            .kind = .subarray,
            .cols = cols,
            .rows = rows.items,
            .script_size = true,
        } };
    }

    fn parseOptionalMatrixAlign(self: *Parser, env_name: []const u8, cols: *std.ArrayList(ast.ColSpec)) Error!void {
        if (env_name[env_name.len - 1] != '*') return;
        if (try self.tryOptionalRaw()) |opt| {
            const s = std.mem.trim(u8, opt, " \t");
            const ak: ast.ColAlign = if (std.mem.eql(u8, s, "l")) .left else if (std.mem.eql(u8, s, "r")) .right else .center;
            for (0..16) |_| try cols.append(self.arena, .{ .align_kind = ak });
        }
    }

    fn parseRowBreakTail(self: *Parser, break_tok: Token) Error!f32 {
        if (break_tok.isCmd("\\")) {
            if ((try self.exp.peek(true)).isChar('*')) {
                _ = try self.exp.next(true);
                if (!self.opts.ignore_print_only) {
                    diag.report(self.opts.diagnostics, .unsupported, break_tok.loc, "print-only '\\\\*' (set ignore_print_only to ignore)", .{});
                    return error.Unsupported;
                }
            }
            if (try self.tryOptionalRaw()) |opt| {
                return parseDimStrEm(opt) orelse 0;
            }
        }
        return 0;
    }

    // ------------------------------------------------------------ Text mode

    fn parseTextCommand(self: *Parser, loc: diag.Location, style: ast.TextStyle) Error!Node {
        const t = try self.exp.peek(true);
        if (t.kind != .lbrace) {
            // Single-token argument (e.g. \text a)
            const tok = try self.exp.next(true);
            const items = try self.arena.dupe(ast.TextItem, &.{.{ .utf8 = tok.text }});
            return .{ .text = .{ .items = items, .style = style } };
        }
        _ = try self.exp.next(true);
        const items = try self.parseTextGroup(loc, style == .tt);
        return .{ .text = .{ .items = items, .style = style } };
    }

    fn parseTextGroup(self: *Parser, open_loc: diag.Location, literal_dashes: bool) Error![]const ast.TextItem {
        // Enforce nesting depth limit so deeply nested `\text{{{...}}}` / `\textbf{\textbf{...}}` cannot overflow the stack.
        try self.enter(open_loc);
        defer self.leave();
        var items: std.ArrayList(ast.TextItem) = .empty;
        var buf: std.ArrayList(u8) = .empty;
        var cur_style: ?ast.TextStyle = null;
        var cur_color: ?ast.Color = null;

        const flush = struct {
            fn f(a: std.mem.Allocator, out: *std.ArrayList(ast.TextItem), b: *std.ArrayList(u8)) !void {
                if (b.items.len == 0) return;
                try out.append(a, .{ .utf8 = try a.dupe(u8, b.items) });
                b.clearRetainingCapacity();
            }
        }.f;

        while (true) {
            const t = try self.exp.next(false);
            if (t.kind == .eof) {
                diag.report(self.opts.diagnostics, .syntax, open_loc, "unclosed '{{' in \\text", .{});
                return error.SyntaxError;
            }
            if (t.kind == .rbrace) break;
            if (t.kind == .lbrace) {
                try flush(self.arena, &items, &buf);
                const sub = try self.parseTextGroup(t.loc, literal_dashes or cur_style == .tt);
                try items.appendSlice(self.arena, sub);
                continue;
            }
            if (t.kind == .space) {
                try buf.append(self.arena, ' ');
                continue;
            }
            if (t.kind == .tilde) {
                try buf.appendSlice(self.arena, "\u{00A0}");
                continue;
            }
            if (t.isChar('$')) {
                try flush(self.arena, &items, &buf);
                const m = try self.parseList(.dollar, false, null, null, null);
                try items.append(self.arena, .{ .math = try self.allocNode(m) });
                continue;
            }
            if (t.kind == .char) {
                const lit = literal_dashes or cur_style == .tt;
                if (!lit and t.cp == '-') {
                    if ((try self.exp.peek(false)).isChar('-')) {
                        _ = try self.exp.next(false);
                        if ((try self.exp.peek(false)).isChar('-')) {
                            _ = try self.exp.next(false);
                            try buf.appendSlice(self.arena, "\u{2014}"); // em dash
                        } else {
                            try buf.appendSlice(self.arena, "\u{2013}"); // en dash
                        }
                        continue;
                    }
                } else if (!lit and t.cp == '`') {
                    if ((try self.exp.peek(false)).isChar('`')) {
                        _ = try self.exp.next(false);
                        try buf.appendSlice(self.arena, "\u{201C}");
                    } else try buf.appendSlice(self.arena, "\u{2018}");
                    continue;
                } else if (!lit and t.cp == '\'') {
                    if ((try self.exp.peek(false)).isChar('\'')) {
                        _ = try self.exp.next(false);
                        try buf.appendSlice(self.arena, "\u{201D}");
                    } else try buf.appendSlice(self.arena, "\u{2019}");
                    continue;
                }
                try buf.appendSlice(self.arena, t.text);
                continue;
            }
            if (t.kind == .command) {
                if (std.mem.eql(u8, t.text, "(")) {
                    try flush(self.arena, &items, &buf);
                    const m = try self.parseList(.rparen_math, false, null, null, null);
                    try items.append(self.arena, .{ .math = try self.allocNode(m) });
                    continue;
                }
                if (textCommandStyle(t.text)) |ts| {
                    try flush(self.arena, &items, &buf);
                    const sub = try self.parseTextCommand(t.loc, ts);
                    try items.append(self.arena, .{ .styled = .{ .style = ts, .items = sub.text.items } });
                    continue;
                }
                if (textStyleSwitch(t.text)) |ts| {
                    try flush(self.arena, &items, &buf);
                    cur_style = ts;
                    continue;
                }
                if (std.mem.eql(u8, t.text, "textcolor")) {
                    try flush(self.arena, &items, &buf);
                    const col = try self.parseColorArg(t.loc);
                    const sub = try self.parseTextCommand(t.loc, .normal);
                    try items.append(self.arena, .{ .colored = .{ .color = col, .items = sub.text.items } });
                    continue;
                }
                if (std.mem.eql(u8, t.text, "color")) {
                    try flush(self.arena, &items, &buf);
                    cur_color = try self.parseColorArg(t.loc);
                    continue;
                }
                if (std.mem.eql(u8, t.text, "underline") or std.mem.eql(u8, t.text, "overline")) {
                    try flush(self.arena, &items, &buf);
                    const sub = try self.parseTextCommand(t.loc, .normal);
                    const ol = try self.allocNode(.{ .over_under_line = .{ .base = try self.allocNode(sub), .over = t.text[0] == 'o' } });
                    try items.append(self.arena, .{ .math = ol });
                    continue;
                }
                if (std.mem.eql(u8, t.text, "sout") or std.mem.eql(u8, t.text, "cancel") or std.mem.eql(u8, t.text, "bcancel") or std.mem.eql(u8, t.text, "xcancel")) {
                    try flush(self.arena, &items, &buf);
                    const sub = try self.parseTextCommand(t.loc, .normal);
                    const kind: ast.CancelKind = if (t.text[0] == 'b') .down else if (t.text[0] == 'x') .cross else if (t.text[0] == 's') .strike else .up;
                    const cn = try self.allocNode(.{ .cancel = .{ .body = try self.allocNode(sub), .kind = kind } });
                    try items.append(self.arena, .{ .math = cn });
                    continue;
                }
                if (std.mem.eql(u8, t.text, "phantom") or std.mem.eql(u8, t.text, "hphantom") or std.mem.eql(u8, t.text, "vphantom")) {
                    try flush(self.arena, &items, &buf);
                    const sub = try self.parseTextCommand(t.loc, .normal);
                    const ph = try self.allocNode(.{ .phantom = .{ .body = try self.allocNode(sub), .horiz = t.text[0] != 'v', .vert = t.text[0] != 'h' } });
                    try items.append(self.arena, .{ .math = ph });
                    continue;
                }
                if (sizeSwitch(t.text) != null) {
                    continue;
                }
                if (std.mem.eql(u8, t.text, "mathrm")) {
                    try flush(self.arena, &items, &buf);
                    const sub = try self.parseGroupOrAtom(false);
                    try items.append(self.arena, .{ .math = sub });
                    continue;
                }
                if (textAccentMark(t.text)) |comb_utf8| {
                    const base = try self.readTextAccentBase(t.loc);
                    try buf.appendSlice(self.arena, base);
                    try buf.appendSlice(self.arena, comb_utf8);
                    continue;
                }
                if (textEscape(t.text)) |esc| {
                    try buf.appendSlice(self.arena, esc);
                    continue;
                }
                if (spaceCommand(t.text)) |sp| {
                    try flush(self.arena, &items, &buf);
                    try items.append(self.arena, .{ .space = sp.em + sp.mu / 18.0 });
                    continue;
                }
                if (std.mem.eql(u8, t.text, "\\")) {
                    try buf.append(self.arena, ' ');
                    continue;
                }
                diag.report(self.opts.diagnostics, .unsupported, t.loc, "unsupported command '\\{s}' in \\text", .{t.text});
                return error.Unsupported;
            }
            try buf.appendSlice(self.arena, t.text);
        }

        try flush(self.arena, &items, &buf);
        var res = items.items;
        if (cur_style) |cs| {
            res = try self.arena.dupe(ast.TextItem, &.{.{ .styled = .{ .style = cs, .items = res } }});
        }
        if (cur_color) |cc| {
            res = try self.arena.dupe(ast.TextItem, &.{.{ .colored = .{ .color = cc, .items = res } }});
        }
        return res;
    }

    fn readTextAccentBase(self: *Parser, loc: diag.Location) Error![]const u8 {
        const t = try self.exp.next(true);
        if (t.kind == .lbrace) {
            const inner = try self.parseTextGroup(t.loc, true);
            if (inner.len > 0 and inner[0] == .utf8) return inner[0].utf8;
            return " ";
        }
        if (t.kind == .command) {
            if (std.mem.eql(u8, t.text, "i")) return "\u{0131}";
            if (std.mem.eql(u8, t.text, "j")) return "\u{0237}";
            if (textEscape(t.text)) |e| return e;
            diag.report(self.opts.diagnostics, .unsupported, loc, "unsupported accent base '\\{s}'", .{t.text});
            return error.Unsupported;
        }
        return t.text;
    }

    // ------------------------------------------------------------ Argument helpers

    fn parseBracketMath(self: *Parser, loc: diag.Location) Error!*const Node {
        var toks: std.ArrayList(Token) = .empty;
        var depth: usize = 0;
        while (true) {
            const t = self.exp.popRaw();
            if (t.kind == .eof) {
                diag.report(self.opts.diagnostics, .syntax, loc, "unclosed '['", .{});
                return error.SyntaxError;
            }
            if (t.kind == .lbrace) depth += 1 else if (t.kind == .rbrace) depth -|= 1;
            if (depth == 0 and t.isChar(']')) break;
            try toks.append(self.arena, t);
        }
        try self.enter(loc);
        defer self.leave();
        try toks.append(self.arena, .{ .kind = .eof, .loc = loc });
        var sub_exp = try macros.Expander.init(self.arena, toks.items, self.opts.macros, .{
            .diagnostics = self.opts.diagnostics,
            .max_expansions = self.exp.max_expansions,
            .max_stack = self.exp.max_stack,
        });
        // Share the parent macro expansion counter so `\sqrt[...]` cannot bypass `max_expansions`.
        sub_exp.expansions = self.exp.expansions;
        sub_exp.locals = try self.exp.locals.clone(self.arena);
        var sub_p: Parser = .{
            .arena = self.arena,
            .exp = sub_exp,
            .opts = self.opts,
            .depth = self.depth,
            .nodes = self.nodes,
            .font = self.font,
        };
        const res = try sub_p.parseList(.eof, false, null, null, null);
        self.nodes = sub_p.nodes;
        self.exp.expansions = sub_p.exp.expansions;
        return self.allocNode(res);
    }

    fn tryOptionalRaw(self: *Parser) Error!?[]const u8 {
        if (!(try self.exp.peek(true)).isChar('[')) return null;
        _ = try self.exp.next(true);
        var buf: std.ArrayList(u8) = .empty;
        var depth: usize = 0;
        while (true) {
            const t = self.exp.popRaw();
            if (t.kind == .eof) return error.SyntaxError;
            if (t.kind == .lbrace) depth += 1 else if (t.kind == .rbrace) depth -|= 1;
            if (depth == 0 and t.isChar(']')) break;
            if (t.kind == .command) try buf.append(self.arena, '\\');
            try buf.appendSlice(self.arena, t.text);
        }
        return buf.items;
    }

    fn parseRawBraceString(self: *Parser, loc: diag.Location) Error![]const u8 {
        const toks = try self.exp.readBraceGroup();
        _ = loc;
        var buf: std.ArrayList(u8) = .empty;
        for (toks) |t| {
            if (t.kind == .command) try buf.append(self.arena, '\\');
            try buf.appendSlice(self.arena, t.text);
        }
        return buf.items;
    }

    fn parseColorArg(self: *Parser, loc: diag.Location) Error!ast.Color {
        const model = try self.tryOptionalRaw();
        const s = try self.parseRawBraceString(loc);
        if (model == null) {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (self.custom_colors.get(trimmed)) |c| return c;
        }
        return colors.parse(s, model) orelse {
            diag.report(self.opts.diagnostics, .invalid_value, loc, "unknown colour '{s}'", .{s});
            return error.SyntaxError;
        };
    }

    fn parseDelimiter(self: *Parser, loc: diag.Location) Error!u21 {
        const t = try self.exp.next(true);
        if (t.kind == .char or t.kind == .command) {
            // Pass `t.kind == .command` so `\|` resolves to U+2016 double bar `‖` rather than single `|`.
            if (sym.delimiterTokenCodepoint(t.kind == .command, t.text)) |cp| return cp;
        }
        diag.report(self.opts.diagnostics, .syntax, loc, "expected delimiter, got '{s}'", .{t.text});
        return error.SyntaxError;
    }

    fn parseDelimArg(self: *Parser, loc: diag.Location) Error!u21 {
        const t = try self.exp.peek(true);
        if (t.kind == .lbrace) {
            const toks = try self.exp.readBraceGroup();
            for (toks) |x| {
                if (x.kind == .space) continue;
                if (sym.delimiterTokenCodepoint(x.kind == .command, x.text)) |cp| return cp;
                diag.report(self.opts.diagnostics, .syntax, x.loc, "invalid delimiter '{s}'", .{x.text});
                return error.SyntaxError;
            }
            return 0;
        }
        return self.parseDelimiter(loc);
    }

    fn parseDimensionEm(self: *Parser, loc: diag.Location) Error!f32 {
        const s = try self.readBareDimension(loc);
        return parseDimStrEm(s) orelse {
            diag.report(self.opts.diagnostics, .invalid_value, loc, "invalid dimension '{s}'", .{s});
            return error.SyntaxError;
        };
    }

    fn parseMuDimension(self: *Parser, loc: diag.Location) Error!f32 {
        const s = try self.readBareDimension(loc);
        const trimmed = std.mem.trim(u8, s, " \t");
        if (trimmed.len >= 2 and std.ascii.eqlIgnoreCase(trimmed[trimmed.len - 2 ..], "mu")) {
            const v = std.fmt.parseFloat(f32, std.mem.trim(u8, trimmed[0 .. trimmed.len - 2], " \t")) catch {
                diag.report(self.opts.diagnostics, .invalid_value, loc, "invalid mu dimension '{s}'", .{s});
                return error.SyntaxError;
            };
            if (!std.math.isFinite(v)) {
                diag.report(self.opts.diagnostics, .invalid_value, loc, "non-finite mu dimension '{s}'", .{s});
                return error.SyntaxError;
            }
            return v;
        }
        if (parseDimStrEm(trimmed)) |em| return em * 18.0;
        diag.report(self.opts.diagnostics, .invalid_value, loc, "invalid mu dimension '{s}'", .{s});
        return error.SyntaxError;
    }

    fn readBareDimension(self: *Parser, loc: diag.Location) Error![]const u8 {
        _ = loc;
        self.exp.skipSpaces();
        if (self.exp.peekRaw().kind == .lbrace) return self.parseRawBraceString(self.exp.peekRaw().loc);
        var buf: std.ArrayList(u8) = .empty;
        // Optional sign
        while (true) {
            const p = self.exp.peekRaw();
            if (p.isChar('+') or p.isChar('-')) {
                _ = self.exp.popRaw();
                try buf.appendSlice(self.arena, p.text);
            } else break;
        }
        // Digits and decimal point
        while (true) {
            const p = self.exp.peekRaw();
            if (p.kind == .char and ((p.cp >= '0' and p.cp <= '9') or p.cp == '.')) {
                _ = self.exp.popRaw();
                try buf.appendSlice(self.arena, p.text);
            } else break;
        }
        self.exp.skipSpaces();
        // Two-letter unit
        for (0..2) |_| {
            const p = self.exp.peekRaw();
            if (p.kind == .char and std.ascii.isAlphabetic(@intCast(@min(p.cp, 127)))) {
                _ = self.exp.popRaw();
                try buf.appendSlice(self.arena, p.text);
            } else break;
        }
        return buf.items;
    }

    fn skipPrintOnlyArgs(self: *Parser, name: []const u8, loc: diag.Location) Error!void {
        if (std.mem.eql(u8, name, "label")) {
            if ((try self.exp.peek(true)).kind == .lbrace) _ = try self.parseRawBraceString(loc);
            return;
        }
        _ = try self.tryOptionalRaw();
    }
};

// ------------------------------------------------------------ Static helper tables

fn colorShorthand(name: []const u8) ?ast.Color {
    const names = [_][]const u8{
        "blue",   "red",    "green",   "yellow", "cyan",   "magenta", "white", "black",
        "gray",   "grey",   "purple",  "orange", "pink",   "brown",   "teal",  "violet",
        "maroon", "olive",  "navy",    "lime",   "aqua",   "fuchsia", "silver",
    };
    for (names) |n| if (std.mem.eql(u8, name, n)) return colors.parse(n, null);
    return null;
}

fn isEmptyNode(n: *const Node) bool {
    return switch (n.*) {
        .group => |g| g.items.len == 0,
        else => false,
    };
}

fn extractScripts(n: *const Node, sub_out: *?*const Node, sup_out: *?*const Node) void {
    switch (n.*) {
        .scripts => |sc| {
            if (sc.sub) |s| sub_out.* = s;
            if (sc.sup) |s| sup_out.* = s;
        },
        .group => |g| {
            for (g.items) |*item| extractScripts(item, sub_out, sup_out);
        },
        else => {},
    }
}

fn isInfixFrac(name: []const u8) bool {
    return std.mem.eql(u8, name, "over") or
        std.mem.eql(u8, name, "atop") or
        std.mem.eql(u8, name, "choose") or
        std.mem.eql(u8, name, "brace") or
        std.mem.eql(u8, name, "brack") or
        std.mem.eql(u8, name, "above") or
        std.mem.eql(u8, name, "overwithdelims") or
        std.mem.eql(u8, name, "atopwithdelims") or
        std.mem.eql(u8, name, "abovewithdelims");
}

fn styleSwitch(name: []const u8) ?ast.MathStyle {
    if (std.mem.eql(u8, name, "displaystyle")) return .display;
    if (std.mem.eql(u8, name, "textstyle")) return .text;
    if (std.mem.eql(u8, name, "scriptstyle")) return .script;
    if (std.mem.eql(u8, name, "scriptscriptstyle")) return .scriptscript;
    return null;
}

fn sizeSwitch(name: []const u8) ?f32 {
    const map = std.StaticStringMap(f32).initComptime(.{
        .{ "tiny", 0.5 },
        .{ "scriptsize", 0.7 },
        .{ "footnotesize", 0.8 },
        .{ "small", 0.9 },
        .{ "normalsize", 1.0 },
        .{ "large", 1.2 },
        .{ "Large", 1.44 },
        .{ "LARGE", 1.728 },
        .{ "huge", 2.074 },
        .{ "Huge", 2.488 },
    });
    return map.get(name);
}

fn oldFontSwitch(name: []const u8) ?sym.FontStyle {
    const map = std.StaticStringMap(sym.FontStyle).initComptime(.{
        .{ "rm", .rm },
        .{ "bf", .bf },
        .{ "it", .it },
        .{ "sf", .sf },
        .{ "tt", .tt },
        .{ "cal", .cal },
        .{ "Bbb", .bb },
        .{ "frak", .frak },
        .{ "scr", .scr },
        .{ "oldstyle", .rm },
    });
    return map.get(name);
}

fn fontCommandStyle(name: []const u8) ?sym.FontStyle {
    const map = std.StaticStringMap(sym.FontStyle).initComptime(.{
        .{ "mathnormal", .normal },
        .{ "mathrm", .rm },
        .{ "mathbf", .bf },
        .{ "mathit", .it },
        .{ "mathsf", .sf },
        .{ "mathtt", .tt },
        .{ "mathbb", .bb },
        .{ "mathcal", .cal },
        .{ "mathfrak", .frak },
        .{ "mathscr", .scr },
        .{ "boldsymbol", .bfit },
        .{ "bm", .bfit },
        .{ "mathbfit", .bfit },
        .{ "mathsfbf", .sfbf },
        .{ "mathsfit", .sfit },
        .{ "mathsfbfit", .sfbfit },
    });
    return map.get(name);
}

fn textCommandStyle(name: []const u8) ?ast.TextStyle {
    const map = std.StaticStringMap(ast.TextStyle).initComptime(.{
        .{ "text", .normal },
        .{ "textrm", .rm },
        .{ "textnormal", .rm },
        .{ "textup", .rm },
        .{ "textmd", .rm },
        .{ "textbf", .bf },
        .{ "textit", .it },
        .{ "textsf", .sf },
        .{ "texttt", .tt },
        .{ "hbox", .normal },
        .{ "mbox", .normal },
    });
    return map.get(name);
}

fn textStyleSwitch(name: []const u8) ?ast.TextStyle {
    if (std.mem.eql(u8, name, "rm") or std.mem.eql(u8, name, "upshape") or std.mem.eql(u8, name, "normalfont")) return .rm;
    if (std.mem.eql(u8, name, "bf") or std.mem.eql(u8, name, "bfseries")) return .bf;
    if (std.mem.eql(u8, name, "it") or std.mem.eql(u8, name, "itshape") or std.mem.eql(u8, name, "em")) return .it;
    if (std.mem.eql(u8, name, "sf") or std.mem.eql(u8, name, "sffamily")) return .sf;
    if (std.mem.eql(u8, name, "tt") or std.mem.eql(u8, name, "ttfamily")) return .tt;
    return null;
}

fn classOverride(name: []const u8) ?sym.AtomClass {
    const map = std.StaticStringMap(sym.AtomClass).initComptime(.{
        .{ "mathord", .ord },
        .{ "mathop", .op },
        .{ "mathbin", .bin },
        .{ "mathrel", .rel },
        .{ "mathopen", .open },
        .{ "mathclose", .close },
        .{ "mathpunct", .punct },
        .{ "mathinner", .inner },
    });
    return map.get(name);
}

const SizedDelim = struct { size: ast.DelimSize, class: sym.AtomClass };

fn sizedDelimInfo(name: []const u8) ?SizedDelim {
    const map = std.StaticStringMap(SizedDelim).initComptime(&[_]struct { []const u8, SizedDelim }{
        .{ "big", .{ .size = .big, .class = .ord } },
        .{ "bigl", .{ .size = .big, .class = .open } },
        .{ "bigm", .{ .size = .big, .class = .rel } },
        .{ "bigr", .{ .size = .big, .class = .close } },
        .{ "Big", .{ .size = .Big, .class = .ord } },
        .{ "Bigl", .{ .size = .Big, .class = .open } },
        .{ "Bigm", .{ .size = .Big, .class = .rel } },
        .{ "Bigr", .{ .size = .Big, .class = .close } },
        .{ "bigg", .{ .size = .bigg, .class = .ord } },
        .{ "biggl", .{ .size = .bigg, .class = .open } },
        .{ "biggm", .{ .size = .bigg, .class = .rel } },
        .{ "biggr", .{ .size = .bigg, .class = .close } },
        .{ "Bigg", .{ .size = .Bigg, .class = .ord } },
        .{ "Biggl", .{ .size = .Bigg, .class = .open } },
        .{ "Biggm", .{ .size = .Bigg, .class = .rel } },
        .{ "Biggr", .{ .size = .Bigg, .class = .close } },
    });
    return map.get(name);
}

fn spaceCommand(name: []const u8) ?@FieldType(Node, "space") {
    const S = @FieldType(Node, "space");
    const map = std.StaticStringMap(S).initComptime(&[_]struct { []const u8, S }{
        .{ ",", .{ .mu = 3 } },
        .{ "thinspace", .{ .mu = 3 } },
        .{ ":", .{ .mu = 4 } },
        .{ ">", .{ .mu = 4 } },
        .{ "medspace", .{ .mu = 4 } },
        .{ ";", .{ .mu = 5 } },
        .{ "thickspace", .{ .mu = 5 } },
        .{ "!", .{ .mu = -3 } },
        .{ "negthinspace", .{ .mu = -3 } },
        .{ "negmedspace", .{ .mu = -4 } },
        .{ "negthickspace", .{ .mu = -5 } },
        .{ " ", .{ .em = 0.25 } },
        .{ "enspace", .{ .em = 0.5 } },
        .{ "enskip", .{ .em = 0.5 } },
        .{ "quad", .{ .em = 1.0 } },
        .{ "qquad", .{ .em = 2.0 } },
        .{ "nobrkspace", .{ .em = 0.25 } },
        .{ "nobreakspace", .{ .em = 0.25 } },
        .{ "/", .{ .mu = 1 } },
    });
    return map.get(name);
}

fn xarrowCodepoint(name: []const u8) ?u21 {
    const map = std.StaticStringMap(u21).initComptime(.{
        .{ "xrightarrow", 0x2192 },
        .{ "xleftarrow", 0x2190 },
        .{ "xleftrightarrow", 0x2194 },
        .{ "xRightarrow", 0x21D2 },
        .{ "xLeftarrow", 0x21D0 },
        .{ "xLeftrightarrow", 0x21D4 },
        .{ "xhookleftarrow", 0x21A9 },
        .{ "xhookrightarrow", 0x21AA },
        .{ "xmapsto", 0x21A6 },
        .{ "xtwoheadleftarrow", 0x219E },
        .{ "xtwoheadrightarrow", 0x21A0 },
        .{ "xlongequal", '=' },
        .{ "xrightleftharpoons", 0x21CC },
        .{ "xleftrightharpoons", 0x21CB },
        .{ "xrightequilibrium", 0x21CC },
        .{ "xleftequilibrium", 0x21CB },
        .{ "xrightleftarrows", 0x21C4 },
        .{ "xtofrom", 0x21C4 },
        .{ "xrightharpoonup", 0x21C0 },
        .{ "xrightharpoondown", 0x21C1 },
        .{ "xleftharpoonup", 0x21BC },
        .{ "xleftharpoondown", 0x21BD },
    });
    return map.get(name);
}

fn negatedCodepoint(cp: u21) ?u21 {
    return switch (cp) {
        '=' => 0x2260,
        '<' => 0x226E,
        '>' => 0x226F,
        0x2208 => 0x2209, // \in -> \notin
        0x220B => 0x220C, // \ni -> \notni
        0x2261 => 0x2262, // \equiv -> \not\equiv
        0x223C => 0x2241, // \sim -> \nsim
        0x2243 => 0x2244, // \simeq
        0x2248 => 0x2249, // \approx
        0x2245 => 0x2247, // \cong -> \ncong
        0x2264 => 0x2270, // \le -> \nleq
        0x2265 => 0x2271, // \ge -> \ngeq
        0x2282 => 0x2284, // \subset
        0x2283 => 0x2285, // \supset
        0x2286 => 0x2288, // \subseteq
        0x2287 => 0x2289, // \supseteq
        0x227A => 0x2280, // \prec
        0x227B => 0x2281, // \succ
        0x2225 => 0x2226, // \parallel
        0x2223 => 0x2224, // \mid
        0x22A2 => 0x22AC, // \vdash
        0x22A8 => 0x22AD, // \vDash
        0x2190 => 0x219A,
        0x2192 => 0x219B,
        0x2194 => 0x21AE,
        0x21D0 => 0x21CD,
        0x21D2 => 0x21CF,
        0x21D4 => 0x21CE,
        else => null,
    };
}

fn textAccentMark(name: []const u8) ?[]const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "'", "\u{0301}" },
        .{ "`", "\u{0300}" },
        .{ "^", "\u{0302}" },
        .{ "\"", "\u{0308}" },
        .{ "~", "\u{0303}" },
        .{ "=", "\u{0304}" },
        .{ ".", "\u{0307}" },
        .{ "H", "\u{030B}" },
        .{ "r", "\u{030A}" },
        .{ "v", "\u{030C}" },
        .{ "u", "\u{0306}" },
        .{ "c", "\u{0327}" },
        .{ "k", "\u{0328}" },
    });
    return map.get(name);
}

fn textEscape(name: []const u8) ?[]const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "$", "$" },
        .{ "%", "%" },
        .{ "&", "&" },
        .{ "#", "#" },
        .{ "_", "_" },
        .{ "{", "{" },
        .{ "}", "}" },
        .{ " ", " " },
        .{ "i", "\u{0131}" },
        .{ "j", "\u{0237}" },
        .{ "ss", "\u{00DF}" },
        .{ "ae", "\u{00E6}" },
        .{ "AE", "\u{00C6}" },
        .{ "oe", "\u{0153}" },
        .{ "OE", "\u{0152}" },
        .{ "o", "\u{00F8}" },
        .{ "O", "\u{00D8}" },
        .{ "aa", "\u{00E5}" },
        .{ "AA", "\u{00C5}" },
        .{ "l", "\u{0142}" },
        .{ "L", "\u{0141}" },
        .{ "textbackslash", "\\" },
        .{ "textdollar", "$" },
        .{ "maltese", "\u{2720}" },
        .{ "degree", "\u{00B0}" },
        .{ "textasciitilde", "~" },
        .{ "textasciicircum", "^" },
        .{ "textdegree", "\u{00B0}" },
        .{ "textless", "<" },
        .{ "textgreater", ">" },
        .{ "textbar", "|" },
        .{ "textendash", "\u{2013}" },
        .{ "textemdash", "\u{2014}" },
        .{ "textquotedblleft", "\u{201C}" },
        .{ "textquotedblright", "\u{201D}" },
        .{ "textellipsis", "\u{2026}" },
        .{ "ldots", "\u{2026}" },
        .{ "dots", "\u{2026}" },
        .{ "copyright", "\u{00A9}" },
        .{ "pounds", "\u{00A3}" },
        .{ "P", "\u{00B6}" },
        .{ "S", "\u{00A7}" },
        .{ "dag", "\u{2020}" },
        .{ "ddag", "\u{2021}" },
    });
    return map.get(name);
}

fn parseColSpec(
    arena: std.mem.Allocator,
    spec: []const u8,
    out: *std.ArrayList(ast.ColSpec),
    diags: ?*diag.Diagnostics,
    loc: diag.Location,
) Error!void {
    var pending_bar: ast.LineStyle = .none;
    var pending_double = false;
    var idx: usize = 0;
    while (idx < spec.len) : (idx += 1) {
        const c = spec[idx];
        switch (c) {
            ' ', '\t', '\r', '\n' => {},
            '@' => {
                // Inter-column expression `@{...}` (e.g. `@{}` to suppress padding, `@{\,}`).
                idx += 1;
                while (idx < spec.len and (spec[idx] == ' ' or spec[idx] == '\t')) : (idx += 1) {}
                if (idx < spec.len and spec[idx] == '{') {
                    var depth: usize = 1;
                    idx += 1;
                    while (idx < spec.len and depth > 0) : (idx += 1) {
                        if (spec[idx] == '{') depth += 1 else if (spec[idx] == '}') depth -= 1;
                    }
                    if (idx > 0) idx -= 1;
                }
            },
            '|' => {
                if (out.items.len > 0 and pending_bar == .none) {
                    const last = &out.items[out.items.len - 1];
                    if (last.right_bar == .none) {
                        last.right_bar = .solid;
                    } else if (!last.right_double) {
                        last.right_double = true;
                    }
                } else {
                    if (pending_bar == .none) pending_bar = .solid else pending_double = true;
                }
            },
            ':' => {
                if (out.items.len > 0 and pending_bar == .none) {
                    out.items[out.items.len - 1].right_bar = .dashed;
                } else pending_bar = .dashed;
            },
            'l', 'c', 'r' => {
                const ak: ast.ColAlign = if (c == 'l') .left else if (c == 'r') .right else .center;
                try out.append(arena, .{
                    .align_kind = ak,
                    .left_bar = pending_bar,
                    .left_double = pending_double,
                });
                pending_bar = .none;
                pending_double = false;
            },
            else => {
                diag.report(diags, .unsupported, loc, "unsupported array column specifier '{c}'", .{c});
                return error.Unsupported;
            },
        }
    }
}

/// Converts a TeX length string (e.g. "1.5em", "-2pt", "1ex", "6mu") into em units.
pub fn parseDimStrEm(raw: []const u8) ?f32 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len < 2) return null;
    // Strip optional `plus ...` / `minus ...` glue
    var end = s.len;
    if (std.mem.indexOf(u8, s, "plus")) |p| end = @min(end, p);
    if (std.mem.indexOf(u8, s, "minus")) |p| if (p > 0) {
        end = @min(end, p);
    };
    const core = std.mem.trim(u8, s[0..end], " \t");
    if (core.len < 2) return null;
    const unit = core[core.len - 2 ..];
    const num_s = std.mem.trim(u8, core[0 .. core.len - 2], " \t");
    const v = std.fmt.parseFloat(f32, num_s) catch return null;
    // Reject NaN/Inf (e.g. `\hspace{nanem}`) before they propagate into layout dimensions.
    if (!std.math.isFinite(v)) return null;
    if (std.ascii.eqlIgnoreCase(unit, "em")) return v;
    if (std.ascii.eqlIgnoreCase(unit, "ex")) return v * 0.431;
    if (std.ascii.eqlIgnoreCase(unit, "mu")) return v / 18.0;
    if (std.ascii.eqlIgnoreCase(unit, "pt")) return v / 10.0;
    if (std.ascii.eqlIgnoreCase(unit, "px")) return v / 12.0;
    if (std.ascii.eqlIgnoreCase(unit, "pc")) return v * 1.2;
    if (std.ascii.eqlIgnoreCase(unit, "in")) return v * 7.227;
    if (std.ascii.eqlIgnoreCase(unit, "cm")) return v * 2.845;
    if (std.ascii.eqlIgnoreCase(unit, "mm")) return v * 0.2845;
    if (std.ascii.eqlIgnoreCase(unit, "bp")) return v / 10.0;
    if (std.ascii.eqlIgnoreCase(unit, "sp")) return v / 655360.0;
    return null;
}

test "parse fractions, scripts, environments, and strict errors" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var d: diag.Diagnostics = .init(gpa);
    defer d.deinit();

    const n = try parse(arena.allocator(), "\\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}", .{ .diagnostics = &d });
    try std.testing.expectEqual(0, d.count());
    try std.testing.expect(n.* == .group);

    // Unknown command fails closed with diagnostic.
    try std.testing.expectError(error.Unsupported, parse(arena.allocator(), "x + \\totallyunknown", .{ .diagnostics = &d }));
    try std.testing.expect(d.has(.unsupported));

    // Print-only command fails by default, succeeds when ignore_print_only is true.
    d.clear();
    try std.testing.expectError(error.Unsupported, parse(arena.allocator(), "x \\pagebreak[4] + y", .{ .diagnostics = &d }));
    d.clear();
    _ = try parse(arena.allocator(), "x \\pagebreak[4] + y", .{ .diagnostics = &d, .ignore_print_only = true });
    try std.testing.expectEqual(0, d.count());

    // Unbalanced brace fails closed.
    d.clear();
    try std.testing.expectError(error.SyntaxError, parse(arena.allocator(), "\\frac{1}{2}}", .{ .diagnostics = &d }));
    try std.testing.expect(d.has(.syntax));

    // Formula-scoped \definecolor works inside its scope and does not leak out of a group.
    d.clear();
    _ = try parse(arena.allocator(), "\\definecolor{myorange}{rgb}{1,0.65,0.4}\\color{myorange}x", .{ .diagnostics = &d });
    try std.testing.expectEqual(0, d.count());
    try std.testing.expectError(error.SyntaxError, parse(arena.allocator(), "{\\definecolor{scoped}{RGB}{10,20,30}\\color{scoped}a} \\color{scoped}b", .{ .diagnostics = &d }));
}

test "Batch D: double-bar delimiters, substack outer row breaks, depth limits, non-finite dims, macro limits" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var d: diag.Diagnostics = .init(gpa);
    defer d.deinit();

    // 1. `\left\|` resolves to U+2016 double bar `‖`, while `\left|` stays single bar `|`.
    const dbl = try parse(a, "\\left\\| x \\right\\|", .{ .diagnostics = &d });
    try std.testing.expectEqual(@as(usize, 0), d.count());
    try std.testing.expect(dbl.* == .group and dbl.group.items.len == 1 and dbl.group.items[0] == .delimited);
    try std.testing.expectEqual(@as(u21, 0x2016), dbl.group.items[0].delimited.left);
    try std.testing.expectEqual(@as(u21, 0x2016), dbl.group.items[0].delimited.right);

    const sng = try parse(a, "\\left| x \\right|", .{ .diagnostics = &d });
    try std.testing.expect(sng.* == .group and sng.group.items.len == 1 and sng.group.items[0] == .delimited);
    try std.testing.expectEqual(@as(u21, '|'), sng.group.items[0].delimited.left);

    // 2. `\substack{a \\ b}` inside an outer `align` does not swallow the outer `\\`.
    const sub_node = try parse(a, "\\begin{align} \\sum_{\\substack{a \\\\ b}} x \\\\ y \\end{align}", .{ .diagnostics = &d });
    try std.testing.expectEqual(@as(usize, 0), d.count());
    const arr_node = if (sub_node.* == .group and sub_node.group.items.len == 1) &sub_node.group.items[0] else sub_node;
    try std.testing.expect(arr_node.* == .array);
    try std.testing.expectEqual(@as(usize, 2), arr_node.array.rows.len);

    // 3. Repeated `\color` and deeply nested `\text{{{...}}}` enforce max_depth without stack overflow.
    var color_src: std.ArrayList(u8) = .empty;
    for (0..80) |_| try color_src.appendSlice(a, "\\color{red}");
    try color_src.appendSlice(a, "x");
    try std.testing.expectError(error.LimitExceeded, parse(a, color_src.items, .{ .limits = .{ .max_depth = 32 } }));

    var text_src: std.ArrayList(u8) = .empty;
    try text_src.appendSlice(a, "\\text{");
    for (0..60) |_| try text_src.append(a, '{');
    try text_src.append(a, 'a');
    for (0..60) |_| try text_src.append(a, '}');
    try text_src.append(a, '}');
    try std.testing.expectError(error.LimitExceeded, parse(a, text_src.items, .{ .limits = .{ .max_depth = 32 } }));

    // 4. Non-finite dimensions (`\hspace{nanem}`, `\mskip infmu`) are rejected cleanly.
    try std.testing.expectError(error.SyntaxError, parse(a, "\\hspace{nanem}", .{}));
    try std.testing.expectError(error.SyntaxError, parse(a, "\\mskip infmu", .{}));

    // 5. Exponential macro bomb hits LimitExceeded cleanly without unbounded allocation.
    try std.testing.expectError(error.LimitExceeded, parse(a, "\\def\\a#1{#1#1}\\a{\\a{\\a{\\a{\\a{\\a{\\a{\\a{\\a{\\a{\\a{\\a{\\a{\\a{\\a{\\a{x}}}}}}}}}}}}}}}}", .{}));
}
