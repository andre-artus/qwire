//! End-to-end tests: parse → style → build → draw on WARP, checking pixels and diagnostics.

const std = @import("std");
const svg = @import("root.zig");
const draw = @import("draw");
const diag = @import("diag");
const win = @import("win");
const testing = std.testing;

const Fixture = struct {
    ctx: svg.Context,
    renderer: draw.Renderer,
    diags: diag.Diagnostics,

    fn init() !Fixture {
        // WIC (for <image>) needs COM on this thread, as hosts must do too.
        _ = win.base.CoInitializeEx(null, win.base.COINIT_MULTITHREADED);
        return .{
            .ctx = try svg.Context.init(testing.allocator, .{}),
            .renderer = try draw.Renderer.init(.{}),
            .diags = .init(testing.allocator),
        };
    }
    fn deinit(f: *Fixture) void {
        f.diags.deinit();
        f.renderer.deinit();
        f.ctx.deinit();
    }

    fn render(f: *Fixture, src: []const u8, theme: svg.Theme) !svg.Pixmap {
        var doc = try svg.Document.parse(testing.allocator, src, .{ .diagnostics = &f.diags });
        defer doc.deinit();
        return svg.renderToPixels(testing.allocator, &f.ctx, &f.renderer, &doc, .{ .theme = theme, .diagnostics = &f.diags });
    }
};

/// Straight RGBA at (x, y) from premultiplied BGRA.
fn px(p: svg.Pixmap, x: usize, y: usize) [4]u8 {
    const i = (y * p.width + x) * 4;
    const a = p.data[i + 3];
    if (a == 0) return .{ 0, 0, 0, 0 };
    const un = struct {
        fn f(c: u8, al: u8) u8 {
            return @intCast(@min(255, (@as(u32, c) * 255 + al / 2) / al));
        }
    }.f;
    return .{ un(p.data[i + 2], a), un(p.data[i + 1], a), un(p.data[i], a), a };
}

fn expectColor(want: [4]u8, got: [4]u8) !void {
    for (want, got) |w, g| {
        if (@abs(@as(i32, w) - @as(i32, g)) > 3) {
            std.debug.print("want {any}, got {any}\n", .{ want, got });
            return error.TestExpectedEqual;
        }
    }
}

const head = "<svg xmlns='http://www.w3.org/2000/svg' xmlns:xlink='http://www.w3.org/1999/xlink' width='20' height='20'>";

test "fill, stroke, viewBox" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render("<svg xmlns='http://www.w3.org/2000/svg' width='20' height='20' viewBox='0 0 10 10'><rect x='1' y='1' width='8' height='8' fill='red' stroke='blue' stroke-width='1'/></svg>", .{});
    defer p.deinit(testing.allocator);
    try testing.expectEqual(20, p.width);
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 10, 10));
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 2, 10)); // stroke at x=1 (scaled ×2)
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 0, 0));
}

test "stylesheet, specificity, presentation attributes" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(head ++
        \\<style>rect { fill: green } #a { fill: blue }</style>
        \\<rect id='a' width='10' height='20' fill='red'/>
        \\<rect x='10' width='10' height='20' fill='red' style='fill: yellow'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 5, 10));
    try expectColor(.{ 255, 255, 0, 255 }, px(p, 15, 10));
}

test "theming: light-dark, prefers-color-scheme, currentColor, host variables" {
    var f = try Fixture.init();
    defer f.deinit();
    const src = head ++
        \\<style>@media (prefers-color-scheme: dark) { .m { fill: white } }</style>
        \\<g style='color-scheme: light dark'>
        \\  <rect width='5' height='20' fill='light-dark(red, lime)'/>
        \\</g>
        \\<rect x='5' width='5' height='20' fill='light-dark(red, lime)'/>
        \\<rect class='m' x='10' width='5' height='20' fill='black'/>
        \\<rect x='15' width='5' height='10' fill='currentColor'/>
        \\<rect x='15' y='10' width='5' height='10' fill='var(--accent, black)'/>
        \\</svg>
    ;
    const theme: svg.Theme = .{
        .color_scheme = .dark,
        .current_color = .{ .r = 0, .g = 0, .b = 1 },
        .variables = &.{.{ .name = "accent", .value = "#ff00ff" }},
    };
    var p = try f.render(src, theme);
    defer p.deinit(testing.allocator);
    try expectColor(.{ 0, 255, 0, 255 }, px(p, 2, 10)); // color-scheme allows dark
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 7, 10)); // no color-scheme: light value
    try expectColor(.{ 255, 255, 255, 255 }, px(p, 12, 10));
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 17, 5));
    try expectColor(.{ 255, 0, 255, 255 }, px(p, 17, 15));

    var q = try f.render(src, .{});
    defer q.deinit(testing.allocator);
    try expectColor(.{ 255, 0, 0, 255 }, px(q, 2, 10));
    try expectColor(.{ 0, 0, 0, 255 }, px(q, 12, 10));
}

test "use, symbol, inheritance into the instance" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(head ++
        \\<defs><rect id='r' width='10' height='10'/><symbol id='s' viewBox='0 0 1 1'><rect width='1' height='1' fill='blue'/></symbol></defs>
        \\<use href='#r' fill='lime'/>
        \\<use xlink:href='#s' x='10' y='10' width='10' height='10'/>
        \\<use href='#missing'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 0, 255, 0, 255 }, px(p, 5, 5));
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 15, 15));
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 15, 5));
    try testing.expect(f.diags.has(.reference));
}

