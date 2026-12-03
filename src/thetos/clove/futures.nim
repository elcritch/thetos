## Worker scheduling and result delivery for Clove futures.

const futuresSupported* = compileOption("threads") and defined(gcAtomicArc)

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
    Task = proc(queue: WorkerQueue) {.closure, gcsafe.}

    Queue = object
      monitor: Monitor
      pending: Deque[Task]
      closing: bool

    PoolState = object
      queue: Queue
      workers: array[WorkerCount, Thread[WorkerQueue]]
      started: int

    Outcome*[T] = object
      value*: T
      error*: ref CatchableError

    FutureJob*[T] = proc(queue: WorkerQueue): Outcome[T] {.closure, gcsafe.}

    FutureState*[T] = ref object
      monitor: Monitor
      queue: WorkerQueue
      pending: FutureJob[T]
      outcome: Outcome[T]
      completed: bool

  var
    poolLock: Lock
    pool: ptr PoolState
    shuttingDown: bool
    inWorker {.threadvar.}: bool

  initLock(poolLock)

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

  proc take(queue: WorkerQueue): Task =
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
      let task = queue.take()
      if task == nil:
        return
      task(queue)

  proc startPool(): ptr PoolState =
    let state = createShared(PoolState)
    state.queue.monitor.init()
    try:
      for i in 0 ..< WorkerCount:
        createThread(state.workers[i], work, addr state.queue)
        inc state.started
    except ResourceExhaustedError:
      state.stop()
      raise
    result = state

  proc runPending[T](future: FutureState[T], queue: WorkerQueue) {.gcsafe.} =
    acquire(future.monitor.lock)
    let job = move(future.pending)
    release(future.monitor.lock)
    if job != nil:
      let outcome = job(queue)
      acquire(future.monitor.lock)
      future.outcome = outcome
      future.completed = true
      broadcast(future.monitor.changed)
      release(future.monitor.lock)

  proc enqueue[T](queue: WorkerQueue, job: FutureJob[T]): FutureState[T] =
    let future = FutureState[T](queue: queue, pending: job)
    future.monitor.init()
    acquire(queue.monitor.lock)
    defer:
      release(queue.monitor.lock)
    queue.pending.addLast(
      proc(workerQueue: WorkerQueue) {.gcsafe.} =
        future.runPending(workerQueue)
    )
    signal(queue.monitor.changed)
    result = future

  proc submit*[T](queue: WorkerQueue, job: FutureJob[T]): FutureState[T] =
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
      pool = startPool()
    result = (addr pool.queue).enqueue(job)

  proc awaitResult*[T](future: FutureState[T], queue: WorkerQueue): Outcome[T] =
    if queue != nil and queue == future.queue:
      # Claim the awaited job directly when every worker might be waiting.
      future.runPending(queue)
    acquire(future.monitor.lock)
    defer:
      release(future.monitor.lock)
    while not future.completed:
      wait(future.monitor.changed, future.monitor.lock)
    result = future.outcome

else:
  type FutureState*[T] = ref object
