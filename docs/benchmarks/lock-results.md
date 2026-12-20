# Lock benchmark results

Measured on December 2, 2026 on an Apple M3 Pro with 12 CPU cores (6 performance and 6 efficiency),
macOS 15.7.9 (arm64), Nim 2.4.3, and Apple Clang 17. The release build used the repository
defaults of `--threads:on` and `--mm:atomicArc`. The 16- and 32-worker cases oversubscribed the
12 cores. macOS chose worker placement.

Run from the repository root.

```sh
nim r -d:release benchmarks/blocklocks.nim
```

All workers for a sample used one lock and the same protected data. The harness placed the lock,
protected data, and start gate on separate 128-byte boundaries. Every worker waited at a common
start gate and attempted its next acquisition immediately after releasing the lock. Each lock and
thread count had one warm-up and nine measured runs. Lock order rotated between runs. The harness checked the final counter and
checksum after every sample.

Wall time is monotonic elapsed time from gate release through all thread joins, divided by the
total acquisitions across workers. Process CPU time sums CPU time across the process and divides
by the same count. The comparison tables below give medians across the nine measured runs.

The arithmetic tables also include baseline measurements for the AdaptiveLock shipped in `v0.10.1`.

## Shared counter increment

250,000 acquisitions per worker.

### Wall time

| Workers | std/locks.Lock (ns/op) | AdaptiveLock (ns/op) | SpinLock (ns/op) |
|---:|---:|---:|---:|
| 1 | 9.2 | 4.1 | 2.9 |
| 2 | 7.6 | 3.5 | 51.8 |
| 4 | 17.0 | 19.0 | 110.4 |
| 8 | 14.4 | 11.3 | 167.0 |
| 16 | 15.2 | 12.9 | 301.1 |
| 32 | 15.6 | 18.4 | 388.1 |

### Process CPU time

| Workers | std/locks.Lock (ns/op) | AdaptiveLock (ns/op) | SpinLock (ns/op) |
|---:|---:|---:|---:|
| 1 | 9.3 | 4.1 | 3.0 |
| 2 | 11.9 | 5.2 | 103.2 |
| 4 | 47.1 | 70.2 | 421.5 |
| 8 | 84.5 | 59.3 | 1247.5 |
| 16 | 155.6 | 99.1 | 3219.3 |
| 32 | 153.6 | 153.7 | 4273.9 |

## Shared counter increment and dependent arithmetic

30,000 acquisitions per worker. Each critical section increments the counter and runs 128 dependent
xorshift rounds on a shared checksum.

### Wall time

| Workers | std/locks.Lock (ns/op) | Baseline AdaptiveLock (ns/op) | AdaptiveLock (ns/op) | SpinLock (ns/op) |
|---:|---:|---:|---:|---:|
| 1 | 204.0 | 203.9 | 204.1 | 203.5 |
| 2 | 278.5 | 247.3 | 302.0 | 208.4 |
| 4 | 529.7 | 815.3 | 378.5 | 209.0 |
| 8 | 467.6 | 2099.2 | 395.1 | 254.3 |
| 16 | 472.8 | 3026.6 | 506.9 | 309.3 |
| 32 | 479.5 | 3154.4 | 833.9 | 451.7 |

### Process CPU time

| Workers | std/locks.Lock (ns/op) | Baseline AdaptiveLock (ns/op) | AdaptiveLock (ns/op) | SpinLock (ns/op) |
|---:|---:|---:|---:|---:|
| 1 | 204.1 | 204.1 | 204.2 | 203.6 |
| 2 | 383.9 | 331.8 | 480.0 | 313.6 |
| 4 | 1546.2 | 2045.2 | 1073.3 | 526.7 |
| 8 | 2861.9 | 7421.7 | 1938.3 | 1464.5 |
| 16 | 4841.6 | 10640.2 | 3637.2 | 2910.7 |
| 32 | 4856.6 | 11303.2 | 6506.3 | 4758.2 |

## What changed

At 32 workers, the updated AdaptiveLock took 18.4 ns/op for the counter, down from
3,205.7 ns/op. With arithmetic inside the lock, it took 833.9 ns/op, down from 3,154.4.
Both comparison locks finished the 32-worker arithmetic workload faster.

The single-worker counter stayed at 4.1 ns/op. The two- and four-worker counter medians
increased, as did the two-worker arithmetic median.

## Why the original lock slowed down

The original lock signaled a waiter while holding the mutex for the shared wait queue.
The awakened thread then had to acquire that same mutex to retry the lock or go back to
sleep. Once workers queued, the lock skipped its initial spin loop. Under sustained
contention, unlockers and waking threads repeatedly competed for the queue mutex itself.

To isolate that cost, I took the updated implementation and changed only how it waited and
signaled. Both variants used the same lock byte, backoff, queue, and periodic handoff.
One variant used the queue mutex for condition waits and signaling. The updated implementation
uses the queue mutex to select a waiter, then releases it and signals under the waiter's own
mutex. These are measurements from a separate 32-worker experiment on the same host.

