{.feature: "untyped", feature: "lenientnils".}
import std/[bitops, hashes, options]
import ../immstr
import ./core
include ./compat2
export DiffKind
type RcCount = DefaultRc
const privateTrieMapModule = true
include ./champimpl
include ./triemapimpl

proc findWritableValue*[K, V, Q](m: var TrieMap[K, V], key: Q): ptr V {.inline.} =
  findWritableValueImpl(m, key)
