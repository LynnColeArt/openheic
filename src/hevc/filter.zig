//! In-loop filters for a single intra slice. All coordinates in the metadata
//! maps are luma coordinates, regardless of chroma subsampling.
const simd = @import("simd.zig");
const std = @import("std");
const intra = @import("intra.zig");
const deblock = @import("deblock.zig");
const Plane = @import("predict.zig").Plane;
const Region = deblock.Region;
const Component = intra.Sao.Component;
const State = @This();

cells: []deblock.Cell,
params: [][3]Component,
rows: []u16,
stride: usize,
columns: usize,
size: usize,

pub fn init(a: std.mem.Allocator, walk: *const intra.Traversal) !State {
    const s = walk.s;
    const columns = walk.cols[walk.p.columns];
    const count = @as(usize, columns) * walk.rows[walk.p.rows];
    const has_sao = walk.header.sao_luma or walk.header.sao_chroma;
    const grid = !walk.header.deblocking_disabled or (has_sao and walk.p.transquant_bypass);
    const cells = try a.alloc(deblock.Cell, if (grid) @as(usize, s.coded_width / 8) * (s.coded_height / 8) else 0);
    errdefer a.free(cells);
    const params = try a.alloc([3]Component, if (has_sao) count else 0);
    errdefer a.free(params);
    return .{
        .cells = cells,
        .params = params,
        .rows = try a.alloc(u16, if (has_sao) 2 * s.coded_width else 0),
        .stride = s.coded_width / 8,
        .columns = columns,
        .size = @as(usize, 1) << @intCast(s.log2_ctb_size),
    };
}

pub fn deinit(f: State, a: std.mem.Allocator) void {
    a.free(f.rows);
    a.free(f.params);
    a.free(f.cells);
}

pub fn record(f: State, ctu: *const intra.Ctu, qps: *const [64]i32) void {
    if (f.params.len != 0) {
        const index = ctu.y / f.size * f.columns + ctu.x / f.size;
        f.params[index] = switch (ctu.sao.merge) {
            .none => ctu.sao.planes,
            .left => f.params[index - 1],
            .above => f.params[index - f.columns],
        };
    }
    if (f.cells.len == 0) return;
    for (ctu.units[0..ctu.unit_count], 0..) |cu, i| {
        for (0..cu.size / 8) |row| {
            const start = (cu.y / 8 + row) * f.stride + cu.x / 8;
            @memset(f.cells[start..][0 .. cu.size / 8], .{ .qp = @intCast(qps[i]), .bypass = cu.bypass });
        }
    }
    // Transform leaves include prediction-only blocks. An aligned edge of
    // a 4x4 leaf also bounds its sibling in the same split 8x8 parent.
    for (ctu.predictions[0..ctu.prediction_count]) |pred| {
        if (pred.plane != .y) continue;
        const start = pred.y / 8 * f.stride + pred.x / 8;
        for (0..@max(1, pred.size / 8)) |i| {
            if (pred.x % 8 == 0) f.cells[start + i * f.stride].left = true;
            if (pred.y % 8 == 0) f.cells[start + i].top = true;
        }
    }
}

pub fn apply(f: State, walk: *const intra.Traversal, planes: [3]?Plane) void {
    const p = walk.p;
    const h = walk.header;
    const separate = p.tiles and !p.loop_filter_across_tiles;
    for (planes, 0..) |maybe, id| {
        const plane = maybe orelse continue;
        const dx = walk.s.coded_width / plane.width;
        const dy = walk.s.coded_height / plane.height;
        const offset: ?i32 = switch (id) {
            0 => null,
            1 => p.cb_qp_offset,
            else => p.cr_qp_offset,
        };
        for (0..if (separate) p.rows else 1) |ty| {
            for (0..if (separate) p.columns else 1) |tx| {
                const r = if (separate) Region{
                    .x = walk.cols[tx] * f.size / dx,
                    .y = walk.rows[ty] * f.size / dy,
                    .right = @min(plane.width, walk.cols[tx + 1] * f.size / dx),
                    .bottom = @min(plane.height, walk.rows[ty + 1] * f.size / dy),
                } else Region{ .x = 0, .y = 0, .right = plane.width, .bottom = plane.height };
                if (!h.deblocking_disabled) deblock.apply(plane, r, dx, dy, f.cells, f.stride, h, walk.s.chroma_format, offset);
                if (if (id == 0) h.sao_luma else h.sao_chroma) f.sao(plane, r, dx, dy, id);
            }
        }
    }
}

fn sao(f: State, plane: Plane, r: Region, dx: usize, dy: usize, id: usize) void {
    f.saoRows(simd.lanes > 1, plane, r, dx, dy, id);
}

