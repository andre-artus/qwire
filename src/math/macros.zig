//! Macro table and token-stream expander for LaTeX math preambles and inline definitions.
//!
//! Supports `\newcommand`, `\renewcommand`, `\providecommand`, `\def`, `\gdef`, `\edef`,
//! `\let`, and `\DeclareMathOperator` (with `*`), plus KaTeX's built-in macros. No TeX
//! programming (`\if`, `\expandafter`, catcodes); expansion count and depth are bounded.

const std = @import("std");
const diag = @import("diag");
const lexer = @import("lexer.zig");
const Token = lexer.Token;

pub const Macro = struct {
    num_args: u4 = 0,
    opt_default: ?[]const Token = null,
    body: []const Token,
};

pub const Error = error{ OutOfMemory, SyntaxError, Unsupported, LimitExceeded };

/// Document/project preamble macros (e.g. from front matter `header-includes` or `macros.tex`).
pub const Macros = struct {
    arena: std.heap.ArenaAllocator,
    map: std.StringHashMapUnmanaged(Macro) = .empty,

    pub fn init(gpa: std.mem.Allocator) Macros {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Macros) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Parses a preamble string containing `\newcommand`, `\renewcommand`, `\providecommand`,
    /// `\def`, `\gdef`, `\let`, and `\DeclareMathOperator` definitions.
    pub fn parse(gpa: std.mem.Allocator, source: []const u8, diags: ?*diag.Diagnostics) Error!Macros {
        var m = Macros.init(gpa);
        errdefer m.deinit();
        const a = m.arena.allocator();
        const owned = try a.dupe(u8, source);
        const toks = try lexer.tokenize(a, owned, .{ .diagnostics = diags });
        var exp = try Expander.init(a, toks, &m, .{ .diagnostics = diags });
        while (true) {
            const t = exp.peekNonSpace();
            if (t.kind == .eof) break;
            if (t.kind == .command and isDefinitionCmd(t.text)) {
                try exp.parseDefinition(&m.map, a);
            } else {
                diag.report(diags, .unsupported, t.loc, "unexpected token '{s}' in macro preamble", .{t.text});
                return error.Unsupported;
            }
        }
        return m;
    }

    pub fn define(self: *Macros, name: []const u8, expansion: []const u8, num_args: u4, diags: ?*diag.Diagnostics) Error!void {
        const a = self.arena.allocator();
        const owned = try a.dupe(u8, expansion);
        const toks = try lexer.tokenize(a, owned, .{ .diagnostics = diags });
        const body = if (toks.len > 0 and toks[toks.len - 1].kind == .eof) toks[0 .. toks.len - 1] else toks;
        try self.map.put(a, try a.dupe(u8, name), .{ .num_args = num_args, .body = body });
    }
};

pub fn isDefinitionCmd(name: []const u8) bool {
    const cmds = [_][]const u8{
        "newcommand",   "renewcommand", "providecommand",
        "def",          "gdef",         "edef",
        "let",          "DeclareMathOperator",
    };
    for (cmds) |c| if (std.mem.eql(u8, name, c)) return true;
    return false;
}

const BuiltinEntry = struct { name: []const u8, args: u4, body: []const u8 };

const builtin_macros = [_]BuiltinEntry{
    .{ .name = "iff", .args = 0, .body = "\\;\\Longleftrightarrow\\;" },
    .{ .name = "implies", .args = 0, .body = "\\;\\Longrightarrow\\;" },
    .{ .name = "impliedby", .args = 0, .body = "\\;\\Longleftarrow\\;" },
    .{ .name = "pmod", .args = 1, .body = "\\mskip18mu(\\mathrm{mod}\\mkern6mu #1)" },
    .{ .name = "pod", .args = 1, .body = "\\mskip18mu(#1)" },
    .{ .name = "mod", .args = 1, .body = "\\mskip18mu\\mathrm{mod}\\mkern6mu #1" },
    .{ .name = "angln", .args = 0, .body = "\\angl{n}" },
    .{ .name = "varlimsup", .args = 0, .body = "\\operatorname*{\\overline{\\mathrm{lim}}}" },
    .{ .name = "varliminf", .args = 0, .body = "\\operatorname*{\\underline{\\mathrm{lim}}}" },
    .{ .name = "varinjlim", .args = 0, .body = "\\operatorname*{\\underrightarrow{\\mathrm{lim}}}" },
    .{ .name = "varprojlim", .args = 0, .body = "\\operatorname*{\\underleftarrow{\\mathrm{lim}}}" },
    .{ .name = "idotsint", .args = 0, .body = "\\int\\!\\cdots\\!\\int" },
    .{ .name = "TeX", .args = 0, .body = "\\mathrm{T\\kern-.1667em\\raisebox{-.25em}{E}\\kern-.125em X}" },
    .{ .name = "LaTeX", .args = 0, .body = "\\mathrm{L\\kern-.36em\\raisebox{.22em}{\\scriptstyle A}\\kern-.15em T\\kern-.1667em\\raisebox{-.25em}{E}\\kern-.125em X}" },
    .{ .name = "KaTeX", .args = 0, .body = "\\mathrm{K\\kern-.17em\\raisebox{.22em}{\\scriptstyle A}\\kern-.15em T\\kern-.1667em\\raisebox{-.25em}{E}\\kern-.125em X}" },
    .{ .name = "dots", .args = 0, .body = "\\ldots" },
    .{ .name = "doteqdot", .args = 0, .body = "\\Doteq" },
    .{ .name = "xrightarrow", .args = 0, .body = "\\xrightarrow" }, // handled in parser
};

