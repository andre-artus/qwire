//! Math test runner, reference capture (LuaLaTeX + unicode-math, KaTeX + Edge), and review page.
//!
//! Layout (relative to repository root):
//!   tests/math/own/**/*.tex              committed own corpus (TeXbook, mdview samples, own cases)
//!   <katex_suite> (ss_data.yaml)         KaTeX screenshotter corpus (via tests/local.json)
//!   <textbook_dir>/**/*.md               real textbook Markdown formulas (via tests/local.json)
//!   tests/math/baselines/<id>.png        approved renders (committed)
//!   tests/math/references/<id>.<ref>.png captured by `qwire-math refs` (not committed)
//!   tests/math/status.json               owner verdicts: wrong / reference_wrong
//!   zig-out/review-math/                 renders, diffs, and index.html of the last run

const std = @import("std");
const win = @import("win");
const draw = @import("draw");
const diag = @import("diag");
const math = @import("math");
const compare = @import("compare.zig");

pub var review_dir: []const u8 = "zig-out/review-math";

pub const FontSel = enum { cambria, lm, stix2, newcm, both, all };
pub const RefSel = enum { all, lualatex, xelatex, mathml, katex };

pub const Config = struct {
    katex_suite: ?[]const u8 = null,
    katex_dist: ?[]const u8 = null,
    temml_dir: ?[]const u8 = null,
    mathjax_suite: ?[]const u8 = null,
    microtex_samples: ?[]const u8 = null,
    textbook_dir: ?[]const u8 = null,
    edge: ?[]const u8 = null,
    lualatex: ?[]const u8 = null,
    xelatex: ?[]const u8 = null,
    pdftoppm: ?[]const u8 = null,
    math_font_dirs: []const []const u8 = &.{},
    filter: ?[]const u8 = null,
    own: bool = true,
    katex: bool = true,
    mozilla: bool = true,
    wiki: bool = true,
    temml: bool = true,
    mathjax: bool = true,
    microtex: bool = true,
    textbook: bool = true,
    check: bool = false,
    force_refs: bool = false,
    font_sel: FontSel = .all,
    ref_sel: RefSel = .all,
    limit: ?usize = null,
};

pub fn loadLocalConfig(arena: std.mem.Allocator, io: std.Io, cfg: *Config) void {
    const data = std.Io.Dir.cwd().readFileAlloc(io, "tests/local.json", arena, .limited(1 << 20)) catch return;
    const Local = struct {
        katex_suite: ?[]const u8 = null,
        katex_dist: ?[]const u8 = null,
        temml_dir: ?[]const u8 = null,
        mathjax_suite: ?[]const u8 = null,
        microtex_samples: ?[]const u8 = null,
        textbook_dir: ?[]const u8 = null,
        edge: ?[]const u8 = null,
        lualatex: ?[]const u8 = null,
        xelatex: ?[]const u8 = null,
        pdftoppm: ?[]const u8 = null,
        math_font_dirs: []const []const u8 = &.{},
    };
    const parsed = std.json.parseFromSliceLeaky(Local, arena, data, .{ .ignore_unknown_fields = true }) catch return;
    if (cfg.katex_suite == null) cfg.katex_suite = parsed.katex_suite;
    if (cfg.katex_dist == null) cfg.katex_dist = parsed.katex_dist;
    if (cfg.temml_dir == null) cfg.temml_dir = parsed.temml_dir;
    if (cfg.mathjax_suite == null) cfg.mathjax_suite = parsed.mathjax_suite;
    if (cfg.microtex_samples == null) cfg.microtex_samples = parsed.microtex_samples;
    if (cfg.textbook_dir == null) cfg.textbook_dir = parsed.textbook_dir;
    if (cfg.edge == null) cfg.edge = parsed.edge;
    if (cfg.lualatex == null) cfg.lualatex = parsed.lualatex;
    if (cfg.xelatex == null) cfg.xelatex = parsed.xelatex;
    if (cfg.pdftoppm == null) cfg.pdftoppm = parsed.pdftoppm;
    if (cfg.math_font_dirs.len == 0) cfg.math_font_dirs = parsed.math_font_dirs;
}

/// Recursively collects `.otf` and `.ttf` font files from the given directories.
pub fn collectFontFiles(arena: std.mem.Allocator, io: std.Io, dirs: []const []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (dirs) |d| {
        const clean_d = try arena.dupe(u8, d);
        for (clean_d) |*ch| if (ch.* == '/') {
            ch.* = '\\';
        };
        var dir = (if (std.fs.path.isAbsolute(clean_d))
            std.Io.Dir.openDirAbsolute(io, clean_d, .{ .iterate = true })
        else
            std.Io.Dir.cwd().openDir(io, clean_d, .{ .iterate = true })) catch continue;
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |e| {
            if (e.kind != .file) continue;
            if (!std.ascii.endsWithIgnoreCase(e.path, ".otf") and !std.ascii.endsWithIgnoreCase(e.path, ".ttf")) continue;
            const joined = try std.fs.path.join(arena, &.{ clean_d, e.path });
            for (joined) |*ch| if (ch.* == '/') {
                ch.* = '\\';
            };
            try list.append(arena, joined);
        }
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return list.items;
}

pub const Env = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    ctx: *math.Context,
    renderer: *draw.Renderer,
    wic: *win.wic.Factory,
    repo_abs: []const u8,
};

const Suite = enum { own, katex, mozilla, wiki, temml, mathjax, microtex, textbook };

const FontChoice = enum {
    cambria,
    lm,
    stix2,
    newcm,

    fn tag(f: FontChoice) []const u8 {
        return switch (f) {
            .cambria => "cambria",
            .lm => "lm",
            .stix2 => "stix2",
            .newcm => "newcm",
        };
    }
    fn family(f: FontChoice) []const u8 {
        return switch (f) {
            .cambria => "Cambria Math",
            .lm => "Latin Modern Math",
            .stix2 => "STIX Two Math",
            .newcm => "NewComputerModern Math",
        };
    }
    fn texMathFont(f: FontChoice) []const u8 {
        return switch (f) {
            .cambria => "Cambria Math",
            .lm => "Latin Modern Math",
            .stix2 => "STIX Two Math",
            .newcm => "NewCMMath-Regular.otf",
        };
    }
    fn texMainFont(f: FontChoice) []const u8 {
        return switch (f) {
            .cambria => "Cambria",
            .lm => "Latin Modern Roman",
            .stix2 => "STIX Two Text",
            .newcm => "NewCM10-Regular.otf",
        };
    }
};

const Case = struct {
    id: []const u8,
    base_id: []const u8,
    tex: []const u8,
    style: math.Style,
    font: FontChoice,
    suite: Suite,
    nolatex: bool = false,
    ignore_print_only: bool = false,
    macros: ?[]const u8 = null,
};

const Status = enum { pass, regression, new, wrong, reference_wrong, err };

const RefResult = struct {
    name: []const u8,
    src: []const u8,
    diff: ?[]const u8,
    ratio: f32,
    ssim: f32,
    same_size: bool,
    /// Layout-only reference (different font family, e.g. KaTeX CM fonts): no pixel-diff score.
    layout_only: bool = false,
};

const Result = struct {
    c: Case,
    status: Status,
    ours: ?[]const u8 = null,
    hash: []const u8 = "",
    baseline: ?[]const u8 = null,
    baseline_diff: ?[]const u8 = null,
    baseline_ratio: f32 = 0,
    refs: []const RefResult = &.{},
    diags: []const u8 = "",
    note: []const u8 = "",
    err: []const u8 = "",
    ms: f32 = 0,
};

const Verdict = struct { verdict: []const u8, note: []const u8 = "" };

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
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

// ------------------------------------------------------------ Corpus discovery

fn addFontVariants(a: std.mem.Allocator, out: *std.ArrayList(Case), sel: FontSel, base: Case) !void {
    const choices: []const FontChoice = switch (sel) {
        .cambria => &.{.cambria},
        .lm => &.{.lm},
        .stix2 => &.{.stix2},
        .newcm => &.{.newcm},
        .both => &.{ .cambria, .lm },
        .all => &.{ .cambria, .lm, .stix2, .newcm },
    };
    for (choices) |fc| {
        var c = base;
        c.font = fc;
        c.id = try std.fmt.allocPrint(a, "{s}@{s}", .{ base.base_id, fc.tag() });
        try out.append(a, c);
    }
}

fn listCases(env: *Env, cfg: Config) ![]Case {
    const a = env.arena;
    var out: std.ArrayList(Case) = .empty;

    // 1. Own corpus: tests/math/own/**/*.tex
    if (cfg.own and exists(env.io, "tests/math/own")) {
        var dir = try std.Io.Dir.cwd().openDir(env.io, "tests/math/own", .{ .iterate = true });
        defer dir.close(env.io);
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(env.io)) |e| {
            if (e.kind != .file or !std.ascii.endsWithIgnoreCase(e.path, ".tex")) continue;
            const rel_raw = e.path[0 .. e.path.len - 4];
            const rel = try a.dupe(u8, rel_raw);
            for (rel) |*ch| if (ch.* == '\\') {
                ch.* = '/';
            };
            const full = try std.fmt.allocPrint(a, "tests/math/own/{s}", .{e.path});
            const content = std.Io.Dir.cwd().readFileAlloc(env.io, full, a, .limited(1 << 20)) catch continue;
            const parsed = parseOwnTex(a, content);
            try addFontVariants(a, &out, cfg.font_sel, .{
                .id = "",
                .base_id = try std.fmt.allocPrint(a, "own/{s}", .{rel}),
                .tex = parsed.tex,
                .style = parsed.style,
                .font = .cambria,
                .suite = .own,
                .nolatex = parsed.nolatex,
                .ignore_print_only = parsed.ignore_print_only,
                .macros = parsed.macros,
            });
        }
    }

    // 2. KaTeX ss_data.yaml (in place via tests/local.json)
    if (cfg.katex) if (cfg.katex_suite) |path| {
        if (readAnyFile(env.io, a, path)) |yaml| {
            try parseKatexYaml(a, yaml, cfg.font_sel, &out);
        }
    };

    // 3. Temml public suites: Mozilla Torture Test, Wikipedia Help:Displaying a formula,
    //    AMS environments + LaTeXML showcase (in place via tests/local.json `temml_dir`).
    if (cfg.temml_dir) |tdir| {
        if (cfg.mozilla) {
            const p = try std.fs.path.join(a, &.{ tdir, "mozilla-tests.md" });
            if (readAnyFile(env.io, a, p)) |md| {
                try parseTemmlNumberedTable(a, md, "mozilla", .mozilla, cfg.font_sel, &out);
            }
        }
        if (cfg.wiki) {
            const p = try std.fs.path.join(a, &.{ tdir, "wiki-tests.md" });
            if (readAnyFile(env.io, a, p)) |md| {
                try parseTemmlNumberedTable(a, md, "wiki", .wiki, cfg.font_sel, &out);
            }
        }
        if (cfg.temml) {
            const env_p = try std.fs.path.join(a, &.{ tdir, "environment-tests.md" });
            if (readAnyFile(env.io, a, env_p)) |md| {
                try parseTemmlEnvTests(a, md, cfg.font_sel, &out);
            }
            const latexml_p = try std.fs.path.join(a, &.{ tdir, "LaTeXML-tests.md" });
            if (readAnyFile(env.io, a, latexml_p)) |md| {
                try parseTemmlLaTeXML(a, md, cfg.font_sel, &out);
            }
        }
    }

    // 4. Official MathJax LaTeXToMathML test suite (in place via tests/local.json `mathjax_suite`).
    if (cfg.mathjax) if (cfg.mathjax_suite) |mjdir| {
        try extractMathJaxCases(env, mjdir, cfg.font_sel, &out);
    };

    // 5. MicroTeX SAMPLES.tex (in place via tests/local.json `microtex_samples`).
    if (cfg.microtex) if (cfg.microtex_samples) |mpath| {
        if (readAnyFile(env.io, a, mpath)) |src| {
            try parseMicroTeXSamples(a, src, cfg.font_sel, &out);
        }
    };

    // 6. Real Markdown textbook formulas (deduplicated)
    if (cfg.textbook) if (cfg.textbook_dir) |tdir| {
        try extractTextbookCases(env, tdir, cfg.font_sel, &out);
    };

    std.sort.pdq(Case, out.items, {}, struct {
        fn lt(_: void, x: Case, y: Case) bool {
            return std.mem.lessThan(u8, x.id, y.id);
        }
    }.lt);

    var filtered: std.ArrayList(Case) = .empty;
    for (out.items) |c| {
        if (cfg.filter) |f| if (std.mem.indexOf(u8, c.id, f) == null) continue;
        try filtered.append(a, c);
        if (cfg.limit) |l| if (filtered.items.len >= l) break;
    }
    return filtered.items;
}

