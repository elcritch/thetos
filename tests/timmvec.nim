import std/[hashes, unittest]
import thetos
import thetos/private/reftraits

when compileOption("threads"):
  import std/typedthreads

static:
  doAssert holdsNimRefs(ImmVec[ref int])
  doAssert not holdsNimRefs(ImmVec[int])
  doAssert not compiles(
    block:
      var vec = toImmVec([1])
      vec[0] = 2
  )

suite "ImmVec":
  test "default and converted empty vectors compare equal":
    let empty = default(ImmVec[int])
    let converted = toImmVec(newSeq[int]())
    check empty.len == 0
    check empty == converted
    check hash(empty) == hash(converted)
    for item in empty:
      check false
    expect IndexDefect:
      discard empty[0]

  test "freezing a sequence copies it, or moves its items without copying them":
    var source = @[1, 2, 3]
    let snapshot = toImmVec(source)
    source[1] = 4
    check snapshot[1] == 2
    var words = @["alpha", "beta"]
    let bytes = cast[pointer](addr words[1][0])
    let moved = toImmVec(move words)
    check cast[pointer](addr moved[1][0]) == bytes
    check moved[0] == "alpha"

  test "the length and items share one allocation":
    let vec = toImmVec(@[1'u8, 2, 3])
    check cast[uint](addr vec[0]) mod uint(alignof(int)) == 0
    check vec == toImmVec([1'u8, 2, 3])
    check sameVec(vec, vec) and not sameVec(vec, toImmVec([1'u8, 2, 3]))

  test "copies and indexed access use the original contiguous storage":
    let vec = toImmVec([3, 5, 7])
    let alias = vec
    check alias.len == 3
    check alias[^1] == 7
    check addr(alias[0]) == addr(vec[0])
    check cast[uint](addr alias[1]) - cast[uint](addr alias[0]) == uint(sizeof(int))
    expect IndexDefect:
      discard alias[-1]
    expect IndexDefect:
      discard alias[^0]
    expect IndexDefect:
      discard alias[3]
    check alias == toImmVec([3, 5, 7])
    check alias != toImmVec([3, 5, 8])
    check hash(alias) == hash(toImmVec([3, 5, 7]))

  test "iteration retains the current snapshot when the source is rebound":
    var vec = toImmVec(["one", "two", "three"])
    var seen: seq[string]
    for index, item in vec:
      check index == seen.len
      vec = toImmVec(["new"])
      seen.add(item)
    check seen == @["one", "two", "three"]
    check vec[0] == "new"

  when compileOption("threads"):
    test "immutable vectors can be read and copied on worker threads":
      proc read(vec: ImmVec[int]) {.thread.} =
        for i in 1 .. 100:
          let copy = vec
          doAssert copy[^1] == 7
          doAssert copy.len == 3

      let vec = toImmVec([3, 5, 7])
      var threads: array[2, Thread[ImmVec[int]]]
      for thread in threads.mitems:
        createThread(thread, read, vec)
      joinThreads(threads)
      check vec[0] == 3
