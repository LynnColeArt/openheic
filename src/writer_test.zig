const std = @import("std");
const t = std.testing;
const h = @import("root.zig");
const a = t.allocator;

fn compare(p: h.hevc.Plane, q: h.hevc.Plane) !void {
    try t.expectEqual(p.width, q.width);
    try t.expectEqual(p.height, q.height);
    try t.expectEqual(p.depth, q.depth);
    for (0..p.height) |y| try t.expectEqualSlices(u16, p.row(y), q.row(y));
}

test "native writer reproduces HTM nonlinear auxC and preserves every sample" {
    inline for (.{ "8", "10", "12" }) |bits| {
        var source = try h.parse(a, @embedFile("fixtures/nonlinear-" ++ bits ++ ".heic"));
        defer source.deinit();
        const old = (try h.depthItem(&source, source.primary_id)).?;
        const cal = try h.depth.calibration(a, &source, old.id);
        var primary = try h.decodePlanes(a, &source, source.primary_id, 4096);
        defer primary.deinit();
        var map = try h.decodePlanes(a, &source, old.id, 4096);
        defer map.deinit();
        const bytes = try h.encode(a, primary.planes, .{ .depth = .{ .plane = map.planes.y, .representation = cal.representation } });
        defer a.free(bytes);
        var file = try h.parse(a, bytes);
        defer file.deinit();
        try t.expect(file.file_type.hasBrand("heix"));
        try t.expect(file.file_type.hasBrand("mif1"));
        const item = (try h.depthItem(&file, file.primary_id)).?;
        try t.expect(item.hidden);
        try t.expectEqualSlices(u8, old.property("auxC").?.payload, item.property("auxC").?.payload);
        try t.expectEqualDeep(cal, try h.depth.calibration(a, &file, item.id));
        var image = try h.decodePlanes(a, &file, file.primary_id, 4096);
        defer image.deinit();
        try compare(primary.planes.y, image.planes.y);
        try compare(primary.planes.cb.?, image.planes.cb.?);
        try compare(primary.planes.cr.?, image.planes.cr.?);
        var depth = try h.decodePlanes(a, &file, item.id, 4096);
        defer depth.deinit();
        try compare(map.planes.y, depth.planes.y);
    }
}

const Rep = h.depth.Representation;

fn mono(samples: []u16) h.hevc.Picture {
    return .{ .y = .{ .samples = samples, .depth = 8, .width = samples.len, .height = 1, .stride = samples.len }, .cb = null, .cr = null };
}

test "standalone IDR is reframed without changing its bytes" {
    var samples = [_]u16{ 1, 2, 3, 0, 255 };
    const stream = try h.hevc.encodeLossless(a, mono(&samples), .{});
    defer a.free(stream);
    const bytes = try h.muxHevc(a, stream, .{});
    defer a.free(bytes);
    var file = try h.parse(a, bytes);
    defer file.deinit();
    try t.expect(try h.depthItem(&file, file.primary_id) == null);
    var it = h.hevc.AnnexB{ .rest = stream };
    for (0..3) |_| _ = try it.next();
    try t.expectError(error.MissingSlice, h.muxHevc(a, stream[0 .. stream.len - it.rest.len], .{}));
    const frame = (try it.nextBytes()).?;
    const data = file.primary().extents[0];
    try t.expectEqual(frame.len, std.mem.readInt(u32, data[0..4], .big));
    try t.expectEqualSlices(u8, frame, data[4..]);
    var image = try h.decodePlanes(a, &file, file.primary_id, 64);
    defer image.deinit();
    try compare(mono(&samples).y, image.planes.y);
}

test "separate depth resolution, ICC and linked calibration XMP" {
    var source = try h.parse(a, @embedFile("fixtures/grid.heic"));
    defer source.deinit();
    const xml = try std.mem.concat(a, u8, source.item(8).?.extents);
    defer a.free(xml);
    const cal = try h.depth.calibration(a, &source, 6);
    var map = try h.decodePlanes(a, &source, 6, 256);
    defer map.deinit();
    var buf: [20 * 14]u16 = @splat(100);
    const y = h.hevc.Plane{ .samples = &buf, .width = 18, .height = 14, .stride = 20, .depth = 10 };
    const c = h.hevc.Plane{ .samples = &buf, .width = 9, .height = 7, .stride = 20, .depth = 10 };
    const picture = h.hevc.Picture{ .y = y, .cb = c, .cr = c };
    const color = h.Color{ .matrix = 1, .primaries = 1, .transfer = 1, .chroma_location = 1 };
    const bytes = try h.encode(a, picture, .{ .color = color, .icc_profile = "opaque profile", .depth = .{ .plane = map.planes.y, .representation = cal.representation, .xmp = xml } });
    defer a.free(bytes);
    var f = try h.parse(a, bytes);
    defer f.deinit();
    const item = (try h.depthItem(&f, f.primary_id)).?;
    try t.expectEqualDeep(cal, try h.depth.calibration(a, &f, item.id));
    var image = try h.decode(a, bytes, .{});
    defer image.deinit();
    try t.expectEqualDeep(color, image.source_color);
    try t.expectEqualStrings("opaque profile", image.icc_profile.?);
    const stream = try h.hevc.encodeLossless(a, picture, .{});
    defer a.free(stream);
    try t.expectError(error.ExpectedMonochrome, h.muxHevc(a, stream, .{ .depth = .{ .annex_b = stream } }));
}

