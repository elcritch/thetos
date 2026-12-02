{.feature: "untyped", feature: "lenientnils".}
import std/[hashes, options]
import ./core
include ./compat2
type RcCount = DefaultRc
const privateBoxModule = true
include ./boximpl

proc nonEmptyBoxValue*[T](b: Box[T]): lent T {.inline.} =
  boxValueImpl(b)

proc writableBox*[T](b: var Box[T]): var T {.inline.} =
  writableBoxImpl(b)
