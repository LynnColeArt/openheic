//! Packed, transfer-encoded RGB to HEIF. Matrix conversion operates on
//! nonlinear components. Primaries and transfer characteristics are tags.
const std = @import("std");
const color = @import("color.zig");
const writer = @import("writer.zig");
const hevc = @import("hevc.zig");
const Plane = hevc.Plane;

pub const Pixels = struct {
    pixels: []const u8,
    width: usize,
    height: usize,
    /// Bytes between row starts. The last row needs no trailing padding.
    stride: ?usize = null,
    format: color.Format = .rgb8,
};

pub const Chroma = enum { rgb, yuv444, yuv422, yuv420 };
pub const Options = struct {
    search: hevc.Search = .fast,
    /// Full search threads including the caller. 0 selects automatically, 1 runs serially.
    threads: u8 = 0,
    compression: hevc.Compression = .lossless,
    chroma_qp_offset: i8 = 0,
    chroma: Chroma = .rgb,
    /// Defaults to 8 for byte channels and 12 for full-scale u16 channels.
    bit_depth: ?u32 = null,
    /// Defaults to sRGB with full range and identity or BT.709 matrix.
    color: ?color.Color = null,
    tile_size: ?writer.TileSize = null,
    icc_profile: ?[]const u8 = null,
    depth: ?writer.DepthImage = null,
};

const RGB = @Vector(3, i64);
const D = color.denominator;

const Source = struct {
    input: Pixels,
    stride: usize,
    step: usize,
    peak: i64,

    fn init(input: Pixels) !Source {
        const step = input.format.pixelSize();
        const row = std.math.mul(usize, input.width, step) catch return error.InvalidDimensions;
        const stride = input.stride orelse row;
        if (stride < row) return error.InvalidStride;
        if (input.pixels.len < row or input.height - 1 > (input.pixels.len - row) / stride) return error.InvalidBufferSize;
        return .{ .input = input, .step = step, .stride = stride, .peak = if (input.format.wide()) 65535 else 255 };
    }

    fn pixel(s: *const Source, x: usize, y: usize) []const u8 {
        const offset = @min(y, s.input.height - 1) * s.stride + @min(x, s.input.width - 1) * s.step;
        return s.input.pixels[offset..][0..s.step];
    }

    fn channel(s: *const Source, bytes: []const u8, comptime i: usize) i64 {
        return if (s.input.format.wide()) std.mem.readInt(u16, bytes[2 * i ..][0..2], .little) else bytes[i];
    }

    fn rgb(s: *const Source, bytes: []const u8) RGB {
        return .{ s.channel(bytes, 0), s.channel(bytes, 1), s.channel(bytes, 2) };
    }
};

// A centered sample averages adjacent pixels. A co-sited sample uses
// [1,2,1]/4 around its location. Clamp taps at the image, never at a tile.
const Axis = struct {
    positions: [3]usize,
    weights: [3]i64,
    count: usize,
    sum: i64,

    fn taps(i: usize, subsampled: bool, phase: u8) Axis {
        if (!subsampled) return .{ .positions = .{ i, 0, 0 }, .weights = .{ 1, 0, 0 }, .count = 1, .sum = 1 };
        if (phase == 1) return .{ .positions = .{ 2 * i, 2 * i + 1, 0 }, .weights = .{ 1, 1, 0 }, .count = 2, .sum = 2 };
        const mid = 2 * i + phase / 2;
        return .{ .positions = .{ mid -| 1, mid, mid + 1 }, .weights = .{ 1, 2, 1 }, .count = 3, .sum = 4 };
    }
};

fn filtered(src: *const Source, xx: Axis, yy: Axis) RGB {
    var sum: RGB = @splat(0);
    for (0..yy.count) |j| for (0..xx.count) |i| {
        const w: RGB = @splat(xx.weights[i] * yy.weights[j]);
        sum += src.rgb(src.pixel(xx.positions[i], yy.positions[j])) * w;
    };
    return sum;
}

fn rounded(n: i64, d: i64) i64 {
    return @divFloor(n + (d >> 1), d);
}

const Matrix = struct {
    weights: RGB,
    black: i64,
    center: i64,
    span: i64,
    chroma_span: i64,
    peak: i64,
    input_peak: i64,

    fn init(c: color.Color, bits: u32, input_peak: i64) !Matrix {
        const kr, const kb = try color.coefficients(c.matrix);
        const scale = @as(i64, 1) << @intCast(bits - 8);
        const peak = 256 * scale - 1;
        return .{
            .weights = .{ kr, D - kr - kb, kb },
            .black = if (c.full_range) 0 else 16 * scale,
            .center = 128 * scale,
            .span = if (c.full_range) peak else 219 * scale,
            .chroma_span = if (c.full_range) peak else 224 * scale,
            .peak = peak,
            .input_peak = input_peak,
        };
    }

    fn component(m: *const Matrix, value: i64) u16 {
        return @intCast(m.black + rounded(value * m.span, m.input_peak));
    }

    // Accumulate unrounded RGB tap sums. Both matrix directions use the
    // same rational coefficients. Only the final stored codes are rounded.
    fn chroma(m: *const Matrix, sum: RGB, weight: i64) [2]u16 {
        const luma = @reduce(.Add, sum * m.weights);
        var out: [2]u16 = undefined;
        inline for (.{ 2, 0 }, 0..) |k, i| {
            const diff = sum[k] * D - luma;
            const den = 2 * (D - m.weights[k]) * m.input_peak * weight;
            out[i] = @intCast(std.math.clamp(m.center + rounded(diff * m.chroma_span, den), 0, m.peak));
        }
        return out;
    }
};

