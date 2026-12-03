## Worker scheduling and result delivery for Clove futures.

import std/hashes
import ./bytecode

when futuresSupported:
  import ../atom

proc isEmpty*(future: FutureState): bool {.inline.} =
  when futuresSupported: future.cell.isNil else: true

proc `==`*(left, right: FutureState): bool {.inline.} =
  when futuresSupported:
    left.cell == right.cell
  else:
    true

proc hash*(future: FutureState): Hash {.inline.} =
  when futuresSupported:
    hash(future.cell)
  else:
    Hash(0)

when futuresSupported:
  import std/[deques, locks, typedthreads]
  when defined(windows):
    from std/winlean import closeHandle

  const WorkerCount = 2

  type
    Monitor = object
      lock: Lock
      changed: Cond
      initialized: bool

    WorkerQueue* = ptr Queue
    JobRunner* =
      proc(queue: WorkerQueue, job: FutureJob): FutureOutcome {.nimcall, gcsafe.}

    Queue = object
      monitor: Monitor
      pending: Deque[FutureState]
      runner: JobRunner
      closing: bool

    PoolState = object
      queue: Queue
      workers: array[WorkerCount, Thread[WorkerQueue]]
      started: int

  var
    poolLock: Lock
    resultLock: Lock
    resultChanged: Cond
    pool: ptr PoolState
    shuttingDown: bool
    inWorker {.threadvar.}: bool

  initLock(poolLock)
  initLock(resultLock)
  initCond(resultChanged)

  proc `=destroy`(monitor: Monitor) =
    if monitor.initialized:
      deinitCond(monitor.changed)
      deinitLock(monitor.lock)

  proc init(monitor: var Monitor) =
    initLock(monitor.lock)
    initCond(monitor.changed)
    monitor.initialized = true

  proc stop(state: ptr PoolState) =
    acquire(state.queue.monitor.lock)
    state.queue.closing = true
    broadcast(state.queue.monitor.changed)
    release(state.queue.monitor.lock)
    for i in 0 ..< state.started:
      joinThread(state.workers[i])
      when defined(windows):
        discard closeHandle(state.workers[i].handle)
    `=destroy`(state[])
    deallocShared(state)

  proc shutdown() {.noconv.} =
    if inWorker:
      return
    acquire(poolLock)
    shuttingDown = true
    let state = pool
    release(poolLock)
    if state != nil:
      state.stop()

  proc atExit(
    callback: proc() {.noconv.}
  ): cint {.importc: "atexit", header: "<stdlib.h>".}

  let shutdownRegistered = atExit(shutdown) == 0

  proc claim(future: FutureState): FutureJob =
    # Serialize claims and completion checks with the waiters.
    acquire(resultLock)
    defer:
      release(resultLock)
    let snapshot = future.cell.load()
    if snapshot.phase == FuturePhase.Pending:
      future.cell.store(FuturePayload(phase: FuturePhase.Running))
      result = snapshot.job

  proc runPending(future: FutureState, queue: WorkerQueue) =
    let job = future.claim()
    if not job.function.isEmpty:
      let outcome = queue.runner(queue, job)
      acquire(resultLock)
      defer:
        release(resultLock)
      future.cell.store(FuturePayload(phase: FuturePhase.Completed, outcome: outcome))
      broadcast(resultChanged)

  proc take(queue: WorkerQueue): FutureState =
    acquire(queue.monitor.lock)
    defer:
      release(queue.monitor.lock)
    while queue.pending.len == 0 and not queue.closing:
      wait(queue.monitor.changed, queue.monitor.lock)
    if queue.pending.len > 0:
      result = queue.pending.popFirst()

  proc work(queue: WorkerQueue) {.thread.} =
    inWorker = true
    while true:
      let future = queue.take()
      if future.isEmpty:
        return
      future.runPending(queue)

  proc startPool(runner: JobRunner): ptr PoolState =
    let state = createShared(PoolState)
    state.queue.monitor.init()
    state.queue.runner = runner
    try:
      for i in 0 ..< WorkerCount:
        createThread(state.workers[i], work, addr state.queue)
        inc state.started
    except ResourceExhaustedError:
      state.stop()
      raise
    result = state

  proc enqueue(queue: WorkerQueue, job: FutureJob): FutureState =
    let future =
      FutureState(cell: newAtomRef(FuturePayload(phase: FuturePhase.Pending, job: job)))
    acquire(queue.monitor.lock)
    defer:
      release(queue.monitor.lock)
    queue.pending.addLast(future)
    signal(queue.monitor.changed)
    result = future

  proc submit*(queue: WorkerQueue, job: FutureJob, runner: JobRunner): FutureState =
    if queue != nil:
      return queue.enqueue(job)
    acquire(poolLock)
    defer:
      release(poolLock)
    if shuttingDown:
      raise newException(ResourceExhaustedError, "the Clove future pool is stopping")
    if pool == nil:
      if not shutdownRegistered:
        raise newException(
          ResourceExhaustedError, "cannot register Clove future pool shutdown"
        )
      pool = startPool(runner)
    result = (addr pool.queue).enqueue(job)

  proc awaitResult*(future: FutureState, queue: WorkerQueue): FutureOutcome =
    let snapshot = future.cell.load()
    if snapshot.phase == FuturePhase.Completed:
      return snapshot.outcome
    if queue != nil:
      # Claim the awaited job directly when every worker might be waiting.
      future.runPending(queue)
    acquire(resultLock)
    defer:
      release(resultLock)
    while true:
      let snapshot = future.cell.load()
      if snapshot.phase == FuturePhase.Completed:
        return snapshot.outcome
      wait(resultChanged, resultLock)
