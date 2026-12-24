//! Depth metadata and explicit conversion from native luma codes to axial Z.
const std = @import("std");
const heif = @import("heif.zig");
const is = @import("bmff.zig").is;
const sei = @import("depth_sei.zig");
const xmp = @import("depth_xmp.zig");
const Plane = @import("hevc.zig").Plane;
pub const Apple = xmp.Apple;
pub const Representation = sei.Representation;
pub const Linearizer = sei.Linearizer;

pub const Scale = union(enum) {
    automatic,
    /// For rectified stereo with disparity in primary-image pixels.
    stereo: struct { focal_px: f64, baseline_m: f64, offset_px: f64 = 0 },
    /// HEVC ZNear and ZFar have no specified physical unit.
    meters_per_z: f64,
};

fn positive(x: f64) bool {
    return std.math.isFinite(x) and x > 0;
}

pub const Calibration = struct {
    apple: ?Apple = null,
    representation: ?Representation = null,

    pub fn converter(c: Calibration, bits: u32, scale: Scale) !Converter {
        if (bits == 0 or bits > 16) return error.InvalidBitDepth;
        const peak: u16 = @intCast((@as(u32, 1) << @intCast(bits)) - 1);
        if (c.apple) |a| {
            if (a.accuracy == .relative) return error.RelativeDepth;
            if (a.accuracy != .absolute) return error.MissingCalibration;
            if (scale != .automatic) return error.IncompatibleScale;
            const kind = a.kind orelse return error.MissingCalibration;
            if (a.native_format) |fmt| {
                const code = std.mem.toBytes(std.mem.nativeToBig(u32, fmt));
                const suffix = if (kind == .depth) "dep" else "dis";
                if ((code[0] != 'h' and code[0] != 'f') or !std.mem.eql(u8, code[1..], suffix)) return error.UnsupportedRepresentation;
            }
            const r = try a.range(peak);
            var cv = try Converter.init(bits, r.low, r.high, r.min, r.max, if (kind == .disparity) 1 else null);
            if (c.representation) |rep| {
                if (rep.kind == .nonlinear) {
                    if (kind != .disparity or a.int_min.? != 0 or a.int_max.? != peak) return error.InvalidCalibration;
                    cv.curve = try rep.linearizer(bits);
                }
            }
            return cv;
        }
        const r = c.representation orelse return error.MissingCalibration;
        const high: f64 = @floatFromInt(peak);
        switch (r.kind) {
            .nonlinear, .disparity => {
                if (scale != .stereo) return error.MissingCalibration;
                const s = scale.stereo;
                if (!positive(s.focal_px) or !positive(s.baseline_m) or !std.math.isFinite(s.offset_px)) return error.InvalidCalibration;
                const lo = r.d_min orelse return error.MissingCalibration;
                const hi = r.d_max orelse return error.MissingCalibration;
                if (!(lo < hi)) return error.InvalidCalibration;
                var cv = try Converter.init(bits, 0, high, lo - s.offset_px, hi - s.offset_px, s.focal_px * s.baseline_m);
                if (r.kind == .nonlinear) cv.curve = try r.linearizer(bits);
                return cv;
            },
            .linear_z, .inverse_z => {
                if (scale != .meters_per_z) return error.MissingCalibration;
                const unit = scale.meters_per_z;
                const near = (r.z_near orelse return error.MissingCalibration) * unit;
                const far = (r.z_far orelse return error.MissingCalibration) * unit;
                if (!positive(unit) or !positive(near) or !positive(far) or near >= far) return error.InvalidCalibration;
                if (r.kind == .inverse_z) return Converter.init(bits, 0, high, 1 / far, 1 / near, 1);
                return Converter.init(bits, 0, high, far, near, null);
            },
        }
    }
};

pub const Converter = struct {
    bits: u32,
    low: f64,
    high: f64,
    base: f64,
    step: f64,
    numerator: ?f64,
    curve: ?Linearizer = null,

    fn init(bits: u32, low: f64, high: f64, a: f64, b: f64, num: ?f64) !Converter {
        if (num) |n| if (!positive(n)) return error.InvalidCalibration;
        if (!std.math.isFinite(a) or !std.math.isFinite(b) or !std.math.isFinite(b - a) or @max(a, b) <= 0 or a == b) return error.InvalidCalibration;
        return .{ .bits = bits, .low = low, .high = high, .base = a, .step = (b - a) / (high - low), .numerator = num };
    }

    /// Null denotes an invalid code or a nonpositive/nonfinite distance.
    pub fn meters(c: Converter, code: u16) ?f64 {
        const linear = if (c.curve) |*curve| curve.code(code) orelse return null else code;
        const x: f64 = @floatFromInt(linear);
        if (x < c.low or x > c.high) return null;
        const v = c.base + (x - c.low) * c.step;
        if (!positive(v)) return null;
        const z = if (c.numerator) |n| n / v else v;
        return if (positive(z)) z else null;
    }

    /// Write densely packed rows in native item coordinates. Invalid samples become NaN.
    pub fn writeMeters(c: Converter, y: Plane, out: []f64) !void {
        if (y.depth != c.bits) return error.InvalidBitDepth;
        if (out.len != try std.math.mul(usize, y.width, y.height)) return error.InvalidBufferSize;
        for (0..y.height) |j| {
            for (y.row(j), 0..) |sample, i| out[j * y.width + i] = c.meters(sample) orelse std.math.nan(f64);
        }
    }
};

fn linked(item: *const heif.Item, id: u32) bool {
    for (item.references.items) |ref| {
        if (is(ref.kind, "cdsc") and std.mem.indexOfScalar(u32, ref.targets, id) != null) return true;
    }
    return false;
}

fn packet(a: std.mem.Allocator, item: *const heif.Item) !?Apple {
    if (item.content_encoding != null) return error.UnsupportedEncoding;
    var size: usize = 0;
    for (item.extents) |part| {
        if (part.len > 4 * 1024 * 1024 - size) return error.XmpLimit;
        size += part.len;
    }
    if (item.extents.len == 1) return xmp.parse(item.extents[0]);
    const buf = try a.alloc(u8, size);
    defer a.free(buf);
    var pos: usize = 0;
    for (item.extents) |part| {
        @memcpy(buf[pos..][0..part.len], part);
        pos += part.len;
    }
    return xmp.parse(buf);
}

/// Pass the auxiliary item's ID, not its master. The result owns no borrowed data.
pub fn calibration(a: std.mem.Allocator, file: *const heif.Container, id: u32) !Calibration {
    const item = file.item(id) orelse return error.UnknownItem;
    const aux = item.property("auxC") orelse return error.NotDepthItem;
    if (aux.payload.len < 5) return error.InvalidAuxiliary;
    const data = aux.payload[4..];
    const urn = std.mem.sliceTo(data, 0);
    if (urn.len == data.len) return error.InvalidAuxiliary;
    var c = Calibration{};
    if (std.mem.eql(u8, urn, "urn:mpeg:hevc:2015:auxid:2")) {
        c.representation = try sei.parse(data[urn.len + 1 ..]);
    } else if (!std.mem.eql(u8, urn, "urn:mpeg:mpegB:cicp:systems:auxiliary:depth")) return error.NotDepthItem;
    for (file.items()) |*meta| {
        const mime = meta.content_type orelse continue;
        if (!std.ascii.eqlIgnoreCase(mime, "application/rdf+xml") or !linked(meta, id)) continue;
        if (try packet(a, meta)) |apple| {
            if (c.apple != null) return error.AmbiguousCalibration;
            c.apple = apple;
        }
    }
    return c;
}
