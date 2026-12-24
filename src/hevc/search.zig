//! Exhaustive intra directions and adaptive coding and transform trees.
//! Trial coding copies CABAC models and interval width, never output bytes.
const std = @import("std");
const affinity = @import("affinity.zig");
const builtin = @import("builtin");
const residual = @import("residual.zig");
const enc = @import("encode.zig");
const write = @import("write.zig");
const intra = @import("intra.zig");
const predict = @import("predict.zig");
const simd = @import("simd.zig");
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

    id: usize = 0,
    off: usize = 0,

    fn log(r: Region) u32 {
        return @ctz(r.size);
    }

    fn child(r: Region, i: usize) Region {
        const h = r.size / 2;
        return .{ .x = r.x + h * (i % 2), .y = r.y + h * (i / 2), .size = h, .id = 4 * r.id + 1 + i, .off = r.off + i * h * h };
    }
};

// Within a CTU, position and size identify the source samples. A block
// can be reused across mode pairs only if its direction and the entire
// prediction perimeter also match. Never cache the CABAC state or rate.
const BlockCache = struct {
    // One 32x32 raster of disjoint blocks per size. The two reference
    // edges need at most 4*n samples, which fit in n*n for n >= 4.
    const Entry = struct {
        sse: u64,
        corner: u16,
        coded: bool,
    };
    modes: [85]u8,
    entries: [85]Entry,
    edges: [4096]u16,
    samples: [4096]u16,
    levels: [4096]i16,

    fn reset(cache: *BlockCache) void {
        @memset(&cache.modes, 255);
    }

    fn evaluate(cache: *BlockCache, w: *Window, x: usize, y: usize, n: usize, mode: u8, luma: bool, coeff: []i16, coded: *bool) u64 {
        const p = w.rec;
        const v = 1 + y % (32 / w.dy);
        const log: u5 = @intCast(@ctz(n));
        const side = @as(usize, 32) >> log;
        const pos = ((y % 32) >> log) * side + ((x % 32) >> log);
        const id = (side * side - 1) / 3 + pos;
        const off = (@as(usize, log) - 2) * 1024 + pos * n * n;
        const entry = &cache.entries[id];
        const corner = if (x == 0) predict.unavailable else p.row(v - 1)[x - 1];
        const top = p.row(v - 1)[x..][0..@min(2 * n, p.width - x)];
        const left = cache.edges[off + 2 * n ..][0..if (x == 0) 0 else @min(2 * n, p.height - v)];
        const above = cache.edges[off..][0..top.len];
        const samples = cache.samples[off..][0 .. n * n];
        const levels = cache.levels[off..][0 .. n * n];
        if (cache.modes[id] == mode and entry.corner == corner and std.mem.eql(u16, above, top)) {
            for (left, 0..) |value, j| {
                if (value != p.row(v + j)[x - 1]) break;
            } else {
                coded.* = entry.coded;
                if (entry.coded) @memcpy(coeff, levels);
                for (0..n) |j| @memcpy(p.row(v + j)[x..][0..n], samples[j * n ..][0..n]);
                return entry.sse;
            }
        }
        const sse = w.compute(x, y, n, mode, luma, coeff, coded);
        cache.modes[id] = mode;
        entry.* = .{ .corner = corner, .sse = sse, .coded = coded.* };
        @memcpy(above, top);
        for (left, 0..) |*value, j| value.* = p.row(v + j)[x - 1];
        if (coded.*) @memcpy(levels, coeff);
        for (0..n) |j| @memcpy(samples[j * n ..][0..n], p.row(v + j)[x..][0..n]);
        return sse;
    }
};

// Each component retains the preceding row of boundary samples plus
// one CTU row. Unvisited positions, including the right and lower
// extensions of a prediction perimeter, use the decoder's sentinel.
const Window = struct {
    src: Plane,
    source_x: usize = 0,
    rec: Plane,
    dx: usize,
    dy: usize,
    qp: ?u32,
    cache: []BlockCache = &.{},

    fn beginRow(w: *Window, first: bool) void {
        const row = w.rec.row(0);
        if (first) @memset(row, predict.unavailable) else @memcpy(row, w.rec.row(w.rec.height - 1));
        @memset(w.rec.samples[w.rec.stride..], predict.unavailable);
    }

    fn clear(w: *Window, r: Region) void {
        const x = r.x / w.dx;
        const y = 1 + (r.y % 32) / w.dy;
        const end = @min(w.rec.width, x + r.size / w.dx);
        for (0..r.size / w.dy) |i| @memset(w.rec.row(y + i)[x..end], predict.unavailable);
    }

    fn block(w: *Window, x: usize, y: usize, n: usize, mode: u8, luma: bool, coeff: []i16, coded: *bool) u64 {
        if (w.cache.len == 0) return w.compute(x, y, n, mode, luma, coeff, coded);
        // Luma directions run consecutively. Keep the four recurring
        // explicit chroma directions separate from other derived modes.
        const slot: usize = if (luma) 0 else switch (mode) {
            0 => 0,
            1 => 1,
            10 => 2,
            26 => 3,
            else => 4,
        };
        return w.cache[slot].evaluate(w, x, y, n, mode, luma, coeff, coded);
    }

    fn compute(w: *Window, x: usize, y: usize, n: usize, mode: u8, luma: bool, coeff: []i16, coded: *bool) u64 {
        if (n == 4) return w.residualBlock(@min(4, simd.lanes), x, y, n, mode, luma, coeff, coded);
        return w.residualBlock(simd.lanes, x, y, n, mode, luma, coeff, coded);
    }

    fn residualBlock(w: *Window, comptime width: usize, x: usize, y: usize, n: usize, mode: u8, luma: bool, coeff: []i16, coded: *bool) u64 {
        const V = @Vector(width, i32);
        const p = w.rec;
        const sx = w.source_x + x;
        const v = 1 + y % (32 / w.dy);
        predict.reconstruct(p, .{ .left = 0, .top = 0, .right = p.width, .bottom = p.height }, x, v, n, mode, luma, w.dx == 1, false, null);
        var nonzero: V = @splat(0);
        for (0..n) |j| {
            const src = w.src.row(@min(y + j, w.src.height - 1));
            const pred = p.row(v + j)[x..][0..n];
            var i: usize = 0;
            while (i < n) : (i += width) {
                const target = simd.source(width, src, sx + i);
                const pixels: @Vector(width, u16) = pred[i..][0..width].*;
                const diff = target - @as(V, @intCast(pixels));
                nonzero |= diff;
                coeff[n * j + i ..][0..width].* = @as(@Vector(width, i16), @intCast(diff));
                if (w.qp == null) pred[i..][0..width].* = @as(@Vector(width, u16), @intCast(target));
            }
        }
        coded.* = @reduce(.Or, nonzero) != 0;
        const q = w.qp orelse return 0;
        if (!coded.*) return 0;
        transform.quantize(coeff, n, q, p.depth, luma);
        coded.* = !std.mem.allEqual(i16, coeff, 0);
        var scratch: [1024]i16 = undefined;
        const recon = scratch[0 .. n * n];
        @memcpy(recon, coeff);
        if (coded.*) transform.inverse(recon, n, q, p.depth, luma, false, null);
        const peak = (@as(i32, 1) << @intCast(p.depth)) - 1;
        var sse: u64 = 0;
        for (0..n) |j| {
            const dst = p.row(v + j)[x..][0..n];
            const visible = if (y + j < w.src.height) w.src.width -| sx else 0;
            var i: usize = 0;
            while (i < n) : (i += width) {
                const pred: @Vector(width, u16) = dst[i..][0..width].*;
                const delta: @Vector(width, i16) = recon[j * n + i ..][0..width].*;
                const decoded = simd.clip(width, @as(V, @intCast(pred)) + @as(V, @intCast(delta)), peak);
                dst[i..][0..width].* = decoded;
                if (i >= visible) continue;
                const src = w.src.row(y + j);
                if (i + width <= visible) {
                    const diff = simd.source(width, src, sx + i) - @as(V, @intCast(decoded));
                    // Eight squared 12-bit errors fit in i32. A block can exceed u32.
                    sse += @intCast(@reduce(.Add, diff * diff));
                } else {
                    for (i..visible) |k| {
                        const diff = @as(i32, src[sx + k]) - dst[k];
                        sse += @intCast(diff * diff);
                    }
                }
            }
        }
        return sse;
    }
};

