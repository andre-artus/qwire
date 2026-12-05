# qwire principles: spec first, diagnostics, installed fonts, shared foundations

`qwire` is a Windows-native graphics and typesetting repository providing static-SVG rendering (`svg`),
LaTeX-subset math typesetting (`math`), and their shared foundations (`win`, `diag`, `css`, `font`, `draw`).
This page states the design principles that govern `qwire` itself.

## 1. Pure Zig, Windows system DLLs only

- **No `libc`, no C/C++ dependencies, no vendored rasterizers or font blobs.** `qwire` builds directly on
  Zig's standard library and hand-written bindings to Windows 10 1809+ system DLLs (Direct2D 1.1, Direct3D 11
  WARP, DirectWrite, WIC, XmlLite).
- **Use the platform's own GPU/shaping engines:** Direct2D handles paths, gradients, filters, blending, and
  compositing; DirectWrite handles OpenType shaping, bidi, vertical text, and font discovery; `qwire` owns
  parsing, CSS cascade, SVG semantics, and TeX/OpenType `MATH` layout.

## 2. Spec first; never silently fake or drop

- **Target the specification, not a single viewer's quirks.** For SVG, follow SVG 2 / Filter Effects 1 / CSS
  specifications (using resvg, Edge, and Firefox renderings as evidence, not blind targets). For math, follow
  TeX and OpenType `MATH` table layout semantics (comparing against LuaLaTeX `unicode-math` and KaTeX).
- **Fall back to draw something, and always report it.** Every unsupported element, unknown LaTeX command,
  ignored CSS property, approximation, or font/glyph substitution is recorded in `qdiag.Diagnostics` with its
  kind, source location, cause, and fallback taken. Host applications (such as `mdview`, and `vecta` through lattice's `SvgView`) decide how to surface
  those diagnostics to the user.
- **No guessing at intent:** unknown commands or unimplemented features are reported rather than silently
  approximated.

## 3. Installed fonts only

- `qwire` never embeds font files in binaries. Fonts come from Windows (system or per-user installed via
  DirectWrite) or font files explicitly supplied by the host (`Context.Options.font_files`).
- Missing requested fonts and per-character glyph fallbacks are explicitly reported as diagnostics.
- Font recommendations and symbol coverage are tracked in [fonts.md](fonts.md).

## 4. Separate parse, build, and draw

- **Parse** produces an immutable document (`svg.Document`, math AST/macros).
- **Build** resolves CSS/theme/metrics into a plain-data `draw.Drawing` command list. Re-theming, changing
  `:root` host variables, or changing sizes rebuilds without re-parsing.
- **Draw** replays `draw.Drawing` onto any `ID2D1DeviceContext` at any transform/zoom, caching
  device-independent Direct2D resources and avoiding redundant state switches on the hot paint path.
- **Explicit ownership:** every library type (`Context`, `Document`, `Drawing`, `Formula`, `Macros`,
  `Diagnostics`) owns its allocations cleanly via the caller's allocator and frees them in `deinit()`.

## 5. Shared foundations, composable modules

- `css` is a single CSS tokenizer/parser/cascade module shared by `svg`, `math`, and host apps (such as
  `mdview`'s document stylesheets), including `light-dark()`, `@media (prefers-color-scheme)`, and `:root`
  custom properties (`var()`).
- `draw`, `font`, `diag`, and `win` are shared cleanly between `svg` and `math`, and each library module is
  usable independently.

## 6. Visual verification and regression discipline

- Both `svg` (`qwire`) and `math` (`qwire-math`) maintain side-by-side HTML review tools against external
  reference engines (Edge, Firefox, resvg, LuaLaTeX, KaTeX).
- Approved pixel baselines are committed and checked automatically by `zig build test` (`run --check`) so
  optimizations and refactors never silently regress visual output.
