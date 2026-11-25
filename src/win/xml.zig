//! XmlLite bindings (xmllite.h): a pull parser over a memory stream.
//! Needs no COM initialisation.

const std = @import("std");
const base = @import("base.zig");
const GUID = base.GUID;
const HRESULT = base.HRESULT;
const BOOL = base.BOOL;
const Pad = base.Pad;
const Self = base.Self;
const IUnknownVtbl = base.IUnknownVtbl;

pub const Error = error{ XmlFailed, OutOfMemory };

pub extern "xmllite" fn CreateXmlReader(riid: *const GUID, out: *?*anyopaque, malloc: ?*anyopaque) callconv(.winapi) HRESULT;

pub const NodeType = enum(u32) {
    none = 0,
    element = 1,
    attribute = 2,
    text = 3,
    cdata = 4,
    processing_instruction = 7,
    comment = 8,
    document_type = 10,
    whitespace = 13,
    end_element = 15,
    xml_declaration = 17,
    _,
};

pub const PROPERTY_DTD_PROCESSING = 4;
pub const PROPERTY_MAX_ELEMENT_DEPTH = 6;
pub const PROPERTY_MAX_ENTITY_EXPANSION = 7;
pub const DTD_PROHIBIT = 0;
pub const DTD_PARSE = 1;

