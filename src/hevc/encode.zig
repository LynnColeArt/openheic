//! Single-IDR HEVC with 16x16 CTUs and 4x4 transform blocks.
//! Lossless uses transquant bypass. Lossy prediction uses decoded neighbors.
const transform = @import("transform.zig");
const std = @import("std");
const cabac = @import("cabac.zig");
const intra = @import("intra.zig");
const residual = @import("residual.zig");
const write = @import("write.zig");
const Picture = @import("reconstruct.zig").Picture;
const Plane = @import("predict.zig").Plane;
const Stream = write.Stream;
const Arithmetic = write.Arithmetic;

pub const Compression = union(enum) {
    lossless,
    /// 0..100, higher is finer. Even quality 100 uses quantization.
    quality: u8,
    /// Explicit HEVC luma QP, 0..51.
    qp: u8,
};

pub const Search = enum {
    /// Fixed 8x8 units with DC and axial prediction.
    fast,
    /// Rate-distortion search of all intra directions and both CU sizes.
    full,
};

pub const Options = struct {
    search: Search = .fast,
    compression: Compression = .lossless,
    /// Applied to both chroma planes before HEVC chroma QP mapping.
    chroma_qp_offset: i8 = 0,
    /// VUI signalling only. The encoder never rescales samples.
    full_range: bool = true,
    chroma_location: u8 = 0,
};

// Resolve once for the entire grid. The PPS, CABAC initialization and
// local reconstruction must all agree on the same component quantizers.
const Quantization = struct {
    qp: ?i32,
    offset: i32,

    fn init(opts: Options, depth: u32, format: u32) !Quantization {
        const qp: ?i32 = switch (opts.compression) {
            .lossless => null,
            .qp => |q| if (q <= 51) q else return error.InvalidQp,
            .quality => |q| blk: {
                if (q > 100) return error.InvalidQuality;
                // Older FFmpeg builds have incomplete inverse scaling
                // tables for 12-bit QP 50 and 51. Direct QP stays exact.
                const mapped = ((100 - @as(u32, q)) * 51 + 50) / 100;
                break :blk @intCast(if (depth == 12) @min(mapped, 49) else mapped);
            },
        };
        const offset: i32 = opts.chroma_qp_offset;
        if (offset < -12 or offset > 12 or (offset != 0 and (qp == null or format == 0))) return error.InvalidChromaQpOffset;
        // Signal only the effective offset when chroma QP would saturate.
        // 4:2:0 maps 44..57 to 38..51 before the bit-depth adjustment.
        const max_qp: i32 = if (format == 1) 57 else 51;
        const ceiling = if (depth == 12 and opts.compression == .quality) max_qp - 2 else max_qp;
        return .{ .qp = qp, .offset = @min(offset, ceiling - (qp orelse 0)) };
    }
};

pub const Layout = struct {
    format: u32,
    width: u32,
    height: u32,
    dx: u32,
    dy: u32,
};

fn validatePlane(p: Plane, depth: u32) !void {
    if (p.depth != depth) return error.UnsupportedBitDepth;
    if (p.stride < p.width or p.samples.len < p.width or p.height - 1 > (p.samples.len - p.width) / p.stride) return error.InvalidPlane;
    const limit = @as(u16, 1) << @intCast(depth);
    for (0..p.height) |y| for (p.row(y)) |v| {
        if (v >= limit) return error.SampleOutOfRange;
    };
}

fn layout(pic: Picture, w: usize, h: usize) !Layout {
    const y = pic.y;
    if (y.width == 0 or y.height == 0 or w == 0 or h == 0 or w > 65528 or h > 65528) return error.InvalidDimensions;
    if (y.depth != 8 and y.depth != 10 and y.depth != 12) return error.UnsupportedBitDepth;
    try validatePlane(y, y.depth);
    var f: u32 = 0;
    if (pic.cb) |cb| {
        const cr = pic.cr orelse return error.InvalidPlane;
        if (cr.width != cb.width or cr.height != cb.height) return error.InvalidDimensions;
        if (cb.width == y.width and cb.height == y.height) {
            f = 3;
        } else if (y.width % 2 == 0 and cb.width == y.width / 2) {
            if (cb.height == y.height) {
                f = 2;
            } else if (y.height % 2 == 0 and cb.height == y.height / 2) {
                f = 1;
            } else return error.InvalidDimensions;
        } else return error.InvalidDimensions;
        try validatePlane(cb, y.depth);
        try validatePlane(cr, y.depth);
    } else if (pic.cr != null) return error.InvalidPlane;
    return .{
        .format = f,
        .width = @intCast(std.mem.alignForward(usize, w, 8)),
        .height = @intCast(std.mem.alignForward(usize, h, 8)),
        .dx = if (f == 1 or f == 2) 2 else 1,
        .dy = if (f == 1) 2 else 1,
    };
}

