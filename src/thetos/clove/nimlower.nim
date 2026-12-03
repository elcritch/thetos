## Lower a subset of Nim syntax to Clove forms.
##
## Nim objects are values, so persistent records give Nim's copy semantics.
## Mutation becomes rebinding: `p.x = 1` lowers to `(let [p (assoc p :x 1)] ...)`.
## Each statement is lowered together with the statements after it, so an
## early `return`, `break`, or `continue` can end its path without a jump.
## Loops carry the variables they assign as `loop` state, and procs return
## their `var` parameters alongside the result so callers can rebind them.

import std/[algorithm, options, sets, strutils, tables]
import compiler/[ast, idents, lineinfos, parser, renderer]
import compiler/options as compilerOptions
import ../[triemap, trievec, immstr]
import ./[builtins, reader]

type
  NimSyntaxError* = object of ValueError
    ## Nim source that cannot be parsed or uses syntax Clove does not support.
    sourceName*: string
    position*: SourcePosition

  BindingKind = enum
    bkLocal ## An immutable local: `let`, a parameter, or a loop variable.
    bkVar ## A mutable local, rebound on assignment.
    bkGlobal ## A module variable, updated with `def`.
    bkProc ## A nested proc bound with `let`.

  Binding = object
    kind: BindingKind
    clove: string
    depth: int ## Proc nesting depth of the declaration.
    reassigned: bool ## Assigned after its declaration somewhere in its proc.
    signature: ProcSig
    typ: PNode ## The declared type, if any, for converting integer literals.

  ParamSig = object
    name: string
    isVar: bool
    typ, default: PNode

  ProcSig = ref object
    name, clove: string
    params: seq[ParamSig]
    hasResult: bool
    varCount: int
    forward: bool

  FieldDef = object
    name: string
    typ, default: PNode

  CaseBranch = object
    values: seq[PNode] ## Empty for the `else` branch.
    fields: seq[FieldDef]

  TypeKind = enum
    tkObject
    tkEnum
    tkAlias

  TypeDef = ref object
    name: string
    kind: TypeKind
    parent: string
    fields: seq[FieldDef]
    discriminator: string
    branches: seq[CaseBranch]
    members: seq[string]
    target: PNode

  Lowerer* = ref object
    ## Declarations seen so far. A session keeps one so later submissions can
    ## construct earlier types and call earlier procs with `var` parameters.
    sourceName: string
    types: Table[string, TypeDef]
    enumMembers: Table[string, string]
    procs: Table[string, ProcSig]
    globals: HashSet[string]
    constants: HashSet[string] ## Module `let` and `const` names.
    globalTypes: Table[string, PNode]
    fieldNames: HashSet[string]
    counter: int

  JumpKind = enum
    jkReturn
    jkBreak
    jkContinue

  Jumps = ref object ## How `return`, `break`, and `continue` end the current path.
    onReturn: proc(ctx: Ctx, n: PNode, exit: Form): Form
    onBreak, onContinue: proc(ctx: Ctx, n: PNode): Form

  FnInfo = ref object
    hasResult: bool
    resultClove: string
    usesResult: bool
    resultType: PNode
    varParams: seq[string] ## Clove names of `var` parameters, in order.

  Ctx = object
    scope: TrieMap[string, Binding]
    depth: int
    fn: FnInfo
    jumps: Jumps
    assigned: HashSet[string] ## Names assigned anywhere in the enclosing proc.
    exception: string ## Clove name of the exception being handled, if any.

  Fin = proc(ctx: Ctx, value: Form, hasValue: bool): Form
  Rest = proc(ctx: Ctx): Form

  LValue = object
    root: string
    node: PNode
    path: seq[Form]

const
  specialForms = [
    "quote", "do", "future", "if", "let", "fn", "def", "defn", "loop", "recur", "try",
    "catch", "finally", "throw", "deref",
  ]
  compoundAssignments = ["+=", "-=", "*=", "/=", "&="]
  intTypes = [
    "int", "int8", "int16", "int32", "int64", "uint", "uint8", "uint16", "uint32",
    "uint64", "Natural", "byte", "BiggestInt",
  ]
  floatTypes = ["float", "float32", "float64", "BiggestFloat"]
  tableTypes = ["Table", "OrderedTable", "TableRef", "OrderedTableRef", "CountTable"]
  setTypes = ["HashSet", "OrderedSet", "set"]
  catchAll = ["Exception"]
  builtinExceptions = {
    "Exception": "",
    "CatchableError": "Exception",
    "Defect": "Exception",
    "IOError": "CatchableError",
    "EOFError": "IOError",
    "OSError": "CatchableError",
    "ValueError": "CatchableError",
    "KeyError": "ValueError",
    "EvalError": "ValueError",
    "ResourceExhaustedError": "CatchableError",
    "ArithmeticDefect": "Defect",
    "DivByZeroDefect": "ArithmeticDefect",
    "OverflowDefect": "ArithmeticDefect",
    "IndexDefect": "Defect",
    "AssertionDefect": "Defect",
    "RangeDefect": "Defect",
    "FieldDefect": "Defect",
    "NilAccessDefect": "Defect",
  }.toTable
  ## Calls that change their first argument, and the function returning its new value.
  mutators = {
    "add": "nim-add",
    "incl": "conj",
    "excl": "disj",
    "del": "nim-del",
    "delete": "nim-delete",
    "insert": "nim-insert",
    "inc": "+",
    "dec": "-",
    "sort": "nim-sorted",
    "reverse": "nim-reversed",
  }.toTable
  ## Calls that map directly to a Clove function: Nim name, Clove name, arity.
  simpleCalls = {
    "len": ("count", 1, 1),
    "high": ("nim-high", 1, 1),
    "$": ("nim-str", 1, 1),
    "contains": ("nim-contains", 2, 2),
    "hasKey": ("contains?", 2, 2),
    "getOrDefault": ("get", 2, 3),
    "min": ("nim-min", 1, high(int)),
    "max": ("nim-max", 1, high(int)),
    "abs": ("nim-abs", 1, 1),
    "sum": ("nim-sum", 1, 1),
    "reversed": ("nim-reversed", 1, 1),
    "sorted": ("nim-sorted", 1, 1),
    "toTable": ("nim-to-table", 1, 1),
    "newTable": ("nim-to-table", 1, 1),
    "toOrderedTable": ("nim-to-table", 1, 1),
    "toHashSet": ("nim-to-set", 1, 1),
    "toOrderedSet": ("nim-to-set", 1, 1),
    "keys": ("nim-keys", 1, 1),
    "values": ("nim-values", 1, 1),
    "pairs": ("nim-pairs", 1, 1),
    "items": ("nim-items", 1, 1),
    "split": ("nim-split", 1, 2),
    "splitWhitespace": ("nim-split", 1, 1),
    "join": ("nim-join", 1, 2),
    "strip": ("nim-strip", 1, 1),
    "startsWith": ("nim-starts-with", 2, 2),
    "endsWith": ("nim-ends-with", 2, 2),
    "replace": ("nim-replace", 3, 3),
    "parseInt": ("nim-parse-int", 1, 1),
    "parseFloat": ("nim-parse-float", 1, 1),
    "toUpperAscii": ("nim-to-upper", 1, 1),
    "toLowerAscii": ("nim-to-lower", 1, 1),
    "repeat": ("nim-repeat", 2, 2),
    "find": ("nim-find", 2, 2),
    "ord": ("nim-ord", 1, 1),
    "chr": ("nim-chr", 1, 1),
    "map": ("nim-map", 2, 2),
    "filter": ("nim-filter", 2, 2),
    "any": ("nim-any", 2, 2),
    "all": ("nim-all", 2, 2),
    "int": ("nim-to-int", 1, 1),
    "int64": ("nim-to-int", 1, 1),
    "int32": ("nim-to-int", 1, 1),
    "toInt": ("nim-to-int", 1, 1),
    "float": ("nim-to-float", 1, 1),
    "float64": ("nim-to-float", 1, 1),
    "float32": ("nim-to-float", 1, 1),
    "toFloat": ("nim-to-float", 1, 1),
    "char": ("nim-chr", 1, 1),
  }.toTable
  itTemplates = {
    "mapIt": "nim-map", "filterIt": "nim-filter", "anyIt": "nim-any", "allIt": "nim-all"
  }.toTable
  ## Builtin names that are also usable as first-class values.
  valueNames = {
    "len": "count", "$": "nim-str", "abs": "nim-abs", "min": "nim-min", "max": "nim-max"
  }.toTable
  constructors = [
    "initTable", "initOrderedTable", "newTable", "initHashSet", "initOrderedSet",
    "newSeq", "newSeqOfCap", "initCountTable",
  ]
  otherCalls = [
    "echo", "debugEcho", "newException", "assert", "doAssert", "spawn",
    "getCurrentExceptionMsg", "getCurrentException", "isNil", "toSeq", "low",
  ]

let reservedNames = block:
  var names = initHashSet[string]()
  for name in specialForms:
    names.incl(name)
  for name in builtinNames:
    names.incl(name)
  names

proc newLowerer*(): Lowerer =
  ## Start with no declarations.
  Lowerer()

# Errors and source positions

proc position(n: PNode): SourcePosition =
  if n == nil or n.info.line == 0:
    return SourcePosition()
  SourcePosition(line: int(n.info.line), column: int(n.info.col) + 1)

proc fail(L: Lowerer, n: PNode, message: string) {.noreturn.} =
  let at = position(n)
  let error = newException(
    NimSyntaxError, L.sourceName & ":" & $at.line & ":" & $at.column & ": " & message
  )
  error.sourceName = L.sourceName
  error.position = at
  raise error

proc parseNimSource*(source, sourceName: string): PNode =
  ## Parse Nim source with the Nim compiler's parser. Raise `NimSyntaxError` for invalid syntax.
  let conf = newConfigRef()
  let cache = newIdentCache()
  proc onMessage(conf: ConfigRef, info: TLineInfo, msg: TMsgKind, arg: string) =
    if msg in errMin .. errMax:
      let text =
        if msg == errGenerated or arg.len > 0 and msg == errUser:
          arg
        else:
          (
            try:
              MsgKindToStr[msg] % [arg]
            except ValueError:
              arg
          )
      let at = SourcePosition(line: int(info.line), column: int(info.col) + 1)
      let error = newException(
        NimSyntaxError, sourceName & ":" & $at.line & ":" & $at.column & ": " & text
      )
      error.sourceName = sourceName
      error.position = at
      raise error

  parseString(source, cache, conf, sourceName, errorHandler = onMessage)

# Forms

proc spanAt(n: PNode): SourceSpan =
  let at = position(n)
  SourceSpan(start: at, stop: at)

proc sym(name: string, n: PNode = nil): Form =
  Form(kind: FormKind.Symbol, span: spanAt(n), text: name.toImmStr())

proc kw(name: string, n: PNode = nil): Form =
  Form(kind: FormKind.Keyword, span: spanAt(n), text: name.toImmStr())

proc strForm(text: string, n: PNode = nil): Form =
  Form(kind: FormKind.String, span: spanAt(n), text: text.toImmStr())

proc intForm(value: int64, n: PNode = nil): Form =
  Form(kind: FormKind.Integer, span: spanAt(n), integer: value)

proc floatForm(value: float64, n: PNode = nil): Form =
  Form(kind: FormKind.Float, span: spanAt(n), floating: value)

proc boolForm(value: bool, n: PNode = nil): Form =
  Form(kind: FormKind.Bool, span: spanAt(n), boolean: value)

proc nilForm(n: PNode = nil): Form =
  Form(kind: FormKind.Nil, span: spanAt(n))

proc listForm(n: PNode, items: openArray[Form]): Form =
  result = Form(kind: FormKind.List, span: spanAt(n))
  for item in items:
    result.elements.add(item)

proc vecForm(n: PNode, items: openArray[Form]): Form =
  result = Form(kind: FormKind.Vector, span: spanAt(n))
  for item in items:
    result.elements.add(item)

