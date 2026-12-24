const std = @import("std");
const t = std.testing;
const h = @import("root.zig");
const depth = h.depth;
const grid = @embedFile("fixtures/grid.heic");
const xmp = @import("depth_xmp.zig");
const sei = @import("depth_sei.zig");

test "linked fragmented XMP and HEVC representation agree on absolute disparity" {
    var f = try h.parse(t.allocator, grid);
    defer f.deinit();
    const item = (try h.depthItem(&f, f.primary_id)).?;
    try t.expectError(error.NotDepthItem, depth.calibration(t.allocator, &f, 7));
    try t.expectError(error.OutOfMemory, depth.calibration(t.failing_allocator, &f, item.id));
    const c = try depth.calibration(t.allocator, &f, item.id);
    const a = c.apple.?;
    try t.expectEqual(.absolute, a.accuracy.?);
    try t.expectEqual(30, a.intrinsic.?[4]);
    try t.expectEqual(32, a.reference_width.?);
    try t.expectEqual(.disparity, c.representation.?.kind);
    try t.expectEqual(a.float_min, c.representation.?.d_min);
    try t.expectEqual(a.float_max, c.representation.?.d_max);
    try t.expectEqual(0, c.representation.?.reference_view.?);
    var map = try h.decodePlanes(t.allocator, &f, item.id, 256);
    defer map.deinit();
    const y = map.planes.y;
    const converter = try c.converter(y.depth, .automatic);
    var z: [256]f64 = undefined;
    try t.expectError(error.InvalidBufferSize, converter.writeMeters(y, z[1..]));
    try converter.writeMeters(y, &z);
    for (z, 0..) |v, i| try t.expectApproxEqAbs(170.0 / (85.0 + @as(f64, @floatFromInt(i))), v, 1e-14);
    try t.expectEqual(2, z[0]);
    try t.expectEqual(1, z[85]);
    try t.expectEqual(0.5, z[255]);
}

test "relative Apple accuracy blocks metric conversion even with a disparity SEI" {
    var bytes = grid.*;
    const i = std.mem.indexOf(u8, grid, "absolute").?;
    @memcpy(bytes[i..][0..8], "relative");
    var file = try h.parse(t.allocator, &bytes);
    defer file.deinit();
    const c = try depth.calibration(t.allocator, &file, 6);
    try t.expectEqual(1, try c.apple.?.value(85));
    try t.expectError(error.RelativeDepth, c.converter(8, .automatic));
    try t.expectError(error.RelativeDepth, c.converter(8, .{ .stereo = .{ .focal_px = 50, .baseline_m = 0.02 } }));
}

test "only metadata describing the requested depth item supplies accuracy" {
    var bytes = grid.*;
    bytes[std.mem.indexOf(u8, grid, "cdsc").? + 9] = 1;
    var f = try h.parse(t.allocator, &bytes);
    defer f.deinit();
    const c = try depth.calibration(t.allocator, &f, 6);
    try t.expect(c.apple == null);
    try t.expectError(error.MissingCalibration, c.converter(8, .automatic));
    const cv = try c.converter(8, .{ .stereo = .{ .focal_px = 100, .baseline_m = 0.01, .offset_px = 0.5 } });
    try t.expect(cv.meters(0) == null);
    try t.expectEqual(2, cv.meters(85).?);
    try t.expectError(error.InvalidCalibration, c.converter(8, .{ .stereo = .{ .focal_px = 100, .baseline_m = -0.01 } }));
}

test "linear Z and inverse Z use explicit physical units and far-first code order" {
    var c = depth.Calibration{ .representation = .{ .kind = .linear_z, .z_near = 100, .z_far = 400 } };
    try t.expectError(error.MissingCalibration, c.converter(10, .automatic));
    const linear = try c.converter(10, .{ .meters_per_z = 0.01 });
    try t.expectEqual(4, linear.meters(0).?);
    try t.expectEqual(3, linear.meters(341).?);
    try t.expectEqual(1, linear.meters(1023).?);
    c.representation.?.kind = .inverse_z;
    const inverse = try c.converter(10, .{ .meters_per_z = 0.01 });
    try t.expectEqual(2, inverse.meters(341).?);
    try t.expect(inverse.meters(1024) == null);
}

