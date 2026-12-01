import std/unittest
import thetos/locks/spinlock

when compileOption("threads"):
  import std/typedthreads

  const updatesPerThread = 10_000

  type Counter = object
    lock: SpinLock
    value: int

  proc increment(counter: ptr Counter) {.thread.} =
    for i in 0 ..< updatesPerThread:
      withLock counter.lock:
        inc counter.value

suite "SpinLock":
  test "a default lock can be acquired, released and reacquired":
    var lock: SpinLock
    check lock.tryAcquire()
    check not lock.tryAcquire()
    lock.release()
    lock.acquire()
    check not lock.tryAcquire()
    lock.release()
    check lock.tryAcquire()
    lock.release()

  test "withLock evaluates its lock once and releases it on exception":
    var lock: SpinLock
    var evaluations = 0

    proc chooseLock(): var SpinLock =
      inc evaluations
      lock

    expect ValueError:
      withLock chooseLock():
        check not lock.tryAcquire()
        raise newException(ValueError, "from the critical section")

    check evaluations == 1
    check lock.tryAcquire()
    lock.release()

  when compileOption("threads"):
    test "concurrent callers serialize updates to shared data":
      var counter: Counter
      var workers: array[4, Thread[ptr Counter]]
      for i in 0 ..< workers.len:
        createThread(workers[i], increment, addr counter)
      joinThreads(workers)
      check counter.value == workers.len * updatesPerThread
