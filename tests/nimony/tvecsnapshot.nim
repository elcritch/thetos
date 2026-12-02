import std/[assertions, files, paths, syncio, tempfiles]
import thetos/[trievec, shm/vecsnapshot]
from thetos/private/runtime import liveAllocations
include thetos/private/compat2

proc checkSnapshot() {.canRaise.} =
  let (file, path) = createTempFile("thetos-vec-", ".bin")
  defer:
    removeFile(path)
  let fd = getFileHandle(file)
  var snapshot: Uint32Snapshot
  block:
    defer:
      close(file)
    setFilePos(file, 7)
    writeUint32Snapshot(fd, toTrieVec([0x01234567'u32, high(uint32)]))
    assert getFilePos(file) == 7, "writing changed the file cursor"
    let expected =
      "TV32\x01\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00\x00" &
      "\x67\x45\x23\x01\xff\xff\xff\xff"
    assert readFile($path) == expected, "snapshot bytes changed"
    snapshot = openUint32Snapshot(fd)
    assert getFilePos(file) == 7, "mapping changed the file cursor"

  assert snapshot.len == 2, "wrong mapped length after closing file"
  var seen = 0
  for i, value in snapshot:
    if i == 0:
      snapshot = default(Uint32Snapshot)
    assert value == [0x01234567'u32, high(uint32)][i], "wrong mapped value"
    inc seen
  assert seen == 2, "iteration stopped after resetting the snapshot"

proc checkInvalidHeader() {.canRaise.} =
  let (file, path) = createTempFile("thetos-vec-", ".bin")
  defer:
    close(file)
    removeFile(path)
  for input in [
    "", "BAD!\x01\0\0\0\0\0\0\0\0\0\0\0", "TV32\x02\0\0\0\0\0\0\0\0\0\0\0",
    "TV32\x01\0\0\0\x01\0\0\0\0\0\0\0", "TV32\x01\0\0\0\xff\xff\xff\xff\xff\xff\xff\xff",
  ]:
    writeFile($path, input)
    try:
      discard openUint32Snapshot(getFileHandle(file))
      assert false, "invalid snapshot was accepted"
    except ErrorCode as error:
      assert error == ValueError, "malformed snapshot did not raise ValueError"

when defined(posix):
  import std/posix/posix

  proc getpid(): Pid {.importc, sideEffect.}
  proc shmOpen(name: cstring, flags: cint): cint {.importc: "shm_open", varargs.}
  proc shmUnlink(name: cstring): cint {.importc: "shm_unlink".}

  proc checkSharedObject() {.canRaise.} =
    var name = "/thetos-vec-" & $getpid()
    let fd = shmOpen(name.toCString, O_RDWR or O_CREAT or O_EXCL, Mode(0o600))
    assert fd >= 0, "could not create the shared-memory object"
    var snapshot: Uint32Snapshot
    block:
      defer:
        assert close(fd) == 0
        assert shmUnlink(name.toCString) == 0
      writeUint32Snapshot(fd, toTrieVec([7'u32]))
      snapshot = openUint32Snapshot(fd)
    assert snapshot.len == 1 and snapshot[0] == 7

when defined(windows):
  import std/windows/winlean

  proc checkSharedObject() {.canRaise.} =
    let mapping = createUint32SnapshotMapping(toTrieVec([7'u32]))
    var snapshot: Uint32Snapshot
    block:
      defer:
        assert isSuccess(closeHandle(mapping))
      snapshot = openUint32SnapshotMapping(mapping)
    assert snapshot.len == 1 and snapshot[0] == 7

let before = liveAllocations()
onRaiseQuit checkSnapshot()
onRaiseQuit checkInvalidHeader()
when defined(posix) or defined(windows):
  onRaiseQuit checkSharedObject()
assert liveAllocations() == before, "snapshot test leaked a tracked allocation"
