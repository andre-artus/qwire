# A Zig SVG library on Direct2D: requirements

A static-SVG renderer for Windows 10 and later, written in Zig, as a separate project. It understands SVG and
CSS itself, and leaves drawing, text, fonts, filters, image decoding and XML parsing to what Windows provides
(Direct2D, DirectWrite, WIC, XmlLite). When it's ready it replaces lunasvg in mdview.

This document is the starting brief: what the library is for, how it's built, what it must support and when,
and how we decide that it renders correctly. It shares a repository and foundation modules with the math
typesetter ([graphics-repository.md](graphics-repository.md)), and can be used on its own.

The library is the `svg` module of the **qwire** repository.

## 1. Why

mdview shows SVG images inline with vendored lunasvg + plutovg (C++/C, about 15,500 lines plus stb_truetype).
It works, but every gap so far has needed a patch to someone else's code:

- **Font fallback.** Text was drawn in one face per run; characters it lacked (subscript digits in Arial) came
  out as boxes. Patched in `graphics.cpp` + a new plutovg function.
- **`paint-order`.** Not supported, so text halos (`paint-order="stroke"`) hid the text. Patched in five files.
- **Dark mode.** Diagrams always render on white. Supporting `light-dark()` and `prefers-color-scheme` needs
  changes to lunasvg's CSS parser, style cascade and API. That's the trigger for this project.

Most of lunasvg's code is a rasterizer, a stroker and a font reader: things Windows already does, on the GPU,
better. What Windows lacks is the SVG and CSS logic, and that's exactly where the gaps above are. So the library
is that logic, in Zig, on top of Windows' graphics stack.

### Why not Windows' own SVG renderer

Direct2D has one (`ID2D1SvgDocument`, Windows 10 Creators Update and later), but it supports no `<text>`, no
`<style>` stylesheets (only presentation attributes and `style=""`), no markers, masks, patterns, filters or
`<symbol>`, no `em`/`ex` units, and images only as embedded base64. Unsupported content is silently ignored.
The diagrams mdview shows are text- and CSS-heavy, so it can't serve.

### Why not WebView2

It would render SVG exactly like Chrome, because it is Chromium: a browser process with its startup time and
memory. mdview is deliberately "no web view, no runtime".

## 2. Goals

1. **Render the static SVG that real documents contain**: hand-written diagrams, generated textbook figures,
   Inkscape / draw.io / matplotlib / Graphviz / Mermaid exports. Judged against browsers.
2. **Theming as a first-class input.** The host says light or dark, its text colour and its accent; the SVG can
   respond via `light-dark()`, `@media (prefers-color-scheme)`, `color-scheme`, `currentColor` and custom
   properties.
3. **Vector output.** The result is Direct2D drawing, so mdview can draw SVG at paint time like its formulas:
   sharp at every zoom level, no bitmap re-render on zoom.
4. **Fit mdview's goals:** fast enough that you never wait, small (budgets in §11), nothing to install, no C
   toolchain.
5. **Idiomatic Zig** (§3).
6. **Safe on untrusted input.** No file, from anywhere, may crash, hang, or exhaust memory.
7. **Measurable correctness**, with the project owner deciding what "correct" looks like (§12).

Non-goals: other operating systems; Windows before 10; scripting, animation, interactivity; editing or
writing SVG.

## 3. Design principles

- **The SVG and CSS logic is pure Zig; Windows does the rest.** Parsing (beyond tokenizing XML), the CSS
  cascade, units, `use` expansion, markers, text positioning and theming are our code, testable without
  Windows graphics. COM calls are confined to a few modules (XML input, fonts, drawing).
- **No hidden allocations.** Every function that allocates takes an `std.mem.Allocator`. A parsed document owns
  one arena; freeing the document frees everything. Building a drawing takes a scratch allocator.
- **No global state.** No singletons, no lazy statics, no threads of its own. Shared things (the DirectWrite
  factory, a font cache) are objects the host creates and passes in. Two documents can be parsed and laid out on
  two threads at once.
- **COM is explicit.** Hand-written bindings for only what's used (as mdview does in `d2d.zig`); every
  `HRESULT` checked; every reference released on every path (`defer`/`errdefer`); interfaces requested by
  version with a clear error when Windows lacks them.
