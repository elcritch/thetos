# Included by thetos/jsonutils so conversions can build persistent nodes directly.
type
  JsonNode* = JsonValue ## Node type used in persistent hook signatures.
  JsonFieldCase* = enum
    jfcOriginal
    jfcSnake
    jfcKebab
    jfcCamel
    jfcPascal
    jfcUpperSnake

  JsonEnumInput* = enum
    jeiEither
    jeiInteger
    jeiString

  Joptions* = object
    fieldCase*: JsonFieldCase
    lenient*, nanAsNull*: bool
    enumInput*: JsonEnumInput
    allowExtraKeys*, allowMissingKeys*: bool

  EnumMode* = enum
    joptEnumOrd
    joptEnumSymbol
    joptEnumString
    joptEnumInt

  JsonNodeMode* = enum
    joptJsonNodeAsRef
    joptJsonNodeAsCopy
    joptJsonNodeAsObject

  ToJsonOptions* = object
    jsonNodeMode*: JsonNodeMode
    enumMode*: EnumMode
    fieldCase*: JsonFieldCase
    nanAsNull*: bool

func initToJsonOptions*(): ToJsonOptions =
  ToJsonOptions(enumMode: joptEnumOrd)

proc parseJson*(text: string): JsonNode {.canRaise.} =
  parseJsonValue(text)

proc newJNull*(): JsonNode =
  default(JsonNode)

proc newJBool*(value: bool): JsonNode =
  JsonNode(tag: JBool, boolean: value)

proc newJInt*(value: BiggestInt): JsonNode =
  JsonNode(tag: JInt, integer: value)

proc newJFloat*(value: float): JsonNode =
  JsonNode(tag: JFloat, real: value)

proc newJString*(value: string): JsonNode =
  JsonNode(tag: JString, text: toImmStr(value))

proc newJArray*(): JsonNode =
  initJsonArray()

proc newJObject*(): JsonNode =
  initJsonObject()

proc add*(node: var JsonNode, item: sink JsonNode) {.canRaise.} =
  requireKind(node.kind, JArray)
  node.elements.addSmall(item)

proc toJson*[T](value: T, opt = initToJsonOptions()): JsonValue {.canRaise.}
proc fromJson*[T](value: var T, node: JsonValue, opt = Joptions()) {.canRaise.}
proc jsonTo*[T](node: JsonValue, target: typedesc[T], opt = Joptions()): T {.canRaise.}

when defined(nimony):
  proc toJson*(value: nil cstring, opt = initToJsonOptions()): JsonValue =
    if value == nil:
      newJNull()
    else:
      newJString($value)

type
  JsonSequence[T] =
    TrieVec[T] | FlexVec[T] | FlexDeque[T] | local.TrieVec[T] | local.FlexVec[T] |
    local.FlexDeque[T]
  JsonSet[T] = TrieSet[T] | SortedSet[T] | local.TrieSet[T] | local.SortedSet[T]
  JsonQueue[T] = PriorityQueue[T] | local.PriorityQueue[T]
  JsonMap[K, V] =
    TrieMap[K, V] | local.TrieMap[K, V] | SortedMap[K, V] | local.SortedMap[K, V] |
    Table[K, V] | OrderedTable[K, V]
  JsonPairMap[K, V] =
    OrderedMap[K, V] | local.OrderedMap[K, V] | TrieMultiMap[K, V] |
    local.TrieMultiMap[K, V]
  JsonOrderedMap[K, V] = OrderedMap[K, V] | local.OrderedMap[K, V]
  JsonMultiMap[K, V] = TrieMultiMap[K, V] | local.TrieMultiMap[K, V]
  JsonStringKey = string | ImmStr | FlexStr | local.ImmStr | local.FlexStr

proc toJsonHook*[S: ImmStr | FlexStr | local.ImmStr | local.FlexStr](
    value: S
): JsonNode {.canRaise.} =
  when value is ImmStr:
    JsonNode(tag: JString, text: value)
  else:
    newJString($value)

