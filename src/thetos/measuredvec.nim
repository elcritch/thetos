## A persistent vector that keeps running totals of a measure of its items.
##
## Each item has a measure, computed once when it is added by a `measure`
## proc that the caller defines for the item type. The measure type needs an
## associative `+` (the tree regroups sums as it rebalances), and
## `default(M)` must be its zero; an object of byte, line or
## character counts is typical. Every subtree caches its item count and total
## measure, so besides O(log n) indexing and editing, a `MeasuredVec` finds
## the total before any index, and the first index where a running total
## reaches a target, in O(log n).
##
## That makes it suited to lists of chunks, such as the pieces of a document,
## where a position inside the whole (a byte offset, a line, a scroll offset)
## must map to a chunk and back. Copies are O(1) and share structure, and
## edits copy only the O(log n) nodes on their paths, so earlier versions stay
## valid and can be read from other threads.
##
## Items are kept in a join-based AVL tree: `splice`, `take`, `drop` and
## concatenation split and join trees in O(log n), plus the cost of building
## any new items.

when not defined(nimony):
  # Nimony cannot resolve the example's local `+` through `mixin`.
  runnableExamples:
    import std/strutils

    type Size = object
      bytes, lines: int

    proc `+`(a, b: Size): Size =
      Size(bytes: a.bytes + b.bytes, lines: a.lines + b.lines)

    proc measure(text: string): Size =
      Size(bytes: text.len, lines: text.count('\n'))

    var pieces = toMeasuredVec[string, Size](["one\n", "two\nthree\n", "four"])
    assert pieces.total == Size(bytes: 18, lines: 3)
    assert pieces.sumBefore(2).bytes == 14
    # The piece holding byte 6, and the byte where that piece starts.
    let found = pieces.seek(
      proc(sum: Size): bool =
        sum.bytes > 6
    )
    assert found.index == 1 and found.before.bytes == 4
    pieces = pieces.splice(1, 1, ["2\n"])
    assert pieces.total.lines == 2 and pieces[1] == "2\n"

when defined(nimony):
  {.feature: "untyped", feature: "lenientnils".}

import ./box
from ./private/core import ownedCopy
from ./private/runtime import raiseIndex
include ./private/compat2

when defined(nimony):
  from ./private/nimonybox import nonEmptyBoxValue

type
  MeasuredEntry[T, M] = object
    item: T
    measure: M

  MeasuredNode[T, M] = object
    entry: Box[MeasuredEntry[T, M]]
    left, right: Box[MeasuredNode[T, M]]
    height: int
    count: int
    total: M

  MeasuredLink[T, M] = Box[MeasuredNode[T, M]]

  MeasuredVec*[T, M] = object
    ## A persistent vector with running totals of its items' measures.
    ## `default(MeasuredVec[T, M])` is empty.
    root: MeasuredLink[T, M]

proc nodeValue[T](link: Box[T]): lent T {.inline.} =
  # Callers have checked the link or follow a required child or entry.
  when defined(nimony):
    nonEmptyBoxValue(link)
  else:
    link.unsafeGet()

proc linkHeight[T, M](link: MeasuredLink[T, M]): int {.inline.} =
  if link.isEmpty:
    0
  else:
    nodeValue(link).height

proc linkCount[T, M](link: MeasuredLink[T, M]): int {.inline.} =
  if link.isEmpty:
    0
  else:
    nodeValue(link).count

proc linkTotal[T, M](link: MeasuredLink[T, M]): M {.inline.} =
  if link.isEmpty:
    default(M)
  else:
    nodeValue(link).total

proc newEntry[T, M](item: sink T): Box[MeasuredEntry[T, M]] =
  mixin measure
  var entry = MeasuredEntry[T, M]()
  entry.measure = measure(item)
  entry.item = item
  box(move(entry))

proc branch[T, M](
    entry: Box[MeasuredEntry[T, M]], left, right: MeasuredLink[T, M]
): MeasuredLink[T, M] =
  mixin `+`
  var node = MeasuredNode[T, M]()
  node.height = 1 + max(linkHeight(left), linkHeight(right))
  node.count = linkCount(left) + 1 + linkCount(right)
  node.total = linkTotal(left) + nodeValue(entry).measure + linkTotal(right)
  node.entry = entry
  node.left = left
  node.right = right
  box(move(node))

