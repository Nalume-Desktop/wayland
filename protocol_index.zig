//! Discover protocol definitions during build configuration, using the build
//! arena for index lifetime. Only selected XMLs become scanner inputs.
const std = @import("std");
const xml = @import("protocol_xml.zig");
const Index = @This();

pub const Protocol = struct {
    path: std.Build.LazyPath,
    label: []const u8,
    definitions: []const []const u8,
    references: []const []const u8,
    priority: u8,
    loaded: bool = false,
};

b: *std.Build,
protocols: std.ArrayList(Protocol) = .empty,
interfaces: std.StringHashMapUnmanaged(usize) = .empty,
loaded_interfaces: std.StringHashMapUnmanaged(usize) = .empty,

pub fn addDirectory(self: *Index, owner: *std.Build, sub_path: []const u8) void {
    self.scanDirectory(owner, sub_path) catch |err|
        std.debug.panic("cannot index Wayland XML directory {f}/{s}: {s}", .{ owner.root, sub_path, @errorName(err) });
}

fn scanDirectory(self: *Index, owner: *std.Build, sub_path: []const u8) !void {
    const gpa = self.b.allocator;
    const io = self.b.graph.io;
    const root = owner.path(sub_path);
    self.b.dependOnDirectoryContents(root);
    const dir = try owner.root.openDir(io, if (sub_path.len == 0) "." else sub_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(gpa);
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (std.mem.startsWith(u8, entry.basename, ".")) {
                walker.leave(io);
                continue;
            }
            self.b.dependOnDirectoryContents(root.path(self.b, entry.path));
        } else if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, ".xml")) {
            try files.append(gpa, try gpa.dupe(u8, entry.path));
        }
        // Do not follow symlink aliases or symlink directories.
    }
    std.mem.sort([]const u8, files.items, {}, lessThan);
    for (files.items) |relative| {
        const path = root.path(self.b, relative);
        self.b.dependOnFileContents(path);
        const label = self.b.fmt("{f}/{s}/{s}", .{ owner.root, sub_path, relative });
        // Keep bytes alive: metadata strings borrow this arena allocation.
        const document = dir.readFileAlloc(io, relative, gpa, .limited(16 * 1024 * 1024)) catch |err|
            std.debug.panic("cannot read Wayland XML {s}: {s}", .{ label, @errorName(err) });
        const metadata = xml.parse(gpa, document) catch |err|
            std.debug.panic("cannot index Wayland XML {s}: {s}", .{ label, @errorName(err) });
        const index = self.protocols.items.len;
        const priority = protocolPriority(relative);
        for (metadata.interfaces.items, 0..) |name, definition_index| {
            for (metadata.interfaces.items[0..definition_index]) |previous| {
                if (std.mem.eql(u8, name, previous))
                    std.debug.panic("duplicate Wayland interface {s} within {s}", .{ name, label });
            }
            const entry = try self.interfaces.getOrPut(gpa, name);
            if (entry.found_existing) {
                const previous = self.protocols.items[entry.value_ptr.*];
                if (previous.priority < priority) continue;
                if (previous.priority == priority)
                    std.debug.panic("ambiguous Wayland interface {s}: {s} and {s}", .{ name, previous.label, label });
            }
            entry.value_ptr.* = index;
        }
        try self.protocols.append(gpa, .{
            .path = path,
            .label = label,
            .definitions = metadata.interfaces.items,
            .references = metadata.references.items,
            .priority = priority,
        });
    }
}

// Prefer current definitions over retained historical XMLs, independently of
// traversal order. Unique interfaces in older protocols remain discoverable.
fn protocolPriority(path: []const u8) u8 {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    const category = parts.next() orelse return 4;
    if (std.mem.eql(u8, category, "stable")) return 0;
    if (std.mem.eql(u8, category, "staging")) return 1;
    if (std.mem.eql(u8, category, "experimental")) return 2;
    if (std.mem.eql(u8, category, "unstable")) return 3;
    return 4;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Recursion is guarded before traversing references, including cyclic graphs.
/// Missing names may be core interfaces or supplied by custom XML; leave their
/// validation to upstream along with the selected globals and versions.
pub fn load(self: *Index, scanner: anytype, index: usize) void {
    const protocol = &self.protocols.items[index];
    if (protocol.loaded) return;
    protocol.loaded = true;
    for (protocol.definitions) |name| {
        const entry = self.loaded_interfaces.getOrPut(self.b.allocator, name) catch @panic("OOM");
        if (entry.found_existing and entry.value_ptr.* != index)
            std.debug.panic("selected Wayland XMLs conflict on {s}: {s} and {s}", .{
                name, self.protocols.items[entry.value_ptr.*].label, protocol.label,
            });
        entry.value_ptr.* = index;
    }
    for (protocol.references) |name| {
        // Internal references must stay in their originating XML, particularly
        // for old xdg-shell whose child names overlap the stable protocol.
        for (protocol.definitions) |defined| {
            if (std.mem.eql(u8, name, defined)) break;
        } else {
            if (self.interfaces.get(name)) |dependency| self.load(scanner, dependency);
        }
    }
    scanner.addCustomProtocol(protocol.path);
}
