//! TeXbook Appendix G + OpenType `MATH` layout engine.
//!
//! Converts an `ast.Node` into a positioned `Box` tree with exact width, height (ascent above
//! baseline), depth (descent below baseline), glyph runs, stretchy assemblies, rules, boxes,
//! and colours.

const std = @import("std");
const diag = @import("diag");
const draw = @import("draw");
const font = @import("font");
const win = @import("win");
const ast = @import("ast.zig");
const sym = @import("symbols.zig");
const colors = @import("colors.zig");

const Node = ast.Node;
const MathStyle = ast.MathStyle;
const AtomClass = sym.AtomClass;
const MathTable = font.MathTable;
const mt_mod = font.math_table;

pub const Error = error{ OutOfMemory, DirectWriteFailed };

pub const PlacedBox = struct {
    x: f32,
    /// Vertical offset in math coordinates (positive UP from parent baseline).
    y: f32,
    box: Box,
};

pub const RectKind = enum(u2) { solid_box, fbox, angl };

pub const Content = union(enum) {
    empty,
    glyph: struct {
        face: *const font.Face,
        size: f32,
        gid: u16,
    },
    shaped: struct {
        face: *const font.Face,
        size: f32,
        glyphs: []const u16,
        advances: []const f32,
        offsets: []const draw.GlyphOffset,
    },
    rule: struct {
        dashed: bool = false,
    },
    rect: struct {
        fill: ?draw.Color = null,
        stroke: ?draw.Color = null,
        stroke_width: f32 = 0,
        kind: RectKind = .solid_box,
    },
    cancel: struct {
        kind: ast.CancelKind,
        stroke_width: f32,
    },
    hbox: []const PlacedBox,
    color: struct {
        color: draw.Color,
        inner: *const Box,
    },
    reflect: *const Box,
};

pub const Box = struct {
    width: f32 = 0,
    /// Ascent above baseline (positive up).
    height: f32 = 0,
    /// Descent below baseline (positive down).
    depth: f32 = 0,
    /// Italic correction (DIPs).
    italic: f32 = 0,
    /// Single non-extended character atom (for TeXbook Rule 18a).
    is_char: bool = false,
    /// Math-font glyph ID if this box is a single glyph in the primary math face.
    math_gid: u16 = 0,
    content: Content = .empty,

    pub const empty: Box = .{};

    pub fn fromHBox(items: []const PlacedBox) Box {
        var w: f32 = 0;
        var h: f32 = 0;
        var d: f32 = 0;
        for (items) |p| {
            w = @max(w, p.x + p.box.width);
            h = @max(h, p.y + p.box.height);
            d = @max(d, -p.y + p.box.depth);
        }
        return .{ .width = w, .height = h, .depth = d, .content = .{ .hbox = items } };
    }
};

pub const LayoutOptions = struct {
    style: MathStyle = .display,
    size: f32 = 16,
    max_width: ?f32 = null,
    diagnostics: ?*diag.Diagnostics = null,
};

pub const TextFaces = struct {
    regular: *font.Face,
    bold: *font.Face,
    italic: *font.Face,
    sans: *font.Face,
    mono: *font.Face,
};

