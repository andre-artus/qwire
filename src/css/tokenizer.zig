//! CSS tokenizer (CSS Syntax Level 3, §4).
//!
//! Tokens keep byte offsets into the source. Strings, idents and URLs with escapes are
//! unescaped into the arena; otherwise their text is a slice of the source.

const std = @import("std");

pub const Kind = enum(u8) {
    ident,
    function, // text is the name, without "("
    at_keyword, // text without "@"
    hash, // text without "#"
    string,
    bad_string,
    url, // text is the URL
    bad_url,
    delim, // text is the character
    number,
    percentage,
    dimension, // number + unit (text is the unit)
    whitespace,
    cdo,
    cdc,
    colon,
    semicolon,
    comma,
    lbracket,
    rbracket,
    lparen,
    rparen,
    lbrace,
    rbrace,
};

pub const Token = struct {
    kind: Kind,
    /// Ident, function name, at-keyword, hash name, string, URL, unit, or the delim character.
    text: []const u8 = "",
    /// Number, percentage (as written: 50% is 50) and dimension values.
    number: f64 = 0,
    /// Whether the number was written as an integer (no "." or exponent).
    integer: bool = false,
    /// Hash tokens: whether the name would be a valid identifier (an ID selector).
    id: bool = false,
    /// Byte offset of the token in the source.
    offset: u32,

    pub fn isDelim(t: Token, c: u8) bool {
        return t.kind == .delim and t.text.len == 1 and t.text[0] == c;
    }
    pub fn isIdent(t: Token, name: []const u8) bool {
        return t.kind == .ident and std.ascii.eqlIgnoreCase(t.text, name);
    }
    pub fn isFunction(t: Token, name: []const u8) bool {
        return t.kind == .function and std.ascii.eqlIgnoreCase(t.text, name);
    }
};

pub const Error = error{ OutOfMemory, LimitExceeded };

/// Tokenizes all of `src`. Comments are dropped. At most `max_tokens` tokens.
pub fn tokenize(arena: std.mem.Allocator, src: []const u8, max_tokens: usize) Error![]Token {
    var t: Tokenizer = .{ .src = src, .arena = arena };
    var out: std.ArrayList(Token) = .empty;
    while (try t.next()) |tok| {
        if (out.items.len >= max_tokens) return error.LimitExceeded;
        try out.append(arena, tok);
    }
    return out.items;
}

