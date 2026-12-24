//! Resolve HEIF items into native samples. Grid clipping precedes chroma
//! interpolation so filter taps can cross HEVC picture boundaries.
const builtin = @import("builtin");
const std = @import("std");
const heif = @import("heif.zig");
const hevc = @import("hevc.zig");
const is = @import("bmff.zig").is;
const Color = @import("color.zig").Color;
const Allocator = std.mem.Allocator;

pub const Native = struct {
    storage: []u16,
    picture: hevc.Picture,
    format: u32,
    color: Color,
    icc: ?[]const u8 = null,

    pub fn applyColor(n: *Native, item: *const heif.Item) !void {
        for (item.properties.items) |prop| {
            if (!is(prop.kind, "colr")) continue;
            const data = prop.payload;
            if (data.len < 4) return error.InvalidColorProperty;
            if (is(data[0..4].*, "nclx")) {
                if (data.len != 11) return error.InvalidColorProperty;
                const primaries = std.mem.readInt(u16, data[4..6], .big);
                const transfer = std.mem.readInt(u16, data[6..8], .big);
                const matrix = std.mem.readInt(u16, data[8..10], .big);
                if (primaries != 2) n.color.primaries = primaries;
                if (transfer != 2) n.color.transfer = transfer;
                if (matrix != 2) n.color.matrix = matrix;
                n.color.full_range = data[10] & 128 != 0;
            } else if (is(data[0..4].*, "prof") or is(data[0..4].*, "rICC")) {
                if (data.len == 4) return error.InvalidColorProperty;
                n.icc = data[4..];
            } else if (prop.essential) return error.UnsupportedColorProperty;
        }
    }
};

fn checkProperties(item: *const heif.Item, tile: bool) !void {
    for (item.properties.items) |p| {
        if (is(p.kind, "irot") or is(p.kind, "imir") or is(p.kind, "clap")) {
            if (tile) return error.TransformedTile;
            continue;
        }
        if (!p.essential) continue;
        inline for (.{ "hvcC", "ispe", "colr", "pixi", "auxC", "pasp" }) |tag| {
            if (is(p.kind, tag)) break;
        } else return error.UnsupportedEssentialProperty;
    }
}

fn parameterSets(config: hevc.Config, id: u32) !struct { s: hevc.Sps, p: hevc.Pps } {
    var pps: ?hevc.Pps = null;
    var sps: ?hevc.Sps = null;
    var units = config.units();
    while (try units.next()) |nal| {
        if (nal.kind != .pps) continue;
        const p = try nal.pps();
        if (p.id == id) pps = p;
    }
    const p = pps orelse return error.MissingPps;
    units = config.units();
    while (try units.next()) |nal| {
        if (nal.kind != .sps) continue;
        const s = try nal.sps();
        if (s.id == p.sps_id) sps = s;
    }
    return .{ .s = sps orelse return error.MissingSps, .p = p };
}

