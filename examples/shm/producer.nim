import std/[atomics, os, tempfiles, typedthreads]
when defined(windows):
  from std/winlean import Handle, closeHandle
elif defined(posix):
  import std/[oserrors, posix]

import thetos/[triemap, trievec]
import thetos/shm/collections

const
  catalogSchema = 1'u64
  retainedSnapshots = 8

var stopRequested: Atomic[bool]

proc waitForEnter() {.thread.} =
  var line: string
  try:
    discard stdin.readLine(line)
  except IOError:
    discard # Stop if standard input closes.
  stopRequested.store(true, moRelaxed)

proc publishCatalogs() =
  let (announcements, path) = createTempFile("thetos-catalog-", ".txt")
  let readerPath = path & ".reader"
  defer:
    close(announcements)
    removeFile(path)
    removeFile(readerPath)

  when defined(windows):
    var mappings: seq[Handle]
    defer:
      for mapping in mappings:
        discard closeHandle(mapping)
  else:
    var names: seq[string]
    defer:
      for name in names:
        discard shm_unlink(name.cstring)

  echo "Announcement file ", path
  echo "Press Enter to stop publishing."
  stdout.flushFile()
  var input: Thread[void]
  createThread(input, waitForEnter)

  var catalog = toTrieMap({"north": toTrieVec([3, 5, 8]), "south": toTrieVec([2, 4])})
  var generation = 0
  while not stopRequested.load(moRelaxed):
    inc generation
    case generation
    of 1:
      discard
    of 2:
      catalog["north"] = catalog["north"].pushBack(13)
    of 3:
      catalog["west"] = toTrieVec([7])
    of 4:
      catalog.del("south")
    else:
      let readings = catalog["north"]
      let count = readings.len
      catalog["north"] =
        toTrieVec([readings[count - 2], readings[count - 1], generation + 9])

    let suffix = "thetos-catalog-" & $getCurrentProcessId() & "-" & $generation
    when defined(windows):
      let name = "Local\\" & suffix
      mappings.add(createSnapshotMapping(catalog, name, catalogSchema))
    else:
      let name = "/" & suffix
      let fd = shm_open(name.cstring, O_RDWR or O_CREAT or O_EXCL, Mode(0o600))
      if fd < 0:
        raiseOSError(osLastError(), name)
      defer:
        discard posix.close(fd)
      names.add(name)
      writeSnapshot(fd, catalog, catalogSchema)

    # Announce the name only after the immutable snapshot is ready to open.
    announcements.writeLine(name)
    announcements.flushFile()
    echo "Published generation ", generation
    stdout.flushFile()

    if generation > retainedSnapshots:
      when defined(windows):
        discard closeHandle(mappings[0])
        mappings.delete(0)
      else:
        discard shm_unlink(names[0].cstring)
        names.delete(0)
    sleep(1000)

  joinThread(input)
  announcements.writeLine("done")
  announcements.flushFile()
  # Give an active reader time to drain the retained snapshots and see "done".
  for _ in 0 ..< 40:
    if not fileExists(readerPath):
      break
    sleep(50)

when isMainModule:
  publishCatalogs()
