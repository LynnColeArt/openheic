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
