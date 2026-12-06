import std/assertions
import thetos/[box, local]
import ./fixtures/boxpayload
include thetos/private/compat2

when defined(thetosTrackAllocs):
  from thetos/private/runtime import liveAllocations

box.boxAccessors(Settings)
box.boxAccessors(Shape)
local.boxAccessors(Settings)
local.boxAccessors(Shape)

when declared(retry) or declared(circular):
  {.error: "Private fields from another module must not get Box accessors".}

type Counted = object
  value: int

var copies {.threadvar.}: int

proc `=copy`(dest: var Counted, source: Counted) =
  inc copies
  dest.value = source.value

proc `=dup`(source: Counted): Counted =
  inc copies
  Counted(value: source.value)

type
  Pair[T] = object
    first, second: T

  Holder = object
    item: Counted
    label: string

proc updateFirst[T](item: box.Box[T]): box.Box[T] =
  item.copyWith((first: 7))

proc checkCopyWith() {.raises.} =
  let original = box.box(Settings(id: 1, name: "dev"))
  let updated = original.copyWith((name: "prod", id: 2))
  assert original.name == "dev" and original.id == 1
  assert updated.name == "prod" and updated.id == 2
  assert updated[].retries == 3

  let initial = default(local.Box[Settings]).copyWith((id: 3))
  assert initial.id == 3 and initial[].retries == 3
  let copied = initial.copyWith()
  assert copied.id == 3

  var evaluations = 0
  proc choose(): box.Box[Pair[int]] {.closure.} =
    inc evaluations
    box.box(Pair[int](first: 1, second: 2))

  let once = choose().copyWith((first: 7))
  assert evaluations == 1
  assert once[].first == 7 and once[].second == 2
  assert updateFirst(once)[].first == 7

  var owner = box.box(Holder(item: Counted(value: 1), label: "x"))
  copies = 0
  let shared = owner.copyWith((label: "y"))
  assert copies == 1
  copies = 0
  let moved = move(owner).copyWith((label: "z"))
  assert copies == 0 and owner.isEmpty
  assert shared[].label == "y" and moved[].label == "z"

proc checkAccessors() {.raises.} =
  let round = box.box(roundShape())
  let square = local.box(squareShape())
  assert round.radius == 2.0 and square.side == 5.0
  assert round.copyWith((radius: 3.0)).radius == 3.0
  assert square.copyWith((side: 7.0)).side == 7.0

  when defined(thetosTestInactiveBoxField):
    discard round.side
    assert false, "reading an inactive Box field should panic"
  when defined(thetosTestWriteInactiveBoxField):
    discard square.copyWith((radius: 3.0))
    assert false, "writing an inactive Box field should panic"

proc checkEmptyAccessor() =
  try:
    discard default(box.Box[Settings]).id
    assert false, "reading an empty Box should raise ValueError"
  except ErrorCode as error:
    assert error == ValueError

proc checkSameBox() =
  let a = box.box(@[1, 2])
  let alias = a
  let equal = box.box(@[1, 2])
  assert box.sameBox(a, alias)
  assert not box.sameBox(a, equal)

checkSameBox()
onRaiseQuit checkCopyWith()
onRaiseQuit checkAccessors()
checkEmptyAccessor()

when defined(thetosTrackAllocs):
  assert liveAllocations() == 0