proc fromJsonHook*[S: ImmStr | FlexStr | local.ImmStr | local.FlexStr](
    value: var S, node: JsonNode
) {.canRaise.} =
  let text = node.getImmStr
  when value is ImmStr:
    value = text
  elif value is FlexStr:
    value = toFlexStr(text)
  elif value is local.ImmStr:
    value = local.toImmStr($text)
  else:
    value = local.toFlexStr($text)

template encodeSequence(value, opt: untyped): JsonNode =
  var encoded = newJArray()
  for item in items(value):
    encoded.add(toJson(item, opt))
  encoded

proc toJsonHook*[T; C: JsonSequence[T] | JsonSet[T] | JsonQueue[T]](
    value: C, opt = initToJsonOptions()
): JsonNode {.canRaise.} =
  encodeSequence(value, opt)

proc fromJsonHook*[T; C: JsonSequence[T]](
    value: var C, node: JsonNode, opt = Joptions()
) {.canRaise.} =
  var decoded = default(C)
  for item in node.items:
    decoded.add(jsonTo(item, T, opt))
  value = decoded

proc fromJsonHook*[T; C: JsonQueue[T]](
    value: var C, node: JsonNode, opt = Joptions()
) {.canRaise.} =
  requireKind(node.kind, JArray)
  # An encoded queue is already in removal order. A prepended minimum
  # wins a tie, so reverse insertion preserves its order among equal priorities.
  var decoded = default(C)
  for i in countdown(node.len - 1, 0):
    decoded.push(jsonTo(node[i], T, opt))
  value = decoded

template decodeSet(value, node, element, opt: untyped) =
  var decoded = default(typeof(value))
  for item in node.items:
    decoded.incl(jsonTo(item, element, opt))
  value = decoded

proc fromJsonHook*[T; C: JsonSet[T]](
    value: var C, node: JsonNode, opt = Joptions()
) {.canRaise.} =
  decodeSet(value, node, T, opt)

when defined(nimony):
  proc toJsonHook*[T: Keyable](
      value: HashSet[T], opt = initToJsonOptions()
  ): JsonNode {.canRaise.} =
    encodeSequence(value, opt)

  proc fromJsonHook*[T: Keyable](
      value: var HashSet[T], node: JsonNode, opt = Joptions()
  ) {.canRaise.} =
    decodeSet(value, node, T, opt)

else:
  proc toJsonHook*[T; S: HashSet[T] | OrderedSet[T]](
      value: S, opt = initToJsonOptions()
  ): JsonNode =
    encodeSequence(value, opt)

  proc fromJsonHook*[T; S: HashSet[T] | OrderedSet[T]](
      value: var S, node: JsonNode, opt = Joptions()
  ) =
    decodeSet(value, node, T, opt)

proc toJsonHook*[K, V; C: JsonMap[K, V]](
    value: C, opt = initToJsonOptions()
): JsonNode {.canRaise.} =
  when K is JsonStringKey or K is cstring:
    result = newJObject()
    for key, item in pairs(value):
      result[$key] = toJson(item, opt)
  else:
    result = newJArray()
    for key, item in pairs(value):
      result.add(toJson((key, item), opt))

proc fromJsonHook*[K, V; C: JsonMap[K, V]](
    value: var C, node: JsonNode, opt = Joptions()
) {.canRaise.} =
  var decoded = default(typeof(value))
  when K is JsonStringKey or K is cstring:
    for key, item in node.pairs:
      decoded[jsonTo(JsonNode(tag: JString, text: key), K, opt)] = jsonTo(item, V, opt)
  else:
    for pair in node.items:
      let (key, item) = jsonTo(pair, (K, V), opt)
      decoded[key] = item
  value = decoded

proc toJsonHook*[K, V; C: JsonPairMap[K, V]](
    value: C, opt = initToJsonOptions()
): JsonNode {.canRaise.} =
  result = newJArray()
  for key, item in pairs(value):
    result.add(toJson((key, item), opt))

proc fromJsonHook*[K, V; C: JsonOrderedMap[K, V]](
    value: var C, node: JsonNode, opt = Joptions()
) {.canRaise.} =
  var decoded = default(typeof(value))
  for pair in node.items:
    let (key, item) = jsonTo(pair, (K, V), opt)
    decoded[key] = item
  value = decoded