// The 21 possible internal nodes of a 32 -> 4 quadtree fit in a word.
// Coefficients occupy disjoint Morton intervals at the selected leaves.
const Unit = struct {
    left: u8,
    above: u8,
    bypass: bool,
    luma: u8 = 1,
    chroma: u8 = 1,
    index: u8 = 0,
    splits: u32 = 0,

    fn split(u: Unit, r: Region) bool {
        return r.size > 4 and u.splits & (@as(u32, 1) << @intCast(r.id)) != 0;
    }

    fn header(u: Unit, r: Region, a: anytype, c: *Contexts, fmt: u32) !void {
        if (u.bypass) try a.decision(&c.transquant_bypass, true);
        if (r.size == 8) try a.decision(&c.part_mode, true);
        try enc.modeBits(a, c, u.luma, u.left, u.above);
        if (fmt != 0) {
            try a.decision(&c.chroma_mode, u.index != 0);
            if (u.index != 0) try a.bypassBits(u.index - 1, 2);
        }
    }
};

const Flags = struct {
    y: bool = false,
    uv: [2][2]bool = .{ .{ false, false }, .{ false, false } },

    fn present(f: Flags, k: usize) bool {
        return f.uv[k][0] or f.uv[k][1];
    }
    fn include(f: *Flags, child: Flags) void {
        for (0..2) |k| f.uv[k][0] = f.uv[k][0] or child.present(k);
    }

    fn emitPrefix(f: Flags, a: anytype, c: *Contexts, fmt: u32, log: u32, depth: usize, split: bool, parent: [2]bool) !void {
        if (log > 2) try a.decision(&c.split_transform[5 - log], split);
        const color = fmt != 0 and (log > 2 or fmt == 3);
        if (color) for (parent, 0..) |enabled, k| {
            if (!enabled) continue;
            try a.decision(&c.cbf_chroma[depth], f.uv[k][0]);
            if (fmt == 2 and (!split or log == 3)) try a.decision(&c.cbf_chroma[depth], f.uv[k][1]);
        };
    }
};

const Tree = struct {
    flags: [85]Flags = @splat(.{}),
    coeff: [3][1024]i16 = undefined,

    fn luma(t: *Tree, w: *Window, r: Region, u: Unit) u64 {
        if (u.split(r)) {
            var d: u64 = 0;
            for (0..4) |i| d += t.luma(w, r.child(i), u);
            return d;
        }
        return w.block(r.x, r.y, r.size, u.luma, true, t.coeff[0][r.off..][0 .. r.size * r.size], &t.flags[r.id].y);
    }

    fn chroma(t: *Tree, planes: *[3]Window, r: Region, u: Unit) u64 {
        const f = &t.flags[r.id];
        f.uv = (Flags{}).uv;
        var d: u64 = 0;
        // Subsampled chroma stops at the 8x8 luma node.
        if (u.split(r) and r.size > 4 * planes[1].dx) {
            for (0..4) |i| {
                const child = r.child(i);
                d += t.chroma(planes, child, u);
                f.include(t.flags[child.id]);
            }
        } else {
            for (planes[1..], 0..) |*w, k| {
                const n = r.size / w.dx;
                for (0..w.dx / w.dy) |i| {
                    const off = r.off + i * n * n;
                    d += w.block(r.x / w.dx, r.y / w.dy + i * n, n, u.chroma, false, t.coeff[1 + k][off..][0 .. n * n], &f.uv[k][i]);
                }
            }
        }
        return d;
    }

    fn emit(t: *const Tree, r: Region, u: Unit, a: anytype, c: *Contexts, fmt: u32, depth: usize, parent: [2]bool) std.mem.Allocator.Error!void {
        try t.emitNode(r, u, a, c, fmt, depth, parent);
        if (fmt == 0 or (r.size == 4 and fmt != 3)) return;
        if (u.split(r) and (r.size != 8 or fmt == 3)) return;
        try t.emitChroma(r, u, a, c, fmt);
    }

    fn emitNode(t: *const Tree, r: Region, u: Unit, a: anytype, c: *Contexts, fmt: u32, depth: usize, parent: [2]bool) std.mem.Allocator.Error!void {
        const log = r.log();
        const split = u.split(r);
        const f = t.flags[r.id];
        try f.emitPrefix(a, c, fmt, log, depth, split, parent);
        if (split) {
            for (0..4) |i| try t.emit(r.child(i), u, a, c, fmt, depth + 1, .{ f.present(0), f.present(1) });
        } else {
            try a.decision(&c.cbf_luma[@intFromBool(depth == 0)], f.y);
            if (f.y) try residual.encode(a, c, log, false, if (log < 4) u.luma else 0, t.coeff[0][r.off..][0 .. r.size * r.size]);
        }
    }

    fn emitChroma(t: *const Tree, r: Region, u: Unit, a: anytype, c: *Contexts, fmt: u32) !void {
        const f = t.flags[r.id];
        const log = r.log();
        const cl = if (fmt == 3) log else log - 1;
        const area = @as(usize, 1) << @intCast(2 * cl);
        for (f.uv, 1..) |pair, k| for (pair, 0..) |coded, i| {
            if (coded) try residual.encode(a, c, cl, true, if (log < 4) u.chroma else 0, t.coeff[k][r.off + i * area ..][0..area]);
        };
    }
};

const Boundary = struct {
    modes: [4]u8 = @splat(1),
    depths: [4]u8 = @splat(0),

    fn update(b: *Boundary, start: usize, r: Region, mode: u8) void {
        @memset(b.modes[start..][0 .. r.size / 8], mode);
        @memset(b.depths[start..][0 .. r.size / 8], @intCast(5 - r.log()));
    }
};

const State = struct {
    trial: Trial,
    left: Boundary = .{},
    top: Boundary = .{},
};

const Decision = struct {
    inc: ?usize,
    unit: ?Unit = null,
};

