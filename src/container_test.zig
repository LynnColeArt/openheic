const std = @import("std");
const t = std.testing;
const heif = @import("root.zig");

fn be(comptime T: type, value: T) [@sizeOf(T)]u8 {
    var out: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &out, value, .big);
    return out;
}

fn box(comptime kind: *const [4]u8, comptime data: []const u8) [8 + data.len]u8 {
    return be(u32, 8 + data.len) ++ kind.* ++ data[0..data.len].*;
}

const zero = be(u32, 0);
const v1 = be(u32, 1 << 24);
const v2 = be(u32, 2 << 24);
const ft = box("ftyp", &("mif1".* ++ zero ++ "heic".*));
const handler = box("hdlr", &(zero ++ zero ++ "pict".* ++ zero ** 3 ++ .{0}));
const one = be(u16, 1);
const two = be(u16, 2);
const none = be(u16, 0);
const info = box("iinf", &(zero ++ two ++
    box("infe", &(v2 ++ one ++ none ++ "grid".* ++ .{0})) ++
    box("infe", &(be(u32, (2 << 24) + 1) ++ two ++ none ++ "hvc1tile\x00".*))));
const pitm = box("pitm", &(zero ++ one));
const refs = box("iref", &(zero ++ box("dimg", &(one ++ two ++ two ++ two))));
const props = box("iprp", &(box("ipco", &(box("ispe", &(zero ++ be(u32, 64) ++ be(u32, 32))) ++ box("hvcC", "config"))) ++
    box("ipma", &(zero ++ be(u32, 1) ++ two ++ .{ 2, 1, 0x82 }))));
const idat = box("idat", "\x00\x00\x00\x01\x00\x80\x00\x20abcd");
const locations = box("iloc", &(v1 ++ .{ 0x44, 0 } ++ two ++
    one ++ one ++ none ++ two ++ zero ++ be(u32, 3) ++ be(u32, 3) ++ be(u32, 5) ++
    two ++ one ++ none ++ one ++ be(u32, 8) ++ be(u32, 4)));
const sample = ft ++ box("meta", &(zero ++ handler ++ pitm ++ locations ++ props ++ refs ++ info ++ idat));

test "grid descriptor spans extents and references a shared hidden tile" {
    var f = try heif.parse(t.allocator, &sample);
    defer f.deinit();
    try t.expectEqual(2, f.items().len);
    const g = f.primary().grid.?;
    try t.expectEqual(128, g.output.width);
    try t.expectEqual(32, g.output.height);
    try t.expectEqual(1, g.rows);
    try t.expectEqual(2, g.columns);
    try t.expectEqualSlices(u32, &.{ 2, 2 }, g.tiles);
    const tile = f.item(g.tiles[0]).?;
    try t.expect(tile.hidden);
    try t.expectEqualStrings("tile", tile.name);
    try t.expectEqual(64, tile.dimensions.?.width);
    try t.expect(tile.property("hvcC").?.essential);
    try t.expectEqualStrings("config", tile.property("hvcC").?.payload);
    try t.expectEqualStrings("abcd", tile.extents[0]);
    try t.expect(tile.extents[0].ptr == sample[sample.len - 4 ..].ptr);
}

const big = be(u32, 70000);
const wide_info = box("iinf", &(v1 ++ be(u32, 1) ++
    box("infe", &(be(u32, 3 << 24) ++ big ++ none ++ "hvc1\x00".*))));
const wide_props = box("iprp", &(box("ipco", &box("test", "raw")) ++
    box("ipma", &(be(u32, (1 << 24) + 1) ++ be(u32, 1) ++ big ++ .{ 1, 0x80, 1 }))));
const wide_loc = box("iloc", &(v2 ++ .{ 0x88, 0x80 } ++ be(u32, 1) ++ big ++ none ++ none ++
    be(u64, ft.len) ++ one ++ be(u64, 8) ++ be(u64, 4)));
const wide = ft ++ box("mdat", "abcd") ++ box("meta", &(zero ++ handler ++
    box("pitm", &(v1 ++ big)) ++ wide_info ++ wide_props ++ wide_loc));

test "32-bit IDs, 64-bit file offsets, wide essential associations" {
    var f = try heif.parse(t.allocator, &wide);
    defer f.deinit();
    try t.expectEqual(70000, f.primary_id);
    try t.expectEqualStrings("abcd", f.primary().extents[0]);
    try t.expect(f.primary().property("test").?.essential);
}

fn checkAllocation(a: std.mem.Allocator) !void {
    var f = try heif.parse(a, &sample);
    defer f.deinit();
}

test "release the index on allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, checkAllocation, .{});
}

test "reject every incomplete prefix" {
    for (0..sample.len) |i| {
        if (heif.parse(t.allocator, sample[0..i])) |result| {
            var f = result;
            defer f.deinit();
            return error.UnexpectedSuccess;
        } else |_| {}
    }
}

test "malformed associations, references, grids and extents" {
    inline for (.{
        .{ "ipma", 16, 0x83, error.InvalidPropertyIndex },
        .{ "dimg", 11, 3, error.InvalidReference },
        .{ "idat", 7, 2, error.InvalidGrid },
        .{ "iloc", 51, 5, error.InvalidExtent },
        .{ "pitm", 9, 3, error.UnknownItem },
        .{ "infe", 4, 4, error.UnsupportedVersion },
    }) |case| {
        var bad = sample;
        const pos = std.mem.indexOf(u8, &bad, case[0]).?;
        bad[pos + case[1]] = case[2];
        try t.expectError(case[3], heif.parse(t.allocator, &bad));
    }
}

test "base plus offset cannot wrap" {
    var bad = wide;
    const pos = std.mem.indexOf(u8, &bad, "iloc").?;
    @memset(bad[pos + 32 ..][0..8], 0xff);
    try t.expectError(error.InvalidExtent, heif.parse(t.allocator, &bad));
}

test "version zero file-relative location with a base offset" {
    const entry = comptime box("iinf", &(zero ++ one ++ box("infe", &(v2 ++ one ++ none ++ "hvc1\x00".*))));
    const loc = comptime box("iloc", &(zero ++ .{ 0x44, 0x40 } ++ one ++ one ++ none ++
        be(u32, ft.len) ++ one ++ be(u32, 8) ++ be(u32, 4)));
    const file = ft ++ box("mdat", "test") ++ box("meta", &(zero ++ handler ++ pitm ++ entry ++ loc));
    var f = try heif.parse(t.allocator, &file);
    defer f.deinit();
    try t.expectEqualStrings("test", f.primary().extents[0]);
}

test "reject ambiguous metadata and unrelated handlers" {
    try t.expectError(error.DuplicateBox, heif.parse(t.allocator, &(ft ++ sample)));
    const duplicate = ft ++ box("meta", &(zero ++ handler ++ pitm ++ pitm));
    try t.expectError(error.DuplicateBox, heif.parse(t.allocator, &duplicate));
    var other = sample;
    const pos = std.mem.indexOf(u8, &other, "pict").?;
    @memcpy(other[pos..][0..4], "vide");
    try t.expectError(error.UnsupportedHandler, heif.parse(t.allocator, &other));
}
