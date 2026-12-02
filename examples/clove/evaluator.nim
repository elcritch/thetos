## Evaluate Clove forms with lexical bindings and persistent collection values.

import std/[options, strutils]
import ./[builtins, values]

export values

type
  Interpreter* = object
    ## A session's global definitions. The default value starts an empty session.
    globals: TrieMap[ImmStr, Value]

  EvalError* = object of ValueError
    sourceName*: string
    position*: SourcePosition

  Scope = object
    locals: TrieMap[ImmStr, Value]
    sourceName: string

proc fail(scope: Scope, form: Form, message: string) {.noreturn.} =
  let at = form.span.start
  let error = newException(
    EvalError, scope.sourceName & ":" & $at.line & ":" & $at.column & ": " & message
  )
  error.sourceName = scope.sourceName
  error.position = at
  raise error

proc checkArity(scope: Scope, call: Form, name: string, minimum, maximum: int) =
  let actual = call.elements.len - 1
  if actual < minimum or actual > maximum:
    let expected =
      if minimum == maximum:
        $minimum
      else:
        $minimum & " or " & $maximum
    scope.fail(call, name & " expects " & expected & " argument(s), got " & $actual)

proc bindingName(scope: Scope, form: Form, role: string): ImmStr =
  if form.kind != FormKind.Symbol or form.text == "&" or form.text.contains('/'):
    scope.fail(form, role & " must be an unqualified symbol")
  form.text

proc resolve(vm: Interpreter, scope: Scope, form: Form): Value =
  let local = scope.locals.get(form.text)
  if local.isSome:
    return local.get()
  let global = vm.globals.get(form.text)
  if global.isSome:
    return global.get()
  var name = $form.text
  name.removePrefix("clojure.core/")
  if name in builtinNames:
    return Value(kind: ValueKind.Builtin, text: name.toImmStr())
  scope.fail(form, "unbound symbol '" & $form.text & "'")

proc evalForm(vm: var Interpreter, form: Form, scope: Scope, quoted = false): Value

proc evalBody(
    vm: var Interpreter, forms: TrieVec[Form], start: int, scope: Scope
): Value =
  if start < forms.len:
    for i in start ..< forms.high:
      discard vm.evalForm(forms[i], scope)
    result = vm.evalForm(forms[^1], scope)

proc makeFunction(scope: Scope, call: Form, paramIndex: int, name: ImmStr): Value =
  if paramIndex >= call.elements.len:
    scope.fail(call, "missing function parameter vector")
  let params = call.elements[paramIndex]
  if params.kind != FormKind.Vector:
    scope.fail(params, "function parameters must be a vector")
  let fn = CloveFunction(name: name, locals: scope.locals, sourceName: scope.sourceName)
  var names: TrieSet[ImmStr]
  for param in params.elements:
    let key = scope.bindingName(param, "parameter")
    if key in names:
      scope.fail(param, "duplicate parameter '" & $key & "'")
    names.incl(key)
    fn.params.add(key)
  for i in paramIndex + 1 ..< call.elements.len:
    fn.body.add(call.elements[i])
  Value(kind: ValueKind.Function, function: fn)

proc evalLet(vm: var Interpreter, call: Form, scope: Scope): Value =
  if call.elements.len < 2:
    scope.fail(call, "let requires a binding vector")
  let bindings = call.elements[1]
  if bindings.kind != FormKind.Vector:
    scope.fail(bindings, "let bindings must be a vector")
  if bindings.elements.len mod 2 != 0:
    scope.fail(bindings.elements[^1], "missing value in let binding")
  var nested = scope
  for i in countup(0, bindings.elements.len - 1, 2):
    let key = scope.bindingName(bindings.elements[i], "binding")
    let value = vm.evalForm(bindings.elements[i + 1], nested)
    nested.locals[key] = value
  vm.evalBody(call.elements, 2, nested)

proc invoke(
    vm: var Interpreter, callee: Value, args: openArray[Value], call: Form, scope: Scope
): Value =
  case callee.kind
  of ValueKind.Function:
    let fn = callee.function
    let label =
      if fn.name.len == 0:
        "fn"
      else:
        $fn.name
    scope.checkArity(call, label, fn.params.len, fn.params.len)
    var nested = Scope(locals: fn.locals, sourceName: fn.sourceName)
    if fn.name.len > 0:
      nested.locals[fn.name] = callee
    for i, key in fn.params:
      nested.locals[key] = args[i]
    result = vm.evalBody(fn.body, 0, nested)
  of ValueKind.Builtin:
    try:
      result = callBuiltin($callee.text, args)
    except ValueError as error:
      scope.fail(call, error.msg)
  of ValueKind.Keyword, ValueKind.Map:
    scope.checkArity(call, $callee.kind, 1, 2)
    let fallback =
      if args.len == 2:
        args[1]
      else:
        Value()
    if callee.kind == ValueKind.Keyword:
      result = lookup(args[0], callee, fallback)
    else:
      result = lookup(callee, args[0], fallback)
  of ValueKind.Set:
    scope.checkArity(call, "set lookup", 1, 1)
    result = lookup(callee, args[0], Value())
  of ValueKind.Vector:
    scope.checkArity(call, "vector lookup", 1, 1)
    let index = args[0]
    if index.kind != ValueKind.Integer:
      scope.fail(call, "vector index must be an integer")
    if index.integer < 0 or index.integer >= int64(callee.elements.len):
      scope.fail(call, "vector index out of range")
    result = callee.elements[int(index.integer)]
  else:
    scope.fail(call.elements[0], "cannot call a value of kind " & $callee.kind)

