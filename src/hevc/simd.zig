//! Shared integer vector operations for prediction and transforms.
const std = @import("std");

const native = std.simd.suggestVectorLength(i32) orelse 1;
pub const lanes = if (native >= 8) 8 else if (native >= 4) 4 else 1;

pub fn clip(comptime width: usize, values: @Vector(width, i32), peak: i32) @Vector(width, u16) {
    const V = @Vector(width, i32);
    return @intCast(@min(@as(V, @splat(peak)), @max(@as(V, @splat(0)), values)));
}

// Read only visible samples. Edge tiles may start beyond the last column.
pub fn source(comptime width: usize, row: []const u16, x: usize) @Vector(width, i32) {
    if (x + width <= row.len) {
        const pixels: @Vector(width, u16) = row[x..][0..width].*;
        return @intCast(pixels);
    }
    var values: @Vector(width, i32) = undefined;
    inline for (0..width) |i| values[i] = row[@min(x + i, row.len - 1)];
    return values;
}

// Transpose a small tile by exchanging one index bit at each stage.
pub fn transpose(comptime T: type, comptime width: usize, tile: *[width]@Vector(width, T)) void {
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
                tile[i] = @shuffle(T, a, b, lo);
                tile[i + bit] = @shuffle(T, a, b, hi);
            }
        }
    }
}
