# mdview principles: source first, warnings, fonts, project styling

mdview is mostly for personal use, and its owner prefers fixing the source (the Markdown, the SVG, the formula)
over a viewer that quietly papers over problems. This page states the policy and what follows from it, for
mdview itself and for the planned SVG and math libraries
([svg-library-requirements.md](svg-library-requirements.md), [math-library-requirements.md](math-library-requirements.md)).

## 1. Fall back to show something, and say so

- When something can't be shown as written, mdview may fall back to a sensible equivalent (another font, the
  formula's source, an alt-text box) **so there's something to read**.
- Every fallback produces a **warning with the explicit cause and, where possible, the fix**, like the
  existing "not UTF-8" bar. Never silently.
- Warnings name the file and place: `diagram.svg: 'Arial' has no glyph for ₁ (U+2081); drawn with Segoe UI`.
- No guessing at intent: an unknown LaTeX command isn't approximated, an unsupported SVG feature isn't faked.

### The warning bar

Today it shows one thing (encoding). It becomes a general problem list for the open document:

- Collapsed: one line, `3 problems: font substitution in diagram.svg, unknown command \foo, …`.
- Expanded: a list; each item has its cause, its location, and a click that scrolls to the place (the formula,
  the image, the line).
- Grouped and counted (`'Arial' lacks ₁ ₂ ₃ in 4 diagrams`), so one bad font doesn't flood it.
- Recomputed on every load and live reload; it clears when the source is fixed.

## 2. Where mdview falls back today

An audit of current behaviour against the policy:

| Situation | Today | Policy |
|---|---|---|
| File isn't UTF-8 | Warning bar; bad bytes shown as U+FFFD | ✓ the model |
| Broken link (missing file or heading) | Red and underlined, does nothing | ✓ visible; also list in the warnings |
| Missing or remote image | Alt text in a box | ✓ visible; also list in the warnings with the path |
| Formula MicroTeX can't parse | Source shown in red | ✓ visible; add a warning with the cause |
| Unsupported raw LaTeX environment, `tikzpicture` | Source shown / "not shown" note | ✓ visible; add a warning |
| SVG text with a character the font lacks | **Silent**: drawn with Segoe UI, Cambria Math... (lunasvg patch, `faceFor`) | ✗ warn with the font, character and substitute. Needs a diagnostic out of the SVG renderer: possible with a small addition to the lunasvg patch, built in to the new library. |
| SVG feature lunasvg doesn't support (filters, ...) | **Silent**: dropped | ✗ warn. Not practical with lunasvg; the new library's diagnostics. |
| Body text character Segoe UI lacks | **Silent**: DirectWrite's system fallback | Decide: warn only when a font the document *asked for* (stylesheet, front matter) lacks it or isn't installed; system fallback for the default font is normal Windows behaviour. |
| Monospace font | First installed of JetBrains Mono, Fira Code, Cascadia Mono, Consolas | ✓ a preference list, not a fallback; becomes configurable in the stylesheet. A font the stylesheet names that isn't installed is warned. |
| Front matter (`---` YAML) | Stripped, ignored | Becomes meaningful (§4); unknown keys are ignored (they're for other tools), malformed front matter is warned. |
| Unknown Markdown construct | Shown as text (that's Markdown) | ✓ |

## 3. Fonts: installed only

- mdview and its libraries use **fonts installed in Windows** (system or per-user), never fonts embedded in the
  program. The embedded Latin Modern Math (1.3 MB, needed by MicroTeX's own font format) goes when the math
  renderer is replaced.
- A font the document asks for that isn't installed: fall back (to the default for that role) and warn, naming
  the font, so you can install it or change the document.
- Recommendations per role (body, maths, diagrams, code), and which installed fonts have which symbols:
  [fonts.md](fonts.md).

## 4. Project and document styling

Since the SVG library parses CSS anyway, mdview can use the same engine (a shared module) for the document's
own appearance.

### Sources, lowest to highest precedence

1. **Built-in theme** (in code, as now): light and dark.
2. **Project stylesheet**: `mdview.css` in the document's folder or the nearest folder above it, up to the folder
   opened in the Files tab.
3. **Front matter** in the document:

```yaml
---
css: [../styles/textbook.css]   # one or more stylesheets, relative to the document (Pandoc's key)
math-font: Latin Modern Math
header-includes: |              # LaTeX macros for formulas (Pandoc's key)
  \newcommand{\R}{\mathbb{R}}
---
```

Key names follow Pandoc where Pandoc has one (`css`, `header-includes`), so the same front matter works when
the document is converted with Pandoc.

### What a stylesheet can style

A defined subset, documented, with warnings for anything else:

- **Selectors**: Markdown's elements by name: `body`, `h1`–`h6`, `p`, `a`, `strong`, `em`, `code`, `pre`,
  `blockquote`, `ul`, `ol`, `li`, `table`, `th`, `td`, `hr`, `img`, `math`, and callouts (`.callout`,
  `.callout-note`, `.callout-warning`, ...). `:root` for custom properties. Classes from Pandoc-style attributes
  (`{.class}`) later, if mdview supports them.
- **Properties**: `font-family`, `font-size`, `font-weight`, `font-style`, `color`, `background-color`,
  `line-height`, `letter-spacing`, `text-align` (headings, paragraphs), `max-width` (the text column), margins
  and padding (block spacing), border colour and width (tables, quotes, rules), `list-style-type`.
- **Theming**: `light-dark()`, `@media (prefers-color-scheme: dark)`, custom properties (`--accent`).
- **Shared with diagrams**: custom properties defined in `:root` are passed to SVG images as host variables, so a
  diagram can use `fill="var(--accent, #145da0)"` and follow the document's palette and theme.
- Stylesheets are watched and live-reloaded like the document.

### Non-goals

Full CSS layout (flexbox, grid, floats, positioning): mdview lays out Markdown itself; the stylesheet adjusts
fonts, colours and spacing.

## 5. What this means for the libraries

- Both libraries report everything they substitute, approximate or skip as diagnostics with source locations;
  mdview turns them into warnings.
- Both use installed fonts through DirectWrite, with fallback that's reported.
- The CSS parser and cascade is one module, used by mdview (document styling), the SVG library, and the math
  library (font and colour settings).
