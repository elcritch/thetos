import std/[algorithm, hashes, options, random, sequtils, tables, unittest]
when defined(thetosTestLocal):
  import thetos/local
else:
  import thetos/[sortedmap, sortedset]
from thetos/box import `[]`
from thetos/private/core import allocCount
import ./fixtures/falliblecopy

type Key = object
  order: int
  label: string

var comparisons = 0
var onCompare: proc()

proc `<`(a, b: Key): bool =
  inc comparisons
  if onCompare != nil:
    onCompare()
  a.order < b.order

proc hash(k: Key): Hash =
  hash(k.order)

proc `<`(a, b: FallibleCopy): bool =
  a.value[] < b.value[]

suite "SortedMap and SortedSet":
  test "lookup, edits, iteration and algebra":
    let m = toSortedMap({30: "last", 10: "first", 20: "middle", 30: "new"})
    check m.len == 3 and m[30] == "new"
    check m.hasKey(10) and 15 notin m
    check m.get(20).get == "middle" and m.get(15).isNone
    check m.getOrDefault(15, "missing") == "missing"
    expect KeyError:
      discard m[40]
    check m.lowerBound(0).get.key == 10 and m.lowerBound(21).get.key == 30
    check m.lowerBound(31).isNone
    check toSeq(m.keys) == @[10, 20, 30]
    check toSeq(m.values) == @["first", "middle", "new"]
    check toSeq(m.pairsBetween(10, 20)) == @[(10, "first"), (20, "middle")]
    check toSeq(m.pairsBetween(30, 10)).len == 0
    let edited = m.updateIt(20, it & "!").erase(10).put(15, "added")
    check edited[20] == "middle!" and 10 notin edited and m[20] == "middle"
    check edited.update(
      40,
      proc(old: string): string =
        old & "added",
    )[40] == "added"
    var zero: SortedMap[int, ptr int]
    zero[1] = nil
    var fallback = 0
    check zero.get(1).isNone and zero[1] == nil
    check zero.getOrDefault(1, addr fallback) == nil
    check zero.getOrDefault(2, addr fallback) == addr fallback

    let a = toSortedSet([4, 1, 3, 1])
    let b = toSortedSet([3, 2])
    check toSeq(a.items) == @[1, 3, 4] and a.len == 3
    check a.lowerBound(2).get == 3 and a.lowerBound(5).isNone
    check toSeq(a.itemsBetween(2, 4)) == @[3, 4]
    check toSeq((a + b).items) == @[1, 2, 3, 4]
    check toSeq((a * b).items) == @[3]
    check toSeq((a - b).items) == @[1, 4] and a * b <= a
    check a.insert(5).erase(3) == toSortedSet([5, 4, 1])

  test "order equivalence retains the first key and replaces map values":
    let first = Key(order: 7, label: "first")
    let second = Key(order: 7, label: "second")
    let m = toSortedMap([(first, 1), (second, 2)])
    let s = toSortedSet([first, second])
    check m.len == 1 and m[second] == 2
    check m.lowerBound(second).get.key.label == "first"
    check s.len == 1 and second in s and s.lowerBound(second).get.label == "first"
    let other = toSortedMap([(second, 2)])
    check m == other and hash(m) == hash(other)
    let otherSet = toSortedSet([second])
    check s == otherSet and hash(s) == hash(otherSet)
    check m.erase(second).len == 0 and s.erase(second).len == 0

  test "random inserts and deletions agree with sorted reference keys":
    var rng = initRand(914)
    var m: SortedMap[int, int]
    var s: SortedSet[int]
    var model: Table[int, int]
    for i in 0 ..< 4000:
      let key = rng.rand(350)
      if rng.rand(2) == 0:
        m.del(key)
        s.excl(key)
        model.del(key)
      else:
        m[key] = i
        s.incl(key)
        model[key] = i
      if i mod 47 == 0:
        let keys = toSeq(model.keys).sorted
        check m.len == keys.len and s.len == keys.len
        check toSeq(m.keys) == keys and toSeq(s.items) == keys
        for k, v in m:
          check v == model[k]
    let oldMap = m
    let oldSet = s
    let keys = toSeq(model.keys)
    for k in keys:
      m.del(k)
      s.excl(k)
    check m.len == 0 and s.len == 0
    check oldMap.len == model.len and oldSet.len == model.len
    check m.lowerBound(0).isNone and s.lowerBound(0).isNone

  test "ranges seek through balanced trees after monotone insertion and deletion":
    var m: SortedMap[Key, int]
    var s: SortedSet[Key]
    for i in 0 ..< 4096:
      m[Key(order: i)] = i
      s.incl(Key(order: i))
    for i in countup(0, 4095, 3):
      m.del(Key(order: i))
      s.excl(Key(order: i))
    let low = Key(order: 4080)
    let high = Key(order: 4084)
    comparisons = 0
    check toSeq(m.pairsBetween(low, high)).mapIt(it.value) == @[4081, 4082, 4084]
    check comparisons < 40
    comparisons = 0
    check toSeq(s.itemsBetween(low, high)).mapIt(it.order) == @[4081, 4082, 4084]
    check comparisons < 40
    let allocations = allocCount()
    let snapshot = m
    check allocCount() == allocations
    m[Key(order: 4081)] = -1
    check allocCount() - allocations < 40
    check snapshot[Key(order: 4081)] == 4081

  test "iterators and strict lookup pin their snapshot across caller code":
    var m = toSortedMap({1: "a", 2: "b", 3: "c"})
    var got: seq[string]
    for k, v in m.pairsBetween(2, 3):
      reset(m)
      got.add(v)
    check got == @["b", "c"]
    var s = toSortedSet([3, 1, 2])
    var items: seq[int]
    for x in s:
      s.excl(x)
      items.add(x)
    check items == @[1, 2, 3] and s.len == 0
    var mutable = toSortedMap([(Key(order: 2), "two"), (Key(order: 1), "one")])
    onCompare = proc() =
      reset(mutable)
    try:
      check mutable[Key(order: 1)] == "one"
    finally:
      onCompare = nil
    check mutable.len == 0

  test "fallible copies and comparisons preserve snapshots and release partial edits":
    checkNoLeaks:
      let m = toSortedMap([(fallibleValue(2), fallibleValue(20))])
      let s = toSortedSet([fallibleValue(3)])
      let probe = fallibleValue(2)
      expectCopyFailure(0):
        discard m.put(probe, fallibleValue(99))
      expectCopyFailure(0):
        discard s.insert(probe)
      expectCopyFailure(0):
        discard m[probe]
      expectCopyFailure(1):
        discard m.lowerBound(probe)
      check m[probe].value[] == 20 and s.len == 1
      var m2 = toSortedMap([(Key(order: 1), fallibleValue(1))])
      var s2 = toSortedSet([Key(order: 1)])
      onCompare = proc() =
        raise newException(ValueError, "comparison failed")
      try:
        expect ValueError:
          m2[Key(order: 2)] = fallibleValue(2)
        expect ValueError:
          s2.excl(Key(order: 1))
      finally:
        onCompare = nil
      check m2.len == 1 and m2[Key(order: 1)].value[] == 1
      check s2.len == 1
