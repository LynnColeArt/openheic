//! Single-picture HEIF with a primary hvc1 and optional auxiliary depth.
//! All offsets are measured in the final file, never in Annex B input.
const std = @import("std");
const hevc = @import("hevc.zig");
const Bits = @import("hevc/bits.zig");
const Color = @import("color.zig").Color;
const sei = @import("depth_sei.zig");
const Allocator = std.mem.Allocator;

pub const DepthImage = struct {
    /// Stored codes. The representation describes them without remapping.
    plane: hevc.Plane,
    representation: ?sei.Representation = null,
    /// Optional uncompressed RDF/XML describing this auxiliary item.
    xmp: ?[]const u8 = null,
};

pub const Options = struct {
    color: Color = .{ .full_range = true },
    icc_profile: ?[]const u8 = null,
    depth: ?DepthImage = null,
};

pub const MuxOptions = struct {
    /// Defaults to the primary SPS video usability information.
    color: ?Color = null,
    icc_profile: ?[]const u8 = null,
    depth: ?struct {
        annex_b: []const u8,
        representation: ?sei.Representation = null,
        xmp: ?[]const u8 = null,
    } = null,
};

/// Encode losslessly and return a complete file owned by the caller.
pub fn encode(a: Allocator, primary: hevc.Picture, opts: Options) ![]u8 {
    const main = try hevc.encodeLossless(a, primary, .{
        .full_range = opts.color.full_range,
        .chroma_location = opts.color.chroma_location,
    });
    defer a.free(main);
    const aux = if (opts.depth) |d| try hevc.encodeLossless(a, .{ .y = d.plane, .cb = null, .cr = null }, .{}) else null;
    defer if (aux) |data| a.free(data);
    return muxHevc(a, main, .{
        .color = opts.color,
        .icc_profile = opts.icc_profile,
        .depth = if (opts.depth) |d| .{ .annex_b = aux.?, .representation = d.representation, .xmp = d.xmp } else null,
    });
}

const Coded = struct {
    sets: [3][]const u8,
    frame: []const u8,
    width: u32,
    height: u32,
    chroma: u8,
    bits: u8,
    color: Color,

    fn parse(bytes: []const u8) !Coded {
        var it = hevc.AnnexB{ .rest = bytes };
        var sets: [3][]const u8 = undefined;
        for (&sets, 0..) |*unit, i| {
            unit.* = try it.nextBytes() orelse return error.MissingConfig;
            if (unit.len > 65535) return error.ParameterSetTooLarge;
            const nal = try hevc.Nal.parse(unit.*);
            if (@intFromEnum(nal.kind) != 32 + i) return error.UnexpectedNal;
        }
        const v = try (try hevc.Nal.parse(sets[0])).vps();
        const s = try (try hevc.Nal.parse(sets[1])).sps();
        const p = try (try hevc.Nal.parse(sets[2])).pps();
        if (s.vps_id != v.id or p.sps_id != s.id) return error.ParameterSetMismatch;
        if (s.sub_layers != 1 or s.separate_planes or s.luma_depth != s.chroma_depth or s.luma_depth > 12) return error.UnsupportedConfiguration;
        if (s.profile.space != 0 or s.profile.idc < 1 or s.profile.idc > 4) return error.UnsupportedConfiguration;
        const frame = try it.nextBytes() orelse return error.MissingSlice;
        const idr = try hevc.Nal.parse(frame);
        const kind = @intFromEnum(idr.kind);
        if ((kind != 19 and kind != 20) or idr.temporal_id != 0 or try it.nextBytes() != null) return error.UnexpectedNal;
        const slice = try idr.intraSlice(&s, &p);
        if (!slice.prefix.first) return error.IncompletePicture;
        const vui = s.vui orelse @as(@import("hevc/sets.zig").Vui, .{});
        return .{
            .sets = sets,
            .frame = frame,
            .width = s.width,
            .height = s.height,
            .chroma = @intCast(s.chroma_format),
            .bits = @intCast(s.luma_depth),
            .color = .{
                .full_range = vui.full_range,
                .primaries = @intCast(vui.primaries),
                .transfer = @intCast(vui.transfer),
                .matrix = @intCast(vui.matrix),
                .chroma_location = @intCast(vui.chroma_location),
            },
        };
    }

    fn config(pic: *const Coded, b: *Boxes) !void {
        const box = try b.begin("hvcC");
        try b.int(u8, 1);
        // Copy profile_tier_level from the unescaped SPS without losing
        // compatibility or constraint bits omitted from the public summary.
        var rbsp = Bits{ .bytes = pic.sets[1][2..] };
        const layer = try rbsp.read(8);
        for (0..12) |_| try b.int(u8, try rbsp.read(8));
        try b.int(u16, 0xf000); // min_spatial_segmentation_idc unknown
        try b.int(u8, 0xfc); // parallelismType unspecified
        try b.int(u8, 0xfc | pic.chroma);
        try b.int(u8, 0xf8 | (pic.bits - 8));
        try b.int(u8, 0xf8 | (pic.bits - 8));
        try b.int(u16, 0); // avgFrameRate
        try b.int(u8, 0x0b | ((layer & 1) << 2)); // one temporal layer, four-byte lengths
        try b.int(u8, pic.sets.len);
        for (pic.sets, 0..) |unit, i| {
            try b.int(u8, 0x80 | (32 + i)); // complete parameter set array
            try b.int(u16, 1);
            try b.int(u16, unit.len);
            try b.put(unit);
        }
        try b.end(box);
    }
};

