## Lower Clove forms to opcodes, resolving lexical bindings to frame slots.

import std/options
import ../[box, immvec]
import ./[builtins, bytecode, values]

type
  RecurTarget = object
    ## Where `recur` stores its arguments and resumes: a `loop` or a function body.
    active: bool
    start: int
    slots: seq[int]

  Compiler = object
    code: FunctionCode
    instructions: seq[Instruction]
    locals, captures: TrieMap[ImmStr, int]
    parent: ptr Compiler
    recur: RecurTarget

proc emit(c: var Compiler, opcode: Opcode, at: SourcePosition, operand = 0) =
  c.instructions.add(Instruction(opcode: opcode, operand: operand))
  c.code.positions.add(at)

proc finish(c: var Compiler): Box[FunctionCode] =
  c.code.instructions = toImmVec(move(c.instructions))
  box(move(c.code))

proc emitConstant(
    c: var Compiler, at: SourcePosition, value: sink Value, opcode = opConstant
) =
  c.emit(opcode, at, c.code.constants.len)
  c.code.constants.add(value)

proc emitText(c: var Compiler, opcode: Opcode, at: SourcePosition, text: ImmStr) =
  c.emitConstant(at, Value(kind: ValueKind.String, text: text), opcode)

const globalBuiltinNames = @builtinNames & "deref"

proc emitGlobal(c: var Compiler, at: SourcePosition, name: ImmStr) =
  const prefix = "clojure.core/"
  let qualified = name.startsWith(prefix)
  let builtin =
    if qualified:
      name[prefix.len .. ^1]
    else:
      name
  for candidate in globalBuiltinNames:
    if builtin == candidate:
      # Qualified builtin names cannot be defined in a session. Unqualified
      # names keep the runtime global lookup before falling back to the builtin.
      let opcode = if qualified: opConstant else: opLoadGlobal
      c.emitConstant(at, Value(kind: ValueKind.Builtin, text: builtin), opcode)
      return
  c.emitText(opLoadGlobal, at, name)

proc emitError(c: var Compiler, at: SourcePosition, message: string) =
  # A form can be skipped by an if or kept in a function that is never called.
  c.emitText(opError, at, message.toImmStr())

proc addLocal(c: var Compiler, name: ImmStr): int =
  result = c.code.localCount
  inc c.code.localCount
  c.locals[name] = result

proc findSlot(c: var Compiler, name: ImmStr): Option[Slot] =
  let local = c.locals.get(name)
  if local.isSome:
    return some(Slot(kind: SlotKind.Local, index: local.get()))
  if c.code.name.len > 0 and c.code.name == name:
    return some(Slot(kind: SlotKind.Self))
  let capture = c.captures.get(name)
  if capture.isSome:
    return some(Slot(kind: SlotKind.Capture, index: capture.get()))
  if c.parent != nil:
    let enclosing = c.parent[].findSlot(name)
    if enclosing.isSome:
      let index = c.code.captures.len
      c.code.captures.add(enclosing.get())
      c.captures[name] = index
      return some(Slot(kind: SlotKind.Capture, index: index))

proc validBinding*(form: Form): bool =
  form.kind == FormKind.Symbol and form.text != "&" and not form.text.contains('/')

proc checkArity(
    c: var Compiler, call: Form, name: string, minimum, maximum: int
): bool =
  let actual = call.elements.len - 1
  if actual in minimum .. maximum:
    return true
  let expected =
    if minimum == maximum:
      $minimum
    else:
      $minimum & " or " & $maximum
  c.emitError(
    call.span.start, name & " expects " & expected & " argument(s), got " & $actual
  )

proc compileForm(c: var Compiler, form: Form, quoted = false, tail = false)

proc compileBody(
    c: var Compiler, forms: TrieVec[Form], start: int, at: SourcePosition, tail = false
) =
  ## Compile forms for their last value. `tail` marks the last form as a
  ## tail position of the innermost `loop` or function, where `recur` is allowed.
  if start >= forms.len:
    c.emitConstant(at, Value())
  else:
    for i in start ..< forms.high:
      c.compileForm(forms[i])
      c.emit(opPop, forms[i].span.start)
    c.compileForm(forms[^1], tail = tail)

proc emitClosure(
    c, child: var Compiler, forms: TrieVec[Form], start: int, at: SourcePosition
) =
  child.compileBody(forms, start, at, tail = true)
  child.emit(opReturn, at)
  c.emit(opClosure, at, c.code.functions.len)
  c.code.functions.add(child.finish())

proc compileFunction(c: var Compiler, call: Form, paramIndex: int, name: ImmStr) =
  let at = call.span.start
  if paramIndex >= call.elements.len:
    c.emitError(at, "missing function parameter vector")
    return
  let params = call.elements[paramIndex]
  if params.kind != FormKind.Vector:
    c.emitError(params.span.start, "function parameters must be a vector")
    return

  var child = Compiler(
    code: FunctionCode(
      name: name, arity: params.elements.len, sourceName: c.code.sourceName
    ),
    parent: addr c,
    recur: RecurTarget(active: true),
  )
  var seen: TrieSet[ImmStr]
  for param in params.elements:
    if not validBinding(param):
      c.emitError(param.span.start, "parameter must be an unqualified symbol")
      return
    if param.text in seen:
      c.emitError(param.span.start, "duplicate parameter '" & $param.text & "'")
      return
    seen.incl(param.text)
    child.recur.slots.add(child.addLocal(param.text))

  c.emitClosure(child, call.elements, paramIndex + 1, at)

