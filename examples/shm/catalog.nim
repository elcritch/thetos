import std/os
when defined(windows):
  from std/winlean import closeHandle
elif defined(posix):
  import std/[oserrors, posix]

import thetos/[orderedmap, trievec]
import thetos/shm/collections

type Catalog = OrderedMap[string, TrieVec[int]]

const catalogSchema = 1'u64

proc publishCatalog() =
  let catalog =
    toOrderedMap({"north": toTrieVec([3, 5, 8]), "south": toTrieVec([2, 4])})
  let name =
    when defined(windows):
      "Local\\thetos-catalog-" & $getCurrentProcessId()
    else:
      "/thetos-catalog-" & $getCurrentProcessId()

  when defined(windows):
    let mapping = createSnapshotMapping(catalog, name, catalogSchema)
    defer:
      discard closeHandle(mapping)
  else:
    let fd = shm_open(name.cstring, O_RDWR or O_CREAT or O_EXCL, Mode(0o600))
    if fd < 0:
      raiseOSError(osLastError(), name)
    defer:
      discard shm_unlink(name.cstring)
      discard posix.close(fd)
    writeSnapshot(fd, catalog, catalogSchema)

  echo "Published ", name
  echo "Run the reader in another terminal, then press Enter here."
  stdout.flushFile()
  var line: string
  discard stdin.readLine(line)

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
  if paramCount() == 1 and paramStr(1) == "publish":
    publishCatalog()
  elif paramCount() == 2 and paramStr(1) == "read":
    readCatalog(paramStr(2))
  else:
    quit("Run catalog publish or catalog read <mapping-name>.", QuitFailure)
