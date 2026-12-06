//! The `Drawing`: what the SVG and math libraries produce. A flat list of commands in plain
//! data (paths, paints, glyph runs, groups), inspectable and testable without Direct2D.
//! `player.zig` plays it onto an ID2D1DeviceContext.

const std = @import("std");
const win = @import("win");
const g = @import("geometry.zig");
const player = @import("player.zig");
pub const filter = @import("filter.zig");

pub const Point = g.Point;
pub const Matrix = g.Matrix;
pub const Rect = g.Rect;
pub const Path = g.Path;
pub const FillRule = g.FillRule;

/// sRGB, straight (not premultiplied) alpha, 0..1.
pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1,

    pub const black: Color = .{ .r = 0, .g = 0, .b = 0 };
    pub const white: Color = .{ .r = 1, .g = 1, .b = 1 };
    pub const transparent: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

    pub fn rgb8(r: u8, gg: u8, b: u8) Color {
        return .{ .r = @as(f32, @floatFromInt(r)) / 255, .g = @as(f32, @floatFromInt(gg)) / 255, .b = @as(f32, @floatFromInt(b)) / 255 };
    }
    pub fn withAlpha(c: Color, a: f32) Color {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a * a };
    }
};

pub const Spread = enum(u8) { pad, reflect, repeat };

pub const Stop = struct { offset: f32, color: Color };

pub const Gradient = struct {
    kind: Kind,
    /// Linear: start and end. Radial: centre and focal point.
    p1: Point,
    p2: Point,
    /// Radial: radius (in gradient space), and the focal circle's radius (SVG 2 `fr`).
    r: f32 = 0,
    fr: f32 = 0,
    spread: Spread = .pad,
    /// Gradient space to user space (gradientTransform, objectBoundingBox mapping).
    transform: Matrix = .identity,
    stops: []const Stop,

    pub const Kind = enum(u8) { linear, radial };
};

pub const Paint = union(enum) {
    solid: Color,
    /// Index into `Drawing.gradients`.
    gradient: u32,
    /// Index into `Drawing.patterns`.
    pattern: u32,
};

pub const LineCap = enum(u8) { butt, round, square };
pub const LineJoin = enum(u8) { miter, round, bevel };

pub const Stroke = struct {
    width: f32 = 1,
    cap: LineCap = .butt,
    join: LineJoin = .miter,
    miter_limit: f32 = 4,
    /// In user units (not multiples of the width, as Direct2D wants; the player converts).
    dashes: []const f32 = &.{},
    dash_offset: f32 = 0,
    /// `vector-effect: non-scaling-stroke`: the width is in the drawing's outer coordinate
    /// system, not affected by the command's transform.
    non_scaling: bool = false,
};

pub const GlyphOffset = win.d2d.GlyphOffset;

pub const GlyphRun = struct {
    /// Index into `Drawing.faces`.
    face: u32,
    em_size: f32,
    origin: Point,
    glyphs: []const u16,
    advances: []const f32,
    /// Empty, or one per glyph.
    offsets: []const GlyphOffset = &.{},
    /// Right to left: the origin is the run's right end and glyphs advance leftward (they're
    /// in logical order, as shaped).
    rtl: bool = false,
    /// Glyphs turned 90° clockwise (vertical text), advancing down.
    sideways: bool = false,
};

/// Decoded pixels: premultiplied BGRA, rows of `width * 4` bytes.
pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []const u8,
};

/// A pattern: its tile's drawing, repeated.
pub const Pattern = struct {
    /// The tile is (0, 0, width, height) in pattern space; content outside it is cut off.
    width: f32,
    height: f32,
    /// Pattern space to user space (patternTransform and the tile's position).
    transform: Matrix,
    /// The tile's drawing, in pattern space.
    commands: []const Command,
};

/// A clip: the union of its items, intersected with `parent`'s clip if any (`clip-path` on a
/// `<clipPath>`). Item paths keep their own fill rule (`clip-rule`).
pub const Clip = struct {
    items: []const ClipItem,
    parent: ?u32 = null,
};
pub const ClipItem = struct {
    /// Index into `Drawing.paths`.
    path: u32,
    /// Path coordinates to the coordinates of the group the clip is applied to.
    transform: Matrix = .identity,
    /// The item's own clip (clip-path on a child of <clipPath>), index into
    /// `Drawing.clips`, with `clip_transform` from that clip's coordinates.
    clip: ?u32 = null,
    clip_transform: Matrix = .identity,
};

