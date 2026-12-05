import std/[os, tempfiles]
when defined(windows):
  from std/winlean import Handle, closeHandle
elif defined(posix):
  import std/[oserrors, posix]

import thetos/[triemap, trievec]
import thetos/shm/collections

const catalogSchema = 1'u64

proc publishCatalogs() =
  let (announcements, path) = createTempFile("thetos-catalog-", ".txt")
  defer:
    close(announcements)
    removeFile(path)

  # Keep the four snapshots available until the reader has finished.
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
  stdout.flushFile()
  var catalog = toTrieMap({"north": toTrieVec([3, 5, 8]), "south": toTrieVec([2, 4])})
  for generation in 1 .. 4:
    case generation
    of 2:
      catalog["north"] = catalog["north"].pushBack(13)
    of 3:
      catalog["west"] = toTrieVec([7])
    of 4:
      catalog.del("south")
    else:
      discard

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
    if generation < 4:
      sleep(1000)

  announcements.writeLine("done")
  announcements.flushFile()
  echo "Press Enter after the reader finishes."
  stdout.flushFile()
  var line: string
  discard stdin.readLine(line)

when isMainModule:
  publishCatalogs()