// Range extensions, Main 4:4:4 Still Picture or Main 4:4:4 16 Still
// Picture, level 8.5. Both permit monochrome and subsampled pictures.
fn profile(s: *Stream, depth: u32) !void {
    try s.bits(4, 8);
    try s.bits(1 << 27, 32);
    const constraints: u16 = if (depth == 8) 0x0e00 else 0;
    try s.bits(0x9030 | constraints, 16); // progressive, frame only, intra, one picture
    try s.bits(0, 32);
    try s.bits(255, 8);
}

fn ordering(s: *Stream) !void {
    try s.flag(false);
    try s.ue(0); // one picture in DPB
    try s.ue(0); // no reordering
    try s.ue(0);
}

fn headers(s: *Stream, depth: u32, width: u32, height: u32, l: Layout, opts: Options, quant: Quantization) !void {
    try s.start(32);
    try s.bits(0x0c01ffff, 32); // VPS 0, one layer and temporal sublayer
    try profile(s, depth);
    try ordering(s);
    try s.bits(0, 6);
    try s.ue(0);
    try s.bits(0, 2); // no timing or extensions
    try s.alignOne();

    try s.start(33);
    try s.bits(1, 8);
    try profile(s, depth);
    try s.ue(0);
    try s.ue(l.format);
    if (l.format == 3) try s.flag(false);
    try s.ue(l.width);
    try s.ue(l.height);
    const crop = l.width != width or l.height != height;
    try s.flag(crop);
    if (crop) {
        try s.ue(0);
        try s.ue((l.width - width) / l.dx);
        try s.ue(0);
        try s.ue((l.height - height) / l.dy);
    }
    try s.ue(depth - 8);
    try s.ue(depth - 8);
    try s.ue(0);
    try ordering(s);
    try s.ue(0); // min CB 8
    try s.ue(1); // CTU 16
    try s.ue(0); // min TB 4
    try s.ue(1); // max TB 8
    try s.ue(1);
    try s.ue(if (opts.search == .full) 2 else 1); // allow 16 -> 8 -> 4
    try s.bits(0, 4); // no scaling lists, AMP, SAO or PCM
    try s.ue(0);
    try s.bits(0, 3); // long-term references, temporal MVP, smoothing
    try s.flag(true); // VUI
    try s.bits(0, 2);
    try s.flag(true); // video signal type present
    try s.bits(5, 3);
    try s.flag(opts.full_range);
    try s.flag(false); // no colour description
    try s.flag(opts.chroma_location != 0);
    if (opts.chroma_location != 0) {
        if (l.format != 1 or opts.chroma_location > 5) return error.InvalidChromaLocation;
        try s.ue(opts.chroma_location);
        try s.ue(opts.chroma_location);
    }
    try s.bits(0, 6); // no field flags, display window, timing or restrictions
    try s.flag(false); // SPS extension
    try s.alignOne();

    try s.start(34);
    try s.ue(0);
    try s.ue(0);
    try s.bits(0, 7); // no dependent slices, output flags, sign hiding or CABAC init
    try s.ue(0);
    try s.ue(0);
    const qp = quant.qp;
    try s.se((qp orelse 26) - 26);
    try s.bits(0, 3); // no constrained prediction, transform skip or CU delta
    try s.se(quant.offset);
    try s.se(quant.offset);
    try s.bits(0, 3); // slice chroma offsets and weighted prediction
    try s.flag(qp == null); // transquant_bypass_enabled_flag
    try s.bits(0, 3); // tiles, WPP, loop filter across slices
    // Use default in-loop deblocking for quantized pictures only.
    if (qp == null) try s.bits(0b101, 3) else try s.flag(false);
    try s.bits(0, 2); // scaling lists and list modification
    try s.ue(0);
    try s.bits(0, 2);
    try s.alignOne();
}

