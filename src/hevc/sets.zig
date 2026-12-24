// H.265 sections 7.3.2–7.3.7 and Annex E. Parse through rbsp_trailing_bits
// even when the public summary omits a syntax element.
const Bits = @import("bits.zig");
const max_ue = 0xfffffffe;

pub const Profile = struct {
    space: u32,
    high_tier: bool,
    idc: u32,
    compatibility: u32,
    level_idc: u32,
};

fn profile(b: *Bits, layers: u32) !Profile {
    if (layers > 7) return error.InvalidSyntax;
    const space = try b.read(2);
    const tier = try b.flag();
    const idc = try b.read(5);
    const compat = try b.read(32);
    try b.skip(48); // source and profile-specific constraint flags
    const level = try b.read(8);
    if (layers > 1) {
        var flags: [6]u32 = undefined;
        for (flags[0 .. layers - 1]) |*f| f.* = try b.read(2);
        if (try b.read(@intCast(2 * (9 - layers))) != 0) return error.InvalidSyntax;
        for (flags[0 .. layers - 1]) |f| {
            if (f & 2 != 0) try b.skip(88);
            if (f & 1 != 0) try b.skip(8);
        }
    }
    return .{ .space = space, .high_tier = tier, .idc = idc, .compatibility = compat, .level_idc = level };
}

fn ordering(b: *Bits, layers: u32) !void {
    const count = if (try b.flag()) layers else 1;
    for (0..count) |_| {
        const dpb = try b.ue(15);
        _ = try b.ue(dpb);
        _ = try b.ue(max_ue);
    }
}

pub const Timing = struct { units_per_tick: u32, time_scale: u32 };

fn timing(b: *Bits) !Timing {
    const tick = try b.read(32);
    const scale = try b.read(32);
    if (tick == 0 or scale == 0) return error.InvalidSyntax;
    if (try b.flag()) _ = try b.ue(max_ue);
    return .{ .units_per_tick = tick, .time_scale = scale };
}

fn hrd(b: *Bits, layers: u32) !void {
    const nal = try b.flag();
    const vcl = try b.flag();
    const sub = (nal or vcl) and try b.flag();
    if (nal or vcl) try b.skip(if (sub) 46 else 23);
    for (0..layers) |_| {
        const fixed = try b.flag() or try b.flag();
        if (fixed) _ = try b.ue(2047);
        const low_delay = !fixed and try b.flag();
        const count = if (low_delay) 1 else 1 + try b.ue(31);
        for ([_]bool{ nal, vcl }) |present| {
            if (!present) continue;
            for (0..count) |_| {
                for (0..@as(usize, if (sub) 4 else 2)) |_| _ = try b.ue(max_ue);
                try b.skip(1);
            }
        }
    }
}

pub const Vps = struct {
    id: u32,
    sub_layers: u32,
    temporal_nesting: bool,
    profile: Profile,
    timing: ?Timing = null,
};

pub fn vps(input: Bits) !Vps {
    var b = input;
    const id = try b.read(4);
    try b.skip(2);
    if (try b.read(6) != 0) return error.UnsupportedLayer;
    const layers = 1 + try b.read(3);
    const nesting = try b.flag();
    if (try b.read(16) != 0xffff) return error.InvalidSyntax;
    var v = Vps{ .id = id, .sub_layers = layers, .temporal_nesting = nesting, .profile = try profile(&b, layers) };
    try ordering(&b, layers);
    if (try b.read(6) != 0 or try b.ue(1023) != 0) return error.UnsupportedLayer;
    if (try b.flag()) {
        v.timing = try timing(&b);
        if (try b.ue(1) != 0) {
            _ = try b.ue(0);
            try hrd(&b, layers);
        }
    }
    if (try b.flag()) return error.UnsupportedExtension;
    try b.finish();
    return v;
}

pub const Vui = struct {
    chroma_location: u32 = 0,
    full_range: bool = false,
    primaries: u32 = 2,
    transfer: u32 = 2,
    matrix: u32 = 2,
    timing: ?Timing = null,
};

