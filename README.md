# openheic

A native Zig library for HEIC still images. The HEIF container parser indexes
items and locates compressed image data without copying it.
The HEVC parser reads parameter sets and slice prefixes. Pixel decoding and
encoding are planned.

## Inspect a file

Use Zig 0.16.0 and import the `openheic` module. The library needs no libc or
external dependencies.

```zig
const std = @import("std");
const heic = @import("openheic");

pub fn inspect(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var file = try heic.parse(allocator, bytes);
    defer file.deinit();

    const image = file.primary();
    std.debug.print("primary {d} ({s})\n", .{ image.id, image.kind });
    if (image.grid) |grid| {
        for (grid.tiles) |id| {
            const tile = file.item(id).?;
            std.debug.print("tile {d}, {d} extents\n", .{ id, tile.extents.len });
        }
    }
}
```

Keep the input alive and immutable until `deinit`. The container owns the
index and all association lists. Treat returned items and lists as read-only.
For an allocation-free brand probe, use `try heic.fileType(bytes)` instead.
It stops at the first file type box.

## Container support

- `items()` enumerates entries in file information order. `item(id)` looks up
  a 16- or 32-bit item ID. Names, types, and hidden flags come from `infe` v2–3.
- `item.extents` holds ordered byte slices from file-relative or `idat`-relative
  locations (`iloc` v0–2). Concatenate them logically to read an item.
- `item.properties.items` retains association order, essential flags and raw
  payloads. `item.property("hvcC")` returns the first matching property.
  `item.dimensions` reports `ispe` dimensions before display transforms.
- `item.references.items` groups outgoing IDs by reference box. A grid exposes
  its output size, rows, columns and row-major `dimg` targets. Repeated tile
  IDs are allowed.

The parser expects a picture handler, primary item and local data for each
item. It rejects protected items, external references to data files and
item-relative construction. It checks byte bounds, target IDs and grid
counts. It does not validate codec payloads, enforce all brand requirements,
apply transformations or traverse derived-image graphs. Consumers interpreting
derived images must handle cycles and unsupported essential properties.

## HEVC bitstreams

For a coded item, read its decoder configuration and iterate the parameter
sets. For a HEIF grid, do this on each coded tile.

```zig
pub fn inspectHevc(item: *const heic.Item, scratch: []u8) !void {
    const prop = item.property("hvcC") orelse return error.MissingConfig;
    const config = try heic.hevc.Config.parse(prop.payload);
    var units = config.units();
    while (try units.next()) |nal| {
        switch (nal.kind) {
            .vps => _ = try nal.vps(),
            .sps => {
                const s = try nal.sps();
                std.debug.print("{d}x{d}, {d}-bit luma\n", .{ s.width, s.height, s.luma_depth });
            },
            .pps => _ = try nal.pps(),
            else => {},
        }
    }

    var samples = config.samples(item.extents);
    while (try samples.next(scratch)) |nal| {
        if (@intFromEnum(nal.kind) < 32) {
            const prefix = try nal.slicePrefix();
            std.debug.print("slice references PPS {d}\n", .{prefix.pps_id});
        }
    }
}
```

The parser allocates no memory. Pass `&.{}` for contiguous data. If a NAL
spans extents, retry `next` with a larger buffer on `error.ScratchTooSmall`.
Fragmented units borrow that buffer until it is reused. Other units borrow
the source. For Annex B input, use `heic.hevc.AnnexB{ .rest = bytes }` and
call `next()` on the iterator.

Parameter-set readers consume single-layer syntax through the RBSP trailing
bits and return summaries. SPS dimensions include conformance cropping.
Use `coded_width` and `coded_height` for the uncropped dimensions. The parser
does not apply display transforms or resolve parameter-set IDs automatically.
Multilayer, 3D and screen-content extensions are unsupported. Slice parsing
ends after the PPS ID. SEI payloads remain opaque.

## Development

Run `zig build test` and `zig build test -Doptimize=ReleaseSafe`.
The tests construct their own containers and require no downloaded samples.
