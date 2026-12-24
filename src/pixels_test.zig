const std = @import("std");
const t = std.testing;
const a = t.allocator;
const h = @import("root.zig");

test "identity RGB preserves strided bytes, transparent colors and optional depth" {
    const w = 19;
    const rows = 13;
    for ([_]h.PixelFormat{ .rgb8, .rgba8 }) |format| {
        const width = w * format.pixelSize();
        const stride = width + 3;
        var data: [(w * 4 + 3) * rows]u8 = undefined;
        for (&data, 0..) |*v, i| v.* = @truncate(83 * i + 7);
        data[3] = 0;
        var d = [_]u16{ 3, 4, 5 };
        const bytes = try h.encodePixels(a, .{ .width = w, .height = rows, .pixels = data[0 .. stride * (rows - 1) + width], .stride = stride, .format = format }, .{
            .tile_size = .{ .width = 12, .height = 9 },
            .icc_profile = "test",
            .depth = .{ .plane = .{ .samples = &d, .width = 3, .height = 1, .stride = 3, .depth = 8 } },
        });
        defer a.free(bytes);
        var file = try h.parse(a, bytes);
        defer file.deinit();
        try t.expectEqual(format.alpha(), try h.alphaItem(&file, file.primary_id) != null);
        try t.expect(try h.depthItem(&file, file.primary_id) != null);
        var decoded = try h.decode(a, bytes, .{ .format = format });
        defer decoded.deinit();
        try t.expectEqual(0, decoded.source_color.matrix);
        try t.expectEqualStrings("test", decoded.icc_profile.?);
        for (0..rows) |j| try t.expectEqualSlices(u8, data[stride * j ..][0..width], decoded.row(j));
    }
}

test "BT.601 limited range reference codes" {
    const data = [_]u8{ 0, 0, 0, 255, 255, 255, 255, 0, 0, 0, 255, 0, 0, 0, 255 };
    const bytes = try h.encodePixels(a, .{ .width = 5, .height = 1, .pixels = &data }, .{ .chroma = .yuv444, .color = .{ .matrix = 6 } });
    defer a.free(bytes);
    var file = try h.parse(a, bytes);
    defer file.deinit();
    var image = try h.decodePlanes(a, &file, file.primary_id, 64);
    defer image.deinit();
    try t.expectEqualSlices(u16, &.{ 16, 235, 81, 145, 41 }, image.planes.y.row(0));
    try t.expectEqualSlices(u16, &.{ 128, 128, 90, 54, 240 }, image.planes.cb.?.row(0));
    try t.expectEqualSlices(u16, &.{ 128, 128, 240, 34, 110 }, image.planes.cr.?.row(0));
}

test "4:2:0 locations filter before rounding with clamped image edges" {
    var data: [4 * 4 * 3]u8 = @splat(0);
    data[2] = 240; // blue, Cb excursion +120 before filtering
    for ([_]u16{ 173, 158, 196, 173, 151, 143 }, 0..) |expected, location| {
        const bytes = try h.encodePixels(a, .{ .pixels = &data, .width = 4, .height = 4 }, .{
            .chroma = .yuv420,
            .color = .{ .full_range = true, .matrix = 9, .chroma_location = @intCast(location) },
        });
        defer a.free(bytes);
        var f = try h.parse(a, bytes);
        defer f.deinit();
        var pic = try h.decodePlanes(a, &f, f.primary_id, 64);
        defer pic.deinit();
        try t.expectEqual(@as(u8, @intCast(location)), pic.source_color.chroma_location);
        try t.expectEqualSlices(u16, &.{ expected, 128 }, pic.planes.cb.?.row(0));
        try t.expectEqualSlices(u16, &.{ 128, 128 }, pic.planes.cb.?.row(1));
    }
}

test "4:2:2 filter crosses tile seams and odd dimensions preserve straight alpha" {
    var data: [11 * 3 * 4]u8 = @splat(0);
    data[7 * 4 + 2] = 255;
    for (0..33) |i| data[4 * i + 3] = @intCast(i);
    const input = h.Pixels{ .pixels = &data, .width = 11, .height = 3, .format = .rgba8 };
    for ([_]h.Chroma{ .yuv422, .yuv420 }) |mode| {
        for ([_]bool{ false, true }) |tiled| {
            const bytes = try h.encodePixels(a, input, .{ .chroma = mode, .tile_size = if (tiled) .{ .width = 8, .height = 2 } else null });
            defer a.free(bytes);
            var f = try h.parse(a, bytes);
            defer f.deinit();
            var pic = try h.decodePlanes(a, &f, f.primary_id, 128);
            defer pic.deinit();
            const cb = pic.planes.cb.?;
            try t.expectEqual(6, cb.width);
            if (mode == .yuv422) {
                try t.expectEqual(3, cb.height);
                try t.expectEqualSlices(u16, &.{ 128, 128, 128, 160, 160, 128 }, cb.row(0));
            } else {
                try t.expectEqual(2, cb.height);
                try t.expectEqualSlices(u16, &.{ 128, 128, 128, 160, 128, 128 }, cb.row(0));
            }
            var img = try h.decode(a, bytes, .{ .format = .rgba8 });
            defer img.deinit();
            try t.expectEqual(11, img.width);
            try t.expectEqual(3, img.height);
            for (0..33) |i| try t.expectEqual(data[4 * i + 3], img.pixels[4 * i + 3]);
        }
    }
}