const OwnTex = struct {
    tex: []const u8,
    style: math.Style = .display,
    nolatex: bool = false,
    ignore_print_only: bool = false,
    macros: ?[]const u8 = null,
};

fn parseOwnTex(a: std.mem.Allocator, content: []const u8) OwnTex {
    var res: OwnTex = .{ .tex = "" };
    var body: std.ArrayList(u8) = .empty;
    var macs: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (body.items.len == 0 and std.mem.startsWith(u8, line, "%")) {
            const meta = std.mem.trim(u8, line[1..], " \t");
            if (std.mem.eql(u8, meta, "inline")) {
                res.style = .text;
                continue;
            }
            if (std.mem.eql(u8, meta, "display")) {
                res.style = .display;
                continue;
            }
            if (std.mem.eql(u8, meta, "nolatex")) {
                res.nolatex = true;
                continue;
            }
            if (std.mem.eql(u8, meta, "ignore-print-only")) {
                res.ignore_print_only = true;
                continue;
            }
            if (std.mem.startsWith(u8, meta, "macro:")) {
                macs.appendSlice(a, std.mem.trim(u8, meta["macro:".len..], " \t")) catch {};
                macs.append(a, '\n') catch {};
                continue;
            }
        }
        if (body.items.len > 0) body.append(a, '\n') catch {};
        body.appendSlice(a, line) catch {};
    }
    res.tex = std.mem.trim(u8, body.items, " \t\r\n");
    if (macs.items.len > 0) res.macros = macs.items;
    return res;
}

/// Parses KaTeX's `test/screenshotter/ss_data.yaml` format directly.
fn parseKatexYaml(a: std.mem.Allocator, src: []const u8, font_sel: FontSel, out: *std.ArrayList(Case)) !void {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| try lines.append(a, std.mem.trimEnd(u8, raw, "\r"));

    var i: usize = 0;
    while (i < lines.items.len) {
        const line = lines.items[i];
        if (line.len == 0 or line[0] == '#' or line[0] == ' ' or line[0] == '\t') {
            i += 1;
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse {
            i += 1;
            continue;
        };
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        i += 1;

        var tex: []const u8 = "";
        var display = false;
        var nolatex = false;
        var macro_buf: std.ArrayList(u8) = .empty;

        if (val.len == 0) {
            // Dict entry with indented keys (`tex:`, `display:`, `nolatex:`, `macros:`, ...)
            while (i < lines.items.len) {
                const sub = lines.items[i];
                if (sub.len == 0 or sub[0] == '#') {
                    i += 1;
                    continue;
                }
                if (sub[0] != ' ' and sub[0] != '\t') break;
                const indent = countIndent(sub);
                const trimmed = std.mem.trim(u8, sub, " \t");
                const sc = std.mem.indexOfScalar(u8, trimmed, ':') orelse {
                    i += 1;
                    continue;
                };
                const k = std.mem.trim(u8, trimmed[0..sc], " \t");
                const v = std.mem.trim(u8, trimmed[sc + 1 ..], " \t");
                i += 1;
                if (std.mem.eql(u8, k, "tex")) {
                    if (std.mem.eql(u8, v, "|") or std.mem.eql(u8, v, "|-") or std.mem.eql(u8, v, ">") or std.mem.eql(u8, v, ">-")) {
                        tex = try readYamlBlock(a, lines.items, &i, indent, v[0] == '>');
                    } else {
                        tex = unquoteYaml(v);
                    }
                } else if (std.mem.eql(u8, k, "display")) {
                    display = std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true");
                } else if (std.mem.eql(u8, k, "nolatex")) {
                    nolatex = true;
                } else if (std.mem.eql(u8, k, "macros")) {
                    while (i < lines.items.len) {
                        const ml = lines.items[i];
                        if (ml.len == 0 or ml[0] == '#') {
                            i += 1;
                            continue;
                        }
                        if (countIndent(ml) <= indent) break;
                        const mt = std.mem.trim(u8, ml, " \t");
                        if (std.mem.indexOfScalar(u8, mt, ':')) |msc| {
                            const mk = unquoteYaml(std.mem.trim(u8, mt[0..msc], " \t"));
                            const mv = unquoteYaml(std.mem.trim(u8, mt[msc + 1 ..], " \t"));
                            try macro_buf.appendSlice(a, try std.fmt.allocPrint(a, "\\def{s}{{{s}}}\n", .{ mk, mv }));
                        }
                        i += 1;
                    }
                } else if (std.mem.eql(u8, v, "|") or std.mem.eql(u8, v, ">")) {
                    _ = try readYamlBlock(a, lines.items, &i, indent, v[0] == '>');
                }
            }
        } else if (std.mem.eql(u8, val, "|") or std.mem.eql(u8, val, "|-") or std.mem.eql(u8, val, ">") or std.mem.eql(u8, val, ">-")) {
            tex = try readYamlBlock(a, lines.items, &i, 0, val[0] == '>');
        } else {
            var buf: std.ArrayList(u8) = .empty;
            try buf.appendSlice(a, unquoteYaml(val));
            // Plain YAML scalar may continue on subsequent indented lines (e.g. `Phantom:` in ss_data.yaml).
            while (i < lines.items.len) {
                const nxt = lines.items[i];
                if (nxt.len == 0 or (nxt[0] != ' ' and nxt[0] != '\t')) break;
                try buf.append(a, '\n');
                try buf.appendSlice(a, std.mem.trim(u8, nxt, " \t"));
                i += 1;
            }
            tex = std.mem.trim(u8, buf.items, " \t\r\n");
        }

        if (tex.len == 0) continue;
        try addFontVariants(a, out, font_sel, .{
            .id = "",
            .base_id = try std.fmt.allocPrint(a, "katex/{s}", .{name}),
            .tex = tex,
            .style = if (display) .display else .text,
            .font = .cambria,
            .suite = .katex,
            .nolatex = nolatex,
            .macros = if (macro_buf.items.len > 0) macro_buf.items else null,
        });
    }
}

fn countIndent(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| if (c == ' ') {
        n += 1;
    } else break;
    return n;
}

fn readYamlBlock(a: std.mem.Allocator, lines: []const []const u8, idx: *usize, parent_indent: usize, fold: bool) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var block_indent: ?usize = null;
    while (idx.* < lines.len) {
        const l = lines[idx.*];
        if (l.len == 0) {
            if (buf.items.len > 0) try buf.append(a, '\n');
            idx.* += 1;
            continue;
        }
        const ind = countIndent(l);
        if (ind <= parent_indent) break;
        if (block_indent == null) block_indent = ind;
        const cut = @min(l.len, block_indent.?);
        if (buf.items.len > 0) try buf.append(a, if (fold) ' ' else '\n');
        try buf.appendSlice(a, l[cut..]);
        idx.* += 1;
    }
    return std.mem.trim(u8, buf.items, " \t\r\n");
}

fn unquoteYaml(s: []const u8) []const u8 {
    if (s.len >= 2 and ((s[0] == '\'' and s[s.len - 1] == '\'') or (s[0] == '"' and s[s.len - 1] == '"'))) {
        return s[1 .. s.len - 1];
    }
    return s;
}

/// Reads a file from an absolute or cwd-relative path.
fn readAnyFile(io: std.Io, a: std.mem.Allocator, path: []const u8) ?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(8 << 20)) catch null;
}

const GridRow = struct { cols: [][]const u8 };

const CellFormula = struct { tex: []const u8, style: math.Style };

/// Extracts `$...$` and `$$...$$` formulas from a single markdown cell.
fn extractCellFormulas(a: std.mem.Allocator, cell: []const u8) ![]CellFormula {
    var out: std.ArrayList(CellFormula) = .empty;
    var pos: usize = 0;
    while (pos < cell.len) {
        if (cell[pos] == '`') {
            pos = (std.mem.indexOfScalarPos(u8, cell, pos + 1, '`') orelse break) + 1;
            continue;
        }
        if (cell[pos] == '$' and (pos == 0 or cell[pos - 1] != '\\')) {
            const is_disp = pos + 1 < cell.len and cell[pos + 1] == '$';
            const start = pos + (if (is_disp) @as(usize, 2) else 1);
            var end: ?usize = null;
            var j = start;
            while (j < cell.len) : (j += 1) {
                if (cell[j] == '$' and cell[j - 1] != '\\') {
                    if (is_disp) {
                        if (j + 1 < cell.len and cell[j + 1] == '$') {
                            end = j;
                            break;
                        }
                    } else {
                        end = j;
                        break;
                    }
                }
            }
            if (end) |e| {
                const formula = std.mem.trim(u8, cell[start..e], " \t\r\n");
                pos = e + (if (is_disp) @as(usize, 2) else 1);
                if (formula.len > 0) {
                    try out.append(a, .{ .tex = formula, .style = if (is_disp) .display else .text });
                }
                continue;
            }
        }
        pos += 1;
    }
    return out.items;
}

/// Returns the byte offset of the `target_col`-th UTF-8 codepoint in `line` (or `line.len`).
fn utf8ColByteOffset(line: []const u8, target_col: usize) usize {
    var col: usize = 0;
    var i: usize = 0;
    while (i < line.len and col < target_col) {
        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        i = @min(line.len, i + len);
        col += 1;
    }
    return i;
}

/// Parses Pandoc grid-table rows using the `+` column boundaries of the preceding border line
/// (measured in Unicode codepoints so multi-byte characters like `⇒` or NBSP don't shift columns)
/// while preserving literal `|` characters inside math formulas (like `|z + 1|` or `\begin{array}{c|c}`).
fn parseGridTableRowsExact(a: std.mem.Allocator, md: []const u8) ![]GridRow {
    var rows: std.ArrayList(GridRow) = .empty;
    var cur_cols: std.ArrayList(std.ArrayList(u8)) = .empty;
    var col_starts: std.ArrayList(usize) = .empty;
    var lines = std.mem.splitScalar(u8, md, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len >= 3 and line[0] == '+' and (line[1] == '-' or line[1] == '=' or line[1] == ':')) {
            if (cur_cols.items.len > 0) {
                const slice = try a.alloc([]const u8, cur_cols.items.len);
                for (cur_cols.items, 0..) |*buf, ci| {
                    slice[ci] = std.mem.trim(u8, buf.items, " \t\r\n");
                }
                try rows.append(a, .{ .cols = slice });
                cur_cols = .empty;
            }
            var pluses: std.ArrayList(usize) = .empty;
            var col: usize = 0;
            var bi: usize = 0;
            while (bi < line.len) {
                if (line[bi] == '+') try pluses.append(a, col);
                const len = std.unicode.utf8ByteSequenceLength(line[bi]) catch 1;
                bi = @min(line.len, bi + len);
                col += 1;
            }
            if (pluses.items.len >= 3) {
                col_starts = pluses;
            }
            continue;
        }
        if (line.len >= 2 and line[0] == '|' and col_starts.items.len >= 3) {
            const ncols = col_starts.items.len - 1;
            const first_div_b = utf8ColByteOffset(line, col_starts.items[1]);
            if (first_div_b >= line.len or line[first_div_b] != '|') {
                // Spanning section-header row — ignore.
                continue;
            }
            while (cur_cols.items.len < ncols) try cur_cols.append(a, .empty);
            for (0..ncols) |ci| {
                const s_b = utf8ColByteOffset(line, col_starts.items[ci] + 1);
                const e_b = utf8ColByteOffset(line, col_starts.items[ci + 1]);
                if (s_b >= e_b or s_b >= line.len) continue;
                const part = std.mem.trim(u8, line[s_b..@min(e_b, line.len)], " \t");
                if (part.len > 0) {
                    if (cur_cols.items[ci].items.len > 0) try cur_cols.items[ci].append(a, '\n');
                    try cur_cols.items[ci].appendSlice(a, part);
                }
            }
        }
    }
    return rows.items;
}

