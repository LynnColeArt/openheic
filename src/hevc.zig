//! HEVC framing, single-layer intra decoding and pre-filter reconstruction.
pub const intra = @import("hevc/intra.zig");
const std = @import("std");
const Reader = @import("bmff.zig").Reader;
const Bits = @import("hevc/bits.zig");
pub const cabac = @import("hevc/cabac.zig");
const slice = @import("hevc/slice.zig");
pub const IntraSlice = slice.IntraSlice;
const sets = @import("hevc/sets.zig");
pub const Vps = sets.Vps;
pub const Sps = sets.Sps;
pub const Pps = sets.Pps;
pub const Profile = sets.Profile;

pub const Kind = enum(u6) { vps = 32, sps = 33, pps = 34, aud = 35, prefix_sei = 39, suffix_sei = 40, _ };

pub const Nal = struct {
    kind: Kind,
    layer_id: u6,
    temporal_id: u3,
    payload: []const u8,

    pub fn parse(bytes: []const u8) !Nal {
        if (bytes.len < 2) return error.Truncated;
        const header = std.mem.readInt(u16, bytes[0..2], .big);
        if (header & 0x8000 != 0 or header & 7 == 0) return error.InvalidHeader;
        return .{
            .kind = @enumFromInt((header >> 9) & 63),
            .layer_id = @truncate(header >> 3),
            .temporal_id = @intCast((header & 7) - 1),
            .payload = bytes[2..],
        };
    }

    fn bits(n: Nal, kind: Kind) !Bits {
        if (n.kind != kind) return error.WrongNalType;
        if (n.layer_id != 0) return error.UnsupportedLayer;
        if ((kind == .vps or kind == .sps) and n.temporal_id != 0) return error.InvalidHeader;
        return .{ .bytes = n.payload };
    }

    pub fn vps(n: Nal) !Vps {
        return sets.vps(try n.bits(.vps));
    }

    pub fn sps(n: Nal) !Sps {
        return sets.sps(try n.bits(.sps));
    }

    pub fn pps(n: Nal) !Pps {
        return sets.pps(try n.bits(.pps));
    }

    /// The common prefix of a coded slice, before PPS-dependent syntax.
    pub fn slicePrefix(n: Nal) !slice.Prefix {
        var b = try n.bits(n.kind);
        return slice.prefix(&b, @intFromEnum(n.kind));
    }

    pub fn intraSlice(n: Nal, s: *const Sps, p: *const Pps) !IntraSlice {
        return slice.parse(try n.bits(n.kind), @intFromEnum(n.kind), s, p);
    }
};

pub const Config = struct {
    length_size: u8,
    profile_idc: u5,
    level_idc: u8,
    chroma_format: u2,
    luma_depth: u8,
    chroma_depth: u8,
    arrays: []const u8,
    count: u8,

    /// Check record framing and NAL headers. Parameter sets are read on demand.
    pub fn parse(bytes: []const u8) !Config {
        if (bytes.len < 23) return error.Truncated;
        if (bytes[0] != 1) return error.UnsupportedVersion;
        const size = (bytes[21] & 3) + 1;
        if (size == 3) return error.InvalidLengthSize;
        const c = Config{
            .length_size = size,
            .profile_idc = @truncate(bytes[1]),
            .level_idc = bytes[12],
            .chroma_format = @truncate(bytes[16]),
            .luma_depth = 8 + (bytes[17] & 7),
            .chroma_depth = 8 + (bytes[18] & 7),
            .arrays = bytes[23..],
            .count = bytes[22],
        };
        var it = c.units();
        while (try it.next()) |_| {}
        return c;
    }

    pub fn units(c: Config) Arrays {
        return .{ .r = .{ .rest = c.arrays }, .remaining = c.count };
    }

    pub fn samples(c: Config, extents: []const []const u8) Samples {
        return .{ .extents = extents, .length_size = c.length_size };
    }
};

