//! qwire: command-line tool for testing and debugging the libraries.
//!
//!   qwire svg in.svg out.png [--width N] [--height N] [--dark] [--color #rrggbb]
//!                            [--background #rrggbb] [--var name=value]...
//!   qwire math "\frac{a}{b}" out.png [--font "Cambria Math"] [--size 16]
//!   qwire run [--check] [--filter TEXT] [--own] [--resvg [DIR]] [--limit N]
//!   qwire approve decisions.json
//!   qwire refs [--filter TEXT]
//!   qwire fonts [FAMILY...]

const std = @import("std");
const win = @import("win");
const draw = @import("draw");
const diag = @import("diag");
const svg = @import("svg");
const math = @import("math");
const runner = @import("runner.zig");
const FileResolver = @import("resolver.zig").FileResolver;
const css = @import("css");

const usage =
    \\qwire: test and debug tool for the qwire SVG and math libraries
    \\
    \\Usage:
    \\  qwire svg <in.svg> <out.png> [options]   render an SVG to PNG (WARP)
    \\      --width N, --height N    output size in pixels (default: intrinsic size)
    \\      --dark                   dark colour scheme (prefers-color-scheme, light-dark())
    \\      --color #rrggbb          the host text colour (initial 'color' / currentColor)
    \\      --background #rrggbb     background (default: transparent)
    \\      --var name=value         a host custom property, e.g. --var accent=#4493f8
    \\      --gpu                    render on the GPU instead of WARP
    \\  qwire math <formula> <out.png> [--font NAME] [--size N]
    \\  qwire run [--check] [--filter TEXT] [--own] [--resvg [DIR]] [--limit N] [--out DIR]
    \\      render the test corpus (run it from the repository), compare with baselines and
    \\      references, write DIR/index.html (default zig-out/review); --check only checks
    \\      approved baselines (exit 1 on regression)
    \\  qwire approve <decisions.json> [--out DIR]   apply decisions saved from the review page
    \\  qwire refs [--filter TEXT] [--resvg]    capture references: Edge and resvg for tests/svg/own,
    \\                                          Edge and Firefox for the resvg tests listed in
    \\                                          tests/resvg-references.txt
    \\  qwire fonts [FAMILY...]                 which weights and styles each family resolves to
    \\                                          (default: resvg's test fonts)
    \\
    \\Machine-specific paths go in tests/local.json:
    \\  { "resvg_suite": "D:/.../resvg/crates/resvg/tests/tests", "resvg_exe": "D:/.../resvg.exe",
    \\    "edge": "C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe" }
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    var out_buf: [4096]u8 = undefined;
    // Streaming, not positional: a positional writer starts at offset 0 even when stdout is
    // appended to a file (`>>`), overwriting what's there.
    var out_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2 or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help")) {
        try out.writeAll(usage);
        return if (args.len < 2) 1 else 0;
    }
    _ = win.base.CoInitializeEx(null, win.base.COINIT_MULTITHREADED);
    defer win.base.CoUninitialize();

    const cmd = args[1];
    const rest = args[2..];
    if (std.mem.eql(u8, cmd, "svg")) return svgCommand(gpa, io, arena, out, rest);
    if (std.mem.eql(u8, cmd, "math")) return mathCommand(gpa, out, rest);
    if (std.mem.eql(u8, cmd, "fonts")) return fontsCommand(gpa, out, rest);
    if (std.mem.eql(u8, cmd, "run") or std.mem.eql(u8, cmd, "approve") or std.mem.eql(u8, cmd, "refs")) {
        return runnerCommand(gpa, io, arena, out, cmd, rest);
    }
    try out.print("unknown command '{s}'\n\n{s}", .{ cmd, usage });
    return 1;
}

fn parseColor(s: []const u8) ?draw.Color {
    const h = if (s.len > 0 and s[0] == '#') s[1..] else s;
    const c = css.values.parseHex(h) orelse css.values.namedColor(s) orelse return null;
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
}

