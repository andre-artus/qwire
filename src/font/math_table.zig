//! OpenType `MATH` table reader and `GSUB` math feature (`ssty`, `dtls`, `flac`) lookup.
//!
//! Pure Zig over raw OpenType table bytes (big-endian), testable without DirectWrite.
//! Follows the OpenType 1.9 MATH and GSUB specifications.

const std = @import("std");

fn r16(data: []const u8, off: usize) ?u16 {
    if (off + 2 > data.len) return null;
    return std.mem.readInt(u16, data[off..][0..2], .big);
}

fn ri16(data: []const u8, off: usize) ?i16 {
    return @bitCast(r16(data, off) orelse return null);
}

fn r32(data: []const u8, off: usize) ?u32 {
    if (off + 4 > data.len) return null;
    return std.mem.readInt(u32, data[off..][0..4], .big);
}

/// Binary search in an OpenType Coverage table (format 1 or 2). Returns the coverage index.
pub fn coverageIndex(data: []const u8, table_off: usize, gid: u16) ?u16 {
    const fmt = r16(data, table_off) orelse return null;
    switch (fmt) {
        1 => {
            const count = r16(data, table_off + 2) orelse return null;
            if (table_off + 4 + @as(usize, count) * 2 > data.len) return null;
            var lo: usize = 0;
            var hi: usize = count;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const g = r16(data, table_off + 4 + mid * 2).?;
                if (gid < g) {
                    hi = mid;
                } else if (gid > g) {
                    lo = mid + 1;
                } else return @intCast(mid);
            }
            return null;
        },
        2 => {
            const count = r16(data, table_off + 2) orelse return null;
            if (table_off + 4 + @as(usize, count) * 6 > data.len) return null;
            var lo: usize = 0;
            var hi: usize = count;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const rec = table_off + 4 + mid * 6;
                const start = r16(data, rec).?;
                const end = r16(data, rec + 2).?;
                if (gid < start) {
                    hi = mid;
                } else if (gid > end) {
                    lo = mid + 1;
                } else {
                    const start_idx = r16(data, rec + 4).?;
                    // Checked u16 addition avoids overflow panic on malformed Coverage Format 2 tables.
                    return std.math.add(u16, start_idx, gid - start) catch null;
                }
            }
            return null;
        },
        else => return null,
    }
}

pub const Constants = struct {
    script_percent_scale_down: i16,
    script_script_percent_scale_down: i16,
    delimited_sub_formula_min_height: u16,
    display_operator_min_height: u16,

    math_leading: i16,
    axis_height: i16,
    accent_base_height: i16,
    flattened_accent_base_height: i16,

    subscript_shift_down: i16,
    subscript_top_max: i16,
    subscript_baseline_drop_min: i16,
    superscript_shift_up: i16,
    superscript_shift_up_cramped: i16,
    superscript_bottom_min: i16,
    superscript_baseline_drop_max: i16,
    sub_superscript_gap_min: i16,
    superscript_bottom_max_with_subscript: i16,
    space_after_script: i16,

    upper_limit_gap_min: i16,
    upper_limit_baseline_rise_min: i16,
    lower_limit_gap_min: i16,
    lower_limit_baseline_drop_min: i16,

    stack_top_shift_up: i16,
    stack_top_display_style_shift_up: i16,
    stack_bottom_shift_down: i16,
    stack_bottom_display_style_shift_down: i16,
    stack_gap_min: i16,
    stack_display_style_gap_min: i16,

    stretch_stack_top_shift_up: i16,
    stretch_stack_bottom_shift_down: i16,
    stretch_stack_gap_above_min: i16,
    stretch_stack_gap_below_min: i16,

    fraction_numerator_shift_up: i16,
    fraction_numerator_display_style_shift_up: i16,
    fraction_denominator_shift_down: i16,
    fraction_denominator_display_style_shift_down: i16,
    fraction_numerator_gap_min: i16,
    fraction_num_display_style_gap_min: i16,
    fraction_rule_thickness: i16,
    fraction_denominator_gap_min: i16,
    fraction_denom_display_style_gap_min: i16,

    skewed_fraction_horizontal_gap: i16,
    skewed_fraction_vertical_gap: i16,

    overbar_vertical_gap: i16,
    overbar_rule_thickness: i16,
    overbar_extra_ascender: i16,
    underbar_vertical_gap: i16,
    underbar_rule_thickness: i16,
    underbar_extra_descender: i16,

    radical_vertical_gap: i16,
    radical_display_style_vertical_gap: i16,
    radical_rule_thickness: i16,
    radical_extra_ascender: i16,
    radical_kern_before_degree: i16,
    radical_kern_after_degree: i16,
    radical_degree_bottom_raise_percent: i16,
};

