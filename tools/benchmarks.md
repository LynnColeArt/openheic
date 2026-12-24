# OpenHEIC end-to-end benchmarks

Measured at `6be0df7` on an AMD Ryzen 5 5600X (6 cores, 12 logical CPUs)
running Linux x86-64. Zig 0.16.0, native ReleaseFast, `std.heap.smp_allocator`.
The host was shared. Treat these as workload-specific baselines.

## Reproduce

Build from the repository root. Use the included grid for a smoke test
and a photograph at least 512 pixels on each side for the crop runs.

```sh
zig build-exe -OReleaseFast --dep openheic -Mroot=tools/benchmark.zig \
  -Mopenheic=src/root.zig -femit-bin=./bench
./bench src/fixtures/grid.heic rgb 3
for threads in 1 2 4 8 0; do ./bench photo.heic decode 7 0 "$threads"; done
./bench photo.heic fast 5
for mode in rgb lossless fast; do ./bench photo.heic "$mode" 7 512; done
for threads in 1 2 4 6 0; do ./bench photo.heic full 5 512 "$threads"; done
```

Arguments after the mode select an odd run count (default 5), center crop
side (0 for the entire image), and grid decode or full-search thread count including the
caller (0 for automatic). Decode-only mode uses the original primary image.
Each encode case takes a strided RGB8 view of an already decoded image
and then benchmarks decoding the new file separately.

- `rgb` uses the default lossless identity matrix and verifies exact RGB.
- `lossless` codes the converted 4:2:0 planes losslessly. Conversion and
  subsampling can change RGB pixels.
- `fast` and `full` use 4:2:0 at QP 26 with the indicated search.

Times cover the complete `encodePixels` or `decode` call, including
allocations, color conversion and HEIF handling. Each operation warms up
once. Input file I/O, source preparation, result comparison and destruction
of the returned buffer are outside the timer. Every measured output must
match the warm-up bytes. Reported throughput uses displayed pixels
divided by median wall time. The harness retains reference buffers, so
its peak memory use can exceed that of a single call.

## Results

The [raw measurements](benchmark-samples.csv) include sorted nanosecond samples and HEIC byte counts. The three local source photographs are identified below and are not distributed with the code.

### Original HEIC to RGB8

| Input | Dimensions | Median ms | MP/s | Runs |
|---|---:|---:|---:|---:|
| example | 1280×854 | 52.303 | 20.90 | 7 |
| pug | 4032×3024 | 292.384 | 41.70 | 7 |
| 200MP | 12240×16320 | 5008.015 | 39.89 | 3 |

### RGB8 to HEIC and back

Decode times below use the new HEIC. Full search uses automatic threading. Size comparisons at fixed QP do not establish equal visual quality.

| Source | Dimensions | Mode | Encode ms | Decode ms | HEIC bytes |
|---|---:|---|---:|---:|---:|
| example | 1280×854 | fast | 50.903 | 49.784 | 283,605 |
| example | 512×512 | rgb | 29.194 | 43.991 | 559,565 |
| example | 512×512 | lossless | 16.492 | 21.948 | 244,811 |
| example | 512×512 | fast | 13.950 | 12.389 | 68,590 |
| example | 512×512 | full | 3038.942 | 10.983 | 63,607 |
| pug | 4032×3024 | fast | 309.677 | 280.422 | 579,434 |
| pug | 512×512 | rgb | 27.242 | 35.439 | 393,221 |
| pug | 512×512 | lossless | 13.258 | 15.916 | 142,977 |
| pug | 512×512 | fast | 8.353 | 8.247 | 27,351 |
| pug | 512×512 | full | 2854.623 | 7.399 | 23,592 |

### Full search on the 512×512 pug crop

| Requested threads | Median ms | Min–max ms | Speedup over serial |
|---|---:|---:|---:|
| 1 | 5155.471 | 5038–5476 | 1.00× |
| 2 | 3089.230 | 2973–3316 | 1.67× |
| 4 | 2334.865 | 2092–2530 | 2.21× |
| 6 | 2538.493 | 2244–3067 | 2.03× |
| Automatic (target 7) | 2854.623 | 2312–3521 | 1.81× |

