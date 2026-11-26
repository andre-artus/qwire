# A Zig math typesetter on DirectWrite: requirements

A formula typesetter for Windows 10 and later, written in Zig: LaTeX math notation in, Direct2D drawing out,
using the OpenType MATH fonts installed in Windows. It lives in the same repository as the SVG library
([svg-library-requirements.md](svg-library-requirements.md)) and shares its principles, test workflow and
foundation modules ([graphics-repository.md](graphics-repository.md)), but can be used on its own. When it's
ready it replaces MicroTeX in mdview.

The typesetter is the `math` module of the **qwire** repository.

## 1. Why

mdview typesets `$...$`, `$$...$$` and ```` ```math ```` with vendored MicroTeX (C++) through a shim, compiling its
drawing commands into cached Direct2D geometries. It works, with costs:

- **An embedded font.** MicroTeX needs its own `.clm2` font format, so Latin Modern Math is compiled into
  mdview.exe: 1.3 MB of a 3 MB program. It can't use installed fonts, so formulas can't match the document's
  choice (Cambria Math, STIX Two Math...).
- **C++.** MicroTeX and libc++ are most of the rest of the binary's C++ weight and its build time.
- **Quirks we can't fix without patching it** (from the README): `\color` ignored outside arrays, only
  `#RRGGBB` colours, `\lim` puts its limits beside instead of below.
- **Silent behaviour.** Some unsupported input is dropped or approximated without saying so, which goes against
  mdview's principle of showing problems ([principles.md](principles.md)).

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
- **Our own layout engine** (the rest of this document) if the spike fails or is too limiting. Windows still
  provides: font access and glyph drawing (DirectWrite, including the raw MATH table via
  `IDWriteFontFace::TryGetFontTable`), drawing (Direct2D), and font fallback.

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

## 6. API sketch

```zig
const math = @import("math");

var ctx = try math.Context.init(gpa, .{ .dwrite = dwrite_factory });  // fonts, caches; host-owned
defer ctx.deinit();

var diags: math.Diagnostics = .init(gpa);
var macros = try math.Macros.parse(gpa, preamble_source, &diags);      // from the document's front matter
var formula = try math.typeset(gpa, &ctx, source, .{
    .style = .display,                      // or .text for inline
    .font = "Cambria Math",                 // missing → fallback + diagnostic
    .size = 16,                             // DIPs
    .color = text_color,
    .color_scheme = .dark,                  // for theme-aware named colours
    .macros = &macros,
    .diagnostics = &diags,
});
defer formula.deinit();
// formula.width / .ascent / .descent: for mdview's DirectWrite inline objects and display layout
try formula.drawing.draw(device_context, transform);
```

## 7. Feature scope

