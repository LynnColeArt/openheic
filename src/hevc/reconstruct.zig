//! Single-slice intra reconstruction, with optional in-loop filtering.
const Filter = @import("filter.zig");
const std = @import("std");
const sets = @import("sets.zig");
const slice = @import("slice.zig");
const intra = @import("intra.zig");
const transform = @import("transform.zig");
const predict = @import("predict.zig");
const Sps = sets.Sps;
const Pps = sets.Pps;
pub const Plane = predict.Plane;

pub const Picture = struct {
    y: Plane,
    cb: ?Plane,
    cr: ?Plane,
};

pub const Frame = struct {
    coded: Picture,
    visible: Picture,
};

fn divisor(s: *const Sps, chroma: bool) [2]usize {
    return .{ if (chroma and (s.chroma_format == 1 or s.chroma_format == 2)) 2 else 1, if (chroma and s.chroma_format == 1) 2 else 1 };
}

/// Number of u16 samples, including coded padding on all planes.
pub fn sampleCount(s: *const Sps) !usize {
    if (s.coded_width == 0 or s.coded_height == 0 or s.coded_width > 65535 or s.coded_height > 65535 or
        s.width == 0 or s.height == 0 or s.width > s.coded_width or s.height > s.coded_height or
        s.crop_left > s.coded_width - s.width or s.crop_top > s.coded_height - s.height) return error.InvalidDimensions;
    const div = divisor(s, true);
    if (s.coded_width % div[0] != 0 or s.coded_height % div[1] != 0 or
        s.width % div[0] != 0 or s.height % div[1] != 0 or
        s.crop_left % div[0] != 0 or s.crop_top % div[1] != 0) return error.InvalidDimensions;
    const y = @as(u64, s.coded_width) * s.coded_height;
    const count = y + if (s.chroma_format == 0) 0 else 2 * (y / (div[0] * div[1]));
    if (count > std.math.maxInt(usize) / 2) return error.PictureTooLarge;
    return @intCast(count);
}

fn takePlane(s: *const Sps, chroma: bool, buf: *[]u16) Plane {
    const div = divisor(s, chroma);
    const width = s.coded_width / div[0];
    const height = s.coded_height / div[1];
    const samples = buf.*[0 .. width * height];
    buf.* = buf.*[samples.len..];
    return .{ .samples = samples, .width = width, .height = height, .stride = width, .depth = if (chroma) s.chroma_depth else s.luma_depth };
}

fn crop(p: Plane, s: *const Sps, chroma: bool) Plane {
    const div = divisor(s, chroma);
    const offset = s.crop_top / div[1] * p.stride + s.crop_left / div[0];
    const w = s.width / div[0];
    const h = s.height / div[1];
    return .{ .samples = p.samples[offset..][0 .. (h - 1) * p.stride + w], .width = w, .height = h, .stride = p.stride, .depth = p.depth };
}

// A quantization group can span several CUs. Only one carries its delta.
// Left and above predictors outside the CTU use the preceding group's QP.
fn quantizers(s: *const Sps, p: *const Pps, ctu: *const intra.Ctu, prev: *i32) [64]i32 {
    var result: [64]i32 = @splat(prev.*);
    const depth = p.cu_qp_delta_depth orelse return result;
    const group = @as(u32, 1) << @intCast(s.log2_ctb_size - depth);
    const bias: i32 = @intCast(6 * (s.luma_depth - 8));
    // Store QP at minimum-CU granularity. CUs before the first coded
    // residual keep the predictor, even if a later CU signals a delta.
    var grid: [8][8]i32 = undefined;
    const cell = @as(u32, 1) << @intCast(s.log2_min_cb);
    var group_x: u32 = 0;
    var group_y: u32 = 0;
    var qp = prev.*;
    for (ctu.units[0..ctu.unit_count], 0..) |cu, i| {
        const x = (cu.x - ctu.x) / cell;
        const y = (cu.y - ctu.y) / cell;
        const span = cu.size / cell;
        const gx = (cu.x - ctu.x) / group;
        const gy = (cu.y - ctu.y) / group;
        if (i == 0 or gx != group_x or gy != group_y) {
            group_x = gx;
            group_y = gy;
            const a = if (x == 0) prev.* else grid[y][x - 1];
            const b = if (y == 0) prev.* else grid[y - 1][x];
            qp = (a + b + 1) >> 1;
        }
        if (cu.qp_delta) |delta| qp = @mod(qp + delta + bias, 52 + bias) - bias;
        for (grid[y..][0..span]) |*row| @memset(row[x..][0..span], qp);
        result[i] = qp;
        prev.* = qp;
    }
    return result;
}

