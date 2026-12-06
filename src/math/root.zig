//! qwire's math typesetter: LaTeX math notation to a Direct2D `Drawing`, using OpenType
//! `MATH` fonts installed in Windows or supplied as private font files.
//!
//!     var ctx = try math.Context.init(gpa, .{});
//!     defer ctx.deinit();
//!     var diags: math.Diagnostics = .init(gpa);
//!     defer diags.deinit();
//!     var formula = try math.typeset(gpa, &ctx, "\\frac{a}{b}", .{
//!         .style = .display,
//!         .font = "Cambria Math",
//!         .size = 16,
//!         .diagnostics = &diags,
//!     });
//!     defer formula.deinit();
//!     try formula.drawing.draw(device_context, transform);

const std = @import("std");
const diag = @import("diag");
const draw = @import("draw");
const font = @import("font");
pub const colors = @import("colors.zig");
pub const symbols = @import("symbols.zig");
pub const lexer = @import("lexer.zig");
pub const macros = @import("macros.zig");
pub const ast = @import("ast.zig");
pub const parser = @import("parser.zig");
pub const layout = @import("layout.zig");
pub const flatten = @import("flatten.zig");

pub const Diagnostics = diag.Diagnostics;
pub const Diagnostic = diag.Diagnostic;
pub const Drawing = draw.Drawing;
pub const Color = draw.Color;
pub const Matrix = draw.Matrix;
pub const Pixmap = draw.Pixmap;
pub const Macros = macros.Macros;
pub const Limits = parser.Limits;

pub const Style = enum { display, text };

pub const FontPair = struct {
    math_font: []const u8,
    text_font: []const u8,
    sans_font: []const u8 = "Segoe UI",
    mono_font: []const u8 = "Consolas",
};

pub const default_font_pairs = [_]FontPair{
    .{ .math_font = "Cambria Math", .text_font = "Cambria" },
    .{ .math_font = "Latin Modern Math", .text_font = "Latin Modern Roman", .sans_font = "Latin Modern Sans", .mono_font = "Latin Modern Mono" },
    .{ .math_font = "STIX Two Math", .text_font = "STIX Two Text" },
    .{ .math_font = "NewComputerModern Math", .text_font = "NewComputerModern", .sans_font = "NewComputerModern Sans", .mono_font = "NewComputerModern Mono" },
    .{ .math_font = "NewComputerModernMath", .text_font = "NewComputerModern", .sans_font = "NewComputerModern Sans", .mono_font = "NewComputerModern Mono" },
    .{ .math_font = "DejaVu Math TeX Gyre", .text_font = "DejaVu Serif", .sans_font = "DejaVu Sans", .mono_font = "DejaVu Sans Mono" },
    .{ .math_font = "Libertinus Math", .text_font = "Libertinus Serif" },
    .{ .math_font = "Fira Math", .text_font = "Fira Sans" },
    .{ .math_font = "Noto Sans Math", .text_font = "Noto Sans" },
};

/// Host-owned shared state: DirectWrite access, font cache (installed + private files), and
/// math-to-text font pairing table.
pub const Context = struct {
    fonts: font.Fonts,
    text_pairs: []const FontPair,

    pub const Options = struct {
        /// An IDWriteFactory (any version >= 2) the host already has; null creates one.
        dwrite: ?*anyopaque = null,
        /// Private font files (.otf/.ttf) loaded before installed system fonts.
        font_files: []const []const u8 = &.{},
        /// Optional extra math→text font pairings checked before `default_font_pairs`.
        text_pairs: []const FontPair = &.{},
        aliases: []const [2][]const u8 = &.{},
    };

    pub fn init(gpa: std.mem.Allocator, options: Context.Options) font.Fonts.Error!Context {
        return .{
            .fonts = try font.Fonts.init(gpa, .{
                .dwrite = options.dwrite,
                .default_family = "Cambria",
                .font_files = options.font_files,
                .aliases = options.aliases,
            }),
            .text_pairs = options.text_pairs,
        };
    }

    pub fn deinit(self: *Context) void {
        self.fonts.deinit();
    }

    fn lookupPair(self: *const Context, math_font: []const u8) ?FontPair {
        for (self.text_pairs) |p| if (std.ascii.eqlIgnoreCase(p.math_font, math_font)) return p;
        for (default_font_pairs) |p| if (std.ascii.eqlIgnoreCase(p.math_font, math_font)) return p;
        return null;
    }
};

pub const Options = struct {
    style: Style = .display,
    font: []const u8 = "Cambria Math",
    /// Override for `\text{}`; null uses the paired text font for `font`.
    text_font: ?[]const u8 = null,
    /// DIPs.
    size: f32 = 16,
    color: Color = .black,
    macros: ?*const Macros = null,
    diagnostics: ?*Diagnostics = null,
    /// Optional maximum width (DIPs) for inline line breaking at relations/binary operators.
    max_width: ?f32 = null,
    /// Ignore print-only TeX commands (`\pagebreak`, `\displaybreak`, `\allowdisplaybreaks`, `\\*`, ...).
    ignore_print_only: bool = false,
    /// Draw glyphs as plain outlines (no hinting), useful for reference comparisons.
    outline_text: bool = false,
    limits: Limits = .{},
};

