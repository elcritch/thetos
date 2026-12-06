# Included by the container modules and by `thetos/local`; not a module.
# The including module imports `std/[bitops, hashes, options]` and
# `private/core`, and declares `RcCount`, the type of each node's `rc`.

type
  BoxNode[T] = object
    rc*: RcCount # exported for the generic refcount helpers in core
    value: T

  Box*[T] = object ## Shared immutable value. `default(Box[T])` is an empty box.
    node: ptr BoxNode[T]

proc `=destroy`*[T](b: Box[T]) =
  if b.node != nil and dropRef(b.node):
    # Destructors never raise; the cast covers effects that the compiler
    # cannot infer through generic instantiations.
    destroyStored(b.node.value)
    freeAlignedRaw(b.node, alignof(BoxNode[T]))

proc `=wasMoved`*[T](b: var Box[T]) =
  b.node = nil

proc `=dup`*[T](b: Box[T]): Box[T] =
  if b.node != nil:
    retain(b.node)
  result = Box[T](node: b.node)

proc `=copy`*[T](dst: var Box[T], src: Box[T]) =
  if src.node != nil:
    retain(src.node)
  `=destroy`(dst)
  dst.node = src.node

proc box*[T](value: sink T): Box[T] =
  ## Boxes `value`.
  result = Box[T](
    node: cast[ptr BoxNode[T]](allocAlignedRaw(sizeof(BoxNode[T]), alignof(BoxNode[T])))
  )
  initRc(result.node)
  result.node.value = value

when defined(nimony):
  proc boxValueImpl[T](b: Box[T]): lent T {.inline.} =
    if b.node == nil:
      panic("empty Box")
    b.node.value

proc writableBoxImpl[T](b: var Box[T]): var T =
  # Internal copy-on-write access for an initialized, boxed container root.
  if not isUnique(b.node):
    b = box(ownedCopy(b.node.value))
  b.node.value

when not declared(privateBoxModule):
  template writableBox(b: untyped): untyped =
    writableBoxImpl(b)

proc mget*[T](b: var Box[T]): var T =
  ## Copy-on-write mutable access to the boxed value.
  ##
  ## When `b` is the only owner, the value is edited in place. Otherwise `b`
  ## first gets its own copy, so other boxes never see the change. An empty
  ## box is first filled with `default(T)`.
  if b.node == nil:
    b = box(default(T))
  writableBoxImpl(b)

proc isEmpty*[T](b: Box[T]): bool {.inline.} =
  ## True for a default-initialized or moved-from box.
  b.node == nil

proc sameBox*[T](a, b: Box[T]): bool {.inline.} =
  ## True when `a` and `b` share one allocation, or are both empty. Unlike
  ## `==`, this never compares values: equal values in separate boxes are
  ## not the same box.
  a.node == b.node

proc raiseEmptyBox() {.noinline, noreturn, canRaise.} =
  when defined(nimony):
    raise ValueError
  else:
    raise newException(ValueError, "empty Box")

proc `[]`*[T](b: Box[T]): lent T {.inline, canRaise.} =
  ## The boxed value. Raises `ValueError` for an empty box.
  if b.node == nil:
    raiseEmptyBox()
  b.node.value

proc unsafeGet*[T](b: Box[T]): lent T {.inline.} =
  ## The boxed value, without the empty check. `b` must not be empty: reading
  ## an empty box dereferences nil.
  ##
  ## Unlike `[]`, this cannot raise, so hot loops that have already checked
  ## `isEmpty` pay no exception bookkeeping, such as the thread-local error
  ## flag that `--exceptions:goto` reads in every caller of a raising proc.
  b.node.value

proc get*[T](b: Box[T]): Option[T] =
  ## The boxed value, or `none` for an empty box.
  if b.isEmpty:
    none[T]()
  else:
    storedOption(ownedCopy(b.node.value))

proc getOrDefault*[T](b: Box[T], def: T): T =
  ## The boxed value, or `def` for an empty box.
  if b.isEmpty: def else: b.node.value

proc getOrDefault*[T](b: Box[T]): T =
  getOrDefault(b, default(T))

template updateBoxValue(b, f: untyped) =
  if b.node != nil and isUnique(b.node):
    result = b
    let replacement = f(move(result.node.value))
    result.node.value = replacement
  else:
    result = box(f(b[]))

when defined(nimony):
  # An explicit proc type gives Nimony a type for inline callbacks.
  proc update*[T](b: sink Box[T], f: proc(x: T): T {.closure.}): Box[T] {.raises.} =
    updateBoxValue(b, f)

  proc update*[T](
      b: sink Box[T], f: proc(x: T): T {.closure, raises.}
  ): Box[T] {.raises.} =
    updateBoxValue(b, f)

else:
  proc update*[T, F](b: sink Box[T], f: F): Box[T] {.canRaise.} =
    ## Returns a box holding `f(b[])`. Reuses the allocation when `b` is
    ## uniquely owned.
    updateBoxValue(b, f)

proc unbox*[T](b: sink Box[T]): T =
  ## Returns the boxed value, moving it out when `b` is its only owner and
  ## copying it otherwise. An empty box gives `default(T)`.
  if b.node == nil:
    result = default(T)
  elif isUnique(b.node):
    result = move(b.node.value)
  else:
    resetOnError(result):
      result = b.node.value

template updateIt*[T](b: Box[T], op: untyped): Box[T] =
  ## Like `update`, with the new value given as an expression of `it`, the
  ## boxed value: `numbers.updateIt(it & 4)`. The value is moved out rather
  ## than copied when `b` is its only owner. Raises `ValueError` for an
  ## empty box, like `update`.
  block:
    var source = b
    if source.isEmpty:
      raiseEmptyBox()
    let it {.inject.} = unbox(move source)
    box[T](op)

proc `==`*[T](a, b: Box[T]): bool =
  if a.node == b.node:
    return true
  if a.node == nil or b.node == nil:
    return false
  a.node.value == b.node.value

proc hash*[T](b: Box[T]): Hash =
  if b.node == nil:
    0
  else:
    hash(b.node.value)

proc `$`*[T](b: Box[T]): string =
  if b.node == nil:
    "box()"
  else:
    var s = "box("
    s.addStoredQuoted b.node.value
    s.add ")"
    s

when not defined(nimony):
  include ./boxmacros
else:
  template expandBoxCopy[T](
    b: Box[T], payload: typedesc[T], fields, wrap, unwrap: untyped
  ): untyped {.plugin: "boxplugin".}

  template copyWith*[T](b: Box[T], fields: untyped): untyped =
    ## Returns a box with the fields in the named tuple literal replaced,
    ## as in `config.copyWith((name: "prod", retries: 5))`.
    ## An empty box starts with `default(T)`.
    expandBoxCopy(b, T, fields, box, unbox)

  template copyWith*[T](b: Box[T]): untyped =
    box(unbox(b))

  proc readBoxForGetter[T](b: Box[T]): lent T {.raises, inline.} =
    b[]

  template expandBoxAccessors[T, B](
    payload: typedesc[T], boxed: typedesc[B], read: untyped
  ): untyped {.plugin: "boxplugin".}

  template boxAccessors*[T](payload: typedesc[T]): untyped =
    ## Generates a getter on `Box[T]` for each visible object field.
    ## Reading an empty box raises `ValueError`. Reading an inactive
    ## variant field panics.
    expandBoxAccessors(T, Box[T], readBoxForGetter)