fn vui(b: *Bits, layers: u32) !Vui {
    var v = Vui{};
    if (try b.flag() and try b.read(8) == 255) try b.skip(32);
    if (try b.flag()) try b.skip(1);
    if (try b.flag()) {
        try b.skip(3);
        v.full_range = try b.flag();
        if (try b.flag()) {
            v.primaries = try b.read(8);
            v.transfer = try b.read(8);
            v.matrix = try b.read(8);
        }
    }
    if (try b.flag()) {
        v.chroma_location = try b.ue(5);
        _ = try b.ue(5);
    }
    try b.skip(3);
    if (try b.flag()) for (0..4) |_| {
        _ = try b.ue(max_ue);
    };
    if (try b.flag()) {
        v.timing = try timing(b);
        if (try b.flag()) try hrd(b, layers);
    }
    if (try b.flag()) {
        try b.skip(3);
        _ = try b.ue(4095);
        for (0..4) |_| _ = try b.ue(16);
    }
    return v;
}

pub const Matrix = struct {
    dc: u8 = 16,
    weights: [64]u8 = .{
        16, 16, 16, 16, 17, 18, 21, 24,
        16, 16, 16, 16, 17, 19, 22, 25,
        16, 16, 17, 18, 20, 22, 25, 29,
        16, 16, 18, 21, 24, 27, 31, 36,
        17, 17, 20, 24, 30, 35, 41, 47,
        18, 19, 22, 27, 35, 44, 54, 65,
        21, 22, 25, 31, 41, 54, 70, 88,
        24, 25, 29, 36, 47, 65, 88, 115,
    },
};
pub const ScalingLists = [4][3]Matrix;
const defaults: ScalingLists = .{ @splat(.{ .weights = @splat(16) }), @splat(.{}), @splat(.{}), @splat(.{}) };

fn scalingList(b: *Bits) !ScalingLists {
    var lists = defaults;
    for (0..4) |size| {
        const step: usize = if (size == 3) 3 else 1;
        const n: usize = if (size == 0) 4 else 8;
        var id: usize = 0;
        while (id < 6) : (id += step) {
            if (!try b.flag()) {
                const delta = try b.ue(@intCast(id / step));
                if (id < 3 and delta != 0) lists[size][id] = lists[size][id - delta * step];
                continue;
            }
            var m = Matrix{};
            if (size > 1) m.dc = @intCast(8 + try b.se(-7, 247));
            var value: u8 = if (size > 1) m.dc else 8;
            for (0..2 * n - 1) |sum| {
                for (sum -| (n - 1)..@min(sum + 1, n)) |x| {
                    value +%= @bitCast(@as(i8, @intCast(try b.se(-128, 127))));
                    m.weights[(sum - x) * n + x] = value;
                }
            }
            if (id < 3) lists[size][id] = m;
        }
    }
    // 4:4:4 uses the 16x16 chroma lists for 32x32 chroma transforms.
    lists[3][1] = lists[2][1];
    lists[3][2] = lists[2][2];
    return lists;
}

// A slice-local predicted set can select any earlier SPS set.
pub fn referenceSet(b: *Bits, earlier: []const u8, local: bool) !u8 {
    if (earlier.len != 0 and try b.flag()) {
        const delta = if (local) try b.ue(@intCast(earlier.len - 1)) else 0;
        const previous = earlier[earlier.len - 1 - delta];
        try b.skip(1);
        _ = try b.ue(32767);
        var used: u8 = 0;
        for (0..previous + 1) |_| {
            if (try b.flag() or try b.flag()) used += 1;
        }
        if (used > 16) return error.InvalidSyntax;
        return used;
    }
    const negative = try b.ue(16);
    const count = negative + try b.ue(16 - negative);
    for (0..count) |_| {
        _ = try b.ue(32767);
        try b.skip(1);
    }
    return @intCast(count);
}

