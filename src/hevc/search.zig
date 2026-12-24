//! Exhaustive intra directions and a one-level coding-tree decision.
//! Trial coding copies CABAC models and interval width, never output bytes.
const std = @import("std");
const enc = @import("encode.zig");
const write = @import("write.zig");
const intra = @import("intra.zig");
const predict = @import("predict.zig");
const transform = @import("transform.zig");
const Picture = @import("reconstruct.zig").Picture;
const Contexts = @import("cabac.zig").IntraContexts;
const Plane = predict.Plane;

const Trial = struct {
    a: write.Rate,
    c: Contexts,
    sse: u64 = 0,

    fn cost(t: *const Trial, lambda: u64) u64 {
        return (t.sse << 16) + lambda * t.a.bits256();
    }
};

// Lambda in units of squared sample error per bit (Q8). A six-step
// increase in QP doubles the quantizer step and quadruples lambda.
fn multiplier(qp: ?i32, depth: u32) u64 {
    const q = qp orelse return 256; // lossless candidates have zero SSE
    const power = @as(f64, @floatFromInt(q - 12)) / 3 + @as(f64, @floatFromInt(2 * (depth - 8)));
    return @intFromFloat(@round(256 * 0.57 * @exp2(power)));
}

const Region = struct {
    x: usize,
    y: usize,
    size: usize,

    fn child(r: Region, i: usize) Region {
        return .{ .x = r.x + 8 * (i % 2), .y = r.y + 8 * (i / 2), .size = 8 };
    }
};

// Each component retains the preceding row of boundary samples plus
// one CTU row. Unvisited positions, including the right and lower
// extensions of a prediction perimeter, use the decoder's sentinel.
const Window = struct {
    src: Plane,
    rec: Plane,
    dx: usize,
    dy: usize,
    qp: ?u32,

    fn beginRow(w: *Window, first: bool) void {
        const row = w.rec.row(0);
        if (first) @memset(row, predict.unavailable) else @memcpy(row, w.rec.row(w.rec.height - 1));
        @memset(w.rec.samples[w.rec.stride..], predict.unavailable);
    }

    fn clear(w: *Window, r: Region) void {
        const x = r.x / w.dx;
        const y = 1 + (r.y % 16) / w.dy;
        for (0..r.size / w.dy) |i| @memset(w.rec.row(y + i)[x..][0 .. r.size / w.dx], predict.unavailable);
    }

    fn block(w: *Window, x: usize, y: usize, mode: u8, luma: bool, b: *enc.Block) u64 {
        const p = w.rec;
        const v = 1 + y % (16 / w.dy);
        predict.reconstruct(p, .{ .left = 0, .top = 0, .right = p.width, .bottom = p.height }, x, v, 4, mode, luma, false, false, null);
        for (0..4) |j| {
            const src = w.src.row(@min(y + j, w.src.height - 1));
            const pred = p.row(v + j)[x..][0..4];
            for (pred, 0..) |sample, i| {
                const target = src[@min(x + i, w.src.width - 1)];
                b.diff[4 * j + i] = @as(i16, @intCast(target)) - @as(i16, @intCast(sample));
            }
        }
        const original = b.diff;
        if (w.qp) |q| transform.quantize4(&b.diff, q, p.depth, luma);
        b.cost = 0;
        for (b.diff) |level| b.cost += @abs(level);
        var recon = b.diff;
        if (w.qp) |q| {
            if (b.cost != 0) transform.inverse(&recon, 4, q, p.depth, luma, false, null);
        }
        const peak = (@as(i32, 1) << @intCast(p.depth)) - 1;
        var sse: u64 = 0;
        for (0..4) |j| for (p.row(v + j)[x..][0..4], 0..) |*sample, i| {
            const k = 4 * j + i;
            const value = @as(i32, sample.*);
            const decoded = std.math.clamp(value + recon[k], 0, peak);
            const delta = value + original[k] - decoded;
            if (x + i < w.src.width and y + j < w.src.height) sse += @intCast(delta * delta);
            sample.* = @intCast(decoded);
        };
        return sse;
    }
};