| Wait and signal under | Counter (ns/op) | Arithmetic (ns/op) | Counter waits (per 1,000 ops) | Arithmetic waits (per 1,000 ops) |
|---|---:|---:|---:|---:|
| Shared queue mutex | 1998.7 | 3379.2 | 885.5 | 994.1 |
| Waiter's own mutex | 14.2 | 739.7 | 3.8 | 356.5 |

The spin policy mattered once the queue bottleneck was removed. In a separate comparison,
adding only the new backoff to the original lock moved the counter median from 2827.0 to
2771.6 ns/op. With the updated parking code, switching from the original backoff to the
new one moved it from 81.3 to 15.2 ns/op.

The longer critical section still gives waiters time to enter a condition wait. A diagnostic
build that kept polling instead of parking brought the arithmetic median from 889.1 to
364.9 ns/op, but raised the counter median from 15.2 to 495.0 ns/op. Disabling only the
periodic direct handoff left the arithmetic median at 894.4 ns/op. These runs attribute much
of the remaining arithmetic cost to parking and waking on this workload.

Each diagnostic variant ran 40,000 counter operations or 15,000 arithmetic operations per
worker. The timing figures are medians of five runs after a warm-up, with variant order
shuffled each round. The wait counts are medians from three separate instrumented runs.
Each worker counted condition-variable wait calls locally and reported its total at exit.

## Scaling to 128 workers

These runs used the updated locks on the same host. All three worker counts oversubscribed the
12 cores, with placement chosen by macOS. Run from the repository root.

```sh
nim r -d:release -d:lockBenchScale benchmarks/blocklocks.nim
```

Each sample used 1,048,576 total acquisitions for the counter or 262,144 for the arithmetic
workload, divided evenly across workers. The arithmetic critical section included the same
128 dependent xorshift rounds. Workers parked on a condition variable at the common start gate.
Timing began before the broadcast that released workers and ended after all workers joined.
The benchmark rotated lock order and took the median of five measured runs after one warm-up.
It checked the final counter and checksum for every sample. The full run took about 23 seconds.

### Counter wall time

| Workers | std/locks.Lock (ns/op) | AdaptiveLock (ns/op) | SpinLock (ns/op) |
|---:|---:|---:|---:|
| 32 | 16.9 | 18.6 | 246.1 |
| 64 | 17.0 | 23.4 | 377.9 |
| 128 | 19.1 | 55.6 | 812.5 |

### Counter process CPU time

| Workers | std/locks.Lock (ns/op) | AdaptiveLock (ns/op) | SpinLock (ns/op) |
|---:|---:|---:|---:|
| 32 | 180.7 | 176.1 | 2695.3 |
| 64 | 181.1 | 213.9 | 4255.1 |
| 128 | 214.8 | 487.7 | 9335.3 |

### Arithmetic wall time

| Workers | std/locks.Lock (ns/op) | AdaptiveLock (ns/op) | SpinLock (ns/op) |
|---:|---:|---:|---:|
| 32 | 490.8 | 970.1 | 387.6 |
| 64 | 488.2 | 1743.4 | 246.0 |
| 128 | 493.2 | 2332.8 | 634.9 |

### Arithmetic process CPU time

| Workers | std/locks.Lock (ns/op) | AdaptiveLock (ns/op) | SpinLock (ns/op) |
|---:|---:|---:|---:|
| 32 | 5380.3 | 7164.1 | 3917.2 |
| 64 | 5344.3 | 13382.0 | 2464.8 |
| 128 | 5401.8 | 17809.0 | 7028.4 |

`std/locks.Lock` had the lowest counter wall time at each worker count. SpinLock had the
lowest arithmetic wall time at 32 and 64 workers, and `std/locks.Lock` led at 128 workers.
At 128 workers, SpinLock consumed 9,335.3 CPU ns/op on the counter and AdaptiveLock consumed
17,809.0 CPU ns/op on the arithmetic workload.

## One worker with many independently locked objects

The same Apple M3 Pro host ran a single-threaded benchmark with 1,000, 64,000, or 1,000,000
objects. Each object held a `uint64` counter, preceded by its lock in the lock variants.

```sh
nim r -d:release benchmarks/bmanylocks.nim
```

For each population size, the benchmark allocated all four arrays at their final size and
initialized standard mutexes before timing. A seeded Fisher–Yates shuffle produced one
shared order of 32-bit indexes. Each sample made 8,000,000 updates by repeating that order.
The benchmark rotated variant order, measured five runs after a warm-up, and verified and
reset every counter outside the timed interval.

### Object layout on macOS arm64

| Variant | Lock size (B) | Lock alignment (B) | Object size (B) | Object alignment (B) | One million objects (MiB) |
|---|---:|---:|---:|---:|---:|
| Unlocked | — | — | 8 | 8 | 7.63 |
| AdaptiveLock | 1 | 1 | 16 | 8 | 15.26 |
| SpinLock | 1 | 1 | 16 | 8 | 15.26 |
| `std/locks.Lock` | 64 | 8 | 72 | 8 | 68.66 |

