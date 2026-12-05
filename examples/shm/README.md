# Share a collection between two processes

[producer.nim](producer.nim) publishes an `OrderedMap[string, TrieVec[int]]`.
[reader.nim](reader.nim) opens it by name and keeps a mapped view of one
station's readings after releasing the outer map.

Build both programs from the repository root with Nim 2.

```sh
nim c examples/shm/producer.nim
nim c examples/shm/reader.nim
```

In the first terminal, start the producer and leave it waiting.

```sh
./examples/shm/producer
```

In a second terminal, pass the name printed by the producer. For example,
if it printed `Published /thetos-catalog-12345`, run the following command.

```sh
./examples/shm/reader /thetos-catalog-12345
```

```text
Mapped 2 stations
North readings 3 5 8
Latest north reading 8
```

On Windows, add `--cc:gcc` to both build commands to use MinGW. Run
`examples\shm\producer.exe` and pass the name it prints to
`examples\shm\reader.exe`, such as `Local\thetos-catalog-12345`.

Press Enter in the producer after the reader finishes. The producer
unlinks its POSIX shared-memory name or closes its Windows mapping handle.
Both processes use the same collection type and schema hash.
[Shared memory guide](../../docs/shared_memory.md)