test "extended SEI size, signed and subnormal endpoints, absent calibration" {
    var buf = [_]u16{0};
    const pic = mono(&buf);
    const stream = try h.hevc.encodeLossless(a, pic, .{});
    defer a.free(stream);
    const cases = [_]?Rep{
        null,
        try Rep.initNonlinear(0, 2, &.{ 21, 5 }),
        .{ .kind = .linear_z, .z_near = 0.5, .z_far = 3 },
        .{ .kind = .inverse_z, .z_near = 0.25, .z_far = 1 },
        .{ .kind = .nonlinear, .model_len = 63, .model = @splat(65535), .z_near = 0x1p-62, .z_far = 1.5, .d_min = -0.75, .d_max = 2, .reference_view = 1023 },
    };
    for (cases) |rep| {
        const bytes = try h.muxHevc(a, stream, .{ .depth = .{ .annex_b = stream, .representation = rep } });
        defer a.free(bytes);
        var file = try h.parse(a, bytes);
        defer file.deinit();
        const item = (try h.depthItem(&file, file.primary_id)).?;
        const cal = try h.depth.calibration(a, &file, item.id);
        try t.expectEqualDeep(rep, cal.representation);
    }
    try t.expectError(error.InvalidCalibration, Rep.initNonlinear(0, 1, &.{}));
    for ([_]Rep{ .{ .kind = .nonlinear }, .{ .kind = .disparity, .d_min = std.math.nan(f64) }, .{ .kind = .disparity, .d_min = 1, .d_max = 1 + 0x1p-40 } }) |rep|
        try t.expectError(error.InvalidCalibration, h.muxHevc(a, stream, .{ .depth = .{ .annex_b = stream, .representation = rep } }));
}

fn checkAlloc(allocator: std.mem.Allocator) !void {
    var buf = [_]u16{ 128, 42, 210 };
    const pic = mono(&buf);
    const bytes = try h.encode(allocator, pic, .{ .alpha = pic.y, .tile_size = .{ .width = 2, .height = 1 }, .depth = .{ .plane = pic.y, .representation = try Rep.initNonlinear(0.5, 2, &.{ 21, 5 }) } });
    allocator.free(bytes);
}

test "writer releases all intermediate buffers on allocation failure" {
    try t.checkAllAllocationFailures(a, checkAlloc, .{});
}

