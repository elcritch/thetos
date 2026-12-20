## FlexVec tests. Built with `-d:thetosDebug` (for `checkInvariants`) and
## `-d:thetosTrackAllocs` (for leak checks); see tflexvec.nims.
## tflexdeque.nim includes this file to run the same tests on `FlexDeque`.

import std/[unittest, random, hashes, options]
when not declared(testDeque):
  const testDeque = false
when testDeque:
  # `FlexVec` below names `FlexDeque`; see the aliases after the imports.
  when defined(thetosTestLocal):
    import thetos/local except FlexVec, toFlexVec, initFlexVec
  else:
    import thetos/trievec
    import thetos/flexvec except FlexVec, toFlexVec, initFlexVec
elif defined(thetosTestLocal):
  import thetos/local # the same tests, against the thread-local variants
else:
  import thetos/[flexvec, trievec]
import ./fixtures/falliblecopy

when testDeque:
  type FlexVec[T] = FlexDeque[T]

  proc initFlexVec[T](): FlexVec[T] =
    initFlexDeque[T]()

  proc toFlexVec[T](xs: openArray[T]): FlexVec[T] =
    toFlexDeque(xs)

  proc toFlexVec[T](t: TrieVec[T]): FlexVec[T] =
    toFlexDeque(t)

type Digit = range[0'u8 .. 9'u8]

proc `==`(a, b: Digit): bool =
  ord(a) mod 2 == ord(b) mod 2

type ComparedElement = object
  value: int

var comparedLeft, comparedRight: FlexVec[ComparedElement]
var comparisonCount: int

proc `==`(a, b: ComparedElement): bool =
  inc comparisonCount
  reset(comparedLeft)
  reset(comparedRight)
  a.value == b.value

proc toSeq[T](v: FlexVec[T]): seq[T] =
  for x in v:
    result.add x

proc agrees[T](v: FlexVec[T], model: seq[T]): bool =
  discard v.checkInvariants()
  if v.len != model.len:
    return false
  var i = 0
  for x in v:
    if x != model[i]:
      return false
    inc i
  for j in 0 ..< model.len:
    if v[j] != model[j]:
      return false
  true

proc rangeVec(a, b: int): FlexVec[int] =
  for i in a ..< b:
    result.add i