proc call(n: PNode, head: string, args: varargs[Form]): Form =
  result = Form(kind: FormKind.List, span: spanAt(n))
  result.elements.add(sym(head, n))
  for arg in args:
    result.elements.add(arg)

proc quoted(form: Form): Form =
  call(nil, "quote", form)

proc isHead(form: Form, name: string): bool =
  form.kind == FormKind.List and form.elements.len > 0 and
    form.elements[0].kind == FormKind.Symbol and form.elements[0].text == name

proc letForm(n: PNode, bindings: openArray[(string, Form)], body: Form): Form =
  ## A `let`, merged with a directly nested `let` to keep the output flat.
  if bindings.len == 0:
    return body
  var vector = Form(kind: FormKind.Vector, span: spanAt(n))
  for (name, value) in bindings:
    vector.elements.add(sym(name, n))
    vector.elements.add(value)
  var inner = body
  if body.isHead("let") and body.elements.len == 3:
    for item in body.elements[1].elements:
      vector.elements.add(item)
    inner = body.elements[2]
  listForm(n, [sym("let", n), vector, inner])

proc doForm(n: PNode, first, rest: Form): Form =
  result = call(n, "do", first)
  if rest.isHead("do"):
    for i in 1 ..< rest.elements.len:
      result.elements.add(rest.elements[i])
  else:
    result.elements.add(rest)

proc ifForm(n: PNode, test, then, otherwise: Form): Form =
  call(n, "if", test, then, otherwise)

proc nthForm(n: PNode, form: Form, index: int): Form =
  call(n, "nth", form, intForm(index))

proc isSimple(form: Form): bool =
  form.kind notin {FormKind.List, FormKind.Vector, FormKind.Map, FormKind.Set}

proc coerce(form: Form, typ: PNode): Form =
  ## Nim converts an integer literal to float where a float is declared.
  if form.kind == FormKind.Integer and typ != nil and typ.kind == nkIdent and
      typ.ident.s in ["float", "float32", "float64", "BiggestFloat"]:
    return Form(kind: FormKind.Float, span: form.span, floating: float64(form.integer))
  form

# Names

proc fresh(L: Lowerer, prefix: string): string =
  inc L.counter
  prefix & "-" & $L.counter

proc cloveName(name: string): string =
  ## Rename identifiers that collide with Clove special forms or core functions.
  ## Nim identifiers cannot contain `-`, so the result cannot collide with another.
  if name in reservedNames:
    name & "-nim"
  else:
    name

proc identName(L: Lowerer, n: PNode): string =
  case n.kind
  of nkIdent:
    n.ident.s
  of nkSym:
    n.sym.name.s
  of nkPostfix:
    L.identName(n[1])
  of nkPragmaExpr:
    L.identName(n[0])
  of nkAccQuoted:
    var name = ""
    for part in n:
      name.add(L.identName(part))
    name
  else:
    L.fail(n, "expected an identifier, got " & $n.kind)

proc isIdent(n: PNode, name: string): bool =
  n.kind == nkIdent and n.ident.s == name

proc lookup(ctx: Ctx, name: string): (bool, Binding) =
  let found = ctx.scope.get(name)
  if found.isSome:
    (true, found.get())
  else:
    (false, Binding())

proc declare(
    L: Lowerer,
    ctx: var Ctx,
    name: string,
    kind: BindingKind,
    signature: ProcSig = nil,
    typ: PNode = nil,
): string =
  ## Bind a local. Rename it when it would hide another visible name, so code
  ## placed after its scope still reaches the outer binding.
  let base = cloveName(name)
  result =
    if name in ctx.scope or name in L.globals or name in L.procs:
      L.fresh(base)
    else:
      base
  ctx.scope[name] = Binding(
    kind: kind,
    clove: result,
    depth: ctx.depth,
    reassigned: name in ctx.assigned,
    signature: signature,
    typ: typ,
  )

# Syntax tree analysis

proc flatten(n: PNode, into: var seq[PNode]) =
  case n.kind
  of nkStmtList, nkStmtListExpr:
    for child in n:
      flatten(child, into)
  of nkCommentStmt, nkEmpty:
    discard
  else:
    into.add(n)

proc statements(n: PNode): seq[PNode] =
  flatten(n, result)

proc rootName(n: PNode): string =
  case n.kind
  of nkIdent:
    n.ident.s
  of nkDotExpr, nkBracketExpr:
    rootName(n[0])
  of nkPar:
    if n.len == 1:
      rootName(n[0])
    else:
      ""
  of nkHiddenDeref, nkDerefExpr:
    rootName(n[0])
  else:
    ""

proc callParts(n: PNode): (string, seq[PNode]) =
  ## The callee name and arguments of a call, command, or method call.
  if n.kind in {nkCall, nkCommand, nkCallStrLit} and n.len > 0:
    var callee = n[0]
    if callee.kind == nkBracketExpr:
      callee = callee[0]
    var args: seq[PNode]
    if callee.kind == nkDotExpr and callee[1].kind == nkIdent:
      args.add(callee[0])
      for i in 1 ..< n.len:
        args.add(n[i])
      return (callee[1].ident.s, args)
    if callee.kind in {nkIdent, nkAccQuoted}:
      for i in 1 ..< n.len:
        args.add(n[i])
      let name =
        if callee.kind == nkIdent:
          callee.ident.s
        else:
          (if callee.len == 1 and callee[0].kind == nkIdent: callee[0].ident.s
          else: "")
      return (name, args)
  if n.kind == nkDotExpr and n[1].kind == nkIdent:
    return (n[1].ident.s, @[n[0]])
  ("", @[])

proc signatureFor(L: Lowerer, ctx: Ctx, name: string): ProcSig =
  let (found, binding) = ctx.lookup(name)
  if found:
    return (if binding.kind == bkProc: binding.signature else: nil)
  L.procs.getOrDefault(name)

proc collectAssigned(L: Lowerer, ctx: Ctx, n: PNode, names: var HashSet[string]) =
  ## Names a statement assigns, including through mutating calls and `var` arguments.
  ## Nested procs are skipped: they cannot assign outer locals.
  if n == nil:
    return
  case n.kind
  of nkProcDef, nkFuncDef, nkLambda, nkDo, nkTypeSection, nkIteratorDef, nkTemplateDef,
      nkMacroDef, nkMethodDef, nkConverterDef:
    return
  of nkAsgn:
    names.incl(rootName(n[0]))
  of nkInfix:
    if n[0].kind == nkIdent and n[0].ident.s in compoundAssignments:
      names.incl(rootName(n[1]))
    elif n[0].isIdent("=>"):
      return
  of nkCall, nkCommand, nkDotExpr:
    let (name, args) = callParts(n)
    if name.len > 0 and args.len > 0:
      let signature = L.signatureFor(ctx, name)
      if signature != nil:
        for i, param in signature.params:
          if param.isVar and i < args.len:
            names.incl(rootName(args[i]))
      elif name in mutators:
        names.incl(rootName(args[0]))
  else:
    discard
  if n.kind notin {nkIdent, nkSym, nkCharLit .. nkTripleStrLit, nkNilLit, nkEmpty}:
    for child in n:
      L.collectAssigned(ctx, child, names)

proc assignedIn(L: Lowerer, ctx: Ctx, n: PNode): HashSet[string] =
  L.collectAssigned(ctx, n, result)

proc findJump(n: PNode, inLoop: bool, kinds: set[JumpKind]): bool =
  ## Whether `n` contains a jump of the given kinds that leaves `n`.
  ## A `break` or `continue` inside a nested loop stays inside it.
  if n == nil:
    return false
  case n.kind
  of nkProcDef, nkFuncDef, nkLambda, nkDo, nkTypeSection, nkIteratorDef, nkTemplateDef,
      nkMacroDef, nkMethodDef, nkConverterDef:
    return false
  of nkReturnStmt:
    return jkReturn in kinds
  of nkBreakStmt:
    if not inLoop and jkBreak in kinds:
      return true
  of nkContinueStmt:
    if not inLoop and jkContinue in kinds:
      return true
  of nkWhileStmt, nkForStmt:
    for child in n:
      if findJump(child, true, kinds):
        return true
    return false
  of nkIdent, nkSym, nkCharLit .. nkTripleStrLit, nkNilLit, nkEmpty:
    return false
  else:
    discard
  for child in n:
    if findJump(child, inLoop, kinds):
      return true

proc hasJump(n: PNode): bool =
  findJump(n, false, {jkReturn, jkBreak, jkContinue})

proc hasReturn(n: PNode): bool =
  findJump(n, false, {jkReturn})

proc mentions(n: PNode, name: string): bool =
  if n == nil:
    return false
  case n.kind
  of nkIdent:
    n.ident.s == name
  of nkProcDef, nkFuncDef, nkLambda, nkDo:
    false
  of nkSym, nkCharLit .. nkTripleStrLit, nkNilLit, nkEmpty:
    false
  else:
    for child in n:
      if mentions(child, name):
        return true
    false

proc mergeVars(L: Lowerer, ctx: Ctx, n: PNode): seq[string] =
  ## Clove names of this proc's mutable locals that `n` assigns, in a stable order.
  for name in L.assignedIn(ctx, n):
    let (found, binding) = ctx.lookup(name)
    if found and binding.kind == bkVar and binding.depth == ctx.depth:
      result.add(binding.clove)
  result.sort()

proc symbols(names: openArray[string]): seq[Form] =
  for name in names:
    result.add(sym(name))

proc pack(names: openArray[string]): Form =
  case names.len
  of 0:
    nilForm()
  of 1:
    sym(names[0])
  else:
    vecForm(nil, symbols(names))

proc unpack(L: Lowerer, n: PNode, names: openArray[string], value, body: Form): Form =
  ## Bind `names` from a value made by `pack`, then continue with `body`.
  case names.len
  of 0:
    # The value is nil when nothing is assigned, so it can stand for a nil body.
    if body.kind == FormKind.Nil:
      value
    else:
      doForm(n, value, body)
  of 1:
    letForm(n, [(names[0], value)], body)
  else:
    let packed = L.fresh("state")
    var bindings = @[(packed, value)]
    for i, name in names:
      bindings.add((name, nthForm(n, sym(packed), i)))
    letForm(n, bindings, body)

# Types

proc typeName(L: Lowerer, n: PNode): string =
  case n.kind
  of nkIdent, nkSym, nkAccQuoted:
    L.identName(n)
  of nkBracketExpr:
    L.typeName(n[0])
  of nkDotExpr:
    L.typeName(n[1])
  of nkPar, nkRefTy:
    # `(ref ParseError)(msg: "...")` constructs an exception object.
    if n.len == 1:
      L.typeName(n[0])
    else:
      ""
  else:
    ""

proc parentOf(L: Lowerer, name: string): string =
  let found = L.types.getOrDefault(name)
  if found != nil and found.kind == tkObject:
    return found.parent
  builtinExceptions.getOrDefault(name, "")

proc isSubtype(L: Lowerer, name, ancestor: string): bool =
  var current = name
  var steps = 0
  while current.len > 0 and steps < 64:
    if current == ancestor:
      return true
    current = L.parentOf(current)
    inc steps

proc isException(L: Lowerer, name: string): bool =
  L.isSubtype(name, "Exception")

proc subtypes(L: Lowerer, ancestor: string): seq[string] =
  var names: seq[string]
  for name in builtinExceptions.keys:
    names.add(name)
  for name, def in L.types:
    if def.kind == tkObject:
      names.add(name)
  for name in names:
    if L.isSubtype(name, ancestor) and name notin result:
      result.add(name)
  result.sort()

proc lowerExpr(L: Lowerer, ctx: Ctx, n: PNode): Form

proc defaultFor(L: Lowerer, ctx: Ctx, typ: PNode, depth = 0): Form

proc objectFields(L: Lowerer, name: string): seq[FieldDef] =
  ## Fields of an object type, inherited ones first. Exceptions carry `msg`.
  let def = L.types.getOrDefault(name)
  if def == nil or def.kind != tkObject:
    if L.isException(name):
      result.add(FieldDef(name: "msg", default: newStrNode(nkStrLit, "")))
    return
  if def.parent.len > 0:
    result = L.objectFields(def.parent)
  for field in def.fields:
    result.add(field)