Automatic full search took 342× as long as fast search and produced a 13.7% smaller file on this crop. Each full-search setting produced 23,592 bytes. Four threads had the lowest median. Sample ranges overlap, and concurrent host load changed during these sequential runs. Repeat on an idle machine before changing defaults. [Search.choose](../src/hevc/search.zig) divides 35 luma modes among workers and waits at every coding-unit decision. Measure time waiting and duplicate evaluations before increasing the thread count. The serial profile below cannot distinguish these costs.

## Where CPU time goes

Linux hardware performance counters were unavailable. A separate ReleaseFast
build linked a local signal sampler with libc. It recorded the interrupted
instruction pointer every 1 ms of process CPU time with `ITIMER_PROF` during
the relevant calls. GNU `addr2line -i` attributed each sample once to the
innermost OpenHEIC source frame, including inlined functions. Percentages
include runtime and unresolved samples in the denominator. These estimates
are sensitive to inlining and sampling bias. Wall times above use the
uninstrumented build.

| Profile | Samples | Largest groups by source file |
|---|---:|---|
| Fast, full example image | 2,023 | encode 23.4%, write 22.7%, residual 19.6%, transform 14.0%, pixels 11.6%, cabac 4.5% |
| Lossless RGB, full example image | 4,972 | write 48.6%, residual 24.4%, encode 10.2%, cabac 6.7% |
| Full search, pug crop, one thread | 14,323 | write 29.9%, residual 22.1%, search 20.9%, transform 8.4%, predict 4.7%, cabac 3.0% |
| Original pug decode | 2,738 | cabac 22.6%, color 18.7%, residual 12.5%, transform 10.7%, predict 6.4%, bits 5.4%, filter and deblock 3.3% |

### Optimization priorities

1. **Reduce repeated rate estimation in full search.** [Rate.decision](../src/hevc/write.zig)
   alone took 28.7% of serial samples. [Residual encoding](../src/hevc/residual.zig)
   took another 22.1% across the file. Try reusing the coefficient scan and
   significance data for identical blocks across mode pairs. Replay the bins
   against each trial's own CABAC state. The existing block cache reuses
   coefficients, while the incoming probability state and range can differ.
2. **Batch entropy coding in the fast and lossless paths.** The write,
   residual and CABAC files accounted for roughly 47% of fast encoding and
   80% of RGB lossless encoding. Arithmetic.bypassBits alone accounted for
   25.5% of RGB lossless samples. Measure larger groups of consecutive
   bypass bins and multi-bit normalization, preserving byte drain and carry
   behavior. Block.predict also accounted for 15.6% of fast encoding.
3. **Target the decode bit reader and independent grid tiles.**
   [CABAC](../src/hevc/cabac.zig), residuals and bit input accounted for
   40.5% of pug decode samples. The decoder currently reads bypass groups
   one bit at a time. Test a buffered implementation against truncated
   streams as well as valid ones. [Grid assembly](../src/assemble.zig)
   decoded tiles serially in this baseline. A bounded tile worker pool could overlap
   independent decodes while retaining deterministic placement and memory
   limits. Measure the memory cost first. Runtime copies and fills accounted
   for about 15% of decode samples across the entire pipeline.
4. **Measure RGB packing next.** Converter.packRgb alone took 8.3% of
   pug decode samples. Try interleaved stores for contiguous RGB8 rows.
   Further deblocking and SAO work has limited upside on this image.

These are proposed experiments. Keep byte comparisons against the scalar
and serial paths when evaluating any optimization.

## Input SHA-256 digests

```text
7f8b363e4936c0666a25f64f3a92fda10bd8e5453be4592530b65a55dd98f3f2  example.heic
1ddce96766efbfa0f6bdf634bdab26bdeff831393df8d67f4cdc7b7a7afebc67  pug.heic
4dd7209010986a50b1049e54de47ae2188faef6d548213a9799e11fae1a317c6  200MP.heic
```

## Follow-up on CABAC and coefficient coding

After the above profile, the encoder switched to a 2 KiB interval table
for rate trials, batched normalization and grouped remainder bins. Both
directions now use precomputed scan offsets and significance contexts.

