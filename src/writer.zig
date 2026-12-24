//! HEIF still images with optional grids, straight alpha and depth.
//! All offsets are measured in the final file, never in Annex B input.
const std = @import("std");
const hevc = @import("hevc.zig");
const Bits = @import("hevc/bits.zig");
const Color = @import("color.zig").Color;
const sei = @import("depth_sei.zig");
const Allocator = std.mem.Allocator;

const Tiles = @import("hevc/encode.zig").Tiles;
pub const TileSize = @import("heif.zig").Dimensions;

pub const DepthImage = struct {
    /// Stored codes. The representation describes them without remapping.
    plane: hevc.Plane,
    tile_size: ?TileSize = null,
    representation: ?sei.Representation = null,
    /// Optional uncompressed RDF/XML describing this auxiliary item.
    xmp: ?[]const u8 = null,
};

pub const Options = struct {
    search: hevc.Search = .fast,
    /// Maximum full search threads including the caller. 0 selects automatically, 1 runs serially.
    threads: u8 = 0,
    /// Optional CPU placement (advisory on macOS) for full search, including auxiliary layers.
    affinity: ?hevc.CpuAffinity = null,
    compression: hevc.Compression = .lossless,
    chroma_qp_offset: i8 = 0,
    color: Color = .{ .full_range = true },
    icc_profile: ?[]const u8 = null,
    /// Maximum visible tile dimensions. Alpha follows the primary grid.
    tile_size: ?TileSize = null,
    /// Straight opacity from zero (transparent) to the plane maximum.
    alpha: ?hevc.Plane = null,
    depth: ?DepthImage = null,
};

pub const MuxOptions = struct {
    /// Defaults to the primary SPS video usability information.
    color: ?Color = null,
    icc_profile: ?[]const u8 = null,
    /// Single monochrome Annex B picture with the primary dimensions.
    alpha: ?[]const u8 = null,
    depth: ?struct {
        annex_b: []const u8,
        representation: ?sei.Representation = null,
        xmp: ?[]const u8 = null,
    } = null,
};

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

const Role = enum { primary, alpha, depth };

// A layer occupies a contiguous run of item IDs. For a grid the first
// item is the descriptor, followed by hidden hvc1 items in raster order.
// All tiles share a single parameter set and property association list.
const Layer = struct {
    role: Role,
    id: usize,
    first: Coded,
    owned: ?[]u8 = null,
    grid: ?Tiles = null,
    canvas: ?TileSize = null,

    fn count(l: *const Layer) usize {
        return if (l.grid) |g| 1 + g.rows * g.columns else 1;
    }
    fn size(l: *const Layer) TileSize {
        if (l.canvas) |size_override| return size_override;
        if (l.grid) |g| return .{ .width = @intCast(g.pic.y.width), .height = @intCast(g.pic.y.height) };
        return .{ .width = l.first.width, .height = l.first.height };
    }
};

const Plan = struct {
    a: Allocator,
    layers: [3]Layer = undefined,
    len: usize = 0,
    items: usize = 0,

    fn deinit(p: *Plan) void {
        for (p.layers[0..p.len]) |l| if (l.owned) |data| p.a.free(data);
    }

    fn add(p: *Plan, role: Role, bytes: []const u8, grid: ?Tiles) !void {
        const l = Layer{ .role = role, .id = p.items + 1, .first = try Coded.parse(bytes), .grid = grid };
        if (role != .primary and l.first.chroma != 0) return error.ExpectedMonochrome;
        if (role == .alpha and !std.meta.eql(l.size(), p.layers[0].size())) return error.AlphaSizeMismatch;
        if (p.items + l.count() > 65535) return error.TooManyItems;
        p.layers[p.len] = l;
        p.len += 1;
        p.items += l.count();
    }

    fn encodeLayer(p: *Plan, role: Role, pic: hevc.Picture, tile: ?TileSize, options: hevc.EncodeOptions, canvas: ?TileSize) !void {
        const w = if (tile) |t| @min(t.width, pic.y.width) else pic.y.width;
        const h = if (tile) |t| @min(t.height, pic.y.height) else pic.y.height;
        if (tile != null and (w == 0 or h == 0)) return error.InvalidTileSize;
        const tiles = try Tiles.init(pic, options, w, h);
        const bytes = try tiles.first(p.a);
        errdefer p.a.free(bytes);
        try p.add(role, bytes, if (canvas != null or tiles.columns * tiles.rows > 1) tiles else null);
        p.layers[p.len - 1].owned = bytes;
        p.layers[p.len - 1].canvas = canvas;
    }

    fn finish(p: *Plan, color: Color, icc: ?[]const u8, rep: ?sei.Representation, xmp: ?[]const u8) ![]u8 {
        const first = p.layers[0].first;
        if (color.chroma_location != first.color.chroma_location) return error.InvalidChromaLocation;
        if (color.matrix == 0 and first.chroma != 3) return error.UnsupportedMatrix;
        if (xmp) |xml| {
            if (xml.len > 4 * 1024 * 1024) return error.XmpLimit;
            _ = try @import("depth_xmp.zig").parse(xml);
        }
        // Depth, when present, is always the last layer.
        const nal = if (rep) |*r| try sei.writeNal(p.a, r, p.layers[p.len - 1].first.bits) else null;
        defer if (nal) |unit| p.a.free(unit);
        return container(p, color, icc, nal, xmp);
    }
};

