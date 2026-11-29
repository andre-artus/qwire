# Fonts

`qwire` (and host applications such as `mdview`) uses only fonts installed in Windows or font files supplied
explicitly by the host; nothing is embedded (see [principles.md](principles.md)). This page recommends fonts
for each job, so documents, equations, and diagrams don't run into missing characters (subscript digits in Arial,
say) in the first place.

## Recommendations

### Nothing to install (every Windows 10 machine)

| Use | Font | Why |
|---|---|---|
| Body text | Segoe UI | Windows UI font (`mdview`'s default body face), clear on screen. |
| Mathematics | Cambria Math | Complete OpenType MATH table (`qwire`'s default math font); designed for on-screen equations (Word uses it). |
| Diagram text, point labels, `\text{}` | Cambria (italic for points: *A*, *B*₁) | Has every symbol in the table below, including subscript digits and geometry symbols; paired automatically with Cambria Math. |
| Code | Cascadia Mono, else Consolas | Clear, distinguishes 0/O and 1/l/I. (`mdview` tries JetBrains Mono, Fira Code, Cascadia Mono, Consolas.) |

### TeX look (matches LaTeX and Pandoc PDF output)

| Use | Font | Notes |
|---|---|---|
| Mathematics | Latin Modern Math | Installed on this machine for your user. GUST Font License. |
| Text in diagrams and `\text{}` | Latin Modern Roman (or CMU Serif) | Free; paired automatically with Latin Modern Math when installed. |

Latin Modern Math has no precomposed subscript or superscript digits (₁, ²): math fonts make scripts by
scaling, not with separate characters. In SVG, write `A<tspan baseline-shift="sub" font-size="70%">1</tspan>`
with it, or use Cambria for labels.

### Times look

| Use | Font | Notes |
|---|---|---|
| Mathematics | STIX Two Math | Free (SIL Open Font License). Very wide symbol coverage. |
| Text | STIX Two Text | Paired automatically with STIX Two Math. |

Other good free math fonts with built-in pairings in `qwire`'s `math.default_font_pairs`: NewComputerModern Math
(NewComputerModern), DejaVu Math TeX Gyre (DejaVu Serif), Libertinus Math (Libertinus Serif), Fira Math (Fira
Sans), and Noto Sans Math (Noto Sans).

### Rules of thumb

- **Pair text and math fonts** from the same family, so `\text{}`, diagram labels and formulas look alike.
- **Don't use Arial, Segoe UI or Calibri for maths labels.** They lack subscript digits (Arial) or geometry
  symbols (∠ △ ∥ ⊥ ≅), set membership (∈), ℝ, and math italic (𝑥).
- **In SVG, list a fallback that has the symbols**, e.g. `font-family="Cambria, 'STIX Two Text', serif"`.
  `qwire` emits a diagnostic whenever it has to substitute a font, naming the character, the requested font, and
  the substitute used (which `mdview` displays in its warning bar).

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
