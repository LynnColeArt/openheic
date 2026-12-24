# openheic

A native Zig library for HEIC still images. Decode a primary image to packed
RGB or RGBA, write lossless or lossy HEIC with grids, alpha and depth,
or inspect the HEIF container without decoding pixels. Use Zig 0.16.0
and import the `openheic` module. The library needs no libc or external dependencies.

## Decode an image

```zig
const std = @import("std");
const heic = @import("openheic");

pub fn preview(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var image = try heic.decode(allocator, bytes, .{ .format = .rgba8 });
    defer image.deinit();

    std.debug.print("{d}×{d}, first pixel {any}\n", .{
        image.width, image.height, image.row(0)[0..4],
    });
}
```

`Image` owns its tightly packed pixels and optional ICC profile. The input
can be released immediately after decoding. For an already parsed file,
use `heic.decodeItem(allocator, &file, id, options)`.

- `format` defaults to `.rgb8`. Other formats are `.rgba8`, `.rgb16le` and
  `.rgba16le`. RGBA uses the linked alpha image at matching display size,
  or opaque alpha if absent. Stride is in bytes.
- `upsampling` defaults to `.bilinear` using the HEVC chroma location.
  Interpolation crosses tile boundaries after grid assembly and clipping.
  Choose `.nearest` for sample replication.
- `apply_transforms` defaults to true. Integer-aligned clean apertures,
  rotations and mirrors are applied in property order.
- `threads` limits grid decoding threads including the caller. The default
  `0` selects automatically, `1` forces serial decoding and larger values
  request up to eight threads. Standalone HEVC items always decode serially.
- `max_pixels` defaults to 256,000,000 per coded picture and assembled grid.
  Use a bounded allocator for a total memory budget.

### Grid decoding

The caller decodes the first tile to establish the canvas layout. With at
least two tiles left, workers take the next available tile and write to
disjoint regions of the native planes. Color conversion and display
transforms run after assembly. The same thread limit applies to alpha.
Automatic mode keeps grids below 65,536 output pixels serial.

Only the caller uses your allocator. The pool reserves at most 32 MiB
of temporary tile storage in addition to the canvas and worker stacks.
If memory or threads are scarce, the decoder reduces parallelism or
continues serially. A failed tile is retried in grid order after the
workers join, preserving the first error and allowing tiles that need
more scratch space. Single-threaded builds use the serial path.

`decodePlanes` uses automatic scheduling. To set a limit for native
samples, including auxiliary depth grids, use the options variant.

```zig
var planes = try heic.decodePlanesWithOptions(allocator, &file, item.id, .{
    .threads = 4,
    .max_pixels = 16_000_000,
});
defer planes.deinit();
```

The decoder supports standalone `hvc1` items and one level of uniform
`hvc1` tiles without tile-level display transforms. Each coded picture must
meet the single-slice intra restrictions below. Color conversion uses
`nclx` with HEVC VUI fallback, including full and limited range, BT.601
(the unspecified matrix fallback), BT.709 and BT.2020 non-constant luminance.
RGB retains the source transfer curve and primaries. Use `source_color` and
`icc_profile` for downstream color management or HDR tone mapping.

## Encode packed RGB or RGBA

`heic.encodePixels` borrows a `heic.Pixels` view and returns a complete
HEIC file. Free the result with `allocator.free(bytes)`. The defaults
preserve every 8-bit RGB or RGBA channel, including hidden color at zero
opacity. Supply straight RGBA. Alpha is stored as a full-resolution
monochrome auxiliary image.

```zig
pub fn writeRgba(
    allocator: std.mem.Allocator,
    pixels: []const u8,
    width: usize,
    height: usize,
    stride: usize,
) ![]u8 {
    return heic.encodePixels(allocator, .{
        .pixels = pixels,
        .width = width,
        .height = height,
        .stride = stride,
        .format = .rgba8,
    }, .{});
}
```

The default format is `.rgb8`. Omit `.stride` for tightly packed rows or
supply the distance in bytes between row starts. For `.rgb16le` and
`.rgba16le`, channels span 0–65535 and are rounded to 12 bits by default.
Set `.bit_depth` to 8, 10 or 12 to override the stored precision.

Choose `.chroma` in the last argument to control conversion.

| Mode | Stored components | Default sampling |
| --- | --- | --- |
| `.rgb` (default) | Identity matrix, G/B/R plane order | Full resolution |
| `.yuv444` | YCbCr | Full resolution |
| `.yuv422` | YCbCr | Half-width chroma, aligned with even columns |
| `.yuv420` | YCbCr | One centered chroma sample per 2×2 block |

For example, pass `.{ .chroma = .yuv420, .bit_depth = 10 }` for 10-bit
4:2:0. The default HEVC coding step preserves the resulting planes exactly.
YCbCr rounding, subsampling and reducing bit depth can change RGB values.

