# qwire

A static-SVG renderer and LaTeX-math typesetter for Windows 10+, in pure Zig (zero `libc`), drawing
with Direct2D and DirectWrite. Two libraries that share their foundations, each usable on its
own. The command-line tools are for testing and debugging; apps use the libraries.

Requirements and design: [docs/graphics-repository.md](docs/graphics-repository.md),
[docs/svg-library-requirements.md](docs/svg-library-requirements.md),
[docs/math-library-requirements.md](docs/math-library-requirements.md),
[docs/principles.md](docs/principles.md), [docs/fonts.md](docs/fonts.md).

## Using the libraries

```zig
// build.zig
const qwire = b.dependency("qwire", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("svg", qwire.module("svg"));
```

```zig
const svg = @import("svg");

var ctx = try svg.Context.init(gpa, .{ .dwrite = my_dwrite_factory }); // fonts, caches
defer ctx.deinit();
var diags: svg.Diagnostics = .init(gpa);
defer diags.deinit();

var doc = try svg.Document.parse(gpa, bytes, .{ .diagnostics = &diags });
defer doc.deinit();
const size = doc.intrinsicSize(); // CSS px

var drawing = try doc.build(gpa, &ctx, .{
    .theme = .{ .color_scheme = .dark, .current_color = text_color, .variables = &.{.{ .name = "accent", .value = "#4493f8" }} },
    .resolver = my_resolver, // optional: how <image href="file.png"> is loaded
    .diagnostics = &diags,
});
defer drawing.deinit();
try drawing.draw(device_context, transform); // any ID2D1DeviceContext, any transform
```

Parse, build and draw are separate: re-theming or resizing rebuilds without re-parsing, and a
`Drawing` draws at any zoom without rebuilding. Every fallback the library takes is in
`diags` with its source location. COM must be initialised on the thread for `<image>`
(WIC); everything else needs nothing beyond the system DLLs.

### A host stylesheet

A host can let a folder's CSS file style the SVGs it shows, as mdview does with
`mdview.css`. `svg.HostStyle.evaluate` runs the sheets through qwire's CSS engine for one
colour scheme and returns the `:root` custom properties (host variables an SVG reads with
`var(--accent)`), the text colour (`currentColor`) and the background, from `:root`/`html` or
`body`:

```zig
var host = try svg.HostStyle.evaluate(gpa, &.{.{ .name = "vecta.css", .bytes = css_bytes }}, .dark);
defer host.deinit();
var drawing = try doc.build(gpa, &ctx, .{ .theme = host.theme(.dark, text_color) });
// host.background: what to paint behind the picture; host.issues: problems, by sheet
// (unusable values are reported there and skipped; show them to the user)
```

### Thumbnails and previews

For galleries of many SVGs, render on worker threads (one `svg.Renderer` per thread, one
shared `svg.Context`) and keep the UI thread for showing pixels:

```zig
// Before parsing: the declared size, read from the root tag alone (placeholders, layout).
const probe = svg.probeSize(first_4kb) orelse return; // null: not sure; parse instead
// After building: is a quick draft pass worth it at this scale?
const draft_first = drawing.cost().draftWorthwhile(scale);
// Fit the drawing into the tile, and render into a reusable buffer.
const m = svg.fitTransform(drawing.width, drawing.height, .{ .x = 0, .y = 0, .w = tw, .h = th }, .contain);
try renderer.renderInto(&drawing, pixels, tw * 4, tw, th, m, .{ .draw = .{
    .quality = if (draft_first) .draft else .normal, // draft skips filter effects and blend modes
    .limits = .{ .max_blur_radius_px = 64, .max_filter_area_px = 4e6, .deadline_ns = 250 * std.time.ns_per_ms },
    .diagnostics = &diags,
} });
```

- `renderInto` keeps its bitmaps while the size repeats, so a run of same-size thumbnails
  allocates nothing per render.
- Over a limit, the filter is drawn as in draft and reported in `diags`. Past the
  deadline, rendering stops with `error.DeadlineExceeded`.
- Normal quality is unchanged by these options when no limit is hit.
- `Drawing.drawWith(dc, transform, options)` takes the same quality and limits for
  drawing straight onto a device context.

## Modules