const Unit = struct {
    area: Region,
    left: u8,
    above: u8,
    bypass: bool,
    luma: u8 = 1,
    chroma: u8 = 1,
    index: u8 = 0,
    groups: [4]enc.Group = @splat(.{}),

    fn count(u: *const Unit) usize {
        return if (u.area.size == 16) 4 else 1;
    }

    fn evaluate(u: *Unit, w: *Window, component: usize, mode: u8) u64 {
        w.clear(u.area);
        var distortion: u64 = 0;
        const cols = 2 / w.dx;
        const n = cols * (2 / w.dy);
        for (u.groups[0..u.count()], 0..) |*group, k| {
            const region = u.area.child(k);
            group.present[component] = false;
            for (group.blocks[component][0..n], 0..) |*b, i| {
                const x = region.x / w.dx + 4 * (i % cols);
                const y = region.y / w.dy + 4 * (i / cols);
                distortion += w.block(x, y, mode, component == 0, b);
                if (b.cost != 0) group.present[component] = true;
            }
        }
        return distortion;
    }

    // The same syntax routine drives the fractional bit counter and
    // the final arithmetic writer. A 16x16 transform is implicitly split.
    fn emit(u: *const Unit, a: anytype, c: *Contexts, fmt: u32) !void {
        const depth: usize = @intFromBool(u.area.size == 16);
        if (u.bypass) try a.decision(&c.transquant_bypass, true);
        if (depth == 0) try a.decision(&c.part_mode, true);
        try enc.modeBits(a, c, u.luma, u.left, u.above);
        if (fmt != 0) {
            try a.decision(&c.chroma_mode, u.index != 0);
            if (u.index != 0) try a.bypassBits(u.index - 1, 2);
        }
        var parent = [_]bool{ true, true };
        if (depth == 1 and fmt != 0) {
            for (&parent, 0..) |*flag, k| {
                flag.* = false;
                for (&u.groups) |*g| flag.* = flag.* or g.present[1 + k];
                try a.decision(&c.cbf_chroma[0], flag.*);
            }
        }
        for (u.groups[0..u.count()]) |*g| {
            try g.emit(a, c, fmt, depth, parent, u.luma, u.chroma);
        }
    }
};

const Search = struct {
    height: usize,
    planes: [3]Window = undefined,
    fmt: u32,
    lambda: u64,
    left: [2]u8 = @splat(1),
    top: [2]u8 = @splat(1),

    fn components(s: *Search) []Window {
        return s.planes[0..if (s.fmt == 0) @as(usize, 1) else 3];
    }

    fn chroma(s: *Search, u: *Unit, index: u8) u64 {
        u.index = index;
        u.chroma = intra.chromaPrediction(u.luma, s.fmt, index);
        return u.evaluate(&s.planes[1], 1, u.chroma) + u.evaluate(&s.planes[2], 2, u.chroma);
    }

    fn choose(s: *Search, r: Region, state: *Trial, u: *Unit) !void {
        const row = (r.y / 8) % 2;
        const col = (r.x / 8) % 2;
        u.* = .{ .area = r, .left = s.left[row], .above = s.top[col], .bypass = s.planes[0].qp == null };
        var best: u64 = std.math.maxInt(u64);
        var mode: u8 = 0;
        // Search luma first, then all five chroma syntax choices with
        // that luma direction fixed. Every trial starts at the same state.
        for (0..35) |m| {
            var candidate = state.*;
            u.luma = @intCast(m);
            candidate.sse += u.evaluate(&s.planes[0], 0, u.luma);
            try u.emit(&candidate.a, &candidate.c, 0);
            const cost = candidate.cost(s.lambda);
            if (cost < best) {
                best = cost;
                mode = u.luma;
            }
        }
        u.luma = mode;
        state.sse += u.evaluate(&s.planes[0], 0, mode);
        if (s.fmt != 0) {
            best = std.math.maxInt(u64);
            var index: u8 = 0;
            for (0..5) |i| {
                var candidate = state.*;
                candidate.sse += s.chroma(u, @intCast(i));
                try u.emit(&candidate.a, &candidate.c, s.fmt);
                const cost = candidate.cost(s.lambda);
                if (cost < best) {
                    best = cost;
                    index = @intCast(i);
                }
            }
            state.sse += s.chroma(u, index);
        }
        try u.emit(&state.a, &state.c, s.fmt);
        @memset(s.left[row..][0 .. r.size / 8], mode);
        @memset(s.top[col..][0 .. r.size / 8], mode);
    }

    fn tree(s: *Search, a: *write.Arithmetic, c: *Contexts, r: Region, inc: usize) !bool {
        const p = s.planes[0].rec;
        const full = r.x + 16 <= p.width and r.y + 16 <= s.height;
        const start = Trial{ .a = .{ .range = a.range }, .c = c.* };
        var whole = start;
        var parent: Unit = undefined;
        if (full) {
            const left = s.left;
            try whole.a.decision(&whole.c.split_cu[inc], false);
            try s.choose(r, &whole, &parent);
            // Split trials must not see any of the parent's reconstruction.
            for (s.components()) |*w| w.clear(r);
            s.left = left;
            s.top = @splat(1);
        }
        var split = start;
        if (full) try split.a.decision(&split.c.split_cu[inc], true);
        var units: [4]Unit = undefined;
        var n: usize = 0;
        for (0..4) |i| {
            const child = r.child(i);
            if (child.x >= p.width or child.y >= s.height) continue;
            try s.choose(child, &split, &units[n]);
            n += 1;
        }
        const divide = !full or split.cost(s.lambda) < whole.cost(s.lambda);
        if (full) try a.decision(&c.split_cu[inc], divide);
        if (divide) {
            for (units[0..n]) |*u| try u.emit(a, c, s.fmt);
        } else {
            _ = parent.evaluate(&s.planes[0], 0, parent.luma);
            if (s.fmt != 0) _ = s.chroma(&parent, parent.index);
            s.left = @splat(parent.luma);
            try parent.emit(a, c, s.fmt);
        }
        return divide;
    }
};