fn mono(y: hevc.Plane) hevc.Picture {
    return .{ .y = y, .cb = null, .cr = null };
}

/// Encode a complete file owned by the caller. Only the primary image
/// uses the selected compression. Alpha and depth always use bypass.
pub fn encode(a: Allocator, primary: hevc.Picture, opts: Options) ![]u8 {
    return encodeCanvas(a, primary, opts, null);
}

// A subsampled picture may have one replicated column or row. A grid
// descriptor clips it to the source dimensions, even for a single tile.
pub fn encodeCanvas(a: Allocator, primary: hevc.Picture, opts: Options, canvas: ?TileSize) ![]u8 {
    var p = Plan{ .a = a };
    defer p.deinit();
    try p.encodeLayer(.primary, primary, opts.tile_size, .{
        .full_range = opts.color.full_range,
        .chroma_location = opts.color.chroma_location,
        .search = opts.search,
        .threads = opts.threads,
        .affinity = opts.affinity,
        .compression = opts.compression,
        .chroma_qp_offset = opts.chroma_qp_offset,
    }, canvas);
    const auxiliary = hevc.EncodeOptions{ .search = opts.search, .threads = opts.threads, .affinity = opts.affinity };
    if (opts.alpha) |y| try p.encodeLayer(.alpha, mono(y), opts.tile_size, auxiliary, null);
    if (opts.depth) |d| {
        try p.encodeLayer(.depth, mono(d.plane), d.tile_size, auxiliary, null);
        return p.finish(opts.color, opts.icc_profile, d.representation, d.xmp);
    }
    return p.finish(opts.color, opts.icc_profile, null, null);
}

/// Package one VPS/SPS/PPS/IDR Annex B stream per item without transcoding.
pub fn muxHevc(a: Allocator, primary: []const u8, opts: MuxOptions) ![]u8 {
    var p = Plan{ .a = a };
    try p.add(.primary, primary, null);
    const color = opts.color orelse p.layers[0].first.color;
    if (opts.alpha) |bytes| try p.add(.alpha, bytes, null);
    if (opts.depth) |d| {
        try p.add(.depth, d.annex_b, null);
        return p.finish(color, opts.icc_profile, d.representation, d.xmp);
    }
    return p.finish(color, opts.icc_profile, null, null);
}

const Associations = struct {
    indices: [5]u8 = undefined,
    len: u8 = 0,

    fn add(entry: *Associations, index: u8) void {
        entry.indices[entry.len] = index;
        entry.len += 1;
    }
    fn write(entry: *const Associations, b: *Boxes, id: usize) !void {
        try b.int(u16, id);
        try b.int(u8, entry.len);
        try b.put(entry.indices[0..entry.len]);
    }
};

fn ispe(b: *Boxes, size: TileSize) !void {
    const box = try b.full("ispe");
    try b.int(u32, size.width);
    try b.int(u32, size.height);
    try b.end(box);
}

fn properties(b: *Boxes, layers: []const Layer, color: Color, icc: ?[]const u8, nal: ?[]const u8) !void {
    const iprp = try b.begin("iprp");
    const ipco = try b.begin("ipco");
    var entries = [_]Associations{.{}} ** 3;
    var children = [_]Associations{.{}} ** 3;
    var index: u8 = 0;
    var count: usize = 0;
    for (layers, 0..) |*l, i| {
        count += l.count();
        const pic = &l.first;
        const root = &entries[i];
        const coded = if (l.grid != null) &children[i] else root;
        try ispe(b, l.size());
        index += 1;
        root.add(index);
        if (l.grid != null) {
            try ispe(b, .{ .width = pic.width, .height = pic.height });
            index += 1;
            coded.add(index);
        }
        const pixi = try b.full("pixi");
        const channels: usize = if (pic.chroma == 0) 1 else 3;
        try b.int(u8, channels);
        for (0..channels) |_| try b.int(u8, pic.bits);
        try b.end(pixi);
        index += 1;
        root.add(index);
        if (l.grid != null) coded.add(index);
        try pic.config(b);
        index += 1;
        coded.add(index | 0x80);
        if (l.role == .primary) {
            const colr = try b.begin("colr");
            try b.put("nclx");
            try b.int(u16, color.primaries);
            try b.int(u16, color.transfer);
            try b.int(u16, color.matrix);
            try b.int(u8, if (color.full_range) 128 else 0);
            try b.end(colr);
            index += 1;
            root.add(index);
            if (l.grid != null) coded.add(index);
            if (icc) |profile| {
                if (profile.len == 0) return error.InvalidColorProperty;
                const prof = try b.begin("colr");
                try b.put("prof");
                try b.put(profile);
                try b.end(prof);
                index += 1;
                root.add(index);
            }
        } else {
            const aux = try b.full("auxC");
            if (l.role == .alpha) {
                try b.put("urn:mpeg:hevc:2015:auxid:1\x00");
            } else {
                try b.put("urn:mpeg:hevc:2015:auxid:2\x00");
                if (nal) |unit| {
                    try b.int(u32, 4 + unit.len);
                    try b.int(u32, unit.len);
                    try b.put(unit);
                }
            }
            try b.end(aux);
            index += 1;
            root.add(index | 0x80);
        }
    }
    try b.end(ipco);
    const ipma = try b.full("ipma");
    try b.int(u32, count);
    for (layers, 0..) |*l, i| {
        try entries[i].write(b, l.id);
        for (1..l.count()) |j| try children[i].write(b, l.id + j);
    }
    try b.end(ipma);
    try b.end(iprp);
}

