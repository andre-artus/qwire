//! Win32 and COM basics shared by every binding.
//!
//! Interfaces are `extern struct { vtbl: *const Vtbl }`. Vtables list every slot in order;
//! slots we never call are `Pad`, with the slot numbers noted so they can be checked against
//! the SDK headers. Methods that return structs by value (GetSize, GetPixelFormat...) use a
//! hidden out-pointer in the MSVC ABI; we don't call those.

const std = @import("std");

pub const BOOL = i32;
pub const TRUE: BOOL = 1;
pub const FALSE: BOOL = 0;
pub const HRESULT = i32;
pub const HANDLE = *anyopaque;
pub const HMODULE = *opaque {};
pub const WSTR = [*:0]const u16;

pub const Pad = ?*const anyopaque;
pub const Self = *anyopaque;

pub const GUID = extern struct {
    a: u32,
    b: u16,
    c: u16,
    d: [8]u8,

    /// From the registry form "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx", at compile time.
    pub fn parse(comptime s: []const u8) GUID {
        return comptime blk: {
            if (s.len != 36) @compileError("GUID must be 36 characters: " ++ s);
            var g: GUID = undefined;
            g.a = std.fmt.parseInt(u32, s[0..8], 16) catch unreachable;
            g.b = std.fmt.parseInt(u16, s[9..13], 16) catch unreachable;
            g.c = std.fmt.parseInt(u16, s[14..18], 16) catch unreachable;
            g.d[0] = std.fmt.parseInt(u8, s[19..21], 16) catch unreachable;
            g.d[1] = std.fmt.parseInt(u8, s[21..23], 16) catch unreachable;
            for (0..6) |i| g.d[2 + i] = std.fmt.parseInt(u8, s[24 + 2 * i .. 26 + 2 * i], 16) catch unreachable;
            break :blk g;
        };
    }
};

pub fn succeeded(hr: HRESULT) bool {
    return hr >= 0;
}

pub fn hresult(comptime x: u32) HRESULT {
    return @bitCast(x);
}

pub const E_OUTOFMEMORY = hresult(0x8007000E);
pub const E_NOINTERFACE = hresult(0x80004002);
pub const E_NOTIMPL = hresult(0x80004001);
pub const E_INVALIDARG = hresult(0x80070057);
pub const E_FAIL = hresult(0x80004005);
pub const S_OK: HRESULT = 0;
pub const S_FALSE: HRESULT = 1;
/// D2DERR_RECREATE_TARGET: the device was lost; recreate device resources and draw again.
pub const D2DERR_RECREATE_TARGET = hresult(0x8899000C);

pub const IID_IUnknown = GUID.parse("00000000-0000-0000-c000-000000000046");

pub const IUnknownVtbl = extern struct {
    QueryInterface: *const fn (Self, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (Self) callconv(.winapi) u32,
    Release: *const fn (Self) callconv(.winapi) u32,
};

fn unknownVtbl(obj: anytype) *const IUnknownVtbl {
    return @as(*const *const IUnknownVtbl, @ptrCast(@alignCast(obj))).*;
}

/// Releases any COM interface pointer.
pub fn release(obj: anytype) void {
    _ = unknownVtbl(obj).Release(@ptrCast(obj));
}

/// AddRefs any COM interface pointer and returns it.
pub fn addRef(obj: anytype) @TypeOf(obj) {
    _ = unknownVtbl(obj).AddRef(@ptrCast(obj));
    return obj;
}

/// QueryInterface for `T` (which declares `pub const iid`), or null.
pub fn query(comptime T: type, obj: anytype) ?*T {
    var out: ?*anyopaque = null;
    if (!succeeded(unknownVtbl(obj).QueryInterface(@ptrCast(obj), &T.iid, &out))) return null;
    return @ptrCast(@alignCast(out));
}

pub const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// UTF-8 to a NUL-terminated UTF-16 string (invalid sequences become U+FFFD).
pub fn wide(gpa: std.mem.Allocator, s: []const u8) error{OutOfMemory}![:0]u16 {
    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, s.len + 1);
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try out.append(gpa, 0xFFFD);
            i += 1;
            continue;
        };
        if (i + n > s.len) {
            try out.append(gpa, 0xFFFD);
            break;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + n]) catch {
            try out.append(gpa, 0xFFFD);
            i += 1;
            continue;
        };
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            try out.append(gpa, @intCast(0xD800 + (v >> 10)));
            try out.append(gpa, @intCast(0xDC00 + (v & 0x3FF)));
        } else try out.append(gpa, @intCast(cp));
        i += n;
    }
    return out.toOwnedSliceSentinel(gpa, 0);
}

