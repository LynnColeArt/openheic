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

fn roundTrip(pic: h.Picture, fmt: u32, full: bool, search: h.Search) !void {
    const bytes = try h.encodeLossless(t.allocator, pic, .{ .full_range = full, .search = search });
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
        for ([_]h.Search{ .fast, .full }) |search| try roundTrip(pic, @intCast(fmt), fmt != 1, search);
        try t.expectEqualDeep(before, data);
    };
}

test "lossless edges, zero residuals and deterministic output" {
    var data = [_]u16{128} ** (67 * 64);
    var pic = h.Picture{ .y = plane(&data, 1, 1, 8), .cb = null, .cr = null };
    try roundTrip(pic, 0, true, .fast);
    pic.y = plane(&data, 64, 64, 8);
    try roundTrip(pic, 0, true, .fast);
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
        try roundTrip(map.planes, 0, true, .fast);
    }
}

const Measurement = struct { len: usize, error_squared: u64 };

fn measureLossy(pic: h.Picture, opts: h.EncodeOptions, qp: i32, offset: i32) !Measurement {
    const bytes = try h.encodeIntra(t.allocator, pic, opts);
    defer t.allocator.free(bytes);
    var stream = h.AnnexB{ .rest = bytes };
    _ = try stream.next();
    const s = try (try stream.next()).?.sps();
    const p = try (try stream.next()).?.pps();
    const sl = try (try stream.next()).?.intraSlice(&s, &p);
    try t.expect(!p.transquant_bypass and !p.deblocking_disabled);
    try t.expectEqual(qp, sl.independent.?.qp);
    try t.expectEqual(offset, p.cb_qp_offset);
    try t.expectEqual(offset, p.cr_qp_offset);
    const buf = try t.allocator.alloc(u16, try h.sampleCount(&s));
    defer t.allocator.free(buf);
    const decoded = (try h.decode(t.allocator, &s, &p, &sl, buf)).visible;
    var sse: u64 = 0;
    for ([_]?h.Plane{ pic.y, pic.cb, pic.cr }, [_]?h.Plane{ decoded.y, decoded.cb, decoded.cr }) |src, dst| {
        const input = src orelse continue;
        const output = dst.?;
        try t.expectEqual(input.width, output.width);
        try t.expectEqual(input.height, output.height);
        for (0..input.height) |y| for (input.row(y), output.row(y)) |a, b| {
            const diff = @as(i32, a) - b;
            sse += @intCast(diff * diff);
        };
    }
    return .{ .len = bytes.len, .error_squared = sse };
}

test "intra QP controls rate and distortion across depths, formats and CTU rows" {
    for ([_]u32{ 8, 10, 12 }) |depth| for (0..4) |fmt| {
        var data: [3][41 * 34]u16 = undefined;
        const cw: usize = if (fmt == 3) 38 else 19;
        const ch: usize = if (fmt == 1) 17 else 34;
        const pic = h.Picture{
            .y = plane(&data[0], 38, 34, depth),
            .cb = if (fmt != 0) plane(&data[1], cw, ch, depth) else null,
            .cr = if (fmt != 0) plane(&data[2], cw, ch, depth) else null,
        };
        for (&data, 0..) |*samples, k| for (samples, 0..) |*v, i| {
            const pattern = (i * 17 + i / 41 * 23 + k * 31 + i * i % 37) % 256;
            v.* = @as(u16, @intCast(pattern)) << @intCast(depth - 8);
        };
        const before = data;
        const offset: i8 = if (fmt == 0) 0 else -3;
        const fine = try measureLossy(pic, .{ .compression = .{ .quality = 75 }, .chroma_qp_offset = offset }, 13, offset);
        const coarse = try measureLossy(pic, .{ .compression = .{ .qp = 39 }, .chroma_qp_offset = offset }, 39, offset);
        try t.expect(fine.len > coarse.len);
        try t.expect(fine.error_squared > 0 and fine.error_squared < coarse.error_squared);
        // Detect prediction drift, especially across the rolling row buffer.
        const scale = @as(u64, 1) << @intCast(depth - 8);
        try t.expect(fine.error_squared < 9 * scale * scale * (38 * 34 + if (fmt == 0) 0 else 2 * cw * ch));
        try t.expectEqualDeep(before, data);
    };
}

