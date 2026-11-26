//! Direct2D 1.1 bindings (d2d1.h, d2d1_1.h): only what qwire uses.
//! Slot numbers follow the C vtables in the Windows SDK headers.

const std = @import("std");
const base = @import("base.zig");
const GUID = base.GUID;
const HRESULT = base.HRESULT;
const BOOL = base.BOOL;
const Pad = base.Pad;
const Self = base.Self;
const IUnknownVtbl = base.IUnknownVtbl;

pub const Error = error{ Direct2DFailed, RecreateTarget };

pub fn check(hr: HRESULT) Error!void {
    if (hr == base.D2DERR_RECREATE_TARGET) return error.RecreateTarget;
    if (!base.succeeded(hr)) return error.Direct2DFailed;
}

// ---------------------------------------------------------------- types
pub const ColorF = extern struct { r: f32, g: f32, b: f32, a: f32 = 1 };
pub const Point2F = extern struct { x: f32, y: f32 };
pub const Point2U = extern struct { x: u32, y: u32 };
pub const SizeF = extern struct { width: f32, height: f32 };
pub const SizeU = extern struct { width: u32, height: u32 };
pub const RectF = extern struct {
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,
    pub const infinite: RectF = .{ .left = -std.math.floatMax(f32), .top = -std.math.floatMax(f32), .right = std.math.floatMax(f32), .bottom = std.math.floatMax(f32) };
};
pub const RectU = extern struct { left: u32, top: u32, right: u32, bottom: u32 };
pub const Matrix3x2F = extern struct {
    m11: f32 = 1,
    m12: f32 = 0,
    m21: f32 = 0,
    m22: f32 = 1,
    dx: f32 = 0,
    dy: f32 = 0,
    pub const identity: Matrix3x2F = .{};
};
pub const BezierSegment = extern struct { p1: Point2F, p2: Point2F, p3: Point2F };
pub const QuadraticBezierSegment = extern struct { p1: Point2F, p2: Point2F };
pub const GradientStop = extern struct { position: f32, color: ColorF };
pub const BrushProperties = extern struct { opacity: f32 = 1, transform: Matrix3x2F = .{} };
pub const LinearGradientBrushProperties = extern struct { start: Point2F, end: Point2F };
pub const RadialGradientBrushProperties = extern struct { center: Point2F, origin_offset: Point2F, radius_x: f32, radius_y: f32 };
pub const PixelFormat = extern struct { format: u32 = DXGI_FORMAT_B8G8R8A8_UNORM, alpha_mode: u32 = ALPHA_MODE_PREMULTIPLIED };
pub const BitmapProperties1 = extern struct {
    pixel_format: PixelFormat = .{},
    dpi_x: f32 = 96,
    dpi_y: f32 = 96,
    options: u32 = 0,
    color_context: ?*anyopaque = null,
};
pub const MappedRect = extern struct { pitch: u32, bits: [*]u8 };
pub const ImageBrushProperties = extern struct {
    source: RectF,
    extend_x: u32 = EXTEND_MODE_WRAP,
    extend_y: u32 = EXTEND_MODE_WRAP,
    interpolation: u32 = INTERPOLATION_MODE_LINEAR,
};
pub const StrokeStyleProperties1 = extern struct {
    start_cap: u32 = CAP_STYLE_FLAT,
    end_cap: u32 = CAP_STYLE_FLAT,
    dash_cap: u32 = CAP_STYLE_FLAT,
    line_join: u32 = LINE_JOIN_MITER_OR_BEVEL,
    miter_limit: f32 = 4,
    dash_style: u32 = DASH_STYLE_SOLID,
    dash_offset: f32 = 0,
    transform_type: u32 = STROKE_TRANSFORM_TYPE_NORMAL,
};
pub const LayerParameters1 = extern struct {
    /// Infinite (Direct2D recognises ±FLT_MAX as "no bounds"). Clipped layers pass their
    /// clip's bounds instead: with a geometric mask under rotation plus scaling, infinite
    /// bounds lose the whole layer.
    content_bounds: RectF = .infinite,
    geometric_mask: ?*Geometry = null,
    mask_antialias_mode: u32 = ANTIALIAS_MODE_PER_PRIMITIVE,
    mask_transform: Matrix3x2F = .{},
    opacity: f32 = 1,
    opacity_brush: ?*Brush = null,
    layer_options: u32 = 0,
};
pub const FactoryOptions = extern struct { debug_level: u32 = 0 };

