// Bounded subset of RDF/XML emitted by ImageIO. No DTD or entity expansion.
const std = @import("std");
const Str = []const u8;
const ws = " \r\n\t";
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub const Apple = struct {
    accuracy: ?enum { relative, absolute } = null,
    kind: ?enum { disparity, depth } = null,
    native_format: ?u32 = null,
    int_min: ?u16 = null,
    int_max: ?u16 = null,
    float_min: ?f64 = null,
    float_max: ?f64 = null,
    reference_width: ?u32 = null,
    reference_height: ?u32 = null,
    pixel_size_mm: ?f64 = null,
    /// Column-major, in reference-image coordinates.
    intrinsic: ?[9]f64 = null,
    extrinsic: ?[12]f64 = null,

    distortion_center_x: ?f64 = null,
    distortion_center_y: ?f64 = null,
    distortion: ?[8]f64 = null,
    inverse_distortion: ?[8]f64 = null,

    pub const Range = struct { low: f64, high: f64, min: f64, max: f64 };
    pub fn range(self: Apple, peak: u16) !Range {
        const lo = self.int_min orelse return error.MissingCalibration;
        const hi = self.int_max orelse return error.MissingCalibration;
        const a = self.float_min orelse return error.MissingCalibration;
        const b = self.float_max orelse return error.MissingCalibration;
        if (lo >= hi or hi > peak or !std.math.isFinite(a) or !std.math.isFinite(b) or a >= b or !std.math.isFinite(b - a)) return error.InvalidCalibration;
        return .{ .low = @floatFromInt(lo), .high = @floatFromInt(hi), .min = a, .max = b };
    }

    /// Recover the original floating-point value even for relative maps.
    pub fn value(self: Apple, code: u16) !f64 {
        const r = try self.range(65535);
        const x: f64 = @floatFromInt(code);
        if (x < r.low or x > r.high) return error.InvalidSample;
        return r.min + (r.max - r.min) * ((x - r.low) / (r.high - r.low));
    }
};

const Ns = enum { pixel, depth, rdf, other };
const Binding = struct { prefix: Str, ns: Ns };
const Name = struct { ns: Ns, local: Str };
const Frame = struct { raw: Str, name: Name, saved: usize, start: usize, children: bool = false };
const Attr = struct { name: Str, value: Str };

fn number(comptime T: type, s: Str) !T {
    if (s.len == 0 or s.len > 64 or std.mem.indexOfAny(u8, s, "_xX") != null) return error.InvalidCalibration;
    if (T != f64) return std.fmt.parseInt(T, s, 10) catch error.InvalidCalibration;
    const v = std.fmt.parseFloat(T, s) catch return error.InvalidCalibration;
    if (!std.math.isFinite(v)) return error.InvalidCalibration;
    return v;
}

fn set(ptr: anytype, v: std.meta.Child(@TypeOf(ptr.*))) !void {
    if (ptr.* != null) return error.AmbiguousCalibration;
    ptr.* = v;
}

