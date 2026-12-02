# Included by sortedset and local.

type SortedSet*[T] = object
  ## Persistent set traversed in ascending order. The default value is empty.
  tree: SortedTree[T, NoSortedValue]

proc initSortedSet*[T](): SortedSet[T] =
  ## Returns an empty set.
  SortedSet[T]()

proc len*[T](s: SortedSet[T]): int {.inline.} =
  s.tree.size

proc contains*[T](s: SortedSet[T], item: T): bool =
  let keep = `=dup`(s.tree.root)
  findSorted(keep, item, false) != nil

proc incl*[T](s: var SortedSet[T], item: T) =
  ## Inserts an item. An existing order-equivalent item keeps its place and value.
  setSortedEntry(s.tree, item, NoSortedValue())

proc excl*[T](s: var SortedSet[T], item: T) =
  ## Removes an order-equivalent item when present.
  delSortedEntry(s.tree, item)

proc insert*[T](s: sink SortedSet[T], item: T): SortedSet[T] =
  ## Returns a set containing `item`.
  result = s
  resetOnError(result):
    result.incl(item)

proc erase*[T](s: sink SortedSet[T], item: T): SortedSet[T] =
  ## Returns a set with `item` removed.
  result = s
  resetOnError(result):
    result.excl(item)

proc toSortedSet*[T](items: openArray[T]): SortedSet[T] =
  ## Builds a set, retaining the first representative of each equivalence class.
  result = SortedSet[T]()
  resetOnError(result):
    for item in items:
      result.incl(item)

proc lowerBound*[T](s: SortedSet[T], item: T): Option[T] =
  ## The first item at least as large as the probe, or none past the last item.
  let keep = `=dup`(s.tree.root)
  let e = findSorted(keep, item, true)
  if e != nil:
    result = storedOption(ownedCopy(e.key))
  else:
    result = none[T]()

iterator items*[T](s: SortedSet[T]): lent T {.canHaveSideEffects.} =
  ## Yields each item of a snapshot in ascending order.
  for e in sortedEntries(s.tree):
    yield e.key

iterator itemsBetween*[T](
    s: SortedSet[T], low, high: T
): lent T {.canHaveSideEffects.} =
  ## Yields items in the inclusive interval, in O(log n + k) for k results.
  for e in sortedRange(s.tree, low, high):
    yield e.key

proc `==`*[T](a, b: SortedSet[T]): bool =
  equalSorted(a.tree, b.tree)

proc `<=`*[T](a, b: SortedSet[T]): bool =
  ## Whether every item of `a` occurs in `b`.
  if a.len > b.len:
    return false
  let right = `=dup`(b.tree.root)
  for x in a:
    if findSorted(right, x, false) == nil:
      return false
  true

proc `+`*[T](a, b: SortedSet[T]): SortedSet[T] =
  ## Union, preserving representatives from `a` on overlap.
  result = a
  resetOnError(result):
    for x in b:
      result.incl(x)

proc `*`*[T](a, b: SortedSet[T]): SortedSet[T] =
  ## Intersection, preserving representatives from `a`.
  let right = `=dup`(b.tree.root)
  result = SortedSet[T]()
  resetOnError(result):
    for x in a:
      if findSorted(right, x, false) != nil:
        result.incl(x)

proc `-`*[T](a, b: SortedSet[T]): SortedSet[T] =
  ## Difference, retaining the items of `a` absent from `b`.
  result = a
  resetOnError(result):
    for x in b:
      result.excl(x)

proc hash*[T](s: SortedSet[T]): Hash =
  ## Order-equivalent items must hash alike when sets are hashed.
  mixin hash
  var h: Hash
  for item in s:
    h = h !& hash(item)
  !$h

proc `$`*[T](s: SortedSet[T]): string =
  result = "{"
  for item in s:
    if result.len > 1:
      result.add ", "
    result.addStoredQuoted item
  result.add "}"