proc fieldDefault(L: Lowerer, ctx: Ctx, field: FieldDef, depth: int): Form =
  if field.default != nil and field.default.kind != nkEmpty:
    L.lowerExpr(ctx, field.default).coerce(field.typ)
  else:
    L.defaultFor(ctx, field.typ, depth)

proc recordForm(
    L: Lowerer, ctx: Ctx, n: PNode, name: string, given: seq[(string, Form)], depth = 0
): Form =
  ## A record with every declared field: given values first, then defaults.
  ## For a case object, only the branch selected by a literal discriminator gets defaults.
  result = call(n, "record", quoted(sym(name)))
  var used = initHashSet[string]()
  for (field, value) in given:
    result.elements.add(kw(field))
    result.elements.add(value)
    used.incl(field)
  if depth > 16:
    return
  for field in L.objectFields(name):
    if field.name notin used:
      result.elements.add(kw(field.name))
      result.elements.add(L.fieldDefault(ctx, field, depth + 1))
  let def = L.types.getOrDefault(name)
  if def != nil and def.kind == tkObject and def.discriminator.len > 0:
    var selected = ""
    for (field, value) in given:
      if field == def.discriminator and value.kind == FormKind.Keyword:
        selected = $value.text
    if selected.len == 0 and def.discriminator notin used:
      for field in def.fields:
        if field.name == def.discriminator:
          let initial = L.fieldDefault(ctx, field, depth + 1)
          if initial.kind == FormKind.Keyword:
            selected = $initial.text
    var chosen = -1
    for i, branch in def.branches:
      if branch.values.len == 0 and chosen < 0:
        chosen = i
      for value in branch.values:
        if value.kind == nkIdent and value.ident.s == selected:
          chosen = i
    if chosen >= 0:
      for field in def.branches[chosen].fields:
        if field.name notin used:
          result.elements.add(kw(field.name))
          result.elements.add(L.fieldDefault(ctx, field, depth + 1))

proc defaultFor(L: Lowerer, ctx: Ctx, typ: PNode, depth = 0): Form =
  ## The zero value Nim gives a variable of this type.
  if typ == nil:
    return nilForm()
  case typ.kind
  of nkIdent, nkSym, nkAccQuoted:
    let name = L.identName(typ)
    if name in intTypes:
      return intForm(0)
    if name == "Positive":
      return intForm(1)
    if name in floatTypes:
      return floatForm(0.0)
    if name in ["string", "cstring", "char"]:
      return strForm("")
    if name == "bool":
      return boolForm(false)
    let def = L.types.getOrDefault(name)
    if def != nil:
      case def.kind
      of tkObject:
        return L.recordForm(ctx, typ, name, @[], depth)
      of tkEnum:
        return kw(def.members[0])
      of tkAlias:
        return L.defaultFor(ctx, def.target, depth + 1)
    if L.isException(name):
      return L.recordForm(ctx, typ, name, @[], depth)
    nilForm()
  of nkBracketExpr:
    let base = L.typeName(typ[0])
    if base == "seq":
      return vecForm(typ, [])
    if base in tableTypes:
      return Form(kind: FormKind.Map, span: spanAt(typ))
    if base in setTypes:
      return Form(kind: FormKind.Set, span: spanAt(typ))
    if base == "array" and typ.len == 3:
      var count = -1
      let size = typ[1]
      if size.kind in nkIntLit .. nkInt64Lit:
        count = int(size.intVal)
      elif size.kind == nkInfix and size[0].kind == nkIdent and size[0].ident.s == ".." and
          size[1].kind in nkIntLit .. nkInt64Lit and
          size[2].kind in nkIntLit .. nkInt64Lit:
        count = int(size[2].intVal - size[1].intVal + 1)
      if count < 0:
        L.fail(size, "array sizes must be integer literals")
      let item = L.defaultFor(ctx, typ[2], depth + 1)
      if count <= 32:
        var items: seq[Form]
        for _ in 0 ..< count:
          items.add(item)
        return vecForm(typ, items)
      return call(typ, "nim-fill", intForm(count), item)
    nilForm()
  of nkTupleTy, nkTupleClassTy:
    var fields = call(typ, "record", quoted(sym("tuple")))
    for defs in typ:
      if defs.kind == nkIdentDefs:
        for i in 0 ..< defs.len - 2:
          fields.elements.add(kw(L.identName(defs[i])))
          fields.elements.add(L.defaultFor(ctx, defs[^2], depth + 1))
    fields
  of nkPar, nkTupleConstr:
    var items = call(typ, "list")
    for child in typ:
      items.elements.add(L.defaultFor(ctx, child, depth + 1))
    items
  of nkVarTy, nkDistinctTy:
    L.defaultFor(ctx, typ[0], depth + 1)
  else:
    nilForm()

proc collectFields(L: Lowerer, def: TypeDef, n: PNode, into: var seq[FieldDef]) =
  case n.kind
  of nkRecList:
    for child in n:
      L.collectFields(def, child, into)
  of nkIdentDefs:
    for i in 0 ..< n.len - 2:
      let name = L.identName(n[i])
      L.fieldNames.incl(name)
      into.add(FieldDef(name: name, typ: n[^2], default: n[^1]))
  of nkRecCase:
    if def.discriminator.len > 0:
      L.fail(n, "objects support one case section")
    var discriminator: seq[FieldDef]
    L.collectFields(def, n[0], discriminator)
    def.discriminator = discriminator[0].name
    into.add(discriminator[0])
    for i in 1 ..< n.len:
      let branch = n[i]
      var parsed = CaseBranch()
      if branch.kind == nkOfBranch:
        for j in 0 ..< branch.len - 1:
          parsed.values.add(branch[j])
      L.collectFields(def, branch[^1], parsed.fields)
      def.branches.add(parsed)
  of nkNilLit, nkEmpty, nkCommentStmt:
    discard
  of nkRecWhen:
    L.fail(n, "when inside an object is not supported")
  else:
    L.fail(n, "unsupported object field syntax: " & $n.kind)

proc collectType(L: Lowerer, n: PNode) =
  let name = L.identName(n[0])
  var body = n[2]
  let def = TypeDef(name: name)
  case body.kind
  of nkObjectTy:
    def.kind = tkObject
    if body[1].kind == nkOfInherit:
      let parent = L.typeName(body[1][0])
      if parent notin ["RootObj", "RootRef"]:
        def.parent = parent
    if body[2].kind != nkEmpty:
      L.collectFields(def, body[2], def.fields)
  of nkRefTy, nkPtrTy:
    L.fail(
      body,
      "ref and ptr types are not supported; Clove records are values, so declare '" &
        name & "' as an object",
    )
  of nkEnumTy:
    def.kind = tkEnum
    for i in 1 ..< body.len:
      let member = body[i]
      let memberName =
        if member.kind == nkEnumFieldDef:
          L.identName(member[0])
        else:
          L.identName(member)
      def.members.add(memberName)
      L.enumMembers[memberName] = name
  of nkDistinctTy:
    def.kind = tkAlias
    def.target = body[0]
  else:
    def.kind = tkAlias
    def.target = body
  L.types[name] = def

proc collectSignature(L: Lowerer, n: PNode, name: string): ProcSig =
  let params = n[paramsPos]
  result = ProcSig(name: name, clove: cloveName(name))
  result.hasResult = params.len > 0 and params[0].kind != nkEmpty
  result.forward = n[bodyPos].kind == nkEmpty
  for i in 1 ..< params.len:
    let defs = params[i]
    let isVar = defs[^2].kind == nkVarTy
    for j in 0 ..< defs.len - 2:
      result.params.add(
        ParamSig(
          name: L.identName(defs[j]),
          isVar: isVar,
          typ:
            if isVar:
              defs[^2][0]
            else:
              defs[^2],
          default: defs[^1],
        )
      )
      if isVar:
        inc result.varCount

proc procName(L: Lowerer, n: PNode): string =
  let nameNode = n[namePos]
  let core =
    if nameNode.kind == nkPostfix:
      nameNode[1]
    else:
      nameNode
  if core.kind == nkAccQuoted:
    L.fail(nameNode, "operator procs are not supported; Clove has no overloading")
  L.identName(nameNode)

proc collectDeclarations(L: Lowerer, stmts: seq[PNode]) =
  ## Record types, procs, and module variables before lowering, so a proc can
  ## call one declared after it and a constructor can fill in defaults.
  var definedHere = initHashSet[string]()
  for n in stmts:
    case n.kind
    of nkTypeSection:
      for def in n:
        if def.kind == nkTypeDef:
          L.collectType(def)
    of nkProcDef, nkFuncDef:
      let name = L.procName(n)
      let signature = L.collectSignature(n, name)
      if not signature.forward:
        if name in definedHere:
          L.fail(
            n, "proc '" & name & "' is already defined; overloading is not supported"
          )
        definedHere.incl(name)
      let existing = L.procs.getOrDefault(name)
      if existing == nil or not signature.forward or existing.forward:
        L.procs[name] = signature
    of nkLetSection, nkVarSection, nkConstSection:
      for defs in n:
        if defs.kind in {nkIdentDefs, nkVarTuple}:
          for i in 0 ..< defs.len - 2:
            if defs[i].kind == nkEmpty or defs[i].isIdent("_"):
              continue
            let name = L.identName(defs[i])
            L.globals.incl(name)
            if n.kind == nkVarSection:
              L.constants.excl(name)
            else:
              L.constants.incl(name)
            if defs.kind == nkIdentDefs:
              L.globalTypes[name] = defs[^2]
    else:
      discard

# Expressions

proc resolveIdent(L: Lowerer, ctx: Ctx, n: PNode, name: string): Form =
  if name == "true" or name == "false":
    return boolForm(name == "true", n)
  let (found, binding) = ctx.lookup(name)
  if found:
    if binding.kind == bkVar and binding.depth < ctx.depth and binding.reassigned:
      L.fail(
        n,
        "a closure cannot capture '" & name &
          "' because it is reassigned; Clove closures capture values, so copy it into a let first",
      )
    return sym(binding.clove, n)
  if name in L.enumMembers:
    return kw(name, n)
  let signature = L.procs.getOrDefault(name)
  if signature != nil:
    if signature.varCount > 0:
      L.fail(n, "proc '" & name & "' has var parameters and cannot be used as a value")
    return sym(signature.clove, n)
  if name in L.globals:
    return sym(cloveName(name), n)
  if name in valueNames:
    return sym(valueNames[name], n)
  sym(cloveName(name), n)

proc lowerValueBlock(L: Lowerer, ctx: Ctx, n: PNode): Form

proc lowerProcForm(
  L: Lowerer, ctx: Ctx, n: PNode, name: string, signature: ProcSig, defn: bool
): Form

proc lowerArgs(L: Lowerer, ctx: Ctx, args: openArray[PNode]): seq[Form] =
  for arg in args:
    if arg.kind == nkExprEqExpr:
      L.fail(arg, "named arguments are only supported for procs declared in Nim")
    result.add(L.lowerExpr(ctx, arg))

proc matchArgs(
    L: Lowerer, ctx: Ctx, n: PNode, signature: ProcSig, args: seq[PNode]
): seq[PNode] =
  ## Order arguments by parameter, applying named arguments and defaults.
  result = newSeq[PNode](signature.params.len)
  var position = 0
  for arg in args:
    if arg.kind == nkExprEqExpr:
      let name = L.identName(arg[0])
      var index = -1
      for i, param in signature.params:
        if param.name == name:
          index = i
      if index < 0:
        L.fail(arg, "proc '" & signature.name & "' has no parameter '" & name & "'")
      result[index] = arg[1]
    else:
      if position >= result.len:
        L.fail(
          n,
          "proc '" & signature.name & "' expects " & $signature.params.len &
            " argument(s)",
        )
      result[position] = arg
      inc position
  for i, param in signature.params:
    if result[i] == nil:
      if param.default == nil or param.default.kind == nkEmpty:
        L.fail(n, "missing argument '" & param.name & "' for '" & signature.name & "'")
      result[i] = param.default