test "quality endpoints, explicit QP, chroma saturation and invalid controls" {
    var buf: [11 * 8]u16 = @splat(600);
    const p = plane(&buf, 8, 8, 12);
    const pic = h.Picture{ .y = p, .cb = p, .cr = p };
    _ = try measureLossy(pic, .{ .compression = .{ .quality = 0 }, .chroma_qp_offset = 12 }, 49, 0);
    _ = try measureLossy(pic, .{ .compression = .{ .qp = 51 }, .chroma_qp_offset = 3 }, 51, 0);
    _ = try measureLossy(pic, .{ .compression = .{ .quality = 100 }, .chroma_qp_offset = 12 }, 0, 12);
    const quality = try h.encodeIntra(t.allocator, pic, .{ .compression = .{ .quality = 50 } });
    defer t.allocator.free(quality);
    const qp = try h.encodeIntra(t.allocator, pic, .{ .compression = .{ .qp = 26 } });
    defer t.allocator.free(qp);
    try t.expectEqualSlices(u8, quality, qp);
    try t.expectError(error.InvalidQp, h.encodeIntra(t.allocator, pic, .{ .compression = .{ .qp = 52 } }));
    try t.expectError(error.InvalidQuality, h.encodeIntra(t.allocator, pic, .{ .compression = .{ .quality = 101 } }));
    try t.expectError(error.InvalidChromaQpOffset, h.encodeIntra(t.allocator, pic, .{ .compression = .{ .qp = 26 }, .chroma_qp_offset = -13 }));
    try t.expectError(error.InvalidChromaQpOffset, h.encodeIntra(t.allocator, pic, .{ .chroma_qp_offset = 1 }));
    try t.expectError(error.InvalidCompression, h.encodeLossless(t.allocator, pic, .{ .compression = .{ .qp = 0 } }));
}

test "full search mixes CU sizes and directional modes without losing samples" {
    // A flat corner, diagonal stripes and alternating horizontal and
    // vertical texture favor different partitions and predictors.
    var data: [67 * 48]u16 = undefined;
    const y = plane(&data, 64, 48, 8);
    for (0..48) |j| for (y.row(j), 0..) |*v, i| {
        v.* = if (i < 16 and j < 16) 128 else if (i < 32) @intCast(((i + j) % 7) * 39) else if (((i / 8 + j / 8) & 1) == 0) @intCast((i % 4) * 80) else @intCast((j % 4) * 80);
    };
    const pic = h.Picture{ .y = y, .cb = null, .cr = null };
    const bytes = try h.encodeLossless(t.allocator, pic, .{ .search = .full });
    defer t.allocator.free(bytes);
    const fast = try h.encodeLossless(t.allocator, pic, .{ .search = .fast });
    defer t.allocator.free(fast);
    try t.expect(bytes.len < fast.len);
    var stream = h.AnnexB{ .rest = bytes };
    _ = try stream.next();
    const s = try (try stream.next()).?.sps();
    const p = try (try stream.next()).?.pps();
    const sl = try (try stream.next()).?.intraSlice(&s, &p);
    var walk = try h.intra.Traversal.init(&s, &p, &sl);
    var ctu: h.intra.Ctu = undefined;
    var whole = false;
    var split = false;
    var angular = false;
    while (try walk.next(&ctu)) {
        for (ctu.units[0..ctu.unit_count]) |cu| {
            whole = whole or cu.size > 8;
            split = split or cu.size == 8;
            const m = cu.luma[0];
            angular = angular or (m >= 2 and m != 10 and m != 26);
        }
    }
    try t.expect(whole and split and angular);
    var output: [64 * 48]u16 = undefined;
    const decoded = try h.decode(t.allocator, &s, &p, &sl, &output);
    try compare(y, decoded.visible.y);
}

test "full search is deterministic and improves rate-distortion on diagonal texture" {
    var data: [51 * 34]u16 = undefined;
    const y = plane(&data, 48, 34, 10);
    for (0..y.height) |j| for (y.row(j), 0..) |*v, i| {
        v.* = @intCast(((i + j) % 13) * 78);
    };
    const pic = h.Picture{ .y = y, .cb = null, .cr = null };
    const fast = try measureLossy(pic, .{ .compression = .{ .qp = 26 }, .search = .fast }, 26, 0);
    const opts = h.EncodeOptions{ .compression = .{ .qp = 26 }, .search = .full };
    const full = try measureLossy(pic, opts, 26, 0);
    try t.expect(full.len < fast.len);
    // Measure the actual bit count and decoded distortion. A rate saving
    // can outweigh a small increase in SSE. QP 26 at 10 bits gives λ ≈ 232.
    const price = 232 * 8;
    try t.expect(full.error_squared + price * full.len < fast.error_squared + price * fast.len);
    try t.expect(full.error_squared * 10 < fast.error_squared * 11);
    var serial = opts;
    serial.threads = 1;
    const one = try h.encodeIntra(t.allocator, pic, serial);
    defer t.allocator.free(one);
    const two = try h.encodeIntra(t.allocator, pic, opts);
    defer t.allocator.free(two);
    try t.expectEqualSlices(u8, one, two);
}

