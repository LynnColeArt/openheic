//! Streaming single-layer HEVC intra entropy decoding.
const std = @import("std");
const sets = @import("sets.zig");
const slice = @import("slice.zig");
const cabac = @import("cabac.zig");
const residual = @import("residual.zig");

pub const CodingUnit = struct {
    x: u32,
    y: u32,
    size: u32,
    nxn: bool,
    bypass: bool,
    /// NxN partitions use TL, TR, BL, BR order. Other units use index zero.
    luma: [4]u8 = @splat(0),
    chroma: [4]u8 = @splat(0),
    /// Present only on the CU that signals the quantization group delta.
    qp_delta: ?i32 = null,
};

pub const PlaneId = enum { y, cb, cr };

/// Includes uncoded transforms, which still require prediction.
pub const Prediction = struct {
    x: u16,
    y: u16,
    size: u8,
    mode: u8,
    plane: PlaneId,
    unit_index: u8,
    block_index: ?u16,
};

pub const Block = struct {
    /// Index in this CTU's units array.
    unit_index: u8,
    plane: PlaneId,
    x: u32,
    y: u32,
    size: u32,
    mode: u8,
    skip: bool,
    offset: usize,
};

pub const Sao = struct {
    pub const Component = struct {
        kind: enum { off, band, edge } = .off,
        position: u8 = 0, // first band or edge direction
        offsets: [4]i16 = @splat(0),
    };
    merge: enum { none, left, above } = .none,
    planes: [3]Component = @splat(.{}),
};

/// All storage is bounded by one 64x64 CTU with three full-resolution planes.
pub const Ctu = struct {
    sao: Sao,
    x: u32,
    y: u32,
    predictions: [768]Prediction,
    prediction_count: usize,
    units: [64]CodingUnit,
    unit_count: usize,
    blocks: [768]Block,
    block_count: usize,
    levels: [3 * 64 * 64]i16,
    level_count: usize,

    pub fn coefficients(ctu: *const Ctu, block: Block) []const i16 {
        return ctu.levels[block.offset..][0 .. block.size * block.size];
    }
};

fn side(log: u32) u32 {
    return @as(u32, 1) << @intCast(log);
}

pub fn candidates(a: u8, b: u8) [3]u8 {
    if (a == b) {
        if (a < 2) return .{ 0, 1, 26 };
        return .{ a, 2 + ((a + 29) & 31), 2 + ((a - 1) & 31) };
    }
    return .{ a, b, if (a != 0 and b != 0) 0 else if (a != 1 and b != 1) 1 else 26 };
}

fn lumaMode(d: *cabac.Decoder, mpm: bool, left: u8, above: u8) !u8 {
    var modes = candidates(left, above);
    if (mpm) {
        if (!try d.bypass()) return modes[0];
        return if (try d.bypass()) modes[2] else modes[1];
    }
    std.mem.sort(u8, &modes, {}, std.sort.asc(u8));
    var rem: u8 = @intCast(try d.bypassBits(5));
    for (modes) |m| if (rem >= m) {
        rem += 1;
    };
    return rem;
}

fn chromaMode(d: *cabac.Decoder, c: *cabac.IntraContexts, luma: u8, format: u32) !u8 {
    const index: u8 = if (try d.decision(&c.chroma_mode)) 1 + @as(u8, @intCast(try d.bypassBits(2))) else 0;
    return chromaPrediction(luma, format, index);
}

/// Index zero derives the luma direction. Indices 1..4 are explicit.
pub fn chromaPrediction(luma: u8, format: u32, index: u8) u8 {
    const explicit = [_]u8{ 0, 26, 10, 1 };
    const mode = if (index == 0) luma else if (explicit[index - 1] == luma) 34 else explicit[index - 1];
    const map422 = [_]u8{ 0, 1, 2, 2, 2, 2, 3, 5, 7, 8, 10, 12, 13, 15, 17, 18, 19, 20, 21, 22, 23, 23, 24, 24, 25, 25, 26, 27, 27, 28, 28, 29, 29, 30, 31 };
    return if (format == 2) map422[mode] else mode;
}

