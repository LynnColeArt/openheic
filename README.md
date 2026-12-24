# openheic

A native Zig library for HEIC still images, starting with the HEIF container.
The current API reads file type declarations without allocating memory or linking libc.
Image decoding and encoding are planned.

## Inspect a file

With the `openheic` module imported into your build, pass the file bytes to
`fileType`. The compatible brand list borrows the input buffer.

```zig
const openheic = @import("openheic");

pub fn declaresHeic(bytes: []const u8) !bool {
    const ft = try openheic.fileType(bytes);
    return ft.hasBrand("heic") or ft.hasBrand("heix");
}
```

The parser stops after the first top-level `ftyp` box. A brand declaration alone
cannot establish that the primary image is present or decodable.

## Development

Run `zig build test` with Zig 0.16.0. There are no external dependencies.

The next milestone is to locate the primary image and resolve its properties
and byte ranges. For a grid, that means resolving each referenced tile.
The longer-term goal is to decode HEVC still images in Zig and verify the
result against independent decoders.