These are median wall times over 11 paired ReleaseFast calls to
`encodePixels` on the same shared machine. The original encoder at
`6ecc2ab` ran first in each pair, then the optimized encoder in the same
process. Each output was checked against the original HEIC bytes. The
inputs were RGB8 center crops with the original row stride. Both lossy
cases used 4:2:0 at QP 26. Compare columns within a row because crop sizes
and host load differ from the earlier benchmark.

| Input | Mode | Original ms | Optimized ms | Speedup |
|---|---|---:|---:|---:|
| pug 192×192 | Full, one thread | 1045.84 | 838.58 | 1.25× |
| example 768×768 | Fast | 28.21 | 26.43 | 1.07× |
| example 768×768 | Lossless RGB | 68.61 | 55.35 | 1.24× |

## Parallel grid decoding

ReleaseFast wall times cover the entire RGB8 decode, including grid assembly,
chroma interpolation and packing. Every measured buffer matched the serial
decoder at `b74b35a` byte for byte. Each pass used seven calls per setting
on the 48-tile pug image and three on the 768-tile 200MP image. Pass 1
preceded a cleanup of grid job initialization. Pass 2 used the final build
under higher concurrent host load. Compare medians within a pass.

| Image | Pass | 1 thread | 2 threads | 4 threads | 8 threads | Automatic | Serial / automatic |
|---|---:|---:|---:|---:|---:|---:|---:|
| pug | 1 | 317 ms | 217 ms | 155 ms | 125 ms | 114 ms | 2.78× |
| pug | 2 | 513 ms | 294 ms | 216 ms | 179 ms | 180 ms | 2.85× |
| 200MP | 1 | 5,003 ms | — | — | — | 3,420 ms | 1.46× |
| 200MP | 2 | 6,065 ms | — | — | — | 3,629 ms | 1.67× |

Automatic mode targeted eight threads on this machine. Work is distributed
by tile. The first tile, final color conversion and display transforms are
serial. The scratch pool is capped at 32 MiB and is released before packed
output allocation.

## Follow-up on full-search worker scheduling

The baseline here is `b5626c0`. Each pair used the same 160×160 center
crop of the pug photograph, RGB8 input, 4:2:0 at QP 26 and full search.
The two versions ran in the same ReleaseFast executable, alternating
which ran first. Every HEIC had to match the original single-threaded
output byte for byte.

A separate instrumented run with seven threads counted 3,150 worker
submissions before and 1,950 after. The 400 small coding units each
needed three fewer submissions. Calls to the mode header encoder fell
from 92,206 to 3,481, including final output. The trial portion changed
from 175 calls to six per color coding unit. Block computations on cache
misses fell from 393,401 to 383,229 in this run. Scheduling and pruning
can change the number of cache misses without changing output.

Median wall times from seven pairs per setting on the shared host are
shown below. Speedup is the ratio of the two medians.

| Threads | Original ms | Optimized ms | Speedup |
|---:|---:|---:|---:|
| 1 | 543.75 | 522.30 | 1.04× |
| 2 | 361.05 | 311.24 | 1.16× |
| 4 | 228.23 | 185.39 | 1.23× |
| 7 | 183.31 | 180.68 | 1.01× |

At seven threads the difference was small relative to run-to-run
variation. This crop showed no clear wall-time gain at that setting.

## Full-search scaling with a shared worker queue

The baseline is `4608429` on a shared six-core, twelve-thread Linux
host. In a separate instrumented run, the caller spent a median 35.6%
of mode-selection wall time submitting work at four threads and 42.9%
at seven. The corresponding medians for waiting after the caller's own
search were 10.2% and 14.6%. These intervals include OS scheduling delays
and overlap with useful worker computation. They are not CPU profiles.

The same 160×160 crop has 400 small units and 125 larger units. With
seven threads the old loop issued 400 × 3 + 125 × 6 = 1,950 individual
worker notifications. The new loop makes 525 group wake calls. This
counts dispatches, not kernel context switches. Workers prepare private
prediction windows concurrently and the caller can withdraw unclaimed
slots at the end of a search.

Three ReleaseFast runs each used eleven pairs at four and seven threads,
alternating version order within each thread count. The crop, QP and
format match the previous experiment. Every output matched the baseline
serial HEIC. With host load changing substantially, speedup here is the
median of paired baseline/new time ratios, not the ratio of medians.