test "legacy rgba() can't mix numbers and percentages; an objectBoundingBox paint on a line uses its fallback" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(head ++
        \\<linearGradient id='g'><stop offset='0' stop-color='red'/><stop offset='1' stop-color='blue'/></linearGradient>
        \\<rect width='10' height='10' fill='rgba(0, 50%, 0, 1)'/>
        \\<rect x='10' width='10' height='10' fill='rgb(0 50% 0)'/>
        \\<line x1='0' y1='15' x2='20' y2='15' stroke='url(#g) lime' stroke-width='4'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 0, 0, 0, 255 }, px(p, 5, 5)); // invalid: the initial fill, black
    try expectColor(.{ 0, 128, 0, 255 }, px(p, 15, 5)); // the modern syntax mixes them
    try expectColor(.{ 0, 255, 0, 255 }, px(p, 10, 15)); // no box for the gradient: lime
}

test "root background-color paints the canvas; a use containing its target draws nothing" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(
        \\<svg xmlns='http://www.w3.org/2000/svg' width='20' height='20' style='background-color: blue'>
        \\<g id='g'><use href='#g' x='5'/><rect width='5' height='5' fill='red'/></g>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 15, 15)); // the background
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 2, 2)); // the group's own rect
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 7, 2)); // no copy from the cyclic use
}

test "use cycles are broken" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(head ++ "<use id='a' href='#b'/><use id='b' href='#a'/><g id='g'><use href='#g'/></g></svg>", .{});
    defer p.deinit(testing.allocator);
    try testing.expect(f.diags.has(.reference));
}

test "linear gradient with objectBoundingBox, group opacity, clip path" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(head ++
        \\<linearGradient id='g'><stop offset='0' stop-color='black'/><stop offset='1' stop-color='white'/></linearGradient>
        \\<clipPath id='c'><rect x='0' y='10' width='20' height='10'/></clipPath>
        \\<rect width='20' height='10' fill='url(#g)'/>
        \\<g opacity='0.5' clip-path='url(#c)'><rect width='20' height='20' fill='red'/></g>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    const left = px(p, 1, 5);
    const right = px(p, 18, 5);
    try testing.expect(left[0] < 40 and right[0] > 215);
    try expectColor(.{ 255, 0, 0, 128 }, px(p, 10, 15)); // half-opaque red, clipped to the bottom
}

test "markers orient along the path" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(head ++
        \\<marker id='m' markerWidth='4' markerHeight='4' refX='0' refY='2' orient='auto' markerUnits='userSpaceOnUse'>
        \\  <rect width='4' height='4' fill='blue'/></marker>
        \\<path d='M2 10 L10 10 L10 18' stroke='none' marker-end='url(#m)'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    // The end marker points down (90°): the rect extends below (10,18), centred on x=10.
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 10, 19));
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 13, 15));
}

test "text draws and font substitution is reported" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(
        \\<svg xmlns='http://www.w3.org/2000/svg' width='60' height='20'>
        \\<text x='2' y='16' font-family='Arial' font-size='16' fill='black'>A₁∠</text>
        \\<text x='58' y='16' font-family='Not A Real Font, Arial' text-anchor='end' font-size='4'>x</text>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    var ink: usize = 0;
    var i: usize = 3;
    while (i < p.data.len) : (i += 4) if (p.data[i] > 128) {
        ink += 1;
    };
    try testing.expect(ink > 20);
    try testing.expect(f.diags.has(.font_substitution)); // Arial has no ∠
    try testing.expect(f.diags.has(.missing_font));
}

test "unsupported features are reported, not silent" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(head ++
        \\<filter id='f'><feGaussianBlur stdDeviation='2'/></filter>
        \\<rect width='10' height='10' filter='url(#f)'/>
        \\<foreignObject width='10' height='10'/>
        \\<blink/>
        \\<path d='M0 0 L 10 10 Q'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try testing.expect(f.diags.has(.unsupported));
    try testing.expect(f.diags.has(.syntax));
}

test "intrinsic size" {
    const Case = struct { src: []const u8, w: f32, h: f32 };
    for ([_]Case{
        .{ .src = "<svg xmlns='http://www.w3.org/2000/svg' width='2in' height='10'/>", .w = 192, .h = 10 },
        .{ .src = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 40 20'/>", .w = 40, .h = 20 },
        .{ .src = "<svg xmlns='http://www.w3.org/2000/svg' width='100' viewBox='0 0 40 20'/>", .w = 100, .h = 50 },
        .{ .src = "<svg xmlns='http://www.w3.org/2000/svg'/>", .w = 300, .h = 150 },
    }) |c| {
        var doc = try svg.Document.parse(testing.allocator, c.src, .{});
        defer doc.deinit();
        const s = doc.intrinsicSize();
        try testing.expectApproxEqAbs(c.w, s[0], 0.01);
        try testing.expectApproxEqAbs(c.h, s[1], 0.01);
    }
}

test "image from a data URI, with transform-origin" {
    var f = try Fixture.init();
    defer f.deinit();
    const gpa = testing.allocator;
    // A 2x2 PNG: red, green / blue, white.
    var pixels = [_]u8{ 0, 0, 255, 255, 0, 255, 0, 255, 255, 0, 0, 255, 255, 255, 255, 255 };
    const png = try f.ctx.wic.?.encodePng(gpa, .{ .width = 2, .height = 2, .data = &pixels });
    defer gpa.free(png);
    const b64 = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    defer gpa.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, png);
    const src = try std.fmt.allocPrint(gpa, head ++
        "<image width='20' height='20' style='image-rendering: pixelated' href='data:image/png;base64,{s}'/>" ++
        "<rect width='10' height='10' fill='black' transform='rotate(180)' transform-origin='10 10'/></svg>", .{b64});
    defer gpa.free(src);
    var p = try f.render(src, .{});
    defer p.deinit(gpa);
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 5, 5)); // top-left red
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 5, 15)); // bottom-left blue
    try expectColor(.{ 0, 0, 0, 255 }, px(p, 15, 15)); // rotated about (10,10) onto the white quadrant
}

