## Mutual exclusion for very short critical sections within one process.
##
## Waiting threads poll the lock and can consume CPU for as long as the
## holder is delayed. Use `std/locks.Lock` for critical sections that may
## block or take substantial time.

import ../private/atomicops

type SpinLock* = object
  ## Non-reentrant lock. A default value is unlocked.
  ## Keep the lock at a stable address once shared. All users must access
  ## the same instance, and only the acquiring thread may release it.
  held: Atomic[bool]

proc `=copy`*(dst: var SpinLock, src: SpinLock) {.error.}
proc `=dup`*(src: SpinLock): SpinLock {.error.}
proc `=sink`*(dst: var SpinLock, src: SpinLock) {.error.}
proc `=wasMoved`*(lock: var SpinLock) {.error.}
proc move*(lock: var SpinLock): SpinLock {.error.}
proc swap*(a, b: var SpinLock) {.error.}

proc tryAcquire*(lock: var SpinLock): bool {.inline, raises: [].} =
  ## Acquires an available lock or returns false immediately if it is held.
  var expected = false
  lock.held.compareExchange(expected, true, moAcquire, moRelaxed)

proc acquire*(lock: var SpinLock) {.raises: [].} =
  ## Spins until it acquires the lock. Acquisition order is unspecified.
  while not lock.tryAcquire():
    # Wait until the lock looks available before trying the CAS again.
    while lock.held.load(moRelaxed):
      cpuRelax()

proc release*(lock: var SpinLock) {.inline, raises: [].} =
  ## Releases a lock held by the calling thread.
  lock.held.store(false, moRelease)

template withLock*(lock: var SpinLock, body: untyped) =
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
