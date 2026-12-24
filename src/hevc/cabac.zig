//! H.265 §9.3 binary arithmetic decoding. Probability models are separate
//! from the arithmetic registers so a caller can snapshot them for WPP.
const Bits = @import("bits.zig");

pub const Context = packed struct {
    state: u6,
    mps: bool,

    pub fn lpsRange(c: Context, range: u16) u16 {
        return range_lps[c.state][(range >> 6) & 3];
    }

    pub fn update(c: *Context, rare: bool) void {
        if (rare) {
            if (c.state == 0) c.mps = !c.mps;
            c.state = next_lps[c.state];
        } else if (c.state < 62) c.state += 1;
    }

    pub fn init(value: u8, slice_qp: i32) Context {
        const slope = 5 * @as(i32, value >> 4) - 45;
        const offset = 8 * @as(i32, value & 15) - 16;
        const qp = @min(51, @max(0, slice_qp));
        const pre = @min(126, @max(1, ((slope * qp) >> 4) + offset));
        return .{ .state = @intCast(if (pre >= 64) pre - 64 else 63 - pre), .mps = pre >= 64 };
    }
};

fn group(qp: i32, comptime values: []const u8) [values.len]Context {
    var result: [values.len]Context = undefined;
    for (&result, values) |*c, v| c.* = Context.init(v, qp);
    return result;
}

/// I-slice context groups, indexed by ctxInc within each syntax element.
pub const IntraContexts = struct {
    sao_merge: Context,
    sao_type: Context,
    split_cu: [3]Context,
    transquant_bypass: Context,
    cu_qp_delta: [2]Context,
    part_mode: Context,
    prev_luma: Context,
    chroma_mode: Context,
    split_transform: [3]Context,
    cbf_luma: [2]Context,
    cbf_chroma: [5]Context,
    transform_skip: [2]Context,
    last_x: [18]Context,
    last_y: [18]Context,
    significant_group: [4]Context,
    significant: [44]Context,
    greater_one: [24]Context,
    greater_two: [6]Context,
    res_scale_abs: [8]Context,
    res_scale_sign: [2]Context,
    chroma_qp_flag: Context,
    chroma_qp_idx: Context,

    pub fn init(qp: i32) IntraContexts {
        const neutral = Context.init(154, qp);
        const last = group(qp, &.{ 110, 110, 124, 125, 140, 153, 125, 127, 140, 109, 111, 143, 127, 111, 79, 108, 123, 63 });
        return .{
            .sao_merge = Context.init(153, qp),
            .sao_type = Context.init(200, qp),
            .split_cu = group(qp, &.{ 139, 141, 157 }),
            .transquant_bypass = neutral,
            .cu_qp_delta = @splat(neutral),
            .part_mode = Context.init(184, qp),
            .prev_luma = Context.init(184, qp),
            .chroma_mode = Context.init(63, qp),
            .split_transform = group(qp, &.{ 153, 138, 138 }),
            .cbf_luma = group(qp, &.{ 111, 141 }),
            .cbf_chroma = group(qp, &.{ 94, 138, 182, 154, 154 }),
            .transform_skip = group(qp, &.{ 139, 139 }),
            .last_x = last,
            .last_y = last,
            .significant_group = group(qp, &.{ 91, 171, 134, 141 }),
            .significant = group(qp, &.{
                111, 111, 125, 110, 110, 94,  124, 108, 124, 107, 125, 141, 179, 153,
                125, 107, 125, 141, 179, 153, 125, 107, 125, 141, 179, 153, 125, 140,
                139, 182, 182, 152, 136, 152, 136, 153, 136, 139, 111, 136, 139, 111,
                141, 111,
            }),
            .greater_one = group(qp, &.{
                140, 92,  137, 138, 140, 152, 138, 139, 153, 74,  149, 92,
                139, 107, 122, 152, 140, 179, 166, 182, 140, 227, 122, 197,
            }),
            .greater_two = group(qp, &.{ 138, 153, 136, 167, 152, 152 }),
            .res_scale_abs = @splat(neutral),
            .res_scale_sign = @splat(neutral),
            .chroma_qp_flag = neutral,
            .chroma_qp_idx = neutral,
        };
    }
};