proc typeTest(L: Lowerer, ctx: Ctx, n: PNode, value: Form, typ: PNode): Form =
  let name = L.typeName(typ)
  if name in catchAll:
    return boolForm(true, n)
  var members = Form(kind: FormKind.Set, span: spanAt(typ))
  for subtype in L.subtypes(name):
    members.elements.add(sym(subtype))
  if members.elements.len == 0:
    members.elements.add(sym(name))
  call(n, "contains?", quoted(members), call(n, "record-type", value))

proc withTemp(
    L: Lowerer, n: PNode, value: Form, body: proc(subject: Form): Form
): Form =
  if value.isSimple:
    return body(value)
  let name = L.fresh("subject")
  letForm(n, [(name, value)], body(sym(name)))

proc lambdaFrom(
    L: Lowerer, ctx: Ctx, n: PNode, params: seq[string], body: PNode
): Form =
  ## A `fn` with the given parameters whose body is an expression.
  var inner = ctx
  inc inner.depth
  inner.fn = FnInfo()
  inner.assigned = L.assignedIn(ctx, body)
  inner.jumps = Jumps(
    onReturn: proc(c: Ctx, at: PNode, exit: Form): Form =
      L.fail(at, "return is not supported in a lambda expression")
  )
  var names: seq[Form]
  for param in params:
    names.add(sym(L.declare(inner, param, bkLocal), n))
  listForm(n, [sym("fn", n), vecForm(n, names), L.lowerValueBlock(inner, body)])

proc lowerFormat(L: Lowerer, ctx: Ctx, n: PNode, text: string): Form =
  ## `fmt"..."` and `&"..."`: literal text and `{expr}` parts joined with `str`.
  result = call(n, "str")
  var literal = ""
  var i = 0
  while i < text.len:
    let ch = text[i]
    if ch == '{' and i + 1 < text.len and text[i + 1] == '{':
      literal.add('{')
      i += 2
    elif ch == '}' and i + 1 < text.len and text[i + 1] == '}':
      literal.add('}')
      i += 2
    elif ch == '{':
      var depth = 1
      var j = i + 1
      while j < text.len and depth > 0:
        if text[j] == '{':
          inc depth
        elif text[j] == '}':
          dec depth
        inc j
      if depth != 0:
        L.fail(n, "unclosed '{' in format string")
      let source = text[i + 1 ..< j - 1]
      var nesting = 0
      for c in source:
        case c
        of '(', '[', '{':
          inc nesting
        of ')', ']', '}':
          dec nesting
        of ':', '=':
          if nesting == 0:
            L.fail(n, "format specifiers are not supported in '{" & source & "}'")
        else:
          discard
      if literal.len > 0:
        result.elements.add(strForm(literal, n))
        literal = ""
      let parsed = statements(parseNimSource(source, L.sourceName))
      if parsed.len != 1:
        L.fail(n, "expected one expression in '{" & source & "}'")
      result.elements.add(call(n, "nim-str", L.lowerExpr(ctx, parsed[0])))
      i = j
    else:
      literal.add(ch)
      inc i
  if literal.len > 0:
    result.elements.add(strForm(literal, n))

proc lowerCall(L: Lowerer, ctx: Ctx, n: PNode, name: string, args: seq[PNode]): Form =
  let (isLocal, binding) = ctx.lookup(name)
  if isLocal:
    if binding.kind == bkProc and binding.signature.varCount > 0:
      L.fail(
        n, "a call with var arguments must be a statement or the value of an assignment"
      )
    var arguments = args
    if binding.kind == bkProc:
      arguments = L.matchArgs(ctx, n, binding.signature, args)
    result = listForm(n, [sym(binding.clove, n)])
    for i, arg in L.lowerArgs(ctx, arguments):
      result.elements.add(
        if binding.kind == bkProc:
          arg.coerce(binding.signature.params[i].typ)
        else:
          arg
      )
    return
  let signature = L.procs.getOrDefault(name)
  if signature != nil:
    if signature.varCount > 0:
      L.fail(
        n, "a call with var arguments must be a statement or the value of an assignment"
      )
    result = listForm(n, [sym(signature.clove, n)])
    for i, arg in L.lowerArgs(ctx, L.matchArgs(ctx, n, signature, args)):
      result.elements.add(arg.coerce(signature.params[i].typ))
    return
  if name in mutators:
    L.fail(n, "'" & name & "' changes its first argument; call it as a statement")
  case name
  of "echo", "debugEcho":
    result = call(n, "nim-echo")
    for arg in L.lowerArgs(ctx, args):
      result.elements.add(arg)
    return
  of "low":
    return intForm(0, n)
  of "isNil":
    return call(n, "=", L.lowerExpr(ctx, args[0]), nilForm())
  of "newException":
    if args.len != 2:
      L.fail(n, "newException expects a type and a message")
    return
      L.recordForm(ctx, n, L.typeName(args[0]), @[("msg", L.lowerExpr(ctx, args[1]))])
  of "assert", "doAssert":
    if args.len notin 1 .. 2:
      L.fail(n, name & " expects a condition and an optional message")
    # Match Nim's message: "file(line, col) `condition` message".
    let at = position(n)
    let prefix =
      L.sourceName & "(" & $at.line & ", " & $at.column & ") `" & renderTree(args[0]) &
      "`"
    let message =
      if args.len == 2:
        call(n, "str", strForm(prefix & " ", n), L.lowerExpr(ctx, args[1]))
      else:
        strForm(prefix, n)
    let failure = call(
      n, "throw", call(n, "record", quoted(sym("AssertionDefect")), kw("msg"), message)
    )
    return ifForm(n, L.lowerExpr(ctx, args[0]), nilForm(), failure)
  of "spawn":
    if args.len != 1:
      L.fail(n, "spawn expects one call")
    return call(n, "future", L.lowerExpr(ctx, args[0]))
  of "getCurrentExceptionMsg", "getCurrentException":
    if ctx.exception.len == 0:
      L.fail(n, name & " is only available in an except branch")
    let current = sym(ctx.exception, n)
    return
      if name == "getCurrentException":
        current
      else:
        call(n, "get", current, kw("msg"))
  of "toSeq":
    if args.len != 1:
      L.fail(n, "toSeq expects one argument")
    let arg = args[0]
    if arg.kind == nkInfix and arg[0].kind == nkIdent and arg[0].ident.s in [
      "..", "..<"
    ]:
      let stop = L.lowerExpr(ctx, arg[2])
      return call(
        n,
        "nim-range",
        L.lowerExpr(ctx, arg[1]),
        if arg[0].ident.s == "..":
          call(n, "+", stop, intForm(1))
        else:
          stop,
      )
    return call(n, "nim-items", L.lowerExpr(ctx, arg))
  of "initTable", "initOrderedTable", "newTable", "initCountTable":
    return Form(kind: FormKind.Map, span: spanAt(n))
  of "initHashSet", "initOrderedSet":
    return Form(kind: FormKind.Set, span: spanAt(n))
  of "newSeq", "newSeqOfCap":
    var item = nilForm()
    let callee = n[0]
    if callee.kind == nkBracketExpr and callee.len == 2:
      item = L.defaultFor(ctx, callee[1])
    if args.len == 0 or name == "newSeqOfCap":
      return vecForm(n, [])
    return call(n, "nim-fill", L.lowerExpr(ctx, args[0]), item)
  else:
    discard
  if name in itTemplates:
    if args.len != 2:
      L.fail(n, name & " expects a collection and an expression")
    return call(
      n,
      itTemplates[name],
      L.lowerExpr(ctx, args[0]),
      L.lambdaFrom(ctx, args[1], @["it"], args[1]),
    )
  if name in simpleCalls:
    let (target, minimum, maximum) = simpleCalls[name]
    if args.len < minimum or args.len > maximum:
      L.fail(n, name & " expects " & $minimum & " argument(s), got " & $args.len)
    result = call(n, target)
    for arg in L.lowerArgs(ctx, args):
      result.elements.add(arg)
    return
  let def = L.types.getOrDefault(name)
  if def != nil:
    case def.kind
    of tkObject:
      if args.len != 0:
        L.fail(n, "construct objects with field names, such as " & name & "(x: 1)")
      return L.recordForm(ctx, n, name, @[])
    of tkAlias:
      if args.len != 1:
        L.fail(n, "a type conversion takes one argument")
      return L.lowerExpr(ctx, args[0])
    of tkEnum:
      L.fail(n, "enum conversions are not supported")
  result = listForm(n, [L.resolveIdent(ctx, n, name)])
  for arg in L.lowerArgs(ctx, args):
    result.elements.add(arg)

proc isCallName(L: Lowerer, ctx: Ctx, name: string): bool =
  ## Whether `x.name` without parentheses should be a call rather than a field.
  if name in L.fieldNames:
    return false
  let (found, binding) = ctx.lookup(name)
  if found:
    return binding.kind == bkProc
  name in L.procs or name in simpleCalls or name in mutators or name in otherCalls or
    name in constructors

proc lowerIndex(L: Lowerer, ctx: Ctx, n: PNode): Form =
  if n.len != 2:
    L.fail(n, "expected one index")
  let index = n[1]
  let collection = L.lowerExpr(ctx, n[0])
  proc fromEnd(subject: Form, offset: PNode): Form =
    call(n, "-", call(n, "count", subject), L.lowerExpr(ctx, offset))

  if index.kind == nkInfix and index[0].kind == nkIdent and
      index[0].ident.s in ["..", "..<", "..^"]:
    let op = index[0].ident.s
    return L.withTemp(
      n,
      collection,
      proc(subject: Form): Form =
        let start =
          if index[1].kind == nkPrefix and index[1][0].isIdent("^"):
            fromEnd(subject, index[1][1])
          else:
            L.lowerExpr(ctx, index[1])
        let last = index[2]
        let stop =
          if op == "..^":
            call(n, "+", fromEnd(subject, last), intForm(1))
          elif last.kind == nkPrefix and last[0].isIdent("^"):
            let base = fromEnd(subject, last[1])
            if op == "..":
              call(n, "+", base, intForm(1))
            else:
              base
          elif op == "..":
            call(n, "+", L.lowerExpr(ctx, last), intForm(1))
          else:
            L.lowerExpr(ctx, last)
        call(n, "nim-slice", subject, start, stop),
    )
  if index.kind == nkPrefix and index[0].isIdent("^"):
    return L.withTemp(
      n,
      collection,
      proc(subject: Form): Form =
        call(n, "nim-index", subject, fromEnd(subject, index[1])),
    )
  call(n, "nim-index", collection, L.lowerExpr(ctx, index))

proc lowerInfix(L: Lowerer, ctx: Ctx, n: PNode): Form =
  let op = L.identName(n[0])
  let a = n[1]
  let b = n[2]
  template both(head: string): Form =
    call(n, head, L.lowerExpr(ctx, a), L.lowerExpr(ctx, b))

  case op
  of "+", "-", "*", "/", "<", "<=", ">", ">=":
    both(op)
  of "==":
    both("=")
  of "!=":
    call(n, "not", both("="))
  of "div":
    both("quot")
  of "mod":
    both("rem")
  of "and":
    ifForm(n, L.lowerExpr(ctx, a), L.lowerExpr(ctx, b), boolForm(false))
  of "or":
    ifForm(n, L.lowerExpr(ctx, a), boolForm(true), L.lowerExpr(ctx, b))
  of "xor":
    call(n, "not", both("="))
  of "&":
    both("nim-concat")
  of "in":
    call(n, "nim-contains", L.lowerExpr(ctx, b), L.lowerExpr(ctx, a))
  of "notin":
    call(n, "not", call(n, "nim-contains", L.lowerExpr(ctx, b), L.lowerExpr(ctx, a)))
  of "of":
    L.typeTest(ctx, n, L.lowerExpr(ctx, a), b)
  of "=>":
    var params: seq[string]
    case a.kind
    of nkIdent:
      params.add(a.ident.s)
    of nkPar, nkTupleConstr:
      for child in a:
        params.add(
          if child.kind == nkExprColonExpr:
            L.identName(child[0])
          else:
            L.identName(child)
        )
    of nkExprColonExpr:
      params.add(L.identName(a[0]))
    else:
      L.fail(a, "expected lambda parameters")
    L.lambdaFrom(ctx, n, params, b)
  of "..", "..<":
    L.fail(
      n, "ranges are only supported in for loops, case branches, slices, and toSeq"
    )
  else:
    if op in compoundAssignments:
      L.fail(n, "'" & op & "' is a statement")
    L.fail(n, "operator '" & op & "' is not supported")

