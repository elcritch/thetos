## Read-only snapshots of `TrieVec[uint32]` in POSIX shared memory or files.
## The producer fills a fresh descriptor, then hands it to readers. Every
## holder must keep the backing bytes and length fixed while readers use them.

when not defined(posix):
  {.error: "thetos/vecsnapshot requires POSIX file descriptors and mmap".}

import std/[endians, oserrors, posix]
import ./[box, trievec]
from ./private/core import raiseIndex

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

proc backingSize(fd: cint): Off =
  var info: Stat
  if fstat(fd, info) == -1:
    raiseOSError(osLastError())
  info.st_size

proc snapshotSize(count: uint64): int =
  const maxBytes = min(uint64(high(int)), uint64(high(Off)))
  if count > (maxBytes - uint64(headerSize)) div uint64(elementSize):
    raise
      newException(ValueError, "snapshot size exceeds the host address or file range")
  headerSize + int(count) * elementSize

proc mapBytes(fd: cint, size: int, protection: cint): Mapping =
  let data = mmap(nil, size, protection, MAP_SHARED, fd, 0)
  if data == MAP_FAILED:
    raiseOSError(osLastError())
  Mapping(data: cast[Bytes](data), size: size)

proc writeUint32Snapshot*(fd: cint, values: TrieVec[uint32]) =
  ## Writes one snapshot into a fresh, exclusively held, empty read/write
  ## descriptor. Borrows `fd` and preserves its file offset. Publish the
  ## descriptor only after success. Discard the destination if writing fails.
  ## Raises `ValueError` for a nonempty destination or unrepresentable length,
  ## and `OSError` for system call failures.
  if backingSize(fd) != 0:
    raise newException(ValueError, "snapshot destination must be empty")
  let flags = fcntl(fd, F_GETFL)
  if flags == -1:
    raiseOSError(osLastError())
  if (flags and O_ACCMODE) != O_RDWR:
    raiseOSError(OSErrorCode(EACCES), "snapshot destination needs read/write access")
  let count = uint64(values.len)
  let size = snapshotSize(count)
  if ftruncate(fd, Off(size)) == -1:
    raiseOSError(osLastError())

  var mapping: Mapping
  try:
    mapping = mapBytes(fd, size, PROT_READ or PROT_WRITE)
  except OSError:
    # Regular files can return to their initial size. Some shared-memory
    # objects can be sized only once, so the caller still discards a failure.
    discard ftruncate(fd, 0)
    raise
  var offset = headerSize
  for value in values:
    littleEndian32(addr mapping.data[offset], addr value)
    offset += elementSize
  let fileVersion = version
  littleEndian64(addr mapping.data[8], addr count)
  littleEndian32(addr mapping.data[4], addr fileVersion)
  copyMem(mapping.data, magic.cstring, magic.len)

proc openUint32Snapshot*(fd: cint): Uint32Snapshot =
  ## Validates and maps an immutable snapshot. Borrows `fd` without seeking.
  ## The caller may close it immediately, including after an error. The backing
  ## object must stay immutable from this call until the last view is released.
  ## Raises `ValueError` for invalid bytes and `OSError` for system call failures.
  let available = backingSize(fd)
  if available < headerSize:
    raise newException(ValueError, "truncated vector snapshot header")
  # Read only the header before trusting its count or reserving address space.
  let header = mapBytes(fd, headerSize, PROT_READ)
  if not equalMem(header.data, magic.cstring, magic.len):
    raise newException(ValueError, "invalid vector snapshot magic")
  var fileVersion: uint32
  littleEndian32(addr fileVersion, addr header.data[4])
  if fileVersion != version:
    raise newException(ValueError, "unsupported vector snapshot version")
  var count: uint64
  littleEndian64(addr count, addr header.data[8])
  let size = snapshotSize(count)
  if Off(size) > available:
    raise newException(ValueError, "truncated vector snapshot payload")
  if count > 0:
    result.mapping = box(mapBytes(fd, size, PROT_READ))

func len*(snapshot: Uint32Snapshot): int =
  ## Returns the number of elements.
  if snapshot.mapping.isEmpty:
    0
  else:
    (snapshot.mapping[].size - headerSize) div elementSize

func `[]`*(snapshot: Uint32Snapshot, index: int): uint32 =
  ## Reads the value at `index` in O(1). Raises `IndexDefect` outside `0 ..< len`.
  let size = snapshot.len
  if index < 0 or index >= size:
    raiseIndex(index, size)
  littleEndian32(
    addr result, addr snapshot.mapping[].data[headerSize + index * elementSize]
  )

iterator items*(snapshot: Uint32Snapshot): uint32 =
  ## Iterates over values in vector order, retaining this mapping for the loop.
  let keep = `=dup`(snapshot)
  for i in 0 ..< keep.len:
    yield keep[i]

iterator pairs*(snapshot: Uint32Snapshot): (int, uint32) =
  ## Iterates over indices and values in vector order.
  var i = 0
  for value in snapshot:
    yield (i, value)
    inc i
