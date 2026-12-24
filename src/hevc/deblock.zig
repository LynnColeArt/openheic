//! H.265 §8.7.2. For intra pictures every eligible boundary has strength 2.
const std = @import("std");
const chromaQp = @import("transform.zig").chromaQp;
const Plane = @import("predict.zig").Plane;
const Header = @import("slice.zig").Independent;

pub const Cell = struct {
    qp: i8,
    bypass: bool,
    left: bool = false,
    top: bool = false,
};

const tc_table = [54]i32{
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0,  0,  0,  0,  0,  0,  0,  0,  0,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 2,  2,  2,  2,  3,  3,  3,  3,  4,
    4, 4, 5, 5, 6, 6, 7, 8, 9, 10, 11, 13, 14, 16, 18, 20, 22, 24,
};

fn beta(q: i32) i32 {
    return if (q < 16) 0 else if (q < 29) q - 10 else 2 * q - 38;
}

fn clip(delta: i32, limit: i32) i32 {
    return std.math.clamp(delta, -limit, limit);
}

fn distance(a: i32, b: i32) i32 {
    return @intCast(@abs(a - b));
}

const Line = struct {
    p: [4]i32,
    q: [4]i32,

    fn read(pixels: []const u16, at: usize, step: usize) Line {
        var l: Line = undefined;
        for (0..4) |i| {
            l.p[i] = pixels[at - (i + 1) * step];
            l.q[i] = pixels[at + i * step];
        }
        return l;
    }

    fn flat(l: Line, b: i32, tc: i32) bool {
        return distance(l.p[3], l.p[0]) + distance(l.q[3], l.q[0]) < (b >> 3) and
            distance(l.p[0], l.q[0]) < ((5 * tc + 1) >> 1) and
            2 * (curvature(l.p) + curvature(l.q)) < (b >> 2);
    }
};

fn curvature(a: [4]i32) i32 {
    return distance(a[2] + a[0], 2 * a[1]);
}

fn strong(a: [4]i32, b: [4]i32, tc: i32) [3]i32 {
    const targets = [_]i32{
        (a[2] + 2 * a[1] + 2 * a[0] + 2 * b[0] + b[1] + 4) >> 3,
        (a[2] + a[1] + a[0] + b[0] + 2) >> 2,
        (2 * a[3] + 3 * a[2] + a[1] + a[0] + b[0] + 4) >> 3,
    };
    var result: [3]i32 = undefined;
    for (targets, 0..) |v, i| result[i] = a[i] + clip(v - a[i], 2 * tc);
    return result;
}

fn weak(a: [4]i32, delta: i32, tc: i32, second: bool) [3]i32 {
    const d = ((((a[2] + a[0] + 1) >> 1) - a[1] + delta) >> 1);
    return .{ a[0] + delta, a[1] + if (second) clip(d, tc >> 1) else 0, a[2] };
}

fn edge(plane: Plane, at: usize, step: usize, along: usize, p: Cell, q: Cell, b: i32, tc: i32, chroma: bool) void {
    const pixels = plane.samples;
    const max = (@as(i32, 1) << @intCast(plane.depth)) - 1;
    var use_strong = false;
    var second_p = false;
    var second_q = false;
    if (!chroma) {
        const first = Line.read(pixels, at, step);
        const last = Line.read(pixels, at + 3 * along, step);
        const dp = curvature(first.p) + curvature(last.p);
        const dq = curvature(first.q) + curvature(last.q);
        if (dp + dq >= b) return;
        use_strong = first.flat(b, tc) and last.flat(b, tc);
        const threshold = (b + (b >> 1)) >> 3;
        second_p = dp < threshold;
        second_q = dq < threshold;
    }
    for (0..4) |j| {
        const pos = at + j * along;
        const l = Line.read(pixels, pos, step);
        if (chroma) {
            const delta = clip((4 * (l.q[0] - l.p[0]) + l.p[1] - l.q[1] + 4) >> 3, tc);
            if (!p.bypass) pixels[pos - step] = @intCast(std.math.clamp(l.p[0] + delta, 0, max));
            if (!q.bypass) pixels[pos] = @intCast(std.math.clamp(l.q[0] - delta, 0, max));
            continue;
        }
        var a: [3]i32 = undefined;
        var z: [3]i32 = undefined;
        if (use_strong) {
            a = strong(l.p, l.q, tc);
            z = strong(l.q, l.p, tc);
        } else {
            const raw = (9 * (l.q[0] - l.p[0]) - 3 * (l.q[1] - l.p[1]) + 8) >> 4;
            if (distance(raw, 0) >= 10 * tc) continue;
            const delta = clip(raw, tc);
            a = weak(l.p, delta, tc, second_p);
            z = weak(l.q, -delta, tc, second_q);
        }
        for (0..3) |i| {
            if (!p.bypass) pixels[pos - (i + 1) * step] = @intCast(std.math.clamp(a[i], 0, max));
            if (!q.bypass) pixels[pos + i * step] = @intCast(std.math.clamp(z[i], 0, max));
        }
    }
}

