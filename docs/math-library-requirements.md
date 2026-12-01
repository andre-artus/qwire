# A Zig math typesetter on DirectWrite: requirements

> **Status:** Tiers 1–2 (plus `CD` commutative diagrams) implemented and integrated into `mdview` (replacing
> `MicroTeX`). See [../README.md](../README.md) for build and test commands.

A formula typesetter for Windows 10 (1809+) and later, written in pure Zig (zero `libc`): LaTeX math notation in,
Direct2D `Drawing` out, using the OpenType `MATH` fonts installed in Windows (or private font files supplied by the
host). It lives in the same repository as the SVG library
([svg-library-requirements.md](svg-library-requirements.md)) and shares its principles, test workflow and
foundation modules ([graphics-repository.md](graphics-repository.md)), while remaining usable on its own.

The typesetter is the `math` module of the **qwire** repository.

## 1. Why

`mdview` originally typeset `$...$`, `$$...$$` and ```` ```math ```` with vendored `MicroTeX` (C++) through a shim,
compiling its drawing commands into cached Direct2D geometries. It worked, with costs:

- **An embedded font.** MicroTeX needed its own `.clm2` font format, so Latin Modern Math was compiled into
  `mdview.exe`: 1.3 MB of a ~3 MB program. It couldn't use installed fonts, so formulas couldn't match the
  document's choice (Cambria Math, STIX Two Math...).
- **C++.** MicroTeX and `libc++` were most of the rest of the binary's C++ weight and its build time.
- **Quirks we couldn't fix without patching it:** `\color` ignored outside arrays, only `#RRGGBB` colours, `\lim`
  putting its limits beside instead of below.
- **Silent behaviour.** Some unsupported input was dropped or approximated without saying so, which went against
  the principle of showing problems ([principles.md](principles.md)).

## 2. The notation: keep LaTeX math

The question was whether to replace LaTeX as the way equations are written. The candidates:

| Notation | For | Against |
|---|---|---|
| **LaTeX math** (subset) | What every Markdown tool uses: GitHub, Obsidian, Pandoc, VS Code, Typora, Jupyter. Pandoc turns it into Word equations and PDF. Your documents are already written in it. Huge body of examples and habits. | Not a formal grammar; the macro language is unbounded; we must define the subset. |
| Typst math | Clean, readable, designed recently and well specified (`frac(a, b)`, `x^2`, `sum_(i=1)^n`). | Nothing else in the Markdown world renders it. Documents would only work in mdview and Typst. |
| AsciiMath | Easy to type (`sum_(i=1)^n i^3=((n(n+1))/2)^2`). | Ambiguous, small, weak for serious maths; little tool support beyond MathJax. |
| UnicodeMath | Microsoft's linear format; what Word's equation editor accepts; readable as plain text (`(a+b)/c`). | Little support outside Office; unfamiliar. |
| MathML | The W3C standard; precise. | Verbose; written by tools, not people. Good as an *output* or interchange format. |

**Recommendation: keep LaTeX math notation**, as a defined subset. Changing notation would cost the
portability of every document (GitHub, Obsidian and Pandoc would stop rendering them) for a nicer syntax only
mdview reads. What changes is the renderer, and how strict it is:

- The supported subset is **written down** (a reference list of commands and environments, modelled on KaTeX's
  "supported functions" list, which is what most Markdown renderers implement).
- Anything outside it is **shown as source in red, with a warning naming the command** (`\foo` is not
  supported), never guessed at.
- Unicode input inside math works (`α`, `≤`, `ℝ` typed directly).

## 3. Windows options first

As with SVG: what can Windows do for us?

- **Windows' RichEdit math (LineServices).** Office's equation engine lives in LineServices, which RichEdit uses.
  Microsoft's Math in Office blog says many of the math options work in the Windows RichEdit (`msftedit.dll`),
  not only Office's; input is UnicodeMath or MathML (LaTeX input exists in RichEdit 9, at least in Office's
  build). It's unclear how much of this is available on a Windows machine without Office, and how controllable
  it is (fonts, colours, drawing into Direct2D through `ITextServices2::TxDrawD2D`).
  → **Deferred as a separate endeavour**: we skip the RichEdit spike here and go straight to our own TeX +
  OpenType `MATH` layout engine so `math` produces plain `Drawing` data like `svg`, stays independent of
  Office/RichEdit quirks, and gives exact diagnostics. Evaluating RichEdit/LineServices can happen separately
  later if desired.
- **Our own layout engine** (implemented in this module): Windows still provides font access and glyph drawing
  (DirectWrite, including the raw `MATH` table via `IDWriteFontFace::TryGetFontTable`), drawing (Direct2D), and
  font fallback.

