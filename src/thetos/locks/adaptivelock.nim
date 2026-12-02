## Compact mutual exclusion for use within one process.
##
## An uncontended acquisition uses one atomic compare-and-swap. Under
## contention, the caller spins briefly and then sleeps. Waiting threads
## use shared queues keyed by lock address, so each lock needs just one byte.

import std/[locks, monotimes]
import ../private/atomicops

when defined(nimony):
  {.feature: "lenientnils".}
else:
  import std/hashes

type
  AdaptiveLock* = object
    ## Non-reentrant lock. A default value is unlocked.
    ## Keep it at a stable address once shared, and release it on the acquiring thread.
    state: Atomic[uint8]

  Wake = enum
    waiting
    retry
    granted

  Waiter = object
    lock: ptr AdaptiveLock
    next: ptr Waiter
    wake: Cond
    mutex: Lock
    token: Wake

  WaitBucket = object
    mutex: Lock
    head, tail: ptr Waiter
    nextHandoff: int64

const
  unlocked = 0'u8
  held = 1'u8
  hasWaiters = 2'u8
  contended = held or hasWaiters
  handoffIntervalNs = 1_000_000
  bucketCount = 64

var waitBuckets: array[bucketCount, WaitBucket]
for bucket in waitBuckets.mitems:
  initLock(bucket.mutex)

proc `=copy`*(dst: var AdaptiveLock, src: AdaptiveLock) {.error.}
proc `=dup`*(src: AdaptiveLock): AdaptiveLock {.error.}
proc `=sink`*(dst: var AdaptiveLock, src: AdaptiveLock) {.error.}
proc `=wasMoved`*(lock: var AdaptiveLock) {.error.}
proc move*(lock: var AdaptiveLock): AdaptiveLock {.error.}
proc swap*(a, b: var AdaptiveLock) {.error.}

when defined(macosx):
  proc threadSwitch(
    thread: cuint, option: cint, ms: cuint
  ): cint {.importc: "thread_switch", header: "<mach/mach.h>".}

  let depress {.importc: "SWITCH_OPTION_DEPRESS", header: "<mach/thread_switch.h>".}:
    cint
elif defined(windows):
  proc switchToThread(): cint {.
    importc: "SwitchToThread", stdcall, header: "<windows.h>"
  .}

# Back off between reads of the contended cache line. WebKit's SpinBackoff
# uses nine exponential pause steps and five scheduler yields on Apple silicon.
const
  pauseSteps =
    when defined(macosx) and defined(arm64):
      9
    elif defined(macosx) or defined(windows):
      0
    elif defined(amd64):
      6
    else:
      8
  yieldSteps =
    when defined(macosx) and defined(arm64):
      5
    elif defined(macosx) or defined(windows):
      40
    else:
      0

proc backoff(step: int) {.inline.} =
  if step < pauseSteps:
    for _ in 0 ..< (1 shl step):
      when defined(arm64) and defined(macosx):
        {.emit: """__asm__ volatile ("isb");""".}
      else:
        cpuRelax()
  else:
    when defined(macosx):
      discard threadSwitch(0, depress, 1)
    elif defined(windows):
      discard switchToThread()

proc tryAcquire*(lock: var AdaptiveLock): bool {.inline, raises: [].} =
  ## Acquires an available lock or returns false immediately if it is held.
  var state = lock.state.load(moRelaxed)
  while (state and held) == 0:
    if lock.state.compareExchangeWeak(state, state or held, moAcquire, moRelaxed):
      return true
  false

proc bucketFor(lock: var AdaptiveLock): ptr WaitBucket {.inline.} =
  when defined(nimony):
    let address = cast[uint](addr lock)
    let index =
      int((address xor (address shr 6) xor (address shr 12)) and uint(bucketCount - 1))
    # The array never moves. Callers hold the bucket mutex when accessing its queue.
    {.cast(assumeSync).}:
      result = addr waitBuckets[index]
  else:
    addr waitBuckets[hash(addr lock) and (bucketCount - 1)]

proc park(lock: var AdaptiveLock): Wake =
  let bucket = bucketFor(lock)
  var waiter = Waiter(lock: addr lock)
  initLock(waiter.mutex)
  initCond(waiter.wake)
  defer:
    deinitCond(waiter.wake)
    deinitLock(waiter.mutex)

  locks.withLock bucket.mutex:
    # Validate while holding the same bucket mutex that protects the unlock
    # decision. A thread which missed an unlock can retry without sleeping.
    if lock.state.load(moRelaxed) != contended:
      return retry
    if bucket.tail == nil:
      bucket.head = addr waiter
    else:
      bucket.tail.next = addr waiter
    bucket.tail = addr waiter

  locks.withLock waiter.mutex:
    while waiter.token == waiting:
      wait(waiter.wake, waiter.mutex)
    result = waiter.token

proc acquireSlow(lock: var AdaptiveLock) =
  var step = 0
  while true:
    var state = lock.state.load(moRelaxed)
    if (state and held) == 0:
      if lock.state.compareExchangeWeak(state, state or held, moAcquire, moRelaxed):
        return
    elif state == held and step < pauseSteps + yieldSteps:
      backoff(step)
      inc step
    else:
      if state == held and
          not lock.state.compareExchangeWeak(state, contended, moRelaxed, moRelaxed):
        continue
      if lock.park() == granted:
        return

proc acquire*(lock: var AdaptiveLock) {.inline, raises: [].} =
  ## Acquires the lock, spinning briefly and then sleeping if necessary.
  var expected = unlocked
  if not lock.state.compareExchangeWeak(expected, held, moAcquire, moRelaxed):
    acquireSlow(lock)

proc releaseSlow(lock: var AdaptiveLock) =
  let bucket = bucketFor(lock)
  var waiter: ptr Waiter
  var token = retry
  locks.withLock bucket.mutex:
    var previous: ptr Waiter = nil
    waiter = bucket.head
    while waiter != nil and waiter.lock != addr lock:
      previous = waiter
      waiter = waiter.next
    if waiter == nil:
      lock.state.store(unlocked, moRelease)
      return

    if previous == nil:
      bucket.head = waiter.next
    else:
      previous.next = waiter.next
    if bucket.tail == waiter:
      bucket.tail = previous

    # A nonempty bucket may contain waiters for this or another lock. A
    # false positive only costs one extra slow unlock, avoiding a second scan.
    var nextState = if bucket.head == nil: unlocked else: hasWaiters
    let now = getMonoTime().ticks
    if now >= bucket.nextHandoff:
      bucket.nextHandoff = now + handoffIntervalNs
      token = granted
      nextState = nextState or held
    lock.state.store(nextState, moRelease)

  # Signal outside the shared bucket. The private mutex publishes the
  # critical section on handoff and pins the stack waiter until signal returns.
  locks.withLock waiter.mutex:
    waiter.token = token
    signal(waiter.wake)

proc release*(lock: var AdaptiveLock) {.inline, raises: [].} =
  ## Releases a lock held by the calling thread.
  var expected = held
  if not lock.state.compareExchange(expected, unlocked, moRelease, moRelaxed):
    releaseSlow(lock)

template withLock*(lock: var AdaptiveLock, body: untyped) =
  ## Acquires the lock, runs the body and releases it on scope exit.
  let lockAddr = addr lock
  acquire(lockAddr[])
  try:
    when defined(nimony):
      body
    else:
      {.locks: [lock].}:
        body
  finally:
    release(lockAddr[])
