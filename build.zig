const std = @import("std");
const UpstreamScanner = @import("zig-wayland").Scanner;
const ProtocolIndex = @import("protocol_index.zig");
const package_build = @This();

// This package exports a build-time Scanner, not a pre-generated runtime module.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const xml_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("protocol_xml.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const index_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("protocol_index.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const test_step = b.step("test", "Run Wayland protocol XML and index unit tests");
    test_step.dependOn(&b.addRunArtifact(xml_tests).step);
    test_step.dependOn(&b.addRunArtifact(index_tests).step);
}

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
    /// Source-backed LazyPaths (.src_path) are also indexed so built-in protocol
    /// dependencies referenced by the custom XML are loaded automatically when
    /// generate() is called. Generated LazyPaths are forwarded directly to upstream
    /// and must have any built-in dependencies generated explicitly.
    pub fn addCustomProtocol(self: *Scanner, path: std.Build.LazyPath) void {
        self.upstream.addCustomProtocol(path);
        self.index.addCustomFile(path);
    }
};
