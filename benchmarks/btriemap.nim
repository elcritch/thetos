## TrieMap operations on 10,000 keys. Build includes releasing the map.
## Update and delete start each round with a copy of the original map.
## Shared keeps the original alive and discards each updated version.
##
## Run with nim r -d:release benchmarks/btriemap.nim
## Pass an operation and round count to isolate a workload for profiling.

import std/[monotimes, os, strutils, times]
import thetos/[immstr, triemap]

const
  size = 10_000
  operations = ["all", "build", "strings", "update", "shared", "lookup", "delete"]

let
  operation =
    if paramCount() > 0:
      paramStr(1)
    else:
      "all"
  rounds =
    if paramCount() > 1:
      parseInt(paramStr(2))
    else:
      100

if operation notin operations or rounds <= 0:
  quit "Usage: btriemap [" & operations.join("|") & "] [rounds]"

var checksum: int64
template bench(name: string, body: untyped) =
  if operation == "all" or operation == name:
    let start = getMonoTime()
    for _ in 0 ..< rounds:
      body
    let ns = (getMonoTime() - start).inNanoseconds.float / rounds.float / size.float
    echo name, " ", formatFloat(ns, ffDecimal, 2), " ns/key"

proc makeMap[T](keys: openArray[T]): TrieMap[T, T] =
  for key in keys:
    result[key] = key

var keys = newSeq[int](size)
var labels = newSeq[ImmStr](size)
for i in 0 ..< size:
  keys[i] = i
  labels[i] = toImmStr("key-" & $i)
  discard hash(labels[i]) # Cache the hash before timing.
let original = makeMap(keys)

bench("build"):
  let m = makeMap(keys)
  checksum += m.len

bench("strings"):
  let m = makeMap(labels)
  checksum += m.len

bench("update"):
  var m = original
  for i in keys:
    m[i] = -i
  checksum += m[size - 1]

bench("shared"):
  for i in keys:
    let m = original.put(i, -i)
    checksum += m.len

bench("lookup"):
  for i in keys:
    checksum += original[i]

bench("delete"):
  var m = original
  for i in keys:
    m.del(i)
  doAssert m.len == 0
  checksum += original.len - m.len

echo "Checksum ", checksum
