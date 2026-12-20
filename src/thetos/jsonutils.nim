## Persistent JSON values and hookable conversions between JSON and Nim.
##
## `JsonValue` uses `TrieMap` for objects, `FlexVec` for arrays and
## `ImmStr` for text. Copies share storage, and edits return new values.
## Object member order is unspecified.
##
## `toJson`, `jsonTo` and `fromJson` use the conversion options and hook
## signatures familiar from `std/jsonutils`. Here `JsonNode` is a persistent
## `JsonValue`, and nested fields and containers dispatch persistent hooks.

runnableExamples:
  let before = parseJsonValue("""{"items":[1,2]}""")
  let after = before.put("items", before["items"].pushBack(toJson(3)))
  assert before["items"].jsonTo(seq[int]) == @[1, 2]
  assert after["items"].jsonTo(seq[int]) == @[1, 2, 3]

when defined(nimony):
  {.feature: "untyped", feature: "lenientnils".}
  import std/parseutils
  from std/json import
    JsonNode, JsonNodeKind, JsonTree, JNull, JBool, JInt, JFloat, JString, JArray,
    JObject, JKNull, JKTrue, JKFalse, JKRaw, JKArray, JKObject, JKKv, createJsonTree,
    getBool, getInt, getFloat, getStr, items, jsonKind, kind, pairs, root, tagId
  from nifcore import
    TagLit, addFloatLit, addIntLit, addStrLit, closeTag, cursorTagId, hasMore, kind,
    openTag
else:
  import std/[enumutils, macros, strbasics, strutils]
  from std/json import JsonNodeKind, `$`, `[]=`, add, items, pairs
import
  std/[
    formatfloat, hashes, options, parsejson, sets, streams, strtabs, tables, typetraits
  ]
import
  ./[
    box, flexstr, flexvec, immstr, orderedmap, priorityqueue, sortedmap, sortedset,
    triebag, triemap, triemultimap, trieset, trievec,
  ]
from ./local import `[]`, `[]=`, `$`, add, incl, isEmpty, items, len, pairs, push
from ./private/core import raiseIndex, raiseKeyError, resetOnError
when defined(nimony):
  from ./private/nimonyflexvec import writableValue, addSmall
  from ./private/nimonytriemap import findWritableValue
else:
  from ./flexvec {.all.} as vectors import writableValue, addSmall
  from ./triemap {.all.} as maps import findWritableValue
include ./private/compat2

when defined(nimony):
  ## Nimony's tokenizer reports syntax failures through the ValueError code.
  const JsonParsingError* = ValueError
else:
  export JsonParsingError, JsonNodeKind
when defined(nimony):
  export json.JsonNodeKind, JNull, JBool, JInt, JFloat, JString, JArray, JObject

template borrowBytes(value: ImmStr): untyped =
  system.toOpenArray(cast[ptr UncheckedArray[char]](toCString(value)), 0, value.len - 1)

template invalidJson(message: string) =
  when defined(nimony):
    raise ValueError
  else:
    raise newException(ValueError, message)

type JsonValue* = object ## Persistent JSON tree. The default value is JSON null.
  case tag: JsonNodeKind
  of JNull:
    discard
  of JBool:
    boolean: bool
  of JInt:
    integer: BiggestInt
  of JFloat:
    real: float
  of JString:
    text: ImmStr
    rawNumber: bool
  of JArray:
    elements: FlexVec[JsonValue]
  of JObject:
    members: TrieMap[ImmStr, JsonValue]

when defined(nimony):
  type JsonIndex = int
else:
  type JsonIndex = Natural

template checkedJsonIndex(value: JsonValue, index: JsonIndex): Natural =
  when defined(nimony):
    let i = index
    if i < 0:
      raiseIndex(i, value.elements.len)
    cast[Natural](i)
  else:
    index

const MaxJsonDepth = 1000

proc kind*(value: JsonValue): JsonNodeKind {.inline.} =
  ## The JSON kind. The stdlib represents raw number literals as `JString`.
  value.tag

proc isRawNumber*(value: JsonValue): bool {.inline.} =
  ## Whether a `JString` holds an unquoted numeric literal.
  value.tag == JString and value.rawNumber

