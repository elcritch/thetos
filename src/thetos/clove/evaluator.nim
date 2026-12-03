## Run Clove bytecode with a value stack and explicit call frames.

import std/[options, strutils]
import ./[builtins, bytecode, compiler, values]

export values

type
  Interpreter* = object
    ## A session's global definitions. The default value starts an empty session.
    globals: TrieMap[ImmStr, Value]

  EvalError* = object of ValueError
    sourceName*: string
    position*: SourcePosition

  Frame = object
    code: FunctionCode
    closure: CloveFunction
    pc, localBase: int

proc fail(code: FunctionCode, pc: int, message: string) {.noreturn.} =
  let at = code.positions[pc]
  let error = newException(
    EvalError, code.sourceName & ":" & $at.line & ":" & $at.column & ": " & message
  )
  error.sourceName = code.sourceName
  error.position = at
  raise error

proc checkArity(
    code: FunctionCode, pc: int, name: string, actual, minimum, maximum: int
) =
  if actual notin minimum .. maximum:
    let expected =
      if minimum == maximum:
        $minimum
      else:
        $minimum & " or " & $maximum
    code.fail(pc, name & " expects " & expected & " argument(s), got " & $actual)

proc resolve(vm: Interpreter, name: ImmStr, code: FunctionCode, pc: int): Value =
  let global = vm.globals.get(name)
  if global.isSome:
    return global.get()
  var builtin = $name
  builtin.removePrefix("clojure.core/")
  if builtin in builtinNames:
    return Value(kind: ValueKind.Builtin, text: builtin.toImmStr())
  code.fail(pc, "unbound symbol '" & $name & "'")

proc invoke(callee: Value, args: openArray[Value], code: FunctionCode, pc: int): Value =
  case callee.kind
  of ValueKind.Builtin:
    try:
      result = callBuiltin($callee.text, args)
    except ValueError as error:
      code.fail(pc, error.msg)
  of ValueKind.Keyword, ValueKind.Map:
    code.checkArity(pc, $callee.kind, args.len, 1, 2)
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
    code.checkArity(pc, "set lookup", args.len, 1, 1)
    result = lookup(callee, args[0], Value())
  of ValueKind.Vector:
    code.checkArity(pc, "vector lookup", args.len, 1, 1)
    let index = args[0]
    if index.kind != ValueKind.Integer:
      code.fail(pc, "vector index must be an integer")
    if index.integer < 0 or index.integer >= int64(callee.elements.len):
      code.fail(pc, "vector index out of range")
    result = callee.elements[int(index.integer)]
  else:
    code.fail(pc, "cannot call a value of kind " & $callee.kind)

proc run(vm: var Interpreter, code: FunctionCode): Value =
  var stack: seq[Value]
  var locals = newSeq[Value](code.localCount)
  var callers: seq[Frame]
  var frame = Frame(code: code)

  while true:
    when not defined(cloveSwitchDispatch):
      {.computedGoto.}
    let pc = frame.pc
    let instruction = frame.code.instructions[pc]
    let operand = instruction.operand
    inc frame.pc
    case instruction.opcode
    of opConstant:
      stack.add(frame.code.constants[operand])
    of opLoadLocal:
      stack.add(locals[frame.localBase + operand])
    of opStoreLocal:
      locals[frame.localBase + operand] = stack.pop()
    of opLoadCapture:
      stack.add(frame.closure.captures[operand])
    of opLoadGlobal:
      let name = frame.code.constants[operand].text
      stack.add(vm.resolve(name, frame.code, pc))
    of opStoreGlobal:
      vm.globals[frame.code.constants[operand].text] = stack[^1]
    of opClosure:
      let body = frame.code.functions[operand]
      let closure = CloveFunction(code: body, name: body.name)
      for slot in body.captures:
        case slot.kind
        of SlotKind.Local:
          closure.captures.add(locals[frame.localBase + slot.index])
        of SlotKind.Capture:
          closure.captures.add(frame.closure.captures[slot.index])
      stack.add(Value(kind: ValueKind.Function, function: closure))
    of opPop:
      discard stack.pop()
    of opJump:
      frame.pc = operand
    of opJumpIfFalse:
      if not stack.pop().truthy():
        frame.pc = operand
    of opCall:
      let base = stack.high - operand
      let callee = stack[base]
      if callee.kind == ValueKind.Function and callee.function != nil and
          callee.function.code != nil:
        let fn = callee.function
        if operand != fn.code.arity:
          let label =
            if fn.name.len == 0:
              "fn"
            else:
              $fn.name
          frame.code.checkArity(pc, label, operand, fn.code.arity, fn.code.arity)
        callers.add(move(frame))
        frame = Frame(code: fn.code, closure: fn, localBase: locals.len)
        locals.setLen(frame.localBase + frame.code.localCount)
        var argSlot = frame.localBase
        if fn.code.name.len > 0:
          locals[argSlot] = callee
          inc argSlot
        for i in 0 ..< operand:
          locals[argSlot + i] = move(stack[base + 1 + i])
        stack.setLen(base)
      else:
        let value =
          invoke(callee, stack.toOpenArray(base + 1, stack.high), frame.code, pc)
        stack.setLen(base)
        stack.add(value)
    of opReturn:
      if callers.len == 0:
        return stack.pop()
      # The callee leaves its result on the operand stack for its caller.
      locals.setLen(frame.localBase)
      frame = callers.pop()
    of opAppend:
      let item = stack.pop()
      stack[^1].elements.add(item)
    of opCheckKey:
      let key = stack[^1]
      if key in stack[^2].entries:
        frame.code.fail(pc, "duplicate map key " & $key)
    of opInsert:
      let value = stack.pop()
      let key = stack.pop()
      stack[^1].entries[key] = value
    of opInclude:
      let item = stack.pop()
      if item in stack[^1].members:
        frame.code.fail(pc, "duplicate set member " & $item)
      stack[^1].members.incl(item)
    of opError:
      frame.code.fail(pc, $frame.code.constants[operand].text)

proc eval*(vm: var Interpreter, form: Form, sourceName = "<input>"): Value =
  ## Compile and run a reader form, using its source position for errors.
  vm.run(compile(form, sourceName))

proc eval*(vm: var Interpreter, input: string, sourceName = "<input>"): Value =
  ## Evaluate forms in source order. Return the final value, or nil for empty input.
  var last: Value
  for form in iterForms(input, sourceName):
    last = vm.eval(form, sourceName)
  result = last
