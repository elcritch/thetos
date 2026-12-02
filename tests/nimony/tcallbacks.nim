{.feature: "untyped".}

import std/assertions
import thetos/[box, flexvec, immstr, orderedmap, sortedmap, triemap, trievec]
include thetos/private/compat2

when defined(thetosTrackAllocs):
  from thetos/private/runtime import liveAllocations

template checkVector(build: untyped) {.untyped.} =
  block:
    let source = build([toImmStr("one")])
    let suffix = toImmStr("!")
    let updated = source.update(
      0,
      proc(value: ImmStr): ImmStr {.closure.} =
        value & suffix,
    )
    assert updated[0] == "one!" and source[0] == "one"
    var caught = false
    try:
      discard source.update(
        0,
        proc(value: ImmStr): ImmStr {.raises.} =
          raise ValueError,
      )
    except ErrorCode as error:
      caught = error == ValueError
    assert caught and source[0] == "one"

template checkMap(build: untyped) {.untyped.} =
  block:
    let source = build([(1, toImmStr("one"))])
    let updated = source.update(
      1,
      proc(value: ImmStr): ImmStr =
        value & "!",
    )
    let withNewKey = updated.update(
      2,
      proc(value: ImmStr): ImmStr =
        value & "new",
    )
    assert source.getOrDefault(1) == "one"
    assert updated.getOrDefault(1) == "one!"
    assert withNewKey.getOrDefault(2) == "new"
    var caught = false
    try:
      discard source.update(
        1,
        proc(value: ImmStr): ImmStr {.raises.} =
          raise ValueError,
      )
    except ErrorCode as error:
      caught = error == ValueError
    assert caught and source.getOrDefault(1) == "one"

proc checkBox() {.raises.} =
  let source = box.box(toImmStr("one"))
  let updated = source.update(
    proc(value: ImmStr): ImmStr =
      value & "!"
  )
  assert updated[] == "one!" and source[] == "one"
  var caught = false
  try:
    discard source.update(
      proc(value: ImmStr): ImmStr {.raises.} =
        raise KeyError
    )
  except ErrorCode as error:
    caught = error == KeyError
  assert caught and source[] == "one"
  caught = false
  try:
    discard default(Box[ImmStr]).update(
        proc(value: ImmStr): ImmStr =
          value
      )
  except ErrorCode as error:
    caught = error == ValueError
  assert caught

proc checkOrderedLookup() {.raises.} =
  let m = toOrderedMap([(1, toImmStr("one"))])
  assert m[1] == "one"
  var caught = false
  try:
    discard m[2]
  except ErrorCode as error:
    caught = error == KeyError
  assert caught

proc checkCallbacks() =
  checkVector toFlexVec
  checkVector toFlexDeque
  checkVector toTrieVec
  checkMap toTrieMap
  checkMap toOrderedMap
  checkMap toSortedMap
  onRaiseQuit checkBox()
  onRaiseQuit checkOrderedLookup()

when defined(thetosTrackAllocs):
  let before = liveAllocations()
checkCallbacks()
when defined(thetosTrackAllocs):
  assert liveAllocations() == before, "Update callbacks leaked nodes"
