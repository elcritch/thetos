## Run Clove bytecode with a value stack and explicit call frames.

import std/options
import ../[box, immvec]
import ../private/reftraits
import ./[builtins, bytecode, compiler, conversions, futures, values]

export conversions, values

type
  Interpreter* = object
    ## A session's global definitions. The default value starts an empty session.
    globals: TrieMap[ImmStr, Value]
    when futuresSupported:
      queue: WorkerQueue

  EvalError* = object of ValueError
    sourceName*: string
    position*: SourcePosition

  Frame = object
    body: ptr FunctionCode
    closure: CloveFunction
    pc, localBase: int

proc fail(
    code: FunctionCode, pc: int, message: string, cause: ref CatchableError = nil
) {.noreturn.} =
  let at = code.positions[pc]
  let sourceName = $code.sourceName
  let error = newException(
    EvalError, sourceName & ":" & $at.line & ":" & $at.column & ": " & message, cause
  )
  error.sourceName = sourceName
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

const evaluatorBuiltins = @builtinNames & "deref"

proc resolve(vm: Interpreter, name: ImmStr, code: FunctionCode, pc: int): Value =
  let global = vm.globals.get(name)
  if global.isSome:
    return global.get()
  const prefix = "clojure.core/"
  let builtin =
    if name.startsWith(prefix):
      name[prefix.len .. ^1]
    else:
      name
  for candidate in evaluatorBuiltins:
    if builtin == candidate:
      return Value(kind: ValueKind.Builtin, text: builtin)
  code.fail(pc, "unbound symbol '" & $name & "'")

const futuresUnavailable =
  "Clove futures require --threads:on and one of --mm:arc, --mm:orc, or --mm:atomicArc"

proc deref(
    vm: Interpreter, args: openArray[Value], code: FunctionCode, pc: int
): Value =
  code.checkArity(pc, "deref", args.len, 1, 1)
  if args[0].kind != ValueKind.Future or args[0].future.isEmpty:
    code.fail(pc, "deref expects a future")
  when futuresSupported:
    let outcome = args[0].future.awaitResult(vm.queue)
    if outcome.failed:
      let failure = outcome.failure
      if failure.located:
        # Reconstruct the exception on the thread that dereferenced the future.
        let error = newException(EvalError, $failure.message)
        error.sourceName = $failure.sourceName
        error.position = failure.position
        raise error
      code.fail(pc, $failure.message)
    result = outcome.value
  else:
    code.fail(pc, futuresUnavailable)

proc invoke(
    vm: Interpreter,
    callee: Value,
    args: openArray[Value],
    code: FunctionCode,
    pc: int,
    worker: static bool,
): Value =
  case callee.kind
  of ValueKind.Function:
    if callee.function.isEmpty:
      code.fail(pc, "cannot call a value of kind " & $callee.kind)
    let fn = addr callee.function[]
    try:
      if fn.threadSafeCallback != nil:
        return fn.threadSafeCallback(fn.environment.data, args)
      when not worker:
        if fn.callback != nil:
          return fn.callback(fn.environment.data, args)
    except CatchableError as error:
      code.fail(pc, error.msg, error)
    when worker:
      if fn.callback != nil:
        code.fail(
          pc, "Nim function '" & $fn.name & "' is restricted to the calling thread"
        )
    code.fail(pc, "cannot call a value of kind " & $callee.kind)
  of ValueKind.Builtin:
    if callee.text == "deref":
      return vm.deref(args, code, pc)
    try:
      result = callBuiltin(callee.text.toCString(), args)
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

when futuresSupported:
  proc runWorkerJob(
    queue: WorkerQueue, job: FutureJob
  ): FutureOutcome {.nimcall, gcsafe.}

