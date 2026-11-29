# Shared memory

The experimental `thetos/shm/vecsnapshot` API shares a `TrieVec[uint32]`
through a file or shared-memory object on POSIX and Windows. A reader can
map the snapshot in O(1) time and read individual values by index. Writing
takes O(n) time. The fixed-width uint32 encoding gives each element a byte
offset independent of Nim's in-memory layout.

## POSIX descriptors

```nim
import std/[os, tempfiles]
import thetos/trievec
import thetos/shm/vecsnapshot

let snapshot = block:
  let (file, path) = createTempFile("thetos-", ".vec")
  defer:
    close(file)
    removeFile(path)
  let fd = getFileHandle(file)
  writeUint32Snapshot(fd, toTrieVec([3'u32, 5, 8]))
  openUint32Snapshot(fd)

assert snapshot.len == 3 and snapshot[1] == 5
```

The producer needs exclusive access to a fresh, empty, read/write descriptor.
For file-backed snapshots, the writer checks for writeback errors before returning.
After `writeUint32Snapshot` returns successfully, it can pass the descriptor
to another process over a Unix socket. The receiver calls
`openUint32Snapshot` on its own descriptor. Both functions borrow the
descriptor and preserve its file offset. The receiver can close it immediately
after opening the view.

## Windows handles

`createUint32SnapshotMapping` creates a pagefile-backed mapping and returns
an owned, read-only handle. Close it with `CloseHandle`. A reader can borrow
the handle, or a producer can pass it to another process with `DuplicateHandle`.

```nim
import std/winlean
import thetos/trievec
import thetos/shm/vecsnapshot

let snapshot = block:
  let mapping = createUint32SnapshotMapping(toTrieVec([3'u32, 5, 8]))
  defer:
    discard closeHandle(mapping)
  openUint32SnapshotMapping(mapping)

assert snapshot.len == 3 and snapshot[1] == 5
```

To share by name, pass a unique name such as `Local\my-app-vector` when
creating the mapping, then announce it after creation succeeds. A reader
calls `openUint32SnapshotMapping(name)`. Keep a handle or view alive until
the reader opens the mapping. An existing name causes creation to fail.

For a regular file, `writeUint32Snapshot` accepts a native Win32 handle to a
fresh, exclusively held file opened for synchronous writing. The reader calls
`openUint32Snapshot` with a readable native file handle. For a Nim `File`, pass
`Handle(getOsFileHandle(file))`. Both functions borrow the handle and preserve
its position.

## Snapshot lifetime and format

Copies share the mapping and can pass between threads in the same process.
The last copy releases the mapping under ARC, ORC and atomicArc.

Every holder must keep the backing bytes and size fixed from publication
until all readers release their views. A read-only mapping still reflects
writes through other handles. Truncating a regular POSIX backing file can
cause a reader to receive `SIGBUS`. Use a new backing object for each
version. Discard the destination if writing fails, since it may contain a
partial snapshot.

Version 1 stores four ASCII bytes `TV32`, a little-endian uint32 version
(`1`), and a little-endian uint64 count. At byte 16, the payload begins with
the first of exactly `count` consecutive little-endian uint32 values. Readers
ignore extra backing bytes so page-rounded shared memory works. Opening checks
the header, representable size and payload extent. Invalid data raises
`ValueError`, system call failures raise `OSError`, and out-of-range
indexing raises `IndexDefect`. Views support `len`, `[]`, `items` and `pairs`.

The [shared roots design](shared_roots.md) describes a proposed way to
publish live updates and share unchanged subtrees across versions.