pub const DXGI_FORMAT_B8G8R8A8_UNORM = 87;
pub const ALPHA_MODE_PREMULTIPLIED = 1;
pub const BITMAP_OPTIONS_TARGET = 0x1;
pub const BITMAP_OPTIONS_CANNOT_DRAW = 0x2;
pub const BITMAP_OPTIONS_CPU_READ = 0x4;
pub const MAP_OPTIONS_READ = 0x1;
pub const FACTORY_TYPE_SINGLE_THREADED = 0;
pub const FACTORY_TYPE_MULTI_THREADED = 1;
pub const FILL_MODE_ALTERNATE = 0;
pub const FILL_MODE_WINDING = 1;
pub const FIGURE_BEGIN_FILLED = 0;
pub const FIGURE_BEGIN_HOLLOW = 1;
pub const FIGURE_END_OPEN = 0;
pub const FIGURE_END_CLOSED = 1;
pub const CAP_STYLE_FLAT = 0;
pub const CAP_STYLE_SQUARE = 1;
pub const CAP_STYLE_ROUND = 2;
pub const LINE_JOIN_MITER = 0;
pub const LINE_JOIN_BEVEL = 1;
pub const LINE_JOIN_ROUND = 2;
pub const LINE_JOIN_MITER_OR_BEVEL = 3;
pub const DASH_STYLE_SOLID = 0;
pub const DASH_STYLE_CUSTOM = 5;
pub const STROKE_TRANSFORM_TYPE_NORMAL = 0;
pub const STROKE_TRANSFORM_TYPE_FIXED = 1;
pub const ANTIALIAS_MODE_PER_PRIMITIVE = 0;
pub const ANTIALIAS_MODE_ALIASED = 1;
pub const TEXT_ANTIALIAS_MODE_GRAYSCALE = 2;
pub const GAMMA_2_2 = 0;
pub const GAMMA_1_0 = 1;
pub const EXTEND_MODE_CLAMP = 0;
pub const EXTEND_MODE_WRAP = 1;
pub const EXTEND_MODE_MIRROR = 2;
pub const COMBINE_MODE_UNION = 0;
pub const COMBINE_MODE_INTERSECT = 1;
pub const DEFAULT_FLATTENING_TOLERANCE: f32 = 0.25;
pub const INTERPOLATION_MODE_LINEAR = 1;
pub const COMPOSITE_MODE_SOURCE_OVER = 0;
pub const MEASURING_MODE_NATURAL = 0;

// ---------------------------------------------------------------- factory
pub extern "d2d1" fn D2D1CreateFactory(factory_type: u32, riid: *const GUID, options: ?*const FactoryOptions, out: *?*anyopaque) callconv(.winapi) HRESULT;

pub const Factory1 = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [5]Pad, // 3 ReloadSystemMetrics .. 7 CreateEllipseGeometry
        CreateGeometryGroup: *const fn (Self, u32, [*]const *Geometry, u32, *?*Geometry) callconv(.winapi) HRESULT, // 8
        CreateTransformedGeometry: *const fn (Self, *Geometry, *const Matrix3x2F, *?*Geometry) callconv(.winapi) HRESULT, // 9
        CreatePathGeometry: *const fn (Self, *?*PathGeometry) callconv(.winapi) HRESULT, // 10
        _p11: [6]Pad, // 11 CreateStrokeStyle .. 16 CreateDCRenderTarget
        CreateDevice: *const fn (Self, *anyopaque, *?*Device) callconv(.winapi) HRESULT, // 17
        CreateStrokeStyle: *const fn (Self, *const StrokeStyleProperties1, ?[*]const f32, u32, *?*StrokeStyle) callconv(.winapi) HRESULT, // 18
    },
    pub const iid = GUID.parse("bb12d362-daee-4b9a-aa1d-14ba401cfa1f");

    pub fn create(multithreaded: bool) Error!*Factory1 {
        var out: ?*anyopaque = null;
        try check(D2D1CreateFactory(if (multithreaded) FACTORY_TYPE_MULTI_THREADED else FACTORY_TYPE_SINGLE_THREADED, &iid, null, &out));
        return @ptrCast(@alignCast(out.?));
    }
    pub fn createPathGeometry(self: *Factory1) Error!*PathGeometry {
        var out: ?*PathGeometry = null;
        try check(self.vtbl.CreatePathGeometry(self, &out));
        return out.?;
    }
    pub fn createTransformedGeometry(self: *Factory1, g: *Geometry, m: Matrix3x2F) Error!*Geometry {
        var out: ?*Geometry = null;
        try check(self.vtbl.CreateTransformedGeometry(self, g, &m, &out));
        return out.?;
    }
    pub fn createGeometryGroup(self: *Factory1, fill_mode: u32, geometries: []const *Geometry) Error!*Geometry {
        var out: ?*Geometry = null;
        try check(self.vtbl.CreateGeometryGroup(self, fill_mode, geometries.ptr, @intCast(geometries.len), &out));
        return out.?;
    }
    pub fn createStrokeStyle(self: *Factory1, props: StrokeStyleProperties1, dashes: []const f32) Error!*StrokeStyle {
        var out: ?*StrokeStyle = null;
        try check(self.vtbl.CreateStrokeStyle(self, &props, if (dashes.len == 0) null else dashes.ptr, @intCast(dashes.len), &out));
        return out.?;
    }
    /// `dxgi_device` is an IDXGIDevice.
    pub fn createDevice(self: *Factory1, dxgi_device: *anyopaque) Error!*Device {
        var out: ?*Device = null;
        try check(self.vtbl.CreateDevice(self, dxgi_device, &out));
        return out.?;
    }
};

