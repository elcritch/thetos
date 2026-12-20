## Run with -d:thetosTestStdJson to check the same hooks against std/jsonutils.
import std/unittest
when defined(thetosTestStdJson):
  import std/[json, jsonutils]
else:
  import thetos/jsonutils

type Identifier = distinct string

proc toJsonHook(value: Identifier, opt: ToJsonOptions): JsonNode =
  result = newJObject()
  result["identifier"] = newJString(string(value))

proc fromJsonHook(value: var Identifier, node: JsonNode, opt: Joptions) =
  value = Identifier(node["identifier"].getStr)

suite "Hook source compatibility":
  test "nested hooks can switch JSON modules":
    let node = toJson(@[Identifier("example")])
    check node[0]["identifier"].getStr == "example"
    check string(jsonTo(node, seq[Identifier])[0]) == "example"

  test "object helpers and default getters work in hook bodies":
    var node = newJObject()
    node.add("ids", %*[1, 2])
    check "ids" in node
    check newJInt(2) in node["ids"]
    check node.getOrDefault("ids")[0].getBiggestInt == 1
    check node.getOrDefault("absent").getStr(default = "missing") == "missing"
    check node.getInt(-1) == -1
    check node.getBool(true)
    check node.getFloat(1.25) == 1.25
    check node["ids"][1].getFloat(0.0) == 2.0
    var names: seq[string]
    for key in node.keys:
      names.add key
    check names == @["ids"]
    let before = node.copy()
    node.delete("ids")
    check node.len == 0
    check parseJson(before.pretty(indent = 4)) == %*{"ids": [1, 2]}
    expect KeyError:
      node.delete("ids")

  test "partial decoding preserves fields in existing sequence elements":
    type Row = object
      id: int
      name: string

    var rows = @[Row(id: 1, name: "keep")]
    rows.fromJson(%*[{"id": 2}, {"id": 3}], Joptions(allowMissingKeys: true))
    check rows == @[Row(id: 2, name: "keep"), Row(id: 3)]

  test "decoding into a built-in set includes the supplied elements":
    var data = {1'u8}
    data.fromJson(%*[2])
    check data == {1'u8, 2'u8}

type Custom = distinct int

proc toJsonHook(value: Custom): JsonNode =
  newJNull()

proc toJsonHook(value: Custom, opt: ToJsonOptions): JsonNode =
  if opt.enumMode == joptEnumString:
    newJString($int(value))
  else:
    newJInt(int(value))

proc fromJsonHook(value: var Custom, node: JsonNode) =
  value = Custom(-1)

proc fromJsonHook(value: var Custom, node: JsonNode, opt: Joptions) =
  value = Custom(
    if opt.allowMissingKeys:
      node.getInt(42)
    else:
      node.getInt(0)
  )

suite "Hook overload selection":
  test "nested hooks prefer the overload that receives options":
    let encoded = toJson(@[Custom(7)], ToJsonOptions(enumMode: joptEnumString))
    check encoded == %*["7"]
    let decoded = jsonTo(%*[nil], seq[Custom], Joptions(allowMissingKeys: true))
    check int(decoded[0]) == 42
