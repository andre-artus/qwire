//! Diagnostics: the problems a library met and the fallback it took for each.
//!
//! Libraries never fall back silently (docs/principles.md §1). Every unsupported element,
//! ignored declaration, font substitution, approximation or limit is added here with its
//! source location, so a host can show it ("diagram.svg:12:5: 'Arial' has no ₁ (U+2081);
//! drawn with Segoe UI").
//!
//! Adding never fails: if memory runs out, the diagnostic is counted in `dropped` instead.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    /// The input isn't well-formed (bad XML, unbalanced braces); something was still shown.
    syntax,
    /// An element, property, command or feature this library doesn't support (yet).
    unsupported,
    /// A value that doesn't parse or is out of range; the declaration or attribute was ignored.
    invalid_value,
    /// A reference (`href`, `url(#id)`) to something missing, of the wrong kind, or in a cycle.
    reference,
    /// A font that isn't installed.
    missing_font,
    /// A character drawn with another font than the one asked for.
    font_substitution,
    /// Drawn approximately (e.g. SVG 2 `fr` on a radial gradient).
    approximation,
    /// A configured limit was reached; the rest was skipped.
    limit,
    /// Something outside the document failed (a resolver, Direct2D).
    host,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .syntax => "syntax",
            .unsupported => "unsupported",
            .invalid_value => "invalid value",
            .reference => "reference",
            .missing_font => "missing font",
            .font_substitution => "font substitution",
            .approximation => "approximation",
            .limit => "limit",
            .host => "host",
        };
    }
};

/// Where in the source. Line and column are 1-based; 0 means unknown.
pub const Location = struct {
    line: u32 = 0,
    column: u32 = 0,

    pub const unknown: Location = .{};
};

pub const Diagnostic = struct {
    kind: Kind,
    location: Location,
    /// What's wrong, e.g. "'Arial' has no ₁ (U+2081)".
    message: []const u8,
    /// What was done instead, e.g. "drawn with Segoe UI". Empty if nothing was drawn.
    fallback: []const u8,
};

pub const Diagnostics = struct {
    gpa: Allocator,
    items: std.ArrayList(Diagnostic) = .empty,
    /// Owns the message strings.
    strings: std.heap.ArenaAllocator,
    /// Diagnostics not stored (out of memory, or over `max`).
    dropped: u32 = 0,
    /// At most this many are stored, so one broken file can't flood the host.
    max: u32 = 1000,

    pub fn init(gpa: Allocator) Diagnostics {
        return .{ .gpa = gpa, .strings = .init(gpa) };
    }

    pub fn deinit(self: *Diagnostics) void {
        self.items.deinit(self.gpa);
        self.strings.deinit();
        self.* = undefined;
    }

    pub fn clear(self: *Diagnostics) void {
        self.items.clearRetainingCapacity();
        _ = self.strings.reset(.retain_capacity);
        self.dropped = 0;
    }

    /// Adds a diagnostic. `message` and `fallback` are format strings with shared `args`
    /// split by the caller; use `addFallback` when there is a fallback.
    pub fn add(self: *Diagnostics, kind: Kind, location: Location, comptime message: []const u8, args: anytype) void {
        self.addFallback(kind, location, message, args, "", .{});
    }

    pub fn addFallback(
        self: *Diagnostics,
        kind: Kind,
        location: Location,
        comptime message: []const u8,
        message_args: anytype,
        comptime fallback: []const u8,
        fallback_args: anytype,
    ) void {
        if (self.items.items.len >= self.max) {
            self.dropped +|= 1;
            return;
        }
        const a = self.strings.allocator();
        const m = std.fmt.allocPrint(a, message, message_args) catch return self.drop();
        const f = std.fmt.allocPrint(a, fallback, fallback_args) catch return self.drop();
        self.items.append(self.gpa, .{ .kind = kind, .location = location, .message = m, .fallback = f }) catch return self.drop();
    }

    fn drop(self: *Diagnostics) void {
        self.dropped +|= 1;
    }

    pub fn count(self: *const Diagnostics) usize {
        return self.items.items.len;
    }

    /// True if a diagnostic of this kind was added.
    pub fn has(self: *const Diagnostics, kind: Kind) bool {
        for (self.items.items) |d| if (d.kind == kind) return true;
        return false;
    }

    /// One line per diagnostic: `name:line:col: kind: message; fallback`.
    pub fn write(self: *const Diagnostics, writer: *std.Io.Writer, source_name: []const u8) std.Io.Writer.Error!void {
        for (self.items.items) |d| {
            try writer.writeAll(source_name);
            if (d.location.line != 0) try writer.print(":{d}:{d}", .{ d.location.line, d.location.column });
            try writer.print(": {s}: {s}", .{ d.kind.label(), d.message });
            if (d.fallback.len != 0) try writer.print("; {s}", .{d.fallback});
            try writer.writeByte('\n');
        }
        if (self.dropped != 0) try writer.print("{s}: {d} more not shown\n", .{ source_name, self.dropped });
    }
};

/// Adds to `diags` if it isn't null: the form libraries use for their optional diagnostics.
pub fn report(diags: ?*Diagnostics, kind: Kind, location: Location, comptime message: []const u8, args: anytype) void {
    if (diags) |d| d.add(kind, location, message, args);
}

pub fn reportFallback(
    diags: ?*Diagnostics,
    kind: Kind,
    location: Location,
    comptime message: []const u8,
    message_args: anytype,
    comptime fallback: []const u8,
    fallback_args: anytype,
) void {
    if (diags) |d| d.addFallback(kind, location, message, message_args, fallback, fallback_args);
}

test "add and write" {
    var d: Diagnostics = .init(std.testing.allocator);
    defer d.deinit();
    d.addFallback(.font_substitution, .{ .line = 3, .column = 7 }, "'{s}' has no {s} (U+{X:0>4})", .{ "Arial", "₁", 0x2081 }, "drawn with {s}", .{"Segoe UI"});
    d.add(.unsupported, .unknown, "element <{s}>", .{"foreignObject"});
    try std.testing.expectEqual(2, d.count());
    try std.testing.expect(d.has(.font_substitution));

    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try d.write(&w, "a.svg");
    try std.testing.expectEqualStrings(
        "a.svg:3:7: font substitution: 'Arial' has no ₁ (U+2081); drawn with Segoe UI\n" ++
            "a.svg: unsupported: element <foreignObject>\n",
        w.buffered(),
    );
}

test "max limits storage" {
    var d: Diagnostics = .init(std.testing.allocator);
    defer d.deinit();
    d.max = 2;
    for (0..5) |_| d.add(.limit, .unknown, "x", .{});
    try std.testing.expectEqual(2, d.count());
    try std.testing.expectEqual(3, d.dropped);
}