proc fromJsonHook*[K, V; C: JsonMultiMap[K, V]](
    value: var C, node: JsonNode, opt = Joptions()
) {.canRaise.} =
  var decoded = default(C)
  for pair in node.items:
    let (key, item) = jsonTo(pair, (K, V), opt)
    decoded.add(key, item)
  value = decoded

proc toJsonHook*[T; C: TrieBag[T] | local.TrieBag[T]](
    value: C, opt = initToJsonOptions()
): JsonNode {.canRaise.} =
  result = newJArray()
  for item, count in pairs(value):
    result.add(toJson((item, count), opt))

proc fromJsonHook*[T; C: TrieBag[T] | local.TrieBag[T]](
    value: var C, node: JsonNode, opt = Joptions()
) {.canRaise.} =
  var decoded = default(typeof(value))
  for pair in node.items:
    let (item, count) = jsonTo(pair, (T, Positive), opt)
    if count > high(int) - decoded.len:
      invalidJson("TrieBag length exceeds high(int)")
    decoded.add(item, count)
  value = decoded

proc toJsonHook*[T](
    value: Option[T], opt = initToJsonOptions()
): JsonNode {.canRaise.} =
  if value.isSome:
    toJson(value.get, opt)
  else:
    newJNull()

proc fromJsonHook*[T](
    value: var Option[T], node: JsonNode, opt = Joptions()
) {.canRaise.} =
  value =
    if node.kind == JNull:
      none[T]()
    else:
      some(jsonTo(node, T, opt))

proc toJsonHook*[T; C: Box[T] | local.Box[T]](
    value: C, opt = initToJsonOptions()
): JsonNode {.canRaise.} =
  result = newJArray()
  if not value.isEmpty:
    result.add(toJson(value[], opt))

proc fromJsonHook*[T; C: Box[T] | local.Box[T]](
    value: var C, node: JsonNode, opt = Joptions()
) {.canRaise.} =
  requireKind(node.kind, JArray)
  case node.len
  of 0:
    value = default(typeof(value))
  of 1:
    let item = jsonTo(node[0], T, opt)
    when value is Box[T]:
      value = box(item)
    else:
      value = local.box(item)
  else:
    invalidJson("Expected zero or one boxed value")

proc lowerLetter(c: char): char =
  if c in {'A' .. 'Z'}:
    char(ord(c) + 32)
  else:
    c

proc upperLetter(c: char): char =
  if c in {'a' .. 'z'}:
    char(ord(c) - 32)
  else:
    c

proc foldedName(name: string): string =
  result = ""
  for c in name:
    if c != '_' and c != '-':
      result.add lowerLetter(c)

proc fieldName(name: string, style: JsonFieldCase): string =
  if style == jfcOriginal:
    return name
  result = ""
  var boundary = true
  for i in 0 ..< name.len:
    let c = name[i]
    if c == '_' or c == '-':
      boundary = true
      continue
    # Split HTTPServer at the S, keeping runs of capitals together.
    if not boundary and c in {'A' .. 'Z'}:
      boundary =
        name[i - 1] notin {'A' .. 'Z'} or
        (i + 1 < name.len and name[i + 1] in {'a' .. 'z'})
    if boundary and result.len > 0:
      if style in {jfcSnake, jfcUpperSnake}:
        result.add '_'
      elif style == jfcKebab:
        result.add '-'
    if style == jfcUpperSnake or
        (boundary and (style == jfcPascal or (style == jfcCamel and result.len > 0))):
      result.add upperLetter(c)
    else:
      result.add lowerLetter(c)
    boundary = false

proc lookupName(name: string, opt: Joptions): string =
  if opt.lenient:
    foldedName(name)
  else:
    fieldName(name, opt.fieldCase)

proc foldedObject(node: JsonValue): JsonValue {.canRaise.} =
  result = newJObject()
  for key, item in node.pairs:
    let folded = foldedName($key)
    if result.hasKey(folded):
      invalidJson("Ambiguous JSON field " & folded)
    result[folded] = item

