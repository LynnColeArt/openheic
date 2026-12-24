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
    /// Maximum full search threads including the caller. 0 selects automatically, 1 runs serially.
    threads: u8 = 0,
    /// Optional CPU placement (advisory on macOS) for full search, including auxiliary layers.
    affinity: ?hevc.CpuAffinity = null,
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

// Each lane represents a different pixel. Tap sums need at most 20 bits,
// but the products for the final rational scaling require 64 bits.
const lanes = @import("hevc/simd.zig").lanes;
const width = @max(4, lanes);
const V = @Vector(width, i64);
const Codes = @Vector(width, u16);
const Batch = [3]V;

fn load(comptime fmt: color.Format, comptime spacing: usize, bytes: []const u8, comptime channel: usize) V {
    const step = comptime fmt.pixelSize() * spacing;
    var v: V = undefined;
    inline for (0..width) |i| {
        v[i] = if (fmt.wide()) std.mem.readInt(u16, bytes[i * step + channel * 2 ..][0..2], .little) else bytes[i * step + channel];
    }
    return v;
}

fn loadRgb(comptime fmt: color.Format, comptime spacing: usize, bytes: []const u8) Batch {
    return .{ load(fmt, spacing, bytes, 0), load(fmt, spacing, bytes, 1), load(fmt, spacing, bytes, 2) };
}

fn filteredBatch(src: *const Source, comptime fmt: color.Format, x: usize, yy: Axis, centered: bool) Batch {
    const step = comptime fmt.pixelSize();
    var sum: Batch = @splat(@splat(0));
    for (0..yy.count) |j| {
        const start = @min(yy.positions[j], src.input.height - 1) * src.stride;
        const row = src.input.pixels[start..];
        const even = loadRgb(fmt, 2, row[2 * x * step ..]);
        const odd = loadRgb(fmt, 2, row[(2 * x + 1) * step ..]);
        inline for (0..3) |k| {
            var pair = even[k] + odd[k];
            if (!centered) {
                // The preceding odd pixel is the left tap, including
                // across batch boundaries. At x=0 replicate the first pixel.
                var left: V = undefined;
                left[0] = src.channel(row[(2 * x -| 1) * step ..], k);
                inline for (1..width) |i| left[i] = odd[k][i - 1];
                pair += left + even[k];
            }
            sum[k] += pair * @as(V, @splat(yy.weights[j]));
        }
    }
    return sum;
}

fn batchLuma(m: *const Matrix, rgb: Batch) V {
    var sum: V = @splat(0);
    inline for (0..3) |k| sum += rgb[k] * @as(V, @splat(m.weights[k]));
    return sum;
}

// A single channel times a 12-bit span fits in 28 bits. Specialize
// the divisor so the compiler can use vector multiplies and shifts.
fn componentBatch(comptime fmt: color.Format, value: V, span: i64, base: i64) Codes {
    const peak = comptime if (fmt.wide()) 65535 else 255;
    if (span == peak and base == 0) return @intCast(value);
    const U = @Vector(width, u32);
    const product = @as(U, @intCast(value)) * @as(U, @splat(@intCast(span)));
    const result = (product + @as(U, @splat(peak / 2))) / @as(U, @splat(peak));
    return @intCast(result + @as(U, @splat(@intCast(base))));
}

fn scaled(value: V, span: i64, den: i64, base: i64) V {
    // Bias before dividing. Even the most negative chroma difference
    // contributes only -span/2, so the biased numerator is nonnegative.
    const numerator = value * @as(V, @splat(span)) + @as(V, @splat(base * den + (den >> 1)));
    return @divTrunc(numerator, @as(V, @splat(den)));
}

fn storeChroma(m: *const Matrix, cb: []u16, cr: []u16, rgb: Batch, luma: V, weight: i64) void {
    inline for (.{ 2, 0 }, .{ cb, cr }) |k, row| {
        const diff = rgb[k] * @as(V, @splat(D)) - luma;
        const den = 2 * (D - m.weights[k]) * m.input_peak * weight;
        const code = scaled(diff, m.chroma_span, den, m.center);
        row[0..width].* = @as(Codes, @intCast(@min(@as(V, @splat(m.peak)), @max(@as(V, @splat(0)), code))));
    }
}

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
        .affinity = opts.affinity,
        .compression = opts.compression,
        .chroma_qp_offset = opts.chroma_qp_offset,
        .tile_size = opts.tile_size,
        .alpha = alpha,
        .depth = opts.depth,
        .icc_profile = opts.icc_profile,
    }, canvas);
}

