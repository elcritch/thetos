import std/[atomics, importutils, unittest]
import thetos/locks/adaptivelock {.all.}
import thetos/locks/spinlock

static:
  doAssert sizeof(AdaptiveLock) == 1

when compileOption("threads"):
  import std/[locks, monotimes, os, times, typedthreads]

  const updatesPerThread = 2_000

  type
    Visitor = object
      lock: ptr AdaptiveLock
      entered: Atomic[bool]

    Counter = object
      lock: AdaptiveLock
      value: int

    Handoff = object
      lock: AdaptiveLock
      value: int
      mayRelease: Atomic[bool]

  proc visit(visitor: ptr Visitor) {.thread.} =
    withLock visitor.lock[]:
      visitor.entered.store(true, moRelease)

  proc increment(counter: ptr Counter) {.thread.} =
    for i in 0 ..< updatesPerThread:
      withLock counter.lock:
        inc counter.value

  proc receive(handoff: ptr Handoff) {.thread.} =
    withLock handoff.lock:
      inc handoff.value
      while not handoff.mayRelease.load(moAcquire):
        cpuRelax()

  proc queuedWaiters(lock: var AdaptiveLock): int =
    privateAccess(WaitBucket)
    privateAccess(Waiter)
    let bucket = bucketFor(lock)
    locks.withLock bucket.mutex:
      var waiter = bucket.head
      while waiter != nil:
        if waiter.lock == addr lock:
          inc result
        waiter = waiter.next

  template waitUntil(condition: untyped) =
    let deadline = getMonoTime() + initDuration(seconds = 10)
    while not (condition):
      if getMonoTime() >= deadline:
        quit("Timed out waiting for: " & astToStr(condition))
      sleep(1)

suite "AdaptiveLock":
  test "a default lock supports both immediate and scoped acquisition":
    var lock: AdaptiveLock
    var spin: SpinLock
    check lock.tryAcquire()
    check not lock.tryAcquire()
    lock.release()
    withLock spin:
      withLock lock:
        check not lock.tryAcquire()
    check lock.tryAcquire()
    lock.release()

  test "withLock evaluates its target once and releases it on exception":
    var lock: AdaptiveLock
    var evaluations = 0

    proc chooseLock(): var AdaptiveLock =
      inc evaluations
      lock

    expect ValueError:
      withLock chooseLock():
        raise newException(ValueError, "from the critical section")

    check evaluations == 1
    check lock.tryAcquire()
    lock.release()

  test "tryAcquire recognizes an available lock with queued waiters":
    privateAccess(AdaptiveLock)
    var lock: AdaptiveLock
    lock.state.store(hasWaiters, moRelaxed)
    check lock.tryAcquire()
    check lock.state.load(moRelaxed) == contended
    lock.release()

  when compileOption("threads"):
    test "direct handoff reserves ownership for the queued waiter":
      privateAccess(WaitBucket)
      var handoff: Handoff
      var worker: Thread[ptr Handoff]
      handoff.lock.acquire()
      createThread(worker, receive, addr handoff)
      waitUntil handoff.lock.queuedWaiters() == 1
      let bucket = bucketFor(handoff.lock)
      locks.withLock bucket.mutex:
        bucket.nextHandoff = low(int64)
      handoff.value = 41
      handoff.lock.release()

      let barged = handoff.lock.tryAcquire()
      check not barged
      if barged:
        handoff.lock.release()
      handoff.mayRelease.store(true, moRelease)
      joinThread(worker)
      check handoff.value == 42
      check handoff.lock.tryAcquire()
      handoff.lock.release()

    test "releases drain the right queue when two lock addresses collide":
      var candidates: array[bucketCount + 1, AdaptiveLock]
      var first, second: ptr AdaptiveLock
      block findCollision:
        for i in 0 ..< candidates.len:
          for j in 0 ..< i:
            if bucketFor(candidates[i]) == bucketFor(candidates[j]):
              first = addr candidates[j]
              second = addr candidates[i]
              break findCollision
      require first != nil and second != nil

      var a = Visitor(lock: first)
      var b = Visitor(lock: second)
      var c = Visitor(lock: second)
      var firstThread, secondThread, thirdThread: Thread[ptr Visitor]
      first[].acquire()
      second[].acquire()
      createThread(firstThread, visit, addr a)
      waitUntil first[].queuedWaiters() == 1
      createThread(secondThread, visit, addr b)
      createThread(thirdThread, visit, addr c)
      waitUntil second[].queuedWaiters() == 2

      second[].release()
      waitUntil b.entered.load(moAcquire)
      waitUntil c.entered.load(moAcquire)
      joinThread(secondThread)
      joinThread(thirdThread)
      check not a.entered.load(moAcquire)
      first[].release()
      waitUntil a.entered.load(moAcquire)
      joinThread(firstThread)

    test "concurrent callers serialize updates despite contention":
      var counter: Counter
      var workers: array[4, Thread[ptr Counter]]
      for i in 0 ..< workers.len:
        createThread(workers[i], increment, addr counter)
      joinThreads(workers)
      check counter.value == workers.len * updatesPerThread
      check counter.lock.tryAcquire()
      counter.lock.release()