- **Errors are values.** Small, specific error sets (`error.InvalidSvg`, `error.LimitExceeded`,
  `error.OutOfMemory`, `error.Direct2DFailed`...). Invalid *content* inside a valid document isn't an error: it's
  handled as the specs say (ignore the declaration, render the path up to the bad command) and reported.
- **Diagnostics instead of silence.** Parsing and building can fill an optional `Diagnostics` list: unsupported
  elements and properties, ignored declarations, missing fonts, font substitutions (which character, which
  font lacked it, which font was used), approximations, limits hit, with source offsets. Every fallback the
  library makes is reported; mdview shows them as warnings ([principles.md](principles.md)). The library
  falls back only to show *something*, never to guess at intent.
- **Installed fonts only.** No embedded fonts; everything comes from the fonts installed in Windows, through
  DirectWrite. Recommendations: [fonts.md](fonts.md).
- **The CSS engine is its own module**, shared with mdview (document and project stylesheets) and the math
  library (font and colour settings). See [principles.md](principles.md) §4.
- **Data-oriented.** Elements in flat arrays (`std.MultiArrayList`) addressed by `u32` indices. Attribute and
  property names resolved to enums at parse time (comptime-generated tables). Computed styles are compact
  structs, not string maps.
- **Stages with plain data between them** (§4). Each a function of the previous stage's output plus options.
- **No libc, no C dependencies.** Zig's standard library plus Windows system DLLs only.
- **Small public API, explicit options**: option structs with defaults; no configuration from the environment.
- **Tests next to the code**, plus the reference suite (§12) and fuzzing (`zig build test --fuzz`).
- **Pinned Zig version** (0.17.x, with mdview), upgraded deliberately.
- **Readable over clever.** Comments explain *why* and cite the spec section.

## 4. Architecture

```
bytes ──parse──▶ Document ──style──▶ Styled tree ──build──▶ Drawing ──draw──▶ Direct2D target
       XmlLite +     (elements,       (computed values,     (Zig data: paths,      (window, bitmap,
       own CSS        attributes,      cascade, theming)     paints, glyph runs,    command list)
       parser         stylesheets)                           groups, effects)
```

| Stage | Pure Zig? | What it does |
|---|---|---|
| **Parse** | XML via XmlLite; the rest Zig | XmlLite reads the bytes (encodings incl. UTF-16, entities with an expansion limit, DTD processing off or limited). We build the element arrays and parse attribute values, path data, transforms and `<style>` CSS. |
| **Style** | Zig | CSS cascade: presentation attributes, stylesheets, `style`, `!important`, inheritance, custom properties, `light-dark()`, `@media`. The theme is an input here, so re-theming re-runs only this and later stages. |
| **Build** | Zig + DirectWrite for text | Units and percentages resolved, `viewBox` / `preserveAspectRatio` applied, `use` instantiated, shapes turned into path data, markers placed, text shaped and positioned into glyph runs (DirectWrite does fallback, shaping and metrics). Output: a `Drawing`, a flat list of commands in plain Zig data. |
| **Draw** | Direct2D | Plays the `Drawing` onto any `ID2D1DeviceContext`: creates geometries, stroke styles, brushes, layers and effects, caching the device-independent ones (geometries, stroke styles) in the `Drawing`. |

The `Drawing` is the public boundary. It's plain data, so it can be inspected and tested without Direct2D, and
the draw stage is one module.

### Output targets

- **A window** (mdview): draw into its render target at paint time. For speed, record once into an
  `ID2D1CommandList` and replay it each paint; or draw into a cached bitmap at the current scale for very heavy
  files (the host decides; the library offers both).
- **Pixels**: draw into a bitmap on a WARP or software device for tests, the CLI, and hosts that want pixels.
- Filters and command lists need `ID2D1DeviceContext` (Windows 8+). mdview's `ID2D1HwndRenderTarget` provides
  it through `QueryInterface`.

## 5. What Windows provides, and how SVG maps onto it