pub const Command = union(enum) {
    fill: Fill,
    stroke: StrokeCmd,
    glyphs: Glyphs,
    image: ImageCmd,
    /// Starts a group composited as a whole: with opacity and/or a clip. Balanced by `pop`.
    push: Group,
    pop,
    /// Starts content that a filter applies to. Balanced by `pop_filter`.
    push_filter: FilterGroup,
    pop_filter,
    /// Masked content: `push_mask`, the content, `mask_content`, the mask's own drawing,
    /// `pop_mask`. The content is drawn with the mask's luminance (or alpha) as its alpha.
    push_mask: MaskGroup,
    mask_content,
    pop_mask,
    /// Content blended with what's below it (mix-blend-mode): the backdrop is everything
    /// drawn before it in the enclosing group (a `push`, filtered or masked content, or the
    /// whole drawing). Balanced by `pop_blend`.
    push_blend: BlendGroup,
    pop_blend,

    pub const Fill = struct { path: u32, paint: Paint, opacity: f32 = 1, transform: Matrix = .identity };
    pub const StrokeCmd = struct { path: u32, paint: Paint, opacity: f32 = 1, stroke: u32, transform: Matrix = .identity };
    pub const Glyphs = struct {
        run: u32,
        paint: Paint,
        opacity: f32 = 1,
        transform: Matrix = .identity,
        /// Drawn as plain outlines (no hinting or text gamma: text-rendering
        /// geometricPrecision), rather than as DirectWrite renders text by default.
        outline: bool = false,
    };
    pub const ImageCmd = struct {
        /// Index into `Drawing.images`.
        image: u32,
        /// Where the whole image goes, in the command's coordinates.
        dest: Rect,
        opacity: f32 = 1,
        /// Nearest-neighbour sampling (`image-rendering: pixelated`).
        nearest: bool = false,
        transform: Matrix = .identity,
    };
    pub const BlendGroup = struct { mode: @import("filter.zig").BlendMode };
    pub const MaskGroup = struct {
        /// Index into `Drawing.masks`.
        mask: u32,
        /// The masked element's user space (where the mask region is).
        transform: Matrix = .identity,
    };
    pub const FilterGroup = struct {
        /// Index into `Drawing.filters`.
        filter: u32,
        /// The filtered element's user space (where the filter's numbers are).
        transform: Matrix = .identity,
    };
    pub const Group = struct {
        opacity: f32 = 1,
        /// Index into `Drawing.clips`.
        clip: ?u32 = null,
        /// The coordinate system the clip is in.
        transform: Matrix = .identity,
    };
};

/// See `Drawing.cost`.
pub const Cost = struct {
    paths: u32,
    glyphs: u64 = 0,
    images: u32 = 0,
    image_pixels: u64 = 0,
    filters: u32 = 0,
    /// Total filter-region area, in drawing units squared.
    filter_area: f64 = 0,
    /// The largest blur or morphology radius, in drawing units.
    max_blur: f32 = 0,
    masks: u32 = 0,
    blends: u32 = 0,

    /// Whether a fast `.draft` pass is worth drawing before the full one at `scale` (output
    /// pixels per drawing unit): when filters or blends would make the full pass slow.
    /// Plain drawings render quickly enough that two passes would cost more than they save.
    pub fn draftWorthwhile(c: Cost, scale: f32) bool {
        const k: f64 = scale;
        return c.blends > 0 or c.filter_area * k * k > 256 * 256 or c.max_blur * scale > 8 or
            (c.filters > 0 and c.paths > 2000);
    }
};