fn sliceHeader(s: *Stream) !void {
    try s.start(20); // IDR_N_LP
    try s.bits(0b10, 2);
    try s.ue(0);
    try s.ue(2); // I slice
    try s.ue(0);
    try s.alignOne();
}

fn sample(p: Plane, x: usize, y: usize) i32 {
    return p.row(@min(y, p.height - 1))[@min(x, p.width - 1)];
}

// A CTU row needs its own 16 lines and the last line of the preceding
// row. Intra prediction always uses unfiltered reconstructed samples.
const History = struct {
    data: []u16,
    stride: usize,
    qp: u32,

    fn at(h: History, x: usize, y: usize) *u16 {
        return &h.data[(y % 17) * h.stride + x];
    }
};

fn reference(p: Plane, history: ?History, x: usize, y: usize) i32 {
    return if (history) |h| h.at(x, y).* else sample(p, x, y);
}

pub const Block = struct {
    diff: [16]i16,
    cost: u32,

    // Only the adjacent four samples enter DC and axial predictions.
    // Replicate edges for coded padding and substitute absent references.
    fn predict(p: Plane, history: ?History, x: usize, y: usize, mode: u8, luma: bool) Block {
        const mid = @as(i32, 1) << @intCast(p.depth - 1);
        const corner = if (x == 0 and y == 0) mid else reference(p, history, x -| 1, y -| 1);
        var top: [4]i32 = undefined;
        var left: [4]i32 = undefined;
        var sum: i32 = 4;
        for (0..4) |i| {
            top[i] = if (y == 0) corner else reference(p, history, x + i, y - 1);
            left[i] = if (x == 0) corner else reference(p, history, x - 1, y + i);
            sum += top[i] + left[i];
        }
        const dc = sum >> 3;
        var block = Block{ .diff = undefined, .cost = 0 };
        for (0..4) |j| for (0..4) |i| {
            var pred = switch (mode) {
                10 => left[j],
                26 => top[i],
                else => dc,
            };
            if (luma) {
                if (mode == 10 and j == 0) pred += (top[i] - corner) >> 1;
                if (mode == 26 and i == 0) pred += (left[j] - corner) >> 1;
                if (mode == 1 and (i == 0 or j == 0)) {
                    const a = if (i == 0) left[j] else dc;
                    const b = if (j == 0) top[i] else dc;
                    pred = (a + b + 2 * dc + 2) >> 2;
                }
                pred = std.math.clamp(pred, 0, 2 * mid - 1);
            }
            const v = sample(p, x + i, y + j) - pred;
            block.diff[j * 4 + i] = @intCast(v);
            block.cost += @abs(v);
        };
        if (history) |h| {
            const residuals = block.diff;
            transform.quantize4(&block.diff, h.qp, p.depth, luma);
            var decoded = block.diff;
            block.cost = 0;
            for (decoded) |level| block.cost += @abs(level);
            if (block.cost != 0) transform.inverse(&decoded, 4, h.qp, p.depth, luma, false, null);
            for (0..4) |j| for (0..4) |i| {
                const k = 4 * j + i;
                const pred = sample(p, x + i, y + j) - residuals[k];
                h.at(x + i, y + j).* = @intCast(std.math.clamp(pred + decoded[k], 0, 2 * mid - 1));
            };
        }
        return block;
    }
};

fn remainder(a: anytype, v: u32, rice: u5) !void {
    const q = v >> rice;
    if (q < 3) {
        for (0..q) |_| try a.bypass(true);
        try a.bypass(false);
        return a.bypassBits(v, rice);
    }
    const tail = v - (@as(u32, 2) << rice);
    const k: u5 = @intCast(31 - @clz(tail));
    for (0..3 + k - rice) |_| try a.bypass(true);
    try a.bypass(false);
    try a.bypassBits(tail, k);
}

