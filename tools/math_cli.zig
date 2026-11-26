//! qwire-math: separate testbed CLI for the qwire math typesetter.
//!
//!   qwire-math render <formula> <out.png> [--display|--inline] [--font NAME] [--size N]
//!                                         [--scale N] [--color #rrggbb] [--background #rrggbb]
//!                                         [--font-dir DIR]... [--ignore-print-only] [--outline-text]
//!                                         [--macros FILE]
//!   qwire-math run [--check] [--filter TEXT] [--own] [--katex] [--textbook]
//!                  [--font cambria|lm|both] [--limit N] [--out DIR]
//!   qwire-math refs [--filter TEXT] [--own] [--katex] [--textbook]
//!                   [--font cambria|lm|both] [--ref lualatex|katex|both] [--limit N]
//!   qwire-math approve <decisions.json> [--out DIR]

const std = @import("std");
const win = @import("win");
const draw = @import("draw");
const diag = @import("diag");
const css = @import("css");
const math = @import("math");
const runner = @import("math_runner.zig");

const usage =
    \\qwire-math: testbed CLI for the qwire math typesetter
    \\
    \\Usage:
    \\  qwire-math render <formula> <out.png> [options]   typeset a formula to PNG (WARP)
    \\      --display / --inline     display style (default) or text/inline style
    \\      --font NAME              math font family (default: "Cambria Math")
    \\      --size N                 font size in DIPs (default: 16)
    \\      --scale N                pixel scale factor (default: 2)
    \\      --color #rrggbb          foreground colour (default: black)
    \\      --background #rrggbb     background colour (default: white)
    \\      --font-dir DIR           load .otf/.ttf font files from DIR (repeatable)
    \\      --macros FILE            preamble file with \newcommand / \DeclareMathOperator
    \\      --ignore-print-only      ignore print-only commands (\pagebreak, \displaybreak, ...)
    \\      --outline-text           draw glyphs as plain outlines (unhinted)
    \\  qwire-math run [options]     render math corpus, compare with baselines & references,
    \\                               and write review page (default zig-out/review-math)
    \\      --check                  only check approved baselines (exit 1 on regression)
    \\      --own / --katex / --mozilla / --wiki / --temml / --mathjax / --microtex / --textbook
    \\                               select corpus suite(s) (default: all configured)
    \\      --font cambria|lm|stix2|newcm|both|all   math font(s) to test (default: all)
    \\      --filter TEXT            filter tests by id substring
    \\      --limit N                run at most N tests
    \\      --out DIR                review output directory
    \\  qwire-math refs [options]    capture LuaLaTeX, XeLaTeX, Edge MathML, and KaTeX references
    \\      --ref all|lualatex|xelatex|mathml|katex   which reference(s) to capture (default: all)
    \\      --force                  re-capture even if reference PNG already exists
    \\      --own / --katex / --mozilla / --wiki / --temml / --mathjax / --microtex / --textbook
    \\      --font / --filter / --limit
    \\  qwire-math approve <decisions.json> [--out DIR]
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    var out_buf: [4096]u8 = undefined;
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
    if (std.mem.eql(u8, cmd, "render")) return renderCommand(gpa, io, arena, out, rest);
    if (std.mem.eql(u8, cmd, "run") or std.mem.eql(u8, cmd, "refs") or std.mem.eql(u8, cmd, "approve")) {
        return runnerCommand(gpa, io, arena, out, cmd, rest);
    }
    try out.print("unknown command '{s}'\n\n{s}", .{ cmd, usage });
    return 1;
}

fn parseColor(s: []const u8) ?draw.Color {
    return math.colors.parse(s, null);
}

