# Share a collection between two processes

[catalog.nim](catalog.nim) publishes an `OrderedMap[string, TrieVec[int]]`.
The reader opens it by name and keeps a mapped view of one station's
readings after releasing the outer map.

Build once from the repository root with Nim 2.

```sh
nim c examples/shm/catalog.nim
```

In the first terminal, start the producer and leave it waiting.

```sh
./examples/shm/catalog publish
```

In a second terminal, pass the name printed by the producer. For example,
if it printed `Published /thetos-catalog-12345`, run the following command.

```sh
./examples/shm/catalog read /thetos-catalog-12345
```

```text
Mapped 2 stations
North readings 3 5 8
Latest north reading 8
```

On Windows, build with MinGW using `nim c --cc:gcc examples/shm/catalog.nim`.
Run `examples\shm\catalog.exe` with the same arguments and pass the name
printed by the producer, such as `Local\thetos-catalog-12345`.

Press Enter in the producer after the reader finishes. The producer
unlinks its POSIX shared-memory name or closes its Windows mapping handle.
Both processes use the same collection type and schema hash.
[Shared memory guide](../../docs/shared_memory.md)