const Search = struct {
    height: usize,
    planes: [3]Window = undefined,
    fmt: u32,
    lambda: u64,
    scratch: Tree = .{},
    plan: [21]Decision = undefined,
    pool: ?*Pool = null,

    fn components(s: *Search) []Window {
        return s.planes[0..if (s.fmt == 0) @as(usize, 1) else 3];
    }

    fn attachCaches(s: *Search, allocator: std.mem.Allocator) ![]BlockCache {
        const caches = try allocator.alloc(BlockCache, if (s.fmt == 0) 1 else 1 + 2 * 5);
        s.planes[0].cache = caches[0..1];
        if (s.fmt != 0) {
            s.planes[1].cache = caches[1..6];
            s.planes[2].cache = caches[6..11];
        }
        return caches;
    }

    fn clear(s: *Search, r: Region) void {
        for (s.components()) |*w| w.clear(r);
    }

    fn restore(s: *Search, r: Region, u: Unit) void {
        s.clear(r);
        _ = s.scratch.luma(&s.planes[0], r, u);
        if (s.fmt != 0) _ = s.scratch.chroma(&s.planes, r, u);
    }

    // Each trial starts with the same references and entropy state. Chroma
    // follows the luma tree until it reaches the minimum transform size.
    fn partition(s: *Search, r: Region, u: *Unit, state: *Trial, depth: usize, ceiling: u64) !void {
        const t = &s.scratch;
        const color = s.fmt == 3 or (s.fmt != 0 and r.size >= 8);
        const shared = color and r.size == 8 and s.fmt != 3;
        var leaf = state.*;
        leaf.sse += t.luma(&s.planes[0], r, u.*);
        const chroma_sse = if (color) t.chroma(&s.planes, r, u.*) else 0;
        leaf.sse += chroma_sse;
        try t.emit(r, u.*, &leaf.a, &leaf.c, s.fmt, depth, @splat(true));
        if (r.size == 4) {
            state.* = leaf;
            return;
        }

        const saved = u.splits;
        u.splits |= @as(u32, 1) << @intCast(r.id);
        var split = state.*;
        const f = &t.flags[r.id];
        // Parent CBFs precede their children in CABAC. Keep both planes
        // enabled during descent, then replay if a plane was entirely zero.
        var prefix = Flags{};
        if (shared) {
            // Both alternatives use the very same chroma samples and
            // coefficients, coded after the fourth 4x4 luma child.
            s.planes[0].clear(r);
            split.sse += chroma_sse;
            prefix = f.*;
        } else {
            s.clear(r);
            f.* = .{};
            prefix.uv = .{ .{ true, false }, .{ true, false } };
        }
        try prefix.emitPrefix(&split.a, &split.c, s.fmt, r.log(), depth, true, @splat(true));
        const limit = @min(ceiling, leaf.cost(s.lambda));
        for (0..4) |i| {
            // Distortion and rate cannot decrease once the split prefix is
            // final. Until both chroma flags are known, replay can lower
            // the rate, so do not prune or pass a bound to the child.
            const fixed = !color or shared or (f.present(0) and f.present(1));
            if (fixed and split.cost(s.lambda) >= limit) break;
            const child = r.child(i);
            try s.partition(child, u, &split, depth + 1, if (fixed) limit else std.math.maxInt(u64));
            if (color and !shared) f.include(t.flags[child.id]);
        }
        if (shared) {
            try t.emitChroma(r, u.*, &split.a, &split.c, s.fmt);
        } else if (color and (!f.present(0) or !f.present(1))) {
            split.a = state.a;
            split.c = state.c;
            try t.emit(r, u.*, &split.a, &split.c, s.fmt, depth, @splat(true));
        }
        if (split.cost(s.lambda) < limit) {
            state.* = split;
        } else {
            u.splits = saved;
            // Only a parent needs the winning samples for its next child.
            // choose restores the overall winner after all root trials.
            state.* = leaf;
            if (depth == 0) return;
            if (shared) {
                _ = t.luma(&s.planes[0], r, u.*);
            } else s.restore(r, u.*);
        }
    }

    // For subsampled 8x8 units chroma never splits. Schedule both
    // luma trees once per direction, reusing their coefficients across
    // chroma choices. Keep the syntax order when resolving equal costs.
    fn direction8(s: *Search, job: *const Job, r: Region, mode: u8, ceiling: u64) !?Result {
        const headers = &job.headers[job.class(mode)];
        var u = Unit{ .left = job.left, .above = job.above, .bypass = s.planes[0].qp == null, .luma = mode };
        var leaves: [5]*const ChromaLeaf = undefined;
        // Each direction has the four shared modes and at most one
        // extra mode (derived or the replacement for a duplicate).
        var local: ?ChromaLeaf = null;
        var modes: [5]u8 = undefined;
        for (&leaves, &modes, 0..) |*leaf, *chroma, i| {
            chroma.* = intra.chromaPrediction(mode, s.fmt, @intCast(i));
            leaf.* = job.chromaLeaf(chroma.*) orelse blk: {
                std.debug.assert(local == null);
                local = ChromaLeaf.prepare(s, r, chroma.*);
                break :blk &local.?;
            };
        }
        var winner: ?Result = null;
        const t = &s.scratch;
        for ([_]bool{ false, true }) |split| {
            if (split) u.splits = @as(u32, 1) << @intCast(r.id);
            s.planes[0].clear(r);
            const luma_sse = t.luma(&s.planes[0], r, u);
            var previous: ?*const ChromaLeaf = null;
            var explicit: Trial = undefined;
            for (leaves, modes, 0..) |leaf, chroma, i| {
                u.index = @intCast(i);
                u.chroma = chroma;
                var trial = headers[@intFromBool(i != 0)];
                // Split trials can displace an equal-cost unsplit
                // trial only at an earlier chroma syntax index.
                const limit = if (winner) |w| w.trial.cost(s.lambda) +| @intFromBool(i < w.unit.index) else ceiling;
                // Explicit indices have identical mode headers. Matching
                // chroma flags give identical CABAC state through luma.
                t.flags[r.id].uv = leaf.flags;
                if (previous != null and std.meta.eql(previous.?.flags, leaf.flags)) {
                    trial = explicit;
                } else {
                    try t.emitNode(r, u, &trial.a, &trial.c, s.fmt, 0, @splat(true));
                    if (i != 0) {
                        previous = leaf;
                        explicit = trial;
                    }
                }
                trial.sse += luma_sse + leaf.sse;
                if (trial.cost(s.lambda) >= limit) continue;
                leaf.copy(t, r, false);
                try t.emitChroma(r, u, &trial.a, &trial.c, s.fmt);
                if (trial.cost(s.lambda) < limit) winner = .{ .unit = u, .trial = trial };
            }
        }
        return winner;
    }

    fn evaluate(s: *Search, job: *Job, r: Region, comptime parallel: bool) std.mem.Allocator.Error!?Result {
        const count: usize = if (s.fmt == 0) 1 else 5;
        var best: u64 = std.math.maxInt(u64);
        var winner: ?Result = null;
        // Claim a complete luma direction so all its chroma choices use
        // the same private prediction cache. Claims increase per worker.
        var m: usize = 0;
        while (m < 35) : (m += 1) {
            if (parallel) {
                m = job.next.fetchAdd(1, .monotonic);
                if (m >= 35) break;
            }
            const mode: u8 = @intCast(m);
            // A different worker may have evaluated a later mode first.
            // Keep equal-cost alternatives eligible for serial tie-breaking.
            if (parallel and wide_atomics) best = @min(best, job.ceiling.load(.monotonic) +| 1);
            if (r.size == 8 and (s.fmt == 1 or s.fmt == 2)) {
                if (try s.direction8(job, r, mode, best)) |result| {
                    best = result.trial.cost(s.lambda);
                    winner = result;
                    if (parallel and wide_atomics) _ = job.ceiling.fetchMin(best, .monotonic);
                }
                continue;
            }
            const headers = &job.headers[job.class(mode)];
            for (0..count) |i| {
                var candidate = headers[@intFromBool(i != 0)];
                if (candidate.cost(s.lambda) >= best) continue;
                var choice = Unit{
                    .left = job.left,
                    .above = job.above,
                    .bypass = s.planes[0].qp == null,
                    .luma = mode,
                    .index = @intCast(i),
                };
                if (s.fmt != 0) choice.chroma = intra.chromaPrediction(mode, s.fmt, choice.index);
                s.clear(r);
                try s.partition(r, &choice, &candidate, 0, best);
                const cost = candidate.cost(s.lambda);
                if (cost < best) {
                    best = cost;
                    winner = .{ .unit = choice, .trial = candidate };
                    if (parallel and wide_atomics) _ = job.ceiling.fetchMin(cost, .monotonic);
                }
            }
        }
        return winner;
    }

    fn choose(s: *Search, r: Region, state: *State) !Unit {
        const row = (r.y / 8) % 4;
        const col = (r.x / 8) % 4;
        var job = try Job.init(s, r, state.trial, state.left.modes[row], state.top.modes[col]);
        const result = if (s.pool) |pool| try pool.search(&job, r) else try s.evaluate(&job, r, false);
        const best = result.?;
        state.trial = best.trial;
        const u = best.unit;
        s.restore(r, u);
        state.left.update(row, r, u.luma);
        state.top.update(col, r, u.luma);
        return u;
    }

    fn inside(s: *Search, r: Region) bool {
        return r.x < s.planes[0].rec.width and r.y < s.height;
    }

    fn tree(s: *Search, state: *State, r: Region) !void {
        const entry = &s.plan[r.id];
        entry.* = .{ .inc = null };
        if (r.size == 8) {
            entry.unit = try s.choose(r, state);
            return;
        }
        var whole = state.*;
        var unit: Unit = undefined;
        const full = r.x + r.size <= s.planes[0].rec.width and r.y + r.size <= s.height;
        if (full) {
            const depth = 5 - r.log();
            const inc = @as(usize, @intFromBool(state.left.depths[r.y / 8 % 4] > depth)) + @intFromBool(state.top.depths[r.x / 8 % 4] > depth);
            entry.inc = inc;
            try whole.trial.a.decision(&whole.trial.c.split_cu[inc], false);
            unit = try s.choose(r, &whole);
            s.clear(r);
            try state.trial.a.decision(&state.trial.c.split_cu[inc], true);
        }
        for (0..4) |i| {
            const child = r.child(i);
            if (s.inside(child)) try s.tree(state, child);
        }
        if (full and whole.trial.cost(s.lambda) <= state.trial.cost(s.lambda)) {
            state.* = whole;
            entry.unit = unit;
            s.restore(r, unit);
        }
    }

    // Only the compact decisions survive trials. Regenerate coefficients
    // in coding order so the CTU needs just one shared scratch buffer.
    fn replay(s: *Search, a: *write.Arithmetic, c: *Contexts, r: Region) !void {
        const entry = s.plan[r.id];
        if (entry.inc) |inc| try a.decision(&c.split_cu[inc], entry.unit == null);
        if (entry.unit) |u| {
            s.restore(r, u);
            try u.header(r, a, c, s.fmt);
            try s.scratch.emit(r, u, a, c, s.fmt, 0, @splat(true));
        } else {
            for (0..4) |i| {
                const child = r.child(i);
                if (s.inside(child)) try s.replay(a, c, child);
            }
        }
    }
};