pub const Corner = enum(u2) { top_right = 0, top_left = 1, bottom_right = 2, bottom_left = 3 };

pub const Variant = struct {
    glyph: u16,
    advance: u16,
};

pub const Part = struct {
    glyph: u16,
    start_connector: u16,
    end_connector: u16,
    full_advance: u16,
    extender: bool,
};

pub const Assembly = struct {
    italics_correction: i16,
    parts: []const Part,
};

pub const Construction = struct {
    variants: []const Variant,
    assembly: ?Assembly,
};

/// Parsed view over an OpenType `MATH` table (and optional `GSUB` table for `ssty`/`dtls`/`flac`).
/// The byte slices must outlive the `MathTable`.
pub const MathTable = struct {
    data: []const u8,
    gsub: ?[]const u8 = null,
    constants: Constants,
    glyph_info_off: usize,
    variants_off: usize,

    pub fn parse(data: []const u8, gsub: ?[]const u8) ?MathTable {
        const major = r16(data, 0) orelse return null;
        if (major != 1) return null;
        const c_off: usize = r16(data, 4) orelse return null;
        const gi_off: usize = r16(data, 6) orelse return null;
        const v_off: usize = r16(data, 8) orelse return null;
        if (c_off == 0 or c_off + 214 > data.len) return null;

        const mvr = struct {
            fn f(d: []const u8, base: usize, idx: usize) i16 {
                return ri16(d, base + 8 + idx * 4).?;
            }
        }.f;

        const c: Constants = .{
            .script_percent_scale_down = ri16(data, c_off + 0).?,
            .script_script_percent_scale_down = ri16(data, c_off + 2).?,
            .delimited_sub_formula_min_height = r16(data, c_off + 4).?,
            .display_operator_min_height = r16(data, c_off + 6).?,
            .math_leading = mvr(data, c_off, 0),
            .axis_height = mvr(data, c_off, 1),
            .accent_base_height = mvr(data, c_off, 2),
            .flattened_accent_base_height = mvr(data, c_off, 3),
            .subscript_shift_down = mvr(data, c_off, 4),
            .subscript_top_max = mvr(data, c_off, 5),
            .subscript_baseline_drop_min = mvr(data, c_off, 6),
            .superscript_shift_up = mvr(data, c_off, 7),
            .superscript_shift_up_cramped = mvr(data, c_off, 8),
            .superscript_bottom_min = mvr(data, c_off, 9),
            .superscript_baseline_drop_max = mvr(data, c_off, 10),
            .sub_superscript_gap_min = mvr(data, c_off, 11),
            .superscript_bottom_max_with_subscript = mvr(data, c_off, 12),
            .space_after_script = mvr(data, c_off, 13),
            .upper_limit_gap_min = mvr(data, c_off, 14),
            .upper_limit_baseline_rise_min = mvr(data, c_off, 15),
            .lower_limit_gap_min = mvr(data, c_off, 16),
            .lower_limit_baseline_drop_min = mvr(data, c_off, 17),
            .stack_top_shift_up = mvr(data, c_off, 18),
            .stack_top_display_style_shift_up = mvr(data, c_off, 19),
            .stack_bottom_shift_down = mvr(data, c_off, 20),
            .stack_bottom_display_style_shift_down = mvr(data, c_off, 21),
            .stack_gap_min = mvr(data, c_off, 22),
            .stack_display_style_gap_min = mvr(data, c_off, 23),
            .stretch_stack_top_shift_up = mvr(data, c_off, 24),
            .stretch_stack_bottom_shift_down = mvr(data, c_off, 25),
            .stretch_stack_gap_above_min = mvr(data, c_off, 26),
            .stretch_stack_gap_below_min = mvr(data, c_off, 27),
            .fraction_numerator_shift_up = mvr(data, c_off, 28),
            .fraction_numerator_display_style_shift_up = mvr(data, c_off, 29),
            .fraction_denominator_shift_down = mvr(data, c_off, 30),
            .fraction_denominator_display_style_shift_down = mvr(data, c_off, 31),
            .fraction_numerator_gap_min = mvr(data, c_off, 32),
            .fraction_num_display_style_gap_min = mvr(data, c_off, 33),
            .fraction_rule_thickness = mvr(data, c_off, 34),
            .fraction_denominator_gap_min = mvr(data, c_off, 35),
            .fraction_denom_display_style_gap_min = mvr(data, c_off, 36),
            .skewed_fraction_horizontal_gap = mvr(data, c_off, 37),
            .skewed_fraction_vertical_gap = mvr(data, c_off, 38),
            .overbar_vertical_gap = mvr(data, c_off, 39),
            .overbar_rule_thickness = mvr(data, c_off, 40),
            .overbar_extra_ascender = mvr(data, c_off, 41),
            .underbar_vertical_gap = mvr(data, c_off, 42),
            .underbar_rule_thickness = mvr(data, c_off, 43),
            .underbar_extra_descender = mvr(data, c_off, 44),
            .radical_vertical_gap = mvr(data, c_off, 45),
            .radical_display_style_vertical_gap = mvr(data, c_off, 46),
            .radical_rule_thickness = mvr(data, c_off, 47),
            .radical_extra_ascender = mvr(data, c_off, 48),
            .radical_kern_before_degree = mvr(data, c_off, 49),
            .radical_kern_after_degree = mvr(data, c_off, 50),
            .radical_degree_bottom_raise_percent = ri16(data, c_off + 212).?,
        };

        return .{
            .data = data,
            .gsub = gsub,
            .constants = c,
            .glyph_info_off = gi_off,
            .variants_off = v_off,
        };
    }

    /// Italics correction for `gid` in design units (0 if absent).
    pub fn italicsCorrection(self: *const MathTable, gid: u16) i16 {
        return self.glyphInfoValue(0, gid) orelse 0;
    }

    /// Horizontal top-accent attachment position for `gid` in design units, or null if absent.
    pub fn topAccentAttachment(self: *const MathTable, gid: u16) ?i16 {
        return self.glyphInfoValue(2, gid);
    }

    fn glyphInfoValue(self: *const MathTable, field_off: usize, gid: u16) ?i16 {
        if (self.glyph_info_off == 0) return null;
        const rel = r16(self.data, self.glyph_info_off + field_off) orelse return null;
        if (rel == 0) return null;
        const sub = self.glyph_info_off + rel;
        const cov_rel = r16(self.data, sub) orelse return null;
        if (cov_rel == 0) return null;
        const count = r16(self.data, sub + 2) orelse return null;
        const idx = coverageIndex(self.data, sub + cov_rel, gid) orelse return null;
        if (idx >= count) return null;
        return ri16(self.data, sub + 4 + @as(usize, idx) * 4);
    }

    /// Whether `gid` is marked as an extended shape (affects superscript/subscript rules).
    pub fn isExtendedShape(self: *const MathTable, gid: u16) bool {
        if (self.glyph_info_off == 0) return false;
        const rel = r16(self.data, self.glyph_info_off + 4) orelse return false;
        if (rel == 0) return false;
        return coverageIndex(self.data, self.glyph_info_off + rel, gid) != null;
    }

    /// Cut-in kern value (design units) at `corner` for `gid` at vertical `height` (design units).
    pub fn mathKern(self: *const MathTable, gid: u16, corner: Corner, height: i16) i16 {
        if (self.glyph_info_off == 0) return 0;
        const rel = r16(self.data, self.glyph_info_off + 6) orelse return 0;
        if (rel == 0) return 0;
        const info = self.glyph_info_off + rel;
        const cov_rel = r16(self.data, info) orelse return 0;
        if (cov_rel == 0) return 0;
        const count = r16(self.data, info + 2) orelse return 0;
        const idx = coverageIndex(self.data, info + cov_rel, gid) orelse return 0;
        if (idx >= count) return 0;
        const rec = info + 4 + @as(usize, idx) * 8;
        const kern_rel = r16(self.data, rec + @as(usize, @intFromEnum(corner)) * 2) orelse return 0;
        if (kern_rel == 0) return 0;
        const kern = info + kern_rel;
        const hcount: usize = r16(self.data, kern) orelse return 0;
        if (kern + 2 + (hcount + hcount + 1) * 4 > self.data.len) return 0;
        var i: usize = 0;
        while (i < hcount) : (i += 1) {
            const ch = ri16(self.data, kern + 2 + i * 4).?;
            if (height < ch) break;
        }
        return ri16(self.data, kern + 2 + (hcount + i) * 4).?;
    }

    pub fn minConnectorOverlap(self: *const MathTable) u16 {
        if (self.variants_off == 0) return 0;
        return r16(self.data, self.variants_off) orelse 0;
    }

    /// Reads vertical (`vertical == true`) or horizontal size variants and assembly for `gid`.
    /// Caller provides buffers `var_buf` and `part_buf` to avoid allocation.
    pub fn construction(
        self: *const MathTable,
        gid: u16,
        vertical: bool,
        var_buf: []Variant,
        part_buf: []Part,
    ) ?Construction {
        if (self.variants_off == 0) return null;
        const v = self.variants_off;
        const vert_cov = r16(self.data, v + 2) orelse return null;
        const horiz_cov = r16(self.data, v + 4) orelse return null;
        const vert_count: usize = r16(self.data, v + 6) orelse return null;
        const horiz_count: usize = r16(self.data, v + 8) orelse return null;
        const cov_rel = if (vertical) vert_cov else horiz_cov;
        if (cov_rel == 0) return null;
        const idx = coverageIndex(self.data, v + cov_rel, gid) orelse return null;
        const count = if (vertical) vert_count else horiz_count;
        if (idx >= count) return null;
        const list_off = v + 10 + (if (vertical) @as(usize, 0) else vert_count * 2);
        const cons_rel = r16(self.data, list_off + @as(usize, idx) * 2) orelse return null;
        if (cons_rel == 0) return null;
        const cons = v + cons_rel;
        const asm_rel = r16(self.data, cons) orelse return null;
        const vcount: usize = r16(self.data, cons + 2) orelse return null;
        const vn = @min(vcount, var_buf.len);
        for (0..vn) |i| {
            const p = cons + 4 + i * 4;
            var_buf[i] = .{
                .glyph = r16(self.data, p) orelse return null,
                .advance = r16(self.data, p + 2) orelse return null,
            };
        }
        var assembly: ?Assembly = null;
        if (asm_rel != 0) {
            const ao = cons + asm_rel;
            const ic = ri16(self.data, ao) orelse return null;
            const pcount: usize = r16(self.data, ao + 4) orelse return null;
            const pn = @min(pcount, part_buf.len);
            for (0..pn) |i| {
                const p = ao + 6 + i * 10;
                part_buf[i] = .{
                    .glyph = r16(self.data, p) orelse return null,
                    .start_connector = r16(self.data, p + 2) orelse return null,
                    .end_connector = r16(self.data, p + 4) orelse return null,
                    .full_advance = r16(self.data, p + 6) orelse return null,
                    .extender = ((r16(self.data, p + 8) orelse return null) & 1) != 0,
                };
            }
            assembly = .{ .italics_correction = ic, .parts = part_buf[0..pn] };
        }
        return .{ .variants = var_buf[0..vn], .assembly = assembly };
    }

    // ------------------------------------------------------------ GSUB math features

    /// Applies an OpenType GSUB single/alternate feature (`"ssty"`, `"dtls"`, `"flac"`).
    /// `alt_index` selects the alternate for AlternateSubst (`ssty`: 0 = script, 1 = scriptscript).
    pub fn gsubFeature(self: *const MathTable, tag: *const [4]u8, gid: u16, alt_index: usize) ?u16 {
        const g = self.gsub orelse return null;
        const feat_off: usize = r16(g, 6) orelse return null;
        const lookup_list_off: usize = r16(g, 8) orelse return null;
        const fcount: usize = r16(g, feat_off) orelse return null;
        for (0..fcount) |fi| {
            const rec = feat_off + 2 + fi * 6;
            if (rec + 6 > g.len) break;
            if (!std.mem.eql(u8, g[rec..][0..4], tag)) continue;
            const ftable = feat_off + (r16(g, rec + 4) orelse continue);
            const lcount: usize = r16(g, ftable + 2) orelse continue;
            for (0..lcount) |li| {
                const lidx: usize = r16(g, ftable + 4 + li * 2) orelse continue;
                if (applyLookup(g, lookup_list_off, lidx, gid, alt_index)) |out| return out;
            }
        }
        return null;
    }

    /// `ssty` script-size alternate: level 1 = script (alt 0), level 2 = scriptscript (alt 1).
    pub fn scriptGlyph(self: *const MathTable, gid: u16, level: u2) u16 {
        if (level == 0) return gid;
        const alt: usize = if (level == 1) 0 else 1;
        return self.gsubFeature("ssty", gid, alt) orelse
            (if (level == 2) self.gsubFeature("ssty", gid, 0) else null) orelse gid;
    }

    /// `dtls` dotless form for a base under a top accent (e.g. `i` → `ı`).
    pub fn dotlessGlyph(self: *const MathTable, gid: u16) u16 {
        return self.gsubFeature("dtls", gid, 0) orelse gid;
    }

    /// `flac` flattened form for a top accent over a tall base.
    pub fn flattenedAccent(self: *const MathTable, gid: u16) u16 {
        return self.gsubFeature("flac", gid, 0) orelse gid;
    }
};

