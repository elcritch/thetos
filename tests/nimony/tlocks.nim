import std/[assertions, rawthreads]
import thetos/locks/[adaptivelock, spinlock]
from thetos/private/runtime import raiseKeyError
include thetos/private/compat2

const updatesPerThread = 10_000

type Counter[L] = object
  lock: L
  value: int

assert sizeof(AdaptiveLock) == 1

template checkLock(L: untyped) {.untyped.} =
  block:
    proc increment(arg: pointer) {.nimcall.} =
      let counter = cast[ptr Counter[L]](arg)
      for i in 0 ..< updatesPerThread:
        withLock counter.lock:
          inc counter.value

    var counter = Counter[L]()
    assert counter.lock.tryAcquire()
    assert not counter.lock.tryAcquire()
    counter.lock.release()

    var evaluations = 0
    proc chooseLock(counter: var Counter[L], evaluations: var int): var L =
      inc evaluations
      counter.lock

    var caught = false
    try:
      withLock chooseLock(counter, evaluations):
        raiseKeyError("missing")
    except ErrorCode as error:
      assert error == KeyError
      caught = true
    assert caught
    assert evaluations == 1
    assert counter.lock.tryAcquire()
    counter.lock.release()

    var workers {.noinit.}: array[4, RawThread]
    for i in 0 ..< workers.len:
      onRaiseQuit workers[i].create(increment, addr counter)
    for i in 0 ..< workers.len:
      workers[i].join()
    assert counter.value == workers.len * updatesPerThread

checkLock(SpinLock)
checkLock(AdaptiveLock)
