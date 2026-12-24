const pixels = @import("pixels.zig");
pub const encodePixels = pixels.encodePixels;
pub const Pixels = pixels.Pixels;
pub const Chroma = pixels.Chroma;
pub const PixelEncodeOptions = pixels.Options;
const writer = @import("writer.zig");
pub const encode = writer.encode;
pub const muxHevc = writer.muxHevc;
pub const EncodeOptions = writer.Options;
pub const MuxOptions = writer.MuxOptions;
pub const DepthImage = writer.DepthImage;
pub const TileSize = writer.TileSize;
pub const depth = @import("depth.zig");
pub const hevc = @import("hevc.zig");
pub const CpuAffinity = hevc.CpuAffinity;
pub const Search = hevc.Search;
pub const Compression = hevc.Compression;
const std = @import("std");
const bmff = @import("bmff.zig");
pub const ParseError = bmff.ParseError;
pub const FileType = bmff.FileType;
pub const fileType = bmff.fileType;
const heif = @import("heif.zig");
pub const parse = heif.parse;
pub const Container = heif.Container;
pub const Item = heif.Item;
pub const Grid = heif.Grid;
pub const Dimensions = heif.Dimensions;
pub const Property = heif.Property;
pub const Reference = heif.Reference;

const image = @import("image.zig");
pub const Image = image.Image;
pub const DecodeOptions = image.Options;
pub const PixelFormat = @import("color.zig").Format;
pub const Color = @import("color.zig").Color;
pub const Upsampling = @import("color.zig").Upsampling;
pub const decode = image.decode;
pub const decodeItem = image.decodeItem;
pub const depthItem = image.depthItem;
pub const alphaItem = image.alphaItem;
pub const decodePlanes = image.decodePlanes;
pub const decodePlanesWithOptions = image.decodePlanesWithOptions;
pub const PlaneDecodeOptions = image.PlaneDecodeOptions;
pub const PlanarImage = image.PlanarImage;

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

test {
    _ = @import("container_test.zig");
    _ = @import("hevc_test.zig");
    _ = @import("encode_test.zig");
    _ = @import("writer_test.zig");
    _ = @import("pixels_test.zig");
    _ = @import("image_test.zig");
    _ = @import("depth_test.zig");
}