when defined(nimony):
  proc fieldKey(name: string): ImmStr =
    toImmStr(name)

  template isJsonDistinct[T](t: typedesc[T]): bool {.plugin: "jsonreflection".}
  template isJsonObject[T](t: typedesc[T]): bool {.plugin: "jsonreflection".}
  template isJsonRef[T](t: typedesc[T]): bool {.plugin: "jsonreflection".}
  template isJsonNullableRef[T](t: typedesc[T]): bool {.plugin: "jsonreflection".}
  template isJsonTuple[T](t: typedesc[T]): bool {.plugin: "jsonreflection".}
  template isJsonSeq[T](t: typedesc[T]): bool {.plugin: "jsonreflection".}
  template isJsonRange[T](t: typedesc[T]): bool {.plugin: "jsonreflection".}
  template isJsonNil[T](t: typedesc[T]): bool =
    false

  template isNamedTuple[T](t: typedesc[T]): bool {.plugin: "jsonreflection".}
  template tupleLen[T](t: typedesc[T]): int {.plugin: "jsonreflection".}
  template enumCandidates[T](t: typedesc[T]): untyped {.plugin: "jsonreflection".}
  template hasDiscriminants[T](t: typedesc[T]): bool {.plugin: "jsonreflection".}
  template isDiscriminant[T](
    t: typedesc[T], name: static[string]
  ): bool {.plugin: "jsonreflection".}

  proc variantTag[T](
      node: JsonValue, key: string, previous: T, opt: Joptions
  ): T {.canRaise.} =
    let wireKey = lookupName(key, opt)
    if node.hasKey(wireKey):
      jsonTo(node[wireKey], T, opt)
    else:
      previous

  template initVariant[T](
    t: typedesc[T], previous: T, node: JsonValue, opt: Joptions, readTag: untyped
  ): T {.plugin: "jsonreflection".}

else:
  template isJsonDistinct(T: typedesc): bool =
    T is distinct

  template isJsonObject(T: typedesc): bool =
    T is object

  template isJsonRef(T: typedesc): bool =
    T is ref

  template isJsonTuple(T: typedesc): bool =
    T is tuple

  template isJsonSeq(T: typedesc): bool =
    T is seq

  template isJsonRange(T: typedesc): bool =
    false

  template isJsonNil(T: typedesc): bool =
    T is typeof(nil)

  proc fieldKey(name: static string): lent ImmStr =
    # A reflected field name is fixed at compile time and can share its bytes and hash.
    let key {.global.} = toImmStr(name)
    key

  proc directCases(record: NimNode): seq[NimNode] {.compileTime.} =
    case record.kind
    of nnkObjectTy:
      if record[1].kind == nnkOfInherit:
        result = directCases(record[1][0].getTypeImpl)
      result.add directCases(record[2])
    of nnkRecList:
      for child in record:
        result.add directCases(child)
    of nnkRecCase:
      result.add record
    else:
      discard

  macro discriminants(T: typedesc): untyped =
    var names: seq[string]
    proc collect(record: NimNode) =
      for variant in directCases(record):
        names.add variant[0][0].strVal
        for i in 1 ..< variant.len:
          collect(variant[i][^1])

    collect(T.getTypeInst[1].getTypeImpl)
    result = newLit(names)

  template readVariantTag(previous, oldTag, node, key, opt: untyped): untyped =
    block:
      var tag: typeof(oldTag)
      let wireKey = lookupName(key, opt)
      if node.hasKey(wireKey):
        tag = jsonTo(node[wireKey], typeof(oldTag), opt)
      elif opt.allowMissingKeys:
        # The previous branch may have no such discriminator.
        for name, oldField in fieldPairs(previous):
          when name == key:
            tag = oldField
      tag

  macro initVariant(T: typedesc, previous, node, opt: typed): untyped =
    # Select the active path before constructing the object. Assigning tags
    # after construction can switch branches and invalidate managed fields.
    proc construct(pending: seq[NimNode], ctor, previous, node, opt: NimNode): NimNode =
      if pending.len == 0:
        return ctor
      let variant = pending[0]
      let rest = pending[1 .. ^1]
      let field = variant[0][0]
      let key = newLit(field.strVal)
      let oldTag = newDotExpr(previous, field)
      let tag = newCall(bindSym"readVariantTag", previous, oldTag, node, key, opt)
      var nested = false
      for i in 1 ..< variant.len:
        if directCases(variant[i][^1]).len > 0:
          nested = true
      if not nested:
        ctor.add nnkExprColonExpr.newTree(field, tag)
        return construct(rest, ctor, previous, node, opt)

      let selected = genSym(nskLet, "selected")
      ctor.add nnkExprColonExpr.newTree(field, selected)
      let branches = nnkCaseStmt.newTree(selected)
      for i in 1 ..< variant.len:
        let branch = variant[i].copyNimTree
        branch[^1] = construct(
          directCases(branch[^1]) & rest, ctor.copyNimTree, previous, node, opt
        )
        branches.add branch
      result = nnkBlockStmt.newTree(
        newEmptyNode(), newStmtList(newLetStmt(selected, tag), branches)
      )

    result = construct(
      directCases(T.getTypeInst[1].getTypeImpl),
      nnkObjConstr.newTree(T),
      previous,
      node,
      opt,
    )

  template hasDiscriminants(T: typedesc): bool =
    discriminants(T).len > 0

  template isDiscriminant(T: typedesc, name: static[string]): bool =
    name in discriminants(T)

