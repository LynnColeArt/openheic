const std = @import("std");
const heif = @import("heif.zig");
const bmff = @import("bmff.zig");
const color = @import("color.zig");
const assemble = @import("assemble.zig").assemble;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Grid threads including the caller. Zero selects automatically, one is serial.
    threads: u8 = 0,
    format: color.Format = .rgb8,
    upsampling: color.Upsampling = .bilinear,
    apply_transforms: bool = true,
    max_pixels: u64 = 256_000_000,
};

/// Independently owned packed pixels. The ICC profile describes the source
/// RGB space, not a display transform applied by this library.
pub const Image = struct {
    allocator: Allocator,
    width: usize,
    height: usize,
    stride: usize,
    format: color.Format,
    pixels: []u8,
    source_color: color.Color,
    icc_profile: ?[]const u8,

    pub fn row(self: *const Image, y: usize) []u8 {
        return self.pixels[y * self.stride ..][0..self.stride];
    }

    pub fn deinit(self: *Image) void {
        self.allocator.free(self.pixels);
        if (self.icc_profile) |profile| self.allocator.free(profile);
        self.* = undefined;
    }
};

const Vec = @Vector(2, i64);
fn step(v: Vec, n: usize) Vec {
    return v * @as(Vec, @splat(@intCast(n)));
}

// Map displayed coordinates back to the native planes. Compose properties
// in association order without materializing intermediate images.
const View = struct {
    w: usize,
    h: usize,
    origin: Vec = .{ 0, 0 },
    right: Vec = .{ 1, 0 },
    down: Vec = .{ 0, 1 },

    fn mirror(self: *View, horizontal: bool) void {
        const v = if (horizontal) &self.right else &self.down;
        self.origin += step(v.*, (if (horizontal) self.w else self.h) - 1);
        v.* = -v.*;
    }

    fn point(self: View, x: usize, y: usize) Vec {
        return self.origin + step(self.right, x) + step(self.down, y);
    }

    fn cropAxis(length: usize, num: u32, den: u32, offset: i32, scale: u32) ![2]usize {
        if (den == 0 or scale == 0 or num == 0 or num % den != 0) return error.InvalidAperture;
        const width = num / den;
        if (width > length) return error.InvalidAperture;
        const a = @as(i64, @intCast(length - width)) * scale + 2 * @as(i64, offset);
        const b = 2 * @as(i64, scale);
        if (a < 0 or @rem(a, b) != 0) return error.InvalidAperture;
        const start = @divExact(a, b);
        if (start > length - width) return error.InvalidAperture;
        return .{ @intCast(start), width };
    }

    fn init(item: *const heif.Item, w: usize, h: usize, apply: bool) !View {
        var v = View{ .w = w, .h = h };
        if (!apply) return v;
        for (item.properties.items) |p| {
            const data = p.payload;
            if (bmff.is(p.kind, "irot")) {
                if (data.len != 1 or data[0] > 3) return error.InvalidRotation;
                for (0..data[0]) |_| {
                    v.mirror(true);
                    std.mem.swap(Vec, &v.right, &v.down);
                    std.mem.swap(usize, &v.w, &v.h);
                }
            } else if (bmff.is(p.kind, "imir")) {
                if (data.len != 1 or data[0] > 1) return error.InvalidMirror;
                v.mirror(data[0] == 1);
            } else if (bmff.is(p.kind, "clap")) {
                var r = bmff.Reader{ .rest = data };
                var fields: [8]u32 = undefined;
                for (&fields) |*f| f.* = try r.int(u32);
                try r.finish();
                const x = try cropAxis(v.w, fields[0], fields[1], @bitCast(fields[4]), fields[5]);
                const y = try cropAxis(v.h, fields[2], fields[3], @bitCast(fields[6]), fields[7]);
                v.origin = v.point(x[0], y[0]);
                v.w = x[1];
                v.h = y[1];
            }
        }
        return v;
    }
};

const Auxiliary = enum { alpha, depth };

fn auxiliary(file: *const heif.Container, id: u32, kind: Auxiliary) !?*const heif.Item {
    var found: ?*const heif.Item = null;
    for (file.items()) |*candidate| {
        const aux = candidate.property("auxC") orelse continue;
        if (aux.payload.len < 5) continue;
        const urn = std.mem.sliceTo(aux.payload[4..], 0);
        const match = switch (kind) {
            .alpha => std.mem.eql(u8, urn, "urn:mpeg:hevc:2015:auxid:1") or std.mem.eql(u8, urn, "urn:mpeg:mpegB:cicp:systems:auxiliary:alpha"),
            .depth => std.mem.eql(u8, urn, "urn:mpeg:hevc:2015:auxid:2") or std.mem.eql(u8, urn, "urn:mpeg:mpegB:cicp:systems:auxiliary:depth"),
        };
        if (!match) continue;
        for (candidate.references.items) |ref| {
            if (bmff.is(ref.kind, "auxl") and std.mem.indexOfScalar(u32, ref.targets, id) != null) {
                if (found != null) return error.AmbiguousAuxiliary;
                found = candidate;
            }
        }
    }
    return found;
}

