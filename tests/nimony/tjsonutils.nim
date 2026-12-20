import std/[assertions, options, sets, strtabs, tables]
from std/json as nativeJson import parseJson, root
import
  thetos/[
    box, flexstr, flexvec, jsonutils, orderedmap, priorityqueue, sortedmap, sortedset,
    triebag, triemap, triemultimap, trieset, trievec,
  ]
from thetos/local import Box, FlexStr, FlexVec, TrieMap
from thetos/private/runtime import liveAllocations
include thetos/private/compat2

type
  Label = distinct string
  Mode = enum
    ready = "Ready"
    failed = "Failed"

  Entry = object
    name: Label
    case mode: Mode
    of ready:
      count: int
    of failed:
      message: string

  Meter = distinct int
  Sparse = enum
    small = (2, "Small")
    large = (7, "Large")

  Record = ref object
    id: int

  NullableRecord = nil Record

proc toJsonHook(value: Label): JsonValue =
  newJString("label:" & string(value))

proc fromJsonHook(value: var Label, node: JsonValue) {.canRaise.} =
  value = Label(node.getStr)

proc checkTree() {.canRaise.} =
  var node =
    parseJsonValue("""{"items":[null,true,-2,1.5,"a\u0000🌍"],"tag":"test"}""")
  let original = node
  node.setPath(("items", 2), newJInt(7))
  assert node["items"][2].getInt == 7
  assert original["items"][2].getInt == -2
  assert original["items"][4].getStr == "a\0🌍"
  assert parseJsonValue($node) == node
  assert toJsonValue(toJsonNode(original)) == original
  var native = nativeJson.parseJson("12.34", rawFloats = true)
  let raw = toJsonValue(native.root)
  assert raw.isRawNumber and $raw == "12.34"
  assert toJsonValue(toJsonNode(raw)) == raw
  let literal = %*{"values": [true, nil, {}, []]}
  assert $literal == """{"values":[true,null,{},[]]}"""
  assert toJson(nil).kind == JNull and (%nil).kind == JNull

proc checkConversions() {.canRaise.} =
  let original = Entry(name: Label("demo"), mode: ready, count: 2)
  let encoded = toJson(original, ToJsonOptions(enumMode: joptEnumSymbol))
  assert encoded["mode"].getStr == "ready"
  assert encoded["name"].getStr == "label:demo"
  let decoded = jsonTo(encoded, Entry)
  assert decoded.mode == ready and decoded.count == 2
  assert string(decoded.name) == "label:demo"
  let changed = jsonTo(
    parseJsonValue("""{"name":"new","mode":"Failed","message":"stopped"}"""), Entry
  )
  assert changed.mode == failed and changed.message == "stopped"
  var edited = original
  fromJson(
    edited,
    parseJsonValue("""{"mode":"Failed","message":"stopped","extra":0}"""),
    Joptions(allowMissingKeys: true, allowExtraKeys: true),
  )
  assert edited.mode == failed and string(edited.name) == "demo"
  let values = toTrieVec([2, 4, 6])
  assert jsonTo(toJson(values), TrieVec[int]) == values
  assert jsonTo(toJson(high(uint64)), uint64) == high(uint64)
  assert jsonTo(newJInt(7), Option[int]).get == 7
  assert int(jsonTo(toJson(Meter(2)), Meter)) == 2
  assert jsonTo(newJString("Large"), Sparse) == large
  assert toJson(large, ToJsonOptions(enumMode: joptEnumSymbol)).getStr == "large"

proc checkCollectionHooks() {.canRaise.} =
  var hashSet = initHashSet[int]()
  hashSet.incl(5)
  let input = (
    vec: toFlexVec([1, 2]),
    rope: toFlexStr("test"),
    set: toTrieSet([2]),
    sorted: toSortedSet([20, 10]),
    map: toTrieMap([(7, "seven")]),
    sortedMap: toSortedMap([(7, "seven")]),
    ordered: toOrderedMap([("a", 1), ("b", 2)]),
    multi: toTrieMultiMap([("a", 1), ("a", 2)]),
    bag: toTrieBag(["a", "a"]),
    queue: toPriorityQueue([5, 2, 9]),
    value: box(none[int]()),
    localBox: local.box("abc"),
    localVec: local.toFlexVec([3]),
    localMap: local.toTrieMap([("c", local.toFlexStr("d"))]),
    hashSet: hashSet,
    table: toTable([("a", some(5))]),
  )
  let json = toJson(input)
  assert $json["vec"] == "[1,2]"
  assert $json["map"] == """[[7,"seven"]]"""
  assert $json["queue"] == "[2,5,9]"
  assert $json["value"] == "[null]"
  assert toJson(jsonTo(json, typeof(input))) == json

proc checkNativeTypes() {.canRaise.} =
  let arrays = ([1'u16, 2], {'a', 'b'}, (true, 'x'), -Inf)
  assert jsonTo(toJson(arrays), typeof(arrays)) == arrays
  let sequence = @[some(3), none[int]()]
  let decoded = jsonTo(toJson(sequence), typeof(sequence))
  assert decoded.len == 2 and decoded[0].get == 3 and decoded[1].isNone
  let record = jsonTo(toJson(Record(id: 5)), Record)
  assert record.id == 5
  let empty = jsonTo(newJNull(), NullableRecord)
  assert empty == nil and toJson(empty).kind == JNull
  let nullable = jsonTo(toJson(record), NullableRecord)
  assert nullable != nil and nullable.id == 5
  let stringTable = newStringTable(modeCaseInsensitive)
  stringTable["A"] = "value"
  assert jsonTo(toJson(stringTable), StringTableRef)["a"] == "value"

proc checkMalformed() =
  for input in ["", "[1,2", "{\"a\":]", "{} {}", "[{\"message\":[1,2,3]}"]:
    try:
      discard parseJsonValue(input)
      assert false, "malformed JSON was accepted"
    except ErrorCode as error:
      assert error == JsonParsingError

proc checkWireOptions() {.canRaise.} =
  type Row = object
    jobMode: Mode
    myFloat: float

  let row = Row(jobMode: ready, myFloat: NaN)
  let encoded = toJson(
    row, ToJsonOptions(fieldCase: jfcSnake, nanAsNull: true, enumMode: joptEnumString)
  )
  assert encoded["job_mode"].getStr == "Ready"
  assert encoded["my_float"].kind == JNull
  let decoded = jsonTo(encoded, Row, Joptions(lenient: true, nanAsNull: true))
  assert decoded.jobMode == ready and decoded.myFloat != decoded.myFloat
  assert toJson(large, ToJsonOptions(enumMode: joptEnumInt)).getInt == 7

proc checkConversionError() {.canRaise.} =
  var bag = toTrieBag(["kept"])
  let malformed = parseJsonValue("""[["new",2],["bad",0]]""")
  try:
    fromJson(bag, malformed)
    assert false, "an invalid bag count was accepted"
  except ErrorCode as error:
    assert error == ValueError
  assert bag.len == 1 and bag.count("kept") == 1

let before = liveAllocations()
onRaiseQuit checkTree()
onRaiseQuit checkConversions()
onRaiseQuit checkCollectionHooks()
onRaiseQuit checkNativeTypes()
checkMalformed()
onRaiseQuit checkWireOptions()
onRaiseQuit checkConversionError()
assert liveAllocations() == before, "JSON test leaked a tracked allocation"
