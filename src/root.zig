const std = @import("std");
const readInt = std.mem.readInt;

pub const ParseError = error{ Truncated, InvalidBoxSize, InvalidFileType, MissingFileType };

const Box = struct {
    kind: [4]u8,
    payload: []const u8,

    /// Advance only after checking the complete extent against the enclosing slice.
    fn next(input: *[]const u8) ParseError!?Box {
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
        const data = box.payload;
        if (data.len < 8 or data.len % 4 != 0) return error.InvalidFileType;
        return .{
            .major = data[0..4].*,
            .minor_version = readInt(u32, data[4..8], .big),
            .compatible = std.mem.bytesAsSlice([4]u8, data[8..]),
        };
    }
    return error.MissingFileType;
}

const testing = std.testing;
const sample = "\x00\x00\x00\x18ftypmif1\x00\x00\x00\x01heicmiaf";

test "skip unrelated boxes and stop at the end of ftyp" {
    const ft = try fileType("\x00\x00\x00\x08free" ++ sample ++ "x");
    try testing.expectEqual(1, ft.minor_version);
    try testing.expect(ft.hasBrand("mif1"));
    try testing.expect(ft.hasBrand("heic"));
    try testing.expect(ft.hasBrand("miaf"));
    try testing.expect(!ft.hasBrand("avif"));
}

test "extended and through-EOF extents" {
    const payload = "heix\x00\x00\x00\x00";
    const extended = try fileType("\x00\x00\x00\x01ftyp" ++ "\x00" ** 7 ++ "\x18" ++ payload);
    try testing.expect(extended.hasBrand("heix"));
    const eof = try fileType("\x00\x00\x00\x00ftyp" ++ payload);
    try testing.expectEqual(0, eof.compatible.len);
}

test "every incomplete nonempty prefix is truncated" {
    for (1..sample.len) |i| try testing.expectError(error.Truncated, fileType(sample[0..i]));
}

test "reject malformed sizes and brand lists" {
    try testing.expectError(error.MissingFileType, fileType("\x00\x00\x00\x08free"));
    try testing.expectError(error.InvalidBoxSize, fileType("\x00\x00\x00\x07ftyp"));
    try testing.expectError(error.Truncated, fileType("\x00\x00\x00\x01ftyp" ++ "\xff" ** 8));
    try testing.expectError(error.InvalidFileType, fileType("\x00\x00\x00\x00ftypheic"));
    try testing.expectError(error.InvalidFileType, fileType("\x00\x00\x00\x00ftypheic12345"));
}
