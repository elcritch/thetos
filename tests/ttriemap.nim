import std/[unittest, tables, random, hashes, options, sequtils, algorithm]
when defined(thetosTestLocal):
  import thetos/local # the same tests, against the thread-local variants
else:
  import thetos/[immstr, triemap]

type BadKey = object ## Key whose hash collides heavily, to exercise collision nodes.
  id: int

proc hash(k: BadKey): Hash =
  Hash(k.id mod 3)

proc `==`(a, b: BadKey): bool =
  a.id == b.id

type FlakyKey = object ## Key whose hash raises on demand, to test exception safety.
  id: int

var flakyId = -1 # hashing this id raises

proc hash(k: FlakyKey): Hash =
  if k.id == flakyId:
    raise newException(ValueError, "hash failed")
  Hash(7) # all keys collide, forcing the existing entry to be rehashed

proc `==`(a, b: FlakyKey): bool =
  a.id == b.id

type Tracked = object ## Counts copies, to check `withValue` borrows.
  id: int

var trackedCopies = 0

proc `=copy`(dst: var Tracked, src: Tracked) =
  inc trackedCopies
  dst.id = src.id

proc `=dup`(src: Tracked): Tracked =
  inc trackedCopies
  Tracked(id: src.id)

proc checkModel[K, V](m: TrieMap[K, V], model: Table[K, V]) =
  check m.len == model.len
  var seen = 0
  for k, v in m:
    check model.hasKey(k)
    check model[k] == v
    inc seen
  check seen == model.len
  for k, v in model:
    check k in m
    check m[k] == v

