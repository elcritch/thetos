## Immutable boxed value, after `immer::box`.
##
## `Box[T]` holds one heap-allocated `T` shared between copies through an
## atomic reference count. Copying a box is O(1), and boxes can cross
## threads without locks. Use it to share a large value cheaply or to give a
## value a stable identity.

runnableExamples:
  let a = box(@[1, 2, 3])
  proc appendFour(s: seq[int]): seq[int] =
    s & 4

  let b = a.update(appendFour)
  assert a[] == @[1, 2, 3]
  assert b[] == @[1, 2, 3, 4]

when defined(nimony):
  import ./private/nimonybox
  export nimonybox except writableBox, nonEmptyBoxValue
else:
  import std/[hashes, macros, options]
  import ./private/core
  include ./private/compat2
  type RcCount = DefaultRc
  include ./private/boximpl