fn render(s: *const Sps, p: *const Pps, h: slice.Independent, ctu: *intra.Ctu, planes: Picture, tile: predict.Tile, prev: *i32, filter: ?Filter) void {
    const qps = quantizers(s, p, ctu, prev);
    if (filter) |f| f.record(ctu, &qps);
    const lists: ?*const sets.ScalingLists = if (p.scaling) |*m| m else if (s.scaling) |*m| m else null;
    for (ctu.predictions[0..ctu.prediction_count]) |pred| {
        const luma = pred.plane == .y;
        const plane = switch (pred.plane) {
            .y => planes.y,
            .cb => planes.cb.?,
            .cr => planes.cr.?,
        };
        const div = divisor(s, !luma);
        const bounds = predict.Tile{ .left = tile.left / div[0], .right = tile.right / div[0], .top = tile.top / div[1], .bottom = tile.bottom / div[1] };
        var residual: ?[]const i16 = null;
        if (pred.block_index) |index| {
            const block = ctu.blocks[index];
            const coeff = ctu.levels[block.offset..][0 .. block.size * block.size];
            if (!ctu.units[pred.unit_index].bypass) {
                const yqp = qps[pred.unit_index];
                const offset = if (pred.plane == .cb) p.cb_qp_offset + h.cb_qp_offset else p.cr_qp_offset + h.cr_qp_offset;
                const bias: i32 = @intCast(6 * (plane.depth - 8));
                const qp: u32 = if (luma) @intCast(yqp + bias) else transform.chromaQp(yqp, offset, plane.depth, s.chroma_format);
                const weights = if (lists) |m| &m[@ctz(block.size) - 2][@intFromEnum(block.plane)] else null;
                transform.inverse(coeff, block.size, qp, plane.depth, luma, block.skip, weights);
            }
            residual = coeff;
        }
        predict.reconstruct(plane, bounds, pred.x, pred.y, pred.size, pred.mode, luma, luma or s.chroma_format == 3, s.strong_intra_smoothing, residual);
    }
}

/// Decode one complete independent intra slice into caller-owned planar storage.
/// The returned views borrow storage. Its contents are unspecified on error.
pub fn reconstruct(s: *const Sps, p: *const Pps, sl: *const slice.IntraSlice, storage: []u16) !Frame {
    return run(null, s, p, sl, storage);
}

/// Decode and filter a complete intra picture. Scratch memory is released
/// before returning. Both views borrow the caller's sample storage.
pub fn decode(allocator: std.mem.Allocator, s: *const Sps, p: *const Pps, sl: *const slice.IntraSlice, storage: []u16) !Frame {
    return run(allocator, s, p, sl, storage);
}

fn run(allocator: ?std.mem.Allocator, s: *const Sps, p: *const Pps, sl: *const slice.IntraSlice, storage: []u16) !Frame {
    const len = try sampleCount(s);
    if (storage.len < len) return error.BufferTooSmall;
    if (!sl.prefix.first or sl.address != 0) return error.IncompletePicture;
    if (s.luma_depth > 12 or s.chroma_depth > 12) return error.UnsupportedBitDepth;
    var walk = try intra.Traversal.init(s, p, sl);
    const filter = if (allocator) |a| try Filter.init(a, &walk) else null;
    defer if (filter) |f| f.deinit(allocator.?);
    var buf = storage[0..len];
    // An out-of-range sample marks positions not yet visited in Z order.
    @memset(buf, predict.unavailable);
    const y = takePlane(s, false, &buf);
    const cb = if (s.chroma_format != 0) takePlane(s, true, &buf) else null;
    const cr = if (s.chroma_format != 0) takePlane(s, true, &buf) else null;
    const planes = Picture{ .y = y, .cb = cb, .cr = cr };
    const size = @as(usize, 1) << @intCast(s.log2_ctb_size);
    var ctu: intra.Ctu = undefined;
    var prev = walk.header.qp;
    var remaining = walk.cols[p.columns] * walk.rows[p.rows];
    while (!walk.done) {
        // Traversal advances to the next tile before returning its last CTU.
        const tile = predict.Tile{
            .left = walk.cols[walk.tx] * size,
            .right = @min(y.width, walk.cols[walk.tx + 1] * size),
            .top = walk.rows[walk.ty] * size,
            .bottom = @min(y.height, walk.rows[walk.ty + 1] * size),
        };
        if (walk.x * size == tile.left and (p.entropy_sync or walk.y * size == tile.top)) prev = walk.header.qp;
        if (!try walk.next(&ctu)) return error.IncompletePicture;
        render(s, p, walk.header, &ctu, planes, tile, &prev, filter);
        remaining -= 1;
    }
    if (remaining != 0) return error.IncompletePicture;
    if (filter) |f| f.apply(&walk, .{ y, cb, cr });
    return .{ .coded = planes, .visible = .{
        .y = crop(y, s, false),
        .cb = if (cb) |v| crop(v, s, true) else null,
        .cr = if (cr) |v| crop(v, s, true) else null,
    } };
}
