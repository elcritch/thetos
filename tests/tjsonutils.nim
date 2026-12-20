import std/[hashes, options, strutils, sets, strtabs, tables, unittest]
from std/json import `[]`, `[]=`, getStr
import thetos
import thetos/jsonutils as persistent
from thetos/local import add
from thetos/private/core import allocCount, liveAllocations

type
  Label = distinct string
  Status = enum
    queued
    ready

  Entry = object
    label: Label
    status: Status
    count: int

  QueuedJob = object
    priority, id: int

proc `<`(a, b: QueuedJob): bool =
  a.priority < b.priority

proc toJsonHook(value: Label, opt: ToJsonOptions): JsonNode =
  newJString("label:" & string(value))

proc fromJsonHook(value: var Label, node: JsonNode, opt: Joptions) =
  let s = node.getStr()
  if s.len < 6 or s[0 ..< 6] != "label:":
    raise newException(ValueError, "Invalid Label")
  value = Label(s[6 .. ^1])

suite "Persistent JsonValue":
  test "plain string member reads allocate no temporary key":
    let node = initJsonObject({"with\0nul": toJson(7)})
    let before = allocCount()
    check node.hasKey("with\0nul") and not node.hasKey("with")
    check node["with\0nul"].getInt == 7
    check node.get("with\0nul").get.getInt == 7 and node.get("absent").isNone
    expect KeyError:
      discard node["absent"]
    check allocCount() == before

  test "reads JSON kinds, nested members and escaped text":
    let value =
      parseJsonValue("""{"items":[null,true,-2,1.5,"a\u0000🌍"],"text":""}""")
    let items = value["items"]
    check default(JsonValue).kind == JNull
    check value.kind == JObject and value.len == 2
    check items.kind == JArray and items.len == 5
    check items[0] == default(JsonValue)
    check items[1].getBool and items[2].getInt == -2
    check items[2].getFloat == -2.0 and items[3].getFloat == 1.5
    check items[4].getStr == "a\x00🌍" and value["text"].getStr == ""
    check parseJsonValue($value) == value
    check value.get("missing").isNone and items.get(-1).isNone
    check items.get(5).isNone and items.get("missing").isNone
    check value.get(0).isNone and not items.hasKey("missing")
    expect KeyError:
      discard value["missing"]
    expect IndexDefect:
      discard items[5]
    expect ValueError:
      discard items[0].getInt
    expect JsonParsingError:
      discard parseJsonValue("""{"a":]""")

  test "object and array edits preserve prior versions":
    let before = parseJsonValue("""{"items":[1,2],"name":"before"}""")
    let items = before[toImmStr("items")]
    let edited =
      items.put(0, persistent.toJson(3)).pushBack(persistent.toJson(4)).erase(1)
    let after = before.put("items", edited).erase("name")
    check before["name"].getStr == "before"
    check $before["items"] == "[1,2]"
    check after.len == 1 and $after["items"] == "[3,4]"
    check after.erase("unknown") == after
    check items[0].getInt == 1
    check initJsonObject([("items", initJsonArray([items[0], items[1]]))]) ==
      before.erase("name")
    var sum = 0
    for item in edited:
      sum += item.getInt.int
    check sum == 7
    for key, value in after:
      check key == "items" and value == edited

  test "nested assignments reuse owned nodes and preserve shared rows":
    let baseline = liveAllocations()
    block:
      var doc = initJsonObject()
      var rows = initJsonArray()
      for i in 0 ..< 70:
        rows.add(initJsonObject([("id", newJInt(i))]))
      doc["rows"] = move(rows)
      let before = allocCount()
      for i in [0, 32, 69]:
        doc.setPath(("rows", i, "id"), newJInt(-i))
      check allocCount() == before
      let snapshot = doc
      let savedRows = doc["rows"]
      for i in [0, 32, 69]:
        doc.setPath((toImmStr("rows"), i, "id"), newJInt(i + 100))
        check doc["rows"][i]["id"].getInt == i + 100
        check snapshot["rows"][i]["id"].getInt == -i
        check savedRows[i]["id"].getInt == -i
      doc.setPath(("rows", 1, "copy"), doc["rows"][0])
      doc.setPath(("rows", 0, "id"), newJInt(7))
      check doc["rows"][1]["copy"]["id"].getInt == 100
      doc.setPath(("rows", 2), doc)
      check doc["rows"][2]["rows"][2]["id"].getInt == 2
    check liveAllocations() == baseline

  test "nested assignments isolate shared object branches":
    var doc = initJsonObject()
    let row = parseJsonValue("""{"id":0}""")
    for i in 0 ..< 128:
      doc["row" & $i] = row
    let snapshot = doc
    for i in 0 ..< 128:
      let key = "row" & $i
      doc.setPath((key, "id"), newJInt(i + 1))
    for i in 0 ..< 128:
      let key = "row" & $i
      check doc[key]["id"].getInt == i + 1
      check snapshot[key]["id"].getInt == 0

  test "failed nested assignments preserve the document and release their values":
    let baseline = liveAllocations()
    block:
      var doc = parseJsonValue("""{"rows":[{"id":1}]}""")
      let before = doc
      expect KeyError:
        doc.setPath(("rows", 0, "missing", "id"), newJString("unused"))
      expect IndexDefect:
        doc.setPath(("rows", 1, "id"), newJString("unused"))
      expect ValueError:
        doc.setPath(("rows", 0, "id", "key"), newJString("unused"))
      check doc == before
    check liveAllocations() == baseline

  test "objects compare and hash by contents":
    let a = parseJsonValue("""{"a":1,"b":[true]}""")
    let b = parseJsonValue("""{"b":[true],"a":0,"a":1}""")
    check a == b and hash(a) == hash(b)
    check hash(parseJsonValue("-0.0")) == hash(parseJsonValue("0.0"))
    check a != a.put("a", persistent.toJson(2))
    check a != initJsonArray()

  test "nested snapshots across vector leaves release their nodes":
    let baseline = liveAllocations()
    block:
      var document = initJsonArray()
      for i in 0 ..< 70:
        document = document.pushBack(initJsonObject([("index", persistent.toJson(i))]))
      let edited = document.put(32, document[32].put("index", persistent.toJson(-1)))
      let nested = document.put(0, document)
      check document[32]["index"].getInt == 32
      check edited[32]["index"].getInt == -1
      check nested[0][69]["index"].getInt == 69
      check edited[69] == document[69]
    check liveAllocations() == baseline

  test "mutable stdlib JSON trees are independent of persistent values":
    var source = json.parseJson("""{"word":"before","items":[1]}""")
    let stable = toJsonValue(source)
    source["word"] = json.newJString("after")
    var restored = stable.toJsonNode()
    json.add(restored["items"], json.newJInt(2))
    check stable["word"].getStr == "before" and stable["items"].len == 1
    check toJsonValue(nil).kind == JNull

  test "text I/O handles escaped keys, all control bytes and numeric tokens":
    var escaped = "quotes \" and backslash \\ with 🌍"
    for i in 0 ..< 32:
      escaped.add(char(i))
    let text = "{" & json.escapeJson(escaped) & ":" & json.escapeJson(escaped) & "}"
    let parsed = parseJsonValue(text)
    check parsed[escaped].getStr == escaped
    check $parsed == text
    let numeric =
      "/* values */ [-9223372036854775808, -0.0, 3.25e5, false, true, null,]"
    check parseJsonValue(numeric) == toJsonValue(json.parseJson(numeric))
    check parseJsonValue($parseJsonValue(numeric)) == parseJsonValue(numeric)

  test "malformed and deeply nested text release partial trees":
    let baseline = liveAllocations()
    for text in [
      "", "[1] true", "{1:2}", """{"a" 1}""", "[1 2]", """{"ok":["saved"],"bad":[1}"""
    ]:
      expect JsonParsingError:
        discard parseJsonValue(text)
    expect JsonParsingError:
      discard parseJsonValue(repeat('[', 1002) & "0" & repeat(']', 1002))
    check liveAllocations() == baseline

  test "a too-deep stdlib tree releases partially converted nodes":
    var source = json.newJArray()
    for i in 0 ..< 1001:
      var parent = json.newJArray()
      json.add(parent, json.newJString("sibling"))
      json.add(parent, source)
      source = parent
    let baseline = liveAllocations()
    expect ValueError:
      discard toJsonValue(source)
    check liveAllocations() == baseline

  test "raw large numbers and numeric-looking strings stay distinct":
    let literal = "18446744073709551615"
    let number = parseJsonValue(literal)
    let quoted = persistent.toJson(literal)
    check number.isRawNumber and not quoted.isRawNumber
    check number != quoted
    check $number == literal and $quoted == json.escapeJson(literal)
    check number.jsonTo(uint64) == high(uint64)
    check persistent.toJson(high(uint64)) == number
    check $parseJsonValue("123456789012345678901234567890") ==
      "123456789012345678901234567890"

  when compileOption("threads"):
    test "can publish persistent JSON through Atom":
      var state = initAtom(parseJsonValue("""{"version":1}"""))
      let prior = state.load()
      state.store(prior.put("version", persistent.toJson(2)))
      check prior["version"].getInt == 1 and state.load()["version"].getInt == 2