/// Parses Temml numbered grid-table markdown files (`mozilla-tests.md`, `wiki-tests.md`):
/// col 0 = row number, col 2 = rendered TeX cell (`$...$` or `$$...$$`).
fn parseTemmlNumberedTable(a: std.mem.Allocator, md: []const u8, prefix: []const u8, suite: Suite, font_sel: FontSel, out: *std.ArrayList(Case)) !void {
    const rows = try parseGridTableRowsExact(a, md);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (rows) |row| {
        if (row.cols.len < 3) continue;
        const num = std.fmt.parseInt(usize, std.mem.trim(u8, row.cols[0], " \t"), 10) catch continue;
        const formulas = try extractCellFormulas(a, row.cols[2]);
        for (formulas, 0..) |f, k| {
            const base_id = if (formulas.len == 1)
                try std.fmt.allocPrint(a, "{s}/{d:0>3}", .{ prefix, num })
            else
                try std.fmt.allocPrint(a, "{s}/{d:0>3}_{d}", .{ prefix, num, k + 1 });
            if (seen.contains(base_id)) continue;
            try seen.put(a, base_id, {});
            try addFontVariants(a, out, font_sel, .{
                .id = "",
                .base_id = base_id,
                .tex = f.tex,
                .style = f.style,
                .font = .cambria,
                .suite = suite,
            });
        }
    }
}

/// Parses Temml `environment-tests.md`: extracts rendered math cells from cols 0 and 2 of grid tables.
fn parseTemmlEnvTests(a: std.mem.Allocator, md: []const u8, font_sel: FontSel, out: *std.ArrayList(Case)) !void {
    const rows = try parseGridTableRowsExact(a, md);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var idx: usize = 0;
    for (rows) |row| {
        const check_cols: []const usize = if (row.cols.len >= 4) &.{ 0, 2 } else if (row.cols.len >= 2) &.{0} else &.{};
        for (check_cols) |ci| {
            const formulas = try extractCellFormulas(a, row.cols[ci]);
            for (formulas) |f| {
                if (seen.contains(f.tex)) continue;
                try seen.put(a, f.tex, {});
                idx += 1;
                try addFontVariants(a, out, font_sel, .{
                    .id = "",
                    .base_id = try std.fmt.allocPrint(a, "temml/env-{d:0>2}", .{idx}),
                    .tex = f.tex,
                    .style = f.style,
                    .font = .cambria,
                    .suite = .temml,
                    .ignore_print_only = true,
                });
            }
        }
    }
}

/// Parses Temml `LaTeXML-tests.md`: 7 classic equations from the grid table, plus Boxes & Unicode pipe tables.
fn parseTemmlLaTeXML(a: std.mem.Allocator, md: []const u8, font_sel: FontSel, out: *std.ArrayList(Case)) !void {
    // 1. Grid-table equations (col 0 = number, col 2 = rendered TeX)
    const rows = try parseGridTableRowsExact(a, md);
    for (rows) |row| {
        if (row.cols.len < 3) continue;
        const num = std.fmt.parseInt(usize, std.mem.trim(u8, row.cols[0], " \t"), 10) catch continue;
        const formulas = try extractCellFormulas(a, row.cols[2]);
        for (formulas, 0..) |f, k| {
            const base_id = if (formulas.len == 1)
                try std.fmt.allocPrint(a, "temml/latexml-eq-{d:0>2}", .{num})
            else
                try std.fmt.allocPrint(a, "temml/latexml-eq-{d:0>2}_{d}", .{ num, k + 1 });
            try addFontVariants(a, out, font_sel, .{
                .id = "",
                .base_id = base_id,
                .tex = f.tex,
                .style = f.style,
                .font = .cambria,
                .suite = .temml,
            });
        }
    }
    // 2. Pipe-table Unicode tests (`| Language | $...$ |`)
    var lines = std.mem.splitScalar(u8, md, '\n');
    var in_unicode = false;
    var u_idx: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "### Unicode")) {
            in_unicode = true;
            continue;
        }
        if (!in_unicode or line.len < 4 or line[0] != '|' or line[line.len - 1] != '|') continue;
        const sep = std.mem.indexOfScalarPos(u8, line, 1, '|') orelse continue;
        const label = std.mem.trim(u8, line[1..sep], " \t");
        if (label.len == 0 or label[0] == ':' or label[0] == '-' or std.mem.eql(u8, label, "Language")) continue;
        const cell = line[sep + 1 .. line.len - 1];
        const formulas = try extractCellFormulas(a, cell);
        for (formulas) |f| {
            u_idx += 1;
            const slug = try slugify(a, label);
            try addFontVariants(a, out, font_sel, .{
                .id = "",
                .base_id = try std.fmt.allocPrint(a, "temml/unicode-{d:0>2}-{s}", .{ u_idx, slug }),
                .tex = f.tex,
                .style = f.style,
                .font = .cambria,
                .suite = .temml,
                // Multilingual UTF-8 text inside \text{} fails in standard Latin Modern / Cambria LuaLaTeX without polyglossia/CJK fonts.
                .nolatex = true,
            });
        }
    }
}

fn slugify(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var prev_dash = true;
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch)) {
            try buf.append(a, std.ascii.toLower(ch));
            prev_dash = false;
        } else if (!prev_dash and buf.items.len < 32) {
            try buf.append(a, '-');
            prev_dash = true;
        }
        if (buf.items.len >= 32) break;
    }
    const trimmed = std.mem.trimEnd(u8, buf.items, "-");
    return if (trimmed.len > 0) trimmed else "item";
}

/// Decodes common HTML character references inside MathJax test `<div>` bodies.
fn decodeHtmlEntities(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, s, i + 1, ';')) |semi| {
                const ent = s[i + 1 .. semi];
                if (std.mem.eql(u8, ent, "amp")) {
                    try buf.append(a, '&');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "lt")) {
                    try buf.append(a, '<');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "gt")) {
                    try buf.append(a, '>');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "quot")) {
                    try buf.append(a, '"');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "apos") or std.mem.eql(u8, ent, "#39")) {
                    try buf.append(a, '\'');
                    i = semi + 1;
                    continue;
                } else if (ent.len >= 2 and ent[0] == '#') {
                    const cp_opt: ?u21 = if (ent.len >= 3 and (ent[1] == 'x' or ent[1] == 'X'))
                        std.fmt.parseInt(u21, ent[2..], 16) catch null
                    else
                        std.fmt.parseInt(u21, ent[1..], 10) catch null;
                    if (cp_opt) |cp| {
                        var ubuf: [4]u8 = undefined;
                        if (std.unicode.utf8Encode(cp, &ubuf)) |n| {
                            try buf.appendSlice(a, ubuf[0..n]);
                            i = semi + 1;
                            continue;
                        } else |_| {}
                    }
                }
            }
        }
        try buf.append(a, s[i]);
        i += 1;
    }
    return buf.items;
}

/// Extracts tests from MathJax's `testsuite/LaTeXToMathML` HTML reftest directory.
/// Skips out-of-scope extension/error dirs (`errors`, `non-standard`, `mhchem`, `AMScd`, `action`, `references`).
fn extractMathJaxCases(env: *Env, dir_path: []const u8, font_sel: FontSel, out: *std.ArrayList(Case)) !void {
    const a = env.arena;
    const clean_d = try a.dupe(u8, dir_path);
    for (clean_d) |*ch| if (ch.* == '/') {
        ch.* = '\\';
    };
    var dir = (if (std.fs.path.isAbsolute(clean_d))
        std.Io.Dir.openDirAbsolute(env.io, clean_d, .{ .iterate = true })
    else
        std.Io.Dir.cwd().openDir(env.io, clean_d, .{ .iterate = true })) catch return;
    defer dir.close(env.io);

    var walker = try dir.walk(a);
    defer walker.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(env.io)) |e| {
        if (e.kind != .file) continue;
        if (!std.ascii.endsWithIgnoreCase(e.path, ".html")) continue;
        if (std.ascii.endsWithIgnoreCase(e.path, "-ref.html")) continue;
        const norm = try a.dupe(u8, e.path);
        for (norm) |*ch| if (ch.* == '\\') {
            ch.* = '/';
        };
        if (std.mem.startsWith(u8, norm, "errors/") or
            std.mem.startsWith(u8, norm, "non-standard/") or
            std.mem.startsWith(u8, norm, "mhchem/") or
            std.mem.startsWith(u8, norm, "action/") or
            std.mem.startsWith(u8, norm, "references/"))
        {
            continue;
        }
        try paths.append(a, norm);
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);

    for (paths.items) |rel| {
        const full = try std.fs.path.join(a, &.{ dir_path, rel });
        const html = readAnyFile(env.io, a, full) orelse continue;
        // Skip intentional parse-error tests
        if (std.mem.indexOf(u8, html, "gMaxErrorSignals") != null) continue;
        const marker = "id=\"reftest-element\"";
        const mpos = std.mem.indexOf(u8, html, marker) orelse continue;
        const gt = std.mem.indexOfScalarPos(u8, html, mpos + marker.len, '>') orelse continue;
        const close = std.mem.indexOfPos(u8, html, gt + 1, "</div>") orelse continue;
        const raw_inner = std.mem.trim(u8, html[gt + 1 .. close], " \t\r\n");
        const decoded = try decodeHtmlEntities(a, raw_inner);
        const body = std.mem.trim(u8, decoded, " \t\r\n");

        var tex: []const u8 = "";
        var style: math.Style = .text;
        if (std.mem.startsWith(u8, body, "\\(") and std.mem.endsWith(u8, body, "\\)")) {
            tex = std.mem.trim(u8, body[2 .. body.len - 2], " \t\r\n");
            style = .text;
        } else if (std.mem.startsWith(u8, body, "\\[") and std.mem.endsWith(u8, body, "\\]")) {
            tex = std.mem.trim(u8, body[2 .. body.len - 2], " \t\r\n");
            style = .display;
        } else if (std.mem.startsWith(u8, body, "$$") and std.mem.endsWith(u8, body, "$$") and body.len >= 4) {
            tex = std.mem.trim(u8, body[2 .. body.len - 2], " \t\r\n");
            style = .display;
        } else if (std.mem.startsWith(u8, body, "$") and std.mem.endsWith(u8, body, "$") and body.len >= 2) {
            tex = std.mem.trim(u8, body[1 .. body.len - 1], " \t\r\n");
            style = .text;
        } else if (std.mem.startsWith(u8, body, "\\begin{")) {
            tex = body;
            style = .display;
        } else {
            continue;
        }
        if (tex.len == 0) continue;
        // Also extract any preceding `<div>\( \newcommand... \)</div>` macro preamble block.
        var preamble_macros: ?[]const u8 = null;
        if (std.mem.indexOf(u8, html[0..mpos], "<div>")) |dstart| {
            if (std.mem.indexOfPos(u8, html[0..mpos], dstart + 5, "</div>")) |dend| {
                const pre_dec = try decodeHtmlEntities(a, std.mem.trim(u8, html[dstart + 5 .. dend], " \t\r\n"));
                const pre_b = std.mem.trim(u8, pre_dec, " \t\r\n");
                var pre_tex: []const u8 = "";
                if (std.mem.startsWith(u8, pre_b, "\\(") and std.mem.endsWith(u8, pre_b, "\\)")) {
                    pre_tex = std.mem.trim(u8, pre_b[2 .. pre_b.len - 2], " \t\r\n");
                } else if (std.mem.startsWith(u8, pre_b, "$$") and std.mem.endsWith(u8, pre_b, "$$") and pre_b.len >= 4) {
                    pre_tex = std.mem.trim(u8, pre_b[2 .. pre_b.len - 2], " \t\r\n");
                }
                if (pre_tex.len > 0) {
                    if (std.mem.indexOf(u8, pre_tex, "\\definecolor") != null) {
                        tex = try std.fmt.allocPrint(a, "{s}\n{s}", .{ pre_tex, tex });
                    } else if (std.mem.indexOf(u8, pre_tex, "\\newcommand") != null or
                        std.mem.indexOf(u8, pre_tex, "\\renewcommand") != null or
                        std.mem.indexOf(u8, pre_tex, "\\def") != null or
                        std.mem.indexOf(u8, pre_tex, "\\let") != null or
                        std.mem.indexOf(u8, pre_tex, "\\DeclareMathOperator") != null)
                    {
                        preamble_macros = pre_tex;
                    }
                }
            }
        }
        const stem = rel[0 .. rel.len - 5];
        try addFontVariants(a, out, font_sel, .{
            .id = "",
            .base_id = try std.fmt.allocPrint(a, "mathjax/{s}", .{stem}),
            .tex = tex,
            .style = style,
            .font = .cambria,
            .suite = .mathjax,
            .macros = preamble_macros,
        });
    }
}

