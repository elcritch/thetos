## Persistent multiset backed by a CHAMP hash map.
##
## A `TrieBag[T]` stores one positive count for each distinct item. Copying a
## bag takes O(1). An update shares the other branches with earlier versions.
## Items need `hash` and `==` and follow the thread-safety rules of `TrieMap`.

runnableExamples:
  var fruit = toTrieBag(["pear", "lime", "pear"])
  let stock = fruit.insert("lime", 2)
  fruit.del("pear")
  assert fruit.count("pear") == 1
  assert stock.count("pear") == 2 and stock.count("lime") == 3
  assert stock.len == 5 and stock.keyCount == 2

when defined(nimony):
  {.feature: "untyped", feature: "lenientnils".}

import std/hashes
import ./triemap
when defined(nimony):
  from ./private/nimonytriemap import findWritableValue
else:
  from ./triemap {.all.} as maps import findWritableValue
from ./private/core import raiseOverflow, resetOnError

include ./private/compat2
include ./private/triebagimpl
