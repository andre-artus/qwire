//! qwire's math typesetter: LaTeX math notation to a Direct2D `Drawing`, using the OpenType
//! MATH fonts installed in Windows. See docs/math-library-requirements.md.
//!
//! Not started: milestone 4 begins with the RichEdit spike (math requirements §3), which
//! decides whether layout is Windows' (LineServices) or our own. Until then `typeset` reports
//! that the typesetter isn't available, so hosts and the CLI can already be wired up.

const std = @import("std");
const diag = @import("diag");
const draw = @import("draw");

pub const Diagnostics = diag.Diagnostics;

pub const Style = enum { display, text };

pub const Options = struct {
    style: Style = .display,
    font: []const u8 = "Cambria Math",
    /// DIPs.
    size: f32 = 16,
    diagnostics: ?*Diagnostics = null,
};

pub const Formula = struct {
    drawing: draw.Drawing,
    width: f32,
    ascent: f32,
    descent: f32,

    pub fn deinit(self: *Formula) void {
        self.drawing.deinit();
    }
};

pub const Error = error{ OutOfMemory, NotImplemented };

pub fn typeset(gpa: std.mem.Allocator, source: []const u8, options: Options) Error!Formula {
    _ = gpa;
    diag.report(options.diagnostics, .unsupported, .unknown, "the math typesetter isn't implemented yet (formula: {s})", .{source[0..@min(source.len, 40)]});
    return error.NotImplemented;
}

test "typeset reports that it isn't implemented" {
    var d: Diagnostics = .init(std.testing.allocator);
    defer d.deinit();
    try std.testing.expectError(error.NotImplemented, typeset(std.testing.allocator, "\\frac{a}{b}", .{ .diagnostics = &d }));
    try std.testing.expect(d.has(.unsupported));
}
