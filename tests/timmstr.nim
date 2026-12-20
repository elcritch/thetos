## ImmStr: immutable strings with O(1) copies. Built with
## -d:thetosTrackAllocs (see timmstr.nims); also run against thetos/local
## with -d:thetosTestLocal.

import std/[unittest, hashes, unicode, random, algorithm, math, strutils]
when defined(thetosTestLocal):
  import thetos/local
else:
  import thetos/immstr
import thetos/private/core

template checkNoLeaks(body: untyped) =
  let before = liveAllocations()
  block:
    body
  check liveAllocations() == before

suite "ImmStr":
  test "empty and basic access":
    let e = default(ImmStr)
    check e.len == 0 and e.isEmpty and $e == "" and e == ""
    check toImmStr("").isEmpty
    check $e.toCString == ""
    let s = toImmStr("hello")
    check s.len == 5 and s.high == 4 and s[1] == 'e' and s[^1] == 'o'
    check $s == "hello" and $s.toCString == "hello"
    expect IndexDefect:
      discard s[5]

  test "copies share bytes and free them once":
    checkNoLeaks:
      let a = toImmStr("shared text")
      var copies: seq[ImmStr]
      for i in 0 ..< 10:
        copies.add a
      check copies[9] == a and copies[9].toCString == a.toCString # same bytes

  test "equality, ordering and hash match string":
    let words = ["pear", "apple", "fig", "", "apples", "wörld"]
    for x in words:
      check hash(toImmStr(x)) == hash(x)
      check toImmStr(x) == x and x == toImmStr(x)
      for y in words:
        check (toImmStr(x) == toImmStr(y)) == (x == y)
        check cmp(toImmStr(x), toImmStr(y)).sgn == cmp(x, y).sgn
    var sorted = @words
    sorted.sort()
    var imm: seq[ImmStr]
    for w in words:
      imm.add toImmStr(w)
    imm.sort(cmp)
    for i in 0 ..< words.len:
      check imm[i] == sorted[i]

  test "concatenation and slicing":
    checkNoLeaks:
      let a = toImmStr("hello")
      check $(a & ", " & toImmStr("world")) == "hello, world"
      check $("<" & a) == "<hello"
      check (a & default(ImmStr)) == a
      check $a[1 .. 3] == "ell" and $a[^3 .. ^1] == "llo"
      check a[3 .. 2].isEmpty
      expect IndexDefect:
        discard a[2 .. 9]

  test "searching":
    let s = toImmStr("abcabc")
    check s.find("bc") == 1 and s.find("bc", 2) == 4 and s.find("x") == -1
    check s.find('c') == 2 and s.find('c', 3) == 5
    check "cab" in s and 'z' notin s
    check s.startsWith("abc") and s.endsWith("cabc") and not s.endsWith("ab")
    check s.find("bc", high(int)) == -1
    check s.find("") == 0 and s.startsWith("") and s.endsWith("")

  test "substring search stays inside the string or slice":
    let s = toImmStr("ababa")
    let middle = s.slice(1 .. 3)
    check default(ImmStr).find("ab") == -1
    check default(ImmStrSlice).find("ab") == -1
    check s.find("ababab") == -1
    check middle.find("baba") == -1
    check middle.find("ab", high(int)) == -1
    check middle.find("ab", 1) == 1
    check middle.find("ab", 2) == -1
    check middle.find("", middle.len) == middle.len
    check middle.find("", middle.len + 1) == -1

  test "byte search respects length and start offsets":
    check default(ImmStr).find('\0') == -1
    let s = toImmStr("a\0\xff" & repeat('x', 64) & "a\0\xff")
    check s.find('\0') == 1
    check s.find("\0", 2) == 68
    check s.find('\xff', 3) == 69
    check s.find('a', 1) == 67
    check s.find('z') == -1
    check s.find('\0', 69) == -1
    check s.find('\0', s.len) == -1
    check s.find('\0', high(int)) == -1

  test "UTF-8":
    let s = toImmStr("añb€😀")
    check s.len == len("añb€😀") and s.runeLen == 5
    var runes: seq[Rune]
    for r in s.runes:
      runes.add r
    check runes == toRunes("añb€😀")
    check s.validateUtf8() == -1
    check toImmStr("ok\xff").validateUtf8() == 2

  test "byte iteration and string copies preserve shared storage":
    let s = toImmStr("a\0b")
    let snapshot = s
    var bytes: seq[char]
    for c in s:
      bytes.add c
    check bytes == @['a', '\0', 'b']
    var copy = $s
    copy[0] = 'z'
    check $snapshot == "a\0b" and copy == "z\0b"
    static:
      doAssert not compiles(toImmStr("abc").toOpenArray())

  test "random strings round-trip":
    var r = initRand(3)
    checkNoLeaks:
      for _ in 0 ..< 200:
        var x = newString(r.rand(40))
        for c in x.mitems:
          c = char(r.rand(255))
        let s = toImmStr(x)
        check $s == x and s.len == x.len and hash(s) == hash(x)

  test "slices share their string's storage":
    checkNoLeaks:
      let s = toImmStr("hello, wörld")
      let world = s.slice(7 .. ^1)
      check world.len == 6 and $world == "wörld" and world.runeLen == 5
      check world == "wörld" and "wörld" == world
      check world == toImmStr("wörld") and toImmStr("wörld") == world
      check world[0] == 'w' and world[^1] == 'd'
      check hash(world) == hash("wörld") and hash(world) == hash(toImmStr("wörld"))
      check world.find('r') == 3 and world.find("ld") == 4 and world.find('x') == -1
      check world.startsWith("wö") and world.endsWith("ld") and "rl" in world
      check $world.slice(1 .. 2) == "ö"
      check s.toSlice() == s and s.slice(3, 2).isEmpty
      check cmp(s.slice(1 .. 2), s.slice(0 .. 1)) < 0 and
        s.slice(1 .. 2) < s.slice(0 .. 1)
      var bytes: seq[char]
      for c in s.slice(0 .. 4):
        bytes.add c
      check bytes == @['h', 'e', 'l', 'l', 'o']
      var text = "say "
      text.add s.slice(0 .. 4)
      check text == "say hello"
      expect IndexDefect:
        discard s.slice(0 .. s.len)
      expect IndexDefect:
        discard world[6]

  test "a slice keeps its string alive and converts back without copying when whole":
    checkNoLeaks:
      var s = toImmStr("abcdef")
      let middle = s.slice(2 .. 3)
      let whole = s.toSlice()
      s = ImmStr()
      check $middle == "cd"
      check toImmStr(middle) == "cd"
      let back = toImmStr(whole)
      check back == "abcdef"
      check back.toCString == whole.toImmStr.toCString

  test "a builder freezes its bytes without copying them":
    checkNoLeaks:
      var builder = initImmStrBuilder(4)
      builder.add "abc"
      builder.add 'd'
      builder.add toImmStr("efgh")
      builder.add toImmStr("xyz").slice(1 .. 2)
      check builder.len == 10 and builder[9] == 'z'
      builder.setLen(8)
      let s = toImmStr(move builder)
      check s == "abcdefgh" and s.len == 8 and hash(s) == hash("abcdefgh")
      check $s.toCString == "abcdefgh"
      check toImmStr(initImmStrBuilder()).isEmpty

  test "a moved slice is empty":
    checkNoLeaks:
      var slice = toImmStr("abc").slice(0 .. 1)
      let taken = move(slice)
      check slice.len == 0 and slice.isEmpty and $slice == "" and hash(slice) == hash(
        ""
      )
      check $taken == "ab"
