# JSON benchmarks on arm64 and amd64

The benchmark converts a Nim `Document` with 256 rows to and from JSON.
The 31,129-byte input includes integers, floats, booleans, arrays, escaped
quotes and multibyte UTF-8. Each typed operation converts the entire document.

## Default decoding after specializing field lookup

The decoder now selects exact or transformed field names once per object.
Exact lookup uses cached field hashes and an inline map helper. This
keeps dynamic key conversion out of the default field loop.

| Host | Operation | Before options (`0882179`) | With options (`c5f4c5a`) | Specialized lookup | Change vs. `c5f4c5a` |
|---|---|---:|---:|---:|---:|
| arm64 | Decode | 32.76 µs | 35.92 µs | 33.47 µs | −6.8% |
| amd64 | Decode | 31.41 µs | 33.34 µs | 31.25 µs | −6.3% |
| arm64 | Encode | 47.13 µs | 48.22 µs | 48.49 µs | +0.6% |
| amd64 | Encode | 55.22 µs | 55.63 µs | 55.29 µs | −0.6% |

All three builds ran together with alternating order, three warmups and
ten measured runs of 1,000 operations per build. Values are medians using
the atomicArc settings below. Default decode time was within 2.2% of the
pre-options build on both machines. Encoding changes were within run-to-run
variation. These measurements cover the default settings only.

On FreeBSD amd64, Cachegrind counted 65.96 million instructions for
`decode 80` with options, 65.20 million after moving the naming decision
outside the field loop, and 61.33 million after also inlining the lookup.
Counts include startup. A separate implementation for fields in the root
node saved another 1.2% of instructions but duplicated map traversal logic,
so the decoder keeps the shared implementation.

## Default conversions after adding typed options

