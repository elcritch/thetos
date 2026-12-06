## MeasuredVec: a persistent vector with running totals. Checked against a
## plain seq under random edits, with the tree's invariants verified after
## each one.

import std/[importutils, random, sequtils, unittest]
import thetos/measuredvec {.all.}
import thetos/box
from thetos/private/runtime import liveAllocations
import ./fixtures/falliblecopy

privateAccess(MeasuredVec)
privateAccess(MeasuredNode)
privateAccess(MeasuredEntry)

when compileOption("threads"):
  import std/typedthreads

type Size = object
  bytes, lines: int

proc `+`(a, b: Size): Size =
  Size(bytes: a.bytes + b.bytes, lines: a.lines + b.lines)

proc measure(text: string): Size =
  var lines = 0
  for c in text:
    if c == '\n':
      inc lines
  Size(bytes: text.len, lines: lines)

proc measure(x: int): int =
  x

proc measure(x: FallibleCopy): int =
  1

proc measureAll(items: openArray[string]): Size =
  for item in items:
    result = result + measure(item)

proc checkTree(link: MeasuredLink[string, Size]): (int, int, Size) =
  ## Returns height, count and total, checking each node's cached values.
  if link.isEmpty:
    return (0, 0, Size())
  let node = link[]
  let (leftHeight, leftCount, leftTotal) = checkTree(node.left)
  let (rightHeight, rightCount, rightTotal) = checkTree(node.right)
  doAssert abs(leftHeight - rightHeight) <= 1, "unbalanced"
  doAssert node.height == 1 + max(leftHeight, rightHeight)
  doAssert node.count == leftCount + 1 + rightCount
  doAssert node.entry[].measure == measure(node.entry[].item)
  doAssert node.total == leftTotal + node.entry[].measure + rightTotal
  (node.height, node.count, node.total)

proc checkMatches(v: MeasuredVec[string, Size], model: seq[string]) =
  discard checkTree(v.root)
  check v.len == model.len
  check v.total == measureAll(model)
  var index = 0
  for item in v:
    check item == model[index]
    inc index
  for i in 0 ..< model.len:
    check v[i] == model[i] and v.measureAt(i) == measure(model[i])
  for i in 0 .. model.len:
    check v.sumBefore(i) == measureAll(model.toOpenArray(0, i - 1))

proc word(r: var Rand): string =
  for _ in 0 ..< r.rand(6):
    result.add(
      if r.rand(3) == 0:
        '\n'
      else:
        char(ord('a') + r.rand(25))
    )

suite "MeasuredVec":
  test "empty vectors":
    let v = initMeasuredVec[string, Size]()
    check v.len == 0 and v.isEmpty and v.total == Size()
    check v.sumBefore(0) == Size()
    check v.seek(
      proc(sum: Size): bool =
        sum.bytes > 0
    ) == (0, Size())
    expect IndexDefect:
      discard v[0]
    expect IndexDefect:
      discard v.sumBefore(1)

  test "seek finds the item where a running total is reached":
    let v = toMeasuredVec[int, int]([3, 0, 4, 2])
    check v.seek(
      proc(sum: int): bool =
        sum > 0
    ) == (0, 0)
    check v.seek(
      proc(sum: int): bool =
        sum > 3
    ) == (2, 3)
    check v.seek(
      proc(sum: int): bool =
        sum >= 3
    ) == (0, 0)
    check v.seek(
      proc(sum: int): bool =
        sum > 8
    ) == (3, 7)
    check v.seek(
      proc(sum: int): bool =
        sum > 9
    ) == (4, 9)
    check v.measureAt(2) == 4 and v[^1] == 2

  test "random edits match a seq and keep the tree balanced":
    var r = initRand(7)
    var v = initMeasuredVec[string, Size]()
    var model: seq[string]
    for step in 0 ..< 400:
      case r.rand(6)
      of 0, 1:
        let item = r.word()
        v.add item
        model.add item
      of 2:
        let index = r.rand(model.len)
        let item = r.word()
        v = v.insert(index, item)
        model.insert(item, index)
      of 3:
        if model.len > 0:
          let index = r.rand(model.high)
          let item = r.word()
          v[index] = item
          model[index] = item
      of 4:
        if model.len > 0:
          let first = r.rand(model.high)
          let count = r.rand(min(3, model.len - first))
          v = v.erase(first, count)
          model.delete(first ..< first + count)
      else:
        let first = r.rand(model.len)
        let count = r.rand(min(4, model.len - first))
        var items: seq[string]
        for _ in 0 ..< r.rand(5):
          items.add r.word()
        v = v.splice(first, count, items)
        model[first ..< first + count] = items
      checkMatches(v, model)

  test "seek agrees with a linear scan":
    var r = initRand(11)
    var items: seq[string]
    for _ in 0 ..< 200:
      items.add r.word()
    let v = toMeasuredVec[string, Size](items)
    let total = measureAll(items)
    for offset in 0 .. total.bytes:
      var index = 0
      var before = Size()
      while index < items.len and before.bytes + items[index].len <= offset:
        before = before + measure(items[index])
        inc index
      check v.seek(
        proc(sum: Size): bool =
          sum.bytes > offset
      ) == (index, before)

  test "edits share structure and leave earlier versions intact":
    let original = toMeasuredVec[string, Size](["a", "bb", "ccc", "dddd"])
    var edited = original
    edited = edited.splice(1, 2, ["x"])
    check $original == "[a, bb, ccc, dddd]" and $edited == "[a, x, dddd]"
    check original.take(2) == toMeasuredVec[string, Size](["a", "bb"])
    check original.drop(3) == toMeasuredVec[string, Size](["dddd"])
    check (original.take(1) & original.drop(1)) == original
    var joined = original.take(2)
    joined.add original.drop(2)
    check joined == original and joined.total.bytes == 10
    check sameBox(original.take(10).root, original.root)

  test "bounds that would overflow are rejected":
    let v = toMeasuredVec[int, int]([1, 2])
    expect IndexDefect:
      discard v.erase(1, high(int))
    expect IndexDefect:
      discard v.splice(2, high(int), [3])

  test "failed element copies release partial vectors":
    checkNoLeaks:
      let source = [fallibleValue(1), fallibleValue(2), fallibleValue(3)]
      expectCopyFailure(1):
        discard toMeasuredVec[FallibleCopy, int](source)
    checkNoLeaks:
      let v = toMeasuredVec[FallibleCopy, int]([fallibleValue(1)])
      let source = [fallibleValue(2), fallibleValue(3)]
      expectCopyFailure(1):
        discard v.splice(0, 1, source)
      check v.len == 1 and v[0].value[] == 1

  test "every node is freed":
    let before = liveAllocations()
    block:
      var v = toMeasuredVec[string, Size](["a", "bb", "ccc"])
      let snapshot = v
      v = v.splice(1, 1, ["x", "y"])
      v = v.erase(0)
      check snapshot.len == 3 and v.len == 3
    check liveAllocations() == before

  when compileOption("threads"):
    test "versions can be read on other threads":
      proc read(v: MeasuredVec[int, int]) {.thread.} =
        for i in 0 ..< 100:
          doAssert v.total == 4950 and v.sumBefore(50) == 1225

      var items: seq[int]
      for i in 0 ..< 100:
        items.add i
      let v = toMeasuredVec[int, int](items)
      var threads: array[2, Thread[MeasuredVec[int, int]]]
      for thread in threads.mitems:
        createThread(thread, read, v)
      joinThreads(threads)
