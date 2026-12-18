import std/[isolation, unittest]
import thetos/sharedptr

type Tracked = object
  destroyed: ptr int

proc `=destroy`(x: Tracked) =
  if x.destroyed != nil:
    inc x.destroyed[]

type Descriptor = object
  fd: int = -1

var closedZero, closedOwned: int

proc `=destroy`(x: Descriptor) =
  case x.fd
  of 0:
    inc closedZero
  of 7:
    inc closedOwned
  else:
    discard

proc `=wasMoved`(x: var Descriptor) =
  x.fd = -1

when compileOption("threads"):
  proc shareMany(p: SharedPtr[int]) {.thread.} =
    for i in 0 ..< 10000:
      let copy = p
      doAssert copy[] == 42

suite "shared pointer":
  test "construction does not destroy uninitialized payload storage":
    block:
      let p = newSharedPtr(Descriptor(fd: 7))
      check p[].fd == 7
      check closedOwned == 0
    check closedZero == 0
    check closedOwned == 1
    check newSharedPtr(Descriptor)[].fd == -1
    check closedZero == 0

  test "copies share mutable storage and release the last owner":
    var destroyed = 0
    block:
      var a = newSharedPtr(unsafeIsolate(Tracked(destroyed: addr destroyed)))
      var b = a
      check not a.isUniqueRef
      check addr(a[]) == addr(b[])
      a = a
      a = default(SharedPtr[Tracked])
      check b.isUniqueRef
      check destroyed == 0
      var c = move(b)
      check b.isNil
      check not c.isNil
    check destroyed == 1

  test "nil, initialization, overwrite and shared mutation":
    var empty: SharedPtr[int]
    check empty.isNil and empty.isUniqueRef
    when compileOption("boundChecks"):
      expect NilAccessDefect:
        discard empty[]
      expect NilAccessDefect:
        empty[] = 1
    var a = newSharedPtr(int)
    check a[] == 0
    var b = a
    a[] = 42
    check b[] == 42
    b = newSharedPtr(7)
    check a[] == 42
    check b[] == 7

  test "let handles dereference to the same mutable payload":
    let a = newSharedPtr(val = "initial")
    let b = a
    b[] = isolate("shared")
    b[].add('!')
    check a[] == "shared!"
    check $a == "(val: shared!)"

  when compileOption("threads"):
    test "copies can be retained and released on multiple threads":
      let p = newSharedPtr(42)
      block:
        var threads: array[4, Thread[SharedPtr[int]]]
        for t in mitems(threads):
          createThread(t, shareMany, p)
        for t in mitems(threads):
          joinThread(t)
      check p.isUniqueRef
