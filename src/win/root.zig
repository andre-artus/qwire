//! Hand-written COM and Win32 bindings for Direct2D, Direct3D 11 (WARP devices only),
//! DirectWrite, WIC and XmlLite. Only what qwire uses; see base.zig for the conventions.

pub const base = @import("base.zig");
pub const d2d = @import("d2d.zig");
pub const dwrite = @import("dwrite.zig");
pub const wic = @import("wic.zig");
pub const xml = @import("xml.zig");

pub const GUID = base.GUID;
pub const HRESULT = base.HRESULT;
pub const release = base.release;
pub const addRef = base.addRef;
pub const L = base.L;

test {
    _ = base;
    _ = d2d;
    _ = dwrite;
    _ = wic;
    _ = xml;
}