/// Parses MicroTeX `res/SAMPLES.tex` (formulas separated by `%%%%%...` divider lines).
fn parseMicroTeXSamples(a: std.mem.Allocator, src: []const u8, font_sel: FontSel, out: *std.ArrayList(Case)) !void {
    var lines = std.mem.splitScalar(u8, src, '\n');
    var buf: std.ArrayList(u8) = .empty;
    var title: ?[]const u8 = null;
    var idx: usize = 0;

    const flush = struct {
        fn run(al: std.mem.Allocator, b: *std.ArrayList(u8), t: *?[]const u8, n: *usize, fs: FontSel, o: *std.ArrayList(Case)) !void {
            const tex = std.mem.trim(u8, b.items, " \t\r\n");
            if (tex.len > 0) {
                n.* += 1;
                const base_id = if (t.*) |tt|
                    try std.fmt.allocPrint(al, "microtex/{d:0>2}-{s}", .{ n.*, try slugify(al, tt) })
                else
                    try std.fmt.allocPrint(al, "microtex/{d:0>2}", .{n.*});
                try addFontVariants(al, o, fs, .{
                    .id = "",
                    .base_id = base_id,
                    .tex = tex,
                    .style = .display,
                    .font = .cambria,
                    .suite = .microtex,
                });
            }
            b.* = .empty;
            t.* = null;
        }
    }.run;

    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "%%%%%")) {
            try flush(a, &buf, &title, &idx, font_sel, out);
            continue;
        }
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (trimmed.len > 0 and trimmed[0] == '%') {
            if (buf.items.len == 0 and title == null) {
                const comment = std.mem.trim(u8, trimmed[1..], " \t%");
                if (comment.len > 0) title = comment;
            }
            continue;
        }
        if (buf.items.len > 0) try buf.append(a, '\n');
        try buf.appendSlice(a, line);
    }
    try flush(a, &buf, &title, &idx, font_sel, out);
}

/// Extracts unique inline and display math formulas from Markdown files in `dir_path`.
fn extractTextbookCases(env: *Env, dir_path: []const u8, font_sel: FontSel, out: *std.ArrayList(Case)) !void {
    const a = env.arena;
    var dir = std.Io.Dir.cwd().openDir(env.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(env.io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var md_paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(env.io)) |e| {
        if (e.kind == .file and std.ascii.endsWithIgnoreCase(e.path, ".md")) {
            try md_paths.append(a, try a.dupe(u8, e.path));
        }
    }
    std.mem.sort([]const u8, md_paths.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);

    for (md_paths.items) |rel_raw| {
        const full = try std.fs.path.join(a, &.{ dir_path, rel_raw });
        const txt = std.Io.Dir.cwd().readFileAlloc(env.io, full, a, .limited(4 << 20)) catch continue;
        const stem = try a.dupe(u8, rel_raw[0 .. rel_raw.len - 3]);
        for (stem) |*c| if (c.* == '\\') {
            c.* = '/';
        };
        var idx: usize = 0;
        var pos: usize = 0;
        var in_fence = false;
        while (pos < txt.len) {
            // Skip fenced code blocks
            if ((pos == 0 or txt[pos - 1] == '\n') and std.mem.startsWith(u8, txt[pos..], "```")) {
                in_fence = !in_fence;
                pos = std.mem.indexOfScalarPos(u8, txt, pos, '\n') orelse break;
                pos += 1;
                continue;
            }
            if (in_fence) {
                pos += 1;
                continue;
            }
            // Skip inline code spans
            if (txt[pos] == '`') {
                pos = (std.mem.indexOfScalarPos(u8, txt, pos + 1, '`') orelse break) + 1;
                continue;
            }
            if (txt[pos] == '$' and (pos == 0 or txt[pos - 1] != '\\')) {
                const is_disp = pos + 1 < txt.len and txt[pos + 1] == '$';
                const start = pos + (if (is_disp) @as(usize, 2) else 1);
                var end: ?usize = null;
                var j = start;
                while (j < txt.len) : (j += 1) {
                    if (txt[j] == '$' and txt[j - 1] != '\\') {
                        if (is_disp) {
                            if (j + 1 < txt.len and txt[j + 1] == '$') {
                                end = j;
                                break;
                            }
                        } else {
                            end = j;
                            break;
                        }
                    }
                    if (!is_disp and txt[j] == '\n') break;
                }
                if (end) |e| {
                    const formula = std.mem.trim(u8, txt[start..e], " \t\r\n");
                    pos = e + (if (is_disp) @as(usize, 2) else 1);
                    if (formula.len > 0) {
                        const key = try std.fmt.allocPrint(a, "{s}:{s}", .{ if (is_disp) "D" else "T", formula });
                        if (!seen.contains(key)) {
                            try seen.put(a, key, {});
                            idx += 1;
                            try addFontVariants(a, out, font_sel, .{
                                .id = "",
                                .base_id = try std.fmt.allocPrint(a, "textbook/{s}/{d:0>3}", .{ stem, idx }),
                                .tex = formula,
                                .style = if (is_disp) .display else .text,
                                .font = .cambria,
                                .suite = .textbook,
                            });
                        }
                    }
                    continue;
                }
            }
            pos += 1;
        }
    }
}

// ------------------------------------------------------------ Run

pub fn run(env: *Env, cfg: Config) !u8 {
    const a = env.arena;
    const cases = try listCases(env, cfg);
    if (cases.len == 0) {
        try env.out.writeAll("no math tests found (tests/math/own, or katex_suite / textbook_dir in tests/local.json)\n");
        return 0;
    }
    var status = try loadStatus(env);
    var results: std.ArrayList(Result) = .empty;
    var counts = std.EnumArray(Status, usize).initFill(0);
    var total_ms: f32 = 0;

    for (cases, 0..) |c, i| {
        if (cfg.check) {
            const bpath = try std.fmt.allocPrint(a, "tests/math/baselines/{s}.png", .{c.id});
            if (!exists(env.io, bpath)) continue;
        }
        const r = try runOne(env, c, &status);
        counts.getPtr(r.status).* += 1;
        total_ms += r.ms;
        try results.append(a, r);
        if (!cfg.check and (i + 1) % 100 == 0) {
            try env.out.print("  {d}/{d}\n", .{ i + 1, cases.len });
            try env.out.flush();
        }
    }

    try env.out.print("{d} math tests: {d} pass, {d} regression, {d} new, {d} marked wrong, {d} error ({d:.1} ms total)\n", .{
        results.items.len,  counts.get(.pass),  counts.get(.regression),
        counts.get(.new),   counts.get(.wrong), counts.get(.err),
        total_ms,
    });
    if (cfg.check) {
        for (results.items) |r| if (r.status == .regression or r.status == .err) {
            try env.out.print("  {s}: {s} ({d:.2}% differ)\n", .{ r.c.id, @tagName(r.status), r.baseline_ratio * 100 });
        };
        return if (counts.get(.regression) + counts.get(.err) > 0) 1 else 0;
    }
    try writeReviewPage(env, results.items);
    try env.out.print("review page: {s}/{s}/index.html\n", .{ env.repo_abs, review_dir });
    return 0;
}

fn runOne(env: *Env, c: Case, status: *std.StringArrayHashMapUnmanaged(Verdict)) !Result {
    const a = env.arena;
    var r: Result = .{ .c = c, .status = .new };
    var diags: diag.Diagnostics = .init(env.gpa);
    defer diags.deinit();

    var macs: ?math.Macros = null;
    defer if (macs) |*m| m.deinit();
    if (c.macros) |msrc| {
        macs = math.Macros.parse(env.gpa, msrc, &diags) catch |e| {
            r.status = .err;
            r.err = try std.fmt.allocPrint(a, "macro parse failed: {t}", .{e});
            r.diags = try diagText(a, &diags);
            return r;
        };
    }

    const start = std.Io.Clock.awake.now(env.io);
    var pix = math.renderToPixels(env.gpa, env.ctx, env.renderer, c.tex, .{
        .style = c.style,
        .font = c.font.family(),
        .size = 16,
        .color = .black,
        .macros = if (macs) |*m| m else null,
        .diagnostics = &diags,
        .ignore_print_only = c.ignore_print_only,
    }, .{ .padding = 6, .scale = 2.0, .background = .white }) catch |e| {
        r.status = .err;
        r.err = try std.fmt.allocPrint(a, "typeset failed: {t}", .{e});
        r.diags = try diagText(a, &diags);
        return r;
    };
    defer pix.deinit(env.gpa);
    r.ms = @as(f32, @floatFromInt(start.untilNow(env.io, .awake).toNanoseconds())) / 1e6;
    r.diags = try diagText(a, &diags);

    const png = try env.wic.encodePng(env.gpa, pix);
    defer env.gpa.free(png);
    r.hash = try hashHex(a, png);
    const ours = try std.fmt.allocPrint(a, "{s}/math/{s}.png", .{ review_dir, c.id });
    try writeFile(env, ours, png);
    r.ours = ours;

    // Baseline check
    const bpath = try std.fmt.allocPrint(a, "tests/math/baselines/{s}.png", .{c.id});
    if (readPng(env, bpath)) |base_px| {
        var bp = base_px;
        defer bp.deinit(env.gpa);
        r.baseline = bpath;
        var diff: ?draw.Pixmap = null;
        const cmp = try compare.compare(env.gpa, pix, bp, 2, &diff);
        defer if (diff) |*d| d.deinit(env.gpa);
        r.baseline_ratio = cmp.ratio();
        if (cmp.differing == 0) {
            r.status = .pass;
        } else {
            r.status = .regression;
            r.baseline_diff = try writeDiff(env, c.id, "baseline", diff.?);
        }
    }

    // Reference comparisons:
    // - LuaLaTeX & XeLaTeX: same OpenType MATH font + unhinted outlines (`outline_text = true`), cropped like-for-like.
    // - Edge native MathML: same OpenType MATH font + hinted text (`outline_text = false`), cropped like-for-like.
    // - KaTeX (Option A): shown only on @lm rows as a layout-only reference (KaTeX CM fonts, no pixel-diff score).
    var refs: std.ArrayList(RefResult) = .empty;
    var ours_cropped_hinted: ?draw.Pixmap = null;
    defer if (ours_cropped_hinted) |*p| p.deinit(env.gpa);
    var ours_cropped_outline: ?draw.Pixmap = null;
    defer if (ours_cropped_outline) |*p| p.deinit(env.gpa);

    const RefSpec = struct { name: []const u8, path: []const u8, unhinted: bool, layout_only: bool };
    var cands: std.ArrayList(RefSpec) = .empty;
    try cands.append(a, .{ .name = "lualatex", .path = try std.fmt.allocPrint(a, "tests/math/references/{s}.lualatex.png", .{c.id}), .unhinted = true, .layout_only = false });
    try cands.append(a, .{ .name = "xelatex", .path = try std.fmt.allocPrint(a, "tests/math/references/{s}.xelatex.png", .{c.id}), .unhinted = true, .layout_only = false });
    try cands.append(a, .{ .name = "edge-mathml", .path = try std.fmt.allocPrint(a, "tests/math/references/{s}.mathml.png", .{c.id}), .unhinted = false, .layout_only = false });
    if (c.font == .lm) {
        try cands.append(a, .{ .name = "katex (layout ref · CM fonts)", .path = try std.fmt.allocPrint(a, "tests/math/references/{s}.katex.png", .{c.base_id}), .unhinted = false, .layout_only = true });
    }

    for (cands.items) |cand| {
        if (cand.layout_only) {
            if (!exists(env.io, cand.path)) continue;
            try refs.append(a, .{
                .name = cand.name,
                .src = cand.path,
                .diff = null,
                .ratio = 0,
                .ssim = 0,
                .same_size = false,
                .layout_only = true,
            });
            continue;
        }
        var ref_px = readPng(env, cand.path) orelse continue;
        defer ref_px.deinit(env.gpa);

        const cmp_ours: draw.Pixmap = if (cand.unhinted) blk: {
            if (ours_cropped_outline == null) {
                var raw_out = math.renderToPixels(env.gpa, env.ctx, env.renderer, c.tex, .{
                    .style = c.style,
                    .font = c.font.family(),
                    .size = 16,
                    .color = .black,
                    .macros = if (macs) |*m| m else null,
                    .ignore_print_only = c.ignore_print_only,
                    .outline_text = true,
                }, .{ .padding = 6, .scale = 2.0, .background = .white }) catch break :blk pix;
                defer raw_out.deinit(env.gpa);
                ours_cropped_outline = try cropWhite(env.gpa, raw_out, 6);
            }
            break :blk ours_cropped_outline.?;
        } else blk: {
            if (ours_cropped_hinted == null) {
                ours_cropped_hinted = try cropWhite(env.gpa, pix, 6);
            }
            break :blk ours_cropped_hinted.?;
        };

        var diff: ?draw.Pixmap = null;
        const cmp = try compare.compare(env.gpa, cmp_ours, ref_px, 32, &diff);
        defer if (diff) |*d| d.deinit(env.gpa);
        try refs.append(a, .{
            .name = cand.name,
            .src = cand.path,
            .diff = try writeDiff(env, c.id, cand.name, diff.?),
            .ratio = cmp.ratio(),
            .ssim = cmp.ssim,
            .same_size = cmp.same_size,
            .layout_only = false,
        });
    }
    r.refs = refs.items;

    if (status.get(c.id)) |v| {
        r.note = v.note;
        if ((r.status == .new or r.status == .regression) and std.mem.eql(u8, v.verdict, "wrong")) {
            r.status = .wrong;
        }
    }
    return r;
}

fn writeDiff(env: *Env, id: []const u8, name: []const u8, px: draw.Pixmap) ![]const u8 {
    const png = try env.wic.encodePng(env.gpa, px);
    defer env.gpa.free(png);
    const path = try std.fmt.allocPrint(env.arena, "{s}/math/{s}.diff-{s}.png", .{ review_dir, id, name });
    try writeFile(env, path, png);
    return path;
}

fn diagText(a: std.mem.Allocator, d: *const diag.Diagnostics) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    try d.write(&aw.writer, "");
    return aw.written();
}