pub const Sps = struct {
    scaling: ?ScalingLists = null,
    id: u32,
    vps_id: u32,
    sub_layers: u32,
    profile: Profile,
    chroma_format: u32,
    separate_planes: bool,
    coded_width: u32,
    coded_height: u32,
    width: u32,
    height: u32,
    crop_left: u32 = 0,
    crop_top: u32 = 0,
    luma_depth: u32 = 8,
    chroma_depth: u32 = 8,
    log2_poc_lsb: u32 = 0,
    log2_min_cb: u32 = 3,
    log2_min_tb: u32 = 2,
    log2_max_tb: u32 = 5,
    intra_depth: u32 = 0,
    pcm: bool = false,
    range_flags: u32 = 0,
    log2_ctb_size: u32 = 0,
    short_term_count: u32 = 0,
    short_term_sizes: [64]u8 = @splat(0),
    long_term_present: bool = false,
    long_term_count: u32 = 0,
    temporal_mvp: bool = false,
    sao: bool = false,
    strong_intra_smoothing: bool = false,
    vui: ?Vui = null,
};

pub fn sps(input: Bits) !Sps {
    var b = input;
    const vps_id = try b.read(4);
    const layers = 1 + try b.read(3);
    try b.skip(1);
    const p = try profile(&b, layers);
    const id = try b.ue(15);
    const chroma = try b.ue(3);
    const separate = chroma == 3 and try b.flag();
    const w = try b.ue(65535);
    const h = try b.ue(65535);
    if (w == 0 or h == 0) return error.InvalidDimensions;
    var s = Sps{
        .id = id,
        .vps_id = vps_id,
        .sub_layers = layers,
        .profile = p,
        .chroma_format = chroma,
        .separate_planes = separate,
        .coded_width = w,
        .coded_height = h,
        .width = w,
        .height = h,
    };
    if (try b.flag()) {
        const sx: u32 = if (chroma == 1 or chroma == 2) 2 else 1;
        const sy: u32 = if (chroma == 1) 2 else 1;
        s.crop_left = sx * try b.ue(w);
        const dx = s.crop_left + sx * try b.ue(w);
        s.crop_top = sy * try b.ue(h);
        const dy = s.crop_top + sy * try b.ue(h);
        if (dx >= w or dy >= h) return error.InvalidDimensions;
        s.width -= dx;
        s.height -= dy;
    }
    s.luma_depth += try b.ue(8);
    s.chroma_depth += try b.ue(8);
    s.log2_poc_lsb = 4 + try b.ue(12);
    try ordering(&b, layers);
    const min_cb = 3 + try b.ue(3);
    s.log2_min_cb = min_cb;
    s.log2_ctb_size = min_cb + try b.ue(6 - min_cb);
    if (s.log2_ctb_size < 4) return error.InvalidSyntax;
    const min_tb = 2 + try b.ue(min_cb - 3);
    s.log2_min_tb = min_tb;
    s.log2_max_tb = min_tb + try b.ue(@min(5, s.log2_ctb_size) - min_tb);
    _ = try b.ue(s.log2_ctb_size - min_tb);
    s.intra_depth = try b.ue(s.log2_ctb_size - min_tb);
    if (try b.flag()) s.scaling = if (try b.flag()) try scalingList(&b) else defaults;
    try b.skip(1); // asymmetric motion partitions
    s.sao = try b.flag();
    s.pcm = try b.flag();
    if (s.pcm) {
        try b.skip(8);
        _ = try b.ue(3);
        _ = try b.ue(3);
        try b.skip(1);
    }
    s.short_term_count = try b.ue(64);
    for (0..s.short_term_count) |i| s.short_term_sizes[i] = try referenceSet(&b, s.short_term_sizes[0..i], false);
    s.long_term_present = try b.flag();
    if (s.long_term_present) {
        s.long_term_count = try b.ue(32);
        try b.skip(s.long_term_count * (s.log2_poc_lsb + 1));
    }
    s.temporal_mvp = try b.flag();
    s.strong_intra_smoothing = try b.flag();
    if (try b.flag()) s.vui = try vui(&b, layers);
    if (try b.flag()) {
        const range = try b.flag();
        if (try b.read(7) != 0) return error.UnsupportedExtension;
        if (range) s.range_flags = try b.read(9);
    }
    try b.finish();
    return s;
}

