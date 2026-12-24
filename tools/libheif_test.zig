//! Optional integration test. Keep libheif out of the library and offline tests.
const std = @import("std");
const heic = @import("openheic");
const c = @cImport({
    @cInclude("libheif/heif.h");
});
const t = std.testing;

fn check(result: c.heif_error) !void {
    if (result.code != c.heif_error_Ok) {
        std.debug.print("libheif: {s}\n", .{result.message});
        return error.Libheif;
    }
}

fn compare(img: *const c.heif_image, channel: c.heif_channel, expected: heic.hevc.Plane) !void {
    try t.expectEqual(@as(c_int, @intCast(expected.width)), c.heif_image_get_width(img, channel));
    try t.expectEqual(@as(c_int, @intCast(expected.height)), c.heif_image_get_height(img, channel));
    try t.expectEqual(@as(c_int, @intCast(expected.depth)), c.heif_image_get_bits_per_pixel_range(img, channel));
    var stride: usize = 0;
    const data = c.heif_image_get_plane_readonly2(img, channel, &stride) orelse return error.MissingPlane;
    const size: usize = if (expected.depth == 8) 1 else 2;
    try t.expect(stride >= expected.width * size);
    for (0..expected.height) |y| {
        const row = data + y * stride;
        for (expected.row(y), 0..) |v, x| {
            const got: u16 = if (size == 1) row[x] else std.mem.bytesToValue(u16, row[x * 2 ..][0..2]);
            if (got != v) {
                std.debug.print("libheif {s}, channel {d} at ({d}, {d})\n", .{ c.heif_get_version(), channel, x, y });
                return t.expectEqual(v, got);
            }
        }
    }
}

fn roundTrip(bits: u32, full: bool, tiled: bool, compression: heic.Compression) !void {
    // Deliberately include YCbCr combinations outside the RGB gamut.
    // Even a visually plausible RGB intermediate will lose these samples.
    const w = 130;
    const h = 98;
    const n = w * h;
    var samples: [n * 3 / 2]u16 = undefined;
    const peak = (@as(u16, 1) << @intCast(bits)) - 1;
    for (&samples, 0..) |*v, i| v.* = @as(u16, @truncate(i * 197 + 23)) & peak;
    const y = heic.hevc.Plane{ .samples = samples[0..n], .width = w, .height = h, .stride = w, .depth = bits };
    const cb = heic.hevc.Plane{ .samples = samples[n..][0 .. n / 4], .width = w / 2, .height = h / 2, .stride = w / 2, .depth = bits };
    var cr = cb;
    cr.samples = samples[n + n / 4 ..];
    var mask: [n]u16 = undefined;
    for (&mask, y.samples) |*v, luma| v.* = peak - luma;
    var alpha = y;
    alpha.samples = &mask;
    const tile: ?heic.TileSize = if (tiled) .{ .width = 64, .height = 64 } else null;
    const bytes = try heic.encode(t.allocator, .{ .y = y, .cb = cb, .cr = cr }, .{
        .search = if (tiled) .full else .fast,
        .compression = compression,
        .tile_size = tile,
        .alpha = alpha,
        .color = .{ .full_range = full, .primaries = 1, .transfer = 1, .matrix = if (full) 6 else 1 },
        .depth = .{ .plane = y, .tile_size = tile, .representation = try heic.depth.Representation.initNonlinear(0.5, 2, &.{ 21, 5 }) },
    });
    defer t.allocator.free(bytes);
    const ctx = c.heif_context_alloc() orelse return error.OutOfMemory;
    defer c.heif_context_free(ctx);
    try check(c.heif_context_read_from_memory_without_copy(ctx, bytes.ptr, bytes.len, null));
    var handle: ?*c.heif_image_handle = null;
    try check(c.heif_context_get_primary_image_handle(ctx, &handle));
    defer c.heif_image_handle_release(handle);
    const opts = c.heif_decoding_options_alloc() orelse return error.OutOfMemory;
    defer c.heif_decoding_options_free(opts);
    if (opts.*.version < 10) return error.LibheifMissingNclxPassthrough;
    opts.*.output_image_nclx_profile_passthrough = 1;
    var img: ?*c.heif_image = null;
    try check(c.heif_decode_image(handle, &img, c.heif_colorspace_YCbCr, c.heif_chroma_420, opts));
    defer c.heif_image_release(img);
    // Compare lossy output to the independent native reconstruction.
    // Always check both auxiliary planes against their original samples.
    var file = try heic.parse(t.allocator, bytes);
    defer file.deinit();
    var decoded = try heic.decodePlanes(t.allocator, &file, file.primary_id, 20000);
    defer decoded.deinit();
    const expected = if (compression == .lossless) heic.hevc.Picture{ .y = y, .cb = cb, .cr = cr } else decoded.planes;
    try compare(img.?, c.heif_channel_Y, expected.y);
    try compare(img.?, c.heif_channel_Cb, expected.cb.?);
    try compare(img.?, c.heif_channel_Cr, expected.cr.?);

    try t.expect(c.heif_image_handle_has_alpha_channel(handle) != 0);
    try compare(img.?, c.heif_channel_Alpha, alpha);

    var id: c.heif_item_id = undefined;
    try t.expectEqual(1, c.heif_image_handle_get_list_of_depth_image_IDs(handle, &id, 1));
    var depth: ?*c.heif_image_handle = null;
    try check(c.heif_image_handle_get_depth_image_handle(handle, id, &depth));
    defer c.heif_image_handle_release(depth);
    var map: ?*c.heif_image = null;
    try check(c.heif_decode_image(depth, &map, c.heif_colorspace_monochrome, c.heif_chroma_monochrome, opts));
    defer c.heif_image_release(map);
    try compare(map.?, c.heif_channel_Y, y);
}

