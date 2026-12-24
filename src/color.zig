//! H.273 matrix conversion for source-encoded RGB. No transfer curve or
//! display profile is applied here.
const std = @import("std");
const hevc = @import("hevc.zig");

pub const Upsampling = enum { nearest, bilinear };
pub const Color = struct {
    primaries: u16 = 2,
    transfer: u16 = 2,
    matrix: u16 = 2,
    full_range: bool = false,
    chroma_location: u8 = 0,
};

pub const Format = enum {
    rgb8,
    rgba8,
    rgb16le,
    rgba16le,
    pub fn alpha(f: Format) bool {
        return f == .rgba8 or f == .rgba16le;
    }
    pub fn wide(f: Format) bool {
        return f == .rgb16le or f == .rgba16le;
    }
    pub fn pixelSize(f: Format) usize {
        return @as(usize, if (f.alpha()) 4 else 3) * @as(usize, if (f.wide()) 2 else 1);
    }
};

// Offsets in quarter chroma-sample units relative to the top-left luma
// sample. The downsampler and upsampler must agree on these positions.
pub fn chromaPhase(location: u8) ![2]u8 {
    return .{ location & 1, switch (location) {
        0, 1 => 1,
        2, 3 => 0,
        4, 5 => 2,
        else => return error.InvalidChromaLocation,
    } };
}

// Keep four fractional bits
// through interpolation to avoid rounding before the matrix multiply.
const Axis = struct {
    lo: usize,
    hi: usize,
    fraction: i32,
    fn at(i: usize, len: usize, subsampled: bool, phase: i32, method: Upsampling) Axis {
        if (!subsampled or method == .nearest) {
            const j = if (subsampled) i / 2 else i;
            return .{ .lo = j, .hi = j, .fraction = 0 };
        }
        const q = @max(0, @as(i64, @intCast(i)) * 2 - phase);
        const j: usize = @intCast(q >> 2);
        return .{ .lo = @min(j, len - 1), .hi = @min(j + 1, len - 1), .fraction = @intCast(q & 3) };
    }
};

fn sample(p: hevc.Plane, x: Axis, y: Axis) i32 {
    const a = p.row(y.lo);
    const b = p.row(y.hi);
    const u = (4 - x.fraction) * a[x.lo] + x.fraction * a[x.hi];
    const v = (4 - x.fraction) * b[x.lo] + x.fraction * b[x.hi];
    return (4 - y.fraction) * u + y.fraction * v;
}

// Half a row vector of chroma expands to alternating even and odd
// luma positions. Interpolate vertically first without dividing so the
// two separable filters retain all four fractional bits.
const lanes = @import("hevc/simd.zig").lanes;
const width = @max(4, lanes);
const Codes = @Vector(width, u16);
const Wide = @Vector(width, i64);

fn vertical(comptime count: usize, p: hevc.Plane, x: usize, y: Axis) @Vector(count, i32) {
    const V = @Vector(count, i32);
    const a: @Vector(count, u16) = p.row(y.lo)[x..][0..count].*;
    const top: V = @intCast(a);
    if (y.fraction == 0) return top * @as(V, @splat(4));
    const b: @Vector(count, u16) = p.row(y.hi)[x..][0..count].*;
    return top * @as(V, @splat(4 - y.fraction)) + @as(V, @intCast(b)) * @as(V, @splat(y.fraction));
}

fn interpolate(p: hevc.Plane, x: usize, y: Axis, phase: i32, method: Upsampling) Wide {
    const half = width / 2;
    const V = @Vector(half, i32);
    const j = x / 2;
    const mid = vertical(half, p, j, y);
    var even = mid * @as(V, @splat(4));
    var odd = even;
    if (method == .bilinear) {
        var next: V = undefined;
        inline for (0..half - 1) |k| next[k] = mid[k + 1];
        next[half - 1] = vertical(1, p, @min(j + half, p.width - 1), y)[0];
        if (phase == 0) {
            odd = (mid + next) * @as(V, @splat(2));
        } else {
            var prev: V = undefined;
            prev[0] = vertical(1, p, j -| 1, y)[0];
            inline for (1..half) |k| prev[k] = mid[k - 1];
            even = mid * @as(V, @splat(3)) + prev;
            odd = mid * @as(V, @splat(3)) + next;
        }
    }
    const mask = comptime blk: {
        var indices: [width]i32 = undefined;
        for (0..half) |k| {
            indices[2 * k] = @intCast(k);
            indices[2 * k + 1] = ~@as(i32, @intCast(k));
        }
        break :blk indices;
    };
    return @intCast(@shuffle(i32, even, odd, mask));
}

// Exact decimal H.273 weights shared by both matrix directions.
pub const denominator = 10000;
pub fn coefficients(matrix: u16) ![2]i64 {
    return switch (matrix) {
        0 => .{ 0, 0 },
        1 => .{ 2126, 722 },
        4 => .{ 3000, 1100 },
        2, 5, 6 => .{ 2990, 1140 },
        7 => .{ 2120, 870 },
        9 => .{ 2627, 593 },
        else => error.UnsupportedMatrix,
    };
}