pub const Device = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: Pad, // 3 GetFactory
        CreateDeviceContext: *const fn (Self, u32, *?*DeviceContext) callconv(.winapi) HRESULT, // 4
    },
    pub fn createDeviceContext(self: *Device) Error!*DeviceContext {
        var out: ?*DeviceContext = null;
        try check(self.vtbl.CreateDeviceContext(self, 0, &out));
        return out.?;
    }
};

// ---------------------------------------------------------------- geometry
const GeometryVtbl = extern struct {
    unk: IUnknownVtbl,
    _p3: Pad, // 3 GetFactory
    GetBounds: *const fn (Self, ?*const Matrix3x2F, *RectF) callconv(.winapi) HRESULT, // 4
    GetWidenedBounds: *const fn (Self, f32, ?*StrokeStyle, ?*const Matrix3x2F, f32, *RectF) callconv(.winapi) HRESULT, // 5
    _p6: [5]Pad, // 6 StrokeContainsPoint .. 10 Tessellate
    CombineWithGeometry: *const fn (Self, *Geometry, u32, ?*const Matrix3x2F, f32, *anyopaque) callconv(.winapi) HRESULT, // 11
    _p12: [2]Pad, // 12 Outline, 13 ComputeArea
    ComputeLength: *const fn (Self, ?*const Matrix3x2F, f32, *f32) callconv(.winapi) HRESULT, // 14
    ComputePointAtLength: *const fn (Self, f32, ?*const Matrix3x2F, f32, ?*Point2F, ?*Point2F) callconv(.winapi) HRESULT, // 15
    _p16: Pad, // 16 Widen
};

pub const Geometry = extern struct {
    vtbl: *const GeometryVtbl,
    pub fn bounds(self: *Geometry, m: ?Matrix3x2F) Error!RectF {
        var r: RectF = undefined;
        try check(self.vtbl.GetBounds(self, if (m) |*x| x else null, &r));
        return r;
    }
    pub fn widenedBounds(self: *Geometry, width: f32, style: ?*StrokeStyle, m: ?Matrix3x2F) Error!RectF {
        var r: RectF = undefined;
        try check(self.vtbl.GetWidenedBounds(self, width, style, if (m) |*x| x else null, DEFAULT_FLATTENING_TOLERANCE, &r));
        return r;
    }
    /// Writes `self <mode> other` into `sink` (an ID2D1GeometrySink from a new path geometry).
    pub fn combine(self: *Geometry, other: *Geometry, mode: u32, sink: *GeometrySink) Error!void {
        try check(self.vtbl.CombineWithGeometry(self, other, mode, null, DEFAULT_FLATTENING_TOLERANCE, sink));
    }
};

pub const PathGeometry = extern struct {
    vtbl: *const extern struct {
        geo: GeometryVtbl, // 0..16
        Open: *const fn (Self, *?*GeometrySink) callconv(.winapi) HRESULT, // 17
    },
    pub fn open(self: *PathGeometry) Error!*GeometrySink {
        var out: ?*GeometrySink = null;
        try check(self.vtbl.Open(self, &out));
        return out.?;
    }
    pub fn geometry(self: *PathGeometry) *Geometry {
        return @ptrCast(self);
    }
};

pub const SimplifiedGeometrySinkVtbl = extern struct {
    unk: IUnknownVtbl,
    SetFillMode: *const fn (Self, u32) callconv(.winapi) void, // 3
    SetSegmentFlags: *const fn (Self, u32) callconv(.winapi) void, // 4
    BeginFigure: *const fn (Self, Point2F, u32) callconv(.winapi) void, // 5
    AddLines: *const fn (Self, [*]const Point2F, u32) callconv(.winapi) void, // 6
    AddBeziers: *const fn (Self, [*]const BezierSegment, u32) callconv(.winapi) void, // 7
    EndFigure: *const fn (Self, u32) callconv(.winapi) void, // 8
    Close: *const fn (Self) callconv(.winapi) HRESULT, // 9
};

