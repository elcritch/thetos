# POSIX backend, included by vecsnapshot.

when defined(nimony):
  const O_ACCMODE = cint(3)

  when defined(linux) and (defined(i386) or defined(arm)):
    const pwriteName = "pwrite64"
  else:
    const pwriteName = "pwrite"
  proc pwrite(
    fd: cint, data: pointer, size: csize_t, offset: Off
  ): int {.importc: pwriteName, sideEffect.}

  proc fsync(fd: cint): cint {.importc, sideEffect.}

  when defined(freebsd):
    type Statvfs {.importc: "struct statvfs", header: "<sys/statvfs.h>".} = object
    proc fstatvfs(
      fd: cint, info: var Statvfs
    ): cint {.importc, header: "<sys/statvfs.h>".}

proc backingStat(fd: cint): Stat {.canRaise.} =
  when defined(nimony):
    result = default(Stat)
  if fstat(fd, result) == -1:
    raiseOSError(osLastError())

proc isNativeShm(fd: cint, info: Stat): bool {.canRaise.} =
  when defined(macosx):
    # Darwin reports permission bits but no file type for shm_open objects.
    (info.st_mode and Mode(0o170000)) == 0
  elif defined(freebsd):
    # FreeBSD reports S_IFREG for shared memory, but it has no filesystem.
    var fs {.noinit.}: Statvfs
    if fstatvfs(fd, fs) == 0:
      return false
    let error = osLastError()
    if error != OSErrorCode(EINVAL):
      raiseOSError(error)
    true
  else:
    false

proc mapBytes(fd: cint, size: int, protection: cint): Mapping {.canRaise.} =
  when defined(nimony):
    let data = mmap(nil, csize_t(size), protection, MAP_SHARED, fd, Off(0))
    if mmapFailed(data):
      raiseOSError(OSErrorCode(mmapErrno(data)))
  else:
    let data = mmap(nil, size, protection, MAP_SHARED, fd, 0)
    if data == MAP_FAILED:
      raiseOSError(osLastError())
  Mapping(data: cast[Bytes](data), size: size)

proc writeAllAt(fd: cint, data: Bytes, size, offset: int) {.canRaise.} =
  var written = 0
  while written < size:
    let chunk = min(size - written, 1024 * 1024 * 1024)
    when defined(nimony):
      let n = pwrite(fd, addr data[written], csize_t(chunk), Off(offset + written))
    else:
      let n = pwrite(fd, addr data[written], chunk, Off(offset + written))
    if n == 0:
      raiseOSError(OSErrorCode(EIO), "empty write to snapshot destination")
    if n < 0:
      let error = osLastError()
      if error != OSErrorCode(EINTR):
        raiseOSError(error)
    else:
      written += n

proc flushSnapshotFile(fd: cint) {.canRaise.} =
  # Buffered writes can defer storage errors until writeback.
  while fsync(fd) == -1:
    let error = osLastError()
    if error != OSErrorCode(EINTR):
      raiseOSError(error)

template writeSnapshotDestination(fd, size, writeMapping, writeFile: untyped) =
  let info = backingStat(fd)
  if info.st_size != 0:
    invalidSnapshot("snapshot destination must be empty")
  let flags = fcntl(fd, F_GETFL)
  if flags == -1:
    raiseOSError(osLastError())
  if (flags and O_ACCMODE) != O_RDWR:
    raiseOSError(OSErrorCode(EACCES), "snapshot destination needs read/write access")
  let bytes = size
  let nativeShm = isNativeShm(fd, info)
  if not nativeShm and not S_ISREG(info.st_mode):
    raiseOSError(
      OSErrorCode(EINVAL), "snapshot destination needs a file or shared memory"
    )

  var complete = false
  defer:
    if not complete:
      # Best effort. A full filesystem can also fail to truncate, and some
      # shared-memory objects can be sized only once.
      discard ftruncate(fd, Off(0))
  if nativeShm:
    # Native shared-memory descriptors have no filesystem writeback.
    if ftruncate(fd, Off(bytes)) == -1:
      raiseOSError(osLastError())
    let mapping {.inject.} = mapBytes(fd, bytes, PROT_READ or PROT_WRITE)
    writeMapping
  else:
    writeFile
    flushSnapshotFile(fd)
  complete = true

proc writeUint32Snapshot*(fd: cint, values: TrieVec[uint32]) {.canRaise.} =
  ## Writes one snapshot into a fresh, exclusively held, empty read/write
  ## descriptor. Borrows `fd` and preserves its file offset. Publish the
  ## descriptor only after success. File-backed writes check for writeback
  ## errors before returning. Discard the destination if writing fails.
  ## Raises `ValueError` for a nonempty destination or unrepresentable length,
  ## and `OSError` for system call failures.
  let count = uint64(values.len)
  writeSnapshotDestination(fd, snapshotSize(count)):
    writeMappedSnapshot(mapping, values, count)
  do:
    var offset = 0
    # Grow the empty file in order. Each offset is also EOF for Linux O_APPEND.
    for data, size in encodedChunks(values, count):
      writeAllAt(fd, data, size, offset)
      offset += size

proc openUint32Snapshot*(fd: cint): Uint32Snapshot {.canRaise.} =
  ## Validates and maps an immutable snapshot. Borrows `fd` without seeking.
  ## The caller may close it immediately, including after an error. The backing
  ## object must stay immutable from this call until the last view is released.
  ## Raises `ValueError` for invalid bytes and `OSError` for system call failures.
  let available = backingStat(fd).st_size
  if available < headerSize:
    invalidSnapshot("truncated vector snapshot header")
  # Read only the header before trusting its count or reserving address space.
  let header = mapBytes(fd, headerSize, PROT_READ)
  let count = readCount(header.data)
  let size = snapshotSize(count)
  if Off(size) > available:
    invalidSnapshot("truncated vector snapshot payload")
  if count > 0:
    result = Uint32Snapshot(mapping: box(mapBytes(fd, size, PROT_READ)))
  else:
    result = default(Uint32Snapshot)
