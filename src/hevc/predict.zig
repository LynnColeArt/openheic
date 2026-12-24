//! Reference substitution, smoothing and intra sample generation (H.265 §8.4.4).
const simd = @import("simd.zig");
const std = @import("std");
pub const unavailable = 0xffff;

pub const Plane = struct {
    samples: []u16,
    width: usize,
    height: usize,
    stride: usize,
    depth: u32,

    pub fn row(self: Plane, y: usize) []u16 {
        return self.samples[y * self.stride ..][0..self.width];
    }
};

pub const Tile = struct { left: usize, top: usize, right: usize, bottom: usize };

const References = struct {
    // Index zero is the shared corner. Indices 1..2N follow each edge.
    top: [65]i32 = undefined,
    left: [65]i32 = undefined,

    fn gather(p: Plane, t: Tile, x: usize, y: usize, n: usize) References {
        var r = References{};
        const end = 2 * n;
        var edge: [129]i32 = @splat(unavailable);
        if (x > t.left) {
            for (0..@min(end, t.bottom - y)) |i| edge[end - 1 - i] = p.row(y + i)[x - 1];
            if (y > t.top) edge[end] = p.row(y - 1)[x - 1];
        }
        if (y > t.top) {
            for (0..@min(end, t.right - x)) |i| edge[end + 1 + i] = p.row(y - 1)[x + i];
        }
        // Substitute along the perimeter, from bottom-left to top-right.
        var prev: i32 = @as(i32, 1) << @intCast(p.depth - 1);
        for (edge[0 .. 2 * end + 1]) |v| if (v != unavailable) {
            prev = v;
            break;
        };
        for (edge[0 .. 2 * end + 1]) |*v| {
            if (v.* != unavailable) prev = v.*;
            v.* = prev;
        }
        for (0..end + 1) |i| {
            r.top[i] = edge[end + i];
            r.left[i] = edge[end - i];
        }
        return r;
    }

    fn smooth(r: *References, n: usize, mode: i32, strong: bool, depth: u32) void {
        if (n == 4 or mode == 1) return;
        const threshold: u32 = if (n == 8) 7 else if (n == 16) 1 else 0;
        if (@min(@abs(mode - 10), @abs(mode - 26)) <= threshold) return;
        const limit = @as(u32, 1) << @intCast(depth - 5);
        const bilinear = strong and n == 32 and @abs(r.left[0] + r.left[64] - 2 * r.left[32]) < limit and
            @abs(r.top[0] + r.top[64] - 2 * r.top[32]) < limit;
        const corner = (r.left[1] + 2 * r.left[0] + r.top[1] + 2) >> 2;
        for ([_]*[65]i32{ &r.top, &r.left }) |line| {
            var prev = line[0];
            for (1..2 * n) |i| {
                const value = line[i];
                const k: i32 = @intCast(i);
                line[i] = if (bilinear) ((64 - k) * line[0] + k * line[64] + 32) >> 6 else (prev + 2 * value + line[i + 1] + 2) >> 2;
                prev = value;
            }
            if (!bilinear) line[0] = corner;
        }
    }
};

fn planar(comptime width: usize, r: *const References, n: usize, out: []i32) void {
    const V = @Vector(width, i32);
    const size: V = @splat(@intCast(n));
    const shift: @Vector(width, u5) = @splat(@intCast(@ctz(n) + 1));
    var x: usize = 0;
    while (x < n) : (x += width) {
        const i = std.simd.iota(i32, width) + @as(V, @splat(@intCast(x + 1)));
        const top: V = r.top[x + 1 ..][0..width].*;
        const right = i * @as(V, @splat(r.top[n + 1]));
        const slope = @as(V, @splat(r.left[n + 1])) - top;
        var vertical = top * size + size;
        for (0..n) |y| {
            vertical += slope;
            const horizontal = (size - i) * @as(V, @splat(r.left[y + 1])) + right;
            out[y * n + x ..][0..width].* = (horizontal + vertical) >> shift;
        }
    }
}

