# Windows backend, included by vecsnapshot.

const
  fileCurrent = DWORD(1)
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

when not declared(setLastError):
  proc setLastError(
    error: DWORD
  ) {.stdcall, dynlib: "kernel32", importc: "SetLastError".}

when not declared(flushFileBuffers):
  proc flushFileBuffers(
    file: Handle
  ): WINBOOL {.stdcall, dynlib: "kernel32", importc: "FlushFileBuffers".}

proc fileSize(file: Handle): int64 {.canRaise.} =
  result = 0'i64
  if int32(getFileSizeEx(file, addr result)) == 0:
    raiseOSError(osLastError())

proc seekFile(file: Handle, offset: int64, origin: DWORD): int64 {.canRaise.} =
  var highPart = int32(offset shr 32)
  let lowPart = cast[int32](uint32(offset and 0xffffffff'i64))
  setLastError(0)
  let lowResult = setFilePointer(file, lowPart, addr highPart, origin)
  if lowResult == INVALID_SET_FILE_POINTER:
    let error = osLastError()
    if error != OSErrorCode(0):
      raiseOSError(error)
  (int64(highPart) shl 32) or int64(cast[uint32](lowResult))

proc mapView(mapping: Handle, size: int, access: DWORD): Mapping {.canRaise.} =
  let data = mapViewOfFileEx(mapping, access, 0, 0, WinSizeT(size), nil)
  if data == nil:
    raiseOSError(osLastError())
  Mapping(data: cast[Bytes](data), size: size)

proc wideSnapshotName(name: string): WideCStringObj =
  when defined(nimony):
    var text = name
    result = newWideCString(text)
  else:
    result = newWideCString(name)

proc writeAll(file: Handle, data: Bytes, size: int) {.canRaise.} =
  var offset = 0
  while offset < size:
    var written = 0'i32
    if int32(
      writeFile(
        file,
        addr data[offset],
        int32(min(size - offset, int(high(int32)))),
        addr written,
        nil,
      )
    ) == 0:
      raiseOSError(osLastError())
    if written == 0:
      raiseOSError(OSErrorCode(errorWriteFault), "empty write to snapshot destination")
    offset += int(written)

template writeSnapshotFile(file, writeData: untyped) =
  if fileSize(file) != 0:
    invalidSnapshot("snapshot destination must be empty")
  let position = seekFile(file, 0, fileCurrent)
  discard seekFile(file, 0, FILE_BEGIN)
  try:
    writeData
    if int32(flushFileBuffers(file)) == 0:
      raiseOSError(osLastError())
  except:
    try:
      discard seekFile(file, 0, FILE_BEGIN)
      discard setEndOfFile(file)
      discard seekFile(file, position, FILE_BEGIN)
    except:
      discard # The caller discards the destination after a failure.
    raise
  discard seekFile(file, position, FILE_BEGIN)

proc writeUint32Snapshot*(file: Handle, values: TrieVec[uint32]) {.canRaise.} =
  ## Writes a snapshot to a fresh, exclusively held, empty file opened for
  ## synchronous writing. Borrows the Win32 handle and preserves its position.
  ## Checks writeback before returning. Discard the destination on failure.
  ## Raises `ValueError` for a nonempty destination or unrepresentable length,
  ## and `OSError` for system call failures.
  let count = uint64(values.len)
  discard snapshotSize(count)
  writeSnapshotFile(file):
    for data, size in encodedChunks(values, count):
      writeAll(file, data, size)

proc openSnapshotView(mapping: Handle, available: int64): Uint32Snapshot {.canRaise.} =
  let header = mapView(mapping, headerSize, FILE_MAP_READ)
  let count = readCount(header.data)
  let size = snapshotSize(count)
  if int64(size) > available:
    invalidSnapshot("truncated vector snapshot payload")
  if count > 0:
    result = Uint32Snapshot(mapping: box(mapView(mapping, size, FILE_MAP_READ)))
  else:
    result = default(Uint32Snapshot)

template openSnapshotFile(file, minimum, readData: untyped): untyped =
  let available {.inject.} = fileSize(file)
  if available < minimum:
    invalidSnapshot("truncated snapshot header")
  let mapping {.inject.} = createFileMappingW(file, nil, PAGE_READONLY, 0, 0, nil)
  if cast[int](mapping) == 0:
    raiseOSError(osLastError())
  defer:
    discard closeHandle(mapping)
  readData

proc openUint32Snapshot*(file: Handle): Uint32Snapshot {.canRaise.} =
  ## Validates and maps an immutable snapshot from a readable Win32 file handle.
  ## Borrows the handle without seeking. It can be closed immediately afterward.
  ## Raises `ValueError` for invalid bytes and `OSError` for system call failures.
  openSnapshotFile(file, headerSize):
    openSnapshotView(mapping, available)

template createSnapshotMapping(size, name, writeData: untyped): untyped =
  if '\0' in name:
    invalidSnapshot("snapshot mapping name contains a NUL")
  let wideName = wideSnapshotName(name)
  let nativeName = toWideCString(wideName)
  var namePtr: pointer = nil
  if name.len != 0:
    namePtr = cast[pointer](nativeName)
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
  if cast[int](mapping) == 0:
    raiseOSError(error)
  defer:
    discard closeHandle(mapping)
  if error == OSErrorCode(errorAlreadyExists):
    raiseOSError(error)
  block:
    let view {.inject.} = mapView(mapping, size, FILE_MAP_WRITE)
    writeData
  let process = getCurrentProcess()
  result = cast[Handle](0)
  when defined(nimony):
    let duplicated =
      duplicateHandle(process, mapping, process, result, FILE_MAP_READ, WINBOOL(0), 0)
  else:
    let duplicated =
      duplicateHandle(process, mapping, process, addr result, FILE_MAP_READ, 0, 0)
  if int32(duplicated) == 0:
    raiseOSError(osLastError())

proc createUint32SnapshotMapping*(
    values: TrieVec[uint32], name = ""
): Handle {.canRaise.} =
  ## Creates a pagefile-backed snapshot and returns an owned, read-only Win32
  ## mapping handle. The caller must close it with `CloseHandle`. An empty name
  ## creates an unnamed mapping that can be shared with `DuplicateHandle`.
  ## Publish the handle or name only after success. An existing name raises
  ## `OSError` and leaves that mapping intact.
  let count = uint64(values.len)
  let size = snapshotSize(count)
  createSnapshotMapping(size, name):
    writeMappedSnapshot(view, values, count)

proc openUint32SnapshotMapping*(mapping: Handle): Uint32Snapshot {.canRaise.} =
  ## Validates and opens a committed, immutable Win32 pagefile-backed mapping.
  ## Borrows the mapping handle, which can be closed immediately afterward. Raises
  ## `ValueError` for invalid headers and `OSError` if a view cannot be mapped.
  # Win32 bounds the requested view by the mapping's page-rounded extent.
  openSnapshotView(mapping, high(int64))

template withNamedSnapshotMapping(name, readData: untyped): untyped =
  if name.len == 0 or '\0' in name:
    invalidSnapshot("expected a nonempty snapshot mapping name without NUL")
  let wideName = wideSnapshotName(name)
  let mapping {.inject.} =
    openFileMappingW(FILE_MAP_READ, WINBOOL(0), toWideCString(wideName))
  if cast[int](mapping) == 0:
    raiseOSError(osLastError())
  defer:
    discard closeHandle(mapping)
  readData

proc openUint32SnapshotMapping*(name: string): Uint32Snapshot {.canRaise.} =
  ## Opens a published mapping by name with read-only access. The publishing
  ## process must keep a handle or view alive until the reader opens it.
  withNamedSnapshotMapping(name):
    openUint32SnapshotMapping(mapping)
