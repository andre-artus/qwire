//! qwire's SVG renderer: static SVG to a Direct2D `Drawing`, with CSS and theming.
//!
//!     var ctx = try svg.Context.init(gpa, .{});
//!     defer ctx.deinit();
//!     var diags: svg.Diagnostics = .init(gpa);
//!     defer diags.deinit();
//!     var doc = try svg.Document.parse(gpa, bytes, .{ .diagnostics = &diags });
//!     defer doc.deinit();
//!     var drawing = try doc.build(gpa, &ctx, .{ .theme = .{ .color_scheme = .dark }, .diagnostics = &diags });
//!     defer drawing.deinit();
//!     try drawing.draw(device_context, transform);
//!
//! Parse, build and draw are separate: a Document builds many times (sizes, themes); a
//! Drawing draws many times at any transform. Parse and build can run on a worker thread.

const std = @import("std");
const diag = @import("diag");
const draw = @import("draw");
const font = @import("font");
const win = @import("win");
const css = @import("css");
const document = @import("document.zig");
const render = @import("render.zig");
const style = @import("style.zig");
const probe = @import("probe.zig");
const host_style = @import("host_style.zig");

pub const Diagnostics = diag.Diagnostics;
pub const Diagnostic = diag.Diagnostic;
pub const Drawing = draw.Drawing;
pub const Color = draw.Color;
pub const Matrix = draw.Matrix;
pub const Theme = style.Theme;
/// A host page's stylesheet evaluated into host variables, text colour and background for
/// the SVGs it shows (see host_style.zig).
pub const HostStyle = host_style.HostStyle;
pub const ColorScheme = css.ColorScheme;
pub const Limits = document.Limits;
pub const ParseOptions = document.ParseOptions;
pub const BuildOptions = render.Options;
/// The size an SVG declares, read from its root tag without parsing (see `probeSize`).
pub const Probe = probe.Probe;
pub const probeSize = probe.probeSize;
pub const Resolver = render.Resolver;
pub const GenericFamilies = font.GenericFamilies;
pub const Pixmap = draw.Pixmap;
pub const Renderer = draw.Renderer;
/// Drawing quality (`.draft` for fast previews), limits and cost: see `draw`.
pub const Quality = draw.Quality;
pub const DrawOptions = draw.DrawOptions;
pub const DrawLimits = draw.DrawLimits;
pub const Cost = draw.Cost;
pub const Fit = draw.Fit;
pub const fitTransform = draw.fitTransform;

/// Host-owned shared state: DirectWrite access, the font cache, the generic-family table.
/// One per process is typical; safe to share between threads building different documents.
pub const Context = struct {
    fonts: font.Fonts,
    /// For `<image>`; null if WIC couldn't be created (COM not initialised on this thread).
    wic: ?*win.wic.Factory,

    pub const Options = struct {
        /// An IDWriteFactory the host already has (mdview passes its own); null creates one.
        dwrite: ?*anyopaque = null,
        generic: GenericFamilies = .{},
        default_family: []const u8 = "Times New Roman",
        /// Families tried before the system fallback (see font.Options.fallback).
        fallback: []const []const u8 = &.{},
        /// Family names standing for other installed families (see font.Options.aliases).
        aliases: []const [2][]const u8 = &.{},
        /// Font files the host brings, found before installed fonts (see font.Options.font_files).
        font_files: []const []const u8 = &.{},
    };

    /// COM must be initialised on the thread (CoInitializeEx) for `<image>` support.
    pub fn init(gpa: std.mem.Allocator, options: Options) font.Fonts.Error!Context {
        return .{
            .fonts = try font.Fonts.init(gpa, .{ .dwrite = options.dwrite, .generic = options.generic, .default_family = options.default_family, .fallback = options.fallback, .aliases = options.aliases, .font_files = options.font_files }),
            .wic = win.wic.Factory.create() catch null,
        };
    }

    pub fn deinit(self: *Context) void {
        if (self.wic) |w| win.release(w);
        self.fonts.deinit();
    }
};