suite "FlexVec":
  test "empty vector":
    let v = initFlexVec[int]()
    check v.len == 0
    check v == default(FlexVec[int])
    check $v == "[]"
    check toSeq(v).len == 0
    expect IndexDefect:
      discard v[0]
    var w = v
    expect IndexDefect:
      discard w.pop()
    check (v & v).len == 0
    check v.take(3).len == 0
    check v.drop(3).len == 0
    check v[0 .. -1].len == 0
    discard v.checkInvariants()

  test "basic API":
    var v = toFlexVec([1, 2, 3])
    let w = pushBack[int](v, 4)
    v[0] = 10
    check v == toFlexVec([10, 2, 3])
    check w == toFlexVec([1, 2, 3, 4])
    check v[^1] == 3 and v.first == 10 and v.last == 3
    check v.high == 2 and v.low == 0
    check $v == "[10, 2, 3]"
    check v.put(1, 7)[1] == 7 and v[1] == 2
    check v.update(
      2,
      proc(x: int): int =
        x * 2,
    )[2] == 6
    check v.popBack() == toFlexVec([10, 2])
    check v.pop() == 3 and v.len == 2
    var pairs: seq[(int, int)]
    for p in w.pairs:
      pairs.add p
    check pairs == @[(0, 1), (1, 2), (2, 3), (3, 4)]
    check hash(toFlexVec([1, 2])) == hash(toFlexVec([1, 2]))
    check toFlexVec(["a"]) & toFlexVec(["b"]) == toFlexVec(["a", "b"])

  when not testDeque:
    test "explicit type arguments work for vector operations":
      proc doubled(x: int): int =
        x * 2

      var v = toFlexVec([1, 2, 3])
      let w = `[]`[int, int, int](v, 1 .. 2)
      let joined = `&`[int](v, w)
      add[int](v, w)
      check `==`[int](v, joined)
      check update[int, typeof(doubled)](w, 0, doubled) == toFlexVec([4, 3])
      check updateIt[int](w, 0, it * 2) == toFlexVec([4, 3])
      when not defined(thetosTestLocal):
        let append = flexvec.pushBack[int]
        check append(w, 4) == toFlexVec([2, 3, 4])
      var seen: seq[int]
      for x in items[int](w):
        seen.add x
      check seen == @[2, 3]

  test "flex operations":
    let v = rangeVec(0, 100)
    check toSeq(v.drop(30)) == toSeq(rangeVec(30, 100))
    check toSeq(v.take(30)) == toSeq(rangeVec(0, 30))
    check toSeq(v[10 .. 19]) == toSeq(rangeVec(10, 20))
    check toSeq(v[^10 .. ^1]) == toSeq(rangeVec(90, 100))
    check v.pushFront(-1)[0] == -1 and v.pushFront(-1).len == 101
    check toSeq(v.insert(50, -5))[49 .. 51] == @[49, -5, 50]
    check v.insert(100, -5)[100] == -5
    check toSeq(v.erase(0))[0] == 1 and v.erase(99).len == 99
    expect IndexDefect:
      discard v.insert(101, 0)
    expect IndexDefect:
      discard v.erase(100)
    expect IndexDefect:
      discard v[5 .. 100]
    var u = v
    u.add(v)
    check toSeq(u) == toSeq(v) & toSeq(v)
    u.add(u) # aliasing
    check u.len == 400 and u[399] == 99
    discard u.checkInvariants()

  test "splice replaces a range and accepts its own source as a replacement":
    checkNoLeaks:
      let source = rangeVec(0, 3000).pushFront(-1)
      let replacement = rangeVec(1000, 1150)
      let empty = initFlexVec[int]()
      let model = toSeq(source)
      let result = source.splice(1031, 370, replacement)
      check result.agrees(model[0 ..< 1031] & toSeq(replacement) & model[1401 .. ^1])
      check unsafeAddr(result[100]) == unsafeAddr(source[100])
      check unsafeAddr(result[^100]) == unsafeAddr(source[^100])
      check source.splice(0, source.len, empty).len == 0
      check source.splice(0, source.len, replacement) == replacement
      check source.splice(0, 0, replacement) == replacement & source
      check source.splice(source.len, 0, replacement) == source & replacement
      check source.splice(4, 0, empty) == source
      check source.splice(4, 2, source).agrees(model[0 ..< 4] & model & model[6 .. ^1])
      check empty.splice(0, 0, replacement) == replacement
      expect IndexDefect:
        discard source.splice(source.len + 1, 0, empty)
      expect IndexDefect:
        discard source.splice(source.len, 1, empty)
      expect IndexDefect:
        discard source.splice(1, high(int), empty)
      check source.agrees(model) and replacement.len == 150

  when testDeque:
    test "popFirst drains the head, tree and tail in FIFO order":
      checkNoLeaks:
        var q = rangeVec(0, 1200)
        for i in 1 .. 65:
          q = q.pushFront(-i)
        let snapshot = q
        for i in -65 ..< 1200:
          check q.popFirst() == i
          if i mod 32 == 0:
            discard q.checkInvariants()
        check q.len == 0
        expect IndexDefect:
          discard q.popFirst()
        check snapshot.first == -65 and snapshot.last == 1199

  test "equality across trees with different leaf boundaries":
    var r = initRand(11)
    proc pieces(n: int, r: var Rand): FlexVec[int] =
      var i = 0
      while i < n:
        let k = min(1 + r.rand(40), n - i)
        result = result & rangeVec(i, i + k)
        i += k

    for n in [1, 31, 32, 33, 500, 5000]:
      let a = rangeVec(0, n)
      let b = pieces(n, r)
      check b.checkInvariants().relaxed > 0 or n <= 33
      check a == b and b == a
      check a.drop(1) == b.drop(1)
      for i in [0, n div 2, n - 1]:
        check a != b.put(i, -1) and b.put(i, -1) != a
      let s = toFlexVec(["x", "y"]) & toFlexVec(["z"])
      check s == toFlexVec(["x", "y", "z"])
      check s != toFlexVec(["x", "y", "w"])
      var c: FlexVec[char]
      var model: seq[char]
      while c.len < n:
        var piece: FlexVec[char]
        for k in 0 .. r.rand(150):
          piece.add char(ord('a') + (c.len + k) mod 26)
        c = c & piece
      for x in c:
        model.add x
      check c == toFlexVec(model) and toFlexVec(model) == c
      model[^1] = '!'
      check c != toFlexVec(model)

  test "snapshot identity requires sharing the entire vector":
    let original = rangeVec(0, 100)
    let alias = original
    let rebuilt = rangeVec(0, 100)
    let changedRoot = original.put(0, original.first)
    let changedTail = original.put(original.high, original.last)
    check sameSnapshot[int](original, alias)
    check original == rebuilt and not sameSnapshot(original, rebuilt)
    check original == changedRoot and not sameSnapshot(original, changedRoot)
    check original == changedTail and not sameSnapshot(original, changedTail)
    check sameSnapshot(initFlexVec[int](), original.take(0))
    check not sameSnapshot(original, initFlexVec[int]())

  test "equality checks NaN even when leaves are shared":
    var values: array[33, float]
    values[0] = NaN
    let v = toFlexVec(values)
    let changedTail = v.put(32, 1.0).put(32, 0.0)
    let nested = toFlexVec([v])
    let withHead = toFlexVec([1.0, 2.0]).pushFront(NaN)
    check sameSnapshot(v, v)
    check v != v
    check v != changedTail and changedTail != v
    check nested != nested
    check withHead != withHead.put(2, 2.0)
    check toFlexVec([0.0]) == toFlexVec([-0.0])

  test "equality uses the element comparator for one-byte ranges":
    check toFlexVec([Digit(1)]) == toFlexVec([Digit(3)])
    check toFlexVec([Digit(1)]) != toFlexVec([Digit(2)])

  test "equality keeps the compared versions alive during reassignment":
    checkNoLeaks:
      comparisonCount = 0
      for i in 0 ..< 65:
        comparedLeft.add ComparedElement(value: i)
        comparedRight.add ComparedElement(value: i)
      let equal = comparedLeft == comparedRight
      check equal
      check comparisonCount == 65
      check comparedLeft.len == 0 and comparedRight.len == 0

  test "converts from TrieVec":
    let t = toTrieVec([1, 2, 3, 4])
    check toFlexVec(t) == toFlexVec([1, 2, 3, 4])
    var big: TrieVec[int]
    for i in 0 ..< 5000:
      big.add i
    let f = toFlexVec(big)
    check f.len == 5000 and f[4999] == 4999
    check f.checkInvariants().relaxed == 0

  test "appends stay regular":
    var v: FlexVec[int]
    for i in 0 ..< 40_000:
      v.add i
    let stats = v.checkInvariants()
    check stats.relaxed == 0
    # 39,968 elements in the tree need four levels (32^3 = 32,768).
    check stats.depth == 4
    for i in countdown(39_999, 0):
      check v.pop() == i
      if i mod 997 == 0:
        discard v.checkInvariants()
    check v.len == 0

  test "front edits go through the head leaf":
    checkNoLeaks:
      var v: FlexVec[int]
      var model: seq[int]
      var snaps: seq[(FlexVec[int], seq[int])]
      for i in 0 ..< 1000:
        v = v.pushFront(i)
        model.insert(i, 0)
        if i mod 97 == 0:
          snaps.add (v, model)
      check v.agrees(model)
      for (snap, m) in snaps:
        check snap.agrees(m)

      # Elements in the head can be replaced, taken and dropped.
      var w = v
      w[0] = -1
      w[1] = -2
      check w[0] == -1 and w[1] == -2 and v[0] == 999
      check w.take(1).agrees(@[-1])
      check w.take(3).agrees(@[-1, -2, model[2]])

      # Repeated small drops keep the rest of a leaf as the head.
      var d = v
      var dm = model
      for k in 0 ..< 300:
        d = d.drop(1 + k mod 3)
        dm = dm[1 + k mod 3 .. ^1]
        if k mod 37 == 0:
          check d.agrees(dm)
      check d.agrees(dm)

      # Concatenation with heads on both sides.
      let both = d & v.drop(5)
      check both.agrees(dm & model[5 .. ^1])
      var tiny = toFlexVec([7, 8]).pushFront(6)
      tiny.add(v.drop(1).take(3))
      check tiny.agrees(@[6, 7, 8] & model[1 .. 3])

      var seen = 0
      for (p, n) in both.chunks:
        for k in 0 ..< n:
          check p[k] == (dm & model[5 .. ^1])[seen + k]
        seen += n
      check seen == both.len

  test "chunk iteration keeps its version alive during reassignment":
    var v = rangeVec(0, 2100)
    var seen = 0
    for (p, n) in v.chunks:
      v = default(FlexVec[int])
      for i in 0 ..< n:
        check p[i] == seen
        inc seen
    check seen == 2100

  test "regular indexing preserves offsets across radix boundaries":
    let v = rangeVec(0, 32768 + 65)
    check v.checkInvariants().relaxed == 0
    for boundary in [32, 1024, 32768]:
      for i in boundary - 1 .. boundary + 1:
        check v[i] == i
        let changed = v.put(i, -1)
        check changed[i] == -1 and v[i] == i
        check changed[i - 1] == i - 1 and changed[i + 1] == i + 1

  test "one-byte elements use wider leaves across tree levels":
    var model = newSeq[byte](128 * 65 + 1)
    for i in 0 ..< model.len:
      model[i] = byte((i xor (i shr 7)) and 255)
    let v = toFlexVec(model)
    let stats = v.checkInvariants()
    check stats.leaves == 65 and stats.depth == 3 and stats.relaxed == 0
    check v.agrees(model)

    var seen = 0
    for (_, n) in v.chunks:
      check n == min(128, model.len - seen)
      seen += n
    check seen == model.len

    let left = v.take(4205)
    let right = v.drop(4011)
    check (left & right).agrees(model[0 ..< 4205] & model[4011 .. ^1])
    var edited = left
    edited.add [byte(255), byte(0)]
    check edited.agrees(model[0 ..< 4205] & @[byte(255), byte(0)])
    check edited.pop() == 0 and left.len == 4205

  test "appending past high(int) preserves shared vectors":
    checkNoLeaks:
      var v = toFlexVec([1])
      for i in 0 ..< sizeof(int) * 8 - 2:
        v.add(v)
      let size = v.len
      expect OverflowDefect:
        v.add(v)
      check v.len == size
      check v.last == 1

      var full = v & v.take(size - 1)
      check full.len == high(int)
      expect OverflowDefect:
        full.add(2)
      expect OverflowDefect:
        discard full.pushBack(2)
      expect OverflowDefect:
        discard full.splice(0, 0, toFlexVec([2]))
      check full.len == high(int)
      check full.last == 1
      var almostFull = full.take(high(int) - 1)
      expect OverflowDefect:
        almostFull.add([2, 3])
      check almostFull.len == high(int) - 1 and almostFull.last == 1
      expect IndexDefect:
        discard v[0 .. high(int)]

  test "wide leaves support indexing near high(int)":
    checkNoLeaks:
      var v = toFlexVec([byte(3), byte(7)])
      for i in 0 ..< sizeof(int) * 8 - 3:
        v.add(v)
      let full = v & v.take(v.len - 1)
      check full.len == high(int)
      check full[v.len - 1] == 7 and full[v.len] == 3
      check full[high(int) - 2] == 7 and full[^1] == 3

  test "deep trees from repeated concatenation":
    var v = rangeVec(0, 37)
    var model = toSeq(v)
    while v.len < 1_500_000:
      v = v & v.drop(3)
      model = model & model[3 .. ^1]
    let stats = v.checkInvariants()
    check stats.depth >= 4
    check v.len == model.len
    var r = initRand(5)
    for _ in 0 ..< 2000:
      let i = r.rand(v.high)
      check v[i] == model[i]
    for _ in 0 ..< 40:
      let a = r.rand(v.high)
      let b = r.rand(a .. v.high)
      let s = v[a .. b]
      discard s.checkInvariants()
      check s.len == b - a + 1
      check s[0] == model[a] and s[^1] == model[b]
      let joined = v.take(a) & s & v.drop(b + 1)
      discard joined.checkInvariants()
      check joined.len == v.len
      for _ in 0 ..< 20:
        let i = r.rand(joined.high)
        check joined[i] == model[i]

  test "random operations agree with seq and snapshots stay frozen":
    checkNoLeaks:
      for seed in 1 .. 12:
        var r = initRand(seed)
        var v: FlexVec[int]
        var model: seq[int]
        var snaps: seq[(FlexVec[int], seq[int])]
        for step in 0 ..< 1200:
          let x = r.rand(1_000_000)
          case r.rand(12)
          of 0, 1:
            for _ in 0 ..< r.rand(1 .. 80):
              v.add x
              model.add x
          of 2:
            if v.len > 0:
              check v.pop() == model.pop()
          of 3:
            if v.len > 0:
              let i = r.rand(v.high)
              v[i] = x
              model[i] = x
          of 4:
            let n = r.rand(v.len)
            v = v.take(n)
            model.setLen(n)
          of 5:
            let n = r.rand(v.len)
            v = v.drop(n)
            model = model[n .. ^1]
          of 6:
            # Concatenate a piece of a snapshot or of itself.
            let (src, srcModel) =
              if snaps.len > 0 and r.rand(1) == 0:
                snaps[r.rand(snaps.high)]
              else:
                (v, model)
            if src.len > 0:
              let a = r.rand(src.high)
              let b = r.rand(a .. src.high)
              v.add(src[a .. b])
              model.add srcModel[a .. b]
          of 7:
            let i = r.rand(v.len)
            v = v.insert(i, x)
            model.insert(x, i)
          of 8:
            if v.len > 0:
              let i = r.rand(v.high)
              v = v.erase(i)
              model.delete(i)
          of 9:
            # Runs long enough to fill the head and push it into the tree.
            for k in 0 ..< r.rand(1 .. 70):
              v = v.pushFront(x + k)
              model.insert(x + k, 0)
          of 10:
            if v.len > 0:
              let a = r.rand(v.high)
              let b = r.rand(a .. v.high)
              v = v[a .. b]
              model = model[a .. b]
          else:
            if v.len < 20_000:
              v.add(v)
              model = model & model
          if v.len > 30_000:
            v = v.take(5_000)
            model.setLen(5_000)
          if step mod 7 == 0:
            snaps.add (v, model)
          if step mod 25 == 0:
            check agrees(v, model)
          else:
            discard v.checkInvariants()
            check v.len == model.len
            if v.len > 0:
              let i = r.rand(v.high)
              check v[i] == model[i]
        check agrees(v, model)
        for (s, m) in snaps:
          check agrees(s, m)

  test "strings are copied and destroyed":
    checkNoLeaks:
      var v: FlexVec[string]
      for i in 0 ..< 3000:
        v.add $i
      let w = v[100 .. 2900] & v.drop(2000)
      check w[0] == "100" and w[^1] == "2999"
      var u = w.insert(5, "x").erase(0)
      u[3] = "y"
      check u[3] == "y" and w[4] == "104"

  test "nested containers":
    checkNoLeaks:
      var v: FlexVec[FlexVec[int]]
      for i in 0 ..< 200:
        v.add rangeVec(0, i)
      let w = v & v.drop(50)
      check w[250][9] == 9
      check w.len == 350