proc wrongKind(actual, expected: JsonNodeKind) {.noinline, noreturn, canRaise.} =
  invalidJson("Expected " & $expected & ", got " & $actual)

template requireKind(actual, expected: JsonNodeKind) =
  if actual != expected:
    wrongKind(actual, expected)

proc getBool*(value: JsonValue): bool {.canRaise.} =
  ## Returns a boolean, or raises `ValueError` for a different kind.
  requireKind(value.tag, JBool)
  value.boolean

proc getInt*(value: JsonValue): BiggestInt {.canRaise.} =
  ## Returns an integer, or raises `ValueError` for a different kind.
  requireKind(value.tag, JInt)
  value.integer

proc getFloat*(value: JsonValue): float {.canRaise.} =
  ## Returns a floating point number or promotes an integer.
  ## Raises `ValueError` for other kinds.
  if value.tag == JInt:
    return float(value.integer)
  requireKind(value.tag, JFloat)
  value.real

proc getImmStr*(value: JsonValue): ImmStr {.canRaise.} =
  ## Returns the text of a JSON string or a raw number.
  ## Raises `ValueError` for other kinds.
  requireKind(value.tag, JString)
  value.text

proc getStr*(value: JsonValue): string {.canRaise.} =
  ## Copies the text into a Nim string. Use `getImmStr` to share its storage.
  requireKind(value.tag, JString)
  $value.text

proc initJsonArray*(values: openArray[JsonValue] = []): JsonValue =
  ## Creates a JSON array containing the given values in order.
  result = JsonValue(tag: JArray)
  for item in values:
    result.elements.addSmall(item)

proc initJsonObject*(fields: openArray[(string, JsonValue)] = []): JsonValue =
  ## Creates a JSON object. If a key occurs twice, its last value wins.
  result = JsonValue(tag: JObject)
  for (key, value) in fields:
    result.members[toImmStr(key)] = value

proc len*(value: JsonValue): int =
  ## The number of array elements or object members. Scalars have length zero.
  case value.tag
  of JArray: value.elements.len
  of JObject: value.members.len
  else: 0

proc immKey[K: string | ImmStr](key: K): ImmStr {.inline.} =
  when key is ImmStr:
    key
  else:
    toImmStr(key)

proc hasKey*[K: string | ImmStr](value: JsonValue, key: K): bool =
  ## Whether the object contains `key`. Returns false for other kinds.
  value.tag == JObject and value.members.hasKey(key)

proc `[]`*[K: string | ImmStr](value: JsonValue, key: K): lent JsonValue {.canRaise.} =
  ## Returns the object member at `key`. Raises `KeyError` for a missing
  ## member and `ValueError` for a value of a different kind.
  requireKind(value.tag, JObject)
  value.members[key]

proc `[]`*(value: JsonValue, index: JsonIndex): lent JsonValue {.canRaise.} =
  ## Returns an array element. Raises `IndexDefect` for an out-of-range
  ## index and `ValueError` for a value of a different kind.
  requireKind(value.tag, JArray)
  value.elements[checkedJsonIndex(value, index)]

proc get*[K: string | ImmStr](value: JsonValue, key: K): Option[JsonValue] =
  ## Returns an object member, or `none` if the value has no such member.
  if value.tag == JObject:
    value.members.get(key)
  else:
    none[JsonValue]()

proc get*(value: JsonValue, index: int): Option[JsonValue] =
  ## Returns an array element, or `none` if the value has no such element.
  if value.tag == JArray:
    value.elements.get(index)
  else:
    none[JsonValue]()

# Instantiate the heterogeneous CHAMP lookup here, where ImmStr's hash and
# equality with a string are in scope regardless of the caller's imports.
proc writableMember(
    node: var JsonValue, key: string
): ptr JsonValue {.inline, canRaise.} =
  requireKind(node.kind, JObject)
  findWritableValue(node.members, key)

proc writableMember(
    node: var JsonValue, key: ImmStr
): ptr JsonValue {.inline, canRaise.} =
  requireKind(node.kind, JObject)
  findWritableValue(node.members, key)

proc `[]=`*(node: var JsonValue, key: string, item: sink JsonValue) {.canRaise.} =
  let member = writableMember(node, key)
  if member != nil:
    member[] = item
  else:
    node.members[toImmStr(key)] = item

