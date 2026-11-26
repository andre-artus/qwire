//! The test runner: renders the corpus, compares each render with its approved baseline and
//! with reference renders (browsers, resvg), writes the review page, and applies the owner's
//! decisions (`qwire approve decisions.json`).
//!
//! Layout (relative to the repository root, the working directory):
//!   tests/svg/own/**.svg             our corpus (rendered light and dark)
//!   <resvg suite>/**.svg + .png      resvg's tests, read in place (tests/local.json or --resvg)
//!   tests/svg/baselines/<id>.png     approved renders (committed)
//!   tests/svg/references/<id>.<renderer>.png   captured by `qwire refs` (not committed)
//!   tests/svg/status.json            owner verdicts: wrong / reference_wrong, with notes
//!   zig-out/review/                  renders, diffs and index.html of the last run

const std = @import("std");
const win = @import("win");
const draw = @import("draw");
const diag = @import("diag");
const svg = @import("svg");
const compare = @import("compare.zig");
const FileResolver = @import("resolver.zig").FileResolver;

/// The families of resvg's tests/fonts, in the order its font database loads them.
/// The suite's M+ 1p is an older release, named "Mplus 1p"; Google Fonts installs it as
/// "M PLUS 1p" (for when the suite's own font files can't be loaded).
pub const resvg_font_aliases = [_][2][]const u8{.{ "Mplus 1p", "M PLUS 1p" }};

pub const resvg_test_fonts = [_][]const u8{
    "Amiri",                "Mplus 1p",             "Noto Mono",       "Noto Sans",
    "Noto Sans Devanagari", "Noto Sans Malayalam",  "Noto Serif",      "Noto Znamenny Musical Notation",
    "Roboto Flex",          "Sedgwick Ave Display", "Source Sans Pro", "Yellowtail",
};

pub const Config = struct {
    resvg_suite: ?[]const u8 = null,
    resvg_exe: ?[]const u8 = null,
    edge: ?[]const u8 = null,
    firefox: ?[]const u8 = null,
    filter: ?[]const u8 = null,
    own: bool = true,
    resvg: bool = true,
    check: bool = false,
    limit: ?usize = null,
};

/// Reads tests/local.json (machine-specific paths; not committed) into `cfg`, keeping values
/// already set from the command line.
pub fn loadLocalConfig(arena: std.mem.Allocator, io: std.Io, cfg: *Config) void {
    const data = std.Io.Dir.cwd().readFileAlloc(io, "tests/local.json", arena, .limited(1 << 20)) catch return;
    const Local = struct { resvg_suite: ?[]const u8 = null, resvg_exe: ?[]const u8 = null, edge: ?[]const u8 = null, firefox: ?[]const u8 = null };
    const parsed = std.json.parseFromSliceLeaky(Local, arena, data, .{ .ignore_unknown_fields = true }) catch return;
    if (cfg.resvg_suite == null) cfg.resvg_suite = parsed.resvg_suite;
    if (cfg.resvg_exe == null) cfg.resvg_exe = parsed.resvg_exe;
    if (cfg.edge == null) cfg.edge = parsed.edge;
    if (cfg.firefox == null) cfg.firefox = parsed.firefox;
}

const Suite = enum { own, resvg };

const Test = struct {
    id: []const u8,
    file: []const u8,
    dark: bool,
    suite: Suite,
    /// The suite's own reference image (resvg tests).
    suite_png: ?[]const u8 = null,
    /// Render width in pixels (null: intrinsic size). resvg's references are 300 px wide.
    width: ?u32 = null,
    /// Shown on the review page: why the test has no reference, say.
    info: []const u8 = "",
    /// From tests/resvg-references.txt: the references that follow the spec here
    /// ("edge,firefox"), "none", or null (not said: every reference counts).
    spec: ?[]const u8 = null,
};

const Status = enum { pass, regression, new, wrong, reference_wrong, err };

const RefResult = struct {
    name: []const u8,
    src: []const u8,
    diff: ?[]const u8,
    ratio: f32,
    ssim: f32,
    same_size: bool,
    /// Whether this reference counts in the score: it follows the spec for this test (see
    /// tests/resvg-references.txt), or nothing says otherwise.
    counts: bool = true,
};

/// Whether a test's references disagree: one is close to ours and another far from it.
fn disagree(refs: []const RefResult) bool {
    var lo: f32 = 1;
    var hi: f32 = 0;
    var n: usize = 0;
    for (refs) |r| if (r.same_size) {
        lo = @min(lo, r.ratio);
        hi = @max(hi, r.ratio);
        n += 1;
    };
    return n >= 2 and lo < 0.01 and hi > 0.05;
}

const Result = struct {
    t: Test,
    status: Status,
    ours: ?[]const u8 = null,
    hash: []const u8 = "",
    baseline: ?[]const u8 = null,
    baseline_diff: ?[]const u8 = null,
    baseline_ratio: f32 = 0,
    refs: []const RefResult = &.{},
    diags: []const u8 = "",
    /// Distinct diagnostic kinds, comma-separated (for the page's "unexplained" view).
    kinds: []const u8 = "",
    note: []const u8 = "",
    err: []const u8 = "",
    ms: f32 = 0,
};

pub const Env = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    ctx: *svg.Context,
    /// For the resvg suite: generic families mapped as resvg's test harness maps them, so
    /// renders are comparable with its references.
    resvg_ctx: *svg.Context,
    /// For the resvg suite against the browsers: the suite's font files found first (the
    /// browsers get the same files through @font-face), Windows' generic families.
    browser_ctx: *svg.Context,
    /// The suite's font files (crates/resvg/tests/fonts), if found.
    resvg_font_files: []const []const u8 = &.{},
    renderer: *draw.Renderer,
    wic: *win.wic.Factory,
    repo_abs: []const u8,
};

/// Where `run` writes renders, diffs and index.html (--out), and `approve` reads them.
pub var review_dir: []const u8 = "zig-out/review";

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// All tests of the selected suites, sorted by id.
fn listTests(env: *Env, cfg: Config) ![]Test {
    var out: std.ArrayList(Test) = .empty;
    const a = env.arena;
    if (cfg.own and exists(env.io, "tests/svg/own")) {
        var dir = try std.Io.Dir.cwd().openDir(env.io, "tests/svg/own", .{ .iterate = true });
        defer dir.close(env.io);
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(env.io)) |e| {
            if (e.kind != .file or !std.ascii.endsWithIgnoreCase(e.path, ".svg")) continue;
            const rel = try normalize(a, e.path[0 .. e.path.len - 4]);
            const file = try std.fmt.allocPrint(a, "tests/svg/own/{s}", .{e.path});
            try out.append(a, .{ .id = try std.fmt.allocPrint(a, "own/{s}", .{rel}), .file = file, .dark = false, .suite = .own });
            try out.append(a, .{ .id = try std.fmt.allocPrint(a, "own/{s}@dark", .{rel}), .file = file, .dark = true, .suite = .own });
        }
    }
    if (cfg.resvg) if (cfg.resvg_suite) |suite| {
        var dir = std.Io.Dir.cwd().openDir(env.io, suite, .{ .iterate = true }) catch |e| {
            try env.out.print("resvg suite not readable at {s}: {t}\n", .{ suite, e });
            return out.items;
        };
        defer dir.close(env.io);
        // The tests resvg's harness runs (integration/render.rs); the PNGs of others aren't
        // resvg's renderings (some are another size), so they aren't compared.
        const harness = try harnessTests(env, suite);
        const ref_list = try resvgReferenceList(env);
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(env.io)) |e| {
            if (e.kind != .file or !std.ascii.endsWithIgnoreCase(e.path, ".svg")) continue;
            const stem = e.path[0 .. e.path.len - 4];
            const rel = try normalize(a, stem);
            const in_harness = if (harness) |h| h.contains(rel) else true;
            const listed = ref_list.get(rel);
            try out.append(a, .{
                .spec = if (listed) |l| l.spec else null,
                .id = try std.fmt.allocPrint(a, "resvg/{s}", .{rel}),
                .file = try std.fmt.allocPrint(a, "{s}/{s}", .{ suite, e.path }),
                .dark = false,
                .suite = .resvg,
                .suite_png = if (in_harness) try std.fmt.allocPrint(a, "{s}/{s}.png", .{ suite, stem }) else null,
                .width = 300,
                .info = if (in_harness) "" else "Not run by resvg's own test harness (integration/render.rs): its PNG isn't a resvg rendering, so it isn't compared.",
            });
        }
    };
    std.sort.pdq(Test, out.items, {}, struct {
        fn lt(_: void, x: Test, y: Test) bool {
            return std.mem.lessThan(u8, x.id, y.id);
        }
    }.lt);
    var filtered: std.ArrayList(Test) = .empty;
    for (out.items) |t| {
        if (cfg.filter) |f| if (std.mem.indexOf(u8, t.id, f) == null) continue;
        try filtered.append(a, t);
        if (cfg.limit) |l| if (filtered.items.len >= l) break;
    }
    return filtered.items;
}

