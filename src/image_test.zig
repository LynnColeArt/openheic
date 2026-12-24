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

test "parallel grids preserve transformed RGB, cross-tile chroma and fragmented samples" {
    var file = try h.parse(t.allocator, grid);
    defer file.deinit();
    for (std.meta.tags(h.PixelFormat)) |format| for (std.meta.tags(h.Upsampling)) |method| {
        var opts = h.DecodeOptions{ .threads = 1, .format = format, .upsampling = method };
        var serial = try h.decodeItem(t.allocator, &file, file.primary_id, opts);
        defer serial.deinit();
        for ([_]u8{ 2, 3, 255 }) |threads| {
            opts.threads = threads;
            var parallel = try h.decodeItem(t.allocator, &file, file.primary_id, opts);
            defer parallel.deinit();
            try t.expectEqualSlices(u8, serial.pixels, parallel.pixels);
        }
    };
}

test "grid workers preserve the first error and fall back with bounded scratch" {
    var file = try h.parse(t.allocator, grid);
    defer file.deinit();
    const id = file.primary_id;
    var serial = try h.decodePlanesWithOptions(t.allocator, &file, id, .{ .threads = 1 });
    defer serial.deinit();
    // Enough for serial tiles and the canvas, too little for a worker pool.
    var bytes: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&bytes);
    var bounded = try h.decodePlanesWithOptions(fixed.allocator(), &file, id, .{ .threads = 4 });
    defer bounded.deinit();
    try t.expectEqualSlices(u16, serial.storage, bounded.storage);

    const g = &file.index.getPtr(id).?.grid.?;
    var ids: [4]u32 = g.tiles[0..4].*;
    g.tiles = &ids;
    ids[1] = 6; // monochrome tile in a color grid
    ids[2] = 0; // missing item
    for ([_]u8{ 1, 2, 4 }) |threads| {
        try t.expectError(error.InconsistentTiles, h.decodePlanesWithOptions(t.allocator, &file, id, .{ .threads = threads }));
    }
    std.mem.swap(u32, &ids[1], &ids[2]);
    try t.expectError(error.UnknownItem, h.decodePlanesWithOptions(t.allocator, &file, id, .{ .threads = 4 }));
}

test "parallel clipped RGBA and native grids match serial output across chroma layouts" {
    const w = 69;
    const height = 51;
    var input: [w * height * 4]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(324);
    rng.random().bytes(&input);
    var depth: [31 * 19]u16 = undefined;
    for (&depth) |*v| v.* = rng.random().int(u10);
    for (std.meta.tags(h.Chroma)) |chroma| {
        const bytes = try h.encodePixels(t.allocator, .{ .pixels = &input, .width = w, .height = height, .format = .rgba8 }, .{
            .chroma = chroma,
            .bit_depth = 12,
            .compression = .{ .qp = 26 },
            .depth = .{
                .plane = .{ .samples = &depth, .width = 31, .height = 19, .stride = 31, .depth = 10 },
                .tile_size = .{ .width = 8, .height = 8 },
            },
            .tile_size = .{ .width = 16, .height = 16 },
        });
        defer t.allocator.free(bytes);
        var file = try h.parse(t.allocator, bytes);
        defer file.deinit();
        const id = file.primary_id;
        const alpha = (try h.alphaItem(&file, id)).?;
        try t.expect(alpha.grid.?.tiles.len > 8);
        const map = (try h.depthItem(&file, id)).?;
        try t.expect(map.grid.?.tiles.len > 8);
        for ([_]u32{ id, alpha.id, map.id }) |item| {
            var serial = try h.decodePlanesWithOptions(t.allocator, &file, item, .{ .threads = 1 });
            defer serial.deinit();
            var parallel = try h.decodePlanesWithOptions(t.allocator, &file, item, .{ .threads = 8 });
            defer parallel.deinit();
            try t.expectEqualSlices(u16, serial.storage, parallel.storage);
            try t.expectEqualDeep(serial.source_color, parallel.source_color);
        }
        var serial = try h.decode(t.allocator, bytes, .{ .threads = 1, .format = .rgba16le });
        defer serial.deinit();
        var parallel = try h.decode(t.allocator, bytes, .{ .threads = 4, .format = .rgba16le });
        defer parallel.deinit();
        try t.expectEqualSlices(u8, serial.pixels, parallel.pixels);
    }
}
