# TrieMap insertion and deletion

Building a 10,000-entry `TrieMap[ImmStr, ImmStr]` took **22% less time**
after changing how the CHAMP trie grows and shrinks nodes. JSON encoding
also benefited because each record builds a small map of fields.

The macOS `sample` profile of `btriemap strings 2800` showed that
`ImmStr` move, reset and destruction hooks accounted for 607 of 1,956
top-of-stack samples (31%). After the change they accounted for 243 of
1,645 (15%). Insertion now walks down the trie iteratively. When a node
has one owner and its child layout stays the same, the trie transfers the
two ranges around the edited slot directly into new storage. Shared nodes
still copy entries and retain children so older versions remain valid.

## Results

The baseline was `5f2e913`. Both versions used the same benchmark sources
on an Apple M3 Pro running macOS 15.7.9, Nim 2.2.12, `--mm:atomicArc`
and `--threads:on`. Times are median wall times for the whole command
over 10 runs after three warmups. The last column compares median retired
instruction counts. Each map round processes 10,000 keys. Each JSON
round processes one 31,129-byte document with 256 rows.

| Benchmark | Rounds | Before (ms) | After (ms) | Time change | Instruction change |
|---|---:|---:|---:|---:|---:|
| Map build with cached `ImmStr` keys and values | 170 | 153.80 | 119.64 | −22.2% | −29.6% |
| Map build with integers | 220 | 136.53 | 126.37 | −7.4% | −3.1% |
| Update all integer keys in one copy | 380 | 123.35 | 113.77 | −7.8% | −6.8% |
| Update each key in a fresh copy | 40 | 135.49 | 129.46 | −4.5% | −3.3% |
| Delete all integer keys | 165 | 124.36 | 111.71 | −10.2% | −7.5% |
| Integer lookup | 800 | 114.92 | 115.54 | +0.5% | 0.0% |
| JSON encode | 1,500 | 145.12 | 122.53 | −15.6% | −13.1% |
| JSON parse | 560 | 139.71 | 130.92 | −6.3% | −4.6% |

Lookup, JSON decode and single-field JSON edits stayed within 1% in
both run orders. The benchmark programs also print timings for just the
operation, excluding process startup and input preparation.

## Reproduce

Run these commands from the repository root with Hyperfine 2.0 and Nim
2.2.12. The script uses a temporary copy of the baseline sources.
Hyperfine prints means and writes medians to the JSON summaries.

```sh
out=$(mktemp -d)
git archive 5f2e913 src config.nims | tar -x -C "$out"
cp -R benchmarks "$out/"
for bench in btriemap bjsonutils; do
  nim c -d:release --debuginfo:on --linedir:on -o:"$out/$bench-before" "$out/benchmarks/$bench.nim"
  nim c -d:release --debuginfo:on --linedir:on -o:"$out/$bench-after" "benchmarks/$bench.nim"
done
hyperfine --warmup 3 --runs 10 --metrics time_wall_clock,instructions \
  --export-json "$out/strings.json" \
  "$out/btriemap-before strings 170" "$out/btriemap-after strings 170"
hyperfine --warmup 3 --runs 10 --metrics time_wall_clock,instructions \
  --export-json "$out/encode.json" \
  "$out/bjsonutils-before encode 1500" "$out/bjsonutils-after encode 1500"
echo "$out"
```