// ------------------------------------------------------------ Reference capture (LuaLaTeX, XeLaTeX, Edge MathML, KaTeX)

pub fn captureReferences(env: *Env, cfg: Config) !u8 {
    const cases = try listCases(env, cfg);
    if (cases.len == 0) {
        try env.out.writeAll("no math tests found\n");
        return 0;
    }
    var made: usize = 0;
    var failed: usize = 0;

    if (cfg.ref_sel == .all or cfg.ref_sel == .lualatex) {
        try captureTeXEngine(env, cfg, .lualatex, cases, &made, &failed);
    }
    if (cfg.ref_sel == .all or cfg.ref_sel == .xelatex) {
        try captureTeXEngine(env, cfg, .xelatex, cases, &made, &failed);
    }
    if (cfg.ref_sel == .all or cfg.ref_sel == .mathml) {
        try captureEdgeMathML(env, cfg, cases, &made, &failed);
    }
    if (cfg.ref_sel == .all or cfg.ref_sel == .katex) {
        try captureKaTeX(env, cfg, cases, &made, &failed);
    }
    try env.out.print("math references: {d} captured, {d} failed\n", .{ made, failed });
    return if (failed > 0) 1 else 0;
}

const TeXEngine = enum {
    lualatex,
    xelatex,

    fn tag(e: TeXEngine) []const u8 {
        return if (e == .lualatex) "lualatex" else "xelatex";
    }
    fn label(e: TeXEngine) []const u8 {
        return if (e == .lualatex) "LuaLaTeX" else "XeLaTeX";
    }
};

fn captureTeXEngine(env: *Env, cfg: Config, engine: TeXEngine, cases: []const Case, made: *usize, failed: *usize) !void {
    const a = env.arena;
    const exe = switch (engine) {
        .lualatex => cfg.lualatex orelse "lualatex.exe",
        .xelatex => cfg.xelatex orelse "xelatex.exe",
    };
    const pdftoppm = cfg.pdftoppm orelse "pdftoppm.exe";

    for ([_]FontChoice{ .cambria, .lm, .stix2, .newcm }) |fc| {
        var batch: std.ArrayList(Case) = .empty;
        for (cases) |c| {
            if (c.font != fc or c.nolatex) continue;
            if (!cfg.force_refs) {
                const dst = try std.fmt.allocPrint(a, "tests/math/references/{s}.{s}.png", .{ c.id, engine.tag() });
                if (exists(env.io, dst)) continue;
            }
            try batch.append(a, c);
        }
        if (batch.items.len == 0) continue;

        try env.out.print("{s} ({s}): {d} formulas...\n", .{ engine.label(), fc.family(), batch.items.len });
        try env.out.flush();

        // Render in chunks of 60; on failure, `\typeout{QWIRE_ITEM_<k>}` identifies the exact failing formula.
        var off: usize = 0;
        while (off < batch.items.len) {
            const end = @min(batch.items.len, off + 60);
            try runTeXSlice(env, engine, exe, pdftoppm, fc, batch.items[off..end], made, failed);
            off = end;
            try env.out.print("  {s} ({s}): {d}/{d}\n", .{ engine.label(), fc.tag(), end, batch.items.len });
            try env.out.flush();
        }
    }
}

const BatchOutcome = union(enum) {
    ok,
    failed_at: usize,
    unknown_fail,
};

fn runTeXSlice(env: *Env, engine: TeXEngine, tex_exe: []const u8, pdftoppm: []const u8, fc: FontChoice, slice: []const Case, made: *usize, failed: *usize) !void {
    if (slice.len == 0) return;
    var active: std.ArrayList(Case) = .empty;
    try active.appendSlice(env.arena, slice);
    while (active.items.len > 0) {
        switch (try runTeXBatch(env, engine, tex_exe, pdftoppm, fc, active.items, made)) {
            .ok => return,
            .failed_at => |bad_idx| {
                failed.* += 1;
                if (bad_idx < active.items.len) {
                    _ = active.orderedRemove(bad_idx);
                } else return;
            },
            .unknown_fail => {
                if (active.items.len == 1) {
                    failed.* += 1;
                    return;
                }
                const mid = active.items.len / 2;
                try runTeXSlice(env, engine, tex_exe, pdftoppm, fc, active.items[0..mid], made, failed);
                try runTeXSlice(env, engine, tex_exe, pdftoppm, fc, active.items[mid..], made, failed);
                return;
            },
        }
    }
}