fn plane(buf: []u16, w: usize, h: usize, bits: u32) Plane {
    return .{ .samples = buf[0 .. w * h], .width = w, .height = h, .stride = w, .depth = bits };
}

/// Encode borrowed RGB or straight RGBA bytes. Free the returned HEIC with a.
pub fn encodePixels(a: std.mem.Allocator, input: Pixels, opts: Options) ![]u8 {
    const w = input.width;
    const h = input.height;
    const limit = if (opts.tile_size != null) @as(usize, 65528 * 256) else 65528;
    if (w == 0 or h == 0 or w > limit or h > limit) return error.InvalidDimensions;
    const src = try Source.init(input);
    const bits = opts.bit_depth orelse @as(u32, if (input.format.wide()) 12 else 8);
    if (bits != 8 and bits != 10 and bits != 12) return error.UnsupportedBitDepth;
    const identity = opts.chroma == .rgb;
    const sy = opts.chroma == .yuv420;
    const sx = sy or opts.chroma == .yuv422;
    const c = opts.color orelse color.Color{
        .primaries = 1,
        .transfer = 13,
        .matrix = if (identity) 0 else 1,
        .full_range = true,
        .chroma_location = @intFromBool(sy),
    };
    if ((c.matrix == 0) != identity) return error.UnsupportedMatrix;
    if (!sy and c.chroma_location != 0) return error.InvalidChromaLocation;
    const phase = try color.chromaPhase(c.chroma_location);
    const m = try Matrix.init(c, bits, src.peak);
    const pw = if (sx) std.mem.alignForward(usize, w, 2) else w;
    const ph = if (sy) std.mem.alignForward(usize, h, 2) else h;
    const cw = if (sx) pw / 2 else pw;
    const ch = if (sy) ph / 2 else ph;
    // One allocation for the three planes and optional unpadded alpha.
    const n = try std.math.mul(usize, pw, ph);
    const cn = cw * ch;
    const an = if (input.format.alpha()) w * h else 0;
    const full = try std.math.add(usize, n, an);
    const count = try std.math.add(usize, full, try std.math.mul(usize, cn, 2));
    if (count > std.math.maxInt(usize) / 2) return error.PictureTooLarge;
    const buf = try a.alloc(u16, count);
    defer a.free(buf);
    const y = plane(buf, pw, ph, bits);
    const cb = plane(buf[n..], cw, ch, bits);
    const cr = plane(buf[n + cn ..], cw, ch, bits);
    const alpha = if (an != 0) plane(buf[n + 2 * cn ..], w, h, bits) else null;
    const canvas: ?writer.TileSize = if (w != pw or h != ph) .{ .width = @intCast(w), .height = @intCast(h) } else null;
    const planes = hevc.Picture{ .y = y, .cb = cb, .cr = cr };
    convert(&src, &m, planes, alpha, identity, phase);
    return writer.encodeCanvas(a, planes, .{
        .color = c,
        .search = opts.search,
        .threads = opts.threads,
        .compression = opts.compression,
        .chroma_qp_offset = opts.chroma_qp_offset,
        .tile_size = opts.tile_size,
        .alpha = alpha,
        .depth = opts.depth,
        .icc_profile = opts.icc_profile,
    }, canvas);
}

fn convert(src: *const Source, m: *const Matrix, pic: hevc.Picture, alpha: ?Plane, identity: bool, phase: [2]u8) void {
    const y = pic.y;
    const cb = pic.cb.?;
    const cr = pic.cr.?;
    const sx = cb.width != y.width;
    const sy = cb.height != y.height;
    for (0..y.height) |j| for (0..y.width) |i| {
        const bytes = src.pixel(i, j);
        const rgb = src.rgb(bytes);
        if (alpha) |mask| {
            if (i < mask.width and j < mask.height) mask.row(j)[i] = @intCast(rounded(src.channel(bytes, 3) * m.peak, src.peak));
        }
        if (identity) {
            y.row(j)[i] = m.component(rgb[1]);
            cb.row(j)[i] = m.component(rgb[2]);
            cr.row(j)[i] = m.component(rgb[0]);
        } else {
            const luma = @reduce(.Add, rgb * m.weights);
            y.row(j)[i] = @intCast(m.black + rounded(luma * m.span, D * src.peak));
            if (!sx) {
                const uv = m.chroma(rgb, 1);
                cb.row(j)[i] = uv[0];
                cr.row(j)[i] = uv[1];
            }
        }
    };
    if (sx) {
        for (0..cb.height) |j| {
            const yy = Axis.taps(j, sy, phase[1]);
            for (0..cb.width) |i| {
                const xx = Axis.taps(i, true, phase[0]);
                const uv = m.chroma(filtered(src, xx, yy), xx.sum * yy.sum);
                cb.row(j)[i] = uv[0];
                cr.row(j)[i] = uv[1];
            }
        }
    }
}
