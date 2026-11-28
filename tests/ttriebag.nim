import std/[algorithm, hashes, random, sequtils, tables, unittest]
when defined(thetosTestLocal):
  import thetos/local
else:
  import thetos/triebag
from thetos/box import `[]`
import ./fixtures/falliblecopy

type CollisionKey = distinct int

proc hash(k: CollisionKey): Hash =
  Hash(int(k) mod 3)

proc `==`(a, b: CollisionKey): bool {.borrow.}

proc hash(k: FallibleCopy): Hash =
  hash(k.value[])

suite "TrieBag":
  test "constructors and updates count occurrences across snapshots":
    var bag = toTrieBag(["pear", "lime", "pear"])
    let before = bag
    let restocked = bag.insert("lime", 4).erase("pear")
    check bag.len == 3 and bag.keyCount == 2
    check restocked.count("pear") == 1 and restocked.count("lime") == 5
    bag.del("lime", 10)
    bag.del("missing", 2)
    bag.add("zero", 0)
    bag.del("pear", 0)
    check bag.keyCount == 1 and bag.len == 2 and bag.count("pear") == 2
    check "lime" notin bag and bag.count("lime") == 0 and "zero" notin bag
    bag.del("pear", 2)
    check bag == default(TrieBag[string]) and bag.len == 0
    check before == toTrieBag(["lime", "pear", "pear"])
    check hash(before) == hash(toTrieBag(["lime", "pear", "pear"]))
    check before != toTrieBag(["lime", "lime", "pear"])

  test "each iterator sees its starting snapshot":
    let before = toTrieBag(["pear", "lime", "pear"])
    var bag = before
    var all: seq[string]
    for item in bag:
      reset(bag)
      all.add item
    check all.sorted() == @["lime", "pear", "pear"]
    bag = before
    var counts: Table[string, int]
    for item, n in bag:
      reset(bag)
      counts[item] = n
    check counts == {"pear": 2, "lime": 1}.toTable
    bag = before
    var distinctItems: seq[string]
    for item in bag.keys:
      reset(bag)
      distinctItems.add item
    check distinctItems.sorted() == @["lime", "pear"]

  test "maximum multiplicity and total never wrap":
    var bag = initTrieBag[int]()
    bag.add(1, high(int) - 1)
    bag.add(2)
    check bag.len == high(int) and bag.keyCount == 2
    for key in [1, 3]:
      expect OverflowDefect:
        bag.add(key)
    check bag.len == high(int) and bag.count(1) == high(int) - 1 and 3 notin bag
    bag.del(1, high(int))
    check bag.len == 1 and toSeq(bag.items) == @[2]

  test "colliding items agree with a frequency table":
    var rng = initRand(287)
    var bag: TrieBag[CollisionKey]
    var counts: Table[CollisionKey, int]
    for step in 0 ..< 1800:
      let k = CollisionKey(rng.rand(45))
      let n = rng.rand(5)
      let old = counts.getOrDefault(k)
      if rng.rand(1) == 0:
        bag.add(k, n)
        if n > 0:
          counts[k] = old + n
      else:
        bag.del(k, n)
        if old <= n:
          counts.del(k)
        else:
          counts[k] = old - n
      if step mod 97 == 0 or step == 1799:
        var total = 0
        for key, value in counts:
          check bag.count(key) == value
          total += value
        check bag.len == total and bag.keyCount == counts.len

  test "raising key copies preserve counts and release temporary nodes":
    checkNoLeaks:
      let a = fallibleValue(1)
      let b = fallibleValue(2)
      var bag = toTrieBag([a, b])
      let snapshot = bag
      expectCopyFailure(0):
        bag.add(a)
      check bag.len == 2 and bag.count(a) == 1
      expectCopyFailure(0):
        discard snapshot.insert(a)
      expectCopyFailure(0):
        bag.del(a)
      check bag == snapshot and bag.keyCount == 2

    for budget in 0 .. 5:
      checkNoLeaks:
        let a = fallibleValue(1)
        let b = fallibleValue(2)
        let c = fallibleValue(3)
        var bag = toTrieBag([a, b])
        let before = bag
        var failed = false
        copiesBeforeFailure = budget
        try:
          bag.add(c, 5)
        except ValueError:
          failed = true
        finally:
          copiesBeforeFailure = -1
        if failed:
          check bag == before and bag.len == 2 and c notin bag
        else:
          check bag.len == 7 and bag.count(c) == 5