proc jsonTo*[T](
    node: JsonValue, target: typedesc[T], opt = Joptions()
): T {.canRaise.} =
  ## Decodes a JSON value, consulting hooks for each nested type.
  when defined(nimony):
    when isJsonRef(T) and not isJsonNullableRef(T):
      new(result)
    else:
      result = default(T)
  fromJson(result, node, opt)

proc readFieldsImpl[T](
    dest: var T, node: JsonValue, opt: Joptions, original: static bool
) {.canRaise.} =
  var matched = 0
  when defined(nimony):
    let fieldCount = node.len
  else:
    # Hold the snapshot across hooks, which may reassign the source.
    let members = `=dup`(node.members)
    let fieldCount = members.len
  for name, field in fieldPairs(dest):
    when defined(nimony):
      let member = node.get(lookupName(name, opt))
      let present = member.isSome
    else:
      let member =
        when original:
          maps.findField(members, name, maps.fieldHash(name))
        else:
          maps.findValue(members, lookupName(name, opt))
      let present = member != nil
    if present:
      inc matched
      when not isDiscriminant(T, name):
        when defined(nimony):
          fromJson(field, member.get, opt)
        else:
          fromJson(field, member[], opt)
    elif not opt.allowMissingKeys:
      invalidJson("Missing JSON field " & lookupName(name, opt))
  if not opt.allowExtraKeys and matched != fieldCount:
    invalidJson("Unexpected JSON field")

template readFields(dest, node, opt: untyped) =
  # Select the lookup strategy once per object. Keep runtime name conversion
  # out of the fieldPairs expansion for the original, exact field names.
  when defined(nimony):
    readFieldsImpl(dest, node, opt, false)
  else:
    if opt.fieldCase == jfcOriginal and not opt.lenient:
      readFieldsImpl(dest, node, opt, true)
    else:
      readFieldsImpl(dest, node, opt, false)

proc readObject[T](value: var T, node: JsonValue, opt: Joptions) {.canRaise.} =
  when not hasDiscriminants(T):
    readFields(value, node, opt)
  else:
    when defined(nimony):
      var decoded = initVariant(T, value, node, opt, variantTag)
    else:
      var decoded = initVariant(T, value, node, opt)
    if opt.allowMissingKeys:
      for name, field in fieldPairs(decoded):
        when not isDiscriminant(T, name):
          for oldName, oldField in fieldPairs(value):
            when name == oldName:
              field = oldField
    readFields(decoded, node, opt)
    value = decoded

