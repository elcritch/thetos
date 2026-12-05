# Share a collection between two processes

[producer.nim](producer.nim) publishes four versions of a
`TrieMap[string, TrieVec[int]]`, one second apart. Each version has its own
immutable shared-memory object. The producer adds its name to a temporary
announcement file after the snapshot is ready.

[reader.nim](reader.nim) follows the announcement file and opens each
snapshot in order. It reads the station values from shared memory and
materializes the map to compare it with the previous version using
`TrieMap.diff`.

Build both programs from the repository root with Nim 2.

```sh
nim c examples/shm/producer.nim
nim c examples/shm/reader.nim
```

In the first terminal, start the producer.

```sh
./examples/shm/producer
```

In a second terminal, pass the path printed after `Announcement file`.
The reader catches up if the producer has already published updates.

```sh
./examples/shm/reader "/tmp/thetos-catalog-example.txt"
```

```text
Generation 1
  north [3, 5, 8]
  south [2, 4]
Generation 2
  north [3, 5, 8, 13]
  south [2, 4]
Diff
  changed north [3, 5, 8] -> [3, 5, 8, 13]
```

The third version adds the west station, and the fourth removes the south
station. The reader exits after it prints the last version.

On Windows, add `--cc:gcc` to both build commands to use MinGW. Run
`examples\shm\producer.exe` and pass the printed path in quotes to
`examples\shm\reader.exe`.

Press Enter in the producer after the reader finishes to release all four
snapshots and remove the announcement file.
[Shared memory guide](../../docs/shared_memory.md)