// An 8x8 subsampled CU has one chroma leaf even when luma splits.
// Its samples are never references for another chroma leaf in this CU.
// Share the four recurring directions across workers, but always price
// the coefficients against the candidate's own CABAC state.
const ChromaLeaf = struct {
    sse: u64,
    flags: [2][2]bool,
    coeff: [2][32]i16 = undefined,

    fn prepare(s: *Search, r: Region, mode: u8) ChromaLeaf {
        for (s.planes[1..]) |*w| w.clear(r);
        const u = Unit{ .left = 0, .above = 0, .bypass = false, .chroma = mode };
        const sse = s.scratch.chroma(&s.planes, r, u);
        var leaf = ChromaLeaf{ .sse = sse, .flags = s.scratch.flags[r.id].uv };
        leaf.copy(&s.scratch, r, true);
        return leaf;
    }

    fn copy(leaf: anytype, t: *Tree, r: Region, comptime save: bool) void {
        for (leaf.flags, 0..) |pair, k| for (pair, 0..) |coded, i| {
            if (!coded) continue;
            const off = 16 * i;
            const block = t.coeff[k + 1][r.off + off ..][0..16];
            const stored = leaf.coeff[k][off..][0..16];
            if (save) @memcpy(stored, block) else @memcpy(block, stored);
        };
    }
};

const wide_atomics = @bitSizeOf(usize) >= 64;

const Job = struct {
    left: u8,
    above: u8,
    mpm: [3]u8,
    headers: [3][2]Trial = undefined,
    chroma: [4]ChromaLeaf = undefined,
    next: std.atomic.Value(usize) = .init(0),
    ceiling: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),

    fn class(job: *const Job, mode: u8) usize {
        if (mode == job.mpm[0]) return 0;
        return if (mode == job.mpm[1] or mode == job.mpm[2]) 1 else 2;
    }

    const recurring = [_]u8{ 0, 1, 10, 26 };

    fn chromaLeaf(job: *const Job, mode: u8) ?*const ChromaLeaf {
        inline for (recurring, 0..) |m, i| if (mode == m) return &job.chroma[i];
        return null;
    }

    // Rate trials count bypass bins independently of their values. The
    // first MPM, other MPMs and non-MPMs have distinct lengths. Chroma
    // adds only two possibilities: derived or explicit.
    fn init(s: *Search, r: Region, start: Trial, left: u8, above: u8) !Job {
        var job = Job{ .left = left, .above = above, .mpm = intra.candidates(left, above) };
        var other: u8 = 0;
        while (job.class(other) != 2) other += 1;
        for (&job.headers, [3]u8{ job.mpm[0], job.mpm[1], other }) |*pair, mode| {
            for (pair, 0..) |*trial, i| {
                if (i == 1 and s.fmt == 0) break;
                const unit = Unit{ .left = left, .above = above, .luma = mode, .index = @intCast(i), .bypass = s.planes[0].qp == null };
                trial.* = start;
                try unit.header(r, &trial.a, &trial.c, s.fmt);
            }
        }
        if (r.size == 8 and (s.fmt == 1 or s.fmt == 2)) {
            for (&job.chroma, recurring) |*leaf, mode| leaf.* = ChromaLeaf.prepare(s, r, mode);
        }
        return job;
    }
};

const Result = struct {
    unit: Unit,
    trial: Trial,

    fn before(a: Result, b: Result, lambda: u64) bool {
        const x = a.trial.cost(lambda);
        const y = b.trial.cost(lambda);
        if (x != y) return x < y;
        if (a.unit.luma != b.unit.luma) return a.unit.luma < b.unit.luma;
        return a.unit.index < b.unit.index;
    }
};