/// Lazy token stream supporting user macros, inline definitions, and built-in expansions.
/// Tokens are stored in reverse order in `stack` so the top of the stack is the next token.
pub const Expander = struct {
    arena: std.mem.Allocator,
    stack: std.ArrayList(Token) = .empty,
    /// Local (scoped) macro overrides layered on top of `preamble`.
    locals: std.StringHashMapUnmanaged(Macro) = .empty,
    /// Saved snapshots of `locals` for `\begingroup` / `\endgroup`.
    scopes: std.ArrayList(std.StringHashMapUnmanaged(Macro)) = .empty,
    preamble: ?*const Macros = null,
    builtins: std.StringHashMapUnmanaged(Macro) = .empty,
    expansions: usize = 0,
    max_expansions: usize = 1000,
    max_stack: usize = 32 * 1024,
    diagnostics: ?*diag.Diagnostics = null,
    eof_loc: diag.Location = .unknown,

    pub const Options = struct {
        max_expansions: usize = 1000,
        max_stack: usize = 32 * 1024,
        diagnostics: ?*diag.Diagnostics = null,
    };

    pub fn init(arena: std.mem.Allocator, tokens: []const Token, preamble: ?*const Macros, options: Options) Error!Expander {
        var e: Expander = .{
            .arena = arena,
            .preamble = preamble,
            .max_expansions = options.max_expansions,
            .max_stack = options.max_stack,
            .diagnostics = options.diagnostics,
        };
        if (tokens.len > 0) e.eof_loc = tokens[tokens.len - 1].loc;
        // Push tokens in reverse (excluding trailing .eof).
        const end = if (tokens.len > 0 and tokens[tokens.len - 1].kind == .eof) tokens.len - 1 else tokens.len;
        try e.stack.ensureTotalCapacity(arena, end);
        var i = end;
        while (i > 0) {
            i -= 1;
            e.stack.appendAssumeCapacity(tokens[i]);
        }
        // Populate built-in macros (only the real expanding ones).
        for (builtin_macros) |b| {
            if (std.mem.eql(u8, b.name, "xrightarrow")) continue;
            const bt = try lexer.tokenize(arena, b.body, .{});
            const slice = if (bt.len > 0 and bt[bt.len - 1].kind == .eof) bt[0 .. bt.len - 1] else bt;
            try e.builtins.put(arena, b.name, .{ .num_args = b.args, .body = slice });
        }
        return e;
    }

    pub fn pushTokens(self: *Expander, toks: []const Token) Error!void {
        if (self.stack.items.len + toks.len > self.max_stack) {
            diag.report(self.diagnostics, .limit, self.peekRaw().loc, "macro expansion stack limit exceeded", .{});
            return error.LimitExceeded;
        }
        try self.stack.ensureUnusedCapacity(self.arena, toks.len);
        var i = toks.len;
        while (i > 0) {
            i -= 1;
            self.stack.appendAssumeCapacity(toks[i]);
        }
    }

    pub fn peekRaw(self: *const Expander) Token {
        if (self.stack.items.len == 0) return .{ .kind = .eof, .loc = self.eof_loc };
        return self.stack.items[self.stack.items.len - 1];
    }

    pub fn popRaw(self: *Expander) Token {
        if (self.stack.items.len == 0) return .{ .kind = .eof, .loc = self.eof_loc };
        return self.stack.pop().?;
    }

    pub fn skipSpaces(self: *Expander) void {
        while (self.peekRaw().kind == .space) _ = self.popRaw();
    }

    pub fn peekNonSpace(self: *Expander) Token {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            if (self.stack.items[i].kind != .space) return self.stack.items[i];
        }
        return .{ .kind = .eof, .loc = self.eof_loc };
    }

    /// Look up a macro by command name (without leading `\`).
    pub fn lookup(self: *const Expander, name: []const u8) ?Macro {
        if (self.locals.get(name)) |m| return m;
        if (self.preamble) |p| if (p.map.get(name)) |m| return m;
        if (self.builtins.get(name)) |m| return m;
        return null;
    }

    pub fn pushScope(self: *Expander) Error!void {
        const snap = try self.locals.clone(self.arena);
        try self.scopes.append(self.arena, snap);
    }

    pub fn popScope(self: *Expander) void {
        if (self.scopes.items.len > 0) {
            self.locals = self.scopes.pop().?;
        }
    }

    /// Returns the next expanded token (skipping spaces if `skip_space` is true).
    /// Macro definitions encountered inline are consumed and applied transparently.
    pub fn next(self: *Expander, skip_space: bool) Error!Token {
        while (true) {
            if (skip_space) self.skipSpaces();
            const t = self.peekRaw();
            if (t.kind == .eof) return t;
            if (t.kind == .command and !t.no_expand) {
                if (isDefinitionCmd(t.text)) {
                    try self.parseDefinition(&self.locals, self.arena);
                    continue;
                }
                if (self.lookup(t.text)) |m| {
                    _ = self.popRaw();
                    try self.expandMacro(t.loc, m);
                    continue;
                }
            }
            return self.popRaw();
        }
    }

    /// Peeks the next expanded token without consuming it.
    pub fn peek(self: *Expander, skip_space: bool) Error!Token {
        const t = try self.next(skip_space);
        if (t.kind != .eof) try self.pushTokens(&.{t});
        return t;
    }

    fn expandMacro(self: *Expander, call_loc: diag.Location, m: Macro) Error!void {
        self.expansions += 1;
        if (self.expansions > self.max_expansions) {
            diag.report(self.diagnostics, .limit, call_loc, "macro expansion limit ({d}) reached", .{self.max_expansions});
            return error.LimitExceeded;
        }
        var args: [9][]const Token = @splat(&.{});
        var arg_idx: usize = 0;
        if (m.opt_default) |def| {
            self.skipSpaces();
            if (self.peekRaw().isChar('[')) {
                args[0] = try self.readBracketGroup(call_loc);
            } else {
                args[0] = def;
            }
            arg_idx = 1;
        }
        while (arg_idx < m.num_args) : (arg_idx += 1) {
            args[arg_idx] = try self.readMacroArg(call_loc);
        }

        // Substitute `#1`..`#9` into body while enforcing `max_stack` incrementally so exponential
        // macro bombs cannot allocate unbounded memory before `pushTokens` checks the limit.
        var expanded: std.ArrayList(Token) = .empty;
        for (m.body) |bt| {
            if (bt.kind == .param) {
                const idx = bt.cp - 1;
                if (idx < m.num_args) {
                    if (self.stack.items.len + expanded.items.len + args[idx].len > self.max_stack) {
                        diag.report(self.diagnostics, .limit, call_loc, "macro token stack limit ({d}) exceeded", .{self.max_stack});
                        return error.LimitExceeded;
                    }
                    for (args[idx]) |at| try expanded.append(self.arena, at);
                }
            } else {
                if (self.stack.items.len + expanded.items.len + 1 > self.max_stack) {
                    diag.report(self.diagnostics, .limit, call_loc, "macro token stack limit ({d}) exceeded", .{self.max_stack});
                    return error.LimitExceeded;
                }
                var copy = bt;
                copy.loc = call_loc;
                try expanded.append(self.arena, copy);
            }
        }
        try self.pushTokens(expanded.items);
    }

    /// Reads one raw macro argument: either `{...}` (stripped of outer braces) or one token.
    pub fn readMacroArg(self: *Expander, loc: diag.Location) Error![]const Token {
        self.skipSpaces();
        const t = self.peekRaw();
        if (t.kind == .eof) {
            diag.report(self.diagnostics, .syntax, loc, "missing macro argument", .{});
            return error.SyntaxError;
        }
        if (t.kind == .lbrace) return self.readBraceGroup();
        _ = self.popRaw();
        const one = try self.arena.alloc(Token, 1);
        one[0] = t;
        return one;
    }

    /// Reads a `{...}` balanced group, returning the inner tokens (without outer braces).
    pub fn readBraceGroup(self: *Expander) Error![]const Token {
        self.skipSpaces();
        const open = self.popRaw();
        if (open.kind != .lbrace) {
            diag.report(self.diagnostics, .syntax, open.loc, "expected '{{'", .{});
            return error.SyntaxError;
        }
        var out: std.ArrayList(Token) = .empty;
        var depth: usize = 1;
        while (depth > 0) {
            const t = self.popRaw();
            if (t.kind == .eof) {
                diag.report(self.diagnostics, .syntax, open.loc, "unclosed '{{'", .{});
                return error.SyntaxError;
            }
            if (t.kind == .lbrace) {
                depth += 1;
                try out.append(self.arena, t);
            } else if (t.kind == .rbrace) {
                depth -= 1;
                if (depth > 0) try out.append(self.arena, t);
            } else {
                try out.append(self.arena, t);
            }
        }
        return out.items;
    }

    fn readBracketGroup(self: *Expander, loc: diag.Location) Error![]const Token {
        const open = self.popRaw();
        std.debug.assert(open.isChar('['));
        var out: std.ArrayList(Token) = .empty;
        var depth: usize = 0;
        while (true) {
            const t = self.popRaw();
            if (t.kind == .eof) {
                diag.report(self.diagnostics, .syntax, loc, "unclosed '[' in optional argument", .{});
                return error.SyntaxError;
            }
            if (t.kind == .lbrace) depth += 1 else if (t.kind == .rbrace) depth -|= 1;
            if (depth == 0 and t.isChar(']')) break;
            try out.append(self.arena, t);
        }
        return out.items;
    }

    fn parseDefinition(self: *Expander, target: *std.StringHashMapUnmanaged(Macro), alloc: std.mem.Allocator) Error!void {
        const cmd = self.popRaw();
        if (std.mem.eql(u8, cmd.text, "newcommand") or
            std.mem.eql(u8, cmd.text, "renewcommand") or
            std.mem.eql(u8, cmd.text, "providecommand"))
        {
            self.skipSpaces();
            if (self.peekRaw().isChar('*')) _ = self.popRaw();
            const name_tok = try self.readCommandName(cmd.loc);
            var num_args: u4 = 0;
            var opt_def: ?[]const Token = null;
            self.skipSpaces();
            if (self.peekRaw().isChar('[')) {
                const ntoks = try self.readBracketGroup(cmd.loc);
                num_args = parseArgCount(ntoks) orelse {
                    diag.report(self.diagnostics, .syntax, cmd.loc, "invalid argument count in \\{s}", .{cmd.text});
                    return error.SyntaxError;
                };
                self.skipSpaces();
                if (self.peekRaw().isChar('[')) {
                    opt_def = try self.readBracketGroup(cmd.loc);
                }
            }
            const body = try self.readBraceGroup();
            if (std.mem.eql(u8, cmd.text, "providecommand") and target.contains(name_tok)) return;
            try target.put(alloc, try alloc.dupe(u8, name_tok), .{
                .num_args = num_args,
                .opt_default = opt_def,
                .body = body,
            });
            return;
        }
        if (std.mem.eql(u8, cmd.text, "def") or std.mem.eql(u8, cmd.text, "gdef") or std.mem.eql(u8, cmd.text, "edef")) {
            const name_tok = try self.readCommandName(cmd.loc);
            var num_args: u4 = 0;
            while (true) {
                self.skipSpaces();
                const p = self.peekRaw();
                if (p.kind == .lbrace) break;
                if (p.kind == .param) {
                    _ = self.popRaw();
                    if (p.cp <= 9) num_args = @intCast(p.cp);
                } else {
                    diag.report(self.diagnostics, .unsupported, p.loc, "delimited \\def parameter not supported", .{});
                    return error.Unsupported;
                }
            }
            const body = try self.readBraceGroup();
            try target.put(alloc, try alloc.dupe(u8, name_tok), .{ .num_args = num_args, .body = body });
            return;
        }
        if (std.mem.eql(u8, cmd.text, "let")) {
            const lhs = try self.readCommandName(cmd.loc);
            self.skipSpaces();
            if (self.peekRaw().isChar('=')) _ = self.popRaw();
            self.skipSpaces();
            const rhs = self.popRaw();
            if (rhs.kind == .eof) {
                diag.report(self.diagnostics, .syntax, cmd.loc, "incomplete \\let", .{});
                return error.SyntaxError;
            }
            if (rhs.kind == .command and !rhs.no_expand) {
                if (self.lookup(rhs.text)) |existing| {
                    try target.put(alloc, try alloc.dupe(u8, lhs), existing);
                    return;
                }
            }
            var pinned = rhs;
            if (pinned.kind == .command) pinned.no_expand = true;
            const body = try alloc.alloc(Token, 1);
            body[0] = pinned;
            try target.put(alloc, try alloc.dupe(u8, lhs), .{ .num_args = 0, .body = body });
            return;
        }
        if (std.mem.eql(u8, cmd.text, "DeclareMathOperator")) {
            self.skipSpaces();
            var starred = false;
            if (self.peekRaw().isChar('*')) {
                _ = self.popRaw();
                starred = true;
            }
            const name_tok = try self.readCommandName(cmd.loc);
            const op_body = try self.readBraceGroup();
            // Build `\operatorname{...}` or `\operatorname*{...}`
            var body: std.ArrayList(Token) = .empty;
            try body.append(alloc, .{ .kind = .command, .text = "operatorname", .loc = cmd.loc });
            if (starred) try body.append(alloc, .{ .kind = .char, .text = "*", .cp = '*', .loc = cmd.loc });
            try body.append(alloc, .{ .kind = .lbrace, .text = "{", .cp = '{', .loc = cmd.loc });
            try body.appendSlice(alloc, op_body);
            try body.append(alloc, .{ .kind = .rbrace, .text = "}", .cp = '}', .loc = cmd.loc });
            try target.put(alloc, try alloc.dupe(u8, name_tok), .{ .num_args = 0, .body = body.items });
            return;
        }
    }

    fn readCommandName(self: *Expander, loc: diag.Location) Error![]const u8 {
        self.skipSpaces();
        if (self.peekRaw().kind == .lbrace) {
            const grp = try self.readBraceGroup();
            for (grp) |t| if (t.kind == .command) return t.text;
            diag.report(self.diagnostics, .syntax, loc, "expected command name", .{});
            return error.SyntaxError;
        }
        const t = self.popRaw();
        if (t.kind != .command) {
            diag.report(self.diagnostics, .syntax, loc, "expected command name", .{});
            return error.SyntaxError;
        }
        return t.text;
    }
};