proc `[]=`*(node: var JsonValue, key: ImmStr, item: sink JsonValue) {.canRaise.} =
  requireKind(node.kind, JObject)
  node.members[key] = item

proc `[]=`*(node: var JsonValue, i: JsonIndex, item: sink JsonValue) {.canRaise.} =
  requireKind(node.kind, JArray)
  node.elements[checkedJsonIndex(node, i)] = item

template assignPathStep(
    node: var JsonValue, path, depth: untyped, item: var JsonValue, recurse: untyped
) =
  template key(): untyped =
    path[depth]

  when not compiles(path[depth + 1]):
    node[key] = move(item)
  elif key is string or key is ImmStr:
    let member = writableMember(node, key)
    if member == nil:
      raiseKeyError(key)
    recurse(member[], path, depth + 1, item)
  else:
    requireKind(node.kind, JArray)
    recurse(
      writableValue(node.elements, checkedJsonIndex(node, key)), path, depth + 1, item
    )

when defined(nimony):
  template assignPath(
      node: var JsonValue, path: untyped, depth: static[int], item: var JsonValue
  ) =
    mixin assignPath
    assignPathStep(node, path, depth, item, assignPath)

else:
  proc assignPath[P: tuple](
      node: var JsonValue, path: P, depth: static[int], item: var JsonValue
  ) {.inline.} =
    assignPathStep(node, path, depth, item, assignPath)

proc setPath*[P: tuple](
    node: var JsonValue, path: P, item: sink JsonValue
) {.inline, canRaise.} =
  ## Assigns a nested JSON value, reusing uniquely owned nodes along the path.
  ## `string` or `ImmStr` keys select object members and nonnegative indices select
  ## array elements. The final object key may be new. A missing intermediate
  ## key raises `KeyError`, an index past the end raises `IndexDefect`, and
  ## a mismatched container kind raises `ValueError`.
  runnableExamples:
    var doc = parseJsonValue("""{"rows":[{"id":1}]}""")
    let snapshot = doc
    doc.setPath(("rows", 0, "id"), toJson(2))
    assert doc["rows"][0]["id"].getInt == 2
    assert snapshot["rows"][0]["id"].getInt == 1

  when not compiles(path[0]):
    {.error: "Expected a nonempty JSON path".}
  var replacement = item
  assignPath(node, path, 0, replacement)

proc put*[K: string | ImmStr](
    value: sink JsonValue, key: K, item: sink JsonValue
): JsonValue {.canRaise.} =
  ## Returns an object with `key` added or replaced.
  requireKind(value.tag, JObject)
  result = value
  result.members[immKey(key)] = item

proc put*(
    value: sink JsonValue, index: JsonIndex, item: sink JsonValue
): JsonValue {.canRaise.} =
  ## Returns an array with the existing element at `index` replaced.
  requireKind(value.tag, JArray)
  result = value
  result.elements[checkedJsonIndex(result, index)] = item

proc pushBack*(value: sink JsonValue, item: sink JsonValue): JsonValue {.canRaise.} =
  ## Returns an array with `item` appended.
  requireKind(value.tag, JArray)
  result = value
  result.elements.addSmall(item)

proc erase*[K: string | ImmStr](value: sink JsonValue, key: K): JsonValue {.canRaise.} =
  ## Returns an object without `key`.
  requireKind(value.tag, JObject)
  result = value
  result.members.del(immKey(key))

proc erase*(value: sink JsonValue, index: JsonIndex): JsonValue {.canRaise.} =
  ## Returns an array without the element at `index`.
  requireKind(value.tag, JArray)
  result = value
  let i = checkedJsonIndex(result, index)
  result.elements = erase(move(result.elements), i)

iterator items*(value: JsonValue): lent JsonValue {.canHaveSideEffects, canRaise.} =
  ## Iterates an array's elements in order.
  requireKind(value.tag, JArray)
  for item in value.elements:
    yield item

iterator pairs*(
    value: JsonValue
): (ImmStr, JsonValue) {.canHaveSideEffects, canRaise.} =
  ## Iterates an object's members in unspecified order.
  requireKind(value.tag, JObject)
  for key, item in value.members:
    yield (key, item)