fn backslashes(a: std.mem.Allocator, p: []const u8) ![]u8 {
    const s = try a.dupe(u8, p);
    for (s) |*c| if (c.* == '/') {
        c.* = '\\';
    };
    return s;
}

/// A test listed in tests/resvg-references.txt.
const Listed = struct { spec: ?[]const u8 = null };

/// tests/resvg-references.txt: resvg suite tests also compared with browsers, each with the
/// references that follow the spec there (`spec=edge,firefox`, `spec=none`), if known.
fn resvgReferenceList(env: *Env) !std.StringHashMapUnmanaged(Listed) {
    const a = env.arena;
    var map: std.StringHashMapUnmanaged(Listed) = .empty;
    const src = std.Io.Dir.cwd().readFileAlloc(env.io, "tests/resvg-references.txt", a, .limited(1 << 20)) catch return map;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const id = it.next() orelse continue;
        var l: Listed = .{};
        while (it.next()) |tok| {
            if (std.mem.startsWith(u8, tok, "spec=")) l.spec = tok["spec=".len..];
        }
        try map.put(a, id, l);
    }
    return map;
}

/// Whether reference `name` counts for a test with this spec marking.
fn refCounts(spec: ?[]const u8, name: []const u8) bool {
    const s = spec orelse return true;
    const key = if (std.mem.eql(u8, name, "resvg suite")) "resvg" else name;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |n| if (std.mem.eql(u8, n, key)) return true;
    return false;
}

/// The test names in resvg's integration/render.rs (next to the suite), or null if it can't
/// be read (then every test is compared).
fn harnessTests(env: *Env, suite: []const u8) !?std.StringHashMapUnmanaged(void) {
    const a = env.arena;
    const path = try std.fs.path.join(a, &.{ suite, "..", "integration", "render.rs" });
    const src = std.Io.Dir.cwd().readFileAlloc(env.io, path, a, .limited(4 << 20)) catch return null;
    var set: std.StringHashMapUnmanaged(void) = .empty;
    var rest: []const u8 = src;
    const marker = "(\"tests/";
    while (std.mem.indexOf(u8, rest, marker)) |i| {
        rest = rest[i + marker.len ..];
        const end = std.mem.indexOfScalar(u8, rest, '"') orelse break;
        try set.put(a, rest[0..end], {});
        rest = rest[end..];
    }
    return if (set.count() > 0) set else null;
}

fn normalize(a: std.mem.Allocator, p: []const u8) ![]u8 {
    const s = try a.dupe(u8, p);
    for (s) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    return s;
}

fn parentDir(p: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, p, '/') orelse return ".";
    return p[0..i];
}

fn writeFile(env: *Env, path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(env.io, parentDir(path));
    try std.Io.Dir.cwd().writeFile(env.io, .{ .sub_path = path, .data = data });
}

fn readPng(env: *Env, path: []const u8) ?draw.Pixmap {
    const bytes = std.Io.Dir.cwd().readFileAlloc(env.io, path, env.gpa, .limited(64 << 20)) catch return null;
    defer env.gpa.free(bytes);
    return env.wic.decode(env.gpa, bytes, 64 << 20) catch null;
}

fn hashHex(a: std.mem.Allocator, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{x:0>16}", .{std.hash.Wyhash.hash(0, data)});
}

fn statusPath(lib: []const u8, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "tests/{s}/status.json", .{lib}) catch unreachable;
}

const Verdict = struct { verdict: []const u8, note: []const u8 = "" };

fn loadStatus(env: *Env, lib: []const u8) !std.StringArrayHashMapUnmanaged(Verdict) {
    var map: std.StringArrayHashMapUnmanaged(Verdict) = .empty;
    var buf: [64]u8 = undefined;
    const data = std.Io.Dir.cwd().readFileAlloc(env.io, statusPath(lib, &buf), env.arena, .limited(16 << 20)) catch return map;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, env.arena, data, .{}) catch {
        try env.out.print("warning: {s} is not valid JSON; ignored\n", .{statusPath(lib, &buf)});
        return map;
    };
    if (parsed != .object) return map;
    var it = parsed.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .object) continue;
        const v = e.value_ptr.object.get("verdict") orelse continue;
        const n = e.value_ptr.object.get("note");
        if (v != .string) continue;
        try map.put(env.arena, e.key_ptr.*, .{ .verdict = v.string, .note = if (n != null and n.? == .string) n.?.string else "" });
    }
    return map;
}

fn saveStatus(env: *Env, lib: []const u8, map: *std.StringArrayHashMapUnmanaged(Verdict)) !void {
    const Ctx = struct {
        keys: [][]const u8,
        pub fn lessThan(c: @This(), a_index: usize, b_index: usize) bool {
            return std.mem.lessThan(u8, c.keys[a_index], c.keys[b_index]);
        }
    };
    map.sort(Ctx{ .keys = map.keys() });
    var aw: std.Io.Writer.Allocating = .init(env.arena);
    const w = &aw.writer;
    try w.writeAll("{\n");
    var first = true;
    var it = map.iterator();
    while (it.next()) |e| {
        if (!first) try w.writeAll(",\n");
        first = false;
        try w.print("  {f}: {{ \"verdict\": {f}, \"note\": {f} }}", .{ std.json.fmt(e.key_ptr.*, .{}), std.json.fmt(e.value_ptr.verdict, .{}), std.json.fmt(e.value_ptr.note, .{}) });
    }
    try w.writeAll("\n}\n");
    var buf: [64]u8 = undefined;
    try writeFile(env, statusPath(lib, &buf), aw.written());
}

// ------------------------------------------------------------------ run

pub fn run(env: *Env, cfg: Config) !u8 {
    const a = env.arena;
    const tests = try listTests(env, cfg);
    if (tests.len == 0) {
        try env.out.print("no tests found (tests/svg/own, or the resvg suite via tests/local.json or --resvg)\n", .{});
        return 0;
    }
    var status = try loadStatus(env, "svg");
    if (cfg.resvg and cfg.resvg_suite != null and !cfg.check) {
        // Text tests are only comparable with resvg's own fonts (loaded from the suite, or
        // installed).
        var missing: std.ArrayList(u8) = .empty;
        for (resvg_test_fonts) |name| {
            if (try env.resvg_ctx.fonts.family(name, 400, .normal) == null) {
                if (missing.items.len > 0) try missing.appendSlice(a, ", ");
                try missing.appendSlice(a, name);
            }
        }
        if (missing.items.len > 0) try env.out.print("resvg test fonts not found (crates/resvg/tests/fonts): {s}\n", .{missing.items});
    }
    var results: std.ArrayList(Result) = .empty;
    var counts = std.EnumArray(Status, usize).initFill(0);
    var timer_total: f32 = 0;
    for (tests, 0..) |t, i| {
        if (cfg.check) {
            const bpath = try std.fmt.allocPrint(a, "tests/svg/baselines/{s}.png", .{t.id});
            if (!exists(env.io, bpath)) continue;
        }
        const r = try runOne(env, t, cfg, &status);
        counts.getPtr(r.status).* += 1;
        timer_total += r.ms;
        try results.append(a, r);
        if (!cfg.check and (i + 1) % 100 == 0) {
            try env.out.print("  {d}/{d}\n", .{ i + 1, tests.len });
            try env.out.flush();
        }
    }
    try env.out.print("{d} tests: {d} pass, {d} regression, {d} new, {d} marked wrong, {d} reference wrong, {d} error ({d:.0} ms rendering)\n", .{
        results.items.len,  counts.get(.pass),            counts.get(.regression), counts.get(.new),
        counts.get(.wrong), counts.get(.reference_wrong), counts.get(.err),        timer_total,
    });
    // How close to the references: share of tests whose best reference differs by under 1%, 5%.
    // A reference of another size isn't a comparison: those are counted apart.
    var with_ref: usize = 0;
    var under1: usize = 0;
    var under5: usize = 0;
    var other_size: usize = 0;
    // Only references that follow the spec count (tests/resvg-references.txt); a test where
    // none does is judged on review.
    var no_spec_ref: usize = 0;
    var disagreeing: usize = 0;
    for (results.items) |r| {
        if (r.refs.len == 0) continue;
        if (disagree(r.refs)) disagreeing += 1;
        if (r.t.spec) |s| if (std.mem.eql(u8, s, "none")) {
            no_spec_ref += 1;
            continue;
        };
        var best: ?f32 = null;
        for (r.refs) |ref| if (ref.same_size and ref.counts) {
            best = @min(best orelse 1, ref.ratio);
        };
        const b = best orelse {
            other_size += 1;
            continue;
        };
        with_ref += 1;
        if (b < 0.01) under1 += 1;
        if (b < 0.05) under5 += 1;
    }
    if (with_ref > 0) try env.out.print("against references that follow the spec: {d} of {d} within 1% of pixels, {d} within 5%\n", .{ under1, with_ref, under5 });
    if (no_spec_ref > 0) try env.out.print("{d} where no reference follows the spec (judged on review)\n", .{no_spec_ref});
    if (disagreeing > 0) try env.out.print("{d} where the references disagree (view \"references disagree\")\n", .{disagreeing});
    if (other_size > 0) try env.out.print("{d} with references of another size only (not compared)\n", .{other_size});
    if (cfg.check) {
        for (results.items) |r| if (r.status == .regression or r.status == .err) {
            try env.out.print("  {s}: {s} ({d:.2}% of pixels differ from the baseline)\n", .{ r.t.id, @tagName(r.status), r.baseline_ratio * 100 });
        };
        return if (counts.get(.regression) + counts.get(.err) > 0) 1 else 0;
    }
    try writeReviewPage(env, results.items);
    if (std.fs.path.isAbsolute(review_dir)) {
        try env.out.print("review page: {s}/index.html\n", .{review_dir});
    } else try env.out.print("review page: {s}/{s}/index.html\n", .{ env.repo_abs, review_dir });
    return 0;
}