fn renderCommand(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, args: []const [:0]const u8) !u8 {
    var formula: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var opts: math.Options = .{ .size = 16 };
    var ropts: math.RenderOptions = .{ .scale = 2.0, .background = .white, .padding = 6 };
    var font_dirs: std.ArrayList([]const u8) = .empty;
    var macros_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--display")) {
            opts.style = .display;
        } else if (std.mem.eql(u8, a, "--inline")) {
            opts.style = .text;
        } else if (std.mem.eql(u8, a, "--ignore-print-only")) {
            opts.ignore_print_only = true;
        } else if (std.mem.eql(u8, a, "--outline-text")) {
            opts.outline_text = true;
        } else if (std.mem.eql(u8, a, "--font") and i + 1 < args.len) {
            i += 1;
            opts.font = args[i];
        } else if (std.mem.eql(u8, a, "--size") and i + 1 < args.len) {
            i += 1;
            opts.size = std.fmt.parseFloat(f32, args[i]) catch {
                try out.print("--size: invalid number '{s}'\n", .{args[i]});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--scale") and i + 1 < args.len) {
            i += 1;
            ropts.scale = std.fmt.parseFloat(f32, args[i]) catch {
                try out.print("--scale: invalid number '{s}'\n", .{args[i]});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--color") and i + 1 < args.len) {
            i += 1;
            opts.color = parseColor(args[i]) orelse {
                try out.print("--color: invalid colour '{s}'\n", .{args[i]});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--background") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "transparent")) {
                ropts.background = null;
            } else {
                ropts.background = parseColor(args[i]) orelse {
                    try out.print("--background: invalid colour '{s}'\n", .{args[i]});
                    return 2;
                };
            }
        } else if (std.mem.eql(u8, a, "--font-dir") and i + 1 < args.len) {
            i += 1;
            try font_dirs.append(arena, args[i]);
        } else if (std.mem.eql(u8, a, "--macros") and i + 1 < args.len) {
            i += 1;
            macros_path = args[i];
        } else if (formula == null) {
            formula = a;
        } else if (out_path == null) {
            out_path = a;
        } else {
            try out.print("unexpected argument '{s}'\n", .{a});
            return 2;
        }
    }
    const src = formula orelse {
        try out.writeAll("qwire-math render: missing <formula>\n");
        return 2;
    };
    const dest = out_path orelse {
        try out.writeAll("qwire-math render: missing <out.png>\n");
        return 2;
    };

    // Load local config font dirs automatically if none specified.
    if (font_dirs.items.len == 0) {
        var cfg: runner.Config = .{};
        runner.loadLocalConfig(arena, io, &cfg);
        try font_dirs.appendSlice(arena, cfg.math_font_dirs);
    }
    const font_files = try runner.collectFontFiles(arena, io, font_dirs.items);

    var diags: diag.Diagnostics = .init(gpa);
    defer diags.deinit();
    defer diags.write(out, "formula") catch {};
    opts.diagnostics = &diags;

    var macs: ?math.Macros = null;
    defer if (macs) |*m| m.deinit();
    if (macros_path) |mp| {
        const mbytes = std.Io.Dir.cwd().readFileAlloc(io, mp, gpa, .limited(4 << 20)) catch |e| {
            try out.print("can't read macros file {s}: {t}\n", .{ mp, e });
            return 1;
        };
        defer gpa.free(mbytes);
        macs = math.Macros.parse(gpa, mbytes, &diags) catch |e| {
            try out.print("macros parse failed: {t}\n", .{e});
            return 1;
        };
        opts.macros = &macs.?;
    }

    var ctx = try math.Context.init(gpa, .{ .font_files = font_files });
    defer ctx.deinit();
    var renderer = try draw.Renderer.init(.{});
    defer renderer.deinit();

    const start = std.Io.Clock.awake.now(io);
    var px = math.renderToPixels(gpa, &ctx, &renderer, src, opts, ropts) catch |e| {
        try out.print("not typeset: {t}\n", .{e});
        return 1;
    };
    defer px.deinit(gpa);
    const ms = @as(f64, @floatFromInt(start.untilNow(io, .awake).toNanoseconds())) / 1e6;

    const wic = try win.wic.Factory.create();
    defer win.release(wic);
    const png = try wic.encodePng(gpa, px);
    defer gpa.free(png);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = png });
    try out.print("{s}: {d}x{d}, {d:.2} ms, {d} diagnostics\n", .{ dest, px.width, px.height, ms, diags.count() });
    return 0;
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
        } else if (std.mem.eql(u8, a, "--force")) {
            cfg.force_refs = true;
        } else if (std.mem.eql(u8, a, "--own") or
            std.mem.eql(u8, a, "--katex") or
            std.mem.eql(u8, a, "--mozilla") or
            std.mem.eql(u8, a, "--wiki") or
            std.mem.eql(u8, a, "--temml") or
            std.mem.eql(u8, a, "--mathjax") or
            std.mem.eql(u8, a, "--microtex") or
            std.mem.eql(u8, a, "--textbook"))
        {
            if (!explicit_suite) {
                cfg.own = false;
                cfg.katex = false;
                cfg.mozilla = false;
                cfg.wiki = false;
                cfg.temml = false;
                cfg.mathjax = false;
                cfg.microtex = false;
                cfg.textbook = false;
            }
            explicit_suite = true;
            if (std.mem.eql(u8, a, "--own")) cfg.own = true;
            if (std.mem.eql(u8, a, "--katex")) cfg.katex = true;
            if (std.mem.eql(u8, a, "--mozilla")) cfg.mozilla = true;
            if (std.mem.eql(u8, a, "--wiki")) cfg.wiki = true;
            if (std.mem.eql(u8, a, "--temml")) cfg.temml = true;
            if (std.mem.eql(u8, a, "--mathjax")) cfg.mathjax = true;
            if (std.mem.eql(u8, a, "--microtex")) cfg.microtex = true;
            if (std.mem.eql(u8, a, "--textbook")) cfg.textbook = true;
        } else if (std.mem.eql(u8, a, "--filter") and i + 1 < args.len) {
            i += 1;
            cfg.filter = args[i];
        } else if (std.mem.eql(u8, a, "--out") and i + 1 < args.len) {
            i += 1;
            runner.review_dir = args[i];
        } else if (std.mem.eql(u8, a, "--limit") and i + 1 < args.len) {
            i += 1;
            cfg.limit = std.fmt.parseInt(usize, args[i], 10) catch null;
        } else if (std.mem.eql(u8, a, "--font") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "cambria")) {
                cfg.font_sel = .cambria;
            } else if (std.mem.eql(u8, args[i], "lm")) {
                cfg.font_sel = .lm;
            } else if (std.mem.eql(u8, args[i], "stix2")) {
                cfg.font_sel = .stix2;
            } else if (std.mem.eql(u8, args[i], "newcm")) {
                cfg.font_sel = .newcm;
            } else if (std.mem.eql(u8, args[i], "both")) {
                cfg.font_sel = .both;
            } else if (std.mem.eql(u8, args[i], "all")) {
                cfg.font_sel = .all;
            } else {
                try out.print("--font: expected cambria, lm, stix2, newcm, both, or all\n", .{});
                return 2;
            }
        } else if (std.mem.eql(u8, a, "--ref") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "all") or std.mem.eql(u8, args[i], "both")) {
                cfg.ref_sel = .all;
            } else if (std.mem.eql(u8, args[i], "lualatex")) {
                cfg.ref_sel = .lualatex;
            } else if (std.mem.eql(u8, args[i], "xelatex")) {
                cfg.ref_sel = .xelatex;
            } else if (std.mem.eql(u8, args[i], "mathml")) {
                cfg.ref_sel = .mathml;
            } else if (std.mem.eql(u8, args[i], "katex")) {
                cfg.ref_sel = .katex;
            } else {
                try out.print("--ref: expected all, lualatex, xelatex, mathml, or katex\n", .{});
                return 2;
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

    const font_files = try runner.collectFontFiles(arena, io, cfg.math_font_dirs);
    if (!cfg.check and font_files.len > 0) {
        try out.print("loaded {d} private font files\n", .{font_files.len});
    }
    var ctx = try math.Context.init(gpa, .{ .font_files = font_files });
    defer ctx.deinit();
    var renderer = try draw.Renderer.init(.{});
    defer renderer.deinit();
    const wic = try win.wic.Factory.create();
    defer win.release(wic);

    var env: runner.Env = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .out = out,
        .ctx = &ctx,
        .renderer = &renderer,
        .wic = wic,
        .repo_abs = repo_abs,
    };
    if (std.mem.eql(u8, cmd, "run")) return runner.run(&env, cfg);
    if (std.mem.eql(u8, cmd, "refs")) return runner.captureReferences(&env, cfg);
    const p = approve_path orelse {
        try out.writeAll("qwire-math approve: needs <decisions.json>\n");
        return 2;
    };
    return runner.approve(&env, p);
}

test {
    _ = runner;
}
