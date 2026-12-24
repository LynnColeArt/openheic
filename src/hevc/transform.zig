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

const Direction = enum { forward, inverse };
const lanes = @min(8, std.simd.suggestVectorLength(i32) orelse 1);

// Operate on parallel lines of a block. Even frequencies use the
// half-size DCT of symmetric sums, odd frequencies use differences.
// The inverse applies the transposed factorization. No intermediate
// rounding: even 32 terms of 90 * 32768 plus the bias fit in i32.
fn butterfly(comptime n: usize, comptime dir: Direction, comptime V: type, src: *const [n]V, out: *[n]V) void {
    if (n == 2) {
        out[0] = (src[0] + src[1]) * @as(V, @splat(64));
        out[1] = (src[0] - src[1]) * @as(V, @splat(64));
        return;
    }
    const half = n / 2;
    var even: [half]V = undefined;
    var odd: [half]V = undefined;
    var low: [half]V = undefined;
    inline for (0..half) |i| {
        if (dir == .forward) {
            even[i] = src[i] + src[n - 1 - i];
            odd[i] = src[i] - src[n - 1 - i];
        } else {
            even[i] = src[2 * i];
            odd[i] = src[2 * i + 1];
        }
    }
    butterfly(half, dir, V, &even, &low);
    for (0..half) |i| {
        var high: V = @splat(0);
        inline for (0..half) |k| {
            const weight = if (dir == .forward) basis[(2 * i + 1) * (32 / n)][k] else basis[(2 * k + 1) * (32 / n)][i];
            high += odd[k] * @as(V, @splat(weight));
        }
        if (dir == .forward) {
            out[2 * i] = low[i];
            out[2 * i + 1] = high;
        } else {
            out[i] = low[i] + high;
            out[n - 1 - i] = low[i] - high;
        }
    }
}

// Transpose a small tile by exchanging one index bit at each stage.
fn transpose(comptime width: usize, tile: *[width]@Vector(width, i16)) void {
    inline for (0..@ctz(width)) |stage| {
        const bit = 1 << stage;
        const lo, const hi = comptime masks: {
            var a: [width]i32 = undefined;
            var b: [width]i32 = undefined;
            for (0..width) |j| {
                const base: i32 = @intCast(j & ~@as(usize, bit));
                a[j] = if (j & bit == 0) base else ~base;
                b[j] = if (j & bit == 0) base + bit else ~(base + bit);
            }
            break :masks .{ a, b };
        };
        inline for (0..width) |i| {
            if (i & bit == 0) {
                const a = tile[i];
                const b = tile[i + bit];
                tile[i] = @shuffle(i16, a, b, lo);
                tile[i + bit] = @shuffle(i16, a, b, hi);
            }
        }
    }
}

fn transformPass(comptime n: usize, comptime dir: Direction, src: []const i16, out: []i16, sine: bool, shift: u5) void {
    if (lanes < 4) return switch (dir) {
        .forward => scalarForward(n, src, out, sine, shift),
        .inverse => scalarInverse(src, out, n, sine, shift),
    };
    const width = @min(lanes, n);
    const V = @Vector(width, i32);
    const Tile = [width]@Vector(width, i16);
    const round: V = @splat(@as(i32, 1) << (shift - 1));
    for (0..n / width) |batch| {
        const first = batch * width;
        var input: [n]V = undefined;
        var output: [n]V = undefined;
        // Forward reads rows and writes columns. Inverse reads columns
        // and writes rows. Only one side needs a tile transpose.
        for (0..n / width) |block| {
            const offset = block * width;
            var tile: Tile = undefined;
            inline for (0..width) |i| {
                const index = if (dir == .forward) (first + i) * n + offset else (offset + i) * n + first;
                tile[i] = src[index..][0..width].*;
            }
            if (dir == .forward) transpose(width, &tile);
            inline for (0..width) |i| input[offset + i] = @intCast(tile[i]);
        }
        if (n == 4 and sine) {
            inline for (0..4) |i| {
                var sum: V = @splat(0);
                inline for (0..4) |k| sum += input[k] * @as(V, @splat(if (dir == .forward) dst[i][k] else dst[k][i]));
                output[i] = sum;
            }
        } else butterfly(n, dir, V, &input, &output);
        for (0..n / width) |block| {
            const offset = block * width;
            var tile: Tile = undefined;
            inline for (0..width) |i| {
                const value = (output[offset + i] + round) >> @as(@Vector(width, u5), @splat(shift));
                tile[i] = @intCast(@min(@as(V, @splat(32767)), @max(@as(V, @splat(-32768)), value)));
            }
            if (dir == .inverse) transpose(width, &tile);
            inline for (0..width) |i| {
                const index = if (dir == .forward) (offset + i) * n + first else (first + i) * n + offset;
                out[index..][0..width].* = tile[i];
            }
        }
    }
}

