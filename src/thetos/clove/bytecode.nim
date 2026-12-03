## Instructions and values shared by the Clove compiler and evaluator.

import ../[box, immvec, triemap, trieset]
import ../private/core
import ./reader

const futuresSupported* =
  compileOption("threads") and (
    defined(gcArc) or defined(gcOrc) or defined(gcAtomicArc)
  )

when futuresSupported:
  import ../atom

type
  Opcode* = enum
    opConstant
    opLoadLocal
    opLoadSelf
    opStoreLocal
    opLoadCapture
    opLoadGlobal
    opStoreGlobal
    opClosure
    opPop
    opJump
    opJumpIfFalse
    opCall
    opReturn
    opAppend
    opCheckKey
    opInsert
    opInclude
    opFuture
    opTry ## Push a handler that resumes at the operand's instruction.
    opEndTry ## Pop the innermost handler after its body finished normally.
    opThrow
    opError

  Instruction* = object
    opcode*: Opcode
    operand*: int

  SlotKind* {.pure.} = enum
    Local
    Self
    Capture

  Slot* = object
    kind*: SlotKind
    index*: int

  FunctionCode* = object
    instructions*: ImmVec[Instruction]
    positions*: TrieVec[SourcePosition]
    constants*: TrieVec[Value]
    functions*: TrieVec[Box[FunctionCode]]
    captures*: TrieVec[Slot] ## Slots to copy out of the enclosing frame.
    localCount*, arity*: int
    name*: ImmStr
    sourceName*: ImmStr

  ValueKind* {.pure.} = enum
    Nil
    Bool
    Integer
    Float
    String
    Symbol
    Keyword
    List
    Vector
    Map
    Set
    Record
    Builtin
    Function
    Future

  Value* = object
    case kind*: ValueKind
    of ValueKind.Nil:
      discard
    of ValueKind.Bool:
      boolean*: bool
    of ValueKind.Integer:
      integer*: int64
    of ValueKind.Float:
      floating*: float64
    of ValueKind.String, ValueKind.Symbol, ValueKind.Keyword, ValueKind.Builtin:
      text*: ImmStr
    of ValueKind.List, ValueKind.Vector:
      elements*: TrieVec[Value] ## Elements in logical order.
    of ValueKind.Map, ValueKind.Record:
      entries*: TrieMap[Value, Value]
      recordType*: ImmStr ## A record's type name. Empty for a map.
    of ValueKind.Set:
      members*: TrieSet[Value]
    of ValueKind.Function:
      function*: CloveFunction
    of ValueKind.Future:
      future*: FutureState

  FutureState* = object
    when futuresSupported:
      cell*: AtomRef[FuturePayload]

  FuturePhase* {.pure.} = enum
    Pending
    Running
    Completed

  FuturePayload* = object
    case phase*: FuturePhase
    of FuturePhase.Pending:
      job*: FutureJob
    of FuturePhase.Running:
      discard
    of FuturePhase.Completed:
      outcome*: FutureOutcome

  FutureJob* = object
    function*: CloveFunction
    globals*: TrieMap[ImmStr, Value]

  FutureOutcome* = object
    case failed*: bool
    of false:
      value*: Value
    of true:
      failure*: FutureFailure

  FutureFailure* = object
    message*: ImmStr
    thrown*: bool ## The job raised `value` with `throw`.
    value*: Value
    case located*: bool
    of false:
      discard
    of true:
      sourceName*: ImmStr
      position*: SourcePosition

  CloveFunction* = object
    data: Box[ClosureData]

  CallbackStorage* = object
    data*: pointer
    release: proc(data: pointer) {.nimcall, gcsafe, raises: [].}

  ClosureData* = object
    code*: Box[FunctionCode]
    captures*: TrieVec[Value]
    name*: ImmStr
    environment*: CallbackStorage
    callback*: NativeDispatch
    threadSafeCallback*: ThreadSafeDispatch

  NativeFunction* = proc(args: openArray[Value]): Value {.nimcall.}
    ## An embedded Nim function. The argument slice is borrowed for the call.

  ThreadSafeFunction* =
    proc(args: openArray[Value]): Value {.nimcall, gcsafe, raises: [CatchableError].}
    ## An embedded Nim function that can also run on workers.

  NativeFunctionWithEnv*[T] = proc(env: T, args: openArray[Value]): Value {.nimcall.}
  ThreadSafeFunctionWithEnv*[T] = proc(env: T, args: openArray[Value]): Value {.
    nimcall, gcsafe, raises: [CatchableError]
  .}

  NativeDispatch* = proc(data: pointer, args: openArray[Value]): Value {.nimcall.}
  ThreadSafeDispatch* = proc(data: pointer, args: openArray[Value]): Value {.
    nimcall, gcsafe, raises: [CatchableError]
  .}

proc `=destroy`(storage: CallbackStorage) =
  if storage.data != nil:
    storage.release(storage.data)

proc `=copy`(dest: var CallbackStorage, source: CallbackStorage) {.error.}
proc `=dup`(source: CallbackStorage): CallbackStorage {.error.}

proc releaseCallback[T](data: pointer) {.nimcall, gcsafe, raises: [].} =
  destroyStored(cast[ptr T](data)[])
  freeAlignedRaw(data, alignof(T))

proc storeCallback*[T](value: sink T): CallbackStorage =
  let data = cast[ptr T](allocAlignedRaw(sizeof(T), alignof(T)))
  var storage = CallbackStorage(data: data, release: releaseCallback[T])
  data[] = value
  move(storage)

proc initCloveFunction*(data: sink ClosureData): CloveFunction =
  CloveFunction(data: box(data))

proc isEmpty*(fn: CloveFunction): bool {.inline.} =
  fn.data.isEmpty

proc `[]`*(fn: CloveFunction): lent ClosureData {.inline.} =
  fn.data[]

proc identity*(fn: CloveFunction): pointer {.inline, raises: [].} =
  if not fn.isEmpty:
    try:
      result = cast[pointer](addr fn.data[])
    except ValueError:
      discard # Unreachable: the box is not empty.