test "strided 4:2:0 grid with straight alpha, cropped edges and separate depth grid" {
    var luma: [40 * 22]u16 = @splat(65535);
    var blue: [20 * 11]u16 = undefined;
    var red: [20 * 11]u16 = undefined;
    var opacity: [38 * 22]u16 = undefined;
    const y = h.hevc.Plane{ .samples = &luma, .width = 38, .height = 22, .stride = 40, .depth = 10 };
    const cb = h.hevc.Plane{ .samples = &blue, .width = 19, .height = 11, .stride = 20, .depth = 10 };
    var cr = cb;
    cr.samples = &red;
    const alpha = h.hevc.Plane{ .samples = &opacity, .width = 38, .height = 22, .stride = 38, .depth = 8 };
    for (0..y.height) |j| for (y.row(j), alpha.row(j), 0..) |*v, *o, i| {
        v.* = @intCast(j * 40 + i);
        o.* = @intCast((i * 17 + j * 11) % 256);
    };
    for (&blue, &red, 0..) |*b, *r, i| {
        b.* = @intCast(i * 3);
        r.* = 1023 - b.*;
    }
    var source = try h.parse(a, @embedFile("fixtures/grid.heic"));
    defer source.deinit();
    const xml = try std.mem.concat(a, u8, source.item(8).?.extents);
    defer a.free(xml);
    const cal = try h.depth.calibration(a, &source, 6);
    var depth = try h.decodePlanes(a, &source, 6, 256);
    defer depth.deinit();
    const pic = h.hevc.Picture{ .y = y, .cb = cb, .cr = cr };
    const bytes = try h.encode(a, pic, .{
        .tile_size = .{ .width = 16, .height = 12 },
        .alpha = alpha,
        .icc_profile = "opaque",
        .color = .{ .matrix = 1, .chroma_location = 1 },
        .depth = .{ .plane = depth.planes.y, .tile_size = .{ .width = 8, .height = 16 }, .representation = cal.representation, .xmp = xml },
    });
    defer a.free(bytes);
    var f = try h.parse(a, bytes);
    defer f.deinit();
    const mask = (try h.alphaItem(&f, f.primary_id)).?;
    const map = (try h.depthItem(&f, f.primary_id)).?;
    try t.expect(mask.hidden and map.hidden);
    try t.expectEqual(2, map.grid.?.tiles.len);
    try t.expectEqualDeep(cal, try h.depth.calibration(a, &f, map.id));
    for ([_]*const h.Item{ f.primary(), mask }) |item| {
        const grid = item.grid.?;
        try t.expectEqual(3, grid.columns);
        try t.expectEqual(2, grid.rows);
        try t.expect(item.property("hvcC") == null);
        const config = f.item(grid.tiles[0]).?.property("hvcC").?.payload;
        for (grid.tiles) |id| {
            const tile = f.item(id).?;
            try t.expect(tile.hidden);
            try t.expect(tile.property("auxC") == null);
            try t.expect(tile.property("hvcC").?.payload.ptr == config.ptr);
            try t.expectEqualDeep(h.Dimensions{ .width = 16, .height = 12 }, tile.dimensions.?);
        }
    }
    var primary = try h.decodePlanes(a, &f, f.primary_id, 1024);
    defer primary.deinit();
    try compare(y, primary.planes.y);
    try compare(cb, primary.planes.cb.?);
    try compare(cr, primary.planes.cr.?);
    try t.expectEqual(1, primary.source_color.chroma_location);
    var codes = try h.decodePlanes(a, &f, map.id, 256);
    defer codes.deinit();
    try compare(depth.planes.y, codes.planes.y);
    var rgba = try h.decode(a, bytes, .{ .format = .rgba8 });
    defer rgba.deinit();
    try t.expectEqualStrings("opaque", rgba.icc_profile.?);
    for (opacity, 0..) |v, i| try t.expectEqual(v, rgba.pixels[i * 4 + 3]);
}

test "mux standalone alpha, reject invalid dimensions, layout and grid counts" {
    var values = [_]u16{ 0, 1, 127, 255 };
    const pic = mono(&values);
    const stream = try h.hevc.encodeLossless(a, pic, .{});
    defer a.free(stream);
    const bytes = try h.muxHevc(a, stream, .{ .alpha = stream });
    defer a.free(bytes);
    var file = try h.parse(a, bytes);
    defer file.deinit();
    const mask = (try h.alphaItem(&file, file.primary_id)).?;
    try t.expect(mask.hidden and mask.grid == null);
    try t.expect(try h.depthItem(&file, file.primary_id) == null);
    var decoded = try h.decodePlanes(a, &file, mask.id, 64);
    defer decoded.deinit();
    try compare(pic.y, decoded.planes.y);
    try t.expectError(error.AlphaSizeMismatch, h.encode(a, pic, .{ .alpha = mono(values[0..3]).y }));
    const c = mono(values[0..2]).y;
    const color = h.hevc.Picture{ .y = pic.y, .cb = c, .cr = c };
    const rgb = try h.hevc.encodeLossless(a, color, .{});
    defer a.free(rgb);
    try t.expectError(error.ExpectedMonochrome, h.muxHevc(a, stream, .{ .alpha = rgb }));
    try t.expectError(error.InvalidTileSize, h.encode(a, color, .{ .tile_size = .{ .width = 3, .height = 1 } }));
    try t.expectError(error.InvalidTileSize, h.encode(a, pic, .{ .tile_size = .{ .width = 0, .height = 1 } }));
    var row: [257]u16 = @splat(1);
    try t.expectError(error.TooManyTiles, h.encode(a, mono(&row), .{ .tile_size = .{ .width = 1, .height = 1 } }));
}

test "32-bit grid dimensions and 256 columns" {
    const row = try a.alloc(u16, 65536);
    defer a.free(row);
    for (row, 0..) |*v, i| v.* = @intCast(i / 256);
    const pic = mono(row);
    const bytes = try h.encode(a, pic, .{ .tile_size = .{ .width = 256, .height = 16 } });
    defer a.free(bytes);
    var f = try h.parse(a, bytes);
    defer f.deinit();
    try t.expectEqual(12, f.primary().extents[0].len);
    try t.expectEqual(256, f.primary().grid.?.columns);
    var decoded = try h.decodePlanes(a, &f, f.primary_id, 65536);
    defer decoded.deinit();
    try compare(pic.y, decoded.planes.y);
}