test "SVG inside <image>: fitted, clipped by objectBoundingBox; relative m after a shape" {
    var f = try Fixture.init();
    defer f.deinit();
    const gpa = testing.allocator;
    // A 2:1 SVG (left half red, right half blue) meeting a 20x20 frame: drawn at y 5..15.
    // Its path starts with a relative m right after a circle; m is still from the origin.
    const src = head ++
        "<clipPath id='c' clipPathUnits='objectBoundingBox'><rect width='0.5' height='1'/></clipPath>" ++
        "<image width='20' height='20' clip-path='url(#c)' href=\"data:image/svg+xml;utf8," ++
        "%3Csvg xmlns='http://www.w3.org/2000/svg' width='40' height='20'%3E" ++
        "%3Ccircle cx='30' cy='10' r='1'/%3E%3Cpath d='m0 0h20v20h-20z' fill='red'/%3E" ++
        "%3Crect x='20' width='20' height='20' fill='blue'/%3E%3C/svg%3E\"/></svg>";
    var p = try f.render(src, .{});
    defer p.deinit(gpa);
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 5, 10));
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 5, 2)); // letterboxed
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 15, 10)); // blue half clipped away
    try testing.expectEqual(@as(usize, 0), f.diags.items.items.len);
}

test "text-decoration: an ancestor's lines take the text's paint, a tspan's its own" {
    var f = try Fixture.init();
    defer f.deinit();
    const gpa = testing.allocator;
    // Underline from the <g> (painted like the text: blue); line-through from the tspan
    // (red), drawn over the glyphs. Arial: underline about 0.1em below the baseline.
    const src =
        "<svg xmlns='http://www.w3.org/2000/svg' width='100' height='60'>" ++
        "<g fill='green' text-decoration='underline'><text x='5' y='40' font-family='Arial' font-size='40' fill='blue'>" ++
        "<tspan fill='red' text-decoration='line-through'>HHH</tspan></text></g></svg>";
    var p = try f.render(src, .{});
    defer p.deinit(gpa);
    var blue = false;
    for (41..47) |y| {
        const c = px(p, 30, y);
        if (c[3] > 200 and c[2] > 200 and c[0] < 40 and c[1] < 40) blue = true;
    }
    try testing.expect(blue);
    var red = false;
    for (20..36) |y| {
        const c = px(p, 30, y);
        if (c[3] > 200 and c[0] > 200 and c[1] < 40) red = true;
    }
    try testing.expect(red);
    try testing.expectEqual(@as(usize, 0), f.diags.items.items.len);
}

test "context-fill and context-stroke: markers, use, nested contexts" {
    var f = try Fixture.init();
    defer f.deinit();
    const gpa = testing.allocator;
    // The marker's square takes the line's stroke (blue). The inner <use>'s fill is
    // context-stroke of the outer <use> (red), which the rect then takes as context-fill.
    const src = head ++
        "<marker id='m' refX='2' refY='2' markerWidth='4' markerHeight='4' markerUnits='userSpaceOnUse'>" ++
        "<rect width='4' height='4' fill='context-stroke'/></marker>" ++
        "<path d='M3 3H8' stroke='blue' marker-start='url(#m)'/>" ++
        "<defs><rect id='r' x='10' y='10' width='8' height='8' fill='context-fill'/>" ++
        "<use id='u' href='#r' fill='context-stroke'/></defs>" ++
        "<use href='#u' stroke='red' fill='green'/>" ++
        "<rect x='12' y='2' width='6' height='6' fill='context-fill'/></svg>"; // no context: none
    var p = try f.render(src, .{});
    defer p.deinit(gpa);
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 2, 2));
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 14, 14));
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 15, 5));
    try testing.expectEqual(@as(usize, 0), f.diags.items.items.len);
}

test "clip-path on a child of clipPath clips what that child adds" {
    var f = try Fixture.init();
    defer f.deinit();
    // The left half's child is clipped to its top half; the right child isn't clipped.
    const src = head ++
        "<clipPath id='top'><rect width='20' height='10'/></clipPath>" ++
        "<clipPath id='c'><rect width='10' height='20' clip-path='url(#top)'/>" ++
        "<rect x='10' width='10' height='20'/></clipPath>" ++
        "<rect width='20' height='20' fill='green' clip-path='url(#c)'/></svg>";
    var p = try f.render(src, .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 0, 128, 0, 255 }, px(p, 5, 5));
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 5, 15));
    try expectColor(.{ 0, 128, 0, 255 }, px(p, 15, 15));
    try testing.expectEqual(@as(usize, 0), f.diags.items.items.len);
}

test "SVG 2 radial gradients: a focal point outside the circle makes a cone; equal circles paint nothing" {
    var f = try Fixture.init();
    defer f.deinit();
    // Focal point at (18, 10), end circle at (10, 10) r 5: a cone opening to the left.
    var p = try f.render(head ++
        \\<radialGradient id='g' gradientUnits='userSpaceOnUse' cx='10' cy='10' r='5' fx='18' fy='10'>
        \\<stop offset='0' stop-color='red'/><stop offset='1' stop-color='blue'/></radialGradient>
        \\<radialGradient id='e' fr='0.5'><stop offset='0' stop-color='red'/><stop offset='1' stop-color='blue'/></radialGradient>
        \\<rect width='20' height='15' fill='url(#g)'/>
        \\<rect y='15' width='5' height='5' fill='url(#e)'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 1, 10)); // past the end circle: the last stop
    try testing.expect(px(p, 10, 10)[3] == 255); // inside the cone
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 18, 2)); // beside the focal point: outside the cone
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 19, 10)); // behind it
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 2, 17)); // focal circle = end circle: nothing
    try testing.expectEqual(@as(usize, 0), f.diags.items.items.len);
}

