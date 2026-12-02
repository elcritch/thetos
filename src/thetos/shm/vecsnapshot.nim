## Experimental read-only snapshots of `TrieVec[uint32]` in shared memory or files.
## Publish a fresh backing object after writing. All holders must keep its
## bytes and length fixed for the readers' lifetimes.

import std/[endians, oserrors]
when defined(nimony):
  {.feature: "untyped", feature: "lenientnils".}
  {.pragma: snapshotIter, sideEffect.}
else:
  {.pragma: snapshotIter.}
when defined(windows):
  import std/widestrs
  when defined(nimony):
    import std/windows/winlean
  else:
    import std/winlean
elif defined(posix):
  when defined(nimony):
    import std/posix/posix
  else:
    import std/posix
else:
  {.error: "thetos/shm/vecsnapshot requires Windows or POSIX".}

import ../[box, trievec]
from ../private/core import raiseIndex
when defined(nimony):
  from ../private/nimonybox import nonEmptyBoxValue
include ../private/compat2

template invalidSnapshot(message: string) =
  when defined(nimony):
    raise ValueError
  else:
    raise newException(ValueError, message)

const
  magic = "TV32"
  version = 1'u32
  headerSize = 16
  elementSize = sizeof(uint32)

type
  Bytes = ptr UncheckedArray[byte]
  Mapping = object
    data: Bytes
    size: int

proc `=destroy`(mapping: Mapping) =
  if mapping.size != 0:
    when defined(windows):
      discard unmapViewOfFile(mapping.data)
    else:
      when defined(nimony):
        discard munmap(mapping.data, csize_t(mapping.size))
      else:
        discard munmap(mapping.data, mapping.size)

proc `=wasMoved`(mapping: var Mapping) =
  mapping.data = nil
  mapping.size = 0

proc `=copy`(dest: var Mapping, source: Mapping) {.error.}
proc `=dup`(source: Mapping): Mapping {.error.}

type Uint32Snapshot* = object
  ## A read-only vector. Copies share one process-local mapping, including
  ## across threads. The last copy releases it under ARC, ORC and atomicArc.
  ## The default value is empty.
  mapping: Box[Mapping]

proc snapshotSize(count: uint64): int {.canRaise.} =
  when defined(windows):
    const maxBytes = uint64(high(int))
  else:
    const maxBytes = min(uint64(high(int)), uint64(high(Off)))
  if count > (maxBytes - uint64(headerSize)) div uint64(elementSize):
    invalidSnapshot("snapshot size exceeds the host address or file range")
  headerSize + int(count) * elementSize

proc encodeHeader(data: Bytes, count: uint64) =
  let fileVersion = version
  copyMem(data, magic.cstring, magic.len)
  littleEndian32(addr data[4], addr fileVersion)
  littleEndian64(addr data[8], addr count)

proc readCount(data: Bytes): uint64 {.canRaise.} =
  for i, c in magic:
    if data[i] != byte(c):
      invalidSnapshot("invalid vector snapshot magic")
  var fileVersion = 0'u32
  littleEndian32(addr fileVersion, addr data[4])
  if fileVersion != version:
    invalidSnapshot("unsupported vector snapshot version")
  result = 0'u64
  littleEndian64(addr result, addr data[8])

proc writeMappedSnapshot(mapping: Mapping, values: TrieVec[uint32], count: uint64) =
  var offset = headerSize
  for value in values:
    littleEndian32(addr mapping.data[offset], addr value)
    offset += elementSize
  encodeHeader(mapping.data, count)

iterator encodedChunks(
    values: TrieVec[uint32], count: uint64
): (Bytes, int) {.snapshotIter.} =
  var buffer {.noinit.}: array[16 * 1024, byte]
  let data = cast[Bytes](addr buffer[0])
  encodeHeader(data, count)
  var used = headerSize
  for value in values:
    littleEndian32(addr data[used], addr value)
    used += elementSize
    if used == buffer.len:
      yield (data, used)
      used = 0
  if used != 0:
    yield (data, used)

when defined(windows):
  include ./private/vecsnapshot_windows
else:
  include ./private/vecsnapshot_posix

when defined(nimony):
  {.pragma: snapshotRead.}
else:
  {.pragma: snapshotRead, noSideEffect.}

template mappedView(snapshot: Uint32Snapshot): untyped =
  when defined(nimony):
    nonEmptyBoxValue(snapshot.mapping)
  else:
    snapshot.mapping[]

proc len*(snapshot: Uint32Snapshot): int {.snapshotRead.} =
  ## Returns the number of elements.
  if snapshot.mapping.isEmpty:
    0
  else:
    (mappedView(snapshot).size - headerSize) div elementSize

proc `[]`*(snapshot: Uint32Snapshot, index: int): uint32 {.snapshotRead.} =
  ## Reads the value at `index` in O(1). Raises `IndexDefect` outside `0 ..< len`.
  let size = snapshot.len
  if index < 0 or index >= size:
    raiseIndex(index, size)
  result = 0'u32
  littleEndian32(
    addr result, addr mappedView(snapshot).data[headerSize + index * elementSize]
  )

iterator items*(snapshot: Uint32Snapshot): uint32 {.snapshotIter.} =
  ## Iterates over values in vector order, retaining this mapping for the loop.
  when defined(nimony):
    let keep = snapshot
  else:
    let keep = `=dup`(snapshot)
  for i in 0 ..< keep.len:
    yield keep[i]

iterator pairs*(snapshot: Uint32Snapshot): (int, uint32) {.snapshotIter.} =
  ## Iterates over indices and values in vector order.
  var i = 0
  for value in snapshot:
    yield (i, value)
    inc i