fn dc(comptime width: usize, r: *const References, n: usize, luma: bool, out: []i32) void {
    const V = @Vector(width, i32);
    var sums: V = @splat(0);
    var x: usize = 0;
    while (x < n) : (x += width) {
        const top: V = r.top[x + 1 ..][0..width].*;
        const left: V = r.left[x + 1 ..][0..width].*;
        sums += top + left;
    }
    const avg = (@as(i32, @intCast(n)) + @reduce(.Add, sums)) >> @intCast(@ctz(n) + 1);
    @memset(out, avg);
    if (!luma or n == 32) return;
    x = 0;
    while (x < n) : (x += width) {
        const top: V = r.top[x + 1 ..][0..width].*;
        out[x..][0..width].* = (top + @as(V, @splat(3 * avg + 2))) >> @splat(2);
    }
    out[0] = (r.left[1] + 2 * avg + r.top[1] + 2) >> 2;
    for (1..n) |i| out[i * n] = (r.left[i + 1] + 3 * avg + 2) >> 2;
}

fn angular(comptime width: usize, r: *const References, n: usize, mode: i32, luma: bool, max: i32, out: []i32) void {
    const vertical = mode >= 18;
    const main = if (vertical) &r.top else &r.left;
    const other = if (vertical) &r.left else &r.top;
    const dir = if (vertical) mode - 26 else 10 - mode;
    const angles = [_]i32{ 0, 2, 5, 9, 13, 17, 21, 26, 32 };
    const inv = [_]i32{ 0, 4096, 1638, 910, 630, 482, 390, 315, 256 };
    const angle = angles[@abs(dir)] * std.math.sign(dir);
    // Leave room before the corner for projected negative-angle samples.
    var refs: [97]i32 = undefined;
    @memcpy(refs[32..][0 .. 2 * n + 1], main[0 .. 2 * n + 1]);
    if (angle < 0) {
        const reach = @abs((@as(i32, @intCast(n)) * angle) >> 5);
        for (1..reach) |i| {
            const pos = (@as(i32, @intCast(i)) * inv[@abs(dir)] + 128) >> 8;
            refs[32 - i] = other[@intCast(pos)];
        }
    }
    // Interpolate along the main edge. Transposing horizontal tiles
    // keeps both reference reads and prediction writes contiguous.
    const V = @Vector(width, i32);
    var v: usize = 0;
    while (v < n) : (v += width) {
        var u: usize = 0;
        while (u < n) : (u += width) {
            var tile: [width]V = undefined;
            inline for (0..width) |j| {
                const delta = @as(i32, @intCast(v + j + 1)) * angle;
                const start: usize = @as(usize, @intCast(33 + (delta >> 5))) + u;
                const frac = delta & 31;
                const a: V = refs[start..][0..width].*;
                // An integer projection can end at the last reference.
                if (frac == 0) {
                    tile[j] = a;
                } else {
                    const b: V = refs[start + 1 ..][0..width].*;
                    tile[j] = a + (((b - a) * @as(V, @splat(frac)) + @as(V, @splat(16))) >> @splat(5));
                }
            }
            if (!vertical) simd.transpose(i32, width, &tile);
            const start = if (vertical) v * n + u else u * n + v;
            inline for (0..width) |j| out[start + j * n ..][0..width].* = tile[j];
        }
    }
    if (luma and n < 32 and angle == 0) for (0..n) |i| {
        out[if (vertical) i * n else i] = std.math.clamp(main[1] + ((other[i + 1] - other[0]) >> 1), 0, max);
    };
}