pub const GeometrySink = extern struct {
    vtbl: *const extern struct {
        s: SimplifiedGeometrySinkVtbl, // 0..9
        AddLine: *const fn (Self, Point2F) callconv(.winapi) void, // 10
        AddBezier: *const fn (Self, *const BezierSegment) callconv(.winapi) void, // 11
        AddQuadraticBezier: *const fn (Self, *const QuadraticBezierSegment) callconv(.winapi) void, // 12
    },
    pub fn setFillMode(self: *GeometrySink, mode: u32) void {
        self.vtbl.s.SetFillMode(self, mode);
    }
    pub fn beginFigure(self: *GeometrySink, p: Point2F, filled: bool) void {
        self.vtbl.s.BeginFigure(self, p, if (filled) FIGURE_BEGIN_FILLED else FIGURE_BEGIN_HOLLOW);
    }
    pub fn endFigure(self: *GeometrySink, closed: bool) void {
        self.vtbl.s.EndFigure(self, if (closed) FIGURE_END_CLOSED else FIGURE_END_OPEN);
    }
    pub fn addLine(self: *GeometrySink, p: Point2F) void {
        self.vtbl.AddLine(self, p);
    }
    pub fn addBezier(self: *GeometrySink, b: BezierSegment) void {
        self.vtbl.AddBezier(self, &b);
    }
    pub fn addQuadraticBezier(self: *GeometrySink, q: QuadraticBezierSegment) void {
        self.vtbl.AddQuadraticBezier(self, &q);
    }
    pub fn close(self: *GeometrySink) Error!void {
        try check(self.vtbl.s.Close(self));
    }
};

pub const StrokeStyle = extern struct { vtbl: *const IUnknownVtbl };

// ---------------------------------------------------------------- brushes, bitmaps, images
pub const Brush = extern struct { vtbl: *const IUnknownVtbl };
pub const SolidColorBrush = extern struct {
    vtbl: *const IUnknownVtbl,
    pub fn brush(self: *SolidColorBrush) *Brush {
        return @ptrCast(self);
    }
};
pub const GradientStopCollection = extern struct { vtbl: *const IUnknownVtbl };
pub const Image = extern struct { vtbl: *const IUnknownVtbl };

pub const Bitmap1 = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [5]Pad, // 3 GetFactory, 4 GetSize, 5 GetPixelSize, 6 GetPixelFormat, 7 GetDpi
        CopyFromBitmap: *const fn (Self, ?*const Point2U, *Bitmap1, ?*const RectU) callconv(.winapi) HRESULT, // 8
        _p9: [5]Pad, // 9 CopyFromRenderTarget, 10 CopyFromMemory, 11 GetColorContext, 12 GetOptions, 13 GetSurface
        Map: *const fn (Self, u32, *MappedRect) callconv(.winapi) HRESULT, // 14
        Unmap: *const fn (Self) callconv(.winapi) HRESULT, // 15
    },
    pub fn copyFrom(self: *Bitmap1, other: *Bitmap1) Error!void {
        try check(self.vtbl.CopyFromBitmap(self, null, other, null));
    }
    pub fn map(self: *Bitmap1) Error!MappedRect {
        var m: MappedRect = undefined;
        try check(self.vtbl.Map(self, MAP_OPTIONS_READ, &m));
        return m;
    }
    pub fn unmap(self: *Bitmap1) void {
        _ = self.vtbl.Unmap(self);
    }
    pub fn image(self: *Bitmap1) *Image {
        return @ptrCast(self);
    }
};

pub const CommandList = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [2]Pad, // 3 GetFactory, 4 Stream
        Close: *const fn (Self) callconv(.winapi) HRESULT, // 5
    },
    pub fn close(self: *CommandList) Error!void {
        try check(self.vtbl.Close(self));
    }
    pub fn image(self: *CommandList) *Image {
        return @ptrCast(self);
    }
};

/// ID2D1DeviceContext4 (Windows 10 1703): colour bitmap and SVG glyphs.
pub const DeviceContext4 = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [108]Pad, // 3 .. 110 (ID2D1RenderTarget .. ID2D1DeviceContext4::DrawTextLayout)
        DrawColorBitmapGlyphRun: *const fn (Self, u32, Point2F, *const GlyphRun, u32, u32) callconv(.winapi) void, // 111
        DrawSvgGlyphRun: *const fn (Self, Point2F, *const GlyphRun, ?*Brush, ?*anyopaque, u32, u32) callconv(.winapi) void, // 112
    },
    pub const iid = GUID.parse("8c427831-3d90-4476-b647-c4fae349e4db");
};

/// DWRITE_GLYPH_RUN (declared here to keep d2d free of the dwrite bindings).
pub const GlyphRun = extern struct {
    font_face: *anyopaque,
    font_em_size: f32,
    glyph_count: u32,
    glyph_indices: [*]const u16,
    glyph_advances: ?[*]const f32,
    glyph_offsets: ?[*]const GlyphOffset,
    is_sideways: BOOL = 0,
    bidi_level: u32 = 0,
};
pub const GlyphOffset = extern struct { advance_offset: f32, ascender_offset: f32 };

