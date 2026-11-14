const std = @import("std");
const UpstreamScanner = @import("zig-wayland").Scanner;
const ProtocolIndex = @import("protocol_index.zig");
const package_build = @This();

// This package exports a build-time Scanner, not a pre-generated runtime module.
pub fn build(_: *std.Build) void {}

pub const Scanner = struct {
    upstream: *UpstreamScanner,
    index: ProtocolIndex,

    /// Generated module source and generation step, matching zig-wayland's API.
    result: std.Build.LazyPath,
    run: *std.Build.Step.Run,

    pub const Options = struct {
        /// Optional core XML override. Otherwise upstream uses pkg-config.
        wayland_xml: ?std.Build.LazyPath = null,
        /// Optional module providing libwayland FFI instead of extern declarations.
        ffi_import: ?[]const u8 = null,
    };

    pub fn create(b: *std.Build, options: Options) *Scanner {
        const package = b.dependencyFromBuildZig(package_build, .{});
        const owner = package.builder;
        const wayland_protocols = owner.dependency("wayland-protocols", .{});
        const wlr_protocols = owner.dependency("wlr-protocols", .{});
        const upstream = UpstreamScanner.create(owner, .{
            .wayland_xml = options.wayland_xml,
            .wayland_protocols = wayland_protocols.path(""),
            .ffi_import = options.ffi_import,
        });
        const self = b.allocator.create(Scanner) catch @panic("OOM");
        self.* = .{
            .upstream = upstream,
            .index = .{ .b = b },
            .result = upstream.result,
            .run = upstream.run,
        };
        self.index.addDirectory(wayland_protocols.builder, "");
        self.index.addDirectory(wlr_protocols.builder, "");
        self.index.addDirectory(owner, "protocols");
        return self;
    }

    /// Load the built-in XML for this global, then select its supported version.
    /// Core globals are already loaded by upstream. Unknown globals are forwarded
    /// to upstream, allowing interfaces supplied through addCustomProtocol().
    pub fn generate(self: *Scanner, global_interface: []const u8, version: u32) void {
        if (self.index.interfaces.get(global_interface)) |index| {
            self.index.load(self.upstream, index);
        }
        self.upstream.generate(global_interface, version);
    }

    /// Register an external XML before generating any of its globals.
    /// Custom XML must not redefine interfaces from a selected built-in protocol.
    pub fn addCustomProtocol(self: *Scanner, path: std.Build.LazyPath) void {
        self.upstream.addCustomProtocol(path);
    }
};
