## Shared helpers for alignment, hashing, errors and copying.

when defined(nimony):
  {.feature: "untyped", feature: "lenientnils".}

  type AlignmentProbe[T] = object
    prefix: byte
    value: T

  template alignof*[T](t: typedesc[T]): int =
    # sizeof(T) includes tail padding, so the difference is the field offset.
    sizeof(AlignmentProbe[T]) - sizeof(T)

  template reset*[T](value: var T) =
    value = default(T)

else:
  import std/typetraits

import std/[hashes, options]
import ./runtime
export runtime

when defined(nimony):
  template destroyStored*(value: untyped) =
    `=destroy`(value)

else:
  template destroyStored*(value: untyped) =
    {.cast(raises: []), cast(gcsafe).}:
      `=destroy`(value)

when defined(nimony):
  type StoredStringable = concept
    proc `$`(x: Self): string

  proc addQuoted[T: StoredStringable](s: var string, value: T) {.inline, untyped.} =
    # Nimony's system.addQuoted is a func; a user-defined dollar overload
    # can have side effects. Keep the standard escaping for scalar types.
    when T is string or T is cstring or T is char or T is SomeInteger or T is SomeFloat:
      system.addQuoted(s, value)
    else:
      mixin `$`
      s.add($value)

  proc addStoredQuoted*[T](s: var string, value: T) {.inline, untyped.} =
    mixin addQuoted
    addQuoted(s, value)

  proc storedOption*[T](value: sink T): Option[T] {.inline.} =
    when T isnot cstring and compiles(system.`==`(value, nil)):
      if system.`==`(value, nil):
        return none[T]()
    some(value)

else:
  template addStoredQuoted*(s, value: untyped) =
    mixin addQuoted
    addQuoted(s, value)

  template storedOption*(value: untyped): untyped =
    option(value)

template alignUp*(size, align: int): int =
  (size + align - 1) and not (align - 1)

proc allocAlignedRaw*(size: int, alignment: int): pointer {.inline.} =
  if alignment <= alignof(pointer):
    allocRaw(size)
  else:
    # Keep the allocator's original pointer immediately before the aligned node.
    let raw = allocRaw(size + sizeof(pointer) + alignment - 1)
    let address =
      (cast[uint](raw) + uint(sizeof(pointer) + alignment - 1)) and
      not uint(alignment - 1)
    cast[ptr pointer](address - uint(sizeof(pointer)))[] = raw
    cast[pointer](address)

proc freeAlignedRaw*(p: pointer, alignment: int) {.inline.} =
  if alignment <= alignof(pointer):
    freeRaw(p)
  else:
    freeRaw(cast[ptr pointer](cast[uint](p) - uint(sizeof(pointer)))[])

type DiffKind* = enum ## What happened to a key between two versions, from `diff`.
  dkAdded ## only in the second version
  dkRemoved ## only in the first version
  dkChanged ## in both, with different values (maps only)

proc raiseOverflow*(message: string) {.noinline, noreturn.} =
  when defined(nimony):
    panic(message)
  else:
    raise newException(OverflowDefect, message)

proc mixHash*(h: Hash): uint64 {.inline.} =
  ## Spreads a user hash over 64 bits (murmur3 finalizer), so weak hashes
  ## (identity, multiples of 32, 32-bit hashes) still give balanced tries.
  var x = uint64(cast[uint](h))
  x = (x xor (x shr 33)) * 0xff51afd7ed558ccd'u64
  x = (x xor (x shr 33)) * 0xc4ceb9fe1a85ec53'u64
  x xor (x shr 33)

proc keyHash*[K](key: K): uint64 {.inline.} =
  mixin hash
  mixHash(hash(key))

template resetOnError*(value, body: untyped) =
  ## A raising copy can leave an owned value behind even when Nim omits
  ## its implicit destruction. Handle cleanup before propagating the error.
  when defined(nimony):
    # Nimony unwinds ordinary errors and does not support raising copy hooks.
    body
  elif supportsCopyMem(typeof(value)):
    body
  else:
    try:
      body
    except Exception:
      reset(value)
      raise

template resetOnCopyError*(T: typedesc, value, body: untyped) =
  ## Use when only an element copy can fail while owning allocations.
  when defined(nimony):
    body
  elif supportsCopyMem(T):
    body
  else:
    resetOnError(value):
      body

proc ownedCopy*[T](value: T): T {.inline.} =
  ## Clean up a partial copy if an element hook raises.
  when T is string:
    # Native string copies cannot raise a catchable exception.
    result = value
  else:
    resetOnError(result):
      result = value

template appendCopy*(v, x: untyped) =
  ## Resolve the container's add overload where it is defined.
  v.add(ownedCopy(x))