// ---------------------------------------------------------------- device context
pub const DeviceContext = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        GetFactory: *const fn (Self, *?*Factory1) callconv(.winapi) void, // 3
        _p4: [4]Pad, // 4 CreateBitmap .. 7 CreateBitmapBrush
        CreateSolidColorBrush: *const fn (Self, *const ColorF, ?*const BrushProperties, *?*SolidColorBrush) callconv(.winapi) HRESULT, // 8
        CreateGradientStopCollection: *const fn (Self, [*]const GradientStop, u32, u32, u32, *?*GradientStopCollection) callconv(.winapi) HRESULT, // 9
        CreateLinearGradientBrush: *const fn (Self, *const LinearGradientBrushProperties, ?*const BrushProperties, *GradientStopCollection, *?*Brush) callconv(.winapi) HRESULT, // 10
        CreateRadialGradientBrush: *const fn (Self, *const RadialGradientBrushProperties, ?*const BrushProperties, *GradientStopCollection, *?*Brush) callconv(.winapi) HRESULT, // 11
        _p12: [10]Pad, // 12 CreateCompatibleRenderTarget .. 21 FillEllipse
        DrawGeometry: *const fn (Self, *Geometry, *Brush, f32, ?*StrokeStyle) callconv(.winapi) void, // 22
        FillGeometry: *const fn (Self, *Geometry, *Brush, ?*Brush) callconv(.winapi) void, // 23
        _p24: [2]Pad, // 24 FillMesh, 25 FillOpacityMask
        DrawBitmap: *const fn (Self, *Bitmap1, ?*const RectF, f32, u32, ?*const RectF) callconv(.winapi) void, // 26
        _p27: [2]Pad, // 27 DrawText, 28 DrawTextLayout
        DrawGlyphRun: *const fn (Self, Point2F, *const GlyphRun, *Brush, u32) callconv(.winapi) void, // 29
        SetTransform: *const fn (Self, *const Matrix3x2F) callconv(.winapi) void, // 30
        GetTransform: *const fn (Self, *Matrix3x2F) callconv(.winapi) void, // 31
        SetAntialiasMode: *const fn (Self, u32) callconv(.winapi) void, // 32
        GetAntialiasMode: *const fn (Self) callconv(.winapi) u32, // 33
        SetTextAntialiasMode: *const fn (Self, u32) callconv(.winapi) void, // 34
        GetTextAntialiasMode: *const fn (Self) callconv(.winapi) u32, // 35
        SetTextRenderingParams: *const fn (Self, ?*anyopaque) callconv(.winapi) void, // 36
        GetTextRenderingParams: *const fn (Self, *?*anyopaque) callconv(.winapi) void, // 37
        _p38: [3]Pad, // 38 SetTags, 39 GetTags, 40 PushLayer
        PopLayer: *const fn (Self) callconv(.winapi) void, // 41
        _p42: [3]Pad, // 42 Flush, 43 SaveDrawingState, 44 RestoreDrawingState
        PushAxisAlignedClip: *const fn (Self, *const RectF, u32) callconv(.winapi) void, // 45
        PopAxisAlignedClip: *const fn (Self) callconv(.winapi) void, // 46
        Clear: *const fn (Self, ?*const ColorF) callconv(.winapi) void, // 47
        BeginDraw: *const fn (Self) callconv(.winapi) void, // 48
        EndDraw: *const fn (Self, ?*u64, ?*u64) callconv(.winapi) HRESULT, // 49
        _p50: Pad, // 50 GetPixelFormat
        SetDpi: *const fn (Self, f32, f32) callconv(.winapi) void, // 51
        _p52: [5]Pad, // 52 GetDpi .. 56 IsSupported
        CreateBitmap: *const fn (Self, SizeU, ?*const anyopaque, u32, *const BitmapProperties1, *?*Bitmap1) callconv(.winapi) HRESULT, // 57
        _p58: [5]Pad, // 58 CreateBitmapFromWicBitmap .. 62 CreateBitmapFromDxgiSurface
        CreateEffect: *const fn (Self, *const GUID, *?*Effect) callconv(.winapi) HRESULT, // 63
        _p64: Pad, // 64 CreateGradientStopCollection
        CreateImageBrush: *const fn (Self, *Image, *const ImageBrushProperties, ?*const BrushProperties, *?*Brush) callconv(.winapi) HRESULT, // 65
        _p66: Pad, // 66 CreateBitmapBrush
        CreateCommandList: *const fn (Self, *?*CommandList) callconv(.winapi) HRESULT, // 67
        _p68: [4]Pad, // 68 IsDxgiFormatSupported .. 71 GetImageWorldBounds
        GetGlyphRunWorldBounds: *const fn (Self, Point2F, *const GlyphRun, u32, *RectF) callconv(.winapi) HRESULT, // 72
        GetDevice: *const fn (Self, *?*Device) callconv(.winapi) void, // 73
        SetTarget: *const fn (Self, ?*Image) callconv(.winapi) void, // 74
        GetTarget: *const fn (Self, *?*Image) callconv(.winapi) void, // 75
        _p76: [7]Pad, // 76 SetRenderingControls .. 82 DrawGlyphRun (with description)
        DrawImage: *const fn (Self, *Image, ?*const Point2F, ?*const RectF, u32, u32) callconv(.winapi) void, // 83
        _p84: [2]Pad, // 84 DrawGdiMetafile, 85 DrawBitmap
        PushLayer: *const fn (Self, *const LayerParameters1, ?*anyopaque) callconv(.winapi) void, // 86
    },

    /// The factory the context was created from (AddRef'd: release it).
    pub fn factory(self: *DeviceContext) *Factory1 {
        var out: ?*Factory1 = null;
        self.vtbl.GetFactory(self, &out);
        return out.?;
    }
    pub fn createSolidBrush(self: *DeviceContext, c: ColorF, opacity: f32) Error!*Brush {
        var out: ?*SolidColorBrush = null;
        try check(self.vtbl.CreateSolidColorBrush(self, &c, &.{ .opacity = opacity }, &out));
        return out.?.brush();
    }
    pub fn createGradientStops(self: *DeviceContext, stops: []const GradientStop, extend: u32) Error!*GradientStopCollection {
        var out: ?*GradientStopCollection = null;
        try check(self.vtbl.CreateGradientStopCollection(self, stops.ptr, @intCast(stops.len), GAMMA_2_2, extend, &out));
        return out.?;
    }
    pub fn createLinearGradientBrush(self: *DeviceContext, p: LinearGradientBrushProperties, bp: BrushProperties, stops: *GradientStopCollection) Error!*Brush {
        var out: ?*Brush = null;
        try check(self.vtbl.CreateLinearGradientBrush(self, &p, &bp, stops, &out));
        return out.?;
    }
    pub fn createRadialGradientBrush(self: *DeviceContext, p: RadialGradientBrushProperties, bp: BrushProperties, stops: *GradientStopCollection) Error!*Brush {
        var out: ?*Brush = null;
        try check(self.vtbl.CreateRadialGradientBrush(self, &p, &bp, stops, &out));
        return out.?;
    }
    pub fn drawGeometry(self: *DeviceContext, g: *Geometry, b: *Brush, width: f32, style: ?*StrokeStyle) void {
        self.vtbl.DrawGeometry(self, g, b, width, style);
    }
    pub fn fillGeometry(self: *DeviceContext, g: *Geometry, b: *Brush) void {
        self.vtbl.FillGeometry(self, g, b, null);
    }
    pub fn drawGlyphRun(self: *DeviceContext, origin: Point2F, run: *const GlyphRun, b: *Brush) void {
        self.vtbl.DrawGlyphRun(self, origin, run, b, MEASURING_MODE_NATURAL);
    }
    pub fn setTransform(self: *DeviceContext, m: Matrix3x2F) void {
        self.vtbl.SetTransform(self, &m);
    }
    pub fn getTransform(self: *DeviceContext) Matrix3x2F {
        var m: Matrix3x2F = .{};
        self.vtbl.GetTransform(self, &m);
        return m;
    }
    pub fn setAntialiasMode(self: *DeviceContext, mode: u32) void {
        self.vtbl.SetAntialiasMode(self, mode);
    }
    pub fn antialiasMode(self: *DeviceContext) u32 {
        return self.vtbl.GetAntialiasMode(self);
    }
    pub fn setTextAntialiasMode(self: *DeviceContext, mode: u32) void {
        self.vtbl.SetTextAntialiasMode(self, mode);
    }
    pub fn textAntialiasMode(self: *DeviceContext) u32 {
        return self.vtbl.GetTextAntialiasMode(self);
    }
    /// IDWriteRenderingParams (null: the defaults).
    pub fn setTextRenderingParams(self: *DeviceContext, params: ?*anyopaque) void {
        self.vtbl.SetTextRenderingParams(self, params);
    }
    /// The current params, AddRef'd (or null).
    pub fn textRenderingParams(self: *DeviceContext) ?*anyopaque {
        var out: ?*anyopaque = null;
        self.vtbl.GetTextRenderingParams(self, &out);
        return out;
    }
    pub fn pushLayer(self: *DeviceContext, p: LayerParameters1) void {
        self.vtbl.PushLayer(self, &p, null);
    }
    pub fn popLayer(self: *DeviceContext) void {
        self.vtbl.PopLayer(self);
    }
    pub fn pushAxisAlignedClip(self: *DeviceContext, r: RectF, mode: u32) void {
        self.vtbl.PushAxisAlignedClip(self, &r, mode);
    }
    pub fn popAxisAlignedClip(self: *DeviceContext) void {
        self.vtbl.PopAxisAlignedClip(self);
    }
    pub fn clear(self: *DeviceContext, c: ?ColorF) void {
        self.vtbl.Clear(self, if (c) |*x| x else null);
    }
    pub fn beginDraw(self: *DeviceContext) void {
        self.vtbl.BeginDraw(self);
    }
    pub fn endDraw(self: *DeviceContext) Error!void {
        try check(self.vtbl.EndDraw(self, null, null));
    }
    pub fn setDpi(self: *DeviceContext, dpi: f32) void {
        self.vtbl.SetDpi(self, dpi, dpi);
    }
    pub fn createBitmap(self: *DeviceContext, size: SizeU, props: BitmapProperties1) Error!*Bitmap1 {
        var out: ?*Bitmap1 = null;
        try check(self.vtbl.CreateBitmap(self, size, null, 0, &props, &out));
        return out.?;
    }
    /// A bitmap from premultiplied BGRA pixels (rows of `pitch` bytes).
    pub fn createBitmapFrom(self: *DeviceContext, size: SizeU, pixels: []const u8, pitch: u32) Error!*Bitmap1 {
        var out: ?*Bitmap1 = null;
        try check(self.vtbl.CreateBitmap(self, size, pixels.ptr, pitch, &.{}, &out));
        return out.?;
    }
    /// Draws a bitmap into `dest`; `nearest` uses nearest-neighbour sampling.
    pub fn drawBitmap(self: *DeviceContext, b: *Bitmap1, dest: RectF, opacity: f32, nearest: bool) void {
        self.vtbl.DrawBitmap(self, b, &dest, opacity, if (nearest) 0 else 1, null);
    }
    /// The device-space bounds of a glyph run drawn with the current transform.
    pub fn glyphRunWorldBounds(self: *DeviceContext, origin: Point2F, run: *const GlyphRun) Error!RectF {
        var r: RectF = undefined;
        try check(self.vtbl.GetGlyphRunWorldBounds(self, origin, run, 0, &r));
        return r;
    }
    pub fn createImageBrush(self: *DeviceContext, img: *Image, props: ImageBrushProperties, bp: BrushProperties) Error!*Brush {
        var out: ?*Brush = null;
        try check(self.vtbl.CreateImageBrush(self, img, &props, &bp, &out));
        return out.?;
    }
    pub fn createEffect(self: *DeviceContext, clsid: *const GUID) Error!*Effect {
        var out: ?*Effect = null;
        try check(self.vtbl.CreateEffect(self, clsid, &out));
        return out.?;
    }
    /// The device (AddRef'd: release it).
    pub fn device(self: *DeviceContext) *Device {
        var out: ?*Device = null;
        self.vtbl.GetDevice(self, &out);
        return out.?;
    }
    pub fn createCommandList(self: *DeviceContext) Error!*CommandList {
        var out: ?*CommandList = null;
        try check(self.vtbl.CreateCommandList(self, &out));
        return out.?;
    }
    pub fn setTarget(self: *DeviceContext, img: ?*Image) void {
        self.vtbl.SetTarget(self, img);
    }
    /// The current target (AddRef'd: release it), or null.
    pub fn target(self: *DeviceContext) ?*Image {
        var out: ?*Image = null;
        self.vtbl.GetTarget(self, &out);
        return out;
    }
    pub fn drawImage(self: *DeviceContext, img: *Image) void {
        self.vtbl.DrawImage(self, img, null, null, INTERPOLATION_MODE_LINEAR, COMPOSITE_MODE_SOURCE_OVER);
    }
};