test "16-bit little-endian input scales each component once to 8, 10 or 12 bits" {
    var buf: [16]u8 = undefined;
    for ([_]h.PixelFormat{ .rgb16le, .rgba16le }) |format| {
        for ([_]u16{ 0, 32768, 65535, 12345, 1, 0xabcd, 0x1234, 65535 }, 0..) |v, i|
            std.mem.writeInt(u16, buf[2 * i ..][0..2], v, .little);
        for ([_]?u32{ 8, 10, null }) |bits| {
            const bytes = try h.encodePixels(a, .{ .pixels = &buf, .width = 2, .height = 1, .format = format }, .{ .bit_depth = bits });
            defer a.free(bytes);
            var f = try h.parse(a, bytes);
            defer f.deinit();
            var pic = try h.decodePlanes(a, &f, f.primary_id, 64);
            defer pic.deinit();
            try t.expectEqual(bits orelse 12, pic.planes.y.depth);
            var img = try h.decode(a, bytes, .{ .format = format });
            defer img.deinit();
            const peak = (@as(u64, 1) << @intCast(bits orelse 12)) - 1;
            for (0..format.pixelSize()) |i| {
                const original = std.mem.readInt(u16, buf[2 * i ..][0..2], .little);
                const code = (original * peak + 32767) / 65535;
                const expanded = (code * 65535 + peak / 2) / peak;
                const got = std.mem.readInt(u16, img.pixels[2 * i ..][0..2], .little);
                try t.expectEqual(expanded, got);
            }
        }
    }
}

fn allocTest(allocator: std.mem.Allocator) !void {
    const input = h.Pixels{ .pixels = &.{ 255, 128, 64, 12 }, .width = 1, .height = 1, .format = .rgba8 };
    const bytes = try h.encodePixels(allocator, input, .{ .chroma = .yuv420 });
    allocator.free(bytes);
}

test "packed encoding rejects invalid views and incompatible color signalling" {
    var input = h.Pixels{ .pixels = &.{ 1, 2, 3 }, .width = 1, .height = 1 };
    try t.expectError(error.UnsupportedBitDepth, h.encodePixels(a, input, .{ .bit_depth = 16 }));
    try t.expectError(error.UnsupportedMatrix, h.encodePixels(a, input, .{ .chroma = .yuv422, .color = .{ .matrix = 0 } }));
    try t.expectError(error.UnsupportedMatrix, h.encodePixels(a, input, .{ .chroma = .yuv444, .color = .{ .matrix = 10 } }));
    try t.expectError(error.InvalidChromaLocation, h.encodePixels(a, input, .{ .chroma = .yuv420, .color = .{ .chroma_location = 6 } }));
    input.stride = 2;
    try t.expectError(error.InvalidStride, h.encodePixels(a, input, .{}));
    input.stride = std.math.maxInt(usize);
    input.height = 2;
    try t.expectError(error.InvalidBufferSize, h.encodePixels(a, input, .{}));
    input.width = 0;
    try t.expectError(error.InvalidDimensions, h.encodePixels(a, input, .{}));
    try t.checkAllAllocationFailures(a, allocTest, .{});
}

fn lossyGrid(allocator: std.mem.Allocator) !void {
    var pixels: [35 * 19 * 4]u8 = undefined;
    for (&pixels, 0..) |*v, i| v.* = @truncate(i * 79 + i / 11);
    var codes = [_]u16{ 0, 12, 247, 255 };
    const bytes = try h.encodePixels(allocator, .{ .width = 35, .height = 19, .pixels = &pixels, .format = .rgba8 }, .{
        .search = .full,
        .chroma = .yuv420,
        .tile_size = .{ .width = 16, .height = 16 },
        .compression = .{ .quality = 50 },
        .chroma_qp_offset = 2,
        .depth = .{ .plane = .{ .samples = &codes, .width = 2, .stride = 2, .height = 2, .depth = 8 } },
    });
    defer allocator.free(bytes);
    var file = try h.parse(a, bytes);
    defer file.deinit();
    const tile = file.item(file.primary().grid.?.tiles[0]).?;
    const config = try h.hevc.Config.parse(tile.property("hvcC").?.payload);
    var units = config.units();
    _ = try units.next();
    _ = try units.next();
    const pps = try (try units.next()).?.pps();
    try t.expectEqual(26, pps.initial_qp);
    try t.expectEqual(2, pps.cr_qp_offset);
    try t.expect(!pps.transquant_bypass);
    var img = try h.decode(a, bytes, .{ .format = .rgba8 });
    defer img.deinit();
    for (0..35 * 19) |i| try t.expectEqual(pixels[4 * i + 3], img.pixels[4 * i + 3]);
    const d = (try h.depthItem(&file, file.primary_id)).?;
    var depth = try h.decodePlanes(a, &file, d.id, 64);
    defer depth.deinit();
    for (0..2) |i| try t.expectEqualSlices(u16, codes[2 * i ..][0..2], depth.planes.y.row(i));
}