const Parser = struct {
    apple: Apple = .{},
    bindings: [64]Binding = undefined,
    used: usize = 0,
    stack: [32]Frame = undefined,
    depth: usize = 0,
    values: [12]f64 = undefined,
    count: usize = 0,

    fn resolve(p: *Parser, raw: Str, attr: bool) Name {
        const split = std.mem.indexOfScalar(u8, raw, ':');
        const prefix = if (split) |i| raw[0..i] else "";
        const local = if (split) |i| raw[i + 1 ..] else raw;
        var i = if (attr and split == null) 0 else p.used;
        while (i > 0) {
            i -= 1;
            if (eq(p.bindings[i].prefix, prefix)) return .{ .ns = p.bindings[i].ns, .local = local };
        }
        return .{ .ns = .other, .local = local };
    }

    fn field(p: *Parser, n: Name, s: Str) !void {
        const a = &p.apple;
        const k = n.local;
        if (n.ns == .pixel) {
            if (eq(k, "IntMinValue")) return set(&a.int_min, try number(u16, s));
            if (eq(k, "IntMaxValue")) return set(&a.int_max, try number(u16, s));
            if (eq(k, "FloatMinValue")) return set(&a.float_min, try number(f64, s));
            if (eq(k, "FloatMaxValue")) return set(&a.float_max, try number(f64, s));
            if (eq(k, "NativeFormat")) return set(&a.native_format, try number(u32, s));
            if (eq(k, "AuxiliaryImageType")) return set(&a.kind, if (eq(s, "depth")) .depth else if (eq(s, "disparity")) .disparity else return error.UnsupportedRepresentation);
        }
        if (n.ns == .depth) {
            if (eq(k, "Accuracy")) return set(&a.accuracy, if (eq(s, "absolute")) .absolute else if (eq(s, "relative")) .relative else return error.InvalidCalibration);
            if (eq(k, "IntrinsicMatrixReferenceWidth")) return set(&a.reference_width, try number(u32, s));
            if (eq(k, "IntrinsicMatrixReferenceHeight")) return set(&a.reference_height, try number(u32, s));
            if (eq(k, "LensDistortionCenterOffsetX")) return set(&a.distortion_center_x, try number(f64, s));
            if (eq(k, "LensDistortionCenterOffsetY")) return set(&a.distortion_center_y, try number(f64, s));
            if (eq(k, "PixelSize")) return set(&a.pixel_size_mm, try number(f64, s));
        }
    }

    fn close(p: *Parser, raw: Str, text: Str) !void {
        if (p.depth == 0) return error.InvalidXmp;
        p.depth -= 1;
        const f = p.stack[p.depth];
        if (!eq(raw, f.raw)) return error.InvalidXmp;
        p.used = f.saved;
        const n = f.name;
        const s = std.mem.trim(u8, text, ws);
        if (sequence(n)) {
            if (eq(n.local, "IntrinsicMatrix")) {
                if (p.count != 9) return error.InvalidCalibration;
                try set(&p.apple.intrinsic, p.values[0..9].*);
            } else if (eq(n.local, "ExtrinsicMatrix")) {
                if (p.count != 12) return error.InvalidCalibration;
                try set(&p.apple.extrinsic, p.values);
            } else {
                if (p.count != 8) return error.InvalidCalibration;
                const target = if (eq(n.local, "LensDistortionCoefficients")) &p.apple.distortion else &p.apple.inverse_distortion;
                try set(target, p.values[0..8].*);
            }
            p.count = 0;
        } else if (n.ns == .rdf and eq(n.local, "li") and p.depth >= 2 and sequence(p.stack[p.depth - 2].name)) {
            const parent = p.stack[p.depth - 1].name;
            if (parent.ns != .rdf or !eq(parent.local, "Seq") or p.count >= 12) return error.InvalidCalibration;
            p.values[p.count] = try number(f64, s);
            p.count += 1;
        } else if (!f.children) try p.field(n, s);
    }

    fn sequence(n: Name) bool {
        return n.ns == .depth and (eq(n.local, "IntrinsicMatrix") or eq(n.local, "ExtrinsicMatrix") or
            eq(n.local, "LensDistortionCoefficients") or eq(n.local, "InverseLensDistortionCoefficients"));
    }

    fn open(p: *Parser, raw: Str, attrs: []const Attr, start: usize) !void {
        if (p.depth == p.stack.len) return error.XmpLimit;
        const saved = p.used;
        for (attrs) |at| {
            const prefix = if (eq(at.name, "xmlns")) "" else if (std.mem.startsWith(u8, at.name, "xmlns:")) at.name[6..] else continue;
            if (p.used == p.bindings.len) return error.XmpLimit;
            for (p.bindings[saved..p.used]) |b| if (eq(b.prefix, prefix)) return error.InvalidXmp;
            const uri = at.value;
            const ns: Ns = if (eq(uri, "http://ns.apple.com/pixeldatainfo/1.0/"))
                .pixel
            else if (eq(uri, "http://ns.apple.com/depthData/1.0/"))
                .depth
            else if (eq(uri, "http://www.w3.org/1999/02/22-rdf-syntax-ns#"))
                .rdf
            else
                .other;
            p.bindings[p.used] = .{ .prefix = prefix, .ns = ns };
            p.used += 1;
        }
        const n = p.resolve(raw, false);
        if (sequence(n)) for (p.stack[0..p.depth]) |parent| {
            if (sequence(parent.name)) return error.InvalidXmp;
        };
        if (p.depth > 0) p.stack[p.depth - 1].children = true;
        p.stack[p.depth] = .{ .raw = raw, .name = n, .saved = saved, .start = start };
        p.depth += 1;
        if (n.ns == .rdf and eq(n.local, "Description")) {
            for (attrs) |at| try p.field(p.resolve(at.name, true), at.value);
        }
    }
};