The default color tags describe sRGB with full range. YCbCr uses the
BT.709 matrix by default. An explicit `.color` replaces these defaults.
Use matrix 0 for RGB, or a supported YCbCr matrix such as 6 (BT.601),
1 (BT.709) or 9 (BT.2020 non-constant luminance). Primaries, transfer
and ICC profile describe the source. The encoder does no gamut or
transfer conversion.

Centered chroma averages adjacent pixels. Co-sited chroma uses a
1:2:1 filter. For 4:2:0, `.color.chroma_location` selects HEVC locations
0–5. Filtering precedes quantization and tiling. At odd image edges,
the writer repeats the last row or column as needed and clips the grid
to the requested size, even for a single tile.

`heic.PixelEncodeOptions` also accepts `.tile_size`, `.icc_profile` and
`.depth` as described below. The conversion allocates a full planar
image, including alpha when present.

## Choose compression quality

`encodePixels`, `encode` and `hevc.encodeIntra` accept the same
`.compression` setting. It defaults to `.lossless`. Only the primary
image is quantized. Alpha and depth always use lossless HEVC at their
stored bit depths.

```zig
pub fn writePhoto(allocator: std.mem.Allocator, input: heic.Pixels) ![]u8 {
    return heic.encodePixels(allocator, input, .{
        .chroma = .yuv420,
        .compression = .{ .quality = 75 },
        .search = .full,
        .tile_size = .{ .width = 512, .height = 512 },
    });
}
```

| Compression | Behavior |
| --- | --- |
| `.lossless` | Bypass transforms and quantization. |
| `.{ .quality = 75 }` | Quality 0–100. Higher values preserve more detail. |
| `.{ .qp = 26 }` | Set the HEVC luma quantization parameter directly, from 0 to 51. Higher values mean coarser quantization. |

Quality maps to the nearest integer QP using
`round((100 - quality) * 51 / 100)`. Quality 75 selects QP 13 and
quality 50 selects QP 26. Even quality 100 (QP 0) uses quantization.
Use `.lossless` for exact stored samples. These are constant-QP settings.
File size and visual quality depend on the image.

For lossy color pictures, `.chroma_qp_offset` shifts both chroma QPs by
−12 to +12 before HEVC chroma mapping and clipping. The default is zero.
A negative offset keeps more color detail. For example, pass
`.{ .compression = .{ .qp = 28 }, .chroma_qp_offset = -2 }` to
`heic.encode` for a planar YCbCr picture. For identity RGB the offset
affects the blue and red planes.

For 12-bit pictures, quality mode limits effective component QPs to 49.
Some FFmpeg builds decode QP 50 and 51 incorrectly at this depth.
Explicit QP mode keeps the requested luma QP. In stress tests, FFmpeg
6.1.1 also differed on a few samples at 12-bit QP 49 with CPU
optimizations enabled. Its scalar path, an upstream FFmpeg build and
libde265 agreed with openheic on those pictures.

### Choose an intra search

The packed, planar and Annex B encoders accept `.search` independently of
`.compression`. The setting applies to each picture, including alpha and
depth. Auxiliary samples remain lossless.

- `.fast` (default) uses 8×8 coding units, ranks DC, horizontal and vertical
  prediction by absolute residuals, derives chroma from luma and uses
  4×4 transforms.
- `.full` recursively compares 32×32, 16×16 and 8×8 coding units.
  Partial units split at the coded picture boundary. For each complete
  unit, full search considers all 35 luma directions paired with all five
  chroma choices (175 combinations), or 35 directions for monochrome.
  Each pair gets its own recursive transform search down to 4×4. The
  combined cost of Y, Cb and Cr determines both the modes and the tree.
  This lets chroma detail change the luma direction through derived
  chroma prediction, even when the luma samples are constant.
  Subsampled chroma stops splitting at 4×4, with paired blocks for 4:2:2.

Full search minimizes `D + λR`. Distortion sums squared reconstruction
errors before deblocking, with equal weight per visible sample at each
plane’s native resolution. Rate is estimated from CABAC interval changes
with a private copy of the current context models. The estimate excludes
byte alignment and emulation prevention. The encoder evaluates the four
children in coding order, so later children can predict from earlier
reconstructions. While choosing children, the search assumes both parent
chroma flags are set when their values are still unknown. If either plane
has no coded coefficients, it recalculates the subtree rate with the
actual flags before comparing the split and unsplit costs. The search
can stop a trial early when its accumulated cost cannot beat the best
alternative and the relevant flags are final. Only the winning partition
reaches the output stream.

Within a coding-tree unit, full search reuses coefficients, reconstructed
samples and distortion when the component, position, size, direction and
entire prediction perimeter match. Each trial still computes its own
CABAC rate. The cache uses about 280 KiB for color or 26 KiB for
monochrome per search thread, independent of image dimensions.

A shared 2 KiB table maps the CABAC probability state, bin polarity
and range class to an exact interval update. The low range bits still
participate in every MPS subtraction. Coefficient coding uses shared
scan offsets and significance context indices. The arithmetic writer
groups each Rice remainder into one bypass operation, and rate trials
count the same bins without emitting bytes.