test "gradient href: geometry only from the same kind; clipPath transform outside objectBoundingBox" {
    var f = try Fixture.init();
    defer f.deinit();
    // y2 on the radial gradient must not make the linear one vertical; the clip's translate
    // is in user units (10px), not bounding-box units.
    var p = try f.render(head ++
        \\<radialGradient id='r' y2='1' spreadMethod='pad'/>
        \\<linearGradient id='l' href='#r'><stop offset='0' stop-color='black'/><stop offset='1' stop-color='white'/></linearGradient>
        \\<rect width='20' height='10' fill='url(#l)'/>
        \\<clipPath id='c' clipPathUnits='objectBoundingBox' transform='translate(10 0)'><rect width='0.5' height='1'/></clipPath>
        \\<rect y='10' width='20' height='10' fill='blue' clip-path='url(#c)'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    const top_left = px(p, 1, 2);
    const bottom_left = px(p, 1, 8);
    try testing.expect(top_left[0] < 40 and bottom_left[0] < 40); // horizontal: same colour down the left edge
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 5, 15));
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 15, 15));
}

test "text is shaped: kerning narrows the line, font-kerning: none turns it off" {
    var f = try Fixture.init();
    defer f.deinit();
    // The same kerned string twice, end-anchored at x=190: the kerned line starts further right.
    // (font-kerning is CSS only: as an attribute it's ignored, as browsers ignore it.)
    var p = try f.render(
        \\<svg xmlns='http://www.w3.org/2000/svg' width='200' height='60'>
        \\<text x='190' y='25' font-family='Cambria' font-size='24' text-anchor='end'>AVAVAVAVAV</text>
        \\<text x='190' y='55' font-family='Cambria' font-size='24' text-anchor='end' style='font-kerning: none'>AVAVAVAVAV</text>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    const leftmost = struct {
        fn scan(pm: svg.Pixmap, y0: usize, y1: usize) usize {
            var best: usize = pm.width;
            for (y0..y1) |y| for (0..pm.width) |x| {
                if (pm.data[(y * pm.width + x) * 4 + 3] > 128) best = @min(best, x);
            };
            return best;
        }
    }.scan;
    const kerned = leftmost(p, 5, 30);
    const unkerned = leftmost(p, 35, 60);
    try testing.expect(kerned > unkerned + 5);
    try testing.expect(!f.diags.has(.invalid_value));
}

test "textLength: spacing and spacingAndGlyphs reach the length; an inner one wins" {
    var f = try Fixture.init();
    defer f.deinit();
    // Each line should end at x = 10 + 150 = 160; the third's outer 30 is ignored.
    var p = try f.render(
        \\<svg xmlns='http://www.w3.org/2000/svg' width='200' height='90'>
        \\<text x='10' y='25' font-family='Arial' font-size='20' textLength='150'>HHHH</text>
        \\<text x='10' y='55' font-family='Arial' font-size='20' textLength='150' lengthAdjust='spacingAndGlyphs'>HHHH</text>
        \\<text x='10' y='85' font-family='Arial' font-size='20' textLength='30'><tspan textLength='150'>HHHH</tspan></text>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    const extent = struct {
        fn scan(pm: svg.Pixmap, y0: usize, y1: usize) [2]usize {
            var lo: usize = pm.width;
            var hi: usize = 0;
            for (y0..y1) |y| for (0..pm.width) |x| {
                if (pm.data[(y * pm.width + x) * 4 + 3] > 128) {
                    lo = @min(lo, x);
                    hi = @max(hi, x);
                }
            };
            return .{ lo, hi };
        }
    }.scan;
    // H has side bearings of about 1.5 px at 20 px, unscaled for spacing.
    for ([_]usize{ 5, 35, 65 }) |y0| {
        const e = extent(p, y0, y0 + 25);
        try testing.expect(e[0] >= 10 and e[0] <= 14);
        try testing.expect(e[1] >= 155 and e[1] <= 160);
    }
    try testing.expectEqual(@as(usize, 0), f.diags.items.items.len);
}

test "vertical text: a column centred on x, CJK upright, Latin sideways" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(
        \\<svg xmlns='http://www.w3.org/2000/svg' width='200' height='200'>
        \\<text x='40' y='10' font-family='Yu Gothic' font-size='30' writing-mode='tb'>日本</text>
        \\<text x='120' y='10' font-family='Arial' font-size='30' writing-mode='tb'>HHHH</text>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    const Box = struct { x0: usize, x1: usize, y0: usize, y1: usize };
    const ink = struct {
        fn box(pm: svg.Pixmap, xa: usize, xb: usize) Box {
            var r: Box = .{ .x0 = pm.width, .x1 = 0, .y0 = pm.height, .y1 = 0 };
            for (0..pm.height) |y| for (xa..xb) |x| {
                if (pm.data[(y * pm.width + x) * 4 + 3] > 128) {
                    r = .{ .x0 = @min(r.x0, x), .x1 = @max(r.x1, x), .y0 = @min(r.y0, y), .y1 = @max(r.y1, y) };
                }
            };
            return r;
        }
    }.box;
    // Two upright ideographs: about 30 wide, 60 tall, centred on x = 40.
    const cjk = ink(p, 0, 80);
    try testing.expect(cjk.y1 - cjk.y0 > 45 and cjk.x1 - cjk.x0 < 32);
    try testing.expect(@abs(@as(f32, @floatFromInt(cjk.x0 + cjk.x1)) / 2 - 40) < 3);
    // Four sideways H's: a column about 22 wide (cap height), over 70 tall, centred near x = 120.
    const lat = ink(p, 80, 200);
    try testing.expect(lat.y1 - lat.y0 > 70 and lat.x1 - lat.x0 < 26);
    try testing.expect(@abs(@as(f32, @floatFromInt(lat.x0 + lat.x1)) / 2 - 120) < 6);
    try testing.expect(!f.diags.has(.unsupported));
}

test "colour fonts draw in colour" {
    var f = try Fixture.init();
    defer f.deinit();
    // Segoe UI Emoji (COLR): a grinning face is mostly yellow, though the fill is black.
    var p = try f.render(
        \\<svg xmlns='http://www.w3.org/2000/svg' width='60' height='60'>
        \\<text x='5' y='48' font-family='Segoe UI Emoji' font-size='48' fill='black'>&#x1F600;</text>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    var yellow: usize = 0;
    for (0..p.height) |y| for (0..p.width) |x| {
        const c = px(p, x, y);
        if (c[3] > 200 and c[0] > 180 and c[1] > 140 and c[2] < 100) yellow += 1;
    };
    try testing.expect(yellow > 200);
}

test "a textPath without a path draws nothing and doesn't split the text" {
    var f = try Fixture.init();
    defer f.deinit();
    // Centred on x = 100: with the textPath ignored, "HH HH" is one chunk, symmetric about it.
    var p = try f.render(
        \\<svg xmlns='http://www.w3.org/2000/svg' width='200' height='40'>
        \\<text x='100' y='30' font-family='Arial' font-size='20' text-anchor='middle'>HH<textPath>WWW</textPath>HH</text>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    var lo: usize = p.width;
    var hi: usize = 0;
    for (0..p.height) |y| for (0..p.width) |x| {
        if (p.data[(y * p.width + x) * 4 + 3] > 128) {
            lo = @min(lo, x);
            hi = @max(hi, x);
        }
    };
    try testing.expect(@abs(@as(f32, @floatFromInt(lo + hi)) / 2 - 100) < 2);
    try testing.expect(hi - lo < 60); // no room left for the W's
    try testing.expect(f.diags.has(.reference));
}

test "textPath: glyphs follow the path, text off its end isn't drawn" {
    var f = try Fixture.init();
    defer f.deinit();
    // A vertical path going down: glyphs are rotated 90° and placed along it.
    var p = try f.render(
        \\<svg xmlns='http://www.w3.org/2000/svg' width='40' height='100'>
        \\<path id='p' d='M20 5 V60'/>
        \\<text font-family='Arial' font-size='16'><textPath href='#p'>HHHHHHHHHHHHHHH</textPath></text>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    var top: usize = 100;
    var bottom: usize = 0;
    var min_x: usize = 40;
    for (0..100) |y| for (0..40) |x| {
        if (p.data[(y * 40 + x) * 4 + 3] > 128) {
            top = @min(top, y);
            bottom = @max(bottom, y);
            min_x = @min(min_x, x);
        }
    };
    try testing.expect(top >= 3 and top <= 8); // starts at the path's start
    try testing.expect(bottom <= 62); // nothing past the 55-unit path
    try testing.expect(min_x >= 3 and min_x <= 20); // rotated: glyphs extend left of the path
}

test "patterns: user-space tiles repeat, objectBoundingBox tiles follow the shape" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(head ++
        \\<pattern id='u' patternUnits='userSpaceOnUse' width='4' height='4'>
        \\  <rect width='2' height='4' fill='red'/><rect x='2' width='2' height='4' fill='blue'/></pattern>
        \\<pattern id='o' width='0.5' height='1'><rect width='5' height='10' fill='lime'/></pattern>
        \\<rect width='20' height='10' fill='url(#u)'/>
        \\<rect y='10' width='20' height='10' fill='url(#o)'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 1, 5));
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 3, 5));
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 13, 5)); // repeated every 4
    try expectColor(.{ 0, 255, 0, 255 }, px(p, 2, 15)); // left half of each 10-wide tile
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 7, 15));
    try expectColor(.{ 0, 255, 0, 255 }, px(p, 12, 15));
}