pub const Pps = struct {
    scaling: ?ScalingLists = null,
    id: u32,
    sps_id: u32,
    dependent_slices: bool,
    output_flag_present: bool,
    extra_slice_bits: u32,
    sign_data_hiding: bool,
    cabac_init_present: bool,
    initial_qp: i32 = 26,
    constrained_intra: bool = false,
    max_skip_log: u32 = 2,
    cross_component: bool = false,
    transform_skip: bool = false,
    cu_qp_delta_depth: ?u32 = null,
    cb_qp_offset: i32 = 0,
    cr_qp_offset: i32 = 0,
    chroma_qp_list: bool = false,
    slice_chroma_offsets: bool = false,
    transquant_bypass: bool = false,
    tiles: bool = false,
    entropy_sync: bool = false,
    columns: u32 = 1,
    rows: u32 = 1,
    column_widths: [19]u32 = @splat(0),
    row_heights: [21]u32 = @splat(0),
    uniform_spacing: bool = true,
    sao_scale: [2]u3 = .{ 0, 0 },
    loop_filter_across_tiles: bool = true,
    loop_filter_across_slices: bool = false,
    deblocking_override: bool = false,
    deblocking_disabled: bool = false,
    beta_offset_div2: i32 = 0,
    tc_offset_div2: i32 = 0,
    slice_header_extension: bool = false,
};

pub fn pps(input: Bits) !Pps {
    var b = input;
    var p = Pps{
        .id = try b.ue(63),
        .sps_id = try b.ue(15),
        .dependent_slices = try b.flag(),
        .output_flag_present = try b.flag(),
        .extra_slice_bits = try b.read(3),
        .sign_data_hiding = try b.flag(),
        .cabac_init_present = try b.flag(),
    };
    _ = try b.ue(14);
    _ = try b.ue(14);
    p.initial_qp += try b.se(-74, 25);
    p.constrained_intra = try b.flag();
    p.transform_skip = try b.flag();
    if (try b.flag()) p.cu_qp_delta_depth = try b.ue(3);
    p.cb_qp_offset = try b.se(-12, 12);
    p.cr_qp_offset = try b.se(-12, 12);
    p.slice_chroma_offsets = try b.flag();
    try b.skip(2); // weighted prediction flags
    p.transquant_bypass = try b.flag();
    p.tiles = try b.flag();
    p.entropy_sync = try b.flag();
    if (p.tiles) {
        p.columns += try b.ue(19);
        p.rows += try b.ue(21);
        p.uniform_spacing = try b.flag();
        if (!p.uniform_spacing) {
            for (p.column_widths[0 .. p.columns - 1]) |*v| v.* = 1 + try b.ue(65534);
            for (p.row_heights[0 .. p.rows - 1]) |*v| v.* = 1 + try b.ue(65534);
        }
        p.loop_filter_across_tiles = try b.flag();
    }
    p.loop_filter_across_slices = try b.flag();
    if (try b.flag()) {
        p.deblocking_override = try b.flag();
        p.deblocking_disabled = try b.flag();
        if (!p.deblocking_disabled) {
            p.beta_offset_div2 = try b.se(-6, 6);
            p.tc_offset_div2 = try b.se(-6, 6);
        }
    }
    if (try b.flag()) p.scaling = try scalingList(&b);
    try b.skip(1);
    _ = try b.ue(4);
    p.slice_header_extension = try b.flag();
    if (try b.flag()) {
        const range = try b.flag();
        if (try b.read(7) != 0) return error.UnsupportedExtension;
        if (range) {
            if (p.transform_skip) p.max_skip_log = 2 + try b.ue(3);
            p.cross_component = try b.flag();
            p.chroma_qp_list = try b.flag();
            if (p.chroma_qp_list) {
                _ = try b.ue(3);
                const count = 1 + try b.ue(5);
                for (0..2 * count) |_| _ = try b.se(-12, 12);
            }
            for (&p.sao_scale) |*scale| scale.* = @intCast(try b.ue(6));
        }
    }
    try b.finish();
    return p;
}
