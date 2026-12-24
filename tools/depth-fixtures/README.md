# Nonlinear disparity fixtures

These are synthetic test vectors. The generator uses no openheic code.
The two C++ adapters call separate upstream libraries.

- [HTM 16.0 SEIWriter](https://github.com/listenlink/3D-HEVC/blob/d2eb41773f9ab091b8400f76a85c40339458d715/source/Lib/TLibEncoder/SEIwrite.cpp#L1135) writes the complete HEVC prefix SEI NAL for depth representation type 3, reference view 0, DMin 0.5 and DMax 2.
- FFmpeg 6.1.1 with x265 3.5 encodes both pictures losslessly.
- [Nokia HEIF 4.0.0](https://github.com/nokiatech/heif/blob/363cf942bd45ec6772c52b04d7d0b016801c2db4/srcs/api/writer/heifwriter.h#L298) writes the container, hidden depth item, auxiliary property and reference. Python supplies the length prefixes around the HTM NAL.

| Depth | Dimensions | Interior deviations | Segments |
|---|---|---|---|
| 8 bits | 16 × 16 | 21, 5 | 3 |
| 10 bits | 32 × 32 | 16, 30, 19 | 4 |
| 12 bits | 64 × 64 | (i mod 31) + 1 for i = 0 through 62 | 64 |

Each depth plane contains every possible stored code once, in increasing
row-major order. The primary image shows the corresponding linearized codes
scaled to 8-bit grayscale. Each .lut file contains one little-endian uint16
per input code, computed with exact rational arithmetic using
[H.274 §8.22.2](https://www.itu.int/rec/dologin_pub.asp?id=T-REC-H.274-202309-S%21%21PDF-E&lang=e&type=items#page=98).
Neither camera calibration nor physical distances are embedded.
For the metric test, focal length 100 px and baseline 0.01 m give Z = 1/d.

## Regeneration on Linux

Use Bash, g++, CMake, Ninja, Python 3 and FFmpeg with 8/10/12-bit libx265.
Keep the external checkouts separate from openheic. Review the upstream
[HTM](https://github.com/listenlink/3D-HEVC/blob/d2eb41773f9ab091b8400f76a85c40339458d715/COPYING)
and [Nokia](https://github.com/nokiatech/heif/blob/363cf942bd45ec6772c52b04d7d0b016801c2db4/LICENSE.TXT)
licenses before rebuilding. No upstream sources or binaries are bundled.

Run from the repository root or the extracted fixture bundle. For a first
build, use an empty tools directory.

```bash
base="$HOME/projects/third-party-tools/openheic-encoders"
mkdir -p "$base"
git clone https://github.com/listenlink/3D-HEVC.git "$base/htm"
git -C "$base/htm" checkout --detach d2eb41773f9ab091b8400f76a85c40339458d715
git clone https://github.com/nokiatech/heif.git "$base/nokia"
git -C "$base/nokia" checkout --detach 363cf942bd45ec6772c52b04d7d0b016801c2db4
bash tools/depth-fixtures/build.sh "$base"
python3 tools/depth-fixtures/generate.py "$base" "$base/rebuilt"
for f in "$base"/rebuilt/nonlinear-*; do
    cmp "$f" "src/fixtures/${f##*/}" || exit 1
done
```

Different x265 versions can produce different compressed bytes. Run
`zig build test` in the repository to check decoded values against the
reference tables. The tests do not invoke the generator.
