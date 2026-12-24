"""Compare full-search encoders in synchronized pairs on Linux."""

import argparse
from contextlib import ExitStack
from itertools import permutations
from statistics import median
import struct
import subprocess


def run_pair(processes, threads, reference):
    # Start both encoders before waiting for either result. Each process
    # measures encodePixels only, excluding pipe traffic and verification.
    for process in processes:
        process.stdin.write(bytes([threads]))
        process.stdin.flush()
    times = []
    for process in processes:
        header = process.stdout.read(16)
        if len(header) != 16:
            raise RuntimeError(f"missing response from {process.args}")
        elapsed, size = struct.unpack("<QQ", header)
        data = process.stdout.read(size)
        if not size or len(data) != size:
            raise RuntimeError("incomplete HEIC")
        if reference is None:
            reference = data
        if data != reference:
            raise RuntimeError(f"serial output mismatch for {process.args}")
        times.append(elapsed / 1e6)
    return reference, times


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image")
    parser.add_argument("binaries", nargs="+", help="benchmark builds, baseline first")
    parser.add_argument("--cpus", nargs=2, default=["0-3", "0,1"])
    parser.add_argument("--crop", type=int, default=160)
    parser.add_argument("--rounds", type=int, default=6)
    args = parser.parse_args()
    if len(set(args.binaries)) != len(args.binaries) or not 2 <= len(args.binaries) <= 3:
        parser.error("supply two or three distinct benchmark builds")
    if args.rounds < 1:
        parser.error("rounds must be positive")

    orders = list(permutations(args.binaries))
    samples = {(t, b): [] for t in (4, 7) for b in args.binaries}
    with ExitStack() as stack:
        pairs = {}
        reference = None
        for binary in args.binaries:
            pairs[binary] = [
                stack.enter_context(subprocess.Popen(
                    ["taskset", "-c", mask, binary, args.image, "worker", "1", str(args.crop)],
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                ))
                for mask in args.cpus
            ]
            reference, _ = run_pair(pairs[binary], 1, reference)

        for i in range(args.rounds):
            for threads in ((4, 7) if i % 2 == 0 else (7, 4)):
                for binary in orders[i % len(orders)]:
                    _, times = run_pair(pairs[binary], threads, reference)
                    samples[threads, binary].append(times)
                    print(i, threads, binary, *times, flush=True)

    # The next pair starts only after the slower process finishes.
    for (threads, binary), rows in samples.items():
        baseline = samples[threads, args.binaries[0]]
        rate = 2000 * len(rows) / sum(map(max, rows))
        speedup = median(max(b) / max(r) for b, r in zip(baseline, rows))
        first, second = map(median, zip(*rows))
        print(f"{threads} {binary} median {first:.2f}/{second:.2f} ms "
              f"{rate:.3f} images/s paired speedup {speedup:.3f}x")


if __name__ == "__main__":
    main()
