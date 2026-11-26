//! LaTeX math tokenizer with 1-based line/column tracking and strict UTF-8 validation.

const std = @import("std");
const diag = @import("diag");

pub const Kind = enum(u8) {
    /// Control sequence (`\alpha`, `\,`, `\\`, `\{`, `\ `). `text` omits the leading `\`.
    command,
    lbrace,
    rbrace,
    sup,
    sub,
    amp,
    tilde,
    /// Macro parameter `#1`..`#9` (`cp` holds 1..9).
    param,
    /// Single Unicode character (`text` is its UTF-8 slice, `cp` its codepoint).
    char,
    /// Run of horizontal/vertical whitespace (kept for `\text{...}`, skipped in math mode).
    space,
    eof,
};

pub const Token = struct {
    kind: Kind,
    text: []const u8 = "",
    cp: u21 = 0,
    loc: diag.Location = .unknown,
    /// Set by `\let` when aliasing a primitive/built-in command so later redefinitions don't recurse.
    no_expand: bool = false,

    pub fn isCmd(self: Token, name: []const u8) bool {
        return self.kind == .command and std.mem.eql(u8, self.text, name);
    }

    pub fn isChar(self: Token, c: u21) bool {
        return self.kind == .char and self.cp == c;
    }
};

pub const Error = error{ OutOfMemory, SyntaxError, LimitExceeded };

pub const LexOptions = struct {
    max_length: usize = 64 * 1024,
    max_tokens: usize = 32 * 1024,
    diagnostics: ?*diag.Diagnostics = null,
};

