//! Flattens a laid-out `layout.Box` tree into a `draw.Drawing`.
//!
//! Coordinates in `Drawing` have `(0, 0)` at the formula's top-left corner and `y` pointing
//! downward, so the baseline lies at `y = ascent` and total height is `ascent + descent`.

const std = @import("std");
const draw = @import("draw");
const layout = @import("layout.zig");

pub const FlattenOptions = struct {
    color: draw.Color = .black,
    outline_text: bool = false,
};

pub const Flattened = struct {
    drawing: draw.Drawing,
    width: f32,
    ascent: f32,
    descent: f32,
};

pub fn flatten(gpa: std.mem.Allocator, root: layout.Box, options: FlattenOptions) error{OutOfMemory}!Flattened {
    var d = draw.Drawing.init(gpa);
    errdefer d.deinit();

    const ascent = @max(0, root.height);
    const descent = @max(0, root.depth);
    const width = @max(0, root.width);
    d.width = width;
    d.height = ascent + descent;

    var ctx: Emitter = .{
        .d = &d,
        .baseline_y = ascent,
        .outline = options.outline_text,
    };
    try ctx.emit(&root, 0, 0, options.color);
    return .{
        .drawing = d,
        .width = width,
        .ascent = ascent,
        .descent = descent,
    };
}