test "lossy grid keeps alpha and depth exact and frees prediction buffers on failure" {
    try t.checkAllAllocationFailures(a, lossyGrid, .{});
}

test "parallel RGBA grid matches serial output with whole CTUs of edge padding" {
    // The second 96-pixel tile has only two visible columns.
    var data: [98 * 8 * 4]u8 = undefined;
    for (&data, 0..) |*v, i| v.* = @truncate(79 * i + i / 9);
    var codes: [16 * 8]u16 = undefined;
    for (&codes, 0..) |*v, i| v.* = @intCast(i);
    const pixels = h.Pixels{ .width = 98, .height = 8, .format = .rgba8, .pixels = &data };
    var opts = h.PixelEncodeOptions{
        .search = .full,
        .threads = 1,
        .tile_size = .{ .width = 96, .height = 8 },
        .chroma = .yuv420,
        .compression = .{ .qp = 26 },
        .depth = .{ .plane = .{ .samples = &codes, .width = 16, .height = 8, .stride = 16, .depth = 8 } },
    };
    const serial = try h.encodePixels(a, pixels, opts);
    defer a.free(serial);
    opts.threads = 3;
    const parallel = try h.encodePixels(a, pixels, opts);
    defer a.free(parallel);
    try t.expectEqualSlices(u8, serial, parallel);
}

test "optional affinity preserves full-search RGBA grid, alpha, depth and caller mask" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .windows) return error.SkipZigTest;
    const affinity = @import("hevc/affinity.zig");
    const original = affinity.current() catch return error.SkipZigTest;
    affinity.bind(original) catch return error.SkipZigTest;
    defer affinity.bind(original) catch unreachable;
    var cpus: [4]u16 = undefined;
    var it = original.iterator(.{});
    const n = @min(original.count(), cpus.len);
    for (cpus[0..n]) |*cpu| cpu.* = @intCast(it.next().?);
    try checkAffinity(&.{
        .{ .placement = .shared, .cpus = cpus[0..1] },
        .{ .placement = .shared, .cpus = cpus[0..n] },
        .{ .cpus = cpus[0..n] },
    });
}

test "macOS affinity preserves full-search output and restores caller tag" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const affinity = @import("hevc/affinity.zig");
    try t.expectError(error.UnsupportedAffinity, affinity.Plan.init(.{ .cpus = &.{0} }));
    const cores = try @import("hevc/affinity_macos.zig").Topology.init();
    const parts: u16 = if (cores.physical >= 2) 2 else 1;
    try checkAffinity(&.{
        .{ .placement = .shared },
        .{ .placement = .shared, .partitions = parts, .partition = parts - 1 },
        .{ .partitions = parts },
    });
}

fn checkAffinity(settings: []const h.CpuAffinity) !void {
    const affinity = @import("hevc/affinity.zig");
    const mac = @import("hevc/affinity_macos.zig");
    const darwin = @import("builtin").os.tag == .macos;
    const original = if (darwin) try mac.currentTag() else try affinity.current();
    var data: [32 * 16 * 4]u8 = undefined;
    for (&data, 0..) |*v, i| v.* = @truncate(73 * i + i / 17);
    var codes: [16 * 16]u16 = undefined;
    for (&codes, 0..) |*v, i| v.* = @intCast(i);
    const pixels = h.Pixels{ .width = 32, .height = 16, .format = .rgba8, .pixels = &data };
    var opts = h.PixelEncodeOptions{
        .search = .full,
        .threads = 1,
        .tile_size = .{ .width = 16, .height = 16 },
        .chroma = .yuv420,
        .compression = .{ .qp = 26 },
        .depth = .{ .plane = .{ .samples = &codes, .width = 16, .height = 16, .stride = 16, .depth = 8 } },
    };
    const serial = try h.encodePixels(a, pixels, opts);
    defer a.free(serial);
    opts.threads = 7;
    for (settings) |setting| {
        opts.affinity = setting;
        const encoded = h.encodePixels(a, pixels, opts) catch |err| switch (err) {
            error.TopologyUnavailable => if (@import("builtin").os.tag == .linux) return error.SkipZigTest else return err,
            else => return err,
        };
        defer a.free(encoded);
        if (darwin)
            try t.expectEqual(original, try mac.currentTag())
        else
            try t.expect(original.eql(try affinity.current()));
        try t.expectEqualSlices(u8, serial, encoded);
    }
}