The mode search covers every legal pair for the encoder’s 2N×2N
prediction units. Tree decisions are local. Each child commits its best
partition before the next child is evaluated, so this does not enumerate
every combination of sibling trees.

For lossy pictures, `λ = 0.57 × 2^((QP − 12)/3 + 2 × (bit_depth − 8))`.
Lossless candidates have zero distortion, so only rate matters.
Full search costs substantially more CPU time. It can trade a small
increase in distortion for fewer bits at a fixed QP.

### Set the thread count

`encodePixels`, `encode` and `hevc.encodeIntra` accept `.threads` for full
search, including alpha and depth. For example, `.{ .search = .full,
.threads = 4 }` uses the caller and up to three background workers.
The default fast search stays serial.

- `.threads = 0` (default) uses up to seven available CPUs. Pictures or
  tiles with fewer than 1,024 coded luma samples run serially.
- `.threads = 1` disables background workers. This is useful when an
  application already processes multiple images concurrently.
- Larger values set a limit including the caller, capped at 35 luma
  directions. Single-threaded builds always run serially. If the OS
  cannot start a worker, encoding continues with the threads available.

### Optional CPU placement

By default, `.affinity = null` leaves CPU placement to the OS. The
`.fast` search ignores affinity. For two competing full-search encoders
with the same allowed CPUs, give each a different partition index.

```zig
const options = heic.PixelEncodeOptions{
    .search = .full,
    .affinity = .{
        .placement = .cores_first,
        .partitions = 2,
        .partition = 0, // Use 1 for the other encoder.
    },
};
const bytes = try heic.encodePixels(allocator, input, options);
defer allocator.free(bytes);
```

The same `heic.CpuAffinity` option works with `encode` and
`hevc.encodeIntra`. It covers the caller and helpers during full search
for each tile, including alpha and depth. OpenHEIC restores the caller's
mask or affinity tag after each search, including error exits.

#### Linux and Windows

- `.cores_first` (the default inside `.affinity = .{}`) pins each participant
  to a distinct logical CPU. Automatic sizing uses up to one thread per
  physical core. An explicit higher limit can use SMT siblings after
  every selected core has a thread.
- `.shared` lets the OS schedule the caller and helpers anywhere in the
  selected set. For example, `.affinity = .{ .placement = .shared,
  .cpus = &.{ 2, 4, 6 } }` restricts search to those logical CPUs. Both
  modes cap threads at the number of selected logical CPUs.
- `.cpus` defaults to the caller's allowed CPUs. An explicit list is a
  set, with no duplicates, and must be a nonempty subset of that mask.
  Linux supports IDs 0–1023. Windows uses group-zero processor numbers
  that fit in a native affinity mask.
- `.partitions` defaults to 1. Cores are ordered by their first allowed
  CPU and assigned round-robin to zero-based partitions. All selected
  siblings of a core stay together. Use identical CPU sets and partition
  counts across jobs. The application assigns the indices and there is
  no global reservation of cores.