proc evalCall(vm: var Interpreter, call: Form, scope: Scope): Value =
  let forms = call.elements
  if forms[0].kind == FormKind.Symbol:
    case $forms[0].text
    of "quote":
      scope.checkArity(call, "quote", 1, 1)
      return vm.evalForm(forms[1], scope, quoted = true)
    of "do":
      return vm.evalBody(forms, 1, scope)
    of "if":
      scope.checkArity(call, "if", 2, 3)
      if vm.evalForm(forms[1], scope).truthy():
        return vm.evalForm(forms[2], scope)
      if forms.len == 4:
        return vm.evalForm(forms[3], scope)
      return Value()
    of "let":
      return vm.evalLet(call, scope)
    of "fn":
      if forms.len > 1 and forms[1].kind == FormKind.Symbol:
        return scope.makeFunction(call, 2, scope.bindingName(forms[1], "function name"))
      return scope.makeFunction(call, 1, ImmStr())
    of "def":
      scope.checkArity(call, "def", 2, 2)
      let name = scope.bindingName(forms[1], "definition name")
      result = vm.evalForm(forms[2], scope)
      vm.globals[name] = result
      return
    of "defn":
      if forms.len < 3:
        scope.fail(call, "defn requires a name and a parameter vector")
      let name = scope.bindingName(forms[1], "function name")
      result = scope.makeFunction(call, 2, name)
      vm.globals[name] = result
      return
    else:
      discard
  let callee = vm.evalForm(forms[0], scope)
  var args = newSeqOfCap[Value](forms.len - 1)
  for i in 1 ..< forms.len:
    args.add(vm.evalForm(forms[i], scope))
  vm.invoke(callee, args, call, scope)

proc evalForm(vm: var Interpreter, form: Form, scope: Scope, quoted = false): Value =
  case form.kind
  of FormKind.Nil:
    result = Value()
  of FormKind.Bool:
    result = Value(kind: ValueKind.Bool, boolean: form.boolean)
  of FormKind.Integer:
    result = Value(kind: ValueKind.Integer, integer: form.integer)
  of FormKind.String:
    result = Value(kind: ValueKind.String, text: form.text)
  of FormKind.Keyword:
    result = Value(kind: ValueKind.Keyword, text: form.text)
  of FormKind.Symbol:
    if quoted:
      result = Value(kind: ValueKind.Symbol, text: form.text)
    else:
      result = vm.resolve(scope, form)
  of FormKind.List, FormKind.Vector:
    if form.kind == FormKind.List and not quoted and form.elements.len > 0:
      return vm.evalCall(form, scope)
    let kind = if form.kind == FormKind.List: ValueKind.List else: ValueKind.Vector
    var sequence = Value(kind: kind)
    for item in form.elements:
      sequence.elements.add(vm.evalForm(item, scope, quoted))
    result = sequence
  of FormKind.Map:
    var entries: TrieMap[Value, Value]
    for entry in form.entries:
      let key = vm.evalForm(entry.key, scope, quoted)
      if key in entries:
        scope.fail(entry.key, "duplicate map key " & $key)
      entries[key] = vm.evalForm(entry.value, scope, quoted)
    result = Value(kind: ValueKind.Map, entries: entries)
  of FormKind.Set:
    var members: TrieSet[Value]
    for item in form.elements:
      let value = vm.evalForm(item, scope, quoted)
      if value in members:
        scope.fail(item, "duplicate set member " & $value)
      members.incl(value)
    result = Value(kind: ValueKind.Set, members: members)

proc eval*(vm: var Interpreter, form: Form, sourceName = "<input>"): Value =
  ## Evaluate a reader form. Report errors with the form's location in `sourceName`.
  vm.evalForm(form, Scope(sourceName: sourceName))

proc eval*(vm: var Interpreter, input: string, sourceName = "<input>"): Value =
  ## Evaluate forms in source order. Return the final value, or nil for empty input.
  var last: Value
  for form in iterForms(input, sourceName):
    last = vm.eval(form, sourceName)
  result = last