proc lowerObjConstr(L: Lowerer, ctx: Ctx, n: PNode): Form =
  let name = L.typeName(n[0])
  let def = L.types.getOrDefault(name)
  if def != nil and def.kind != tkObject:
    L.fail(n, "'" & name & "' is not an object type")
  var given: seq[(string, Form)]
  var known = initHashSet[string]()
  if def != nil:
    for field in L.objectFields(name):
      known.incl(field.name)
    for branch in def.branches:
      for field in branch.fields:
        known.incl(field.name)
  for i in 1 ..< n.len:
    let field = n[i]
    if field.kind != nkExprColonExpr:
      L.fail(field, "expected 'field: value'")
    let fieldName = L.identName(field[0])
    if def != nil and fieldName notin known:
      L.fail(field, "object '" & name & "' has no field '" & fieldName & "'")
    var fieldType: PNode = nil
    if def != nil:
      for declared in L.objectFields(name):
        if declared.name == fieldName:
          fieldType = declared.typ
      for branch in def.branches:
        for declared in branch.fields:
          if declared.name == fieldName:
            fieldType = declared.typ
    given.add((fieldName, L.lowerExpr(ctx, field[1]).coerce(fieldType)))
  L.recordForm(ctx, n, name, given)

proc lowerBranchesExpr(
    L: Lowerer,
    ctx: Ctx,
    n: PNode,
    conditions: seq[Form],
    bodies: seq[PNode],
    otherwise: PNode,
): Form =
  result =
    if otherwise == nil:
      nilForm(n)
    else:
      L.lowerValueBlock(ctx, otherwise)
  for i in countdown(conditions.high, 0):
    result = ifForm(n, conditions[i], L.lowerValueBlock(ctx, bodies[i]), result)

proc caseTest(L: Lowerer, ctx: Ctx, branch: PNode, subject: Form): Form

proc lowerTryExpr(L: Lowerer, ctx: Ctx, n: PNode): Form

proc lowerExpr(L: Lowerer, ctx: Ctx, n: PNode): Form =
  case n.kind
  of nkCharLit:
    strForm($char(n.intVal), n)
  of nkIntLit .. nkUInt64Lit:
    intForm(n.intVal, n)
  of nkFloatLit .. nkFloat128Lit:
    floatForm(n.floatVal, n)
  of nkStrLit, nkRStrLit, nkTripleStrLit:
    strForm(n.strVal, n)
  of nkNilLit:
    nilForm(n)
  of nkIdent, nkAccQuoted, nkSym:
    L.resolveIdent(ctx, n, L.identName(n))
  of nkPar:
    if n.len == 1:
      L.lowerExpr(ctx, n[0])
    else:
      L.lowerExpr(ctx, newTreeI(nkTupleConstr, n.info, n.sons))
  of nkTupleConstr:
    # Tuples are lists, which print as (a, b), and named tuples are `tuple` records.
    if n.len > 0 and n[0].kind == nkExprColonExpr:
      var fields = call(n, "record", quoted(sym("tuple")))
      for field in n:
        fields.elements.add(kw(L.identName(field[0])))
        fields.elements.add(L.lowerExpr(ctx, field[1]))
      fields
    else:
      var items = call(n, "list")
      for child in n:
        items.elements.add(L.lowerExpr(ctx, child))
      items
  of nkBracket:
    var items: seq[Form]
    for child in n:
      items.add(L.lowerExpr(ctx, child))
    vecForm(n, items)
  of nkCurly:
    var members = call(n, "hash-set")
    for child in n:
      members.elements.add(L.lowerExpr(ctx, child))
    members
  of nkTableConstr:
    var entries = call(n, "hash-map")
    for pair in n:
      entries.elements.add(L.lowerExpr(ctx, pair[0]))
      entries.elements.add(L.lowerExpr(ctx, pair[1]))
    entries
  of nkCallStrLit:
    if n[0].isIdent("fmt"):
      L.lowerFormat(ctx, n, n[1].strVal)
    else:
      L.fail(n, "string literal calls other than fmt are not supported")
  of nkCall, nkCommand:
    let (name, args) = callParts(n)
    if name.len > 0:
      L.lowerCall(ctx, n, name, args)
    else:
      var head = listForm(n, [L.lowerExpr(ctx, n[0])])
      for arg in L.lowerArgs(ctx, n.sons[1 ..^ 1]):
        head.elements.add(arg)
      head
  of nkDotExpr:
    let field = L.identName(n[1])
    if n[0].kind == nkIdent:
      let def = L.types.getOrDefault(n[0].ident.s)
      if def != nil and def.kind == tkEnum and not ctx.lookup(n[0].ident.s)[0]:
        if field notin def.members:
          L.fail(n, "enum '" & def.name & "' has no member '" & field & "'")
        return kw(field, n)
    if L.isCallName(ctx, field):
      L.lowerCall(ctx, n, field, @[n[0]])
    else:
      call(n, "get", L.lowerExpr(ctx, n[0]), kw(field))
  of nkBracketExpr:
    L.lowerIndex(ctx, n)
  of nkInfix:
    L.lowerInfix(ctx, n)
  of nkPrefix:
    let op = L.identName(n[0])
    let arg = n[1]
    case op
    of "-":
      call(n, "-", L.lowerExpr(ctx, arg))
    of "+":
      L.lowerExpr(ctx, arg)
    of "not":
      call(n, "not", L.lowerExpr(ctx, arg))
    of "$":
      call(n, "nim-str", L.lowerExpr(ctx, arg))
    of "@":
      if arg.kind == nkBracket:
        L.lowerExpr(ctx, arg)
      else:
        call(n, "nim-items", L.lowerExpr(ctx, arg))
    of "^":
      call(n, "deref", L.lowerExpr(ctx, arg))
    of "&":
      if arg.kind notin {nkStrLit, nkRStrLit, nkTripleStrLit}:
        L.fail(n, "& expects a string literal")
      L.lowerFormat(ctx, n, arg.strVal)
    else:
      L.fail(n, "operator '" & op & "' is not supported")
  of nkObjConstr:
    L.lowerObjConstr(ctx, n)
  of nkIfExpr, nkIfStmt:
    var conditions: seq[Form]
    var bodies: seq[PNode]
    var otherwise: PNode = nil
    for branch in n:
      if branch.kind in {nkElifExpr, nkElifBranch}:
        conditions.add(L.lowerExpr(ctx, branch[0]))
        bodies.add(branch[1])
      else:
        otherwise = branch[0]
    L.lowerBranchesExpr(ctx, n, conditions, bodies, otherwise)
  of nkCaseStmt:
    L.withTemp(
      n,
      L.lowerExpr(ctx, n[0]),
      proc(subject: Form): Form =
        var conditions: seq[Form]
        var bodies: seq[PNode]
        var otherwise: PNode = nil
        for i in 1 ..< n.len:
          let branch = n[i]
          if branch.kind == nkElse:
            otherwise = branch[0]
          else:
            conditions.add(L.caseTest(ctx, branch, subject))
            bodies.add(branch[^1])
        L.lowerBranchesExpr(ctx, n, conditions, bodies, otherwise),
    )
  of nkStmtListExpr, nkStmtList, nkBlockExpr, nkBlockStmt:
    L.lowerValueBlock(
      ctx,
      if n.kind in {nkBlockExpr, nkBlockStmt}:
        n[1]
      else:
        n,
    )
  of nkTryStmt:
    L.lowerTryExpr(ctx, n)
  of nkLambda, nkDo:
    L.lowerProcForm(ctx, n, "", nil, false)
  of nkExprColonExpr, nkExprEqExpr:
    L.fail(n, "unexpected named value")
  else:
    L.fail(n, "unsupported expression: " & $n.kind)

proc caseTest(L: Lowerer, ctx: Ctx, branch: PNode, subject: Form): Form =
  if branch.kind == nkElifBranch:
    return L.lowerExpr(ctx, branch[0])
  var tests: seq[Form]
  for i in 0 ..< branch.len - 1:
    let value = branch[i]
    if value.kind == nkRange or (
      value.kind == nkInfix and value[0].kind == nkIdent and value[0].ident.s == ".."
    ):
      let (low, high) =
        if value.kind == nkRange:
          (value[0], value[1])
        else:
          (value[1], value[2])
      tests.add(
        call(branch, "<=", L.lowerExpr(ctx, low), subject, L.lowerExpr(ctx, high))
      )
    else:
      tests.add(call(branch, "=", subject, L.lowerExpr(ctx, value)))
  result = tests[^1]
  for i in countdown(tests.high - 1, 0):
    result = ifForm(branch, tests[i], boolForm(true), result)

# Statements

proc lowerStmts(
  L: Lowerer, ctx: Ctx, stmts: seq[PNode], i: int, fin: Fin, wantValue: bool
): Form

proc expressionJumps(L: Lowerer): Jumps =
  Jumps(
    onReturn: proc(c: Ctx, at: PNode, exit: Form): Form =
      L.fail(at, "return inside an expression is not supported"),
    onBreak: proc(c: Ctx, at: PNode): Form =
      L.fail(at, "break inside an expression is not supported"),
    onContinue: proc(c: Ctx, at: PNode): Form =
      L.fail(at, "continue inside an expression is not supported"),
  )

proc lowerValueBlock(L: Lowerer, ctx: Ctx, n: PNode): Form =
  ## Lower statements for their final value. They cannot assign outer variables
  ## or jump out, because the expression around them has nowhere to put that.
  let changed = L.mergeVars(ctx, n)
  if changed.len > 0:
    L.fail(n, "assigning '" & changed[0] & "' inside an expression is not supported")
  var inner = ctx
  inner.jumps = L.expressionJumps()
  L.lowerStmts(
    inner,
    statements(n),
    0,
    proc(c: Ctx, value: Form, hasValue: bool): Form =
      if hasValue:
        value
      else:
        nilForm(),
    true,
  )

proc exitValue(ctx: Ctx, value: Form): Form =
  ## What a proc returns: its result, plus `var` parameters for the caller to rebind.
  let fn = ctx.fn
  if fn == nil or fn.varParams.len == 0:
    return value
  if not fn.hasResult and fn.varParams.len == 1:
    return sym(fn.varParams[0])
  vecForm(nil, @[value] & symbols(fn.varParams))

proc resultValue(L: Lowerer, ctx: Ctx): Form =
  let fn = ctx.fn
  if fn == nil:
    nilForm()
  elif fn.usesResult:
    sym(fn.resultClove)
  elif fn.hasResult:
    L.defaultFor(ctx, fn.resultType)
  else:
    nilForm()

proc toLValue(L: Lowerer, ctx: Ctx, n: PNode): LValue =
  case n.kind
  of nkIdent, nkAccQuoted:
    result = LValue(root: L.identName(n), node: n)
  of nkDotExpr:
    result = L.toLValue(ctx, n[0])
    result.path.add(kw(L.identName(n[1]), n[1]))
  of nkBracketExpr:
    result = L.toLValue(ctx, n[0])
    if n[1].kind == nkPrefix and n[1][0].isIdent("^"):
      L.fail(n[1], "'^' indexes are not supported in assignments")
    result.path.add(L.lowerExpr(ctx, n[1]))
  of nkPar:
    if n.len != 1:
      L.fail(n, "cannot assign to a tuple")
    result = L.toLValue(ctx, n[0])
  else:
    L.fail(n, "cannot assign to this expression")

