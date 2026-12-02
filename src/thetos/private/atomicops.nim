## Atomic storage and operations used by Thetos.

import std/atomics
export atomics

when defined(nimony):
  # Nimony provides atomic operations on ordinary storage.
  type Atomic*[T] = object
    value: T

  proc load*[T: Trivial](
      location: var Atomic[T], order: MemoryOrder
  ): T {.sync, inline.} =
    atomicLoad(location.value, order)

  proc store*[T: Trivial](
      location: var Atomic[T], desired: T, order: MemoryOrder
  ) {.sync, inline.} =
    atomicStore(location.value, desired, order)

  proc exchange*[T: Trivial](
      location: var Atomic[T], desired: T, order: MemoryOrder
  ): T {.sync, inline.} =
    atomicExchange(location.value, desired, order)

  proc compareExchange*[T: Trivial](
      location: var Atomic[T],
      expected: var T,
      desired: T,
      success, failure: MemoryOrder,
  ): bool {.sync, inline.} =
    atomicCompareExchange(location.value, expected, desired, success, failure)

  proc compareExchangeWeak*[T: Trivial](
      location: var Atomic[T],
      expected: var T,
      desired: T,
      success, failure: MemoryOrder,
  ): bool {.sync, inline.} =
    atomicCompareExchangeWeak(location.value, expected, desired, success, failure)

  proc fetchOr*[T: SomeInteger](
      location: var Atomic[T], value: T, order: MemoryOrder
  ): T {.sync, inline.} =
    atomicFetchOr(location.value, value, order)

  proc fetchAdd*[T: SomeInteger](
      location: var Atomic[T], value: T, order: MemoryOrder
  ): T {.sync, inline.} =
    atomicFetchAdd(location.value, value, order)

  proc fetchSub*[T: SomeInteger](
      location: var Atomic[T], value: T, order: MemoryOrder
  ): T {.sync, inline.} =
    atomicFetchSub(location.value, value, order)

  proc fence*(order: MemoryOrder) {.inline.} =
    atomicFence(order)