test "absolute depth uses native meters and preserves invalids across padded rows" {
    var c = depth.Calibration{ .apple = .{ .kind = .depth, .accuracy = .absolute, .int_min = 1, .int_max = 201, .float_min = 0, .float_max = 4 } };
    const cv = try c.converter(8, .automatic);
    var codes = [_]u16{ 0, 1, 99, 101, 201 };
    var out: [4]f64 = undefined;
    try cv.writeMeters(.{ .width = 2, .height = 2, .stride = 3, .samples = &codes, .depth = 8 }, &out);
    try t.expect(std.math.isNan(out[0]) and std.math.isNan(out[1]));
    try t.expectEqualSlices(f64, &.{ 2, 4 }, out[2..]);
    c.apple.?.accuracy = null;
    try t.expectError(error.MissingCalibration, c.converter(8, .automatic));
    c.apple.?.accuracy = .absolute;
    c.apple.?.int_max = 1;
    try t.expectError(error.InvalidCalibration, c.converter(8, .automatic));
}

test "XMP rejects unsafe markup, ambiguous fields, nonfinite numbers and broken nesting" {
    const start = "<x xmlns:p='http://ns.apple.com/pixeldatainfo/1.0/'>";
    const v = "<p:FloatMinValue>1.5</p:FloatMinValue>";
    try t.expectError(error.InvalidXmp, xmp.parse("<!DOCTYPE x><x/>"));
    try t.expectError(error.InvalidXmp, xmp.parse(start ++ v ++ "</y>"));
    try t.expectError(error.AmbiguousCalibration, xmp.parse(start ++ v ++ v ++ "</x>"));
    try t.expectError(error.InvalidCalibration, xmp.parse(start ++ "<p:IntMinValue>NaN</p:IntMinValue></x>"));
    try t.expectError(error.InvalidCalibration, xmp.parse(start ++ "<p:FloatMinValue>Inf</p:FloatMinValue></x>"));
    try t.expect(try xmp.parse("<x xmlns:p='urn:other'>" ++ v ++ "</x>") == null);
}

test "HEVC variable precision disparity and truncated subtype" {
    const bytes = "\x00\x00\x00\x11\x00\x00\x00\x0d\x4e\x01\xb1\x09\x35\x1f\x7b\xfc\x01\x0b\xc6\x20\x20";
    const r = (try sei.parse(bytes)).?;
    try t.expectEqual(1.498046875, r.d_min.?);
    try t.expectEqual(4.3828125, r.d_max.?);
    for (1..bytes.len) |i| try t.expectError(error.Truncated, sei.parse(bytes[0..i]));
}

// Type 3, view 0, disparity 0.5..2, two interior deviations (21, 5).
const nonlinear = "\x00\x00\x00\x10\x00\x00\x00\x0c\x4e\x01\xb1\x07\x32\x47\x80\x20\x01\x05\x8d\x80";

test "nonlinear SEI maps to uniform disparity before stereo and normalized depth conversion" {
    const r = (try sei.parse(nonlinear)).?;
    try t.expectEqual(.nonlinear, r.kind);
    try t.expectEqualSlices(u16, &.{ 21, 5 }, r.model[0..r.model_len]);
    const curve = try r.linearizer(8);
    // Knots (0,0), (64,106), (165,175), (255,255).
    try t.expectEqual(0, curve.code(0).?);
    try t.expectEqual(27, curve.code(16).?);
    try t.expectEqual(106, curve.code(64).?);
    try t.expectEqual(175, curve.code(165).?);
    try t.expectEqual(255, curve.code(255).?);
    try t.expect(curve.disparity(256) == null);
    var cal = depth.Calibration{ .representation = r };
    try t.expectError(error.MissingCalibration, cal.converter(8, .automatic));
    const stereo = try cal.converter(8, .{ .stereo = .{ .focal_px = 100, .baseline_m = 0.02, .offset_px = 0.5 } });
    try t.expect(stereo.meters(0) == null);
    try t.expectApproxEqAbs(340.0 / 106.0, stereo.meters(64).?, 1e-14);
    cal.apple = .{ .kind = .disparity, .accuracy = .absolute, .int_min = 0, .int_max = 255, .float_min = 0.5, .float_max = 2 };
    const cv = try cal.converter(8, .automatic);
    var codes: [256]u16 = undefined;
    for (&codes, 0..) |*v, i| v.* = @intCast(i);
    var z: [256]f64 = undefined;
    try cv.writeMeters(.{ .width = 16, .height = 16, .stride = 16, .samples = &codes, .depth = 8 }, &z);
    for (codes, z) |code, meters| {
        const x: f64 = @floatFromInt(code);
        const linear = @round(if (x <= 64) 106 * x / 64 else if (x <= 165) 106 + 69 * (x - 64) / 101 else 175 + 80 * (x - 165) / 90);
        const d = 0.5 + linear / 170;
        try t.expectApproxEqAbs(d, curve.disparity(code).?, 1e-14);
        try t.expectApproxEqAbs(1 / d, meters, 1e-14);
    }
    cal.apple.?.accuracy = .relative;
    try t.expectError(error.RelativeDepth, cal.converter(8, .automatic));
}