proc fallible(n: int, offset = 0): FlexVec[FallibleCopy] =
  for i in 0 ..< n:
    result.add fallibleValue(offset + i)

suite "FlexVec exception safety":
  vectorCopyTests(toFlexVec)

  test "failed short concatenation preserves the destination":
    checkNoLeaks:
      var v = fallible(3)
      let source = v
      let other = fallible(3, 10)
      expectCopyFailure(1):
        v.add(other)
      check v == source
      # Prepending shares the existing leaves; only a shared head is copied.
      let front = source.pushFront(fallibleValue(-1)).pushFront(fallibleValue(-2))
      check front.len == 5 and source.len == 3
      expectCopyFailure(1):
        discard front.pushFront(fallibleValue(-3))
      check front.len == 5 and front[0] == fallibleValue(-2) and
        front[1] == fallibleValue(-1)

  test "failed slicing, insertion and conversion release their allocations":
    checkNoLeaks:
      let source = fallible(35)
      let trie = toTrieVec([fallibleValue(1), fallibleValue(2), fallibleValue(3)])
      expectCopyFailure(1):
        discard source.drop(1)
      expectCopyFailure(1):
        discard source[1 .. 3]
      expectCopyFailure(1):
        discard source.insert(1, fallibleValue(-1))
      expectCopyFailure(1):
        discard source.erase(1)
      expectCopyFailure(1):
        discard source.splice(1, 3, source)
      expectCopyFailure(1):
        discard toFlexVec(trie)
      check source.len == 35
      check trie.len == 3

  when testDeque:
    test "a failed popFirst leaves a shared deque and its front intact":
      checkNoLeaks:
        var q = fallible(40).pushFront(fallibleValue(-1)).pushFront(fallibleValue(-2))
        let before = q
        expectCopyFailure(0):
          discard q.popFirst()
        check q == before and q.len == 42
        check q.popFirst() == fallibleValue(-2) and before.first == fallibleValue(-2)

  test "failing copies leave vectors unchanged and leak nothing":
    checkNoLeaks:
      var failures = 0
      for budget in 0 ..< 120:
        var v = fallible(700)
        v = v.drop(13) # relaxed left edge
        let snapshot = v
        let other = fallible(45, 1000).drop(7)
        let ops = [
          proc(v: var FlexVec[FallibleCopy]) =
            v.add(other),
          proc(v: var FlexVec[FallibleCopy]) =
            v.add(fallibleValue(-1)),
          proc(v: var FlexVec[FallibleCopy]) =
            v[400] = fallibleValue(-2),
          proc(v: var FlexVec[FallibleCopy]) =
            v[v.high] = fallibleValue(-3),
        ]
        for op in ops:
          var w = v
          copiesBeforeFailure = budget
          try:
            op(w)
          except ValueError:
            inc failures
            check w == snapshot
          copiesBeforeFailure = -1
          discard w.checkInvariants()
        check v == snapshot
      check failures > 0