fn coded(a: Allocator, item: *const heif.Item, limit: u64, tile: bool) !Native {
    if (!is(item.kind, "hvc1")) return error.UnsupportedItemType;
    try checkProperties(item, tile);
    const prop = item.property("hvcC") orelse return error.MissingConfig;
    const config = try hevc.Config.parse(prop.payload);
    var samples = config.samples(item.extents);
    var frame: ?hevc.Nal = null;
    var scratch: []u8 = &.{};
    defer a.free(scratch);
    while (true) {
        const maybe = samples.next(&.{}) catch |err| switch (err) {
            error.ScratchTooSmall => blk: {
                // Retry only the spanning unit. Keep an earlier VCL payload
                // alive while parsing any suffix units.
                const length = try samples.peekLength();
                const tmp = try a.alloc(u8, length);
                errdefer a.free(tmp);
                const unit = (try samples.next(tmp)).?;
                if (@intFromEnum(unit.kind) > 31) {
                    a.free(tmp);
                    continue;
                }
                if (frame != null) return error.MultipleSlices;
                scratch = tmp;
                break :blk unit;
            },
            else => return err,
        };
        const nal = maybe orelse break;
        if (@intFromEnum(nal.kind) > 31) continue;
        if (frame != null) return error.MultipleSlices;
        frame = nal;
    }
    const nal = frame orelse return error.MissingSlice;
    const sets = try parameterSets(config, (try nal.slicePrefix()).pps_id);
    const s = &sets.s;
    if (item.dimensions) |dims| {
        if (dims.width != s.width or dims.height != s.height) return error.DimensionMismatch;
    }
    if (@as(u64, s.coded_width) * s.coded_height > limit) return error.PixelLimitExceeded;
    const sl = try nal.intraSlice(s, &sets.p);
    const buf = try a.alloc(u16, try hevc.sampleCount(s));
    errdefer a.free(buf);
    const decoded = try hevc.decode(a, s, &sets.p, &sl, buf);
    const vui: @import("hevc/sets.zig").Vui = s.vui orelse .{};
    var result = Native{ .storage = buf, .picture = decoded.visible, .format = s.chroma_format, .color = .{
        .matrix = @intCast(vui.matrix),
        .transfer = @intCast(vui.transfer),
        .primaries = @intCast(vui.primaries),
        .full_range = vui.full_range,
        .chroma_location = @intCast(vui.chroma_location),
    } };
    try result.applyColor(item);
    return result;
}

fn plane(buf: []u16, w: usize, h: usize, depth: u32) hevc.Plane {
    return .{ .samples = buf, .width = w, .height = h, .stride = w, .depth = depth };
}

fn canvas(a: Allocator, g: heif.Grid, first: *const Native, dx: usize, dy: usize) !Native {
    const w: usize = g.output.width;
    const h: usize = g.output.height;
    const tw = first.picture.y.width;
    const th = first.picture.y.height;
    if ((w - 1) / tw != g.columns - 1 or (h - 1) / th != g.rows - 1) return error.InvalidGrid;
    if (tw % dx != 0 or th % dy != 0) return error.InvalidGrid;
    const cw = (w - 1) / dx + 1;
    const ch = (h - 1) / dy + 1;
    const yn = try std.math.mul(usize, w, h);
    const cn = if (first.format == 0) 0 else cw * ch;
    const count = try std.math.add(usize, yn, try std.math.mul(usize, cn, 2));
    if (count > std.math.maxInt(usize) / 2) return error.PictureTooLarge;
    const buf = try a.alloc(u16, count);
    return .{ .storage = buf, .format = first.format, .color = first.color, .icc = first.icc, .picture = .{
        .y = plane(buf[0..yn], w, h, first.picture.y.depth),
        .cb = if (cn == 0) null else plane(buf[yn..][0..cn], cw, ch, first.picture.cb.?.depth),
        .cr = if (cn == 0) null else plane(buf[yn + cn ..], cw, ch, first.picture.cr.?.depth),
    } };
}

fn paste(dst: hevc.Plane, src: hevc.Plane, x: usize, y: usize) !void {
    if (src.depth != dst.depth or x >= dst.width or y >= dst.height) return error.InvalidGrid;
    const width = @min(src.width, dst.width - x);
    for (0..@min(src.height, dst.height - y)) |j|
        @memcpy(dst.row(y + j)[x..][0..width], src.row(j)[0..width]);
}

