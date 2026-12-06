## An immutable vector with flat, contiguous storage.
##
## Copying an `ImmVec[T]` shares the storage in O(1). Indexing takes O(1). The
## length and the items share one allocation, so reading an item follows one
## pointer, and a moved sequence's items move in without being copied.
## With threads enabled, copies can cross threads when their items are safe
## to share.

when defined(nimony):
  {.feature: "untyped", feature: "lenientnils".}

import std/hashes
import ./private/core
include ./private/compat2

type
  ImmVecNode[T] = object
    rc*: DefaultRc # exported for the generic refcount helpers in core
    len: int ## Items initialized so far; all of them once built.

  ImmVec*[T] = object ## A fixed-length immutable vector. The default value is empty.
    node: ptr ImmVecNode[T]

template itemsOffset(T: typedesc): int =
  alignUp(sizeof(ImmVecNode[T]), alignof(T))

template nodeAlignment(T: typedesc): int =
  max(alignof(ImmVecNode[T]), alignof(T))

func itemArray[T](n: ptr ImmVecNode[T]): ptr UncheckedArray[T] {.inline.} =
  cast[ptr UncheckedArray[T]](cast[uint](n) + uint(itemsOffset(T)))

proc `=destroy`*[T](vec: ImmVec[T]) =
  let n = vec.node
  if n != nil and dropRef(n):
    let items = n.itemArray
    for i in 0 ..< n.len:
      destroyStored(items[i])
    freeAlignedRaw(n, nodeAlignment(T))

proc `=wasMoved`*[T](vec: var ImmVec[T]) =
  vec.node = nil

proc `=dup`*[T](vec: ImmVec[T]): ImmVec[T] =
  if vec.node != nil:
    retain(vec.node)
  ImmVec[T](node: vec.node)

proc `=copy`*[T](dst: var ImmVec[T], src: ImmVec[T]) =
  if src.node != nil:
    retain(src.node)
  `=destroy`(dst)
  dst.node = src.node

proc newImmVec[T](capacity: int): ImmVec[T] =
  # The memory is zeroed, so assigning into a slot destroys nothing.
  let n = cast[ptr ImmVecNode[T]](allocAlignedRaw(
    itemsOffset(T) + capacity * sizeof(T), nodeAlignment(T)
  ))
  initRc(n)
  ImmVec[T](node: n)

proc toImmVec*[T](items: sink seq[T]): ImmVec[T] =
  ## Freeze a sequence as an immutable vector. The items move into one
  ## allocation with the vector's length, so the sequence's spare capacity
  ## is not kept.
  if items.len == 0:
    return ImmVec[T]()
  result = newImmVec[T](items.len)
  let n = result.node
  let slots = n.itemArray
  for i in 0 ..< items.len:
    slots[i] = move(items[i])
    inc n.len

proc toImmVec*[T](items: openArray[T]): ImmVec[T] =
  ## Copy the items into an immutable vector.
  if items.len == 0:
    return ImmVec[T]()
  result = newImmVec[T](items.len)
  resetOnCopyError(T, result):
    let n = result.node
    let slots = n.itemArray
    for i in 0 ..< items.len:
      # Count the slot first so cleanup covers a copy that fails partway.
      inc n.len
      slots[i] = items[i]

proc len*[T](vec: ImmVec[T]): int {.inline.} =
  if vec.node == nil: 0 else: vec.node.len

proc `[]`*[T](vec: ImmVec[T], index: int): lent T {.inline.} =
  let length = vec.len
  if cast[uint](index) >= uint(length):
    raiseIndex(index, length)
  vec.node.itemArray[index]

proc `[]`*[T](vec: ImmVec[T], index: BackwardsIndex): lent T {.inline.} =
  let length = vec.len
  let offset = int(index)
  if offset <= 0 or offset > length:
    raiseIndex(offset, length)
  vec[length - offset]

proc sameVec*[T](a, b: ImmVec[T]): bool {.inline.} =
  ## True when `a` and `b` share one allocation, or are both empty.
  a.node == b.node

iterator items*[T](vec: ImmVec[T]): lent T {.canHaveSideEffects.} =
  let keep = vec # retain the snapshot if the source is rebound
  for i in 0 ..< keep.len:
    yield keep.node.itemArray[i]

iterator pairs*[T](vec: ImmVec[T]): tuple[index: int, value: T] {.canHaveSideEffects.} =
  let keep = vec
  for i in 0 ..< keep.len:
    yield (i, keep.node.itemArray[i])

proc `==`*[T](a, b: ImmVec[T]): bool =
  mixin `==`
  if a.node == b.node:
    return true
  if a.len != b.len:
    return false
  for i in 0 ..< a.len:
    if not (a.node.itemArray[i] == b.node.itemArray[i]):
      return false
  true

proc hash*[T](vec: ImmVec[T]): Hash =
  mixin hash
  var h: Hash = 0
  for item in vec:
    h = h !& hash(item)
  !$h
