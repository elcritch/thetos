## Persistent hash map with insertion-ordered traversal.
##
## Replacing a value keeps its original key and position. Deleting a key and
## inserting it again appends it. Equality and hashing include insertion order.
## Keys need `hash` and `==`. Copies share the hash index and ordered entries
## in O(1), with the same thread-sharing contract as `TrieMap`.

runnableExamples:
  import std/sequtils

  let tasks = toOrderedMap({"build": 1, "test": 2})
  let retry = tasks.put("build", 3)
  assert toSeq(retry.values) == @[3, 2]
  assert toSeq(retry.erase("build").put("build", 4).keys) == @["test", "build"]
  assert tasks["build"] == 1

import std/[hashes, options]
import ./[triemap, trievec]
import ./private/core

include ./private/orderedmapimpl