const Boxes = struct {
    a: Allocator,
    data: std.ArrayList(u8) = .empty,

    fn put(b: *Boxes, bytes: []const u8) !void {
        if (bytes.len > std.math.maxInt(u32) - b.data.items.len) return error.FileTooLarge;
        try b.data.appendSlice(b.a, bytes);
    }
    fn int(b: *Boxes, comptime T: type, value: usize) !void {
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, std.math.cast(T, value) orelse return error.FileTooLarge, .big);
        try b.put(&bytes);
    }
    fn begin(b: *Boxes, kind: *const [4]u8) !usize {
        const pos = b.data.items.len;
        try b.int(u32, 0);
        try b.put(kind);
        return pos;
    }
    fn full(b: *Boxes, kind: *const [4]u8) !usize {
        const pos = try b.begin(kind);
        try b.int(u32, 0);
        return pos;
    }
    fn patch(b: *Boxes, pos: usize, value: usize) !void {
        std.mem.writeInt(u32, b.data.items[pos..][0..4], std.math.cast(u32, value) orelse return error.FileTooLarge, .big);
    }
    fn end(b: *Boxes, pos: usize) !void {
        try b.patch(pos, b.data.items.len - pos);
    }
    fn reference(b: *Boxes, kind: *const [4]u8, from: u16, to: u16) !void {
        const box = try b.begin(kind);
        try b.int(u16, from);
        try b.int(u16, 1);
        try b.int(u16, to);
        try b.end(box);
    }
};

fn properties(b: *Boxes, images: []const Coded, color: Color, icc: ?[]const u8, nal: ?[]const u8) !void {
    const iprp = try b.begin("iprp");
    const ipco = try b.begin("ipco");
    // Property indices are one-based across the entire ipco. Record each
    // association at emission time so optional properties shift later IDs.
    var entries: [2]std.ArrayList(u8) = .{ .empty, .empty };
    var storage: [2][5]u8 = undefined;
    var index: u8 = 0;
    for (images, 0..) |*pic, i| {
        const entry = &entries[i];
        entry.* = .initBuffer(&storage[i]);
        const ispe = try b.full("ispe");
        try b.int(u32, pic.width);
        try b.int(u32, pic.height);
        try b.end(ispe);
        index += 1;
        entry.appendAssumeCapacity(index);
        const pixi = try b.full("pixi");
        const channels: usize = if (pic.chroma == 0) 1 else 3;
        try b.int(u8, channels);
        for (0..channels) |_| try b.int(u8, pic.bits);
        try b.end(pixi);
        index += 1;
        entry.appendAssumeCapacity(index);
        try pic.config(b);
        index += 1;
        entry.appendAssumeCapacity(index | 0x80);
        if (i == 0) {
            const colr = try b.begin("colr");
            try b.put("nclx");
            try b.int(u16, color.primaries);
            try b.int(u16, color.transfer);
            try b.int(u16, color.matrix);
            try b.int(u8, if (color.full_range) 128 else 0);
            try b.end(colr);
            index += 1;
            entry.appendAssumeCapacity(index);
            if (icc) |profile| {
                if (profile.len == 0) return error.InvalidColorProperty;
                const prof = try b.begin("colr");
                try b.put("prof");
                try b.put(profile);
                try b.end(prof);
                index += 1;
                entry.appendAssumeCapacity(index);
            }
        } else {
            const aux = try b.full("auxC");
            try b.put("urn:mpeg:hevc:2015:auxid:2\x00");
            if (nal) |unit| {
                try b.int(u32, 4 + unit.len);
                try b.int(u32, unit.len);
                try b.put(unit);
            }
            try b.end(aux);
            index += 1;
            entry.appendAssumeCapacity(index | 0x80);
        }
    }
    try b.end(ipco);
    const ipma = try b.full("ipma");
    try b.int(u32, images.len);
    for (entries[0..images.len], 0..) |entry, i| {
        try b.int(u16, i + 1);
        try b.int(u8, entry.items.len);
        try b.put(entry.items);
    }
    try b.end(ipma);
    try b.end(iprp);
}