suite "TrieMap":
  test "string keys can be inserted by a non-raising procedure":
    proc insert(m: var TrieMap[string, int]) {.raises: [].} =
      m["selector"] = 42

    var m: TrieMap[string, int]
    m.insert()
    check m["selector"] == 42

  test "plain strings probe ImmStr keys":
    var fallback: int
    var m: TrieMap[ImmStr, ptr int]
    m[toImmStr("naïve\0key")] = addr fallback
    m[toImmStr("")] = nil
    check "naïve\0key" in m and m.hasKey("")
    check m["naïve\0key"] == (addr fallback) and m[""] == nil
    check m.get("naïve\0key").get == (addr fallback) and m.get("").isNone
    check m.getOrDefault("", addr fallback) == nil
    check "naïve" notin m and m.get("naïve").isNone
    check m.getOrDefault("naïve", addr fallback) == addr fallback
    expect KeyError:
      discard m["naïve"]

  test "withValue borrows the value without copying":
    var m = initTrieMap[int, Tracked]()
    m[1] = Tracked(id: 10)
    trackedCopies = 0
    var seen = 0
    m.withValue(1, v):
      seen = v.id
    check seen == 10 and trackedCopies == 0
    template assignsThroughValue(): untyped =
      m.withValue(1, v):
        v.id = 3

    check not compiles(assignsThroughValue())

  test "withValue runs the second body for a missing key":
    let m = toTrieMap({"a": 1})
    var hits: seq[string]
    m.withValue("a", v):
      hits.add "a=" & $v
    do:
      hits.add "no a"
    m.withValue("b", v):
      hits.add "b=" & $v
    do:
      hits.add "no b"
    check hits == @["a=1", "no b"]

  test "withValue keeps its value when the body updates the map":
    var m = initTrieMap[int, seq[int]]()
    m[1] = @[1, 2, 3]
    m.withValue(1, v):
      m[1] = @[9]
      m.del(1)
      check v == @[1, 2, 3]
    check 1 notin m

  test "withValue probes ImmStr keys with strings and does not raise":
    proc lookup(m: TrieMap[ImmStr, int], key: string): int {.raises: [].} =
      result = -1
      m.withValue(key, v):
        result = v

    let m = toTrieMap({toImmStr("k"): 5})
    check lookup(m, "k") == 5 and lookup(m, "x") == -1

  test "slices probe ImmStr keys without copying":
    let m = toTrieMap({toImmStr("intro"): 1, toImmStr("usage"): 2})
    let text = toImmStr("see #usage or #intro")
    let usage = text.slice(5 .. 9)
    check usage in m and m.hasKey(usage) and m[usage] == 2
    check m.get(text.slice(15 .. 19)).get == 1
    check m.getOrDefault(text.slice(0 .. 2), 7) == 7
    check text.slice(0 .. 2) notin m
    expect KeyError:
      discard m[text.slice(0 .. 2)]

  test "get represents a stored nil as none":
    var fallback: int
    let missing: ptr int = nil
    let m = toTrieMap({1: missing, 2: addr fallback})
    check m.get(1).isNone and m.get(2).get == addr fallback
    check m.getOrDefault(1, addr fallback) == nil

  test "empty map":
    let m = initTrieMap[int, int]()
    check m.len == 0
    check 1 notin m
    check $m == "{:}"
    check m.getOrDefault(1, 7) == 7
    check m.get(1).isNone
    expect KeyError:
      discard m[1]
    check default(TrieMap[int, int]) == m

  test "insert, lookup and update keep older versions intact":
    var a = initTrieMap[string, int]()
    a["one"] = 1
    let b = a.put("two", 2)
    let c = b.put("one", 100)
    check a.len == 1
    check b.len == 2
    check c.len == 2
    check a["one"] == 1
    check b["one"] == 1
    check c["one"] == 100
    check "two" notin a
    check b.get("two") == some(2)

  test "erase and del":
    let a = toTrieMap({1: "a", 2: "b", 3: "c"})
    let b = a.erase(2)
    check a.len == 3
    check b.len == 2
    check 2 in a
    check 2 notin b
    var c = b
    c.del(42) # missing key is a no-op
    check c == b
    c.del(1)
    c.del(3)
    check c.len == 0
    check b.len == 2

  test "update applies a function, default for missing keys":
    let a = toTrieMap({"x": 1})
    let b = a.update(
      "x",
      proc(v: int): int =
        v + 10,
    )
    let c = b.update(
      "y",
      proc(v: int): int =
        v + 5,
    )
    check a["x"] == 1
    check b["x"] == 11
    check c["y"] == 5

  test "random operations agree with Table and snapshots stay frozen":
    var r = initRand(1234)
    var m = initTrieMap[int, int]()
    var model = initTable[int, int]()
    var snapshots: seq[(TrieMap[int, int], Table[int, int])]
    for step in 0 ..< 20_000:
      let k = r.rand(3000)
      if r.rand(3) == 0:
        m.del(k)
        model.del(k)
      else:
        m[k] = step
        model[k] = step
      if step mod 2000 == 0:
        snapshots.add((m, model))
    checkModel(m, model)
    for (snap, snapModel) in snapshots:
      checkModel(snap, snapModel)

  test "deleting everything returns to empty":
    var m = initTrieMap[int, int]()
    for i in 0 ..< 5000:
      m[i] = i
    let full = m
    var keys = toSeq(0 ..< 5000)
    var r = initRand(7)
    r.shuffle(keys)
    for k in keys:
      m.del(k)
    check m.len == 0
    check m == initTrieMap[int, int]()
    check full.len == 5000
    for i in 0 ..< 5000:
      check full[i] == i

  test "hash collisions":
    var m = initTrieMap[BadKey, int]()
    var model = initTable[BadKey, int]()
    var r = initRand(99)
    for step in 0 ..< 3000:
      let k = BadKey(id: r.rand(200))
      if r.rand(2) == 0:
        m.del(k)
        model.del(k)
      else:
        m[k] = step
        model[k] = step
      if step mod 100 == 0:
        checkModel(m, model)
    checkModel(m, model)

  test "borrowed values are aligned in branch and collision nodes":
    type AlignedValue = object
      value {.align: 16.}: int

    var m: TrieMap[BadKey, AlignedValue]
    # Pairs (0, 3) and (1, 4) collide, leaving key 2 in the root node.
    for i in 0 ..< 5:
      m[BadKey(id: i)] = AlignedValue(value: i)
    let snapshot = m
    m[BadKey(id: 2)] = AlignedValue(value: 20)

    for i in 0 ..< 5:
      let key = BadKey(id: i)
      check snapshot[key].value == i
      check cast[uint](unsafeAddr snapshot[key]) mod uint(alignof(AlignedValue)) == 0
    check m[BadKey(id: 2)].value == 20

  test "a raising hash leaves the map intact":
    for shared in [false, true]:
      flakyId = -1
      var m = initTrieMap[FlakyKey, string]()
      m[FlakyKey(id: 1)] = "one"
      let snapshot =
        if shared:
          m
        else:
          initTrieMap[FlakyKey, string]()
      flakyId = 1 # rehashing the existing key 1 now raises
      expect ValueError:
        m[FlakyKey(id: 2)] = "two"
      flakyId = -1
      check m.len == 1
      check m[FlakyKey(id: 1)] == "one"
      check FlakyKey(id: 2) notin m
      if shared:
        check snapshot[FlakyKey(id: 1)] == "one"

  test "equality and hashing are order independent":
    var a, b: TrieMap[int, string]
    for i in 0 ..< 300:
      a[i] = $i
    for i in countdown(299, 0):
      b[i] = $i
    check a == b
    check hash(a) == hash(b)
    b[0] = "zero"
    check a != b

  test "nested persistent values":
    var outer = initTrieMap[string, TrieMap[int, int]]()
    outer["a"] = toTrieMap({1: 1})
    let before = outer
    var inner = outer["a"]
    inner[2] = 2
    outer["a"] = inner
    check before["a"].len == 1
    check outer["a"].len == 2

  test "iterating while reassigning the source sees a snapshot":
    var m = toTrieMap({1: 1, 2: 2, 3: 3})
    var total = 0
    for k, v in m:
      m.del(k)
      total += v
    check total == 6
    check m.len == 0

  test "keys and values":
    let m = toTrieMap({3: "c", 1: "a", 2: "b"})
    check toSeq(m.keys).sorted == @[1, 2, 3]
    check toSeq(m.values).sorted == @["a", "b", "c"]

  test "trie stays shallow":
    var m = initTrieMap[int, int]()
    for i in 0 ..< 100_000:
      m[i] = i
    check m.depth <= 9 # log32(100k) ~ 4, plus random prefix collisions

