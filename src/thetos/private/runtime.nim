## Shared low-level helpers: raw shared allocation, reference counts and
## lookup errors. Each node has an `rc` field for ownership tracking.
##
## The reference count helpers pick their operations from the type of a
## node's `rc` field: `Atomic[int]` (or `Atomic[int64]`) uses atomic
## operations, a plain `int` uses ordinary arithmetic. The containers in
## `thetos` use `DefaultRc` (atomic unless built with `--threads:off`); the
## ones in `thetos/local` always use `int`.

when defined(nimony):
  {.feature: "untyped", feature: "lenientnils".}

import ./atomicops
include ./compat2

const thetosAtomicRc* =
  when defined(nimony):
    true
  else:
    compileOption("threads") ## False when built with Nim's `--threads:off`.

when defined(thetosTrackAllocs):
  var liveAllocs: Atomic[int]
  var totalAllocs: Atomic[int]

  proc allocCount*(): int =
    ## Total nodes ever allocated. Only with `-d:thetosTrackAllocs`.
    totalAllocs.load(moAcquire)

  proc liveAllocations*(): int =
    ## Number of live thetos nodes. Only with `-d:thetosTrackAllocs`.
    liveAllocs.load(moAcquire)

proc allocRaw*(size: int): pointer {.inline.} =
  ## Zeroed allocation from the shared heap.
  when defined(thetosTrackAllocs):
    discard liveAllocs.fetchAdd(1, moRelaxed)
    discard totalAllocs.fetchAdd(1, moRelaxed)
  # Nimony's allocator supports frees from another thread.
  when thetosAtomicRc and not defined(nimony):
    allocShared0(size)
  else:
    alloc0(size)

proc allocRawUninit*(size: int): pointer {.inline.} =
  ## Allocation from the shared heap that is not zeroed. The caller must
  ## initialize every field it reads.
  when defined(thetosTrackAllocs):
    discard liveAllocs.fetchAdd(1, moRelaxed)
    discard totalAllocs.fetchAdd(1, moRelaxed)
  when thetosAtomicRc and not defined(nimony):
    allocShared(size)
  else:
    alloc(size)

proc reallocRaw*(p: pointer, size: int): pointer {.inline.} =
  ## Resizes an allocation from `allocRaw` or `allocRawUninit`, keeping its
  ## first `size` bytes. Bytes past the old size are not zeroed.
  when thetosAtomicRc and not defined(nimony):
    reallocShared(p, size)
  else:
    realloc(p, size)

proc freeRaw*(p: pointer) {.inline.} =
  when defined(thetosTrackAllocs):
    discard liveAllocs.fetchSub(1, moRelaxed)
  when thetosAtomicRc and not defined(nimony):
    deallocShared(p)
  else:
    dealloc(p)

when thetosAtomicRc:
  type DefaultRc* = Atomic[int] ## reference count type of the `thetos` containers
else:
  type DefaultRc* = int

proc initRc*[N](n: ptr N) {.inline.} =
  ## Sets the reference count of a fresh node to one.
  when n[].rc isnot int:
    n[].rc.store(1, moRelaxed)
  else:
    n[].rc = 1

proc refCount*[N](n: ptr N): int {.inline.} =
  ## Current reference count; for assertions and diagnostics.
  when n[].rc isnot int:
    int(n[].rc.load(moRelaxed))
  else:
    n[].rc

proc retain*[N](n: ptr N) {.inline.} =
  ## Adds an owner. The caller must already own a reference.
  when n[].rc isnot int:
    discard n[].rc.fetchAdd(1, moRelaxed)
  else:
    n[].rc = cast[int](cast[uint](n[].rc) + 1'u)

proc dropRef*[N](n: ptr N): bool {.inline.} =
  ## Drops an owner. Returns true when the caller was the last owner and
  ## must free the node.
  when n[].rc isnot int:
    if n[].rc.fetchSub(1, moRelease) == 1:
      fence(moAcquire)
      true
    else:
      false
  else:
    # Checked arithmetic can make generated cleanup return early while an
    # exception is pending. Match the atomic operations' wrapping arithmetic.
    n[].rc = cast[int](cast[uint](n[].rc) - 1'u)
    n[].rc == 0

proc isUnique*[N](n: ptr N): bool {.inline.} =
  ## True when the caller holds the only reference, so the node may be
  ## mutated in place. For atomic counts, the acquire pairs with the release
  ## in `dropRef`.
  when n[].rc isnot int:
    n[].rc.load(moAcquire) == 1
  else:
    n[].rc == 1

proc raiseIndex*(i, size: int) {.noinline, noreturn.} =
  let message = "index " & $i & " not in 0 .. " & $(size - 1)
  when defined(nimony):
    panic(message)
  else:
    raise newException(IndexDefect, message)

proc raiseKeyError*[K](key: K) {.noinline, noreturn, canRaise.} =
  when defined(nimony):
    raise KeyError
  elif compiles($key):
    raise newException(KeyError, "key not found: " & $key)
  else:
    raise newException(KeyError, "key not found")
