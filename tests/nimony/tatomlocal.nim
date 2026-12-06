import std/[assertions, rawthreads]
import thetos
import thetos/local
import thetos/private/reftraits
include thetos/private/compat2

when defined(thetosTrackAllocs):
  from thetos/private/runtime import liveAllocations

type
  LocalAlias = local.TrieVec[int]
  NestedLocal = thetos.TrieMap[int, array[2, seq[LocalAlias]]]

  RefValue = ref object
    number: int

  Variant = object of RootObj
    case localBranch: bool
    of false:
      reference: RefValue
    of true:
      owned: NestedLocal

  Derived = object of Variant
    number: int

  Closure = proc(x: int): int {.closure.}
  PlainProc = proc(x: int): int {.nimcall.}

when not holdsLocalContainers(Derived):
  {.error: "Atom must detect local containers through inheritance and variants".}
when not holdsLocalContainers(local.ImmStrSlice) or
    holdsLocalContainers(thetos.ImmStrSlice):
  {.error: "Atom must detect thread-local string slices".}
when not holdsLocalContainers(local.FlexDeque[int]):
  {.error: "Atom must detect aliases of local generic containers".}
when not holdsNimRefs(Derived) or not holdsNimRefs(Closure) or holdsNimRefs(PlainProc):
  {.error: "Atom must recognize refs and closure proc types".}
when not holdsNimRefs(thetos.Box[seq[RefValue]]):
  {.error: "Atom must detect refs stored behind container nodes".}
when holdsLocalContainers(thetos.TrieVec[int]) or holdsLocalContainers(ptr NestedLocal):
  {.error: "Ordinary shared containers and raw pointers can be Atom payloads".}

when defined(thetosTestRejectLocalAtom):
  discard newAtomRef(default(NestedLocal))

when defined(thetosTestRejectRefAtom):
  let value: nil RefValue = RefValue(number: 7)
  let payload = thetos.box(@[value])
  var forbidden = initAtom(payload)
  discard forbidden.load()

proc checkLocal() {.raises.} =
  var scratch = local.toTrieVec([1, 2, 3])
  let earlier = scratch
  scratch.add(4)
  let shared = thetos.toTrieVec([1, 2, 3])
  assert scratch.len == 4
  assert earlier.len == 3 and shared.len == 3
  assert earlier[0] == shared[0]

  var map = local.toTrieMap([("a", "one")])
  let before = map
  map["a"] = "two"
  assert before.getOrDefault("a") == "one"
  assert map.getOrDefault("a") == "two"

  let flex = local.toFlexVec([1, 2, 3]) & local.toFlexVec([4])
  assert flex.len == 4 and flex[3] == 4
  var multi = local.initTrieMultiMap[string, int]()
  multi.add("a", 1)
  let saved = multi
  multi.add("a", 2)
  assert saved["a"] == @[1] and multi["a"] == @[1, 2]

proc checkAtom() {.raises.} =
  var empty = default(Atom[int])
  assert empty.load() == 0
  assert empty.exchange(1) == 0
  let step = 2
  assert empty.updateIt(it + step) == 3
  assert empty.update(
    proc(value: int): int =
      value * 2
  ) == 6

  var atom = initAtom(thetos.toTrieVec(["one"]))
  let original = atom.load()
  atom.store(original.pushBack("two"))
  assert original.len == 1
  assert atom.load().len == 2

  when defined(gcAtomicArc):
    let value: nil RefValue = RefValue(number: 7)
    var refs = initAtom(value)
    let loaded = refs.load()
    assert loaded != nil and loaded.number == 7
    let previous = refs.exchange(nil)
    assert previous == loaded

proc checkAtomRef() {.raises.} =
  let handle = newAtomRef(thetos.toImmStr("one"))
  let copy = handle
  var snapshot = thetos.ImmStr()
  var seen = -1
  assert handle == copy and hash(handle) == hash(copy)
  assert copy.refresh(snapshot, seen) and snapshot == "one"
  assert not copy.refresh(snapshot, seen)
  assert $copy == "AtomRef(one)"
  assert copy.exchange(thetos.toImmStr("two")) == "one"
  assert handle.load() == "two"
  assert handle.refresh(snapshot, seen) and snapshot == "two"
  copy.store(thetos.toImmStr("three"))
  assert handle.version == 2

  var reassign = newAtomRef(1)
  let old = reassign
  assert reassign.updateIt(
    block:
      reassign = newAtomRef(100)
      it + 1
  ) == 2
  assert old.load() == 2 and old.version == 1
  assert reassign.load() == 100

proc checkErrors() =
  let empty = default(AtomRef[int])
  var failed = false
  try:
    discard empty.load()
  except ErrorCode as error:
    assert error == ValueError
    failed = true
  assert failed

  proc fail(value: thetos.ImmStr): thetos.ImmStr {.raises.} =
    raise ValueError

  let handle = newAtomRef(thetos.toImmStr("original"))
  failed = false
  try:
    discard handle.update(fail)
  except ErrorCode as error:
    assert error == ValueError
    failed = true
  assert failed
  onRaiseQuit assert handle.load() == "original" and handle.version == 0

const updatesPerThread = 5_000

proc increment(arg: pointer) {.nimcall.} =
  let handle = cast[ptr AtomRef[int]](arg)[]
  for i in 0 ..< updatesPerThread:
    onRaiseQuit:
      discard handle.updateIt(it + 1)

proc checkThreads() {.raises.} =
  var handle = newAtomRef(0)
  var workers {.noinit.}: array[4, RawThread]
  for i in 0 ..< workers.len:
    workers[i].create(increment, addr handle)
  for i in 0 ..< workers.len:
    workers[i].join()
  assert handle.load() == workers.len * updatesPerThread
  assert handle.version == workers.len * updatesPerThread

onRaiseQuit checkLocal()
onRaiseQuit checkAtom()
onRaiseQuit checkAtomRef()
checkErrors()
onRaiseQuit checkThreads()

when defined(thetosTrackAllocs):
  assert liveAllocations() == 0
