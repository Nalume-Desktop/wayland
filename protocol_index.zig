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
    upstream_added: bool = false,
};

b: *std.Build,
protocols: std.ArrayList(Protocol) = .empty,
interfaces: std.StringHashMapUnmanaged(usize) = .empty,
loaded_interfaces: std.StringHashMapUnmanaged(usize) = .empty,

pub fn addDirectory(self: *Index, owner: *std.Build, sub_path: []const u8) void {
    self.scanDirectory(owner, sub_path) catch |err|
        std.debug.panic("cannot index Wayland XML directory {f}/{s}: {s}", .{ owner.root, sub_path, @errorName(err) });
}

/// Index a source-backed custom XML so its built-in interface dependencies are
/// automatically loaded when any of its globals are generated. Generated LazyPaths
/// do not exist at configure time and are left to upstream directly.
pub fn addCustomFile(self: *Index, path: std.Build.LazyPath) void {
    switch (path) {
        .src_path => |src| {
            const gpa = self.b.allocator;
            const io = self.b.graph.io;
            self.b.dependOnFileContents(path);
            const label = self.b.fmt("{f}/{s}", .{ src.owner.root, src.sub_path });
            const document = src.owner.root.readFileAlloc(io, src.sub_path, gpa, .limited(16 * 1024 * 1024)) catch |err|
                std.debug.panic("cannot read custom Wayland XML {s}: {s}", .{ label, @errorName(err) });
            const metadata = xml.parse(gpa, document) catch |err|
                std.debug.panic("cannot index custom Wayland XML {s}: {s}", .{ label, @errorName(err) });
            self.registerProtocol(gpa, path, label, metadata, 0, true) catch |err|
                std.debug.panic("cannot register custom Wayland XML {s}: {s}", .{ label, @errorName(err) });
        },
        else => {},
    }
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
        const priority = protocolPriority(sub_path, relative);
        self.registerProtocol(gpa, path, label, metadata, priority, false) catch |err|
            std.debug.panic("cannot register Wayland XML {s}: {s}", .{ label, @errorName(err) });
    }
}

pub fn registerProtocol(
    self: *Index,
    gpa: std.mem.Allocator,
    path: std.Build.LazyPath,
    label: []const u8,
    metadata: xml.Metadata,
    priority: u8,
    upstream_added: bool,
) !void {
    // Phase 1: validate all definitions before mutating self.interfaces so errors
    // or mixed-priority conflicts can never leave a partial interface map split.
    var has_win = false;
    var has_loss = false;
    for (metadata.interfaces.items, 0..) |name, definition_index| {
        for (metadata.interfaces.items[0..definition_index]) |previous| {
            if (std.mem.eql(u8, name, previous)) return error.DuplicateInterface;
        }
        if (self.interfaces.get(name)) |prev_idx| {
            const previous = self.protocols.items[prev_idx];
            if (previous.priority == priority) return error.AmbiguousInterface;
            if (priority < previous.priority) {
                has_win = true;
            } else {
                has_loss = true;
            }
        }
    }
    if (has_win and has_loss) return error.PartialOverride;

    try self.interfaces.ensureUnusedCapacity(gpa, @intCast(metadata.interfaces.items.len));
    try self.protocols.ensureUnusedCapacity(gpa, 1);

    // Phase 2: atomic map update. When a local override (priority 0) supersedes
    // an existing protocol, evict any leftover interfaces still pointing to that
    // overridden protocol so its interface map is never split across two XMLs.
    const index = self.protocols.items.len;
    if (priority == 0 and has_win) {
        for (metadata.interfaces.items) |name| {
            if (self.interfaces.get(name)) |prev_idx| {
                if (prev_idx != index and self.protocols.items[prev_idx].priority > 0) {
                    const prev_defs = self.protocols.items[prev_idx].definitions;
                    for (prev_defs) |old_name| {
                        if (self.interfaces.get(old_name)) |owner_idx| {
                            if (owner_idx == prev_idx) _ = self.interfaces.remove(old_name);
                        }
                    }
                }
            }
        }
    }

    self.protocols.appendAssumeCapacity(.{
        .path = path,
        .label = label,
        .definitions = metadata.interfaces.items,
        .references = metadata.references.items,
        .priority = priority,
        .upstream_added = upstream_added,
    });
    for (metadata.interfaces.items) |name| {
        if (self.interfaces.get(name)) |prev_idx| {
            if (self.protocols.items[prev_idx].priority < priority) continue;
        }
        self.interfaces.putAssumeCapacity(name, index);
    }
}