| Run | Four threads | Seven threads | Seven-thread wins | Seven-thread median ms, old → new |
|---|---:|---:|---:|---:|
| 1 | 1.10× | 1.21× | 11/11 | 492.57 → 391.56 |
| 2 | 1.04× | 0.97× | 3/11 | 204.76 → 207.18 |
| 3 | 1.26× | 1.20× | 9/11 | 1,403.42 → 1,171.13 |
| Combined | 1.07× | 1.18× | 23/33 | 492.57 → 391.56 |

The median four-thread time divided by seven-thread time within each
iteration rose from 1.04× to 1.10× across all 33 iterations. Four threads
always ran first, so this scaling estimate is sensitive to load changes.
The faster second run showed a small seven-thread regression. The results
suggest the queue helps under contention, with no consistent improvement
on a lightly loaded host. The default thread limit remains unchanged.

## Adaptive RDO worker scheduling

Compared the fixed worker budgets in `0203f84` with per-size feedback
on the same 160×160 pug crop (RGB8, 4:2:0, QP 26, full search). Each
ReleaseFast run alternated version order over seven pairs per thread
limit. Every HEIC was checked against the baseline serial output.
Values below are medians of paired baseline/adaptive elapsed time
ratios. Values above 1 mean faster encoding with feedback enabled.

Linux CPU affinity was unrestricted, restricted to two CPUs, or
restricted to one CPU. The shared run used four CPUs with a second
encoder running on two of them. Both versions received the same
thread requests. The host had other active jobs. Explicit limits above
the CPU count let us exercise delayed worker starts and preemption.
Automatic selection still caps the pool at the available CPU count.

| CPU affinity | Four requested | Seven requested |
|---|---:|---:|
| Unrestricted | 1.021× | 0.990× |
| Two CPUs | 1.012× | 0.998× |
| One CPU | 1.039× | 0.980× |
| Four CPUs with a competing encoder | 0.931× | 0.960× |

A separate instrumented run counted the background result slots offered
over six encodes per setting with seven threads requested. The fixed
scheduler offered 1,950 per encode. Median offers fell to 1,524 with
unrestricted affinity, 803.5 on two CPUs and 703.5 on one CPU. This
measures how much work the caller invites workers to take. It does
not measure actual thread wakeups, CPU time or energy consumption.

The controller reduced worker requests without a consistent elapsed-time
gain on this crop. Both thread limits regressed in the competing-encoder
run. Small changes should be interpreted cautiously given the shared
host and sample size.

## Two competing full-search encoders

The earlier background loop could switch versions independently of the
foreground process. To isolate scheduler changes, `tools/compete.py`
starts two processes using the same build for each measurement. It
requests one encode from each before reading either result. The two
processes share CPUs 0 and 1, with CPUs 2 and 3 also available to the
first. Both read the same 160×160 RGB8 crop and use 4:2:0 at QP 26.
The controller checks every complete HEIC against the first build's
single-threaded output. A mismatch terminates the benchmark.

Build the **same benchmark driver** against each revision. On Linux with
Python 3 and `taskset`, run from the repository root with a photograph
at least 160×160. Adjust the CPU masks for the host if needed.

```sh
benchdir=$(mktemp -d)
for rev in af79516 0203f84 HEAD; do
  mkdir "$benchdir/$rev"
  git archive "$rev" src | tar -x -C "$benchdir/$rev"
  zig build-exe -OReleaseFast --dep openheic -Mroot=tools/benchmark.zig \
    -Mopenheic="$benchdir/$rev/src/root.zig" -femit-bin="$benchdir/bench-$rev"
done
python3 tools/compete.py photo.heic "$benchdir/bench-af79516" \
  "$benchdir/bench-HEAD" "$benchdir/bench-0203f84" --rounds 12 --cpus 0-3 0,1
```

Each process measures `encodePixels` only. The controller excludes image
loading, pipe traffic, verification and the serial warm-up. For each
round, the longer of the two elapsed times represents the pair. Throughput
is twice the number of rounds divided by the sum of those times. Paired
speedup is the median ratio of baseline to candidate pair times. Twelve
rounds cycle through all six build orders twice, alternating which thread
limit runs first.

