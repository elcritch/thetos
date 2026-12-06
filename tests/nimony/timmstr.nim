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

proc checkSlicesAndBuilder() =
  let s = toImmStr("hello, wörld")
  let world = s.slice(7 .. s.len - 1)
  assert world.len == 6 and $world == "wörld" and world.runeLen == 5
  assert world == "wörld" and world == toImmStr("wörld")
  assert hash(world) == hash(toImmStr("wörld"))
  assert world.find("ld") == 4 and world.startsWith("wö") and world.endsWith("ld")
  assert $world.slice(1, 2) == "ö" and world[0] == 'w'
  assert toImmStr(s.toSlice()) == s and toImmStr(world) == "wörld"
  var text = "say "
  text.add s.slice(0, 4)
  assert text == "say hello"
  var builder = initImmStrBuilder(2)
  builder.add "abc"
  builder.add 'd'
  builder.add world
  builder.setLen(5)
  let built = toImmStr(move builder)
  assert built == "abcdw" and built.len == 5 and hash(built) == hash(toImmStr("abcdw"))

let before = liveAllocations()
checkStrings()
checkSlicesAndBuilder()
assert liveAllocations() == before