| Module | Contents |
|---|---|
| `win` | Hand-written COM bindings: Direct2D 1.1, Direct3D 11 (WARP device only), DirectWrite, WIC, XmlLite |
| `diag` | `Diagnostics`: problems with kind, location, message and the fallback taken |
| `css` | Tokenizer, stylesheet parser, selectors and specificity, cascade, `@media`, colours (incl. `light-dark()`), lengths, custom properties and `var()` |
| `font` | DirectWrite family lookup, generic families, per-character fallback (reported), glyph metrics/outlines, OpenType `MATH` table reader |
| `draw` | `Drawing` (plain data), its Direct2D player (device-independent resources cached), WARP rendering to pixels |
| `svg` | XML → document → cascade → `Drawing` |
| `math` | LaTeX-subset math typesetter (lexer, macros, parser, TeX + OpenType `MATH` layout → `Drawing`) |

## Building

Prerequisites:
- [Zig 0.17.1](https://ziglang.org/download/) on Windows 10+ — no external dependencies and no `libc` (links only standard Windows system DLLs)

```powershell
git clone https://github.com/andre-artus/qwire.git
cd qwire

zig build                                        # builds zig-out/bin/qwire.exe and qwire-math.exe
zig build unit                                   # unit tests of every module
zig build test                                   # unit tests + approved-baseline regressions (SVG + math)
```

## Tools

```powershell
zig build                                        # builds zig-out/bin/qwire.exe and qwire-math.exe
zig build run -- svg in.svg out.png --width 800 --dark   # --draft: draft quality
zig build run-math -- render "\frac{a}{b}" out.png
zig build unit                                   # unit tests of every module
zig build test                                   # unit tests + approved-baseline regressions (SVG + math)
```

### Test corpus and review

- `tests/svg/own/` holds our own SVGs, each rendered light and dark. The textbook diagrams are
  in `tests/svg/own/diagrams/`. They follow light and dark mode through `light-dark()`. The
  conversion was made with `scripts/theme-diagrams.py`; run it with `--table` to see the
  palette mapping. resvg can't render that theming, so those files are compared only with
  Edge.
- resvg's suite (1,780 SVGs with reference PNGs) is read where it is, not copied. Point
  `tests/local.json` at it (this file is machine-specific and not committed):

  ```json
  {
    "resvg_suite": "D:/tmp/qwire/resvg-0.50.0/crates/resvg/tests/tests",
    "resvg_exe": "D:/tmp/qwire/resvg.exe",
    "edge": "C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe",
    "firefox": "C:/Program Files/Mozilla Firefox/firefox.exe"
  }
  ```

Workflow:

1. `zig build run -- refs` captures references for `tests/svg/own` with headless Edge (light
   and dark) and resvg, into `tests/svg/references/` (not committed; regenerate any time).
   `refs --resvg` captures Edge (Blink) and Firefox (Gecko) renderings of the resvg tests
   listed in `tests/resvg-references.txt`: those resvg's harness doesn't run, and those where
   a reference is known or suspected to differ from the spec. Text tests get the suite's own
   font files too: the browsers load a copy of the file that links a generated stylesheet of
   `@font-face` rules for them (an `xml-stylesheet` processing instruction, so the document
   tree is unchanged), and ours is compared rendered with the same files, the browsers'
   generic families and hinted text, at the same size. (Files that refer to other files are
   loaded as they are, with installed fonts.) The list says, per test, which references follow the spec
   (`spec=edge,firefox`, `spec=none`...); only those count in the score.
2. `zig build run -- run` renders everything, compares with approved baselines and references,
   and writes `zig-out/review/index.html`. Open it in a browser.
3. On the page, mark each test **Correct**, **Wrong** (with a note) or **Reference wrong**.
   The page explains its images and numbers in a legend at the top. You can filter in these
   ways:
   - by suite (own, or the resvg suite), status, and id;
   - by view: **questionable** shows errors, regressions, tests with no reference, and tests
     far from their reference; **unexplained** shows the questionable ones that no
     unsupported feature, approximation or missing font accounts for;
   - by how far a render is from its reference. You can also bulk-mark what's shown.

   Click a render to see the row full size: arrow keys move between tests, F/1/2 zoom to
   fit, actual size or double, Esc closes. "Image size" sets the thumbnail size.

   Choices are kept in the browser while you work. **Download decisions.json** when done.
4. `zig build run -- approve path\to\decisions.json` copies approved renders to
   `tests/svg/baselines/` and records Wrong/Reference-wrong notes in `tests/svg/status.json`.
   A render that changed since you reviewed it is refused. Commit both.
5. From then on, `zig build test` fails if any approved baseline changes
   (`qwire run --check`).

Options: `--filter TEXT`, `--own`, `--resvg [DIR]`, `--limit N`, `--out DIR` (where the
review page goes; default `zig-out/review`). A copy of the latest build for reviewing while
work goes on lives in `D:/tmp/qwire/bin`, with `review.cmd` writing to `D:/tmp/qwire/review`.

## Status

**Milestone 1 (shared skeleton): done.** Bindings, diagnostics, `Drawing` + player + WARP,
CLI, runner, review page, approval.

**Milestone 2 (`css`): done** for what SVG needs: selectors (type, class, id, attribute,
combinators, `:first-child`, `:last-child`, `:nth-child()`, `:not()`...), specificity,
`!important`, `@media` (`prefers-color-scheme`, width/height, range syntax), `var()` with
fallbacks, colours (named, hex, `rgb()`/`hsl()` in both syntaxes, `light-dark()`).

**Milestone 3 (SVG): done (tiers 1–2, integrated in `mdview`, and in the `vecta` SVG viewer through lattice's `lattice_svg` module).**

| Area | Done | Not yet (reported when met) |
|---|---|---|
| Structure | `svg` (nested), `g`, `defs`, `use`, `symbol`, `switch`, `systemLanguage`, `a`, viewBox, preserveAspectRatio, `transform` (attribute and CSS), `transform-origin`, `display`, `visibility`, `overflow` clipping, cycle and expansion limits, SVG documents in `<image>` (data URIs, files, svgz; like browsers, an SVG image loads nothing external) | |
| Shapes and paint | all shapes, full path grammar with error recovery, fill/stroke, opacities, rules, caps, joins, miter limit, dashes, zero-length caps, `paint-order`, `vector-effect`, linear and radial gradients (units, transforms, spread, `href` chains), patterns (units, content units, viewBox, `patternTransform` with `transform-origin`, `href` chains, nested), markers (auto orientation, units, viewBox), clip paths (units, nested, text, `clip-path` on their children), masks (luminance and alpha, units, regions, nested), group opacity, `<image>` (data URIs, files through the host resolver, `image-rendering`), `context-fill`/`context-stroke` (markers and `use`, nested, paint servers in the context element's space), `mix-blend-mode` (every CSS mode and plus-lighter, against the enclosing group's backdrop) and `isolation`, SVG 2 radial gradients (focal radius `fr`, focal circles anywhere: cones, and nothing painted when the circles coincide; Direct2D's brush where it's exact, otherwise evaluated per pixel) | |
| Filters (tier 2) | every `fe*` primitive, run as Direct2D effects at device resolution: blur, offset, flood, composite (including arithmetic), merge, blend, colour matrix, component transfer, morphology, tile, turbulence, displacement map, convolve matrix, diffuse and specular lighting (distant, point and spot lights), drop shadow, `feImage` (images and element references); filter and primitive regions and units, `in`/`result`, linearRGB and sRGB; CSS filter functions and chains mixing them with `url()` filters; FillPaint and StrokePaint (the paints flooding the region, as Firefox draws them), BackgroundImage and BackgroundAlpha (the backdrop in the enclosing isolated group, as Filter Effects 1 defines them; no browser draws this) | `enable-background` (SVG 1.1; dropped by Filter Effects 1) |
| Text | `text`/`tspan`/`tref`, white space as browsers handle it, shaping by DirectWrite (kerning, ligatures, marks), x/y/dx/dy/rotate lists, chunks, `text-anchor`, baselines, `baseline-shift`, letter and word spacing, `font-kerning`, per-character fallback through the `font-family` list and then the system (each system substitution reported), stroked text and halos via outlines, text in clip paths, `textPath` (href to any shape or the SVG 2 `path` attribute, `startOffset`, `side`, `text-anchor`, dx/dy/rotate and baseline shifts along the path), `text-decoration` (propagated from ancestors with their paint, following dy, rotate and paths), `textLength` with `lengthAdjust` (spacing, spacingAndGlyphs; the innermost wins), variable fonts (`font-variation-settings`; weight, `font-stretch`, style and optical size set automatically), bidirectional text (levels by DirectWrite per chunk, `direction`, `unicode-bidi: bidi-override`, right-to-left shaping and mirroring), vertical text (`writing-mode` tb, tb-rl, vertical-rl/lr: CJK upright with vertical forms, other scripts sideways, central baseline, on paths too) | textPath `method="stretch"`, `glyph-orientation-vertical` |
| Theming | `light-dark()`, `color-scheme`, `prefers-color-scheme`, `currentColor` from the host, host custom properties | |
| Fonts | colour fonts (COLR layers, CBDT/sbix/PNG bitmaps and OpenType-SVG glyphs, by DirectWrite and Direct2D; COLRv1 paint trees need Windows 11), installed fonts, font files the host brings (`Context.Options.font_files`, found first), family aliases, `text-rendering` (`geometricPrecision` draws plain outlines; `auto` follows `BuildOptions.outline_text`, off by default: hinted like browsers) | |

The goal is the spec (its latest revision); resvg's suite is a convenient corpus, and its
references, Edge's and Firefox's are evidence, not targets. 1,735 of the resvg suite's
1,755 scored tests are within 1% of pixels of a reference that follows the spec: resvg's own
(at 300 px), or for the tests in `tests/resvg-references.txt`, the browsers named there. By
category: shapes 133/133, painting 313/314, structure 267/267, paint servers 163/163,
filters 388/391, text 373/387, masking 98/100. 25 tests have no reference that follows the
spec (BackgroundImage and the old enable-background tests: no browser draws the backdrop)
and are judged on review. The review page's **references disagree** view lists the tests where
resvg, Edge and Firefox differ. Six files in the suite aren't in resvg's harness
(`integration/render.rs`); their PNGs aren't resvg renderings and aren't used. The runner renders the resvg suite with that
harness's font setup: its own font files (`tests/fonts`, next to the suite) are loaded
privately and found before installed fonts, the generic families map to them, fallback goes
through them before the system's, and glyphs are drawn as plain outlines, as resvg draws
them. Nothing needs installing; without those files the runner uses installed fonts of the
same names and lists the missing ones. Our own suite keeps DirectWrite's usual (hinted)
text, which is what Edge draws. Some references follow SVG 1.1 or resvg's own
choices where browsers differ (`tests/resvg-references.txt` records the evidence). Examples: `rgba(0, 127, 0, 50%)` drawing black, a default size
of 100×100, `medium` font size as 12 px (browsers use 16 px), textPath `side="right"` ignored (we follow
SVG 2, as Firefox does), `unicode-bidi: bidi-override` ignored, horizontal punctuation forms in vertical text, light source positions not mapped by
`primitiveUnits="objectBoundingBox"`, feConvolveMatrix `bias` added where the image is
transparent and `divisor="0"` as an error (the spec uses the default), feOffset by whole
pixels, and an out-of-range `specularExponent` as an error. Those are for
**Reference wrong** on the review page.

**Milestone 4 (math): done (tiers 1–2, integrated in `mdview`).** Own TeX + OpenType `MATH` layout engine (RichEdit/LineServices deferred as a separate endeavour), with macro expansion (`\newcommand`, `\renewcommand`, `\DeclareMathOperator`, etc.), colour support, matrices/aligned/cases/CD environments, and a separate `qwire-math` testbed CLI comparing against LuaLaTeX (`unicode-math`) and KaTeX across Cambria Math and Latin Modern Math.

## Decisions taken while setting up

- Review decisions are saved from the page as `decisions.json` and applied with `qwire approve`
  (no server).
- resvg's suite is referenced in place via `tests/local.json` (not vendored); captured
  references are not committed.
- References come from headless Edge (Chromium) and `resvg.exe`. Edge's colour scheme is
  pinned per render, because headless Edge otherwise follows the Windows theme.
- The minimum Windows target is 10 1809. The interfaces used are Direct2D 1.1,
  IDWriteFactory2 and D3D11 WARP, all available long before that build.
- Licence: MIT.