const Tokenizer = struct {
    src: []const u8,
    pos: usize = 0,
    arena: std.mem.Allocator,

    fn peek(t: *const Tokenizer, k: usize) u8 {
        return if (t.pos + k < t.src.len) t.src[t.pos + k] else 0;
    }
    fn eof(t: *const Tokenizer) bool {
        return t.pos >= t.src.len;
    }

    fn next(t: *Tokenizer) Error!?Token {
        // Comments.
        while (t.peek(0) == '/' and t.peek(1) == '*') {
            const end = std.mem.indexOfPos(u8, t.src, t.pos + 2, "*/");
            t.pos = if (end) |e| e + 2 else t.src.len;
        }
        if (t.eof()) return null;
        const start = t.pos;
        const off: u32 = @intCast(start);
        const c = t.src[t.pos];

        if (isWhitespace(c)) {
            while (!t.eof() and isWhitespace(t.src[t.pos])) t.pos += 1;
            return .{ .kind = .whitespace, .offset = off };
        }
        switch (c) {
            '"', '\'' => return try t.string(c),
            '#' => {
                if (isNameChar(t.peek(1)) or validEscape(t.peek(1), t.peek(2))) {
                    t.pos += 1;
                    const is_id = wouldStartIdent(t.peek(0), t.peek(1), t.peek(2));
                    const name = try t.consumeName();
                    return .{ .kind = .hash, .text = name, .id = is_id, .offset = off };
                }
            },
            '(' => return t.single(.lparen),
            ')' => return t.single(.rparen),
            '[' => return t.single(.lbracket),
            ']' => return t.single(.rbracket),
            '{' => return t.single(.lbrace),
            '}' => return t.single(.rbrace),
            ',' => return t.single(.comma),
            ':' => return t.single(.colon),
            ';' => return t.single(.semicolon),
            '+', '.' => if (startsNumber(c, t.peek(1), t.peek(2))) return try t.numeric(),
            '-' => {
                if (startsNumber(c, t.peek(1), t.peek(2))) return try t.numeric();
                if (t.peek(1) == '-' and t.peek(2) == '>') {
                    t.pos += 3;
                    return .{ .kind = .cdc, .offset = off };
                }
                if (wouldStartIdent(c, t.peek(1), t.peek(2))) return try t.identLike();
            },
            '<' => if (t.peek(1) == '!' and t.peek(2) == '-' and t.peek(3) == '-') {
                t.pos += 4;
                return .{ .kind = .cdo, .offset = off };
            },
            '@' => if (wouldStartIdent(t.peek(1), t.peek(2), t.peek(3))) {
                t.pos += 1;
                const name = try t.consumeName();
                return .{ .kind = .at_keyword, .text = name, .offset = off };
            },
            '\\' => if (validEscape(c, t.peek(1))) return try t.identLike(),
            '0'...'9' => return try t.numeric(),
            else => if (isNameStart(c)) return try t.identLike(),
        }
        // A delim: one code point.
        const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
        t.pos = @min(t.src.len, t.pos + n);
        return .{ .kind = .delim, .text = t.src[start..t.pos], .offset = off };
    }

    fn single(t: *Tokenizer, kind: Kind) Token {
        const off: u32 = @intCast(t.pos);
        t.pos += 1;
        return .{ .kind = kind, .offset = off };
    }

    fn string(t: *Tokenizer, quote: u8) Error!Token {
        const off: u32 = @intCast(t.pos);
        t.pos += 1;
        const start = t.pos;
        var buf: ?std.ArrayList(u8) = null;
        while (true) {
            if (t.eof()) break; // EOF: the string ends (parse error, but kept)
            const c = t.src[t.pos];
            if (c == quote) {
                const text = if (buf) |b| b.items else t.src[start..t.pos];
                t.pos += 1;
                return .{ .kind = .string, .text = text, .offset = off };
            }
            if (c == '\n' or c == '\r' or c == 0x0C) return .{ .kind = .bad_string, .offset = off };
            if (c == '\\') {
                if (buf == null) {
                    buf = .empty;
                    try buf.?.appendSlice(t.arena, t.src[start..t.pos]);
                }
                if (t.peek(1) == 0 and t.pos + 1 >= t.src.len) {
                    t.pos += 1;
                    continue;
                }
                if (t.peek(1) == '\n') {
                    t.pos += 2; // escaped newline: removed
                    continue;
                }
                t.pos += 1;
                try t.consumeEscape(&buf.?);
                continue;
            }
            if (buf) |*b| try b.append(t.arena, c);
            t.pos += 1;
        }
        const text = if (buf) |b| b.items else t.src[start..t.pos];
        return .{ .kind = .string, .text = text, .offset = off };
    }

    fn numeric(t: *Tokenizer) Error!Token {
        const off: u32 = @intCast(t.pos);
        const start = t.pos;
        var integer = true;
        if (t.peek(0) == '+' or t.peek(0) == '-') t.pos += 1;
        while (std.ascii.isDigit(t.peek(0))) t.pos += 1;
        if (t.peek(0) == '.' and std.ascii.isDigit(t.peek(1))) {
            integer = false;
            t.pos += 1;
            while (std.ascii.isDigit(t.peek(0))) t.pos += 1;
        }
        if ((t.peek(0) == 'e' or t.peek(0) == 'E') and
            (std.ascii.isDigit(t.peek(1)) or ((t.peek(1) == '+' or t.peek(1) == '-') and std.ascii.isDigit(t.peek(2)))))
        {
            integer = false;
            t.pos += 2;
            while (std.ascii.isDigit(t.peek(0))) t.pos += 1;
        }
        const value = std.fmt.parseFloat(f64, t.src[start..t.pos]) catch 0;
        if (wouldStartIdent(t.peek(0), t.peek(1), t.peek(2))) {
            const unit = try t.consumeName();
            return .{ .kind = .dimension, .number = value, .integer = integer, .text = unit, .offset = off };
        }
        if (t.peek(0) == '%') {
            t.pos += 1;
            return .{ .kind = .percentage, .number = value, .integer = integer, .offset = off };
        }
        return .{ .kind = .number, .number = value, .integer = integer, .offset = off };
    }

    fn identLike(t: *Tokenizer) Error!Token {
        const off: u32 = @intCast(t.pos);
        const name = try t.consumeName();
        if (t.peek(0) == '(') {
            t.pos += 1;
            if (std.ascii.eqlIgnoreCase(name, "url")) {
                // url( with an unquoted argument is a URL token; quoted is a function.
                var p = t.pos;
                while (p < t.src.len and isWhitespace(t.src[p])) p += 1;
                if (p < t.src.len and (t.src[p] == '"' or t.src[p] == '\'')) {
                    return .{ .kind = .function, .text = name, .offset = off };
                }
                return try t.url(off);
            }
            return .{ .kind = .function, .text = name, .offset = off };
        }
        return .{ .kind = .ident, .text = name, .offset = off };
    }

    fn url(t: *Tokenizer, off: u32) Error!Token {
        while (!t.eof() and isWhitespace(t.src[t.pos])) t.pos += 1;
        const start = t.pos;
        var buf: ?std.ArrayList(u8) = null;
        while (!t.eof()) {
            const c = t.src[t.pos];
            if (c == ')') {
                const text = if (buf) |b| b.items else t.src[start..t.pos];
                t.pos += 1;
                return .{ .kind = .url, .text = text, .offset = off };
            }
            if (isWhitespace(c)) {
                const text = if (buf) |b| b.items else t.src[start..t.pos];
                while (!t.eof() and isWhitespace(t.src[t.pos])) t.pos += 1;
                if (t.eof() or t.src[t.pos] == ')') {
                    if (!t.eof()) t.pos += 1;
                    return .{ .kind = .url, .text = text, .offset = off };
                }
                return t.badUrl(off);
            }
            if (c == '"' or c == '\'' or c == '(' or isNonPrintable(c)) return t.badUrl(off);
            if (c == '\\') {
                if (!validEscape(c, t.peek(1))) return t.badUrl(off);
                if (buf == null) {
                    buf = .empty;
                    try buf.?.appendSlice(t.arena, t.src[start..t.pos]);
                }
                t.pos += 1;
                try t.consumeEscape(&buf.?);
                continue;
            }
            if (buf) |*b| try b.append(t.arena, c);
            t.pos += 1;
        }
        return .{ .kind = .url, .text = if (buf) |b| b.items else t.src[start..t.pos], .offset = off };
    }

    fn badUrl(t: *Tokenizer, off: u32) Token {
        while (!t.eof()) {
            const c = t.src[t.pos];
            t.pos += 1;
            if (c == ')') break;
            if (c == '\\' and !t.eof()) t.pos += 1;
        }
        return .{ .kind = .bad_url, .offset = off };
    }

    fn consumeName(t: *Tokenizer) Error![]const u8 {
        const start = t.pos;
        var buf: ?std.ArrayList(u8) = null;
        while (!t.eof()) {
            const c = t.src[t.pos];
            if (isNameChar(c)) {
                if (buf) |*b| try b.append(t.arena, c);
                t.pos += 1;
            } else if (validEscape(c, t.peek(1))) {
                if (buf == null) {
                    buf = .empty;
                    try buf.?.appendSlice(t.arena, t.src[start..t.pos]);
                }
                t.pos += 1;
                try t.consumeEscape(&buf.?);
            } else break;
        }
        return if (buf) |b| b.items else t.src[start..t.pos];
    }

    /// After a backslash: a hex escape (1-6 digits, optional whitespace) or the next character.
    fn consumeEscape(t: *Tokenizer, buf: *std.ArrayList(u8)) Error!void {
        if (t.eof()) {
            try appendCodepoint(t.arena, buf, 0xFFFD);
            return;
        }
        if (std.ascii.isHex(t.src[t.pos])) {
            var cp: u32 = 0;
            var n: usize = 0;
            while (n < 6 and !t.eof() and std.ascii.isHex(t.src[t.pos])) : (n += 1) {
                cp = cp * 16 + (std.fmt.charToDigit(t.src[t.pos], 16) catch 0);
                t.pos += 1;
            }
            if (!t.eof() and isWhitespace(t.src[t.pos])) t.pos += 1;
            if (cp == 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) cp = 0xFFFD;
            try appendCodepoint(t.arena, buf, @intCast(cp));
            return;
        }
        const n = std.unicode.utf8ByteSequenceLength(t.src[t.pos]) catch 1;
        const end = @min(t.src.len, t.pos + n);
        try buf.appendSlice(t.arena, t.src[t.pos..end]);
        t.pos = end;
    }
};