pub const Drawing = struct {
    arena: std.heap.ArenaAllocator,
    /// The viewport the drawing was built for, in CSS px (DIPs).
    width: f32 = 0,
    height: f32 = 0,
    commands: std.ArrayList(Command) = .empty,
    paths: std.ArrayList(Path) = .empty,
    strokes: std.ArrayList(Stroke) = .empty,
    gradients: std.ArrayList(Gradient) = .empty,
    clips: std.ArrayList(Clip) = .empty,
    runs: std.ArrayList(GlyphRun) = .empty,
    images: std.ArrayList(Image) = .empty,
    filters: std.ArrayList(filter.Filter) = .empty,
    masks: std.ArrayList(filter.Mask) = .empty,
    patterns: std.ArrayList(Pattern) = .empty,
    /// IDWriteFontFace pointers, AddRef'd; released by deinit.
    faces: std.ArrayList(*win.dwrite.FontFace) = .empty,
    /// Device-independent Direct2D resources made by the player, reused across draws.
    cache: player.Cache = .{},

    pub fn init(gpa: std.mem.Allocator) Drawing {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Drawing) void {
        self.cache.deinit(self.arena.child_allocator);
        for (self.faces.items) |f| win.release(f);
        self.arena.deinit();
        self.* = undefined;
    }

    /// The allocator for data the drawing owns (paths, stops, dashes, glyphs).
    pub fn allocator(self: *Drawing) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn addPath(self: *Drawing, p: Path) !u32 {
        try self.paths.append(self.allocator(), p);
        return @intCast(self.paths.items.len - 1);
    }
    pub fn addStroke(self: *Drawing, s: Stroke) !u32 {
        try self.strokes.append(self.allocator(), s);
        return @intCast(self.strokes.items.len - 1);
    }
    pub fn addGradient(self: *Drawing, gr: Gradient) !u32 {
        try self.gradients.append(self.allocator(), gr);
        return @intCast(self.gradients.items.len - 1);
    }
    pub fn addClip(self: *Drawing, c: Clip) !u32 {
        try self.clips.append(self.allocator(), c);
        return @intCast(self.clips.items.len - 1);
    }
    pub fn addPattern(self: *Drawing, p: Pattern) !u32 {
        try self.patterns.append(self.allocator(), p);
        return @intCast(self.patterns.items.len - 1);
    }
    pub fn addMask(self: *Drawing, m: filter.Mask) !u32 {
        try self.masks.append(self.allocator(), m);
        return @intCast(self.masks.items.len - 1);
    }
    pub fn addFilter(self: *Drawing, f: filter.Filter) !u32 {
        try self.filters.append(self.allocator(), f);
        return @intCast(self.filters.items.len - 1);
    }
    pub fn addImage(self: *Drawing, img: Image) !u32 {
        try self.images.append(self.allocator(), img);
        return @intCast(self.images.items.len - 1);
    }
    pub fn addRun(self: *Drawing, r: GlyphRun) !u32 {
        try self.runs.append(self.allocator(), r);
        return @intCast(self.runs.items.len - 1);
    }
    /// Adds (AddRefs) a font face, or returns the index it already has.
    pub fn addFace(self: *Drawing, face: *win.dwrite.FontFace) !u32 {
        for (self.faces.items, 0..) |f, i| if (f == face) return @intCast(i);
        // Reserve before AddRef so OOM cannot leak an extra COM reference.
        try self.faces.ensureUnusedCapacity(self.allocator(), 1);
        self.faces.appendAssumeCapacity(win.addRef(face));
        return @intCast(self.faces.items.len - 1);
    }
    pub fn add(self: *Drawing, c: Command) !void {
        try self.commands.append(self.allocator(), c);
    }

    /// Plays the drawing onto `dc` (between the host's BeginDraw and EndDraw), with
    /// `transform` mapping the drawing's coordinates (CSS px) to the target's (DIPs).
    /// Device-independent resources are cached in the drawing; device-dependent ones are
    /// made per call, so a lost device needs nothing rebuilt here.
    pub fn draw(self: *Drawing, dc: *win.d2d.DeviceContext, transform: Matrix) player.Error!void {
        return player.play(self, dc, transform);
    }

    /// `draw` with a quality (`.draft` for fast previews) and limits on what it may cost.
    pub fn drawWith(self: *Drawing, dc: *win.d2d.DeviceContext, transform: Matrix, options: player.Options) player.Error!void {
        return player.playWith(self, dc, transform, options);
    }

    /// What drawing this costs, for a host deciding how to render it (a quick draft first,
    /// a lower resolution, a worker thread). Counts the top-level commands; areas are in
    /// the drawing's units squared, so multiply by the output scale squared for pixels.
    pub fn cost(self: *const Drawing) Cost {
        var c: Cost = .{ .paths = 0 };
        for (self.commands.items) |cmd| switch (cmd) {
            .fill, .stroke => c.paths += 1,
            .glyphs => |gl| c.glyphs += self.runs.items[gl.run].glyphs.len,
            .image => |im| {
                const img = self.images.items[im.image];
                c.images += 1;
                c.image_pixels += @as(u64, img.width) * img.height;
            },
            .push_filter => |fg| {
                const f = self.filters.items[fg.filter];
                const k = fg.transform.meanScale();
                c.filters += 1;
                c.filter_area += @as(f64, f.region.w * k) * @as(f64, f.region.h * k);
                for (f.primitives) |p| switch (p.op) {
                    .blur => |bl| c.max_blur = @max(c.max_blur, @max(bl.sx, bl.sy) * k),
                    .morphology => |m| c.max_blur = @max(c.max_blur, @max(m.rx, m.ry) * k),
                    else => {},
                };
            },
            .push_mask => c.masks += 1,
            .push_blend => c.blends += 1,
            else => {},
        };
        return c;
    }

    /// Records the drawing into a new command list on `dc`'s device, for fast replay with
    /// `dc.drawImage`. The list is device-dependent: record again after RecreateTarget.
    pub fn record(self: *Drawing, dc: *win.d2d.DeviceContext, transform: Matrix) player.Error!*win.d2d.CommandList {
        return player.record(self, dc, transform);
    }
};

test "build a small drawing" {
    var d: Drawing = .init(std.testing.allocator);
    defer d.deinit();
    var b: g.PathBuilder = .{};
    try b.moveTo(d.allocator(), .{ .x = 0, .y = 0 });
    try b.lineTo(d.allocator(), .{ .x = 10, .y = 0 });
    try b.lineTo(d.allocator(), .{ .x = 10, .y = 10 });
    try b.close(d.allocator());
    const p = try d.addPath(try b.finish(d.allocator(), .nonzero));
    try d.add(.{ .fill = .{ .path = p, .paint = .{ .solid = .black } } });
    try std.testing.expectEqual(1, d.commands.items.len);
}
