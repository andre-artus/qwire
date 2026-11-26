# qwire: one repository for the SVG and math libraries

The SVG renderer ([svg-library-requirements.md](svg-library-requirements.md)) and the math typesetter
([math-library-requirements.md](math-library-requirements.md)) live in one repository, **qwire** (a misspelt *quire*: a gathering of manuscript pages), because most of their
foundations are the same. Each is still usable on its own: an app can depend on just the SVG module, just the
math module, or both, and gets only what that module needs.

Start the new project from this page plus the two requirements documents, [principles.md](principles.md) and
[fonts.md](fonts.md).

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

`build.zig` exposes `svg` and `math` as named modules (and `css`, `draw`, `diag` for hosts that want them, as
mdview will for document styling). An app adds the repository as a `build.zig.zon` dependency and imports what it
uses:

```zig
const qwire = b.dependency("qwire", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("svg", qwire.module("svg"));
exe.root_module.addImport("math", qwire.module("math"));
```

Zig compiles only what's referenced, so an app using only `math` doesn't carry the SVG code.

## Shared tooling

| Tool | What |
|---|---|
| `zig build test` | Unit tests of every module, plus the approved-baseline regression for both libraries. |
| CLI | `qwire svg in.svg out.png --width 800 --dark` and `qwire math "\frac{a}{b}" out.png --font "Cambria Math"`, for debugging and the test runner. |
| Reference capture | A separate explicit step: Chrome (headless) for SVG and for KaTeX/MathJax maths, resvg, XeLaTeX/LuaLaTeX if installed. |
| Review page | One HTML page per run for both libraries: our render, the references, the difference, the diagnostics; the owner marks correct / wrong / reference wrong; approved images become baselines. |
| Fuzzing | Targets for the CSS parser, SVG attribute parsers, path data, the math lexer and parser. |

## Repository layout

```
build.zig, build.zig.zon, README.md, LICENSE
src/
  win/        bindings
  diag.zig
  css/        tokenizer, parser, selectors, cascade, values
  font/       DirectWrite access, fallback, MATH table
  draw/       Drawing data, Direct2D player, WARP pixels
  svg/        model, parser, styling, building
  math/       lexer, macros, parser, layout, building
tools/
  cli.zig     the command-line tool
  runner.zig  test runner and review-page generator
tests/
  svg/        corpus (resvg suite, W3C subset, own files), approved baselines, references
  math/       corpus, approved baselines, references
docs/         the requirements documents, principles, fonts
```

## Milestones (both libraries)

1. **Shared skeleton**: repository, `win` bindings for a first set of interfaces, `diag`, `draw` with WARP
   output, CLI, test runner and review page. The workflow comes first, so everything after is measured.
2. **`css`**: needed by `svg` early, and by mdview's styling.
3. **SVG first** (decided): paths and paint → text → servers and groups → tier 1 → into mdview, replacing
   lunasvg.
4. **Math**: own TeX + OpenType `MATH` layout engine (RichEdit/LineServices deferred as a separate endeavour);
   MATH table and glyph assembly → lexer, macros, parser, layout → tier 1 + tier 2, tested with the separate
   `qwire-math` testbed CLI against LuaLaTeX and KaTeX → into mdview, replacing MicroTeX.
5. mdview uses `css` for project stylesheets once it's in place.

## Open questions

1. **Licence**: MIT, like mdview's dependencies.

Decided: the repository is **qwire**, its modules keep plain names (`svg`, `math`, `css`, ...); SVG first.