fn applyLookup(g: []const u8, lookup_list_off: usize, lidx: usize, gid: u16, alt_index: usize) ?u16 {
    const lcount = r16(g, lookup_list_off) orelse return null;
    if (lidx >= lcount) return null;
    const loff = lookup_list_off + (r16(g, lookup_list_off + 2 + lidx * 2) orelse return null);
    const ltype = r16(g, loff) orelse return null;
    const scount: usize = r16(g, loff + 4) orelse return null;
    for (0..scount) |si| {
        const sub = loff + (r16(g, loff + 6 + si * 2) orelse continue);
        if (applySubtable(g, ltype, sub, gid, alt_index)) |out| return out;
    }
    return null;
}

fn applySubtable(g: []const u8, ltype: u16, sub: usize, gid: u16, alt_index: usize) ?u16 {
    switch (ltype) {
        1 => { // SingleSubst
            const fmt = r16(g, sub) orelse return null;
            const cov_rel = r16(g, sub + 2) orelse return null;
            const idx = coverageIndex(g, sub + cov_rel, gid) orelse return null;
            if (fmt == 1) {
                const delta = ri16(g, sub + 4) orelse return null;
                return @intCast(@as(u16, @truncate(@as(u32, @bitCast(@as(i32, gid) + @as(i32, delta))))));
            } else if (fmt == 2) {
                const count = r16(g, sub + 4) orelse return null;
                if (idx >= count) return null;
                return r16(g, sub + 6 + @as(usize, idx) * 2);
            }
            return null;
        },
        3 => { // AlternateSubst
            const fmt = r16(g, sub) orelse return null;
            if (fmt != 1) return null;
            const cov_rel = r16(g, sub + 2) orelse return null;
            const idx = coverageIndex(g, sub + cov_rel, gid) orelse return null;
            const count = r16(g, sub + 4) orelse return null;
            if (idx >= count) return null;
            const set_rel = r16(g, sub + 6 + @as(usize, idx) * 2) orelse return null;
            const set = sub + set_rel;
            const acount = r16(g, set) orelse return null;
            if (acount == 0) return null;
            const pick = @min(alt_index, acount - 1);
            return r16(g, set + 2 + pick * 2);
        },
        7 => { // ExtensionSubst
            const fmt = r16(g, sub) orelse return null;
            if (fmt != 1) return null;
            const ext_type = r16(g, sub + 2) orelse return null;
            if (ext_type == 7) return null;
            const ext_off: usize = r32(g, sub + 4) orelse return null;
            return applySubtable(g, ext_type, sub + ext_off, gid, alt_index);
        },
        else => return null,
    }
}

