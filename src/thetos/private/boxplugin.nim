## Compile-time Box field updates and accessors for Nimony.

import plugins
import std/strutils

type
  Guard = object
    selector: string
    owner: string
    labels: seq[NifCursor]
    otherwise: bool

  Field = object
    decl: Local
    guards: seq[Guard]
    discriminator: bool

proc fieldName(field: Local): string =
  symBasename(field.name.symId)

proc collectFields(
    t: NifCursor, owner: string, guards: seq[Guard], fields: var seq[Field]
) =
  if t.otherKind in {FldU, GfldU}:
    fields.add Field(decl: asLocal(t), guards: guards)
  elif t.typeKind == ObjectT or t.stmtKind == StmtsS:
    for child in t.children:
      collectFields(child, owner, guards, fields)
  elif t.stmtKind == CaseS:
    var branch = firstChild(t)
    let discriminator = asLocal(branch)
    fields.add Field(decl: discriminator, guards: guards, discriminator: true)
    let selector = fieldName(discriminator)
    skip branch
    var prior: seq[NifCursor] = @[]
    while branch.hasMore:
      var body = firstChild(branch)
      if branch.otherKind == OfU:
        let labels = body
        skip body
        let guard = Guard(selector: selector, owner: owner, labels: @[labels])
        collectFields(body, owner, guards & guard, fields)
        prior.add labels
      else:
        let guard =
          Guard(selector: selector, owner: owner, labels: prior, otherwise: true)
        collectFields(body, owner, guards & guard, fields)
      skip branch

proc collectObject(
    t, defs: NifCursor,
    fields: var seq[Field],
    missing: var seq[SymId],
    requirePlain: bool,
): bool =
  let notice = findTypeDecl(defs, t.symId)
  if not notice.hasMore:
    missing.add t.symId
    return true
  let typ = asTypeDecl(notice)
  if requirePlain and typ.typevars.kind != DotToken:
    return false
  if typ.body.typeKind != ObjectT:
    let target =
      if not requirePlain and typ.body.typeKind in {RefT, PtrT}:
        firstChild(typ.body)
      else:
        typ.body
    return
      target.kind == Symbol and
      collectObject(target, defs, fields, missing, requirePlain)
  let parent = asObjectDecl(typ.body).parentType
  if parent.kind == Symbol and not collectObject(parent, defs, fields, missing, false):
    return false
  let head =
    if typ.typevars.typeKind == AtT:
      firstChild(typ.typevars).symText
    else:
      typ.name.symText
  let owner = head[head.rfind('.') + 1 ..< head.len]
  collectFields(typ.body, owner, @[], fields)
  true

proc addPanic(o: var NifBuilder, message: string, info: LineInfo) =
  o.withTree CallX, info:
    o.bindSym("panic")
    o.addStrLit(message)

proc addSelection(
    o: var NifBuilder, receiver: NifBuilder, name: string, info: LineInfo
) =
  o.withTree DotX, info:
    o.addTree(receiver)
    o.addIdent(name)

proc addGuarded(
    o: var NifBuilder,
    field: Field,
    receiver, action: NifBuilder,
    index: int,
    info: LineInfo,
) =
  if index == field.guards.len:
    o.addTree(action)
  else:
    let guard = field.guards[index]
    o.withTree CaseS, info:
      o.withTree DotX, info:
        o.addTree(receiver)
        o.addIdent(guard.selector)
        o.addIntLit(0)
        # A visible branch field may have a private discriminator. Authorize
        # only this internal guard using the declaration's module.
        o.addStrLit(guard.owner)
      for labels in guard.labels:
        o.withTree OfU, info:
          o.addSubtree(labels)
          o.withTree StmtsS, info:
            if guard.otherwise:
              o.addPanic("inactive Box field", info)
            else:
              o.addGuarded(field, receiver, action, index + 1, info)
      o.withTree ElseU, info:
        o.withTree StmtsS, info:
          if guard.otherwise:
            o.addGuarded(field, receiver, action, index + 1, info)
          else:
            o.addPanic("inactive Box field", info)

proc findField(fields: seq[Field], name: string): Field =
  for field in fields:
    if fieldName(field.decl) == name:
      return field
  for field in fields:
    let canonical = fieldName(field.decl)
    if canonical[0] == name[0] and cmpIgnoreStyle(canonical, name) == 0:
      return field
  default(Field)

