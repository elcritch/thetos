import std/[assertions, hashes, rawthreads, unicode]
import thetos/immstr
from thetos/private/runtime import liveAllocations
include thetos/private/compat2

when compiles(toImmStr("abc").toOpenArray()):
  {.error: "ImmStr.toOpenArray should be unavailable on Nimony".}

type SharedStrings = object
  input, output: ImmStr

proc transform(arg: pointer) {.nimcall.} =
  let shared = cast[ptr SharedStrings](arg)
  let copy = shared.input
  shared.input = ImmStr()
  shared.output = copy & "!"

proc checkStrings() =
  let empty = toImmStr("")
  assert empty.isEmpty and empty.len == 0
  assert $empty == ""
  assert empty.runeLen == 0
  let sharedText = toImmStr("abc")
  var owned = $sharedText
  owned[0] = 'z'
  assert owned == "zbc" and $sharedText == "abc"
  for text in ["hello", "hello, wörld", "a longer string with a NUL\0 in it"]:
    let s = toImmStr(text)
    assert $s == text
    assert hash(s) == hash(text)
    assert s == toImmStr(text)
    assert s[^1] == text[^1]
    assert s.toCString()[s.len] == '\0'

  var shared = SharedStrings(input: toImmStr("hello, wörld"))
  assert shared.input.runeLen == 12
  assert shared.input.validateUtf8 == -1
  assert shared.input.find("wörld") == 7
  assert $shared.input[7 .. ^1] == "wörld"
  var runes: seq[Rune] = @[]
  for rune in shared.input.runes:
    runes.add rune
  assert runes.len == 12 and runes[8] == Rune(0xF6)
  var worker {.noinit.}: RawThread
  onRaiseQuit worker.create(transform, addr shared)
  worker.join()
  assert $shared.output == "hello, wörld!"

let before = liveAllocations()
checkStrings()
assert liveAllocations() == before
