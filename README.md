# Wayland protocol build package

A Zig 0.17 build-time wrapper around zig-wayland. It owns the pinned scanner,
wayland-protocols and wlr-protocols dependencies and a bundled input-method-v2
XML. It does not contain the application’s DVUI Wayland backend.

## Usage

Declare this package as a dependency named `wayland`:

```zig
.wayland = .{ .path = "../wayland" },
```

Then, in the consumer build:

```zig
const Scanner = @import("wayland").Scanner;

const scanner = Scanner.create(b, .{});
scanner.generate("wl_compositor", 4);
scanner.generate("wl_seat", 9);
scanner.generate("xdg_wm_base", 6);
scanner.generate("zwlr_layer_shell_v1", 4);
scanner.generate("zwlr_foreign_toplevel_manager_v1", 3);

const wayland = b.createModule(.{
    .root_source_file = scanner.result,
    .target = target,
    .optimize = optimize,
});
wayland.linkSystemLibrary("wayland-client", .{});
exe.root_module.addImport("wayland", wayland);
```

## Custom protocols

```zig
scanner.addCustomProtocol(b.path("protocols/my-extension.xml"));
scanner.generate("my_extension_manager_v1", 1);
```

Unknown interface names are forwarded to zig-wayland; its generation step
reports missing definitions. Custom XML must not redefine a selected built-in
interface. Register custom protocol dependencies explicitly as well.

## API and behavior

- `Scanner.create(b, .{})`: create an independent scanner configuration.
- `generate(global_interface, version)`: load a known protocol’s XML and its
  XML dependencies once, then select the global and version with zig-wayland.
- `addCustomProtocol(path: std.Build.LazyPath)`: register external XML.
- `result: std.Build.LazyPath`: generated Zig module source.
- `run: *std.Build.Step.Run`: generation step for custom build targets.
- Creation options: `wayland_xml` overrides the core XML;
  `ffi_import` selects an external libwayland FFI module.

At build configuration time, the wrapper recursively indexes XML files from
wayland-protocols, wlr-protocols and this package’s protocols directory. Interface
names and cross-protocol references are read from XML, so new upstream protocols
do not require a hand-maintained catalog. File ordering is deterministic. Hidden
directories and symlinks are skipped. For repeated interface names, the index
prefers stable, then staging, experimental, unstable, and uncategorized XML.
Equal-priority duplicates report both source paths. Unique interfaces in old
protocols remain available, and internal references stay in their original XML.
Selecting two XMLs with overlapping interface definitions reports a conflict.

Calling generate loads only the selected XML and the transitive XML dependencies
found in interface attributes and qualified enum references. Each XML is added
once, including when dependency graphs contain cycles. All discovered XML files
and traversed directories are registered as build-configuration dependencies,
so additions, removals and content edits invalidate the index.

Custom XML remains a direct upstream input, including generated LazyPaths. It
is not indexed during configuration; register its dependencies explicitly. The
metadata reader handles comments, CDATA, processing instructions and quoted
attributes, but does not expand entities in identifiers or process DTDs.

Loading XML dependencies does not select their global interfaces or versions.
For example, layer-shell loads xdg-shell definitions; callers still select
xdg_wm_base when they implement ordinary windows. Cursor-shape loads tablet-v2
XML, and input-method-v2 loads text-input-v3 XML.

Core wl_* definitions are loaded by upstream Scanner.create. By default the
core wayland.xml still comes from the system through pkg-config; this package
bundles the extension sources. Linking libwayland remains the caller’s
responsibility.

The bundled input-method XML is the existing project copy, relocated without
changes; its copyright and license are retained in the XML.