## 4. Goals (own engine)

1. **Typeset the maths in real documents** (school and university level: algebra, calculus, geometry, linear
   algebra, probability) as well as LaTeX does, judged by the owner.
2. **Installed fonts only.** Any font with an OpenType MATH table: Cambria Math (always present), Latin Modern
   Math, STIX Two Math, and others ([fonts.md](fonts.md)).
3. **Explicit about problems.** Every unsupported command, missing glyph or font substitution produces a
   diagnostic that mdview shows.
4. **Themed.** Formulas take the text colour; named colours can follow light and dark.
5. **Fast and small**: no waiting on a page of formulas; much smaller than MicroTeX + libc++ + the font.
6. **Idiomatic Zig, safe on untrusted input**, as in the SVG library's §3 and §10.

Non-goals: text-mode LaTeX (documents, `\section`, paragraphs: that's Markdown's job), TikZ, packages beyond
the defined subset, editing.

## 5. Architecture

```
source ──lex/expand──▶ tokens ──parse──▶ math list ──layout──▶ box tree ──flatten──▶ Drawing ──draw──▶ Direct2D
         macros from                     (atoms, fractions,   (TeX rules with        (glyph runs,   (shared with
         the preamble                    scripts, radicals,   OpenType MATH          rules, colours) the SVG library)
                                         delimiters, arrays)  constants)
```

| Stage | What it does |
|---|---|
| **Lex / expand** | Tokens; user macros (`\newcommand` with arguments and an optional default, `\renewcommand`, simple `\def`, `\DeclareMathOperator`) from the document's preamble (§9), with expansion limits. No TeX programming (`\if`, `\expandafter`, catcodes). |
| **Parse** | The LaTeX math grammar into a math list: atoms with TeX's classes (ord, op, bin, rel, open, close, punct, inner), groups, `^`/`_`, `\frac`, `\sqrt`, `\left…\right`, accents, environments. Errors keep a source span for the diagnostic. |
| **Layout** | TeX's math layout algorithm (TeXbook Appendix G) with the font's OpenType MATH constants in place of TeX's font parameters, as XeTeX, LuaTeX, MathJax and Typst do: styles (display, text, script, scriptscript; cramped), inter-atom spacing, script positioning with cut-ins (`MathKernInfo`), italic correction, fractions, radicals with degree, limits, stretchy glyphs (size variants and glyph assembly for delimiters, radicals, arrows, braces, accents), `ssty` script-size alternates. |
| **Flatten** | The box tree to a `Drawing`: positioned glyph runs, filled rectangles (rules), colours, plus width, ascent, descent and baseline for the host. |
| **Draw** | The same Direct2D player as the SVG library (shared module): glyph runs via `DrawGlyphRun`, rules as rectangles. |

Fonts: the MATH table (constants, glyph info, variants) is parsed in Zig from the bytes DirectWrite returns;
glyph metrics and drawing go through DirectWrite. Characters missing from the math font use DirectWrite's
fallback, with a diagnostic.

## 6. Public API

```zig
const math = @import("math");

var ctx = try math.Context.init(gpa, .{ .dwrite = dwrite_factory });  // fonts, caches; host-owned
defer ctx.deinit();

var diags: math.Diagnostics = .init(gpa);
defer diags.deinit();
var macros = try math.Macros.parse(gpa, preamble_source, &diags);      // from the document's front matter
defer macros.deinit();

var formula = try math.typeset(gpa, &ctx, source, .{
    .style = .display,                      // or .text for inline
    .font = "Cambria Math",                 // missing → fallback + diagnostic
    .size = 16,                             // DIPs
    .color = text_color,                    // default foreground colour
    .macros = &macros,
    .diagnostics = &diags,
});
defer formula.deinit();
// formula.width / .ascent / .descent: for mdview's DirectWrite inline objects and display layout
try formula.drawing.draw(device_context, transform);
```

## 7. Feature scope

**1** = first usable version (replaces MicroTeX for real documents), **2** = soon after, **3** = later.