type CountedKey = object
  ## Key that counts `==` calls, to check shared subtrees are skipped.
  id: int

var keyCompares = 0

proc hash(k: CountedKey): Hash =
  hash(k.id)

proc `==`(a, b: CountedKey): bool =
  inc keyCompares
  a.id == b.id

proc `<`(a, b: BadKey): bool =
  a.id < b.id

proc diffOf[K, V](a, b: TrieMap[K, V]): seq[(DiffKind, K, V, V)] =
  for d in diff(a, b):
    result.add (d.kind, d.key, d.oldValue, d.newValue)
  result.sort()

proc expectedDiff[K, V](a, b: Table[K, V]): seq[(DiffKind, K, V, V)] =
  for k, v in a:
    if not b.hasKey(k):
      result.add (dkRemoved, k, v, default(V))
    elif b[k] != v:
      result.add (dkChanged, k, v, b[k])
  for k, v in b:
    if not a.hasKey(k):
      result.add (dkAdded, k, default(V), v)
  result.sort()

proc toModel[K, V](m: TrieMap[K, V]): Table[K, V] =
  for k, v in m:
    result[k] = v

suite "TrieMap merge":
  test "overlays and conflict resolvers agree with Table":
    proc exercise[K](keys: openArray[K]) =
      var left: TrieMap[K, int]
      for i, k in keys:
        if i mod 3 != 0:
          left[k] = i
      for related in [false, true]:
        var right: TrieMap[K, int]
        if related:
          right = left
        for i, k in keys:
          if i mod 4 == 0:
            right.del(k)
          elif i mod 3 != 1:
            right[k] = 2 * i + 1
        let before = left.toModel
        let overrides = right.toModel
        var overlay = before
        var combined = before
        var overlaps = 0
        for k, v in overrides:
          overlay[k] = v
          if k in before:
            inc overlaps
            combined[k] = before[k] - v
          else:
            combined[k] = v
        var calls = 0
        proc subtract(a, b: int): int =
          inc calls
          a - b

        checkModel(left.merge(right), overlay)
        checkModel(left.mergeWith(right, subtract), combined)
        check calls == overlaps
        checkModel(left, before)
        checkModel(right, overrides)

    let ids = toSeq(0 ..< 180)
    exercise(ids)
    exercise(ids.mapIt(BadKey(id: it)))

  test "every shared key is resolved once even if the callback replaces both inputs":
    var left: TrieMap[int, int]
    var calls: array[128, int]
    for i in 0 ..< calls.len:
      left[i] = i
    var right = left
    proc combine(a, b: int): int =
      reset(left)
      reset(right)
      inc calls[a]
      a + b

    let merged = left.mergeWith(right, combine)
    check left.len == 0 and right.len == 0
    check merged.len == calls.len
    for i, n in calls:
      check n == 1 and merged[i] == 2 * i

  test "disjoint branches keep their original storage":
    var left, right: TrieMap[BadKey, int]
    for i in 0 ..< 12:
      left[BadKey(id: 3 * i)] = i
      right[BadKey(id: 3 * i + 1)] = -i
    let merged = left.merge(right)
    let a = BadKey(id: 3)
    let b = BadKey(id: 4)
    check merged.len == left.len + right.len
    check unsafeAddr(merged[a]) == unsafeAddr(left[a])
    check unsafeAddr(merged[b]) == unsafeAddr(right[b])
    let empty = initTrieMap[BadKey, int]()
    check merged.merge(empty) == merged and empty.merge(merged) == merged
    check empty.merge(empty).len == 0

  test "a right-biased merge skips branches shared by related snapshots":
    var base: TrieMap[CountedKey, int]
    for i in 0 ..< 4096:
      base[CountedKey(id: i)] = i
    let changed = base.put(CountedKey(id: 20), -1).erase(CountedKey(id: 21))
    keyCompares = 0
    let merged = base.merge(changed)
    check keyCompares < 100
    check merged.len == base.len
    check merged[CountedKey(id: 20)] == -1 and merged[CountedKey(id: 21)] == 21