proc balanced[T, M](
    entry: Box[MeasuredEntry[T, M]], left, right: MeasuredLink[T, M]
): MeasuredLink[T, M] =
  # The two sides differ in height by at most two. Restore the AVL invariant
  # with a single or double rotation.
  let delta = linkHeight(left) - linkHeight(right)
  if delta > 1:
    let a {.cursor.} = nodeValue(left)
    if linkHeight(a.left) >= linkHeight(a.right):
      return branch(a.entry, a.left, branch(entry, a.right, right))
    let pivot {.cursor.} = nodeValue(a.right)
    return branch(
      pivot.entry,
      branch(a.entry, a.left, pivot.left),
      branch(entry, pivot.right, right),
    )
  if delta < -1:
    let b {.cursor.} = nodeValue(right)
    if linkHeight(b.right) >= linkHeight(b.left):
      return branch(b.entry, branch(entry, left, b.left), b.right)
    let pivot {.cursor.} = nodeValue(b.left)
    return branch(
      pivot.entry,
      branch(entry, left, pivot.left),
      branch(b.entry, pivot.right, b.right),
    )
  branch(entry, left, right)

proc join[T, M](
    left: MeasuredLink[T, M], entry: Box[MeasuredEntry[T, M]], right: MeasuredLink[T, M]
): MeasuredLink[T, M] =
  ## All of `left`, then `entry`, then all of `right`, for trees of any heights.
  let
    leftHeight = linkHeight(left)
    rightHeight = linkHeight(right)
  if leftHeight > rightHeight + 1:
    let node {.cursor.} = nodeValue(left)
    return balanced(node.entry, node.left, join(node.right, entry, right))
  if rightHeight > leftHeight + 1:
    let node {.cursor.} = nodeValue(right)
    return balanced(node.entry, join(left, entry, node.left), node.right)
  branch(entry, left, right)

proc splitLast[T, M](
    link: MeasuredLink[T, M], rest: var MeasuredLink[T, M]
): Box[MeasuredEntry[T, M]] =
  ## Remove the last entry of a non-empty tree, leaving the others in `rest`.
  let node {.cursor.} = nodeValue(link)
  if node.right.isEmpty:
    rest = node.left
    return node.entry
  var right = MeasuredLink[T, M]()
  result = splitLast(node.right, right)
  rest = join(node.left, node.entry, right)

proc concat[T, M](left, right: MeasuredLink[T, M]): MeasuredLink[T, M] =
  if left.isEmpty:
    return right
  if right.isEmpty:
    return left
  var rest = MeasuredLink[T, M]()
  let last = splitLast(left, rest)
  join(rest, last, right)

proc split[T, M](
    link: MeasuredLink[T, M], index: int, left, right: var MeasuredLink[T, M]
) =
  ## Split into the first `index` items and the rest.
  if link.isEmpty:
    left = MeasuredLink[T, M]()
    right = MeasuredLink[T, M]()
    return
  let node {.cursor.} = nodeValue(link)
  let leftCount = linkCount(node.left)
  if index <= leftCount:
    var inner = MeasuredLink[T, M]()
    split(node.left, index, left, inner)
    right = join(inner, node.entry, node.right)
  else:
    var inner = MeasuredLink[T, M]()
    split(node.right, index - leftCount - 1, inner, right)
    left = join(node.left, node.entry, inner)

proc build[T, M](items: openArray[T], first, last: int): MeasuredLink[T, M] =
  ## A balanced tree of `items[first ..< last]`.
  if first >= last:
    return MeasuredLink[T, M]()
  let middle = (first + last) div 2
  branch(
    newEntry[T, M](ownedCopy(items[middle])),
    build[T, M](items, first, middle),
    build[T, M](items, middle + 1, last),
  )

proc entryLink[T, M](
    link: MeasuredLink[T, M], index: int
): lent Box[MeasuredEntry[T, M]] =
  ## The entry at `index` of a non-empty tree. Each step returns a field of a
  ## node that the tree keeps alive, never a temporary.
  let leftCount = linkCount(nodeValue(link).left)
  if index == leftCount:
    return nodeValue(link).entry
  if index < leftCount:
    return entryLink(nodeValue(link).left, index)
  return entryLink(nodeValue(link).right, index - leftCount - 1)

