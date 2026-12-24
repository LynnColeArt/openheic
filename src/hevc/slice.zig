//! H.265 §7.3.6 single-layer I slice segment headers.
const Bits = @import("bits.zig");
const sets = @import("sets.zig");
const Sps = sets.Sps;
const Pps = sets.Pps;

pub const Prefix = struct { first: bool, no_output_of_prior_pics: bool, pps_id: u32 };

pub fn prefix(b: *Bits, t: u6) !Prefix {
    if (t > 31) return error.WrongNalType;
    return .{
        .first = try b.flag(),
        .no_output_of_prior_pics = t >= 16 and t <= 23 and try b.flag(),
        .pps_id = try b.ue(63),
    };
}

pub const Independent = struct {
    reserved: u32 = 0,
    output: bool = true,
    colour_plane: u32 = 0,
    poc_lsb: u32 = 0,
    short_term_index: ?u32 = null,
    short_term_count: u32 = 0,
    long_term_count: u32 = 0,
    temporal_mvp: bool = false,
    sao_luma: bool = false,
    sao_chroma: bool = false,
    qp_delta: i32 = 0,
    qp: i32 = 0,
    cb_qp_offset: i32 = 0,
    cr_qp_offset: i32 = 0,
    cu_chroma_qp_enabled: bool = false,
    deblocking_override: bool = false,
    deblocking_disabled: bool = false,
    beta_offset_div2: i32 = 0,
    tc_offset_div2: i32 = 0,
    loop_filter_across_slices: bool = false,
};

pub const IntraSlice = struct {
    prefix: Prefix,
    address: u32 = 0,
    /// Null for dependent segments which inherit the preceding independent header.
    independent: ?Independent = null,
    entry_count: u32 = 0,
    offset_bits: u6 = 0,
    offsets: Bits = .{ .bytes = &.{} },
    extension_len: u32 = 0,
    extension: [256]u8 = @splat(0),
    /// Escaped bytes after byte_alignment(), including any trailing syntax.
    data: []const u8 = &.{},

    pub fn substreams(self: *const IntraSlice) Substreams {
        return .{ .rest = self.data, .offsets = self.offsets, .remaining = self.entry_count, .width = self.offset_bits };
    }
};

pub const Substreams = struct {
    rest: []const u8,
    offsets: Bits,
    remaining: u32,
    width: u6,

    pub fn next(it: *Substreams) !?[]const u8 {
        if (it.rest.len == 0) return null;
        var n = it.rest.len;
        if (it.remaining != 0) {
            const minus_one = try it.offsets.read(it.width);
            if (minus_one >= n - 1) return error.InvalidEntryPoint;
            n = minus_one + 1;
            it.remaining -= 1;
        }
        const part = it.rest[0..n];
        it.rest = it.rest[n..];
        return part;
    }
};

fn index(b: *Bits, count: u32) !u32 {
    if (count == 0) return error.InvalidSyntax;
    const value = try b.read(32 - @clz(count - 1));
    if (value >= count) return error.InvalidSyntax;
    return value;
}

fn references(b: *Bits, s: *const Sps, h: *Independent) !void {
    h.poc_lsb = try b.read(@intCast(s.log2_poc_lsb));
    if (try b.flag()) {
        const i = try index(b, s.short_term_count);
        h.short_term_index = i;
        h.short_term_count = s.short_term_sizes[i];
    } else {
        h.short_term_count = try sets.referenceSet(b, s.short_term_sizes[0..s.short_term_count], true);
    }
    if (s.long_term_present) {
        const n = if (s.long_term_count > 0) try b.ue(@min(16 - h.short_term_count, s.long_term_count)) else 0;
        h.long_term_count = n + try b.ue(16 - h.short_term_count - n);
        for (0..h.long_term_count) |i| {
            if (i < n) {
                _ = try index(b, s.long_term_count);
            } else try b.skip(s.log2_poc_lsb + 1);
            if (try b.flag()) _ = try b.ue(0xfffffffe);
        }
    }
    h.temporal_mvp = s.temporal_mvp and try b.flag();
}

