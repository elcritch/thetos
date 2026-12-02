when defined(testSpinLock):
  import thetos/locks/spinlock
  type Lock = SpinLock
else:
  import thetos/locks/adaptivelock
  type Lock = AdaptiveLock

proc relocate() =
  var source: Lock
  source.acquire()
  # Last-use analysis would normally move a value into fresh storage here.
  var dest = source
  dest.release()

relocate()
