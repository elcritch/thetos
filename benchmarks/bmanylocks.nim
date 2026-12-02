## Compare the footprint and shuffled-access cost of locks embedded in objects.
## Run from the repository root with `nim r -d:release benchmarks/bmanylocks.nim`.

import std/[algorithm, assertions, locks, monotimes, strformat, times]
import thetos/locks/[adaptivelock, spinlock]

const
  ObjectCounts = [1_000, 64_000, 1_000_000]
  Updates = 8_000_000
  Runs = 5
  ShuffleSeed = 88172645463325252'u64

type
  LockKind = enum
    lkNone = "Unlocked"
    lkAdaptive = "AdaptiveLock"
    lkSpin = "SpinLock"
    lkStd = "std/locks.Lock"

  NoLock = object

  Item[L] = object
    when L isnot NoLock:
      lock: L
    counter: uint64

  Layout = object
    lockSize, lockAlignment: int
    objectSize, objectAlignment: int

func layout[L](): Layout =
  when L isnot NoLock:
    result.lockSize = sizeof(L)
    result.lockAlignment = alignof(L)
  result.objectSize = sizeof(Item[L])
  result.objectAlignment = alignof(Item[L])

let layouts =
  [layout[NoLock](), layout[AdaptiveLock](), layout[SpinLock](), layout[Lock]()]

proc shuffledOrder(count: int): seq[int32] =
  result = newSeq[int32](count)
  for i in 0 ..< count:
    result[i] = int32(i)

  var state = ShuffleSeed
  for i in countdown(count - 1, 1):
    state = state xor (state shl 13)
    state = state xor (state shr 7)
    state = state xor (state shl 17)
    let j = int(state mod uint64(i + 1))
    swap(result[i], result[j])

proc measure[L](items: var seq[Item[L]], order: openArray[int32]): float =
  let sweeps = Updates div items.len
  let start = getMonoTime()
  for _ in 0 ..< sweeps:
    for index in order:
      let item = addr items[int(index)]
      when L isnot NoLock:
        acquire(item.lock)
      inc item.counter
      when L isnot NoLock:
        release(item.lock)
  let elapsed = (getMonoTime() - start).inNanoseconds

  for item in items.mitems:
    doAssert item.counter == uint64(sweeps), "incorrect counter for " & $L
    item.counter = 0
  result = elapsed.float / Updates.float

proc report(count: int) =
  doAssert Updates mod count == 0
  let order = shuffledOrder(count)
  var unlocked = newSeq[Item[NoLock]](count)
  var adaptive = newSeq[Item[AdaptiveLock]](count)
  var spin = newSeq[Item[SpinLock]](count)
  var standard = newSeq[Item[Lock]](count)
  for item in standard.mitems:
    initLock(item.lock)
  defer:
    for item in standard.mitems:
      deinitLock(item.lock)

  var samples: array[LockKind, array[Runs, float]]
  for run in 0 .. Runs:
    for position in LockKind:
      let kind = LockKind((ord(position) + run) mod layouts.len)
      let elapsed =
        case kind
        of lkNone:
          measure(unlocked, order)
        of lkAdaptive:
          measure(adaptive, order)
        of lkSpin:
          measure(spin, order)
        of lkStd:
          measure(standard, order)
      if run > 0:
        samples[kind][run - 1] = elapsed

  for kind in LockKind:
    samples[kind].sort()
    let payload = count * layouts[ord(kind)].objectSize
    let median = samples[kind][Runs div 2]
    echo &"{count:>8}  {$kind:<15}  {payload:>17}  {median:>14.2f}"

echo &"One worker, {Updates} updates per sample, {Runs} measured runs after one warm-up"
echo ""
echo "Lock             Lock size (B)  Lock alignment (B)  Object size (B)  Object alignment (B)"
for kind in LockKind:
  let sizes = layouts[ord(kind)]
  let lockSize =
    if kind == lkNone:
      "-"
    else:
      $sizes.lockSize
  let lockAlignment =
    if kind == lkNone:
      "-"
    else:
      $sizes.lockAlignment
  echo &"{$kind:<15}  {lockSize:>13}  {lockAlignment:>18}  {sizes.objectSize:>15}  " &
    &"{sizes.objectAlignment:>20}"

echo ""
echo " Objects  Lock             Array payload (B)  Median (ns/op)"
for count in ObjectCounts:
  report(count)