// Track participation per CU size. A helper that joins while directions
// remain is evidence of useful capacity even when the caller later waits.
// Leave one spare slot for a delayed wake and for recovery.
const Schedule = struct {
    limit: usize,
    target: usize,
    samples: u8 = 0,
    peak: usize = 0,

    fn init(limit: usize) Schedule {
        return .{ .limit = limit, .target = limit };
    }

    fn budget(self: *Schedule) usize {
        if (self.target == 0 and self.limit != 0) {
            self.samples += 1;
            if (self.samples == 8) {
                self.samples = 0;
                self.target = 1;
            }
        }
        return self.target;
    }

    fn observe(self: *Schedule, joined: usize) void {
        self.peak = @max(self.peak, joined);
        self.samples += 1;
        if (self.samples < 4) return;
        self.target = if (self.peak == 0) self.target / 2 else @min(self.limit, self.peak + 1);
        self.samples = 0;
        self.peak = 0;
    }
};

// A positive count offers result slots in descending order. The caller
// closes admission once the direction queue runs dry. A late wake can
// only claim a currently open slot, never a pointer to a retired job.
const Pool = struct {
    io: std.Io,
    parent: *Search,
    workers: []Worker = &.{},
    job: *Job = undefined,
    region: Region = undefined,
    schedules: [3]Schedule = undefined,
    available: std.atomic.Value(u32) = .init(0),

    const stopping = std.math.maxInt(u32);

    fn initSchedules(p: *Pool) void {
        for (&p.schedules, [_]usize{ 8, 16, 32 }) |*schedule, side| {
            schedule.* = Schedule.init(@min(threadLimit(side, p.parent.fmt) - 1, p.workers.len));
        }
    }

    fn search(p: *Pool, job: *Job, r: Region) !?Result {
        const s = p.parent;
        const schedule = &p.schedules[r.log() - 3];
        const count = schedule.budget();
        if (count == 0) return s.evaluate(job, r, false);

        p.submit(job, r, count);
        const local = s.evaluate(job, r, true);
        // Drain every claimed slot before propagating any trial error.
        const completed = p.finish(count);
        var joined: usize = 0;
        var result = try local;
        for (completed) |*slot| {
            joined += @intFromBool(slot.joined);
            const candidate = (try slot.result) orelse continue;
            if (result == null or candidate.before(result.?, s.lambda)) result = candidate;
        }
        schedule.observe(joined);
        return result;
    }

    fn submit(p: *Pool, job: *Job, r: Region, count: usize) void {
        p.job = job;
        p.region = r;
        p.available.store(@intCast(count), .release);
        p.io.futexWake(u32, &p.available.raw, @intCast(count));
    }

    fn claim(p: *Pool) ?*Worker {
        while (true) {
            const n = p.available.load(.monotonic);
            if (n == stopping) return null;
            if (n == 0) {
                p.io.futexWaitUncancelable(u32, &p.available.raw, 0);
                continue;
            }
            if (p.available.cmpxchgWeak(n, n - 1, .acquire, .monotonic) == null)
                return &p.workers[n - 1];
        }
    }

    fn finish(p: *Pool, count: usize) []Worker {
        const unused = p.available.swap(0, .monotonic);
        const claimed = p.workers[unused..count];
        for (claimed) |*slot| {
            slot.done.waitUncancelable(p.io);
            slot.done.reset();
        }
        return claimed;
    }

    fn stop(p: *Pool, allocator: std.mem.Allocator) void {
        if (builtin.single_threaded or p.workers.len == 0) return;
        p.available.store(stopping, .release);
        p.io.futexWake(u32, &p.available.raw, stopping);
        for (p.workers) |*worker| {
            worker.thread.join();
            allocator.free(worker.caches);
        }
    }
};

const Worker = struct {
    thread: std.Thread = undefined,
    // Completion slots are indexed by claim, independent of which
    // thread owns the private search scratch below.
    done: std.Io.Event = .unset,
    joined: bool = undefined,
    result: std.mem.Allocator.Error!?Result = undefined,
    search: Search,
    caches: []BlockCache = undefined,
    rows: [3][96 * 33]u16 = undefined,

    // Startup finishes before the first job, so the completion event
    // can also acknowledge a requested binding without another barrier.
    pin_failed: bool = false,

    fn run(w: *Worker, pool: *Pool, cpu: ?u16) void {
        if (cpu) |id| {
            affinity.pin(id) catch {
                w.pin_failed = true;
                w.done.set(pool.io);
                return;
            };
            w.done.set(pool.io);
        }
        while (pool.claim()) |slot| {
            // A worker may arrive after all 35 directions were claimed.
            const job = pool.job;
            slot.joined = job.next.load(.monotonic) < 35;
            slot.result = if (slot.joined)
                w.search.evaluate(job, w.prepare(pool.parent, pool.region), true)
            else
                null;
            slot.done.set(pool.io);
        }
    }

    fn prepare(w: *Worker, parent: *Search, r: Region) Region {
        // Rebase by whole CTUs so cache coordinates and Morton positions
        // remain stable. Include the left neighbor and upper-right extension.
        const base = (r.x / 32 * 32) -| 32;
        for (w.search.components(), parent.components()) |*dst, src| {
            const off = base / src.dx;
            // An edge tile can contain entire CTUs of replicated padding.
            // Keep source coordinates absolute for clipping and visible SSE.
            dst.source_x = off;
            dst.rec.width = @min(96 / src.dx, src.rec.width - off);
            // Every descendant reads at most twice the region extent
            // plus the upper-left corner. Keep the original plane bounds.
            const x = r.x / src.dx;
            const y = 1 + (r.y % 32) / src.dy;
            const left = x -| 1;
            const right = @min(src.rec.width, x + 2 * r.size / src.dx);
            const bottom = @min(src.rec.height, y + 2 * r.size / src.dy);
            // The caller is already searching the interior. Copy only
            // the immutable exterior. Each trial clears its own interior.
            @memcpy(dst.rec.row(y - 1)[left - off .. right - off], src.rec.row(y - 1)[left..right]);
            const end = x + r.size / src.dx;
            const last = y + r.size / src.dy;
            for (y..last) |j| {
                if (x != 0) dst.rec.row(j)[left - off] = src.rec.row(j)[left];
                @memcpy(dst.rec.row(j)[end - off .. right - off], src.rec.row(j)[end..right]);
            }
            for (last..bottom) |j| {
                @memcpy(dst.rec.row(j)[left - off .. right - off], src.rec.row(j)[left..right]);
            }
        }
        var local = r;
        local.x -= base;
        return local;
    }

    fn start(w: *Worker, pool: *Pool, allocator: std.mem.Allocator, cpu: ?u16) !bool {
        if (builtin.single_threaded) return false;
        const parent = pool.parent;
        w.* = .{ .search = .{ .fmt = parent.fmt, .height = parent.height, .lambda = parent.lambda } };
        for (w.search.components(), parent.components(), 0..) |*dst, src, k| {
            dst.* = src;
            dst.rec.samples = &w.rows[k];
            dst.rec.stride = 96;
        }
        w.caches = try w.search.attachCaches(allocator);
        w.thread = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, run, .{ w, pool, cpu }) catch {
            allocator.free(w.caches);
            return false;
        };
        return true;
    }
};

// Small units offer little work between barriers, especially for
// monochrome pictures with only one trial per direction.
fn threadLimit(side: usize, fmt: u32) usize {
    if (side < 16) return if (fmt == 0) 1 else 4;
    return 35;
}

fn threadCount(requested: u8, layout: enc.Layout, plan: ?*const affinity.Plan) usize {
    if (builtin.single_threaded) return 1;
    const limit = threadLimit(@min(layout.width, layout.height), layout.format);
    if (requested != 0) return @min(limit, requested, if (plan) |p| p.group.count() else limit);
    if (layout.width * layout.height < 32 * 32) return 1;
    return @min(limit, 7, if (plan) |p| p.automatic else std.Thread.getCpuCount() catch 1);
}