/// Pieces chosen by `assembleGlyph` to reach a target advance (vertical or horizontal).
pub const PlacedPiece = struct {
    glyph: u16,
    /// Offset from the start of the assembly (bottom for vertical, left for horizontal), design units.
    pos: f32,
};

pub const Assembled = struct {
    pieces: []const PlacedPiece,
    advance: f32,
    italics_correction: i16,
};

/// Lays out a `GlyphAssembly` to reach at least `target` design units, per OpenType MATH spec.
/// Extenders are repeated equally (`k = 0, 1, 2, ...`) until the minimum-overlap length covers
/// `target`, then overlaps are distributed uniformly up to each joint's connector maximum.
pub fn assembleGlyph(
    a: Assembly,
    min_overlap: u16,
    target: f32,
    out_buf: []PlacedPiece,
) ?Assembled {
    if (a.parts.len == 0) return null;
    var ext_count: usize = 0;
    var non_ext_count: usize = 0;
    for (a.parts) |p| {
        if (p.extender) ext_count += 1 else non_ext_count += 1;
    }

    // Choose number of repeats `reps` per extender part (0, 1, 2, ...).
    var reps: usize = if (non_ext_count == 0) 1 else 0;
    var total_parts: usize = non_ext_count + reps * ext_count;
    const min_ov: f32 = @floatFromInt(min_overlap);

    while (reps < 128) : (reps += 1) {
        total_parts = non_ext_count + reps * ext_count;
        if (total_parts == 0) continue;
        if (total_parts > out_buf.len) {
            if (reps > 0) reps -= 1;
            break;
        }
        const max_len = assemblySpan(a.parts, reps, min_ov, true);
        if (max_len >= target or ext_count == 0) break;
    }

    // Materialize the sequence of parts.
    var seq: [256]Part = undefined;
    var n: usize = 0;
    for (a.parts) |p| {
        const c: usize = if (p.extender) reps else 1;
        for (0..c) |_| {
            if (n >= seq.len or n >= out_buf.len) break;
            seq[n] = p;
            n += 1;
        }
    }
    if (n == 0) return null;

    // Compute maximum and minimum possible length (varying overlap in [min_ov, max_joint_ov]).
    var sum_adv: f32 = 0;
    var sum_min_ov: f32 = 0;
    var sum_max_ov: f32 = 0;
    for (seq[0..n], 0..) |p, i| {
        sum_adv += @floatFromInt(p.full_advance);
        if (i + 1 < n) {
            const nxt = seq[i + 1];
            const max_ov: f32 = @floatFromInt(@min(p.end_connector, nxt.start_connector));
            const lo_ov = @min(min_ov, max_ov);
            sum_min_ov += lo_ov;
            sum_max_ov += max_ov;
        }
    }
    const max_len = sum_adv - sum_min_ov;
    const min_len = sum_adv - sum_max_ov;
    // Interpolation factor f in [0, 1]: 0 = maximum overlap (shortest), 1 = min overlap (longest).
    const factor: f32 = if (max_len <= min_len + 1e-4) 1 else std.math.clamp((target - min_len) / (max_len - min_len), 0, 1);

    var pos: f32 = 0;
    for (seq[0..n], 0..) |p, i| {
        out_buf[i] = .{ .glyph = p.glyph, .pos = pos };
        if (i + 1 < n) {
            const nxt = seq[i + 1];
            const max_ov: f32 = @floatFromInt(@min(p.end_connector, nxt.start_connector));
            const lo_ov = @min(min_ov, max_ov);
            const ov = max_ov - factor * (max_ov - lo_ov);
            pos += @as(f32, @floatFromInt(p.full_advance)) - ov;
        } else {
            pos += @floatFromInt(p.full_advance);
        }
    }
    return .{ .pieces = out_buf[0..n], .advance = pos, .italics_correction = a.italics_correction };
}