// Transform each row into a column. The second pass restores raster
// order. Use the decoder's integer basis, transposed relative to scalarInverse().
fn scalarForward(comptime n: usize, src: []const i16, out: []i16, sine: bool, shift: u5) void {
    const round = @as(i32, 1) << (shift - 1);
    for (0..n) |y| for (0..n) |k| {
        const row = if (n == 4 and sine) dst[k] else basis[(32 / n) * k][0..n].*;
        var sum = round;
        inline for (0..n) |x| sum += @as(i32, src[n * y + x]) * row[x];
        out[n * k + y] = std.math.lossyCast(i16, sum >> shift);
    };
}

pub fn quantize4(coeff: *[16]i16, qp: u32, depth: u32, luma: bool) void {
    quantize(coeff, 4, qp, depth, luma);
}

/// Flat scaling lists, with the component bit-depth adjustment included in qp.
pub fn quantize(coeff: []i16, n: usize, qp: u32, depth: u32, luma: bool) void {
    const shift: u5 = @intCast(depth + @ctz(n) - 9);
    switch (n) {
        inline 4, 8, 16, 32 => |size| {
            var tmp: [size * size]i16 = undefined;
            transformPass(size, .forward, coeff, &tmp, luma, shift);
            transformPass(size, .forward, &tmp, coeff, luma, 6 + @ctz(size));
        },
        else => unreachable,
    }
    // Invert scale() with weight=16. Round the magnitude
    // symmetrically so opposite residuals have equal coding cost.
    const step = stepSize(qp);
    for (coeff) |*v| {
        const magnitude = @as(i64, @abs(v.*)) << shift;
        const level = @divTrunc(magnitude + (step >> 1), step);
        v.* = @intCast(if (v.* < 0) -level else level);
    }
}

// Transform columns into transposed rows. The second pass restores raster order.
fn scalarInverse(src: []const i16, out: []i16, n: usize, sine: bool, shift: u5) void {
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
    switch (n) {
        inline 4, 8, 16, 32 => |size| {
            transformPass(size, .inverse, coeff, &tmp, sine, 7);
            transformPass(size, .inverse, &tmp, coeff, sine, @intCast(20 - depth));
        },
        else => unreachable,
    }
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

test "DCT DC scales with block width and halves every six QP steps" {
    for ([_]u32{ 8, 10, 12 }) |depth| {
        const value = @as(i16, 10) << @intCast(depth - 8);
        const bias = 6 * (depth - 8);
        for ([_]u32{ 0, 6, 12 }, [_]i16{ 64, 32, 16 }) |qp, expected| {
            var storage: [1024]i16 = undefined;
            for ([_]usize{ 4, 8, 16, 32 }) |n| {
                const coeff = storage[0 .. n * n];
                @memset(coeff, value);
                quantize(coeff, n, qp + bias, depth, false);
                try std.testing.expectEqual(expected * @as(i16, @intCast(n / 4)), coeff[0]);
                try std.testing.expect(std.mem.allEqual(i16, coeff[1..], 0));
                inverse(coeff, n, qp + bias, depth, false, false, null);
                for (coeff) |v| try std.testing.expectEqual(value, v);
            }
        }
    }
}

// Check each rounding boundary independently. A round trip alone can
// hide a paired transpose error or a mismatch discarded by quantization.
test "integer transform passes match scalar arithmetic across sizes, depths and clipping" {
    var random = std.Random.DefaultPrng.init(0x265);
    const rng = random.random();
    inline for ([_]usize{ 4, 8, 16, 32 }) |n| {
        var storage: [n * n + 1]i16 = undefined;
        const src = storage[1..];
        var expected: [n * n]i16 = undefined;
        var actual: [n * n]i16 = undefined;
        for (8..13) |depth| {
            for (0..10) |pattern| {
                for (src, 0..) |*v, i| {
                    v.* = switch (pattern) {
                        0 => 0,
                        1 => 32767,
                        2 => -32768,
                        3 => if ((i + i / n) % 2 == 0) 32767 else -32768,
                        4 => if (i == n * n - 1) -32768 else 0,
                        5 => rng.int(i8),
                        6 => rng.int(i12),
                        else => rng.int(i16),
                    };
                }
                for ([_]bool{ false, true }) |sine| {
                    if (sine and n != 4) continue;
                    for ([_]u5{ @intCast(depth + @ctz(n) - 9), 6 + @ctz(n) }) |shift| {
                        scalarForward(n, src, &expected, sine, shift);
                        transformPass(n, .forward, src, &actual, sine, shift);
                        try std.testing.expectEqualSlices(i16, &expected, &actual);
                    }
                    for ([_]u5{ 7, @intCast(20 - depth) }) |shift| {
                        scalarInverse(src, &expected, n, sine, shift);
                        transformPass(n, .inverse, src, &actual, sine, shift);
                        try std.testing.expectEqualSlices(i16, &expected, &actual);
                    }
                }
            }
        }
    }
}