pub const Formula = struct {
    drawing: draw.Drawing,
    width: f32,
    ascent: f32,
    descent: f32,

    pub fn height(self: *const Formula) f32 {
        return self.ascent + self.descent;
    }

    pub fn deinit(self: *Formula) void {
        self.drawing.deinit();
    }
};

pub const Error = parser.Error || font.Fonts.Error || error{NoMathFont};

/// Typesets LaTeX `source` into a `Formula` (`Drawing` + baseline metrics).
/// Fails closed on syntax errors, unknown commands, or limit violations after recording diagnostics.
pub fn typeset(gpa: std.mem.Allocator, ctx: *Context, source: []const u8, options: Options) Error!Formula {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Parse (strict fail-closed).
    const root = try parser.parse(a, source, .{
        .macros = options.macros,
        .diagnostics = options.diagnostics,
        .ignore_print_only = options.ignore_print_only,
        .limits = options.limits,
    });

    // 2. Resolve math font with an OpenType MATH table (falling back to Cambria Math with diagnostic).
    const math_resolved = try resolveMathFont(ctx, options.font, options.diagnostics);

    // 3. Resolve paired text faces for `\text{}`.
    const text_faces = try resolveTextFaces(ctx, math_resolved.face.family, options.text_font, options.diagnostics);

    // 4. Layout.
    var eng: layout.Engine = .{
        .arena = a,
        .fonts = &ctx.fonts,
        .math_face = math_resolved.face,
        .mt = math_resolved.mt,
        .text_faces = text_faces,
        .base_size = options.size,
        .diagnostics = options.diagnostics,
    };
    const root_box = try eng.layout(root, .{
        .style = if (options.style == .display) .display else .text,
        .size = options.size,
        .max_width = options.max_width,
        .diagnostics = options.diagnostics,
    });

    // 5. Flatten into `draw.Drawing`.
    const flat = try flatten.flatten(gpa, root_box, .{
        .color = options.color,
        .outline_text = options.outline_text,
    });
    return .{
        .drawing = flat.drawing,
        .width = flat.width,
        .ascent = flat.ascent,
        .descent = flat.descent,
    };
}

const ResolvedMath = struct { face: *font.Face, mt: *const font.MathTable };

fn resolveMathFont(ctx: *Context, requested: []const u8, diags: ?*Diagnostics) Error!ResolvedMath {
    if (try ctx.fonts.family(requested, 400, .normal)) |f| {
        if (try ctx.fonts.mathTable(f)) |mt| return .{ .face = f, .mt = mt };
        diag.reportFallback(diags, .missing_font, .unknown, "font '{s}' has no OpenType MATH table", .{requested}, "using 'Cambria Math'", .{});
    } else if (!std.ascii.eqlIgnoreCase(requested, "Cambria Math")) {
        diag.reportFallback(diags, .missing_font, .unknown, "math font '{s}' is not installed", .{requested}, "using 'Cambria Math'", .{});
    }
    const fallback = try ctx.fonts.family("Cambria Math", 400, .normal) orelse return error.NoMathFont;
    const mt = try ctx.fonts.mathTable(fallback) orelse return error.NoMathFont;
    return .{ .face = fallback, .mt = mt };
}