suite "JSON conversion hooks":
  test "priority queues round trip removal order including distinct tied jobs":
    let base =
      toPriorityQueue([QueuedJob(priority: 2, id: 7), QueuedJob(priority: 1, id: 0)])
    let q = base.meld(base.insert(QueuedJob(priority: 1, id: 2)))
    let data = persistent.toJson(q)
    check data.kind == JArray and data.len == q.len
    check data[0]["priority"].getInt == 1 and data[q.len - 1]["priority"].getInt == 2
    check data.jsonTo(typeof(q)) == q
    let same = data.jsonTo(local.PriorityQueue[QueuedJob])
    check persistent.toJson(same) == data
    var destination = q
    expect ValueError:
      persistent.fromJson(destination, initJsonObject())
    check destination == q

  test "persistent options and custom hooks work inside nested containers":
    let entries = toFlexVec([Entry(label: Label("first"), status: ready, count: 2)])
    let source = (entries: entries, meta: {"optional": some(3)}.toTable)
    let node = persistent.toJson(source, ToJsonOptions(enumMode: joptEnumString))
    check node["entries"][0]["label"].getStr == "label:first"
    check node["entries"][0]["status"].getStr == "ready"
    let decoded = node.jsonTo(typeof(source))
    check string(decoded.entries[0].label) == "first"
    check decoded.entries[0].status == ready and decoded.meta["optional"].get == 3
    var entry = entries[0]
    persistent.fromJson(
      entry,
      parseJsonValue("""{"count":9,"extra":true}"""),
      Joptions(allowMissingKeys: true, allowExtraKeys: true),
    )
    check entry.count == 9 and string(entry.label) == "first"

  test "persistent entry points recognize hooks for thetos types":
    let original = (
      strings: toTrieVec([toImmStr("text")]),
      rope: toFlexStr("rope"),
      list: toFlexVec([1, 2, 3]),
      deque: toFlexDeque([0, 1]).pushFront(-1),
      flags: toTrieSet([2, 7]),
      payload: parseJsonValue("""{"data":true}"""),
    )
    let node = persistent.toJson(original)
    check $node["strings"] == """["text"]""" and $node["rope"] == """"rope""""
    check $node["deque"] == "[-1,0,1]"
    check persistent.jsonTo(node, typeof(original)) == original

  test "persistent maps use objects for strings and pairs for other keys":
    let text = toTrieMap([(toImmStr("a"), 1), (toImmStr("b"), 2)])
    let nodes = persistent.toJson(text)
    check nodes == parseJsonValue("""{"a":1,"b":2}""")
    check nodes.jsonTo(typeof(text)) == text
    let plain = toTrieMap([("a", 1)])
    check persistent.toJson(plain).jsonTo(typeof(plain)) == plain
    let rope = toTrieMap([(toFlexStr("a"), 1)])
    check nodes.jsonTo(typeof(rope))[toFlexStr("a")] == 1
    let indexed = toTrieMap([(2, "two")])
    check $persistent.toJson(indexed) == """[[2,"two"]]"""
    check persistent.toJson(indexed).jsonTo(typeof(indexed)) == indexed
    check parseJsonValue("""[[2,"two"],[2,"second"]]""").jsonTo(typeof(indexed))[2] ==
      "second"

  test "sorted collections round trip through typed JSON conversion":
    let times = toSortedMap([(20, "later"), (10, "early")])
    let names = local.toSortedMap([("b", 2), ("a", 1)])
    let ids = toSortedSet([5, 2, 3])
    let localIds = local.toSortedSet([5, 2, 3])
    check $persistent.toJson(times) == """[[10,"early"],[20,"later"]]"""
    check persistent.toJson(times).jsonTo(typeof(times)) == times
    let namesNode = persistent.toJson(names)
    check namesNode == parseJsonValue("""{"a":1,"b":2}""")
    check persistent.toJson(namesNode.jsonTo(typeof(names))) == namesNode
    check $persistent.toJson(ids) == "[2,3,5]"
    check persistent.toJson(ids).jsonTo(typeof(ids)) == ids
    check persistent.toJson(persistent.toJson(localIds).jsonTo(typeof(localIds))) ==
      persistent.toJson(ids)

  test "empty and full boxes round trip even when the contents are null":
    let full = box(none(int))
    let empty = default(Box[Option[int]])
    check $persistent.toJson(full) == "[null]"
    check $persistent.toJson(empty) == "[]"
    check persistent.toJson(full).jsonTo(typeof(full)) == full
    check persistent.toJson(empty).jsonTo(typeof(empty)).isEmpty
    expect ValueError:
      discard parseJsonValue("[1,2]").jsonTo(Box[int])

  test "ordered maps round trip string keys in insertion order":
    let m = toOrderedMap({"z": 1, "a": 2}).put("z", 3)
    let expected = parseJsonValue("""[["z",3],["a",2]]""")
    check persistent.toJson(m) == expected and expected.jsonTo(typeof(m)) == m
    let localMap = local.toOrderedMap({"z": 3, "a": 2})
    check persistent.toJson(localMap) == expected
    check local.`==`(expected.jsonTo(typeof(localMap)), localMap)

  test "local containers use the same wire format":
    let original = (
      map: local.toTrieMap([(local.toImmStr("a"), local.toFlexStr("b"))]),
      vec: local.toTrieVec([1, 2]),
      flex: local.toFlexVec([3]),
      deque: local.toFlexDeque([5]),
      flags: local.toTrieSet([4]),
      item: local.box(local.toImmStr("box")),
    )
    let node = persistent.toJson(original)
    check node ==
      parseJsonValue(
        """{"map":{"a":"b"},"vec":[1,2],"flex":[3],"deque":[5],
      "flags":[4],"item":["box"]}"""
      )
    let decoded = node.jsonTo(typeof(original))
    check persistent.toJson(decoded) == node

  test "invalid input does not replace a destination container":
    var values = toFlexVec([Label("kept")])
    expect ValueError:
      persistent.fromJson(values, parseJsonValue("""["label:parsed","invalid"]"""))
    check values.len == 1 and string(values[0]) == "kept"
    expect ValueError:
      persistent.fromJson(values, initJsonObject())
    check values.len == 1 and string(values[0]) == "kept"

