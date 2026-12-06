//! Windows Imaging Component bindings: decode images to premultiplied BGRA, encode PNG.
//! Requires COM to be initialised on the calling thread (CoInitializeEx), as WIC does.

const std = @import("std");
const base = @import("base.zig");
const GUID = base.GUID;
const HRESULT = base.HRESULT;
const Pad = base.Pad;
const Self = base.Self;
const IUnknownVtbl = base.IUnknownVtbl;

pub const Error = error{ImagingFailed};

fn check(hr: HRESULT) Error!void {
    if (!base.succeeded(hr)) return error.ImagingFailed;
}

pub const CLSID_ImagingFactory = GUID.parse("cacaf262-9370-4615-a13b-9f5539da4c0a");
pub const PixelFormat32bppPBGRA = GUID.parse("6fddc324-4e03-4bfe-b185-3d77768dc910");
pub const PixelFormat32bppBGRA = GUID.parse("6fddc324-4e03-4bfe-b185-3d77768dc90f");
pub const ContainerFormatPng = GUID.parse("1b7cfaf4-713f-473c-bbcd-6137425faeaf");

const SourceVtbl = extern struct {
    unk: IUnknownVtbl,
    GetSize: *const fn (Self, *u32, *u32) callconv(.winapi) HRESULT, // 3
    _p4: [3]Pad, // 4 GetPixelFormat, 5 GetResolution, 6 CopyPalette
    CopyPixels: *const fn (Self, ?*const anyopaque, u32, u32, [*]u8) callconv(.winapi) HRESULT, // 7
};
const Source = extern struct { vtbl: *const SourceVtbl };

const Decoder = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [10]Pad, // 3 QueryCapability .. 12 GetFrameCount
        GetFrame: *const fn (Self, u32, *?*Source) callconv(.winapi) HRESULT, // 13
    },
};

const Converter = extern struct {
    vtbl: *const extern struct {
        src: SourceVtbl, // 0..7
        Initialize: *const fn (Self, *Source, *const GUID, u32, ?*anyopaque, f64, u32) callconv(.winapi) HRESULT, // 8
    },
};

const Encoder = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        Initialize: *const fn (Self, *base.IStream, u32) callconv(.winapi) HRESULT, // 3
        _p4: [6]Pad, // 4 GetContainerFormat .. 9 SetPreview
        CreateNewFrame: *const fn (Self, *?*FrameEncode, ?*?*anyopaque) callconv(.winapi) HRESULT, // 10
        Commit: *const fn (Self) callconv(.winapi) HRESULT, // 11
    },
};

const FrameEncode = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        Initialize: *const fn (Self, ?*anyopaque) callconv(.winapi) HRESULT, // 3
        SetSize: *const fn (Self, u32, u32) callconv(.winapi) HRESULT, // 4
        SetResolution: *const fn (Self, f64, f64) callconv(.winapi) HRESULT, // 5
        SetPixelFormat: *const fn (Self, *GUID) callconv(.winapi) HRESULT, // 6
        _p7: [3]Pad, // 7 SetColorContexts, 8 SetPalette, 9 SetThumbnail
        WritePixels: *const fn (Self, u32, u32, u32, [*]const u8) callconv(.winapi) HRESULT, // 10
        _p11: Pad, // 11 WriteSource
        Commit: *const fn (Self) callconv(.winapi) HRESULT, // 12
    },
};