proc toJson*[T](value: T, opt = initToJsonOptions()): JsonValue {.canRaise.} =
  ## Prefers an options-aware hook, followed by a single-argument hook.
  mixin toJsonHook
  when T is JsonValue:
    if opt.jsonNodeMode == joptJsonNodeAsObject:
      invalidJson("Persistent node internals cannot be serialized as fields")
    result = value
  elif compiles(toJsonHook(value, opt)):
    result = toJsonHook(value, opt)
  elif compiles(toJsonHook(value)):
    result = toJsonHook(value)
  elif T is json.JsonNode:
    result = toJson(toJsonValue(value), opt)
  elif isJsonDistinct(T):
    when defined(nimony):
      result = toJson(distinctBase(T)(value), opt)
    else:
      result = toJson(value.distinctBase, opt)
  elif T is bool:
    result = newJBool(value)
  elif T is enum:
    case opt.enumMode
    of joptEnumInt:
      result = newJInt(ord(value))
    of joptEnumOrd:
      when defined(nimony) or T is Ordinal or defined(nimPreviewJsonutilsHoleyEnum):
        result = newJInt(ord(value))
      else:
        result = newJString($value)
    of joptEnumSymbol:
      when defined(nimony):
        for (name, candidate) in enumCandidates(T):
          if value == candidate:
            return newJString(name)
        invalidJson("Invalid " & $T & " value")
      elif T is OrdinalEnum:
        result = newJString(symbolName(value))
      else:
        result = newJString($value)
    of joptEnumString:
      result = newJString($value)
  elif T is SomeUnsignedInt:
    if uint64(value) <= uint64(high(BiggestInt)):
      result = newJInt(BiggestInt(value))
    else:
      result = JsonNode(tag: JString, text: toImmStr($value), rawNumber: true)
  elif T is SomeInteger or T is char or isJsonRange(T):
    result = newJInt(BiggestInt(value))
  elif T is SomeFloat:
    if value != value:
      result =
        if opt.nanAsNull:
          newJNull()
        else:
          newJString("nan")
    elif value == T(Inf):
      result = newJString("inf")
    elif value == T(-Inf):
      result = newJString("-inf")
    else:
      result = newJFloat(value)
  elif T is string:
    result = newJString(value)
  elif isJsonNil(T):
    result = newJNull()
  elif T is cstring:
    result = newJNull()
    if value != nil:
      result = newJString($value)
  elif not defined(nimony) and T is pointer:
    result = newJInt(cast[int](value))
  elif isJsonRef(T):
    result = newJNull()
    when defined(nimony):
      if value != nil:
        result = toJson(value[], opt)
    else:
      if not system.`==`(value, nil):
        result = toJson(value[], opt)
  elif isJsonSeq(T) or T is array or T is set:
    result = newJArray()
    for item in value:
      result.add(toJson(item, opt))
  elif isJsonObject(T) or (isJsonTuple(T) and isNamedTuple(T)):
    if opt.fieldCase != jfcOriginal:
      result = newJObject()
      for name, field in fieldPairs(value):
        let key = fieldName(name, opt.fieldCase)
        if result.hasKey(key):
          invalidJson("Ambiguous JSON field " & key)
        result[key] = toJson(field, opt)
      return
    when defined(nimony) or hasDiscriminants(T):
      result = newJObject()
      for name, field in fieldPairs(value):
        result[fieldKey(name)] = toJson(field, opt)
    else:
      # Fixed field names determine the root bitmaps once per type. The
      # fieldPairs expansion uses only names here, never the input values.
      proc makeLayout(): maps.RootLayout {.nimcall.} =
        for name, field in fieldPairs(value):
          maps.includeKey(result, name)

      let layout {.global.} = makeLayout()
      result = newJObject()
      maps.initFields(result.members, layout)
      for name, field in fieldPairs(value):
        maps.addField(
          result.members, maps.fieldHash(name), fieldKey(name), toJson(field, opt)
        )
  elif isJsonTuple(T):
    result = newJArray()
    for field in fields(value):
      result.add(toJson(field, opt))
  else:
    {.error: "Provide a persistent toJsonHook for this type".}