proc compileLet(c: var Compiler, call: Form, tail: bool, isLoop = false) =
  ## Compile `let` or `loop`. A loop body is a fresh tail position that `recur`
  ## re-enters after storing new values in the binding slots.
  let at = call.span.start
  let name = if isLoop: "loop" else: "let"
  if call.elements.len < 2:
    c.emitError(at, name & " requires a binding vector")
    return
  let bindings = call.elements[1]
  if bindings.kind != FormKind.Vector:
    c.emitError(bindings.span.start, name & " bindings must be a vector")
    return
  if bindings.elements.len mod 2 != 0:
    c.emitError(
      bindings.elements[^1].span.start, "missing value in " & name & " binding"
    )
    return
  let outer = c.locals
  let outerRecur = c.recur
  defer:
    c.locals = outer
    c.recur = outerRecur
  var slots: seq[int]
  for i in countup(0, bindings.elements.len - 1, 2):
    let binding = bindings.elements[i]
    if not validBinding(binding):
      c.emitError(binding.span.start, "binding must be an unqualified symbol")
      return
    c.compileForm(bindings.elements[i + 1])
    let slot = c.addLocal(binding.text)
    slots.add(slot)
    c.emit(opStoreLocal, binding.span.start, slot)
  if isLoop:
    c.recur = RecurTarget(active: true, start: c.instructions.len, slots: slots)
  c.compileBody(call.elements, 2, at, tail = tail or isLoop)

proc compileRecur(c: var Compiler, call: Form, tail: bool) =
  let at = call.span.start
  if not c.recur.active:
    c.emitError(at, "recur must be inside a loop or function")
    return
  if not tail:
    c.emitError(at, "recur must be in tail position")
    return
  let arity = call.elements.len - 1
  if arity != c.recur.slots.len:
    c.emitError(
      at, "recur expects " & $c.recur.slots.len & " argument(s), got " & $arity
    )
    return
  # Evaluate every argument before replacing any binding.
  for i in 1 .. arity:
    c.compileForm(call.elements[i])
  for i in countdown(c.recur.slots.high, 0):
    c.emit(opStoreLocal, at, c.recur.slots[i])
  c.emit(opJump, at, c.recur.start)

proc isCatchAll(form: Form): bool =
  case form.kind
  of FormKind.Keyword:
    form.text == "default"
  of FormKind.Symbol:
    $form.text in ["Exception", "Throwable", "Object"]
  else:
    false

proc compileTry(c: var Compiler, call: Form) =
  ## `(try body... (catch :default name handler...))` catches thrown values
  ## and runtime errors. Neither the body nor the handler is a tail position.
  let at = call.span.start
  let forms = call.elements
  var bodyEnd = forms.len
  var catchForm: Option[Form]
  for i in 1 ..< forms.len:
    let form = forms[i]
    if form.kind == FormKind.List and form.elements.len > 0 and
        form.elements[0].kind == FormKind.Symbol and
        $form.elements[0].text in ["catch", "finally"]:
      if form.elements[0].text == "finally":
        c.emitError(form.span.start, "finally is not supported")
        return
      if catchForm.isSome:
        c.emitError(form.span.start, "try supports one catch clause")
        return
      if i != forms.high:
        c.emitError(forms[i + 1].span.start, "catch must end the try form")
        return
      catchForm = some(form)
      bodyEnd = i
  var body = Form(kind: FormKind.List, span: call.span)
  for i in 1 ..< bodyEnd:
    body.elements.add(forms[i])
  if catchForm.isNone:
    c.compileBody(body.elements, 0, at)
    return
  let clause = catchForm.get()
  if clause.elements.len < 3:
    c.emitError(clause.span.start, "catch requires a type and a binding")
    return
  if not clause.elements[1].isCatchAll():
    c.emitError(
      clause.elements[1].span.start,
      "catch supports :default, Exception, Throwable, or Object",
    )
    return
  let binding = clause.elements[2]
  if not validBinding(binding):
    c.emitError(binding.span.start, "catch binding must be an unqualified symbol")
    return

  let enter = c.instructions.len
  c.emit(opTry, at)
  c.compileBody(body.elements, 0, at)
  c.emit(opEndTry, at)
  let skip = c.instructions.len
  c.emit(opJump, at)
  c.instructions[enter].operand = c.instructions.len
  let outer = c.locals
  let slot = c.addLocal(binding.text)
  c.emit(opStoreLocal, binding.span.start, slot)
  c.compileBody(clause.elements, 3, clause.span.start)
  c.locals = outer
  c.instructions[skip].operand = c.instructions.len

