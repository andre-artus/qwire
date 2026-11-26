//! Math AST (math list) produced by the parser and consumed by the layout engine.
//! Pure Zig, arena-allocated, free of Windows types.

const std = @import("std");
const sym = @import("symbols.zig");
const colors = @import("colors.zig");

pub const AtomClass = sym.AtomClass;
pub const FontStyle = sym.FontStyle;
pub const Color = colors.Color;

pub const MathStyle = enum(u3) {
    display,
    display_cramped,
    text,
    text_cramped,
    script,
    script_cramped,
    scriptscript,
    scriptscript_cramped,

    pub fn isDisplay(s: MathStyle) bool {
        return s == .display or s == .display_cramped;
    }

    pub fn isCramped(s: MathStyle) bool {
        return (@intFromEnum(s) & 1) == 1;
    }

    pub fn cramp(s: MathStyle) MathStyle {
        return @enumFromInt(@intFromEnum(s) | 1);
    }

    pub fn scriptLevel(s: MathStyle) u2 {
        return switch (s) {
            .display, .display_cramped, .text, .text_cramped => 0,
            .script, .script_cramped => 1,
            .scriptscript, .scriptscript_cramped => 2,
        };
    }

    /// TeXbook p. 141: superscript style.
    pub fn sup(s: MathStyle) MathStyle {
        return switch (s) {
            .display, .text => .script,
            .display_cramped, .text_cramped => .script_cramped,
            .script, .scriptscript => .scriptscript,
            .script_cramped, .scriptscript_cramped => .scriptscript_cramped,
        };
    }

    /// TeXbook p. 141: subscript style (always cramped).
    pub fn sub(s: MathStyle) MathStyle {
        return s.sup().cramp();
    }

    /// TeXbook p. 141: fraction numerator style.
    pub fn num(s: MathStyle) MathStyle {
        return switch (s) {
            .display => .text,
            .display_cramped => .text_cramped,
            .text => .script,
            .text_cramped => .script_cramped,
            .script, .scriptscript => .scriptscript,
            .script_cramped, .scriptscript_cramped => .scriptscript_cramped,
        };
    }

    /// TeXbook p. 141: fraction denominator style (always cramped).
    pub fn den(s: MathStyle) MathStyle {
        return s.num().cramp();
    }
};

pub const LimitsMode = enum(u2) { auto, limits, nolimits };

pub const DelimSize = enum(u3) { big = 1, Big = 2, bigg = 3, Bigg = 4 };

pub const TextStyle = enum(u3) { normal, rm, bf, it, sf, tt };

pub const TextItem = union(enum) {
    utf8: []const u8,
    math: *const Node,
    styled: struct { style: TextStyle, items: []const TextItem },
    colored: struct { color: Color, items: []const TextItem },
    space: f32, // em
};

pub const DelimItem = union(enum) {
    node: Node,
    /// `\middle <delim>` inside `\left ... \right`.
    middle: u21,
};

pub const LapAlign = enum(u2) { left, right, center };

pub const BoxKind = enum(u2) { boxed, fbox, angl };

pub const CancelKind = enum(u3) { up, down, cross, strike, up_arrow };

pub const ColAlign = enum(u2) { left, center, right };

pub const LineStyle = enum(u2) { none, solid, dashed };

pub const ColSpec = struct {
    align_kind: ColAlign = .center,
    left_bar: LineStyle = .none,
    right_bar: LineStyle = .none,
    /// Double bars (`||` in array spec).
    left_double: bool = false,
    right_double: bool = false,
};

pub const Row = struct {
    cells: []const *const Node,
    extra_gap_em: f32 = 0,
    hline_before: LineStyle = .none,
    hline_after: LineStyle = .none,
    tag: ?*const Node = null,
    tag_starred: bool = false,
    suppress_number: bool = false,
};

pub const LineBreakHint = enum(u2) { allow, nobreak };

pub const CdArrowKind = enum(u3) { right, left, down, up, horiz_eq, vert_eq, empty };

pub const CdCell = union(enum) {
    node: *const Node,
    arrow: struct {
        kind: CdArrowKind,
        /// Above (for `@>`/`@<`) or left (for `@V`/`@A`).
        first: ?*const Node = null,
        /// Below (for `@>`/`@<`) or right (for `@V`/`@A`).
        second: ?*const Node = null,
    },
};

pub const CdRow = struct {
    cells: []const CdCell,
    is_vert: bool = false,
};