pub const Engine = struct {
    arena: std.mem.Allocator,
    fonts: *font.Fonts,
    math_face: *font.Face,
    mt: *const MathTable,
    text_faces: TextFaces,
    base_size: f32,
    diagnostics: ?*diag.Diagnostics,
    /// Active relative font-size multiplier (`\tiny`..`\Huge`).
    size_scale: f32 = 1.0,
    /// Equation counter for numbered environments (`align`, `gather`, `equation`).
    eq_number: u32 = 0,

    pub fn layout(self: *Engine, root: *const Node, opts: LayoutOptions) Error!Box {
        self.base_size = opts.size;
        self.diagnostics = opts.diagnostics;
        self.size_scale = 1.0;
        self.eq_number = 0;
        if (opts.max_width) |mw| {
            if (root.* == .group and root.group.class == null and !opts.style.isDisplay()) {
                return self.layoutWrappedList(root.group.items, opts.style, mw);
            }
        }
        return self.layoutNode(root, opts.style);
    }

    // ------------------------------------------------------------ Scale & MATH constants

    fn styleScale(self: *const Engine, style: MathStyle) f32 {
        const c = &self.mt.constants;
        const pct: f32 = switch (style.scriptLevel()) {
            0 => 1.0,
            1 => if (c.script_percent_scale_down > 0) @as(f32, @floatFromInt(c.script_percent_scale_down)) / 100.0 else 0.70,
            2 => if (c.script_script_percent_scale_down > 0) @as(f32, @floatFromInt(c.script_script_percent_scale_down)) / 100.0 else 0.50,
            else => 0.50,
        };
        return pct * self.size_scale;
    }

    fn emSize(self: *const Engine, style: MathStyle) f32 {
        return self.base_size * self.styleScale(style);
    }

    fn du(self: *const Engine, val: i32, style: MathStyle) f32 {
        return @as(f32, @floatFromInt(val)) * self.math_face.scale(self.emSize(style));
    }

    fn duBase(self: *const Engine, val: i32) f32 {
        return @as(f32, @floatFromInt(val)) * self.math_face.scale(self.base_size * self.size_scale);
    }

    fn axisHeight(self: *const Engine, style: MathStyle) f32 {
        return self.du(self.mt.constants.axis_height, style);
    }

    fn ruleThickness(self: *const Engine, style: MathStyle) f32 {
        const t = self.du(self.mt.constants.fraction_rule_thickness, style);
        return @max(t, 0.4);
    }

    // ------------------------------------------------------------ Glyphs & fallback

    fn mathGlyphBox(self: *Engine, gid: u16, style: MathStyle) Error!Box {
        const sz = self.emSize(style);
        const sc = self.math_face.scale(sz);
        const gb = try self.math_face.glyphBox(gid);
        const ic = @as(f32, @floatFromInt(self.mt.italicsCorrection(gid))) * sc;
        return .{
            .width = @as(f32, @floatFromInt(gb.advance)) * sc,
            .height = @max(0, @as(f32, @floatFromInt(gb.ascent)) * sc),
            .depth = @max(0, @as(f32, @floatFromInt(gb.descent)) * sc),
            .italic = ic,
            .is_char = !self.mt.isExtendedShape(gid),
            .math_gid = gid,
            .content = .{ .glyph = .{ .face = self.math_face, .size = sz, .gid = gid } },
        };
    }

    fn charBox(self: *Engine, cp: u21, font_style: sym.FontStyle, upright: bool, style: MathStyle) Error!Box {
        const eff_style: sym.FontStyle = if (font_style == .normal and upright) .rm else font_style;
        const styled = sym.styledCodepoint(cp, eff_style);
        const sz = self.emSize(style);

        // Try styled codepoint in primary math face first, then base codepoint if styled missing.
        var use_cp = styled;
        if (!self.math_face.has(use_cp) and use_cp != cp and self.math_face.has(cp)) {
            use_cp = cp;
        }
        if (self.math_face.has(use_cp)) {
            const base_gid = try self.math_face.glyphIndex(use_cp);
            if (base_gid != 0) {
                const gid = self.mt.scriptGlyph(base_gid, style.scriptLevel());
                return self.mathGlyphBox(gid, style);
            }
        }
        // Fallback: prefer other OpenType MATH fonts / Segoe UI Symbol before generic DirectWrite system fallback.
        if (try self.findMathFallback(use_cp)) |sub| {
            diag.reportFallback(
                self.diagnostics,
                .font_substitution,
                .unknown,
                "'{s}' has no glyph for U+{X:0>4}",
                .{ self.math_face.family, use_cp },
                "drawn with '{s}'",
                .{sub.family},
            );
            const gid = try sub.glyphIndex(use_cp);
            const sc = sub.scale(sz);
            const gb = try sub.glyphBox(gid);
            return .{
                .width = @as(f32, @floatFromInt(gb.advance)) * sc,
                .height = @max(0, @as(f32, @floatFromInt(gb.ascent)) * sc),
                .depth = @max(0, @as(f32, @floatFromInt(gb.descent)) * sc),
                .is_char = true,
                .content = .{ .glyph = .{ .face = sub, .size = sz, .gid = gid } },
            };
        }
        diag.report(self.diagnostics, .font_substitution, .unknown, "no installed font has glyph for U+{X:0>4}", .{use_cp});
        return Box.empty;
    }

    fn findMathFallback(self: *Engine, cp: u21) Error!?*font.Face {
        const preferred = [_][]const u8{
            "Cambria Math",
            "STIX Two Math",
            "NewComputerModern Math",
            "Latin Modern Math",
            "Segoe UI Symbol",
        };
        for (preferred) |fam| {
            if (std.ascii.eqlIgnoreCase(self.math_face.family, fam)) continue;
            if (try self.fonts.family(fam, 400, .normal)) |f| {
                if (f.has(cp)) return f;
            }
        }
        return self.fonts.faceFor(self.math_face, cp, 400, .normal, null);
    }

    fn isMathSymbolCodepoint(cp: u21) bool {
        return (cp >= 0x2000 and cp <= 0x2BFF) or (cp >= 0x1D400 and cp <= 0x1D7FF);
    }

    // ------------------------------------------------------------ Main node dispatch

    const Atom = struct {
        class: AtomClass,
        box: Box,
        is_space: bool = false,
    };

    fn layoutNode(self: *Engine, node: *const Node, style: MathStyle) Error!Box {
        return switch (node.*) {
            .symbol => |s| self.layoutSymbol(s.cp, s.class, s.font, s.upright, style),
            .op_name => |op| self.layoutOpName(op.text, op.font, style),
            .text => |t| self.layoutText(t.items, t.style, style),
            .group => |g| self.layoutList(g.items, style),
            .scripts => |sc| self.layoutScripts(sc.base, sc.sup, sc.sub, sc.limits_mode, style),
            .sideset => |ss| self.layoutSideset(ss, style),
            .frac => |f| self.layoutFrac(f, style),
            .radical => |r| self.layoutRadical(r.body, r.degree, style),
            .delimited => |d| self.layoutDelimited(d.left, d.right, d.items, style),
            .sized_delim => |sd| self.layoutSizedDelim(sd.cp, sd.size, style),
            .accent => |a| self.layoutAccent(a.base, a.cp, a.stretchy, a.below, style),
            .over_under_line => |ol| self.layoutOverUnderLine(ol.base, ol.over, style),
            .over_under_set => |os| self.layoutOverUnderSet(os.base, os.over, os.under, style),
            .xarrow => |xa| self.layoutXArrow(xa.cp, xa.above, xa.below, style),
            .style, .size => Box.empty,
            .mathchoice => |mc| {
                const chosen = switch (style) {
                    .display, .display_cramped => mc.display,
                    .text, .text_cramped => mc.text,
                    .script, .script_cramped => mc.script,
                    .scriptscript, .scriptscript_cramped => mc.scriptscript,
                };
                return self.layoutNode(chosen, style);
            },
            .space => |sp| .{ .width = sp.em * self.emSize(style) + (sp.mu / 18.0) * self.emSize(style) },
            .phantom => |ph| {
                const b = try self.layoutNode(ph.body, style);
                return .{
                    .width = if (ph.horiz) b.width else 0,
                    .height = if (ph.vert) b.height else 0,
                    .depth = if (ph.vert) b.depth else 0,
                };
            },
            .smash => |sm| {
                var b = try self.layoutNode(sm.body, style);
                if (sm.top) b.height = 0;
                if (sm.bottom) b.depth = 0;
                return b;
            },
            .lap => |lp| {
                const b = try self.layoutNode(lp.body, style);
                const dx: f32 = switch (lp.align_kind) {
                    .right => 0,
                    .left => -b.width,
                    .center => -b.width * 0.5,
                };
                const placed = try self.arena.dupe(PlacedBox, &.{.{ .x = dx, .y = 0, .box = b }});
                return .{ .width = 0, .height = b.height, .depth = b.depth, .content = .{ .hbox = placed } };
            },
            .raisebox => |rb| {
                const b = try self.layoutNode(rb.body, style);
                const dy = rb.shift_em * self.emSize(style);
                const placed = try self.arena.dupe(PlacedBox, &.{.{ .x = 0, .y = dy, .box = b }});
                return Box.fromHBox(placed);
            },
            .vcenter => |body| {
                const b = try self.layoutNode(body, style);
                const axis = self.axisHeight(style);
                const dy = axis - (b.height - b.depth) * 0.5;
                const placed = try self.arena.dupe(PlacedBox, &.{.{ .x = 0, .y = dy, .box = b }});
                return Box.fromHBox(placed);
            },
            .rule => |rl| {
                const em = self.emSize(style);
                const w = @max(0, rl.width_em * em);
                const h = @max(0, rl.height_em * em);
                const r = rl.raise_em * em;
                const rb: Box = .{ .width = w, .height = h, .depth = 0, .content = .{ .rule = .{} } };
                if (r == 0) return rb;
                const placed = try self.arena.dupe(PlacedBox, &.{.{ .x = 0, .y = r, .box = rb }});
                return Box.fromHBox(placed);
            },
            .color => |c| {
                const inner = try self.arena.create(Box);
                inner.* = try self.layoutNode(c.body, style);
                return .{
                    .width = inner.width,
                    .height = inner.height,
                    .depth = inner.depth,
                    .italic = inner.italic,
                    .is_char = inner.is_char,
                    .math_gid = inner.math_gid,
                    .content = .{ .color = .{ .color = c.color, .inner = inner } },
                };
            },
            .colorbox => |cb| self.layoutColorBox(cb.bg, cb.border, cb.body, style),
            .boxed => |bx| self.layoutBoxed(bx.body, bx.kind, style),
            .cancel => |cn| self.layoutCancel(cn.body, cn.kind, cn.to, style),
            .reflect => |body| {
                const inner = try self.arena.create(Box);
                inner.* = try self.layoutNode(body, style);
                return .{
                    .width = inner.width,
                    .height = inner.height,
                    .depth = inner.depth,
                    .content = .{ .reflect = inner },
                };
            },
            .not => |inner| self.layoutNot(inner, style),
            .array => |arr| self.layoutArray(arr, style),
            .cd => |cd| self.layoutCD(cd.rows, cd.min_arrow_w_em, cd.min_arrow_h_em, style),
            .line_break => Box.empty,
        };
    }

    fn nodeClass(node: *const Node) AtomClass {
        return switch (node.*) {
            .symbol => |s| s.class,
            .op_name => .op,
            .group => |g| g.class orelse if (g.items.len == 1) nodeClass(&g.items[0]) else .ord,
            .scripts => |sc| nodeClass(sc.base),
            .sideset => .op,
            .delimited => .inner,
            .sized_delim => |sd| sd.class,
            .xarrow => .rel,
            .over_under_set => |os| nodeClass(os.base),
            .color => |c| nodeClass(c.body),
            .phantom => |ph| nodeClass(ph.body),
            .smash => |sm| nodeClass(sm.body),
            .not => .rel,
            else => .ord,
        };
    }

    fn layoutSymbol(self: *Engine, cp: u21, class: AtomClass, font_style: sym.FontStyle, upright: bool, style: MathStyle) Error!Box {
        // Large operators in display style use the display variant from MathVariants!
        if (class == .op and style.isDisplay() and self.math_face.has(cp)) {
            const base_gid = try self.math_face.glyphIndex(cp);
            if (base_gid != 0) {
                var vbuf: [16]mt_mod.Variant = undefined;
                var pbuf: [16]mt_mod.Part = undefined;
                var chosen = base_gid;
                if (self.mt.construction(base_gid, true, &vbuf, &pbuf)) |cons| {
                    const min_h = self.mt.constants.display_operator_min_height;
                    for (cons.variants) |v| {
                        chosen = v.glyph;
                        if (v.advance >= min_h) break;
                    }
                }
                const b = try self.mathGlyphBox(chosen, style);
                // Vertically center display operator on the math axis.
                const axis = self.axisHeight(style);
                const dy = axis - (b.height - b.depth) * 0.5;
                if (@abs(dy) > 0.01) {
                    const placed = try self.arena.dupe(PlacedBox, &.{.{ .x = 0, .y = dy, .box = b }});
                    var centered = Box.fromHBox(placed);
                    centered.italic = b.italic;
                    centered.math_gid = chosen;
                    return centered;
                }
                return b;
            }
        }
        return self.charBox(cp, font_style, upright, style);
    }

    fn layoutOpName(self: *Engine, text: []const u8, font_style: sym.FontStyle, style: MathStyle) Error!Box {
        var placed: std.ArrayList(PlacedBox) = .empty;
        var x: f32 = 0;
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp == ' ') {
                x += self.emSize(style) * (3.0 / 18.0);
                continue;
            }
            const b = try self.charBox(cp, font_style, true, style);
            try placed.append(self.arena, .{ .x = x, .y = 0, .box = b });
            x += b.width;
        }
        var out = Box.fromHBox(placed.items);
        out.width = x;
        return out;
    }

    // ------------------------------------------------------------ Horizontal math list (TeXbook Rules 5, 6, 20)

    fn layoutList(self: *Engine, items: []const Node, initial_style: MathStyle) Error!Box {
        if (items.len == 0) return Box.empty;
        const saved_scale = self.size_scale;
        defer self.size_scale = saved_scale;

        var cur_style = initial_style;
        var atoms: std.ArrayList(Atom) = .empty;
        var styles: std.ArrayList(MathStyle) = .empty;

        for (items) |*item| {
            switch (item.*) {
                .style => |st| {
                    cur_style = if (cur_style.isCramped()) st.cramp() else st;
                    continue;
                },
                .size => |sc| {
                    self.size_scale = sc;
                    continue;
                },
                .line_break => continue,
                .space => {
                    const b = try self.layoutNode(item, cur_style);
                    try atoms.append(self.arena, .{ .class = .ord, .box = b, .is_space = true });
                    try styles.append(self.arena, cur_style);
                    continue;
                },
                else => {},
            }
            const b = try self.layoutNode(item, cur_style);
            try atoms.append(self.arena, .{ .class = nodeClass(item), .box = b });
            try styles.append(self.arena, cur_style);
        }

        return self.assembleAtomList(atoms.items, styles.items);
    }

    /// Applies TeXbook Rule 5/6 bin-to-ord demotion and inter-atom spacing.
    fn assembleAtomList(self: *Engine, atoms: []Atom, styles: []const MathStyle) Error!Box {
        if (atoms.len == 0) return Box.empty;

        // Pass 1: Bin-to-Ord demotion (TeXbook Rules 5 & 6).
        var prev_class: ?AtomClass = null;
        for (atoms, 0..) |*a, i| {
            if (a.is_space) continue;
            if (a.class == .bin) {
                const after_invalid = if (prev_class) |pc|
                    (pc == .bin or pc == .op or pc == .rel or pc == .open or pc == .punct)
                else
                    true;
                // Look ahead to next non-space atom.
                var next_class: ?AtomClass = null;
                for (atoms[i + 1 ..]) |nxt| {
                    if (!nxt.is_space) {
                        next_class = nxt.class;
                        break;
                    }
                }
                const before_invalid = if (next_class) |nc|
                    (nc == .rel or nc == .close or nc == .punct)
                else
                    true;
                if (after_invalid or before_invalid) a.class = .ord;
            }
            prev_class = a.class;
        }

        // Pass 2: Place atoms with TeX inter-atom spacing.
        var placed: std.ArrayList(PlacedBox) = .empty;
        var x: f32 = 0;
        var prev_non_space: ?AtomClass = null;
        var prev_was_space = false;

        for (atoms, 0..) |a, i| {
            if (a.is_space) {
                x += a.box.width;
                prev_was_space = true;
                continue;
            }
            if (prev_non_space) |pc| if (!prev_was_space) {
                const mu = interAtomMu(pc, a.class, styles[i].scriptLevel() == 0);
                if (mu != 0) x += (mu / 18.0) * self.emSize(styles[i]);
            };
            try placed.append(self.arena, .{ .x = x, .y = 0, .box = a.box });
            x += a.box.width;
            prev_non_space = a.class;
            prev_was_space = false;
        }

        var out = Box.fromHBox(placed.items);
        out.width = @max(out.width, x);
        if (atoms.len == 1 and !atoms[0].is_space) {
            out.italic = atoms[0].box.italic;
            out.is_char = atoms[0].box.is_char;
            out.math_gid = atoms[0].box.math_gid;
        }
        return out;
    }

    /// Optional inline line breaking at top-level `.rel` or `.bin` atoms when width > `max_width`.
    fn layoutWrappedList(self: *Engine, items: []const Node, style: MathStyle, max_width: f32) Error!Box {
        const full = try self.layoutList(items, style);
        if (full.width <= max_width or items.len < 3) return full;

        // Greedily split after top-level `.rel` or `.bin` nodes.
        var lines: std.ArrayList(Box) = .empty;
        var start: usize = 0;
        while (start < items.len) {
            var best_end: usize = items.len;
            var cand: usize = start + 1;
            var last_good_break: ?usize = null;
            while (cand <= items.len) : (cand += 1) {
                const slice = items[start..cand];
                const b = try self.layoutList(slice, style);
                if (b.width > max_width and last_good_break != null) {
                    best_end = last_good_break.?;
                    break;
                }
                if (cand < items.len) {
                    const cur = items[cand - 1];
                    const nxt = items[cand];
                    if (cur == .line_break and cur.line_break == .allow) {
                        last_good_break = cand;
                    } else if (nxt == .line_break and nxt.line_break == .nobreak) {
                        // Explicit \nobreak suppresses break right after this atom.
                    } else {
                        const c = nodeClass(&items[cand - 1]);
                        if (c == .rel or c == .bin) last_good_break = cand;
                    }
                }
            }
            try lines.append(self.arena, try self.layoutList(items[start..best_end], style));
            start = best_end;
        }
        if (lines.items.len <= 1) return full;

        const lead = @max(self.du(self.mt.constants.math_leading, style), self.emSize(style) * 0.25);
        var placed: std.ArrayList(PlacedBox) = .empty;
        var y: f32 = 0;
        for (lines.items, 0..) |ln, i| {
            if (i > 0) {
                const prev = lines.items[i - 1];
                y -= prev.depth + lead + ln.height;
            }
            try placed.append(self.arena, .{ .x = 0, .y = y, .box = ln });
        }
        return Box.fromHBox(placed.items);
    }

    // ------------------------------------------------------------ Scripts & limits (Rule 13 & 18)

    fn hasDefaultLimits(node: *const Node) bool {
        return switch (node.*) {
            .symbol => |s| s.limits,
            .op_name => |o| o.limits,
            .group => |g| g.limits or (g.items.len == 1 and hasDefaultLimits(&g.items[0])),
            .color => |c| hasDefaultLimits(c.body),
            .accent => |a| a.cp == 0x23DE or a.cp == 0x23DF, // \overbrace / \underbrace
            else => false,
        };
    }

    fn isIntegralOp(node: *const Node) bool {
        return switch (node.*) {
            .symbol => |s| s.class == .op and !s.limits,
            .group => |g| g.items.len == 1 and isIntegralOp(&g.items[0]),
            .color => |c| isIntegralOp(c.body),
            else => false,
        };
    }

    fn layoutScripts(
        self: *Engine,
        base_node: *const Node,
        sup_node: ?*const Node,
        sub_node: ?*const Node,
        limits_mode: ast.LimitsMode,
        style: MathStyle,
    ) Error!Box {
        const base = try self.layoutNode(base_node, style);
        if (sup_node == null and sub_node == null) return base;

        const sup_box: ?Box = if (sup_node) |sn| try self.layoutNode(sn, style.sup()) else null;
        const sub_box: ?Box = if (sub_node) |sn| try self.layoutNode(sn, style.sub()) else null;

        // Overbrace / underbrace always place labels above/below like limits.
        const is_brace = base_node.* == .accent and (base_node.accent.cp == 0x23DE or base_node.accent.cp == 0x23DF);
        const use_limits = is_brace or
            limits_mode == .limits or
            (limits_mode == .auto and hasDefaultLimits(base_node) and style.isDisplay());

        if (use_limits) {
            return self.layoutLimits(base, sup_box, sub_box, style);
        }

        const c = &self.mt.constants;
        const sc_u = self.math_face.scale(self.emSize(style));
        var u: f32 = 0;
        var v: f32 = 0;
        if (!base.is_char) {
            u = base.height - self.du(c.superscript_baseline_drop_max, style);
            v = base.depth + self.du(c.subscript_baseline_drop_min, style);
        }

        var shift_up: f32 = 0;
        var shift_down: f32 = 0;
        if (sup_box) |sb| {
            const p = self.du(if (style.isCramped()) c.superscript_shift_up_cramped else c.superscript_shift_up, style);
            shift_up = @max(u, @max(p, sb.depth + self.du(c.superscript_bottom_min, style)));
        }
        if (sub_box) |sb| {
            shift_down = @max(v, @max(self.du(c.subscript_shift_down, style), sb.height - self.du(c.subscript_top_max, style)));
        }
        if (sup_box != null and sub_box != null) {
            const sup = sup_box.?;
            const sub = sub_box.?;
            const gap_min = self.du(c.sub_superscript_gap_min, style);
            const gap = (shift_up - sup.depth) - (sub.height - shift_down);
            if (gap < gap_min) {
                const need = gap_min - gap;
                const max_bot = self.du(c.superscript_bottom_max_with_subscript, style);
                const can_raise = @max(0, max_bot - (shift_up - sup.depth));
                const raise = @min(need, can_raise);
                shift_up += raise;
                shift_down += need - raise;
            }
        }

        // Horizontal offsets with italic correction & OpenType MathKern cut-ins.
        const integral = isIntegralOp(base_node);
        var sup_x = base.width + (if (integral) @as(f32, 0) else base.italic);
        var sub_x = base.width - (if (integral) base.italic * 0.7 else 0);

        if (base.math_gid != 0 and sc_u > 0) {
            if (sup_box) |sb| {
                const k = self.scriptKern(base.math_gid, sb.math_gid, true, shift_up, sb, style);
                sup_x += k;
            }
            if (sub_box) |sb| {
                const k = self.scriptKern(base.math_gid, sb.math_gid, false, -shift_down, sb, style);
                sub_x += k;
            }
        }

        var placed: std.ArrayList(PlacedBox) = .empty;
        try placed.append(self.arena, .{ .x = 0, .y = 0, .box = base });
        const after = self.du(c.space_after_script, style);
        var total_w = base.width;
        if (sup_box) |sb| {
            try placed.append(self.arena, .{ .x = sup_x, .y = shift_up, .box = sb });
            total_w = @max(total_w, sup_x + sb.width + after);
        }
        if (sub_box) |sb| {
            try placed.append(self.arena, .{ .x = sub_x, .y = -shift_down, .box = sb });
            total_w = @max(total_w, sub_x + sb.width + after);
        }
        var out = Box.fromHBox(placed.items);
        out.width = total_w;
        return out;
    }

    /// Computes OpenType MATH cut-in kerning between `base_gid` and `script_gid`.
    fn scriptKern(self: *const Engine, base_gid: u16, script_gid: u16, is_sup: bool, script_y: f32, script: Box, style: MathStyle) f32 {
        const base_sc = self.math_face.scale(self.emSize(style));
        const scr_sc = self.math_face.scale(self.emSize(if (is_sup) style.sup() else style.sub()));
        if (base_sc <= 0 or scr_sc <= 0) return 0;
        const base_corner: mt_mod.Corner = if (is_sup) .top_right else .bottom_right;
        const scr_corner: mt_mod.Corner = if (is_sup) .bottom_left else .top_left;
        const h1 = if (is_sup) script_y - script.depth else script_y + script.height;
        const b_h: i16 = @intFromFloat(std.math.clamp(h1 / base_sc, -30000, 30000));
        const s_h: i16 = @intFromFloat(std.math.clamp((h1 - script_y) / scr_sc, -30000, 30000));
        const bk = @as(f32, @floatFromInt(self.mt.mathKern(base_gid, base_corner, b_h))) * base_sc;
        const sk = if (script_gid != 0) @as(f32, @floatFromInt(self.mt.mathKern(script_gid, scr_corner, s_h))) * scr_sc else 0;
        return bk + sk;
    }

    fn layoutLimits(self: *Engine, base: Box, sup_box: ?Box, sub_box: ?Box, style: MathStyle) Error!Box {
        const c = &self.mt.constants;
        var max_w = base.width;
        if (sup_box) |sb| max_w = @max(max_w, sb.width);
        if (sub_box) |sb| max_w = @max(max_w, sb.width);

        var placed: std.ArrayList(PlacedBox) = .empty;
        try placed.append(self.arena, .{ .x = (max_w - base.width) * 0.5, .y = 0, .box = base });

        if (sup_box) |sb| {
            const gap = self.du(c.upper_limit_gap_min, style);
            const rise = self.du(c.upper_limit_baseline_rise_min, style);
            const y = @max(base.height + gap + sb.depth, base.height + rise);
            try placed.append(self.arena, .{ .x = (max_w - sb.width) * 0.5 + base.italic * 0.5, .y = y, .box = sb });
        }
        if (sub_box) |sb| {
            const gap = self.du(c.lower_limit_gap_min, style);
            const drop = self.du(c.lower_limit_baseline_drop_min, style);
            const y = -@max(base.depth + gap + sb.height, base.depth + drop);
            try placed.append(self.arena, .{ .x = (max_w - sb.width) * 0.5 - base.italic * 0.5, .y = y, .box = sb });
        }
        var out = Box.fromHBox(placed.items);
        out.width = max_w;
        return out;
    }

    fn layoutSideset(self: *Engine, ss: @FieldType(Node, "sideset"), style: MathStyle) Error!Box {
        const right = try self.layoutScripts(ss.base, ss.right_sup, ss.right_sub, .nolimits, style);
        const phantom_base = try self.arena.create(Node);
        phantom_base.* = .{ .phantom = .{ .body = ss.base, .horiz = false, .vert = true } };
        const left = try self.layoutScripts(phantom_base, ss.left_sup, ss.left_sub, .nolimits, style);
        const placed = try self.arena.dupe(PlacedBox, &.{
            .{ .x = 0, .y = 0, .box = left },
            .{ .x = left.width, .y = 0, .box = right },
        });
        return Box.fromHBox(placed);
    }

    // ------------------------------------------------------------ Fractions (Rule 15 + OpenType MATH)

    fn layoutFrac(self: *Engine, f: @FieldType(Node, "frac"), style: MathStyle) Error!Box {
        const eff = f.style_override orelse style;
        const display = eff.isDisplay();
        const num = try self.layoutNode(f.num, eff.num());
        const den = try self.layoutNode(f.den, eff.den());
        const c = &self.mt.constants;
        const axis = self.axisHeight(eff);
        const theta: f32 = if (f.rule_thickness_em) |r|
            r * self.emSize(eff)
        else
            self.ruleThickness(eff);

        const w = @max(num.width, den.width);
        var u: f32 = 0;
        var v: f32 = 0;

        if (theta > 0) {
            u = self.du(if (display) c.fraction_numerator_display_style_shift_up else c.fraction_numerator_shift_up, eff);
            v = self.du(if (display) c.fraction_denominator_display_style_shift_down else c.fraction_denominator_shift_down, eff);
            const ngap = self.du(if (display) c.fraction_num_display_style_gap_min else c.fraction_numerator_gap_min, eff);
            const dgap = self.du(if (display) c.fraction_denom_display_style_gap_min else c.fraction_denominator_gap_min, eff);
            u = @max(u, axis + theta * 0.5 + ngap + num.depth);
            v = @max(v, -axis + theta * 0.5 + dgap + den.height);
        } else {
            u = self.du(if (display) c.stack_top_display_style_shift_up else c.stack_top_shift_up, eff);
            v = self.du(if (display) c.stack_bottom_display_style_shift_down else c.stack_bottom_shift_down, eff);
            const sgap = self.du(if (display) c.stack_display_style_gap_min else c.stack_gap_min, eff);
            const cur = (u - num.depth) - (den.height - v);
            if (cur < sgap) {
                const add = (sgap - cur) * 0.5;
                u += add;
                v += add;
            }
        }

        const pad = self.emSize(eff) * 0.08; // slight side padding like TeX nulldelimiterspace
        const num_x: f32 = switch (f.num_align) {
            .left => 0,
            .right => w - num.width,
            .center => (w - num.width) * 0.5,
        };
        var placed: std.ArrayList(PlacedBox) = .empty;
        try placed.append(self.arena, .{ .x = pad + num_x, .y = u, .box = num });
        try placed.append(self.arena, .{ .x = pad + (w - den.width) * 0.5, .y = -v, .box = den });
        if (theta > 0) {
            const bar: Box = .{ .width = w, .height = theta * 0.5, .depth = theta * 0.5, .content = .{ .rule = .{} } };
            try placed.append(self.arena, .{ .x = pad, .y = axis, .box = bar });
        }
        var inner = Box.fromHBox(placed.items);
        inner.width = w + pad * 2;

        if (f.left_delim != 0 or f.right_delim != 0) {
            const target = 2.0 * @max(inner.height - axis, inner.depth + axis);
            var wrap: std.ArrayList(PlacedBox) = .empty;
            var x: f32 = 0;
            if (f.left_delim != 0) {
                const lb = try self.stretchVertical(f.left_delim, target, eff);
                try wrap.append(self.arena, .{ .x = x, .y = 0, .box = lb });
                x += lb.width;
            }
            try wrap.append(self.arena, .{ .x = x, .y = 0, .box = inner });
            x += inner.width;
            if (f.right_delim != 0) {
                const rb = try self.stretchVertical(f.right_delim, target, eff);
                try wrap.append(self.arena, .{ .x = x, .y = 0, .box = rb });
                x += rb.width;
            }
            var res = Box.fromHBox(wrap.items);
            res.width = x;
            return res;
        }
        return inner;
    }

    // ------------------------------------------------------------ Radicals (Rule 11 + OpenType MATH)

    fn layoutRadical(self: *Engine, body_node: *const Node, deg_node: ?*const Node, style: MathStyle) Error!Box {
        const body = try self.layoutNode(body_node, style.cramp());
        const c = &self.mt.constants;
        const theta = @max(self.du(c.radical_rule_thickness, style), 0.4);
        const gap = self.du(if (style.isDisplay()) c.radical_display_style_vertical_gap else c.radical_vertical_gap, style);
        const extra_asc = self.du(c.radical_extra_ascender, style);
        const target_h = body.height + body.depth + gap + theta;

        const surd = try self.stretchVerticalRaw(0x221A, target_h, style);
        const surd_total = surd.height + surd.depth;
        const clr = if (surd_total > target_h) gap + (surd_total - target_h) * 0.5 else gap;
        // Align the top of the surd glyph with the top of the vinculum bar.
        const bar_top = body.height + clr + theta;
        const surd_y = bar_top - surd.height;

        var placed: std.ArrayList(PlacedBox) = .empty;
        var x: f32 = 0;

        if (deg_node) |dn| {
            const deg = try self.layoutNode(dn, .scriptscript);
            const kb = self.du(c.radical_kern_before_degree, style);
            const ka = self.du(c.radical_kern_after_degree, style);
            const pct: f32 = @as(f32, @floatFromInt(c.radical_degree_bottom_raise_percent)) / 100.0;
            const surd_bottom = surd_y - surd.depth;
            const deg_y = surd_bottom + pct * surd_total + deg.depth;
            x += @max(0, kb);
            try placed.append(self.arena, .{ .x = x, .y = deg_y, .box = deg });
            x = @max(0, x + deg.width + ka);
        }

        try placed.append(self.arena, .{ .x = x, .y = surd_y, .box = surd });
        const body_x = x + surd.width;
        try placed.append(self.arena, .{ .x = body_x, .y = 0, .box = body });
        const bar: Box = .{ .width = body.width + theta * 0.5, .height = theta, .depth = 0, .content = .{ .rule = .{} } };
        try placed.append(self.arena, .{ .x = body_x - theta * 0.5, .y = bar_top - theta, .box = bar });

        var out = Box.fromHBox(placed.items);
        out.height = @max(out.height, bar_top + extra_asc);
        return out;
    }

    // ------------------------------------------------------------ Delimiters & stretchy glyphs

    fn layoutDelimited(self: *Engine, left_cp: u21, right_cp: u21, items: []const ast.DelimItem, style: MathStyle) Error!Box {
        var boxes: std.ArrayList(Box) = .empty;
        var max_h: f32 = 0;
        var max_d: f32 = 0;
        for (items) |it| {
            if (it == .node) {
                const b = try self.layoutNode(&it.node, style);
                max_h = @max(max_h, b.height);
                max_d = @max(max_d, b.depth);
                try boxes.append(self.arena, b);
            } else {
                try boxes.append(self.arena, Box.empty);
            }
        }

        const axis = self.axisHeight(style);
        const max_dist = @max(max_h - axis, max_d + axis);
        const min_h = self.du(self.mt.constants.delimited_sub_formula_min_height, style);
        const target = @max(2.0 * max_dist, @min(min_h, self.emSize(style) * 1.1));

        var placed: std.ArrayList(PlacedBox) = .empty;
        var x: f32 = 0;
        if (left_cp != 0) {
            const lb = try self.stretchVertical(left_cp, target, style);
            try placed.append(self.arena, .{ .x = x, .y = 0, .box = lb });
            x += lb.width;
        }
        for (items, 0..) |it, i| {
            if (it == .middle) {
                if (it.middle != 0) {
                    const mb = try self.stretchVertical(it.middle, target, style);
                    x += self.emSize(style) * (2.0 / 18.0);
                    try placed.append(self.arena, .{ .x = x, .y = 0, .box = mb });
                    x += mb.width + self.emSize(style) * (2.0 / 18.0);
                }
            } else {
                try placed.append(self.arena, .{ .x = x, .y = 0, .box = boxes.items[i] });
                x += boxes.items[i].width;
            }
        }
        if (right_cp != 0) {
            const rb = try self.stretchVertical(right_cp, target, style);
            try placed.append(self.arena, .{ .x = x, .y = 0, .box = rb });
            x += rb.width;
        }
        var out = Box.fromHBox(placed.items);
        out.width = x;
        return out;
    }

    fn layoutSizedDelim(self: *Engine, cp: u21, size: ast.DelimSize, style: MathStyle) Error!Box {
        if (cp == 0) return Box.empty;
        const em = self.emSize(style);
        const target: f32 = switch (size) {
            .big => 1.2 * em,
            .Big => 1.8 * em,
            .bigg => 2.4 * em,
            .Bigg => 3.0 * em,
        };
        return self.stretchVertical(cp, target, style);
    }

    /// Stretches `cp` vertically to at least `target` DIPs and centers it on the math axis.
    fn stretchVertical(self: *Engine, cp: u21, target: f32, style: MathStyle) Error!Box {
        const raw = try self.stretchVerticalRaw(cp, target, style);
        const axis = self.axisHeight(style);
        const dy = axis - (raw.height - raw.depth) * 0.5;
        if (@abs(dy) < 0.01) return raw;
        const placed = try self.arena.dupe(PlacedBox, &.{.{ .x = 0, .y = dy, .box = raw }});
        var out = Box.fromHBox(placed);
        out.width = raw.width;
        out.italic = raw.italic;
        return out;
    }

    /// Stretches `cp` vertically using `MathVariants` variants or `GlyphAssembly` without axis re-centering.
    fn stretchVerticalRaw(self: *Engine, cp: u21, target: f32, style: MathStyle) Error!Box {
        if (!self.math_face.has(cp)) return self.charBox(cp, .rm, true, style);
        const base_gid = try self.math_face.glyphIndex(cp);
        if (base_gid == 0) return self.charBox(cp, .rm, true, style);

        const sz = self.emSize(style);
        const sc = self.math_face.scale(sz);
        // Guard zero/non-positive font scale so `target / sc` cannot produce Inf/NaN.
        if (!(sc > 0)) return self.mathGlyphBox(base_gid, style);
        const target_du = target / sc;

        var vbuf: [32]mt_mod.Variant = undefined;
        var pbuf: [16]mt_mod.Part = undefined;
        const cons = self.mt.construction(base_gid, true, &vbuf, &pbuf) orelse
            return self.mathGlyphBox(base_gid, style);

        for (cons.variants) |v| {
            if (@as(f32, @floatFromInt(v.advance)) >= target_du * 0.98) {
                return self.mathGlyphBox(v.glyph, style);
            }
        }

        if (cons.assembly) |asm_| {
            var pieces: [128]mt_mod.PlacedPiece = undefined;
            if (mt_mod.assembleGlyph(asm_, self.mt.minConnectorOverlap(), target_du, &pieces)) |built| {
                // Vertical assemblies grow upward from bottom to top.
                var placed: std.ArrayList(PlacedBox) = .empty;
                var max_w: f32 = 0;
                for (built.pieces) |pc| {
                    const gb = try self.mathGlyphBox(pc.glyph, style);
                    // Piece origin sits so its ink bottom is at `pc.pos * sc`.
                    const y = pc.pos * sc + gb.depth;
                    try placed.append(self.arena, .{ .x = 0, .y = y, .box = gb });
                    max_w = @max(max_w, gb.width);
                }
                var out = Box.fromHBox(placed.items);
                out.width = max_w;
                out.italic = @as(f32, @floatFromInt(built.italics_correction)) * sc;
                return out;
            }
        }

        if (cons.variants.len > 0) {
            return self.mathGlyphBox(cons.variants[cons.variants.len - 1].glyph, style);
        }
        return self.mathGlyphBox(base_gid, style);
    }

    /// Stretches `cp` horizontally to at least `target` DIPs using `MathVariants`.
    fn stretchHorizontal(self: *Engine, cp: u21, target: f32, style: MathStyle) Error!Box {
        if (!self.math_face.has(cp)) return self.charBox(cp, .rm, true, style);
        const base_gid = try self.math_face.glyphIndex(cp);
        if (base_gid == 0) return self.charBox(cp, .rm, true, style);

        const sz = self.emSize(style);
        const sc = self.math_face.scale(sz);
        // Guard zero/non-positive font scale so `target / sc` cannot produce Inf/NaN.
        if (!(sc > 0)) return self.mathGlyphBox(base_gid, style);
        const target_du = target / sc;

        var vbuf: [32]mt_mod.Variant = undefined;
        var pbuf: [16]mt_mod.Part = undefined;
        if (self.mt.construction(base_gid, false, &vbuf, &pbuf)) |cons| {
            for (cons.variants) |v| {
                if (@as(f32, @floatFromInt(v.advance)) >= target_du * 0.98) {
                    return self.mathGlyphBox(v.glyph, style);
                }
            }
            if (cons.assembly) |asm_| {
                var pieces: [128]mt_mod.PlacedPiece = undefined;
                if (mt_mod.assembleGlyph(asm_, self.mt.minConnectorOverlap(), target_du, &pieces)) |built| {
                    var placed: std.ArrayList(PlacedBox) = .empty;
                    for (built.pieces) |pc| {
                        const gb = try self.mathGlyphBox(pc.glyph, style);
                        try placed.append(self.arena, .{ .x = pc.pos * sc, .y = 0, .box = gb });
                    }
                    var out = Box.fromHBox(placed.items);
                    out.width = @max(out.width, built.advance * sc);
                    return out;
                }
            }
            if (cons.variants.len > 0) {
                return self.mathGlyphBox(cons.variants[cons.variants.len - 1].glyph, style);
            }
        }

        // Synthesized fallback for stretchy arrows if the font lacks a horizontal assembly.
        return self.synthHorizontalArrow(cp, target, style);
    }

    fn synthHorizontalArrow(self: *Engine, cp: u21, target: f32, style: MathStyle) Error!Box {
        const base = try self.charBox(cp, .rm, true, style);
        if (base.width >= target) return base;
        const axis = self.axisHeight(style);
        const theta = self.ruleThickness(style);
        const is_double = cp == 0x21D0 or cp == 0x21D2 or cp == 0x21D4 or cp == '=';
        const has_left = cp == 0x2190 or cp == 0x2194 or cp == 0x21D0 or cp == 0x21D4 or cp == 0x21A9 or cp == 0x219E;
        const has_right = cp == 0x2192 or cp == 0x2194 or cp == 0x21D2 or cp == 0x21D4 or cp == 0x21AA or cp == 0x21A6 or cp == 0x21A0;
        if (!has_left and !has_right and cp != '=') return base;

        var placed: std.ArrayList(PlacedBox) = .empty;
        const bar_w = @max(0, target - (if (has_left) base.width * 0.45 else 0) - (if (has_right) base.width * 0.45 else 0));
        const bar_x = if (has_left) base.width * 0.45 else 0;
        if (is_double) {
            const sep = theta * 2.2;
            const bar: Box = .{ .width = bar_w, .height = theta * 0.5, .depth = theta * 0.5, .content = .{ .rule = .{} } };
            try placed.append(self.arena, .{ .x = bar_x, .y = axis + sep * 0.5, .box = bar });
            try placed.append(self.arena, .{ .x = bar_x, .y = axis - sep * 0.5, .box = bar });
        } else {
            const bar: Box = .{ .width = bar_w, .height = theta * 0.5, .depth = theta * 0.5, .content = .{ .rule = .{} } };
            try placed.append(self.arena, .{ .x = bar_x, .y = axis, .box = bar });
        }
        if (has_left) {
            const lcp: u21 = if (is_double) 0x21D0 else 0x2190;
            const lb = try self.charBox(lcp, .rm, true, style);
            try placed.append(self.arena, .{ .x = 0, .y = 0, .box = lb });
        }
        if (has_right) {
            const rcp: u21 = if (is_double) 0x21D2 else 0x2192;
            const rb = try self.charBox(rcp, .rm, true, style);
            try placed.append(self.arena, .{ .x = target - rb.width, .y = 0, .box = rb });
        }
        var out = Box.fromHBox(placed.items);
        out.width = target;
        return out;
    }

    // ------------------------------------------------------------ Accents, lines, overset, xarrows

    fn layoutAccent(self: *Engine, base_node: *const Node, acc_cp: u21, stretchy: bool, below: bool, style: MathStyle) Error!Box {
        var base = try self.layoutNode(base_node, style.cramp());
        // Apply `dtls` dotless form on single-character base under a top accent.
        if (!below and base.math_gid != 0) {
            const dt = self.mt.dotlessGlyph(base.math_gid);
            if (dt != base.math_gid) base = try self.mathGlyphBox(dt, style.cramp());
        }

        const c = &self.mt.constants;
        const sc = self.math_face.scale(self.emSize(style));
        var acc: Box = undefined;

        if (stretchy) {
            acc = try self.stretchHorizontal(acc_cp, base.width, style);
        } else {
            acc = try self.charBox(acc_cp, .rm, true, style);
            if (!below and acc.math_gid != 0 and base.height > self.du(c.flattened_accent_base_height, style)) {
                const fl = self.mt.flattenedAccent(acc.math_gid);
                if (fl != acc.math_gid) acc = try self.mathGlyphBox(fl, style);
            }
        }

        // Horizontal alignment via topAccentAttachment (OpenType MATH).
        const base_attach: f32 = if (!below and base.math_gid != 0)
            if (self.mt.topAccentAttachment(base.math_gid)) |ta| @as(f32, @floatFromInt(ta)) * sc else base.width * 0.5
        else
            base.width * 0.5;
        const acc_attach: f32 = if (!below and acc.math_gid != 0)
            if (self.mt.topAccentAttachment(acc.math_gid)) |ta| @as(f32, @floatFromInt(ta)) * sc else acc.width * 0.5
        else
            acc.width * 0.5;
        const acc_x = base_attach - acc_attach;

        // Vertical placement.
        var acc_y: f32 = 0;
        if (below) {
            const gap = self.du(c.underbar_vertical_gap, style);
            const ink_top = try self.boxInkTop(&acc);
            acc_y = -(base.depth + gap + ink_top);
        } else if (stretchy) {
            const gap = self.du(c.overbar_vertical_gap, style);
            const ink_bottom = try self.boxInkBottom(&acc);
            acc_y = base.height + gap - ink_bottom;
        } else {
            const abh = self.du(c.accent_base_height, style);
            acc_y = @max(0, base.height - abh);
            // Guard against non-combining accent glyphs whose ink sits near the baseline.
            if (acc.math_gid != 0) {
                const gb = try self.math_face.glyphBox(acc.math_gid);
                const ink_bottom = -@as(f32, @floatFromInt(gb.descent)) * sc;
                if (ink_bottom + acc_y < base.height + self.emSize(style) * 0.04) {
                    acc_y = base.height + self.emSize(style) * 0.08 - ink_bottom;
                }
            }
        }

        // Keep leftmost x >= 0 if a wide accent overhangs left of base.
        const shift_x = @max(0, -acc_x);
        const placed = try self.arena.dupe(PlacedBox, &.{
            .{ .x = shift_x, .y = 0, .box = base },
            .{ .x = shift_x + acc_x, .y = acc_y, .box = acc },
        });
        var out = Box.fromHBox(placed);
        out.width = @max(out.width, shift_x + base.width);
        out.italic = base.italic;
        return out;
    }

    fn boxInkBottom(self: *const Engine, box: *const Box) Error!f32 {
        return switch (box.content) {
            .glyph => |g| -@as(f32, @floatFromInt((try g.face.glyphBox(g.gid)).descent)) * g.face.scale(g.size),
            .hbox => |items| blk: {
                var lo: f32 = std.math.inf(f32);
                for (items) |*p| lo = @min(lo, p.y + try self.boxInkBottom(&p.box));
                break :blk if (std.math.isFinite(lo)) lo else -box.depth;
            },
            .color => |col| self.boxInkBottom(col.inner),
            else => -box.depth,
        };
    }

    fn boxInkTop(self: *const Engine, box: *const Box) Error!f32 {
        return switch (box.content) {
            .glyph => |g| @as(f32, @floatFromInt((try g.face.glyphBox(g.gid)).ascent)) * g.face.scale(g.size),
            .hbox => |items| blk: {
                var hi: f32 = -std.math.inf(f32);
                for (items) |*p| hi = @max(hi, p.y + try self.boxInkTop(&p.box));
                break :blk if (std.math.isFinite(hi)) hi else box.height;
            },
            .color => |col| self.boxInkTop(col.inner),
            else => box.height,
        };
    }

    fn layoutOverUnderLine(self: *Engine, base_node: *const Node, over: bool, style: MathStyle) Error!Box {
        const base = try self.layoutNode(base_node, if (over) style.cramp() else style);
        const c = &self.mt.constants;
        if (over) {
            const theta = @max(self.du(c.overbar_rule_thickness, style), 0.4);
            const gap = self.du(c.overbar_vertical_gap, style);
            const asc = self.du(c.overbar_extra_ascender, style);
            const bar: Box = .{ .width = base.width, .height = theta, .depth = 0, .content = .{ .rule = .{} } };
            const y = base.height + gap;
            const placed = try self.arena.dupe(PlacedBox, &.{
                .{ .x = 0, .y = 0, .box = base },
                .{ .x = 0, .y = y, .box = bar },
            });
            var out = Box.fromHBox(placed);
            out.height = y + theta + asc;
            return out;
        } else {
            const theta = @max(self.du(c.underbar_rule_thickness, style), 0.4);
            const gap = self.du(c.underbar_vertical_gap, style);
            const desc = self.du(c.underbar_extra_descender, style);
            const bar: Box = .{ .width = base.width, .height = 0, .depth = theta, .content = .{ .rule = .{} } };
            const y = -(base.depth + gap);
            const placed = try self.arena.dupe(PlacedBox, &.{
                .{ .x = 0, .y = 0, .box = base },
                .{ .x = 0, .y = y, .box = bar },
            });
            var out = Box.fromHBox(placed);
            out.depth = base.depth + gap + theta + desc;
            return out;
        }
    }

    fn layoutOverUnderSet(self: *Engine, base_node: *const Node, over_node: ?*const Node, under_node: ?*const Node, style: MathStyle) Error!Box {
        const base = try self.layoutNode(base_node, style);
        const over_b: ?Box = if (over_node) |n| try self.layoutNode(n, style.sup()) else null;
        const under_b: ?Box = if (under_node) |n| try self.layoutNode(n, style.sub()) else null;
        return self.layoutLimits(base, over_b, under_b, style);
    }

    fn layoutXArrow(self: *Engine, cp: u21, above_node: *const Node, below_node: ?*const Node, style: MathStyle) Error!Box {
        const above = try self.layoutNode(above_node, style.sup());
        const below: ?Box = if (below_node) |bn| try self.layoutNode(bn, style.sub()) else null;
        const pad = self.emSize(style) * 0.55;
        const min_w = self.emSize(style) * 1.4;
        const label_w = @max(above.width, if (below) |b| b.width else 0);
        const arrow_w = @max(min_w, label_w + pad * 2);
        const arrow = try self.stretchHorizontal(cp, arrow_w, style);

        const c = &self.mt.constants;
        const above_gap = self.du(c.stretch_stack_gap_above_min, style);
        const below_gap = self.du(c.stretch_stack_gap_below_min, style);
        const w = @max(arrow.width, label_w);

        var placed: std.ArrayList(PlacedBox) = .empty;
        try placed.append(self.arena, .{ .x = (w - arrow.width) * 0.5, .y = 0, .box = arrow });
        if (above.width > 0 or above.height > 0) {
            const ay = arrow.height + above_gap + above.depth;
            try placed.append(self.arena, .{ .x = (w - above.width) * 0.5, .y = ay, .box = above });
        }
        if (below) |b| {
            const by = -(arrow.depth + below_gap + b.height);
            try placed.append(self.arena, .{ .x = (w - b.width) * 0.5, .y = by, .box = b });
        }
        var out = Box.fromHBox(placed.items);
        out.width = w;
        return out;
    }

    // ------------------------------------------------------------ Text mode (`\text{...}`)

    fn textFaceFor(self: *const Engine, style: ast.TextStyle) *font.Face {
        return switch (style) {
            .normal, .rm => self.text_faces.regular,
            .bf => self.text_faces.bold,
            .it => self.text_faces.italic,
            .sf => self.text_faces.sans,
            .tt => self.text_faces.mono,
        };
    }

    fn layoutText(self: *Engine, items: []const ast.TextItem, text_style: ast.TextStyle, style: MathStyle) Error!Box {
        var placed: std.ArrayList(PlacedBox) = .empty;
        var x: f32 = 0;
        const sz = self.emSize(style);
        const face = self.textFaceFor(text_style);

        for (items) |it| switch (it) {
            .utf8 => |s| {
                const b = try self.shapeTextRun(face, s, sz);
                try placed.append(self.arena, .{ .x = x, .y = 0, .box = b });
                x += b.width;
            },
            .math => |m| {
                const b = try self.layoutNode(m, style);
                try placed.append(self.arena, .{ .x = x, .y = 0, .box = b });
                x += b.width;
            },
            .styled => |st| {
                const b = try self.layoutText(st.items, st.style, style);
                try placed.append(self.arena, .{ .x = x, .y = 0, .box = b });
                x += b.width;
            },
            .colored => |col| {
                const inner = try self.arena.create(Box);
                inner.* = try self.layoutText(col.items, text_style, style);
                const cb: Box = .{
                    .width = inner.width,
                    .height = inner.height,
                    .depth = inner.depth,
                    .content = .{ .color = .{ .color = col.color, .inner = inner } },
                };
                try placed.append(self.arena, .{ .x = x, .y = 0, .box = cb });
                x += cb.width;
            },
            .space => |em| x += em * sz,
        };
        var out = Box.fromHBox(placed.items);
        out.width = x;
        return out;
    }

    fn shapeTextRun(self: *Engine, face: *font.Face, utf8: []const u8, size: f32) Error!Box {
        if (utf8.len == 0) return Box.empty;
        var placed: std.ArrayList(PlacedBox) = .empty;
        var x: f32 = 0;
        var cur_face: *font.Face = face;
        var run_u16: std.ArrayList(u16) = .empty;

        const flushRun = struct {
            fn f(eng: *Engine, f_cur: *const font.Face, units: []const u16, sz: f32, out_list: *std.ArrayList(PlacedBox), cur_x: *f32) Error!void {
                if (units.len == 0) return;
                const shaped = try font.shape(eng.fonts, eng.arena, f_cur, units, sz, .{});
                var w: f32 = 0;
                for (shaped.advances) |a| w += a;
                const sc = f_cur.scale(sz);
                var h: f32 = 0;
                var d: f32 = 0;
                for (shaped.glyphs) |gid| {
                    const gb = try f_cur.glyphBox(gid);
                    h = @max(h, @as(f32, @floatFromInt(gb.ascent)) * sc);
                    d = @max(d, @as(f32, @floatFromInt(gb.descent)) * sc);
                }
                const b: Box = .{
                    .width = w,
                    .height = h,
                    .depth = d,
                    .content = .{ .shaped = .{
                        .face = f_cur,
                        .size = sz,
                        .glyphs = shaped.glyphs,
                        .advances = shaped.advances,
                        .offsets = shaped.offsets,
                    } },
                };
                try out_list.append(eng.arena, .{ .x = cur_x.*, .y = 0, .box = b });
                cur_x.* += w;
            }
        }.f;

        var it = std.unicode.Utf8View.initUnchecked(utf8).iterator();
        while (it.nextCodepoint()) |cp| {
            var next_face = face;
            if (!face.has(cp)) {
                const sub_opt: ?*font.Face = if (self.math_face.has(cp))
                    self.math_face
                else if (isMathSymbolCodepoint(cp))
                    try self.findMathFallback(cp)
                else
                    try self.fonts.faceFor(face, cp, @intCast(face.font.weight()), .normal, null);
                if (sub_opt) |sub| {
                    next_face = sub;
                    diag.reportFallback(
                        self.diagnostics,
                        .font_substitution,
                        .unknown,
                        "'{s}' has no glyph for U+{X:0>4}",
                        .{ face.family, cp },
                        "drawn with '{s}'",
                        .{sub.family},
                    );
                }
            }
            if (next_face != cur_face) {
                try flushRun(self, cur_face, run_u16.items, size, &placed, &x);
                run_u16.clearRetainingCapacity();
                cur_face = next_face;
            }
            if (cp >= 0x10000) {
                const v = cp - 0x10000;
                try run_u16.append(self.arena, @intCast(0xD800 + (v >> 10)));
                try run_u16.append(self.arena, @intCast(0xDC00 + (v & 0x3FF)));
            } else {
                try run_u16.append(self.arena, @intCast(cp));
            }
        }
        try flushRun(self, cur_face, run_u16.items, size, &placed, &x);
        var out = Box.fromHBox(placed.items);
        out.width = x;
        return out;
    }

    // ------------------------------------------------------------ Boxes, cancels, \not

    fn layoutColorBox(self: *Engine, bg: draw.Color, border: ?draw.Color, body_node: *const Node, style: MathStyle) Error!Box {
        const body = try self.layoutNode(body_node, style);
        const pad = self.emSize(style) * 0.2;
        const sw = if (border != null) self.ruleThickness(style) else 0;
        const total_w = body.width + (pad + sw) * 2;
        const total_h = body.height + pad + sw;
        const total_d = body.depth + pad + sw;
        const bg_box: Box = .{
            .width = total_w,
            .height = total_h,
            .depth = total_d,
            .content = .{ .rect = .{ .fill = bg, .stroke = border, .stroke_width = sw, .kind = .solid_box } },
        };
        const placed = try self.arena.dupe(PlacedBox, &.{
            .{ .x = 0, .y = 0, .box = bg_box },
            .{ .x = pad + sw, .y = 0, .box = body },
        });
        return Box.fromHBox(placed);
    }

    fn layoutBoxed(self: *Engine, body_node: *const Node, kind: ast.BoxKind, style: MathStyle) Error!Box {
        const body = try self.layoutNode(body_node, style);
        const pad = self.emSize(style) * (if (kind == .angl) @as(f32, 0.12) else 0.25);
        const sw = self.ruleThickness(style);
        const w = body.width + (if (kind == .angl) pad * 1.5 + sw else (pad + sw) * 2);
        const h = body.height + pad + sw;
        const d = body.depth + (if (kind == .angl) @as(f32, 0) else pad + sw);
        const frame: Box = .{
            .width = w,
            .height = h,
            .depth = d,
            .content = .{ .rect = .{ .stroke_width = sw, .kind = if (kind == .angl) .angl else .fbox } },
        };
        const bx = if (kind == .angl) pad * 0.4 else pad + sw;
        const placed = try self.arena.dupe(PlacedBox, &.{
            .{ .x = 0, .y = 0, .box = frame },
            .{ .x = bx, .y = 0, .box = body },
        });
        return Box.fromHBox(placed);
    }

    fn layoutCancel(self: *Engine, body_node: *const Node, kind: ast.CancelKind, to_node: ?*const Node, style: MathStyle) Error!Box {
        const body = try self.layoutNode(body_node, style);
        const sw = self.ruleThickness(style);
        const em = self.emSize(style);
        const pad_y = if (to_node != null) em * 0.12 else 0;
        const pad_x = if (to_node != null) em * 0.12 else 0;
        const overlay: Box = .{
            .width = body.width + pad_x * 2,
            .height = body.height + pad_y,
            .depth = body.depth + pad_y,
            .content = .{ .cancel = .{ .kind = kind, .stroke_width = sw } },
        };
        if (to_node) |tn| {
            const val = try self.layoutNode(tn, style.sup());
            const placed = try self.arena.dupe(PlacedBox, &.{
                .{ .x = pad_x, .y = 0, .box = body },
                .{ .x = 0, .y = 0, .box = overlay },
                .{ .x = overlay.width + em * 0.06, .y = overlay.height - val.height * 0.4, .box = val },
            });
            return Box.fromHBox(placed);
        }
        const placed = try self.arena.dupe(PlacedBox, &.{
            .{ .x = 0, .y = 0, .box = body },
            .{ .x = 0, .y = 0, .box = overlay },
        });
        return Box.fromHBox(placed);
    }

    fn layoutNot(self: *Engine, body_node: *const Node, style: MathStyle) Error!Box {
        const body = try self.layoutNode(body_node, style);
        const slash = try self.charBox('/', .rm, true, style);
        const placed = try self.arena.dupe(PlacedBox, &.{
            .{ .x = 0, .y = 0, .box = body },
            .{ .x = (body.width - slash.width) * 0.5, .y = 0, .box = slash },
        });
        var out = Box.fromHBox(placed);
        out.width = body.width;
        return out;
    }

    // ------------------------------------------------------------ Arrays, matrices, cases, align

    fn layoutArray(self: *Engine, arr: @FieldType(Node, "array"), style: MathStyle) Error!Box {
        if (arr.rows.len == 0) return Box.empty;
        const cell_style: MathStyle = if (arr.script_size)
            .script
        else if (arr.display_cells)
            .display
        else
            .text;

        const em = self.emSize(cell_style);
        const is_align = arr.kind == .aligned or arr.kind == .@"align" or arr.kind == .split;

        var num_cols: usize = arr.cols.len;
        for (arr.rows) |r| num_cols = @max(num_cols, r.cells.len);
        if (num_cols == 0) num_cols = 1;

        const col_w = try self.arena.alloc(f32, num_cols);
        @memset(col_w, 0);
        const cell_boxes = try self.arena.alloc([]Box, arr.rows.len);
        const row_h = try self.arena.alloc(f32, arr.rows.len);
        const row_d = try self.arena.alloc(f32, arr.rows.len);
        const tag_boxes = try self.arena.alloc(?Box, arr.rows.len);
        @memset(tag_boxes, null);

        const strut_h = em * (if (arr.script_size) @as(f32, 0.65) else 0.84);
        const strut_d = em * (if (arr.script_size) @as(f32, 0.25) else 0.36);

        for (arr.rows, 0..) |row, ri| {
            const cbs = try self.arena.alloc(Box, row.cells.len);
            var h = strut_h;
            var d = strut_d;
            for (row.cells, 0..) |cell, ci| {
                // In `align`/`aligned`/`split`, odd columns (left-aligned, e.g. `&= x`) prepend
                // an empty ord atom so leading relations/bins get proper spacing!
                var b: Box = undefined;
                if (is_align and (ci % 2 == 1) and cell.* == .group and cell.group.items.len > 0) {
                    const first_cls = nodeClass(&cell.group.items[0]);
                    if (first_cls == .rel or first_cls == .bin) {
                        var ext = try self.arena.alloc(Node, cell.group.items.len + 1);
                        ext[0] = .{ .group = .{ .items = &.{}, .class = .ord } };
                        @memcpy(ext[1..], cell.group.items);
                        b = try self.layoutList(ext, cell_style);
                    } else {
                        b = try self.layoutNode(cell, cell_style);
                    }
                } else {
                    b = try self.layoutNode(cell, cell_style);
                }
                cbs[ci] = b;
                col_w[ci] = @max(col_w[ci], b.width);
                h = @max(h, b.height);
                d = @max(d, b.depth);
            }
            cell_boxes[ri] = cbs;
            row_h[ri] = h;
            row_d[ri] = d;

            if (row.tag) |tn| {
                const tb = try self.layoutNode(tn, .text);
                if (row.tag_starred) {
                    tag_boxes[ri] = tb;
                } else {
                    const lp = try self.charBox('(', .rm, true, .text);
                    const rp = try self.charBox(')', .rm, true, .text);
                    const tp = try self.arena.dupe(PlacedBox, &.{
                        .{ .x = 0, .y = 0, .box = lp },
                        .{ .x = lp.width, .y = 0, .box = tb },
                        .{ .x = lp.width + tb.width, .y = 0, .box = rp },
                    });
                    tag_boxes[ri] = Box.fromHBox(tp);
                }
            } else if (arr.numbered and !row.suppress_number) {
                self.eq_number += 1;
                var nbuf: [16]u8 = undefined;
                const s = std.fmt.bufPrint(&nbuf, "({d})", .{self.eq_number}) catch "(?)";
                tag_boxes[ri] = try self.shapeTextRun(self.text_faces.regular, s, self.emSize(.text));
            }
        }

        // Compute column x-positions and total table width.
        const col_x = try self.arena.alloc(f32, num_cols);
        const theta = self.ruleThickness(style);
        const base_col_gap: f32 = switch (arr.kind) {
            .smallmatrix, .subarray => em * 0.45,
            .cases, .rcases => em * 1.0,
            .aligned, .@"align", .split => em * 1.5,
            else => em * 0.85,
        };
        const edge_pad: f32 = if (arr.kind == .array) em * 0.35 else 0;
        var cur_x: f32 = edge_pad;
        for (0..num_cols) |ci| {
            if (ci < arr.cols.len and arr.cols[ci].left_bar != .none) {
                cur_x += if (arr.cols[ci].left_double) theta * 4.0 else theta * 2.0;
                cur_x += edge_pad;
            }
            col_x[ci] = cur_x;
            cur_x += col_w[ci];
            if (ci < arr.cols.len and arr.cols[ci].right_bar != .none) {
                cur_x += edge_pad;
                cur_x += if (arr.cols[ci].right_double) theta * 4.0 else theta * 2.0;
            }
            if (ci + 1 < num_cols) {
                if (is_align and (ci % 2 == 0)) {
                    // Tight pair (right + left) at alignment point `&`.
                } else {
                    cur_x += base_col_gap;
                }
            }
        }
        cur_x += edge_pad;
        const table_w = cur_x;

        // Compute row baselines (y going downward from top row = 0, then center on axis).
        const row_y = try self.arena.alloc(f32, arr.rows.len);
        const row_gap = em * (if (arr.script_size) @as(f32, 0.15) else if (is_align or arr.kind == .gather) @as(f32, 0.30) else 0.20);
        var cur_y: f32 = 0;
        for (arr.rows, 0..) |row, ri| {
            if (ri > 0) {
                const prev = arr.rows[ri - 1];
                const hline_extra: f32 = if (row.hline_before != .none) em * 0.35 else 0;
                cur_y -= row_d[ri - 1] + row_gap + prev.extra_gap_em * em + hline_extra + row_h[ri];
            }
            row_y[ri] = cur_y;
        }
        const top_y = row_h[0] + (if (arr.rows[0].hline_before != .none) em * 0.25 else 0);
        const bot_y = row_y[arr.rows.len - 1] - row_d[arr.rows.len - 1] - (if (arr.rows[arr.rows.len - 1].hline_after != .none) em * 0.25 else 0);
        const axis = self.axisHeight(style);
        const shift_y = axis - (top_y + bot_y) * 0.5;

        var placed: std.ArrayList(PlacedBox) = .empty;
        var max_tag_w: f32 = 0;
        for (tag_boxes) |tb| if (tb) |b| {
            max_tag_w = @max(max_tag_w, b.width);
        };
        const tag_gap = if (max_tag_w > 0) em * 2.0 else 0;

        for (arr.rows, 0..) |row, ri| {
            const ry = row_y[ri] + shift_y;
            if (row.hline_before != .none) {
                const hy = ry + row_h[ri] + row_gap * 0.4;
                const hrule: Box = .{ .width = table_w, .height = theta * 0.5, .depth = theta * 0.5, .content = .{ .rule = .{ .dashed = row.hline_before == .dashed } } };
                try placed.append(self.arena, .{ .x = 0, .y = hy, .box = hrule });
            }
            for (cell_boxes[ri], 0..) |cb, ci| {
                const ak: ast.ColAlign = if (ci < arr.cols.len)
                    arr.cols[ci].align_kind
                else if (is_align)
                    (if (ci % 2 == 0) .right else .left)
                else if (arr.kind == .multline)
                    (if (ri == 0) .left else if (ri + 1 == arr.rows.len) .right else .center)
                else
                    .center;
                const dx: f32 = switch (ak) {
                    .left => 0,
                    .right => col_w[ci] - cb.width,
                    .center => (col_w[ci] - cb.width) * 0.5,
                };
                try placed.append(self.arena, .{ .x = col_x[ci] + dx, .y = ry, .box = cb });
            }
            if (tag_boxes[ri]) |tb| {
                try placed.append(self.arena, .{ .x = table_w + tag_gap + (max_tag_w - tb.width), .y = ry, .box = tb });
            }
            if (row.hline_after != .none) {
                const hy = ry - row_d[ri] - row_gap * 0.4;
                const hrule: Box = .{ .width = table_w, .height = theta * 0.5, .depth = theta * 0.5, .content = .{ .rule = .{ .dashed = row.hline_after == .dashed } } };
                try placed.append(self.arena, .{ .x = 0, .y = hy, .box = hrule });
            }
        }

        // Draw vertical column bars for `array`.
        const vtop = top_y + shift_y;
        const vbot = bot_y + shift_y;
        for (arr.cols, 0..) |cs, ci| {
            if (ci >= num_cols) break;
            if (cs.left_bar != .none) {
                const bx = col_x[ci] - edge_pad - theta;
                const vrule: Box = .{ .width = theta, .height = vtop, .depth = -vbot, .content = .{ .rule = .{ .dashed = cs.left_bar == .dashed } } };
                try placed.append(self.arena, .{ .x = bx, .y = 0, .box = vrule });
                if (cs.left_double) try placed.append(self.arena, .{ .x = bx - theta * 2.5, .y = 0, .box = vrule });
            }
            if (cs.right_bar != .none) {
                const bx = col_x[ci] + col_w[ci] + edge_pad;
                const vrule: Box = .{ .width = theta, .height = vtop, .depth = -vbot, .content = .{ .rule = .{ .dashed = cs.right_bar == .dashed } } };
                try placed.append(self.arena, .{ .x = bx, .y = 0, .box = vrule });
                if (cs.right_double) try placed.append(self.arena, .{ .x = bx + theta * 2.5, .y = 0, .box = vrule });
            }
        }

        var inner = Box.fromHBox(placed.items);
        inner.width = @max(inner.width, table_w + tag_gap + max_tag_w);

        if (arr.left_delim != 0 or arr.right_delim != 0) {
            const target = 2.0 * @max(inner.height - axis, inner.depth + axis);
            var wrap: std.ArrayList(PlacedBox) = .empty;
            var x: f32 = 0;
            const dpad = em * 0.12;
            if (arr.left_delim != 0) {
                const lb = try self.stretchVertical(arr.left_delim, target, style);
                try wrap.append(self.arena, .{ .x = x, .y = 0, .box = lb });
                x += lb.width + dpad;
            }
            try wrap.append(self.arena, .{ .x = x, .y = 0, .box = inner });
            x += inner.width;
            if (arr.right_delim != 0) {
                x += dpad;
                const rb = try self.stretchVertical(arr.right_delim, target, style);
                try wrap.append(self.arena, .{ .x = x, .y = 0, .box = rb });
                x += rb.width;
            }
            var res = Box.fromHBox(wrap.items);
            res.width = x;
            return res;
        }
        return inner;
    }

    // ------------------------------------------------------------ Commutative Diagrams (`\begin{CD}`)

    fn layoutCD(self: *Engine, rows: []const ast.CdRow, min_w_em: f32, min_h_em: f32, style: MathStyle) Error!Box {
        if (rows.len == 0) return Box.empty;
        const cell_style: MathStyle = .display;
        const em = self.emSize(cell_style);
        const theta = self.ruleThickness(cell_style);
        const axis = self.axisHeight(cell_style);
        const min_h_arrow = em * min_w_em;
        const min_v_arrow = em * min_h_em;
        const label_pad_h = em * 0.45;
        const vlabel_gap = em * 0.25;
        const col_pad = em * 0.35;
        const row_gap = em * 0.35;

        var num_cols: usize = 0;
        for (rows) |r| num_cols = @max(num_cols, r.cells.len);
        if (num_cols == 0) return Box.empty;

        const MeasuredCell = struct {
            box: Box = Box.empty,
            first: ?Box = null,
            second: ?Box = null,
            shaft_w: f32 = 0,
        };
        const meas = try self.arena.alloc([]MeasuredCell, rows.len);
        const col_left = try self.arena.alloc(f32, num_cols);
        const col_right = try self.arena.alloc(f32, num_cols);
        const col_arrow_w = try self.arena.alloc(f32, num_cols);
        @memset(col_left, 0);
        @memset(col_right, 0);
        @memset(col_arrow_w, 0);

        const row_h = try self.arena.alloc(f32, rows.len);
        const row_d = try self.arena.alloc(f32, rows.len);
        const vert_target_h = try self.arena.alloc(f32, rows.len);
        @memset(row_h, 0);
        @memset(row_d, 0);
        @memset(vert_target_h, 0);

        // Pass 1: measure vertices, labels, and required column/row dimensions.
        for (rows, 0..) |row, ri| {
            meas[ri] = try self.arena.alloc(MeasuredCell, row.cells.len);
            if (row.is_vert) vert_target_h[ri] = min_v_arrow;
            for (row.cells, 0..) |cell, ci| {
                var mc: MeasuredCell = .{};
                switch (cell) {
                    .node => |n| {
                        mc.box = try self.layoutNode(n, cell_style);
                        const hw = mc.box.width * 0.5;
                        col_left[ci] = @max(col_left[ci], hw);
                        col_right[ci] = @max(col_right[ci], hw);
                        row_h[ri] = @max(row_h[ri], @max(mc.box.height, em * 0.7));
                        row_d[ri] = @max(row_d[ri], @max(mc.box.depth, em * 0.2));
                    },
                    .arrow => |arr| {
                        if (arr.first) |fn_| mc.first = try self.layoutNode(fn_, cell_style.sup());
                        if (arr.second) |sn_| mc.second = try self.layoutNode(sn_, cell_style.sub());
                        switch (arr.kind) {
                            .right, .left, .horiz_eq => {
                                const lw = @max(
                                    if (mc.first) |b| b.width else 0,
                                    if (mc.second) |b| b.width else 0,
                                );
                                const req_w = @max(min_h_arrow, lw + label_pad_h * 2);
                                col_arrow_w[ci] = @max(col_arrow_w[ci], req_w);
                                const ah = if (mc.first) |b| axis + em * 0.25 + b.depth + b.height else axis + em * 0.35;
                                const ad = if (mc.second) |b| -axis + em * 0.25 + b.height + b.depth else @max(0, em * 0.2 - axis);
                                row_h[ri] = @max(row_h[ri], ah);
                                row_d[ri] = @max(row_d[ri], ad);
                            },
                            .down, .up, .vert_eq => {
                                const sample = if (arr.kind == .vert_eq)
                                    Box{ .width = theta * 2 + em * 0.22, .height = min_v_arrow, .depth = 0 }
                                else
                                    try self.stretchVertical(if (arr.kind == .down) 0x2193 else 0x2191, min_v_arrow, cell_style);
                                mc.shaft_w = sample.width;
                                const lw = if (mc.first) |b| b.width + vlabel_gap else 0;
                                const rw = if (mc.second) |b| b.width + vlabel_gap else 0;
                                col_left[ci] = @max(col_left[ci], mc.shaft_w * 0.5 + lw);
                                col_right[ci] = @max(col_right[ci], mc.shaft_w * 0.5 + rw);
                                const lbl_h = @max(
                                    if (mc.first) |b| b.height + b.depth else 0,
                                    if (mc.second) |b| b.height + b.depth else 0,
                                );
                                vert_target_h[ri] = @max(vert_target_h[ri], lbl_h + em * 0.5);
                            },
                            .empty => {},
                        }
                    },
                }
                meas[ri][ci] = mc;
            }
            if (row.is_vert) {
                row_h[ri] = vert_target_h[ri] * 0.5;
                row_d[ri] = vert_target_h[ri] * 0.5;
            }
        }

        // Compute horizontal column positions:
        // Odd columns (horizontal arrows) span at least `col_arrow_w[ci]` plus breathing room.
        const col_cx = try self.arena.alloc(f32, num_cols);
        const col_span_w = try self.arena.alloc(f32, num_cols);
        var cur_x: f32 = 0;
        for (0..num_cols) |ci| {
            const w = if (col_arrow_w[ci] > 0)
                col_arrow_w[ci]
            else
                col_left[ci] + col_right[ci];
            if (ci > 0) cur_x += col_pad;
            if (col_arrow_w[ci] > 0) {
                col_cx[ci] = cur_x + w * 0.5;
                col_span_w[ci] = w;
            } else {
                col_cx[ci] = cur_x + col_left[ci];
                col_span_w[ci] = w;
            }
            cur_x += w;
        }
        const total_w = cur_x;

        // Compute row baseline y positions.
        const row_y = try self.arena.alloc(f32, rows.len);
        var cur_y: f32 = 0;
        for (rows, 0..) |_, ri| {
            if (ri > 0) cur_y -= row_d[ri - 1] + row_gap + row_h[ri];
            row_y[ri] = cur_y;
        }
        const top_y = row_h[0];
        const bot_y = row_y[rows.len - 1] - row_d[rows.len - 1];
        const shift_y = self.axisHeight(style) - (top_y + bot_y) * 0.5;

        // Pass 2: assemble stretched horizontal/vertical arrows and place all cells.
        const c = &self.mt.constants;
        const above_gap = self.du(c.stretch_stack_gap_above_min, cell_style);
        const below_gap = self.du(c.stretch_stack_gap_below_min, cell_style);
        var placed: std.ArrayList(PlacedBox) = .empty;

        for (rows, 0..) |row, ri| {
            const ry = row_y[ri] + shift_y;
            for (row.cells, 0..) |cell, ci| {
                const mc = meas[ri][ci];
                switch (cell) {
                    .node => {
                        try placed.append(self.arena, .{ .x = col_cx[ci] - mc.box.width * 0.5, .y = ry, .box = mc.box });
                    },
                    .arrow => |arr| switch (arr.kind) {
                        .right, .left => {
                            const w = col_span_w[ci];
                            const cp: u21 = if (arr.kind == .right) 0x2192 else 0x2190;
                            const arrow = try self.stretchHorizontal(cp, w, cell_style);
                            const ax = col_cx[ci] - arrow.width * 0.5;
                            try placed.append(self.arena, .{ .x = ax, .y = ry, .box = arrow });
                            if (mc.first) |ab| {
                                const ay = ry + arrow.height + above_gap + ab.depth;
                                try placed.append(self.arena, .{ .x = col_cx[ci] - ab.width * 0.5, .y = ay, .box = ab });
                            }
                            if (mc.second) |bl| {
                                const by = ry - (arrow.depth + below_gap + bl.height);
                                try placed.append(self.arena, .{ .x = col_cx[ci] - bl.width * 0.5, .y = by, .box = bl });
                            }
                        },
                        .horiz_eq => {
                            const w = col_span_w[ci];
                            const eq_gap = em * 0.20;
                            const bar: Box = .{ .width = w, .height = theta * 0.5, .depth = theta * 0.5, .content = .{ .rule = .{} } };
                            const ax = col_cx[ci] - w * 0.5;
                            try placed.append(self.arena, .{ .x = ax, .y = ry + axis + eq_gap * 0.5, .box = bar });
                            try placed.append(self.arena, .{ .x = ax, .y = ry + axis - eq_gap * 0.5, .box = bar });
                        },
                        .down, .up => {
                            const target_h = vert_target_h[ri];
                            const cp: u21 = if (arr.kind == .down) 0x2193 else 0x2191;
                            const arrow = try self.stretchVertical(cp, target_h, cell_style);
                            const arrow_mid = (arrow.height - arrow.depth) * 0.5;
                            const ay = ry - arrow_mid;
                            try placed.append(self.arena, .{ .x = col_cx[ci] - arrow.width * 0.5, .y = ay, .box = arrow });
                            if (mc.first) |lb| {
                                const lmid = (lb.height - lb.depth) * 0.5;
                                try placed.append(self.arena, .{ .x = col_cx[ci] - arrow.width * 0.5 - vlabel_gap - lb.width, .y = ry - lmid, .box = lb });
                            }
                            if (mc.second) |rb| {
                                const rmid = (rb.height - rb.depth) * 0.5;
                                try placed.append(self.arena, .{ .x = col_cx[ci] + arrow.width * 0.5 + vlabel_gap, .y = ry - rmid, .box = rb });
                            }
                        },
                        .vert_eq => {
                            const target_h = vert_target_h[ri];
                            const eq_gap = em * 0.20;
                            const bar: Box = .{ .width = theta, .height = target_h * 0.5, .depth = target_h * 0.5, .content = .{ .rule = .{} } };
                            try placed.append(self.arena, .{ .x = col_cx[ci] - eq_gap * 0.5 - theta * 0.5, .y = ry, .box = bar });
                            try placed.append(self.arena, .{ .x = col_cx[ci] + eq_gap * 0.5 - theta * 0.5, .y = ry, .box = bar });
                        },
                        .empty => {},
                    },
                }
            }
        }

        var out = Box.fromHBox(placed.items);
        out.width = @max(out.width, total_w);
        return out;
    }
};