// Independent forward fill of the table in H.274 §8.22.2, equation 55.
fn compareTable(bits: u32, dev: []const u16) !void {
    var rep = depth.Representation{ .kind = .nonlinear, .model_len = @intCast(dev.len) };
    @memcpy(rep.model[0..dev.len], dev);
    const curve = try rep.linearizer(bits);
    var table: [65536]u16 = undefined;
    const peak: i64 = (@as(i64, 1) << @intCast(bits)) - 1;
    const segments: i64 = @intCast(dev.len + 1);
    for (0..dev.len + 1) |k| {
        const i: i64 = @intCast(k);
        const a = @divFloor(i * peak, segments);
        const b = @divFloor((i + 1) * peak, segments);
        const u: i64 = if (k == 0) 0 else dev[k - 1];
        const v: i64 = if (k == dev.len) 0 else dev[k];
        const left = a - u;
        const right = b - v;
        var x: i64 = @max(left, 0);
        while (x <= right) : (x += 1) {
            const sum = (a + u) * (right - x) + (b + v) * (x - left);
            const y = @round(@as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(right - left)));
            table[@intCast(x)] = @intFromFloat(@min(y, @as(f64, @floatFromInt(peak))));
        }
    }
    for (table[0..@intCast(peak + 1)], 0..) |expected, x| try t.expectEqual(expected, curve.code(@intCast(x)).?);
}

test "compact nonlinear curve matches a forward LUT including overlap, clipping and 64 segments" {
    try compareTable(8, &.{0});
    try compareTable(8, &.{ 3, 140, 20, 40 });
    try compareTable(10, &.{ 65535, 5, 300 });
    try compareTable(12, &.{ 101, 14, 890, 65, 7 });
    try compareTable(16, &(@as([63]u16, @splat(777))));
    try compareTable(16, &.{65535});
}

test "nonlinear metadata requires valid interior nodes" {
    var rep = depth.Representation{ .kind = .nonlinear };
    try t.expectError(error.InvalidCalibration, rep.linearizer(8));
    rep.model_len = 1;
    rep.model[0] = 127;
    try t.expectError(error.InvalidCalibration, rep.linearizer(8));
    try t.expectError(error.InvalidBitDepth, rep.linearizer(17));
    var malformed = nonlinear.*;
    malformed[18] = 0;
    try t.expectError(error.Truncated, sei.parse(&malformed));
}

test "HTM and Nokia HEIF type 3 files recover every native and linearized sample" {
    inline for (.{ 8, 10, 12 }) |bits| {
        const stem = std.fmt.comptimePrint("fixtures/nonlinear-{d}", .{bits});
        const expected = @embedFile(stem ++ ".lut");
        const count = 1 << bits;
        const width = 1 << (bits / 2);
        var file = try h.parse(t.allocator, @embedFile(stem ++ ".heic"));
        defer file.deinit();
        const item = (try h.depthItem(&file, file.primary_id)).?;
        try t.expect(item.hidden);
        const cal = try depth.calibration(t.allocator, &file, item.id);
        const rep = cal.representation.?;
        try t.expectEqual(.nonlinear, rep.kind);
        try t.expectEqual(0, rep.reference_view.?);
        try t.expectEqual(0.5, rep.d_min.?);
        try t.expectEqual(2, rep.d_max.?);
        try t.expectEqual(switch (bits) {
            8 => 2,
            10 => 3,
            12 => 63,
            else => unreachable,
        }, rep.model_len);
        var map = try h.decodePlanes(t.allocator, &file, item.id, count);
        defer map.deinit();
        const y = map.planes.y;
        try t.expectEqual(bits, y.depth);
        try t.expectEqual(width, y.width);
        try t.expectEqual(width, y.height);
        try t.expectEqual(count * 2, expected.len);
        const curve = try rep.linearizer(y.depth);
        try t.expectError(error.MissingCalibration, cal.converter(y.depth, .automatic));
        const stereo = try cal.converter(y.depth, .{ .stereo = .{ .focal_px = 100, .baseline_m = 0.01 } });
        var primary = try h.decodePlanes(t.allocator, &file, file.primary_id, count);
        defer primary.deinit();
        for (0..count) |i| {
            const code = y.row(i / width)[i % width];
            try t.expectEqual(i, code);
            const linear = std.mem.readInt(u16, expected[2 * i ..][0..2], .little);
            try t.expectEqual(linear, curve.code(code).?);
            const fraction = @as(f64, @floatFromInt(linear)) / (count - 1);
            try t.expectEqual(@as(u16, @intFromFloat(@round(255 * fraction))), primary.planes.y.row(i / width)[i % width]);
            try t.expectApproxEqAbs(1 / (0.5 + 1.5 * fraction), stereo.meters(code).?, 1e-14);
        }
    }
}
