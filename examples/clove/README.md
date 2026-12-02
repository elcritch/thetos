# Clove

Clove reads a subset of Clojure into source forms backed by Thetos
`TrieVec` and `ImmStr`. `readForms` returns the top-level forms in source order.

```nim
import examples/clove/reader

let forms = readForms("""
  (let [before {:hits [1 2]}
        after (assoc before :hits (conj (:hits before) 3))]
    [(:hits before) (:hits after)])
  """, "sharing.clj")

let bindings = forms[0].elements[1].elements
let firstHit = bindings[1].entries[0].value.elements[0]
doAssert firstHit.integer == 1
```

Save this snippet in the repository root and run it with
`nim r --path:src your_file.nim`. Run the reader tests with
`nim r tests/tclovereader.nim`.

The demo reads `nil`, booleans, signed decimal `int64` values, strings, symbols,
keywords, lists, vectors, maps, and sets. It skips ASCII whitespace, commas, and
semicolon comments. A quote such as `'x` expands to `(quote x)`. Strings
support escaped double quotes and backslashes, `\b`, `\f`, `\n`, `\r`,
`\t`, and `\uXXXX` Unicode escapes.

Lists, vectors, and sets store their member forms in `elements`. Maps store
their key/value forms in `entries`. Map pairs and set members retain source
order and repeated forms so that evaluation can determine their meaning.
Keyword text omits its leading colon.

Form spans record zero-based byte offsets and one-based lines and byte columns.
Each span ends immediately after the form. Invalid input raises a
`ReaderError` with the source name and the position of the error.