// The first tile fixes the layout. Once validated, each remaining index
// owns disjoint rectangles in all planes, including the clipped last row
// and column. Metadata stays read-only until every worker has joined.
const GridJob = struct {
    file: *const heif.Container,
    grid: heif.Grid,
    dest: Native,
    samples: usize,
    limit: u64,
    tw: usize,
    th: usize,
    dx: usize,
    dy: usize,
    next: std.atomic.Value(usize) = .init(1),
    stop: std.atomic.Value(usize),

    fn init(a: Allocator, file: *const heif.Container, g: heif.Grid, limit: u64) !GridJob {
        const child = file.item(g.tiles[0]) orelse return error.UnknownItem;
        const first = try coded(a, child, limit, true);
        defer a.free(first.storage);
        const dx: usize = if (first.format == 1 or first.format == 2) 2 else 1;
        const dy: usize = if (first.format == 1) 2 else 1;
        const job = GridJob{
            .file = file,
            .grid = g,
            .dest = try canvas(a, g, &first, dx, dy),
            .samples = first.storage.len,
            .limit = limit,
            .tw = first.picture.y.width,
            .th = first.picture.y.height,
            .dx = dx,
            .dy = dy,
            .stop = .init(g.tiles.len),
        };
        errdefer a.free(job.dest.storage);
        try job.place(&first, 0);
        return job;
    }

    fn place(job: *const GridJob, tile: *const Native, i: usize) !void {
        const dest = &job.dest;
        if (tile.picture.y.width != job.tw or tile.picture.y.height != job.th or
            tile.format != dest.format or !std.meta.eql(tile.color, dest.color)) return error.InconsistentTiles;
        const x = (i % job.grid.columns) * job.tw;
        const y = (i / job.grid.columns) * job.th;
        try paste(dest.picture.y, tile.picture.y, x, y);
        if (tile.format != 0) {
            try paste(dest.picture.cb.?, tile.picture.cb.?, x / job.dx, y / job.dy);
            try paste(dest.picture.cr.?, tile.picture.cr.?, x / job.dx, y / job.dy);
        }
    }

    fn decodeTile(job: *const GridJob, a: Allocator, i: usize) !void {
        const child = job.file.item(job.grid.tiles[i]) orelse return error.UnknownItem;
        const tile = try coded(a, child, job.limit, true);
        defer a.free(tile.storage);
        try job.place(&tile, i);
    }

    fn run(job: *GridJob, scratch: []u8) void {
        while (true) {
            const i = job.next.fetchAdd(1, .monotonic);
            if (i >= job.stop.load(.monotonic)) return;
            var arena = std.heap.FixedBufferAllocator.init(scratch);
            job.decodeTile(arena.allocator(), i) catch {
                // Retry from the earliest failed tile after joining. This
                // handles unusually large scratch needs and preserves the
                // serial error order even if a later tile finishes first.
                _ = job.stop.fetchMin(i, .monotonic);
                return;
            };
        }
    }

    // Return the first index still requiring serial decoding.
    fn parallel(job: *GridJob, a: Allocator, requested: u8) usize {
        if (builtin.single_threaded or requested == 1 or job.grid.tiles.len < 3) return 1;
        const max_threads = 8;
        const budget = 32 * 1024 * 1024;
        // Allow one extra byte per sample for filters and a small allowance
        // for fragmented NAL units. This estimate never limits valid input.
        const stride = job.samples *| 3 +| 4096;
        const wanted = if (requested != 0) requested else blk: {
            if (@as(u64, job.grid.output.width) * job.grid.output.height < 256 * 256) return 1;
            break :blk std.Thread.getCpuCount() catch 1;
        };
        const count = @min(wanted, max_threads, job.grid.tiles.len - 1, budget / stride);
        if (count < 2) return 1;
        const scratch = a.alloc(u8, count * stride) catch return 1;
        defer a.free(scratch);
        var threads: [max_threads - 1]std.Thread = undefined;
        var started: usize = 0;
        for (1..count) |i| {
            threads[started] = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, run, .{ job, scratch[i * stride ..][0..stride] }) catch break;
            started += 1;
        }
        if (started == 0) return 1;
        job.run(scratch[0..stride]);
        for (threads[0..started]) |thread| thread.join();
        return job.stop.load(.monotonic);
    }
};

pub fn assemble(a: Allocator, file: *const heif.Container, item: *const heif.Item, limit: u64, threads: u8) !Native {
    const g = item.grid orelse return coded(a, item, limit, false);
    try checkProperties(item, false);
    if (@as(u64, g.output.width) * g.output.height > limit) return error.PixelLimitExceeded;
    if (g.tiles.len == 0) return error.InvalidGrid;

    var job = try GridJob.init(a, file, g, limit);
    errdefer a.free(job.dest.storage);
    const start = job.parallel(a, threads);
    for (start..g.tiles.len) |i| try job.decodeTile(a, i);
    try job.dest.applyColor(item);
    return job.dest;
}