proc replaceAt[T, M](
    link: MeasuredLink[T, M], index: int, entry: Box[MeasuredEntry[T, M]]
): MeasuredLink[T, M] =
  let node {.cursor.} = nodeValue(link)
  let leftCount = linkCount(node.left)
  if index < leftCount:
    branch(node.entry, replaceAt(node.left, index, entry), node.right)
  elif index == leftCount:
    branch(entry, node.left, node.right)
  else:
    branch(node.entry, node.left, replaceAt(node.right, index - leftCount - 1, entry))

proc initMeasuredVec*[T, M](): MeasuredVec[T, M] =
  MeasuredVec[T, M]()

proc toMeasuredVec*[T, M](items: openArray[T]): MeasuredVec[T, M] =
  ## A vector of copies of `items`, built balanced in O(n).
  MeasuredVec[T, M](root: build[T, M](items, 0, items.len))

proc len*[T, M](v: MeasuredVec[T, M]): int {.inline.} =
  linkCount(v.root)

proc high*[T, M](v: MeasuredVec[T, M]): int {.inline.} =
  v.len - 1

proc low*[T, M](v: MeasuredVec[T, M]): int {.inline.} =
  0

proc isEmpty*[T, M](v: MeasuredVec[T, M]): bool {.inline.} =
  v.root.isEmpty

proc total*[T, M](v: MeasuredVec[T, M]): M {.inline.} =
  ## The sum of all items' measures.
  linkTotal(v.root)

template checkIndex(v: untyped, index: int) =
  if index < 0 or index >= v.len:
    raiseIndex(index, v.len)

proc `[]`*[T, M](v: MeasuredVec[T, M], index: int): lent T =
  v.checkIndex(index)
  nodeValue(entryLink(v.root, index)).item

proc `[]`*[T, M](v: MeasuredVec[T, M], index: BackwardsIndex): lent T =
  v[v.len - int(index)]

proc measureAt*[T, M](v: MeasuredVec[T, M], index: int): M =
  ## The measure of the item at `index`, as computed when it was added.
  v.checkIndex(index)
  nodeValue(entryLink(v.root, index)).measure

proc sumBefore*[T, M](v: MeasuredVec[T, M], index: int): M =
  ## The total measure of the items before `index`, for `0 .. len`.
  mixin `+`
  if index < 0 or index > v.len:
    raiseIndex(index, v.len + 1)
  result = default(M)
  var remaining = index
  var link = v.root
  while remaining > 0:
    let node {.cursor.} = nodeValue(link)
    let leftCount = linkCount(node.left)
    if remaining <= leftCount:
      link = node.left
    else:
      result = result + linkTotal(node.left) + nodeValue(node.entry).measure
      remaining -= leftCount + 1
      link = node.right

template seekImpl(v, reached: untyped): untyped =
  mixin `+`
  var
    found = (index: 0, before: default(typeof(v.total)))
    link = v.root
  while not link.isEmpty:
    let node {.cursor.} = nodeValue(link)
    let throughLeft = found.before + linkTotal(node.left)
    if not node.left.isEmpty and reached(throughLeft):
      link = node.left
      continue
    let throughEntry = throughLeft + nodeValue(node.entry).measure
    found.index += linkCount(node.left)
    if reached(throughEntry):
      found.before = throughLeft
      return found
    found.before = throughEntry
    found.index += 1
    link = node.right
  found

when defined(nimony):
  proc seek*[T, M](
      v: MeasuredVec[T, M], reached: proc(sum: M): bool {.closure.}
  ): tuple[index: int, before: M] =
    ## The first index whose running total, through its own item, satisfies
    ## `reached`, and the total before it. `reached` must stay true once it
    ## becomes true as the total grows. Returns `(len, total)` when no item
    ## reaches it.
    seekImpl(v, reached)

else:
  proc seek*[T, M, F](v: MeasuredVec[T, M], reached: F): tuple[index: int, before: M] =
    ## The first index whose running total, through its own item, satisfies
    ## `reached`, and the total before it. `reached` must stay true once it
    ## becomes true as the total grows. Returns `(len, total)` when no item
    ## reaches it.
    seekImpl(v, reached)

proc add*[T, M](v: var MeasuredVec[T, M], item: sink T) =
  ## Appends `item`. O(log n).
  v.root = join(v.root, newEntry[T, M](item), MeasuredLink[T, M]())