proc `==`*(a, b: JsonValue): bool =
  ## Compares JSON values structurally. Object member order is ignored.
  if a.tag != b.tag:
    return false
  case a.tag
  of JNull:
    true
  of JBool:
    a.boolean == b.boolean
  of JInt:
    a.integer == b.integer
  of JFloat:
    a.real == b.real
  of JString:
    a.rawNumber == b.rawNumber and a.text == b.text
  of JArray:
    a.elements == b.elements
  of JObject:
    a.members == b.members

proc hash*(value: JsonValue): Hash =
  ## Hashes the JSON value. Object member order is ignored.
  let payload =
    case value.tag
    of JNull:
      0.Hash
    of JBool:
      hash(value.boolean)
    of JInt:
      hash(value.integer)
    of JFloat:
      hash(value.real)
    of JString:
      hash(value.rawNumber) !& hash(value.text)
    of JArray:
      hash(value.elements)
    of JObject:
      hash(value.members)
  !$(hash(value.tag) !& payload)

proc fromNode(node: json.JsonNode, depth: int): JsonValue {.canRaise.} =
  resetOnError(result):
    when defined(nimony):
      if not node.c.hasMore:
        return default(JsonValue)
    else:
      if node == nil:
        return default(JsonValue)
    when defined(nimony):
      let nodeKind = json.kind(node)
    else:
      let nodeKind = node.kind
    if depth > MaxJsonDepth and nodeKind in {JArray, JObject}:
      invalidJson("JSON nesting depth exceeds " & $MaxJsonDepth)
    case nodeKind
    of JNull:
      result = default(JsonValue)
    of JBool:
      result = JsonValue(tag: JBool, boolean: json.getBool(node))
    of JInt:
      result = JsonValue(tag: JInt, integer: json.getInt(node))
    of JFloat:
      result = JsonValue(tag: JFloat, real: json.getFloat(node))
    of JString:
      let text = json.getStr(node)
      when defined(nimony):
        let raw =
          node.c.kind == TagLit and json.jsonKind(node.c.cursorTagId) == json.JKRaw
      else:
        # Only a string that begins like a number can hold a raw number.
        let raw =
          text.len > 0 and text[0] in {'-', '.', '0' .. '9'} and ($node)[0] != '"'
      result = JsonValue(tag: JString, text: toImmStr(text), rawNumber: raw)
    of JArray:
      result = JsonValue(tag: JArray)
      for item in node:
        result.elements.addSmall(fromNode(item, depth + 1))
    of JObject:
      result = JsonValue(tag: JObject)
      for key, item in node:
        result.members[toImmStr(key)] = fromNode(item, depth + 1)

proc toJsonValue*(node: json.JsonNode): JsonValue {.canRaise.} =
  ## Copies a stdlib JSON tree into a persistent value. Nil becomes JSON null.
  ## Raises `ValueError` if the tree is nested beyond 1000 levels.
  fromNode(node, 0)

when defined(nimony):
  proc appendNode(tree: var json.JsonTree, value: JsonValue) =
    # Build tokens directly so raw number spelling and kind survive conversion.
    case value.tag
    of JNull, JBool:
      let tag =
        if value.tag == JNull:
          json.JKNull
        elif value.boolean:
          json.JKTrue
        else:
          json.JKFalse
      tree.buf.openTag(json.tagId(tag))
      tree.buf.closeTag()
    of JInt:
      tree.buf.addIntLit(value.integer)
    of JFloat:
      tree.buf.addFloatLit(value.real)
    of JString:
      if value.rawNumber:
        tree.buf.openTag(json.tagId(json.JKRaw))
        tree.buf.addStrLit($value.text)
        tree.buf.closeTag()
      else:
        tree.buf.addStrLit($value.text)
    of JArray:
      tree.buf.openTag(json.tagId(json.JKArray))
      for item in value.elements:
        appendNode(tree, item)
      tree.buf.closeTag()
    of JObject:
      tree.buf.openTag(json.tagId(json.JKObject))
      for key, item in value.members:
        tree.buf.openTag(json.tagId(json.JKKv))
        tree.buf.addStrLit($key)
        appendNode(tree, item)
        tree.buf.closeTag()
      tree.buf.closeTag()

  proc toJsonNode*(value: JsonValue): json.JsonNode =
    ## Returns an independent stdlib JSON node.
    var tree = json.createJsonTree()
    appendNode(tree, value)
    result = json.root(tree)