/// Prefer local overrides in protocols/ (priority 0), then stable (1), staging (2),
/// experimental (3), unstable (4), and other paths (5), independently of traversal order.
/// Unique interfaces in older protocols remain discoverable.
pub fn protocolPriority(sub_path: []const u8, relative: []const u8) u8 {
    if (std.mem.eql(u8, sub_path, "protocols")) return 0;
    var parts = std.mem.tokenizeAny(u8, relative, "/\\");
    const category = parts.next() orelse return 5;
    if (std.mem.eql(u8, category, "protocols")) return 0;
    if (std.mem.eql(u8, category, "stable")) return 1;
    if (std.mem.eql(u8, category, "staging")) return 2;
    if (std.mem.eql(u8, category, "experimental")) return 3;
    if (std.mem.eql(u8, category, "unstable")) return 4;
    return 5;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Recursion is guarded before traversing references, including cyclic graphs.
/// Missing names may be core interfaces or supplied by custom XML; leave their
/// validation to upstream along with the selected globals and versions.
pub fn load(self: *Index, scanner: anytype, index: usize) void {
    self.loadWithAllocator(self.b.allocator, scanner, index);
}

fn loadWithAllocator(self: *Index, gpa: std.mem.Allocator, scanner: anytype, index: usize) void {
    const protocol = &self.protocols.items[index];
    if (protocol.loaded) return;
    protocol.loaded = true;
    for (protocol.definitions) |name| {
        const entry = self.loaded_interfaces.getOrPut(gpa, name) catch @panic("OOM");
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
            if (self.interfaces.get(name)) |dependency| self.loadWithAllocator(gpa, scanner, dependency);
        }
    }
    if (!protocol.upstream_added) {
        scanner.addCustomProtocol(protocol.path);
    }
}

test "protocolPriority gives local protocols/ highest priority over stable and unstable" {
    const t = std.testing;
    try t.expectEqual(@as(u8, 0), protocolPriority("protocols", "input-method-unstable-v2.xml"));
    try t.expectEqual(@as(u8, 0), protocolPriority("", "protocols/custom.xml"));
    try t.expectEqual(@as(u8, 1), protocolPriority("", "stable/xdg-shell/xdg-shell.xml"));
    try t.expectEqual(@as(u8, 2), protocolPriority("", "staging/fractional-scale/fractional-scale-v1.xml"));
    try t.expectEqual(@as(u8, 3), protocolPriority("", "experimental/foo/foo.xml"));
    try t.expectEqual(@as(u8, 4), protocolPriority("", "unstable/input-method/input-method-unstable-v2.xml"));
    try t.expectEqual(@as(u8, 5), protocolPriority("", "misc/other.xml"));
}