| Feature | Tier | Status |
|---|---|---|
| Letters, digits, Greek (`\alpha` … `\Omega`, `\varepsilon`, `\varphi`...), Unicode input | 1 | Done |
| Symbols: relations, binary operators, arrows, set and logic symbols, `\infty`, `\partial`, `\nabla`, `\ell`, dots (`\ldots`, `\cdots`, `\vdots`, `\ddots`) | 1 | Done |
| `^`, `_`, primes (`'`, `''`), `\frac`, `\dfrac`, `\tfrac`, `\binom`, `\sqrt`, `\sqrt[n]` | 1 | Done |
| Large operators with limits: `\sum`, `\prod`, `\int` (and `\iint`, `\oint`...), `\lim`, `\max`, `\min`, `\sup`, `\inf`, `\limits` / `\nolimits` | 1 | Done |
| Functions: `\sin` … `\log`, `\exp`, `\det`, `\gcd`, `\operatorname{}`, `\DeclareMathOperator` | 1 | Done |
| Delimiters: `\left`/`\right`/`\middle`, `\big`…`\Bigg`, all standard delimiters, `\lvert`, `\langle`... | 1 | Done |
| Accents: `\hat`, `\bar`, `\vec`, `\dot`, `\ddot`, `\tilde`, `\widehat`, `\widetilde`, `\overline`, `\underline`, `\overrightarrow` | 1 | Done |
| `\overbrace`, `\underbrace` (with labels), `\overset`, `\underset`, `\stackrel` | 1 | Done |
| Fonts: `\mathrm`, `\mathbf`, `\mathit`, `\mathsf`, `\mathtt`, `\mathbb`, `\mathcal`, `\mathfrak`, `\mathscr`, `\boldsymbol`, `\bm` (via Unicode math alphanumerics) | 1 | Done |
| `\text{}`, `\textbf{}`, `\textit{}` (in the paired text font) | 1 | Done |
| Spacing: `\,` `\:` `\;` `\!` `\quad` `\qquad` `\ ` `\hspace{}`, `\phantom`, `\hphantom`, `\vphantom` | 1 | Done |
| Environments: `matrix`, `pmatrix`, `bmatrix`, `Bmatrix`, `vmatrix`, `Vmatrix`, `cases`, `array` (column spec), `aligned`, `align`/`align*`, `gather`, `split`, `alignedat` | 1 | Done |
| Colour: `\color{}`, `\textcolor{}{}`, `\colorbox`, `\definecolor` with names, `#hex`, `rgb`, `RGB`, `HTML`, `cmyk`, `gray`; working everywhere | 1 | Done |
| `\not`, `\boxed`, `\cancel`, `\bcancel`, `\xcancel`, `\sout` | 1 / 2 | Done |
| `\tag{}`, `\notag` / `\nonumber`, equation numbering in display maths | 2 | Done |
| Extensible arrows: `\xrightarrow{}`, `\xleftarrow{}`, `\xleftrightarrow`, `\xRightarrow`, `\xLeftarrow`, `\xLeftrightarrow` | 2 | Done |
| `\substack`, `\sideset`, `\smash`, `\mathchoice`, `\genfrac` | 2 | Done |
| Line breaking of long inline formulas at relations and operators (`Options.max_width`) | 2 | Done |
| Commutative diagrams (`CD`) | 3 | Done |
| `\href` / `\url` in maths | 3 | Planned |
| Chemistry (`\ce{}` from mhchem), units (`\SI` from siunitx) | 3 | Planned |

## 8. Fonts and theming

- The math font comes from the host's settings (`mdview` reads `math-font` from YAML front matter, defaulting to
  Cambria Math). A missing font falls back to Cambria Math with a diagnostic naming the missing one.
- Text inside maths (`\text{}`, `\operatorname`) uses the paired text font from `default_font_pairs` (or host
  `Context.Options.text_pairs`): Cambria for Cambria Math, Latin Modern Roman for Latin Modern Math (if installed;
  else fallback with a diagnostic), STIX Two Text for STIX Two Math, etc.
- Formulas take the surrounding text colour by default (in `mdview`, a sentinel default foreground lets cached
  formulas recolour dynamically for light/dark themes without re-typesetting).
- Named colours in `\color{}` resolve standard xcolor / CSS colour names plus formula-scoped
  `\definecolor{name}{model}{spec}` (see §15 Decision 4).

## 9. Preamble: macros per document and project

Like Pandoc's `header-includes`, macros live in the document's YAML front matter, not repeated in each formula:

```yaml
---
math-font: Latin Modern Math
header-includes: |
  \newcommand{\R}{\mathbb{R}}
  \DeclareMathOperator{\lcm}{lcm}
---
```

`mdview` loads project-wide `macros.tex` automatically (walking up from the document's folder to the opened
folder root, live-reloaded on change) and layers front-matter `macros:` (relative `.tex` files) and
`header-includes` on top (using Pandoc-compatible key names so the same front matter works in Pandoc).

## 10. Diagnostics

Every one of these produces a warning with the formula's location and the cause:

- unknown command or environment (`\foo` is not supported; the formula shows its source in red);
- wrong number of arguments, unbalanced braces or `\left`/`\right` (with the position);
- a character the math font lacks (drawn with font X instead);
- the configured math font isn't installed (Cambria Math used instead);
- macro expansion limit reached;
- an approximation the engine makes (if any), named.

