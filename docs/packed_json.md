# Packed JSON for Thetos

Import `thetos/unstable/packedjson` to validate a document, read a few fields and
forward the original bytes with selected values replaced. This experimental
API preserves whitespace, duplicate keys, escapes and number spelling.

```nim
import thetos/jsonutils
import thetos/unstable/packedjson

let before = parsePackedJson("""{ "id": 7, "tags": ["a","b"] }""")
let saved = before["tags"][1]
let after = before.replacePath(("id",), toJson(1200))
assert saved.getStr == "b"
assert before["id"].getInt == 7
assert $after == """{ "id": 1200, "tags": ["a","b"] }"""
```

## Reading and ownership

`parsePackedJson` accepts an `ImmStr` by sharing its bytes. It copies a
Nim string or character array once into immutable storage. The parser
requires one complete JSON value, checks UTF-8 and surrogate pairs, and
raises `JsonParsingError` on malformed input. Like `parseJsonValue`, it
limits container depth to 1,000 with the root at depth zero.

- `$doc` includes outer whitespace. `doc.root.rawJson` excludes it. The
  default document and default value both represent JSON null.
- `doc["key"]` and `doc[0]` return a `PackedValue`. Missing keys raise
  `KeyError`, invalid array indexes raise `IndexDefect`, and the wrong
  container kind raises `ValueError`. Import `std/options` and use
  `get` for an optional result. A present null still returns `some`.
- `items` visits array elements. `pairs` visits every object member in
  source order. Both operate on a value, including `doc.root`. Lookup
  and replacement select the last matching decoded key, so `"id"` and
  `"\u0069d"` count as the same key.
- `kind` reports the lexical JSON kind. `getInt` raises `ValueError` if
  the literal exceeds `BiggestInt`. Use `rawJson` to keep its spelling.
  `getFloat` accepts either number kind. `getBool` and `getStr` decode
  their respective types. `getStrSlice` returns a shared slice for an
  unescaped string in one piece.
- `toJsonValue` parses the selected subtree into the existing persistent
  tree. This conversion collapses duplicate keys and loses formatting.

A view keeps its entire version alive. Call `value.detach` to copy just
that value into an independent document. An `ImmStrSlice` retains its
backing allocation even if the slice is small.

## Editing and output

`replacePath` takes a tuple of string keys and integer indexes. Use
`("key",)` for one step and `()` to replace the root. Every step must
exist. Pass a `JsonValue` for encoding or a `PackedValue` to share a
validated fragment. For example, `doc.replacePath(("a",), doc["b"])`
copies the spelling of the value at `b`. A string passed through
`toJson` becomes a quoted JSON string. The combined depth is checked
before the new document is returned.

The backing tree is a `MeasuredVec[ImmStrSlice, int]` with cumulative
byte lengths. A new parsed document has one piece. An edit splits the
pieces around the selected span and splices in the replacement. Old
views retain their original byte offsets. `pieceCount` reports how many
slices are live in the current document. Iterate `doc.chunks` to write
the slices in order without building one large string. Use `doc.compact`
to copy the complete text into a single piece and release unused storage
once older owners go away.

## One edit in pictures

All ranges are zero-based, half-open byte offsets. Quotes belong to a
string's range. Whitespace outside a value belongs to the surrounding text.

```text
v0    {"id":7,"tags":["a","b"]}
v1    {"id":1200,"tags":["a","b"]}

      value       v0          v1
      id          [6, 7)      [6, 10)
      tags        [15, 24)    [18, 27)
      tags[1]     [20, 23)    [23, 26)

      v0 pieces   [ original 0..<25 ]
      v1 pieces   [ original 0..<6 ][ "1200" ][ original 7..<25 ]
      byte count          6              4             18
```

The suffix moved three bytes **in the document**. Its location **in the
original allocation** stayed the same. A saved view of `v0["tags"][1]`
still reads `"b"` at byte 20. A fresh lookup in `v1` finds it at byte 23.
There is no list of downstream offsets to rewrite.

## Performance

See [JSON benchmarks](benchmarks/benchmark_jsonutils.md) for AMD64 results and
memory retained by a single 16,384-row document.

The tree indexes byte offsets. It has no index of JSON keys or array
elements. Looking up an object member scans the whole object to resolve
duplicates. Array access scans preceding elements. Bind a view once and
iterate it to avoid quadratic work from repeated indexing.

Run `nim r -d:release benchmarks/bjsonutils.nim all 500` with Nim 2.4.4,
Clang, atomicArc and threads on.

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

The standard library column uses `std/json` for the tree and `std/jsonutils`
for typed conversion. Packed JSON currently converts via `JsonValue`.
Encoding includes rendering the tree and validating the resulting text.
Decoding includes parsing the selected text into a tree.

Packed rendering copies retained bytes directly. Repeated edits spend
most of their time finding the path. For frequent edits, use the
persistent tree. Without history, both trees can update in place.
To keep previous versions, the mutable standard library tree uses a
deep copy before each edit. The history measurement includes the sequence
of versions and excludes the initial document.
