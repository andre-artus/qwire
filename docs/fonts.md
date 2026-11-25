# Fonts

mdview uses only fonts installed in Windows; nothing is embedded once the math renderer is replaced (see
[principles.md](principles.md)). This page recommends fonts for each job, so documents and diagrams don't run into
missing characters (subscript digits in Arial, say) in the first place.

## Recommendations

### Nothing to install (every Windows 10 machine)

| Use | Font | Why |
|---|---|---|
| Body text | Segoe UI | mdview's default; the Windows UI font, clear on screen. |
| Mathematics | Cambria Math | Complete OpenType MATH table; designed for on-screen equations (Word uses it). |
| Diagram text, point labels | Cambria (italic for points: *A*, *B*₁) | Has every symbol in the table below, including subscript digits and geometry symbols; matches Cambria Math. |
| Code | Cascadia Mono, else Consolas | Clear, distinguishes 0/O and 1/l/I. (mdview tries JetBrains Mono, Fira Code, Cascadia Mono, Consolas.) |

### TeX look (matches LaTeX and Pandoc PDF output)

| Use | Font | Notes |
|---|---|---|
| Mathematics | Latin Modern Math | Installed on this machine for your user. GUST Font License. |
| Text in diagrams and `\text{}` | Latin Modern Roman (or CMU Serif) | Not installed; free. |

Latin Modern Math has no precomposed subscript or superscript digits (₁, ²): math fonts make scripts by
scaling, not with separate characters. In SVG, write `A<tspan baseline-shift="sub" font-size="70%">1</tspan>`
with it, or use Cambria for labels.

### Times look

| Use | Font | Notes |
|---|---|---|
| Mathematics | STIX Two Math | Not installed; free (SIL Open Font License). Very wide symbol coverage. |
| Text | STIX Two Text | Pairs with STIX Two Math. |

Other good free math fonts, each with a matching text face: Libertinus Math (Libertinus Serif), Fira Math (Fira
Sans), Noto Sans Math (Noto Sans).

### Rules of thumb

- **Pair text and math fonts** from the same family, so `\text{}`, diagram labels and formulas look alike.
- **Don't use Arial, Segoe UI or Calibri for maths labels.** They lack subscript digits (Arial) or geometry
  symbols (∠ △ ∥ ⊥ ≅), set membership (∈), ℝ, and math italic (𝑥).
- **In SVG, list a fallback that has the symbols**, e.g. `font-family="Cambria, 'STIX Two Text', serif"`.
  mdview warns when it has to substitute a font, naming the character and the font used.

## Coverage on this machine

Characters common in maths documents and diagrams, checked against the installed fonts (✓ has the glyph,
· doesn't):

```
font                  ℓ ₁ ² ′ ∠ △ ∥ ⊥ ≅ ∼ ≤ ≠ ± − × √ ∞ π ° → ∈ ℝ 𝑥
Arial                 ✓ · ✓ ✓ · · · · · · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ · · ·
Segoe UI              ✓ ✓ ✓ ✓ · · · · · · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ · · ·
Calibri               ✓ ✓ ✓ ✓ · · · · · · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ · · ·
Cambria               ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓
Cambria Math          ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓
Times New Roman       ✓ ✓ ✓ ✓ · · · · · · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ · ✓ ·
Georgia               ✓ ✓ ✓ ✓ · · · · · · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ · · · ·
Palatino Linotype     ✓ ✓ ✓ ✓ · · · · ✓ · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ · · · ·
Sitka Text            ✓ ✓ ✓ · · · · · · · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ · · · ·
Latin Modern Math     ✓ · · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓
DejaVu Serif          · ✓ ✓ ✓ ✓ ✓ ✓ ✓ · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓
DejaVu Math TeX Gyre  ✓ · · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓
Consolas              ✓ ✓ ✓ ✓ · · · · · · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ · · ·
Cascadia Mono         ✓ ✓ ✓ ✓ · ✓ · · · · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ · · ·
JetBrains Mono        ✓ ✓ ✓ ✓ · · · · · · ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ ✓ · · ·
```

Fonts with an OpenType MATH table (usable for equations) installed here: Cambria Math, Latin Modern Math,
DejaVu Math TeX Gyre.