else:
  proc toJsonNode*(value: JsonValue): json.JsonNode =
    ## Returns an independent, mutable stdlib JSON tree.
    case value.tag
    of JNull:
      result = json.newJNull()
    of JBool:
      result = json.newJBool(value.boolean)
    of JInt:
      result = json.newJInt(value.integer)
    of JFloat:
      result = json.newJFloat(value.real)
    of JString:
      if value.rawNumber:
        result = json.parseJson($value.text, rawIntegers = true, rawFloats = true)
      else:
        result = json.newJString($value.text)
    of JArray:
      result = json.newJArray()
      for item in value.elements:
        result.add(toJsonNode(item))
    of JObject:
      result = json.newJObject()
      for key, item in value.members:
        result[$key] = toJsonNode(item)

proc parseError(parser: var JsonParser, expected: string) {.canRaise, noreturn.} =
  when defined(nimony):
    raise JsonParsingError
  else:
    parser.raiseParseErr(expected)

proc eatToken(parser: var JsonParser, tok: TokKind) {.canRaise.} =
  when defined(nimony):
    if parser.tok != tok:
      raise JsonParsingError
    discard parser.getTok()
  else:
    parser.eat(tok)

proc readValue(parser: var JsonParser, depth: int): JsonValue {.canRaise.} =
  resetOnError(result):
    case parser.tok
    of tkNull:
      result = default(JsonValue)
    of tkTrue, tkFalse:
      result = JsonValue(tag: JBool, boolean: parser.tok == tkTrue)
    of tkString:
      result = JsonValue(tag: JString, text: toImmStr(parser.a))
    of tkInt:
      when defined(nimony):
        var integer = BiggestInt(0)
        if parseBiggestInt(parser.a, integer) == parser.a.len:
          result = JsonValue(tag: JInt, integer: integer)
        else:
          result = JsonValue(tag: JString, text: toImmStr(parser.a), rawNumber: true)
      else:
        try:
          result = JsonValue(tag: JInt, integer: parseBiggestInt(parser.a))
        except ValueError:
          result = JsonValue(tag: JString, text: toImmStr(parser.a), rawNumber: true)
    of tkFloat:
      when defined(nimony):
        var real = 0.0
        if parseFloat(parser.a, real) == parser.a.len:
          result = JsonValue(tag: JFloat, real: real)
        else:
          result = JsonValue(tag: JString, text: toImmStr(parser.a), rawNumber: true)
      else:
        try:
          result = JsonValue(tag: JFloat, real: parseFloat(parser.a))
        except ValueError:
          result = JsonValue(tag: JString, text: toImmStr(parser.a), rawNumber: true)
    of tkBracketLe:
      if depth > MaxJsonDepth:
        parser.parseError("]")
      result = JsonValue(tag: JArray)
      discard parser.getTok()
      while parser.tok != tkBracketRi:
        result.elements.addSmall(parser.readValue(depth + 1))
        if parser.tok != tkComma:
          break
        discard parser.getTok()
      parser.eatToken(tkBracketRi)
      return
    of tkCurlyLe:
      if depth > MaxJsonDepth:
        parser.parseError("}")
      result = JsonValue(tag: JObject)
      discard parser.getTok()
      while parser.tok != tkCurlyRi:
        if parser.tok != tkString:
          parser.parseError("string literal as key")
        let key = toImmStr(parser.a)
        discard parser.getTok()
        parser.eatToken(tkColon)
        result.members[key] = parser.readValue(depth + 1)
        if parser.tok != tkComma:
          break
        discard parser.getTok()
      parser.eatToken(tkCurlyRi)
      return
    else:
      parser.parseError("JSON value")
    discard parser.getTok()

proc parseJsonValue*(text: string): JsonValue {.canRaise.} =
  ## Parses JSON text with the stdlib tokenizer. Raises `JsonParsingError`
  ## for malformed input or if nesting exceeds 1000 levels.
  var parser = default(JsonParser)
  parser.open(newStringStream(text), "input")
  defer:
    parser.close()
  discard parser.getTok()
  let value = parser.readValue(0)
  parser.eatToken(tkEof)
  result = value