### Object-array payload

| Objects | Unlocked (B) | std/locks.Lock (B) | AdaptiveLock (B) | SpinLock (B) |
|---:|---:|---:|---:|---:|
| 1,000 | 8,000 | 72,000 | 16,000 | 16,000 |
| 64,000 | 512,000 | 4,608,000 | 1,024,000 | 1,024,000 |
| 1,000,000 | 8,000,000 | 72,000,000 | 16,000,000 | 16,000,000 |

Payload is the object count times `sizeof(object)`, including alignment padding. Process RSS
counts resident pages and also depends on the shuffle array, allocator overhead, and runtime
memory. A one-byte lock increases this eight-byte counter object to 16 bytes because the
counter has eight-byte alignment. At one million objects, either compact lock reduces the
object-array payload by 56,000,000 bytes compared with the standard mutex.

### Shuffled access median wall time

| Objects | Unlocked (ns/op) | std/locks.Lock (ns/op) | AdaptiveLock (ns/op) | SpinLock (ns/op) |
|---:|---:|---:|---:|---:|
| 1,000 | 0.43 | 3.66 | 1.99 | 1.14 |
| 64,000 | 0.89 | 5.24 | 2.42 | 1.66 |
| 1,000,000 | 1.15 | 23.67 | 4.74 | 3.63 |

These timings include index lookup, the counter increment, and uncontended acquire and
release for the locked variants. The benchmark captures both the cost of each lock's fast
path and the effect of accessing the differently sized object arrays.

## Comparison with WebKit on the same Mac

WebKit and Thetos both keep a lock in one byte and take the uncontended path without touching
a wait queue. This makes it inexpensive to put a lock next to each object's data. Independent
objects can have different owners at the same time. WebKit also reuses each thread's parking
record and grows its table of wait queues as participating threads increase. Thetos currently
uses a stack waiter per park and 64 queue buckets. These differences affect contended paths.
The one-worker test exercises object layout and uncontended access.
[WebKit design](https://webkit.org/blog/6161/locking-in-webkit/) ·
[WebKit parking implementation](https://github.com/WebKit/WebKit/blob/9240ff34eb906e41a035e152f4a76b17055fa54c/Source/WTF/wtf/ParkingLot.cpp)

For this comparison both locks ran in the same Nim 2.4.3 C++ release executable with Apple
Clang. The WebKit variant used the inline operations from Apple's matching source release
and the contended operations in the Mac's installed JavaScriptCore framework, version
`20621.3.11.11.3`. That release yields up to 40 times before parking if nobody is parked.
The newer upstream revision used to guide Thetos has platform-specific backoff.
[Apple release](https://github.com/apple-oss-distributions/WebKit/blob/WebKit-7621.3.11.11.3/Source/WTF/wtf/LockAlgorithmInlines.h) ·
[Upstream backoff](https://github.com/WebKit/WebKit/blob/9240ff34eb906e41a035e152f4a76b17055fa54c/Source/WTF/wtf/SpinBackoff.h)

### Independent objects, one worker

The shuffled-access workload used the same permutation, eight million updates, and five timed
runs as the C-backend test above. Each lock occupied one byte. Each locked counter occupied
16 bytes, including padding. This table gives medians from the paired C++ run.

| Objects | Unlocked (ns/op) | std/locks.Lock (ns/op) | AdaptiveLock (ns/op) | WebKit WTF::Lock (ns/op) |
|---:|---:|---:|---:|---:|
| 1,000 | 0.41 | 3.24 | 1.85 | 1.83 |
| 64,000 | 0.72 | 5.12 | 2.15 | 2.06 |
| 1,000,000 | 1.03 | 23.10 | 3.42 | 3.21 |

### One shared lock, up to 128 workers

This paired run used the fixed-work contention harness with a sleeping start gate. Each
sample completed 1,048,576 increments or 262,144 increments with 128 xorshift rounds.
The lock order alternated between runs. Times are medians after one warm-up and five
measured runs. Every counter and checksum passed. At 128 workers on 12 cores, scheduling
and waking the workers contribute to the elapsed time.

| Workers | Thetos counter (ns/op) | WebKit counter (ns/op) | Thetos arithmetic (ns/op) | WebKit arithmetic (ns/op) |
|---:|---:|---:|---:|---:|
| 1 | 3.5 | 3.4 | 194.2 | 196.6 |
| 8 | 7.5 | 5.4 | 380.6 | 310.1 |
| 32 | 13.7 | 6.9 | 834.1 | 864.6 |
| 64 | 29.2 | 14.1 | 1600.6 | 1947.2 |
| 128 | 125.2 | 81.6 | 2309.9 | 2223.6 |

A second complete run measured the 128-worker counter at 170.7 ns/op for Thetos and
148.4 ns/op for WebKit. The arithmetic medians repeated more closely at 2330.4 and
2234.8 ns/op. The counter throughput at this level of oversubscription was sensitive
to the run.