proc fromJson*[T](value: var T, node: JsonValue, opt = Joptions()) {.canRaise.} =
  ## Decodes directly from persistent storage. Missing fields can retain their values.
  mixin fromJsonHook
  when T is JsonValue:
    value = node
  elif compiles(fromJsonHook(value, node, opt)):
    fromJsonHook(value, node, opt)
  elif compiles(fromJsonHook(value, node)):
    fromJsonHook(value, node)
  elif T is json.JsonNode:
    value = toJsonNode(node)
  elif isJsonDistinct(T):
    when defined(nimony):
      var decoded = distinctBase(T)(value)
      fromJson(decoded, node, opt)
      value = T(decoded)
    else:
      fromJson(value.distinctBase, node, opt)
  elif T is bool:
    value = node.getBool
  elif T is enum:
    if node.isRawNumber or (opt.enumInput == jeiInteger and node.kind != JInt) or
        (opt.enumInput == jeiString and node.kind != JString):
      invalidJson("Wrong JSON representation for " & $T)
    var found = false
    var matched = low(T)
    let folded =
      if opt.lenient and node.kind == JString:
        foldedName($node.text)
      else:
        ""
    template tryEnum(candidate, symbol: untyped) =
      if node.kind == JInt and node.getInt == ord(candidate):
        value = candidate
        return
      if node.kind == JString:
        if opt.lenient:
          if folded == foldedName($candidate) or folded == foldedName(symbol):
            if found:
              invalidJson("Ambiguous " & $T & " value")
            found = true
            matched = candidate
        elif node.getImmStr == $candidate or node.getImmStr == symbol:
          value = candidate
          return

    when defined(nimony):
      for (name, candidate) in enumCandidates(T):
        tryEnum(candidate, name)
    else:
      template candidates(): untyped =
        when T is HoleyEnum:
          enumutils.items(T)
        else:
          system.items(T)

      # Use an explicit call to preserve iterator resolution on Nim 2.4.
      for candidate in candidates():
        tryEnum(candidate, symbolName(candidate))
    if found:
      value = matched
      return
    invalidJson("Invalid " & $T & " value")
  elif T is SomeUnsignedInt:
    var n = 0'u64
    if node.isRawNumber:
      when defined(nimony):
        if parseBiggestUInt(borrowBytes(node.text), n) != node.text.len:
          invalidJson("Invalid unsigned integer")
      else:
        n = parseBiggestUInt($node.text)
    else:
      let signed = node.getInt
      if signed < 0:
        invalidJson("Negative unsigned integer")
      n = uint64(signed)
    if n < uint64(low(T)) or n > uint64(high(T)):
      invalidJson("Integer out of range")
    value = T(n)
  elif T is SomeInteger or T is char or isJsonRange(T):
    let n = node.getInt
    if n < BiggestInt(low(T)) or n > BiggestInt(high(T)):
      invalidJson("Integer out of range")
    value = T(n)
  elif T is SomeFloat:
    if node.kind == JNull and opt.nanAsNull:
      value = T(NaN)
    elif node.kind == JString:
      case $node.text
      of "nan":
        value = T(NaN)
      of "inf":
        value = T(Inf)
      of "-inf":
        value = T(-Inf)
      else:
        invalidJson("Invalid floating point value")
    else:
      value = T(node.getFloat)
  elif T is string:
    value = node.getStr
  elif not defined(nimony) and T is cstring:
    # Borrow directly from the source snapshot, never a temporary Nim string.
    if node.kind == JNull:
      value = nil
    else:
      requireKind(node.kind, JString)
      value = node.text.toCString
  elif not defined(nimony) and T is pointer:
    value = cast[pointer](jsonTo(node, int, opt))
  elif isJsonRef(T):
    if node.kind == JNull:
      when defined(nimony):
        when isJsonNullableRef(T):
          value = nil
        else:
          invalidJson("Expected a non-null reference")
      else:
        value = nil
    else:
      when defined(nimony):
        type Value = typeof(value[])
        var decoded: ref Value
      else:
        var decoded: T
      new(decoded)
      fromJson(decoded[], node, opt)
      value = decoded
  elif isJsonSeq(T):
    requireKind(node.kind, JArray)
    when not defined(nimony):
      if opt.allowMissingKeys and value.len > 0:
        # Match std/jsonutils when patching existing sequence elements.
        value.setLen(node.len)
        var i = 0
        for item in node.items:
          fromJson(value[i], item, opt)
          inc i
        return
    var decoded = newSeqOfCap[typeof(value[0])](node.len)
    for item in node.items:
      decoded.add(jsonTo(item, typeof(value[0]), opt))
    value = decoded
  elif T is set:
    var decoded = value
    for item in node.items:
      when defined(nimony):
        type Element = typeof(items(value))
        decoded.incl(jsonTo(item, Element, opt))
      else:
        decoded.incl(jsonTo(item, elementType(value), opt))
    value = decoded
  elif T is array:
    requireKind(node.kind, JArray)
    if value.len != node.len:
      invalidJson("Wrong array length")
    var index = 0
    for field in value.mitems:
      fromJson(field, node[index], opt)
      inc index
  elif isJsonObject(T) or (isJsonTuple(T) and isNamedTuple(T)):
    requireKind(node.kind, JObject)
    if opt.lenient:
      readObject(value, foldedObject(node), opt)
    else:
      readObject(value, node, opt)
  elif isJsonTuple(T):
    requireKind(node.kind, JArray)
    if node.len != tupleLen(T):
      invalidJson("Wrong tuple length")
    var i = 0
    for field in fields(value):
      fromJson(field, node[i], opt)
      inc i
  else:
    {.error: "Provide a persistent fromJsonHook for this type".}