fn runOne(env: *Env, t: Test, cfg: Config, status: *std.StringArrayHashMapUnmanaged(Verdict)) !Result {
    _ = cfg;
    const a = env.arena;
    var r: Result = .{ .t = t, .status = .new };
    var diags: diag.Diagnostics = .init(env.gpa);
    defer diags.deinit();

    const bytes = std.Io.Dir.cwd().readFileAlloc(env.io, t.file, env.gpa, .limited(64 << 20)) catch |e| {
        r.status = .err;
        r.err = try std.fmt.allocPrint(a, "can't read {s}: {t}", .{ t.file, e });
        return r;
    };
    defer env.gpa.free(bytes);

    const start = std.Io.Clock.awake.now(env.io);
    var doc = svg.Document.parse(env.gpa, bytes, .{ .diagnostics = &diags }) catch |e| {
        r.status = .err;
        r.err = try std.fmt.allocPrint(a, "parse failed: {t}", .{e});
        r.diags = try diagText(a, &diags);
        r.kinds = try diagKinds(a, &diags);
        return r;
    };
    defer doc.deinit();
    var files = FileResolver.forFile(env.io, t.file);
    var pix = svg.renderToPixels(env.gpa, if (t.suite == .resvg) env.resvg_ctx else env.ctx, env.renderer, &doc, .{
        .theme = .{ .color_scheme = if (t.dark) .dark else .light },
        .width = t.width,
        // resvg draws glyphs as plain outlines; Edge (our own suite's reference) hints them.
        .outline_text = t.suite == .resvg,
        .diagnostics = &diags,
        .resolver = files.resolver(),
    }) catch |e| {
        r.status = .err;
        r.err = try std.fmt.allocPrint(a, "render failed: {t}", .{e});
        r.diags = try diagText(a, &diags);
        r.kinds = try diagKinds(a, &diags);
        return r;
    };
    defer pix.deinit(env.gpa);
    const elapsed = start.untilNow(env.io, .awake);
    r.ms = @as(f32, @floatFromInt(elapsed.toNanoseconds())) / 1e6;
    r.diags = try diagText(a, &diags);
    r.kinds = try diagKinds(a, &diags);

    const png = try env.wic.encodePng(env.gpa, pix);
    defer env.gpa.free(png);
    r.hash = try hashHex(a, png);
    const ours = try std.fmt.allocPrint(a, "{s}/svg/{s}.png", .{ review_dir, t.id });
    try writeFile(env, ours, png);
    r.ours = ours;

    // Baseline: exact regression check (tolerance for nothing but rounding).
    const bpath = try std.fmt.allocPrint(a, "tests/svg/baselines/{s}.png", .{t.id});
    if (readPng(env, bpath)) |base_px| {
        var bp = base_px;
        defer bp.deinit(env.gpa);
        r.baseline = bpath;
        var diff: ?draw.Pixmap = null;
        const c = try compare.compare(env.gpa, pix, bp, 2, &diff);
        defer if (diff) |*d| d.deinit(env.gpa);
        r.baseline_ratio = c.ratio();
        if (c.differing == 0) {
            r.status = .pass;
        } else {
            r.status = .regression;
            r.baseline_diff = try writeDiff(env, t.id, "baseline", diff.?);
        }
    }

    // References.
    var refs: std.ArrayList(RefResult) = .empty;
    const Cand = struct { name: []const u8, path: []const u8 };
    var cands: std.ArrayList(Cand) = .empty;
    if (t.suite_png) |p| try cands.append(a, .{ .name = "resvg suite", .path = p });
    for ([_][]const u8{ "edge", "firefox", "resvg" }) |name| {
        // resvg can't render theming; comparing with it would only report noise.
        if (std.mem.eql(u8, name, "resvg") and usesTheming(bytes)) continue;
        try cands.append(a, .{ .name = name, .path = try std.fmt.allocPrint(a, "tests/svg/references/{s}.{s}.png", .{ t.id, name }) });
    }
    for (cands.items) |cand| {
        var ref_px = readPng(env, cand.path) orelse continue;
        defer ref_px.deinit(env.gpa);
        // Like for like: a reference of another size is compared with ours rendered at that
        // size, and Edge (which hints text) with our hinted text.
        const is_edge = std.mem.eql(u8, cand.name, "edge") or std.mem.eql(u8, cand.name, "firefox"); // browsers hint text
        var other: ?draw.Pixmap = null;
        defer if (other) |*o| o.deinit(env.gpa);
        if (ref_px.width != pix.width or ref_px.height != pix.height or (is_edge and t.suite == .resvg)) {
            // Browsers get the suite's fonts (`qwire refs` serves them as @font-face) and use
            // their own generic families: so do we for them.
            const served = env.resvg_font_files.len > 0 and std.mem.indexOf(u8, bytes, "<text") != null and selfContained(bytes);
            const rctx = if (t.suite == .resvg) (if (!is_edge) env.resvg_ctx else if (served) env.browser_ctx else env.ctx) else env.ctx;
            other = svg.renderToPixels(env.gpa, rctx, env.renderer, &doc, .{
                .theme = .{ .color_scheme = if (t.dark) .dark else .light },
                .width = ref_px.width,
                .height = ref_px.height,
                .outline_text = t.suite == .resvg and !is_edge,
                .resolver = files.resolver(),
            }) catch null;
        }
        var diff: ?draw.Pixmap = null;
        const c = try compare.compare(env.gpa, other orelse pix, ref_px, 32, &diff);
        defer if (diff) |*d| d.deinit(env.gpa);
        try refs.append(a, .{
            .name = cand.name,
            .src = cand.path,
            .diff = try writeDiff(env, t.id, cand.name, diff.?),
            .ratio = c.ratio(),
            .ssim = c.ssim,
            .same_size = c.same_size,
            .counts = refCounts(t.spec, cand.name),
        });
    }
    r.refs = refs.items;

    if (status.get(t.id)) |v| {
        r.note = v.note;
        if (r.status == .new or r.status == .regression) {
            if (std.mem.eql(u8, v.verdict, "wrong")) r.status = .wrong;
        }
        if (r.status == .pass and std.mem.eql(u8, v.verdict, "reference_wrong")) r.status = .pass;
    }
    return r;
}

fn writeDiff(env: *Env, id: []const u8, name: []const u8, px: draw.Pixmap) ![]const u8 {
    const png = try env.wic.encodePng(env.gpa, px);
    defer env.gpa.free(png);
    var safe: [32]u8 = undefined;
    var n: usize = 0;
    for (name) |c| {
        if (n == safe.len) break;
        safe[n] = if (std.ascii.isAlphanumeric(c)) c else '-';
        n += 1;
    }
    const path = try std.fmt.allocPrint(env.arena, "{s}/svg/{s}.diff-{s}.png", .{ review_dir, id, safe[0..n] });
    try writeFile(env, path, png);
    return path;
}

fn diagKinds(a: std.mem.Allocator, d: *const diag.Diagnostics) ![]const u8 {
    var seen: std.EnumSet(diag.Kind) = .empty;
    for (d.items.items) |x| seen.insert(x.kind);
    var aw: std.Io.Writer.Allocating = .init(a);
    var it = seen.iterator();
    var first = true;
    while (it.next()) |k| {
        if (!first) try aw.writer.writeByte(',');
        first = false;
        try aw.writer.writeAll(@tagName(k));
    }
    return aw.written();
}

fn diagText(a: std.mem.Allocator, d: *const diag.Diagnostics) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    try d.write(&aw.writer, "");
    return aw.written();
}

// ------------------------------------------------------------------ review page

/// Whether an SVG file refers to no other file (only fragments and data: URLs), so a copy
/// elsewhere renders the same.
fn selfContained(bytes: []const u8) bool {
    if (std.mem.indexOf(u8, bytes, "@import") != null) return false;
    for ([_][]const u8{ "href=\"", "href='", "url(" }) |key| {
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, bytes, i, key)) |p| {
            i = p + key.len;
            if (key[key.len - 1] == '(') {
                while (i < bytes.len and (bytes[i] == ' ' or bytes[i] == '"' or bytes[i] == '\'')) i += 1;
            }
            const rest = bytes[i..];
            if (rest.len == 0 or rest[0] == '#' or std.mem.startsWith(u8, rest, "data:")) continue;
            // An empty reference (href="") points nowhere.
            if (key[key.len - 1] != '(' and (rest[0] == '"' or rest[0] == '\'')) continue;
            return false;
        }
    }
    return true;
}

