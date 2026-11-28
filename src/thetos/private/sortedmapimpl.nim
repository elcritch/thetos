# Included by sortedmap and local.

type SortedMap*[K, V] = object
  ## Persistent map traversed in ascending key order. The default value is empty.
  tree: SortedTree[K, V]

proc initSortedMap*[K, V](): SortedMap[K, V] =
  ## Returns an empty map.
  discard

proc len*[K, V](m: SortedMap[K, V]): int {.inline.} =
  m.tree.size

proc hasKey*[K, V](m: SortedMap[K, V], key: K): bool =
  let keep = `=dup`(m.tree.root)
  findSorted(keep, key, false) != nil

proc contains*[K, V](m: SortedMap[K, V], key: K): bool {.inline.} =
  m.hasKey(key)

proc `[]`*[K, V](m: SortedMap[K, V], key: K): V =
  ## Returns the value for `key`. Raises `KeyError` when absent.
  # A comparison can replace the receiver, so copy the result while
  # the snapshot that owns the entry is still alive.
  let keep = `=dup`(m.tree.root)
  let e = findSorted(keep, key, false)
  if e == nil:
    raiseKeyError(key)
  ownedCopy(e.value)

proc get*[K, V](m: SortedMap[K, V], key: K): Option[V] =
  let keep = `=dup`(m.tree.root)
  let e = findSorted(keep, key, false)
  if e == nil:
    none(V)
  else:
    option(ownedCopy(e.value))

proc getOrDefault*[K, V](m: SortedMap[K, V], key: K, def: V = default(V)): V =
  let keep = `=dup`(m.tree.root)
  let e = findSorted(keep, key, false)
  if e == nil:
    ownedCopy(def)
  else:
    ownedCopy(e.value)

proc `[]=`*[K, V](m: var SortedMap[K, V], key: K, value: sink V) =
  ## Inserts `key` or replaces the value of an equivalent stored key.
  setSortedEntry(m.tree, key, value)

proc del*[K, V](m: var SortedMap[K, V], key: K) =
  ## Removes `key` when present.
  delSortedEntry(m.tree, key)

proc put*[K, V](m: sink SortedMap[K, V], key: K, value: sink V): SortedMap[K, V] =
  ## Returns a map with the given association.
  result = m
  resetOnError(result):
    result[key] = value

proc erase*[K, V](m: sink SortedMap[K, V], key: K): SortedMap[K, V] =
  ## Returns a map with `key` removed.
  result = m
  resetOnError(result):
    result.del(key)

proc update*[K, V, F](m: sink SortedMap[K, V], key: K, f: F): SortedMap[K, V] =
  ## Sets the value to `f(old)`, using `default(V)` for a missing key.
  result = m
  resetOnError(result):
    let e = findSorted(result.tree.root, key, false)
    var value: V
    resetOnError(value):
      value =
        if e == nil:
          f(default(V))
        else:
          f(e.value)
    result[key] = move(value)

template updateIt*[K, V](m: SortedMap[K, V], key: K, op: untyped): SortedMap[K, V] =
  ## Returns a map with the value computed from the current value `it`.
  block:
    var updated = m
    let k = key
    resetOnError(updated):
      let it {.inject.} = updated.getOrDefault(k)
      var value: V
      resetOnError(value):
        value = op
      updated[k] = move(value)
    updated

proc toSortedMap*[K, V](entries: openArray[(K, V)]): SortedMap[K, V] =
  ## Builds a sorted map. For equivalent keys, the last value wins.
  resetOnError(result):
    for entry in entries:
      result[entry[0]] = ownedCopy(entry[1])

proc sortedPair[K, V](e: SortedEntry[K, V]): tuple[key: K, value: V] =
  resetOnError(result):
    result.key = e.key
    result.value = e.value

proc lowerBound*[K, V](m: SortedMap[K, V], key: K): Option[tuple[key: K, value: V]] =
  ## The first pair whose key is at least `key`, or none past the last key.
  let keep = `=dup`(m.tree.root)
  let e = findSorted(keep, key, true)
  if e != nil:
    result = some(sortedPair(e[]))

iterator pairs*[K, V](m: SortedMap[K, V]): tuple[key: K, value: V] =
  ## Yields the pairs of a snapshot in ascending key order.
  for e in sortedEntries(m.tree):
    yield sortedPair(e)

iterator keys*[K, V](m: SortedMap[K, V]): lent K =
  for e in sortedEntries(m.tree):
    yield e.key

iterator values*[K, V](m: SortedMap[K, V]): lent V =
  for e in sortedEntries(m.tree):
    yield e.value

iterator pairsBetween*[K, V](
    m: SortedMap[K, V], low, high: K
): tuple[key: K, value: V] =
  ## Yields pairs in the inclusive interval, in O(log n + k) for k results.
  for e in sortedRange(m.tree, low, high):
    yield sortedPair(e)

proc `==`*[K, V](a, b: SortedMap[K, V]): bool =
  equalSorted(a.tree, b.tree)

proc hash*[K, V](m: SortedMap[K, V]): Hash =
  ## Order-equivalent keys must hash alike when maps are hashed.
  mixin hash
  var h: Hash
  for e in sortedEntries(m.tree):
    h = h !& hash(e.key) !& hash(e.value)
  !$h

proc `$`*[K, V](m: SortedMap[K, V]): string =
  if m.len == 0:
    return "{:}"
  result = "{"
  for e in sortedEntries(m.tree):
    if result.len > 1:
      result.add ", "
    result.addQuoted e.key
    result.add ": "
    result.addQuoted e.value
  result.add "}"