fn convert(src: *const Source, m: *const Matrix, pic: hevc.Picture, alpha: ?Plane, identity: bool, phase: [2]u8) void {
    switch (src.input.format) {
        inline else => |fmt| convertRows(fmt, lanes > 1, src, m, pic, alpha, identity, phase),
    }
}

fn convertRows(comptime fmt: color.Format, comptime vectorized: bool, src: *const Source, m: *const Matrix, pic: hevc.Picture, alpha: ?Plane, identity: bool, phase: [2]u8) void {
    const y = pic.y;
    const cb = pic.cb.?;
    const cr = pic.cr.?;
    const sx = cb.width != y.width;
    const sy = cb.height != y.height;
    for (0..y.height) |j| {
        var i: usize = 0;
        if (vectorized) while (i + width <= src.input.width) : (i += width) {
            const start = @min(j, src.input.height - 1) * src.stride + i * fmt.pixelSize();
            const bytes = src.input.pixels[start..];
            const rgb = loadRgb(fmt, 1, bytes);
            if (fmt.alpha() and j < src.input.height) {
                alpha.?.row(j)[i..][0..width].* = componentBatch(fmt, load(fmt, 1, bytes, 3), m.peak, 0);
            }
            if (identity) {
                inline for (.{ 1, 2, 0 }, .{ y, cb, cr }) |k, p| {
                    p.row(j)[i..][0..width].* = componentBatch(fmt, rgb[k], m.span, m.black);
                }
            } else {
                const luma = batchLuma(m, rgb);
                y.row(j)[i..][0..width].* = @as(Codes, @intCast(scaled(luma, m.span, D * src.peak, m.black)));
                if (!sx) storeChroma(m, cb.row(j)[i..], cr.row(j)[i..], rgb, luma, 1);
            }
        };
        while (i < y.width) : (i += 1) {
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
        }
    }
    if (sx) {
        for (0..cb.height) |j| {
            const yy = Axis.taps(j, sy, phase[1]);
            var i: usize = 0;
            if (vectorized) while (2 * (i + width) <= src.input.width) : (i += width) {
                const centered = phase[0] == 1;
                const rgb = filteredBatch(src, fmt, i, yy, centered);
                const weight = yy.sum * @as(i64, if (centered) 2 else 4);
                storeChroma(m, cb.row(j)[i..], cr.row(j)[i..], rgb, batchLuma(m, rgb), weight);
            };
            while (i < cb.width) : (i += 1) {
                const xx = Axis.taps(i, true, phase[0]);
                const uv = m.chroma(filtered(src, xx, yy), xx.sum * yy.sum);
                cb.row(j)[i] = uv[0];
                cr.row(j)[i] = uv[1];
            }
        }
    }
}

test "SIMD conversion and downsampling match scalar planes including padding" {
    const w = 35;
    const h = 5;
    const n = (w + 1) * (h + 1);
    var input: [h * (w * 8 + 3)]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(347);
    rng.random().bytes(&input);
    inline for (comptime std.meta.tags(color.Format)) |fmt| {
        const stride = w * fmt.pixelSize() + 3;
        const src = try Source.init(.{ .pixels = input[0 .. stride * h - 3], .width = w, .height = h, .stride = stride, .format = fmt });
        for (std.meta.tags(Chroma)) |layout| {
            const sy = layout == .yuv420;
            const sx = sy or layout == .yuv422;
            const identity = layout == .rgb;
            const pw = w + @as(usize, @intFromBool(sx));
            const ph = h + @as(usize, @intFromBool(sy));
            const cw = if (sx) pw / 2 else pw;
            const ch = if (sy) ph / 2 else ph;
            for ([_]u32{ 8, 10, 12 }) |bits| for ([_]bool{ false, true }) |full| {
                const m = try Matrix.init(.{ .matrix = if (identity) 0 else 9, .full_range = full }, bits, src.peak);
                for (0..@as(usize, if (sy) 6 else 1)) |loc| {
                    const phase = try color.chromaPhase(@intCast(loc));
                    var results: [2][4 * n]u16 = @splat(@splat(0xffff));
                    inline for (&results, .{ false, true }) |*buf, vectorized| {
                        const pic = hevc.Picture{ .y = plane(buf, pw, ph, bits), .cb = plane(buf[n..], cw, ch, bits), .cr = plane(buf[2 * n ..], cw, ch, bits) };
                        const alpha = if (fmt.alpha()) plane(buf[3 * n ..], w, h, bits) else null;
                        convertRows(fmt, vectorized, &src, &m, pic, alpha, identity, phase);
                    }
                    try std.testing.expectEqualSlices(u16, &results[0], &results[1]);
                }
            };
        }
    }
}
