# qwire: one repository for the SVG and math libraries

The SVG renderer ([svg-library-requirements.md](svg-library-requirements.md)) and the math typesetter
([math-library-requirements.md](math-library-requirements.md)) live in one repository, **qwire** (a misspelt *quire*: a gathering of manuscript pages), because most of their
foundations are the same. Each is still usable on its own: an app can depend on just the SVG module, just the
math module, or both, and gets only what that module needs.

See [principles.md](principles.md) and [fonts.md](fonts.md) for design principles and font coverage, and
[../README.md](../README.md) for build commands, current coverage, and test workflows.

## Modules

```
            ┌────────┐   ┌────────┐
            │  svg   │   │  math  │          the two libraries apps use
            └─┬──┬───┘   └──┬──┬──┘
              │  │          │  │
     ┌────────┘  └────┐ ┌───┘  └──────┐
     ▼                ▼ ▼             ▼
 ┌───────┐        ┌────────┐     ┌────────┐
 │  css  │        │  draw  │     │  font  │
 └───┬───┘        └───┬────┘     └───┬────┘
     │                │              │
     ▼                ▼              ▼
 ┌──────────────────────────────────────────┐
 │  diag (diagnostics)  ·  win (bindings)   │
 └──────────────────────────────────────────┘
```

| Module | Contents | Used by | Windows? |
|---|---|---|---|
| `win` | Hand-written COM and Win32 bindings: Direct2D (device context, geometries, stroke styles, brushes, layers, effects, command lists), DirectWrite (fonts, fallback, text analyzer, glyph runs, font tables), WIC, XmlLite. Only what's used. | everything below | yes |
| `diag` | `Diagnostics`: a list of problems with kind, message, source span, and the fallback taken. Formatting for display. | all | no |
| `css` | CSS tokenizer and parser, selectors and specificity, the cascade, values (lengths, colours incl. `light-dark()`, custom properties and `var()`), `@media`. Parameterised by the host's set of properties, so SVG, math and mdview's document styling each declare theirs. | `svg`, `math`, mdview | no |
| `font` | Font access through DirectWrite: family lookup, per-character fallback with reporting, glyph metrics, raw table access, the OpenType MATH table reader. | `svg` (text), `math` | yes |
| `draw` | The `Drawing`: plain data (paths, paints, glyph runs, rules, groups, effects), and its player onto an `ID2D1DeviceContext`, with caching and device-loss recovery. WARP rendering to pixels for tests and CLIs. | `svg`, `math` | player only |
| `svg` | XML input (XmlLite), the SVG model, style resolution through `css`, building a `Drawing`. | apps | through `win` |
| `math` | LaTeX-subset lexer, macros, parser, TeX layout with OpenType MATH constants, building a `Drawing`. | apps | through `font` |

The pure-Zig parts (`diag`, `css`, the `Drawing` data, the SVG model, the math parser and layout) are testable
without Direct2D, and stay free of Windows types so they could move elsewhere one day.

### Build

`build.zig` exposes `svg` and `math` as named modules (plus `css`, `draw`, `font`, `diag`, and `win` for hosts
that want them, as `mdview` uses `css` for document stylesheets). An app adds the repository as a `build.zig.zon`
dependency and imports what it uses:

```zig
const qwire = b.dependency("qwire", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("svg", qwire.module("svg"));
exe.root_module.addImport("math", qwire.module("math"));
```

Zig compiles only what's referenced, so an app using only `math` doesn't carry the SVG code.

## Shared tooling

| Tool | What |
|---|---|
| `zig build test` | Unit tests of every module (`zig build unit`), plus the approved-baseline regression for both `svg` and `math`. |
| CLIs | `qwire` (`zig build run -- svg in.svg out.png --width 800 --dark`) for SVG, and `qwire-math` (`zig build run-math -- render "\frac{a}{b}" out.png --font "Cambria Math"`) for math debugging and testing. |
| Reference capture | A separate explicit step: headless Edge, Firefox, and `resvg` for SVG; LuaLaTeX (`unicode-math`), XeLaTeX, Edge native MathML Core, and KaTeX for math. |
| Review pages | HTML review pages per run (`qwire run` and `qwire-math run`): our render, references, pixel diff, and diagnostics; the owner marks correct / wrong / reference wrong and approves via `approve decisions.json` to commit baselines. |

## Repository layout

```
build.zig, build.zig.zon, README.md, LICENSE
src/
  win/        hand-written Win32/COM bindings (Direct2D, Direct3D WARP, DirectWrite, WIC, XmlLite)
  diag.zig    structured diagnostics
  css/        tokenizer, parser, selectors, cascade, media queries, values
  font/       DirectWrite access, fallback, OpenType MATH table
  draw/       Drawing data, geometry/filters, Direct2D player, WARP pixel output
  svg/        model, XML parser, attributes, styling, text, filters, building
  math/       lexer, macros, parser, symbols, colors, layout, flattening
tools/
  cli.zig         qwire SVG CLI
  runner.zig      SVG test runner and review-page generator
  math_cli.zig    qwire-math CLI
  math_runner.zig math test runner and review-page generator
  compare.zig     per-pixel / diff image comparison
  resolver.zig    local file resolver for tests and CLI
tests/
  local.json            machine-local tool/suite paths (untracked)
  resvg-references.txt  per-test reference spec overrides
  svg/                  own corpus, approved baselines, references
  math/                 own corpus, approved baselines, references
docs/                   architecture, requirements, principles, fonts
```

## Milestones (both libraries)

1. **Shared skeleton** *(done)*: repository, `win` bindings, `diag`, `draw` with WARP output, CLI, test runner,
   and review page.
2. **`css`** *(done)*: shared CSS tokenizer/parser/cascade used by `svg` and `mdview`'s document styling.
3. **SVG** *(done, tiers 1–2)*: paths and paint → text → servers, groups, filters, blend modes, `textPath`,
   colour fonts → integrated into `mdview`, replacing `lunasvg`.
4. **Math** *(done, tiers 1–2)*: own TeX + OpenType `MATH` layout engine (RichEdit/LineServices deferred as a
   separate endeavour); MATH table and glyph assembly → lexer, macros, parser, layout → tested with `qwire-math`
   against LuaLaTeX, XeLaTeX, Edge MathML, and KaTeX → integrated into `mdview`, replacing `MicroTeX`.
5. **`mdview` document styling** *(done)*: `mdview` uses `qwire`'s `css` module for `mdview.css`, front-matter
   stylesheets, theming, and `:root` variables forwarded to SVG diagrams.

## Decisions

- **Repository & modules:** named **qwire** with plain module names (`svg`, `math`, `css`, `draw`, `font`,
  `diag`, `win`).
- **Build order:** SVG first, then math (both complete through Tier 2 and integrated in `mdview`).
- **Licence:** MIT (committed in [../LICENSE](../LICENSE)).