fn svgCommand(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, args: []const [:0]const u8) !u8 {
    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var opts: svg.RenderOptions = .{};
    var vars: std.ArrayList(svg.Theme.Variable) = .empty;
    var gpu = false;
    var font_dir: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const needs = struct {
            fn f(o: *std.Io.Writer, xs: []const [:0]const u8, k: *usize, name: []const u8) ?[]const u8 {
                if (k.* + 1 >= xs.len) {
                    o.print("{s} needs a value\n", .{name}) catch {};
                    return null;
                }
                k.* += 1;
                return xs[k.*];
            }
        }.f;
        if (std.mem.eql(u8, a, "--dark")) {
            opts.theme.color_scheme = .dark;
        } else if (std.mem.eql(u8, a, "--gpu")) {
            gpu = true;
        } else if (std.mem.eql(u8, a, "--outline-text")) {
            opts.outline_text = true;
        } else if (std.mem.eql(u8, a, "--font-dir")) {
            font_dir = needs(out, args, &i, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--width") or std.mem.eql(u8, a, "--height")) {
            const v = needs(out, args, &i, a) orelse return 2;
            const n = std.fmt.parseInt(u32, v, 10) catch {
                try out.print("{s}: not a number: {s}\n", .{ a, v });
                return 2;
            };
            if (a[2] == 'w') opts.width = n else opts.height = n;
        } else if (std.mem.eql(u8, a, "--color") or std.mem.eql(u8, a, "--background")) {
            const v = needs(out, args, &i, a) orelse return 2;
            const c = parseColor(v) orelse {
                try out.print("{s}: not a colour: {s}\n", .{ a, v });
                return 2;
            };
            if (a[2] == 'c') opts.theme.current_color = c else opts.background = c;
        } else if (std.mem.eql(u8, a, "--var")) {
            const v = needs(out, args, &i, a) orelse return 2;
            const eq = std.mem.indexOfScalar(u8, v, '=') orelse {
                try out.print("--var needs name=value\n", .{});
                return 2;
            };
            try vars.append(arena, .{ .name = v[0..eq], .value = v[eq + 1 ..] });
        } else if (input == null) {
            input = a;
        } else if (output == null) {
            output = a;
        } else {
            try out.print("unexpected argument '{s}'\n", .{a});
            return 2;
        }
    }
    opts.theme.variables = vars.items;
    const in_path = input orelse {
        try out.writeAll("qwire svg: missing input file\n");
        return 2;
    };
    const out_path = output orelse {
        try out.writeAll("qwire svg: missing output file\n");
        return 2;
    };
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, in_path, gpa, .limited(64 << 20)) catch |e| {
        try out.print("can't read {s}: {t}\n", .{ in_path, e });
        return 1;
    };
    defer gpa.free(bytes);

    var diags: diag.Diagnostics = .init(gpa);
    defer diags.deinit();
    defer diags.write(out, in_path) catch {};
    opts.diagnostics = &diags;
    var files = FileResolver.forFile(io, in_path);
    opts.resolver = files.resolver();

    var doc = svg.Document.parse(gpa, bytes, .{ .diagnostics = &diags }) catch |e| {
        try out.print("{s}: not rendered: {t}\n", .{ in_path, e });
        return 1;
    };
    defer doc.deinit();
    // --font-dir: fonts found before installed ones (e.g. resvg's tests/fonts).
    const font_files = if (font_dir) |d| try fontFilesIn(arena, io, d) else &.{};
    var ctx = try svg.Context.init(gpa, .{ .font_files = font_files });
    defer ctx.deinit();
    var renderer = try draw.Renderer.init(.{ .warp = !gpu });
    defer renderer.deinit();
    var timer = std.Io.Clock.awake.now(io);
    var px = try svg.renderToPixels(gpa, &ctx, &renderer, &doc, opts);
    defer px.deinit(gpa);
    const ms = @as(f64, @floatFromInt(timer.untilNow(io, .awake).toNanoseconds())) / 1e6;
    timer = undefined;
    const wic = try win.wic.Factory.create();
    defer win.release(wic);
    const png = try wic.encodePng(gpa, px);
    defer gpa.free(png);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = png }) catch |e| {
        try out.print("can't write {s}: {t}\n", .{ out_path, e });
        return 1;
    };
    try out.print("{s}: {d}x{d}, {d:.1} ms (build + draw), {d} diagnostics\n", .{ out_path, px.width, px.height, ms, diags.count() });
    return 0;
}

/// For each family: installed or not, and the face each CSS weight (and italic) resolves to.
/// A weight that resolves to another weight's face is synthesised or substituted.
fn fontsCommand(gpa: std.mem.Allocator, out: *std.Io.Writer, args: []const [:0]const u8) !u8 {
    var ctx = try svg.Context.init(gpa, .{});
    defer ctx.deinit();
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(gpa);
    if (args.len == 0) {
        try list.appendSlice(gpa, &runner.resvg_test_fonts);
    } else for (args) |a| try list.append(gpa, a);
    var missing: usize = 0;
    for (list.items) |name| {
        const regular = try ctx.fonts.family(name, 400, .normal) orelse {
            try out.print("{s:<32} not installed\n", .{name});
            missing += 1;
            continue;
        };
        try out.print("{s:<32} installed as '{s}'; weights:", .{ name, regular.family });
        var w: u16 = 100;
        while (w <= 900) : (w += 100) {
            const f = (try ctx.fonts.family(name, w, .normal)).?;
            const got = f.font.weight();
            const fake = f.font.simulations() & 1 != 0;
            if (fake) {
                try out.print(" {d}*", .{w});
            } else if (got == w) try out.print(" {d}", .{w}) else try out.print(" ({d}->{d})", .{ w, got });
        }
        const it = (try ctx.fonts.family(name, 400, .italic)).?;
        const italic = if (it.font.simulations() & 2 != 0) "synthesised" else if (it.font.style() == 2) "yes" else if (it.font.style() == 1) "oblique face" else "none";
        try out.print("; italic: {s}\n", .{italic});
    }
    try out.print("\n(w->x: weight w is drawn with the face of weight x; w*: synthesised bold)\n", .{});
    return if (missing > 0) 1 else 0;
}