pub const Decoder = struct {
    bits: Bits,
    range: u16 = 510,
    offset: u16,
    ended: bool = false,

    /// Input is an escaped, byte-aligned CABAC substream.
    pub fn init(bytes: []const u8) !Decoder {
        var bits = Bits{ .bytes = bytes };
        const offset = try bits.read(9);
        if (offset >= 510) return error.InvalidCabacOffset;
        return .{ .bits = bits, .offset = @intCast(offset) };
    }

    fn normalize(d: *Decoder) !void {
        while (d.range < 256) {
            const bit = try d.bits.flag();
            d.range <<= 1;
            d.offset = (d.offset << 1) | @intFromBool(bit);
        }
    }

    pub fn decision(d: *Decoder, c: *Context) !bool {
        if (d.ended) return error.EndOfCabac;
        const lps = c.lpsRange(d.range);
        d.range -= lps;
        const mps = c.mps;
        const rare = d.offset >= d.range;
        if (rare) {
            d.offset -= d.range;
            d.range = lps;
        }
        c.update(rare);
        try d.normalize();
        return mps != rare;
    }

    pub fn bypass(d: *Decoder) !bool {
        if (d.ended) return error.EndOfCabac;
        d.offset = (d.offset << 1) | @intFromBool(try d.bits.flag());
        if (d.offset < d.range) return false;
        d.offset -= d.range;
        return true;
    }

    pub fn bypassBits(d: *Decoder, n: u6) !u32 {
        if (n > 32) return error.InvalidSyntax;
        var value: u32 = 0;
        for (0..n) |_| value = (value << 1) | @intFromBool(try d.bypass());
        return value;
    }

    pub fn terminate(d: *Decoder) !bool {
        if (d.ended) return error.EndOfCabac;
        d.range -= 2;
        d.ended = d.offset >= d.range;
        if (!d.ended) try d.normalize();
        return d.ended;
    }
};

const next_lps = [64]u6{
    0,  0,  1,  2,  2,  4,  4,  5,  6,  7,  8,  9,  9,  11, 11, 12,
    13, 13, 15, 15, 16, 16, 18, 18, 19, 19, 21, 21, 22, 22, 23, 24,
    24, 25, 26, 26, 27, 27, 28, 29, 29, 30, 30, 30, 31, 32, 32, 33,
    33, 33, 34, 34, 35, 35, 35, 36, 36, 36, 37, 37, 37, 38, 38, 63,
};

// Normative LPS ranges indexed by probability state and quantized range.
const range_lps = [64][4]u8{
    .{ 128, 176, 208, 240 }, .{ 128, 167, 197, 227 }, .{ 128, 158, 187, 216 }, .{ 123, 150, 178, 205 },
    .{ 116, 142, 169, 195 }, .{ 111, 135, 160, 185 }, .{ 105, 128, 152, 175 }, .{ 100, 122, 144, 166 },
    .{ 95, 116, 137, 158 },  .{ 90, 110, 130, 150 },  .{ 85, 104, 123, 142 },  .{ 81, 99, 117, 135 },
    .{ 77, 94, 111, 128 },   .{ 73, 89, 105, 122 },   .{ 69, 85, 100, 116 },   .{ 66, 80, 95, 110 },
    .{ 62, 76, 90, 104 },    .{ 59, 72, 86, 99 },     .{ 56, 69, 81, 94 },     .{ 53, 65, 77, 89 },
    .{ 51, 62, 73, 85 },     .{ 48, 59, 69, 80 },     .{ 46, 56, 66, 76 },     .{ 43, 53, 63, 72 },
    .{ 41, 50, 59, 69 },     .{ 39, 48, 56, 65 },     .{ 37, 45, 54, 62 },     .{ 35, 43, 51, 59 },
    .{ 33, 41, 48, 56 },     .{ 32, 39, 46, 53 },     .{ 30, 37, 43, 50 },     .{ 29, 35, 41, 48 },
    .{ 27, 33, 39, 45 },     .{ 26, 31, 37, 43 },     .{ 24, 30, 35, 41 },     .{ 23, 28, 33, 39 },
    .{ 22, 27, 32, 37 },     .{ 21, 26, 30, 35 },     .{ 20, 24, 29, 33 },     .{ 19, 23, 27, 31 },
    .{ 18, 22, 26, 30 },     .{ 17, 21, 25, 28 },     .{ 16, 20, 23, 27 },     .{ 15, 19, 22, 25 },
    .{ 14, 18, 21, 24 },     .{ 14, 17, 20, 23 },     .{ 13, 16, 19, 22 },     .{ 12, 15, 18, 21 },
    .{ 12, 14, 17, 20 },     .{ 11, 14, 16, 19 },     .{ 11, 13, 15, 18 },     .{ 10, 12, 15, 17 },
    .{ 10, 12, 14, 16 },     .{ 9, 11, 13, 15 },      .{ 9, 11, 12, 14 },      .{ 8, 10, 12, 14 },
    .{ 8, 9, 11, 13 },       .{ 7, 9, 11, 12 },       .{ 7, 9, 10, 12 },       .{ 7, 8, 10, 11 },
    .{ 6, 8, 9, 11 },        .{ 6, 7, 9, 10 },        .{ 6, 7, 8, 9 },         .{ 2, 2, 2, 2 },
};