fn prefix(a: anytype, ctx: *[18]cabac.Context, chroma: bool, pos: usize) !void {
    const base: usize = if (chroma) 15 else 0;
    for (0..3) |i| {
        try a.decision(&ctx[base + i], pos > i);
        if (pos == i) break;
    }
}

fn coefficients(a: anytype, c: *cabac.IntraContexts, b: *const Block, mode: u8, chroma: bool) !void {
    if (b.cost == 0) return;
    const order = residual.scanOrder(mode);
    const scan = residual.orderTable(2, order);
    var levels: [16]i16 = undefined;
    var n: usize = 0;
    var j: usize = 16;
    while (j != 0) {
        j -= 1;
        const p = scan[j];
        const v = b.diff[4 * p.y + p.x];
        if (n == 0) {
            if (v == 0) continue;
            try prefix(a, &c.last_x, chroma, if (order == .vertical) p.y else p.x);
            try prefix(a, &c.last_y, chroma, if (order == .vertical) p.x else p.y);
        } else {
            const idx = residual.significance(2, chroma, order, 0, 0, p);
            try a.decision(&c.significant[idx], v != 0);
            if (v == 0) continue;
        }
        levels[n] = v;
        n += 1;
    }
    const set: usize = if (chroma) 4 else 0;
    var state: usize = 1;
    var first: ?usize = null;
    for (levels[0..@min(n, 8)], 0..) |v, i| {
        const large = @abs(v) > 1;
        try a.decision(&c.greater_one[4 * set + state], large);
        if (large) {
            if (first == null) first = i;
            state = 0;
        } else if (state != 0 and state < 3) state += 1;
    }
    if (first) |i| try a.decision(&c.greater_two[set], @abs(levels[i]) > 2);
    var signs: u32 = 0;
    for (levels[0..n]) |v| signs = (signs << 1) | @intFromBool(v < 0);
    try a.bypassBits(signs, @intCast(n));
    var rice: u5 = 0;
    for (levels[0..n], 0..) |v, i| {
        const magnitude = @abs(v);
        const base: u32 = if (i >= 8) 1 else if (first == i) 3 else 2;
        if (magnitude < base) continue;
        try remainder(a, magnitude - base, rice);
        if (rice < 4 and magnitude > (@as(u32, 3) << rice)) rice += 1;
    }
}

pub fn modeBits(a: anytype, c: *cabac.IntraContexts, mode: u8, left: u8, above: u8) !void {
    const candidates = intra.candidates(left, above);
    const idx = std.mem.indexOfScalar(u8, &candidates, mode);
    try a.decision(&c.prev_luma, idx != null);
    if (idx) |i| {
        try a.bypass(i != 0);
        if (i != 0) try a.bypass(i == 2);
    } else {
        var rem = mode;
        for (candidates) |v| rem -= @intFromBool(v < mode);
        try a.bypassBits(rem, 5);
    }
}

// One 8x8 luma region and its chroma transforms. Both search paths
// signal the same child flags, including paired 4:2:2 chroma blocks.
pub const Group = struct {
    blocks: [3][4]Block = undefined,
    present: [3]bool = @splat(false),

    pub fn emit(g: *const Group, a: anytype, c: *cabac.IntraContexts, fmt: u32, depth: usize, parent: [2]bool, luma: u8, chroma: u8) !void {
        try a.decision(&c.split_transform[2], true);
        if (fmt != 0) for (parent, 1..) |enabled, k| {
            if (!enabled) continue;
            if (fmt == 2) {
                for (g.blocks[k][0..2]) |*b| try a.decision(&c.cbf_chroma[depth], b.cost != 0);
            } else try a.decision(&c.cbf_chroma[depth], g.present[k]);
        };
        for (&g.blocks[0], 0..) |*b, i| {
            if (fmt == 3) for (1..3) |k| {
                if (g.present[k]) try a.decision(&c.cbf_chroma[depth + 1], g.blocks[k][i].cost != 0);
            };
            try a.decision(&c.cbf_luma[0], b.cost != 0);
            try coefficients(a, c, b, luma, false);
            if (fmt == 3) {
                for (1..3) |k| try coefficients(a, c, &g.blocks[k][i], chroma, true);
            } else if (i == 3 and fmt != 0) {
                const n: usize = if (fmt == 2) 2 else 1;
                for (1..3) |k| for (g.blocks[k][0..n]) |*ch| try coefficients(a, c, ch, chroma, true);
            }
        }
    }
};