The [typed options](../jsonutils.md#typed-json-options) landed in `c5f4c5a`.
The comparison uses its parent `0882179` and the same 256-row document.
Both builds use default options. The table measures the cost of adding
the options, without enabling name conversion or lenient matching.

| Host | Operation | Before (µs) | After (µs) | Time change |
|---|---|---:|---:|---:|
| arm64 | JsonValue encode | 47.09 | 48.29 | +2.6% |
| arm64 | JsonValue decode | 32.80 | 36.12 | +10.1% |
| arm64 | PackedJson encode | 184.28 | 186.22 | +1.1% |
| arm64 | PackedJson decode | 265.53 | 267.39 | +0.7% |
| arm64 | Stdlib encode | 80.01 | 79.82 | −0.2% |
| arm64 | Stdlib decode | 73.47 | 74.01 | +0.7% |
| amd64 | JsonValue encode | 55.24 | 55.89 | +1.2% |
| amd64 | JsonValue decode | 31.53 | 33.23 | +5.4% |
| amd64 | PackedJson encode | 156.77 | 155.37 | −0.9% |
| amd64 | PackedJson decode | 258.15 | 260.22 | +0.8% |
| amd64 | Stdlib encode | 58.81 | 58.43 | −0.6% |
| amd64 | Stdlib decode | 58.44 | 58.19 | −0.4% |

Default JsonValue decoding slowed on both machines. Changes under 3%
are small enough to treat cautiously. Retained memory in the large
document test was identical across revisions for all three representations.

Each timing is the median of ten runs after three warmups per build,
alternating order. Each invocation ran one operation 1,000 times
(300 for PackedJson). Both builds used Nim 2.4.4, Clang, atomicArc,
`-d:release --threads:on` and the default allocator. Nim generated the
FreeBSD amd64 C sources on macOS. FreeBSD compiled them locally and ran
the timings pinned to CPU 2. The historical results below predate these
options and use the sampling methods described in their sections.

## Typed JsonValue improvements

The baseline is `331bac9`. The first pass (`29a80c0`) preallocates object
roots for fixed field names and borrows fields from a retained snapshot.
Profiling on ARM64 showed time spent in field insertion, key comparison
and kind checks. The second pass (`af339cd`) caches each field's mixed
hash, compares the field name directly and moves error construction out
of the common path.

| Operation | Host | Baseline | First pass | Second pass | Total time saved |
|---|---|---:|---:|---:|---:|
| Encode | arm64 | 87.47 µs | 60.31 µs | 55.90 µs | 36.1% |
| Decode | arm64 | 61.32 µs | 41.34 µs | 33.51 µs | 45.4% |
| Encode | amd64 | 92.91 µs | 63.63 µs | 63.07 µs | 32.1% |
| Decode | amd64 | 69.47 µs | 37.42 µs | 31.88 µs | 54.1% |

Each cell is a median of ten invocations after three warmups. The three
atomicArc builds alternated order and ran `encode 1000` or `decode 1000`
separately. The second pass's AMD64 encoding difference was within the
observed variation. The full suite uses a different sampling method.

## One large document without edits

The same row generator produced 16,384 rows of JSON (2,050,271 bytes,
1.96 MiB). Each representation was parsed separately from the same
Nim string. Three invocations on each host gave identical byte counts.

| Representation | arm64 | amd64 | Bytes relative to input |
|---|---:|---:|---:|
| Stdlib JsonNode | 16.85 MiB | 16.85 MiB | 8.62× |
| JsonValue before (`6123e63`, 32 slots) | 30.65 MiB | 30.65 MiB | 15.68× |
| JsonValue with four initial slots | 13.15 MiB | 13.15 MiB | 6.73× |
| PackedJson | 1.97 MiB | 1.97 MiB | 1.01× |

**JsonValue retained 17.50 MiB less (57.1%)** on both machines. Each row
has one two-element `tags` array. Its first leaf now occupies 192 bytes
including allocator rounding, down from 1,312 bytes. The difference of
1,120 bytes across 16,384 arrays accounts for the entire reduction.

Empty arrays allocate no leaf. The fifth element promotes the initial
leaf to 32 slots. Larger arrays keep the same indexing and pay for one
extra allocation and a copy of the first four values during growth.
Documents with few small arrays will see less benefit.

This measures the increase in Nim's `getOccupiedMem()` after collection
with one parsed document alive. It excludes the original string and
includes PackedJson's immutable copy. Peak parsing memory and process
RSS are outside this measurement. The history rows below use a smaller
document and exclude the initial representation.

```sh
nim r -d:release --mm:atomicArc --threads:on benchmarks/bjsonutils.nim memory
```

### Timing impact of four initial slots

On the 256-row document, typed encoding took 13.7% less time on arm64
and 11.0% less on amd64 compared with `6123e63`. Decoding changed by
less than 1%. These medians use eight alternating runs of 400 operations
after two warmups per build.

## Full suite with atomicArc

- The standard library uses `std/json` for the mutable tree and
  `std/jsonutils` for typed conversions.
- [JsonValue](../../src/thetos/jsonutils.nim) stores objects in TrieMap,
  arrays in FlexVec and strings in ImmStr.
- [PackedJson](../packed_json.md) retains the source text and scans it on
  lookup. Typed conversion passes through JsonValue, including rendering
  and validation for encode and parsing for decode.

Results at `c7d825d` use the 256-row document (31,129 bytes). Percentages
show the change in time or retained memory relative to the Nim stdlib.
**Negative means less time or memory.** Each timing is the median of
three runs, each taking the best of seven rounds of 500 operations.

### Apple M3 Pro, macOS arm64

| Operation | PackedJson | JsonValue | Nim stdlib |
|---|---:|---:|---:|
| Typed encode | 188.804 µs (+143.1%) | 46.612 µs (−40.0%) | 77.665 µs |
| Typed decode | 268.214 µs (+249.6%) | 33.119 µs (−56.8%) | 76.719 µs |
| Parse JSON | 56.928 µs (−77.0%) | 231.799 µs (−6.4%) | 247.596 µs |
| Render JSON | 0.567 µs (−99.5%) | 74.703 µs (−37.3%) | 119.053 µs |
| Parse, read one ID and render | 97.876 µs (−73.5%) | 306.074 µs (−17.1%) | 369.252 µs |
| Edit current document | 53.030 µs (+108,124%) | 0.048 µs (−2.0%) | 0.049 µs |
| Edit and retain a snapshot | 53.574 µs (−46.1%) | 0.458 µs (−99.5%) | 99.316 µs |
| Memory for 500 retained edits | 0.53 MiB (−99.6%) | 0.99 MiB (−99.2%) | 130.12 MiB |

### AMD Ryzen 7 8745HS, FreeBSD amd64

| Operation | PackedJson | JsonValue | Nim stdlib |
|---|---:|---:|---:|
| Typed encode | 154.573 µs (+161.5%) | 55.411 µs (−6.3%) | 59.121 µs |
| Typed decode | 257.021 µs (+345.2%) | 30.646 µs (−46.9%) | 57.728 µs |
| Parse JSON | 37.258 µs (−83.8%) | 225.225 µs (−1.8%) | 229.401 µs |
| Render JSON | 0.546 µs (−99.4%) | 61.833 µs (−32.2%) | 91.231 µs |
| Parse, read one ID and render | 57.473 µs (−82.1%) | 287.965 µs (−10.4%) | 321.391 µs |
| Edit current document | 42.089 µs (+100,112%) | 0.041 µs (−2.4%) | 0.042 µs |
| Edit and retain a snapshot | 42.500 µs (−61.5%) | 0.486 µs (−99.6%) | 110.308 µs |
| Memory for 500 retained edits | 0.53 MiB (−99.6%) | 0.99 MiB (−99.2%) | 130.12 MiB |

## ORC and ARC on arm64

These runs used the first optimization pass at `29a80c0`.

| Operation | ORC stdlib | ORC JsonValue | ARC stdlib | ARC JsonValue |
|---|---:|---:|---:|---:|
| Typed encode | 70.02 µs | 58.66 µs | 77.08 µs | 59.59 µs |
| Typed decode | 73.45 µs | 38.89 µs | 72.04 µs | 40.23 µs |
| Parse JSON | 246.34 µs | 233.49 µs | 251.07 µs | 234.77 µs |
| Render JSON | 118.91 µs | 72.58 µs | 120.97 µs | 73.46 µs |
| Parse, read one ID and render | 366.80 µs | 306.75 µs | 374.20 µs | 310.74 µs |
| Edit current document | 0.051 µs | 0.050 µs | 0.053 µs | 0.051 µs |
| Edit and retain a snapshot | 87.80 µs | 0.461 µs | 97.05 µs | 0.460 µs |
| Memory for 500 retained edits | 130.12 MiB | 0.99 MiB | 130.12 MiB | 0.99 MiB |

## Method

All builds used Nim 2.4.4, Clang, `-d:release --threads:on` and Nim's
default allocator. macOS 15.7.9 used Apple Clang 17. FreeBSD
15.1-RELEASE-p1 used Clang 19.1.7 pinned to logical CPU 2 for the runs.

Full-suite results are medians of three invocations. Each invocation
reports the fastest of seven rounds of 500 operations in the same binary.
Each round calls `GC_fullCollect()` before timing and again after
the round's locals leave scope. Forwarding reads row 127's ID.

The edit workloads replace one ID per operation. Current-document edits
can mutate uniquely owned tree nodes. To retain previous versions,
the stdlib deep-copies each tree before editing. JsonValue uses `setPath`
and PackedJson uses `replacePath`. History time includes releasing the
versions. Memory is the increase in `getOccupiedMem()` with all 501
versions alive, excluding the initial document.

## Reproducing

Run the benchmark from the repository root. Selecting an operation runs
just that workload once. [Benchmark program](../../benchmarks/bjsonutils.nim)

```sh
nim r -d:release benchmarks/bjsonutils.nim
nim r -d:release benchmarks/bjsonutils.nim history 500
```

On FreeBSD, compile with Clang and pin the process to one CPU.

```sh
nim c -d:release --cc:clang --skipUserCfg:on -o:/tmp/bjsonutils benchmarks/bjsonutils.nim
cpuset -l 2 /tmp/bjsonutils
```

Sample the persistent parsing workload on macOS.

```sh
nim c -d:release --debugger:native -o:/tmp/bjsonutils benchmarks/bjsonutils.nim
/tmp/bjsonutils parse 30000 &
sample "$!" 2 1 -file /tmp/json-parse-sample.txt
```