fn token(rest: *Str) !Str {
    const i = std.mem.indexOfAny(u8, rest.*, ws ++ "=/>") orelse return error.InvalidXmp;
    if (i == 0) return error.InvalidXmp;
    const name = rest.*[0..i];
    rest.* = std.mem.trimStart(u8, rest.*[i..], ws);
    return name;
}

pub fn parse(xml: Str) !?Apple {
    var p = Parser{};
    var rest = xml;
    var root = false;
    while (std.mem.indexOfScalar(u8, rest, '<')) |pos| {
        const end = xml.len - rest.len + pos;
        rest = rest[pos + 1 ..];
        inline for (.{ .{ "!--", "-->" }, .{ "?", "?>" } }) |pair| {
            if (std.mem.startsWith(u8, rest, pair[0])) {
                const i = std.mem.indexOf(u8, rest, pair[1]) orelse return error.InvalidXmp;
                rest = rest[i + pair[1].len ..];
                break;
            }
        } else {
            if (rest.len == 0 or rest[0] == '!') return error.InvalidXmp;
            if (rest[0] == '/') {
                rest = rest[1..];
                const raw = try token(&rest);
                if (p.depth == 0 or rest.len == 0 or rest[0] != '>') return error.InvalidXmp;
                try p.close(raw, xml[p.stack[p.depth - 1].start..end]);
                rest = rest[1..];
                continue;
            }
            if (p.depth == 0) {
                if (root) return error.InvalidXmp;
                root = true;
            }
            const raw = try token(&rest);
            var attrs: [64]Attr = undefined;
            var count: usize = 0;
            while (rest.len > 0 and rest[0] != '/' and rest[0] != '>') {
                if (count == attrs.len) return error.XmpLimit;
                const name = try token(&rest);
                if (rest.len == 0 or rest[0] != '=') return error.InvalidXmp;
                rest = std.mem.trimStart(u8, rest[1..], ws);
                if (rest.len == 0 or (rest[0] != '\'' and rest[0] != '"')) return error.InvalidXmp;
                const len = std.mem.indexOfScalar(u8, rest[1..], rest[0]) orelse return error.InvalidXmp;
                attrs[count] = .{ .name = name, .value = rest[1..][0..len] };
                count += 1;
                rest = std.mem.trimStart(u8, rest[len + 2 ..], ws);
            }
            const empty = std.mem.startsWith(u8, rest, "/>");
            if (!empty and !std.mem.startsWith(u8, rest, ">")) return error.InvalidXmp;
            rest = rest[if (empty) @as(usize, 2) else 1..];
            try p.open(raw, attrs[0..count], xml.len - rest.len);
            if (empty) try p.close(raw, "");
        }
    }
    if (p.depth != 0 or !root) return error.InvalidXmp;
    return if (std.meta.eql(p.apple, Apple{})) null else p.apple;
}
