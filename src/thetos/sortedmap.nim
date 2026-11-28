## Persistent comparison-ordered map with logarithmic lookup and edits.
## An inclusive `pairsBetween` scan seeks to its lower bound and then
## walks a snapshot in ascending order. Keys supply a strict weak order
## through `<`. Equivalent keys share one entry and retain their first
## stored representative.

runnableExamples:
  import std/options
  let events = toSortedMap({30: "late", 10: "early"})
  let filled = events.put(20, "middle")
  assert filled.lowerBound(15).get.key == 20
  var window: seq[string]
  for time, event in filled.pairsBetween(10, 20):
    window.add(event)
  assert window == @["early", "middle"]

import std/[hashes, options]
from ./box import Box, box, isEmpty, `[]`
import ./private/core

include ./private/sortedtreeimpl
include ./private/sortedmapimpl