type
  WireCode = distinct int
  Choice = object
    label: string
    case present: bool
    of true: code: WireCode
    else:
      discard

proc toJsonHook(code: WireCode): JsonNode =
  newJInt(10 + int(code))

proc fromJsonHook(code: var WireCode, node: JsonNode) =
  code = WireCode(node.getInt - 10)

suite "Native JSON hooks":
  test "simple hooks and variant objects":
    var choice = Choice(label: "keep")
    fromJson(
      choice,
      parseJsonValue("""{"present":true,"code":15}"""),
      Joptions(allowMissingKeys: true),
    )
    check choice.present and choice.label == "keep" and int(choice.code) == 5
    check toJson(choice)["code"].getInt == 15
    check parseJsonValue("""{"label":"reset","present":false}""").jsonTo(Choice).present ==
      false

  test "scalars, fixed arrays, positional tuples and sets":
    let values = ([1'u16, 2], {'a', 'b'}, (true, 'x'), -Inf)
    check toJson(values).jsonTo(typeof(values)) == values
    expect ValueError:
      discard newJInt(-1).jsonTo(uint8)
    expect ValueError:
      discard newJInt(256).jsonTo(uint8)
    expect ValueError:
      discard newJArray().jsonTo(array[2, int])

suite "Persistent JSON builders":
  test "JSON literals, mutable builder syntax and immutable snapshots":
    var node = %*{"items": [nil, 1, {"active": true}], "empty": {}}
    let before = node
    node["items"] = %*[3]
    check before["items"][2]["active"].getBool
    check node == parseJson("""{"items":[3],"empty":{}}""")
    check node.toJsonNode.toJsonValue == node

  test "multimaps preserve duplicate values":
    let m = toTrieMultiMap([("x", 1), ("x", 2), ("x", 1)])
    check toJson(m).jsonTo(typeof(m)) == m

  test "bags round trip distinct counts and validate input before replacing a bag":
    var bag = initTrieBag[string]()
    bag.add("x", high(int))
    let node = persistent.toJson(bag)
    check node.len == 1 and node[0][1].getInt == high(int)
    check node.jsonTo(typeof(bag)) == bag
    let counts = parseJsonValue("""[["x",2],["x",3]]""")
    check counts.jsonTo(TrieBag[string]).count("x") == 5
    check persistent.toJson(counts.jsonTo(local.TrieBag[string])) ==
      parseJsonValue("""[["x",5]]""")
    for text in [
      """[["x",0]]""",
      """[["x",-1]]""",
      """[["x",2],["bad"]]""",
      "[[\"x\"," & $high(int) & "],[\"y\",1]]",
    ]:
      expect ValueError:
        persistent.fromJson(bag, parseJsonValue(text))
      check bag.len == high(int) and bag.count("x") == high(int)

type Failable = distinct int
proc toJsonHook(value: Failable): JsonNode =
  if int(value) < 0:
    raise newException(ValueError, "negative value")
  newJString($int(value))

suite "Hook errors":
  test "partially encoded containers release their nodes":
    let values = toFlexVec([Failable(1), Failable(-1)])
    let baseline = liveAllocations()
    expect ValueError:
      discard toJson(values)
    check liveAllocations() == baseline
    expect ValueError:
      discard toJson(@[Failable(1), Failable(-1)])
    check liveAllocations() == baseline

type
  WireEnum = enum
    firstWire = (2, "first-wire")
    lastWire = (7, "last-wire")

  Meter = distinct int
  RecordRef = ref object
    id: int

suite "Native standard types":
  test "contiguous enums decode ordinals, symbols and display strings":
    type OffsetEnum = enum
      firstOffset = (4, "first-offset")
      lastOffset = "last-offset"

    check newJInt(4).jsonTo(OffsetEnum) == firstOffset
    check newJString("lastOffset").jsonTo(OffsetEnum) == lastOffset
    check newJString("last-offset").jsonTo(OffsetEnum) == lastOffset
    expect ValueError:
      discard newJInt(3).jsonTo(OffsetEnum)
    expect ValueError:
      discard newJInt(6).jsonTo(OffsetEnum)

  test "sparse enum symbols, ordinals and strings work in containers":
    for mode in [joptEnumOrd, joptEnumSymbol, joptEnumString]:
      let data = @[lastWire].toHashSet
      let json = toJson(data, ToJsonOptions(enumMode: mode))
      check json.jsonTo(typeof(data)) == data
    expect ValueError:
      discard newJInt(3).jsonTo(WireEnum)

  test "references, distinct scalars, and string tables":
    check int(toJson(Meter(12)).jsonTo(Meter)) == 12
    check toJson(RecordRef(id: 5)).jsonTo(RecordRef).id == 5
    check newJNull().jsonTo(RecordRef).isNil
    let t = newStringTable("A", "first", modeCaseInsensitive)
    check toJson(t).jsonTo(StringTableRef)["a"] == "first"

  test "object key options propagate through sequences":
    type Row = object
      nr: int

    let node = parseJson("""[{"nr":1,"extra":true}]""")
    expect ValueError:
      discard node.jsonTo(seq[Row])
    check node.jsonTo(seq[Row], Joptions(allowExtraKeys: true))[0].nr == 1
    expect ValueError:
      discard newJObject().jsonTo(Row)

type
  FailingField = distinct int
  ReplacingField = distinct int

proc toJsonHook(value: FailingField): JsonValue =
  raise newException(ValueError, "field encoding failed")

var hookSource: JsonValue

proc fromJsonHook(value: var ReplacingField, node: JsonValue) =
  hookSource = newJNull()
  value = ReplacingField(node.getInt)

suite "Fixed JSON fields":
  test "a hook can release the source during decoding":
    type Record = object
      first: ReplacingField
      second: string

    hookSource = parseJsonValue("""{"first":7,"second":"saved"}""")
    let decoded = hookSource.jsonTo(Record)
    check hookSource.kind == JNull
    check int(decoded.first) == 7
    check decoded.second == "saved"

  test "shared hash slots survive a round trip and a persistent update":
    let row = (id: 7, label: "row", active: true, score: 2.5, tags: @["a", "b"])
    let encoded = toJson(row)
    check encoded.len == 5
    check encoded.jsonTo(typeof(row)) == row
    let changed = encoded.put("score", toJson(9.0))
    check changed["label"].getStr == "row"
    check changed["score"].getFloat == 9.0
    check encoded["score"].getFloat == 2.5

  test "a raising field hook releases a partially built object":
    let before = liveAllocations()
    expect ValueError:
      discard toJson((label: "allocated", id: 1, fail: FailingField(0), score: 2.5))
    check liveAllocations() == before

suite "Small JSON arrays":
  test "a shared four-element array grows without changing snapshots":
    let baseline = liveAllocations()
    block:
      let original = parseJsonValue("""[{"id":1},"two",[3],null]""")
      var changed = original
      changed.setPath((0, "id"), newJInt(10))
      let saved = changed
      changed.add(changed[0])
      check original[0]["id"].getInt == 1
      check saved.len == 4 and saved[0]["id"].getInt == 10
      check changed.len == 5 and changed[4]["id"].getInt == 10
      changed.setPath((4, "id"), newJInt(20))
      check changed[0]["id"].getInt == 10
      check changed[4]["id"].getInt == 20
    check liveAllocations() == baseline

  test "construction, erasure and growth across leaf boundaries":
    let four = initJsonArray([newJInt(0), newJInt(1), newJInt(2), newJInt(3)])
    check four == toJsonValue(json.parseJson("[0,1,2,3]"))
    check four == persistent.toJson(@[0, 1, 2, 3])
    for removed in 0 ..< four.len:
      var array = four.erase(removed)
      for i in 3 .. 65:
        array = array.pushBack(newJInt(i))
      for i in 0 ..< array.len:
        let expected =
          if i < 3 and i >= removed:
            i + 1
          else:
            i
        check array[i].getInt == expected
      check four.len == 4 and four[removed].getInt == removed

suite "Persistent JSON compatibility":
  test "nested tags select only active fields and retain missing values":
    type Nested = object
      case outer: bool
      of false:
        label: string
      of true:
        case inner: bool
        of false: count: int
        of true: text: string

    var value = Nested(outer: false, label: "before")
    let patch = Joptions(allowMissingKeys: true)
    value.fromJson(%*{"outer": true, "count": 4}, patch)
    check value.outer and not value.inner and value.count == 4
    value.fromJson(%*{"inner": true, "text": "after"}, patch)
    value.fromJson(newJObject(), patch)
    check value.outer and value.inner and value.text == "after"
    check value.toJson.jsonTo(Nested).text == "after"
    expect ValueError:
      value.fromJson(%*{"count": 3}, patch)
    check value.text == "after"
    value.fromJson(%*{"outer": false, "label": "done"})
    check value.label == "done"

  test "object value iteration and missing members preserve snapshot semantics":
    var node = %*{"one": 1}
    let snapshot = node
    node.delete("one")
    check node.getOrDefault("one").kind == JNull
    var total = 0
    for value in snapshot.values:
      total += value.getInt
    check total == 1

suite "Typed JSON wire options":
  test "field case applies to nested objects and named tuples, preserving map keys":
    type Row = object
      HTTPServerID: int

    let data = (userRows: @[Row(HTTPServerID: 8)], rawMap: {"keepMe": 1}.toTable)
    for (style, outer, inner, mapping) in [
      (jfcOriginal, "userRows", "HTTPServerID", "rawMap"),
      (jfcSnake, "user_rows", "http_server_id", "raw_map"),
      (jfcKebab, "user-rows", "http-server-id", "raw-map"),
      (jfcCamel, "userRows", "httpServerId", "rawMap"),
      (jfcPascal, "UserRows", "HttpServerId", "RawMap"),
      (jfcUpperSnake, "USER_ROWS", "HTTP_SERVER_ID", "RAW_MAP"),
    ]:
      let node = toJson(data, ToJsonOptions(fieldCase: style))
      check node[outer][0][inner].getInt == 8
      check node[mapping]["keepMe"].getInt == 1
      check node.jsonTo(typeof(data), Joptions(fieldCase: style)) == data

  test "strict and lenient matching apply to variant tags and fields":
    type Reply = object
      case isReady: bool
      of true: jobStatus: Status
      of false: errorMsg: string

    let strict = Joptions(fieldCase: jfcSnake)
    let loose = Joptions(lenient: true)
    let node = %*{"is_ready": true, "job_status": "ready"}
    let reply = node.jsonTo(Reply, strict)
    check reply.jobStatus == ready
    check reply.toJson(ToJsonOptions(fieldCase: jfcSnake, enumMode: joptEnumString)) ==
      node
    let mixed = %*{"IS-READY": true, "JobStatus": "READY"}
    expect ValueError:
      discard mixed.jsonTo(Reply, strict)
    check mixed.jsonTo(Reply, loose).jobStatus == ready
    expect ValueError:
      discard (%*{"isReady": false, "is_ready": true}).jsonTo(Reply, loose)
    expect ValueError:
      discard (%*{"isReady": true}).jsonTo(Reply, loose)

  test "explicit integer and string enum representations include sparse enums":
    let number = toJson(lastWire, ToJsonOptions(enumMode: joptEnumInt))
    let text = toJson(lastWire, ToJsonOptions(enumMode: joptEnumString))
    check number == newJInt(7)
    check text == newJString("last-wire")
    let ints = Joptions(enumInput: jeiInteger)
    let strings = Joptions(enumInput: jeiString)
    check number.jsonTo(WireEnum, ints) == lastWire
    check text.jsonTo(WireEnum, strings) == lastWire
    expect ValueError:
      discard number.jsonTo(WireEnum, strings)
    expect ValueError:
      discard text.jsonTo(WireEnum, ints)
    expect ValueError:
      discard newJInt(3).jsonTo(WireEnum, ints)
    expect ValueError:
      discard newJString("LAST_WIRE").jsonTo(WireEnum)
    check newJString("LAST_WIRE").jsonTo(WireEnum, Joptions(lenient: true)) == lastWire

  test "null represents NaN only for opted-in typed floats":
    let opts = Joptions(nanAsNull: true)
    let node =
      toJson((float32(NaN), NaN, Inf, -Inf, 1.5), ToJsonOptions(nanAsNull: true))
    check node == %*[nil, nil, "inf", "-inf", 1.5]
    let data = node.jsonTo((float32, float64, float, float, float), opts)
    check data[0] != data[0] and data[1] != data[1]
    check data[2] == Inf and data[3] == -Inf and data[4] == 1.5
    check newJNull().jsonTo(Option[float], opts).isNone
    check toJson(NaN).getStr == "nan"
    expect ValueError:
      discard newJNull().jsonTo(float)

  test "lenient enum matching rejects ambiguous display strings":
    type Ambiguous = enum
      one = "a-b"
      two = "a_b"

    var value = two
    expect ValueError:
      value.fromJson(newJString("AB"), Joptions(lenient: true))
    check value == two
    check newJString("a-b").jsonTo(Ambiguous) == one