pub fn picture(stream: *write.Stream, pic: Picture, l: enc.Layout, qp: ?i32, offset: i32, threads: u8, plan: ?*const affinity.Plan) !void {
    const placement = plan orelse return encodePicture(stream, pic, l, qp, offset, threads, null);
    const original = try affinity.current();
    if (!placement.group.subsetOf(original)) return error.CpuNotAllowed;
    // Capture errors until all workers have joined and the original mask
    // has been restored, including on partial startup and allocation failure.
    const result = encodePicture(stream, pic, l, qp, offset, threads, placement);
    try affinity.restore(original);
    return result;
}

fn encodePicture(stream: *write.Stream, pic: Picture, l: enc.Layout, qp: ?i32, offset: i32, threads: u8, plan: ?*const affinity.Plan) !void {
    var a = write.Arithmetic{ .stream = stream };
    var c = Contexts.init(qp orelse 26);
    var search = Search{ .height = l.height, .fmt = l.format, .lambda = multiplier(qp, pic.y.depth) };
    const yn: usize = 33 * l.width;
    const cn = if (l.format == 0) 0 else (32 / l.dy + 1) * (l.width / l.dx);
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
                .height = 32 / dy + 1,
                .stride = width,
                .depth = depth,
            },
            .qp = if (qp) |q| switch (k) {
                0 => @as(u32, @intCast(q)) + 6 * (depth - 8),
                else => transform.chromaQp(q, offset, depth, l.format),
            } else null,
        };
    }
    const caches = try search.attachCaches(stream.allocator);
    defer stream.allocator.free(caches);
    // Use the threaded backend only for futex waits and wakes. No I/O
    // pool, signal handler installation or shared allocator is required.
    var events: std.Io.Threaded = .init_single_threaded;
    const workers = try stream.allocator.alloc(Worker, threadCount(threads, l, plan) - 1);
    defer stream.allocator.free(workers);
    var pool = Pool{ .parent = &search, .io = events.io() };
    defer pool.stop(stream.allocator);
    // Shared masks are inherited at spawn. In pinned mode each worker
    // binds itself, leaving the caller free to start the remaining workers.
    const pinned = plan != null and plan.?.pinned;
    if (plan) |p| if (!p.pinned) try affinity.bind(p.group);
    for (workers, 0..) |*worker, i| {
        const cpu = if (pinned) plan.?.pins[i + 1] else null;
        if (!try worker.start(&pool, stream.allocator, cpu)) break;
        pool.workers = workers[0 .. i + 1];
    }
    if (pinned) {
        // Let all workers bind concurrently. No result slot may be used
        // until every startup notification has been consumed.
        try affinity.pin(plan.?.pins[0]);
        for (pool.workers) |*worker| {
            worker.done.waitUncancelable(pool.io);
            worker.done.reset();
            if (worker.pin_failed) return error.AffinityUnavailable;
        }
    }
    if (pool.workers.len != 0) {
        pool.initSchedules();
        search.pool = &pool;
    }
    // Split context crosses CTU rows. The luma MPM above a CTU is DC.
    var above: [8192]u8 = @splat(0);
    var y: usize = 0;
    while (y < l.height) : (y += 32) {
        for (search.components()) |*w| w.beginRow(y == 0);
        var left = Boundary{};
        var x: usize = 0;
        while (x < l.width) : (x += 32) {
            const r = Region{ .x = x, .y = y, .size = 32 };
            for (caches) |*cache| cache.reset();
            for (pool.workers) |*worker| {
                for (worker.caches) |*cache| cache.reset();
            }
            const top = above[x / 8 ..][0..4];
            var state = State{ .trial = .{ .a = .{ .range = a.range }, .c = c }, .left = left, .top = .{ .depths = top.* } };
            try search.tree(&state, r);
            left = state.left;
            top.* = state.top.depths;
            search.clear(r);
            try search.replay(&a, &c, r);
            std.debug.assert(a.range == state.trial.a.range);
            try a.terminate(x + 32 >= l.width and y + 32 >= l.height);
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
                predict.reconstruct(w.rec, .{ .left = 0, .top = 0, .right = 24, .bottom = 17 }, 8, 1, 8, if (k == 0) luma else mode, k == 0, true, false, null);
                for (0..8) |j| @memcpy(w.src.row(j)[8..16], w.rec.row(j + 1)[8..16]);
            }
            var state = State{ .trial = .{ .a = .{ .range = 510 }, .c = Contexts.init(26) } };
            const u = try s.choose(area, &state);
            try std.testing.expectEqual(luma, u.luma);
            try std.testing.expect(!s.scratch.flags[0].y);
            try std.testing.expectEqual(mode, u.chroma);
            try std.testing.expectEqual(index, u.index);
        }
    }
}

const TestBlock = struct {
    src: [3][256]u16 = undefined,
    rec: [3][17 * 16]u16 = undefined,

    fn init(f: *TestBlock, size: usize, fmt: u32) Search {
        var s = Search{ .height = size, .fmt = fmt, .lambda = multiplier(26, 8) };
        for (s.components(), 0..) |*w, k| {
            const dx: usize = if (k == 0 or fmt == 3) 1 else 2;
            const dy: usize = if (k != 0 and fmt == 1) 2 else 1;
            const width = size / dx;
            const height = size / dy;
            @memset(&f.rec[k], predict.unavailable);
            w.* = .{
                .src = .{ .samples = &f.src[k], .width = width, .height = height, .stride = width, .depth = 8 },
                .rec = .{ .samples = &f.rec[k], .width = width, .height = height + 1, .stride = width, .depth = 8 },
                .dx = dx,
                .dy = dy,
                .qp = 26,
            };
        }
        return s;
    }

    // Measure the chosen syntax and reconstructed samples independently
    // of the cost accumulated during recursive search.
    fn measure(s: *Search, r: Region, u: Unit, start: Trial) !Trial {
        var check = start;
        try u.header(r, &check.a, &check.c, s.fmt);
        try s.scratch.emit(r, u, &check.a, &check.c, s.fmt, 0, @splat(true));
        for (s.components()) |w| for (0..w.src.height) |y| {
            for (w.src.row(y), w.rec.row(y + 1)) |a, b| {
                const delta = @as(i32, a) - b;
                check.sse += @intCast(delta * delta);
            }
        };
        return check;
    }
};

test "chroma alone can split a transform and the winning trial matches reconstruction" {
    const r = Region{ .x = 0, .y = 0, .size = 16 };
    var fixture = TestBlock{};
    const src = &fixture.src;
    for ([_]u32{ 1, 2, 3 }) |fmt| {
        var s = fixture.init(r.size, fmt);
        const Pattern = enum { flat, cb, cr, shared };
        for ([_]Pattern{ .flat, .cb, .cr, .shared }) |pattern| {
            for (src) |*plane| @memset(plane, 128);
            if (pattern == .shared) {
                // Force 4x4 luma children and leave nonzero chroma error.
                // Subsampled chroma must contribute to SSE exactly once.
                for (&src[0], 0..) |*v, i| v.* = if (i % 16 < 4 and i / 16 < 4) @intCast((i * i * 7 + i * 19) % 256) else 128;
                for (&src[1], 0..) |*v, i| v.* = if (i % 2 == 0) 129 else 127;
            } else if (pattern != .flat) {
                const active: usize = if (pattern == .cb) 1 else 2;
                const p = s.planes[active].src;
                for (0..p.height) |y| for (p.row(y), 0..) |*v, x| {
                    v.* = if ((x < p.width / 2) == (y < p.height / 2)) 37 else 213;
                };
            }
            const start = Trial{ .a = .{ .range = 510 }, .c = Contexts.init(26) };
            var state = State{ .trial = start };
            const u = try s.choose(r, &state);
            try std.testing.expectEqual(pattern != .flat, u.split(r));
            if (pattern == .shared) try std.testing.expect(u.split(r.child(0)));

            const check = try TestBlock.measure(&s, r, u, start);
            try std.testing.expectEqualDeep(check, state.trial);
        }
    }
}