test "local override replaces overridden protocol cleanly without partial interface map splits" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index: Index = .{ .b = undefined };
    const dummy_path: std.Build.LazyPath = .{ .cwd_relative = "dummy.xml" };

    const unstable_xml =
        \\<protocol name="foo_unstable">
        \\  <interface name="foo_a" version="1"/>
        \\  <interface name="foo_b" version="1"/>
        \\</protocol>
    ;
    const override_xml =
        \\<protocol name="foo_override">
        \\  <interface name="foo_a" version="2"/>
        \\  <interface name="foo_c" version="1"/>
        \\</protocol>
    ;
    try index.registerProtocol(a, dummy_path, "unstable/foo.xml", try xml.parse(a, unstable_xml), protocolPriority("", "unstable/foo.xml"), false);
    try index.registerProtocol(a, dummy_path, "protocols/foo.xml", try xml.parse(a, override_xml), protocolPriority("protocols", "foo.xml"), false);

    try t.expectEqual(@as(usize, 1), index.interfaces.get("foo_a").?);
    try t.expectEqual(@as(usize, 1), index.interfaces.get("foo_c").?);
    try t.expect(index.interfaces.get("foo_b") == null);
}

test "registerProtocol rejects ambiguous and mixed partial overrides atomically" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index: Index = .{ .b = undefined };
    const dummy_path: std.Build.LazyPath = .{ .cwd_relative = "dummy.xml" };

    const stable_xml = "<protocol name=\"s\"><interface name=\"iface_s\" version=\"1\"/></protocol>";
    const unstable_xml = "<protocol name=\"u\"><interface name=\"iface_u\" version=\"1\"/></protocol>";
    const mixed_xml = "<protocol name=\"m\"><interface name=\"iface_s\" version=\"1\"/><interface name=\"iface_u\" version=\"1\"/><interface name=\"iface_new\" version=\"1\"/></protocol>";
    const dup_xml = "<protocol name=\"d\"><interface name=\"iface_s\" version=\"1\"/><interface name=\"iface_extra\" version=\"1\"/></protocol>";

    try index.registerProtocol(a, dummy_path, "stable/s.xml", try xml.parse(a, stable_xml), 1, false);
    try index.registerProtocol(a, dummy_path, "unstable/u.xml", try xml.parse(a, unstable_xml), 4, false);

    // Staging (2) loses on iface_s (1) but wins on iface_u (4) -> PartialOverride, no mutation.
    try t.expectError(error.PartialOverride, index.registerProtocol(a, dummy_path, "staging/m.xml", try xml.parse(a, mixed_xml), 2, false));
    try t.expect(index.interfaces.get("iface_new") == null);
    try t.expectEqual(@as(usize, 1), index.interfaces.get("iface_u").?);

    // Same-priority ambiguity -> AmbiguousInterface, no mutation.
    try t.expectError(error.AmbiguousInterface, index.registerProtocol(a, dummy_path, "stable/d.xml", try xml.parse(a, dup_xml), 1, false));
    try t.expect(index.interfaces.get("iface_extra") == null);
}

test "load resolves transitive dependencies and skips re-adding upstream_added custom XML" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index: Index = .{ .b = undefined };
    const dep_xml = "<protocol name=\"dep\"><interface name=\"dep_iface\" version=\"1\"/></protocol>";
    const custom_xml =
        \\<protocol name="custom">
        \\  <interface name="custom_global" version="1">
        \\    <request name="use"><arg name="d" type="object" interface="dep_iface"/></request>
        \\  </interface>
        \\</protocol>
    ;
    try index.registerProtocol(a, .{ .cwd_relative = "dep.xml" }, "stable/dep.xml", try xml.parse(a, dep_xml), 1, false);
    try index.registerProtocol(a, .{ .cwd_relative = "custom.xml" }, "custom.xml", try xml.parse(a, custom_xml), 0, true);

    const MockScanner = struct {
        added: std.ArrayList([]const u8) = .empty,
        alloc: std.mem.Allocator,
        fn addCustomProtocol(self: *@This(), p: std.Build.LazyPath) void {
            self.added.append(self.alloc, p.cwd_relative) catch @panic("OOM");
        }
    };
    var scanner: MockScanner = .{ .alloc = a };
    index.loadWithAllocator(a, &scanner, index.interfaces.get("custom_global").?);
    try t.expectEqual(@as(usize, 1), scanner.added.items.len);
    try t.expectEqualStrings("dep.xml", scanner.added.items[0]);
}
