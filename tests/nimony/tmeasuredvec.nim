import std/assertions
import thetos/measuredvec
from thetos/private/runtime import liveAllocations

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

proc reachesByte(offset: int): proc(sum: Size): bool {.closure.} =
  result = proc(sum: Size): bool {.closure.} =
    sum.bytes > offset

proc checkVectors() =
  var v = toMeasuredVec[string, Size](["one\n", "two\nthree\n", "four"])
  assert v.len == 3 and v.total.bytes == 18 and v.total.lines == 3
  assert v.sumBefore(2).bytes == 14 and v[1] == "two\nthree\n"
  let found = v.seek(reachesByte(6))
  assert found.index == 1 and found.before.bytes == 4
  let snapshot = v
  v = v.splice(1, 1, ["2\n"])
  v.add "five"
  v = v.insert(0, "zero\n")
  assert v.len == 5 and v[0] == "zero\n" and v[^1] == "five"
  assert snapshot.len == 3 and snapshot[1] == "two\nthree\n"
  v = v.erase(0, 2)
  assert v.len == 3 and v[0] == "2\n"
  assert (v.take(1) & v.drop(1)) == v

let before = liveAllocations()
checkVectors()
assert liveAllocations() == before