proc add*[T, M](v: var MeasuredVec[T, M], other: MeasuredVec[T, M]) =
  ## Appends the items of `other`, sharing its structure. O(log n).
  v.root = concat(v.root, other.root)

proc `&`*[T, M](a, b: MeasuredVec[T, M]): MeasuredVec[T, M] =
  MeasuredVec[T, M](root: concat(a.root, b.root))

proc insert*[T, M](v: MeasuredVec[T, M], index: int, item: sink T): MeasuredVec[T, M] =
  ## Returns a vector with `item` inserted before `index`, for `0 .. len`.
  ## O(log n).
  if index < 0 or index > v.len:
    raiseIndex(index, v.len + 1)
  var left, right = MeasuredLink[T, M]()
  split(v.root, index, left, right)
  MeasuredVec[T, M](root: join(left, newEntry[T, M](item), right))

proc `[]=`*[T, M](v: var MeasuredVec[T, M], index: int, item: sink T) =
  ## Replaces the item at `index`, measuring it again. O(log n).
  v.checkIndex(index)
  v.root = replaceAt(v.root, index, newEntry[T, M](item))

proc take*[T, M](v: MeasuredVec[T, M], count: int): MeasuredVec[T, M] =
  ## The first `count` items, or all of them. O(log n).
  if count >= v.len:
    return v
  var left, right = MeasuredLink[T, M]()
  split(v.root, max(count, 0), left, right)
  MeasuredVec[T, M](root: left)

proc drop*[T, M](v: MeasuredVec[T, M], count: int): MeasuredVec[T, M] =
  ## All but the first `count` items. O(log n).
  if count <= 0:
    return v
  var left, right = MeasuredLink[T, M]()
  split(v.root, min(count, v.len), left, right)
  MeasuredVec[T, M](root: right)

proc splice*[T, M](
    v: MeasuredVec[T, M], first, count: int, items: MeasuredVec[T, M]
): MeasuredVec[T, M] =
  ## Returns a vector with the `count` items starting at `first` replaced by
  ## `items`, sharing the structure of both vectors. O(log n).
  if first < 0 or first > v.len:
    raiseIndex(first, v.len + 1)
  if count < 0 or count > v.len - first:
    raiseIndex(
      if count < 0:
        count
      else:
        v.len + 1,
      v.len + 1,
    )
  var before, rest, removed, after = MeasuredLink[T, M]()
  split(v.root, first, before, rest)
  split(rest, count, removed, after)
  MeasuredVec[T, M](root: concat(concat(before, items.root), after))

proc splice*[T, M](
    v: MeasuredVec[T, M], first, count: int, items: openArray[T]
): MeasuredVec[T, M] =
  ## Returns a vector with the `count` items starting at `first` replaced by
  ## copies of `items`. O(log n + items.len).
  v.splice(first, count, toMeasuredVec[T, M](items))

proc erase*[T, M](v: MeasuredVec[T, M], first: int, count = 1): MeasuredVec[T, M] =
  ## Returns a vector without the `count` items starting at `first`.
  ## O(log n).
  v.splice(first, count, MeasuredVec[T, M]())

iterator pairs*[T, M](v: MeasuredVec[T, M]): (int, T) {.canHaveSideEffects.} =
  # The stack keeps the visited nodes alive even if `v` is reassigned.
  var
    stack: seq[MeasuredLink[T, M]] = @[]
    link = v.root
    index = 0
  while not link.isEmpty or stack.len > 0:
    while not link.isEmpty:
      stack.add link
      link = nodeValue(link).left
    let top = stack.pop()
    yield (index, nodeValue(nodeValue(top).entry).item)
    inc index
    link = nodeValue(top).right

iterator items*[T, M](v: MeasuredVec[T, M]): T {.canHaveSideEffects.} =
  for _, item in v.pairs:
    yield item

proc `==`*[T, M](a, b: MeasuredVec[T, M]): bool =
  mixin `==`
  if sameBox(a.root, b.root):
    return true
  if a.len != b.len:
    return false
  var index = 0
  for item in a:
    if not (item == b[index]):
      return false
    inc index
  true

proc `$`*[T, M](v: MeasuredVec[T, M]): string =
  mixin `$`
  result = "["
  for index, item in v.pairs:
    if index > 0:
      result.add ", "
    result.add $item
  result.add "]"