The previous adaptive scheduler could halve its budget when the last
worker ran late even if every worker joined in time. Keeping one spare
above peak participation and removing clock reads corrected that
behavior. In a 12-round trial, changing the budget alone yielded paired
speedups of 0.981× and 0.975× against `af79516` at four and seven threads.
The final version also groups both luma transform trees across the five
chroma choices for each subsampled 8×8 direction. Explicit choices with
matching chroma flags reuse the trial state through luma coding.

The table shows the final 12-round comparison on the shared host with
the pug crop. Throughput is in images per second across both encoders.

| Requested per process | Fixed 0203f84 | Adaptive af79516 | Revised | Paired speedup vs adaptive | Paired speedup vs fixed |
|---|---:|---:|---:|---:|---:|
| 4 | 2.376 | 2.300 | 2.677 | 1.145× | 1.086× |
| 7 | 2.518 | 2.680 | 3.035 | 1.135× | 1.064× |

A six-round repeat under lighter load gave 1.072× and 1.022× paired
speedups over the adaptive baseline, and 1.090× and 1.060× over fixed.
The second process did not always benefit. Its median at seven threads
went from 408.64 to 431.51 ms in the repeat, while the first process
went from 336.54 to 301.50 ms. The overall gains on this crop do not
guarantee lower latency for each competing encoder.

## Fairness between encoders

The previous test gave one encoder access to four cores and the other
access to two of those four. To distinguish unequal CPU access from
worker scheduling, we compared three placements of the same ReleaseFast
build at `735d93e`. The union of available CPUs stayed fixed in each run.
Each CPU in a set represented a different physical core on this Linux host.
The input was the same 160×160 crop of the pug photo, full 4:2:0 search
at QP 26. The host was shared with other workloads.

Build `./bench` as above and run the following command. The first pair
of masks is the baseline. Thread limit 0 selects automatic sizing, so
changing the masks can also change the pool size. Explicit limits 4 and 7
hold that setting constant.

```sh
python3 tools/compete.py photo.heic ./bench --rounds 12 --threads 0 4 7 \
  --cpus 0-3 0,1 --cpus 0-3 0-3 --cpus 0,1 2,3
```

The controller alternates which encoder receives the first request,
rotates the order of the thread limits and cycles through the six
placement orders. It checks both HEICs against a serial reference
on every round. Each encoder measures its own elapsed time. Requests
are issued back to back, so the measurements exclude any difference in
when the two processes start timing.

The gap for a pair is `100 × |A − B| / max(A, B)`, where A and B are
the encode times. A gap of 0% means equal durations. Computing the gap
before taking the median captures imbalances even if the faster process
changes from round to round. P90 uses the nearest rank, the 11th sorted
value in 12 rounds. Pair P90 measures the slower encoder in each round.
A smaller gap is useful only alongside acceptable latency and throughput.

### Scheduler experiments

With the original unequal masks, we tried rejecting workers after 28
of the 35 directions were claimed and, separately, using the rounded
mean participation plus one spare instead of the peak plus one. In
12 rounds the median gap at four threads was 20.0% with the existing
policy, 21.2% with the cutoff and 23.5% with the mean. At seven threads
the gaps were 20.3%, 24.5% and 22.3%. Neither experiment improved
fairness at either limit, so the library keeps the existing policy.

### Placement results

Each row represents 12 rounds. The second run used CPUs 2–5 under
heavier host load. Compare placements within each run and thread limit.
The [individual measurements](competition-samples.csv) preserve the
pairing and CPU masks. Each of the 432 timed HEICs matched its run's
serial reference.

