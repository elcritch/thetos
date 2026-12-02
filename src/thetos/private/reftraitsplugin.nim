## Type reflection for the Nimony Atom payload checks.

import plugins

type Scan = object
  defs: NifCursor
  shared, local, sequence: NifCursor
  missing, seen: seq[SymId]
  deferred: bool
  refs, locals: bool

proc definition(scan: var Scan, sym: SymId): NifCursor =
  result = findDecl(scan.defs, sym)
  if not result.hasMore and sym notin scan.missing:
    scan.missing.add sym

proc unwrap(t: NifCursor): NifCursor =
  if t.typeKind == TypedescT:
    firstChild(t)
  else:
    t

proc fieldType(t: NifCursor): NifCursor =
  if t.exprKind == KvX:
    result = firstChild(t)
    skip result
  else:
    result = t

proc head(t: TypeDecl): SymId =
  if t.typevars.typeKind == AtT:
    firstChild(t.typevars).symId
  else:
    t.name.symId

proc matches(scan: var Scan, sym: SymId, sample: NifCursor): bool =
  let t = unwrap(sample)
  if t.kind != Symbol:
    return false
  if sym == t.symId:
    return true
  if symBasename(sym) == symBasename(t.symId):
    let decl = scan.definition(t.symId)
    return decl.hasMore and sym == head(asTypeDecl(decl))
  false

proc matchesContainer(scan: var Scan, sym: SymId, samples: NifCursor): bool =
  let t = unwrap(samples)
  let decl = scan.definition(t.symId)
  if decl.hasMore:
    for field in asTypeDecl(decl).body.children:
      if scan.matches(sym, fieldType(field)):
        return true
  false

proc visit(scan: var Scan, t: NifCursor) =
  if t.kind == Symbol:
    if t.symId in scan.seen:
      return
    scan.seen.add t.symId
    let decl = scan.definition(t.symId)
    if not decl.hasMore:
      return
    if isTypevarDecl(decl):
      scan.deferred = true
      return

    let typ = asTypeDecl(decl)
    let sym = head(typ)
    let local = scan.local
    let sequence = scan.sequence
    let shared = scan.shared
    let isLocal = scan.matchesContainer(sym, local)
    if isLocal:
      scan.locals = true
    if isLocal or scan.matches(sym, sequence) or scan.matchesContainer(sym, shared):
      # These owners hide element types behind raw storage. Only follow
      # type arguments for known owners; ordinary generics may have phantom
      # parameters that aren't stored in the value.
      if typ.typevars.typeKind == AtT:
        var arg = firstChild(typ.typevars)
        skip arg
        while arg.hasMore:
          scan.visit(arg)
          skip arg
    else:
      scan.visit(typ.body)
  elif t.kind == TagLit:
    case t.typeKind
    of RefT:
      scan.refs = true
      scan.visit(firstChild(t))
    of ArrayT, UarrayT, DistinctT, TypedescT:
      scan.visit(firstChild(t))
    of ItertypeT:
      scan.refs = true
    of ProctypeT:
      for child in t.children:
        if child.kind == TagLit and child.tagText == "pragmas":
          for pragma in child.children:
            if pragma.pragmaKind == ClosureP:
              scan.refs = true
    of TupleT:
      for field in t.children:
        scan.visit(fieldType(field))
    of ObjectT:
      for child in t.children:
        scan.visit(child)
    else:
      if t.otherKind in {FldU, GfldU}:
        scan.visit(asLocal(t).typ)
      elif t.stmtKind in {StmtsS, CaseS} or t.otherKind in {OfU, ElseU}:
        for child in t.children:
          scan.visit(child)

proc expand(root, defs: NifCursor): NifBuilder =
  var arg = callArgs(root)
  let payload = unwrap(arg)
  skip arg
  let shared = arg
  skip arg
  let local = arg
  skip arg
  var scan = Scan(defs: defs, shared: shared, local: local, sequence: arg)
  scan.visit(payload)
  if scan.missing.len > 0:
    return needTypes(scan.missing)
  if scan.deferred:
    return deferExpansion()
  let found = if pluginName(root) == "localPayload": scan.locals else: scan.refs
  result = createTree()
  result.openTree(if found: "true" else: "false", root.info)
  result.closeTree()

saveTree expand(loadPluginInput(), loadTypeDefinitions())