fn appendCodepoint(arena: std.mem.Allocator, buf: *std.ArrayList(u8), cp: u21) Error!void {
    var tmp: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &tmp) catch 0;
    try buf.appendSlice(arena, tmp[0..n]);
}

pub fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0C;
}
fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80;
}
fn isNameChar(c: u8) bool {
    return isNameStart(c) or std.ascii.isDigit(c) or c == '-';
}
fn isNonPrintable(c: u8) bool {
    return c <= 0x08 or c == 0x0B or (c >= 0x0E and c <= 0x1F) or c == 0x7F;
}
fn validEscape(a: u8, b: u8) bool {
    return a == '\\' and b != '\n' and b != 0;
}
fn wouldStartIdent(a: u8, b: u8, c: u8) bool {
    if (a == '-') return isNameStart(b) or b == '-' or validEscape(b, c);
    if (isNameStart(a)) return true;
    return validEscape(a, b);
}
fn startsNumber(a: u8, b: u8, c: u8) bool {
    if (a == '+' or a == '-') return std.ascii.isDigit(b) or (b == '.' and std.ascii.isDigit(c));
    if (a == '.') return std.ascii.isDigit(b);
    return std.ascii.isDigit(a);
}

const testing = std.testing;

fn kinds(src: []const u8) ![]Kind {
    const a = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const toks = try tokenize(arena.allocator(), src, 1000);
    const out = try a.alloc(Kind, toks.len);
    for (toks, 0..) |t, i| out[i] = t.kind;
    return out;
}

