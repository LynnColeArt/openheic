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
        for (0..count) |_| _ = try b.ue(65535);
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