fn boundaries(dst: []u32, widths: []const u32, total: u32, count: u32, uniform: bool) !void {
    if (count == 0 or count > total or count >= dst.len) return error.InvalidTileLayout;
    dst[0] = 0;
    for (1..count) |i| {
        dst[i] = if (uniform) @intCast(i * total / count) else dst[i - 1] + widths[i - 1];
        if (dst[i] <= dst[i - 1] or dst[i] >= total) return error.InvalidTileLayout;
    }
    dst[count] = total;
}

pub const Traversal = struct {
    s: *const sets.Sps,
    p: *const sets.Pps,
    header: slice.Independent,
    parts: slice.Substreams,
    d: cabac.Decoder,
    c: cabac.IntraContexts,
    saved: ?cabac.IntraContexts = null,
    cols: [21]u32 = undefined,
    rows: [23]u32 = undefined,
    tx: u32 = 0,
    ty: u32 = 0,
    x: u32,
    y: u32,
    first_x: u32,
    first_y: u32,
    done: bool = false,
    // Only split depth crosses a CTU row. Luma prediction uses DC above it.
    top_depth: [8192]u8 = @splat(0),
    left_depth: [8]u8 = @splat(0),
    left_modes: [16]u8 = @splat(1),
    top_modes: [16]u8 = undefined,
    need_delta: bool = false,

    pub fn init(s: *const sets.Sps, p: *const sets.Pps, sl: *const slice.IntraSlice) !Traversal {
        const h = sl.independent orelse return error.DependentSegment;
        if (sl.prefix.pps_id != p.id or p.sps_id != s.id) return error.ParameterSetMismatch;
        if (s.chroma_format > 3 or s.luma_depth < 8 or s.luma_depth > 16 or s.chroma_depth < 8 or s.chroma_depth > 16) return error.InvalidSyntax;
        if (s.pcm or s.separate_planes or s.range_flags != 0 or p.cross_component or h.cu_chroma_qp_enabled) return error.UnsupportedIntraTools;
        if (s.log2_ctb_size < 4 or s.log2_ctb_size > 6 or s.log2_min_cb < 3 or s.log2_min_cb > s.log2_ctb_size or
            s.log2_min_tb < 2 or s.log2_min_tb >= s.log2_min_cb or s.log2_max_tb > 5 or s.log2_max_tb < s.log2_min_tb or
            s.coded_width > 65535 or s.coded_height > 65535 or s.coded_width == 0 or s.coded_height == 0) return error.InvalidDimensions;
        if (s.intra_depth > s.log2_ctb_size - s.log2_min_tb or (p.cu_qp_delta_depth orelse 0) > s.log2_ctb_size - s.log2_min_cb) return error.InvalidSyntax;
        const size = side(s.log2_ctb_size);
        if (s.coded_width % side(s.log2_min_cb) != 0 or s.coded_height % side(s.log2_min_cb) != 0) return error.InvalidDimensions;
        const w = (s.coded_width + size - 1) / size;
        const height = (s.coded_height + size - 1) / size;
        if (sl.address >= w * height) return error.InvalidSyntax;
        const x = sl.address % w;
        const y = sl.address / w;
        var parts = sl.substreams();
        const d = try cabac.Decoder.init(try parts.next() orelse return error.Truncated);
        var it = Traversal{
            .s = s,
            .p = p,
            .header = h,
            .parts = parts,
            .d = d,
            .c = cabac.IntraContexts.init(h.qp),
            .x = x,
            .y = y,
            .first_x = x,
            .first_y = y,
        };
        try boundaries(&it.cols, &p.column_widths, w, p.columns, p.uniform_spacing);
        try boundaries(&it.rows, &p.row_heights, height, p.rows, p.uniform_spacing);
        while (it.cols[it.tx + 1] <= x) it.tx += 1;
        while (it.rows[it.ty + 1] <= y) it.ty += 1;
        return it;
    }

    /// Decode one CTU in tile scan order. Discard the traversal on error.
    pub fn next(it: *Traversal, out: *Ctu) !bool {
        if (it.done) return false;
        const size = side(it.s.log2_ctb_size);
        const left = it.x > it.cols[it.tx] and !(it.y == it.first_y and it.x == it.first_x);
        const above = it.y > it.first_y and (it.y > it.first_y + 1 or it.x >= it.first_x);
        if (!left) {
            it.left_depth = @splat(0);
            it.left_modes = @splat(1);
        }
        it.top_modes = @splat(1);
        if (!above) @memset(it.top_depth[it.x * size / 8 ..][0 .. size / 8], 0);
        out.x = it.x * size;
        out.y = it.y * size;
        out.prediction_count = 0;
        out.unit_count = 0;
        out.block_count = 0;
        out.level_count = 0;
        out.sao = try it.sao(left, above);
        try it.tree(out, out.x, out.y, it.s.log2_ctb_size);
        if (try it.d.terminate()) {
            if (it.parts.remaining != 0 or it.parts.rest.len != 0) return error.UnusedEntryPoint;
            it.done = true;
        } else try it.advance();
        return true;
    }

    fn advance(it: *Traversal) !void {
        // Wavefront synchronization copies the models after the second CTU,
        // never the arithmetic registers. A one-column tile starts afresh.
        if (it.p.entropy_sync and it.x == it.cols[it.tx] + 1 and (it.y != it.first_y or it.x > it.first_x)) it.saved = it.c;
        it.x += 1;
        if (it.x < it.cols[it.tx + 1]) return;
        it.y += 1;
        const tile_end = it.y == it.rows[it.ty + 1];
        if (tile_end) {
            it.tx += 1;
            if (it.tx == it.p.columns) {
                it.tx = 0;
                it.ty += 1;
                if (it.ty == it.p.rows) return error.MissingTermination;
            }
            it.y = it.rows[it.ty];
            it.first_y = it.y;
            it.first_x = it.cols[it.tx];
            it.saved = null;
        }
        it.x = it.cols[it.tx];
        if (tile_end or it.p.entropy_sync) {
            if (!try it.d.terminate()) return error.MissingTermination;
            it.d = try cabac.Decoder.init(try it.parts.next() orelse return error.MissingEntryPoint);
            it.c = it.saved orelse cabac.IntraContexts.init(it.header.qp);
            it.saved = null;
        }
    }

    fn sao(it: *Traversal, left: bool, above: bool) !Sao {
        const h = it.header;
        if (!h.sao_luma and !h.sao_chroma) return .{};
        const d = &it.d;
        if (left and try d.decision(&it.c.sao_merge)) return .{ .merge = .left };
        if (above and try d.decision(&it.c.sao_merge)) return .{ .merge = .above };
        var params = Sao{};
        for (&params.planes, 0..) |*component, plane| {
            if (!(if (plane == 0) h.sao_luma else h.sao_chroma)) continue;
            if (plane == 2) {
                // Cb and Cr share the type and edge direction, but not offsets.
                component.kind = params.planes[1].kind;
                component.position = params.planes[1].position;
            } else if (try d.decision(&it.c.sao_type)) {
                component.kind = if (try d.bypass()) .edge else .band;
            }
            if (component.kind == .off) continue;
            const depth = if (plane == 0) it.s.luma_depth else it.s.chroma_depth;
            const scale = it.p.sao_scale[@intFromBool(plane != 0)];
            if (scale > depth -| 10) return error.InvalidSaoScale;
            const limit = side(@min(10, depth) - 5) - 1;
            for (&component.offsets) |*v| {
                var n: u32 = 0;
                while (n < limit and try d.bypass()) n += 1;
                v.* = @intCast(n << scale);
            }
            if (component.kind == .band) {
                for (&component.offsets) |*v| {
                    if (v.* != 0 and try d.bypass()) v.* = -v.*;
                }
                component.position = @intCast(try d.bypassBits(5));
            } else {
                component.offsets[2] *= -1;
                component.offsets[3] *= -1;
                if (plane != 2) component.position = @intCast(try d.bypassBits(2));
            }
        }
        return params;
    }

    fn tree(it: *Traversal, out: *Ctu, x: u32, y: u32, log: u32) !void {
        const depth = it.s.log2_ctb_size - log;
        const size = side(log);
        const row = (y - out.y) / 8;
        const inc = @as(usize, @intFromBool(it.left_depth[row] > depth)) + @as(usize, @intFromBool(it.top_depth[x / 8] > depth));
        const partial = x + size > it.s.coded_width or y + size > it.s.coded_height;
        if (it.p.cu_qp_delta_depth) |limit| if (depth <= limit) {
            it.need_delta = true;
        };
        if (log > it.s.log2_min_cb and (partial or try it.d.decision(&it.c.split_cu[inc]))) {
            for (0..4) |k| {
                const dx = x + @as(u32, @intCast(k % 2)) * size / 2;
                const dy = y + @as(u32, @intCast(k / 2)) * size / 2;
                if (dx < it.s.coded_width and dy < it.s.coded_height) try it.tree(out, dx, dy, log - 1);
            }
            return;
        }
        @memset(it.left_depth[row..][0 .. size / 8], @intCast(depth));
        @memset(it.top_depth[x / 8 ..][0 .. size / 8], @intCast(depth));
        const cu = &out.units[out.unit_count];
        out.unit_count += 1;
        cu.* = .{
            .x = x,
            .y = y,
            .size = size,
            .bypass = it.p.transquant_bypass and try it.d.decision(&it.c.transquant_bypass),
            .nxn = log == it.s.log2_min_cb and !try it.d.decision(&it.c.part_mode),
        };
        try it.modes(out, cu);
        try it.transform(out, cu, x, y, log, 0, 0, .{ false, false, false, false });
    }

    fn modes(it: *Traversal, out: *Ctu, cu: *CodingUnit) !void {
        const n: usize = if (cu.nxn) 4 else 1;
        const length = cu.size / (if (cu.nxn) @as(u32, 8) else 4);
        var flags: [4]bool = undefined;
        for (flags[0..n]) |*v| v.* = try it.d.decision(&it.c.prev_luma);
        for (0..n) |k| {
            const x = (cu.x - out.x) / 4 + (k % 2) * length;
            const y = (cu.y - out.y) / 4 + (k / 2) * length;
            const mode = try lumaMode(&it.d, flags[k], it.left_modes[y], it.top_modes[x]);
            cu.luma[k] = mode;
            @memset(it.left_modes[y..][0..length], mode);
            @memset(it.top_modes[x..][0..length], mode);
        }
        const fmt = it.s.chroma_format;
        if (fmt == 0) return;
        for (0..if (fmt == 3) n else 1) |k| cu.chroma[k] = try chromaMode(&it.d, &it.c, cu.luma[k], fmt);
    }

    fn delta(it: *Traversal) !i32 {
        var n: u32 = 0;
        while (n < 5 and try it.d.decision(&it.c.cu_qp_delta[@min(n, 1)])) n += 1;
        if (n == 5) {
            var bits: u5 = 0;
            while (try it.d.bypass()) {
                if (bits == 6) return error.InvalidQpDelta;
                bits += 1;
            }
            n += side(bits) - 1 + try it.d.bypassBits(bits);
        }
        const v: i32 = @intCast(n);
        const signed = if (n != 0 and try it.d.bypass()) -v else v;
        const bound: i32 = @intCast(26 + 3 * (it.s.luma_depth - 8));
        if (signed < -bound or signed >= bound) return error.InvalidQpDelta;
        return signed;
    }

    fn transform(it: *Traversal, out: *Ctu, cu: *CodingUnit, x: u32, y: u32, log: u32, depth: u32, idx: usize, parent: [4]bool) !void {
        const fmt = it.s.chroma_format;
        const forced = log > it.s.log2_max_tb or (cu.nxn and depth == 0);
        const max_depth = it.s.intra_depth + @as(u32, @intFromBool(cu.nxn));
        const split = forced or (log > it.s.log2_min_tb and depth < max_depth and try it.d.decision(&it.c.split_transform[5 - log]));
        var coded = parent;
        const vertical: usize = if (fmt == 2) 2 else 1;
        if (fmt != 0 and (log > 2 or fmt == 3)) {
            for (0..2) |plane| {
                const j = 2 * plane;
                if (depth == 0 or parent[j]) {
                    coded[j] = try it.d.decision(&it.c.cbf_chroma[depth]);
                    if (fmt == 2 and (!split or log == 3)) coded[j + 1] = try it.d.decision(&it.c.cbf_chroma[depth]);
                }
            }
        }
        if (split) {
            const half = side(log - 1);
            for (0..4) |k| try it.transform(out, cu, x + @as(u32, @intCast(k % 2)) * half, y + @as(u32, @intCast(k / 2)) * half, log - 1, depth + 1, k, coded);
            return;
        }
        const luma = try it.d.decision(&it.c.cbf_luma[@intFromBool(depth == 0)]);
        if (it.need_delta and (luma or coded[0] or coded[1] or coded[2] or coded[3])) {
            cu.qp_delta = try it.delta();
            it.need_delta = false;
        }
        const quadrant: usize = if (cu.nxn) (x - cu.x) / (cu.size / 2) + 2 * ((y - cu.y) / (cu.size / 2)) else 0;
        try it.block(out, cu, luma, 0, x, y, log, cu.luma[quadrant], log < 4);
        // Subsampled chroma is coded once at the last 4x4 luma child.
        if (fmt == 0 or (fmt != 3 and log == 2 and idx != 3)) return;
        const cl = if (fmt == 3) log else @max(log - 1, 2);
        const cx = if (fmt == 3) x else (x & ~@as(u32, 7)) / 2;
        const cy = if (fmt == 3) y else (y & ~@as(u32, 7)) / (if (fmt == 1) @as(u32, 2) else 1);
        for (0..2) |plane| {
            for (0..vertical) |i| {
                try it.block(out, cu, coded[plane * 2 + i], plane + 1, cx, cy + @as(u32, @intCast(i)) * side(cl), cl, cu.chroma[if (fmt == 3) quadrant else 0], log < 4);
            }
        }
    }

    fn block(it: *Traversal, out: *Ctu, cu: *const CodingUnit, coded: bool, plane: usize, x: u32, y: u32, log: u32, mode: u8, directional: bool) !void {
        out.predictions[out.prediction_count] = .{
            .x = @intCast(x),
            .y = @intCast(y),
            .plane = @enumFromInt(plane),
            .size = @intCast(side(log)),
            .mode = mode,
            .unit_index = @intCast(out.unit_count - 1),
            .block_index = if (coded) @intCast(out.block_count) else null,
        };
        out.prediction_count += 1;
        if (!coded) return;
        const skip = it.p.transform_skip and !cu.bypass and log <= it.p.max_skip_log and try it.d.decision(&it.c.transform_skip[@intFromBool(plane != 0)]);
        const size = side(log);
        const b = Block{
            .unit_index = @intCast(out.unit_count - 1),
            .plane = @enumFromInt(plane),
            .x = x,
            .y = y,
            .size = size,
            .mode = mode,
            .skip = skip,
            .offset = out.level_count,
        };
        out.blocks[out.block_count] = b;
        out.block_count += 1;
        out.level_count += size * size;
        try residual.decode(&it.d, &it.c, log, plane != 0, if (directional) mode else 0, it.p.sign_data_hiding and !cu.bypass, out.levels[b.offset..out.level_count]);
    }
};
