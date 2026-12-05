# Shared memory

## Typed collections

On little-endian Nim 2 hosts, `thetos/shm/collections` shares complete
read-only collections, including nested collections. The writer encodes one
image. Readers map it and can look up values and iterate without rebuilding
the whole collection. A nested view keeps the same mapping alive.

The [two-process example](../examples/shm/README.md) publishes successive
named snapshots and prints the changes in a separate reader process.

```nim
import std/[os, tempfiles]
import thetos
import thetos/shm/collections

type Catalog = OrderedMap[string, TrieVec[int]]

let rows = block:
  let (file, path) = createTempFile("thetos-", ".snapshot")
  defer:
    close(file)
    removeFile(path)
  let fd = getFileHandle(file) # POSIX
  writeSnapshot(fd, toOrderedMap({"row": toTrieVec([3, 5, 8])}), schema = 1)
  let catalog = openSnapshot(fd, Catalog, schema = 1)
  catalog.viewAt("row")

assert rows.len == 3 and rows[1] == 5
assert rows.toValue == toTrieVec([3, 5, 8])
```

Use `viewAt` with a map key or vector position to keep a mapped subview.
`[]` reads one value into the receiving process. Use `toValue` to materialize
a whole snapshot or subview as an ordinary value. Snapshots preserve
vector positions, ordered-map insertion order, and sorted iteration order.
Vector indexing takes O(1) plus the cost of reading the element. Hash lookups
take expected O(1) probes and sorted lookups take O(log n) comparisons. Writing
uses memory proportional to the image size and encodes each occurrence of a value.

Supported collections are `TrieVec`, `FlexVec`, `FlexDeque`, `ImmVec`,
`TrieMap`, `OrderedMap`, `SortedMap`, `TrieSet`, and `SortedSet`.
Elements can be any of these collections, ordinary strings, `ImmStr`,
`FlexStr`, sequences, arrays, tuples, options, numbers, booleans, characters,
enums without gaps, and plain objects with trivial ownership. Plain objects
must have a valid default and have no inheritance or variant fields.

On POSIX, pass a file descriptor or a `shm_open` descriptor to
`writeSnapshot` and `openSnapshot`. On Windows, pass a native file handle
or use `createSnapshotMapping` and `openSnapshotMapping` for pagefile-backed
shared memory. The file APIs borrow their handles and preserve their positions.
Close the pagefile mapping handle returned by `createSnapshotMapping` with
`CloseHandle`. Readers can open a mapping by handle or name. As with the
uint32 format below, publish only after the write succeeds and keep the backing
bytes and size fixed while readers hold views. Use a fresh backing object
for each version.

The header carries a version, the image byte length, and a fingerprint of
the encoded type. The fingerprint includes scalar kinds, collection kinds,
array bounds, field layouts, sizes, and alignments. Transparent type aliases
share the same fingerprint. Pass the same application schema hash to readers
and writers to track constraints beyond the encoded layout. Map and set keys
must use the same deterministic hash, equality, and ordering in all processes
as applicable. Readers check the header and extent on open, validate a
fixed array's count before exposing its view, and check offsets as they
access values. Mismatches and invalid data raise `ValueError`.

Version 2 starts with `TSHM`, a uint32 version, a uint64 fingerprint, and a
uint64 image length. Collection values contain a count and image-relative
offsets to their elements. Maps store an offset for each key and each value.
Hash maps and sets also store a table of entry indices. All of these fields
use little-endian integers. Republish typed version 1 snapshots from their
original collections to use the canonical fingerprint.

## Fixed-width uint32 vectors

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
