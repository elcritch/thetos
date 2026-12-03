## Instructions and values shared by the Clove compiler and evaluator.

import ../[box, immvec, triemap, trieset]
import ./[futures, reader]

type
  Opcode* = enum
    opConstant
    opLoadLocal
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
    opError

  Instruction* = object
    opcode*: Opcode
    operand*: int

  SlotKind* {.pure.} = enum
    Local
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
    String
    Symbol
    Keyword
    List
    Vector
    Map
    Set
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
    of ValueKind.String, ValueKind.Symbol, ValueKind.Keyword, ValueKind.Builtin:
      text*: ImmStr
    of ValueKind.List, ValueKind.Vector:
      elements*: TrieVec[Value] ## Elements in logical order.
    of ValueKind.Map:
      entries*: TrieMap[Value, Value]
    of ValueKind.Set:
      members*: TrieSet[Value]
    of ValueKind.Function:
      function*: CloveFunction
    of ValueKind.Future:
      future*: FutureState[Value]

  CloveFunction* = object
    data: Box[ClosureData]

  ClosureData* = object
    code*: Box[FunctionCode]
    captures*: TrieVec[Value]
    name*: ImmStr
    callback*: NativeFunction
    threadSafeCallback*: ThreadSafeFunction

  NativeFunction* = proc(args: openArray[Value]): Value {.closure.}
    ## An embedded Nim function. The argument slice is borrowed for the call.

  ThreadSafeFunction* =
    proc(args: openArray[Value]): Value {.closure, gcsafe, raises: [CatchableError].}
    ## An embedded Nim function that can also run on workers.

proc initCloveFunction*(data: sink ClosureData): CloveFunction =
  CloveFunction(data: box(data))

proc isEmpty*(fn: CloveFunction): bool {.inline.} =
  fn.data.isEmpty

proc `[]`*(fn: CloveFunction): lent ClosureData {.inline.} =
  fn.data[]

proc identity*(fn: CloveFunction): pointer {.inline.} =
  if not fn.isEmpty:
    result = cast[pointer](addr fn.data[])