proc run(
    vm: var Interpreter,
    code: Box[FunctionCode],
    closure: CloveFunction = CloveFunction(),
    worker: static bool = false,
): Value =
  var stack: seq[Value]
  var locals = newSeq[Value](code[].localCount)
  var callers: seq[Frame]
  # The root frame borrows from code. Call frames retain the closure that owns their code.
  var frame = Frame(body: addr code[], closure: closure)

  while true:
    let pc = frame.pc
    let body = frame.body
    let instruction = body.instructions[pc]
    let operand = instruction.operand
    inc frame.pc
    case instruction.opcode
    of opConstant:
      stack.add(body.constants[operand])
    of opLoadLocal:
      stack.add(locals[frame.localBase + operand])
    of opStoreLocal:
      locals[frame.localBase + operand] = stack.pop()
    of opLoadCapture:
      stack.add(frame.closure[].captures[operand])
    of opLoadGlobal:
      let name = body.constants[operand].text
      stack.add(vm.resolve(name, body[], pc))
    of opStoreGlobal:
      vm.globals[body.constants[operand].text] = stack[^1]
    of opClosure:
      let prototype {.cursor.} = body.functions[operand]
      var closure = ClosureData(code: prototype, name: prototype[].name)
      for slot in prototype[].captures:
        case slot.kind
        of SlotKind.Local:
          closure.captures.add(locals[frame.localBase + slot.index])
        of SlotKind.Capture:
          closure.captures.add(frame.closure[].captures[slot.index])
      stack.add(
        Value(kind: ValueKind.Function, function: initCloveFunction(move(closure)))
      )
    of opPop:
      discard stack.pop()
    of opJump:
      frame.pc = operand
    of opJumpIfFalse:
      if not stack.pop().truthy():
        frame.pc = operand
    of opCall:
      let base = stack.high - operand
      # Retain the closure or produce the result before consuming the callee.
      let callee {.cursor.} = stack[base]
      if callee.kind == ValueKind.Function and not callee.function.isEmpty and
          not callee.function[].code.isEmpty:
        let fn = addr callee.function[]
        let prototype = addr fn.code[]
        if operand != prototype.arity:
          let label =
            if fn.name.len == 0:
              "fn"
            else:
              $fn.name
          body[].checkArity(pc, label, operand, prototype.arity, prototype.arity)
        callers.add(move(frame))
        frame = Frame(body: prototype, closure: callee.function, localBase: locals.len)
        locals.setLen(frame.localBase + prototype.localCount)
        var argSlot = frame.localBase
        if prototype.name.len > 0:
          locals[argSlot] = callee
          inc argSlot
        for i in 0 ..< operand:
          locals[argSlot + i] = move(stack[base + 1 + i])
        stack.setLen(base)
      else:
        let value =
          vm.invoke(callee, stack.toOpenArray(base + 1, stack.high), body[], pc, worker)
        stack[base] = value
        stack.setLen(base + 1)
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
        body[].fail(pc, "duplicate map key " & $key)
    of opInsert:
      let value = stack.pop()
      let key = stack.pop()
      stack[^1].entries[key] = value
    of opInclude:
      let item = stack.pop()
      if item in stack[^1].members:
        body[].fail(pc, "duplicate set member " & $item)
      stack[^1].members.incl(item)
    of opFuture:
      when futuresSupported:
        let fn = stack.pop().function
        let future =
          try:
            vm.queue.submit(FutureJob(function: fn, globals: vm.globals), runWorkerJob)
          except ResourceExhaustedError as error:
            body[].fail(pc, error.msg, error)
        stack.add(Value(kind: ValueKind.Future, future: future))
      else:
        body[].fail(pc, futuresUnavailable)
    of opError:
      body[].fail(pc, $body.constants[operand].text)

when futuresSupported:
  proc runWorkerJob(
      queue: WorkerQueue, job: FutureJob
  ): FutureOutcome {.nimcall, gcsafe.} =
    var child = Interpreter(globals: job.globals, queue: queue)
    try:
      result = FutureOutcome(
        failed: false,
        value: child.run(job.function[].code, job.function, worker = true),
      )
    except EvalError as error:
      result = FutureOutcome(
        failed: true,
        failure: FutureFailure(
          message: error.msg.toImmStr(),
          located: true,
          sourceName: error.sourceName.toImmStr(),
          position: error.position,
        ),
      )
    except CatchableError as error:
      result = FutureOutcome(
        failed: true, failure: FutureFailure(message: error.msg.toImmStr())
      )

proc definitionSymbol(name: string): ImmStr =
  let forms = readForms(name)
  if forms.len != 1 or not validBinding(forms[0]) or forms[0].text != name:
    raise newException(ValueError, "definition name must be an unqualified symbol")
  forms[0].text

proc defineValue*[T](vm: var Interpreter, name: string, value: T) =
  ## Convert a Nim value with `toClove` and bind it in this session.
  ## Replace an existing binding only after the name and value are valid.
  let symbol = definitionSymbol(name)
  vm.globals[symbol] = toClove(value)

type
  NativeBinding[T] = tuple[env: T, callback: NativeFunctionWithEnv[T]]
  ThreadSafeBinding[T] = tuple[env: T, callback: ThreadSafeFunctionWithEnv[T]]