fn mathCommand(gpa: std.mem.Allocator, out: *std.Io.Writer, args: []const [:0]const u8) !u8 {
    if (args.len < 2) {
        try out.writeAll("qwire math: needs <formula> <out.png>\n");
        return 2;
    }
    var diags: diag.Diagnostics = .init(gpa);
    defer diags.deinit();
    defer diags.write(out, "formula") catch {};
    var f = math.typeset(gpa, args[0], .{ .diagnostics = &diags }) catch |e| {
        try out.print("not typeset: {t}\n", .{e});
        return 1;
    };
    f.deinit();
    return 0;
}

/// The .ttf/.otf files in the resvg suite's sibling `fonts` folder.
fn resvgFontFiles(arena: std.mem.Allocator, io: std.Io, suite: ?[]const u8) ![]const []const u8 {
    const s = suite orelse return &.{};
    return fontFilesIn(arena, io, try std.fs.path.join(arena, &.{ s, "..", "fonts" }));
}

/// The .ttf/.otf files in a folder, sorted by name.
fn fontFilesIn(arena: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var list: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file) continue;
        if (!std.ascii.endsWithIgnoreCase(e.name, ".ttf") and !std.ascii.endsWithIgnoreCase(e.name, ".otf")) continue;
        try list.append(arena, try std.fs.path.join(arena, &.{ dir_path, e.name }));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return list.items;
}

fn runnerCommand(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, cmd: []const u8, args: []const [:0]const u8) !u8 {
    var cfg: runner.Config = .{};
    var explicit_suite = false;
    var approve_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--check")) {
            cfg.check = true;
        } else if (std.mem.eql(u8, a, "--filter") and i + 1 < args.len) {
            i += 1;
            cfg.filter = args[i];
        } else if (std.mem.eql(u8, a, "--out") and i + 1 < args.len) {
            i += 1;
            runner.review_dir = args[i];
        } else if (std.mem.eql(u8, a, "--limit") and i + 1 < args.len) {
            i += 1;
            cfg.limit = std.fmt.parseInt(usize, args[i], 10) catch null;
        } else if (std.mem.eql(u8, a, "--own")) {
            if (!explicit_suite) cfg.resvg = false;
            explicit_suite = true;
            cfg.own = true;
        } else if (std.mem.eql(u8, a, "--resvg")) {
            if (!explicit_suite) cfg.own = false;
            explicit_suite = true;
            cfg.resvg = true;
            if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "--")) {
                i += 1;
                cfg.resvg_suite = args[i];
            }
        } else if (std.mem.eql(u8, cmd, "approve") and approve_path == null) {
            approve_path = a;
        } else {
            try out.print("unexpected argument '{s}'\n", .{a});
            return 2;
        }
    }
    runner.loadLocalConfig(arena, io, &cfg);

    var repo_buf: [1024]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPath(io, &repo_buf);
    const repo_abs = try arena.dupe(u8, repo_buf[0..n]);
    for (repo_abs) |*c| if (c.* == '\\') {
        c.* = '/';
    };

    var ctx = try svg.Context.init(gpa, .{});
    defer ctx.deinit();
    // resvg's harness (crates/resvg/tests/integration/main.rs) renders with its test fonts
    // (crates/resvg/tests/fonts, next to the suite) and maps the generic families to them.
    // Loaded from there, the exact files the references used; installed ones otherwise.
    const font_files = try resvgFontFiles(arena, io, cfg.resvg_suite);
    var resvg_ctx = try svg.Context.init(gpa, .{
        .font_files = font_files,
        .generic = .{
            .serif = "Noto Serif",
            .sans_serif = "Noto Sans",
            .monospace = "Noto Mono",
            .cursive = "Yellowtail",
            .fantasy = "Sedgwick Ave Display",
        },
        // resvg falls back through its test fonts (in their file order) before anything else.
        .fallback = &runner.resvg_test_fonts,
        .aliases = if (font_files.len == 0) &runner.resvg_font_aliases else &.{},
    });
    defer resvg_ctx.deinit();
    // Against the browsers, which get the same files as @font-face (see `qwire refs`).
    var browser_ctx = try svg.Context.init(gpa, .{ .font_files = font_files });
    defer browser_ctx.deinit();
    var renderer = try draw.Renderer.init(.{});
    defer renderer.deinit();
    const wic = try win.wic.Factory.create();
    defer win.release(wic);
    var env: runner.Env = .{ .gpa = gpa, .arena = arena, .io = io, .out = out, .ctx = &ctx, .resvg_ctx = &resvg_ctx, .browser_ctx = &browser_ctx, .resvg_font_files = font_files, .renderer = &renderer, .wic = wic, .repo_abs = repo_abs };
    if (std.mem.eql(u8, cmd, "run")) return runner.run(&env, cfg);
    if (std.mem.eql(u8, cmd, "refs")) return runner.captureReferences(&env, cfg);
    const p = approve_path orelse {
        try out.writeAll("qwire approve: needs the decisions.json path\n");
        return 2;
    };
    return runner.approve(&env, p);
}

test {
    _ = @import("compare.zig");
}
