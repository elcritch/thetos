import std/[algorithm, os, sequtils, strutils]
when defined(posix):
  import std/[oserrors, posix]

import thetos/[triemap, trievec]
import thetos/shm/collections

type Catalog = TrieMap[string, TrieVec[int]]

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

proc readCatalogs(path: string) =
  var previous: Catalog
  var generation = 0
  var offset = 0
  while true:
    let announcements = readFile(path)
    var newline = announcements.find('\n', offset)
    # A reader can see an append in progress. Process only complete lines.
    while newline >= 0:
      let name = announcements[offset ..< newline].strip(chars = {'\r'})
      if name == "done":
        return
      offset = newline + 1
      inc generation

      # Materialize the map so the regular TrieMap.diff can compare versions.
      let current = openCatalog(name).toValue
      echo "Generation ", generation
      for station in sorted(toSeq(current.keys)):
        echo "  ", station, " ", current[station]
      if generation > 1:
        echo "Diff"
        for change in diff(previous, current):
          case change.kind
          of dkAdded:
            echo "  added ", change.key, " ", change.newValue
          of dkRemoved:
            echo "  removed ", change.key, " ", change.oldValue
          of dkChanged:
            echo "  changed ", change.key, " ", change.oldValue, " -> ", change.newValue
      previous = current
      stdout.flushFile()
      newline = announcements.find('\n', offset)
    sleep(100)

when isMainModule:
  if paramCount() != 1:
    quit("Run reader <announcement-file>.", QuitFailure)
  readCatalogs(paramStr(1))