test "full search signals nonzero coefficients at every transform size and mixed depths within a CU" {
    var data: [99 * 64]u16 = undefined;
    const y = plane(&data, 96, 64, 8);
    for (0..64) |j| for (y.row(j), 0..) |*v, i| {
        v.* = @intCast(if (i < 32) 64 + i + j else if (i < 64) (i * 17 + j * 11) % 256 else (i * j + j * j) % 256);
    };
    const pic = h.Picture{ .y = y, .cb = null, .cr = null };
    const bytes = try h.encodeIntra(t.allocator, pic, .{ .search = .full, .compression = .{ .qp = 26 } });
    defer t.allocator.free(bytes);
    var stream = h.AnnexB{ .rest = bytes };
    _ = try stream.next();
    const s = try (try stream.next()).?.sps();
    const p = try (try stream.next()).?.pps();
    const sl = try (try stream.next()).?.intraSlice(&s, &p);
    var walk = try h.intra.Traversal.init(&s, &p, &sl);
    var ctu: h.intra.Ctu = undefined;
    var sizes: u32 = 0;
    var mixed = false;
    while (try walk.next(&ctu)) {
        var units: [16]u32 = @splat(0);
        for (ctu.blocks[0..ctu.block_count]) |b| {
            sizes |= b.size;
            units[b.unit_index] |= b.size;
            mixed = mixed or @popCount(units[b.unit_index]) > 1;
        }
    }
    try t.expectEqual(4 | 8 | 16 | 32, sizes);
    try t.expect(mixed);
}

test "joint search is bit-exact across thread counts and CTU window shifts" {
    // Four CTU columns exercise both ends of the worker's moving window.
    // Use strided 4:2:2 planes, including repeated samples and a partial CTU.
    var data: [3][103 * 10]u16 = undefined;
    const pic = h.Picture{
        .y = plane(&data[0], 100, 10, 10),
        .cb = plane(&data[1], 50, 10, 10),
        .cr = plane(&data[2], 50, 10, 10),
    };
    for (&data, 0..) |*samples, k| for (samples, 0..) |*v, i| {
        v.* = if (i % 103 < 16) 512 else @intCast((i * i + 53 * i + 79 * k) % 1024);
    };
    for ([_]h.Compression{ .lossless, .{ .qp = 27 } }) |compression| {
        var options = h.EncodeOptions{ .search = .full, .threads = 1, .compression = compression };
        const serial = try h.encodeIntra(t.allocator, pic, options);
        defer t.allocator.free(serial);
        for ([_]u8{ 2, 4, 0 }) |count| {
            options.threads = count;
            const parallel = try h.encodeIntra(t.allocator, pic, options);
            defer t.allocator.free(parallel);
            try t.expectEqualSlices(u8, serial, parallel);
        }
    }
}

fn workerAllocations(a: std.mem.Allocator) !void {
    // Use a complete 16x16 CU so monochrome search starts the pool.
    var data: [19 * 16]u16 = @splat(128);
    const pic = h.Picture{ .y = plane(&data, 16, 16, 8), .cb = null, .cr = null };
    const bytes = try h.encodeLossless(a, pic, .{ .search = .full, .threads = 3 });
    defer a.free(bytes);
}

test "joint search joins workers on partial startup and output allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, workerAllocations, .{});
}

fn affinityAllocations(a: std.mem.Allocator, ids: []const u16) !void {
    const affinity = @import("hevc/affinity.zig");
    const before = try affinity.current();
    var data: [19 * 16]u16 = @splat(128);
    const pic = h.Picture{ .y = plane(&data, 16, 16, 8), .cb = null, .cr = null };
    const result = h.encodeLossless(a, pic, .{ .search = .full, .threads = 2, .affinity = .{ .cpus = ids, .placement = .shared } });
    try t.expect(before.eql(try affinity.current()));
    a.free(try result);
}

test "affinity is restored after allocation failure during pool startup and coding" {
    const affinity = @import("hevc/affinity.zig");
    const original = affinity.current() catch return error.SkipZigTest;
    affinity.bind(original) catch return error.SkipZigTest;
    defer affinity.bind(original) catch unreachable;
    var it = original.iterator(.{});
    const ids = [_]u16{ @intCast(it.next().?), @intCast(it.next() orelse return error.SkipZigTest) };
    try t.checkAllAllocationFailures(t.allocator, affinityAllocations, .{@as([]const u16, &ids)});
}
