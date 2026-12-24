// HEVC depth_representation_info (SEI payload 177) in the auxC subtype.
const std = @import("std");
const Bits = @import("hevc/bits.zig");
const Nal = @import("hevc.zig").Nal;
const Reader = @import("bmff.zig").Reader;

pub const Representation = struct {
    kind: enum(u2) { inverse_z, disparity, linear_z, nonlinear },
    z_near: ?f64 = null,
    z_far: ?f64 = null,
    d_min: ?f64 = null,
    d_max: ?f64 = null,
    reference_view: ?u32 = null,
    /// Interior deviations in transmission order. The two endpoints are implicit.
    model_len: u6 = 0,
    model: [63]u16 = @splat(0),

    /// Prepare the H.274 §8.22.2 transfer curve once per depth image.
    pub fn linearizer(r: *const Representation, bits: u32) !Linearizer {
        if (bits == 0 or bits > 16) return error.InvalidBitDepth;
        const peak: u16 = @intCast((@as(u32, 1) << @intCast(bits)) - 1);
        var curve = Linearizer{ .peak = peak, .min = r.d_min, .max = r.d_max };
        if (r.kind == .disparity) return curve;
        if (r.kind != .nonlinear) return error.UnsupportedRepresentation;
        if (r.model_len == 0) return error.InvalidCalibration;

        const count = @as(u32, r.model_len) + 1;
        var x: i32 = 0;
        var y: i32 = 0;
        for (1..count + 1) |i| {
            const pos: i32 = @intCast((@as(u32, peak) * @as(u32, @intCast(i))) / count);
            const dev: i32 = if (i == count) 0 else r.model[i - 1];
            const next_x = pos - dev;
            const next_y = pos + dev;
            if (next_x == x and x >= 0) return error.InvalidCalibration;
            if (next_x > x and next_x >= 0) {
                // The specification fills the LUT in order. Later segments
                // overwrite earlier ones wherever their input ranges overlap.
                while (curve.len != 0 and curve.segments[curve.len - 1].x >= x) curve.len -= 1;
                curve.segments[curve.len] = .{ .x = x, .y = y, .dx = next_x - x, .dy = next_y - y };
                curve.len += 1;
            }
            x = next_x;
            y = next_y;
        }
        return curve;
    }
};

/// Compact equivalent of DepthLUT. No heap allocation or per-pixel floating
/// point interpolation is needed to recover a uniformly quantized code.
pub const Linearizer = struct {
    const Segment = struct { x: i32, y: i32, dx: i32, dy: i32 };
    peak: u16,
    min: ?f64,
    max: ?f64,
    segments: [64]Segment = undefined,
    len: usize = 0,

    pub fn code(self: *const Linearizer, sample: u16) ?u16 {
        if (sample > self.peak) return null;
        if (self.len == 0) return sample;
        var lo: usize = 0;
        var hi = self.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (self.segments[mid].x <= sample) lo = mid else hi = mid;
        }
        const s = self.segments[lo];
        // The interpolated ordinate is nonnegative, even on descending
        // segments. Round the complete rational value, then saturate.
        const numerator = @as(i64, s.y) * s.dx + @as(i64, sample - s.x) * s.dy;
        const value = @divFloor(numerator + @divFloor(s.dx, 2), s.dx);
        return @intCast(std.math.clamp(value, 0, self.peak));
    }

    /// Disparity in the signalled DMin..DMax range, without a metric scale.
    pub fn disparity(self: *const Linearizer, sample: u16) ?f64 {
        const v = self.code(sample) orelse return null;
        const a = self.min orelse return null;
        const b = self.max orelse return null;
        if (!(a < b) or !std.math.isFinite(b - a)) return null;
        return a + (b - a) * (@as(f64, @floatFromInt(v)) / @as(f64, @floatFromInt(self.peak)));
    }
};

fn number(b: *Bits) !?f64 {
    const negative = try b.flag();
    const e: i32 = @intCast(try b.read(7));
    const n: u6 = @intCast(try b.read(5) + 1);
    const fraction = std.math.ldexp(@as(f64, @floatFromInt(try b.read(n))), -@as(i32, n));
    if (e == 127) return null; // Unspecified, but the mantissa is still present.
    const x = if (e == 0) std.math.ldexp(fraction, -30) else std.math.ldexp(1 + fraction, e - 31);
    return if (negative) -x else x;
}

fn representation(b: *Bits) !Representation {
    const flags = try b.read(4);
    const kind = try b.ue(15);
    if (kind > 3) return error.UnsupportedRepresentation;
    var r = Representation{ .kind = @enumFromInt(kind) };
    if (flags & 3 != 0) r.reference_view = try b.ue(1023);
    if (flags & 8 != 0) r.z_near = try number(b);
    if (flags & 4 != 0) r.z_far = try number(b);
    if (flags & 2 != 0) r.d_min = try number(b);
    if (flags & 1 != 0) r.d_max = try number(b);
    if (r.kind == .nonlinear) {
        const count = try b.ue(62) + 1;
        r.model_len = @intCast(count);
        for (r.model[0..count]) |*dev| dev.* = @intCast(try b.ue(65535));
    }
    if (b.left != 0 and (!try b.flag() or try b.read(b.left) != 0)) return error.InvalidTrailingBits;
    return r;
}

fn extended(b: *Bits) !usize {
    var sum: usize = 0;
    while (true) {
        const v = try b.read(8);
        sum = try std.math.add(usize, sum, v);
        if (v != 255) return sum;
    }
}

pub fn parse(subtype: []const u8) !?Representation {
    if (subtype.len == 0) return null;
    var header = Reader{ .rest = subtype };
    var units = Reader{ .rest = try header.take(try header.int(u32)) };
    try header.finish();
    var result: ?Representation = null;
    while (units.rest.len != 0) {
        const nal = try Nal.parse(try units.take(try units.int(u32)));
        if (nal.kind != .prefix_sei and nal.kind != .suffix_sei) continue;
        var b = Bits{ .bytes = nal.payload };
        while (b.bytes.len != 0) {
            // Some HEIF writers omit rbsp_trailing_bits on the final message.
            if (std.mem.eql(u8, b.bytes, "\x80")) break;
            const tag = try extended(&b);
            const len = try extended(&b);
            if (len > b.bytes.len) return error.Truncated;
            var payload = b;
            for (0..len) |_| _ = try b.read(8);
            if (tag == 177) {
                if (result != null) return error.AmbiguousCalibration;
                payload.bytes = payload.bytes[0 .. payload.bytes.len - b.bytes.len];
                result = try representation(&payload);
                if (payload.bytes.len != 0) return error.TrailingData;
            }
        }
    }
    return result;
}