suite "FlexVec updateIt":
  test "updates one element of a concatenated vector":
    let v = toFlexVec([1, 2, 3]) & toFlexVec([4, 5])
    let w = v.updateIt(3, it * 10)
    check v[3] == 4 and w[3] == 40 and w.len == 5

suite "FlexVec get":
  test "get and getOrDefault do not raise":
    let v = toFlexVec([10, 20]) & toFlexVec([30])
    check v.get(2) == some(30)
    check v.get(3).isNone and v.get(-1).isNone
    check v.getOrDefault(0) == 10 and v.getOrDefault(9, -1) == -1

  test "get represents a stored nil as none":
    var fallback: int
    let missing: ptr int = nil
    let v = toFlexVec([missing, addr fallback])
    check v.get(0).isNone and v.get(1).get == addr fallback
    check v.getOrDefault(0, addr fallback) == nil

when not testDeque:
  suite "FlexVec and FlexDeque together":
    test "equality checks NaN in nodes shared across container types":
      let v = toFlexVec([NaN])
      let d = toFlexDeque(v)
      check sameSnapshot(v, d) and sameSnapshot(d, v)
      check v != d and d != v

    test "snapshot identity checks deque heads":
      let original = toFlexDeque([1, 2]).pushFront(0)
      let changedHead = original.put(0, original.first)
      let flat = toFlexVec(original)
      check sameSnapshot(original, original)
      check original == changedHead and not sameSnapshot(original, changedHead)
      check original == flat and not sameSnapshot(original, flat)

    test "conversions share nodes and keep the elements":
      checkNoLeaks:
        let v = rangeVec(0, 2000)
        let d = toFlexDeque(v)
        check sizeof(FlexDeque[int]) == sizeof(FlexVec[int]) + sizeof(pointer)
        check d.len == 2000 and d == v and v == d
        var front = d
        for i in 1 .. 100:
          front = front.pushFront(-i)
        let back = toFlexVec(front)
        discard back.checkInvariants()
        check back.len == 2100 and back[0] == -100 and back[100] == 0
        check back == front and front.drop(100) == v
        check toFlexVec(initFlexDeque[int]()).len == 0
        check toFlexDeque(toTrieVec([1, 2])) == toFlexVec([1, 2])

    test "concatenation mixes the two types":
      checkNoLeaks:
        var d = toFlexDeque([3, 4])
        for i in countdown(2, 0):
          d = d.pushFront(i)
        let v = rangeVec(5, 600)
        let dv = d & v
        let vd = v & d
        check dv is FlexDeque[int] and vd is FlexVec[int]
        check dv == rangeVec(0, 600)
        check vd == rangeVec(5, 600) & toFlexVec([0, 1, 2, 3, 4])
        discard dv.checkInvariants()
        discard vd.checkInvariants()
        var empty: FlexVec[int]
        empty.add(d)
        check empty == d and empty is FlexVec[int]
        var emptyDeque: FlexDeque[int]
        emptyDeque.add(v)
        check emptyDeque == v

    test "splice keeps the receiver type with mixed replacements":
      let v = rangeVec(0, 150)
      let d = toFlexDeque([5, 6]).pushFront(4)
      let vd = v.splice(20, 50, d)
      let dv = d.splice(1, 1, v)
      check vd is FlexVec[int] and dv is FlexDeque[int]
      check vd == v.take(20) & d & v.drop(70)
      check dv == d.take(1) & v & d.drop(2)

proc `==`(a, b: byte): bool =
  ord(a) + 2 == ord(b)

suite "FlexVec custom byte equality":
  test "byte overrides apply to both independent and shared leaves":
    let v = toFlexVec([1'u8])
    check v == toFlexVec([3'u8])
    check v != v
