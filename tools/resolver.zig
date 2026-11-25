//! The tools' resolver for external references: files relative to the SVG's folder.
//! (Libraries never read files themselves; hosts decide what a reference may load.)

const std = @import("std");
const svg = @import("svg");

pub const FileResolver = struct {
    io: std.Io,
    /// The folder of the document, with a trailing separator, or "" for the working directory.
    base: []const u8,

    pub fn forFile(io: std.Io, svg_path: []const u8) FileResolver {
        const cut = std.mem.lastIndexOfAny(u8, svg_path, "/\\");
        return .{ .io = io, .base = if (cut) |i| svg_path[0 .. i + 1] else "" };
    }

    pub fn resolver(self: *FileResolver) svg.Resolver {
        return .{ .context = self, .read = read };
    }

    fn read(context: ?*anyopaque, href: []const u8, gpa: std.mem.Allocator) ?[]u8 {
        const self: *FileResolver = @ptrCast(@alignCast(context.?));
        var h = href;
        if (std.mem.startsWith(u8, h, "file://")) return null; // absolute URLs: not followed
        if (std.mem.indexOf(u8, h, "://") != null) return null; // no network
        if (std.mem.indexOfScalar(u8, h, '#')) |i| h = h[0..i];
        if (h.len == 0 or h[0] == '/' or h[0] == '\\' or (h.len > 1 and h[1] == ':')) return null;
        var buf: [1024]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}{s}", .{ self.base, h }) catch return null;
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, gpa, .limited(64 << 20)) catch null;
    }
};
