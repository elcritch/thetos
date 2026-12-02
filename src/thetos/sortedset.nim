## Persistent comparison-ordered set with logarithmic lookup and edits.
## Order-equivalent items share one entry. Iteration and inclusive range
## scans visit a snapshot in ascending order.

runnableExamples:
  import std/options
  let s = toSortedSet([9, 2, 4, 2])
  assert s.len == 3 and s.lowerBound(3).get == 4
  var window: seq[int]
  for x in s.itemsBetween(2, 4):
    window.add(x)
  assert window == @[2, 4]

when defined(nimony):
  {.feature: "untyped", feature: "lenientnils".}

import std/[hashes, options]
when defined(nimony):
  from ./private/nimonybox import nonEmptyBoxValue
from ./box import Box, box, isEmpty, `[]`
import ./private/core
include ./private/compat2

include ./private/sortedtreeimpl
include ./private/sortedsetimpl
