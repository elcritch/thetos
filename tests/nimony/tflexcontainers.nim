import std/[assertions, hashes, options, strutils, unicode]
import thetos/[flexstr, flexvec, immstr, triemultimap]
include thetos/private/compat2

when defined(thetosTrackAllocs):
  from thetos/private/runtime import liveAllocations

proc checkVectors() =
  var original = initFlexVec[string]()
  for i in 0 ..< 90:
    original.add($i)
  let edited = original.splice(29, 4, toFlexVec(["left", "right"]))
  assert original[29] == "29" and original[^1] == "89"
  assert edited.len == 88 and edited[29] == "left" and edited[31] == "33"
  assert edited.get(-1).isNone and edited.get(40).isSome
  assert edited.first == "0" and edited.last == "89"
  assert edited[^3 ..^ 1] == toFlexVec(["87", "88", "89"])
  for i, value in edited:
    assert value == edited[cast[Natural](i)]

  assert pushBack[string](edited, "last").last == "last"
  assert $toFlexVec([toImmStr("text")]) == "[text]"

  var d = toFlexDeque(edited)
  for i in 0 ..< 45:
    d = d.pushFront("front")
  assert d[44] == "front" and d[45] == "0"
  assert d.drop(45) == edited and d.take(45).len == 45
  let snapshot = d
  assert d.popFirst() == "front" and d.pop() == "89"
  assert snapshot.len == 133 and d.len == 131
  assert d.popFirst() == "front" and d.len == 130
  assert toFlexVec(snapshot) == snapshot
  when defined(thetosDebug):
    discard original.checkInvariants()
    discard edited.checkInvariants()
    discard d.checkInvariants()

  proc rejected(value: string): string {.raises.} =
    raise ValueError

  var rejectedUpdate = false
  try:
    discard original.update(40, rejected)
  except ErrorCode as error:
    assert error == ValueError
    rejectedUpdate = true
  assert rejectedUpdate and original[40] == "40"
  assert original.updateIt(40, it & "!")[40] == "40!"

  rejectedUpdate = false
  try:
    discard original.updateIt(40, rejected(it))
  except ErrorCode as error:
    assert error == ValueError
    rejectedUpdate = true
  assert rejectedUpdate and original[40] == "40"

proc checkDeepConcatenation() =
  var source = initFlexVec[int]()
  for i in 0 ..< 1600:
    source.add(i)
  let joined = source.take(1111) & source.drop(141)
  assert joined.len == 2570
  assert joined[1110] == 1110 and joined[1111] == 141 and joined[^1] == 1599
  assert source[1111] == 1111 and source.len == 1600
  when defined(thetosDebug):
    discard joined.checkInvariants()

proc checkRope() =
  let prefix = repeat('x', 127)
  let model = prefix & "é\0!"
  let rope = toFlexStr(toImmStr(model))
  assert $rope == model and rope == model
  assert rope.runeLen == 130
  var runes: seq[Rune] = @[]
  for rune in rope.runes:
    runes.add rune
  assert runes.len == 130 and runes[127] == Rune(0xE9)
  assert rope.startsWith(prefix) and rope.endsWith("\0!")
  assert $rope.replace(127 ..^ 2, "?") == prefix & "?!"
  assert $rope == model

type Key = distinct int

proc hash(key: Key): Hash =
  0

proc `==`(a, b: Key): bool =
  int(a) == int(b)

proc checkMultiMap() {.raises.} =
  var m = initTrieMultiMap[Key, string]()
  for i in 0 ..< 8:
    m.add(Key(2), $i)
  let packed = m
  for i in 0 ..< 80:
    m.add(Key(1), $i)
  m.add(Key(3), "third")
  assert m.len == 89 and m.keyCount == 3
  assert packed.len == 8 and packed.count(Key(1)) == 0
  assert m[Key(1)][79] == "79" and m[Key(2)][0] == "0"
  let changed = m.erase(Key(1), "0")
  assert changed[Key(1)][0] == "1" and m[Key(1)][0] == "0"
  let repacked = changed.erase(Key(1))
  assert repacked.len == 9 and repacked.keyCount == 2
  assert repacked[Key(3)] == @["third"]
  var keys = 0
  for key in repacked.keys:
    assert key == Key(2) or key == Key(3)
    inc keys
  assert keys == 2
  var pairs = 0
  for key, value in repacked:
    assert key == Key(2) or value == "third"
    inc pairs
  assert pairs == 9
  let roundTrip = repacked.insert(Key(1), "again").erase(Key(1))
  assert repacked == roundTrip and hash(repacked) == hash(roundTrip)

  var missing = false
  try:
    discard repacked[Key(0)]
  except ErrorCode as error:
    assert error == KeyError
    missing = true
  assert missing

when defined(thetosTrackAllocs):
  let before = liveAllocations()
checkVectors()
checkDeepConcatenation()
checkRope()
onRaiseQuit checkMultiMap()
when defined(thetosTrackAllocs):
  assert liveAllocations() == before, "Flex containers leaked nodes"