// ---------------------------------------------------------------- effects

/// ID2D1Effect (with ID2D1Properties' SetValue).
pub const Effect = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [6]Pad, // 3 GetPropertyCount .. 8 SetValueByName
        SetValue: *const fn (Self, u32, u32, [*]const u8, u32) callconv(.winapi) HRESULT, // 9
        _p10: [4]Pad, // 10 GetValueByName .. 13 GetSubProperties
        SetInput: *const fn (Self, u32, ?*Image, BOOL) callconv(.winapi) void, // 14
        SetInputCount: *const fn (Self, u32) callconv(.winapi) HRESULT, // 15
        _p16: [2]Pad, // 16 GetInput, 17 GetInputCount
        GetOutput: *const fn (Self, *?*Image) callconv(.winapi) void, // 18
    },
    /// Sets property `index` from any plain value (f32, u32, structs, arrays).
    pub fn set(self: *Effect, index: u32, value: anytype) Error!void {
        const bytes = std.mem.asBytes(&value);
        try check(self.vtbl.SetValue(self, index, 0, bytes.ptr, @intCast(bytes.len)));
    }
    pub fn setSlice(self: *Effect, index: u32, values: []const f32) Error!void {
        const bytes = std.mem.sliceAsBytes(values);
        try check(self.vtbl.SetValue(self, index, 0, bytes.ptr, @intCast(bytes.len)));
    }
    pub fn setInput(self: *Effect, index: u32, img: ?*Image) void {
        self.vtbl.SetInput(self, index, img, base.FALSE);
    }
    pub fn setInputCount(self: *Effect, n: u32) Error!void {
        try check(self.vtbl.SetInputCount(self, n));
    }
    /// The output image (AddRef'd: release it).
    pub fn output(self: *Effect) *Image {
        var out: ?*Image = null;
        self.vtbl.GetOutput(self, &out);
        return out.?;
    }
};