test "derived chroma can change the winning luma direction with identical luma samples" {
    const r = Region{ .x = 8, .y = 0, .size = 8 };
    var src: [3][24 * 8]u16 = undefined;
    var rec: [3][24 * 17]u16 = undefined;
    var s = Search{ .height = 8, .fmt = 3, .lambda = multiplier(26, 8) };
    for (s.components(), 0..) |*w, k| {
        @memset(&src[k], 128);
        @memset(&rec[k], 128);
        w.* = .{
            .src = .{ .samples = &src[k], .width = 24, .height = 8, .stride = 24, .depth = 8 },
            .rec = .{ .samples = &rec[k], .width = 24, .height = 17, .stride = 24, .depth = 8 },
            .dx = 1,
            .dy = 1,
            .qp = 26,
        };
    }
    const start = State{ .trial = .{ .a = .{ .range = 510 }, .c = Contexts.init(26) } };
    var state = start;
    const flat = try s.choose(r, &state);
    try std.testing.expectEqual(0, flat.luma);

    // Direction 18 is only available to chroma through derived mode.
    var rng = std.Random.DefaultPrng.init(73);
    for (s.planes[1..]) |*w| {
        for (w.rec.samples) |*v| v.* = rng.random().int(u8);
        w.clear(r);
        predict.reconstruct(w.rec, .{ .left = 0, .top = 0, .right = 24, .bottom = 17 }, 8, 1, 8, 18, false, true, false, null);
        for (0..8) |y| @memcpy(w.src.row(y)[8..16], w.rec.row(y + 1)[8..16]);
    }
    state = start;
    const directional = try s.choose(r, &state);
    try std.testing.expectEqual(18, directional.luma);
    try std.testing.expectEqual(0, directional.index);
    try std.testing.expectEqual(0, state.trial.sse);
}

test "bounded mode search agrees with exhaustive 8x8 syntax and reconstruction" {
    // At 8x8 there are only two legal transform trees. Directly measure
    // both for every mode pair, independently of partition() and its bounds.
    const r = Region{ .x = 0, .y = 0, .size = 8 };
    var fixture = TestBlock{};
    var rng = std.Random.DefaultPrng.init(1321);
    for ([_]u32{ 0, 1, 2, 3 }) |fmt| {
        var s = fixture.init(r.size, fmt);
        for (s.components()) |w| {
            for (w.src.samples[0 .. w.src.width * w.src.height]) |*v| v.* = rng.random().int(u8);
        }
        const start = Trial{ .a = .{ .range = 377 }, .c = Contexts.init(26) };
        var state = State{ .trial = start };
        const caches = try s.attachCaches(std.testing.allocator);
        defer std.testing.allocator.free(caches);
        for (caches) |*cache| cache.reset();
        const winner = try s.choose(r, &state);
        // The exhaustive oracle must recompute every prediction.
        for (s.components()) |*w| w.cache = &.{};
        var best: u64 = std.math.maxInt(u64);
        var expected: Unit = undefined;
        const count: usize = if (fmt == 0) 1 else 5;
        for (0..35) |m| for (0..count) |i| {
            for (0..2) |split| {
                var u = Unit{ .left = 1, .above = 1, .bypass = false, .luma = @intCast(m), .index = @intCast(i), .splits = @intCast(split) };
                if (fmt != 0) u.chroma = intra.chromaPrediction(u.luma, fmt, u.index);
                s.restore(r, u);
                const trial = try TestBlock.measure(&s, r, u, start);
                const cost = trial.cost(s.lambda);
                if (cost < best) {
                    best = cost;
                    expected = u;
                }
            }
        };
        try std.testing.expectEqual(best, state.trial.cost(s.lambda));
        try std.testing.expectEqualDeep(expected, winner);
    }
}

test "block reuse checks both extended edges and the corner" {
    var fixture = TestBlock{};
    var s = fixture.init(16, 0);
    const w = &s.planes[0];
    const caches = try s.attachCaches(std.testing.allocator);
    defer std.testing.allocator.free(caches);
    @memset(w.rec.samples, 128);
    @memset(w.src.samples, 128);
    // The block starts at (4,4). Direction 34 spans the top-right
    // extension, 2 spans the bottom-left, and 18 uses the corner.
    for ([_]u8{ 34, 2, 18 }, [_]usize{ 4, 12, 4 }, [_]usize{ 11, 3, 3 }) |mode, y, x| {
        caches[0].reset();
        const edge = &w.rec.row(y)[x];
        var coeff: [16]i16 = undefined;
        var coded: bool = undefined;
        _ = w.block(4, 4, 4, mode, true, &coeff, &coded);
        try std.testing.expect(!coded);
        edge.* = 248;
        const distortion = w.block(4, 4, 4, mode, true, &coeff, &coded);
        try std.testing.expect(coded);
        const original = coeff;
        @memset(&coeff, 0);
        const pixel = &w.rec.row(5)[4];
        const expected = pixel.*;
        pixel.* = predict.unavailable;
        try std.testing.expectEqual(distortion, w.block(4, 4, 4, mode, true, &coeff, &coded));
        try std.testing.expectEqualSlices(i16, &original, &coeff);
        try std.testing.expectEqual(expected, pixel.*);
        edge.* = 128;
    }
}

test "vector residuals replicate padding but count only visible reconstruction error" {
    var src: [35 * 29]u16 = undefined;
    for (&src, 0..) |*v, i| v.* = @intCast((i * 199 + i * i) % 4096);
    var rec: [32 * 33]u16 = undefined;
    var levels: [1024]i16 = undefined;
    var w = Window{
        .src = .{ .samples = &src, .width = 31, .height = 29, .stride = 35, .depth = 12 },
        .rec = .{ .samples = &rec, .width = 32, .height = 33, .stride = 32, .depth = 12 },
        .dx = 1,
        .dy = 1,
        .qp = null,
    };
    for ([_]?u32{ null, 50 }) |qp| for ([_]usize{ 0, 28, 32 }) |offset| {
        w.qp = qp;
        w.source_x = offset;
        @memset(&rec, predict.unavailable);
        var coded: bool = undefined;
        const sse = w.compute(0, 0, 32, 18, true, &levels, &coded);
        try std.testing.expect(coded);
        var expected: u64 = 0;
        for (0..32) |y| for (0..32) |x| {
            const value = w.src.row(@min(y, 28))[@min(x + offset, 30)];
            const decoded = w.rec.row(y + 1)[x];
            if (qp == null) {
                try std.testing.expectEqual(value, decoded);
                try std.testing.expectEqual(@as(i16, @intCast(value)) - 2048, levels[y * 32 + x]);
            }
            if (x + offset < 31 and y < 29) {
                const error_sample = @as(i32, value) - decoded;
                expected += @intCast(error_sample * error_sample);
            }
        };
        try std.testing.expectEqual(expected, sse);
    };
}

