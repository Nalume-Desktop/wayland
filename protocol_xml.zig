//! Metadata reader for Wayland XML. Binding generation and schema validation
//! remain zig-wayland's job. Slices borrow the input document.
const std = @import("std");

pub const max_depth: usize = 64;

pub const Metadata = struct {
    interfaces: std.ArrayList([]const u8) = .empty,
    references: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *Metadata, gpa: std.mem.Allocator) void {
        self.interfaces.deinit(gpa);
        self.references.deinit(gpa);
    }
};

pub fn parse(gpa: std.mem.Allocator, document: []const u8) !Metadata {
    var result: Metadata = .{};
    errdefer result.deinit(gpa);
    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(gpa);
    var reader: Reader = .{ .rest = document };
    var root_seen = false;
    while (try reader.next()) |tag| {
        if (tag.closing) {
            if (stack.items.len == 0 or !std.mem.eql(u8, stack.items[stack.items.len - 1], tag.name))
                return error.InvalidXml;
            _ = stack.pop();
            continue;
        }
        if (stack.items.len == 0) {
            if (root_seen or !std.mem.eql(u8, tag.name, "protocol")) return error.InvalidProtocol;
            root_seen = true;
        }
        var attrs = tag.attributes;
        var name: ?[]const u8 = null;
        var interface: ?[]const u8 = null;
        var enumeration: ?[]const u8 = null;
        while (try attrs.next()) |attr| {
            if (std.mem.eql(u8, attr.name, "name")) name = attr.value;
            if (std.mem.eql(u8, attr.name, "interface")) interface = attr.value;
            if (std.mem.eql(u8, attr.name, "enum")) enumeration = attr.value;
        }
        if (stack.items.len == 1 and std.mem.eql(u8, tag.name, "interface")) {
            const value = name orelse return error.MissingInterfaceName;
            try identifier(value);
            try result.interfaces.append(gpa, value);
        } else if (stack.items.len == 3 and
            std.mem.eql(u8, stack.items[1], "interface") and
            (std.mem.eql(u8, stack.items[2], "request") or std.mem.eql(u8, stack.items[2], "event")) and
            std.mem.eql(u8, tag.name, "arg"))
        {
            if (interface) |value| {
                try identifier(value);
                try result.references.append(gpa, value);
            }
            if (enumeration) |value| {
                // Unqualified enums belong to the current interface.
                if (std.mem.indexOfScalar(u8, value, '.')) |dot| {
                    try identifier(value[0..dot]);
                    try identifier(value[dot + 1 ..]);
                    try result.references.append(gpa, value[0..dot]);
                }
            }
        }
        if (!tag.self_closing) {
            if (stack.items.len >= max_depth) return error.NestingTooDeep;
            try stack.append(gpa, tag.name);
        }
    }
    if (!root_seen or stack.items.len != 0 or result.interfaces.items.len == 0)
        return error.InvalidProtocol;
    return result;
}

fn identifier(value: []const u8) !void {
    if (value.len == 0) return error.InvalidIdentifier;
    for (value, 0..) |char, i| {
        if (std.ascii.isAlphabetic(char) or char == '_' or (i != 0 and std.ascii.isDigit(char))) continue;
        return error.InvalidIdentifier;
    }
}

const Tag = struct {
    name: []const u8,
    attributes: Attributes,
    closing: bool,
    self_closing: bool,
};

const Reader = struct {
    rest: []const u8,

    fn next(self: *Reader) !?Tag {
        while (std.mem.indexOfScalar(u8, self.rest, '<')) |start| {
            self.rest = self.rest[start..];
            if (std.mem.startsWith(u8, self.rest, "<!--")) {
                try self.skip("-->", 4);
                continue;
            }
            if (std.mem.startsWith(u8, self.rest, "<![CDATA[")) {
                try self.skip("]]>", 9);
                continue;
            }
            if (std.mem.startsWith(u8, self.rest, "<?")) {
                try self.skip("?>", 2);
                continue;
            }
            // No entity expansion or external DTD fetching in the indexer.
            if (std.mem.startsWith(u8, self.rest, "<!")) return error.UnsupportedXmlDeclaration;
            var quote: ?u8 = null;
            var end: usize = 1;
            while (end < self.rest.len) : (end += 1) {
                const char = self.rest[end];
                if (quote) |q| {
                    if (char == q) quote = null;
                } else if (char == '"' or char == '\'') {
                    quote = char;
                } else if (char == '>') break;
            }
            if (end == self.rest.len) return error.InvalidXml;
            var body = std.mem.trim(u8, self.rest[1..end], &std.ascii.whitespace);
            self.rest = self.rest[end + 1 ..];
            const closing = std.mem.startsWith(u8, body, "/");
            const self_closing = std.mem.endsWith(u8, body, "/");
            if (closing and self_closing) return error.InvalidXml;
            if (closing) body = body[1..];
            if (self_closing) body = body[0 .. body.len - 1];
            const name_end = std.mem.indexOfAny(u8, body, &std.ascii.whitespace) orelse body.len;
            if (name_end == 0 or (closing and std.mem.trim(u8, body[name_end..], &std.ascii.whitespace).len != 0))
                return error.InvalidXml;
            return .{ .name = body[0..name_end], .attributes = .{ .rest = body[name_end..] }, .closing = closing, .self_closing = self_closing };
        }
        return null;
    }

    fn skip(self: *Reader, delimiter: []const u8, offset: usize) !void {
        const end = std.mem.indexOf(u8, self.rest[offset..], delimiter) orelse return error.InvalidXml;
        self.rest = self.rest[offset + end + delimiter.len ..];
    }
};