test "mix-blend-mode blends with the backdrop; isolation and opacity groups contain it" {
    var f = try Fixture.init();
    defer f.deinit();
    // Yellow backdrop. Cyan multiplied onto it gives green, except inside an isolated
    // group (no backdrop there: cyan stays cyan) and where the backdrop is transparent.
    var p = try f.render(
        \\<svg xmlns='http://www.w3.org/2000/svg' width='40' height='20'>
        \\<rect width='30' height='20' fill='yellow'/>
        \\<g><rect width='10' height='20' fill='cyan' style='mix-blend-mode: multiply'/></g>
        \\<g style='isolation: isolate'><rect x='10' width='10' height='20' fill='cyan' style='mix-blend-mode: multiply'/></g>
        \\<rect x='20' width='20' height='20' fill='cyan' style='mix-blend-mode: multiply' mix-blend-mode='normal'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 0, 255, 0, 255 }, px(p, 5, 10));
    try expectColor(.{ 0, 255, 255, 255 }, px(p, 15, 10));
    try expectColor(.{ 0, 255, 0, 255 }, px(p, 25, 10));
    try expectColor(.{ 0, 255, 255, 255 }, px(p, 35, 10));
    try testing.expectEqual(@as(usize, 0), f.diags.items.items.len);
}

test "masks: luminance, alpha, region, and under rotation plus scale" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(head ++
        \\<mask id='lum'><rect width='20' height='10' fill='white'/><rect y='10' width='20' height='10' fill='black'/></mask>
        \\<mask id='alpha' style='mask-type: alpha'><rect width='20' height='20' fill='black' fill-opacity='0.5'/></mask>
        \\<rect width='10' height='20' fill='red' mask='url(#lum)'/>
        \\<rect x='10' width='10' height='20' fill='blue' mask='url(#alpha)'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 5, 5)); // white mask: shown
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 5, 15)); // black mask (luminance 0): hidden
    try expectColor(.{ 0, 0, 255, 128 }, px(p, 15, 10)); // alpha mask: half

    // A clipped layer under rotate + scale (infinite layer bounds used to lose it).
    var q = try f.render(
        \\<svg xmlns='http://www.w3.org/2000/svg' width='40' height='40'>
        \\<mask id='m'><rect width='20' height='20' fill='white'/></mask>
        \\<g mask='url(#m)' transform='rotate(45 20 20) scale(2)'><rect x='5' y='5' width='10' height='10' fill='lime'/></g>
        \\</svg>
    , .{});
    defer q.deinit(testing.allocator);
    try expectColor(.{ 0, 255, 0, 255 }, px(q, 20, 28));
}

