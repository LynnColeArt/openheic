const std = @import("std");
const h = @import("root.zig");
const t = std.testing;
const grid = @embedFile("fixtures/grid.heic");

test "clipped grid rotates counterclockwise and aligns cropped auxiliary alpha" {
    var image = try h.decode(t.allocator, grid, .{ .format = .rgba8 });
    defer image.deinit();
    try t.expectEqual(27, image.width);
    try t.expectEqual(29, image.height);
    try t.expectEqual(108, image.stride);
    try t.expectEqual(1, image.source_color.matrix);
    try t.expectEqualSlices(u8, &.{ 100, 94, 159, 77 }, image.row(0)[0..4]);
    try t.expectEqualSlices(u8, &.{ 180, 180, 180, 77 }, image.row(0)[104..]);
    try t.expectEqualSlices(u8, &.{ 60, 60, 60, 77 }, image.row(28)[0..4]);
    for (0..image.width * image.height) |i| try t.expectEqual(77, image.pixels[4 * i + 3]);

    var wide = try h.decode(t.allocator, grid, .{ .format = .rgba16le });
    defer wide.deinit();
    try t.expectEqual(216, wide.stride);
    try t.expectEqualSlices(u8, &.{ 60, 60, 60, 60, 60, 60, 77, 77 }, wide.row(28)[0..8]);
}

test "bilinear taps cross the boundary between independently coded tiles" {
    var image = try h.decode(t.allocator, grid, .{ .apply_transforms = false });
    defer image.deinit();
    try t.expectEqual(29, image.width);
    try t.expectEqual(27, image.height);
    try t.expectEqualSlices(u8, &.{ 60, 57, 90 }, image.row(0)[45..48]);
    var nearest = try h.decode(t.allocator, grid, .{ .apply_transforms = false, .upsampling = .nearest });
    defer nearest.deinit();
    try t.expectEqualSlices(u8, &.{ 60, 60, 60, 100, 94, 159 }, nearest.row(0)[45..51]);
}

test "native grid has ceil-sized chroma and depth retains every code value" {
    var file = try h.parse(t.allocator, grid);
    defer file.deinit();
    var native = try h.decodePlanes(t.allocator, &file, file.primary_id, 783);
    defer native.deinit();
    try t.expectEqual(15, native.planes.cb.?.width);
    try t.expectEqual(14, native.planes.cb.?.height);
    for (0..27) |y| {
        for (0..29) |x| try t.expectEqual(60 + 40 * (x / 16) + 80 * (y / 16), native.planes.y.row(y)[x]);
    }
    const depth = (try h.depthItem(&file, file.primary_id)).?;
    try t.expectEqual(6, depth.id);
    var map = try h.decodePlanes(t.allocator, &file, depth.id, 256);
    defer map.deinit();
    try t.expectEqual(0, map.chroma_format);
    try t.expectEqual(8, map.planes.y.depth);
    for (0..16) |y| {
        for (0..16) |x| try t.expectEqual(16 * y + x, map.planes.y.row(y)[x]);
    }
    try t.expect(try h.depthItem(&file, 2) == null);
    var tile = try h.decodeItem(t.allocator, &file, 2, .{ .format = .rgba8 });
    defer tile.deinit();
    try t.expectEqual(255, tile.pixels[3]);
    try t.expectError(error.PixelLimitExceeded, h.decodePlanes(t.allocator, &file, 2, 255));
}

test "grid limits, self references, incompatible tiles and invalid metadata" {
    try t.expectError(error.PixelLimitExceeded, h.decode(t.allocator, grid, .{ .max_pixels = 782 }));
    inline for (.{
        .{ "dimg", 9, 1, error.InvalidReference },
        .{ "dimg", 11, 6, error.InconsistentTiles },
        .{ "irot", 4, 4, error.InvalidRotation },
        .{ "nclx", 9, 10, error.UnsupportedMatrix },
    }) |case| {
        var bytes = grid.*;
        bytes[std.mem.indexOf(u8, grid, case[0]).? + case[1]] = case[2];
        try t.expectError(case[3], h.decode(t.allocator, &bytes, .{}));
    }
}

fn decodeGrid(a: std.mem.Allocator) !void {
    var image = try h.decode(a, grid, .{ .format = .rgba8 });
    defer image.deinit();
}

test "release all decoded tiles and auxiliary storage on allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, decodeGrid, .{});
}
