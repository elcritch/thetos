## An immutable vector with flat, contiguous storage.
##
## Copying an `ImmVec[T]` shares the storage in O(1). Indexing takes O(1), and
## converting a uniquely owned sequence can reuse its buffer.
## With threads enabled, copies can cross threads when their items are safe
## to share.

when defined(nimony):
  {.feature: "untyped".}

import std/hashes
import ./box
from ./private/runtime import raiseIndex
include ./private/compat2

when defined(nimony):
  from ./private/nimonybox import nonEmptyBoxValue

type ImmVec*[T] = object ## A fixed-length immutable vector. The default value is empty.
  storage: Box[seq[T]]

proc toImmVec*[T](items: sink seq[T]): ImmVec[T] =
  ## Freeze a sequence as an immutable vector.
  if items.len == 0:
    result = ImmVec[T]()
  else:
    result = ImmVec[T](storage: box(items))

proc toImmVec*[T](items: openArray[T]): ImmVec[T] =
  ## Copy the items into an immutable vector.
  result = toImmVec(@items)

template elements[T](storage: Box[seq[T]]): untyped =
  when defined(nimony):
    nonEmptyBoxValue(storage)
  else:
    storage[]

proc len*[T](vec: ImmVec[T]): int {.inline.} =
  if vec.storage.isEmpty: 0 else: vec.storage.elements.len

proc `[]`*[T](vec: ImmVec[T], index: int): lent T {.inline.} =
  if vec.storage.isEmpty:
    raiseIndex(index, 0)
  vec.storage.elements[index]

proc `[]`*[T](vec: ImmVec[T], index: BackwardsIndex): lent T {.inline.} =
  let length = vec.len
  let offset = int(index)
  if offset <= 0 or offset > length:
    raiseIndex(offset, length)
  vec[length - offset]

iterator items*[T](vec: ImmVec[T]): lent T {.canHaveSideEffects.} =
  let storage = `=dup`(vec.storage) # retain the snapshot if the source is rebound
  if not storage.isEmpty:
    for item in storage.elements:
      yield item

iterator pairs*[T](vec: ImmVec[T]): tuple[index: int, value: T] {.canHaveSideEffects.} =
  var index = 0
  for item in vec:
    yield (index, item)
    inc index

proc `==`*[T](a, b: ImmVec[T]): bool =
  a.storage == b.storage

proc hash*[T](vec: ImmVec[T]): Hash =
  var h: Hash = 0
  for item in vec:
    h = h !& hash(item)
  !$h