pub fn reconstruct(p: Plane, t: Tile, x: usize, y: usize, n: usize, mode: u8, luma: bool, filter: bool, strong: bool, residual: ?[]const i16) void {
    var refs = References.gather(p, t, x, y, n);
    if (filter) refs.smooth(n, mode, strong and luma, p.depth);
    if (n == 4) return render(@min(4, simd.lanes), p, x, y, n, mode, luma, &refs, residual);
    render(simd.lanes, p, x, y, n, mode, luma, &refs, residual);
}

fn render(comptime width: usize, p: Plane, x: usize, y: usize, n: usize, mode: u8, luma: bool, refs: *const References, residual: ?[]const i16) void {
    const max = (@as(i32, 1) << @intCast(p.depth)) - 1;
    var buf: [1024]i32 = undefined;
    const out = buf[0 .. n * n];
    switch (mode) {
        0 => planar(width, refs, n, out),
        1 => dc(width, refs, n, luma, out),
        else => angular(width, refs, n, mode, luma, max, out),
    }
    for (0..n) |j| {
        const dst = p.row(y + j)[x..][0..n];
        var i: usize = 0;
        while (i < n) : (i += width) {
            const k = j * n + i;
            var values: @Vector(width, i32) = out[k..][0..width].*;
            if (residual) |diff| {
                const delta: @Vector(width, i16) = diff[k..][0..width].*;
                values += @as(@Vector(width, i32), @intCast(delta));
            }
            dst[i..][0..width].* = simd.clip(width, values, max);
        }
    }
}

test "all prediction modes preserve a constant boundary and clip both residual signs" {
    var buf: [96 * 96]u16 = undefined;
    var diff: [32 * 32]i16 = @splat(0);
    diff[0] = -1024;
    diff[1] = 1024;
    const p = Plane{ .samples = &buf, .width = 96, .height = 96, .stride = 96, .depth = 10 };
    const tile = Tile{ .left = 0, .top = 0, .right = 96, .bottom = 96 };
    for ([_]usize{ 4, 8, 16, 32 }) |n| for (0..35) |mode| {
        @memset(&buf, 600);
        reconstruct(p, tile, 32, 32, n, @intCast(mode), true, true, true, &diff);
        for (0..n) |y| for (0..n) |x| {
            const want: u16 = if (y == 0 and x == 0) 0 else if (y == 0 and x == 1) 1023 else 600;
            try std.testing.expectEqual(want, p.row(y + 32)[x + 32]);
        };
    };
}

test "vector prediction and clipped addition match single lanes on strided planes" {
    var rng = std.Random.DefaultPrng.init(0x8404);
    var src: [97 * 96]u16 = undefined;
    var reference: [97 * 96]u16 = undefined;
    var residual: [1024]i16 = undefined;
    const tile = Tile{ .left = 0, .top = 0, .right = 96, .bottom = 96 };
    for (8..13) |depth| {
        const mask = (@as(u16, 1) << @intCast(depth)) - 1;
        for (&src, 0..) |*v, i| v.* = if (i % 19 == 0) unavailable else rng.random().int(u16) & mask;
        reference = src;
        const p = Plane{ .samples = &src, .width = 96, .height = 96, .stride = 97, .depth = @intCast(depth) };
        var q = p;
        q.samples = &reference;
        for ([_]usize{ 4, 8, 16, 32 }) |n| for (0..35) |m| {
            const mode: u8 = @intCast(m);
            for (&residual, 0..) |*v, i| v.* = if (i % 3 == 0) rng.random().int(i16) else rng.random().int(i8);
            for ([_]bool{ false, true }) |luma| {
                var refs = References.gather(q, tile, 29, 31, n);
                if (luma) refs.smooth(n, mode, true, p.depth);
                const diff: ?[]const i16 = if (luma) residual[0 .. n * n] else null;
                render(1, q, 29, 31, n, mode, luma, &refs, diff);
                reconstruct(p, tile, 29, 31, n, mode, luma, luma, true, diff);
                for (31..31 + n) |y| try std.testing.expectEqualSlices(u16, q.row(y), p.row(y));
            }
        };
    }
}
