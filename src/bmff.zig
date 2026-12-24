const std = @import("std");
const readInt = std.mem.readInt;
pub const ParseError = error{ Truncated, InvalidBoxSize, InvalidFileType, MissingFileType };

pub const Box = struct {
    kind: [4]u8,
    payload: []const u8,

    /// Advance only after checking the complete extent against the enclosing slice.
    pub fn next(input: *[]const u8) ParseError!?Box {
        const bytes = input.*;
        if (bytes.len == 0) return null;
        if (bytes.len < 8) return error.Truncated;
        const size = readInt(u32, bytes[0..4], .big);
        const header: usize = if (size == 1) 16 else 8;
        if (bytes.len < header) return error.Truncated;
        const extent: u64 = switch (size) {
            0 => bytes.len,
            1 => readInt(u64, bytes[8..16], .big),
            else => size,
        };
        if (extent < header) return error.InvalidBoxSize;
        if (extent > bytes.len) return error.Truncated;
        const end: usize = @intCast(extent);
        input.* = bytes[end..];
        return .{ .kind = bytes[4..8].*, .payload = bytes[header..end] };
    }
};

pub const Reader = struct {
    rest: []const u8,

    pub fn take(r: *Reader, n: usize) ![]const u8 {
        if (n > r.rest.len) return error.Truncated;
        const bytes = r.rest[0..n];
        r.rest = r.rest[n..];
        return bytes;
    }

    pub fn int(r: *Reader, comptime T: type) !T {
        const n = @sizeOf(T);
        return readInt(T, (try r.take(n))[0..n], .big);
    }

    pub fn id(r: *Reader, wide: bool) !u32 {
        return if (wide) try r.int(u32) else try r.int(u16);
    }

    pub fn field(r: *Reader, width: u8) !u64 {
        return switch (width) {
            0 => 0,
            4 => try r.int(u32),
            8 => try r.int(u64),
            else => error.InvalidFieldWidth,
        };
    }

    pub fn full(r: *Reader, max_version: u8) !struct { version: u8, flags: u24 } {
        const version = try r.int(u8);
        if (version > max_version) return error.UnsupportedVersion;
        const flags = try r.take(3);
        return .{ .version = version, .flags = readInt(u24, flags[0..3], .big) };
    }

    pub fn finish(r: Reader) !void {
        if (r.rest.len != 0) return error.TrailingData;
    }
};

pub fn is(kind: [4]u8, expected: *const [4]u8) bool {
    return std.mem.eql(u8, &kind, expected);
}

/// Collect singleton children in one pass, independent of their physical order.
pub fn collect(comptime T: type, bytes: []const u8) !T {
    var result: T = .{};
    var rest = bytes;
    while (try Box.next(&rest)) |box| {
        inline for (std.meta.fields(T)) |field| {
            if (is(box.kind, field.name[0..4])) {
                const slot = &@field(result, field.name);
                if (slot.* != null) return error.DuplicateBox;
                slot.* = .{ .rest = box.payload };
            }
        }
    }
    return result;
}

pub const FileType = struct {
    major: [4]u8,
    minor_version: u32,
    compatible: []const [4]u8,

    pub fn hasBrand(self: FileType, brand: *const [4]u8) bool {
        if (std.mem.eql(u8, &self.major, brand)) return true;
        for (self.compatible) |*item| {
            if (std.mem.eql(u8, item, brand)) return true;
        }
        return false;
    }
};

/// Read the first top-level ftyp box. Compatible brands borrow the input.
pub fn fileType(bytes: []const u8) ParseError!FileType {
    var remaining = bytes;
    while (try Box.next(&remaining)) |box| {
        if (!std.mem.eql(u8, &box.kind, "ftyp")) continue;
        return parseFileType(box.payload);
    }
    return error.MissingFileType;
}

pub fn parseFileType(data: []const u8) ParseError!FileType {
    if (data.len < 8 or data.len % 4 != 0) return error.InvalidFileType;
    return .{
        .major = data[0..4].*,
        .minor_version = readInt(u32, data[4..8], .big),
        .compatible = std.mem.bytesAsSlice([4]u8, data[8..]),
    };
}
