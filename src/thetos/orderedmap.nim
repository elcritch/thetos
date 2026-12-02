## Persistent hash map with insertion-ordered traversal.
##
## Replacing a value keeps its original key and position. Deleting a key and
## inserting it again appends it. Equality and hashing include insertion order.
## Keys need `hash` and `==`. Copies share the hash index and ordered entries
## in O(1), with the same thread-sharing contract as `TrieMap`.

runnableExamples:
  let tasks = toOrderedMap({"build": 1, "test": 2})
  let retry = tasks.put("build", 3)
  var order: seq[string] = @[]
  for key in retry.erase("build").put("build", 4).keys:
    order.add key
  assert order == @["test", "build"]
  assert tasks.getOrDefault("build") == 1

when defined(nimony):
  {.feature: "untyped", feature: "lenientnils".}

import std/[hashes, options]
import ./[triemap, trievec]
import ./private/core
include ./private/compat2

include ./private/orderedmapimpl
