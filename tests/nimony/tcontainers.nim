{.feature: "lenientnils".}
import std/[assertions, hashes, options]
import thetos
from thetos/private/runtime import liveAllocations

type CollisionKey = object
  id: int

proc hash(k: CollisionKey): Hash =
  1

proc addQuoted(s: var string, k: CollisionKey) =
  s.add("key-" & $k.id)

proc checkVectors() =
  var v = initTrieVec[ImmStr]()
  for i in 0 ..< 1200:
    v.add(toImmStr($i))
  assert $toTrieVec([CollisionKey(id: 3)]) == "[key-3]"
  let snapshot = v
  v[0] = toImmStr("changed")
  assert $snapshot[0] == "0" and $v[0] == "changed"
  for i in countdown(1199, 20):
    assert $v.pop() == $i
  var counted = 0
  for x in snapshot.items:
    assert $x == $counted
    inc counted
  assert counted == 1200
  assert v.get(80).isNone and v.get(1).isSome
  assert $toTrieVec([toImmStr("word")]) == "[word]"

  proc reject(x: ImmStr): ImmStr {.raises.} =
    raise ValueError

  var caught = false
  try:
    discard v.update(0, reject)
  except ErrorCode as error:
    caught = error == ValueError
  assert caught and $v[0] == "changed"

proc checkInlineMerge() =
  let m = toTrieMap({1: 2})
  let add = 3
  let merged = m.mergeWith(
    m,
    proc(a, b: int): int {.closure.} =
      a + b + add,
  )
  assert merged.getOrDefault(1) == 7

proc checkMaps() {.raises.} =
  var m = initTrieMap[int, ImmStr]()
  for i in 0 ..< 500:
    m[i] = toImmStr($i)
  let original = m
  m[25] = toImmStr("changed")
  for i in 100 ..< 499:
    m.del(i)
  for i in 500 ..< 600:
    m[i] = toImmStr($i)
  let joined = m.merge(original)
  assert joined.len == 600 and $joined[25] == "25" and $m[25] == "changed"
  assert original.len == 500 and m.get(200).isNone
  var changes = 0
  for d in diff(original, m):
    inc changes
  assert changes == 500
  var absent = false
  try:
    discard m[200]
  except ErrorCode as error:
    absent = error == KeyError
  assert absent

  var a, b = initTrieMap[CollisionKey, ImmStr]()
  for i in 0 ..< 6:
    a[CollisionKey(id: i)] = toImmStr($i)
    b[CollisionKey(id: i + 2)] = toImmStr("b")
  proc concat(a, b: ImmStr): ImmStr =
    a & b

  let combined = a.mergeWith(b, concat)
  assert combined.len == 8 and $combined[CollisionKey(id: 3)] == "3b"
  proc reject(a, b: ImmStr): ImmStr {.raises.} =
    raise ValueError

  var caught = false
  try:
    discard a.mergeWith(b, reject)
  except ErrorCode as error:
    caught = error == ValueError
  assert caught and $a[CollisionKey(id: 3)] == "3"

proc checkOtherCollections() =
  var m = toOrderedMap({1: "one", 2: "two", 3: "three"})
  let saved = m
  m.del(1)
  m[1] = "last"
  var order: seq[int] = @[]
  for k in m.keys:
    order.add(k)
  assert order == @[2, 3, 1] and saved.getOrDefault(1) == "one"

  var tree = initSortedMap[int, string]()
  for i in countdown(80, 0):
    tree[i] = $i
  let snapshot = tree
  for i in 0 .. 40:
    tree.del(i)
  assert tree.lowerBound(10).get().key == 41 and snapshot.len == 81
  var count = 0
  for k, v in snapshot.pairsBetween(28, 35):
    assert k == 28 + count and v == $k
    inc count
  assert count == 8
  let a = toSortedSet([1, 3, 5])
  let b = toSortedSet([3, 4])
  assert (a * b).len == 1 and (a + b).len == 4 and (a - b).len == 2
  let x = toTrieSet([1, 3, 5])
  let y = toTrieSet([3, 4])
  assert (x * y).len == 1 and (x + y).len == 4 and (x - y).len == 2
  var bag = toTrieBag([5, 5, 7])
  let stock = bag
  bag.del(5, 1)
  bag.add(7, 3)
  assert bag.count(5) == 1 and bag.count(7) == 4
  assert stock.count(5) == 2 and stock.len == 3
  var q = toPriorityQueue([5, 2, 4, 1, 3])
  let original = q
  for i in 1 .. 5:
    assert q.pop() == i
  assert q.isEmpty and original.len == 5 and original.peek == 1

proc checkOptions() =
  var n = 123
  var v = initTrieVec[ptr int]()
  v.add(nil)
  v.add(addr n)
  assert v.get(0).isNone and v.get(1).get() == addr n
  let fallback = initSortedSet[int]()
  assert fallback.lowerBound(1).isNone

let before = liveAllocations()
checkVectors()
assert liveAllocations() == before
checkInlineMerge()
try:
  checkMaps()
except:
  assert false
assert liveAllocations() == before
checkOtherCollections()
assert liveAllocations() == before
checkOptions()
assert liveAllocations() == before