proc readLValue(L: Lowerer, ctx: Ctx, lv: LValue): Form =
  result = L.resolveIdent(ctx, lv.node, lv.root)
  for key in lv.path:
    result = call(lv.node, "get", result, key)

proc fieldType(L: Lowerer, name: string): PNode =
  ## The type of every object field with this name, if they all agree.
  var found: PNode = nil
  for _, def in L.types:
    var fields = def.fields
    for branch in def.branches:
      fields.add(branch.fields)
    for field in fields:
      if field.name == name and field.typ != nil:
        if found != nil and renderTree(found) != renderTree(field.typ):
          return nil
        found = field.typ
  found

proc writeLValue(L: Lowerer, ctx: Ctx, lv: LValue, value: Form, rest: Rest): Form =
  ## Rebind a local or `def` a module variable to a value with the path replaced.
  let n = lv.node
  let (found, binding) = ctx.lookup(lv.root)
  var kind = bkGlobal
  var clove = cloveName(lv.root)
  if found:
    kind = binding.kind
    clove = binding.clove
  elif lv.root notin L.globals:
    L.fail(n, "undeclared variable '" & lv.root & "'")
  if kind == bkGlobal and lv.root in L.constants:
    L.fail(n, "cannot assign to '" & lv.root & "'; declare it with var")
  case kind
  of bkLocal:
    L.fail(n, "cannot assign to '" & lv.root & "'; declare it with var")
  of bkProc:
    L.fail(n, "cannot assign to proc '" & lv.root & "'")
  of bkVar:
    if binding.depth < ctx.depth:
      L.fail(
        n,
        "cannot assign to '" & lv.root &
          "' from a nested proc; Clove closures capture values",
      )
  of bkGlobal:
    discard
  let current = sym(clove, n)
  var declared: PNode = nil
  if lv.path.len == 0:
    declared =
      if found:
        binding.typ
      else:
        L.globalTypes.getOrDefault(lv.root)
  elif lv.path[^1].kind == FormKind.Keyword:
    declared = L.fieldType($lv.path[^1].text)
  let value = value.coerce(declared)
  let updated =
    case lv.path.len
    of 0:
      value
    of 1:
      call(n, "assoc", current, lv.path[0], value)
    else:
      call(n, "assoc-in", current, vecForm(n, lv.path), value)
  if kind == bkGlobal:
    let after = rest(ctx)
    let definition = call(n, "def", current, updated)
    if after.kind == FormKind.Nil:
      definition
    else:
      doForm(n, definition, after)
  else:
    letForm(n, [(clove, updated)], rest(ctx))

proc effectSignature(L: Lowerer, ctx: Ctx, n: PNode): (string, ProcSig, seq[PNode]) =
  ## A statement call that rebinds an argument: a mutator or a proc with `var` parameters.
  let (name, args) = callParts(n)
  if name.len == 0:
    return ("", nil, @[])
  let signature = L.signatureFor(ctx, name)
  if signature != nil:
    if signature.varCount > 0:
      return (name, signature, args)
    return ("", nil, @[])
  if ctx.lookup(name)[0]:
    return ("", nil, @[])
  if name in mutators and args.len > 0:
    return (name, nil, args)
  ("", nil, @[])

proc isVoidCall(L: Lowerer, ctx: Ctx, n: PNode): bool =
  let (name, _) = callParts(n)
  if name in ["echo", "debugEcho", "assert", "doAssert"]:
    return true
  let signature = L.signatureFor(ctx, name)
  signature != nil and not signature.hasResult

proc lowerEffectCall(
    L: Lowerer, ctx: Ctx, n: PNode, onResult: proc(ctx: Ctx, value: Form): Form
): Form =
  let (name, signature, args) = L.effectSignature(ctx, n)
  if signature == nil:
    # A mutator such as add or inc: compute the new value and store it back.
    let lv = L.toLValue(ctx, args[0])
    var updated = call(n, mutators[name], L.readLValue(ctx, lv))
    if name in ["inc", "dec"] and args.len == 1:
      updated.elements.add(intForm(1))
    for i in 1 ..< args.len:
      updated.elements.add(L.lowerExpr(ctx, args[i]))
    return L.writeLValue(
      ctx,
      lv,
      updated,
      proc(c: Ctx): Form =
        onResult(c, nilForm()),
    )
  let arguments = L.matchArgs(ctx, n, signature, args)
  var invocation = listForm(n, [sym(signature.clove, n)])
  var targets: seq[LValue]
  for i, param in signature.params:
    if param.isVar:
      let lv = L.toLValue(ctx, arguments[i])
      targets.add(lv)
      invocation.elements.add(L.readLValue(ctx, lv))
    else:
      invocation.elements.add(L.lowerExpr(ctx, arguments[i]).coerce(param.typ))
  if not signature.hasResult and signature.varCount == 1:
    return L.writeLValue(
      ctx,
      targets[0],
      invocation,
      proc(c: Ctx): Form =
        onResult(c, nilForm()),
    )
  let returned = L.fresh("returned")
  proc store(c: Ctx, index: int): Form =
    if index == targets.len:
      return onResult(c, nthForm(n, sym(returned), 0))
    L.writeLValue(
      c,
      targets[index],
      nthForm(n, sym(returned), index + 1),
      proc(next: Ctx): Form =
        store(next, index + 1),
    )

  letForm(n, [(returned, invocation)], store(ctx, 0))

proc lowerValueOrEffect(
    L: Lowerer, ctx: Ctx, n: PNode, onValue: proc(ctx: Ctx, value: Form): Form
): Form =
  ## Lower the value of an assignment, which may be a call with `var` arguments.
  if n.kind in {nkCall, nkCommand} and L.effectSignature(ctx, n)[1] != nil:
    return L.lowerEffectCall(ctx, n, onValue)
  onValue(ctx, L.lowerExpr(ctx, n))

proc lowerDecl(L: Lowerer, ctx: Ctx, n: PNode, index: int, rest: Rest): Form =
  if index >= n.len:
    return rest(ctx)
  let defs = n[index]
  let kind = if n.kind == nkVarSection: bkVar else: bkLocal
  if defs.kind == nkVarTuple:
    let init = defs[^1]
    return L.lowerValueOrEffect(
      ctx,
      init,
      proc(c: Ctx, value: Form): Form =
        let packed = L.fresh("tuple")
        var inner = c
        var bindings = @[(packed, value)]
        for i in 0 ..< defs.len - 2:
          if defs[i].isIdent("_"):
            continue
          let element = nthForm(defs, sym(packed), i)
          bindings.add((L.declare(inner, L.identName(defs[i]), kind), element))
        letForm(defs, bindings, L.lowerDecl(inner, n, index + 1, rest)),
    )
  proc bindName(c: Ctx, nameIndex: int): Form =
    if nameIndex >= defs.len - 2:
      return L.lowerDecl(c, n, index + 1, rest)
    let init = defs[^1]
    let name = L.identName(defs[nameIndex])
    proc bindValue(c2: Ctx, value: Form): Form =
      var inner = c2
      let clove = L.declare(inner, name, kind, typ = defs[^2])
      letForm(defs, [(clove, value)], bindName(inner, nameIndex + 1))

    if init.kind == nkEmpty:
      bindValue(c, L.defaultFor(c, defs[^2]))
    else:
      L.lowerValueOrEffect(
        c,
        init,
        proc(c3: Ctx, value: Form): Form =
          bindValue(c3, value.coerce(defs[^2])),
      )

  bindName(ctx, 0)

proc lowerIf(
    L: Lowerer,
    ctx: Ctx,
    n: PNode,
    conditions: seq[Form],
    bodies: seq[PNode],
    otherwise: PNode,
    wrap: proc(body: Form): Form,
    rest: Rest,
    fin: Fin,
    last, wantValue: bool,
): Form =
  ## Lower `if` and `case` statements. A branch that jumps away takes a copy of
  ## the statements after it. Otherwise the branches produce the variables they
  ## assign, which are rebound once after the `if`.
  if last or hasJump(n):
    let next: Fin =
      if last:
        fin
      else:
        proc(c: Ctx, value: Form, hasValue: bool): Form =
          rest(ctx)
    var form =
      if otherwise == nil:
        next(ctx, nilForm(), false)
      else:
        L.lowerStmts(ctx, statements(otherwise), 0, next, wantValue and last)
    for i in countdown(conditions.high, 0):
      form = ifForm(
        n,
        conditions[i],
        L.lowerStmts(ctx, statements(bodies[i]), 0, next, wantValue and last),
        form,
      )
    return wrap(form)
  let changed = L.mergeVars(ctx, n)
  let produce = proc(c: Ctx, value: Form, hasValue: bool): Form =
    pack(changed)
  var form =
    if otherwise == nil:
      pack(changed)
    else:
      L.lowerStmts(ctx, statements(otherwise), 0, produce, false)
  for i in countdown(conditions.high, 0):
    form = ifForm(
      n,
      conditions[i],
      L.lowerStmts(ctx, statements(bodies[i]), 0, produce, false),
      form,
    )
  L.unpack(n, changed, wrap(form), rest(ctx))

proc identity(body: Form): Form =
  body

proc loopExit(L: Lowerer, n: PNode, tagged: bool, state: seq[string]): Form =
  if tagged:
    vecForm(n, @[intForm(0)] & symbols(state))
  else:
    pack(state)

proc afterLoop(
    L: Lowerer,
    ctx: Ctx,
    n: PNode,
    tagged: bool,
    state: seq[string],
    loop: Form,
    rest: Rest,
): Form =
  ## Continue after a loop. A loop containing `return` yields `[1 exit]` for a
  ## return and `[0 state...]` otherwise.
  if not tagged:
    return L.unpack(n, state, loop, rest(ctx))
  let outcome = L.fresh("outcome")
  var bindings: seq[(string, Form)]
  for i, name in state:
    bindings.add((name, nthForm(n, sym(outcome), i + 1)))
  letForm(
    n,
    [(outcome, loop)],
    ifForm(
      n,
      call(n, "=", nthForm(n, sym(outcome), 0), intForm(1)),
      ctx.jumps.onReturn(ctx, n, nthForm(n, sym(outcome), 1)),
      letForm(n, bindings, rest(ctx)),
    ),
  )

proc loopJumps(L: Lowerer, tagged: bool, state: seq[string], next: seq[Form]): Jumps =
  let exit = L.loopExit(nil, tagged, state)
  Jumps(
    onReturn: proc(c: Ctx, at: PNode, value: Form): Form =
      vecForm(at, [intForm(1), value]),
    onBreak: proc(c: Ctx, at: PNode): Form =
      exit,
    onContinue: proc(c: Ctx, at: PNode): Form =
      call(at, "recur", next),
  )

proc loopBindings(n: PNode, first: seq[(string, Form)], state: seq[string]): Form =
  result = Form(kind: FormKind.Vector, span: spanAt(n))
  for (name, value) in first:
    result.elements.add(sym(name))
    result.elements.add(value)
  for name in state:
    result.elements.add(sym(name))
    result.elements.add(sym(name))

proc lowerWhile(L: Lowerer, ctx: Ctx, n: PNode, rest: Rest): Form =
  let state = L.mergeVars(ctx, n)
  let tagged = hasReturn(n[1])
  let recur = call(n, "recur", symbols(state))
  var inner = ctx
  inner.jumps = L.loopJumps(tagged, state, symbols(state))
  let body = L.lowerStmts(
    inner,
    statements(n[1]),
    0,
    proc(c: Ctx, value: Form, hasValue: bool): Form =
      recur,
    false,
  )
  let loop = listForm(
    n,
    [
      sym("loop", n),
      loopBindings(n, @[], state),
      ifForm(n, L.lowerExpr(ctx, n[0]), body, L.loopExit(n, tagged, state)),
    ],
  )
  L.afterLoop(ctx, n, tagged, state, loop, rest)