test "libheif preserves YCbCr, alpha and nonlinear depth with and without grids" {
    try check(c.heif_init(null));
    defer c.heif_deinit();
    for ([_]u32{ 8, 10, 12 }) |bits| {
        for ([_]bool{ false, true }) |tiled| {
            try roundTrip(bits, true, tiled, .lossless);
            try roundTrip(bits, false, tiled, .lossless);
            try roundTrip(bits, true, tiled, .{ .qp = 32 });
        }
    }
}

test "libheif reads packed RGBA and odd-size chroma grids" {
    try check(c.heif_init(null));
    defer c.heif_deinit();
    const w = 131;
    const h = 99;
    var pixels: [w * h * 4]u8 = undefined;
    for (&pixels, 0..) |*v, i| v.* = @truncate(i * 17 + i / 23);
    const opts = c.heif_decoding_options_alloc() orelse return error.OutOfMemory;
    defer c.heif_decoding_options_free(opts);
    if (opts.*.version < 10) return error.LibheifMissingNclxPassthrough;
    opts.*.output_image_nclx_profile_passthrough = 1;
    for ([_]heic.Chroma{ .rgb, .yuv444, .yuv422, .yuv420 }) |chroma| {
        for ([_]bool{ false, true }) |tiled| {
            const bytes = try heic.encodePixels(t.allocator, .{ .width = w, .height = h, .pixels = &pixels, .format = .rgba8 }, .{ .search = if (tiled) .full else .fast, .chroma = chroma, .tile_size = if (tiled) .{ .width = 64, .height = 64 } else null });
            defer t.allocator.free(bytes);
            const ctx = c.heif_context_alloc() orelse return error.OutOfMemory;
            defer c.heif_context_free(ctx);
            try check(c.heif_context_read_from_memory_without_copy(ctx, bytes.ptr, bytes.len, null));
            var handle: ?*c.heif_image_handle = null;
            try check(c.heif_context_get_primary_image_handle(ctx, &handle));
            defer c.heif_image_handle_release(handle);
            var img: ?*c.heif_image = null;
            defer if (img) |p| c.heif_image_release(p);
            if (chroma == .rgb) {
                try check(c.heif_decode_image(handle, &img, c.heif_colorspace_RGB, c.heif_chroma_interleaved_RGBA, opts));
                var stride: usize = 0;
                const data = c.heif_image_get_plane_readonly2(img, c.heif_channel_interleaved, &stride) orelse return error.MissingPlane;
                try t.expectEqual(w, c.heif_image_get_width(img, c.heif_channel_interleaved));
                try t.expectEqual(h, c.heif_image_get_height(img, c.heif_channel_interleaved));
                try t.expect(stride >= 4 * w);
                for (0..h) |j| try t.expectEqualSlices(u8, pixels[j * w * 4 ..][0 .. w * 4], data[j * stride ..][0 .. w * 4]);
            } else {
                const fmt: c.heif_chroma = switch (chroma) {
                    .yuv444 => c.heif_chroma_444,
                    .yuv422 => c.heif_chroma_422,
                    .yuv420 => c.heif_chroma_420,
                    else => unreachable,
                };
                try check(c.heif_decode_image(handle, &img, c.heif_colorspace_YCbCr, fmt, opts));
                var file = try heic.parse(t.allocator, bytes);
                defer file.deinit();
                var native = try heic.decodePlanes(t.allocator, &file, file.primary_id, 20000);
                defer native.deinit();
                try compare(img.?, c.heif_channel_Y, native.planes.y);
                try compare(img.?, c.heif_channel_Cb, native.planes.cb.?);
                try compare(img.?, c.heif_channel_Cr, native.planes.cr.?);
                const mask = (try heic.alphaItem(&file, file.primary_id)).?;
                var alpha = try heic.decodePlanes(t.allocator, &file, mask.id, 20000);
                defer alpha.deinit();
                try compare(img.?, c.heif_channel_Alpha, alpha.planes.y);
            }
        }
    }
}
