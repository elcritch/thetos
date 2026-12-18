## Shared ownership of a mutable value. The reference count is atomic with
## threads enabled.
##
## Copies refer to the same value. The reference count protects its lifetime,
## not access to the value: synchronize concurrent reads and writes yourself.
## Values crossing threads must themselves be safe to access and destroy there.
## Reference cycles involving shared pointers are not collected.

import std/isolation
import ./private/core

type
  SharedNode[T] = object
    rc*: DefaultRc
    value: T

  SharedPtr*[T] = object ## A copyable shared owner. The default value is nil.
    node: ptr SharedNode[T]

proc `=destroy`*[T](p: SharedPtr[T]) =
  if p.node != nil and dropRef(p.node):
    destroyStored(p.node.value)
    freeAlignedRaw(p.node, alignof(SharedNode[T]))

proc `=wasMoved`*[T](p: var SharedPtr[T]) =
  p.node = nil

proc `=dup`*[T](p: SharedPtr[T]): SharedPtr[T] =
  if p.node != nil:
    retain(p.node)
  result.node = p.node

proc `=copy`*[T](dest: var SharedPtr[T], src: SharedPtr[T]) =
  if src.node != nil:
    retain(src.node)
  `=destroy`(dest)
  dest.node = src.node

proc initPayload[T](dest: ptr T, val: sink T) {.inline, nodestroy.} =
  # The payload slot is fresh storage and has no value to destroy.
  dest[] = val

proc newSharedPtr*[T](val: sink Isolated[T]): SharedPtr[T] =
  ## Takes ownership of an isolated value.
  result.node = cast[ptr SharedNode[T]](allocAlignedRaw(
    sizeof(SharedNode[T]), alignof(SharedNode[T])
  ))
  initRc(result.node)
  initPayload(addr result.node.value, extract(val))

template newSharedPtr*[T](val: T): SharedPtr[T] =
  ## Isolates and shares a value.
  newSharedPtr(isolate(val))

proc newSharedPtr*[T](t: typedesc[T]): SharedPtr[T] =
  ## Creates a pointer to a default-initialized value.
  newSharedPtr(unsafeIsolate(default(T)))

proc isNil*[T](p: SharedPtr[T]): bool {.inline.} =
  p.node == nil

proc raiseNilAccess() {.noinline, noreturn.} =
  raise newException(NilAccessDefect, "dereferencing nil shared pointer")

template checkNotNil(p: untyped) =
  when compileOption("boundChecks"):
    if p.isNil:
      raiseNilAccess()

proc `[]`*[T](p: SharedPtr[T]): var T {.inline.} =
  ## Borrows the shared value for mutation, even when `p` is a `let` handle.
  ## With bounds checks enabled, a nil pointer raises `NilAccessDefect`.
  checkNotNil(p)
  p.node.value

proc `[]=`*[T](p: SharedPtr[T], val: sink Isolated[T]) {.inline.} =
  ## Replaces the payload for all owners.
  checkNotNil(p)
  p.node.value = extract(val)

template `[]=`*[T](p: SharedPtr[T], val: T) =
  `[]=`(p, isolate(val))

proc isUniqueRef*[T](p: SharedPtr[T]): bool {.inline.} =
  ## True if nil or observed to have one owner. This is not a lock.
  p.node == nil or isUnique(p.node)

proc `$`*[T](p: SharedPtr[T]): string =
  if p.isNil:
    "nil"
  else:
    "(val: " & $p[] & ")"
