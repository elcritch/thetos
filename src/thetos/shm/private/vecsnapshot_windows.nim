# Windows backend, included by vecsnapshot.

const
  fileCurrent = 1'i32
  errorAlreadyExists = 183'i32
  errorWriteFault = 29'i32

# These declarations also support Nim releases that lack the winlean bindings.
when not declared(getFileSizeEx):
  proc getFileSizeEx(
    file: Handle, size: ptr int64
  ): WINBOOL {.stdcall, dynlib: "kernel32", importc: "GetFileSizeEx".}

when not declared(openFileMappingW):
  proc openFileMappingW(
    access: DWORD, inheritHandle: WINBOOL, name: WideCString
  ): Handle {.stdcall, dynlib: "kernel32", importc: "OpenFileMappingW".}

proc fileSize(file: Handle): int64 =
  if getFileSizeEx(file, addr result) == 0:
    raiseOSError(osLastError())

proc seekFile(file: Handle, offset: int64, origin: DWORD): int64 =
  var highPart = int32(offset shr 32)
  let lowPart = cast[int32](uint32(offset and 0xffffffff'i64))
  setLastError(0)
  let lowResult = setFilePointer(file, lowPart, addr highPart, origin)
  if lowResult == INVALID_SET_FILE_POINTER:
    let error = osLastError()
    if error != OSErrorCode(0):
      raiseOSError(error)
  (int64(highPart) shl 32) or int64(cast[uint32](lowResult))

proc mapView(mapping: Handle, size: int, access: DWORD): Mapping =
  let data = mapViewOfFileEx(mapping, access, 0, 0, WinSizeT(size), nil)
  if data == nil:
    raiseOSError(osLastError())
  Mapping(data: cast[Bytes](data), size: size)

proc writeAll(file: Handle, data: Bytes, size: int) =
  var offset = 0
  while offset < size:
    var written: int32
    if writeFile(file, addr data[offset], int32(size - offset), addr written, nil) == 0:
      raiseOSError(osLastError())
    if written == 0:
      raiseOSError(OSErrorCode(errorWriteFault), "empty write to snapshot destination")
    offset += int(written)

proc writeUint32Snapshot*(file: Handle, values: TrieVec[uint32]) =
  ## Writes a snapshot to a fresh, exclusively held, empty file opened for
  ## synchronous writing. Borrows the Win32 handle and preserves its position.
  ## Checks writeback before returning. Discard the destination on failure.
  ## Raises `ValueError` for a nonempty destination or unrepresentable length,
  ## and `OSError` for system call failures.
  if fileSize(file) != 0:
    raise newException(ValueError, "snapshot destination must be empty")
  let count = uint64(values.len)
  discard snapshotSize(count)
  let position = seekFile(file, 0, fileCurrent)
  discard seekFile(file, 0, FILE_BEGIN)
  try:
    for data, size in encodedChunks(values, count):
      writeAll(file, data, size)
    if flushFileBuffers(file) == 0:
      raiseOSError(osLastError())
  except OSError:
    try:
      discard seekFile(file, 0, FILE_BEGIN)
      discard setEndOfFile(file)
      discard seekFile(file, position, FILE_BEGIN)
    except OSError:
      discard # The caller discards the destination after a failure.
    raise
  discard seekFile(file, position, FILE_BEGIN)

proc openSnapshotView(mapping: Handle, available: int64): Uint32Snapshot =
  let header = mapView(mapping, headerSize, FILE_MAP_READ)
  let count = readCount(header.data)
  let size = snapshotSize(count)
  if int64(size) > available:
    raise newException(ValueError, "truncated vector snapshot payload")
  if count > 0:
    result.mapping = box(mapView(mapping, size, FILE_MAP_READ))

proc openUint32Snapshot*(file: Handle): Uint32Snapshot =
  ## Validates and maps an immutable snapshot from a readable Win32 file handle.
  ## Borrows the handle without seeking. It can be closed immediately afterward.
  ## Raises `ValueError` for invalid bytes and `OSError` for system call failures.
  let available = fileSize(file)
  if available < headerSize:
    raise newException(ValueError, "truncated vector snapshot header")
  let mapping = createFileMappingW(file, nil, PAGE_READONLY, 0, 0, nil)
  if mapping == 0:
    raiseOSError(osLastError())
  defer:
    discard closeHandle(mapping)
  openSnapshotView(mapping, available)

proc createUint32SnapshotMapping*(values: TrieVec[uint32], name = ""): Handle =
  ## Creates a pagefile-backed snapshot and returns an owned, read-only Win32
  ## mapping handle. The caller must close it with `CloseHandle`. An empty name
  ## creates an unnamed mapping that can be shared with `DuplicateHandle`.
  ## Publish the handle or name only after success. An existing name raises
  ## `OSError` and leaves that mapping intact.
  if '\0' in name:
    raise newException(ValueError, "snapshot mapping name contains a NUL")
  let count = uint64(values.len)
  let size = snapshotSize(count)
  let wideName = newWideCString(name)
  let nativeName: WideCString = wideName
  let namePtr =
    if name.len == 0:
      nil
    else:
      cast[pointer](nativeName)
  setLastError(0)
  let mapping = createFileMappingW(
    INVALID_HANDLE_VALUE,
    nil,
    PAGE_READWRITE,
    DWORD(uint64(size) shr 32),
    cast[DWORD](uint32(uint64(size) and 0xffffffff'u64)),
    namePtr,
  )
  let error = osLastError()
  if mapping == 0:
    raiseOSError(error)
  defer:
    discard closeHandle(mapping)
  if error == OSErrorCode(errorAlreadyExists):
    raiseOSError(error)
  block:
    let view = mapView(mapping, size, FILE_MAP_WRITE)
    writeMappedSnapshot(view, values, count)
  let process = getCurrentProcess()
  if duplicateHandle(process, mapping, process, addr result, FILE_MAP_READ, 0, 0) == 0:
    raiseOSError(osLastError())

proc openUint32SnapshotMapping*(mapping: Handle): Uint32Snapshot =
  ## Validates and opens a committed, immutable Win32 pagefile-backed mapping.
  ## Borrows the mapping handle, which can be closed immediately afterward. Raises
  ## `ValueError` for invalid headers and `OSError` if a view cannot be mapped.
  # Win32 bounds the requested view by the mapping's page-rounded extent.
  openSnapshotView(mapping, high(int64))

proc openUint32SnapshotMapping*(name: string): Uint32Snapshot =
  ## Opens a published mapping by name with read-only access. The publishing
  ## process must keep a handle or view alive until the reader opens it.
  if name.len == 0 or '\0' in name:
    raise
      newException(ValueError, "expected a nonempty snapshot mapping name without NUL")
  let wideName = newWideCString(name)
  let mapping = openFileMappingW(FILE_MAP_READ, 0, wideName)
  if mapping == 0:
    raiseOSError(osLastError())
  defer:
    discard closeHandle(mapping)
  openUint32SnapshotMapping(mapping)