fn runTeXBatch(env: *Env, engine: TeXEngine, tex_exe: []const u8, pdftoppm: []const u8, fc: FontChoice, slice: []const Case, made: *usize) !BatchOutcome {
    const a = env.arena;
    const work = try std.fmt.allocPrint(a, "zig-out/{s}-work", .{engine.tag()});
    try std.Io.Dir.cwd().createDirPath(env.io, work);
    if (std.Io.Dir.cwd().openDir(env.io, work, .{ .iterate = true })) |dir_v| {
        var dir = dir_v;
        defer dir.close(env.io);
        var it = dir.iterate();
        while (try it.next(env.io)) |e| {
            if (std.mem.startsWith(u8, e.name, "page-") or std.mem.eql(u8, e.name, "batch.pdf")) {
                dir.deleteFile(env.io, e.name) catch {};
            }
        }
    } else |_| {}

    // 10pt document so Latin Modern Roman picks lmroman10-regular.otf (matching qwire),
    // and [mathbf=sym] so \mathbf uses the math font's Unicode bold glyphs.
    // Do NOT load `amssymb` alongside `unicode-math` (which leaks legacy 8-bit msam10/msbm10
    // glyphs for commands whose unicode-math macro name differs); instead alias missing AMS
    // names to unicode-math's OpenType MATH symbols at \AtBeginDocument.
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll(
        \\\documentclass[10pt]{article}
        \\\usepackage{amsmath,mathtools,amscd,cancel,xcolor}
        \\\usepackage[mathbf=sym]{unicode-math}
        \\\usepackage[active,tightpage]{preview}
        \\\PreviewBorder=4pt
        \\\AddToHook{env/CD/begin}{\mathcode`\@="8000 }
        \\\AtBeginDocument{%
        \\  \providecommand{\circlearrowleft}{\acwopencirclearrow}%
        \\  \providecommand{\circlearrowright}{\cwopencirclearrow}%
        \\  \providecommand{\dashleftarrow}{\leftdasharrow}%
        \\  \providecommand{\dashrightarrow}{\rightdasharrow}%
        \\  \providecommand{\centerdot}{\cdotp}%
        \\  \providecommand{\doteqdot}{\Doteq}%
        \\  \providecommand{\varpropto}{\propto}%
        \\  \providecommand{\smallsmile}{\smile}%
        \\  \providecommand{\smallfrown}{\frown}%
        \\  \providecommand{\shortmid}{\mid}%
        \\  \providecommand{\shortparallel}{\parallel}%
        \\  \providecommand{\nshortmid}{\nmid}%
        \\  \providecommand{\nshortparallel}{\nparallel}%
        \\  \providecommand{\smallsetminus}{\setminus}%
        \\  \providecommand{\thicksim}{\sim}%
        \\  \providecommand{\thickapprox}{\approx}%
        \\  \providecommand{\lvertneqq}{\lneqq}%
        \\  \providecommand{\gvertneqq}{\gneqq}%
        \\  \providecommand{\varsubsetneq}{\subsetneq}%
        \\  \providecommand{\varsupsetneq}{\supsetneq}%
        \\  \providecommand{\varsubsetneqq}{\subsetneqq}%
        \\  \providecommand{\varsupsetneqq}{\supsetneqq}%
        \\  \providecommand{\nleqslant}{\nleq}%
        \\  \providecommand{\ngeqslant}{\ngeq}%
        \\  \providecommand{\nleqq}{\nleq}%
        \\  \providecommand{\ngeqq}{\ngeq}%
        \\  \providecommand{\nsubseteqq}{\nsubseteq}%
        \\  \providecommand{\nsupseteqq}{\nsupseteq}%
        \\  \providecommand{\ntriangleleft}{\nvartriangleleft}%
        \\  \providecommand{\ntriangleright}{\nvartriangleright}%
        \\  \providecommand{\eth}{\matheth}%
        \\  \providecommand{\digamma}{\updigamma}%
        \\  \providecommand{\backepsilon}{\upbackepsilon}%
        \\  \providecommand{\circledS}{\Umathchar"0"0"24C8}%
        \\}
        \\\setmathfont{
    );
    try w.writeAll(fc.texMathFont());
    try w.writeAll("}\n\\setmainfont{");
    try w.writeAll(fc.texMainFont());
    try w.writeAll("}\n");
    var emitted_macros: std.StringHashMapUnmanaged(void) = .empty;
    for (slice) |c| {
        if (c.macros) |m| {
            if (!emitted_macros.contains(m)) {
                try emitted_macros.put(a, m, {});
                try w.writeAll(m);
                try w.writeByte('\n');
            }
        }
    }
    try w.writeAll("\\begin{document}\n");
    for (slice, 0..) |c, idx| {
        try w.print("\\typeout{{QWIRE_ITEM_{d}}}\n\\begin{{preview}}\n", .{idx});
        const has_top_env = std.mem.indexOf(u8, c.tex, "\\begin{align}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{align*}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{alignat}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{alignat*}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{flalign}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{flalign*}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{gather}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{gather*}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{equation}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{equation*}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{multline}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{multline*}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{eqnarray}") != null or
            std.mem.indexOf(u8, c.tex, "\\begin{eqnarray*}") != null;
        if (has_top_env) {
            try w.writeAll(c.tex);
            try w.writeByte('\n');
        } else if (c.style == .display) {
            try w.writeAll("$\\displaystyle ");
            try w.writeAll(c.tex);
            try w.writeAll("$\n");
        } else {
            try w.writeAll("$");
            try w.writeAll(c.tex);
            try w.writeAll("$\n");
        }
        try w.writeAll("\\end{preview}\n");
    }
    try w.writeAll("\\end{document}\n");
    const tex_path = try std.fmt.allocPrint(a, "{s}/batch.tex", .{work});
    const pdf_path = try std.fmt.allocPrint(a, "{s}/batch.pdf", .{work});
    const out_dir_flag = try std.fmt.allocPrint(a, "-output-directory={s}", .{work});
    const page_prefix = try std.fmt.allocPrint(a, "{s}/page", .{work});
    try writeFile(env, tex_path, aw.written());

    const run_res = std.process.run(env.gpa, env.io, .{
        .argv = &.{
            tex_exe,
            "-interaction=nonstopmode",
            "-halt-on-error",
            out_dir_flag,
            tex_path,
        },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(45), .clock = .awake } },
    }) catch return .unknown_fail;
    defer env.gpa.free(run_res.stdout);
    defer env.gpa.free(run_res.stderr);
    const ok = switch (run_res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok or !exists(env.io, pdf_path)) {
        if (lastMarkerIndex(run_res.stdout, "QWIRE_ITEM_")) |bad| return .{ .failed_at = bad };
        return .unknown_fail;
    }

    // 230.4 DPI at 10pt = 32.0px em size (exact match to qwire size=16 DIPs, scale=2.0).
    if (!runTool(env, &.{ pdftoppm, "-png", "-r", "230.4", pdf_path, page_prefix })) {
        return .unknown_fail;
    }

    var pages: std.ArrayList([]const u8) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(env.io, work, .{ .iterate = true });
    defer dir.close(env.io);
    var it = dir.iterate();
    while (try it.next(env.io)) |e| {
        if (std.mem.startsWith(u8, e.name, "page-") and std.mem.endsWith(u8, e.name, ".png")) {
            try pages.append(a, try a.dupe(u8, e.name));
        }
    }
    std.mem.sort([]const u8, pages.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    if (pages.items.len != slice.len) return .unknown_fail;

    for (slice, 0..) |c, k| {
        const src_p = try std.fmt.allocPrint(a, "{s}/{s}", .{ work, pages.items[k] });
        var px = readPng(env, src_p) orelse continue;
        defer px.deinit(env.gpa);
        var cropped = try cropWhite(env.gpa, px, 6);
        defer cropped.deinit(env.gpa);
        const png = try env.wic.encodePng(env.gpa, cropped);
        defer env.gpa.free(png);
        const dst = try std.fmt.allocPrint(a, "tests/math/references/{s}.{s}.png", .{ c.id, engine.tag() });
        try writeFile(env, dst, png);
        made.* += 1;
    }
    return .ok;
}

fn lastMarkerIndex(haystack: []const u8, marker: []const u8) ?usize {
    const pos = std.mem.lastIndexOf(u8, haystack, marker) orelse return null;
    var j = pos + marker.len;
    while (j < haystack.len and std.ascii.isDigit(haystack[j])) : (j += 1) {}
    if (j == pos + marker.len) return null;
    return std.fmt.parseInt(usize, haystack[pos + marker.len .. j], 10) catch null;
}

/// Captures Edge's native Chromium MathML Core renderer using the exact same OpenType MATH font
/// (Cambria Math, or @font-face served Latin Modern Math + LM Roman 10 from MiKTeX).
fn captureEdgeMathML(env: *Env, cfg: Config, cases: []const Case, made: *usize, failed: *usize) !void {
    const a = env.arena;
    const edge = cfg.edge orelse "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe";
    const kdist = cfg.katex_dist orelse return;
    if (!exists(env.io, edge)) return;

    const katex_js = try fileUrl(a, env.repo_abs, try std.fmt.allocPrint(a, "{s}/katex.min.js", .{kdist}));
    const profile = try std.fmt.allocPrint(a, "{s}/zig-out/edge-profile", .{env.repo_abs});

    // Locate side-loaded OpenType MATH & text font files for @font-face if present in math_font_dirs.
    const font_files = try collectFontFiles(a, env.io, cfg.math_font_dirs);
    var lm_math_url: ?[]const u8 = null;
    var lm_roman_url: ?[]const u8 = null;
    var lm_bold_url: ?[]const u8 = null;
    var lm_italic_url: ?[]const u8 = null;
    var stix_math_url: ?[]const u8 = null;
    var stix_reg_url: ?[]const u8 = null;
    var stix_bold_url: ?[]const u8 = null;
    var stix_ital_url: ?[]const u8 = null;
    var newcm_math_url: ?[]const u8 = null;
    var newcm_reg_url: ?[]const u8 = null;
    var newcm_bold_url: ?[]const u8 = null;
    var newcm_ital_url: ?[]const u8 = null;
    for (font_files) |fp| {
        if (std.ascii.endsWithIgnoreCase(fp, "latinmodern-math.otf")) lm_math_url = try fileUrl(a, env.repo_abs, fp);
        if (std.ascii.endsWithIgnoreCase(fp, "lmroman10-regular.otf")) lm_roman_url = try fileUrl(a, env.repo_abs, fp);
        if (std.ascii.endsWithIgnoreCase(fp, "lmroman10-bold.otf")) lm_bold_url = try fileUrl(a, env.repo_abs, fp);
        if (std.ascii.endsWithIgnoreCase(fp, "lmroman10-italic.otf")) lm_italic_url = try fileUrl(a, env.repo_abs, fp);
        if (std.ascii.endsWithIgnoreCase(fp, "STIXTwoMath-Regular.otf")) stix_math_url = try fileUrl(a, env.repo_abs, fp);
        if (std.ascii.endsWithIgnoreCase(fp, "STIXTwoText-Regular.otf")) stix_reg_url = try fileUrl(a, env.repo_abs, fp);
        if (std.ascii.endsWithIgnoreCase(fp, "STIXTwoText-Bold.otf")) stix_bold_url = try fileUrl(a, env.repo_abs, fp);
        if (std.ascii.endsWithIgnoreCase(fp, "STIXTwoText-Italic.otf")) stix_ital_url = try fileUrl(a, env.repo_abs, fp);
        if (std.ascii.endsWithIgnoreCase(fp, "NewCMMath-Regular.otf")) newcm_math_url = try fileUrl(a, env.repo_abs, fp);
        if (std.ascii.endsWithIgnoreCase(fp, "NewCM10-Regular.otf")) newcm_reg_url = try fileUrl(a, env.repo_abs, fp);
        if (std.ascii.endsWithIgnoreCase(fp, "NewCM10-Bold.otf")) newcm_bold_url = try fileUrl(a, env.repo_abs, fp);
        if (std.ascii.endsWithIgnoreCase(fp, "NewCM10-Italic.otf")) newcm_ital_url = try fileUrl(a, env.repo_abs, fp);
    }

    const slot_css_h: u32 = 220;
    const win_css_w: u32 = 1200;
    const scale: u32 = 2;
    const batch_size: usize = 16;

    for ([_]FontChoice{ .cambria, .lm, .stix2, .newcm }) |fc| {
        var todo: std.ArrayList(Case) = .empty;
        for (cases) |c| {
            if (c.font != fc) continue;
            if (!cfg.force_refs) {
                const dst = try std.fmt.allocPrint(a, "tests/math/references/{s}.mathml.png", .{c.id});
                if (exists(env.io, dst)) continue;
            }
            try todo.append(a, c);
        }
        if (todo.items.len == 0) continue;

        try env.out.print("Edge MathML ({s}): {d} formulas...\n", .{ fc.family(), todo.items.len });
        try env.out.flush();

        var off: usize = 0;
        while (off < todo.items.len) {
            const end = @min(todo.items.len, off + batch_size);
            const slice = todo.items[off..end];
            off = end;

            var aw: std.Io.Writer.Allocating = .init(a);
            const w = &aw.writer;
            try w.print("<!doctype html><meta charset=\"utf-8\"><script src=\"{s}\"></script><style>\n", .{katex_js});
            var math_fam: []const u8 = "\"Cambria Math\"";
            var text_fam: []const u8 = "\"Cambria\"";
            switch (fc) {
                .cambria => {},
                .lm => {
                    if (lm_math_url) |u| try w.print("@font-face{{font-family:\"LM Math Ref\";src:url(\"{s}\");}}\n", .{u});
                    if (lm_roman_url) |u| try w.print("@font-face{{font-family:\"LM Roman Ref\";src:url(\"{s}\");font-weight:400;font-style:normal;}}\n", .{u});
                    if (lm_bold_url) |u| try w.print("@font-face{{font-family:\"LM Roman Ref\";src:url(\"{s}\");font-weight:700;font-style:normal;}}\n", .{u});
                    if (lm_italic_url) |u| try w.print("@font-face{{font-family:\"LM Roman Ref\";src:url(\"{s}\");font-weight:400;font-style:italic;}}\n", .{u});
                    math_fam = if (lm_math_url != null) "\"LM Math Ref\", \"Latin Modern Math\"" else "\"Latin Modern Math\"";
                    text_fam = if (lm_roman_url != null) "\"LM Roman Ref\", \"Latin Modern Roman\"" else "\"Latin Modern Roman\"";
                },
                .stix2 => {
                    if (stix_math_url) |u| try w.print("@font-face{{font-family:\"STIX2 Math Ref\";src:url(\"{s}\");}}\n", .{u});
                    if (stix_reg_url) |u| try w.print("@font-face{{font-family:\"STIX2 Text Ref\";src:url(\"{s}\");font-weight:400;font-style:normal;}}\n", .{u});
                    if (stix_bold_url) |u| try w.print("@font-face{{font-family:\"STIX2 Text Ref\";src:url(\"{s}\");font-weight:700;font-style:normal;}}\n", .{u});
                    if (stix_ital_url) |u| try w.print("@font-face{{font-family:\"STIX2 Text Ref\";src:url(\"{s}\");font-weight:400;font-style:italic;}}\n", .{u});
                    math_fam = if (stix_math_url != null) "\"STIX2 Math Ref\", \"STIX Two Math\"" else "\"STIX Two Math\"";
                    text_fam = if (stix_reg_url != null) "\"STIX2 Text Ref\", \"STIX Two Text\"" else "\"STIX Two Text\"";
                },
                .newcm => {
                    if (newcm_math_url) |u| try w.print("@font-face{{font-family:\"NewCM Math Ref\";src:url(\"{s}\");}}\n", .{u});
                    if (newcm_reg_url) |u| try w.print("@font-face{{font-family:\"NewCM Text Ref\";src:url(\"{s}\");font-weight:400;font-style:normal;}}\n", .{u});
                    if (newcm_bold_url) |u| try w.print("@font-face{{font-family:\"NewCM Text Ref\";src:url(\"{s}\");font-weight:700;font-style:normal;}}\n", .{u});
                    if (newcm_ital_url) |u| try w.print("@font-face{{font-family:\"NewCM Text Ref\";src:url(\"{s}\");font-weight:400;font-style:italic;}}\n", .{u});
                    math_fam = if (newcm_math_url != null) "\"NewCM Math Ref\", \"NewComputerModern Math\"" else "\"NewComputerModern Math\"";
                    text_fam = if (newcm_reg_url != null) "\"NewCM Text Ref\", \"NewComputerModern\"" else "\"NewComputerModern\"";
                },
            }
            try w.print(
                \\html,body{{margin:0;padding:0;background:#fff;color:#000;overflow:hidden;}}
                \\.slot{{height:{d}px;width:{d}px;display:flex;align-items:center;padding:0 16px;box-sizing:border-box;overflow:hidden;font-size:16px;font-family:{s};}}
                \\math{{font-family:{s};font-size:16px;}}
                \\mtext{{font-family:{s};}}
                \\</style><body><div id="root"></div><script>
                \\const CASES = [
            , .{ slot_css_h, win_css_w, text_fam, math_fam, text_fam });
            for (slice) |c| {
                const full_tex = if (c.macros) |m| try std.fmt.allocPrint(a, "{s}\n{s}", .{ m, c.tex }) else c.tex;
                try w.print("{{\"tex\":{f},\"display\":{}}},", .{ std.json.fmt(full_tex, .{}), c.style == .display });
            }
            try w.writeAll(
                \\];
                \\const root = document.getElementById("root");
                \\for (const c of CASES) {
                \\  const d = document.createElement("div");
                \\  d.className = "slot";
                \\  try {
                \\    d.innerHTML = katex.renderToString(c.tex, { displayMode: c.display, output: "mathml", throwOnError: true, strict: false });
                \\  } catch (e) {}
                \\  root.append(d);
                \\}
                \\</script></body>
            );
            const html_rel = "zig-out/mathml-work/batch.html";
            const shot_rel = "zig-out/mathml-work/batch.png";
            try writeFile(env, html_rel, aw.written());
            const win_h = slot_css_h * @as(u32, @intCast(slice.len));
            const ok = runTool(env, &.{
                edge,
                "--headless",
                "--disable-gpu",
                "--hide-scrollbars",
                "--no-first-run",
                "--force-device-scale-factor=2",
                "--allow-file-access-from-files",
                try std.fmt.allocPrint(a, "--user-data-dir={s}", .{profile}),
                try std.fmt.allocPrint(a, "--window-size={d},{d}", .{ win_css_w, win_h }),
                try std.fmt.allocPrint(a, "--screenshot={s}/{s}", .{ env.repo_abs, shot_rel }),
                "--blink-settings=preferredColorScheme=1",
                try fileUrl(a, env.repo_abs, html_rel),
            });
            if (!ok) {
                failed.* += slice.len;
                continue;
            }
            var full_px = readPng(env, shot_rel) orelse {
                failed.* += slice.len;
                continue;
            };
            defer full_px.deinit(env.gpa);

            const slot_px_h = slot_css_h * scale;
            for (slice, 0..) |c, k| {
                const y0 = @as(u32, @intCast(k)) * slot_px_h;
                if (y0 + slot_px_h > full_px.height) {
                    failed.* += 1;
                    continue;
                }
                var sub = try sliceSubRect(env.gpa, full_px, 0, y0, full_px.width, slot_px_h);
                defer sub.deinit(env.gpa);
                var cropped = try cropWhite(env.gpa, sub, 6);
                defer cropped.deinit(env.gpa);
                if (cropped.width <= 14 and cropped.height <= 14) {
                    failed.* += 1;
                    continue;
                }
                const png = try env.wic.encodePng(env.gpa, cropped);
                defer env.gpa.free(png);
                const dst = try std.fmt.allocPrint(a, "tests/math/references/{s}.mathml.png", .{c.id});
                try writeFile(env, dst, png);
                made.* += 1;
            }
        }
    }
}

fn captureKaTeX(env: *Env, cfg: Config, cases: []const Case, made: *usize, failed: *usize) !void {
    const a = env.arena;
    const edge = cfg.edge orelse "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe";
    const kdist = cfg.katex_dist orelse {
        try env.out.writeAll("katex_dist not set in tests/local.json; skipping KaTeX references\n");
        return;
    };
    if (!exists(env.io, edge)) {
        try env.out.print("Edge not found at {s}; skipping KaTeX references\n", .{edge});
        return;
    }

    // Deduplicate by base_id (KaTeX uses its own fonts, independent of cambria vs lm).
    var unique: std.ArrayList(Case) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (cases) |c| {
        if (seen.contains(c.base_id)) continue;
        try seen.put(a, c.base_id, {});
        if (!cfg.force_refs) {
            const dst = try std.fmt.allocPrint(a, "tests/math/references/{s}.katex.png", .{c.base_id});
            if (exists(env.io, dst)) continue;
        }
        try unique.append(a, c);
    }
    if (unique.items.len == 0) return;

    try env.out.print("KaTeX (Edge): {d} formulas...\n", .{unique.items.len});
    try env.out.flush();

    const katex_css = try fileUrl(a, env.repo_abs, try std.fmt.allocPrint(a, "{s}/katex.min.css", .{kdist}));
    const katex_js = try fileUrl(a, env.repo_abs, try std.fmt.allocPrint(a, "{s}/katex.min.js", .{kdist}));
    const profile = try std.fmt.allocPrint(a, "{s}/zig-out/edge-profile", .{env.repo_abs});

    // Render in batches of 16 stacked in fixed 220px slots (at 2x scale -> 440px per slot),
    // taking ONE headless Edge screenshot per batch and cropping each slot in Zig!
    const slot_css_h: u32 = 220;
    const win_css_w: u32 = 1200;
    const scale: u32 = 2;
    const batch_size: usize = 16;

    var off: usize = 0;
    while (off < unique.items.len) {
        const end = @min(unique.items.len, off + batch_size);
        const slice = unique.items[off..end];
        off = end;

        var aw: std.Io.Writer.Allocating = .init(a);
        const w = &aw.writer;
        try w.print(
            \\<!doctype html><meta charset="utf-8">
            \\<link rel="stylesheet" href="{s}">
            \\<script src="{s}"></script>
            \\<style>
            \\html,body{{margin:0;padding:0;background:#fff;color:#000;overflow:hidden;}}
            \\.slot{{height:{d}px;width:{d}px;display:flex;align-items:center;padding:0 16px;box-sizing:border-box;overflow:hidden;font-size:16px;}}
            \\.katex{{font-size:1em;}}
            \\</style><body><div id="root"></div><script>
            \\const CASES = [
        , .{ katex_css, katex_js, slot_css_h, win_css_w });
        for (slice) |c| {
            const full_tex = if (c.macros) |m| try std.fmt.allocPrint(a, "{s}\n{s}", .{ m, c.tex }) else c.tex;
            try w.print("{{\"tex\":{f},\"display\":{}}},", .{ std.json.fmt(full_tex, .{}), c.style == .display });
        }
        try w.writeAll(
            \\];
            \\const root = document.getElementById("root");
            \\for (const c of CASES) {
            \\  const d = document.createElement("div");
            \\  d.className = "slot";
            \\  try { katex.render(c.tex, d, { displayMode: c.display, throwOnError: true, strict: false }); }
            \\  catch (e) { d.dataset.err = "1"; }
            \\  root.append(d);
            \\}
            \\</script></body>
        );
        const html_rel = "zig-out/katex-work/batch.html";
        const shot_rel = "zig-out/katex-work/batch.png";
        try writeFile(env, html_rel, aw.written());
        const win_h = slot_css_h * @as(u32, @intCast(slice.len));
        const ok = runTool(env, &.{
            edge,
            "--headless",
            "--disable-gpu",
            "--hide-scrollbars",
            "--no-first-run",
            "--force-device-scale-factor=2",
            "--allow-file-access-from-files",
            try std.fmt.allocPrint(a, "--user-data-dir={s}", .{profile}),
            try std.fmt.allocPrint(a, "--window-size={d},{d}", .{ win_css_w, win_h }),
            try std.fmt.allocPrint(a, "--screenshot={s}/{s}", .{ env.repo_abs, shot_rel }),
            "--blink-settings=preferredColorScheme=1",
            try fileUrl(a, env.repo_abs, html_rel),
        });
        if (!ok) {
            failed.* += slice.len;
            continue;
        }
        var full_px = readPng(env, shot_rel) orelse {
            failed.* += slice.len;
            continue;
        };
        defer full_px.deinit(env.gpa);

        const slot_px_h = slot_css_h * scale;
        for (slice, 0..) |c, k| {
            const y0 = @as(u32, @intCast(k)) * slot_px_h;
            if (y0 + slot_px_h > full_px.height) {
                failed.* += 1;
                continue;
            }
            var sub = try sliceSubRect(env.gpa, full_px, 0, y0, full_px.width, slot_px_h);
            defer sub.deinit(env.gpa);
            var cropped = try cropWhite(env.gpa, sub, 6);
            defer cropped.deinit(env.gpa);
            if (cropped.width <= 14 and cropped.height <= 14) {
                // Empty slot (KaTeX threw error or empty formula)
                failed.* += 1;
                continue;
            }
            const png = try env.wic.encodePng(env.gpa, cropped);
            defer env.gpa.free(png);
            const dst = try std.fmt.allocPrint(a, "tests/math/references/{s}.katex.png", .{c.base_id});
            try writeFile(env, dst, png);
            made.* += 1;
        }
    }
}

fn sliceSubRect(gpa: std.mem.Allocator, src: draw.Pixmap, x0: u32, y0: u32, w: u32, h: u32) !draw.Pixmap {
    const out = try gpa.alloc(u8, @as(usize, w) * h * 4);
    for (0..h) |y| {
        const src_off = ((@as(usize, y0) + y) * src.width + x0) * 4;
        const dst_off = y * w * 4;
        @memcpy(out[dst_off..][0 .. @as(usize, w) * 4], src.data[src_off..][0 .. @as(usize, w) * 4]);
    }
    return .{ .width = w, .height = h, .data = out };
}

/// Crops near-white borders around rendered ink and adds uniform `pad` white pixels.
fn cropWhite(gpa: std.mem.Allocator, src: draw.Pixmap, pad: u32) !draw.Pixmap {
    var min_x: u32 = src.width;
    var min_y: u32 = src.height;
    var max_x: u32 = 0;
    var max_y: u32 = 0;
    for (0..src.height) |y| {
        for (0..src.width) |x| {
            const o = (y * src.width + x) * 4;
            const b = src.data[o];
            const g = src.data[o + 1];
            const r = src.data[o + 2];
            const al = src.data[o + 3];
            // Non-white pixel (composited on white)
            if (al > 0 and (b < 250 or g < 250 or r < 250)) {
                min_x = @min(min_x, @as(u32, @intCast(x)));
                min_y = @min(min_y, @as(u32, @intCast(y)));
                max_x = @max(max_x, @as(u32, @intCast(x)));
                max_y = @max(max_y, @as(u32, @intCast(y)));
            }
        }
    }
    if (min_x > max_x or min_y > max_y) {
        const w = pad * 2 + 2;
        const h = pad * 2 + 2;
        const out = try gpa.alloc(u8, @as(usize, w) * h * 4);
        @memset(out, 255);
        return .{ .width = w, .height = h, .data = out };
    }
    const iw = max_x - min_x + 1;
    const ih = max_y - min_y + 1;
    const ow = iw + pad * 2;
    const oh = ih + pad * 2;
    const out = try gpa.alloc(u8, @as(usize, ow) * oh * 4);
    @memset(out, 255);
    for (0..ih) |y| {
        const so = ((@as(usize, min_y) + y) * src.width + min_x) * 4;
        const do = ((@as(usize, pad) + y) * ow + pad) * 4;
        @memcpy(out[do..][0 .. @as(usize, iw) * 4], src.data[so..][0 .. @as(usize, iw) * 4]);
    }
    return .{ .width = ow, .height = oh, .data = out };
}

// ------------------------------------------------------------ Status & Approve

fn loadStatus(env: *Env) !std.StringArrayHashMapUnmanaged(Verdict) {
    var map: std.StringArrayHashMapUnmanaged(Verdict) = .empty;
    const data = std.Io.Dir.cwd().readFileAlloc(env.io, "tests/math/status.json", env.arena, .limited(16 << 20)) catch return map;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, env.arena, data, .{}) catch return map;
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

fn saveStatus(env: *Env, map: *std.StringArrayHashMapUnmanaged(Verdict)) !void {
    const Ctx = struct {
        keys: [][]const u8,
        pub fn lessThan(c: @This(), ai: usize, bi: usize) bool {
            return std.mem.lessThan(u8, c.keys[ai], c.keys[bi]);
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
    try writeFile(env, "tests/math/status.json", aw.written());
}

pub fn approve(env: *Env, path: []const u8) !u8 {
    const a = env.arena;
    const data = std.Io.Dir.cwd().readFileAlloc(env.io, path, a, .limited(64 << 20)) catch |e| {
        try env.out.print("can't read {s}: {t}\n", .{ path, e });
        return 1;
    };
    const Decision = struct { id: []const u8, verdict: []const u8, note: []const u8 = "", hash: []const u8 = "" };
    const File = struct { decisions: []const Decision };
    const parsed = std.json.parseFromSliceLeaky(File, a, data, .{ .ignore_unknown_fields = true }) catch |e| {
        try env.out.print("{s}: not a decisions file: {t}\n", .{ path, e });
        return 1;
    };
    var status = try loadStatus(env);
    var approved: usize = 0;
    var marked: usize = 0;
    var skipped: usize = 0;
    for (parsed.decisions) |d| {
        if (std.mem.indexOf(u8, d.id, "..") != null) {
            skipped += 1;
            continue;
        }
        if (std.mem.eql(u8, d.verdict, "wrong")) {
            try status.put(a, d.id, .{ .verdict = "wrong", .note = d.note });
            marked += 1;
            continue;
        }
        if (!std.mem.eql(u8, d.verdict, "correct") and !std.mem.eql(u8, d.verdict, "reference_wrong")) {
            skipped += 1;
            continue;
        }
        const render_path = try std.fmt.allocPrint(a, "{s}/math/{s}.png", .{ review_dir, d.id });
        const png = std.Io.Dir.cwd().readFileAlloc(env.io, render_path, a, .limited(64 << 20)) catch {
            skipped += 1;
            continue;
        };
        if (!std.mem.eql(u8, try hashHex(a, png), d.hash)) {
            try env.out.print("  {s}: render changed since review; skipped\n", .{d.id});
            skipped += 1;
            continue;
        }
        const baseline = try std.fmt.allocPrint(a, "tests/math/baselines/{s}.png", .{d.id});
        try writeFile(env, baseline, png);
        approved += 1;
        if (std.mem.eql(u8, d.verdict, "reference_wrong")) {
            try status.put(a, d.id, .{ .verdict = "reference_wrong", .note = d.note });
        } else _ = status.orderedRemove(d.id);
    }
    try saveStatus(env, &status);
    try env.out.print("{d} math baselines approved, {d} marked wrong, {d} skipped\n", .{ approved, marked, skipped });
    return if (skipped > 0) 1 else 0;
}

// ------------------------------------------------------------ Review page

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
    try w.writeAll(review_html_head);
    try w.print("<script>const RUN = {f}; const TESTS = [\n", .{std.json.fmt(run_id, .{})});
    var passed: usize = 0;
    for (results) |r| {
        if (r.status == .pass) {
            passed += 1;
            continue;
        }
        try w.print("{{\"id\":{f},\"status\":\"{s}\",\"font\":\"{s}\",\"style\":\"{s}\",\"tex\":{f},\"hash\":{f},\"err\":{f},\"diags\":{f},\"note\":{f},\"ms\":{d:.2}", .{
            std.json.fmt(r.c.id, .{}),  @tagName(r.status),           r.c.font.family(),
            @tagName(r.c.style),        std.json.fmt(r.c.tex, .{}),   std.json.fmt(r.hash, .{}),
            std.json.fmt(r.err, .{}),   std.json.fmt(r.diags, .{}),   std.json.fmt(r.note, .{}),
            r.ms,
        });
        if (r.ours) |o| try w.print(",\"ours\":{f}", .{std.json.fmt(try fileUrl(a, env.repo_abs, o), .{})});
        if (r.baseline) |o| try w.print(",\"baseline\":{f},\"baselineRatio\":{d:.5}", .{ std.json.fmt(try fileUrl(a, env.repo_abs, o), .{}), r.baseline_ratio });
        if (r.baseline_diff) |o| try w.print(",\"baselineDiff\":{f}", .{std.json.fmt(try fileUrl(a, env.repo_abs, o), .{})});
        try w.writeAll(",\"refs\":[");
        for (r.refs, 0..) |ref, k| {
            if (k > 0) try w.writeByte(',');
            try w.print("{{\"name\":{f},\"src\":{f},\"diff\":{f},\"ratio\":{d:.5},\"ssim\":{d:.4},\"sameSize\":{},\"layoutOnly\":{}}}", .{
                std.json.fmt(ref.name, .{}),                                                  std.json.fmt(try fileUrl(a, env.repo_abs, ref.src), .{}),
                std.json.fmt(if (ref.diff) |d| try fileUrl(a, env.repo_abs, d) else "", .{}), ref.ratio,
                ref.ssim,                                                                     ref.same_size,
                ref.layout_only,
            });
        }
        try w.writeAll("]},\n");
    }
    try w.print("];\nconst PASSED = {d};\n</script>\n", .{passed});
    try w.writeAll(review_html_body);
    try writeFile(env, try std.fmt.allocPrint(a, "{s}/index.html", .{review_dir}), aw.written());
}

fn runTool(env: *Env, argv: []const []const u8) bool {
    const r = std.process.run(env.gpa, env.io, .{
        .argv = argv,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(90), .clock = .awake } },
    }) catch return false;
    defer env.gpa.free(r.stdout);
    defer env.gpa.free(r.stderr);
    return switch (r.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

const review_html_head =
    \\<!doctype html>
    \\<html lang="en"><head><meta charset="utf-8"><title>qwire-math review</title>
    \\<style>
    \\:root { --bg:#f6f7f9; --card:#fff; --fg:#1f2328; --muted:#59636e; --line:#d1d9e0; --accent:#0969da; --ok:#1a7f37; --bad:#cf222e; --warn:#9a6700; }
    \\body { margin:0; font:14px/1.45 "Segoe UI", system-ui, sans-serif; background:var(--bg); color:var(--fg); }
    \\header { position:sticky; top:0; z-index:2; background:var(--bg); border-bottom:1px solid var(--line); padding:10px 16px; display:flex; flex-wrap:wrap; gap:10px 14px; align-items:center; }
    \\header h1 { font-size:16px; margin:0; }
    \\main { padding:16px; display:grid; gap:14px; }
    \\.card { background:var(--card); border:1px solid var(--line); border-radius:8px; padding:12px; }
    \\.card h2 { font:14px Consolas, monospace; margin:0 0 6px; }
    \\.tag { display:inline-block; padding:0 6px; border-radius:10px; font-size:12px; margin-left:6px; border:1px solid var(--line); color:var(--muted); }
    \\.tag.err, .tag.regression { color:var(--bad); border-color:var(--bad); }
    \\.imgs { display:flex; flex-wrap:wrap; gap:12px; margin:8px 0; align-items:flex-start; }
    \\figure { margin:0; }
    \\figure img { display:block; max-width:520px; border:1px solid var(--line); background:#fff; }
    \\figcaption { font-size:12px; color:var(--muted); margin-top:2px; }
    \\pre { white-space:pre-wrap; font:12px/1.35 Consolas, monospace; background:var(--bg); padding:6px 8px; border-radius:6px; margin:6px 0; }
    \\.actions { display:flex; flex-wrap:wrap; gap:8px; align-items:center; }
    \\button { padding:4px 10px; border:1px solid var(--line); border-radius:6px; background:var(--card); cursor:pointer; }
    \\button.primary { background:var(--accent); color:#fff; border-color:var(--accent); }
    \\button[aria-pressed=true].correct { background:var(--ok); color:#fff; border-color:var(--ok); }
    \\button[aria-pressed=true].wrong { background:var(--bad); color:#fff; border-color:var(--bad); }
    \\button[aria-pressed=true].refwrong { background:var(--warn); color:#fff; border-color:var(--warn); }
    \\input[type=search], select, .actions input { padding:4px 8px; border:1px solid var(--line); border-radius:6px; }
    \\</style></head><body>
;

const review_html_body =
    \\<header>
    \\  <h1>qwire-math review</h1>
    \\  <span id="count"></span>
    \\  <label>suite <select id="suite"><option value="">all</option><option value="own/">own</option><option value="katex/">katex</option><option value="mozilla/">mozilla</option><option value="wiki/">wiki</option><option value="temml/">temml</option><option value="mathjax/">mathjax</option><option value="microtex/">microtex</option><option value="textbook/">textbook</option></select></label>
    \\  <label>font <select id="font"><option value="">all</option><option value="Cambria Math">Cambria Math</option><option value="Latin Modern Math">Latin Modern Math</option><option value="STIX Two Math">STIX Two Math</option><option value="NewComputerModern Math">NewComputerModern Math</option></select></label>
    \\  <label><input type="checkbox" class="st" value="regression" checked> regression</label>
    \\  <label><input type="checkbox" class="st" value="new" checked> new</label>
    \\  <label><input type="checkbox" class="st" value="err" checked> error</label>
    \\  <label><input type="checkbox" class="st" value="wrong"> wrong</label>
    \\  <label><input type="checkbox" id="diffs"> show diffs</label>
    \\  <input type="search" id="q" placeholder="filter id or TeX">
    \\  <button id="bulk">Mark shown correct</button>
    \\  <button id="save" class="primary">Download decisions.json</button>
    \\</header>
    \\<main id="list"></main>
    \\<script>
    \\const key = "qwire-math-decisions";
    \\let saved = {};
    \\try { saved = JSON.parse(localStorage.getItem(key) || "{}"); } catch (e) {}
    \\if (saved.run !== RUN) saved = { run: RUN, d: saved.d || {} };
    \\const persist = () => { try { localStorage.setItem(key, JSON.stringify(saved)); } catch (e) {} count(); };
    \\const el = (t, a = {}, ...k) => { const e = document.createElement(t); Object.assign(e, a); for (const c of k) e.append(c); return e; };
    \\function card(t) {
    \\  const d = saved.d[t.id];
    \\  const showDiffs = document.getElementById("diffs").checked;
    \\  const c = el("section", { className: "card" });
    \\  const h = el("h2", { textContent: t.id });
    \\  h.append(el("span", { className: "tag " + t.status, textContent: t.status }), el("span", { className: "tag", textContent: t.font + " · " + t.style + " · " + t.ms + " ms" }));
    \\  c.append(h, el("pre", { textContent: t.tex }));
    \\  const imgs = el("div", { className: "imgs" });
    \\  if (t.ours) imgs.append(el("figure", {}, el("img", { src: t.ours, loading: "lazy" }), el("figcaption", { textContent: "ours (" + t.font + ")" })));
    \\  if (t.baseline) imgs.append(el("figure", {}, el("img", { src: t.baseline, loading: "lazy" }), el("figcaption", { textContent: "baseline" })));
    \\  for (const r of t.refs) {
    \\    const cap = r.layoutOnly ? r.name : (r.name + " (diff " + (r.ratio * 100).toFixed(1) + "%, SSIM " + r.ssim.toFixed(3) + ")");
    \\    imgs.append(el("figure", {}, el("img", { src: r.src, loading: "lazy" }), el("figcaption", { textContent: cap })));
    \\    if (showDiffs && r.diff && !r.layoutOnly) imgs.append(el("figure", {}, el("img", { src: r.diff, loading: "lazy" }), el("figcaption", { textContent: "diff vs " + r.name })));
    \\  }
    \\  c.append(imgs);
    \\  if (t.err) c.append(el("pre", { textContent: t.err }));
    \\  if (t.diags) c.append(el("pre", { textContent: t.diags.trim() }));
    \\  const actions = el("div", { className: "actions" });
    \\  const note = el("input", { placeholder: "note", value: d ? d.note : "" });
    \\  const mk = (v, label, cls) => { const b = el("button", { textContent: label, className: cls }); b.setAttribute("aria-pressed", d && d.verdict === v ? "true" : "false");
    \\    b.onclick = () => { const cur = saved.d[t.id]; if (cur && cur.verdict === v) delete saved.d[t.id]; else saved.d[t.id] = { verdict: v, note: note.value, hash: t.hash }; persist(); c.replaceWith(card(t)); }; return b; };
    \\  if (t.ours) actions.append(mk("correct", "Correct", "correct"), mk("wrong", "Wrong", "wrong"), mk("reference_wrong", "Reference wrong", "refwrong"), note);
    \\  c.append(actions);
    \\  return c;
    \\}
    \\let current = [];
    \\function draw() {
    \\  const sts = new Set([...document.querySelectorAll(".st:checked")].map(x => x.value));
    \\  const suite = document.getElementById("suite").value;
    \\  const font = document.getElementById("font").value;
    \\  const q = document.getElementById("q").value.toLowerCase();
    \\  current = TESTS.filter(t => sts.has(t.status) && t.id.startsWith(suite) && (!font || t.font === font) && (t.id.toLowerCase().includes(q) || t.tex.toLowerCase().includes(q)));
    \\  const list = document.getElementById("list");
    \\  list.replaceChildren(...current.slice(0, 200).map(card));
    \\  count();
    \\}
    \\function count() { document.getElementById("count").textContent = TESTS.length + " to review (" + PASSED + " pass), " + current.length + " shown, " + Object.keys(saved.d).length + " decided"; }
    \\for (const x of document.querySelectorAll("header input, header select")) x.addEventListener("input", draw);
    \\document.getElementById("bulk").onclick = () => { for (const t of current) if (t.ours && !saved.d[t.id]) saved.d[t.id] = { verdict: "correct", note: "", hash: t.hash }; persist(); draw(); };
    \\document.getElementById("save").onclick = () => {
    \\  const decisions = Object.entries(saved.d).map(([id, v]) => ({ id, verdict: v.verdict, note: v.note || "", hash: v.hash }));
    \\  const blob = new Blob([JSON.stringify({ run: RUN, lib: "math", decisions }, null, 1)], { type: "application/json" });
    \\  const a = el("a", { href: URL.createObjectURL(blob), download: "decisions.json" }); document.body.append(a); a.click(); a.remove();
    \\};
    \\draw();
    \\</script></body></html>
;

test "parse KaTeX yaml entries" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const sample =
        \\# comment
        \\BasicTest: a + b
        \\Align:
        \\    tex: |
        \\      \begin{align}
        \\        a &= 1
        \\      \end{align}
        \\    display: 1
        \\Colors:
        \\    tex: \textcolor{red}{x}
        \\    nolatex: yes
    ;
    var out: std.ArrayList(Case) = .empty;
    try parseKatexYaml(arena.allocator(), sample, .cambria, &out);
    try std.testing.expectEqual(3, out.items.len);
    try std.testing.expectEqualStrings("a + b", out.items[0].tex);
    try std.testing.expectEqual(math.Style.display, out.items[1].style);
    try std.testing.expect(out.items[2].nolatex);
}