fn independent(b: *Bits, t: u6, s: *const Sps, p: *const Pps) !Independent {
    var h = Independent{};
    h.reserved = try b.read(@intCast(p.extra_slice_bits));
    if (try b.ue(2) != 2) return error.NotIntra;
    if (p.output_flag_present) h.output = try b.flag();
    if (s.separate_planes) h.colour_plane = try index(b, 3);
    if (t != 19 and t != 20) try references(b, s, &h);
    h.sao_luma = s.sao and try b.flag();
    h.sao_chroma = s.sao and s.chroma_format != 0 and !s.separate_planes and try b.flag();
    const min_qp = -6 * (@as(i32, @intCast(s.luma_depth)) - 8);
    if (p.initial_qp < min_qp or p.initial_qp > 51) return error.InvalidSyntax;
    h.qp_delta = try b.se(min_qp - p.initial_qp, 51 - p.initial_qp);
    h.qp = p.initial_qp + h.qp_delta;
    if (p.slice_chroma_offsets) {
        h.cb_qp_offset = try b.se(-12, 12);
        h.cr_qp_offset = try b.se(-12, 12);
        if (@abs(h.cb_qp_offset + p.cb_qp_offset) > 12 or @abs(h.cr_qp_offset + p.cr_qp_offset) > 12) return error.InvalidSyntax;
    }
    h.cu_chroma_qp_enabled = p.chroma_qp_list and try b.flag();
    h.deblocking_override = p.deblocking_override and try b.flag();
    h.deblocking_disabled = if (h.deblocking_override) try b.flag() else p.deblocking_disabled;
    h.beta_offset_div2 = p.beta_offset_div2;
    h.tc_offset_div2 = p.tc_offset_div2;
    if (h.deblocking_override and !h.deblocking_disabled) {
        h.beta_offset_div2 = try b.se(-6, 6);
        h.tc_offset_div2 = try b.se(-6, 6);
    }
    h.loop_filter_across_slices = p.loop_filter_across_slices;
    if (p.loop_filter_across_slices and (h.sao_luma or h.sao_chroma or !h.deblocking_disabled))
        h.loop_filter_across_slices = try b.flag();
    return h;
}

pub fn parse(input: Bits, t: u6, s: *const Sps, p: *const Pps) !IntraSlice {
    var b = input;
    var h = IntraSlice{ .prefix = try prefix(&b, t) };
    if (h.prefix.pps_id != p.id or p.sps_id != s.id) return error.ParameterSetMismatch;
    const size = @as(u32, 1) << @intCast(s.log2_ctb_size);
    const cols = (s.coded_width + size - 1) / size;
    const rows = (s.coded_height + size - 1) / size;
    if (p.columns > cols or p.rows > rows) return error.InvalidTileLayout;
    var dependent = false;
    if (!h.prefix.first) {
        dependent = p.dependent_slices and try b.flag();
        h.address = try index(&b, rows * cols);
        if (h.address == 0) return error.InvalidSyntax;
    }
    if (!dependent) h.independent = try independent(&b, t, s, p);

    // Entry distances count EBSP bytes, including emulation-prevention bytes.
    var total: u64 = 0;
    if (p.tiles or p.entropy_sync) {
        const bands = if (p.entropy_sync) rows else p.rows;
        h.entry_count = try b.ue(p.columns * bands - 1);
        if (h.entry_count != 0) {
            h.offset_bits = @intCast(1 + try b.ue(31));
            h.offsets = b;
            for (0..h.entry_count) |_| total += @as(u64, try b.read(h.offset_bits)) + 1;
        }
    }
    if (p.slice_header_extension) {
        h.extension_len = try b.ue(256);
        for (h.extension[0..h.extension_len]) |*v| v.* = @intCast(try b.read(8));
    }
    if (!try b.flag() or try b.read(b.left) != 0) return error.InvalidAlignment;
    h.data = b.bytes;
    if (h.data.len == 0) return error.Truncated;
    if (total >= h.data.len) return error.InvalidEntryPoint;
    return h;
}