fn parseArgCount(toks: []const Token) ?u4 {
    var val: ?u4 = null;
    for (toks) |t| {
        if (t.kind == .space) continue;
        if (t.kind == .char and t.cp >= '0' and t.cp <= '9' and val == null) {
            val = @intCast(t.cp - '0');
        } else return null;
    }
    return val;
}

test "preamble macros and optional defaults" {
    const gpa = std.testing.allocator;
    var d: diag.Diagnostics = .init(gpa);
    defer d.deinit();
    var m = try Macros.parse(gpa,
        \\\newcommand{\R}{\mathbb{R}}
        \\\newcommand{\vect}[2][x]{#1_1, \dots, #1_{#2}}
        \\\DeclareMathOperator*{\argmin}{arg\,min}
    , &d);
    defer m.deinit();
    try std.testing.expectEqual(0, d.count());

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const toks = try lexer.tokenize(arena.allocator(), "\\R \\vect{n} \\vect[y]{k} \\argmin", .{});
    var exp = try Expander.init(arena.allocator(), toks, &m, .{ .diagnostics = &d });
    const t0 = try exp.next(true);
    try std.testing.expect(t0.isCmd("mathbb"));
    // Drain the rest to verify full expansion succeeds without hitting limits.
    while ((try exp.next(true)).kind != .eof) {}
    try std.testing.expectEqual(0, d.count());
}

test "macro expansion limit stops recursion" {
    const gpa = std.testing.allocator;
    var d: diag.Diagnostics = .init(gpa);
    defer d.deinit();
    var m = try Macros.parse(gpa, "\\newcommand{\\loop}{\\loop}", &d);
    defer m.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const toks = try lexer.tokenize(arena.allocator(), "\\loop", .{});
    var exp = try Expander.init(arena.allocator(), toks, &m, .{ .max_expansions = 20, .diagnostics = &d });
    try std.testing.expectError(error.LimitExceeded, exp.next(true));
    try std.testing.expect(d.has(.limit));
}