test "CSS filter functions and chains" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(head ++
        \\<rect width='10' height='10' fill='red' filter='grayscale(1)'/>
        \\<rect x='10' width='10' height='10' fill='red' filter='opacity(0.5) invert(1)'/>
        \\<rect y='10' width='10' height='10' fill='red' filter='hue-rotate(45)'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    const g = px(p, 5, 5);
    try testing.expect(g[0] == g[1] and g[1] == g[2] and g[0] > 40 and g[0] < 80); // grey
    try expectColor(.{ 0, 255, 255, 128 }, px(p, 15, 5)); // inverted, half transparent
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 5, 15)); // invalid (no unit): ignored
}

test "filters: arithmetic coefficients by input; transfer functions on transparent pixels" {
    var f = try Fixture.init();
    defer f.deinit();
    // Left: k2 (for `in`, a blue flood) alone gives blue, whatever in2 is. Right: on a
    // transparent pixel, alpha 0.5 and red 1 (the colour must survive the alpha change).
    var p = try f.render(head ++
        \\<filter id='a' color-interpolation-filters='sRGB' x='0' y='0' width='1' height='1'>
        \\<feFlood flood-color='blue'/><feComposite operator='arithmetic' in2='SourceGraphic' k2='1'/></filter>
        \\<filter id='t' color-interpolation-filters='sRGB' x='0' y='0' width='1' height='1'>
        \\<feComponentTransfer><feFuncR type='table' tableValues='1 1'/><feFuncA type='linear' slope='0' intercept='0.5'/></feComponentTransfer></filter>
        \\<rect width='10' height='20' fill='lime' filter='url(#a)'/>
        \\<rect x='10' width='10' height='20' fill-opacity='0' filter='url(#t)'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 5, 10));
    const c = px(p, 15, 10);
    try testing.expect(c[0] > 240 and c[3] > 100 and c[3] < 156);
}

test "filters: a displacement map is read un-premultiplied" {
    var f = try Fixture.init();
    defer f.deinit();
    // Half-transparent red: R reads as 1, so the content moves 5 left (scale 10).
    var p = try f.render(head ++
        \\<filter id='d' x='-1' y='0' width='3' height='1' color-interpolation-filters='sRGB'>
        \\<feFlood flood-color='red' flood-opacity='0.5' result='m'/>
        \\<feDisplacementMap in='SourceGraphic' in2='m' scale='10' xChannelSelector='R' yChannelSelector='A'/></filter>
        \\<rect x='10' width='10' height='20' fill='lime' filter='url(#d)'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 0, 255, 0, 255 }, px(p, 7, 10));
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 17, 10));
}

test "filters: FillPaint floods the region; BackgroundImage is the backdrop" {
    var f = try Fixture.init();
    defer f.deinit();
    // Top: a small blue circle whose FillPaint fills the whole filter region (0..20 x 0..10).
    // Bottom: in an isolated group, a red square, then an empty-looking element whose filter
    // shows the backdrop moved 10 to the right.
    var p = try f.render(head ++
        \\<filter id='fp' filterUnits='userSpaceOnUse' x='0' y='0' width='20' height='10'><feOffset in='FillPaint'/></filter>
        \\<filter id='bg' filterUnits='userSpaceOnUse' x='0' y='10' width='20' height='10'><feOffset in='BackgroundImage' dx='10'/></filter>
        \\<circle cx='10' cy='5' r='1' fill='blue' filter='url(#fp)'/>
        \\<g style='isolation: isolate'><rect y='10' width='10' height='10' fill='red'/>
        \\<rect y='10' width='1' height='1' fill-opacity='0' filter='url(#bg)'/></g>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 1, 1)); // far from the circle: still the fill
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 15, 15)); // the backdrop, offset
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 5, 15)); // and the backdrop itself, kept
    try testing.expectEqual(@as(usize, 0), f.diags.items.items.len);
}

test "filters: flood, offset, composite, blur and an empty filter" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try f.render(head ++
        \\<filter id='shadow' x='0' y='0' width='20' height='20' filterUnits='userSpaceOnUse'>
        \\  <feFlood flood-color='blue'/><feComposite in2='SourceAlpha' operator='in'/>
        \\  <feOffset dx='6'/><feMerge><feMergeNode/><feMergeNode in='SourceGraphic'/></feMerge>
        \\</filter>
        \\<filter id='blur'><feGaussianBlur stdDeviation='2'/></filter>
        \\<filter id='empty'/>
        \\<rect width='6' height='6' fill='red' filter='url(#shadow)'/>
        \\<rect x='4' y='12' width='8' height='8' fill='black' filter='url(#blur)'/>
        \\<rect x='14' y='14' width='6' height='6' fill='lime' filter='url(#empty)'/>
        \\</svg>
    , .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 2, 2)); // the source on top
    try expectColor(.{ 0, 0, 255, 255 }, px(p, 9, 2)); // its blue copy, offset by 6
    const blurred = px(p, 12, 16); // just outside the rect: blur spreads ink here
    try testing.expect(blurred[3] > 20 and blurred[3] < 200);
    try expectColor(.{ 0, 0, 0, 0 }, px(p, 17, 17)); // an empty filter hides the element
}