proc compileCall(c: var Compiler, call: Form, tail: bool) =
  let forms = call.elements
  let at = call.span.start
  if forms[0].kind == FormKind.Symbol:
    case $forms[0].text
    of "quote":
      if c.checkArity(call, "quote", 1, 1):
        c.compileForm(forms[1], quoted = true)
      return
    of "do":
      c.compileBody(forms, 1, at, tail)
      return
    of "loop":
      c.compileLet(call, tail, isLoop = true)
      return
    of "recur":
      c.compileRecur(call, tail)
      return
    of "try":
      c.compileTry(call)
      return
    of "throw":
      if c.checkArity(call, "throw", 1, 1):
        c.compileForm(forms[1])
        c.emit(opThrow, at)
      return
    of "future":
      var child =
        Compiler(code: FunctionCode(sourceName: c.code.sourceName), parent: addr c)
      c.emitClosure(child, forms, 1, at)
      c.emit(opFuture, at)
      return
    of "if":
      if c.checkArity(call, "if", 2, 3):
        c.compileForm(forms[1])
        let branch = c.instructions.len
        c.emit(opJumpIfFalse, at)
        c.compileForm(forms[2], tail = tail)
        let jump = c.instructions.len
        c.emit(opJump, at)
        c.instructions[branch].operand = c.instructions.len
        if forms.len == 4:
          c.compileForm(forms[3], tail = tail)
        else:
          c.emitConstant(at, Value())
        c.instructions[jump].operand = c.instructions.len
      return
    of "let":
      c.compileLet(call, tail)
      return
    of "fn":
      if forms.len > 1 and forms[1].kind == FormKind.Symbol:
        if validBinding(forms[1]):
          c.compileFunction(call, 2, forms[1].text)
        else:
          c.emitError(
            forms[1].span.start, "function name must be an unqualified symbol"
          )
      else:
        c.compileFunction(call, 1, ImmStr())
      return
    of "def", "defn":
      let isFunction = forms[0].text == "defn"
      if isFunction:
        if forms.len < 3:
          c.emitError(at, "defn requires a name and a parameter vector")
          return
      elif not c.checkArity(call, "def", 2, 2):
        return
      if not validBinding(forms[1]):
        c.emitError(
          forms[1].span.start, "definition name must be an unqualified symbol"
        )
        return
      if isFunction:
        c.compileFunction(call, 2, forms[1].text)
      else:
        c.compileForm(forms[2])
      c.emitText(opStoreGlobal, at, forms[1].text)
      return
    else:
      discard
  for form in forms:
    c.compileForm(form)
  c.emit(opCall, at, forms.len - 1)

proc compileForm(c: var Compiler, form: Form, quoted = false, tail = false) =
  let at = form.span.start
  case form.kind
  of FormKind.Nil:
    c.emitConstant(at, Value())
  of FormKind.Bool:
    c.emitConstant(at, Value(kind: ValueKind.Bool, boolean: form.boolean))
  of FormKind.Integer:
    c.emitConstant(at, Value(kind: ValueKind.Integer, integer: form.integer))
  of FormKind.Float:
    c.emitConstant(at, Value(kind: ValueKind.Float, floating: form.floating))
  of FormKind.String:
    c.emitConstant(at, Value(kind: ValueKind.String, text: form.text))
  of FormKind.Keyword:
    c.emitConstant(at, Value(kind: ValueKind.Keyword, text: form.text))
  of FormKind.Symbol:
    if quoted:
      c.emitConstant(at, Value(kind: ValueKind.Symbol, text: form.text))
    else:
      let slot = c.findSlot(form.text)
      if slot.isSome:
        let binding = slot.get()
        let opcode =
          case binding.kind
          of SlotKind.Local: opLoadLocal
          of SlotKind.Self: opLoadSelf
          of SlotKind.Capture: opLoadCapture
        c.emit(opcode, at, binding.index)
      else:
        c.emitGlobal(at, form.text)
  of FormKind.List, FormKind.Vector:
    if form.kind == FormKind.List and not quoted and form.elements.len > 0:
      c.compileCall(form, tail)
    else:
      let kind = if form.kind == FormKind.List: ValueKind.List else: ValueKind.Vector
      c.emitConstant(at, Value(kind: kind))
      for item in form.elements:
        c.compileForm(item, quoted)
        c.emit(opAppend, item.span.start)
  of FormKind.Map:
    c.emitConstant(at, Value(kind: ValueKind.Map))
    for entry in form.entries:
      c.compileForm(entry.key, quoted)
      c.emit(opCheckKey, entry.key.span.start)
      c.compileForm(entry.value, quoted)
      c.emit(opInsert, entry.key.span.start)
  of FormKind.Set:
    c.emitConstant(at, Value(kind: ValueKind.Set))
    for item in form.elements:
      c.compileForm(item, quoted)
      c.emit(opInclude, item.span.start)

proc compile*(form: Form, sourceName: string): Box[FunctionCode] =
  var c = Compiler(code: FunctionCode(sourceName: sourceName.toImmStr()))
  c.compileForm(form)
  c.emit(opReturn, form.span.start)
  c.finish()
