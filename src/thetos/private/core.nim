## Shared helpers for alignment, hashing, errors and copying.

import std/[hashes, typetraits]
import ./runtime
export runtime

template alignUp*(size, align: int): int =
  (size + align - 1) and not (align - 1)

proc allocAlignedRaw*(size: int, alignment: static int): pointer {.inline.} =
  when alignment <= alignof(pointer):
    allocRaw(size)
  else:
    # Keep the allocator's original pointer immediately before the aligned node.
    let raw = allocRaw(size + sizeof(pointer) + alignment - 1)
    let address =
      (cast[uint](raw) + uint(sizeof(pointer) + alignment - 1)) and
      not uint(alignment - 1)
    cast[ptr pointer](address - uint(sizeof(pointer)))[] = raw
    cast[pointer](address)

proc freeAlignedRaw*(p: pointer, alignment: static int) {.inline.} =
  when alignment <= alignof(pointer):
    freeRaw(p)
  else:
    freeRaw(cast[ptr pointer](cast[uint](p) - uint(sizeof(pointer)))[])

type DiffKind* = enum ## What happened to a key between two versions, from `diff`.
  dkAdded ## only in the second version
  dkRemoved ## only in the first version
  dkChanged ## in both, with different values (maps only)

proc raiseKeyError*[K](key: K) {.noinline, noreturn.} =
  when compiles($key):
    raise newException(KeyError, "key not found: " & $key)
  else:
    raise newException(KeyError, "key not found")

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
  when supportsCopyMem(typeof(value)):
    body
  else:
    try:
      body
    except Exception:
      reset(value)
      raise

template resetOnCopyError*(T: typedesc, value, body: untyped) =
  ## Use when only an element copy can fail while owning allocations.
  when supportsCopyMem(T):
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
