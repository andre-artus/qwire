//! The `Drawing` (plain data: paths, paints, glyph runs, groups), its player onto an
//! ID2D1DeviceContext, and WARP rendering to pixels for tests and CLIs.

pub const geometry = @import("geometry.zig");
const drawing = @import("drawing.zig");
pub const player = @import("player.zig");
pub const warp = @import("warp.zig");

pub const Point = geometry.Point;
pub const Matrix = geometry.Matrix;
pub const Rect = geometry.Rect;
pub const Fit = geometry.Fit;
pub const fitTransform = geometry.fitTransform;
pub const Path = geometry.Path;
pub const PathBuilder = geometry.PathBuilder;
pub const Verb = geometry.Verb;
pub const FillRule = geometry.FillRule;

pub const Drawing = drawing.Drawing;
pub const Color = drawing.Color;
pub const Paint = drawing.Paint;
pub const Gradient = drawing.Gradient;
pub const Stop = drawing.Stop;
pub const Spread = drawing.Spread;
pub const Stroke = drawing.Stroke;
pub const LineCap = drawing.LineCap;
pub const LineJoin = drawing.LineJoin;
pub const GlyphRun = drawing.GlyphRun;
pub const Image = drawing.Image;
pub const Pattern = drawing.Pattern;
pub const GlyphOffset = drawing.GlyphOffset;
pub const Clip = drawing.Clip;
pub const ClipItem = drawing.ClipItem;
pub const Command = drawing.Command;
pub const filter = drawing.filter;
pub const Filter = filter.Filter;

pub const Renderer = warp.Renderer;
pub const RenderOptions = warp.RenderOptions;
pub const Quality = player.Quality;
pub const DrawOptions = player.Options;
pub const DrawLimits = player.Limits;
pub const Cost = drawing.Cost;
pub const Pixmap = warp.Pixmap;

test {
    _ = geometry;
    _ = drawing;
    _ = player;
    _ = warp;
    _ = filter;
}
