import std/os
when defined(posix):
  import std/[oserrors, posix]

import thetos/[orderedmap, trievec]
import thetos/shm/collections

type Catalog = OrderedMap[string, TrieVec[int]]

const catalogSchema = 1'u64

proc openCatalog(name: string): Snapshot[Catalog] =
  when defined(windows):
    openSnapshotMapping(name, Catalog, catalogSchema)
  else:
    let fd = shm_open(name.cstring, O_RDONLY, Mode(0))
    if fd < 0:
      raiseOSError(osLastError(), name)
    defer:
      discard posix.close(fd)
    openSnapshot(fd, Catalog, catalogSchema)

proc readCatalog(name: string) =
  let north = block:
    let catalog = openCatalog(name)
    echo "Mapped ", catalog.len, " stations"
    catalog.viewAt("north")

  # The subview retains the mapping after both the handle and catalog are gone.
  stdout.write("North readings")
  for reading in north:
    stdout.write(" ", reading)
  stdout.writeLine("")
  echo "Latest north reading ", north[north.len - 1]

when isMainModule:
  if paramCount() != 1:
    quit("Run reader <mapping-name>.", QuitFailure)
  readCatalog(paramStr(1))