For core-first placement and partitioning, Linux reads sysfs
`topology/thread_siblings_list` and Windows queries
[processor core records](https://learn.microsoft.com/en-us/windows/win32/api/sysinfoapi/nf-sysinfoapi-getlogicalprocessorinformationex).
Shared placement with a single partition skips core discovery.
Windows placement requires one active processor group because
[GetThreadGroupAffinity](https://learn.microsoft.com/en-us/windows/win32/api/processtopologyapi/nf-processtopologyapi-getthreadgroupaffinity)
can only snapshot the caller's primary group. On multi-group machines,
leave `.affinity` unset.

#### macOS

Leave `.cpus` null. Explicit CPU IDs return `UnsupportedAffinity`.
Partitions divide the worker budget using `hw.physicalcpu` and
`hw.logicalcpu`. Automatic sizing uses physical cores for `.cores_first`
and logical CPUs for `.shared`. Each partition's logical count caps
explicit thread requests. macOS chooses the actual CPUs, so competing
encoders may run on overlapping cores.

Where supported, OpenHEIC requests [Mach affinity hints](https://developer.apple.com/library/archive/releasenotes/Performance/RN-AffinityAPI/index.html).
Shared workers use the same cache-locality tag within a partition.
Core-first workers use distinct tags. Tags are scoped to the task.
When the kernel disables or lacks the policy, only worker sizing applies.

#### Placement errors

Explicit requests fail on unsupported systems (`UnsupportedAffinity`),
invalid sets or partitions (`InvalidAffinity`, `CpuNotAllowed`), unavailable
topology (`TopologyUnavailable`) or failed OS affinity operations
(`AffinityUnavailable`). If restoring the caller's placement fails,
`AffinityRestoreFailed` takes precedence over the encode error.

Use the [paired benchmark](tools/benchmarks.md#in-library-cpu-placement)
to compare placements on your workload. Pinning can increase latency
when a selected core is busy.

### Adaptive worker scheduling

Each thread claims the next luma direction and evaluates all of its
chroma choices together. For 8×8 coding units the encoder uses at most
four threads for color and runs monochrome trials on the caller. Larger
units can use the entire pool.

Within each picture or tile the caller tracks 8×8, 16×16 and 32×32
units separately. For every four parallel searches of a given size,
it records the largest number of workers that arrived while luma
directions were still available. The next four searches allow that many
workers plus one spare, up to the thread limit. A long wait for a busy
worker no longer reduces the budget by itself.

If no worker joined any of the four searches in time, the caller halves
the budget. After falling back to serial search, it tries one worker
again on the eighth unit of that size. The pool stays allocated until
the picture or tile finishes.

The caller publishes one job per parallel coding unit and wakes the
group once. Workers claim result slots and copy the immutable reference
samples outside the unit while the caller searches its own directions.
When the direction queue is empty, the caller closes unclaimed slots
and waits for every claimed result. A late worker can join the next
open job without delaying the current decision.

Trials share the CABAC state immediately after equivalent mode headers.
Luma has three rate classes (first most probable mode, other probable
modes and the remaining directions). Chroma has two (derived and
explicit). For subsampled 8×8 units the four recurring chroma directions
also share coefficients and distortion. Within one luma direction, the
worker evaluates each of the two luma transform trees once for all five
chroma choices. Explicit chroma choices with identical coded-block flags
share the CABAC state through the luma residuals. Each still prices its
own chroma residuals.

On 64-bit targets workers share the lowest completed cost as a pruning
bound. Equal-cost candidates remain eligible. The caller orders winners
by cost, luma direction and chroma syntax index, then emits the selected
tree in coding order. Thread count and scheduling preserve the encoded
bytes.

Workers are reused for the duration of one picture or tile. The caller
owns all allocations, so the supplied allocator need not be thread-safe.
On 64-bit Linux each extra worker uses about 306 KiB for color or 52 KiB
for monochrome, including its cache, plus a 512 KiB thread stack request.

## Write a HEIC file from planar samples

Use `heic.encode(allocator, picture, .{})` for a single primary image.
For a depth map, supply a monochrome plane of stored codes. Its dimensions
and bit depth can differ from the primary image. Both inputs use the
plane layout described below. Free the returned bytes with `allocator.free`.

```zig
pub fn writeWithDepth(
    allocator: std.mem.Allocator,
    picture: heic.hevc.Picture,
    codes: heic.hevc.Plane,
) ![]u8 {
    const curve = try heic.depth.Representation.initNonlinear(0.5, 2, &.{ 21, 5 });
    return heic.encode(allocator, picture, .{
        .depth = .{ .plane = codes, .representation = curve },
    });
}
```

The example describes type 3 disparity with a range of 0.5 to 2 and two
interior deviations in transmission order. Supply the actual range and
1–63 deviations from your calibration. The writer preserves the codes
exactly. It does not apply the curve or infer physical units. Omit
`.representation` for an uncalibrated map. The writer stores the HEVC
depth representation SEI in `auxC` and links the hidden image to the
primary with `auxl`. Optional `.depth.xmp` accepts uncompressed RDF/XML
(up to 4 MiB) and is linked to the depth item via `cdsc`.

Set `.color` for primary NCLX signalling (default full range, unspecified
primaries, transfer and matrix) and `.icc_profile` for an embedded ICC
profile. To package existing Annex B data without transcoding, use
`heic.muxHevc(allocator, stream, .{ .depth = .{ .annex_b = depth_stream } })`.
Each stream must contain exactly one VPS, SPS, PPS and single-slice IDR
in that order. The muxer reads the headers and assumes valid slice data.
It defaults to the primary stream's color information.

Output is a still image (`heix`, compatible with `mif1`) with 32-bit
box sizes and item offsets. The primary image can have one alpha image
and one depth image, independently or together.

### Encode a tile grid with alpha

```zig
pub fn writeTiled(
    allocator: std.mem.Allocator,
    picture: heic.hevc.Picture,
    opacity: heic.hevc.Plane,
    depth: heic.DepthImage,
) ![]u8 {
    return heic.encode(allocator, picture, .{
        .tile_size = .{ .width = 512, .height = 512 },
        .alpha = opacity,
        .depth = depth,
    });
}
```

Supply straight (unassociated) color and a full-resolution opacity plane.
Zero is transparent and the maximum code is opaque. Lossless RGB preserves
the color samples even under fully transparent pixels. Omit `.tile_size`
for a single picture, or omit `.alpha` when only tiling is needed.
For existing streams, `muxHevc` accepts a single monochrome Annex B
picture in `.alpha` with the primary dimensions.

The tile size is an upper bound in luma samples. An image that fits in
one tile stays a single `hvc1` item. Otherwise the writer creates a
`grid` with hidden, equal-sized tiles in row-major order. It replicates
the right and bottom edges and records the original canvas dimensions.
Alpha follows the primary grid. Set `.depth.tile_size` independently
to tile the depth map. Calibration belongs to the assembled depth image.

- Tile boundaries must align with chroma samples. Use even widths for
  4:2:2 and even widths and heights for 4:2:0.
- Each coded tile supports visible dimensions up to 65,528 per axis.
  Each grid supports up to 256 rows and 256 columns. The whole file
  supports 65,535 items, including descriptors, tiles and metadata.
- Use `heic.alphaItem(&file, file.primary_id)` and `decodePlanes` to read
  the original opacity codes. RGBA decoding scales them to the requested
  output precision.

### Checking lossless output with libheif

Compare decoded planes at their original bit depth, range and chroma
subsampling. For the same operation in openheic, use `decodePlanes`.

[libheif 1.17.6](https://github.com/strukturag/libheif/blob/v1.17.6/libheif/context.cc#L1389-L1409)
routes YCbCr through RGB even when the caller requests YCbCr. Clipping
and rounding can change samples. Asking for the original subsampling
alone cannot undo that conversion.

With libheif 1.23.7, allocate decoding options, check that their version
is at least 10, leave `output_image_nclx_profile` null and enable
[`output_image_nclx_profile_passthrough`](https://github.com/strukturag/libheif/blob/v1.23.7/libheif/api/libheif/heif_decoding.h#L138-L158).
Request the original colorspace and chroma format. Respect each plane's
byte stride when comparing samples.

The optional [interop test](tools/libheif_test.zig) checks full and limited
range 4:2:0 with alpha and nonlinear depth at 8, 10 and 12 bits, both
with and without grids. It also checks packed RGBA and odd-sized chroma
grids. It requires libheif
1.23.7 headers and a matching library with an HEVC decoder. Set `prefix`
to that installation's root and run from the repository root.

```sh
zig test -lc -I"$prefix/include" -L"$prefix/lib" -rpath "$prefix/lib" -lheif \
  --dep openheic -Mroot=tools/libheif_test.zig -Mopenheic=src/root.zig
```

## Encode an HEVC elementary stream

`heic.hevc.encodeLossless` accepts the same `Picture` returned by
`decodePlanes` and `hevc.decode`. It produces an Annex B elementary stream
with VPS, SPS, PPS and one IDR slice. The caller owns the bytes.

```zig
pub fn encodeRamp(allocator: std.mem.Allocator) ![]u8 {
    var samples: [256]u16 = undefined;
    for (&samples, 0..) |*v, i| v.* = @intCast(i);
    return heic.hevc.encodeLossless(allocator, .{
        .y = .{
            .samples = &samples,
            .width = 16,
            .height = 16,
            .stride = 16,
            .depth = 8,
        },
        .cb = null,
        .cr = null,
    }, .{});
}
```

Free the result with `allocator.free(bytes)`. To encode an existing planar
image, pass `map.planes` and `.{ .full_range = map.source_color.full_range }`.
Range signalling defaults to full range and never changes sample values.

- Use unsigned, right-aligned samples in `u16` rows. Strides count samples.
  All planes must have the same depth of 8, 10 or 12 bits. Padding between
  rows is ignored. The encoder reads the input without modifying it.
- Omit both chroma planes for monochrome. Otherwise provide matching Cb and
  Cr planes at full size (4:4:4), half width (4:2:2), or half width and
  height (4:2:0). Subsampled dimensions must divide evenly.
- Each visible dimension must be between 1 and 65,528. Edge replication
  and an SPS conformance window preserve non-block-aligned dimensions.
- Use `.search = .full` for adaptive partitions and all intra modes.
  Lossless mode CABAC-codes exact residuals with transquant bypass.
  It signals a Range Extensions still-picture profile. Decoders limited
  to Main or Main 10 may reject this profile.

For a lossy stream, use `heic.hevc.encodeIntra(allocator, picture,
.{ .compression = .{ .qp = 26 } })`. The encoder uses an integer sine
transform for 4×4 luma and integer cosine transforms for all other blocks.
It quantizes the coefficients and reconstructs each block before predicting
its neighbors. The rolling buffer holds up to 17 rows per plane in fast
search and 33 in full search. Deblocking is enabled for lossy output.
The stream contains one picture. Use `heic.encode` above for a complete file.

### SIMD acceleration

Deblocking processes four lines per edge with separate weak-filter
rejection for each line. Vertical edges are filtered before horizontal
edges. Sample-adaptive offset (SAO) filtering uses the original source
rows for all four edge directions and handles band wraparound. Vector
batches stop at bypass cells and tile boundaries.

RGB and RGBA conversion uses integer vectors in both directions. The
encoder keeps the weighted RGB sums unrounded through 4:2:2 and 4:2:0
downsampling. The decoder retains four fractional bits through chroma
interpolation and the color matrix. Both paths round at the same point
as the scalar code. Partial batches and decoded rows that run backwards
or along a column use scalar conversion.

Planar, DC and all 33 angular predictors use integer vectors. The decoder
adds residuals in signed 32-bit lanes before clipping to the sample range.
The fast encoder uses vector absolute differences to rank its modes.
Full search computes residuals and sums squared errors in batches, with a
64-bit total per block. Replicated edge samples participate in prediction
and transform coding. Only visible samples count toward distortion.

The encoder and decoder use Zig SIMD vectors for the forward and inverse
4×4 sine transform and the 4×4 through 32×32 cosine transforms. The build
target determines the vector width. The kernels process four or eight
lines at a time and fall back to scalar arithmetic when the target lacks
four 32-bit lanes. Each pass rounds and clips to signed 16-bit samples
at the same point as the scalar implementation. No runtime CPU detection
or extra input alignment is required.

## Extract a depth map

```zig
pub fn inspectDepth(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var file = try heic.parse(allocator, bytes);
    defer file.deinit();

    const item = try heic.depthItem(&file, file.primary_id) orelse return;
    var map = try heic.decodePlanes(allocator, &file, item.id, 256_000_000);
    defer map.deinit();

    const y = map.planes.y;
    std.debug.print("{d}×{d}, {d}-bit, first sample {d}\n", .{
        y.width, y.height, y.depth, y.row(0)[0],
    });
}
```

`depthItem` looks for a depth auxiliary linked to the requested image by
`auxl`. It returns null if absent. `decodePlanes` returns owned native
samples in u16 rows before HEIF display transforms or RGB conversion.
A depth map can have a different resolution from the primary image.

Use the depth item's ID to read its calibration. This example returns the
first pixel's axial distance in meters when the file supplies absolute
calibration. Missing depth or an invalid sample gives null. Relative and
uncalibrated maps return distinct errors.

```zig
pub fn firstDistance(allocator: std.mem.Allocator, bytes: []const u8) !?f64 {
    var file = try heic.parse(allocator, bytes);
    defer file.deinit();
    const item = try heic.depthItem(&file, file.primary_id) orelse return null;
    const cal = try heic.depth.calibration(allocator, &file, item.id);
    var map = try heic.decodePlanes(allocator, &file, item.id, 256_000_000);
    defer map.deinit();

    const y = map.planes.y;
    const cv = try cal.converter(y.depth, .automatic);
    return cv.meters(y.row(0)[0]);
}
```

For a full map, pass a caller-owned `[]f64` of length `y.width * y.height`
to `try cv.writeMeters(y, out)`. The result uses native row-major coordinates
with NaN for invalid samples. No registration or lens correction is applied.

- `cal.apple` reads uncompressed Apple RDF/XML linked by `cdsc` to the depth
  item (up to 4 MiB). It exposes the integer and floating-point ranges,
  accuracy, image type, native format, column-major camera matrices,
  reference size, pixel size and eight-term lens distortion arrays when
  present. The parser accepts scalar attributes and elements and RDF
  sequences. DTDs and entity expansion are unsupported.
- `.automatic` restores Apple values and requires absolute accuracy.
  Depth is already in meters. Normalized disparity is in inverse meters,
  so Z = 1 / disparity. For relative photos, `error.RelativeDepth` prevents
  metric output. Use `try apple.value(linear_code)` to recover the nominal
  value for effects after any nonlinear mapping. See [AVDepthData](https://developer.apple.com/documentation/avfoundation/avdepthdata)
  and [accuracy](https://developer.apple.com/documentation/avfoundation/avdepthdata/accuracy).
- `cal.representation` reads HEVC depth representation SEI in `auxC`.
  Without Apple metadata, linear and inverse Z need an explicit scale
  such as `.{ .meters_per_z = 0.001 }` for known millimeters. Rectified
  pixel disparity needs `.{ .stereo = .{ .focal_px = fx, .baseline_m = b,
  .offset_px = d0 } }`. Use primary-image pixel units for focal length and
  zero-disparity offset (default 0). Z = fx × b / (disparity − d0).
  The library never infers a baseline from camera pose. Missing scale or
  range returns `error.MissingCalibration`.
- For nonlinear disparity (type 3), both `meters` and `writeMeters` apply
  the piecewise linear mapping before scaling disparity. Apple metadata
  must describe full-range disparity for this combination. The curve uses
  at most 64 segments with integer rounding and clipping. See [ITU-T H.274 §8.22](https://www.itu.int/rec/dologin_pub.asp?id=T-REC-H.274-202309-S%21%21PDF-E&lang=e&type=items#page=97).

To recover disparity without a metric calibration, prepare the curve once
with `const curve = try rep.linearizer(y.depth)`, where `rep` is the unwrapped
`cal.representation`. For either linear or nonlinear disparity,
`curve.code(sample)` gives a uniformly quantized code at the original bit
depth, and `curve.disparity(sample)` gives the value in the HEVC disparity
range. Both take the original sample. Missing range endpoints prevent
disparity scaling but still allow code recovery.

## Inspect a file

```zig
pub fn inspect(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var file = try heic.parse(allocator, bytes);
    defer file.deinit();

    const image = file.primary();
    std.debug.print("primary {d} ({s})\n", .{ image.id, image.kind });
    if (image.grid) |grid| {
        for (grid.tiles) |id| {
            const tile = file.item(id).?;
            std.debug.print("tile {d}, {d} extents\n", .{ id, tile.extents.len });
        }
    }
}
```

Keep the input alive and immutable until `deinit`. The container owns the
index and all association lists. Treat returned items and lists as read-only.
For an allocation-free brand probe, use `try heic.fileType(bytes)` instead.
It stops at the first file type box.

## Container support

- `items()` enumerates entries in file information order. `item(id)` looks up
  a 16- or 32-bit item ID. Names, types, and hidden flags come from `infe` v2–3.
- `item.extents` holds ordered byte slices from file-relative or `idat`-relative
  locations (`iloc` v0–2). Concatenate them logically to read an item.
- `item.properties.items` retains association order, essential flags and raw
  payloads. `item.property("hvcC")` returns the first matching property.
  `item.dimensions` reports `ispe` dimensions before display transforms.
- `item.references.items` groups outgoing IDs by reference box. A grid exposes
  its output size, rows, columns and row-major `dimg` targets. Repeated tile
  IDs are allowed.

The parser expects a picture handler, primary item and local data for each
item. It rejects protected items, external references to data files and
item-relative construction. It checks byte bounds, target IDs and grid
counts. It does not validate codec payloads, enforce all brand requirements,
apply transformations or traverse derived-image graphs. Consumers interpreting
derived images must handle cycles and unsupported essential properties.

## HEVC bitstreams

For a coded item, read its decoder configuration and iterate the parameter
sets. For a HEIF grid, do this on each coded tile.

```zig
pub fn inspectHevc(item: *const heic.Item, scratch: []u8) !void {
    const prop = item.property("hvcC") orelse return error.MissingConfig;
    const config = try heic.hevc.Config.parse(prop.payload);
    var units = config.units();
    while (try units.next()) |nal| {
        switch (nal.kind) {
            .vps => _ = try nal.vps(),
            .sps => {
                const s = try nal.sps();
                std.debug.print("{d}x{d}, {d}-bit luma\n", .{ s.width, s.height, s.luma_depth });
            },
            .pps => _ = try nal.pps(),
            else => {},
        }
    }

    var samples = config.samples(item.extents);
    while (try samples.next(scratch)) |nal| {
        if (@intFromEnum(nal.kind) < 32) {
            const prefix = try nal.slicePrefix();
            std.debug.print("slice references PPS {d}\n", .{prefix.pps_id});
        }
    }
}
```

The parser allocates no memory. Pass `&.{}` for contiguous data. If a NAL
spans extents, retry `next` with a larger buffer on `error.ScratchTooSmall`.
Fragmented units borrow that buffer until it is reused. Other units borrow
the source. For Annex B input, use `heic.hevc.AnnexB{ .rest = bytes }` and
call `next()` on the iterator.

Parameter-set readers consume single-layer syntax through the RBSP trailing
bits and return summaries. SPS dimensions include conformance cropping.
Use `coded_width` and `coded_height` for the uncropped dimensions. The parser
does not apply display transforms or resolve parameter-set IDs automatically.
Multilayer, 3D and screen-content extensions are unsupported. SEI payloads
remain opaque.

## Intra slices and CABAC

Use the PPS ID from `nal.slicePrefix()` to select the PPS, then select the SPS
by `pps.sps_id`. Call `try nal.intraSlice(&sps, &pps)` to check both IDs and
read the segment header through byte alignment. Independent P and B slices
return `error.NotIntra`. For dependent segments, `slice.independent` is null.
The caller supplies the inherited header and context state.

`slice.substreams()` returns an iterator over borrowed, escaped byte slices
split at tile or wavefront entry points. The last part includes trailing
syntax. Initialize a fresh `heic.hevc.cabac.Decoder` with each part. Keep
the arithmetic registers separate from the probability models. Initialize
`heic.hevc.cabac.IntraContexts` with the independent slice QP at slice or
tile start. Wavefront rows may need contexts saved from the preceding row.

The following example reads the first SAO type bin when luma SAO is enabled
at the start of a picture. The first CTU has no merge candidates.

```zig
pub fn firstLumaSao(slice: *const heic.hevc.IntraSlice) !?bool {
    if (!slice.prefix.first) return null;
    const header = slice.independent orelse return null;
    if (!header.sao_luma) return null;
    var parts = slice.substreams();
    var decoder = try heic.hevc.cabac.Decoder.init((try parts.next()).?);
    var ctx = heic.hevc.cabac.IntraContexts.init(header.qp);
    return try decoder.decision(&ctx.sao_type);
}
```

Use `decision` for adaptive bins, `bypass` or `bypassBits` for equal-probability
bins and `terminate` for termination bins. Discard the decoder on a read error.

## Walk coding trees

Use `heic.hevc.intra.Traversal` to decode an independent I slice one coding
tree unit (CTU) at a time. Keep the SPS, PPS and slice data alive and unchanged
during traversal. Reuse the same output buffer for each call.

```zig
pub fn inspectBlocks(sps: *const heic.hevc.Sps, pps: *const heic.hevc.Pps,
    slice: *const heic.hevc.IntraSlice) !void {
    const intra = heic.hevc.intra;
    var walk = try intra.Traversal.init(sps, pps, slice);
    var ctu: intra.Ctu = undefined;
    while (try walk.next(&ctu)) {
        for (ctu.blocks[0..ctu.block_count]) |block| {
            const levels = ctu.coefficients(block);
            std.debug.print("{s} ({d}, {d}) mode {d}, first level {d}\n",
                .{ @tagName(block.plane), block.x, block.y, block.mode, levels[0] });
        }
    }
}
```

- `ctu.units[0..ctu.unit_count]` contains leaf coding units in decoding order.
  Positions use luma samples. Mode 0 is planar, 1 is DC and 2–34 are angular.
  NxN luma partitions use top-left, top-right, bottom-left, bottom-right order.
  Subsampled chroma shares the first chroma mode across all four partitions.
- `ctu.blocks[0..ctu.block_count]` contains only coded transform blocks.
  Each block identifies its coding unit by `unit_index`. Coordinates are in
  that plane's samples. The signed levels are in row-major order before
  inverse quantization and inverse transform. They expire on buffer reuse.
- `ctu.predictions[0..ctu.prediction_count]` includes prediction-only blocks.
  Each entry has an optional `block_index` into the coded blocks.
- The traversal handles forced picture-edge splits, tiles, wavefront context
  synchronization, transform skip and transquant bypass. `ctu.sao` holds the
  decoded offsets or a merge direction. Traversal requires independent segments and
  rejects PCM, separate planes, nonzero SPS range-extension flags,
  cross-component prediction and slice-enabled CU chroma QP adjustments.
  Discard the traversal on error.

## Decode a picture

For a complete picture in one independent intra slice, pass the parsed SPS,
PPS and slice to `heic.hevc.decode`. For a HEIF grid, decode each
coded tile separately. The caller controls allocation and can reuse storage.

```zig
pub fn inspectPixels(allocator: std.mem.Allocator, sps: *const heic.hevc.Sps,
    pps: *const heic.hevc.Pps, slice: *const heic.hevc.IntraSlice) !void {
    const count = try heic.hevc.sampleCount(sps);
    const storage = try allocator.alloc(u16, count);
    defer allocator.free(storage);

    const frame = try heic.hevc.decode(allocator, sps, pps, slice, storage);
    const y = frame.visible.y;
    std.debug.print("{d}x{d}, first luma sample {d}\n",
        .{ y.width, y.height, y.row(0)[0] });
}
```

`frame.coded` includes padding. `frame.visible` applies the SPS conformance
crop. Both views borrow the same storage, in Y, Cb, Cr order. Use
`plane.row(y)` to respect the stride. Each sample retains its native range
in a `u16`. Monochrome pictures have null Cb and Cr planes.

The reconstruction path supports 8–12 bits, planar, DC and angular prediction,
inverse scaling, integer cosine and sine transforms, transform skip,
transquant bypass and clipped residual addition. The traversal restrictions
above also apply. Use the high-level `heic.decode` for HEIF grid assembly,
orientation and RGB conversion.

`decode` applies the filters enabled by the bitstream to the full coded
picture before cropping. Deblocking processes vertical edges first, followed
by horizontal edges. SAO then uses band or edge classification on the
deblocked samples. The decoder respects HEVC tile boundaries and bypass
flags. It uses the supplied allocator for temporary boundary and SAO maps
and two sample rows, releasing them before return.

For unfiltered samples, call `heic.hevc.reconstruct(sps, pps, slice, storage)`.
This path needs no scratch allocator.

## Development

The [end-to-end benchmark](tools/benchmarks.md) measures packed RGB
encoding and decoding, with separate runs for fast and full search.

Run `zig build test` and `zig build test -Doptimize=ReleaseSafe`.
Tests run offline. The lossless x265 fixture `src/fixtures/grid.heic` combines
four 16×16 tiles, a split extent, a 29×27 output, rotation, a cropped alpha
image and a monochrome depth ramp with synthetic absolute disparity
metadata in both fragmented XMP and HEVC SEI.

The [nonlinear disparity fixtures](tools/depth-fixtures/README.md) cover
every stored code at 8, 10 and 12 bits. HTM writes the type 3 SEI, x265
encodes the pictures and Nokia HEIF packages them. The offline tests
compare the linearized depth codes against exact rational reference tables.

The small x265 streams in `src/hevc/fixtures` cover a
lossless 16×16 input with known residuals (`exact`), a 32×32 test pattern
with mixed partitions (`rich`), two wavefront rows (`rows`), monochrome
(`gray`), 4:2:2 (`yuv422p`), 10-bit 4:4:4 with scaling lists (`hd`) and
12-bit 4:2:0 (`depth12`). Two additional streams isolate each filter
(`deblock-only` and `sao-only`). Tests compare coded plane checksums against
FFmpeg output with `-apply_cropping 0`. The unfiltered reference also uses
`-skip_loop_filter all`.