pub const Document = struct {
    inner: document.Document,

    pub const Error = document.Document.Error;

    /// Parses SVG bytes. Invalid content inside a valid document is reported and handled as
    /// the specs say; only a document that isn't SVG at all is an error.
    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, options: ParseOptions) Error!Document {
        return .{ .inner = try document.Document.parse(gpa, bytes, options) };
    }

    pub fn deinit(self: *Document) void {
        self.inner.deinit();
    }

    /// The size in CSS px: from width/height, else the viewBox, else 300 × 150. No styling.
    pub fn intrinsicSize(self: *const Document) [2]f32 {
        return render.intrinsicSize(&self.inner);
    }

    /// The `title` element's text, for accessibility, or null.
    pub fn title(self: *const Document) ?[]const u8 {
        var it = self.inner.children(self.inner.root);
        while (it.next()) |c| if (self.inner.tag(c) == .title) {
            var t = self.inner.children(c);
            while (t.next()) |x| if (self.inner.tag(x) == .text_node) return self.inner.text(x);
        };
        return null;
    }

    /// Builds the drawing for a theme and viewport.
    pub fn build(self: *const Document, gpa: std.mem.Allocator, ctx: *Context, options: BuildOptions) render.Error!Drawing {
        return render.build(&self.inner, gpa, &ctx.fonts, ctx.wic, options);
    }
};

pub const RenderOptions = struct {
    theme: Theme = .{},
    /// Output size in pixels; null uses the intrinsic size (rounded up). If only one is given
    /// the other keeps the aspect ratio.
    width: ?u32 = null,
    height: ?u32 = null,
    background: ?Color = null,
    diagnostics: ?*Diagnostics = null,
    resolver: ?Resolver = null,
    /// See BuildOptions.outline_text.
    outline_text: bool = false,
    /// `.draft` skips filter effects and blend modes (a fast preview).
    quality: Quality = .normal,
    limits: DrawLimits = .{},
};

/// Parses nothing: builds `doc` and draws it into pixels on a WARP device (tests, CLIs).
pub fn renderToPixels(gpa: std.mem.Allocator, ctx: *Context, renderer: *draw.Renderer, doc: *const Document, options: RenderOptions) !Pixmap {
    const size = doc.intrinsicSize();
    // Guard zero/non-finite intrinsic sizes before scaling or `@intFromFloat`.
    if (!std.math.isFinite(size[0]) or !std.math.isFinite(size[1]) or !(size[0] > 0) or !(size[1] > 0)) return error.LimitExceeded;
    var w: f32 = size[0];
    var h: f32 = size[1];
    if (options.width) |pw| {
        const fw: f32 = @floatFromInt(pw);
        h = if (options.height) |ph| @floatFromInt(ph) else h * fw / w;
        w = fw;
    } else if (options.height) |ph| {
        const fh: f32 = @floatFromInt(ph);
        w = w * fh / h;
        h = fh;
    }
    if (!std.math.isFinite(w) or !std.math.isFinite(h) or !(w > 0) or !(h > 0) or w > 16384 or h > 16384) return error.LimitExceeded;
    var drawing = try doc.build(gpa, ctx, .{ .theme = options.theme, .viewport = size, .diagnostics = options.diagnostics, .resolver = options.resolver, .outline_text = options.outline_text });
    defer drawing.deinit();
    const pw: u32 = @intFromFloat(@max(1, @ceil(w)));
    const ph: u32 = @intFromFloat(@max(1, @ceil(h)));
    if (pw > 16384 or ph > 16384) return error.LimitExceeded;
    const data = try gpa.alloc(u8, @as(usize, pw) * ph * 4);
    errdefer gpa.free(data);
    try renderer.renderInto(&drawing, data, @as(usize, pw) * 4, pw, ph, Matrix.scale(w / size[0], h / size[1]), .{
        .background = options.background,
        .draw = .{ .quality = options.quality, .limits = options.limits, .diagnostics = options.diagnostics },
    });
    return .{ .width = pw, .height = ph, .data = data };
}

test {
    _ = @import("names.zig");
    _ = @import("attrs.zig");
    _ = document;
    _ = @import("tests.zig");
    _ = @import("text.zig");
    _ = probe;
    _ = host_style;
}
