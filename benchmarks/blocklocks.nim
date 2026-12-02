## Compare lock throughput with a shared counter.
## Run from the repository root with `nim r -d:release benchmarks/blocklocks.nim`.
## For 32, 64, and 128 workers with fixed total work, run
## `nim r -d:release -d:lockBenchScale benchmarks/blocklocks.nim`.

import std/[algorithm, assertions, atomics, locks, monotimes, strformat, times]
import thetos/locks/[adaptivelock, spinlock]

when defined(posix):
  from std/posix import clock_gettime, CLOCK_PROCESS_CPUTIME_ID, Timespec

const WorkRounds = 128

when defined(lockBenchScale):
  const
    ThreadCounts = [32, 64, 128]
    Runs = 5
    CounterWork = 1_048_576
    ArithmeticWork = 262_144
else:
  const
    ThreadCounts = [1, 2, 4, 8, 16, 32]
    Runs = 9
    CounterWork = 250_000
    ArithmeticWork = 30_000

type
  LockKind = enum
    lkAdaptive = "AdaptiveLock"
    lkStd = "std/locks.Lock"
    lkSpin = "SpinLock"

  Shared[L] = object
    # Keep the lock, protected data, and start gate on separate cache lines.
    lock {.align: 128.}: L
    counter {.align: 128.}: int
    checksum: uint64
    when defined(lockBenchScale):
      gateLock {.align: 128.}: Lock
      readyChanged, started: Cond
      ready: int
      start: bool
    else:
      ready {.align: 128.}: Atomic[int]
      start: Atomic[bool]
    iterations: int

  Sample = object
    elapsed: float
    when defined(posix):
      cpu: float

func mix(checksum: uint64): uint64 =
  result = checksum
  for _ in 0 ..< WorkRounds:
    result = result xor (result shl 13)
    result = result xor (result shr 7)
    result = result xor (result shl 17)

when defined(posix):
  proc processCpuNs(): int64 =
    var stamp: Timespec
    doAssert clock_gettime(CLOCK_PROCESS_CPUTIME_ID, stamp) == 0
    result = stamp.tv_sec.int64 * 1_000_000_000 + stamp.tv_nsec.int64

proc worker[L; longer: static bool](shared: ptr Shared[L]) {.thread.} =
  when defined(lockBenchScale):
    withLock shared.gateLock:
      inc shared.ready
      signal(shared.readyChanged)
      while not shared.start:
        wait(shared.started, shared.gateLock)
  else:
    discard shared.ready.fetchAdd(1, moRelease)
    while not shared.start.load(moAcquire):
      cpuRelax()

  for _ in 0 ..< shared.iterations:
    acquire(shared.lock)
    inc shared.counter
    when longer:
      shared.checksum = mix(shared.checksum)
    release(shared.lock)

proc measure[L; longer: static bool](
    threadCount, iterations: int, checksum: uint64
): Sample =
  var shared: Shared[L]
  shared.iterations = iterations
  shared.checksum = 1
  when L is Lock:
    initLock(shared.lock)
    defer:
      deinitLock(shared.lock)
  when defined(lockBenchScale):
    initLock(shared.gateLock)
    initCond(shared.readyChanged)
    initCond(shared.started)
    defer:
      deinitCond(shared.started)
      deinitCond(shared.readyChanged)
      deinitLock(shared.gateLock)

  var threads: array[ThreadCounts[^1], Thread[ptr Shared[L]]]
  for i in 0 ..< threadCount:
    createThread(threads[i], worker[L, longer], addr shared)
  when defined(lockBenchScale):
    # Park workers at the gate so setup does not oversubscribe the CPU.
    acquire(shared.gateLock)
    while shared.ready != threadCount:
      wait(shared.readyChanged, shared.gateLock)
  else:
    while shared.ready.load(moAcquire) != threadCount:
      cpuRelax()

  when defined(posix):
    let cpuStart = processCpuNs()
  let start = getMonoTime()
  when defined(lockBenchScale):
    shared.start = true
    broadcast(shared.started)
    release(shared.gateLock)
  else:
    shared.start.store(true, moRelease)
  for i in 0 ..< threadCount:
    joinThread(threads[i])
  let elapsed = (getMonoTime() - start).inNanoseconds
  when defined(posix):
    let cpu = processCpuNs() - cpuStart

  let operations = threadCount * iterations
  doAssert shared.counter == operations, "incorrect shared counter for " & $L
  doAssert shared.checksum == checksum, "incorrect shared checksum for " & $L
  result.elapsed = elapsed.float / operations.float
  when defined(posix):
    result.cpu = cpu.float / operations.float

proc report[longer: static bool](work: int) =
  when defined(lockBenchScale):
    echo &"{work} total acquisitions, {Runs} measured runs after one warm-up"
  else:
    echo &"{work} acquisitions per thread, {Runs} measured runs after one warm-up"
  when defined(posix):
    echo "Workers  Lock             Wall (ns/op)  Process CPU (ns/op)"
  else:
    echo "Workers  Lock             Wall (ns/op)"

  for threadCount in ThreadCounts:
    when defined(lockBenchScale):
      doAssert work mod threadCount == 0
      let iterations = work div threadCount
    else:
      let iterations = work
    var checksum = 1'u64
    when longer:
      for _ in 0 ..< (threadCount * iterations):
        checksum = mix(checksum)

    var elapsedSamples: array[LockKind, array[Runs, float]]
    when defined(posix):
      var cpuSamples: array[LockKind, array[Runs, float]]
    for run in 0 .. Runs:
      for order in LockKind:
        # Rotate the execution order between runs.
        let kind = LockKind((ord(order) + run) mod (ord(high(LockKind)) + 1))
        let sample =
          case kind
          of lkAdaptive:
            measure[AdaptiveLock, longer](threadCount, iterations, checksum)
          of lkStd:
            measure[Lock, longer](threadCount, iterations, checksum)
          of lkSpin:
            measure[SpinLock, longer](threadCount, iterations, checksum)
        if run > 0:
          elapsedSamples[kind][run - 1] = sample.elapsed
          when defined(posix):
            cpuSamples[kind][run - 1] = sample.cpu

    for kind in LockKind:
      elapsedSamples[kind].sort()
      let wall = elapsedSamples[kind][Runs div 2]
      var line = &"{threadCount:>7}  {$kind:<15}  {wall:>12.1f}"
      when defined(posix):
        cpuSamples[kind].sort()
        line &= &"  {cpuSamples[kind][Runs div 2]:>19.1f}"
      echo line

echo "Wall ns/op is the median elapsed time per operation, from start gate release through thread joins."
when defined(posix):
  echo "CPU ns/op is the median total process CPU time per operation."
echo ""
echo "Shared counter increment"
report[false](CounterWork)
echo ""
echo &"Shared counter increment and {WorkRounds} rounds of dependent arithmetic under the lock"
report[true](ArithmeticWork)