| SVG / CSS | Windows 10 | Notes |
|---|---|---|
| Path data, shapes, `fill-rule` | `ID2D1PathGeometry` (lines, quadratic and cubic Béziers, arcs with SVG's large-arc/sweep flags), fill mode alternate/winding | Our parser produces segments; D2D builds geometry. |
| Stroking: width, caps, joins, `stroke-miterlimit` | `ID2D1StrokeStyle1`: flat/square/round caps, miter/bevel/round/miter-or-bevel joins | SVG `miter` = D2D `MITER_OR_BEVEL` with the miter limit. `miter-clip`/`arcs` fall back to miter. |
| `stroke-dasharray`, `-dashoffset` | Custom dash style | D2D dash lengths are in stroke widths: divide by the width. Zero-width and degenerate dashes need care. |
| `vector-effect: non-scaling-stroke` | `D2D1_STROKE_TRANSFORM_TYPE_FIXED` | Free. |
| Zero-length subpaths with round/square caps (dots) | — | Draw explicitly (SVG requires them; D2D draws nothing). |
| `linearGradient`, `radialGradient`, `spreadMethod` | Linear/radial gradient brushes, extend modes clamp/wrap/mirror | Focal point via `gradientOriginOffset`. SVG 2 focal radius `fr` and focal points outside the circle need emulation or are approximated (report). |
| `pattern` | Image brush over a command list (or a bitmap brush), tiled | |
| `opacity` on groups | Layers (`PushLayer` with opacity) | Only when needed: a single shape takes opacity in its brush. |
| `clipPath` | Layers with a geometric mask; `PushAxisAlignedClip` fast path | Clip paths on clip paths: intersect geometries (`CombineWithGeometry`) or nest layers. |
| `mask` (luminance, alpha) | Opacity mask from a command list; luminance via the LuminanceToAlpha effect | |
| Markers: placement and `orient="auto"` | `ID2D1PathGeometry::ComputePointAtLength` for tangents | Or our own path walk (we have the segments). |
| `textPath` | `ComputePointAtLength` | Tier 2. |
| Stroke bounds (filter regions, `objectBoundingBox`) | `GetWidenedBounds`, `GetBounds` | |
| Filters (`fe*`) | Direct2D built-in effects | Nearly one to one: GaussianBlur (DirectionalBlur ×2 for different x/y deviations), 2D affine transform (feOffset), Flood, Composite and ArithmeticComposite, Blend, ColorMatrix, TableTransfer / DiscreteTransfer / LinearTransfer / GammaTransfer, ConvolveMatrix, Morphology, Turbulence, DisplacementMap, Point/Spot/Distant Diffuse and Specular lighting, Tile, Shadow (feDropShadow), image source (feImage). SrgbToLinear / LinearToSrgb for `color-interpolation-filters`. |
| `mix-blend-mode` | Blend effect | CSS blend modes all exist. |
| Fonts, `font-family` lists, per-character fallback | DirectWrite: system font collection, `IDWriteFontFallback::MapCharacters` | Generic families (`serif`, `sans-serif`, `monospace`, `cursive`, `fantasy`, `system-ui`, `math`) mapped by a host-overridable table. |
| Shaping, kerning, ligatures, bidi, complex scripts | `IDWriteTextAnalyzer` (`GetGlyphs`, `GetGlyphPlacements`, script and bidi analysis) | SVG positions glyphs itself (x/y/dx/dy/rotate lists), so we shape per run and position glyph clusters, not use `IDWriteTextLayout`. |
| Text drawing | `DrawGlyphRun`; outlines via `GetGlyphRunOutline` when stroked, transformed oddly, or used as a clip | `paint-order` and halos need outlines for the stroke. |
| `dominant-baseline`, `alignment-baseline` | Font metrics (`IDWriteFontFace1::GetMetrics`: ascent, descent, x-height, cap height); `IDWriteTextAnalyzer1::GetBaseline` (hanging, mathematical, ideographic from the font's BASE table) | |
| Colour and emoji fonts | `TranslateColorGlyphRun`, colour glyph drawing | Tier 2. |
| `<image>` | WIC decoding (PNG, JPEG, GIF, BMP, TIFF, WebP and installed codecs) | Data URIs built in; external files only through the host's resolver. |
| PNG output (CLI, tests) | WIC encoder | |
| XML | XmlLite (`IXmlReader`) | Pull parser; `XmlReaderProperty_MaxEntityExpansion`, DTD prohibit/parse. |
| CSS, the SVG model, theming | — | Ours. |

## 6. API sketch

Illustrative, not binding:

```zig
const svg = @import("svg");

// Host-owned context: DirectWrite factory, font fallback, font cache, generic-family table.
var ctx = try svg.Context.init(gpa, .{ .dwrite = dwrite_factory });
defer ctx.deinit();

// Parse once; re-theme and rebuild as often as needed.
var diags: svg.Diagnostics = .init(gpa);
defer diags.deinit();
var doc = try svg.Document.parse(gpa, bytes, .{ .limits = .{}, .diagnostics = &diags });
defer doc.deinit();

const size = doc.intrinsicSize(); // CSS px from width/height, else the viewBox, else 300 x 150

const theme: svg.Theme = .{
    .color_scheme = .dark,                    // light-dark(), prefers-color-scheme, color-scheme
    .current_color = .rgb(0xd0, 0xd7, 0xde),  // initial `color`, so currentColor matches the text
    .variables = &.{.{ "accent", "#4493f8" }}, // optional host custom properties
};

// Build the drawing for a viewport (in CSS px; scale is applied when drawing).
var drawing = try doc.build(gpa, &ctx, .{ .theme = theme, .viewport = size, .diagnostics = &diags });
defer drawing.deinit();

// Draw: any ID2D1DeviceContext, any transform (zoom, DPI, position).
try drawing.draw(device_context, transform);

// Or straight to pixels (WARP), for tests and the CLI.
var pixmap = try svg.renderToPixels(gpa, &ctx, &doc, .{ .theme = theme, .width = 960, .height = 600 });
defer pixmap.deinit(gpa);
```

Requirements on the API:

- Parse, build and draw are separate. A `Document` can be built many times (sizes, themes); a `Drawing` can be
  drawn many times, at any transform, without rebuilding.
- Device-dependent resources (brushes, bitmaps, effects, command lists) are recreated after
  `D2DERR_RECREATE_TARGET` without rebuilding the `Drawing`.
- Parse and build can run on a worker thread; drawing happens on the thread that owns the device context.
- Building can be cancelled (a flag checked between elements).
- A small CLI (`svg render in.svg out.png --width 800 --dark`) for tests and debugging.

## 7. Feature scope

Tiers: **1** = first usable version (enough to replace lunasvg for mdview), **2** = soon after, **3** = later,
**—** = non-goal. With Windows doing the drawing, filters and blend modes are cheap, so they move up.

### Structure and document

| Feature | Tier |
|---|---|
| `svg` (nested too), `g`, `defs`, `use` (`href` and `xlink:href`), `symbol`, `switch` | 1 |
| `viewBox`, `preserveAspectRatio`, `width`/`height` with units, missing sizes | 1 |
| `title`, `desc`, `metadata` (not rendered; title/desc exposed as accessibility text) | 1 |
| `transform` attribute; CSS `transform` property and `transform-origin` | 1 / 2 |
| `display`, `visibility`, `overflow` and clipping of nested viewports | 1 |
| `a` (drawn as a group; `href` exposed in the drawing for hosts that want clickable SVG) | 1 / 3 |
| `image` with data URIs (WIC); external files via the resolver; SVG in `image` | 1 / 2 / 3 |
| `foreignObject` | — (fallback content in `switch` is rendered) |
| Scripting, events, SMIL, CSS animations/transitions | — (static state) |
| SVG fonts, `cursor`, `view` | — |

### Shapes and painting

| Feature | Tier |
|---|---|
| `path` (full grammar, error recovery per spec), `rect` (`rx`/`ry`), `circle`, `ellipse`, `line`, `polyline`, `polygon` | 1 |
| `fill`, `stroke`, opacities, `fill-rule`, `stroke-width`, caps, joins, miter limit, dashes | 1 |
| `paint-order` | 1 |
| Colours: names, hex (3/4/6/8 digits), `rgb()`/`rgba()`/`hsl()`/`hsla()` (comma and space syntax), `transparent`, `currentColor`, `none` | 1 |
| `light-dark()`, `color-scheme` | 1 |
| `hwb()`, `color-mix()`, `oklab()`/`oklch()` | 3 |
| `linearGradient`, `radialGradient`, units, transforms, spread, `href` inheritance | 1 |
| `pattern` | 2 |
| `marker` (`orient` auto / auto-start-reverse, `markerUnits`, `refX/Y`, `viewBox`) | 1 |
| `opacity`, `clipPath`, `mask` (luminance and alpha, `mask-type`) | 1 |
| `vector-effect: non-scaling-stroke` | 1 |
| `mix-blend-mode`, `isolation` | 2 |
| `shape-rendering: crispEdges` (aliased), `image-rendering` | 2 |
| Filters: the common set (blur, offset, flood, composite, merge, blend, colour matrix, drop shadow) | 2 |
| Filters: the rest (lighting, turbulence, morphology, convolve, displacement, component transfer, image, tile); CSS filter functions | 2 / 3 |
| Mesh gradients, `hatch` | — |

### Text

| Feature | Tier |
|---|---|
| `text`, `tspan`; `x`/`y`/`dx`/`dy`/`rotate` lists; `text-anchor`; `white-space` / `xml:space` | 1 |
| `font-family` lists with per-character fallback (DirectWrite) | 1 |
| `font-size` (all units, keywords), `font-weight`, `font-style`, `font` shorthand | 1 |
| `dominant-baseline`, `alignment-baseline`, `baseline-shift` (`sub`, `super`, lengths) | 1 |
| `letter-spacing`, `word-spacing`, kerning, ligatures (DirectWrite shaping) | 1 |
| Bidirectional text, complex scripts (DirectWrite) | 2 |
| `textLength` / `lengthAdjust`, `text-decoration` | 2 |
| `textPath` | 2 |
| Colour and emoji fonts | 2 |
| Vertical `writing-mode`, `text-orientation` | 3 |
| SVG 2 wrapping text (`inline-size`, `shape-inside`) | 3 |

### CSS

| Feature | Tier |
|---|---|
| `<style>` (with or without CDATA), `style` attribute, presentation attributes, precedence, `!important` | 1 |
| Selectors: type, `.class`, `#id`, `*`, attribute (`[a]`, `=`, `~=`, `^=`, `$=`, `*=`), descendant, child, lists; specificity | 1 |
| `:first-child`, `:last-child`, `:nth-child()`, `:not()`, `+`, `~` | 2 |
| `@media (prefers-color-scheme: …)`, `and`, width/height queries against the viewport | 1 |
| Custom properties and `var()` with fallbacks; host variables | 1 |
| `calc()` in lengths | 2 |
| `@import`, `@font-face` | — (or via the resolver at tier 3) |

## 8. Theming

The motivating feature, specified carefully.

- The host passes `Theme.color_scheme` (`.light` or `.dark`), and optionally the initial `color` and custom
  properties.
- **`@media (prefers-color-scheme: …)`** matches the host's scheme.
- **`color-scheme`** (CSS Color Adjust) is a property on any element, inherited. An element's *used* scheme
  follows the spec: dark if its `color-scheme` allows dark and the host prefers dark; light for `normal` (the
  initial value).
- **`light-dark(a, b)`** (CSS Color 5) resolves from the element's used scheme, anywhere a colour is valid:
  `fill`, `stroke`, `stop-color`, `flood-color`, `lighting-color`, `color`, custom properties.
- **`currentColor`** resolves to `color`, whose initial value is the host's `current_color` (default black).
- **Host variables**: mdview passes the custom properties from the document's stylesheets (`:root { --accent:
  … }`) so diagrams can use `var(--accent, #145da0)` and follow the document's palette.
- Re-theming re-runs style and build, not parse; mdview does it when the Windows theme changes.

Per spec (and in browsers), `light-dark()` in an SVG without `color-scheme: light dark` picks the light value.
Diagrams that should follow dark mode declare it once, on the root:

```svg
<svg ... style="color-scheme: light dark">
  <rect width="100%" height="100%" fill="light-dark(white, #0d1117)"/>
  <text fill="light-dark(#172b4d, #d0d7de)" stroke="light-dark(white, #0d1117)" paint-order="stroke">…</text>
```

## 9. Text in detail

- Text is shaped by DirectWrite and positioned by our code following SVG's text layout rules (SVG 2 §11):
  characters → addressable characters, per-character x/y/dx/dy/rotate, chunks, `text-anchor` per chunk,
  baseline alignment. `IDWriteTextLayout` is not used: SVG text isn't paragraph layout.
- Fallback: walk the `font-family` list for the first family that exists; within the text, per-character
  fallback through `IDWriteFontFallback::MapCharacters` (the system fallback, plus a host-supplied list first if
  wanted). This shows the subscript digits without a hard-coded font list, and **each substitution is a
  diagnostic** (`'Arial' has no ₁ (U+2081); drawn with Segoe UI`), so the source can be fixed. A family that
  isn't installed at all is reported too.
- Glyph runs keep the font face, size, glyph indices, advances and offsets, so drawing is a plain
  `DrawGlyphRun`, with grayscale anti-aliasing (`D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE`: ClearType is wrong for
  transformed or composited text).
- Outlines (`GetGlyphRunOutline`) are used for stroked text, gradient or pattern-filled text if needed, text in
  `clipPath`, and `paint-order` stroke-under-fill.
- Unicode mathematical alphanumerics (𝑥, 𝑦) and other astral-plane characters work (UTF-16 surrogates handled
  throughout); the owner's diagrams use them.

## 10. Robustness and limits

Input is untrusted (files from the web, email, anywhere).

- Never panic, loop forever, or read out of bounds on any input. Fuzz the Zig parsers (CSS, path data,
  transforms, lengths, colours) and the whole pipeline on a WARP device.
- Configurable `Limits` with safe defaults: input size, element count, nesting depth, `<use>` expansion count
  (billion-laughs chains), XML entity expansion (also set on XmlLite), path command count, filter region and
  bitmap sizes, gradient stops, CSS rule count, text length.
- Reference cycles (`use`, `pattern`, `marker`, `clipPath`, `mask`, `filter`, gradient `href`) detected and
  broken per spec (the element renders nothing).
- Direct2D failures (out of video memory, lost device) are errors the host can recover from, never crashes.
- No file or network access except through the host's resolver.

## 11. Performance and size budgets

On the dev machine, ReleaseSmall, against a corpus of real diagrams (the textbook figures, mdview's samples):

- Parse + style + build of a typical 20–60 KB diagram: **under 3 ms** (text shaping included).
- Drawing it at paint time: **under 2 ms** per frame from a recorded command list at 1900 × 1050.
- `intrinsicSize()`: **well under 1 ms**, without styling.
- Memory: a parsed document under ~10× its file size.
- Code size added to mdview.exe: **a fraction of lunasvg + plutovg + stb_truetype**. Measure that baseline before
  starting (mdview built with SVG support removed) and track the library's size as it grows. Most of the
  rasterizer, stroker and font code simply doesn't exist here.
- No work at load time beyond what's needed: fonts resolved on first text.

## 12. Testing and the reference workflow

Correctness is judged against browsers; the project owner is the final arbiter.

### Corpus

1. **resvg's test suite**: about 1,500 small SVGs, each testing one feature, with reference PNGs (check the
   licence before vendoring; otherwise fetch at test time).
2. **W3C SVG 1.1 (Second Edition) test suite**, the static subset.
3. **Our own corpus**: the textbook diagrams, mdview's samples, and exports from Inkscape, draw.io,
   matplotlib, Graphviz and Mermaid.
4. **Theme tests**: each file rendered light and dark.
5. **Unit tests** per stage, without Direct2D: XML edge cases, CSS cascade and specificity, `var()`,
   `light-dark()`, path grammar and error recovery, transforms, units, text chunking and positioning, `use`
   expansion, the `Drawing` produced for small inputs.

### Rendering for tests

- Render through the real draw stage onto a **WARP** device (or the D2D software rasterizer) into a bitmap, so
  results don't depend on the GPU or driver. Pin the font set used in tests (system fonts, listed) so results
  are repeatable on this machine.
- References: Chrome (headless screenshot), Firefox, resvg. Where they disagree, that's flagged, not
  auto-resolved.
- Comparison: per-pixel difference with an anti-aliasing tolerance (pixels differing beyond a threshold, plus a
  perceptual metric), producing a difference image. Exact matches aren't expected: Direct2D's anti-aliasing and
  DirectWrite's glyph rendering differ slightly from browsers'.

### Approval

- A test runner renders the corpus and writes a **review page** (HTML, viewable in a browser): for each
  failing or new test, our render, the references side by side, the difference image, and the diagnostics.
- The owner marks each one: **correct** (our output becomes the approved baseline), **wrong** (stays failing,
  with a note), or **reference wrong** (the browser is the one that's off).
- Approved baselines are committed. From then on the suite is a regression test: any change against an approved
  baseline fails until re-approved.
- `zig build test` runs the unit tests and the approved-baseline regression; capturing browser references is a
  separate, explicit step.

## 13. Replacing lunasvg in mdview

mdview keeps lunasvg until the new library is ready. Integration:

- `intrinsicSize()` replaces `svgSize` in `src/images.zig`.
- SVG images stop being bitmaps: parse + build on the image worker thread (as decoding is now), then draw the
  `Drawing` in the paint pass, like formulas. Zoom and DPI changes no longer re-render anything.
- A command list per visible SVG (released with the item when it leaves the live set, like layouts), with a
  cached-bitmap fallback for files over a complexity threshold.
- `Theme` from mdview's theme (scheme, text colour); rebuild on theme change.
- The shared `svg.Context` uses mdview's existing DirectWrite factory, so SVG text uses the same fonts and
  fallback as the rest of mdview.
- `<image>` decoding through mdview's WIC code.

**Switch-over criteria:**

1. Every SVG in the owner's real corpus renders at least as well as with lunasvg, approved on the review page.
2. Budgets in §11 met; mdview.exe gets smaller.
3. Then: delete `third_party/lunasvg` and `cpp/svg_shim.cpp`, remove the C++ flags from `build.zig`, add the
   library as a `build.zig.zon` dependency. mdview then has no C++ left except MicroTeX.

## 14. Milestones

1. **Skeleton**: repo, build, COM bindings for the needed interfaces, WARP pixel output, CLI, test runner and
   review page, corpus collected, browser references captured. The workflow comes first, so every later step is
   measured.
2. **Paths and paint**: XmlLite input, element arrays, path grammar, shapes, transforms, solid fills and strokes,
   dashes, the `Drawing` and its Direct2D player.
3. **CSS and theming**: cascade, selectors, `var()`, `light-dark()`, `color-scheme`, media queries.
4. **Text**: DirectWrite shaping and fallback, SVG positioning, baselines, anchors, `paint-order` via outlines.
5. **Servers and groups**: gradients, markers, `use`/`symbol`, opacity layers, clip paths, masks, images.
   → Tier 1 complete: try it in mdview behind a switch on the owner's corpus.
6. **Tier 2**: patterns, filters via effects, blend modes, `textPath`, colour fonts, `calc()`.
7. **Replace lunasvg in mdview** (§13).
8. Tier 3 as needed, driven by files that actually show up.

## 15. Open questions

1. **`color-scheme: normal`**: follow the spec (light) only, or offer a host option to treat it as "follow the
   host" for SVGs we can't edit? Given the source-first principle, probably spec only: the fix is one
   `color-scheme` declaration in the SVG.
2. **Command list vs cached bitmap** in mdview: which by default, and where the complexity threshold sits.
   Needs measuring on real files.
3. **Minimum Windows 10 version**: some interfaces need a given update (for example newer DirectWrite and
   Direct2D interface versions). Fix a minimum build (1809? 21H2?) and check each interface against it.
4. **Licence** for the new project (MIT matches mdview's dependencies).
5. **Zig version**: 0.17.x like mdview, moving together.

Decided: the SVG and math libraries share one repository, qwire, each usable on its own; see
[graphics-repository.md](graphics-repository.md) for the modules, layout and shared tooling.
