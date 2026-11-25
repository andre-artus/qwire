//! The parsed SVG document: elements in flat arrays addressed by u32 indices, their
//! attributes, text nodes and stylesheets. One arena owns everything.

const std = @import("std");
const win = @import("win");
const css = @import("css");
const diag = @import("diag");
const names = @import("names.zig");
const attrs = @import("attrs.zig");
const Tag = names.Tag;

pub const none: u32 = std.math.maxInt(u32);

pub const Element = struct {
    tag: Tag,
    /// Local name (for diagnostics and type selectors).
    name: []const u8,
    parent: u32 = none,
    first_child: u32 = none,
    last_child: u32 = none,
    next_sibling: u32 = none,
    prev_sibling: u32 = none,
    attr_start: u32 = 0,
    attr_count: u32 = 0,
    line: u32 = 0,
    column: u32 = 0,
};

pub const Namespace = enum(u8) { none, xlink, xml };

pub const Attribute = struct {
    name: []const u8,
    ns: Namespace = .none,
    value: []const u8,
};

pub const Limits = struct {
    max_bytes: usize = 64 * 1024 * 1024,
    max_elements: u32 = 1_000_000,
    max_depth: u32 = 256,
    max_entity_expansion: u32 = 100_000,
    max_css_rules: usize = 100_000,
    max_path_commands: usize = 1_000_000,
    /// Elements created by `use` expansion while building (billion-laughs chains).
    max_use_instances: u32 = 100_000,
    max_text_length: usize = 1_000_000,
    max_gradient_stops: usize = 256,
};

pub const ParseOptions = struct {
    limits: Limits = .{},
    diagnostics: ?*diag.Diagnostics = null,
};

pub const svg_ns = "http://www.w3.org/2000/svg";
pub const xlink_ns = "http://www.w3.org/1999/xlink";

pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    elements: std.MultiArrayList(Element) = .empty,
    attributes: std.ArrayList(Attribute) = .empty,
    stylesheets: std.ArrayList(css.Stylesheet) = .empty,
    ids: std.StringHashMapUnmanaged(u32) = .empty,
    root: u32 = none,
    limits: Limits = .{},

    pub const Error = error{ OutOfMemory, InvalidSvg, LimitExceeded };

    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, options: ParseOptions) Error!Document {
        var doc: Document = .{ .arena = .init(gpa), .limits = options.limits };
        errdefer doc.deinit();
        if (bytes.len > options.limits.max_bytes) {
            diag.report(options.diagnostics, .limit, .unknown, "file is larger than {d} bytes", .{options.limits.max_bytes});
            return error.LimitExceeded;
        }
        try Parser.run(&doc, bytes, options);
        if (doc.root == none) return error.InvalidSvg;
        return doc;
    }

    pub fn deinit(self: *Document) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn allocator(self: *Document) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn count(self: *const Document) u32 {
        return @intCast(self.elements.len);
    }
    pub fn tag(self: *const Document, el: u32) Tag {
        return self.elements.items(.tag)[el];
    }
    pub fn get(self: *const Document, el: u32) Element {
        return self.elements.get(el);
    }
    pub fn location(self: *const Document, el: u32) diag.Location {
        return .{ .line = self.elements.items(.line)[el], .column = self.elements.items(.column)[el] };
    }
    pub fn attributesOf(self: *const Document, el: u32) []const Attribute {
        const s = self.elements.items(.attr_start)[el];
        const n = self.elements.items(.attr_count)[el];
        return self.attributes.items[s..][0..n];
    }
    /// An attribute in no namespace (or xlink:href for "href", as SVG 2 allows both).
    pub fn attr(self: *const Document, el: u32, name: []const u8) ?[]const u8 {
        var xlink: ?[]const u8 = null;
        for (self.attributesOf(el)) |a| {
            if (!std.mem.eql(u8, a.name, name)) continue;
            switch (a.ns) {
                .none => return a.value,
                .xlink => xlink = a.value,
                .xml => {},
            }
        }
        return xlink;
    }
    pub fn xmlAttr(self: *const Document, el: u32, name: []const u8) ?[]const u8 {
        for (self.attributesOf(el)) |a| if (a.ns == .xml and std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }
    /// The text of a text node.
    pub fn text(self: *const Document, el: u32) []const u8 {
        const a = self.attributesOf(el);
        return if (a.len > 0) a[0].value else "";
    }
    /// The element with this id, if any.
    pub fn byId(self: *const Document, ident: []const u8) ?u32 {
        return self.ids.get(ident);
    }
    /// The element an `href` attribute or `url(#id)` points to.
    pub fn href(self: *const Document, el: u32) ?u32 {
        const v = self.attr(el, "href") orelse return null;
        const target = attrs.parseIri(v) orelse return null;
        return self.byId(target);
    }

    pub fn parentOf(self: *const Document, el: u32) u32 {
        return self.elements.items(.parent)[el];
    }
    pub fn firstChild(self: *const Document, el: u32) u32 {
        return self.elements.items(.first_child)[el];
    }
    pub fn nextSibling(self: *const Document, el: u32) u32 {
        return self.elements.items(.next_sibling)[el];
    }

    /// Children iterator (including text nodes).
    pub fn children(self: *const Document, el: u32) ChildIterator {
        return .{ .doc = self, .next_el = self.firstChild(el) };
    }

    // -------------------------------------------------- the css selector context interface
    pub fn localName(self: *const Document, el: u32) []const u8 {
        return self.elements.items(.name)[el];
    }
    pub fn id(self: *const Document, el: u32) ?[]const u8 {
        return self.attr(el, "id");
    }
    pub fn hasClass(self: *const Document, el: u32, name: []const u8) bool {
        const cls = self.attr(el, "class") orelse return false;
        var it = std.mem.tokenizeAny(u8, cls, " \t\n\r\x0C");
        while (it.next()) |c| if (std.mem.eql(u8, c, name)) return true;
        return false;
    }
    pub fn attribute(self: *const Document, el: u32, name: []const u8) ?[]const u8 {
        return self.attr(el, name);
    }
    pub fn parent(self: *const Document, el: u32) ?u32 {
        const p = self.parentOf(el);
        return if (p == none) null else p;
    }
    pub fn previousSibling(self: *const Document, el: u32) ?u32 {
        var s = self.elements.items(.prev_sibling)[el];
        while (s != none) : (s = self.elements.items(.prev_sibling)[s]) if (self.tag(s) != .text_node) return s;
        return null;
    }
    pub fn nextSiblingElement(self: *const Document, el: u32) ?u32 {
        var s = self.nextSibling(el);
        while (s != none) : (s = self.nextSibling(s)) if (self.tag(s) != .text_node) return s;
        return null;
    }
    pub fn isEmpty(self: *const Document, el: u32) bool {
        return self.firstChild(el) == none;
    }

    /// Adapter giving the selector interface's `nextSibling` (element siblings only).
    pub fn selectorContext(self: *const Document) SelectorContext {
        return .{ .doc = self };
    }
};

