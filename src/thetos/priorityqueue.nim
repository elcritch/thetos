## Persistent min-priority queues with a structural meld operation.
##
## A `PriorityQueue[T]` is a weight-biased leftist heap. The minimum is
## available in O(1). Melding heaps of sizes n and m takes
## O(log(n + 1) + log(m + 1)) comparisons and shares untouched subtrees.
## Items need a strict weak ordering through `<`. Ties can be removed in
## any order.

runnableExamples:
  var jobs = toPriorityQueue([8, 1, 5])
  let snapshot = jobs
  jobs.push(2)
  assert jobs.pop() == 1 and jobs.peek == 2
  let merged = snapshot.meld(toPriorityQueue([0, 3]))
  assert merged.len == 5 and merged.peek == 0 and snapshot.peek == 1

when defined(nimony):
  {.feature: "untyped", feature: "lenientnils".}

import std/[hashes, options]
import ./private/core

type RcCount = DefaultRc

include ./private/compat2
include ./private/priorityqueueimpl