test "shared trial headers match every luma and chroma syntax pair" {
    var fixture = TestBlock{};
    const r = Region{ .x = 0, .y = 0, .size = 16 };
    const start = Trial{ .a = .{ .range = 347, .shifts = 53 }, .c = Contexts.init(31), .sse = 213 };
    for ([_]u32{ 0, 1, 2, 3 }) |fmt| {
        var s = fixture.init(16, fmt);
        for ([_]u8{ 0, 1, 2, 26, 34 }, [_]u8{ 0, 0, 2, 10, 34 }) |left, above| {
            const job = try Job.init(&s, r, start, left, above);
            for (0..35) |m| for (0..@as(usize, if (fmt == 0) 1 else 5)) |i| {
                const mode: u8 = @intCast(m);
                const u = Unit{ .left = left, .above = above, .luma = mode, .index = @intCast(i), .bypass = false };
                var expected = start;
                try u.header(r, &expected.a, &expected.c, fmt);
                try std.testing.expectEqualDeep(expected, job.headers[job.class(mode)][@intFromBool(i != 0)]);
            };
        }
    }
}

test "equal costs favor the earliest syntax pair even when a later mode finishes first" {
    var fixture = TestBlock{};
    var s = fixture.init(8, 1);
    for (&fixture.src) |*samples| @memset(samples, 128);
    const r = Region{ .x = 0, .y = 0, .size = 8 };
    const start = Trial{ .a = .{ .range = 510 }, .c = Contexts.init(26) };
    // Zero lambda makes every zero-distortion candidate a tie.
    s.lambda = 0;
    var job = try Job.init(&s, r, start, 1, 1);
    job.next.store(34, .monotonic);
    const late = (try s.evaluate(&job, r, true)).?;
    try std.testing.expectEqual(34, late.unit.luma);
    job.next.store(0, .monotonic);
    const early = (try s.evaluate(&job, r, true)).?;
    try std.testing.expectEqual(0, early.unit.luma);
    try std.testing.expectEqual(0, early.unit.index);
    try std.testing.expect(early.before(late, s.lambda));
    try std.testing.expect(!late.before(early, s.lambda));
    try std.testing.expect((try s.evaluate(&job, r, true)) == null);
}

test "pool closes unclaimed slots and reuses completed slots" {
    var io: std.Io.Threaded = .init_single_threaded;
    var parent: Search = undefined;
    var workers: [3]Worker = undefined;
    for (&workers) |*w| w.done = .unset;
    var pool = Pool{ .io = io.io(), .parent = &parent, .workers = &workers };
    var job: Job = undefined;
    const r = Region{ .x = 0, .y = 0, .size = 16 };
    // Simulate delayed workers without relying on timing or CPU count.
    for ([_]usize{ 0, 2, 3, 1 }) |started| {
        pool.submit(&job, r, workers.len);
        for (0..started) |i| {
            const slot = pool.claim().?;
            try std.testing.expect(slot == &workers[workers.len - i - 1]);
            slot.done.set(pool.io);
        }
        const completed = pool.finish(workers.len);
        try std.testing.expectEqual(started, completed.len);
        try std.testing.expectEqual(0, pool.available.load(.monotonic));
        for (completed) |*slot| try std.testing.expect(!slot.done.isSet());
    }
}

test "worker budget follows peak participation with one spare slot" {
    var schedule = Schedule.init(6);
    // A single busy search justifies retaining the existing capacity,
    // even if the other searches exhausted their directions quickly.
    for ([_]usize{ 1, 0, 6, 2 }) |joined| schedule.observe(joined);
    try std.testing.expectEqual(6, schedule.budget());

    for ([_]usize{ 2, 0, 1, 2 }) |joined| schedule.observe(joined);
    try std.testing.expectEqual(3, schedule.budget());
    // One unused slot leaves room for a late helper without oscillating.
    for (0..4) |_| schedule.observe(2);
    try std.testing.expectEqual(3, schedule.budget());
    for (4..7) |n| {
        for (0..4) |_| schedule.observe(n - 1);
        try std.testing.expectEqual(n, schedule.budget());
    }
    for (0..4) |_| schedule.observe(6);
    try std.testing.expectEqual(6, schedule.budget());

    var disabled = Schedule.init(0);
    for (0..16) |_| try std.testing.expectEqual(0, disabled.budget());
}

test "missed wakes fall back to serial and probe again without changing the winning trial" {
    var fixture = TestBlock{};
    var s = fixture.init(8, 1);
    for (&fixture.src) |*samples| for (samples, 0..) |*v, i| {
        v.* = @intCast((i * 17) % 256);
    };
    const r = Region{ .x = 0, .y = 0, .size = 8 };
    const start = Trial{ .a = .{ .range = 510 }, .c = Contexts.init(26) };
    var serial = try Job.init(&s, r, start, 1, 1);
    const expected = (try s.evaluate(&serial, r, false)).?;

    // Publish slots without starting any threads. Every wake is missed.
    var workers: [6]Worker = undefined;
    var io: std.Io.Threaded = .init_single_threaded;
    var pool = Pool{ .io = io.io(), .parent = &s, .workers = &workers };
    pool.initSchedules();
    for (0..16) |i| {
        var job = try Job.init(&s, r, start, 1, 1);
        const actual = (try pool.search(&job, r)).?;
        try std.testing.expectEqualDeep(expected, actual);
        try std.testing.expectEqual(i < 8 or i == 15, job.next.load(.monotonic) != 0);
    }
    try std.testing.expectEqual(6, pool.schedules[1].budget());
    try std.testing.expectEqual(6, pool.schedules[2].budget());
}

test "batched 8x8 directions match individual chroma trials and their CABAC state" {
    var fixture = TestBlock{};
    var rng = std.Random.DefaultPrng.init(92);
    const r = Region{ .x = 8, .y = 8, .size = 8, .id = 4, .off = 192 };
    const start = Trial{ .a = .{ .range = 319 }, .c = Contexts.init(26), .sse = 73 };
    for ([_]u32{ 1, 2 }) |fmt| {
        var s = fixture.init(16, fmt);
        for (s.components(), 0..) |w, k| {
            for (w.src.samples) |*v| v.* = if (k == 1) 128 else rng.random().int(u8);
            for (w.rec.samples) |*v| v.* = if (k == 1) 128 else rng.random().int(u8);
        }
        const job = try Job.init(&s, r, start, 26, 10);
        for (0..35) |m| {
            const mode: u8 = @intCast(m);
            var expected: ?Result = null;
            for (0..5) |i| {
                var u = Unit{ .left = 26, .above = 10, .bypass = false, .luma = mode, .index = @intCast(i) };
                u.chroma = intra.chromaPrediction(mode, fmt, u.index);
                var trial = start;
                try u.header(r, &trial.a, &trial.c, fmt);
                s.clear(r);
                try s.partition(r, &u, &trial, 0, std.math.maxInt(u64));
                if (expected == null or trial.cost(s.lambda) < expected.?.trial.cost(s.lambda))
                    expected = .{ .unit = u, .trial = trial };
            }
            const cost = expected.?.trial.cost(s.lambda);
            try std.testing.expectEqualDeep(expected, try s.direction8(&job, r, mode, cost + 1));
            try std.testing.expect(try s.direction8(&job, r, mode, cost) == null);
        }
    }
}