pub const Reader = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        SetInput: *const fn (Self, ?*anyopaque) callconv(.winapi) HRESULT, // 3
        GetProperty: *const fn (Self, u32, *isize) callconv(.winapi) HRESULT, // 4
        SetProperty: *const fn (Self, u32, isize) callconv(.winapi) HRESULT, // 5
        Read: *const fn (Self, *NodeType) callconv(.winapi) HRESULT, // 6
        GetNodeType: *const fn (Self, *NodeType) callconv(.winapi) HRESULT, // 7
        MoveToFirstAttribute: *const fn (Self) callconv(.winapi) HRESULT, // 8
        MoveToNextAttribute: *const fn (Self) callconv(.winapi) HRESULT, // 9
        MoveToAttributeByName: *const fn (Self, base.WSTR, ?base.WSTR) callconv(.winapi) HRESULT, // 10
        MoveToElement: *const fn (Self) callconv(.winapi) HRESULT, // 11
        GetQualifiedName: *const fn (Self, *[*]const u16, *u32) callconv(.winapi) HRESULT, // 12
        GetNamespaceUri: *const fn (Self, *[*]const u16, *u32) callconv(.winapi) HRESULT, // 13
        GetLocalName: *const fn (Self, *[*]const u16, *u32) callconv(.winapi) HRESULT, // 14
        GetPrefix: *const fn (Self, *[*]const u16, *u32) callconv(.winapi) HRESULT, // 15
        GetValue: *const fn (Self, *[*]const u16, *u32) callconv(.winapi) HRESULT, // 16
        _p17: [2]Pad, // 17 ReadValueChunk, 18 GetBaseUri
        IsDefault: *const fn (Self) callconv(.winapi) BOOL, // 19
        IsEmptyElement: *const fn (Self) callconv(.winapi) BOOL, // 20
        GetLineNumber: *const fn (Self, *u32) callconv(.winapi) HRESULT, // 21
        GetLinePosition: *const fn (Self, *u32) callconv(.winapi) HRESULT, // 22
        GetAttributeCount: *const fn (Self, *u32) callconv(.winapi) HRESULT, // 23
        GetDepth: *const fn (Self, *u32) callconv(.winapi) HRESULT, // 24
        IsEOF: *const fn (Self) callconv(.winapi) BOOL, // 25
    },
    pub const iid = GUID.parse("7279FC81-709D-4095-B63D-69FE4B0D9030");

    pub const Options = struct {
        max_entity_expansion: u32 = 10_000,
        max_depth: u32 = 256,
    };

    /// A reader over a copy of `bytes`; any encoding XmlLite detects (UTF-8, UTF-16 with BOM,
    /// or what the XML declaration says). DTDs are parsed (SVG files often have a DOCTYPE) with
    /// entity expansion limited.
    pub fn create(bytes: []const u8, options: Options) Error!*Reader {
        var out: ?*anyopaque = null;
        if (!base.succeeded(CreateXmlReader(&iid, &out, null))) return error.XmlFailed;
        const self: *Reader = @ptrCast(@alignCast(out.?));
        errdefer base.release(self);
        _ = self.vtbl.SetProperty(self, PROPERTY_DTD_PROCESSING, DTD_PARSE);
        _ = self.vtbl.SetProperty(self, PROPERTY_MAX_ENTITY_EXPANSION, options.max_entity_expansion);
        _ = self.vtbl.SetProperty(self, PROPERTY_MAX_ELEMENT_DEPTH, options.max_depth);
        const stream = base.SHCreateMemStream(bytes.ptr, @intCast(bytes.len)) orelse return error.OutOfMemory;
        defer base.release(stream);
        if (!base.succeeded(self.vtbl.SetInput(self, stream))) return error.XmlFailed;
        return self;
    }

    /// The next node, null at the end, error.XmlFailed on malformed input.
    pub fn read(self: *Reader) Error!?NodeType {
        var t: NodeType = .none;
        const hr = self.vtbl.Read(self, &t);
        if (hr == base.S_FALSE) return null;
        if (!base.succeeded(hr)) return error.XmlFailed;
        return t;
    }
    pub fn localName(self: *Reader) []const u16 {
        var p: [*]const u16 = undefined;
        var n: u32 = 0;
        if (!base.succeeded(self.vtbl.GetLocalName(self, &p, &n))) return &.{};
        return p[0..n];
    }
    pub fn prefix(self: *Reader) []const u16 {
        var p: [*]const u16 = undefined;
        var n: u32 = 0;
        if (!base.succeeded(self.vtbl.GetPrefix(self, &p, &n))) return &.{};
        return p[0..n];
    }
    pub fn namespaceUri(self: *Reader) []const u16 {
        var p: [*]const u16 = undefined;
        var n: u32 = 0;
        if (!base.succeeded(self.vtbl.GetNamespaceUri(self, &p, &n))) return &.{};
        return p[0..n];
    }
    pub fn value(self: *Reader) []const u16 {
        var p: [*]const u16 = undefined;
        var n: u32 = 0;
        if (!base.succeeded(self.vtbl.GetValue(self, &p, &n))) return &.{};
        return p[0..n];
    }
    pub fn moveToFirstAttribute(self: *Reader) bool {
        return self.vtbl.MoveToFirstAttribute(self) == base.S_OK;
    }
    pub fn moveToNextAttribute(self: *Reader) bool {
        return self.vtbl.MoveToNextAttribute(self) == base.S_OK;
    }
    pub fn moveToElement(self: *Reader) void {
        _ = self.vtbl.MoveToElement(self);
    }
    pub fn isEmptyElement(self: *Reader) bool {
        return self.vtbl.IsEmptyElement(self) != 0;
    }
    pub fn isDefault(self: *Reader) bool {
        return self.vtbl.IsDefault(self) != 0;
    }
    pub fn line(self: *Reader) u32 {
        var n: u32 = 0;
        _ = self.vtbl.GetLineNumber(self, &n);
        return n;
    }
    pub fn column(self: *Reader) u32 {
        var n: u32 = 0;
        _ = self.vtbl.GetLinePosition(self, &n);
        return n;
    }
};

fn drain(r: *Reader) Error!void {
    while (try r.read()) |_| {}
}

test "read a small document" {
    const r = try Reader.create("<svg a='1'><g/>text</svg>", .{});
    defer base.release(r);
    var names: [4][]const u16 = undefined;
    var n: usize = 0;
    while (try r.read()) |t| {
        if (t == .element) {
            names[n] = r.localName();
            n += 1;
        }
    }
    try std.testing.expectEqual(2, n);
}

test "malformed input fails" {
    const r = try Reader.create("<svg><g></svg>", .{});
    defer base.release(r);
    try std.testing.expectError(error.XmlFailed, drain(r));
}

test "billion laughs is stopped" {
    const doc =
        \\<?xml version="1.0"?>
        \\<!DOCTYPE lolz [
        \\ <!ENTITY lol "lol">
        \\ <!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;">
        \\ <!ENTITY lol3 "&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;">
        \\ <!ENTITY lol4 "&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;">
        \\ <!ENTITY lol5 "&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;">
        \\]>
        \\<svg>&lol5;</svg>
    ;
    const r = try Reader.create(doc, .{ .max_entity_expansion = 1000 });
    defer base.release(r);
    try std.testing.expectError(error.XmlFailed, drain(r));
}