proc lowerFor(L: Lowerer, ctx: Ctx, n: PNode, rest: Rest): Form =
  let iterable = n[^2]
  let body = n[^1]
  var variables: seq[PNode]
  for i in 0 ..< n.len - 2:
    variables.add(n[i])
  let state = L.mergeVars(ctx, n)
  let tagged = hasReturn(body)
  var inner = ctx

  # Counting loops: a .. b, a ..< b, countup, and countdown.
  var counting = false
  var start, stop, step: Form
  var test = "<"
  var down = false
  if iterable.kind == nkInfix and iterable[0].kind == nkIdent and
      iterable[0].ident.s in ["..", "..<"]:
    counting = true
    start = L.lowerExpr(ctx, iterable[1])
    stop = L.lowerExpr(ctx, iterable[2])
    step = intForm(1)
    test = if iterable[0].ident.s == "..": "<=" else: "<"
  elif iterable.kind in {nkCall, nkCommand} and iterable[0].kind == nkIdent and
      iterable[0].ident.s in ["countup", "countdown"] and iterable.len in 3 .. 4:
    counting = true
    down = iterable[0].ident.s == "countdown"
    start = L.lowerExpr(ctx, iterable[1])
    stop = L.lowerExpr(ctx, iterable[2])
    step =
      if iterable.len == 4:
        L.lowerExpr(ctx, iterable[3])
      else:
        intForm(1)
    test = if down: ">=" else: "<="

  if counting:
    if variables.len != 1:
      L.fail(n, "a counting loop takes one variable")
    let counter = L.declare(inner, L.identName(variables[0]), bkLocal)
    var bindings: seq[(string, Form)]
    var limit = stop
    if not stop.isSimple or stop.kind == FormKind.Symbol:
      let name = L.fresh("stop")
      bindings.add((name, stop))
      limit = sym(name)
    var stepForm = step
    if not step.isSimple:
      let name = L.fresh("step")
      bindings.add((name, step))
      stepForm = sym(name)
    let advance = call(n, if down: "-" else: "+", sym(counter), stepForm)
    let next = @[advance] & symbols(state)
    inner.jumps = L.loopJumps(tagged, state, next)
    let lowered = L.lowerStmts(
      inner,
      statements(body),
      0,
      proc(c: Ctx, value: Form, hasValue: bool): Form =
        call(n, "recur", next),
      false,
    )
    let loop = listForm(
      n,
      [
        sym("loop", n),
        loopBindings(n, @[(counter, start)], state),
        ifForm(
          n, call(n, test, sym(counter), limit), lowered, L.loopExit(n, tagged, state)
        ),
      ],
    )
    return L.afterLoop(ctx, n, tagged, state, letForm(n, bindings, loop), rest)

  # Collection loops iterate a vector made by nim-items, nim-pairs, nim-keys, or nim-values.
  var helper = if variables.len == 2: "nim-pairs" else: "nim-items"
  var source = iterable
  let (name, args) = callParts(iterable)
  if name in ["items", "pairs", "keys", "values"] and args.len == 1 and
      not ctx.lookup(name)[0] and name notin L.procs:
    helper = "nim-" & name
    source = args[0]
  elif name in ["mitems", "mpairs"]:
    L.fail(iterable, name & " is not supported; Clove collections are immutable")
  if variables.len > 2:
    L.fail(n, "for loops take one or two variables")
  let items = L.fresh("items")
  let count = L.fresh("count")
  let index = L.fresh("index")
  let element = call(n, "nth", sym(items), sym(index))
  var bindings: seq[(string, Form)]
  if variables.len == 2:
    let pair = L.fresh("pair")
    bindings.add((pair, element))
    bindings.add(
      (L.declare(inner, L.identName(variables[0]), bkLocal), nthForm(n, sym(pair), 0))
    )
    bindings.add(
      (L.declare(inner, L.identName(variables[1]), bkLocal), nthForm(n, sym(pair), 1))
    )
  elif variables[0].kind == nkVarTuple:
    let packed = L.fresh("tuple")
    bindings.add((packed, element))
    let names = variables[0]
    for i in 0 ..< names.len - 1:
      if names[i].kind == nkEmpty:
        continue
      bindings.add(
        (L.declare(inner, L.identName(names[i]), bkLocal), nthForm(n, sym(packed), i))
      )
  else:
    bindings.add((L.declare(inner, L.identName(variables[0]), bkLocal), element))
  let next = @[call(n, "+", sym(index), intForm(1))] & symbols(state)
  inner.jumps = L.loopJumps(tagged, state, next)
  let lowered = L.lowerStmts(
    inner,
    statements(body),
    0,
    proc(c: Ctx, value: Form, hasValue: bool): Form =
      call(n, "recur", next),
    false,
  )
  let loop = listForm(
    n,
    [
      sym("loop", n),
      loopBindings(n, @[(index, intForm(0))], state),
      ifForm(
        n,
        call(n, "<", sym(index), sym(count)),
        letForm(n, bindings, lowered),
        L.loopExit(n, tagged, state),
      ),
    ],
  )
  let prepared = letForm(
    n,
    [
      (items, call(n, helper, L.lowerExpr(ctx, source))),
      (count, call(n, "count", sym(items))),
    ],
    loop,
  )
  L.afterLoop(ctx, n, tagged, state, prepared, rest)

proc exceptionTest(L: Lowerer, branch: PNode, error: Form): (Form, string) =
  ## The condition for an except branch and the name it binds with `as`, if any.
  var types: seq[string]
  var bound = ""
  for i in 0 ..< branch.len - 1:
    let typ = branch[i]
    if typ.kind == nkInfix and typ[0].isIdent("as"):
      types.add(L.typeName(typ[1]))
      bound = L.identName(typ[2])
    else:
      types.add(L.typeName(typ))
  if types.len == 0:
    return (boolForm(true), bound)
  var members = Form(kind: FormKind.Set, span: spanAt(branch))
  for name in types:
    if name in catchAll:
      return (boolForm(true), bound)
    for subtype in L.subtypes(name):
      members.elements.add(sym(subtype))
    if L.subtypes(name).len == 0:
      members.elements.add(sym(name))
  (
    call(branch, "contains?", quoted(members), call(branch, "record-type", error)),
    bound,
  )

proc lowerHandler(
    L: Lowerer,
    ctx: Ctx,
    n: PNode,
    error: string,
    lowerBody: proc(c: Ctx, body: PNode): Form,
): Form =
  ## Dispatch a caught value to the first matching except branch, or rethrow it.
  result = call(n, "throw", sym(error))
  for i in countdown(n.len - 1, 1):
    let branch = n[i]
    if branch.kind == nkFinally:
      L.fail(branch, "finally is not supported")
    let (test, bound) = L.exceptionTest(branch, sym(error))
    var inner = ctx
    inner.exception = error
    var body: Form
    if bound.len > 0:
      let name = L.declare(inner, bound, bkLocal)
      body = letForm(branch, [(name, sym(error))], lowerBody(inner, branch[^1]))
    else:
      body = lowerBody(inner, branch[^1])
    result =
      if test.kind == FormKind.Bool and test.boolean:
        body
      else:
        ifForm(branch, test, body, result)

proc tryForm(n: PNode, error: string, body, handler: Form): Form =
  listForm(
    n,
    [
      sym("try", n),
      body,
      listForm(n, [sym("catch", n), kw("default", n), sym(error, n), handler]),
    ],
  )

proc lowerTryExpr(L: Lowerer, ctx: Ctx, n: PNode): Form =
  let error = L.fresh("error")
  tryForm(
    n,
    error,
    L.lowerValueBlock(ctx, n[0]),
    L.lowerHandler(
      ctx,
      n,
      error,
      proc(c: Ctx, body: PNode): Form =
        L.lowerValueBlock(c, body),
    ),
  )

proc lowerTry(
    L: Lowerer, ctx: Ctx, n: PNode, rest: Rest, fin: Fin, last, wantValue: bool
): Form =
  ## A try body cannot jump out with `recur`, so it returns `[tag value state...]`:
  ## tag 0 finishes with `value`, 1 returns it, 2 breaks, 3 continues the loop,
  ## and 4 finishes without a value.
  let state = L.mergeVars(ctx, n)
  let error = L.fresh("error")
  let valued = last and wantValue
  if not hasJump(n) and not valued:
    let produce = proc(c: Ctx, value: Form, hasValue: bool): Form =
      pack(state)
    let form = tryForm(
      n,
      error,
      L.lowerStmts(ctx, statements(n[0]), 0, produce, false),
      L.lowerHandler(
        ctx,
        n,
        error,
        proc(c: Ctx, body: PNode): Form =
          L.lowerStmts(c, statements(body), 0, produce, false),
      ),
    )
    let after =
      if last:
        fin(ctx, nilForm(), false)
      else:
        rest(ctx)
    return L.unpack(n, state, form, after)

  var used: set[JumpKind]
  proc tagged(tag: int, value: Form): Form =
    vecForm(n, @[intForm(tag), value] & symbols(state))

  var inner = ctx
  inner.jumps = Jumps(
    onReturn: proc(c: Ctx, at: PNode, exit: Form): Form =
      used.incl(jkReturn)
      tagged(1, exit),
    onBreak: proc(c: Ctx, at: PNode): Form =
      if ctx.jumps == nil or ctx.jumps.onBreak == nil:
        L.fail(at, "break outside a loop")
      used.incl(jkBreak)
      tagged(2, nilForm()),
    onContinue: proc(c: Ctx, at: PNode): Form =
      if ctx.jumps == nil or ctx.jumps.onContinue == nil:
        L.fail(at, "continue outside a loop")
      used.incl(jkContinue)
      tagged(3, nilForm()),
  )
  let finish = proc(c: Ctx, value: Form, hasValue: bool): Form =
    if hasValue or not valued:
      tagged(0, value)
    else:
      tagged(4, nilForm())
  let form = tryForm(
    n,
    error,
    L.lowerStmts(inner, statements(n[0]), 0, finish, valued),
    L.lowerHandler(
      inner,
      n,
      error,
      proc(c: Ctx, body: PNode): Form =
        L.lowerStmts(c, statements(body), 0, finish, valued),
    ),
  )
  let outcome = L.fresh("outcome")
  let tag = nthForm(n, sym(outcome), 0)
  let value = nthForm(n, sym(outcome), 1)
  var dispatch =
    if not last:
      rest(ctx)
    elif valued:
      ifForm(
        n,
        call(n, "=", tag, intForm(4)),
        fin(ctx, nilForm(), false),
        fin(ctx, value, true),
      )
    else:
      fin(ctx, nilForm(), false)
  let checks = [(jkContinue, 3), (jkBreak, 2), (jkReturn, 1)]
  for (kind, number) in checks:
    if kind in used:
      let target =
        case kind
        of jkReturn:
          ctx.jumps.onReturn(ctx, n, value)
        of jkBreak:
          ctx.jumps.onBreak(ctx, n)
        of jkContinue:
          ctx.jumps.onContinue(ctx, n)
      dispatch = ifForm(n, call(n, "=", tag, intForm(number)), target, dispatch)
  var bindings = @[(outcome, form)]
  for i, name in state:
    bindings.add((name, nthForm(n, sym(outcome), i + 2)))
  letForm(n, bindings, dispatch)

proc lowerRaise(L: Lowerer, ctx: Ctx, n: PNode): Form =
  if n[0].kind == nkEmpty:
    if ctx.exception.len == 0:
      L.fail(n, "a bare raise is only allowed in an except branch")
    return call(n, "throw", sym(ctx.exception, n))
  call(n, "throw", L.lowerExpr(ctx, n[0]))

proc lowerNestedProc(L: Lowerer, ctx: Ctx, n: PNode, rest: Rest): Form =
  let name = L.procName(n)
  let signature = L.collectSignature(n, name)
  if signature.forward:
    L.fail(n, "nested forward declarations are not supported")
  var inner = ctx
  let clove = L.declare(inner, name, bkProc, signature)
  signature.clove = clove
  letForm(n, [(clove, L.lowerProcForm(ctx, n, clove, signature, false))], rest(inner))