/// `bytes` with an xml-stylesheet processing instruction for `css` after the XML
/// declaration; null for encodings it can't be spliced into (UTF-16).
fn withStylesheet(a: std.mem.Allocator, bytes: []const u8, css: []const u8) !?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "\xFF\xFE") or std.mem.startsWith(u8, bytes, "\xFE\xFF")) return null;
    var at: usize = if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) 3 else 0;
    if (std.mem.startsWith(u8, bytes[at..], "<?xml ")) {
        const end = std.mem.indexOfPos(u8, bytes, at, "?>") orelse return null;
        at = end + 2;
    }
    return try std.mem.concat(a, u8, &.{ bytes[0..at], "<?xml-stylesheet type=\"text/css\" href=\"", css, "\"?>", bytes[at..] });
}

/// @font-face rules for the suite's font files: each under its typographic family name
/// (and its legacy one, where that differs), with its weight (range, if variable) and style.
fn fontFaces(env: *Env) ![]const u8 {
    const a = env.arena;
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    for (env.resvg_font_files) |path| {
        const data = std.Io.Dir.cwd().readFileAlloc(env.io, path, a, .limited(64 << 20)) catch continue;
        const info = fontInfo(a, data) orelse continue;
        const url = try fileUrl(a, env.repo_abs, path);
        for ([_][]const u8{ info.family, info.legacy_family }, 0..) |fam, k| {
            if (fam.len == 0 or (k == 1 and std.mem.eql(u8, fam, info.family))) continue;
            try w.print("@font-face {{ font-family: \"{s}\"; src: url(\"{s}\"); font-style: {s}; ", .{ fam, url, if (info.italic) "italic" else "normal" });
            if (info.weight_range) |r| {
                try w.print("font-weight: {d} {d}; }}\n", .{ r[0], r[1] });
            } else try w.print("font-weight: {d}; }}\n", .{info.weight});
        }
    }
    return aw.written();
}

const FontInfo = struct {
    family: []const u8,
    legacy_family: []const u8,
    weight: u16,
    weight_range: ?[2]u16,
    italic: bool,
};

/// Family names (name IDs 16 and 1, Windows platform), OS/2 weight and italic bit, and the
/// wght axis range of a TrueType/OpenType file.
fn fontInfo(a: std.mem.Allocator, data: []const u8) ?FontInfo {
    const u16be = struct {
        fn f(d: []const u8, o: usize) u16 {
            return if (o + 2 <= d.len) std.mem.readInt(u16, d[o..][0..2], .big) else 0;
        }
    }.f;
    const u32be = struct {
        fn f(d: []const u8, o: usize) u32 {
            return if (o + 4 <= d.len) std.mem.readInt(u32, d[o..][0..4], .big) else 0;
        }
    }.f;
    var name_off: usize = 0;
    var os2_off: usize = 0;
    var fvar_off: usize = 0;
    const n = u16be(data, 4);
    for (0..n) |i| {
        const rec = 12 + 16 * i;
        if (rec + 16 > data.len) return null;
        const tag = data[rec..][0..4];
        const off = u32be(data, rec + 8);
        if (std.mem.eql(u8, tag, "name")) name_off = off;
        if (std.mem.eql(u8, tag, "OS/2")) os2_off = off;
        if (std.mem.eql(u8, tag, "fvar")) fvar_off = off;
    }
    if (name_off == 0) return null;
    var info: FontInfo = .{ .family = "", .legacy_family = "", .weight = 400, .weight_range = null, .italic = false };
    var names: [2][]const u8 = .{ "", "" }; // ids 16, 1
    const count = u16be(data, name_off + 2);
    const strings = name_off + u16be(data, name_off + 4);
    for (0..count) |j| {
        const r = name_off + 6 + 12 * j;
        if (u16be(data, r) != 3) continue; // Windows
        const id = u16be(data, r + 6);
        const slot: usize = if (id == 16) 0 else if (id == 1) 1 else continue;
        if (names[slot].len > 0) continue;
        const len = u16be(data, r + 8);
        const start = strings + u16be(data, r + 10);
        if (start + len > data.len) continue;
        // UTF-16BE to ASCII (family names here are ASCII).
        var buf: [128]u8 = undefined;
        var k: usize = 0;
        var p = start;
        while (p + 1 < start + len and k < buf.len) : (p += 2) {
            const c = u16be(data, p);
            buf[k] = if (c < 0x80 and c != '"' and c != '\\') @intCast(c) else '?';
            k += 1;
        }
        names[slot] = a.dupe(u8, buf[0..k]) catch continue;
    }
    info.family = if (names[0].len > 0) names[0] else names[1];
    info.legacy_family = names[1];
    if (info.family.len == 0) return null;
    if (os2_off != 0) {
        info.weight = u16be(data, os2_off + 4);
        info.italic = u16be(data, os2_off + 62) & 1 != 0;
    }
    if (fvar_off != 0) {
        const axes = fvar_off + u16be(data, fvar_off + 4);
        const axis_count = u16be(data, fvar_off + 8);
        const axis_size = u16be(data, fvar_off + 10);
        for (0..axis_count) |i| {
            const ax = axes + axis_size * i;
            if (ax + 20 > data.len) break;
            if (!std.mem.eql(u8, data[ax..][0..4], "wght")) continue;
            const lo: u16 = @intCast(u32be(data, ax + 4) >> 16);
            const hi: u16 = @intCast(u32be(data, ax + 12) >> 16);
            info.weight_range = .{ lo, hi };
        }
    }
    return info;
}

fn fileUrl(a: std.mem.Allocator, repo_abs: []const u8, path: []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll("file:///");
    const absolute = path.len > 2 and path[1] == ':';
    const full = if (absolute) path else try std.fmt.allocPrint(a, "{s}/{s}", .{ repo_abs, path });
    for (full) |c| switch (c) {
        '\\' => try w.writeByte('/'),
        ' ' => try w.writeAll("%20"),
        '#' => try w.writeAll("%23"),
        '%' => try w.writeAll("%25"),
        '?' => try w.writeAll("%3F"),
        else => try w.writeByte(c),
    };
    return aw.written();
}

fn writeReviewPage(env: *Env, results: []const Result) !void {
    const a = env.arena;
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    const run_id = try hashHex(a, std.mem.asBytes(&std.Io.Clock.real.now(env.io)));
    try w.writeAll(page_head);
    try w.print("<script>const RUN = {f}; const LIB = \"svg\"; const TESTS = [\n", .{std.json.fmt(run_id, .{})});
    for (results) |r| {
        if (r.status == .pass) continue;
        try w.print("{{\"id\":{f},\"status\":\"{s}\",\"dark\":{},\"hash\":{f},\"note\":{f},\"err\":{f},\"diags\":{f},\"kinds\":{f},\"ms\":{d:.1}", .{
            std.json.fmt(r.t.id, .{}), @tagName(r.status),         r.t.dark,                   std.json.fmt(r.hash, .{}), std.json.fmt(r.note, .{}),
            std.json.fmt(r.err, .{}),  std.json.fmt(r.diags, .{}), std.json.fmt(r.kinds, .{}), r.ms,
        });
        try w.print(",\"source\":{f}", .{std.json.fmt(try fileUrl(a, env.repo_abs, r.t.file), .{})});
        if (r.t.info.len > 0) try w.print(",\"info\":{f}", .{std.json.fmt(r.t.info, .{})});
        if (r.t.spec) |s| try w.print(",\"spec\":{f}", .{std.json.fmt(s, .{})});
        if (disagree(r.refs)) try w.writeAll(",\"disagree\":true");
        if (r.ours) |o| try w.print(",\"ours\":{f}", .{std.json.fmt(try fileUrl(a, env.repo_abs, o), .{})});
        if (r.baseline) |o| try w.print(",\"baseline\":{f},\"baselineRatio\":{d:.5}", .{ std.json.fmt(try fileUrl(a, env.repo_abs, o), .{}), r.baseline_ratio });
        if (r.baseline_diff) |o| try w.print(",\"baselineDiff\":{f}", .{std.json.fmt(try fileUrl(a, env.repo_abs, o), .{})});
        try w.writeAll(",\"refs\":[");
        for (r.refs, 0..) |ref, k| {
            if (k > 0) try w.writeByte(',');
            try w.print("{{\"name\":{f},\"src\":{f},\"diff\":{f},\"ratio\":{d:.5},\"ssim\":{d:.4},\"sameSize\":{},\"counts\":{}}}", .{
                std.json.fmt(ref.name, .{}),                                                  std.json.fmt(try fileUrl(a, env.repo_abs, ref.src), .{}),
                std.json.fmt(if (ref.diff) |d| try fileUrl(a, env.repo_abs, d) else "", .{}), ref.ratio,
                ref.ssim,                                                                     ref.same_size,
                ref.counts,
            });
        }
        try w.writeAll("]},\n");
    }
    var passed: usize = 0;
    for (results) |r| {
        if (r.status == .pass) passed += 1;
    }
    try w.print("];\nconst PASSED = {d};\n</script>\n", .{passed});
    try w.writeAll(page_body);
    try writeFile(env, try std.fmt.allocPrint(env.arena, "{s}/index.html", .{review_dir}), aw.written());
}