fn container(a: Allocator, images: []const Coded, color: Color, icc: ?[]const u8, nal: ?[]const u8, xmp: ?[]const u8) ![]u8 {
    var b = Boxes{ .a = a };
    errdefer b.data.deinit(a);
    const ftyp = try b.begin("ftyp");
    try b.put("heix\x00\x00\x00\x00mif1heix");
    try b.end(ftyp);
    const meta = try b.full("meta");
    const hdlr = try b.full("hdlr");
    try b.int(u32, 0);
    try b.put("pict");
    try b.put("\x00" ** 13);
    try b.end(hdlr);
    const pitm = try b.full("pitm");
    try b.int(u16, 1);
    try b.end(pitm);
    const count = images.len + @as(usize, @intFromBool(xmp != null));
    const iinf = try b.full("iinf");
    try b.int(u16, count);
    for (0..count) |i| {
        const entry = try b.begin("infe");
        try b.int(u32, if (i == 1) 0x02000001 else 0x02000000); // v2, depth hidden
        try b.int(u16, i + 1);
        try b.int(u16, 0);
        try b.put(if (i < images.len) "hvc1\x00" else "mime\x00application/rdf+xml\x00");
        try b.end(entry);
    }
    try b.end(iinf);
    const iloc = try b.full("iloc");
    try b.int(u16, 0x4400);
    try b.int(u16, count);
    var locations: [3]usize = undefined;
    for (0..count) |i| {
        try b.int(u16, i + 1);
        try b.int(u16, 0);
        try b.int(u16, 1);
        locations[i] = b.data.items.len;
        try b.int(u32, 0);
        try b.int(u32, 0);
    }
    try b.end(iloc);
    if (images.len == 2) {
        const refs = try b.full("iref");
        try b.reference("auxl", 2, 1);
        if (xmp != null) try b.reference("cdsc", 3, 2);
        try b.end(refs);
    }
    try properties(&b, images, color, icc, nal);
    try b.end(meta);
    const mdat = try b.begin("mdat");
    for (0..count) |i| {
        const start = b.data.items.len;
        if (i < images.len) {
            const frame = images[i].frame;
            try b.int(u32, frame.len);
            try b.put(frame);
        } else try b.put(xmp.?);
        try b.patch(locations[i], start);
        try b.patch(locations[i] + 4, b.data.items.len - start);
    }
    try b.end(mdat);
    return b.data.toOwnedSlice(a);
}

/// Package one VPS/SPS/PPS/IDR Annex B stream per item without transcoding.
pub fn muxHevc(a: Allocator, primary: []const u8, opts: MuxOptions) ![]u8 {
    var images: [2]Coded = undefined;
    images[0] = try Coded.parse(primary);
    const color = opts.color orelse images[0].color;
    if (color.chroma_location != images[0].color.chroma_location) return error.InvalidChromaLocation;
    if (color.matrix == 0 and images[0].chroma != 3) return error.UnsupportedMatrix;
    const d = opts.depth orelse return container(a, images[0..1], color, opts.icc_profile, null, null);
    images[1] = try Coded.parse(d.annex_b);
    if (images[1].chroma != 0) return error.ExpectedMonochrome;
    if (d.xmp) |xml| {
        if (xml.len > 4 * 1024 * 1024) return error.XmpLimit;
        _ = try @import("depth_xmp.zig").parse(xml);
    }
    const nal = if (d.representation) |*r| try sei.writeNal(a, r, images[1].bits) else null;
    defer if (nal) |unit| a.free(unit);
    return container(a, &images, color, opts.icc_profile, nal, d.xmp);
}