/// TeXbook p. 170 inter-atom spacing table in mu (1/18 em).
/// `non_script` is true in display and text styles, false in script/scriptscript.
pub fn interAtomMu(left: AtomClass, right: AtomClass, non_script: bool) f32 {
    const thin: f32 = 3;
    const med: f32 = if (non_script) 4 else 0;
    const thick: f32 = if (non_script) 5 else 0;
    const thin_ns: f32 = if (non_script) 3 else 0;
    return switch (left) {
        .ord => switch (right) {
            .op => thin,
            .bin => med,
            .rel => thick,
            .inner => thin_ns,
            else => 0,
        },
        .op => switch (right) {
            .ord, .op => thin,
            .rel => thick,
            .inner => thin_ns,
            else => 0,
        },
        .bin => switch (right) {
            .ord, .op, .open, .inner => med,
            else => 0,
        },
        .rel => switch (right) {
            .ord, .op, .open, .inner => thick,
            else => 0,
        },
        .open => 0,
        .close => switch (right) {
            .op => thin,
            .bin => med,
            .rel => thick,
            .inner => thin_ns,
            else => 0,
        },
        .punct => switch (right) {
            .ord, .op, .rel, .open, .close, .punct, .inner => thin_ns,
            else => 0,
        },
        .inner => switch (right) {
            .op => thin,
            .ord, .open, .punct, .inner => thin_ns,
            .bin => med,
            .rel => thick,
            else => 0,
        },
    };
}

test "TeX inter-atom spacing table" {
    try std.testing.expectEqual(@as(f32, 4), interAtomMu(.ord, .bin, true));
    try std.testing.expectEqual(@as(f32, 0), interAtomMu(.ord, .bin, false));
    try std.testing.expectEqual(@as(f32, 5), interAtomMu(.ord, .rel, true));
    try std.testing.expectEqual(@as(f32, 3), interAtomMu(.ord, .op, false));
    try std.testing.expectEqual(@as(f32, 0), interAtomMu(.open, .ord, true));
}