**1** = first usable version (replaces MicroTeX for the owner's documents), **2** = soon after, **3** = later.

| Feature | Tier |
|---|---|
| Letters, digits, Greek (`\alpha` … `\Omega`, `\varepsilon`, `\varphi`...), Unicode input | 1 |
| Symbols: relations, binary operators, arrows, set and logic symbols, `\infty`, `\partial`, `\nabla`, `\ell`, dots (`\ldots`, `\cdots`, `\vdots`, `\ddots`) | 1 |
| `^`, `_`, primes (`'`, `''`), `\frac`, `\dfrac`, `\tfrac`, `\binom`, `\sqrt`, `\sqrt[n]` | 1 |
| Large operators with limits: `\sum`, `\prod`, `\int` (and `\iint`, `\oint`...), `\lim`, `\max`, `\min`, `\sup`, `\inf`, `\limits` / `\nolimits` | 1 |
| Functions: `\sin` … `\log`, `\exp`, `\det`, `\gcd`, `\operatorname{}`, `\DeclareMathOperator` | 1 |
| Delimiters: `\left`/`\right`/`\middle`, `\big`…`\Bigg`, all standard delimiters, `\lvert`, `\langle`... | 1 |
| Accents: `\hat`, `\bar`, `\vec`, `\dot`, `\ddot`, `\tilde`, `\widehat`, `\widetilde`, `\overline`, `\underline`, `\overrightarrow` | 1 |
| `\overbrace`, `\underbrace` (with labels), `\overset`, `\underset`, `\stackrel` | 1 |
| Fonts: `\mathrm`, `\mathbf`, `\mathit`, `\mathsf`, `\mathtt`, `\mathbb`, `\mathcal`, `\mathfrak`, `\mathscr`, `\boldsymbol`, `\bm` (via Unicode math alphanumerics) | 1 |
| `\text{}`, `\textbf{}`, `\textit{}` (in the paired text font) | 1 |
| Spacing: `\,` `\:` `\;` `\!` `\quad` `\qquad` `\ ` `\hspace{}`, `\phantom`, `\hphantom`, `\vphantom` | 1 |
| Environments: `matrix`, `pmatrix`, `bmatrix`, `Bmatrix`, `vmatrix`, `Vmatrix`, `cases`, `array` (column spec), `aligned`, `align`/`align*`, `gather`, `split`, `alignedat` | 1 |
| Colour: `\color{}`, `\textcolor{}{}`, `\colorbox` with names, `#hex`, `rgb`; working everywhere (unlike MicroTeX) | 1 |
| `\not`, `\boxed`, `\cancel`, `\bcancel`, `\xcancel` | 1 / 2 |
| `\tag{}`, `\notag`, equation numbering in display maths | 2 |
| Extensible arrows: `\xrightarrow{}`, `\xleftarrow{}`, `\xleftrightarrow` | 2 |
| `\substack`, `\sideset`, `\smash`, `\mathchoice`, `\genfrac` | 2 |
| `\href` / `\url` in maths | 3 |
| Chemistry (`\ce{}` from mhchem), units (`\SI` from siunitx), commutative diagrams (`CD`) | 3 |
| Line breaking of long inline formulas at relations and operators | 2 |

## 8. Fonts and theming

- The math font comes from mdview's settings: front matter or the project stylesheet ([principles.md](principles.md)),
  default Cambria Math. A missing font falls back to Cambria Math with a warning naming the missing one.
- Text inside maths (`\text{}`, `\operatorname`) uses the paired text font: Cambria for Cambria Math, Latin
  Modern Roman for Latin Modern Math (if installed; else the body font, with a warning), STIX Two Text for STIX
  Two Math. The pairing table is data the host can override.
- Formulas take the surrounding text colour by default, so they follow light and dark like text.
- Named colours in `\color{}` can resolve through the host: the document's stylesheet can define `red` for dark
  mode (open question 3), otherwise the standard xcolor values.

## 9. Preamble: macros per document and project

Like Pandoc's `header-includes`, macros live in the document or project, not in each formula:

```yaml
---
math-font: Latin Modern Math
header-includes: |
  \newcommand{\R}{\mathbb{R}}
  \DeclareMathOperator{\lcm}{lcm}
---
```

The project stylesheet's folder can also hold a `macros.tex` (or a key pointing to one) that applies to every
document under it. Pandoc-compatible key names where they exist, so the same front matter works in Pandoc.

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
- References: KaTeX and MathJax rendered in Chrome; XeLaTeX or LuaLaTeX with the same OpenType math font if
  installed. They often disagree in details; the owner decides on the review page.
- Unit tests without Direct2D: lexer, macro expansion, parser (the math list for small inputs), layout numbers
  for simple cases against hand-computed TeX values.

## 13. Replacing MicroTeX in mdview

- Same interface as now: inline formulas are DirectWrite inline objects with width, ascent and descent; display
  formulas are centred blocks; failed formulas show their source in red, now with a warning.
- Removes `third_party/microtex`, `cpp/math_shim.cpp`, the C++ flags, libc++ (if lunasvg is gone too), and the
  embedded `latinmodern-math.clm2`. With lunasvg gone too, mdview.exe should be a fraction of today's 3 MB
  (measure; don't promise).
- Switch-over when the owner's documents typeset at least as well as with MicroTeX, approved on the review page.

## 14. Milestones

1. **RichEdit spike** (§3), and decide.
2. Shared skeleton with the SVG project: bindings, Drawing and D2D player, test runner and review page.
3. MATH table reader, glyph variants and assembly, a single atom drawn correctly at all four styles.
4. Lexer, parser, macros; scripts, fractions, radicals, operators with limits, spacing.
5. Delimiters, accents, fonts, `\text`, colours, environments → tier 1; try in mdview behind a switch.
6. Tier 2; replace MicroTeX.

## 15. Decisions and open questions

Decided:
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