/// Built-in effect CLSIDs (d2d1effects.h).
pub const CLSID = struct {
    pub const UnPremultiply = GUID.parse("fb9ac489-ad8d-41ed-9999-bb6347d110f7");
    pub const GaussianBlur = GUID.parse("1feb6d69-2fe6-4ac9-8c58-1d7f93e7a6a5");
    pub const DirectionalBlur = GUID.parse("174319a6-58e9-49b2-bb63-caf2c811a3db");
    pub const Flood = GUID.parse("61c23c20-ae69-4d8e-94cf-50078df638f2");
    pub const Composite = GUID.parse("48fc9f51-f6ac-48f1-8b58-3b28ac46f76d");
    pub const ArithmeticComposite = GUID.parse("fc151437-049a-4784-a24a-f1c4daf20987");
    pub const Blend = GUID.parse("81c5b77b-13f8-4cdd-ad20-c890547ac65d");
    pub const ColorMatrix = GUID.parse("921f03d6-641c-47df-852d-b4bb6153ae11");
    pub const AffineTransform2D = GUID.parse("6aa97485-6354-4cfc-908c-e4a74f62c96c");
    pub const Crop = GUID.parse("e23f7110-0e9a-4324-af47-6a2c0c46f35b");
    pub const Morphology = GUID.parse("eae6c40d-626a-4c2d-bfcb-391001abe202");
    pub const Turbulence = GUID.parse("cf2bb6ae-889a-4ad7-ba29-a2fd732c9fc9");
    pub const DisplacementMap = GUID.parse("edc48364-0417-4111-9450-43845fa9f890");
    pub const Tile = GUID.parse("b0784138-3b76-4bc5-b13b-0fa2ad02659f");
    pub const TableTransfer = GUID.parse("5bf818c3-5e43-48cb-b631-868396d6a1d4");
    pub const DiscreteTransfer = GUID.parse("90866fcd-488e-454b-af06-e5041b66c36c");
    pub const LinearTransfer = GUID.parse("ad47c8fd-63ef-4acc-9b51-67979c036c06");
    pub const GammaTransfer = GUID.parse("409444c4-c419-41a0-b0c1-8cd0c0a18e42");
    pub const ConvolveMatrix = GUID.parse("407f8c08-5533-4331-a341-23cc3877843e");
    pub const DistantDiffuse = GUID.parse("3e7efd62-a32d-46d4-a83c-5278889ac954");
    pub const DistantSpecular = GUID.parse("428c1ee5-77b8-4450-8ab5-72219c21abda");
    pub const PointDiffuse = GUID.parse("b9e303c3-c08c-4f91-8b7b-38656bc48c20");
    pub const PointSpecular = GUID.parse("09c3ca26-3ae2-4f09-9ebc-ed3865d53f22");
    pub const SpotDiffuse = GUID.parse("818a1105-7932-44f4-aa86-08ae7b2f2c93");
    pub const SpotSpecular = GUID.parse("edae421e-7654-4a37-9db8-71acc1beb3c1");
};