pub const ArrayKind = enum(u4) {
    array,
    matrix,
    smallmatrix,
    subarray,
    cases,
    rcases,
    aligned,
    @"align",
    gather,
    split,
    multline,
    eqnarray,
};

pub const Node = union(enum) {
    symbol: struct {
        cp: u21,
        class: AtomClass,
        limits: bool = false,
        font: FontStyle = .normal,
        upright: bool = true,
    },
    op_name: struct {
        text: []const u8,
        limits: bool = false,
        font: FontStyle = .rm,
    },
    text: struct {
        items: []const TextItem,
        style: TextStyle = .normal,
    },
    group: struct {
        items: []const Node,
        /// Explicit class override (`\mathbin`, `\mathrel`, ...) or null for transparent list.
        class: ?AtomClass = null,
        /// Large operator with display limits (`\operatorname*{...}`).
        limits: bool = false,
    },
    scripts: struct {
        base: *const Node,
        sup: ?*const Node = null,
        sub: ?*const Node = null,
        limits_mode: LimitsMode = .auto,
    },
    sideset: struct {
        left_sub: ?*const Node = null,
        left_sup: ?*const Node = null,
        right_sub: ?*const Node = null,
        right_sup: ?*const Node = null,
        base: *const Node,
    },
    frac: struct {
        num: *const Node,
        den: *const Node,
        /// null = font's default `fractionRuleThickness`; 0 = no rule (`\binom`/`\atop`).
        rule_thickness_em: ?f32 = null,
        left_delim: u21 = 0,
        right_delim: u21 = 0,
        style_override: ?MathStyle = null,
        /// `\cfrac` left/right alignment (`l`, `r`, or `c`).
        num_align: ColAlign = .center,
    },
    radical: struct {
        body: *const Node,
        degree: ?*const Node = null,
    },
    delimited: struct {
        left: u21,
        right: u21,
        items: []const DelimItem,
    },
    sized_delim: struct {
        cp: u21,
        size: DelimSize,
        class: AtomClass,
    },
    accent: struct {
        base: *const Node,
        cp: u21,
        stretchy: bool = false,
        below: bool = false,
    },
    over_under_line: struct {
        base: *const Node,
        over: bool,
    },
    over_under_set: struct {
        base: *const Node,
        over: ?*const Node = null,
        under: ?*const Node = null,
    },
    xarrow: struct {
        cp: u21,
        above: *const Node,
        below: ?*const Node = null,
    },
    style: MathStyle,
    size: f32, // relative scale factor (e.g. \Huge = 2.488)
    mathchoice: struct {
        display: *const Node,
        text: *const Node,
        script: *const Node,
        scriptscript: *const Node,
    },
    space: struct {
        /// Fixed em space (e.g. `\quad` = 1.0, `\hspace`).
        em: f32 = 0,
        /// Math units (1/18 em in current style, e.g. `\,` = 3mu, `\:` = 4mu, `\;` = 5mu, `\!` = -3mu).
        mu: f32 = 0,
        /// Explicit TeX space (does not get collapsed).
        explicit: bool = true,
    },
    phantom: struct {
        body: *const Node,
        horiz: bool = true,
        vert: bool = true,
    },
    smash: struct {
        body: *const Node,
        top: bool = true,
        bottom: bool = true,
    },
    lap: struct {
        body: *const Node,
        align_kind: LapAlign,
    },
    raisebox: struct {
        shift_em: f32,
        body: *const Node,
    },
    vcenter: *const Node,
    rule: struct {
        raise_em: f32 = 0,
        width_em: f32,
        height_em: f32,
    },
    color: struct {
        color: Color,
        body: *const Node,
    },
    colorbox: struct {
        bg: Color,
        border: ?Color = null,
        body: *const Node,
    },
    boxed: struct {
        body: *const Node,
        kind: BoxKind = .boxed,
    },
    cancel: struct {
        body: *const Node,
        kind: CancelKind,
        to: ?*const Node = null,
    },
    reflect: *const Node,
    not: *const Node,
    array: struct {
        kind: ArrayKind,
        cols: []const ColSpec,
        rows: []const Row,
        left_delim: u21 = 0,
        right_delim: u21 = 0,
        script_size: bool = false,
        display_cells: bool = false,
        numbered: bool = false,
    },
    cd: struct {
        rows: []const CdRow,
        min_arrow_w_em: f32 = 2.2,
        min_arrow_h_em: f32 = 1.9,
    },
    line_break: LineBreakHint,
};
