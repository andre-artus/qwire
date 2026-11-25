"""Makes the test diagrams follow light and dark mode.

Adds style="color-scheme: light dark" to each root <svg> and rewrites every colour attribute
(fill, stroke, stop-color, flood-color, color) to light-dark(<light>, <dark>). The main
palette roles have hand-picked dark colours; the long tail of pale region fills is mapped by
a rule that keeps each fill's hue and turns its lightness around, so fills that differ in
light mode still differ in dark mode.

Usage:
  python scripts/theme-diagrams.py --table             print the mapping, change nothing
  python scripts/theme-diagrams.py --out DIR [FILES]   write converted copies to DIR
  python scripts/theme-diagrams.py --in-place [FILES]  convert the files themselves

FILES default to tests/svg/own/diagrams/**/*.svg. Files that already declare color-scheme
are left alone, so running it twice is harmless.
"""

import argparse
import colorsys
import glob
import os
import re
import sys

# Hand-picked dark counterparts for the palette's roles (GitHub-dark-like, as in the
# requirements' theming example).
EXPLICIT = {
    "white": "#0d1117",    # background; text halos; shapes meant to look like the background
    "#ffffff": "#0d1117",
    "#172b4d": "#d0d7de",  # ink: text, lines, points
    "#364152": "#c9d1d9",  # ink, secondary
    "#145da0": "#4493f8",  # accent
    "#1265a8": "#58a6ff",  # accent, secondary
    "#718198": "#8b949e",  # muted lines and labels
    "#66758a": "#9198a1",  # muted outlines
    "#78899e": "#848d97",  # muted
    "#5b677a": "#9da7b3",  # muted, darker in light mode → lighter in dark
    "#aebbc9": "#484f58",  # light outlines
    "#c1cad6": "#3d444d",  # light lines
    "#dce4ed": "#30363d",  # grid
    "#edf1f5": "#21262d",  # faint grid
    "#b35c18": "#e3823b",  # warm accent
}

COLOR_ATTR = re.compile(r'\b(fill|stroke|stop-color|flood-color|color)="([^"]*)"')
NAMED = {"white": "#ffffff", "black": "#000000"}


def parse_hex(v):
    v = NAMED.get(v, v)
    if not re.fullmatch(r"#[0-9a-f]{3}|#[0-9a-f]{6}", v):
        return None
    if len(v) == 4:
        v = "#" + "".join(c * 2 for c in v[1:])
    return tuple(int(v[i:i + 2], 16) / 255 for i in (1, 3, 5))


def to_hex(rgb):
    return "#" + "".join(f"{round(max(0, min(1, c)) * 255):02x}" for c in rgb)


def rule(v):
    """Pale fills: same hue, saturation capped, lightness turned around into the dark range."""
    rgb = parse_hex(v)
    if rgb is None:
        return None
    h, l, s = colorsys.rgb_to_hls(*rgb)
    if l < 0.75:
        return None  # not a pale fill: needs a hand-picked colour
    dark_l = 0.12 + (1 - l) * 0.9
    dark_s = min(s, 0.45)
    return to_hex(colorsys.hls_to_rgb(h, dark_l, dark_s))


def dark_of(v):
    v = v.strip().lower()
    return EXPLICIT.get(v) or rule(v)


def convert(src, unmapped):
    if "color-scheme" in src:
        return None

    def sub(m):
        attr, val = m.group(1), m.group(2)
        v = val.strip().lower()
        if v in ("none", "transparent", "currentcolor", "inherit") or v.startswith(("url(", "light-dark(", "var(")):
            return m.group(0)
        d = dark_of(v)
        if d is None:
            unmapped.add(v)
            return m.group(0)
        return f'{attr}="light-dark({val.strip()}, {d})"'

    out = COLOR_ATTR.sub(sub, src)
    out, n = re.subn(r"<svg\b", '<svg style="color-scheme: light dark"', out, count=1)
    return out if n else None


def main():
    ap = argparse.ArgumentParser()
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--table", action="store_true")
    g.add_argument("--out")
    g.add_argument("--in-place", action="store_true")
    ap.add_argument("files", nargs="*")
    a = ap.parse_args()
    files = a.files or sorted(glob.glob("tests/svg/own/diagrams/**/*.svg", recursive=True))

    if a.table:
        seen = {}
        for f in files:
            for m in COLOR_ATTR.finditer(open(f, encoding="utf-8").read()):
                v = m.group(2).strip().lower()
                if v in ("none", "transparent") or v.startswith(("url(", "light-dark(")):
                    continue
                seen[v] = seen.get(v, 0) + 1
        for v, n in sorted(seen.items(), key=lambda x: -x[1]):
            d = dark_of(v)
            how = "hand-picked" if v in EXPLICIT else ("rule" if d else "UNMAPPED")
            print(f"{n:6d}  {v:9s} -> {d or '?':9s}  {how}")
        return 0

    unmapped = set()
    changed = 0
    for f in files:
        src = open(f, encoding="utf-8").read()
        out = convert(src, unmapped)
        if out is None:
            continue
        dest = f if a.in_place else os.path.join(a.out, os.path.relpath(f, "tests/svg/own"))
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, "w", encoding="utf-8", newline="") as fh:
            fh.write(out)
        changed += 1
    print(f"{changed} files converted")
    if unmapped:
        print("left unchanged (no dark colour):", ", ".join(sorted(unmapped)))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