const Encoder = struct {
    a: Arithmetic,
    c: cabac.IntraContexts,
    pic: Picture,
    layout: Layout,
    history: [3]?History = @splat(null),
    left: [2]u8 = undefined,
    above: [2]u8 = undefined,

    fn unit(e: *Encoder, x: usize, y: usize) !void {
        const c = &e.c;
        const a = &e.a;
        if (e.history[0] == null) try a.decision(&c.transquant_bypass, true);
        try a.decision(&c.part_mode, true);
        // Rank modes by source-domain SAD. Only the selected mode needs
        // the closed prediction loop and a forward/inverse transform.
        var mode: u8 = 1;
        var best: u32 = std.math.maxInt(u32);
        var luma: [4]Block = undefined;
        for ([_]u8{ 1, 10, 26 }) |m| {
            var trial: [4]Block = undefined;
            var score: u32 = 0;
            for (&trial, 0..) |*b, i| {
                b.* = Block.predict(e.pic.y, null, x + 4 * (i % 2), y + 4 * (i / 2), m, true);
                score += b.cost;
            }
            if (score < best) {
                best = score;
                mode = m;
                luma = trial;
            }
            if (best == 0) break;
        }
        if (e.history[0]) |h| {
            for (&luma, 0..) |*b, i| {
                b.* = Block.predict(e.pic.y, h, x + 4 * (i % 2), y + 4 * (i / 2), mode, true);
            }
        }
        const row = (y / 8) % 2;
        const col = (x / 8) % 2;
        try modeBits(a, c, mode, e.left[row], e.above[col]);
        e.left[row] = mode;
        e.above[col] = mode;
        const fmt = e.layout.format;
        var group = Group{};
        group.blocks[0] = luma;
        if (fmt != 0) {
            try a.decision(&c.chroma_mode, false); // derived mode
            const cols = 2 / e.layout.dx;
            const n = cols * (2 / e.layout.dy);
            for ([_]Plane{ e.pic.cb.?, e.pic.cr.? }, 1..) |p, k| {
                for (group.blocks[k][0..n], 0..) |*b, i| {
                    b.* = Block.predict(p, e.history[k], x / e.layout.dx + 4 * (i % cols), y / e.layout.dy + 4 * (i / cols), mode, false);
                    if (b.cost != 0) group.present[k] = true;
                }
            }
        }
        try group.emit(a, c, fmt, 0, .{ true, true }, mode, mode);
    }

    fn picture(e: *Encoder) !void {
        var y: usize = 0;
        while (y < e.layout.height) : (y += 16) {
            e.left = @splat(1);
            var x: usize = 0;
            while (x < e.layout.width) : (x += 16) {
                // Above-mode prediction does not cross CTU rows.
                e.above = @splat(1);
                if (x + 16 <= e.layout.width and y + 16 <= e.layout.height) {
                    const inc = @as(usize, @intFromBool(x != 0)) + @as(usize, @intFromBool(y != 0));
                    try e.a.decision(&e.c.split_cu[inc], true);
                }
                for (0..4) |i| {
                    const px = x + 8 * (i % 2);
                    const py = y + 8 * (i / 2);
                    if (px < e.layout.width and py < e.layout.height) try e.unit(px, py);
                }
                try e.a.terminate(x + 16 >= e.layout.width and y + 16 >= e.layout.height);
            }
        }
    }
};

