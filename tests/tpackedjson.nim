import std/[options, strutils, unittest]
import thetos/[immstr, jsonutils]
import thetos/unstable/packedjson

suite "packed JSON":
  test "preserves the document and reads nested scalar values":
    let text =
      " \t" & """{"id":7,"tags":["a","é","\uD83C\uDF0D"],"ok":true,"num":-1.20E+2}""" &
      "\r\n"
    let doc = parsePackedJson(toImmStr(text))
    check $doc == text
    check doc.pieceCount == 1
    check doc.root.rawJson == text.strip
    check doc["id"].getInt == 7
    check doc["tags"][1].getStr == "é"
    check doc["tags"][1].getStrSlice.get == "é"
    check doc["tags"][2].getStrSlice.isNone
    check doc["tags"][2].getStr == "🌍"
    check doc["ok"].getBool
    check doc["num"].getFloat == -120
    check doc["num"].rawJson == "-1.20E+2"
    check doc.root.toJsonValue == parseJsonValue(text)
    var tags: seq[string]
    for tag in doc["tags"]:
      tags.add tag.getStr
    check tags == @["a", "é", "🌍"]

  test "empty strings, controls and version-independent owners":
    let doc = parsePackedJson("""["","\u0000","\r\n\t\b\f\\\/\""]""")
    check doc[0].getStrSlice.isSome
    check doc[0].getStr == ""
    check doc[1].getStr == "\0"
    check doc[2].getStr == "\r\n\t\b\f\\/\""
    var owned = parsePackedJson("""{"a":"text"}""")
    let view = owned["a"]
    let slice = view.getStrSlice.get
    reset owned
    check slice == "text"
    check view.getStr == "text"
    check $view.detach == "\"" & "text" & "\""
    check $owned == "null"

  test "duplicate decoded keys retain every occurrence and edit the last":
    let text =
      """{ "id" : 7, "\u0069d":1200, "\uD83C\uDF0D":"world", "tags":[ "a" , "b" ] }"""
    let doc = parsePackedJson(text)
    check doc["id"].getInt == 1200
    check doc["🌍"].getStr == "world"
    var keys: seq[string]
    var values: seq[string]
    for key, value in doc.root.pairs:
      keys.add key
      values.add value.rawJson
    check keys == @["id", "id", "🌍", "tags"]
    check values[0 .. 1] == @["7", "1200"]
    let saved = doc["tags"][1]
    let edited = doc.replacePath(("id",), toJson(9))
    check edited.pieceCount == 3
    check $edited == text.replace("1200", "9")
    check $doc == text
    check saved.getStr == "b"
    check edited["tags"][1].getStr == "b"

  test "splice shares a fragmented subtree and handles exact piece cuts":
    let orig = parsePackedJson("  {\"x\":[1,2],\"y\":[3,4]}\n")
    let first = orig.replacePath(("x", 1), toJson("猫"))
    check first.pieceCount == 3
    let repeated = first.replacePath(("x", 1), toJson(17))
    check $repeated == "  {\"x\":[1,17],\"y\":[3,4]}\n"
    check repeated.pieceCount == 3
    let copied = first.replacePath(("y",), first["x"])
    check $copied == "  {\"x\":[1,\"猫\"],\"y\":[1,\"猫\"]}\n"
    check $copied["y"].detach == "[1,\"猫\"]"
    let collapsed = copied.replacePath(("x",), parsePackedJson(" \t0\n").root)
    check $collapsed == "  {\"x\":0,\"y\":[1,\"猫\"]}\n"
    check collapsed.root.toJsonValue == parseJsonValue($collapsed)
    let replacedNull = collapsed.replacePath(("x",), default(PackedValue))
    check $replacedNull == "  {\"x\":null,\"y\":[1,\"猫\"]}\n"

  test "optional and required lookup report missing values":
    let doc = parsePackedJson("""{"arr":[0]}""")
    check doc.get("missing").isNone
    check doc["arr"].get(1).isNone
    check doc["arr"].get(-1).isNone
    check doc["arr"][0].get("x").isNone
    expect KeyError:
      discard doc["missing"]
    expect IndexDefect:
      discard doc["arr"][-1]
    expect ValueError:
      discard doc["arr"].getStr
    expect KeyError:
      discard doc.replacePath(("missing",), toJson(6))
    # The matched member exists but its number cannot be traversed as an object.
    expect ValueError:
      discard doc.replacePath(("arr", 0, "x"), toJson(6))
    expect IndexDefect:
      discard doc.replacePath(("arr", 4), toJson(false))

  test "retains arbitrary number spelling and rejects integer overflow on decode":
    let literal = "123456789012345678901234567890"
    let parsed = parsePackedJson(literal)
    check parsed.root.kind == JInt
    check parsed.root.rawJson == literal
    check $parsed.root.toJsonValue == literal
    expect ValueError:
      discard parsed.root.getInt
    check parsePackedJson("-9223372036854775808").root.getInt == low(BiggestInt)

  test "rejects malformed JSON and invalid Unicode":
    for text in [
      "", " ", "01", "-", "1.", "1e+", "-.1", "null true", "[0,]", "{\"a\":1,}",
      "[1 2]", "{1:2}", "\"unfinished", "\"\x1F\"", """ "\q" """, """ "\u123x" """,
      """ "\uD800" """, """ "\uDC00" """, "\"\xC0\x80\"", "\"\xED\xA0\x80\"",
      "\"\xF4\x90\x80\x80\"", "\"\xF0\"",
    ]:
      expect JsonParsingError:
        discard parsePackedJson(text)

  test "applies the nesting limit to both parsing and replacement":
    let deep = repeat('[', 1002) & "0" & repeat(']', 1002)
    expect JsonParsingError:
      discard parsePackedJson(deep)
    let valid = parsePackedJson(deep[1 .. ^2])
    let doc = parsePackedJson("[0]")
    expect JsonParsingError:
      discard doc.replacePath((0,), valid.root)
    check $doc == "[0]"

  test "root replacement and compaction preserve outer whitespace":
    let doc = parsePackedJson(" \t0\n")
    let next = doc.replacePath((), parsePackedJson(" [1,2] ").root)
    check $next == " \t[1,2]\n"
    check $next.compact == $next
    check next.compact.pieceCount == 1
    check next.compact.root.rawJson == "[1,2]"
    check $default(PackedJson).replacePath((), toJson(42)) == "42"
    var bytes = ""
    for chunk in default(PackedJson).chunks:
      bytes.add chunk
    check bytes == "null"

  test "many edits across tree boundaries match a flat document":
    var rows = newSeq[string](128)
    for i in 0 ..< rows.len:
      rows[i] = $i
    var doc = parsePackedJson("[[" & rows.join(", ") & "]]")
    let original = doc
    for i in 0 ..< 384:
      let index = i * 73 mod rows.len
      rows[index] = $(-i - 1)
      doc = doc.replacePath((0, index), toJson(-i - 1))
      check $doc == "[[" & rows.join(", ") & "]]"
    check doc.pieceCount == 257
    check original[0][73].getInt == 73
    var bytes = ""
    for chunk in doc.chunks:
      bytes.add chunk
    check bytes == $doc
    check doc.compact.root.toJsonValue == parseJsonValue(bytes)

  test "quoted delimiters and escaped quotes survive fragmented scans":
    let original = parsePackedJson("""{"a":[{"text":"}]\"[{"},[0]],"b":42}""")
    let edited = original.replacePath(("a", 1, 0), toJson("[]\\\"}"))
    check edited["b"].getInt == 42
    check edited["a"][0]["text"].getStr == "}]\"[{"
    check edited["a"][1][0].getStr == "[]\\\"}"
    check edited.root.toJsonValue == parseJsonValue($edited)

  test "embedded NUL never terminates a valid prefix":
    for text in ["null\0", "1\0true", "[1\0]", "\"a\0b\"", " \0 "]:
      expect JsonParsingError:
        discard parsePackedJson(text)
    let complete = """[null,true,false,-1.23e+4,{"🌍":"\uD83C\uDF0D"}]"""
    for length in 0 ..< complete.len:
      expect JsonParsingError:
        discard parsePackedJson(complete[0 ..< length])
    check $parsePackedJson(complete) == complete
