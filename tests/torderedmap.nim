import std/[hashes, options, random, sequtils, tables, unittest]
when defined(thetosTestLocal):
  import thetos/local
else:
  import thetos/orderedmap
import ./fixtures/falliblecopy

type CollisionKey = object
  id: int
  label: string

proc hash(k: CollisionKey): Hash =
  Hash(k.id mod 3)

proc `==`(a, b: CollisionKey): bool =
  a.id == b.id

proc hash(k: FallibleCopy): Hash =
  Hash(0)

suite "OrderedMap":
  test "insert, replace, erase, and reinsert preserve insertion order":
    var m = toOrderedMap({"b": 1, "a": 2, "b": 3, "c": 4})
    let before = m
    check toSeq(m.pairs) == @[("b", 3), ("a", 2), ("c", 4)]
    check $m == "{\"b\": 3, \"a\": 2, \"c\": 4}"
    m["a"] = 5
    m.del("absent")
    m.del("b")
    m["b"] = 6
    check toSeq(m.keys) == @["a", "c", "b"]
    check toSeq(m.values) == @[5, 4, 6]
    let after = m.put("b", 8).erase("c").updateIt("a", it + 1)
    check toSeq(after.pairs) == @[("a", 6), ("b", 8)]
    check after.update(
      "z",
      proc(n: int): int =
        n + 9,
    )["z"] == 9
    check toSeq(before.values) == @[3, 2, 4]
    check m.len == 3 and m["b"] == 6

  test "missing keys, stored nil, and empty maps":
    var fallback: int
    var m = initOrderedMap[string, ptr int]()
    check m.len == 0 and "x" notin m
    expect KeyError:
      discard m["x"]
    check m.get("x").isNone and m.getOrDefault("x", addr fallback) == addr fallback
    m["x"] = nil
    check m.hasKey("x") and "x" in m and m["x"] == nil
    check m.get("x").isNone and m.getOrDefault("x", addr fallback) == nil
    m.del("x")
    check m == default(OrderedMap[string, ptr int])

  test "equal keys keep the first representative":
    let first = CollisionKey(id: 1, label: "first")
    let replacement = CollisionKey(id: 1, label: "replacement")
    let m = toOrderedMap({first: 7, replacement: 8})
    check m.len == 1 and m[first] == 8
    check toSeq(m.keys)[0].label == "first"
    check toSeq(m.erase(first).put(replacement, 9).keys)[0].label == "replacement"

  test "equality and hashing follow live entries in order":
    let a = toOrderedMap({1: "one", 2: "two", 3: "three"}).erase(2)
    let b = toOrderedMap({1: "one", 3: "three"})
    check a == b and b == a and hash(a) == hash(b)
    check a != toOrderedMap({3: "three", 1: "one"})
    check a != b.put(3, "changed")

  test "iterators retain their snapshot while the map is replaced":
    var m = toOrderedMap({1: "one", 2: "two", 3: "three"}).erase(2)
    var seen: seq[(int, string)]
    for k, v in m:
      m = toOrderedMap({9: "nine"})
      seen.add((k, v))
    check seen == @[(1, "one"), (3, "three")]

  test "collisions and deletion churn agree with OrderedTable":
    var rng = initRand(4242)
    var m: OrderedMap[CollisionKey, int]
    var model: OrderedTable[CollisionKey, int]
    var snapshots: seq[(OrderedMap[CollisionKey, int], seq[(CollisionKey, int)])]
    for step in 0 ..< 1800:
      let k = CollisionKey(id: rng.rand(60))
      if rng.rand(1) == 0:
        m.del(k)
        model.del(k)
      else:
        m[k] = step
        model[k] = step
      if step mod 53 == 0:
        check m.len == model.len and toSeq(m.pairs) == toSeq(model.pairs)
        snapshots.add((m, toSeq(model.pairs)))
    for k, v in model:
      check m[k] == v
    for (snap, entries) in snapshots:
      check toSeq(snap.pairs) == entries

  test "failing value copies leave both storage structures intact":
    checkNoLeaks:
      var m: OrderedMap[int, FallibleCopy]
      for i in 0 ..< 8:
        m[i] = fallibleValue(i)
      let original = m
      expectCopyFailure(1):
        m[2] = fallibleValue(9)
      expectCopyFailure(1):
        m[8] = fallibleValue(8)
      check m == original and 8 notin m
      for i in 4 ..< 8:
        m.del(i)
      let beforeCompaction = m
      expectCopyFailure(1):
        m.del(1)
      check m == beforeCompaction and toSeq(m.keys) == @[0, 1, 2, 3]
      m.del(1)
      check toSeq(m.keys) == @[0, 2, 3] and original.len == 8

  test "failing key copies release both entry and index temporaries":
    for budget in 0 .. 2:
      checkNoLeaks:
        let existing = fallibleValue(1)
        let other = fallibleValue(2)
        var m = toOrderedMap({existing: 3})
        let original = m
        expectCopyFailure(budget):
          m[other] = 4
        check m == original and other notin m
        m[other] = 4
        check toSeq(m.values) == @[3, 4]
