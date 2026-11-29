# POSIX backend, included by vecsnapshot.

proc backingStat(fd: cint): Stat =
  if fstat(fd, result) == -1:
    raiseOSError(osLastError())

proc isNativeShm(fd: cint, info: Stat): bool =
  when defined(macosx):
    # Darwin reports permission bits but no file type for shm_open objects.
    (info.st_mode and Mode(S_IFMT)) == 0
  elif defined(freebsd):
    # FreeBSD reports S_IFREG for shared memory, but it has no filesystem.
    var fs: Statvfs
    if fstatvfs(fd, fs) == 0:
      return false
    let error = osLastError()
    if error != OSErrorCode(EINVAL):
      raiseOSError(error)
    true
  else:
    false

proc mapBytes(fd: cint, size: int, protection: cint): Mapping =
  let data = mmap(nil, size, protection, MAP_SHARED, fd, 0)
  if data == MAP_FAILED:
    raiseOSError(osLastError())
  Mapping(data: cast[Bytes](data), size: size)

proc writeAllAt(fd: cint, data: Bytes, size, offset: int) =
  var written = 0
  while written < size:
    let n = pwrite(fd, addr data[written], size - written, Off(offset + written))
    if n == 0:
      raiseOSError(OSErrorCode(EIO), "empty write to snapshot destination")
    if n < 0:
      let error = osLastError()
      if error != OSErrorCode(EINTR):
        raiseOSError(error)
    else:
      written += n

proc writeFileSnapshot(fd: cint, values: TrieVec[uint32], count: uint64) =
  var offset = 0
  # Grow the empty file in order. Each offset is also EOF for Linux O_APPEND.
  for data, size in encodedChunks(values, count):
    writeAllAt(fd, data, size, offset)
    offset += size

  # Buffered writes can defer storage errors until writeback.
  while fsync(fd) == -1:
    let error = osLastError()
    if error != OSErrorCode(EINTR):
      raiseOSError(error)

proc writeUint32Snapshot*(fd: cint, values: TrieVec[uint32]) =
  ## Writes one snapshot into a fresh, exclusively held, empty read/write
  ## descriptor. Borrows `fd` and preserves its file offset. Publish the
  ## descriptor only after success. File-backed writes check for writeback
  ## errors before returning. Discard the destination if writing fails.
  ## Raises `ValueError` for a nonempty destination or unrepresentable length,
  ## and `OSError` for system call failures.
  let info = backingStat(fd)
  if info.st_size != 0:
    raise newException(ValueError, "snapshot destination must be empty")
  let flags = fcntl(fd, F_GETFL)
  if flags == -1:
    raiseOSError(osLastError())
  if (flags and O_ACCMODE) != O_RDWR:
    raiseOSError(OSErrorCode(EACCES), "snapshot destination needs read/write access")
  let count = uint64(values.len)
  let size = snapshotSize(count)
  let nativeShm = isNativeShm(fd, info)
  if not nativeShm and not S_ISREG(info.st_mode):
    raiseOSError(
      OSErrorCode(EINVAL), "snapshot destination needs a file or shared memory"
    )

  try:
    if nativeShm:
      # Native shared-memory descriptors have no filesystem writeback.
      if ftruncate(fd, Off(size)) == -1:
        raiseOSError(osLastError())
      let mapping = mapBytes(fd, size, PROT_READ or PROT_WRITE)
      writeMappedSnapshot(mapping, values, count)
    else:
      writeFileSnapshot(fd, values, count)
  except OSError:
    # Best effort. A full filesystem can also fail to truncate, and some
    # shared-memory objects can be sized only once.
    discard ftruncate(fd, 0)
    raise

proc openUint32Snapshot*(fd: cint): Uint32Snapshot =
  ## Validates and maps an immutable snapshot. Borrows `fd` without seeking.
  ## The caller may close it immediately, including after an error. The backing
  ## object must stay immutable from this call until the last view is released.
  ## Raises `ValueError` for invalid bytes and `OSError` for system call failures.
  let available = backingStat(fd).st_size
  if available < headerSize:
    raise newException(ValueError, "truncated vector snapshot header")
  # Read only the header before trusting its count or reserving address space.
  let header = mapBytes(fd, headerSize, PROT_READ)
  let count = readCount(header.data)
  let size = snapshotSize(count)
  if Off(size) > available:
    raise newException(ValueError, "truncated vector snapshot payload")
  if count > 0:
    result.mapping = box(mapBytes(fd, size, PROT_READ))
