# FlashMap

`thetos/flashmap` is an experimental Nim 2 map for storage that can program
fresh records and erase whole regions. It uses a binary radix trie over
`uint32` keys. Each edit appends the changed path and returns its root ID
through a `var` argument. Unchanged subtrees are shared by all versions that
use them. A root ID can be copied without allocating or writing to storage.

## Storage interface

`initFlashMap[N](ctx, read, append)` borrows a backend that stores values as
`array[N, byte]`. Pick an encoding for your values and use the same encoding
when reopening a storage area. `flashRecordSize(N)` gives the encoded record
size, `max(12, 8 + N)` bytes. Trie keys and record IDs use little-endian
encoding. The backend can pad or align records to the device's program units.

- `read(ctx, id, data)` fills `data` with the complete record for `id`.
  Return `FlashStatus.IoError` or `FlashStatus.InvalidData` if the record
  is missing, unreadable, or fails the device's integrity checks.
- `append(ctx, data, id)` allocates a fresh slot, writes the complete record,
  and returns its ID on success. IDs are positive `uint32` values that
  increase in each storage area. Return `FlashStatus.NoSpace` when that area
  is full. Skip slots consumed by a failed or interrupted program operation
  when recovering the append position.
- The application owns the context and coordinates access to storage and
  roots. Each callback uses its record buffer only for the duration of the
  call. The map uses no memory mapping, heap allocation, or reference counts.

`FlashRoot(0)` is the empty map. Save `uint32(root)` with the identity of its
storage area. After a restart, reopen that area and reconstruct the root with
`FlashRoot(savedId)`. A root applies to the same storage area and generation
until the area is erased and reused.

```nim
import thetos/flashmap

proc saveLimit(m: FlashMap[2], root: var FlashRoot): FlashStatus =
  m.put(root, 17, [42'u8, 0]) # Encode the uint16 value 42 in little-endian order.
```

`get` returns `FlashStatus.NotFound` for an absent key. Writing the same
value and deleting an absent key are successful no-ops. On failure, a write
leaves the supplied root unchanged. Fresh records written before that failure
remain in the area and can be dropped during the next collection.

## Collection and publication

Track space in your allocator and call `collect(active, reserve, relocated)`
at a threshold you choose. Start with `var relocated = root` and a separate,
erased reserve area. For one live root, the collector needs one record buffer
and at most 33 levels of stack. An empty map needs no records, and a map with
`n` entries needs `2*n - 1` records after collection. Leave room for new
edits after the copy. A single `put` appends at most 33 records.

To retain multiple versions, pass the live roots and caller-owned scratch
space to `collect(active, reserve, relocatedRoots, scratch)`. Shared records
are copied once. The scratch array needs a `FlashRoot` for each ID through the
largest live root ID. The collector replaces all supplied roots after the copy
succeeds. On failure, the input roots still resolve in the active area. Erase
the attempted destination before retrying if you need to regain its consumed
space.

For durable edits, finish programming the records before publishing the root.
For durable collection, finish the copy and publish the reserve area's ID
and relocated roots together. Make that publication recoverable after a reset
using device-specific metadata, such as a journal with a format version,
generation, and integrity check. Keep the active area until publication is
durable and every reader using its old roots has finished. The application
then erases and reuses that area. The storage driver handles programming,
flushes, and erases.

Updates read the old path and program fresh records, so sector erases can
be batched at collection time. Rotating storage areas spreads erases across
those areas. The device geometry, live data size, and frequency of updates
determine how much wear this saves, since collection rewrites the live records.
