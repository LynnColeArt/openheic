const std = @import("std");
const t = std.testing;
const h = @import("hevc.zig");

fn plane(buf: []u16, width: usize, height: usize, bits: u32) h.Plane {
    return .{ .samples = buf, .width = width, .height = height, .stride = width + 3, .depth = bits };
}

fn compare(src: h.Plane, dst: h.Plane) !void {
    try t.expectEqual(src.depth, dst.depth);
    try t.expectEqual(src.width, dst.width);
    try t.expectEqual(src.height, dst.height);
    for (0..src.height) |i| try t.expectEqualSlices(u16, src.row(i), dst.row(i));
}

fn roundTrip(pic: h.Picture, fmt: u32, full: bool) !void {
    const bytes = try h.encodeLossless(t.allocator, pic, .{ .full_range = full });
    defer t.allocator.free(bytes);
    var stream = h.AnnexB{ .rest = bytes };
    const v = try (try stream.next()).?.vps();
    const s = try (try stream.next()).?.sps();
    const p = try (try stream.next()).?.pps();
    const idr = (try stream.next()).?;
    try t.expect(try stream.next() == null);
    try t.expectEqual(20, @intFromEnum(idr.kind));
    try t.expectEqual(v.profile, s.profile);
    try t.expectEqual(fmt, s.chroma_format);
    try t.expectEqual(full, s.vui.?.full_range);
    try t.expect(!s.pcm and !s.sao and p.deblocking_disabled and p.transquant_bypass);
    const slice = try idr.intraSlice(&s, &p);
    const buf = try t.allocator.alloc(u16, try h.sampleCount(&s));
    defer t.allocator.free(buf);
    const decoded = (try h.decode(t.allocator, &s, &p, &slice, buf)).visible;
    try compare(pic.y, decoded.y);
    if (pic.cb) |cb| {
        try compare(cb, decoded.cb.?);
        try compare(pic.cr.?, decoded.cr.?);
    } else try t.expect(decoded.cb == null and decoded.cr == null);
}

test "lossless IDR round trips padded planes in all supported formats and depths" {
    var rand = std.Random.DefaultPrng.init(12345);
    for ([_]u32{ 8, 10, 12 }) |depth| for (0..4) |fmt| {
        const w: usize = if (fmt == 1 or fmt == 2) 38 else 37;
        const height: usize = if (fmt == 1) 34 else 35;
        const cw = if (fmt == 3) w else w / 2;
        const ch = if (fmt == 1) height / 2 else height;
        var data: [3][41 * 35]u16 = undefined;
        const pic = h.Picture{
            .y = plane(&data[0], w, height, depth),
            .cb = if (fmt == 0) null else plane(&data[1], cw, ch, depth),
            .cr = if (fmt == 0) null else plane(&data[2], cw, ch, depth),
        };
        const peak = (@as(u16, 1) << @intCast(depth)) - 1;
        for ([_]?h.Plane{ pic.y, pic.cb, pic.cr }) |maybe| {
            const p = maybe orelse continue;
            @memset(p.samples, 65535);
            for (0..p.height) |y| for (p.row(y), 0..) |*v, x| {
                v.* = switch (x / 8) {
                    0 => if (y % 2 == 0) peak else 0,
                    1 => if (x % 2 == 0) peak else 0,
                    2 => if (y == 17 and x == 18) 1 else 0,
                    3 => peak / 2 + 1,
                    else => rand.random().int(u16) & peak,
                };
            };
        }
        const before = data;
        try roundTrip(pic, @intCast(fmt), fmt != 1);
        try t.expectEqualDeep(before, data);
    };
}

test "lossless edges, zero residuals and deterministic output" {
    var data = [_]u16{128} ** (67 * 64);
    var pic = h.Picture{ .y = plane(&data, 1, 1, 8), .cb = null, .cr = null };
    try roundTrip(pic, 0, true);
    pic.y = plane(&data, 64, 64, 8);
    try roundTrip(pic, 0, true);
    const first = try h.encodeLossless(t.allocator, pic, .{});
    defer t.allocator.free(first);
    const second = try h.encodeLossless(t.allocator, pic, .{});
    defer t.allocator.free(second);
    try t.expectEqualSlices(u8, first, second);
    try t.expect(first.len < 256);
}

test "reject invalid geometry, missing chroma, mismatched depth and out-of-range samples" {
    var samples = [_]u16{0} ** 128;
    var pic = h.Picture{ .y = plane(&samples, 8, 8, 8), .cb = null, .cr = null };
    samples[0] = 256;
    try t.expectError(error.SampleOutOfRange, h.encodeLossless(t.allocator, pic, .{}));
    samples[0] = 0;
    pic.cb = plane(&samples, 4, 4, 8);
    try t.expectError(error.InvalidPlane, h.encodeLossless(t.allocator, pic, .{}));
    pic.cr = plane(&samples, 4, 4, 10);
    try t.expectError(error.UnsupportedBitDepth, h.encodeLossless(t.allocator, pic, .{}));
    pic.y.width = 7;
    try t.expectError(error.InvalidDimensions, h.encodeLossless(t.allocator, pic, .{}));
    pic.y.stride = std.math.maxInt(usize);
    try t.expectError(error.InvalidPlane, h.encodeLossless(t.allocator, pic, .{}));
    pic.y.height = 0;
    try t.expectError(error.InvalidDimensions, h.encodeLossless(t.allocator, pic, .{}));
}

fn encodeAlloc(a: std.mem.Allocator) !void {
    var data: [35 * 32]u16 = undefined;
    for (&data, 0..) |*v, i| v.* = @intCast((i * 197) % 4096);
    const bytes = try h.encodeLossless(a, .{ .y = plane(&data, 32, 32, 12), .cb = null, .cr = null }, .{});
    defer a.free(bytes);
}

test "lossless output ownership through allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, encodeAlloc, .{});
}

test "re-encode independently generated depth ramps at every supported precision" {
    const root = @import("root.zig");
    inline for (.{ "8", "10", "12" }) |bits| {
        var file = try root.parse(t.allocator, @embedFile("fixtures/nonlinear-" ++ bits ++ ".heic"));
        defer file.deinit();
        const item = (try root.depthItem(&file, file.primary_id)).?;
        var map = try root.decodePlanes(t.allocator, &file, item.id, 4096);
        defer map.deinit();
        try roundTrip(map.planes, 0, true);
    }
}