const page_head =
    \\<!doctype html>
    \\<html lang="en"><head><meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>qwire review</title>
    \\<style>
    \\:root { --bg:#f6f7f9; --card:#fff; --fg:#1f2328; --muted:#59636e; --line:#d1d9e0; --accent:#0969da;
    \\  --ok:#1a7f37; --bad:#cf222e; --warn:#9a6700; --chk1:#fff; --chk2:#e6e8eb; }
    \\@media (prefers-color-scheme: dark) { :root { --bg:#0d1117; --card:#151b23; --fg:#e6edf3; --muted:#9198a1;
    \\  --line:#3d444d; --accent:#4493f8; --ok:#3fb950; --bad:#f85149; --warn:#d29922; --chk1:#2a2f36; --chk2:#1f242b; } }
    \\* { box-sizing: border-box; }
    \\body { margin:0; font:14px/1.45 "Segoe UI", system-ui, sans-serif; background:var(--bg); color:var(--fg); }
    \\header { position:sticky; top:0; z-index:2; background:var(--bg); border-bottom:1px solid var(--line); padding:10px 16px; display:flex; flex-wrap:wrap; gap:10px 16px; align-items:center; }
    \\header h1 { font-size:16px; margin:0 8px 0 0; }
    \\header label { display:inline-flex; gap:4px; align-items:center; color:var(--muted); }
    \\input[type=search] { padding:4px 8px; border:1px solid var(--line); border-radius:6px; background:var(--card); color:var(--fg); }
    \\button { padding:4px 10px; border:1px solid var(--line); border-radius:6px; background:var(--card); color:var(--fg); cursor:pointer; font:inherit; }
    \\button.primary { background:var(--accent); color:#fff; border-color:var(--accent); }
    \\button[aria-pressed=true].correct { background:var(--ok); color:#fff; border-color:var(--ok); }
    \\button[aria-pressed=true].wrong { background:var(--bad); color:#fff; border-color:var(--bad); }
    \\button[aria-pressed=true].refwrong { background:var(--warn); color:#fff; border-color:var(--warn); }
    \\main { padding:16px; display:grid; gap:16px; }
    \\.card { background:var(--card); border:1px solid var(--line); border-radius:8px; padding:12px; }
    \\.card h2 { font-size:14px; margin:0 0 6px; font-family:Consolas, monospace; word-break:break-all; }
    \\.tag { display:inline-block; padding:0 6px; border-radius:10px; font-size:12px; margin-left:6px; border:1px solid var(--line); color:var(--muted); }
    \\.tag.regression, .tag.err { color:var(--bad); border-color:var(--bad); }
    \\.tag.new { color:var(--accent); border-color:var(--accent); }
    \\.tag.wrong { color:var(--bad); }
    \\.imgs { display:flex; flex-wrap:wrap; gap:12px; margin:8px 0; }
    \\figure { margin:0; }
    \\figure img { display:block; max-width:min(var(--thumb, 320px), 100%); image-rendering:pixelated; cursor:zoom-in;
    \\  background: repeating-conic-gradient(var(--chk1) 0 25%, var(--chk2) 0 50%) 0 0 / 16px 16px; border:1px solid var(--line); }
    \\figcaption { font-size:12px; color:var(--muted); }
    \\pre { white-space:pre-wrap; font:12px/1.4 Consolas, monospace; background:var(--bg); padding:8px; border-radius:6px; margin:6px 0; max-height:160px; overflow:auto; }
    \\.actions { display:flex; flex-wrap:wrap; gap:8px; align-items:center; }
    \\.actions input { flex:1; min-width:180px; padding:4px 8px; border:1px solid var(--line); border-radius:6px; background:var(--card); color:var(--fg); }
    \\#count { color:var(--muted); }
    \\.viewer { position:fixed; inset:0; z-index:10; background:rgba(0,0,0,.88); display:none; flex-direction:column; }
    \\.viewer.open { display:flex; }
    \\.viewer .bar { display:flex; flex-wrap:wrap; gap:8px 12px; align-items:center; padding:8px 16px; color:#fff; background:rgba(0,0,0,.5); }
    \\.viewer .bar h2 { font:14px Consolas, monospace; margin:0; flex:1; min-width:200px; word-break:break-all; }
    \\.viewer .bar button[aria-pressed=true] { background:var(--accent); color:#fff; border-color:var(--accent); }
    \\.viewer .stage { flex:1; overflow:auto; display:flex; flex-wrap:wrap; gap:16px; padding:16px; align-content:flex-start; justify-content:center; }
    \\.viewer figure img { max-width:none; cursor:default; }
    \\.viewer.fit figure img { max-width:calc((100vw - 32px - 16px * var(--n)) / var(--n)); max-height:calc(100vh - 110px); }
    \\.viewer figcaption { color:#ccc; }
    \\select, input[type=number] { padding:3px 6px; border:1px solid var(--line); border-radius:6px; background:var(--card); color:var(--fg); font:inherit; }
    \\details.legend { margin:12px 16px 0; background:var(--card); border:1px solid var(--line); border-radius:8px; padding:8px 12px; }
    \\details.legend summary { cursor:pointer; font-weight:600; }
    \\.legend dl { display:grid; grid-template-columns:max-content 1fr; gap:4px 16px; margin:8px 0 4px; }
    \\.legend dt { font-weight:600; }
    \\.legend dd { margin:0; color:var(--muted); }
    \\.swatch { display:inline-block; width:12px; height:12px; vertical-align:-1px; border:1px solid var(--line); margin-right:4px; }
    \\.tag.why { color:var(--warn); border-color:var(--warn); }
    \\.tag.explained { color:var(--muted); font-style:italic; }
    \\a { color:var(--accent); }
    \\</style></head><body>
    \\
;

const page_body =
    \\<header>
    \\  <h1>qwire review</h1>
    \\  <span id="count"></span>
    \\  <label>view <select id="view">
    \\    <option value="all">all</option>
    \\    <option value="questionable">questionable</option>
    \\    <option value="unexplained">unexplained</option>
    \\    <option value="disagree">references disagree</option>
    \\  </select></label>
    \\  <label title="Questionable: the closest reference differs on at least this share of pixels">differ &ge; <input type="number" id="qpct" value="5" min="0" max="100" step="0.5" style="width:4.5em">%</label>
    \\  <label title="Questionable: the best structural similarity to a reference is below this">or SSIM &lt; <input type="number" id="qssim" value="0.98" min="0" max="1" step="0.005" style="width:5em"></label>
    \\  <label><input type="checkbox" class="st" value="regression" checked> regression</label>
    \\  <label><input type="checkbox" class="st" value="new" checked> new</label>
    \\  <label><input type="checkbox" class="st" value="wrong"> marked wrong</label>
    \\  <label><input type="checkbox" class="st" value="err" checked> error</label>
    \\  <label><input type="checkbox" id="undecided" checked> undecided only</label>
    \\  <label>max ref diff <input type="number" id="maxdiff" value="100" min="0" max="100" step="0.5" style="width:5em">%</label>
    \\  <label>suite <select id="suite"><option value="">all</option><option value="own/">own</option><option value="resvg/">resvg suite</option></select></label>
    \\  <label>image size <select id="thumb"><option value="320">small</option><option value="480">medium</option><option value="800">large</option><option value="100000">full</option></select></label>
    \\  <input type="search" id="q" placeholder="filter by id">
    \\  <button id="bulk">Mark shown as correct</button>
    \\  <button id="save" class="primary">Download decisions.json</button>
    \\</header>
    \\<details class="legend" id="legend" open>
    \\  <summary>How to read this page</summary>
    \\  <dl>
    \\    <dt>A row</dt><dd>Our render; then, if approved before, the baseline and the difference from it; then each reference followed by the difference from it.
    \\      Click any image to see the row full size (keys: &larr;/&rarr; previous/next test, F fit, 1 actual size, 2 double, Esc close); "image size" sets the thumbnails.
    \\      A checkerboard shows transparent areas.</dd>
    \\    <dt>References</dt><dd><b>resvg suite</b>: the PNG shipped with resvg's test, rendered by resvg at 300 px with its Noto test fonts.
    \\      <b>edge</b>: headless Edge (Chromium), light or dark. <b>resvg</b>: resvg.exe, light only; not used for files with <code>light-dark()</code>, <code>color-scheme</code> or <code>prefers-color-scheme</code>, which it can't render. Captured with <code>qwire refs</code>.</dd>
    \\    <dt>Difference map</dt><dd><span class="swatch" style="background:#bbb"></span>grey: the pixel matches (a faded copy of our render, for orientation).
    \\      <span class="swatch" style="background:#f00"></span>red: a colour channel differs by more than 32/255 from the reference (2/255 from a baseline),
    \\      both composited on white. A thin red outline along edges and text is anti-aliasing; solid red areas are real differences.</dd>
    \\    <dt>Caption numbers</dt><dd><b>%</b>: the share of pixels that are red. <b>SSIM</b>: structural similarity of brightness in 8&times;8 blocks, 0 to 1
    \\      (1 = identical); it tolerates anti-aliasing better than the red count. "size differs": the images aren't the same size.</dd>
    \\    <dt>Status</dt><dd><b>new</b>: no approved baseline yet. <b>regression</b>: differs from its approved baseline. <b>marked wrong</b>: you marked it wrong earlier
    \\      (still failing). <b>error</b>: couldn't be parsed or rendered. Tests matching their baseline aren't listed.</dd>
    \\    <dt>Views</dt><dd><b>questionable</b>: errors, regressions, tests with no reference, and tests whose closest reference differs on at least the given share
    \\      of pixels or has an SSIM below the given value. <b>unexplained</b>: the questionable ones whose diagnostics don't explain the difference
    \\      (no unsupported feature, approximation or missing font reported). Questionable views list the worst first.</dd>
    \\    <dt>Buttons</dt><dd><b>Correct</b>: our render becomes the baseline. <b>Wrong</b>: stays failing, with your note. <b>Reference wrong</b>: our render becomes
    \\      the baseline and the reference is noted as off. Download decisions.json, then run <code>zig build run -- approve &lt;file&gt;</code>.</dd>
    \\  </dl>
    \\</details>
    \\<main id="list"></main>
    \\<script>
    \\const key = "qwire-decisions-" + LIB;
    \\let saved = {};
    \\try { saved = JSON.parse(localStorage.getItem(key) || "{}"); } catch (e) {}
    \\if (saved.run !== RUN) saved = { run: RUN, d: saved.d || {} };
    \\function persist() { try { localStorage.setItem(key, JSON.stringify(saved)); } catch (e) {} count(); }
    \\// Scores use only references that follow the spec (tests/resvg-references.txt).
    \\const scored = t => t.refs.filter(r => r.counts !== false);
    \\const bestRef = t => scored(t).length ? Math.min(...scored(t).map(r => r.ratio)) : 1;
    \\const bestSsim = t => scored(t).length ? Math.max(...scored(t).map(r => r.sameSize ? r.ssim : 0)) : 0;
    \\const EXPLAINING = ["unsupported", "approximation", "missing_font"];
    \\const explainedBy = t => (t.kinds ? t.kinds.split(",") : []).filter(k => EXPLAINING.includes(k));
    \\function why(t) {
    \\  if (t.status === "err") return "error";
    \\  if (t.status === "regression") return "regression";
    \\  if (t.spec === "none") return "no reference follows the spec";
    \\  if (!scored(t).length) return "no reference";
    \\  const pct = parseFloat(document.getElementById("qpct").value) / 100;
    \\  const minSsim = parseFloat(document.getElementById("qssim").value);
    \\  const r = [];
    \\  if (bestRef(t) >= pct) r.push("differs " + (bestRef(t) * 100).toFixed(1) + "%");
    \\  if (bestSsim(t) < minSsim) r.push("SSIM " + bestSsim(t).toFixed(3));
    \\  return r.join(", ");
    \\}
    \\const prefs = (() => { try { return JSON.parse(localStorage.getItem("qwire-review-prefs") || "{}"); } catch (e) { return {}; } })();
    \\function savePrefs() { try { localStorage.setItem("qwire-review-prefs", JSON.stringify(prefs)); } catch (e) {} }
    \\function applyThumb() { document.documentElement.style.setProperty("--thumb", document.getElementById("thumb").value + "px"); }
    \\document.getElementById("thumb").addEventListener("change", applyThumb);
    \\for (const id of ["view", "qpct", "qssim", "suite", "thumb"]) { if (prefs[id] != null) document.getElementById(id).value = prefs[id];
    \\  document.getElementById(id).addEventListener("change", () => { prefs[id] = document.getElementById(id).value; savePrefs(); draw(); }); }
    \\const legend = document.getElementById("legend");
    \\if (prefs.legendClosed) legend.open = false;
    \\legend.addEventListener("toggle", () => { prefs.legendClosed = !legend.open; savePrefs(); });
    \\const el = (tag, attrs = {}, ...kids) => { const e = document.createElement(tag); Object.assign(e, attrs); for (const k of kids) e.append(k); return e; };
    \\function fig(src, cap) { return el("figure", {}, el("img", { src, loading: "lazy", alt: cap }), el("figcaption", { textContent: cap })); }
    \\function figures(t) {
    \\  const out = [];
    \\  if (t.ours) out.push([t.ours, "ours" + (t.dark ? " (dark)" : "")]);
    \\  if (t.baseline) out.push([t.baseline, "approved baseline"]);
    \\  if (t.baselineDiff) out.push([t.baselineDiff, "vs baseline: " + (t.baselineRatio * 100).toFixed(2) + "%"]);
    \\  for (const r of t.refs) { const n = r.name + (r.counts === false ? " (deviates from the spec)" : ""); out.push([r.src, n]); if (r.diff) out.push([r.diff, "vs " + n + ": " + (r.ratio * 100).toFixed(2) + "%, SSIM " + r.ssim.toFixed(3) + (r.sameSize ? "" : ", size differs")]); }
    \\  return out;
    \\}
    \\const viewer = el("div", { className: "viewer fit" });
    \\const vTitle = el("h2");
    \\const vStage = el("div", { className: "stage" });
    \\let vTest = null, vZoom = "fit";
    \\const zoomButtons = {};
    \\for (const [z, label] of [["fit", "Fit"], ["1", "1:1"], ["2", "2\u00d7"]]) zoomButtons[z] = el("button", { textContent: label, onclick: () => setZoom(z) });
    \\viewer.append(el("div", { className: "bar" }, vTitle,
    \\  el("button", { textContent: "\u2190 Previous", onclick: () => step(-1) }), el("button", { textContent: "Next \u2192", onclick: () => step(1) }),
    \\  zoomButtons.fit, zoomButtons["1"], zoomButtons["2"], el("button", { textContent: "Close", onclick: () => closeViewer() })), vStage);
    \\document.body.append(viewer);
    \\function sizeImg(img) { if (vZoom === "fit") { img.style.width = ""; } else { img.style.width = (img.naturalWidth * Number(vZoom)) + "px"; } }
    \\function setZoom(z) { vZoom = z; viewer.classList.toggle("fit", z === "fit"); for (const k in zoomButtons) zoomButtons[k].setAttribute("aria-pressed", k === z ? "true" : "false"); for (const img of vStage.querySelectorAll("img")) sizeImg(img); }
    \\function showViewer() {
    \\  const t = vTest;
    \\  vTitle.textContent = t.id + "  (" + t.status + ")";
    \\  const figs = figures(t).map(([src, cap]) => { const img = el("img", { src, alt: cap }); img.onload = () => sizeImg(img); return el("figure", {}, img, el("figcaption", { textContent: cap })); });
    \\  viewer.style.setProperty("--n", Math.max(1, Math.min(figs.length, 3)));
    \\  vStage.replaceChildren(...figs);
    \\  setZoom(vZoom);
    \\}
    \\function openViewer(t) { vTest = t; viewer.classList.add("open"); showViewer(); }
    \\function closeViewer() { viewer.classList.remove("open"); }
    \\function step(d) { const i = current.indexOf(vTest); const j = i + d; if (j >= 0 && j < current.length) { vTest = current[j]; showViewer(); } }
    \\document.addEventListener("keydown", e => {
    \\  if (!viewer.classList.contains("open")) return;
    \\  if (e.key === "Escape") closeViewer(); else if (e.key === "ArrowRight") step(1); else if (e.key === "ArrowLeft") step(-1);
    \\  else if (e.key === "f" || e.key === "F") setZoom("fit"); else if (e.key === "1") setZoom("1"); else if (e.key === "2") setZoom("2"); else return;
    \\  e.preventDefault();
    \\});
    \\viewer.addEventListener("click", e => { if (e.target === viewer || e.target === vStage) closeViewer(); });
    \\function card(t) {
    \\  const d = saved.d[t.id];
    \\  const c = el("section", { className: "card" });
    \\  const h = el("h2", { textContent: t.id });
    \\  h.append(el("span", { className: "tag " + t.status, textContent: t.status }));
    \\  if (scored(t).length) h.append(el("span", { className: "tag", textContent: "ref diff " + (bestRef(t) * 100).toFixed(2) + "%" }));
    \\  if (t.disagree) h.append(el("span", { className: "tag why", textContent: "references disagree" }));
    \\  const reason = why(t);
    \\  if (reason) h.append(el("span", { className: "tag why", textContent: reason }));
    \\  const expl = explainedBy(t);
    \\  if (reason && expl.length) h.append(el("span", { className: "tag explained", textContent: "explained by: " + expl.join(", ").replace(/_/g, " ") }));
    \\  c.append(h);
    \\  const imgs = el("div", { className: "imgs" });
    \\  for (const [src, cap] of figures(t)) { const f = fig(src, cap); f.querySelector("img").onclick = () => openViewer(t); imgs.append(f); }
    \\  c.append(imgs);
    \\  if (t.info) c.append(el("p", { textContent: t.info }));
    \\  if (t.spec) c.append(el("p", { textContent: t.spec === "none" ? "No reference follows the spec here: judge it by the spec." : "Follows the spec here: " + t.spec.split(",").join(", ") + " (only these count)." }));
    \\  if (t.err) c.append(el("pre", { textContent: t.err }));
    \\  if (t.diags) c.append(el("pre", { textContent: t.diags.trim() }));
    \\  if (t.note) c.append(el("p", { textContent: "Note: " + t.note }));
    \\  const actions = el("div", { className: "actions" });
    \\  const note = el("input", { placeholder: "note (why it's wrong)", value: d ? d.note : "" });
    \\  const mk = (v, label, cls) => { const b = el("button", { textContent: label, className: cls }); b.setAttribute("aria-pressed", d && d.verdict === v ? "true" : "false");
    \\    b.onclick = () => { const cur = saved.d[t.id]; if (cur && cur.verdict === v) delete saved.d[t.id]; else saved.d[t.id] = { verdict: v, note: note.value, hash: t.hash };
    \\      persist(); c.replaceWith(card(t)); }; return b; };
    \\  note.onchange = () => { if (saved.d[t.id]) { saved.d[t.id].note = note.value; persist(); } };
    \\  if (t.ours) actions.append(mk("correct", "Correct", "correct"), mk("wrong", "Wrong", "wrong"), mk("reference_wrong", "Reference wrong", "refwrong"), note);
    \\  actions.append(el("a", { href: t.source, textContent: "source", target: "_blank" }));
    \\  c.append(actions);
    \\  return c;
    \\}
    \\function shown() {
    \\  const sts = new Set([...document.querySelectorAll(".st:checked")].map(x => x.value));
    \\  const q = document.getElementById("q").value.toLowerCase();
    \\  const suite = document.getElementById("suite").value;
    \\  const max = parseFloat(document.getElementById("maxdiff").value) / 100;
    \\  const und = document.getElementById("undecided").checked;
    \\  const view = document.getElementById("view").value;
    \\  const inView = t => view === "all" || (view === "disagree" ? !!t.disagree : why(t) !== "" && (view === "questionable" || explainedBy(t).length === 0));
    \\  const list = TESTS.filter(t => sts.has(t.status) && t.id.startsWith(suite) && t.id.toLowerCase().includes(q) && (max >= 1 || bestRef(t) <= max) && (!und || !saved.d[t.id]) && inView(t));
    \\  // "all" lists the closest first (for bulk approval); questionable views the worst first.
    \\  return view === "all" ? list.sort((a, b) => bestRef(a) - bestRef(b) || a.id.localeCompare(b.id))
    \\    : list.sort((a, b) => (bestSsim(a) - bestSsim(b)) || (bestRef(b) - bestRef(a)) || a.id.localeCompare(b.id));
    \\}
    \\let current = [];
    \\function draw() {
    \\  current = shown();
    \\  const list = document.getElementById("list");
    \\  list.replaceChildren(...current.slice(0, 300).map(card));
    \\  if (current.length > 300) list.append(el("p", { textContent: (current.length - 300) + " more: narrow the filter to see them." }));
    \\  count();
    \\}
    \\function count() {
    \\  const n = Object.keys(saved.d).length;
    \\  document.getElementById("count").textContent = TESTS.length + " to review (" + PASSED + " pass), " + current.length + " shown, " + n + " decided";
    \\}
    \\for (const x of document.querySelectorAll("header input, header select")) x.addEventListener("input", draw);
    \\document.getElementById("bulk").onclick = () => {
    \\  const todo = current.filter(t => t.ours && !saved.d[t.id]);
    \\  if (!todo.length || !confirm("Mark " + todo.length + " shown tests as correct?")) return;
    \\  for (const t of todo) saved.d[t.id] = { verdict: "correct", note: "", hash: t.hash };
    \\  persist(); draw();
    \\};
    \\document.getElementById("save").onclick = () => {
    \\  const decisions = Object.entries(saved.d).map(([id, v]) => ({ id, verdict: v.verdict, note: v.note || "", hash: v.hash }));
    \\  const blob = new Blob([JSON.stringify({ run: RUN, lib: LIB, decisions }, null, 1)], { type: "application/json" });
    \\  const a = el("a", { href: URL.createObjectURL(blob), download: "decisions.json" });
    \\  document.body.append(a); a.click(); a.remove();
    \\  alert("Saved decisions.json. Apply it with:\n\nzig build run -- approve <path to decisions.json>");
    \\};
    \\applyThumb();
    \\draw();
    \\</script></body></html>
    \\
;

// ------------------------------------------------------------------ approve

pub fn approve(env: *Env, path: []const u8) !u8 {
    const a = env.arena;
    const data = std.Io.Dir.cwd().readFileAlloc(env.io, path, a, .limited(64 << 20)) catch |e| {
        try env.out.print("can't read {s}: {t}\n", .{ path, e });
        return 1;
    };
    const Decision = struct { id: []const u8, verdict: []const u8, note: []const u8 = "", hash: []const u8 = "" };
    const File = struct { run: []const u8 = "", lib: []const u8 = "svg", decisions: []const Decision };
    const parsed = std.json.parseFromSliceLeaky(File, a, data, .{ .ignore_unknown_fields = true }) catch |e| {
        try env.out.print("{s} is not a decisions file: {t}\n", .{ path, e });
        return 1;
    };
    if (!std.mem.eql(u8, parsed.lib, "svg") and !std.mem.eql(u8, parsed.lib, "math")) {
        try env.out.print("unknown library '{s}'\n", .{parsed.lib});
        return 1;
    }
    var status = try loadStatus(env, parsed.lib);
    var approved: usize = 0;
    var marked: usize = 0;
    var skipped: usize = 0;
    for (parsed.decisions) |d| {
        if (std.mem.indexOf(u8, d.id, "..") != null) {
            skipped += 1;
            continue;
        }
        const render_path = try std.fmt.allocPrint(a, "{s}/{s}/{s}.png", .{ review_dir, parsed.lib, d.id });
        const baseline = try std.fmt.allocPrint(a, "tests/{s}/baselines/{s}.png", .{ parsed.lib, d.id });
        if (std.mem.eql(u8, d.verdict, "wrong")) {
            try status.put(a, d.id, .{ .verdict = "wrong", .note = d.note });
            marked += 1;
            continue;
        }
        if (!std.mem.eql(u8, d.verdict, "correct") and !std.mem.eql(u8, d.verdict, "reference_wrong")) {
            try env.out.print("  {s}: unknown verdict '{s}'; skipped\n", .{ d.id, d.verdict });
            skipped += 1;
            continue;
        }
        const png = std.Io.Dir.cwd().readFileAlloc(env.io, render_path, a, .limited(64 << 20)) catch {
            try env.out.print("  {s}: no render in {s}; run the tests again\n", .{ d.id, review_dir });
            skipped += 1;
            continue;
        };
        if (!std.mem.eql(u8, try hashHex(a, png), d.hash)) {
            try env.out.print("  {s}: the render changed since it was reviewed; skipped (review it again)\n", .{d.id});
            skipped += 1;
            continue;
        }
        try writeFile(env, baseline, png);
        approved += 1;
        if (std.mem.eql(u8, d.verdict, "reference_wrong")) {
            try status.put(a, d.id, .{ .verdict = "reference_wrong", .note = d.note });
        } else _ = status.orderedRemove(d.id);
    }
    try saveStatus(env, parsed.lib, &status);
    try env.out.print("{d} baselines approved, {d} marked wrong, {d} skipped\n", .{ approved, marked, skipped });
    return if (skipped > 0) 1 else 0;
}

// ------------------------------------------------------------------ reference capture

pub fn captureReferences(env: *Env, cfg: Config) !u8 {
    const a = env.arena;
    // The resvg suite brings its own references; Edge is captured only for the tests listed
    // in tests/resvg-references.txt (see there).
    const all = try listTests(env, cfg);
    const ref_list = try resvgReferenceList(env);
    var picked: std.ArrayList(Test) = .empty;
    for (all) |t| {
        if (t.suite == .resvg and !ref_list.contains(t.id["resvg/".len..])) continue;
        try picked.append(a, t);
    }
    const tests = picked.items;
    const edge = cfg.edge orelse "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe";
    const have_edge = exists(env.io, edge);
    // Firefox (Gecko) as a second, independent engine for the listed resvg tests.
    const firefox = cfg.firefox orelse "C:\\Program Files\\Mozilla Firefox\\firefox.exe";
    const have_firefox = exists(env.io, firefox);
    if (!have_firefox) try env.out.print("Firefox not found at {s} (set \"firefox\" in tests/local.json)\n", .{firefox});
    // (Firefox wants backslashes in its -profile and -screenshot paths.)
    const ff_profile = try backslashes(a, try std.fmt.allocPrint(a, "{s}/zig-out/firefox-profile", .{env.repo_abs}));
    if (have_firefox) {
        // A throwaway profile; headless screenshots need software rendering here.
        try std.Io.Dir.cwd().createDirPath(env.io, "zig-out/firefox-profile");
        try writeFile(env, "zig-out/firefox-profile/user.js",
            \\user_pref("gfx.webrender.software", true);
            \\user_pref("gfx.webrender.compositor", false);
            \\user_pref("layers.acceleration.disabled", true);
            \\user_pref("browser.shell.checkDefaultBrowser", false);
            \\user_pref("security.fileuri.strict_origin_policy", false);
            \\
        );
    }
    // The suite's fonts for the browsers: text tests get a copy that links this stylesheet.
    const fonts_css: ?[]const u8 = if (env.resvg_font_files.len > 0) blk: {
        try std.Io.Dir.cwd().createDirPath(env.io, "zig-out/edge-wrap");
        try writeFile(env, "zig-out/edge-wrap/fonts.css", try fontFaces(env));
        break :blk try fileUrl(a, env.repo_abs, "zig-out/edge-wrap/fonts.css");
    } else null;
    const have_resvg = if (cfg.resvg_exe) |r| exists(env.io, r) else false;
    if (!have_edge) try env.out.print("Edge not found at {s} (set \"edge\" in tests/local.json)\n", .{edge});
    if (!have_resvg) try env.out.print("resvg not configured (set \"resvg_exe\" in tests/local.json)\n", .{});
    const profile = try std.fmt.allocPrint(a, "{s}/zig-out/edge-profile", .{env.repo_abs});
    var made: usize = 0;
    var failed: usize = 0;
    for (tests) |t| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(env.io, t.file, env.gpa, .limited(64 << 20)) catch continue;
        defer env.gpa.free(bytes);
        var doc = svg.Document.parse(env.gpa, bytes, .{}) catch continue;
        const size = doc.intrinsicSize();
        doc.deinit();
        const w: u32 = @intFromFloat(@max(1, @ceil(size[0])));
        const h: u32 = @intFromFloat(@max(1, @ceil(size[1])));
        const abs_file = if (std.fs.path.isAbsolute(t.file)) t.file else try std.fmt.allocPrint(a, "{s}/{s}", .{ env.repo_abs, t.file });
        if (t.suite == .resvg) {
            // Headless Edge lays pages out at least ~500 px wide: the SVG goes in an iframe at
            // its own size, zoomed by a whole factor to at least that (the runner renders
            // ours at the same size to compare). Firefox gets the same page.
            const k: u32 = @max(1, (500 + w - 1) / w);
            const wrap_rel = try std.fmt.allocPrint(a, "zig-out/edge-wrap/{s}.html", .{t.id});
            try std.Io.Dir.cwd().createDirPath(env.io, parentDir(wrap_rel));
            // Text is drawn with the suite's own fonts, as resvg's references and our
            // comparison render are: a copy of the file links them in (a processing
            // instruction, so the document tree is the same). Files that refer to others
            // nearby are loaded as they are.
            var page_file = abs_file;
            if (fonts_css) |css| if (std.mem.indexOf(u8, bytes, "<text") != null and selfContained(bytes)) {
                if (try withStylesheet(a, bytes, css)) |copy| {
                    const copy_rel = try std.fmt.allocPrint(a, "zig-out/edge-wrap/{s}.svg", .{t.id});
                    try writeFile(env, copy_rel, copy);
                    page_file = try std.fmt.allocPrint(a, "{s}/{s}", .{ env.repo_abs, copy_rel });
                }
            };
            const html = try std.fmt.allocPrint(a,
                \\<!doctype html><meta charset="utf-8"><style>html,body{{margin:0;overflow:hidden;background:transparent}}
                \\iframe{{border:0;display:block;width:{d}px;height:{d}px;zoom:{d}}}</style><iframe src="{s}"></iframe>
            , .{ w, h, k, try fileUrl(a, env.repo_abs, page_file) });
            try writeFile(env, wrap_rel, html);
            const wrap_url = try fileUrl(a, env.repo_abs, try std.fmt.allocPrint(a, "{s}/{s}", .{ env.repo_abs, wrap_rel }));
            if (have_firefox) {
                const ff_rel = try std.fmt.allocPrint(a, "tests/svg/references/{s}.firefox.png", .{t.id});
                try std.Io.Dir.cwd().createDirPath(env.io, parentDir(ff_rel));
                const ff_abs = try backslashes(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ env.repo_abs, ff_rel }));
                std.Io.Dir.cwd().deleteFile(env.io, ff_rel) catch {};
                _ = runTool(env, &.{
                    firefox,                                                        "-headless",
                    "-no-remote",                                                   "-profile",
                    ff_profile,                                                     "-window-size",
                    try std.fmt.allocPrint(a, "{d},{d}", .{ w * k, h * k }), "-screenshot",
                    ff_abs,                                                         wrap_url,
                });
                // Firefox exits 0 even when it took no screenshot.
                if (exists(env.io, ff_rel)) made += 1 else {
                    failed += 1;
                    try env.out.print("  no Firefox screenshot for {s}\n", .{t.id});
                }
            }
            if (!have_edge) continue;
            const out_rel = try std.fmt.allocPrint(a, "tests/svg/references/{s}.edge.png", .{t.id});
            try std.Io.Dir.cwd().createDirPath(env.io, parentDir(out_rel));
            const ok = runTool(env, &.{
                edge,
                "--headless",
                "--disable-gpu",
                "--hide-scrollbars",
                "--no-first-run",
                "--force-device-scale-factor=1",
                "--default-background-color=00000000",
                "--allow-file-access-from-files",
                try std.fmt.allocPrint(a, "--user-data-dir={s}", .{profile}),
                try std.fmt.allocPrint(a, "--window-size={d},{d}", .{ w * k, h * k }),
                try std.fmt.allocPrint(a, "--screenshot={s}/{s}", .{ env.repo_abs, out_rel }),
                "--blink-settings=preferredColorScheme=1",
                try fileUrl(a, env.repo_abs, try std.fmt.allocPrint(a, "{s}/{s}", .{ env.repo_abs, wrap_rel })),
            });
            if (ok) made += 1 else failed += 1;
            continue;
        }
        if (have_edge) {
            const out_rel = try std.fmt.allocPrint(a, "tests/svg/references/{s}.edge.png", .{t.id});
            try std.Io.Dir.cwd().createDirPath(env.io, parentDir(out_rel));
            const out_abs = try std.fmt.allocPrint(a, "{s}/{s}", .{ env.repo_abs, out_rel });
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(a, &.{
                edge,
                "--headless",
                "--disable-gpu",
                "--hide-scrollbars",
                "--no-first-run",
                "--force-device-scale-factor=1",
                "--default-background-color=00000000",
                try std.fmt.allocPrint(a, "--user-data-dir={s}", .{profile}),
                try std.fmt.allocPrint(a, "--window-size={d},{d}", .{ w, h }),
                try std.fmt.allocPrint(a, "--screenshot={s}", .{out_abs}),
            });
            // Pin the scheme: headless Edge otherwise follows the Windows theme.
            // (Blink's PreferredColorScheme: 0 = dark, 1 = light.)
            if (t.dark) {
                try argv.appendSlice(a, &.{ "--force-dark-mode", "--blink-settings=preferredColorScheme=0" });
            } else try argv.append(a, "--blink-settings=preferredColorScheme=1");
            try argv.append(a, try fileUrl(a, env.repo_abs, abs_file));
            if (runTool(env, argv.items)) made += 1 else failed += 1;
        }
        if (have_resvg and !t.dark) resvg: {
            const out_rel = try std.fmt.allocPrint(a, "tests/svg/references/{s}.resvg.png", .{t.id});
            if (usesTheming(bytes)) {
                // resvg supports neither light-dark(), color-scheme nor prefers-color-scheme:
                // its render would be wrong, so none is kept.
                std.Io.Dir.cwd().deleteFile(env.io, out_rel) catch {};
                break :resvg;
            }
            try std.Io.Dir.cwd().createDirPath(env.io, parentDir(out_rel));
            if (runTool(env, &.{ cfg.resvg_exe.?, abs_file, out_rel })) made += 1 else failed += 1;
        }
    }
    try env.out.print("{d} references captured, {d} failed\n", .{ made, failed });
    return if (failed > 0) 1 else 0;
}

/// Whether an SVG uses theming that resvg doesn't support (so its references are skipped).
fn usesTheming(src: []const u8) bool {
    for ([_][]const u8{ "light-dark(", "color-scheme", "prefers-color-scheme" }) |needle| {
        if (std.mem.indexOf(u8, src, needle) != null) return true;
    }
    return false;
}

fn runTool(env: *Env, argv: []const []const u8) bool {
    const r = std.process.run(env.gpa, env.io, .{
        .argv = argv,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
    }) catch |e| {
        env.out.print("  {s}: {t}\n", .{ argv[0], e }) catch {};
        return false;
    };
    defer env.gpa.free(r.stdout);
    defer env.gpa.free(r.stderr);
    const ok = switch (r.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) env.out.print("  failed: {s}\n{s}\n", .{ argv[argv.len - 1], r.stderr }) catch {};
    return ok;
}