// ------------------------------------------------------------------ thumbnails: draft, limits, cost

const flood_filter = head ++
    "<filter id='f' filterUnits='userSpaceOnUse' x='0' y='0' width='20' height='20'><feFlood flood-color='#00ff00'/><feComposite in2='SourceGraphic' operator='over'/></filter>" ++
    "<rect x='5' y='5' width='10' height='10' fill='#ff0000' filter='url(#f)'/></svg>";

fn buildDrawing(f: *Fixture, src: []const u8) !svg.Drawing {
    var doc = try svg.Document.parse(testing.allocator, src, .{ .diagnostics = &f.diags });
    defer doc.deinit();
    return doc.build(testing.allocator, &f.ctx, .{ .viewport = doc.intrinsicSize(), .diagnostics = &f.diags });
}

fn renderWith(f: *Fixture, d: *svg.Drawing, opts: draw.DrawOptions) !svg.Pixmap {
    const buf = try testing.allocator.alloc(u8, 20 * 20 * 4);
    errdefer testing.allocator.free(buf);
    try f.renderer.renderInto(d, buf, 20 * 4, 20, 20, .identity, .{ .draw = opts });
    return .{ .width = 20, .height = 20, .data = buf };
}

test "draft quality skips filter effects; normal applies them" {
    var f = try Fixture.init();
    defer f.deinit();
    var d = try buildDrawing(&f, flood_filter);
    defer d.deinit();
    var normal = try renderWith(&f, &d, .{});
    defer normal.deinit(testing.allocator);
    try expectColor(.{ 0, 255, 0, 255 }, px(normal, 1, 1)); // the flood
    try expectColor(.{ 0, 255, 0, 255 }, px(normal, 10, 10)); // the flood covers the source here
    var draft = try renderWith(&f, &d, .{ .quality = .draft });
    defer draft.deinit(testing.allocator);
    try expectColor(.{ 0, 0, 0, 0 }, px(draft, 1, 1));
    try expectColor(.{ 255, 0, 0, 255 }, px(draft, 10, 10)); // the content as it is
}

test "render limits draw over-limit filters as in draft, and report it" {
    var f = try Fixture.init();
    defer f.deinit();
    var d = try buildDrawing(&f, flood_filter);
    defer d.deinit();
    var diags: diag.Diagnostics = .init(testing.allocator);
    defer diags.deinit();
    var p = try renderWith(&f, &d, .{ .limits = .{ .max_filter_area_px = 100 }, .diagnostics = &diags });
    defer p.deinit(testing.allocator);
    try expectColor(.{ 255, 0, 0, 255 }, px(p, 10, 10));
    try testing.expectEqual(@as(usize, 1), diags.items.items.len);
    try testing.expectEqual(diag.Kind.limit, diags.items.items[0].kind);

    var blur = try buildDrawing(&f, head ++ "<filter id='b'><feGaussianBlur stdDeviation='4'/></filter><rect x='5' y='5' width='10' height='10' fill='#ff0000' filter='url(#b)'/></svg>");
    defer blur.deinit();
    var q = try renderWith(&f, &blur, .{ .limits = .{ .max_blur_radius_px = 2 } });
    defer q.deinit(testing.allocator);
    try expectColor(.{ 255, 0, 0, 255 }, px(q, 5, 5)); // a sharp corner: not blurred
    var r = try renderWith(&f, &blur, .{ .limits = .{ .max_blur_radius_px = 8 } });
    defer r.deinit(testing.allocator);
    try testing.expect(px(r, 5, 5)[3] < 200); // blurred
}

test "a deadline stops drawing with DeadlineExceeded" {
    var f = try Fixture.init();
    defer f.deinit();
    var d = try buildDrawing(&f, flood_filter);
    defer d.deinit();
    try testing.expectError(error.DeadlineExceeded, renderWith(&f, &d, .{ .limits = .{ .deadline_ns = 1 } }));
    // The renderer is still usable afterwards.
    var p = try renderWith(&f, &d, .{});
    defer p.deinit(testing.allocator);
    try expectColor(.{ 0, 255, 0, 255 }, px(p, 1, 1));
}

test "renderInto keeps its bitmaps for same-size renders and honours the stride" {
    var f = try Fixture.init();
    defer f.deinit();
    var d = try buildDrawing(&f, head ++ "<rect width='20' height='20' fill='#0000ff'/></svg>");
    defer d.deinit();
    const stride = 20 * 4 + 16;
    const buf = try testing.allocator.alloc(u8, stride * 20);
    defer testing.allocator.free(buf);
    @memset(buf, 0xAB);
    try f.renderer.renderInto(&d, buf, stride, 20, 20, .identity, .{});
    const target = f.renderer.target;
    try f.renderer.renderInto(&d, buf, stride, 20, 20, .identity, .{});
    try testing.expectEqual(target, f.renderer.target);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, buf[stride * 3 ..][0..4]); // BGRA blue
    try testing.expectEqual(@as(u8, 0xAB), buf[20 * 4]); // the padding is untouched
    try testing.expectError(error.LimitExceeded, f.renderer.renderInto(&d, buf[0..100], stride, 20, 20, .identity, .{}));
}

test "cost counts filters and says when a draft pass is worthwhile" {
    var f = try Fixture.init();
    defer f.deinit();
    var d = try buildDrawing(&f, flood_filter);
    defer d.deinit();
    const c = d.cost();
    try testing.expectEqual(@as(u32, 1), c.filters);
    try testing.expectEqual(@as(f64, 400), c.filter_area);
    try testing.expect(!c.draftWorthwhile(1)); // 20 x 20 px: cheap
    try testing.expect(c.draftWorthwhile(20)); // 400 x 400 px of filter

    var plain = try buildDrawing(&f, head ++ "<rect width='20' height='20'/></svg>");
    defer plain.deinit();
    try testing.expect(!plain.cost().draftWorthwhile(50));
}