/// Tokenizes LaTeX math source into an arena-allocated slice (ending with `.eof`).
pub fn tokenize(arena: std.mem.Allocator, src: []const u8, options: LexOptions) Error![]Token {
    if (src.len > options.max_length) {
        diag.report(options.diagnostics, .limit, .{ .line = 1, .column = 1 }, "formula exceeds length limit ({d} bytes)", .{options.max_length});
        return error.LimitExceeded;
    }

    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    var line: u32 = 1;
    var col: u32 = 1;

    while (i < src.len) {
        if (out.items.len >= options.max_tokens) {
            diag.report(options.diagnostics, .limit, .{ .line = line, .column = col }, "token limit ({d}) exceeded", .{options.max_tokens});
            return error.LimitExceeded;
        }
        const loc: diag.Location = .{ .line = line, .column = col };
        const b = src[i];

        // Comments: `%` to end of line, eating leading horizontal whitespace on the next line.
        if (b == '%') {
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            if (i < src.len and src[i] == '\n') {
                i += 1;
                line += 1;
                col = 1;
                while (i < src.len and (src[i] == ' ' or src[i] == '\t')) {
                    i += 1;
                    col += 1;
                }
            }
            continue;
        }

        // Whitespace
        if (b == ' ' or b == '\t' or b == '\r' or b == '\n') {
            const start = i;
            while (i < src.len) {
                const c = src[i];
                if (c == '\n') {
                    i += 1;
                    line += 1;
                    col = 1;
                } else if (c == ' ' or c == '\t' or c == '\r') {
                    i += 1;
                    col += 1;
                } else break;
            }
            try out.append(arena, .{ .kind = .space, .text = src[start..i], .cp = ' ', .loc = loc });
            continue;
        }

        // Control sequence
        if (b == '\\') {
            i += 1;
            col += 1;
            if (i >= src.len) {
                diag.report(options.diagnostics, .syntax, loc, "trailing backslash at end of formula", .{});
                return error.SyntaxError;
            }
            const c = src[i];
            if (std.ascii.isAlphabetic(c)) {
                const start = i;
                while (i < src.len and std.ascii.isAlphabetic(src[i])) {
                    i += 1;
                    col += 1;
                }
                const name = src[start..i];
                // Standard TeX rule: spaces immediately after a control word are absorbed.
                while (i < src.len and (src[i] == ' ' or src[i] == '\t')) {
                    i += 1;
                    col += 1;
                }
                try out.append(arena, .{ .kind = .command, .text = name, .loc = loc });
            } else if (c == '\r' or c == '\n') {
                // `\<newline>` is a control space.
                if (c == '\r' and i + 1 < src.len and src[i + 1] == '\n') i += 1;
                i += 1;
                line += 1;
                col = 1;
                try out.append(arena, .{ .kind = .command, .text = " ", .loc = loc });
            } else {
                const n = std.unicode.utf8ByteSequenceLength(c) catch {
                    diag.report(options.diagnostics, .syntax, loc, "invalid UTF-8 after backslash", .{});
                    return error.SyntaxError;
                };
                if (i + n > src.len) {
                    diag.report(options.diagnostics, .syntax, loc, "truncated UTF-8 sequence", .{});
                    return error.SyntaxError;
                }
                _ = std.unicode.utf8Decode(src[i..][0..n]) catch {
                    diag.report(options.diagnostics, .syntax, loc, "invalid UTF-8 sequence", .{});
                    return error.SyntaxError;
                };
                try out.append(arena, .{ .kind = .command, .text = src[i..][0..n], .loc = loc });
                i += n;
                col += 1;
            }
            continue;
        }

        // Special single-byte TeX characters
        switch (b) {
            '{' => {
                i += 1;
                col += 1;
                try out.append(arena, .{ .kind = .lbrace, .text = "{", .cp = '{', .loc = loc });
                continue;
            },
            '}' => {
                i += 1;
                col += 1;
                try out.append(arena, .{ .kind = .rbrace, .text = "}", .cp = '}', .loc = loc });
                continue;
            },
            '^' => {
                i += 1;
                col += 1;
                try out.append(arena, .{ .kind = .sup, .text = "^", .cp = '^', .loc = loc });
                continue;
            },
            '_' => {
                i += 1;
                col += 1;
                try out.append(arena, .{ .kind = .sub, .text = "_", .cp = '_', .loc = loc });
                continue;
            },
            '&' => {
                i += 1;
                col += 1;
                try out.append(arena, .{ .kind = .amp, .text = "&", .cp = '&', .loc = loc });
                continue;
            },
            '~' => {
                i += 1;
                col += 1;
                try out.append(arena, .{ .kind = .tilde, .text = "~", .cp = '~', .loc = loc });
                continue;
            },
            '#' => {
                if (i + 1 < src.len and src[i + 1] >= '1' and src[i + 1] <= '9') {
                    const idx: u21 = src[i + 1] - '0';
                    try out.append(arena, .{ .kind = .param, .text = src[i..][0..2], .cp = idx, .loc = loc });
                    i += 2;
                    col += 2;
                    continue;
                }
                if (i + 1 < src.len and src[i + 1] == '#') {
                    try out.append(arena, .{ .kind = .char, .text = "#", .cp = '#', .loc = loc });
                    i += 2;
                    col += 2;
                    continue;
                }
                i += 1;
                col += 1;
                try out.append(arena, .{ .kind = .char, .text = "#", .cp = '#', .loc = loc });
                continue;
            },
            else => {},
        }

        // Ordinary UTF-8 character
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
            diag.report(options.diagnostics, .syntax, loc, "invalid UTF-8 byte 0x{X:0>2}", .{b});
            return error.SyntaxError;
        };
        if (i + n > src.len) {
            diag.report(options.diagnostics, .syntax, loc, "truncated UTF-8 sequence", .{});
            return error.SyntaxError;
        }
        const cp = std.unicode.utf8Decode(src[i..][0..n]) catch {
            diag.report(options.diagnostics, .syntax, loc, "invalid UTF-8 sequence", .{});
            return error.SyntaxError;
        };
        try out.append(arena, .{ .kind = .char, .text = src[i..][0..n], .cp = cp, .loc = loc });
        i += n;
        col += 1;
    }

    try out.append(arena, .{ .kind = .eof, .loc = .{ .line = line, .column = col } });
    return out.items;
}

test "tokenize basic formula and comments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const toks = try tokenize(arena.allocator(), "\\frac{a + b}{c^2} % comment\n + \\alpha", .{});
    try std.testing.expect(toks[0].isCmd("frac"));
    try std.testing.expectEqual(Kind.lbrace, toks[1].kind);
    try std.testing.expect(toks[2].isChar('a'));
    try std.testing.expectEqual(Kind.eof, toks[toks.len - 1].kind);
}

test "trailing backslash is syntax error" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var d: diag.Diagnostics = .init(std.testing.allocator);
    defer d.deinit();
    try std.testing.expectError(error.SyntaxError, tokenize(arena.allocator(), "x + \\", .{ .diagnostics = &d }));
    try std.testing.expect(d.has(.syntax));
}
