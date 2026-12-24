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
