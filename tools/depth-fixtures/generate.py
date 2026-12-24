"""Generate type 3 HEIC ramps and independent little-endian reference tables."""

import argparse
import re
import struct
from fractions import Fraction
from pathlib import Path
from subprocess import check_output, run
from tempfile import TemporaryDirectory


def encode(work, stem, width, fmt, raw):
    stream = check_output([
        "ffmpeg", "-v", "error", "-f", "rawvideo", "-pix_fmt", fmt,
        "-s", f"{width}x{width}", "-i", "-", "-frames:v", "1", "-c:v", "libx265",
        "-x265-params", "pools=none:frame-threads=1:info=0:log-level=error:"
        "lossless=1:ctu=16:no-sao=1:range=full", "-f", "hevc", "-",
    ], input=raw)
    units = re.split(rb"\x00\x00\x00?\x01", stream)[1:]
    kinds = [(unit[0] >> 1) & 63 for unit in units]
    if len(kinds) != 4 or kinds[:3] != [32, 33, 34] or kinds[3] not in (19, 20):
        raise ValueError(f"unexpected x265 NAL types {kinds}")
    for kind, unit in zip(kinds[:3], units):
        (work / f"{stem}{kind}").write_bytes(unit)
    frame = units[3]
    (work / (stem + "frame")).write_bytes(struct.pack(">I", len(frame)) + frame)


def reference(peak, deviations):
    # H.274 section 8.22.2, evaluated with exact fractions for these monotone curves.
    nodes = []
    for i, dev in enumerate([0, *deviations, 0]):
        p = peak * i // (len(deviations) + 1)
        nodes.append((p - dev, p + dev))
    values = [0] * (peak + 1)
    for (x, y), (u, v) in zip(nodes, nodes[1:]):
        if not (0 <= x < u <= peak and 0 <= y <= v <= peak):
            raise ValueError("expected monotone fixture knots")
        for j in range(x, u + 1):
            q = y + Fraction((j - x) * (v - y), u - x) + Fraction(1, 2)
            values[j] = q.numerator // q.denominator
    return values


def generate(tools, output, bits, model):
    width = 1 << (bits // 2)
    count = 1 << bits
    values = reference(count - 1, model)
    y = bytes((v * 255 + (count - 1) // 2) // (count - 1) for v in values)
    raw = bytes(range(count)) if bits == 8 else struct.pack(f"<{count}H", *range(count))
    fmt = "gray" if bits == 8 else f"gray{bits}le"
    nal = check_output([tools / "dri", *map(str, model)])
    if not nal.startswith(bytes.fromhex("4e01b1")):
        raise ValueError("expected HTM prefix SEI with payload type 177")
    dest = output / f"nonlinear-{bits}.heic"
    with TemporaryDirectory() as directory:
        work = Path(directory)
        encode(work, "image", width, "yuv420p", y + bytes([128]) * (count // 2))
        encode(work, "depth", width, fmt, raw)
        # HEIF wraps the complete HTM NAL with list and unit lengths.
        (work / "subtype").write_bytes(struct.pack(">II", len(nal) + 4, len(nal)) + nal)
        run([tools / "mux", dest], cwd=work, check=True)
    if nal not in dest.read_bytes():
        raise ValueError("missing HTM NAL in output")
    dest.with_suffix(".lut").write_bytes(struct.pack(f"<{count}H", *values))
    print(dest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tools", type=Path, help="directory containing dri and mux")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    for bits, model in [(8, [21, 5]), (10, [16, 30, 19]), (12, [i % 31 + 1 for i in range(63)])]:
        generate(args.tools.resolve(), args.output.resolve(), bits, model)