pub const Region = struct { x: usize, y: usize, right: usize, bottom: usize };

pub fn apply(plane: Plane, r: Region, dx: usize, dy: usize, cells: []const Cell, stride: usize, h: Header, format: u32, chroma_offset: ?i32) void {
    const shift: u5 = @intCast(plane.depth - 8);
    // Visit vertical edges first. The horizontal pass sees the modified samples.
    inline for (.{ true, false }) |vertical| {
        const step = if (vertical) 1 else plane.stride;
        const along = if (vertical) plane.stride else 1;
        var y = r.y + if (vertical) @as(usize, 0) else 8;
        while (y < r.bottom) : (y += if (vertical) 4 else 8) {
            var x = r.x + if (vertical) @as(usize, 8) else 0;
            while (x < r.right) : (x += if (vertical) 8 else 4) {
                const i = y * dy / 8 * stride + x * dx / 8;
                const q = cells[i];
                if (!(if (vertical) q.left else q.top)) continue;
                const p = cells[i - (if (vertical) 1 else stride)];
                if (p.bypass and q.bypass) continue;
                const avg = (@as(i32, p.qp) + q.qp + 1) >> 1;
                const qp = if (chroma_offset) |offset| @as(i32, @intCast(chromaQp(avg, offset, 8, format))) else avg;
                const tc = tc_table[@intCast(std.math.clamp(qp + 2 + 2 * h.tc_offset_div2, 0, 53))] << shift;
                if (tc == 0) continue;
                const b = beta(std.math.clamp(avg + 2 * h.beta_offset_div2, 0, 51)) << shift;
                edge(plane, y * plane.stride + x, step, along, p, q, b, tc, chroma_offset != null);
            }
        }
    }
}

test "strong deblocking changes only the non-bypass side" {
    var pixels: [16 * 8]u16 = undefined;
    for (&pixels, 0..) |*v, i| v.* = if (i % 16 < 8) 100 else 108;
    const plane = Plane{ .samples = &pixels, .width = 16, .height = 8, .stride = 16, .depth = 8 };
    const cells = [_]Cell{ .{ .qp = 40, .bypass = true }, .{ .qp = 40, .bypass = false, .left = true } };
    const region = Region{ .x = 0, .y = 0, .right = 16, .bottom = 8 };
    apply(plane, region, 1, 1, &cells, 2, .{}, 1, null);
    try std.testing.expectEqualSlices(u16, &.{ 100, 100, 100, 105, 106, 107 }, pixels[5..11]);
}

test "weak deblocking limits the second correction to half tc" {
    var pixels: [16 * 8]u16 = undefined;
    for (&pixels, 0..) |*v, i| v.* = if (i % 16 < 8) 100 else 120;
    const plane = Plane{ .samples = &pixels, .width = 16, .height = 8, .stride = 16, .depth = 8 };
    const cells = [_]Cell{ .{ .qp = 38, .bypass = false }, .{ .qp = 38, .bypass = false, .left = true } };
    const region = Region{ .x = 0, .y = 0, .right = 16, .bottom = 8 };
    apply(plane, region, 1, 1, &cells, 2, .{}, 1, null);
    try std.testing.expectEqualSlices(u16, &.{ 100, 103, 106, 114, 117, 120 }, pixels[5..11]);
}