/// UTF-16 (possibly with unpaired surrogates) to UTF-8; unpaired surrogates become U+FFFD.
pub fn narrow(gpa: std.mem.Allocator, s: []const u16) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, s.len);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        var cp: u21 = s[i];
        if (cp >= 0xD800 and cp <= 0xDBFF and i + 1 < s.len and s[i + 1] >= 0xDC00 and s[i + 1] <= 0xDFFF) {
            cp = 0x10000 + ((cp - 0xD800) << 10) + (s[i + 1] - 0xDC00);
            i += 1;
        } else if (cp >= 0xD800 and cp <= 0xDFFF) cp = 0xFFFD;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try out.appendSlice(gpa, buf[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- kernel32 / ole32 / shlwapi
/// A monotonic tick count and its frequency (ticks per second), for deadlines.
pub extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) i32;
pub extern "kernel32" fn QueryPerformanceFrequency(freq: *i64) callconv(.winapi) i32;
pub extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, coinit: u32) callconv(.winapi) HRESULT;
pub extern "ole32" fn CoUninitialize() callconv(.winapi) void;
pub extern "ole32" fn CoCreateInstance(clsid: *const GUID, outer: ?*anyopaque, ctx: u32, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT;
pub const COINIT_MULTITHREADED = 0x0;
pub const COINIT_APARTMENTTHREADED = 0x2;
pub const COINIT_DISABLE_OLE1DDE = 0x4;
pub const CLSCTX_INPROC_SERVER = 0x1;

/// IStream, only the slots we use (memory streams for XmlLite and WIC).
pub const IStream = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        Read: *const fn (Self, [*]u8, u32, ?*u32) callconv(.winapi) HRESULT, // 3
        Write: *const fn (Self, [*]const u8, u32, ?*u32) callconv(.winapi) HRESULT, // 4
        Seek: *const fn (Self, i64, u32, ?*u64) callconv(.winapi) HRESULT, // 5
    },
    pub const SEEK_SET = 0;
    pub const SEEK_END = 2;

    /// Copies the whole stream into `gpa` memory.
    pub fn readAll(self: *IStream, gpa: std.mem.Allocator) error{ OutOfMemory, StreamFailed }![]u8 {
        var size: u64 = 0;
        if (!succeeded(self.vtbl.Seek(self, 0, SEEK_END, &size))) return error.StreamFailed;
        if (!succeeded(self.vtbl.Seek(self, 0, SEEK_SET, null))) return error.StreamFailed;
        const buf = try gpa.alloc(u8, @intCast(size));
        errdefer gpa.free(buf);
        var got: u32 = 0;
        if (!succeeded(self.vtbl.Read(self, buf.ptr, @intCast(buf.len), &got)) or got != buf.len) return error.StreamFailed;
        return buf;
    }
};

/// A read/write stream over a copy of `data` (or empty). Release when done.
pub extern "shlwapi" fn SHCreateMemStream(data: ?[*]const u8, len: u32) callconv(.winapi) ?*IStream;

test "GUID.parse" {
    const g = GUID.parse("7279FC81-709D-4095-B63D-69FE4B0D9030");
    try std.testing.expectEqual(0x7279FC81, g.a);
    try std.testing.expectEqual(0x709D, g.b);
    try std.testing.expectEqual(0x4095, g.c);
    try std.testing.expectEqualSlices(u8, &.{ 0xB6, 0x3D, 0x69, 0xFE, 0x4B, 0x0D, 0x90, 0x30 }, &g.d);
}

test "wide and narrow round trip, astral plane" {
    const gpa = std.testing.allocator;
    const w = try wide(gpa, "a₁𝑥");
    defer gpa.free(w);
    try std.testing.expectEqual(4, w.len); // a, ₁, surrogate pair
    const n = try narrow(gpa, w);
    defer gpa.free(n);
    try std.testing.expectEqualStrings("a₁𝑥", n);
}