proc callNative(data: pointer, args: openArray[Value]): Value {.nimcall.} =
  let callback = cast[ptr NativeFunction](data)
  callback[](args)

proc callThreadSafe(
    data: pointer, args: openArray[Value]
): Value {.nimcall, gcsafe, raises: [CatchableError].} =
  let callback = cast[ptr ThreadSafeFunction](data)
  callback[](args)

proc callNativeWithEnv[T](data: pointer, args: openArray[Value]): Value {.nimcall.} =
  let binding = cast[ptr NativeBinding[T]](data)
  binding.callback(binding.env, args)

proc callThreadSafeWithEnv[T](
    data: pointer, args: openArray[Value]
): Value {.nimcall, gcsafe, raises: [CatchableError].} =
  let binding = cast[ptr ThreadSafeBinding[T]](data)
  binding.callback(binding.env, args)

proc bindCallback(vm: var Interpreter, closure: sink ClosureData) =
  let symbol = closure.name
  vm.globals[symbol] =
    Value(kind: ValueKind.Function, function: initCloveFunction(closure))

proc callbackSymbol(name: string, isNil: bool): ImmStr =
  if isNil:
    raise newException(ValueError, "function callback must be non-nil")
  definitionSymbol(name)

template checkCallbackEnvironment(T: typedesc) =
  when futuresSupported:
    # Workers retain the globals snapshot, including caller-only bindings.
    when holdsLocalContainers(T):
      {.error: "Clove future environments require shared Thetos containers".}
    elif not defined(gcAtomicArc) and holdsNimRefs(T):
      {.
        error:
          "Clove future environments require --mm:atomicArc to hold Nim refs or closures"
      .}

proc defineFunction*(vm: var Interpreter, name: string, callback: NativeFunction) =
  ## Bind a Nim proc as a Clove function in this session, replacing any existing binding.
  ## The callback checks its arguments. Its catchable errors become `EvalError` at the call site.
  ## Raise `ValueError` for a nil callback or a name that is not one unqualified symbol.
  let symbol = callbackSymbol(name, callback == nil)
  vm.bindCallback(
    ClosureData(
      name: symbol, environment: storeCallback(callback), callback: callNative
    )
  )

proc defineFunction*[T](
    vm: var Interpreter, name: string, env: sink T, callback: NativeFunctionWithEnv[T]
) =
  ## Bind a Nim proc with a typed environment owned by the resulting Clove function.
  ## A callback can update state through handles such as `AtomRef` in its environment.
  ## With futures enabled under ARC or ORC, the environment cannot hold Nim refs or closures.
  checkCallbackEnvironment(T)
  let symbol = callbackSymbol(name, callback == nil)
  vm.bindCallback(
    ClosureData(
      name: symbol,
      environment: storeCallback(NativeBinding[T]((env: env, callback: callback))),
      callback: callNativeWithEnv[T],
    )
  )

proc defineThreadSafeFunction*(
    vm: var Interpreter, name: string, callback: ThreadSafeFunction
) =
  ## Bind a Nim proc that may run concurrently on future workers.
  ## The caller provides synchronization for any mutable state the callback shares.
  let symbol = callbackSymbol(name, callback == nil)
  vm.bindCallback(
    ClosureData(
      name: symbol,
      environment: storeCallback(callback),
      threadSafeCallback: callThreadSafe,
    )
  )

proc defineThreadSafeFunction*[T](
    vm: var Interpreter,
    name: string,
    env: sink T,
    callback: ThreadSafeFunctionWithEnv[T],
) =
  ## Bind a Nim proc with a typed environment for use on future workers.
  ## Synchronize access to any shared mutable state in the environment.
  ## With futures enabled under ARC or ORC, the environment cannot hold Nim refs or closures.
  checkCallbackEnvironment(T)
  let symbol = callbackSymbol(name, callback == nil)
  vm.bindCallback(
    ClosureData(
      name: symbol,
      environment: storeCallback(ThreadSafeBinding[T]((env: env, callback: callback))),
      threadSafeCallback: callThreadSafeWithEnv[T],
    )
  )

proc eval*(vm: var Interpreter, form: Form, sourceName = "<input>"): Value =
  ## Compile and run a reader form, using its source position for errors.
  vm.run(compile(form, sourceName))

proc eval*(vm: var Interpreter, input: string, sourceName = "<input>"): Value =
  ## Evaluate forms in source order. Return the final value, or nil for empty input.
  var last: Value
  for form in iterForms(input, sourceName):
    last = vm.eval(form, sourceName)
  result = last