fn info(b: *Boxes, id: usize, kind: *const [4]u8, hidden: bool) !void {
    const entry = try b.begin("infe");
    try b.int(u32, 0x02000000 | @as(usize, @intFromBool(hidden)));
    try b.int(u16, id);
    try b.int(u16, 0);
    try b.put(kind);
    try b.int(u8, 0);
    if (std.mem.eql(u8, kind, "mime")) try b.put("application/rdf+xml\x00");
    try b.end(entry);
}

// Version 0 iloc, a single extent per item. Advance through the fixed
// records in the same order in which the payloads are written.
const Locations = struct {
    next: usize,
    fn record(loc: *Locations, b: *Boxes, start: usize) !void {
        try b.patch(loc.next, start);
        try b.patch(loc.next + 4, b.data.items.len - start);
        loc.next += 14;
    }
};

fn descriptor(b: *Boxes, l: *const Layer, g: *const Tiles) !void {
    const size = l.size();
    const wide = size.width > 65535 or size.height > 65535;
    try b.int(u16, @intFromBool(wide)); // version 0 and field_length flag
    try b.int(u8, g.rows - 1);
    try b.int(u8, g.columns - 1);
    if (wide) {
        try b.int(u32, size.width);
        try b.int(u32, size.height);
    } else {
        try b.int(u16, size.width);
        try b.int(u16, size.height);
    }
}

fn writeFrame(b: *Boxes, loc: *Locations, data: []const u8) !void {
    const start = b.data.items.len;
    try b.int(u32, data.len);
    try b.put(data);
    try loc.record(b, start);
}

fn container(plan: *const Plan, color: Color, icc: ?[]const u8, nal: ?[]const u8, xmp: ?[]const u8) ![]u8 {
    const a = plan.a;
    const layers = plan.layers[0..plan.len];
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
    const count = plan.items + @as(usize, @intFromBool(xmp != null));
    if (count > 65535) return error.TooManyItems;
    const iinf = try b.full("iinf");
    try b.int(u16, count);
    for (layers) |*l| {
        try info(&b, l.id, if (l.grid != null) "grid" else "hvc1", l.role != .primary);
        for (1..l.count()) |j| try info(&b, l.id + j, "hvc1", true);
    }
    if (xmp != null) try info(&b, count, "mime", false);
    try b.end(iinf);
    const iloc = try b.full("iloc");
    try b.int(u16, 0x4400);
    try b.int(u16, count);
    var loc = Locations{ .next = b.data.items.len + 6 };
    for (0..count) |i| {
        try b.int(u16, i + 1);
        try b.int(u16, 0);
        try b.int(u16, 1);
        try b.int(u32, 0);
        try b.int(u32, 0);
    }
    try b.end(iloc);
    if (count > 1) {
        const refs = try b.full("iref");
        for (layers) |*l| {
            if (l.role != .primary) try b.reference("auxl", @intCast(l.id), 1);
            if (l.role == .depth and xmp != null) try b.reference("cdsc", @intCast(count), @intCast(l.id));
            if (l.grid != null) {
                const dimg = try b.begin("dimg");
                try b.int(u16, l.id);
                try b.int(u16, l.count() - 1);
                for (1..l.count()) |j| try b.int(u16, l.id + j);
                try b.end(dimg);
            }
        }
        try b.end(refs);
    }
    try properties(&b, layers, color, icc, nal);
    try b.end(meta);
    const mdat = try b.begin("mdat");
    for (layers) |*l| {
        if (l.grid) |*g| {
            const start = b.data.items.len;
            try descriptor(&b, l, g);
            try loc.record(&b, start);
        }
        try writeFrame(&b, &loc, l.first.frame);
        if (l.grid) |*g| {
            for (1..g.columns * g.rows) |i| {
                const start = b.data.items.len;
                try g.appendIdr(a, &b.data, i);
                if (b.data.items.len > std.math.maxInt(u32)) return error.FileTooLarge;
                try b.patch(start, b.data.items.len - start - 4);
                try loc.record(&b, start);
            }
        }
    }
    if (xmp) |xml| {
        const start = b.data.items.len;
        try b.put(xml);
        try loc.record(&b, start);
    }
    try b.end(mdat);
    return b.data.toOwnedSlice(a);
}
