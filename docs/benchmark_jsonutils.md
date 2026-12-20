# JSON benchmarks on arm64 and amd64

The benchmark converts a Nim `Document` with 256 rows to and from JSON.
The 31,129-byte input includes integers, floats, booleans, arrays, escaped
quotes and multibyte UTF-8. Each typed operation converts the entire document.

## Typed JsonValue improvements

These measurements compare `331bac9` with `29a80c0` using atomicArc.
Encoding fixed objects and named tuples now preallocates the root of
each field map using the type's field names. Decoding holds the map
once and borrows each field across nested conversions.

| Operation | Host | Before | After | Time saved |
|---|---|---:|---:|---:|
| Encode | arm64 | 88.01 µs | 61.42 µs | 30.2% |
| Decode | arm64 | 61.50 µs | 40.78 µs | 33.7% |
| Encode | amd64 | 92.74 µs | 63.73 µs | 31.3% |
| Decode | amd64 | 69.43 µs | 37.43 µs | 46.1% |

Each cell is a median of ten invocations after three warmups. Builds
alternated order and ran `encode 1000` or `decode 1000` separately.
The full suite below uses a different sampling method.

## Full suite with atomicArc

- The standard library uses `std/json` for the mutable tree and
  `std/jsonutils` for typed conversions.
- [JsonValue](../src/thetos/jsonutils.nim) stores objects in TrieMap,
  arrays in FlexVec and strings in ImmStr.
- [PackedJson](packed_json.md) retains the source text and scans it on
  lookup. Typed conversion passes through JsonValue, including rendering
  and validation for encode and parsing for decode.

### Apple M3 Pro, macOS arm64

| Operation | Stdlib | JsonValue | PackedJson |
|---|---:|---:|---:|
| Typed encode | 76.95 µs | 57.95 µs | 190.31 µs |
| Typed decode | 71.78 µs | 40.36 µs | 273.74 µs |
| Parse JSON | 247.15 µs | 228.74 µs | 56.61 µs |
| Render JSON | 118.09 µs | 73.11 µs | 0.526 µs |
| Parse, read one ID and render | 369.60 µs | 305.53 µs | 92.95 µs |
| Edit current document | 0.056 µs | 0.048 µs | 53.66 µs |
| Edit and retain a snapshot | 96.73 µs | 0.460 µs | 53.23 µs |
| Memory for 500 retained edits | 130.12 MiB | 0.99 MiB | 0.53 MiB |

### AMD Ryzen 7 8745HS, FreeBSD amd64

| Operation | Stdlib | JsonValue | PackedJson |
|---|---:|---:|---:|
| Typed encode | 58.62 µs | 63.69 µs | 164.36 µs |
| Typed decode | 59.09 µs | 37.43 µs | 271.63 µs |
| Parse JSON | 234.58 µs | 232.70 µs | 37.83 µs |
| Render JSON | 90.92 µs | 62.61 µs | 0.545 µs |
| Parse, read one ID and render | 326.97 µs | 295.36 µs | 58.07 µs |
| Edit current document | 0.042 µs | 0.044 µs | 41.19 µs |
| Edit and retain a snapshot | 110.64 µs | 0.499 µs | 42.98 µs |
| Memory for 500 retained edits | 130.12 MiB | 0.99 MiB | 0.53 MiB |

## ORC and ARC on arm64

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
just that workload once. [Benchmark program](../benchmarks/bjsonutils.nim)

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
