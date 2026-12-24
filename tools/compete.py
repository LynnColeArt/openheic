"""Compare full-search encoders in synchronized pairs on Linux."""

import argparse
from contextlib import ExitStack
from itertools import permutations
from math import ceil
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


def p90(values):
    ordered = sorted(values)
    return ordered[ceil(0.9 * len(ordered)) - 1]


def report(threads, label, rows, baseline):
    # A pair finishes when its slower encoder finishes. Measure disparity
    # within each pair so alternating winners cannot hide long waits.
    rate = 2000 * len(rows) / sum(map(max, rows))
    speedup = median(max(b) / max(r) for b, r in zip(baseline, rows))
    gap = [100 * abs(a - b) / max(a, b) for a, b in rows]
    first, second = zip(*rows)
    print(f"{threads} {label} median {median(first):.2f}/{median(second):.2f} ms "
          f"p90 {p90(first):.2f}/{p90(second):.2f} ms "
          f"gap median/p90 {median(gap):.2f}/{p90(gap):.2f}% "
          f"pair p90 {p90(map(max, rows)):.2f} ms "
          f"{rate:.3f} images/s paired speedup {speedup:.3f}x")


def worker_command(binary, image, crop, mask, placement, index):
    cmd = ["taskset", "-c", mask] if mask else []
    cmd.extend([binary, image, "worker", "1", str(crop)])
    if placement != "inherit":
        split = placement.startswith("split_")
        cmd.extend([placement.removeprefix("split_"), str(index if split else 0), "2" if split else "1"])
    return cmd


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image")
    parser.add_argument("binaries", nargs="+", help="benchmark builds, baseline first")
    parser.add_argument("--cpus", nargs=2, action="append", metavar=("FIRST", "SECOND"),
                        help="taskset masks (default 0-3 0,1). Repeat to compare placements of one build.")
    parser.add_argument("--affinity", nargs="+",
                        choices=["inherit", "cores_first", "split_shared", "split_cores_first"],
                        help="compare library policies on one build and a common CPU set")
    parser.add_argument("--threads", nargs="+", type=int, default=[4, 7],
                        help="distinct encoder thread limits, 0 selects automatically")
    parser.add_argument("--crop", type=int, default=160)
    parser.add_argument("--rounds", type=int, default=6)
    args = parser.parse_args()
    masks = args.cpus or [["0-3", "0,1"]]
    if args.affinity:
        masks = args.cpus or [[None, None]]
        if len(args.binaries) != 1 or len(masks) != 1 or masks[0][0] != masks[0][1]:
            parser.error("--affinity requires one binary and identical CPU masks")
        cases = {p: (args.binaries[0], masks[0], p) for p in args.affinity}
    elif len(masks) == 1:
        cases = {b: (b, masks[0], "inherit") for b in args.binaries}
    elif len(args.binaries) == 1:
        cases = {"/".join(m): (args.binaries[0], m, "inherit") for m in masks}
    else:
        parser.error("compare either builds or CPU placements in a single run")
    if not 2 <= len(cases) <= 3 or len(cases) != max(len(args.binaries), len(masks), len(args.affinity or [])):
        parser.error("supply two or three distinct builds, CPU placements or policies")
    if args.rounds < 1:
        parser.error("rounds must be positive")

    if len(set(args.threads)) != len(args.threads) or not all(0 <= n <= 255 for n in args.threads):
        parser.error("thread limits must be distinct integers from 0 to 255")

    orders = list(permutations(cases))
    samples = {(t, label): [] for t in args.threads for label in cases}
    with ExitStack() as stack:
        pairs = {}
        reference = None
        for label, (binary, cpus, placement) in cases.items():
            pairs[label] = [
                stack.enter_context(subprocess.Popen(
                    worker_command(binary, args.image, args.crop, mask, placement, index),
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                ))
                for index, mask in enumerate(cpus)
            ]
            reference, _ = run_pair(pairs[label], 1, reference)

        for i in range(args.rounds):
            # Rotate the thread limits and alternate the first pipe written.
            # Restore the original CPU mask order before recording latency.
            offset = i % len(args.threads)
            for threads in args.threads[offset:] + args.threads[:offset]:
                for label in orders[i % len(orders)]:
                    processes = pairs[label]
                    if i % 2:
                        processes = processes[::-1]
                    _, times = run_pair(processes, threads, reference)
                    if i % 2:
                        times.reverse()
                    samples[threads, label].append(times)
                    print(i, threads, label, *times, flush=True)

    for (threads, label), rows in samples.items():
        report(threads, label, rows, samples[threads, next(iter(cases))])


if __name__ == "__main__":
    main()