pub const Vector2 = extern struct { x: f32, y: f32 };
pub const Vector3 = extern struct { x: f32, y: f32, z: f32 };
pub const Vector4 = extern struct { x: f32, y: f32, z: f32, w: f32 };

// ---------------------------------------------------------------- Direct3D 11 (for WARP devices)
pub extern "d3d11" fn D3D11CreateDevice(
    adapter: ?*anyopaque,
    driver_type: u32,
    software: ?base.HMODULE,
    flags: u32,
    feature_levels: ?[*]const u32,
    num_levels: u32,
    sdk_version: u32,
    device: *?*anyopaque,
    feature_level: ?*u32,
    context: ?*?*anyopaque,
) callconv(.winapi) HRESULT;
pub const D3D_DRIVER_TYPE_HARDWARE = 1;
pub const D3D_DRIVER_TYPE_WARP = 5;
pub const D3D11_CREATE_DEVICE_BGRA_SUPPORT = 0x20;
pub const D3D11_SDK_VERSION = 7;
pub const IID_IDXGIDevice = GUID.parse("54ec77fa-1377-44e6-8c32-88fd5f44c84c");

test "struct layouts match the SDK" {
    try std.testing.expectEqual(32, @sizeOf(BitmapProperties1));
    try std.testing.expectEqual(72, @sizeOf(LayerParameters1));
    try std.testing.expectEqual(32, @sizeOf(StrokeStyleProperties1));
    try std.testing.expectEqual(48, @sizeOf(GlyphRun));
    try std.testing.expectEqual(28, @sizeOf(BrushProperties));
}