test "probeSize agrees with intrinsicSize" {
    const cases = [_][]const u8{
        "<svg xmlns='http://www.w3.org/2000/svg' width='120' height='80'/>",
        "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 40 10'/>",
        "<svg xmlns='http://www.w3.org/2000/svg' height='2cm' viewBox='0 0 3 1'/>",
        "<svg xmlns='http://www.w3.org/2000/svg' width='50%' viewBox='0 0 4 2'/>",
        "<svg xmlns='http://www.w3.org/2000/svg'/>",
    };
    for (cases) |src| {
        var doc = try svg.Document.parse(testing.allocator, src, .{});
        defer doc.deinit();
        const p = svg.probeSize(src).?;
        const want = doc.intrinsicSize();
        try testing.expectEqual(want[0], p.width);
        try testing.expectEqual(want[1], p.height);
    }
}

test "Batch D: backdrop filter limit no infinite recursion, font OOB, convolve/morphology limits, same-element color-scheme, use DAG bbox" {
    var f = try Fixture.init();
    defer f.deinit();

    // 1. Backdrop filter rejected by max_filter_area_px must not recurse infinitely between playRange and playBlended.
    const bg_filter = head ++
        \\<defs><filter id='bf' x='0' y='0' width='20' height='20' filterUnits='userSpaceOnUse'>
        \\<feGaussianBlur in='BackgroundImage' stdDeviation='2'/>
        \\</filter></defs>
        \\<rect width='20' height='20' fill='#ff0000'/>
        \\<rect width='20' height='20' fill='#00ff00' filter='url(#bf)'/>
        \\</svg>
    ;
    var d_bg = try buildDrawing(&f, bg_filter);
    defer d_bg.deinit();
    var buf: [20 * 20 * 4]u8 = undefined;
    try f.renderer.renderInto(&d_bg, &buf, 20 * 4, 20, 20, .identity, .{
        .draw = .{ .limits = .{ .max_filter_area_px = 10 } },
    });

    // 2. Malformed `font: 12px /` and extreme feConvolveMatrix / feMorphology must not panic.
    const edge_svg = head ++
        \\<defs>
        \\  <filter id='c1'><feConvolveMatrix order='1e20 1' kernelMatrix='1'/></filter>
        \\  <filter id='c2'><feConvolveMatrix order='100000 100000' kernelMatrix='1'/></filter>
        \\  <filter id='m1'><feMorphology operator='dilate' radius='100000'/></filter>
        \\</defs>
        \\<text x='2' y='12' style='font: 12px /'>hi</text>
        \\<rect width='10' height='10' fill='red' filter='url(#c1)'/>
        \\<rect width='10' height='10' fill='red' filter='url(#c2)'/>
        \\<rect width='10' height='10' fill='blue' filter='url(#m1)'/>
        \\</svg>
    ;
    var d_edge = try buildDrawing(&f, edge_svg);
    defer d_edge.deinit();
    try f.renderer.renderInto(&d_edge, &buf, 20 * 4, 20, 20, .identity, .{});

    // 3. `color: light-dark(...)` with `color-scheme: dark` on the same element resolves the dark branch.
    const cs_svg = head ++
        \\<rect width='20' height='20' fill='currentColor' style='color: light-dark(#000000, #ffffff); color-scheme: dark'/>
        \\</svg>
    ;
    var d_cs = try buildDrawing(&f, cs_svg);
    defer d_cs.deinit();
    try f.renderer.renderInto(&d_cs, &buf, 20 * 4, 20, 20, .identity, .{});
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, buf[0..4]);

    // 4. Exponential <use> DAG with url() paint (triggers bboxOf) is bounded by max_use_instances.
    const dag_svg = head ++
        \\<defs>
        \\  <linearGradient id='g'><stop offset='0' stop-color='red'/><stop offset='1' stop-color='blue'/></linearGradient>
        \\  <g id='u0'><rect width='1' height='1'/></g>
        \\  <g id='u1'><use href='#u0'/><use href='#u0'/></g>
        \\  <g id='u2'><use href='#u1'/><use href='#u1'/></g>
        \\  <g id='u3'><use href='#u2'/><use href='#u2'/></g>
        \\  <g id='u4'><use href='#u3'/><use href='#u3'/></g>
        \\  <g id='u5'><use href='#u4'/><use href='#u4'/></g>
        \\  <g id='u6'><use href='#u5'/><use href='#u5'/></g>
        \\  <g id='u7'><use href='#u6'/><use href='#u6'/></g>
        \\  <g id='u8'><use href='#u7'/><use href='#u7'/></g>
        \\  <g id='u9'><use href='#u8'/><use href='#u8'/></g>
        \\  <g id='u10'><use href='#u9'/><use href='#u9'/></g>
        \\</defs>
        \\<use href='#u10' fill='url(#g)'/>
        \\</svg>
    ;
    var dag_doc = try svg.Document.parse(testing.allocator, dag_svg, .{ .limits = .{ .max_use_instances = 64 } });
    defer dag_doc.deinit();
    var dag_draw = try dag_doc.build(testing.allocator, &f.ctx, .{});
    defer dag_draw.deinit();

    // 5. Huge intrinsic dimensions return LimitExceeded without `@intFromFloat` panic.
    var huge_doc = try svg.Document.parse(testing.allocator, "<svg xmlns='http://www.w3.org/2000/svg' width='1e20' height='10'/>", .{});
    defer huge_doc.deinit();
    try testing.expectError(error.LimitExceeded, svg.renderToPixels(testing.allocator, &f.ctx, &f.renderer, &huge_doc, .{}));
}
