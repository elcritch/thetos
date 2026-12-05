import std/[algorithm, os, sequtils, strutils]
when defined(windows):
  from std/winlean import ERROR_FILE_NOT_FOUND
elif defined(posix):
  import std/[oserrors, posix]

import thetos/[triemap, trievec]
import thetos/shm/collections

type Catalog = TrieMap[string, TrieVec[int]]

const
  catalogSchema = 1'u64
  chunkSize = 4096

proc loadCatalog(name: string, value: var Catalog): bool =
  when defined(windows):
    try:
      value = openSnapshotMapping(name, Catalog, catalogSchema).toValue
    except OSError as error:
      if error.errorCode != ERROR_FILE_NOT_FOUND:
        raise
      return false
  else:
    let fd = shm_open(name.cstring, O_RDONLY, Mode(0))
    if fd < 0:
      let error = osLastError()
      if error != OSErrorCode(ENOENT):
        raiseOSError(error, name)
      return false
    defer:
      discard posix.close(fd)
    value = openSnapshot(fd, Catalog, catalogSchema).toValue
  true

proc readAnnouncements(path: string, offset: int64): string =
  let file = open(path)
  defer:
    close(file)
  file.setFilePos(offset)
  result = newString(chunkSize)
  result.setLen(file.readBuffer(addr result[0], chunkSize))

proc readCatalogs(path: string) =
  let readerPath = path & ".reader"
  writeFile(readerPath, "")
  defer:
    removeFile(readerPath)

  var previous: Catalog
  var previousGeneration = 0
  var generation = 0
  var offset = 0'i64
  while true:
    let announcements = readAnnouncements(path, offset)
    var start = 0
    var newline = announcements.find('\n')
    # A reader can see an append in progress. Process only complete lines.
    while newline >= 0:
      let name = announcements[start ..< newline].strip(chars = {'\r'})
      if name == "done":
        return
      start = newline + 1
      inc generation

      # An older snapshot can expire before a late reader sees its name.
      var current: Catalog
      if loadCatalog(name, current):
        echo "Generation ", generation
        for station in sorted(toSeq(current.keys)):
          echo "  ", station, " ", current[station]
        if previousGeneration > 0:
          echo "Diff from generation ", previousGeneration
          for change in diff(previous, current):
            case change.kind
            of dkAdded:
              echo "  added ", change.key, " ", change.newValue
            of dkRemoved:
              echo "  removed ", change.key, " ", change.oldValue
            of dkChanged:
              echo "  changed ",
                change.key, " ", change.oldValue, " -> ", change.newValue
        previous = current
        previousGeneration = generation
        stdout.flushFile()
      newline = announcements.find('\n', start)
    offset += int64(start)
    if announcements.len < chunkSize or start == 0:
      sleep(100)

when isMainModule:
  if paramCount() != 1:
    quit("Run reader <announcement-file>.", QuitFailure)
  readCatalogs(paramStr(1))