const Attributes = struct {
    rest: []const u8,
    const Attribute = struct { name: []const u8, value: []const u8 };

    fn next(self: *Attributes) !?Attribute {
        self.rest = std.mem.trimStart(u8, self.rest, &std.ascii.whitespace);
        if (self.rest.len == 0) return null;
        const equals = std.mem.indexOfScalar(u8, self.rest, '=') orelse return error.InvalidXml;
        const name = std.mem.trimEnd(u8, self.rest[0..equals], &std.ascii.whitespace);
        if (name.len == 0 or std.mem.indexOfAny(u8, name, &std.ascii.whitespace) != null) return error.InvalidXml;
        const value = std.mem.trimStart(u8, self.rest[equals + 1 ..], &std.ascii.whitespace);
        if (value.len == 0 or (value[0] != '"' and value[0] != '\'')) return error.InvalidXml;
        const end = std.mem.indexOfScalar(u8, value[1..], value[0]) orelse return error.InvalidXml;
        self.rest = value[end + 2 ..];
        if (self.rest.len != 0 and !std.ascii.isWhitespace(self.rest[0])) return error.InvalidXml;
        return .{ .name = name, .value = value[1 .. end + 1] };
    }
};

test "parse extracts interfaces, cross-interface args, and qualified enums" {
    const t = std.testing;
    const doc =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!-- comment with <ignored/> -->
        \\<protocol name="sample">
        \\  <interface name="my_global" version="1">
        \\    <description summary="ok"><![CDATA[<not_a_tag/>]]></description>
        \\    <request name="create">
        \\      <arg name="surface" type="object" interface="wl_surface"/>
        \\      <arg name="mode" type="uint" enum='xdg_toplevel.state'/>
        \\      <arg name="local" type="uint" enum="local_enum"/>
        \\    </request>
        \\    <event name="done">
        \\      <arg name="out" type="object" interface="wl_output"/>
        \\    </event>
        \\  </interface>
        \\</protocol>
    ;
    var meta = try parse(t.allocator, doc);
    defer meta.deinit(t.allocator);
    try t.expectEqual(@as(usize, 1), meta.interfaces.items.len);
    try t.expectEqualStrings("my_global", meta.interfaces.items[0]);
    try t.expectEqual(@as(usize, 3), meta.references.items.len);
    try t.expectEqualStrings("wl_surface", meta.references.items[0]);
    try t.expectEqualStrings("xdg_toplevel", meta.references.items[1]);
    try t.expectEqualStrings("wl_output", meta.references.items[2]);
}

test "parse rejects malformed XML, DTD declarations, and excessive nesting depth" {
    const t = std.testing;
    try t.expectError(error.UnsupportedXmlDeclaration, parse(t.allocator, "<!DOCTYPE protocol><protocol name=\"a\"><interface name=\"b\"/></protocol>"));
    try t.expectError(error.InvalidXml, parse(t.allocator, "<protocol name=\"a\"><interface name=\"b\"></interface/></protocol>"));
    try t.expectError(error.InvalidXml, parse(t.allocator, "<protocol name=\"a\"><interface name=\"b\"></wrong></protocol>"));
    try t.expectError(error.InvalidProtocol, parse(t.allocator, "<not_protocol/>"));
    try t.expectError(error.InvalidIdentifier, parse(t.allocator, "<protocol name=\"a\"><interface name=\"1bad\"/></protocol>"));

    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(t.allocator);
    try deep.appendSlice(t.allocator, "<protocol name=\"deep\">");
    for (0..max_depth) |_| try deep.appendSlice(t.allocator, "<a/><a>");
    for (0..max_depth) |_| try deep.appendSlice(t.allocator, "</a>");
    try deep.appendSlice(t.allocator, "</protocol>");
    try t.expectError(error.NestingTooDeep, parse(t.allocator, deep.items));
}