proc copyFields(root, defs: NifCursor): NifBuilder =
  var arg = callArgs(root)
  let box = arg
  skip arg
  var payload =
    if arg.typeKind == TypedescT:
      firstChild(arg)
    else:
      arg
  if payload.typeKind in {RefT, PtrT}:
    payload = firstChild(payload)
  skip arg
  let updates = arg
  skip arg
  let wrap = arg
  skip arg
  let unwrap = arg

  if updates.kind != TagLit or updates.tagText != "tup":
    return errorTree("copyWith expects a named tuple of field updates", updates)
  for update in updates.children:
    if update.exprKind != KvX:
      return errorTree("copyWith expects a named tuple of field updates", update)

  var fields: seq[Field] = @[]
  var missing: seq[SymId] = @[]
  if payload.kind == Symbol:
    let decl = findDecl(defs, payload.symId)
    if isTypevarDecl(decl):
      return deferExpansion()
    discard collectObject(payload, defs, fields, missing, false)
  if missing.len > 0:
    return needTypes(missing)

  result = createTree()
  let value = genSym()
  var receiver = createTree()
  receiver.addSymUse(value, root.info)
  result.withTree BlockS, root.info:
    result.addEmptyNode()
    result.withTree StmtsS, root.info:
      result.withTree VarS, root.info:
        result.addSymDef(value, root.info)
        result.addEmptyNode3()
        result.withTree CallX, root.info:
          result.addSubtree(unwrap)
          result.addSubtree(box)
      for update in updates.children:
        var replacement = firstChild(update)
        let key = replacement
        let ident =
          if key.exprKind == QuotedX:
            firstChild(key)
          else:
            key
        if ident.kind != Ident:
          return errorTree("copyWith expects a field name", key)
        let name = ident.identText
        skip replacement
        let field = findField(fields, name)
        let info = update.info
        var action = createTree()
        if field.discriminator:
          let next = genSym()
          action.withTree StmtsS, info:
            action.withTree LetS, info:
              action.addSymDef(next, info)
              action.addEmptyNode2()
              action.addSubtree(field.decl.typ)
              action.addSubtree(replacement)
            action.withTree IfS, info:
              action.withTree ElifU, info:
                action.withTree InfixX, info:
                  action.addIdent("!=")
                  action.addSelection(receiver, name, info)
                  action.addSymUse(next, info)
                action.withTree StmtsS, info:
                  action.addPanic(
                    "cannot change the discriminator of a boxed object", info
                  )
        else:
          action.withTree AsgnS, info:
            action.addSelection(receiver, name, info)
            action.addSubtree(replacement)
        result.addGuarded(field, receiver, action, 0, info)
      result.withTree CallX, root.info:
        result.addSubtree(wrap)
        result.addSymUse(value, root.info)

proc addGetter(o: var NifBuilder, field: Field, payload, boxed, read: NifCursor) =
  let info = payload.info
  let name = fieldName(field.decl)
  let box = genSym()
  var receiver = createTree()
  receiver.withTree CallX, info:
    receiver.addSubtree(read)
    receiver.addSymUse(box, info)
  var action = createTree()
  action.withTree RetS, info:
    action.addSelection(receiver, name, info)
  o.withTree WhenS, info:
    o.withTree ElifU, info:
      o.withTree CallX, info:
        o.addIdent("compiles")
        o.withTree DotX, info:
          o.withTree CallX, info:
            o.bindSym("default", brOpen)
            o.addSubtree(payload)
          o.addIdent(name)
      o.withTree StmtsS, info:
        o.withTree ProcS, info:
          o.addIdent(name)
          o.addSubtree(field.decl.exported)
          o.addEmptyNode2()
          o.withTree ParamsU, info:
            o.withTree ParamU, info:
              o.addSymDef(box, info)
              o.addEmptyNode2()
              o.addSubtree(boxed)
              o.addEmptyNode()
          if field.discriminator or field.guards.len > 0:
            o.addSubtree(field.decl.typ)
          else:
            o.withTree CmdX, info:
              o.addIdent("lent")
              o.addSubtree(field.decl.typ)
          o.withTree PragmasU, info:
            o.addIdent("inline")
            o.addIdent("raises")
          o.addEmptyNode()
          o.withTree StmtsS, info:
            o.addGuarded(field, receiver, action, 0, info)

proc accessors(root, defs: NifCursor): NifBuilder =
  var arg = callArgs(root)
  let payload =
    if arg.typeKind == TypedescT:
      firstChild(arg)
    else:
      arg
  skip arg
  let boxed =
    if arg.typeKind == TypedescT:
      firstChild(arg)
    else:
      arg
  skip arg
  let read = arg
  var fields: seq[Field] = @[]
  var missing: seq[SymId] = @[]
  if payload.kind != Symbol or not collectObject(payload, defs, fields, missing, true):
    return errorTree("boxAccessors needs a non-generic object type", payload)
  if missing.len > 0:
    return needTypes(missing)
  result = createTree()
  result.withTree StmtsS, root.info:
    for field in fields:
      result.addGetter(field, payload, boxed, read)

let root = loadPluginInput()
let defs = loadTypeDefinitions()
if pluginName(root) == "expandBoxCopy":
  saveTree copyFields(root, defs)
else:
  saveTree accessors(root, defs)
