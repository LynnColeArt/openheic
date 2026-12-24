//! Wall time for the public packed RGB APIs. See benchmarks.md for usage.
const std = @import("std");
const heic = @import("openheic");
const a = std.heap.smp_allocator;
const Mode = enum { decode, rgb, lossless, fast, full, worker };
const clock = std.Io.Clock.awake;

fn report(label: []const u8, times: []u64, w: usize, h: usize, size: usize) void {
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    const ns: f64 = @floatFromInt(times[times.len / 2]);
    const pixels: f64 = @floatFromInt(w * h);
    std.debug.print("{s} {d}x{d} {d} bytes median {d:.3} ms {d:.2} MP/s samples_ns {any}\n", .{ label, w, h, size, ns / 1e6, pixels * 1e3 / ns, times });
}

fn decode(io: std.Io, bytes: []const u8, times: []u64, input: ?heic.Pixels, exact: bool, threads: u8) !void {
    var reference = try heic.decode(a, bytes, .{ .threads = threads });
    defer reference.deinit();
    if (input) |src| {
        if (reference.width != src.width or reference.height != src.height) return error.WrongDimensions;
        if (exact) for (0..src.height) |y| {
            if (!std.mem.eql(u8, reference.row(y), src.pixels[y * src.stride.? ..][0 .. 3 * src.width])) return error.LosslessMismatch;
        };
    }
    for (times) |*ns| {
        const start = clock.now(io);
        var image = try heic.decode(a, bytes, .{ .threads = threads });
        ns.* = @intCast(start.durationTo(clock.now(io)).toNanoseconds());
        defer image.deinit();
        if (!std.mem.eql(u8, reference.pixels, image.pixels)) return error.DecodeMismatch;
    }
    report("decode", times, reference.width, reference.height, bytes.len);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3 or (args.len > 6 and args.len != 8)) {
        std.debug.print("Usage: {s} image.heic decode|rgb|lossless|fast|full|worker [odd_runs] [crop_side_or_0] [threads]\n", .{args[0]});
        return error.InvalidArguments;
    }
    const mode = std.meta.stringToEnum(Mode, args[2]) orelse return error.InvalidMode;
    const runs = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 5;
    const crop = if (args.len > 4) try std.fmt.parseInt(usize, args[4], 10) else 0;
    const threads = if (args.len == 6) try std.fmt.parseInt(u8, args[5], 10) else 0;
    if (runs % 2 == 0 or (mode == .decode and crop != 0) or (mode != .full and mode != .decode and threads != 0)) return error.InvalidArguments;
    const times = try a.alloc(u64, runs);
    defer a.free(times);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], a, .unlimited);
    defer a.free(bytes);
    if (mode == .decode) return decode(init.io, bytes, times, null, false, threads);

    var src = try heic.decode(a, bytes, .{});
    defer src.deinit();
    if (crop > src.width or crop > src.height) return error.CropTooLarge;
    const w = if (crop == 0) src.width else crop;
    const h = if (crop == 0) src.height else crop;
    const offset = (src.height - h) / 2 * src.stride + (src.width - w) / 2 * 3;
    const input = heic.Pixels{ .pixels = src.pixels[offset..], .width = w, .height = h, .stride = src.stride };
    var options = heic.PixelEncodeOptions{
        .chroma = if (mode == .rgb) .rgb else .yuv420,
        .compression = if (mode == .rgb or mode == .lossless) .lossless else .{ .qp = 26 },
        .search = if (mode == .full or mode == .worker) .full else .fast,
        .threads = threads,
    };
    if (args.len == 8) {
        // Keep the driver usable with revisions predating affinity support.
        if (mode != .worker or !@hasDecl(heic, "CpuAffinity")) return error.InvalidArguments;
        var setting = heic.CpuAffinity{};
        setting.placement = std.meta.stringToEnum(@TypeOf(setting.placement), args[5]) orelse return error.InvalidPlacement;
        setting.partition = try std.fmt.parseInt(u16, args[6], 10);
        setting.partitions = try std.fmt.parseInt(u16, args[7], 10);
        options.affinity = setting;
    }
    if (mode == .worker) return worker(init.io, input, options);
    const reference = try heic.encodePixels(a, input, options);
    defer a.free(reference);
    for (times) |*ns| {
        const start = clock.now(init.io);
        const encoded = try heic.encodePixels(a, input, options);
        ns.* = @intCast(start.durationTo(clock.now(init.io)).toNanoseconds());
        defer a.free(encoded);
        if (!std.mem.eql(u8, reference, encoded)) return error.EncodeMismatch;
    }
    report(@tagName(mode), times, w, h, reference.len);
    try decode(init.io, reference, times, input, mode == .rgb, 0);
}

// One request byte selects the thread limit. Keep the input hot between
// requests and return the full HEIC outside the timed region for comparison.
fn worker(io: std.Io, input: heic.Pixels, opts: heic.PixelEncodeOptions) !void {
    var options = opts;
    const out = std.Io.File.stdout();
    while (true) {
        var request: [1]u8 = undefined;
        const n = std.Io.File.stdin().readStreaming(io, &.{&request}) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        if (n == 0) continue;
        options.threads = request[0];
        const start = clock.now(io);
        const bytes = try heic.encodePixels(a, input, options);
        defer a.free(bytes);
        const elapsed = start.durationTo(clock.now(io)).toNanoseconds();
        var header: [16]u8 = undefined;
        std.mem.writeInt(u64, header[0..8], @intCast(elapsed), .little);
        std.mem.writeInt(u64, header[8..16], bytes.len, .little);
        try out.writeStreamingAll(io, &header);
        try out.writeStreamingAll(io, bytes);
    }
}