/// One validated picture and a common coded layout for every tile.
/// The visible portion of an edge tile is a strided view. sample() extends
/// its boundary through the tile and the final coding unit.
pub const Tiles = struct {
    pic: Picture,
    options: Options,
    quant: Quantization,
    coded: Layout,
    width: u32,
    height: u32,
    columns: usize,
    rows: usize,

    pub fn init(pic: Picture, options: Options, w: usize, h: usize) !Tiles {
        const l = try layout(pic, w, h);
        const quant = try Quantization.init(options, pic.y.depth, l.format);
        if (w % l.dx != 0 or h % l.dy != 0) return error.InvalidTileSize;
        const columns = (pic.y.width - 1) / w + 1;
        const rows = (pic.y.height - 1) / h + 1;
        if (columns > 256 or rows > 256) return error.TooManyTiles;
        return .{
            .pic = pic,
            .options = options,
            .quant = quant,
            .coded = l,
            .width = @intCast(w),
            .height = @intCast(h),
            .columns = columns,
            .rows = rows,
        };
    }

    fn view(t: *const Tiles, p: Plane, i: usize, dx: usize, dy: usize) Plane {
        const w = t.width / dx;
        const h = t.height / dy;
        const x = (i % t.columns) * w;
        const y = (i / t.columns) * h;
        return .{
            .samples = p.samples[y * p.stride + x ..],
            .width = @min(w, p.width - x),
            .height = @min(h, p.height - y),
            .stride = p.stride,
            .depth = p.depth,
        };
    }

    /// The first tile supplies the shared VPS, SPS and PPS.
    pub fn first(t: *const Tiles, allocator: std.mem.Allocator) ![]u8 {
        var s = Stream{ .allocator = allocator };
        errdefer s.bytes.deinit(allocator);
        try headers(&s, t.pic.y.depth, t.width, t.height, t.coded, t.options, t.quant);
        try t.slice(&s, 0);
        return s.bytes.toOwnedSlice(allocator);
    }

    /// Append an independent IDR directly to the destination. The caller
    /// replaces the four-byte Annex B start code with the NAL length.
    pub fn appendIdr(t: *const Tiles, allocator: std.mem.Allocator, out: *std.ArrayList(u8), i: usize) !void {
        var s = Stream{ .allocator = allocator, .bytes = out.* };
        defer out.* = s.bytes;
        try t.slice(&s, i);
    }

    fn slice(t: *const Tiles, s: *Stream, i: usize) !void {
        std.debug.assert(i < t.columns * t.rows);
        const l = t.coded;
        const pic = Picture{
            .y = t.view(t.pic.y, i, 1, 1),
            .cb = if (t.pic.cb) |p| t.view(p, i, l.dx, l.dy) else null,
            .cr = if (t.pic.cr) |p| t.view(p, i, l.dx, l.dy) else null,
        };
        try sliceHeader(s);
        const qp = t.quant.qp;
        if (t.options.search == .full) return @import("search.zig").picture(s, pic, l, qp, t.quant.offset);
        var e = Encoder{ .a = .{ .stream = s }, .c = cabac.IntraContexts.init(qp orelse 26), .pic = pic, .layout = l };
        const yn: usize = 17 * l.width;
        const cn = if (l.format == 0) 0 else yn / l.dx;
        const rows = if (qp != null) try s.allocator.alloc(u16, yn + 2 * cn) else null;
        defer if (rows) |buf| s.allocator.free(buf);
        if (rows) |buf| {
            const depth = pic.y.depth;
            const yqp = @as(u32, @intCast(qp.?)) + 6 * (depth - 8);
            const cqp = transform.chromaQp(qp.?, t.quant.offset, depth, l.format);
            e.history[0] = .{ .data = buf[0..yn], .stride = l.width, .qp = yqp };
            for (0..2) |k| e.history[k + 1] = .{ .data = buf[yn + k * cn ..][0..cn], .stride = l.width / l.dx, .qp = cqp };
        }
        try e.picture();
    }
};

/// Encode one planar picture to an owned Annex B VPS/SPS/PPS/IDR stream.
/// Samples are read only. Free the returned slice with the supplied allocator.
pub fn encodeIntra(allocator: std.mem.Allocator, pic: Picture, options: Options) ![]u8 {
    const tiles = try Tiles.init(pic, options, pic.y.width, pic.y.height);
    return tiles.first(allocator);
}

/// Explicit lossless entry point. Reject contradictory compression options.
pub fn encodeLossless(allocator: std.mem.Allocator, pic: Picture, options: Options) ![]u8 {
    if (options.compression != .lossless) return error.InvalidCompression;
    return encodeIntra(allocator, pic, options);
}
