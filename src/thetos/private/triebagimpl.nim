# Included by thetos/triebag and thetos/local with their respective TrieMap.

type TrieBag*[T] = object
  ## Structurally shared multiset. The default value is an empty bag.
  counts: TrieMap[T, int]
  total: int

proc initTrieBag*[T](): TrieBag[T] =
  ## Returns an empty bag.
  TrieBag[T]()

proc len*[T](b: TrieBag[T]): int {.inline.} =
  ## Total number of occurrences.
  b.total

proc keyCount*[T](b: TrieBag[T]): int {.inline.} =
  ## Number of distinct items.
  b.counts.len

proc count*[T](b: TrieBag[T], item: T): int {.inline.} =
  ## Number of occurrences of `item`, or zero if absent.
  b.counts.getOrDefault(item)

proc contains*[T](b: TrieBag[T], item: T): bool {.inline.} =
  item in b.counts

proc add*[T](b: var TrieBag[T], item: T, occurrences: Natural = 1) =
  ## Adds `occurrences` copies of `item`. Raises `OverflowDefect` if the
  ## resulting total would exceed `high(int)`.
  if occurrences == 0:
    return
  if occurrences > high(int) - b.total:
    raiseOverflow("TrieBag length exceeds high(int)")
  let entry = findWritableValue(b.counts, item)
  if entry == nil:
    b.counts[item] = occurrences
  else:
    entry[] += occurrences
  b.total += occurrences

proc del*[T](b: var TrieBag[T], item: T, occurrences: Natural = 1) =
  ## Removes up to `occurrences` copies and drops the key at zero.
  if occurrences == 0:
    return
  let n = b.count(item)
  if n == 0:
    return
  if occurrences >= n:
    b.counts.del(item)
    b.total -= n
  else:
    findWritableValue(b.counts, item)[] -= occurrences
    b.total -= occurrences

proc insert*[T](b: sink TrieBag[T], item: T, occurrences: Natural = 1): TrieBag[T] =
  ## Returns a bag with `occurrences` additional copies of `item`.
  result = b
  resetOnError(result):
    result.add(item, occurrences)

proc erase*[T](b: sink TrieBag[T], item: T, occurrences: Natural = 1): TrieBag[T] =
  ## Returns a bag with up to `occurrences` copies of `item` removed.
  result = b
  resetOnError(result):
    result.del(item, occurrences)

proc toTrieBag*[T](items: openArray[T]): TrieBag[T] =
  ## Counts the occurrences of each input item.
  result = TrieBag[T]()
  resetOnError(result):
    for item in items:
      result.add(item)

iterator items*[T](b: TrieBag[T]): lent T {.canHaveSideEffects.} =
  ## Yields each item once per occurrence, grouped in unspecified key order.
  for item, n in b.counts.pairs:
    for i in 0 ..< n:
      yield item

iterator keys*[T](b: TrieBag[T]): lent T {.canHaveSideEffects.} =
  ## Yields each distinct item once.
  for item in b.counts.keys:
    yield item

iterator pairs*[T](b: TrieBag[T]): (T, int) {.canHaveSideEffects.} =
  ## Yields each distinct item with its positive count.
  for pair in b.counts.pairs:
    yield pair

proc `==`*[T](a, b: TrieBag[T]): bool =
  a.total == b.total and a.counts == b.counts

proc hash*[T](b: TrieBag[T]): Hash =
  ## Order-independent hash of the distinct items and their counts.
  hash(b.counts)

proc `$`*[T](b: TrieBag[T]): string =
  ## Formats each distinct item and its count.
  $b.counts