proc lowerStmts(
    L: Lowerer, ctx: Ctx, stmts: seq[PNode], i: int, fin: Fin, wantValue: bool
): Form =
  if i >= stmts.len:
    return fin(ctx, nilForm(), false)
  let n = stmts[i]
  let last = i == stmts.high
  let rest: Rest = proc(c: Ctx): Form =
    L.lowerStmts(c, stmts, i + 1, fin, wantValue)
  case n.kind
  of nkLetSection, nkVarSection, nkConstSection:
    L.lowerDecl(ctx, n, 0, rest)
  of nkAsgn:
    let lv = L.toLValue(ctx, n[0])
    L.lowerValueOrEffect(
      ctx,
      n[1],
      proc(c: Ctx, value: Form): Form =
        L.writeLValue(c, lv, value, rest),
    )
  of nkInfix:
    let op = L.identName(n[0])
    if op in compoundAssignments:
      let lv = L.toLValue(ctx, n[1])
      let head =
        case op
        of "&=":
          "nim-concat"
        else:
          op[0 .. ^2]
      let value = call(n, head, L.readLValue(ctx, lv), L.lowerExpr(ctx, n[2]))
      L.writeLValue(ctx, lv, value, rest)
    elif last and wantValue:
      fin(ctx, L.lowerExpr(ctx, n), true)
    else:
      doForm(n, L.lowerExpr(ctx, n), rest(ctx))
  of nkCall, nkCommand, nkDotExpr:
    if L.effectSignature(ctx, n)[0].len > 0:
      L.lowerEffectCall(
        ctx,
        n,
        proc(c: Ctx, value: Form): Form =
          rest(c),
      )
    elif last and wantValue and not L.isVoidCall(ctx, n):
      fin(ctx, L.lowerExpr(ctx, n), true)
    else:
      let after = rest(ctx)
      if after.kind == FormKind.Nil and L.isVoidCall(ctx, n):
        # A void call already evaluates to nil.
        L.lowerExpr(ctx, n)
      else:
        doForm(n, L.lowerExpr(ctx, n), after)
  of nkDiscardStmt:
    if n[0].kind == nkEmpty:
      rest(ctx)
    elif n[0].kind in {nkCall, nkCommand} and L.effectSignature(ctx, n[0])[1] != nil:
      L.lowerEffectCall(
        ctx,
        n[0],
        proc(c: Ctx, value: Form): Form =
          rest(c),
      )
    else:
      doForm(n, L.lowerExpr(ctx, n[0]), rest(ctx))
  of nkIfStmt:
    var conditions: seq[Form]
    var bodies: seq[PNode]
    var otherwise: PNode = nil
    for branch in n:
      if branch.kind == nkElifBranch:
        conditions.add(L.lowerExpr(ctx, branch[0]))
        bodies.add(branch[1])
      else:
        otherwise = branch[0]
    L.lowerIf(
      ctx, n, conditions, bodies, otherwise, identity, rest, fin, last, wantValue
    )
  of nkCaseStmt:
    let subject = L.lowerExpr(ctx, n[0])
    var name = ""
    var test = subject
    if not subject.isSimple or subject.kind == FormKind.Symbol:
      name = L.fresh("case")
      test = sym(name)
    var conditions: seq[Form]
    var bodies: seq[PNode]
    var otherwise: PNode = nil
    for k in 1 ..< n.len:
      let branch = n[k]
      if branch.kind == nkElse:
        otherwise = branch[0]
      else:
        conditions.add(L.caseTest(ctx, branch, test))
        bodies.add(branch[^1])
    let wrap = proc(body: Form): Form =
      if name.len == 0:
        body
      else:
        letForm(n, [(name, subject)], body)
    L.lowerIf(ctx, n, conditions, bodies, otherwise, wrap, rest, fin, last, wantValue)
  of nkWhileStmt:
    L.lowerWhile(ctx, n, rest)
  of nkForStmt:
    L.lowerFor(ctx, n, rest)
  of nkBreakStmt:
    if n[0].kind != nkEmpty:
      L.fail(n, "labeled break is not supported")
    if ctx.jumps == nil or ctx.jumps.onBreak == nil:
      L.fail(n, "break outside a loop")
    ctx.jumps.onBreak(ctx, n)
  of nkContinueStmt:
    if ctx.jumps == nil or ctx.jumps.onContinue == nil:
      L.fail(n, "continue outside a loop")
    ctx.jumps.onContinue(ctx, n)
  of nkReturnStmt:
    if ctx.fn == nil or ctx.jumps == nil or ctx.jumps.onReturn == nil:
      L.fail(n, "return outside a proc")
    let value =
      if n[0].kind == nkEmpty:
        L.resultValue(ctx)
      else:
        L.lowerExpr(ctx, n[0])
    ctx.jumps.onReturn(ctx, n, exitValue(ctx, value))
  of nkRaiseStmt:
    L.lowerRaise(ctx, n)
  of nkTryStmt:
    L.lowerTry(ctx, n, rest, fin, last, wantValue)
  of nkBlockStmt:
    if n[0].kind != nkEmpty and findJump(n[1], false, {jkBreak}):
      L.fail(n, "labeled blocks are not supported")
    var inner = ctx
    let outer = ctx.jumps
    inner.jumps = Jumps(
      onReturn: if outer == nil: nil else: outer.onReturn,
      onBreak: proc(c: Ctx, at: PNode): Form =
        L.fail(at, "break out of a block is not supported"),
      onContinue: if outer == nil: nil else: outer.onContinue,
    )
    let next: Fin =
      if last:
        fin
      else:
        proc(c: Ctx, value: Form, hasValue: bool): Form =
          rest(ctx)
    L.lowerStmts(inner, statements(n[1]), 0, next, wantValue and last)
  of nkProcDef, nkFuncDef:
    L.lowerNestedProc(ctx, n, rest)
  of nkTypeSection:
    L.fail(n, "type sections must be at the top level")
  of nkImportStmt, nkFromStmt, nkImportExceptStmt, nkExportStmt, nkPragma, nkMixinStmt,
      nkBindStmt:
    rest(ctx)
  of nkIncludeStmt:
    L.fail(n, "include is not supported")
  of nkWhenStmt:
    L.fail(n, "when is not supported")
  of nkDefer:
    L.fail(n, "defer is not supported")
  of nkTemplateDef, nkMacroDef, nkIteratorDef, nkMethodDef, nkConverterDef:
    let what =
      case n.kind
      of nkTemplateDef: "templates"
      of nkMacroDef: "macros"
      of nkIteratorDef: "iterators"
      of nkMethodDef: "methods"
      else: "converters"
    L.fail(n, what & " are not supported")
  of nkAsmStmt:
    L.fail(n, "asm is not supported")
  else:
    if last and wantValue:
      fin(ctx, L.lowerExpr(ctx, n), true)
    else:
      doForm(n, L.lowerExpr(ctx, n), rest(ctx))

# Procs

proc lowerProcForm(
    L: Lowerer, ctx: Ctx, n: PNode, name: string, signature: ProcSig, defn: bool
): Form =
  ## `(fn name [params] body)`, or `(defn name ...)` for a module proc.
  let params = n[paramsPos]
  let body = n[bodyPos]
  if n.kind notin {nkLambda, nkDo} and n[genericParamsPos].kind != nkEmpty:
    discard # Generic parameters do not affect dynamically typed code.
  let fn = FnInfo(
    hasResult: params.len > 0 and params[0].kind != nkEmpty,
    resultType:
      if params.len > 0:
        params[0]
      else:
        nil,
  )
  var inner = ctx
  inc inner.depth
  inner.fn = fn
  inner.exception = ""
  inner.jumps = Jumps(
    onReturn: proc(c: Ctx, at: PNode, exit: Form): Form =
      exit
  )
  inner.assigned = L.assignedIn(ctx, body)
  var paramForms: seq[Form]
  for i in 1 ..< params.len:
    let defs = params[i]
    let isVar = defs[^2].kind == nkVarTy
    for j in 0 ..< defs.len - 2:
      let clove = L.declare(inner, L.identName(defs[j]), if isVar: bkVar else: bkLocal)
      paramForms.add(sym(clove, defs[j]))
      if isVar:
        fn.varParams.add(clove)
  fn.usesResult = fn.hasResult and mentions(body, "result")
  if fn.usesResult:
    fn.resultClove = L.declare(inner, "result", bkVar)
  let lowered = L.lowerStmts(
    inner,
    statements(body),
    0,
    proc(c: Ctx, value: Form, hasValue: bool): Form =
      exitValue(
        c,
        if hasValue:
          value
        else:
          L.resultValue(c),
      ),
    fn.hasResult,
  )
  let wrapped =
    if fn.usesResult:
      letForm(n, [(fn.resultClove, L.defaultFor(ctx, fn.resultType))], lowered)
    else:
      lowered
  result = listForm(n, [sym(if defn: "defn" else: "fn", n)])
  if name.len > 0:
    result.elements.add(sym(name, n))
  result.elements.add(vecForm(params, paramForms))
  result.elements.add(wrapped)

# Modules

proc topContext(L: Lowerer): Ctx =
  for name in L.globals:
    result.scope[name] = Binding(kind: bkGlobal, clove: cloveName(name))

proc lowerTopDecl(L: Lowerer, ctx: Ctx, n: PNode): seq[Form] =
  for defs in n:
    if defs.kind == nkVarTuple:
      let packed = L.fresh("tuple")
      var body = call(defs, "do")
      for i in 0 ..< defs.len - 2:
        if defs[i].isIdent("_"):
          continue
        body.elements.add(
          call(
            defs,
            "def",
            sym(cloveName(L.identName(defs[i]))),
            nthForm(defs, sym(packed), i),
          )
        )
      result.add(letForm(defs, [(packed, L.lowerExpr(ctx, defs[^1]))], body))
      continue
    let init = defs[^1]
    if defs.len == 3 and init.kind in {nkCall, nkCommand} and
        L.effectSignature(ctx, init)[1] != nil:
      let name = cloveName(L.identName(defs[0]))
      result.add(
        L.lowerEffectCall(
          ctx,
          init,
          proc(c: Ctx, value: Form): Form =
            call(defs, "def", sym(name, defs[0]), value),
        )
      )
      continue
    for i in 0 ..< defs.len - 2:
      let name = cloveName(L.identName(defs[i]))
      let value =
        if init.kind == nkEmpty:
          L.defaultFor(ctx, defs[^2])
        else:
          L.lowerExpr(ctx, init).coerce(defs[^2])
      result.add(call(defs, "def", sym(name, defs[i]), value))

proc lower*(L: Lowerer, source: string, sourceName = "<nim>"): seq[Form] =
  ## Lower Nim source to Clove forms in order, keeping its declarations for later calls.
  ## Raise `NimSyntaxError` for invalid or unsupported syntax.
  L.sourceName = sourceName
  let stmts = statements(parseNimSource(source, sourceName))
  L.collectDeclarations(stmts)
  let ctx = L.topContext()
  for n in stmts:
    case n.kind
    of nkTypeSection, nkImportStmt, nkFromStmt, nkImportExceptStmt, nkExportStmt,
        nkPragma:
      discard
    of nkProcDef, nkFuncDef:
      let name = L.procName(n)
      let signature = L.procs[name]
      if n[bodyPos].kind != nkEmpty:
        result.add(L.lowerProcForm(ctx, n, signature.clove, signature, true))
    of nkLetSection, nkVarSection, nkConstSection:
      for form in L.lowerTopDecl(ctx, n):
        result.add(form)
    else:
      var assignedCtx = ctx
      assignedCtx.assigned = L.assignedIn(ctx, n)
      result.add(
        L.lowerStmts(
          assignedCtx,
          @[n],
          0,
          proc(c: Ctx, value: Form, hasValue: bool): Form =
            if hasValue:
              value
            else:
              nilForm(),
          true,
        )
      )
