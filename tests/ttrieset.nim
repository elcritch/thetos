import std/[unittest, random, sequtils, algorithm, hashes]
import std/sets
when defined(thetosTestLocal):
  import thetos/local # the same tests, against the thread-local variants
else:
  import thetos/trieset

type TaggedItem = object
  id: int
  tag: string

proc hash(x: TaggedItem): Hash =
  Hash(x.id mod 3)

proc `==`(a, b: TaggedItem): bool =
  a.id == b.id

suite "TrieSet":
  test "basic insert and erase keep versions":
    let a = toTrieSet([1, 2, 3])
    let b = a.insert(4)
    let c = b.erase(1)
    check a.len == 3 and b.len == 4 and c.len == 3
    check 4 notin a and 4 in b and 1 notin c
    check toSeq(c.items).sorted == @[2, 3, 4]

  test "incl of existing element does not grow":
    var s = toTrieSet(["a"])
    s.incl("a")
    check s.len == 1
    s.excl("missing")
    check s.len == 1

  test "set algebra":
    let a = toTrieSet([1, 2, 3, 4])
    let b = toTrieSet([3, 4, 5])
    check a + b == toTrieSet([1, 2, 3, 4, 5])
    check a * b == toTrieSet([3, 4])
    check a - b == toTrieSet([1, 2])
    check b - a == toTrieSet([5])
    check toTrieSet([3]) <= a
    check not (a <= b)

  test "union and intersection preserve representatives under hash collisions":
    proc tagged(count: int, tag: string): TrieSet[TaggedItem] =
      for i in 0 ..< count:
        result.incl TaggedItem(id: i, tag: tag)

    for (n, m) in [(16, 16), (12, 20), (17, 8), (0, 5), (5, 0)]:
      let left = tagged(n, "left")
      let right = tagged(m, "right")
      let union = left + right
      let common = left * right
      check union.len == max(n, m) and common.len == min(n, m)
      for x in union:
        let fromLeft = x.id >= m or (x.id < n and n < m)
        check x.tag == (if fromLeft: "left" else: "right")
      for x in common:
        check x.id < min(n, m)
        check x.tag == (if n <= m: "left" else: "right")
      check left.len == n and right.len == m

  test "union and intersection of related snapshots match HashSet":
    var a: TrieSet[int]
    var model: HashSet[int]
    for i in 0 ..< 200:
      a.incl(i)
      model.incl(i)
    var b = a
    var edited = model
    for i in countup(0, 400, 3):
      if i in model:
        b.excl(i)
        edited.excl(i)
      else:
        b.incl(i)
        edited.incl(i)
    let union = a + b
    let common = a * b
    check toHashSet(toSeq(union.items)) == model + edited
    check toHashSet(toSeq(common.items)) == model * edited
    check union.len == (model + edited).len and common.len == (model * edited).len

  test "random operations agree with HashSet":
    var r = initRand(42)
    var s = initTrieSet[int]()
    var model = initHashSet[int]()
    var snaps: seq[(TrieSet[int], HashSet[int])]
    for step in 0 ..< 20_000:
      let x = r.rand(2000)
      if r.rand(2) == 0:
        s.excl(x)
        model.excl(x)
      else:
        s.incl(x)
        model.incl(x)
      if step mod 3000 == 0:
        snaps.add((s, model))
    snaps.add((s, model))
    for (snap, m) in snaps:
      check snap.len == m.len
      for x in snap:
        check x in m
      for x in m:
        check x in snap

  test "hash and string":
    check hash(toTrieSet([1, 2, 3])) == hash(toTrieSet([3, 2, 1]))
    check $toTrieSet([7]) == "{7}"

suite "TrieSet diff":
  test "added and removed":
    let a = toTrieSet([1, 2, 3])
    let b = a.erase(1).insert(4).insert(2)
    var got: seq[(DiffKind, int)]
    for d in diff(a, b):
      got.add (d.kind, d.item)
    check got.sorted() == @[(dkAdded, 4), (dkRemoved, 1)]

  test "random edits agree with HashSet":
    var r = initRand(5)
    for round in 0 ..< 40:
      var a = initTrieSet[int]()
      for i in 0 ..< r.rand(3000):
        a.incl r.rand(5000)
      var b = a
      for i in 0 ..< r.rand(200):
        let x = r.rand(5000)
        if r.rand(1) == 0:
          b.excl x
        else:
          b.incl x
      var want: seq[(DiffKind, int)]
      for x in a:
        if x notin b:
          want.add (dkRemoved, x)
      for x in b:
        if x notin a:
          want.add (dkAdded, x)
      var got: seq[(DiffKind, int)]
      for d in diff(a, b):
        got.add (d.kind, d.item)
      check got.sorted() == want.sorted()
