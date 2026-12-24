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

fn roundTrip(bits: u32, full: bool) !void {
    // Deliberately include YCbCr combinations outside the RGB gamut.
    // Even a visually plausible RGB intermediate will lose these samples.
    var samples: [384]u16 = undefined;
    const peak = (@as(u16, 1) << @intCast(bits)) - 1;
    for (&samples, 0..) |*v, i| v.* = @as(u16, @truncate(i * 197 + 23)) & peak;
    const y = heic.hevc.Plane{ .samples = samples[0..256], .width = 16, .height = 16, .stride = 16, .depth = bits };
    const cb = heic.hevc.Plane{ .samples = samples[256..320], .width = 8, .height = 8, .stride = 8, .depth = bits };
    var cr = cb;
    cr.samples = samples[320..];
    const bytes = try heic.encode(t.allocator, .{ .y = y, .cb = cb, .cr = cr }, .{
        .color = .{ .full_range = full, .primaries = 1, .transfer = 1, .matrix = if (full) 6 else 1 },
        .depth = .{ .plane = y, .representation = try heic.depth.Representation.initNonlinear(0.5, 2, &.{ 21, 5 }) },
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
    try compare(img.?, c.heif_channel_Y, y);
    try compare(img.?, c.heif_channel_Cb, cb);
    try compare(img.?, c.heif_channel_Cr, cr);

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

test "libheif preserves native YCbCr and nonlinear depth codes" {
    try check(c.heif_init(null));
    defer c.heif_deinit();
    for ([_]u32{ 8, 10, 12 }) |bits| {
        try roundTrip(bits, true);
        try roundTrip(bits, false);
    }
}