pub const SelectorContext = struct {
    doc: *const Document,
    pub fn localName(c: SelectorContext, el: u32) []const u8 {
        return c.doc.localName(el);
    }
    pub fn id(c: SelectorContext, el: u32) ?[]const u8 {
        return c.doc.id(el);
    }
    pub fn hasClass(c: SelectorContext, el: u32, name: []const u8) bool {
        return c.doc.hasClass(el, name);
    }
    pub fn attribute(c: SelectorContext, el: u32, name: []const u8) ?[]const u8 {
        return c.doc.attribute(el, name);
    }
    pub fn parent(c: SelectorContext, el: u32) ?u32 {
        return c.doc.parent(el);
    }
    pub fn previousSibling(c: SelectorContext, el: u32) ?u32 {
        return c.doc.previousSibling(el);
    }
    pub fn nextSibling(c: SelectorContext, el: u32) ?u32 {
        return c.doc.nextSiblingElement(el);
    }
    pub fn isEmpty(c: SelectorContext, el: u32) bool {
        return c.doc.isEmpty(el);
    }
};

pub const ChildIterator = struct {
    doc: *const Document,
    next_el: u32,
    pub fn next(it: *ChildIterator) ?u32 {
        if (it.next_el == none) return null;
        const el = it.next_el;
        it.next_el = it.doc.nextSibling(el);
        return el;
    }
};