fn resolveTextFaces(ctx: *Context, math_family: []const u8, override: ?[]const u8, diags: ?*Diagnostics) font.Fonts.Error!layout.TextFaces {
    const pair = ctx.lookupPair(math_family);
    const wanted = override orelse if (pair) |p| p.text_font else "Cambria";
    const sans_name = if (pair) |p| p.sans_font else "Segoe UI";
    const mono_name = if (pair) |p| p.mono_font else "Consolas";

    const reg = try ctx.fonts.family(wanted, 400, .normal) orelse blk: {
        // DirectWrite's WSS model merges the optical size from name ID 17 ("10 Regular")
        // into the family name ("Latin Modern Roman 10"), while some installs use "LM Roman 10".
        if (std.ascii.eqlIgnoreCase(wanted, "Latin Modern Roman")) {
            if (try ctx.fonts.family("Latin Modern Roman 10", 400, .normal)) |lm| break :blk lm;
            if (try ctx.fonts.family("LM Roman 10", 400, .normal)) |lm| break :blk lm;
        }
        if (std.ascii.eqlIgnoreCase(wanted, "NewComputerModern")) {
            if (try ctx.fonts.family("NewComputerModern 10", 400, .normal)) |ncm| break :blk ncm;
            if (try ctx.fonts.family("NewComputerModern10", 400, .normal)) |ncm| break :blk ncm;
        }
        const fb = try ctx.fonts.family("Cambria", 400, .normal) orelse
            try ctx.fonts.family("Segoe UI", 400, .normal) orelse return error.DirectWriteFailed;
        diag.reportFallback(diags, .missing_font, .unknown, "paired text font '{s}' is not installed", .{wanted}, "using '{s}'", .{fb.family});
        break :blk fb;
    };
    const bold = try ctx.fonts.family(reg.family, 700, .normal) orelse reg;
    const italic = try ctx.fonts.family(reg.family, 400, .italic) orelse reg;
    const sans = try ctx.fonts.family(sans_name, 400, .normal) orelse
        (if (std.ascii.eqlIgnoreCase(sans_name, "Latin Modern Sans")) try ctx.fonts.family("Latin Modern Sans 10", 400, .normal) else null) orelse
        (if (std.ascii.eqlIgnoreCase(sans_name, "NewComputerModern Sans")) try ctx.fonts.family("NewComputerModern Sans 10", 400, .normal) else null) orelse
        try ctx.fonts.family("Segoe UI", 400, .normal) orelse reg;
    const mono = try ctx.fonts.family(mono_name, 400, .normal) orelse
        (if (std.ascii.eqlIgnoreCase(mono_name, "Latin Modern Mono")) try ctx.fonts.family("Latin Modern Mono 10", 400, .normal) else null) orelse
        (if (std.ascii.eqlIgnoreCase(mono_name, "NewComputerModern Mono")) try ctx.fonts.family("NewComputerModern Mono 10", 400, .normal) else null) orelse
        try ctx.fonts.family("Consolas", 400, .normal) orelse reg;
    return .{ .regular = reg, .bold = bold, .italic = italic, .sans = sans, .mono = mono };
}

pub const RenderOptions = struct {
    /// Padding around the formula in pixels.
    padding: f32 = 4,
    /// Scale multiplier (e.g. 2.0 for 2x DPI).
    scale: f32 = 1.0,
    background: ?Color = null,
};

/// Typesets and renders a formula to a WARP pixmap (for CLIs and tests).
pub fn renderToPixels(
    gpa: std.mem.Allocator,
    ctx: *Context,
    renderer: *draw.Renderer,
    source: []const u8,
    options: Options,
    render_opts: RenderOptions,
) !Pixmap {
    var f = try typeset(gpa, ctx, source, options);
    defer f.deinit();
    const s = render_opts.scale;
    const pad = render_opts.padding;
    // Reject non-finite or oversized formula dimensions before `@intFromFloat` (e.g. `\hspace{nanem}` / `\rule{1e38em}{1em}`).
    const wf = f.width * s + pad * 2;
    const hf = (f.ascent + f.descent) * s + pad * 2;
    if (!std.math.isFinite(wf) or !std.math.isFinite(hf) or wf > 16384 or hf > 16384) return error.LimitExceeded;
    const pw: u32 = @intFromFloat(@max(1, @ceil(wf)));
    const ph: u32 = @intFromFloat(@max(1, @ceil(hf)));
    const m = Matrix.scale(s, s).then(Matrix.translate(pad, pad));
    return renderer.render(gpa, &f.drawing, pw, ph, m, render_opts.background);
}

test "typeset quadratic formula and render on WARP" {
    _ = colors;
    _ = symbols;
    _ = lexer;
    _ = macros;
    _ = parser;
    _ = layout;

    const gpa = std.testing.allocator;
    var ctx = try Context.init(gpa, .{});
    defer ctx.deinit();
    var diags: Diagnostics = .init(gpa);
    defer diags.deinit();

    var f = try typeset(gpa, &ctx, "x = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}", .{
        .style = .display,
        .font = "Cambria Math",
        .size = 24,
        .diagnostics = &diags,
    });
    defer f.deinit();
    try std.testing.expectEqual(0, diags.count());
    try std.testing.expect(f.width > 50);
    try std.testing.expect(f.ascent > 10);
    try std.testing.expect(f.descent > 5);
    try std.testing.expect(f.drawing.commands.items.len > 5);

    var r = try draw.Renderer.init(.{});
    defer r.deinit();
    var px = try renderToPixels(gpa, &ctx, &r, "\\sum_{k=1}^{n} k = \\frac{n(n+1)}{2}", .{
        .style = .display,
        .size = 24,
    }, .{ .background = .white });
    defer px.deinit(gpa);
    try std.testing.expect(px.width > 40 and px.height > 20);
}

test "unknown command fails closed with diagnostic" {
    const gpa = std.testing.allocator;
    var ctx = try Context.init(gpa, .{});
    defer ctx.deinit();
    var diags: Diagnostics = .init(gpa);
    defer diags.deinit();
    try std.testing.expectError(error.Unsupported, typeset(gpa, &ctx, "a + \\nosuchcmd", .{ .diagnostics = &diags }));
    try std.testing.expect(diags.has(.unsupported));
}