fn saoRows(f: State, comptime vectorized: bool, plane: Plane, r: Region, dx: usize, dy: usize, id: usize) void {
    // Keep two source rows. The row below is still untouched in the plane.
    var prev = f.rows[0..plane.width];
    var curr = f.rows[plane.width..][0..plane.width];
    const max = (@as(i32, 1) << @intCast(plane.depth)) - 1;
    for (r.y..r.bottom) |y| {
        const dst = plane.row(y);
        @memcpy(curr[r.x..r.right], dst[r.x..r.right]);
        const below = if (y + 1 < r.bottom) plane.row(y + 1) else curr;
        var x = r.x;
        while (x < r.right) {
            const col = x * dx / f.size;
            const param = f.params[y * dy / f.size * f.columns + col][id];
            const end = @min(r.right, (col + 1) * f.size / dx);
            if (param.kind == .off) {
                x = end;
                continue;
            }
            const rows = Rows{ .prev = prev, .curr = curr, .below = below, .dst = dst };
            if (vectorized) {
                const cells = if (f.cells.len == 0) f.cells else f.cells[y * dy / 8 * f.stride ..];
                rows.filterSpan(param, r, x, end, y, plane.depth, max, cells, 8 / dx);
            } else {
                while (x < end) : (x += 1) {
                    if (f.cells.len != 0 and f.cells[y * dy / 8 * f.stride + x * dx / 8].bypass) continue;
                    rows.scalar(param, r, x, y, plane.depth, max);
                }
            }
            x = end;
        }
        std.mem.swap([]u16, &prev, &curr);
    }
}

const Rows = struct {
    prev: []const u16,
    curr: []const u16,
    below: []const u16,
    dst: []u16,

    inline fn scalar(rows: Rows, param: Component, r: Region, x: usize, y: usize, depth: u32, max: i32) void {
        const v = rows.curr[x];
        const change = if (param.kind == .band) bandOffset(param, v, depth) else edgeOffset(param, r, x, y, rows.prev, rows.curr, rows.below);
        rows.dst[x] = @intCast(std.math.clamp(@as(i32, v) + change, 0, max));
    }

    fn filterSpan(rows: Rows, param: Component, r: Region, start: usize, end: usize, y: usize, depth: u32, max: i32, cells: []const deblock.Cell, cell_width: usize) void {
        var x = start;
        // Exclude unavailable neighbors only at tile boundaries.
        // CTU boundaries inside the tile still use the original rows.
        const edge = param.kind == .edge;
        if (edge and param.position != 0 and (y == r.y or y + 1 == r.bottom)) return;
        const sides = edge and param.position != 1;
        if (sides and x == r.x) x += 1;
        const stop = end - @as(usize, @intFromBool(sides and end == r.right));
        while (x < stop) {
            var limit = stop;
            if (cells.len != 0) {
                // Find a run of active cells. A chroma cell may be
                // narrower than a vector when horizontally subsampled.
                var i = x / cell_width;
                if (cells[i].bypass) {
                    x = @min(stop, (i + 1) * cell_width);
                    continue;
                }
                i += 1;
                while (i * cell_width < stop and !cells[i].bypass) i += 1;
                limit = @min(stop, i * cell_width);
            }
            if (edge) {
                const a, const b = switch (param.position) {
                    0 => .{ rows.curr[x - 1 ..], rows.curr[x + 1 ..] },
                    1 => .{ rows.prev[x..], rows.below[x..] },
                    2 => .{ rows.prev[x - 1 ..], rows.below[x + 1 ..] },
                    else => .{ rows.prev[x + 1 ..], rows.below[x - 1 ..] },
                };
                const first = x;
                while (x + lanes <= limit) : (x += lanes) {
                    const v = load(rows.curr, x);
                    const index = sign(v - load(a, x - first)) + sign(v - load(b, x - first));
                    const change = lookup(param, index, .{ -2, -1, 1, 2 });
                    rows.dst[x..][0..lanes].* = simd.clip(lanes, v + change, max);
                }
            } else {
                while (x + lanes <= limit) : (x += lanes) {
                    const v = load(rows.curr, x);
                    rows.dst[x..][0..lanes].* = simd.clip(lanes, v + bandBatch(param, v, depth), max);
                }
            }
            while (x < limit) : (x += 1) rows.scalar(param, r, x, y, depth, max);
        }
    }
};

const lanes = simd.lanes;
const V = @Vector(lanes, i32);

inline fn load(row: []const u16, x: usize) V {
    const samples: *align(2) const @Vector(lanes, u16) = @ptrCast(row[x..][0..lanes]);
    return @intCast(samples.*);
}

inline fn lookup(param: Component, index: V, comptime classes: [4]i32) V {
    var result: V = @splat(0);
    inline for (classes, param.offsets) |class, offset| {
        result = @select(i32, index == @as(V, @splat(class)), @as(V, @splat(offset)), result);
    }
    return result;
}

fn bandBatch(param: Component, v: V, depth: u32) V {
    const band = v >> @splat(@intCast(depth - 5));
    const index = (band - @as(V, @splat(param.position))) & @as(V, @splat(31));
    return lookup(param, index, .{ 0, 1, 2, 3 });
}

inline fn sign(v: V) V {
    return @min(@as(V, @splat(1)), @max(@as(V, @splat(-1)), v));
}