const unit = 1 << 20;
fn fixed(v: f64) i64 {
    return @intFromFloat(@round(v * unit));
}

pub const Converter = struct {
    method: Upsampling,
    phase_x: i32,
    phase_y: i32,
    dx: bool,
    dy: bool,
    max: i64,
    black: i32,
    center: i32,
    y_scale: i64,
    rv: i64,
    gu: i64,
    gv: i64,
    bu: i64,
    identity: bool,

    pub fn init(pic: hevc.Picture, fmt: u32, c: Color, method: Upsampling, wide: bool) !Converter {
        const max: i64 = if (wide) 65535 else 255;
        const limit: f64 = @floatFromInt(max);
        const ystep = @as(i32, 1) << @intCast(pic.y.depth - 8);
        const cstep = if (pic.cb) |cb| @as(i32, 1) << @intCast(cb.depth - 8) else ystep;
        const yscale = limit / @as(f64, @floatFromInt(if (c.full_range) 256 * ystep - 1 else 219 * ystep));
        const cscale = limit / @as(f64, @floatFromInt(if (c.full_range) 256 * cstep - 1 else 224 * cstep));
        const matrix = if (fmt == 0) 6 else c.matrix;
        if (matrix == 0 and (fmt != 3 or pic.y.depth != pic.cb.?.depth)) return error.UnsupportedMatrix;
        const weights = try coefficients(matrix);
        const kr = @as(f64, @floatFromInt(weights[0])) / denominator;
        const kb = @as(f64, @floatFromInt(weights[1])) / denominator;
        const kg = 1 - kr - kb;
        const phase = try chromaPhase(c.chroma_location);
        return .{
            .method = method,
            .dx = fmt == 1 or fmt == 2,
            .dy = fmt == 1,
            .phase_x = if (fmt == 1) phase[0] else 0,
            .phase_y = phase[1],
            .max = max,
            .black = if (c.full_range) 0 else 16 * ystep,
            .center = 128 * cstep,
            .y_scale = fixed(yscale),
            .rv = fixed(2 * (1 - kr) * cscale),
            .bu = fixed(2 * (1 - kb) * cscale),
            .gu = fixed(-2 * kb * (1 - kb) / kg * cscale),
            .gv = fixed(-2 * kr * (1 - kr) / kg * cscale),
            .identity = matrix == 0,
        };
    }

    fn finish(self: Converter, v: i64) u16 {
        return @intCast(std.math.clamp((v + 8 * unit) >> 24, 0, self.max));
    }

    fn finishBatch(self: *const Converter, v: Wide) Codes {
        const rounded = (v + @as(Wide, @splat(8 * unit))) >> @splat(24);
        return @intCast(@min(@as(Wide, @splat(self.max)), @max(@as(Wide, @splat(0)), rounded)));
    }

    fn direct(p: hevc.Plane, x: usize, y: usize, offset: i32) Wide {
        const codes: Codes = p.row(y)[x..][0..width].*;
        return (@as(Wide, @intCast(codes)) - @as(Wide, @splat(offset))) * @as(Wide, @splat(16));
    }

    fn batch(self: *const Converter, pic: *const hevc.Picture, x: usize, y: usize) [3]Codes {
        const scale: Wide = @splat(self.y_scale);
        const l = direct(pic.y, x, y, self.black) * scale;
        const cb = pic.cb orelse return @splat(self.finishBatch(l));
        const cr = pic.cr.?;
        if (self.identity) return .{
            self.finishBatch(direct(cr, x, y, self.black) * scale),
            self.finishBatch(l),
            self.finishBatch(direct(cb, x, y, self.black) * scale),
        };
        const yy = Axis.at(y, cb.height, self.dy, self.phase_y, self.method);
        const center: Wide = @splat(self.center * 16);
        const u = if (self.dx) interpolate(cb, x, yy, self.phase_x, self.method) - center else direct(cb, x, y, self.center);
        const v = if (self.dx) interpolate(cr, x, yy, self.phase_x, self.method) - center else direct(cr, x, y, self.center);
        return .{
            self.finishBatch(l + v * @as(Wide, @splat(self.rv))),
            self.finishBatch(l + u * @as(Wide, @splat(self.gu)) + v * @as(Wide, @splat(self.gv))),
            self.finishBatch(l + u * @as(Wide, @splat(self.bu))),
        };
    }

    inline fn packRgb(comptime format: Format, dst: []u8, channels: [3]u16) void {
        inline for (channels, 0..) |v, k| {
            if (format.wide()) std.mem.writeInt(u16, dst[k * 2 ..][0..2], v, .little) else dst[k] = @intCast(v);
        }
    }

    // Process complete, even-aligned spans. A crop may start on an odd
    // column, and the last span must never read beyond the visible row.
    pub fn writeRow(self: *const Converter, pic: *const hevc.Picture, x: usize, y: usize, bytes: []u8, comptime format: Format) void {
        const step = comptime format.pixelSize();
        var i: usize = 0;
        while (i < bytes.len / step) {
            if (lanes > 1 and i + width <= bytes.len / step and (!self.dx or (x + i) % 2 == 0)) {
                const rgbv = self.batch(pic, x + i, y);
                inline for (0..width) |j| {
                    packRgb(format, bytes[(i + j) * step ..], .{ rgbv[0][j], rgbv[1][j], rgbv[2][j] });
                }
                i += width;
            } else {
                packRgb(format, bytes[i * step ..], self.rgb(pic, x + i, y));
                i += 1;
            }
        }
    }

    pub fn rgb(self: *const Converter, pic: *const hevc.Picture, x: usize, y: usize) [3]u16 {
        const l = (pic.y.row(y)[x] - self.black) * self.y_scale * 16;
        const cb = pic.cb orelse return @splat(self.finish(l));
        const cr = pic.cr.?;
        if (self.identity) return .{
            self.finish((cr.row(y)[x] - self.black) * self.y_scale * 16),
            self.finish(l),
            self.finish((cb.row(y)[x] - self.black) * self.y_scale * 16),
        };
        const xx = Axis.at(x, cb.width, self.dx, self.phase_x, self.method);
        const yy = Axis.at(y, cb.height, self.dy, self.phase_y, self.method);
        const u = sample(cb, xx, yy) - self.center * 16;
        const v = sample(cr, xx, yy) - self.center * 16;
        return .{ self.finish(l + v * self.rv), self.finish(l + u * self.gu + v * self.gv), self.finish(l + u * self.bu) };
    }
};

