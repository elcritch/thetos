import std/os
when defined(windows):
  from std/winlean import closeHandle
elif defined(posix):
  import std/[oserrors, posix]

import thetos/[orderedmap, trievec]
import thetos/shm/collections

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

when isMainModule:
  publishCatalog()
