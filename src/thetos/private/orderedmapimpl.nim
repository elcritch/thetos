# Included by thetos/orderedmap and thetos/local.

type
  OrderedSlot[K, V] = object
    live: bool
    key: K
    value: V

  OrderedMap*[K, V] = object
    ## Persistent hash map whose iterators visit keys in insertion order.
    positions: TrieMap[K, int]
    slots: TrieVec[OrderedSlot[K, V]]

proc initOrderedMap*[K, V](): OrderedMap[K, V] =
  ## Returns an empty map. The default value is also empty.
  OrderedMap[K, V]()

proc len*[K, V](m: OrderedMap[K, V]): int {.inline.} =
  m.positions.len

proc hasKey*[K, V](m: OrderedMap[K, V], key: K): bool {.inline.} =
  m.positions.hasKey(key)

proc contains*[K, V](m: OrderedMap[K, V], key: K): bool {.inline.} =
  m.hasKey(key)

proc `[]`*[K, V](m: OrderedMap[K, V], key: K): lent V {.inline, canRaise.} =
  ## Returns the stored value. Raises `KeyError` for a missing key.
  m.slots[cast[Natural](m.positions[key])].value

proc get*[K, V](m: OrderedMap[K, V], key: K): Option[V] =
  let i = m.positions.getOrDefault(key, -1)
  if i < 0:
    none[V]()
  else:
    storedOption(ownedCopy(m.slots[i].value))

proc getOrDefault*[K, V](m: OrderedMap[K, V], key: K, def: V): V =
  let i = m.positions.getOrDefault(key, -1)
  if i < 0:
    ownedCopy(def)
  else:
    ownedCopy(m.slots[i].value)

proc getOrDefault*[K, V](m: OrderedMap[K, V], key: K): V =
  getOrDefault(m, key, default(V))

proc `[]=`*[K, V](m: var OrderedMap[K, V], key: K, value: sink V) =
  ## Sets a value, appending a new key or replacing a value at its original position.
  var entry = OrderedSlot[K, V](live: true, value: value)
  resetOnError(entry):
    let i = m.positions.getOrDefault(key, -1)
    if i >= 0:
      entry.key = m.slots[i].key
      m.slots[i] = move(entry)
    else:
      # Install the new index only after both the key and the entry are stored.
      entry.key = key
      var positions = m.positions
      resetOnError(positions):
        positions[key] = m.slots.len
        m.slots.add(move(entry))
      m.positions = move(positions)

proc del*[K, V](m: var OrderedMap[K, V], key: K) =
  ## Removes the key if present. Reinserting it gives it a new position at the end.
  let at = m.positions.getOrDefault(key, -1)
  if at < 0:
    return
  let remaining = m.len - 1
  if remaining == 0:
    reset(m)
  elif remaining < m.slots.len - remaining:
    # Rebuild into a new map before publishing either half. This bounds the
    # traversal cost and releases spare space even after many deletions.
    var compact = OrderedMap[K, V]()
    resetOnError(compact):
      var i = 0
      for entry in items(m.slots):
        if entry.live and i != at:
          compact.positions[entry.key] = compact.slots.len
          appendCopy(compact.slots, entry)
        inc i
    m = move(compact)
  else:
    var positions = m.positions
    resetOnError(positions):
      positions.del(key)
      m.slots[at] = default(OrderedSlot[K, V])
    m.positions = move(positions)

proc put*[K, V](m: sink OrderedMap[K, V], key: K, value: sink V): OrderedMap[K, V] =
  ## Returns the map with `key` set to `value`.
  result = m
  resetOnError(result):
    result[key] = value

proc erase*[K, V](m: sink OrderedMap[K, V], key: K): OrderedMap[K, V] =
  ## Returns the map with `key` removed.
  result = m
  resetOnError(result):
    result.del(key)

template updateOrderedMapValue(m, key, f: untyped, V: typedesc) =
  result = m
  resetOnError(result):
    let i = result.positions.getOrDefault(key, -1)
    var next: V
    resetOnError(next):
      next =
        if i < 0:
          f(default(V))
        else:
          f(result.slots[i].value)
    result[key] = move(next)

when defined(nimony):
  # An explicit proc type gives Nimony a type for inline callbacks.
  proc update*[K, V](
      m: sink OrderedMap[K, V], key: K, f: proc(x: V): V {.closure.}
  ): OrderedMap[K, V] =
    updateOrderedMapValue(m, key, f, V)

  proc update*[K, V](
      m: sink OrderedMap[K, V], key: K, f: proc(x: V): V {.closure, raises.}
  ): OrderedMap[K, V] {.raises.} =
    updateOrderedMapValue(m, key, f, V)

else:
  proc update*[K, V, F](
      m: sink OrderedMap[K, V], key: K, f: F
  ): OrderedMap[K, V] {.canRaise.} =
    ## Sets `key` to `f(old)`, using `default(V)` for a missing key.
    updateOrderedMapValue(m, key, f, V)

template updateIt*[K, V](m: OrderedMap[K, V], key: K, op: untyped): OrderedMap[K, V] =
  ## Returns the map with `key` set to an expression of its current value `it`.
  block:
    var updated = m
    let updateKey = key
    resetOnError(updated):
      let it {.inject.} = updated.getOrDefault(updateKey)
      var next: V
      resetOnError(next):
        next = op
      updated[updateKey] = move(next)
    updated

proc toOrderedMap*[K, V](entries: openArray[(K, V)]): OrderedMap[K, V] =
  ## Builds a map in input order. Repeated keys keep their position and last value.
  result = OrderedMap[K, V]()
  resetOnError(result):
    for entry in entries:
      result[entry[0]] = ownedCopy(entry[1])

iterator liveEntries[K, V](
    m: OrderedMap[K, V]
): lent OrderedSlot[K, V] {.canHaveSideEffects.} =
  # TrieVec.items pins the slot vector, including when a caller reassigns m.
  for entry in items(m.slots):
    if entry.live:
      yield entry

iterator pairs*[K, V](m: OrderedMap[K, V]): (K, V) {.canHaveSideEffects.} =
  ## Yields a snapshot of the key/value pairs in insertion order.
  for entry in liveEntries(m):
    yield (entry.key, entry.value)

iterator keys*[K, V](m: OrderedMap[K, V]): lent K {.canHaveSideEffects.} =
  ## Yields keys in insertion order.
  for entry in liveEntries(m):
    yield entry.key

iterator values*[K, V](m: OrderedMap[K, V]): lent V {.canHaveSideEffects.} =
  ## Yields values in their keys' insertion order.
  for entry in liveEntries(m):
    yield entry.value

proc `==`*[K, V](a, b: OrderedMap[K, V]): bool =
  ## Compares keys and values in insertion order.
  mixin `==`
  if a.len != b.len:
    return false
  let right = `=dup`(b.slots)
  var i = 0
  for entry in liveEntries(a):
    while not right[i].live:
      inc i
    let other {.cursor.} = right[i]
    if not (entry.key == other.key and entry.value == other.value):
      return false
    inc i
  true

proc hash*[K, V](m: OrderedMap[K, V]): Hash =
  ## Hashes keys and values in insertion order.
  mixin hash
  var h: Hash
  for entry in liveEntries(m):
    h = h !& hash(entry.key) !& hash(entry.value)
  !$h

proc `$`*[K, V](m: OrderedMap[K, V]): string =
  if m.len == 0:
    return "{:}"
  result = "{"
  for entry in liveEntries(m):
    if result.len > 1:
      result.add ", "
    result.addStoredQuoted entry.key
    result.add ": "
    result.addStoredQuoted entry.value
  result.add "}"
