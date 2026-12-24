//! Reference substitution, smoothing and intra sample generation (H.265 §8.4.4).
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

fn planar(r: *const References, n: usize, out: []i32) void {
    const size: i32 = @intCast(n);
    for (0..n) |y| for (0..n) |x| {
        const i: i32 = @intCast(x + 1);
        const j: i32 = @intCast(y + 1);
        const hor = (size - i) * r.left[y + 1] + i * r.top[n + 1];
        const ver = (size - j) * r.top[x + 1] + j * r.left[n + 1];
        out[y * n + x] = (hor + ver + size) >> @intCast(@ctz(n) + 1);
    };
}

fn dc(r: *const References, n: usize, luma: bool, out: []i32) void {
    var sum: i32 = @intCast(n);
    for (1..n + 1) |i| sum += r.top[i] + r.left[i];
    const avg = sum >> @intCast(@ctz(n) + 1);
    @memset(out, avg);
    if (!luma or n == 32) return;
    out[0] = (r.left[1] + 2 * avg + r.top[1] + 2) >> 2;
    for (1..n) |i| {
        out[i] = (r.top[i + 1] + 3 * avg + 2) >> 2;
        out[i * n] = (r.left[i + 1] + 3 * avg + 2) >> 2;
    }
}

fn angular(r: *const References, n: usize, mode: i32, luma: bool, max: i32, out: []i32) void {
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
    for (0..n) |v| {
        const delta = @as(i32, @intCast(v + 1)) * angle;
        const start: usize = @intCast(33 + (delta >> 5));
        const frac = delta & 31;
        for (0..n) |u| {
            const a = refs[start + u];
            const sample = if (frac == 0) a else ((32 - frac) * a + frac * refs[start + u + 1] + 16) >> 5;
            out[if (vertical) v * n + u else u * n + v] = sample;
        }
        if (luma and n < 32 and angle == 0) {
            out[if (vertical) v * n else v] = std.math.clamp(main[1] + ((other[v + 1] - other[0]) >> 1), 0, max);
        }
    }
}

pub fn reconstruct(p: Plane, t: Tile, x: usize, y: usize, n: usize, mode: u8, luma: bool, filter: bool, strong: bool, residual: ?[]const i16) void {
    var refs = References.gather(p, t, x, y, n);
    if (filter) refs.smooth(n, mode, strong and luma, p.depth);
    const max = (@as(i32, 1) << @intCast(p.depth)) - 1;
    var buf: [1024]i32 = undefined;
    const out = buf[0 .. n * n];
    switch (mode) {
        0 => planar(&refs, n, out),
        1 => dc(&refs, n, luma, out),
        else => angular(&refs, n, mode, luma, max, out),
    }
    for (0..n) |j| {
        const dst = p.row(y + j)[x..][0..n];
        for (dst, 0..) |*sample, i| {
            const k = j * n + i;
            const diff = if (residual) |v| v[k] else 0;
            sample.* = @intCast(std.math.clamp(out[k] + diff, 0, max));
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