proc `%`*[T](value: T): JsonNode {.canRaise.} =
  toJson(value)

when defined(nimony):
  proc `%`*(value: nil cstring): JsonNode =
    toJson(value)

else:
  proc `%`*(value: typeof(nil)): JsonNode =
    newJNull()

when defined(nimony):
  template jsonLiteral(
    value, arrayValue, objectValue, emptyObject, nullValue, scalar: untyped
  ): untyped {.plugin: "jsonreflection".}

  template `%*`*(value: untyped): untyped =
    ## Builds persistent JSON from nested object and array literals.
    jsonLiteral(value, initJsonArray, initJsonObject, newJObject, newJNull, toJson)

else:
  macro `%*`*(value: untyped): untyped =
    ## Builds persistent JSON from nested object and array literals.
    proc literal(expr: NimNode): NimNode =
      case expr.kind
      of nnkTableConstr:
        let fields = newNimNode(nnkBracket)
        for pair in expr:
          fields.add(nnkTupleConstr.newTree([pair[0], literal(pair[1])]))
        result = newCall(bindSym("initJsonObject"), [fields])
      of nnkCurly:
        expr.expectLen(0)
        result = newCall(bindSym("newJObject"))
      of nnkBracket:
        let elements = newNimNode(nnkBracket)
        for item in expr:
          elements.add(literal(item))
        result = newCall(bindSym("initJsonArray"), [elements])
      of nnkNilLit:
        result = newCall(bindSym("newJNull"))
      of nnkPar:
        if expr.len == 1:
          result = literal(expr[0])
        else:
          result = newCall(bindSym("%"), [expr])
      else:
        result = newCall(bindSym("%"), [expr])

    result = literal(value)

proc toJsonHook*(
    value: StringTableRef, opt = initToJsonOptions()
): JsonNode {.canRaise.} =
  if value == nil:
    return newJNull()
  var entries = newJObject()
  for key, item in value:
    entries[key] = newJString(item)
  result = initJsonObject([("mode", newJString($value.mode)), ("table", entries)])

proc fromJsonHook*(
    value: var StringTableRef, node: JsonNode, opt = Joptions()
) {.canRaise.} =
  if node.kind == JNull:
    when defined(nimony):
      invalidJson("StringTableRef cannot hold null")
    else:
      value = nil
      return
  var decoded = newStringTable(jsonTo(node["mode"], StringTableMode, opt))
  for key, item in node["table"].pairs:
    decoded[$key] = item.getStr
  value = decoded