## 11. Robustness, performance, size

- Limits: formula length, nesting depth, macro expansion count and depth, matrix size, stretchy assembly size.
  Fuzz the lexer, expander and parser.
- A typical inline formula typesets in **under 0.2 ms**; a page of 200 formulas in **under 20 ms**.
- Code size: a fraction of MicroTeX + libc++ + the 1.3 MB font. Measure the baseline first (mdview built with
  maths removed).

## 12. Testing

The same workflow as the SVG library (§12 there), sharing the tooling:

- Corpus: formulas from the owner's documents, mdview's `samples/math.md`, KaTeX's and MathJax's test pages,
  and TeXbook-style edge cases (scripts on scripts, nested fractions, big delimiters, limits).
- References: LuaLaTeX (`unicode-math`), XeLaTeX (`unicode-math`), Edge native MathML Core, and KaTeX (for layout
  comparison on `@lm` rows). They often disagree in details; the owner decides on the review page.
- Unit tests without Direct2D: lexer, macro expansion, parser (the math list for small inputs), layout numbers
  for simple cases against hand-computed TeX values.

## 13. Integration in `mdview` (replacing `MicroTeX`)

Completed (`mdview/src/math.zig`):

- Inline formulas are DirectWrite inline objects with `width`, `ascent`, and `descent`; display formulas are
  centred blocks; failed formulas show their raw source in red alongside a diagnostic in the warning bar.
- `third_party/microtex`, `cpp/math_shim.cpp`, all C++ build flags, `libc++`/`libc`, and the embedded
  `latinmodern-math.clm2` have been deleted. Together with replacing `lunasvg` (by `qwire` `svg`) and `md4c` (by
  `vellum`), `mdview.exe` dropped from ~2.9 MB to ~1.0 MB (`ReleaseSmall`) with zero C/C++ runtime dependencies.

## 14. Milestones

1. **RichEdit spike** *(deferred as a separate endeavour; see §3 and §15)*.
2. **Shared skeleton** *(done)*: bindings, `Drawing` and D2D player, test runner and review page.
3. **OpenType `MATH` foundation** *(done)*: `MATH` table reader, glyph variants and stretchy assembly, all four
   TeX math styles.
4. **Core engine** *(done)*: lexer, parser, macros, scripts, fractions, radicals, operators with limits, spacing.
5. **Tier 1** *(done)*: delimiters, accents, fonts, `\text`, colours, environments.
6. **Tier 2 & `mdview` switch-over** *(done)*: `\tag`, `\cancel`, extensible arrows, `\substack`, `\sideset`,
   `\smash`, `\mathchoice`, `\genfrac`, `CD`, optional inline line breaking; `MicroTeX` replaced in `mdview`.

## 15. Decisions

1. **Engine**: build our own TeX + OpenType `MATH` layout engine directly; evaluating RichEdit/LineServices is a
   separate endeavour.
2. **Subset reference**: KaTeX's supported functions/environments list, including Tier 2 constructs (`\xrightarrow`,
   `\tag`, `\cancel`, `\substack`, `\sideset`, `\smash`, `\mathchoice`, `\genfrac`, optional inline line breaking);
   print-only commands (`\pagebreak`, `\displaybreak`, `\allowdisplaybreaks`, `\\*`, etc.) are optionally ignored
   via a setting.
3. **Errors**: fail-closed — unknown commands, unsupported environments, and syntax errors report diagnostics and
   return an error so the host renders the raw formula source in red.
4. **Named colours**: fixed standard xcolor / CSS values plus formula-scoped `\definecolor{name}{model}{spec}` (`rgb`, `RGB`, `HTML`, `cmyk`, `gray`, `Gray`, `named`); default foreground still comes from the caller.
5. **References & fonts**: compare like-for-like against LuaLaTeX (`unicode-math`), XeLaTeX (`unicode-math`), and Edge native MathML Core across Cambria Math, Latin Modern Math, STIX Two Math, and NewComputerModern Math (with KaTeX shown as a layout-only reference on `@lm` rows), loading private `.otf`/`.ttf` font files (`font_files`) ahead of installed system fonts. Missing glyphs fall back through OpenType `MATH` / symbol fonts before generic system fonts, always emitting a diagnostic.
6. **Testbed CLI**: a separate `qwire-math` executable so `qwire` stays focused on SVG.
7. **Repository**: `math` and `svg` share one repository, `qwire`, each usable on its own; see
   [graphics-repository.md](graphics-repository.md).
