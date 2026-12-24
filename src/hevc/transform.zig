//! Quantization, inverse scaling and integer transforms, H.265 §8.6.
const std = @import("std");
const Matrix = @import("sets.zig").Matrix;

pub fn chromaQp(qp: i32, offset: i32, depth: u32, format: u32) u32 {
    const bias: i32 = @intCast(6 * (depth - 8));
    const q = std.math.clamp(qp + offset, -bias, 57);
    const map = [_]i32{ 29, 30, 31, 32, 33, 33, 34, 34, 35, 35, 36, 36, 37, 37 };
    const mapped = if (format != 1) @min(51, q) else if (q < 30) q else if (q > 43) q - 6 else map[@intCast(q - 30)];
    return @intCast(mapped + bias);
}

fn stepSize(qp: u32) i64 {
    const factors = [_]i64{ 40, 45, 51, 57, 64, 72 };
    return factors[qp % 6] << @intCast(qp / 6);
}

fn scale(coeff: []i16, n: usize, qp: u32, depth: u32, matrix: ?*const Matrix) void {
    const factor = stepSize(qp);
    const shift: u6 = @intCast(depth + @ctz(n) - 5);
    const round = @as(i64, 1) << (shift - 1);
    const step = @max(1, n / 8);
    for (coeff, 0..) |*v, i| {
        if (v.* == 0) continue;
        const weight = if (matrix) |m| (if (n >= 16 and i == 0) m.dc else m.weights[i / n / step * @min(n, 8) + i % n / step]) else 16;
        const value = (@as(i64, v.*) * weight * factor + round) >> shift;
        v.* = std.math.lossyCast(i16, value);
    }
}

// The smaller transforms are subsampled rows of the 32-point basis.
// Reflect a single quadrant to generate all AC rows at compile time.
fn dct() [32][32]i16 {
    @setEvalBranchQuota(10000);
    const cosine = [_]i16{ 90, 90, 90, 90, 89, 88, 87, 85, 83, 82, 80, 78, 75, 73, 70, 67, 64, 61, 57, 54, 50, 46, 43, 38, 36, 31, 25, 22, 18, 13, 9, 4, 0 };
    var table: [32][32]i16 = undefined;
    for (0..32) |k| for (0..32) |x| {
        const phase = ((2 * x + 1) * k) % 128;
        const t: usize = @min(phase, 128 - phase);
        table[k][x] = if (k == 0) 64 else if (t > 32) -cosine[64 - t] else cosine[t];
    };
    return table;
}

const basis = dct();
const dst = [4][4]i16{
    .{ 29, 55, 74, 84 }, .{ 74, 74, 0, -74 }, .{ 84, -29, -74, 55 }, .{ 55, -84, 74, -29 },
};

// Transform each row into a column. The second pass restores raster
// order. Use the decoder's integer basis, transposed relative to pass().
fn forwardPass(src: *const [16]i16, out: *[16]i16, sine: bool, shift: u5) void {
    const round = @as(i32, 1) << (shift - 1);
    for (0..4) |y| for (0..4) |k| {
        const row = if (sine) dst[k] else basis[8 * k][0..4].*;
        var sum = round;
        inline for (0..4) |x| sum += @as(i32, src[4 * y + x]) * row[x];
        out[4 * k + y] = std.math.lossyCast(i16, sum >> shift);
    };
}

/// Forward 4x4 transform and nearest-level quantization for flat scaling
/// lists. qp includes the component bit-depth adjustment.
pub fn quantize4(coeff: *[16]i16, qp: u32, depth: u32, luma: bool) void {
    const shift: u5 = @intCast(depth - 7);
    var tmp: [16]i16 = undefined;
    forwardPass(coeff, &tmp, luma, shift);
    forwardPass(&tmp, coeff, luma, 8);
    // Invert scale() with n=4 and weight=16. Round the magnitude
    // symmetrically so opposite residuals have equal coding cost.
    const step = stepSize(qp);
    for (coeff) |*v| {
        const magnitude = @as(i64, @abs(v.*)) << shift;
        const level = @divTrunc(magnitude + (step >> 1), step);
        v.* = @intCast(if (v.* < 0) -level else level);
    }
}

// Transform columns into transposed rows. The second pass restores raster order.
fn pass(src: []const i16, out: []i16, n: usize, sine: bool, shift: u5) void {
    const round = @as(i32, 1) << (shift - 1);
    for (0..n) |x| {
        var sums: [32]i32 = @splat(round);
        for (0..n) |k| {
            const v: i32 = src[k * n + x];
            if (v == 0) continue;
            const row: []const i16 = if (sine) &dst[k] else basis[k * (32 / n)][0..n];
            for (sums[0..n], row) |*acc, w| acc.* += v * w;
        }
        for (0..n) |i| out[x * n + i] = std.math.lossyCast(i16, sums[i] >> shift);
    }
}

pub fn inverse(coeff: []i16, n: usize, qp: u32, depth: u32, luma: bool, skip: bool, matrix: ?*const Matrix) void {
    scale(coeff, n, qp, depth, if (skip and n > 4) null else matrix);
    if (skip) {
        const bits = depth + @ctz(n);
        if (bits < 15) {
            const shift: u5 = @intCast(15 - bits);
            for (coeff) |*v| v.* = @intCast((@as(i32, v.*) + (@as(i32, 1) << (shift - 1))) >> shift);
        } else if (bits > 15) {
            for (coeff) |*v| v.* = std.math.lossyCast(i16, @as(i32, v.*) << @intCast(bits - 15));
        }
        return;
    }
    var tmp: [1024]i16 = undefined;
    const sine = luma and n == 4;
    pass(coeff, &tmp, n, sine, 7);
    pass(&tmp, coeff, n, sine, @intCast(20 - depth));
}

test "inverse scaling uses separate DC weights, clipping and skip rounding" {
    var coeff: [256]i16 = @splat(0);
    coeff[0] = 1;
    coeff[1] = -1;
    coeff[2] = 32767;
    const matrix = Matrix{ .dc = 32, .weights = @splat(16) };
    scale(&coeff, 16, 0, 8, &matrix);
    try std.testing.expectEqualSlices(i16, &.{ 10, -5, 32767 }, coeff[0..3]);
    var small: [16]i16 = @splat(0);
    small[0] = 8;
    small[1] = -8;
    inverse(&small, 4, 0, 8, true, true, null);
    try std.testing.expectEqualSlices(i16, &.{ 5, -5 }, small[0..2]);
}

test "4x4 chroma DC scales by six QP steps and reconstructs a constant" {
    for ([_]u32{ 8, 10, 12 }) |depth| {
        const value = @as(i16, 10) << @intCast(depth - 8);
        const bias = 6 * (depth - 8);
        for ([_]u32{ 0, 6, 12 }, [_]i16{ 64, 32, 16 }) |qp, expected| {
            var coeff: [16]i16 = @splat(value);
            quantize4(&coeff, qp + bias, depth, false);
            try std.testing.expectEqual(expected, coeff[0]);
            try std.testing.expectEqualSlices(i16, &(@as([15]i16, @splat(0))), coeff[1..]);
            inverse(&coeff, 4, qp + bias, depth, false, false, null);
            for (coeff) |v| try std.testing.expectEqual(value, v);
        }
    }
}