proc appendQuoted(output: var string, text: openArray[char]) =
  output.add('"')
  var start = 0
  for i, c in text:
    if c < ' ' or c in {'"', '\\'}:
      if i > start:
        output.add(text.toOpenArray(start, i - 1))
      case c
      of '\n':
        output.add("\\n")
      of '\b':
        output.add("\\b")
      of '\f':
        output.add("\\f")
      of '\t':
        output.add("\\t")
      of '\v':
        when defined(nimony):
          output.add("\\u000B")
        else:
          output.add("\\u000b")
      of '\r':
        output.add("\\r")
      of '"':
        output.add("\\\"")
      of '\\':
        output.add("\\\\")
      else:
        const hex = "0123456789ABCDEF"
        output.add("\\u00")
        output.add(hex[ord(c) shr 4])
        output.add(hex[ord(c) and 15])
      start = i + 1
  if start < text.len:
    output.add(text.toOpenArray(start, text.high))
  output.add('"')

proc appendJson(output: var string, value: JsonValue) =
  case value.tag
  of JNull:
    output.add("null")
  of JBool:
    output.add(if value.boolean: "true" else: "false")
  of JInt:
    when defined(nimony):
      output.add($value.integer)
    else:
      output.addInt(value.integer)
  of JFloat:
    output.addFloat(value.real)
  of JString:
    if value.rawNumber:
      output.add(borrowBytes(value.text))
    else:
      output.appendQuoted(borrowBytes(value.text))
  of JArray:
    output.add('[')
    var first = true
    for item in value.elements:
      if not first:
        output.add(',')
      first = false
      output.appendJson(item)
    output.add(']')
  of JObject:
    output.add('{')
    var first = true
    template appendMember(key, item: untyped) =
      if not first:
        output.add(',')
      first = false
      output.appendQuoted(borrowBytes(key))
      output.add(':')
      output.appendJson(item)

    when defined(nimony):
      for key, item in value.members:
        appendMember(key, item)
    else:
      # Rendering holds the source alive and never calls user code.
      maps.visitBorrowedPairs(value.members, appendMember)
    output.add('}')

proc `$`*(value: JsonValue): string =
  ## Renders compact JSON. Object member order is unspecified.
  result = ""
  result.appendJson(value)

when not defined(nimony):
  proc getBiggestInt*(value: JsonValue, default: BiggestInt = 0): BiggestInt =
    if value.tag == JInt: value.integer else: default

  proc getInt*(value: JsonValue, default: int): int =
    if value.tag == JInt:
      int(value.integer)
    else:
      default

  proc getFloat*(value: JsonValue, default: float): float =
    if value.tag in {JFloat, JInt}: value.getFloat else: default

  proc getStr*(value: JsonValue, default: string): string =
    if value.tag == JString:
      $value.text
    else:
      default

  proc getBool*(value: JsonValue, default: bool): bool =
    if value.tag == JBool: value.boolean else: default

  proc getOrDefault*(node: JsonValue, key: string): JsonValue =
    ## Returns JSON null for an absent member. Use get to distinguish absence.
    node.get(key).get(default(JsonValue))

  proc contains*(node: JsonValue, key: string): bool =
    node.hasKey(key)

  proc contains*(node: JsonValue, val: JsonValue): bool =
    for item in node.items:
      if item == val:
        return true

  proc add*(node: var JsonValue, key: string, val: sink JsonValue) =
    node[key] = val

  proc delete*(node: var JsonValue, key: string) =
    requireKind(node.kind, JObject)
    if not node.hasKey(key):
      raiseKeyError(key)
    node.members.del(toImmStr(key))

  iterator keys*(node: JsonValue): string =
    for key, _ in node.pairs:
      yield $key

  iterator values*(node: JsonValue): JsonValue =
    for _, val in node.pairs:
      yield val

  proc copy*(node: JsonValue): JsonValue =
    ## Returns an independent snapshot in O(1).
    node

  proc pretty*(node: JsonValue, indent = 2): string =
    json.pretty(node.toJsonNode(), indent)

include ./private/jsonhooks
