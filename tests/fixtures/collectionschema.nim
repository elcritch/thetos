import std/os
when defined(windows):
  from std/winlean import Handle
  template nativeHandle(file: File): untyped =
    Handle(getOsFileHandle(file))

else:
  template nativeHandle(file: File): untyped =
    getFileHandle(file)

import thetos/trievec
import thetos/shm/collections

type Rows = TrieVec[int]

# The two builds instantiate the same layout through different type spellings.
# They also use the same scalar alias for different underlying types.
when defined(collectionSchemaReader):
  type Measurement = float64
  echo snapshotLayoutHash(TrieVec[int])
else:
  type Measurement = int64
  echo snapshotLayoutHash(Rows)
echo snapshotLayoutHash(Measurement)

block:
  when defined(collectionSchemaReader):
    let file = open(paramStr(2), fmRead)
    defer:
      close(file)
    case paramStr(1)
    of "rows":
      let snapshot = openSnapshot(nativeHandle(file), Rows)
      doAssert snapshot.toValue == toTrieVec([3, 5, 8])
    of "measurement":
      try:
        discard openSnapshot(nativeHandle(file), Measurement)
        doAssert false, "incompatible scalar snapshot was accepted"
      except ValueError as failure:
        doAssert failure.msg == "collection snapshot layout fingerprint differs"
    else:
      quit("Unknown fixture command", QuitFailure)
  else:
    let file = open(paramStr(2), fmReadWrite)
    defer:
      close(file)
    case paramStr(1)
    of "rows":
      let rows: Rows = toTrieVec([3, 5, 8])
      writeSnapshot(nativeHandle(file), rows)
    of "measurement":
      writeSnapshot(nativeHandle(file), Measurement(42))
    else:
      quit("Unknown fixture command", QuitFailure)
