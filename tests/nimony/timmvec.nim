import std/[assertions, hashes]
import thetos/immvec
from thetos/private/runtime import liveAllocations

proc checkVectors() =
  let empty = default(ImmVec[int])
  assert empty.len == 0 and empty == toImmVec(newSeq[int]())
  var words = @["alpha", "beta", "gamma"]
  let vec = toImmVec(move words)
  assert vec.len == 3 and vec[1] == "beta" and vec[^1] == "gamma"
  let alias = vec
  assert sameVec(alias, vec) and alias == toImmVec(["alpha", "beta", "gamma"])
  assert hash(vec) == hash(toImmVec(["alpha", "beta", "gamma"]))
  var seen: seq[string] = @[]
  for word in vec:
    seen.add word
  assert seen == @["alpha", "beta", "gamma"]

let before = liveAllocations()
checkVectors()
assert liveAllocations() == before