test "basic tokens" {
    const k = try kinds("a.b > #c{fill:red!important}/* x */");
    defer testing.allocator.free(k);
    try testing.expectEqualSlices(Kind, &.{
        .ident, .delim, .ident, .whitespace, .delim, .whitespace, .hash, .lbrace,
        .ident, .colon, .ident, .delim,      .ident, .rbrace,
    }, k);
}

test "numbers and dimensions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const toks = try tokenize(arena.allocator(), "12px -.5em 50% 1e3 +3", 100);
    try testing.expectEqual(Kind.dimension, toks[0].kind);
    try testing.expectEqualStrings("px", toks[0].text);
    try testing.expectEqual(@as(f64, 12), toks[0].number);
    try testing.expectEqual(@as(f64, -0.5), toks[2].number);
    try testing.expectEqualStrings("em", toks[2].text);
    try testing.expectEqual(Kind.percentage, toks[4].kind);
    try testing.expectEqual(@as(f64, 1000), toks[6].number);
    try testing.expectEqual(@as(f64, 3), toks[8].number);
}

test "strings, escapes, urls, functions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const toks = try tokenize(arena.allocator(), "'a\\'b' \\31 23 url(#g) url( 'x' ) var(--a)", 100);
    try testing.expectEqualStrings("a'b", toks[0].text);
    try testing.expectEqual(Kind.ident, toks[2].kind);
    try testing.expectEqualStrings("123", toks[2].text);
    try testing.expectEqual(Kind.url, toks[4].kind);
    try testing.expectEqualStrings("#g", toks[4].text);
    try testing.expectEqual(Kind.function, toks[6].kind);
    try testing.expect(toks[toks.len - 3].isFunction("var"));
    try testing.expectEqualStrings("--a", toks[toks.len - 2].text);
}

test "unterminated input doesn't hang or crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "'abc", "url(abc", "/* x", "\\", "#", "@", "-", "1e", "url(a b)", "\"a\nb\"" }) |s| {
        _ = try tokenize(arena.allocator(), s, 100);
    }
}

test "fuzz tokenizer" {
    try testing.fuzz({}, struct {
        fn f(_: void, smith: *testing.Smith) anyerror!void {
            var buf: [256]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            _ = tokenize(arena.allocator(), input, 10_000) catch {};
        }
    }.f, .{});
}
