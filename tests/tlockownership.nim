import std/[os, strutils, unittest]
import thetos/locks/[adaptivelock, spinlock]

template checkOperations(L: typedesc) =
  block:
    var a, b: L
    static:
      doAssert not compiles(`=copy`(a, b))
      doAssert not compiles(`=dup`(a))
      doAssert not compiles(`=sink`(a, b))
      doAssert not compiles(move(a))
      doAssert not compiles(swap(a, b))

const fixture = currentSourcePath().parentDir() / "fixtures" / "movelock.nim"

template checkLastUse(flags: static string) =
  # The compiler inserts the move hook after semantic checking.
  const build = gorgeEx(
    quoteShell(getCurrentCompilerExe()) & " c --compileOnly --hints:off " & flags & " " &
      quoteShell(fixture)
  )
  check build.exitCode != 0
  check "'=wasMoved' is not available" in build.output

suite "Lock storage":
  test "rejects copying, moving, and swapping an adaptive lock":
    checkOperations(AdaptiveLock)
    checkLastUse("")

  test "rejects copying, moving, and swapping a spin lock":
    checkOperations(SpinLock)
    checkLastUse("-d:testSpinLock")