const Parser = struct {
    doc: *Document,
    options: ParseOptions,
    stack: std.ArrayList(u32) = .empty,
    /// Depth inside a non-SVG element (its whole subtree is skipped).
    foreign_depth: u32 = 0,
    reported_namespaces: std.StringHashMapUnmanaged(void) = .empty,
    no_namespace_reported: bool = false,

    fn run(doc: *Document, bytes: []const u8, options: ParseOptions) Document.Error!void {
        const reader = win.xml.Reader.create(bytes, .{
            .max_entity_expansion = options.limits.max_entity_expansion,
            .max_depth = options.limits.max_depth,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.XmlFailed => return error.InvalidSvg,
        };
        defer win.release(reader);
        var p: Parser = .{ .doc = doc, .options = options };
        while (true) {
            const node = reader.read() catch {
                // Malformed XML: keep what was read, if anything, and say where it broke.
                diag.reportFallback(options.diagnostics, .syntax, .{ .line = reader.line(), .column = reader.column() }, "malformed XML", .{}, "drawn up to this point", .{});
                break;
            } orelse break;
            switch (node) {
                .element => try p.element(reader),
                .end_element => p.endElement(),
                .text, .cdata, .whitespace => try p.textNode(reader, node),
                else => {},
            }
        }
    }

    fn a(p: *Parser) std.mem.Allocator {
        return p.doc.allocator();
    }

    fn narrow(p: *Parser, s: []const u16) ![]u8 {
        return win.base.narrow(p.a(), s);
    }

    fn element(p: *Parser, r: *win.xml.Reader) Document.Error!void {
        const empty = r.isEmptyElement();
        if (p.foreign_depth > 0) {
            if (!empty) p.foreign_depth += 1;
            return;
        }
        const ns = r.namespaceUri();
        const line = r.line();
        const column = r.column();
        const is_svg = eqlWide(ns, svg_ns);
        if (!is_svg) {
            if (ns.len == 0) {
                if (!p.no_namespace_reported) {
                    p.no_namespace_reported = true;
                    diag.reportFallback(p.options.diagnostics, .syntax, .{ .line = line, .column = column }, "elements without the SVG namespace (xmlns=\"{s}\")", .{svg_ns}, "treated as SVG; browsers won't render this file as an image", .{});
                }
            } else {
                // Editor metadata (Inkscape, Sodipodi...) and other XML: skipped.
                const ns8 = try p.narrow(ns);
                if (!p.reported_namespaces.contains(ns8)) {
                    try p.reported_namespaces.put(p.a(), ns8, {});
                    diag.report(p.options.diagnostics, .unsupported, .{ .line = line, .column = column }, "elements in namespace {s} are ignored", .{ns8});
                }
                if (!empty) p.foreign_depth = 1;
                return;
            }
        }
        if (p.doc.elements.len >= p.options.limits.max_elements) {
            diag.report(p.options.diagnostics, .limit, .{ .line = line, .column = column }, "more than {d} elements", .{p.options.limits.max_elements});
            return error.LimitExceeded;
        }
        const name = try p.narrow(r.localName());
        const el: u32 = @intCast(p.doc.elements.len);
        var e: Element = .{
            .tag = Tag.fromName(name),
            .name = name,
            .line = line,
            .column = column,
            .attr_start = @intCast(p.doc.attributes.items.len),
        };
        // Attributes.
        if (r.moveToFirstAttribute()) {
            while (true) {
                const prefix = r.prefix();
                const local = r.localName();
                const ans = r.namespaceUri();
                const is_xmlns = eqlWide(prefix, "xmlns") or (prefix.len == 0 and eqlWide(local, "xmlns"));
                if (!is_xmlns) {
                    const which: ?Namespace = if (ans.len == 0) .none else if (eqlWide(ans, xlink_ns)) .xlink else if (eqlWide(prefix, "xml")) .xml else null;
                    if (which) |w| {
                        try p.doc.attributes.append(p.a(), .{ .name = try p.narrow(local), .ns = w, .value = try p.narrow(r.value()) });
                        e.attr_count += 1;
                    }
                }
                if (!r.moveToNextAttribute()) break;
            }
            r.moveToElement();
        }
        try p.attach(el, e);
        if (p.doc.attr(el, "id")) |id| {
            const gop = try p.doc.ids.getOrPut(p.a(), id);
            if (!gop.found_existing) gop.value_ptr.* = el; // first wins, as in browsers
        }
        if (p.doc.root == none) {
            if (e.tag != .svg) {
                diag.report(p.options.diagnostics, .syntax, .{ .line = line, .column = column }, "the root element is <{s}>, not <svg>", .{name});
                return error.InvalidSvg;
            }
            p.doc.root = el;
        }
        if (!empty) try p.stack.append(p.a(), el);
    }

    fn attach(p: *Parser, el: u32, e_in: Element) !void {
        var e = e_in;
        if (p.stack.items.len > 0) {
            const parent_el = p.stack.items[p.stack.items.len - 1];
            e.parent = parent_el;
            const last = p.doc.elements.items(.last_child)[parent_el];
            if (last == none) {
                p.doc.elements.items(.first_child)[parent_el] = el;
            } else {
                p.doc.elements.items(.next_sibling)[last] = el;
                e.prev_sibling = last;
            }
            p.doc.elements.items(.last_child)[parent_el] = el;
        }
        try p.doc.elements.append(p.a(), e);
    }

    fn endElement(p: *Parser) void {
        if (p.foreign_depth > 0) {
            p.foreign_depth -= 1;
            return;
        }
        const el = p.stack.pop() orelse return;
        if (p.doc.tag(el) == .style) p.styleSheet(el) catch {};
    }

    fn textNode(p: *Parser, r: *win.xml.Reader, node: win.xml.NodeType) Document.Error!void {
        if (p.foreign_depth > 0 or p.stack.items.len == 0) return;
        const parent_el = p.stack.items[p.stack.items.len - 1];
        switch (p.doc.tag(parent_el)) {
            .text, .tspan, .textPath, .style, .title, .desc, .a => {},
            else => return,
        }
        if (node == .whitespace and p.doc.tag(parent_el) == .style) return;
        const el: u32 = @intCast(p.doc.elements.len);
        const value = try p.narrow(r.value());
        try p.doc.attributes.append(p.a(), .{ .name = "", .value = value });
        try p.attach(el, .{
            .tag = .text_node,
            .name = "",
            .attr_start = @intCast(p.doc.attributes.items.len - 1),
            .attr_count = 1,
            .line = r.line(),
            .column = r.column(),
        });
    }

    fn styleSheet(p: *Parser, el: u32) !void {
        if (p.doc.attr(el, "type")) |t| {
            const tt = attrs.trim(t);
            if (tt.len > 0 and !std.ascii.eqlIgnoreCase(tt, "text/css")) {
                diag.report(p.options.diagnostics, .unsupported, p.doc.location(el), "<style type=\"{s}\"> is not CSS; ignored", .{tt});
                return;
            }
        }
        if (p.doc.attr(el, "media")) |m| {
            if (attrs.trim(m).len > 0) diag.report(p.options.diagnostics, .unsupported, p.doc.location(el), "<style media> is not supported; the stylesheet applies always", .{});
        }
        // Concatenate the text nodes (text and CDATA sections).
        var src: std.ArrayList(u8) = .empty;
        var first_loc: diag.Location = p.doc.location(el);
        var it = p.doc.children(el);
        var first = true;
        while (it.next()) |c| if (p.doc.tag(c) == .text_node) {
            if (first) first_loc = p.doc.location(c);
            first = false;
            try src.appendSlice(p.a(), p.doc.text(c));
        };
        const sheet = css.parseStylesheet(p.a(), src.items, .{
            .diagnostics = p.options.diagnostics,
            .location = first_loc,
            .max_rules = p.options.limits.max_css_rules,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LimitExceeded => return,
        };
        try p.doc.stylesheets.append(p.a(), sheet);
    }
};

fn eqlWide(w: []const u16, s: []const u8) bool {
    if (w.len != s.len) return false;
    for (w, s) |x, y| if (x != y) return false;
    return true;
}

const testing = std.testing;

test "parse a document" {
    var d: diag.Diagnostics = .init(testing.allocator);
    defer d.deinit();
    var doc = try Document.parse(testing.allocator,
        \\<?xml version="1.0"?>
        \\<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"
        \\     xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape" viewBox="0 0 10 10">
        \\  <style><![CDATA[ rect { fill: red } ]]></style>
        \\  <inkscape:thing><rect/></inkscape:thing>
        \\  <g id="a" class="x y"><rect id="r" inkscape:label="r"/><use xlink:href="#r"/></g>
        \\  <text>Hello <tspan>world</tspan></text>
        \\</svg>
    , .{ .diagnostics = &d });
    defer doc.deinit();
    try testing.expectEqual(Tag.svg, doc.tag(doc.root));
    try testing.expectEqual(1, doc.stylesheets.items.len);
    const g = doc.byId("a").?;
    try testing.expect(doc.hasClass(g, "y"));
    const r = doc.byId("r").?;
    try testing.expectEqual(0, doc.attributesOf(r).len - 1); // only id kept; inkscape:label dropped
    const use = doc.nextSiblingElement(r).?;
    try testing.expectEqual(r, doc.href(use).?);
    try testing.expect(d.has(.unsupported)); // inkscape namespace reported
}

test "root must be svg" {
    try testing.expectError(error.InvalidSvg, Document.parse(testing.allocator, "<html/>", .{}));
    try testing.expectError(error.InvalidSvg, Document.parse(testing.allocator, "not xml", .{}));
}

test "malformed XML keeps what was read" {
    var d: diag.Diagnostics = .init(testing.allocator);
    defer d.deinit();
    var doc = try Document.parse(testing.allocator, "<svg xmlns='http://www.w3.org/2000/svg'><rect/><g></svg>", .{ .diagnostics = &d });
    defer doc.deinit();
    try testing.expect(d.has(.syntax));
    try testing.expect(doc.count() >= 2);
}