suite "TrieMap diff":
  test "added, removed and changed":
    let a = toTrieMap({1: "one", 2: "two", 3: "three"})
    let b = a.put(2, "deux").erase(3).put(4, "four")
    check diffOf(a, b) ==
      @[
        (dkAdded, 4, "", "four"),
        (dkRemoved, 3, "three", ""),
        (dkChanged, 2, "two", "deux"),
      ].sorted()
    check diffOf(b, a).len == 3

  test "empty and identical maps":
    let e = initTrieMap[int, int]()
    let a = toTrieMap({1: 1, 2: 2})
    check diffOf(e, e).len == 0
    check diffOf(a, a).len == 0
    check diffOf(e, a) == @[(dkAdded, 1, 0, 1), (dkAdded, 2, 0, 2)]
    check diffOf(a, e) == @[(dkRemoved, 1, 1, 0), (dkRemoved, 2, 2, 0)]

  test "setting an equal value is not a change":
    let a = toTrieMap({1: "x"})
    let b = a.put(1, "x")
    check diffOf(a, b).len == 0

  test "random edits agree with Table, shared and unshared":
    var r = initRand(42)
    for round in 0 ..< 40:
      var a = initTrieMap[int, int]()
      for i in 0 ..< r.rand(3000):
        a[r.rand(5000)] = r.rand(9)
      var b = a
      for i in 0 ..< r.rand(200):
        let k = r.rand(5000)
        if r.rand(2) == 0:
          b.del(k)
        else:
          b[k] = r.rand(9)
      let want = expectedDiff(a.toModel, b.toModel)
      check diffOf(a, b) == want
      # Same contents rebuilt from scratch share no nodes with `a`.
      var fresh = initTrieMap[int, int]()
      for k, v in b:
        fresh[k] = v
      check diffOf(a, fresh) == want

  test "colliding hashes":
    var r = initRand(7)
    for round in 0 ..< 40:
      var a = initTrieMap[BadKey, int]()
      for i in 0 ..< r.rand(40):
        a[BadKey(id: r.rand(60))] = r.rand(3)
      var b = a
      for i in 0 ..< r.rand(20):
        let k = BadKey(id: r.rand(60))
        if r.rand(2) == 0:
          b.del(k)
        else:
          b[k] = r.rand(3)
      check diffOf(a, b) == expectedDiff(a.toModel, b.toModel)

  test "shared subtrees are skipped":
    var a = initTrieMap[CountedKey, int]()
    for i in 0 ..< 100_000:
      a[CountedKey(id: i)] = i
    let b = a.put(CountedKey(id: 500), -1).put(CountedKey(id: 100_001), 1)
    keyCompares = 0
    var n = 0
    for d in diff(a, b):
      inc n
    check n == 2
    check keyCompares < 100

suite "TrieMap updateIt":
  test "updates present and missing keys":
    let m = toTrieMap({"hits": 1})
    let n = m.updateIt("hits", it + 1).updateIt("misses", it + 5)
    check m["hits"] == 1 and "misses" notin m
    check n["hits"] == 2 and n["misses"] == 5 # missing keys start at default(V)