fn put(dst: []u8, v: u16, wide: bool) void {
    if (wide) std.mem.writeInt(u16, dst[0..2], v, .little) else dst[0] = @intCast(v);
}

pub fn decodeItem(a: Allocator, file: *const heif.Container, id: u32, options: Options) !Image {
    const item = file.item(id) orelse return error.UnknownItem;
    const native = try assemble(a, file, item, options.max_pixels, options.threads);
    defer a.free(native.storage);
    const pic = &native.picture;
    const view = try View.init(item, pic.y.width, pic.y.height, options.apply_transforms);
    const format = options.format;
    const wide = format.wide();
    const converter = try color.Converter.init(pic.*, native.format, native.color, options.upsampling, wide);
    const aux = if (format.alpha()) try auxiliary(file, id, .alpha) else null;
    const alpha = if (aux) |child| try assemble(a, file, child, options.max_pixels, options.threads) else null;
    defer if (alpha) |mask| a.free(mask.storage);
    var alpha_view: View = undefined;
    if (alpha) |mask| {
        const y = mask.picture.y;
        alpha_view = try View.init(aux.?, y.width, y.height, options.apply_transforms);
        if (view.w != alpha_view.w or view.h != alpha_view.h) return error.AlphaSizeMismatch;
    }

    const stride = try std.math.mul(usize, view.w, format.pixelSize());
    const pixels = try a.alloc(u8, try std.math.mul(usize, stride, view.h));
    errdefer a.free(pixels);
    const channel: usize = if (wide) 2 else 1;
    for (0..view.h) |y| {
        var src = view.point(0, y);
        const row = pixels[y * stride ..][0..stride];
        if (view.right[0] == 1) {
            switch (format) {
                inline else => |fmt| converter.writeRow(pic, @intCast(src[0]), @intCast(src[1]), row, fmt),
            }
        } else {
            for (0..view.w) |x| {
                const rgb = converter.rgb(pic, @intCast(src[0]), @intCast(src[1]));
                inline for (0..3) |k| put(row[x * format.pixelSize() + k * channel ..], rgb[k], wide);
                src += view.right;
            }
        }
        // Alpha can have its own orientation, crop and sample depth.
        if (format.alpha()) for (0..view.w) |x| {
            const max: u32 = if (wide) 65535 else 255;
            var opacity = max;
            if (alpha) |mask| {
                const plane = mask.picture.y;
                const pos = alpha_view.point(x, y);
                const sample = plane.row(@intCast(pos[1]))[@intCast(pos[0])];
                const peak = (@as(u32, 1) << @intCast(plane.depth)) - 1;
                opacity = (@as(u32, sample) * max + peak / 2) / peak;
            }
            put(row[x * format.pixelSize() + 3 * channel ..], @intCast(opacity), wide);
        };
    }
    return .{
        .allocator = a,
        .pixels = pixels,
        .width = view.w,
        .height = view.h,
        .stride = stride,
        .format = format,
        .source_color = native.color,
        .icc_profile = if (native.icc) |icc| try a.dupe(u8, icc) else null,
    };
}

pub fn decode(a: Allocator, bytes: []const u8, options: Options) !Image {
    var file = try heif.parse(a, bytes);
    defer file.deinit();
    return decodeItem(a, &file, file.primary_id, options);
}

/// Find the alpha auxiliary linked to a specific master.
pub fn alphaItem(file: *const heif.Container, id: u32) !?*const heif.Item {
    if (file.item(id) == null) return error.UnknownItem;
    return auxiliary(file, id, .alpha);
}

/// Find the depth auxiliary linked to a specific master. No distance units
/// are inferred from the presence of an auxiliary image.
pub fn depthItem(file: *const heif.Container, id: u32) !?*const heif.Item {
    if (file.item(id) == null) return error.UnknownItem;
    return auxiliary(file, id, .depth);
}

pub const PlanarImage = struct {
    allocator: Allocator,
    storage: []u16,
    planes: @import("hevc.zig").Picture,
    source_color: color.Color,
    chroma_format: u32,

    pub fn deinit(self: *PlanarImage) void {
        self.allocator.free(self.storage);
        self.* = undefined;
    }
};

/// Native samples in item coordinates before HEIF display transforms.
pub fn decodePlanes(a: Allocator, file: *const heif.Container, id: u32, max_pixels: u64) !PlanarImage {
    return decodePlanesWithOptions(a, file, id, .{ .max_pixels = max_pixels });
}

pub const PlaneDecodeOptions = struct {
    max_pixels: u64 = 256_000_000,
    threads: u8 = 0,
};

pub fn decodePlanesWithOptions(a: Allocator, file: *const heif.Container, id: u32, options: PlaneDecodeOptions) !PlanarImage {
    const item = file.item(id) orelse return error.UnknownItem;
    const native = try assemble(a, file, item, options.max_pixels, options.threads);
    return .{ .allocator = a, .storage = native.storage, .planes = native.picture, .source_color = native.color, .chroma_format = native.format };
}
