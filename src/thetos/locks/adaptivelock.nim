## Compact mutual exclusion for use within one process.
##
## An uncontended acquisition uses one atomic compare-and-swap. Under
## contention, the caller spins briefly and then sleeps. Waiting threads
## use shared queues keyed by lock address, so each lock needs just one byte.

import std/locks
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

  Waiter = object
    lock: ptr AdaptiveLock
    next: ptr Waiter
    wake: Cond
    notified: bool

  WaitBucket = object
    mutex: Lock
    head, tail: ptr Waiter

const
  unlocked = 0'u8
  held = 1'u8
  hasWaiters = 2'u8
  contended = held or hasWaiters
  spinAttempts = 32
  bucketCount = 64

var waitBuckets: array[bucketCount, WaitBucket]
for bucket in waitBuckets.mitems:
  initLock(bucket.mutex)

proc `=copy`*(dst: var AdaptiveLock, src: AdaptiveLock) {.error.}
proc `=dup`*(src: AdaptiveLock): AdaptiveLock {.error.}

proc tryAcquire*(lock: var AdaptiveLock): bool {.inline, raises: [].} =
  ## Acquires an available lock or returns false immediately if it is held.
  var expected = unlocked
  if lock.state.compareExchange(expected, held, moAcquire, moRelaxed):
    return true
  expected = hasWaiters
  lock.state.compareExchange(expected, contended, moAcquire, moRelaxed)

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

proc acquireOrMarkContended(lock: var AdaptiveLock): bool =
  # With the bucket mutex held, try to acquire and mark contention in the
  # same operation. If another thread owns the lock, it must examine the
  # queue before unlocking. A previous zero also proves the queue is empty.
  let state = lock.state.fetchOr(contended, moAcquire)
  if state == unlocked:
    lock.state.store(held, moRelaxed)
  (state and held) == 0

proc acquireSlow(lock: var AdaptiveLock) =
  for i in 0 ..< spinAttempts:
    let state = lock.state.load(moRelaxed)
    if state == contended:
      break
    if (state and held) == 0 and lock.tryAcquire():
      return
    cpuRelax()

  let bucket = bucketFor(lock)
  locks.withLock bucket.mutex:
    if lock.acquireOrMarkContended():
      return

    var waiter = Waiter(lock: addr lock)
    initCond(waiter.wake)
    defer:
      deinitCond(waiter.wake)

    while true:
      waiter.next = nil
      waiter.notified = false
      if bucket.tail == nil:
        bucket.head = addr waiter
      else:
        bucket.tail.next = addr waiter
      bucket.tail = addr waiter
      while not waiter.notified:
        wait(waiter.wake, bucket.mutex)
      if lock.acquireOrMarkContended():
        return

proc acquire*(lock: var AdaptiveLock) {.inline, raises: [].} =
  ## Acquires the lock, spinning briefly and then sleeping if necessary.
  if not lock.tryAcquire():
    acquireSlow(lock)

proc releaseSlow(lock: var AdaptiveLock) =
  let bucket = bucketFor(lock)
  locks.withLock bucket.mutex:
    var previous: ptr Waiter = nil
    var waiter = bucket.head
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

    var remaining = waiter.next
    while remaining != nil and remaining.lock != addr lock:
      remaining = remaining.next
    let nextState = if remaining == nil: unlocked else: hasWaiters
    lock.state.store(nextState, moRelease)
    waiter.notified = true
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