pub fn picture(stream: *write.Stream, pic: Picture, l: enc.Layout, qp: ?i32, offset: i32) !void {
    var a = write.Arithmetic{ .stream = stream };
    var c = Contexts.init(qp orelse 26);
    var search = Search{ .height = l.height, .fmt = l.format, .lambda = multiplier(qp, pic.y.depth) };
    const yn: usize = 17 * l.width;
    const cn = if (l.format == 0) 0 else (16 / l.dy + 1) * (l.width / l.dx);
    const buf = try stream.allocator.alloc(u16, yn + 2 * cn);
    defer stream.allocator.free(buf);
    const src = [_]?Plane{ pic.y, pic.cb, pic.cr };
    for (search.components(), 0..) |*w, k| {
        const dx = if (k == 0) 1 else l.dx;
        const dy = if (k == 0) 1 else l.dy;
        const width = l.width / dx;
        const depth = pic.y.depth;
        w.* = .{
            .src = src[k].?,
            .dx = dx,
            .dy = dy,
            .rec = .{
                .samples = if (k == 0) buf[0..yn] else buf[yn + (k - 1) * cn ..][0..cn],
                .width = width,
                .height = 16 / dy + 1,
                .stride = width,
                .depth = depth,
            },
            .qp = if (qp) |q| switch (k) {
                0 => @as(u32, @intCast(q)) + 6 * (depth - 8),
                else => transform.chromaQp(q, offset, depth, l.format),
            } else null,
        };
    }
    // Split context crosses CTU rows. The luma MPM above a CTU is DC.
    var above: [4096]bool = @splat(false);
    var y: usize = 0;
    while (y < l.height) : (y += 16) {
        for (search.components()) |*w| w.beginRow(y == 0);
        var left = false;
        search.left = @splat(1);
        var x: usize = 0;
        while (x < l.width) : (x += 16) {
            search.top = @splat(1);
            const inc = @as(usize, @intFromBool(left)) + @intFromBool(above[x / 16]);
            left = try search.tree(&a, &c, .{ .x = x, .y = y, .size = 16 }, inc);
            above[x / 16] = left;
            try a.terminate(x + 16 >= l.width and y + 16 >= l.height);
        }
    }
}

test "all 35 luma modes and five chroma choices are selectable" {
    // Extend random boundaries with each predictor. The matching mode
    // produces no residuals. For horizontal luma, explicit horizontal
    // is replaced by direction 34.
    var src: [3][24 * 16]u16 = undefined;
    var rec: [3][24 * 17]u16 = undefined;
    var s = Search{ .height = 16, .fmt = 3, .lambda = multiplier(null, 10) };
    var rng = std.Random.DefaultPrng.init(391);
    for (s.components(), 0..) |*w, k| {
        for (&rec[k]) |*v| v.* = rng.random().int(u10);
        w.* = .{
            .src = .{ .samples = &src[k], .width = 24, .height = 16, .stride = 24, .depth = 10 },
            .rec = .{ .samples = &rec[k], .width = 24, .height = 17, .stride = 24, .depth = 10 },
            .dx = 1,
            .dy = 1,
            .qp = null,
        };
    }
    const area = Region{ .x = 8, .y = 0, .size = 8 };
    for (0..35) |m| {
        const luma: u8 = @intCast(m);
        const choices = [_]u8{ 10, 0, 26, 34, 1 };
        const modes: []const u8 = if (luma == 10) &choices else &.{luma};
        for (modes, 0..) |mode, index| {
            for (s.components(), 0..) |*w, k| {
                w.clear(area);
                for (0..4) |i| {
                    predict.reconstruct(w.rec, .{ .left = 0, .top = 0, .right = 24, .bottom = 17 }, 8 + 4 * (i % 2), 1 + 4 * (i / 2), 4, if (k == 0) luma else mode, k == 0, false, false, null);
                }
                for (0..8) |j| @memcpy(w.src.row(j)[8..16], w.rec.row(j + 1)[8..16]);
            }
            s.left = @splat(1);
            s.top = @splat(1);
            var state = Trial{ .a = .{ .range = 510 }, .c = Contexts.init(26) };
            var u: Unit = undefined;
            try s.choose(area, &state, &u);
            try std.testing.expectEqual(luma, u.luma);
            try std.testing.expect(!u.groups[0].present[0]);
            try std.testing.expectEqual(mode, u.chroma);
            try std.testing.expectEqual(index, u.index);
        }
    }
}
