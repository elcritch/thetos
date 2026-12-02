## Compile-time type information for the Nimony JSON conversions.

import plugins

type LiteralConstructors = object
  arrayValue, objectValue, emptyObject, nullValue, scalar: NifCursor

proc emitLiteral(output: var NifBuilder, expr: NifCursor, ctor: LiteralConstructors) =
  let info = expr.info
  let tag = if expr.kind == TagLit: expr.tagText else: ""
  if tag == "par" and firstChild(expr).hasMore:
    var child = firstChild(expr)
    let item = child
    skip child
    if not child.hasMore:
      emitLiteral(output, item, ctor)
      return
  output.openTree("call", info)
  case tag
  of "bracket":
    output.addSubtree(ctor.arrayValue)
    if firstChild(expr).hasMore:
      output.openTree("bracket", info)
      for child in expr.children:
        emitLiteral(output, child, ctor)
      output.closeTree()
  of "tabconstr":
    output.addSubtree(ctor.objectValue)
    output.openTree("bracket", info)
    for pair in expr.children:
      var field = firstChild(pair)
      output.openTree("tup", pair.info)
      takeTree(output, field)
      emitLiteral(output, field, ctor)
      output.closeTree()
    output.closeTree()
  of "curly":
    if firstChild(expr).hasMore:
      output.addSubtree(ctor.scalar)
      output.addSubtree(expr)
    else:
      output.addSubtree(ctor.emptyObject)
  of "nil":
    output.addSubtree(ctor.nullValue)
  else:
    output.addSubtree(ctor.scalar)
    output.addSubtree(expr)
  output.closeTree()

proc jsonLiteral(args: NifCursor): NifBuilder =
  var remaining = args
  skip remaining
  let arrayValue = remaining
  skip remaining
  let objectValue = remaining
  skip remaining
  let emptyObject = remaining
  skip remaining
  let nullValue = remaining
  skip remaining
  let ctor = LiteralConstructors(
    arrayValue: arrayValue,
    objectValue: objectValue,
    emptyObject: emptyObject,
    nullValue: nullValue,
    scalar: remaining,
  )
  result = createTree()
  emitLiteral(result, args, ctor)

proc inspectType(
    typ, definitions: NifCursor, missing: var seq[SymId], deferred: var bool
): NifCursor =
  result = typ
  while result.kind == Symbol:
    let declaration = findDecl(definitions, result.symId)
    if not declaration.hasMore:
      missing.add(result.symId)
      break
    if isTypevarDecl(declaration):
      deferred = true
      break
    result = asTypeDecl(declaration).body

proc collectTags(
    typ, definitions: NifCursor,
    missing: var seq[SymId],
    deferred: var bool,
    tags: var seq[SymId],
) =
  let shape = inspectType(typ, definitions, missing, deferred)
  if shape.typeKind == ObjectT:
    for field in shape.children:
      if field.stmtKind == CaseS:
        tags.add(asLocal(firstChild(field)).name.symId)
    let parent = asObjectDecl(shape).parentType
    if parent.kind != DotToken:
      collectTags(parent, definitions, missing, deferred, tags)

proc reflect(input, definitions: NifCursor): NifBuilder =
  let name = pluginName(input)
  var args = callArgs(input)
  if name == "jsonLiteral":
    return jsonLiteral(args)
  let typ =
    if args.typeKind == TypedescT:
      firstChild(args)
    else:
      args
  var missing: seq[SymId] = @[]
  var deferred = false
  let shape = inspectType(typ, definitions, missing, deferred)
  var tags: seq[SymId] = @[]
  if missing.len == 0 and not deferred and
      name in ["hasDiscriminants", "isDiscriminant", "initVariant"]:
    collectTags(typ, definitions, missing, deferred, tags)
  if missing.len > 0:
    return needTypes(missing)
  if deferred:
    return deferExpansion()

  result = createTree()
  case name
  of "isJsonDistinct":
    result.addIdent(if shape.typeKind == DistinctT: "true" else: "false")
  of "isJsonObject":
    result.addIdent(if shape.typeKind == ObjectT: "true" else: "false")
  of "isJsonRef":
    result.addIdent(if shape.typeKind == RefT: "true" else: "false")
  of "isJsonNullableRef":
    var nullable = false
    if shape.typeKind == RefT:
      var part = firstChild(shape)
      skip part
      nullable = part.hasMore and part.otherKind == NilU
    result.addIdent(if nullable: "true" else: "false")
  of "isJsonTuple":
    result.addIdent(if shape.typeKind == TupleT: "true" else: "false")
  of "isJsonSeq":
    var isSeq = false
    if typ.kind == Symbol:
      let declaration = findTypeDecl(definitions, typ.symId)
      if declaration.hasMore:
        let parameters = asTypeDecl(declaration).typevars
        if parameters.typeKind == AtT:
          let generic = firstChild(parameters)
          isSeq = generic.kind == Symbol and symBasename(generic.symId) == "seq"
    result.addIdent(if isSeq: "true" else: "false")
  of "isJsonRange":
    result.addIdent(if shape.typeKind == RangetypeT: "true" else: "false")
  of "isNamedTuple":
    let named =
      shape.typeKind == TupleT and firstChild(shape).hasMore and
      firstChild(shape).otherKind == KvU
    result.addIdent(if named: "true" else: "false")
  of "tupleLen":
    var len = 0
    if shape.typeKind == TupleT:
      for field in shape.children:
        inc len
    result.addIntLit(len)
  of "enumCandidates":
    result.openTree("bracket", input.info)
    for field in shape.children:
      if field.otherKind == EfldU:
        let symbol = asLocal(field).name.symId
        result.openTree("tup", field.info)
        result.addStrLit(symBasename(symbol))
        result.addSymUse(symbol, field.info)
        result.closeTree()
    result.closeTree()
  of "hasDiscriminants":
    result.addIdent(if tags.len > 0: "true" else: "false")
  of "isDiscriminant":
    skip args
    let fieldName = args.stringValue
    var found = false
    for symbol in tags:
      if symBasename(symbol) == fieldName:
        found = true
        break
    result.addIdent(if found: "true" else: "false")
  of "initVariant":
    skip args
    let previous = args
    skip args
    let node = args
    skip args
    let opt = args
    skip args
    let readTag = args
    result.openTree("oconstr", input.info)
    result.addSubtree(typ)
    for symbol in tags:
      let key = symBasename(symbol)
      result.openTree("kv", input.info)
      result.addIdent(key)
      result.openTree("call", input.info)
      result.addSubtree(readTag)
      result.addSubtree(node)
      result.addStrLit(key)
      result.openTree("dot", input.info)
      result.addSubtree(previous)
      result.addIdent(key)
      result.closeTree()
      result.addSubtree(opt)
      result.closeTree()
      result.closeTree()
    result.closeTree()
  else:
    result = errorTree("Unknown JSON type query", input)

saveTree reflect(loadPluginInput(), loadTypeDefinitions())
