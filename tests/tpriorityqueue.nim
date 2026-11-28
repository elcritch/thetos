import std/[algorithm, hashes, heapqueue, options, random, sequtils, unittest]
when defined(thetosTestLocal):
  import thetos/local
else:
  import thetos/priorityqueue
from thetos/box import `[]`
from thetos/private/core import allocCount, liveAllocations
import ./fixtures/falliblecopy

var comparisonsBeforeFailure = -1

proc `<`(a, b: FallibleCopy): bool =
  if comparisonsBeforeFailure == 0:
    raise newException(ValueError, "comparison failed")
  if comparisonsBeforeFailure > 0:
    dec comparisonsBeforeFailure
  a.value[] < b.value[]

type Job = object
  priority, id: int

proc `<`(a, b: Job): bool =
  a.priority < b.priority

suite "PriorityQueue":
  test "minimum access, functional updates and empty queues":
    checkNoLeaks:
      var q = initPriorityQueue[int]()
      check q.isEmpty and q.len == 0 and q.get.isNone and q.getOrDefault(8) == 8
      expect IndexDefect:
        discard q.peek
      expect IndexDefect:
        discard q.pop()
      expect IndexDefect:
        discard q.popMin()
      q.push(5)
      let snapshot = q
      let later = snapshot.insert(3).insert(3)
      check later.peek == 3 and later.get == some(3) and later.getOrDefault(8) == 3
      check toSeq(later.popMin()) == @[3, 5]
      check snapshot.len == 1 and q.pop() == 5 and q.isEmpty
      check snapshot.meld(q) == snapshot and q.meld(snapshot) == snapshot
      check $later == "[3, 3, 5]" and hash(later) == hash(toPriorityQueue([3, 5, 3]))

  test "related heaps preserve every occurrence and their snapshots":
    checkNoLeaks:
      let base = toPriorityQueue([4, 1, 3])
      let left = base.insert(0)
      let right = base.insert(2)
      var merged = left.meld(right)
      let expected = @[0, 1, 1, 2, 3, 3, 4, 4]
      var seen: seq[int]
      for item in merged:
        reset(merged)
        seen.add(item)
      check seen == expected and merged.isEmpty
      check toSeq(base.meld(base)) == @[1, 1, 3, 3, 4, 4]
      check toSeq(left) == @[0, 1, 3, 4] and toSeq(right) == @[1, 2, 3, 4]

      let jobs = toPriorityQueue([Job(priority: 2, id: 7), Job(priority: 1, id: 3)])
      let batch = jobs.meld(jobs.insert(Job(priority: 1, id: 8)))
      let drained = toSeq(batch)
      check drained.mapIt(it.priority) == @[1, 1, 1, 2, 2]
      check drained.mapIt(it.id).sorted == @[3, 3, 7, 7, 8]

  test "branching pushes, pops and melds agree with heapqueue":
    checkNoLeaks:
      var queues: array[6, PriorityQueue[int]]
      var model: array[6, HeapQueue[int]]
      var rng = initRand(928)
      for step in 0 ..< 1600:
        let i = rng.rand(queues.high)
        let j = rng.rand(queues.high)
        case rng.rand(5)
        of 0 .. 2:
          let x = rng.rand(30)
          queues[i].push(x)
          model[i].push(x)
        of 3:
          if model[i].len > 0:
            check queues[i].pop() == model[i].pop()
        of 4:
          queues[i] = queues[j]
          model[i] = model[j]
        else:
          if queues[i].len + queues[j].len < 96:
            queues[i] = queues[i].meld(queues[j])
            let incoming = model[j]
            for k in 0 ..< incoming.len:
              model[i].push(incoming[k])
        check queues[i].len == model[i].len
        if model[i].len > 0:
          check queues[i].peek == model[i][0]
        if step mod 31 == 0:
          var reference = model[i]
          var ordered: seq[int]
          while reference.len > 0:
            ordered.add(reference.pop())
          check toSeq(queues[i]) == ordered

  test "a meld shares the untouched subtrees":
    checkNoLeaks:
      var a, b: PriorityQueue[int]
      for i in 0 ..< 2048:
        a.push(2 * i)
        b.push(2 * i + 1)
      let before = allocCount()
      let combined = a.meld(b)
      check allocCount() - before < 32
      check combined.len == 4096 and combined.peek == 0
      check a.len == 2048 and a.peek == 0 and b.len == 2048 and b.peek == 1

  test "self-meld checks logical size even for shared nodes":
    checkNoLeaks:
      var q = toPriorityQueue([42])
      for i in 0 ..< sizeof(int) * 8 - 2:
        q = q.meld(q)
      let size = q.len
      expect OverflowDefect:
        discard q.meld(q)
      check size == high(int) div 2 + 1 and q.peek == 42
      check q.pop() == 42 and q.len == size - 1

  test "descending inserts release a long left spine":
    checkNoLeaks:
      var q: PriorityQueue[int]
      for i in countdown(50_000, 1):
        q.push(i)
      check q.len == 50_000 and q.peek == 1

  test "raising copies or comparisons release partial melds":
    checkNoLeaks:
      var a, b: PriorityQueue[FallibleCopy]
      for i in 0 ..< 32:
        a.push(fallibleValue(2 * i))
        b.push(fallibleValue(2 * i + 1))
      var copyFailures, comparisonFailures: int
      for budget in 0 .. 12:
        let live = liveAllocations()
        copiesBeforeFailure = budget
        try:
          discard a.meld(b)
        except ValueError:
          inc copyFailures
        finally:
          copiesBeforeFailure = -1
        check liveAllocations() == live
        comparisonsBeforeFailure = budget
        try:
          discard a.meld(b)
        except ValueError:
          inc comparisonFailures
        finally:
          comparisonsBeforeFailure = -1
        check liveAllocations() == live
      check copyFailures > 1 and comparisonFailures > 1
      let old = a
      expectCopyFailure(0):
        discard a.pop()
      comparisonsBeforeFailure = 0
      try:
        expect ValueError:
          a.push(fallibleValue(2))
        expect ValueError:
          discard a.pop()
      finally:
        comparisonsBeforeFailure = -1
      check a == old and a.peek.value[] == 0 and b.peek.value[] == 1