pub const Factory = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: Pad, // 3 CreateDecoderFromFilename
        CreateDecoderFromStream: *const fn (Self, *base.IStream, ?*const GUID, u32, *?*Decoder) callconv(.winapi) HRESULT, // 4
        _p5: [3]Pad, // 5 CreateDecoderFromFileHandle, 6 CreateComponentInfo, 7 CreateDecoder
        CreateEncoder: *const fn (Self, *const GUID, ?*const GUID, *?*Encoder) callconv(.winapi) HRESULT, // 8
        _p9: Pad, // 9 CreatePalette
        CreateFormatConverter: *const fn (Self, *?*Converter) callconv(.winapi) HRESULT, // 10
    },
    pub const iid = GUID.parse("ec5ec8a9-c395-4314-9c77-54d7a935ff70");

    pub fn create() Error!*Factory {
        var out: ?*anyopaque = null;
        try check(base.CoCreateInstance(&CLSID_ImagingFactory, null, base.CLSCTX_INPROC_SERVER, &iid, &out));
        return @ptrCast(@alignCast(out.?));
    }

    /// Decodes the first frame of an encoded image (PNG, JPEG, GIF, BMP, TIFF, WebP...) to
    /// premultiplied BGRA. Images larger than `max_pixels` are refused.
    pub fn decode(self: *Factory, gpa: std.mem.Allocator, bytes: []const u8, max_pixels: u64) (Error || error{ OutOfMemory, LimitExceeded })!Pixels {
        const stream = base.SHCreateMemStream(bytes.ptr, @intCast(bytes.len)) orelse return error.OutOfMemory;
        defer base.release(stream);
        var dec: ?*Decoder = null;
        try check(self.vtbl.CreateDecoderFromStream(self, stream, null, 0, &dec));
        defer base.release(dec.?);
        var frame: ?*Source = null;
        try check(dec.?.vtbl.GetFrame(dec.?, 0, &frame));
        defer base.release(frame.?);
        var conv: ?*Converter = null;
        try check(self.vtbl.CreateFormatConverter(self, &conv));
        defer base.release(conv.?);
        try check(conv.?.vtbl.Initialize(conv.?, frame.?, &PixelFormat32bppPBGRA, 0, null, 0, 0));
        const src: *Source = @ptrCast(conv.?);
        var w: u32 = 0;
        var h: u32 = 0;
        try check(src.vtbl.GetSize(src, &w, &h));
        // Reject zero dimensions and huge widths so `w * 4` cannot overflow u32 when `h == 0`.
        if (w == 0 or h == 0 or @as(u64, w) * h > max_pixels or w > std.math.maxInt(u32) / 4) return error.LimitExceeded;
        const data = try gpa.alloc(u8, @as(usize, w) * h * 4);
        errdefer gpa.free(data);
        try check(src.vtbl.CopyPixels(src, null, w * 4, @intCast(data.len), data.ptr));
        return .{ .width = w, .height = h, .data = data };
    }

    /// Encodes premultiplied BGRA pixels as PNG (straight alpha, as PNG requires).
    pub fn encodePng(self: *Factory, gpa: std.mem.Allocator, px: Pixels) (Error || error{OutOfMemory})![]u8 {
        // Unpremultiply into a temporary copy.
        const straight = try gpa.alloc(u8, px.data.len);
        defer gpa.free(straight);
        var i: usize = 0;
        while (i + 4 <= px.data.len) : (i += 4) {
            const a = px.data[i + 3];
            straight[i + 3] = a;
            for (0..3) |c| {
                straight[i + c] = if (a == 0) 0 else @intCast(@min(255, (@as(u32, px.data[i + c]) * 255 + a / 2) / a));
            }
        }

        const stream = base.SHCreateMemStream(null, 0) orelse return error.OutOfMemory;
        defer base.release(stream);
        var enc: ?*Encoder = null;
        try check(self.vtbl.CreateEncoder(self, &ContainerFormatPng, null, &enc));
        defer base.release(enc.?);
        try check(enc.?.vtbl.Initialize(enc.?, stream, 2)); // WICBitmapEncoderNoCache
        var frame: ?*FrameEncode = null;
        var bag: ?*anyopaque = null;
        try check(enc.?.vtbl.CreateNewFrame(enc.?, &frame, &bag));
        defer base.release(frame.?);
        defer if (bag) |b| base.release(b);
        try check(frame.?.vtbl.Initialize(frame.?, bag));
        try check(frame.?.vtbl.SetSize(frame.?, px.width, px.height));
        try check(frame.?.vtbl.SetResolution(frame.?, 96, 96));
        var fmt = PixelFormat32bppBGRA;
        try check(frame.?.vtbl.SetPixelFormat(frame.?, &fmt));
        if (!std.meta.eql(fmt, PixelFormat32bppBGRA)) return error.ImagingFailed;
        try check(frame.?.vtbl.WritePixels(frame.?, px.height, px.width * 4, @intCast(straight.len), straight.ptr));
        try check(frame.?.vtbl.Commit(frame.?));
        try check(enc.?.vtbl.Commit(enc.?));
        return stream.readAll(gpa) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamFailed => error.ImagingFailed,
        };
    }
};

/// Premultiplied BGRA, rows of `width * 4` bytes.
pub const Pixels = struct {
    width: u32,
    height: u32,
    data: []u8,

    pub fn deinit(self: *Pixels, gpa: std.mem.Allocator) void {
        gpa.free(self.data);
        self.* = undefined;
    }
};