const Emitter = struct {
    d: *draw.Drawing,
    baseline_y: f32,
    outline: bool,
    transform: draw.Matrix = .identity,

    fn toScreenY(self: *const Emitter, math_y: f32) f32 {
        return self.baseline_y - math_y;
    }

    fn emit(self: *Emitter, box: *const layout.Box, x: f32, y_up: f32, color: draw.Color) error{OutOfMemory}!void {
        const a = self.d.allocator();
        switch (box.content) {
            .empty => {},
            .glyph => |g| {
                const face_idx = try self.d.addFace(g.face.face);
                const gids = try a.dupe(u16, &.{g.gid});
                const advs = try a.dupe(f32, &.{box.width});
                const run_idx = try self.d.addRun(.{
                    .face = face_idx,
                    .em_size = g.size,
                    .origin = .{ .x = x, .y = self.toScreenY(y_up) },
                    .glyphs = gids,
                    .advances = advs,
                });
                try self.d.add(.{ .glyphs = .{
                    .run = run_idx,
                    .paint = .{ .solid = color },
                    .outline = self.outline,
                    .transform = self.transform,
                } });
            },
            .shaped => |sh| {
                if (sh.glyphs.len == 0) return;
                const face_idx = try self.d.addFace(sh.face.face);
                const gids = try a.dupe(u16, sh.glyphs);
                const advs = try a.dupe(f32, sh.advances);
                const offs = try a.dupe(draw.GlyphOffset, sh.offsets);
                const run_idx = try self.d.addRun(.{
                    .face = face_idx,
                    .em_size = sh.size,
                    .origin = .{ .x = x, .y = self.toScreenY(y_up) },
                    .glyphs = gids,
                    .advances = advs,
                    .offsets = offs,
                });
                try self.d.add(.{ .glyphs = .{
                    .run = run_idx,
                    .paint = .{ .solid = color },
                    .outline = self.outline,
                    .transform = self.transform,
                } });
            },
            .rule => |r| {
                const top = self.toScreenY(y_up + box.height);
                const bot = self.toScreenY(y_up - box.depth);
                const h = @max(0.25, bot - top);
                const w = @max(0.25, box.width);
                if (r.dashed) {
                    const horizontal = w >= h;
                    const stroke_w = if (horizontal) h else w;
                    var pb: draw.PathBuilder = .{};
                    if (horizontal) {
                        const my = top + h * 0.5;
                        try pb.moveTo(a, .{ .x = x, .y = my });
                        try pb.lineTo(a, .{ .x = x + w, .y = my });
                    } else {
                        const mx = x + w * 0.5;
                        try pb.moveTo(a, .{ .x = mx, .y = top });
                        try pb.lineTo(a, .{ .x = mx, .y = bot });
                    }
                    const pid = try self.d.addPath(try pb.finish(a, .nonzero));
                    const dash = @max(2.0, stroke_w * 3.0);
                    const dashes = try a.dupe(f32, &.{ dash, dash });
                    const sid = try self.d.addStroke(.{ .width = stroke_w, .dashes = dashes });
                    try self.d.add(.{ .stroke = .{ .path = pid, .paint = .{ .solid = color }, .stroke = sid, .transform = self.transform } });
                } else {
                    try self.fillRect(x, top, w, h, color);
                }
            },
            .rect => |rc| {
                const top = self.toScreenY(y_up + box.height);
                const bot = self.toScreenY(y_up - box.depth);
                const w = box.width;
                const h = bot - top;
                if (rc.fill) |fc| {
                    try self.fillRect(x, top, w, h, fc);
                }
                if (rc.stroke_width > 0) {
                    const sc = rc.stroke orelse color;
                    const sw = rc.stroke_width;
                    if (rc.kind == .angl) {
                        var pb: draw.PathBuilder = .{};
                        try pb.moveTo(a, .{ .x = x, .y = top + sw * 0.5 });
                        try pb.lineTo(a, .{ .x = x + w - sw * 0.5, .y = top + sw * 0.5 });
                        try pb.lineTo(a, .{ .x = x + w - sw * 0.5, .y = bot });
                        const pid = try self.d.addPath(try pb.finish(a, .nonzero));
                        const sid = try self.d.addStroke(.{ .width = sw, .cap = .square, .join = .miter });
                        try self.d.add(.{ .stroke = .{ .path = pid, .paint = .{ .solid = sc }, .stroke = sid, .transform = self.transform } });
                    } else {
                        var pb: draw.PathBuilder = .{};
                        const half = sw * 0.5;
                        try pb.moveTo(a, .{ .x = x + half, .y = top + half });
                        try pb.lineTo(a, .{ .x = x + w - half, .y = top + half });
                        try pb.lineTo(a, .{ .x = x + w - half, .y = bot - half });
                        try pb.lineTo(a, .{ .x = x + half, .y = bot - half });
                        try pb.close(a);
                        const pid = try self.d.addPath(try pb.finish(a, .nonzero));
                        const sid = try self.d.addStroke(.{ .width = sw, .join = .miter });
                        try self.d.add(.{ .stroke = .{ .path = pid, .paint = .{ .solid = sc }, .stroke = sid, .transform = self.transform } });
                    }
                }
            },
            .cancel => |cn| {
                const top = self.toScreenY(y_up + box.height);
                const bot = self.toScreenY(y_up - box.depth);
                const w = box.width;
                var pb: draw.PathBuilder = .{};
                switch (cn.kind) {
                    .up => {
                        try pb.moveTo(a, .{ .x = x, .y = bot });
                        try pb.lineTo(a, .{ .x = x + w, .y = top });
                    },
                    .up_arrow => {
                        try pb.moveTo(a, .{ .x = x, .y = bot });
                        try pb.lineTo(a, .{ .x = x + w, .y = top });
                        // Small arrowhead at (x + w, top)
                        const dx = w;
                        const dy = top - bot;
                        const len = @sqrt(dx * dx + dy * dy);
                        if (len > 1.0) {
                            const ux = dx / len;
                            const uy = dy / len;
                            const ah = @max(cn.stroke_width * 4.5, @min(len * 0.28, 4.5));
                            const aw = ah * 0.45;
                            const bx = x + w - ux * ah;
                            const by = top - uy * ah;
                            try pb.moveTo(a, .{ .x = bx - uy * aw, .y = by + ux * aw });
                            try pb.lineTo(a, .{ .x = x + w, .y = top });
                            try pb.lineTo(a, .{ .x = bx + uy * aw, .y = by - ux * aw });
                        }
                    },
                    .down => {
                        try pb.moveTo(a, .{ .x = x, .y = top });
                        try pb.lineTo(a, .{ .x = x + w, .y = bot });
                    },
                    .cross => {
                        try pb.moveTo(a, .{ .x = x, .y = bot });
                        try pb.lineTo(a, .{ .x = x + w, .y = top });
                        try pb.moveTo(a, .{ .x = x, .y = top });
                        try pb.lineTo(a, .{ .x = x + w, .y = bot });
                    },
                    .strike => {
                        const my = (top + bot) * 0.5;
                        try pb.moveTo(a, .{ .x = x, .y = my });
                        try pb.lineTo(a, .{ .x = x + w, .y = my });
                    },
                }
                const pid = try self.d.addPath(try pb.finish(a, .nonzero));
                const sid = try self.d.addStroke(.{ .width = cn.stroke_width, .cap = .round });
                try self.d.add(.{ .stroke = .{ .path = pid, .paint = .{ .solid = color }, .stroke = sid, .transform = self.transform } });
            },
            .hbox => |items| {
                for (items) |*p| {
                    try self.emit(&p.box, x + p.x, y_up + p.y, color);
                }
            },
            .color => |c| {
                try self.emit(c.inner, x, y_up, c.color);
            },
            .reflect => |inner| {
                const saved = self.transform;
                const cx = x + box.width * 0.5;
                const flip = draw.Matrix.translate(-cx, 0).then(draw.Matrix.scale(-1, 1)).then(draw.Matrix.translate(cx, 0));
                self.transform = flip.then(saved);
                defer self.transform = saved;
                try self.emit(inner, x, y_up, color);
            },
        }
    }

    fn fillRect(self: *Emitter, x: f32, y: f32, w: f32, h: f32, color: draw.Color) error{OutOfMemory}!void {
        const a = self.d.allocator();
        var pb: draw.PathBuilder = .{};
        try pb.moveTo(a, .{ .x = x, .y = y });
        try pb.lineTo(a, .{ .x = x + w, .y = y });
        try pb.lineTo(a, .{ .x = x + w, .y = y + h });
        try pb.lineTo(a, .{ .x = x, .y = y + h });
        try pb.close(a);
        const pid = try self.d.addPath(try pb.finish(a, .nonzero));
        try self.d.add(.{ .fill = .{ .path = pid, .paint = .{ .solid = color }, .transform = self.transform } });
    }
};