| Limit | First / second CPUs | Median ms, first / second | Median gap | P90 gap | Pair P90 ms | Images/s |
|---|---|---:|---:|---:|---:|---:|
| Auto | 0-3 / 0,1 | 296 / 406 | 25.3% | 29.0% | 475 | 4.85 |
| Auto | 0-3 / 0-3 | 337 / 330 | 3.3% | 7.3% | 424 | 5.65 |
| Auto | 0,1 / 2,3 | 374 / 333 | 6.9% | 11.7% | 449 | 5.22 |
| 4 | 0-3 / 0,1 | 310 / 377 | 19.4% | 26.1% | 462 | 5.13 |
| 4 | 0-3 / 0-3 | 320 / 331 | 3.7% | 6.3% | 410 | 5.76 |
| 4 | 0,1 / 2,3 | 336 / 335 | 2.6% | 6.5% | 388 | 5.70 |
| 7 | 0-3 / 0,1 | 316 / 386 | 17.3% | 27.1% | 486 | 5.04 |
| 7 | 0-3 / 0-3 | 355 / 347 | 2.8% | 13.9% | 521 | 5.15 |
| 7 | 0,1 / 2,3 | 330 / 324 | 4.0% | 14.7% | 406 | 5.68 |
| Auto | 2-5 / 2,3 | 956 / 1073 | 19.9% | 40.6% | 1406 | 1.78 |
| Auto | 2-5 / 2-5 | 1030 / 938 | 3.7% | 17.7% | 1578 | 1.85 |
| Auto | 2,3 / 4,5 | 980 / 939 | 12.5% | 28.4% | 1158 | 2.02 |
| 4 | 2-5 / 2,3 | 973 / 911 | 9.3% | 32.3% | 1343 | 1.90 |
| 4 | 2-5 / 2-5 | 911 / 886 | 5.3% | 17.1% | 1391 | 2.03 |
| 4 | 2,3 / 4,5 | 815 / 877 | 9.7% | 19.0% | 1139 | 2.18 |
| 7 | 2-5 / 2,3 | 1005 / 977 | 4.8% | 20.8% | 1404 | 1.83 |
| 7 | 2-5 / 2-5 | 1004 / 927 | 6.3% | 14.8% | 1435 | 1.88 |
| 7 | 2,3 / 4,5 | 829 / 786 | 9.5% | 20.3% | 1062 | 2.26 |

With automatic sizing, equal access gave the smallest median gap in
both runs. Separate pairs of cores improved the median gap, throughput
and pair P90 together relative to the original placement in both runs.
At explicit limits, equal access improved throughput in all four
comparisons but did not always reduce pair P90. Under heavier load at
seven threads, the median gap increased from 4.8% to 6.3%, even though
the P90 gap fell. Affinity cannot eliminate delays from other workloads.
Check the CPU topology before choosing masks. Two hardware threads on
one physical core need not perform like two separate cores.

## In-library CPU placement

Use the current benchmark driver and library. With `--affinity`, the
two processes start with the same allowed CPU set. Omit `--cpus` to
inherit the launching process's set, or supply two identical masks.
Select two or three policies for comparison. Omit the Linux-specific
`--cpus` option on Windows and macOS. The descriptions below cover Linux
and single-group Windows. On [macOS](../README.md#macos), split policies
divide the worker budget and request advisory placement where available.

- `inherit` leaves affinity unset.
- `cores_first` pins both encoders independently over the same cores.
  They can compete for the same CPU, particularly at low thread limits.
- `split_shared` gives each encoder one of two disjoint core groups and
  lets the OS place its threads within the group.
- `split_cores_first` also assigns disjoint groups, then pins the caller
  and helpers to individual CPUs, filling distinct cores first.

For example, these masks cover four physical cores and their eight
logical CPUs on the test machine. Check your own CPU numbering first.

```sh
python3 tools/compete.py photo.heic ./bench --rounds 6 --threads 0 4 \
  --cpus 0-3,6-9 0-3,6-9 --affinity inherit split_shared split_cores_first
```

With the same pug crop, syscall tracing confirmed that the first pinned
partition used CPUs 0, 2, 6 and 8 and the second used 1, 3, 7 and 9
with four requested threads. Both callers regained their original masks.
The default made no affinity changes. All 72 timed HEICs matched serial
output.

| Threads | Policy | Median gap | Pair P90 ms | Images/s |
|---|---|---:|---:|---:|
| Auto | inherit | 3.2% | 577 | 5.49 |
| Auto | split_shared | 8.6% | 388 | 6.06 |
| Auto | split_cores_first | 4.8% | 426 | 5.26 |
| 4 | inherit | 3.3% | 396 | 6.00 |
| 4 | split_shared | 15.3% | 479 | 5.69 |
| 4 | split_cores_first | 11.5% | 400 | 6.50 |

In this short shared-host run the fastest policy depended on the
thread limit. Inherited placement had the lowest median gap at both
limits. With six rounds, nearest-rank P90 is the maximum. Treat these
numbers as a placement example, not a universal recommendation.