pub const Arrays = struct {
    r: Reader,
    remaining: u8,
    count: u16 = 0,
    kind: Kind = undefined,
    complete: bool = false,

    pub fn next(it: *Arrays) !?Nal {
        while (it.count == 0) {
            if (it.remaining == 0) {
                try it.r.finish();
                return null;
            }
            it.remaining -= 1;
            const header = try it.r.int(u8);
            if (header & 64 != 0) return error.InvalidArray;
            it.complete = header & 128 != 0;
            it.kind = @enumFromInt(header & 63);
            it.count = try it.r.int(u16);
        }
        it.count -= 1;
        const length = try it.r.int(u16);
        const n = try Nal.parse(try it.r.take(length));
        if (n.kind != it.kind) return error.InvalidArray;
        return n;
    }
};

pub const Samples = struct {
    extents: []const []const u8,
    length_size: u8,
    rest: []const u8 = &.{},

    fn available(it: *Samples) bool {
        while (it.rest.len == 0 and it.extents.len != 0) {
            it.rest = it.extents[0];
            it.extents = it.extents[1..];
        }
        return it.rest.len != 0;
    }

    pub fn peekLength(self: Samples) !usize {
        var it = self;
        return it.readLength();
    }

    fn readLength(it: *Samples) !usize {
        if (it.length_size != 1 and it.length_size != 2 and it.length_size != 4) return error.InvalidLengthSize;
        var len: usize = 0;
        for (0..it.length_size) |_| {
            if (!it.available()) return error.Truncated;
            len = (len << 8) | it.rest[0];
            it.rest = it.rest[1..];
        }
        return len;
    }

    /// Only fragmented NAL units use scratch. Retry with a larger buffer on ScratchTooSmall.
    pub fn next(self: *Samples, scratch: []u8) !?Nal {
        var it = self.*;
        if (!it.available()) return null;
        const len = try it.readLength();
        if (!it.available()) return error.Truncated;
        var bytes: []const u8 = undefined;
        if (len <= it.rest.len) {
            bytes = it.rest[0..len];
            it.rest = it.rest[len..];
        } else {
            var used: usize = 0;
            while (used < len) {
                if (!it.available()) return error.Truncated;
                const n = @min(len - used, it.rest.len);
                if (len <= scratch.len) @memcpy(scratch[used..][0..n], it.rest[0..n]);
                used += n;
                it.rest = it.rest[n..];
            }
            if (len > scratch.len) return error.ScratchTooSmall;
            bytes = scratch[0..len];
        }
        const unit = try Nal.parse(bytes);
        self.* = it;
        return unit;
    }
};

pub const AnnexB = struct {
    rest: []const u8,

    pub fn next(it: *AnnexB) !?Nal {
        return try Nal.parse(try it.nextBytes() orelse return null);
    }

    /// A complete NAL including its two-byte header, without start codes.
    pub fn nextBytes(it: *AnnexB) !?[]const u8 {
        if (it.rest.len == 0) return null;
        const marker = "\x00\x00\x01";
        const start = std.mem.indexOf(u8, it.rest, marker) orelse return error.MissingStartCode;
        for (it.rest[0..start]) |v| if (v != 0) return error.MissingStartCode;
        const tail = it.rest[start + 3 ..];
        const end = std.mem.indexOf(u8, tail, marker) orelse tail.len;
        const n = std.mem.trimEnd(u8, tail[0..end], "\x00");
        it.rest = tail[end..];
        return n;
    }
};

const reconstruction = @import("hevc/reconstruct.zig");
pub const reconstruct = reconstruction.reconstruct;
pub const decode = reconstruction.decode;
pub const sampleCount = reconstruction.sampleCount;
pub const Frame = reconstruction.Frame;
pub const Plane = reconstruction.Plane;
pub const Picture = reconstruction.Picture;

pub const EncodeOptions = @import("hevc/encode.zig").Options;
pub const CpuAffinity = @import("hevc/affinity.zig").CpuAffinity;
pub const Search = @import("hevc/encode.zig").Search;
pub const Compression = @import("hevc/encode.zig").Compression;
pub const encodeIntra = @import("hevc/encode.zig").encodeIntra;
pub const encodeLossless = @import("hevc/encode.zig").encodeLossless;