fn assemblySpan(parts: []const Part, reps: usize, min_ov: f32, max_length: bool) f32 {
    var prev: ?Part = null;
    var span: f32 = 0;
    for (parts) |p| {
        const c: usize = if (p.extender) reps else 1;
        for (0..c) |_| {
            if (prev) |pr| {
                const max_ov: f32 = @floatFromInt(@min(pr.end_connector, p.start_connector));
                const ov = if (max_length) @min(min_ov, max_ov) else max_ov;
                span -= ov;
            }
            span += @floatFromInt(p.full_advance);
            prev = p;
        }
    }
    return span;
}

test "coverage format 1 and 2" {
    // Format 1: glyphs 10, 20, 35
    const cov1 = [_]u8{ 0, 1, 0, 3, 0, 10, 0, 20, 0, 35 };
    try std.testing.expectEqual(@as(?u16, 0), coverageIndex(&cov1, 0, 10));
    try std.testing.expectEqual(@as(?u16, 1), coverageIndex(&cov1, 0, 20));
    try std.testing.expectEqual(@as(?u16, 2), coverageIndex(&cov1, 0, 35));
    try std.testing.expectEqual(@as(?u16, null), coverageIndex(&cov1, 0, 15));

    // Format 2: range [5..8] starting at 0, range [20..22] starting at 4
    const cov2 = [_]u8{ 0, 2, 0, 2, 0, 5, 0, 8, 0, 0, 0, 20, 0, 22, 0, 4 };
    try std.testing.expectEqual(@as(?u16, 0), coverageIndex(&cov2, 0, 5));
    try std.testing.expectEqual(@as(?u16, 3), coverageIndex(&cov2, 0, 8));
    try std.testing.expectEqual(@as(?u16, null), coverageIndex(&cov2, 0, 9));
    try std.testing.expectEqual(@as(?u16, 5), coverageIndex(&cov2, 0, 21));
}