fn bandOffset(param: Component, v: u16, depth: u32) i16 {
    const band = v >> @intCast(depth - 5);
    const index = (band + 32 - param.position) & 31;
    return if (index < 4) param.offsets[index] else 0;
}

fn edgeOffset(param: Component, r: Region, x: usize, y: usize, prev: []const u16, curr: []const u16, below: []const u16) i16 {
    const dir = param.position;
    if (dir != 1 and (x == r.x or x + 1 == r.right)) return 0;
    if (dir != 0 and (y == r.y or y + 1 == r.bottom)) return 0;
    const a: i32 = switch (dir) {
        0 => curr[x - 1],
        1 => prev[x],
        2 => prev[x - 1],
        else => prev[x + 1],
    };
    const b: i32 = switch (dir) {
        0 => curr[x + 1],
        1 => below[x],
        2 => below[x + 1],
        else => below[x - 1],
    };
    const v: i32 = curr[x];
    return switch (@as(i32, std.math.sign(v - a)) + std.math.sign(v - b)) {
        -2 => param.offsets[0],
        -1 => param.offsets[1],
        1 => param.offsets[2],
        2 => param.offsets[3],
        else => 0,
    };
}

test "band offsets wrap around band 31 at high bit depth" {
    const param = Component{ .kind = .band, .position = 30, .offsets = .{ -4, 3, 5, -2 } };
    try std.testing.expectEqual(-4, bandOffset(param, 30 * 128, 12));
    try std.testing.expectEqual(3, bandOffset(param, 4095, 12));
    try std.testing.expectEqual(5, bandOffset(param, 0, 12));
    try std.testing.expectEqual(-2, bandOffset(param, 255, 12));
    try std.testing.expectEqual(0, bandOffset(param, 256, 12));
}

test "SAO uses original neighbors and respects tile edges and bypass cells" {
    var pixels: [32]u16 = undefined;
    for (&pixels, 0..) |*v, x| v.* = if (x % 2 == 0) 9 else 11;
    const plane = Plane{ .samples = &pixels, .width = 32, .height = 1, .stride = 32, .depth = 8 };
    var cells: [4]deblock.Cell = @splat(.{ .qp = 30, .bypass = false });
    cells[1].bypass = true;
    var params: [2][3]Component = @splat(@splat(.{}));
    params[0][0] = .{ .kind = .edge, .position = 0, .offsets = .{ 4, 1, -1, -4 } };
    var scratch: [64]u16 = undefined;
    const f = State{ .cells = &cells, .params = &params, .rows = &scratch, .stride = 4, .columns = 2, .size = 16 };
    f.sao(plane, .{ .x = 0, .right = 16, .y = 0, .bottom = 1 }, 1, 1, 0);
    try std.testing.expectEqualSlices(u16, &.{ 9, 7, 13, 7, 13, 7, 13, 7 }, pixels[0..8]);
    try std.testing.expectEqualSlices(u16, &.{ 9, 11, 9, 11, 9, 11, 9, 11 }, pixels[8..16]);
    cells[1].bypass = false;
    f.sao(plane, .{ .x = 0, .right = 16, .y = 0, .bottom = 1 }, 1, 1, 0);
    try std.testing.expectEqual(11, pixels[15]);
}

test "SIMD SAO matches scalar bands and all edge directions across CTUs" {
    var rng = std.Random.DefaultPrng.init(61);
    const stride = 83;
    var cells: [10 * 4]deblock.Cell = @splat(.{ .qp = 37, .bypass = false });
    for (&cells, 0..) |*cell, i| cell.bypass = i % 7 == 3;
    var params: [6][3]Component = undefined;
    var scratch: [160]u16 = undefined;
    for ([_]u32{ 8, 10, 12 }) |depth| for ([_]usize{ 1, 2, 2 }, [_]usize{ 1, 1, 2 }) |dx, dy| {
        const w = 80 / dx;
        const h = 32 / dy;
        var input: [stride * 32]u16 = undefined;
        for (&input) |*v| v.* = rng.random().int(u16) >> @intCast(16 - depth);
        for (0..36) |mode| {
            const param = Component{ .kind = if (mode < 32) .band else .edge, .position = @intCast(mode % 32), .offsets = .{ 127, 7, -13, -127 } };
            @memset(&params, @splat(param));
            params[1][1] = .{};
            for ([_]bool{ false, true }) |grid| {
                const f = State{ .cells = if (grid) &cells else cells[0..0], .stride = 10, .columns = 3, .size = 32, .params = &params, .rows = &scratch };
                const r = Region{ .x = if (grid) 0 else 3, .y = 2, .right = w - 1, .bottom = h };
                var results = [2]@TypeOf(input){ input, input };
                inline for (&results, .{ false, true }) |*buf, vectorized| {
                    const plane = Plane{ .width = w, .height = h, .stride = stride, .depth = depth, .samples = buf };
                    f.saoRows(vectorized, plane, r, dx, dy, 1);
                }
                try std.testing.expectEqualSlices(u16, &results[0], &results[1]);
            }
        }
    };
}