test "limited range BT.601, identity GBR and 10-bit expansion" {
    var codes = [_]u16{ 81, 90, 240 };
    const plane = hevc.Plane{ .samples = codes[0..1], .width = 1, .height = 1, .stride = 1, .depth = 8 };
    var pic = hevc.Picture{ .y = plane, .cb = plane, .cr = plane };
    pic.cb.?.samples = codes[1..2];
    pic.cr.?.samples = codes[2..];
    const limited = try Converter.init(pic, 3, .{ .matrix = 6 }, .nearest, false);
    try std.testing.expectEqual([3]u16{ 254, 0, 0 }, limited.rgb(&pic, 0, 0));
    const identity = try Converter.init(pic, 3, .{ .matrix = 0, .full_range = true }, .nearest, false);
    try std.testing.expectEqual([3]u16{ 240, 81, 90 }, identity.rgb(&pic, 0, 0));
    pic.y.depth = 10;
    pic.cb.?.depth = 10;
    pic.cr.?.depth = 10;
    const wide = try Converter.init(pic, 3, .{ .matrix = 9 }, .bilinear, true);
    codes = .{ 64, 512, 512 };
    try std.testing.expectEqual([3]u16{ 0, 0, 0 }, wide.rgb(&pic, 0, 0));
    codes[0] = 940;
    try std.testing.expectEqual([3]u16{ 65535, 65535, 65535 }, wide.rgb(&pic, 0, 0));
}

test "SIMD upsampling and packed rows match scalar RGB at edges and odd crops" {
    var data: [3][41 * 7]u16 = undefined;
    var rng = std.Random.DefaultPrng.init(173);
    for ([_]u32{ 8, 10, 12 }) |bits| {
        for (&data) |*buf| for (buf) |*v| {
            v.* = rng.random().int(u16) >> @intCast(16 - bits);
        };
        for ([_]usize{ 32, 37 }) |w| for ([_]u32{ 0, 1, 2, 3, 3 }, [_]u16{ 6, 1, 7, 9, 0 }) |layout, matrix| {
            var planes: [3]hevc.Plane = undefined;
            for (&planes, &data, 0..) |*p, *buf, k| {
                p.* = .{ .samples = buf, .stride = 41, .depth = bits, .width = if (k != 0 and layout < 3) (w + 1) / 2 else w, .height = if (k != 0 and layout == 1) 4 else 7 };
            }
            const pic = hevc.Picture{ .y = planes[0], .cb = if (layout == 0) null else planes[1], .cr = if (layout == 0) null else planes[2] };
            for (0..@as(usize, if (layout == 1) 6 else 1)) |loc| for ([_]bool{ false, true }) |full| for (std.meta.tags(Upsampling)) |method| {
                const c = Color{ .matrix = matrix, .chroma_location = @intCast(loc), .full_range = full };
                inline for (comptime std.meta.tags(Format)) |fmt| {
                    const converter = try Converter.init(pic, layout, c, method, fmt.wide());
                    const step = comptime fmt.pixelSize();
                    for (0..7) |y| for (0..2) |x| {
                        var actual: [37 * step]u8 = @splat(0xaa);
                        var expected = actual;
                        converter.writeRow(&pic, x, y, actual[0 .. (w - x) * step], fmt);
                        for (x..w) |i| Converter.packRgb(fmt, expected[(i - x) * step ..], converter.rgb(&pic, i, y));
                        try std.testing.expectEqualSlices(u8, &expected, &actual);
                    };
                }
            };
        };
    }
}
