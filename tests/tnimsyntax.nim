import std/[osproc, os, streams, strutils, unittest]
import thetos/clove/[clove, nimsyntax]
from thetos/clove/bytecode import futuresSupported

# Reuse the compiled test executable as the CLI so each run gets its own streams.
# tnimsyntax.nims builds this test with -d:cloveNimSyntax.
if paramCount() > 0 and paramStr(1) == "--clove-child":
  quit(runClove(commandLineParams()[1 .. ^1], interactive = false))

proc run(args: seq[string]): tuple[code: int, output, errors: string] =
  let child =
    startProcess(getAppFilename(), args = @["--clove-child"] & args, options = {})
  defer:
    child.close()
  child.inputStream.close()
  result.output = child.outputStream.readAll().replace("\r\n", "\n")
  result.errors = child.errorStream.readAll().replace("\r\n", "\n")
  result.code = child.waitForExit()

proc nim(source: string): string =
  var session: NimSession
  $session.eval(dedent(source), "test.nim")

proc rejects(source: string): string =
  ## The error message for source the front end does not accept.
  try:
    discard lowerNim(dedent(source), "bad.nim")
    "accepted"
  except NimSyntaxError as error:
    error.msg

proc lowered(source: string): string =
  toClojure(lowerNim(dedent(source), "test.nim"), width = 1000)

const inventoryOutput = """true false
3 @["restock pear", "missing kiwi"]
(0, 3) (-1, -1)
zero
digit
round
negative
big
111
2
@[10, 7, 4, 1]
inner 6
outer 1
héo
@[10, 20, 30]
"""

suite "Nim syntax on Clove":
  test "objects are records, so assignment copies and mutation rebinds":
    check nim(
      """
      type Point = object
        x, y: float
      var p = Point(x: 1)
      var q = p
      q.x = 5
      (p, q)
      """
    ) == "(#Point{:x 1.0 :y 0.0} #Point{:x 5.0 :y 0.0})"

  test "a proc with a result lowers to rebinding lets":
    check lowered(
      """
      type Point = object
        x, y: float
      proc translate(p: Point, dx, dy: float): Point =
        result = p
        result.x += dx
        result.y += dy
      """
    ) ==
      "(defn translate [p dx dy] (let [result (record (quote Point) :x 0.0 :y 0.0) " &
      "result p result (assoc result :x (+ (get result :x) dx)) " &
      "result (assoc result :y (+ (get result :y) dy))] result))"

  test "var parameters are returned and rebound by the caller":
    check lowered("proc bump(n: var int) = n += 1\nvar x = 1\nbump(x)") ==
      "(defn bump [n] (let [n (+ n 1)] n))\n\n(def x 1)\n\n(def x (bump x))"
    check nim(
      """
      type Shape = object
        points: seq[int]
      proc addPoint(s: var Shape, p: int) = s.points.add p
      proc swap2(a, b: var int) =
        let t = a
        a = b
        b = t
      proc bump(counter: var int, by = 1): int =
        counter += by
        counter * 10
      var shapes = @[Shape(), Shape()]
      addPoint(shapes[1], 7)
      var x = 1
      var y = 2
      swap2(x, y)
      let r = bump(x, by = 5)
      proc local(): (int, int) =
        var a = 3
        let got = bump(a)
        (a, got)
      (shapes, x, y, r, local())
      """
    ) == "([#Shape{:points []} #Shape{:points [7]}] 7 1 70 (4 40))"

  test "early return, break, and continue end their paths":
    check nim(
      """
      proc firstPair(xs: seq[int], target: int): (int, int) =
        for i in 0 ..< xs.len:
          for j in i + 1 ..< xs.len:
            if xs[i] + xs[j] == target:
              return (i, j)
        (-1, -1)
      proc oddTotal(limit: int): int =
        var i = 0
        while true:
          inc i
          if i > limit: break
          if i mod 2 == 0: continue
          result += i
      proc guard(n: int): string =
        if n < 0:
          return "negative"
        var label = "small"
        if n > 10:
          label = "large"
        label & "!"
      (firstPair(@[1, 4, 6, 9], 10), firstPair(@[1], 3), oddTotal(10),
        guard(-1), guard(3), guard(30))
      """
    ) == "((0 3) (-1 -1) 25 \"negative\" \"small!\" \"large!\")"

  test "case matches values, sets of values, and ranges":
    check nim(
      """
      type Color = enum red, green, blue
      proc classify(n: int): string =
        case n
        of 0: "zero"
        of 1..9: "digit"
        of 10, 20: "round"
        else: "other"
      proc warmth(c: Color): string =
        case c
        of red: "warm"
        of green, blue: "cool"
      @[classify(0), classify(5), classify(20), classify(11), warmth(red),
        warmth(Color.blue), $green]
      """
    ) == "[\"zero\" \"digit\" \"round\" \"other\" \"warm\" \"cool\" \"green\"]"

  test "a try inside a loop can continue, break, and update state":
    check nim(
      """
      proc sumSkipping(xs: seq[int]): int =
        var total = 0
        for x in xs:
          try:
            if x < 0: raise newException(ValueError, "neg")
            if x == 0: continue
            if x > 100: break
            total += x
          except ValueError:
            total -= 1
        total
      proc findFirst(xs: seq[string]): int =
        for i, s in xs:
          try:
            return parseInt(s)
          except ValueError:
            discard
        -1
      (sumSkipping(@[1, 0, -5, 2, 200, 7]), findFirst(@["x", "12"]), findFirst(@[]))
      """
    ) == "(2 12 -1)"

  test "exceptions are records matched by type and subtype":
    check nim(
      """
      type
        AppError = object of CatchableError
        ParseError = object of AppError
          line: int
      proc parse(s: string): int =
        if s.len == 0:
          raise (ref ParseError)(msg: "empty", line: 3)
        parseInt(s)
      var log: seq[string]
      for s in ["", "x", "5"]:
        try:
          log.add $parse(s)
        except AppError as e:
          log.add "app " & e.msg & " " & $e.line
        except ValueError:
          log.add getCurrentExceptionMsg()
      try:
        try:
          discard @[1][3]
        except IndexDefect:
          raise
      except Defect as e:
        log.add e.msg
      try:
        discard {"a": 1}.toTable["b"]
      except KeyError as e:
        log.add e.msg
      log
      """
    ) ==
      """["app empty 3" "invalid integer: x" "5" "index 3 not in 0 .. 0" "key not found: \"b\""]"""
    var session: NimSession
    try:
      discard session.eval("raise newException(IOError, \"disk\")", "boom.nim")
      check false
    except ThrownError as error:
      check error.msg == "boom.nim:1:1: IOError: disk"
      check $error.value == "#IOError{:msg \"disk\"}"

  test "collections, strings, and formatting follow Nim":
    check nim(
      """
      import std/[tables, sets, strutils, strformat, sequtils, sugar]
      var counts = initTable[string, int]()
      for word in "a b a".split(" "):
        counts[word] = counts.getOrDefault(word, 0) + 1
      var seen = initHashSet[int]()
      seen.incl 3
      seen.incl 3
      var s = "abc"
      s.add "d"
      var grid = @[@[0, 0], @[0, 0]]
      grid[1][0] = 7
      let name = "Nim"
      @[$counts, $seen.len, $(3 in seen), s[1], s[1..2], s[^1], $grid,
        &"hi {name} {1 + 2}", $(@[1, 2, 3].mapIt(it * it)),
        $(@[1, 2, 3].filter(v => v > 1)), @["x", "y"].join("-"), $toSeq(1..3),
        $high(@[4, 5]), $(7 div 2), $(-7 mod 2), $(7 / 2)]
      """
    ) ==
      "[\"{\\\"a\\\": 2, \\\"b\\\": 1}\" \"1\" \"true\" \"b\" \"bc\" \"d\" " &
      "\"@[@[0, 0], @[7, 0]]\" \"hi Nim 3\" \"@[1, 4, 9]\" \"@[2, 3]\" \"x-y\" " &
      "\"@[1, 2, 3]\" \"1\" \"3\" \"-1\" \"3.5\"]"

  test "objects fill defaults, including case objects and nested types":
    check nim(
      """
      type
        Kind = enum kCircle, kRect
        Inner = object
          tags: seq[string]
          scores: array[2, float]
        Shape = object
          name: string = "unnamed"
          inner: Inner
          case kind: Kind
          of kCircle: radius: float
          of kRect: w, h: float
      (Shape(), Shape(kind: kRect, w: 2))
      """
    ) ==
      "(#Shape{:inner #Inner{:scores [0.0 0.0] :tags []} :kind :kCircle :name \"unnamed\" :radius 0.0} " &
      "#Shape{:h 0.0 :inner #Inner{:scores [0.0 0.0] :tags []} :kind :kRect :name \"unnamed\" :w 2.0})"

  test "closures capture values and reject reassigned variables":
    check nim(
      """
      proc makeAdder(n: int): proc (x: int): int =
        result = proc (x: int): int = x + n
      proc apply(xs: var seq[int], f: proc (x: int): int) =
        for i in 0 ..< xs.len:
          xs[i] = f(xs[i])
      var nums = @[1, 2, 3]
      let k = 10
      apply(nums, proc (x: int): int = x * k)
      (makeAdder(5)(1), nums)
      """
    ) == "(6 [10 20 30])"
    check "copy it into a let" in
      rejects(
        """
      proc f(): int =
        var n = 1
        let g = proc (): int = n
        n = 2
        g()
      """
      )
    check "from a nested proc" in
      rejects(
        """
      proc f() =
        var n = 1
        proc bump() = n += 1
        bump()
      """
      )

  test "a session keeps declarations across submissions":
    var session: NimSession
    discard session.eval("type Counter = object\n  hits: int")
    discard session.eval("proc hit(c: var Counter) = c.hits += 1")
    discard session.eval("var c = Counter()\nhit(c)\nhit(c)")
    check $session.eval("c.hits") == "2"
    check $session.vm.eval("(:hits c)") == "2"

  test "spawn and ^ run work on Clove futures":
    when futuresSupported:
      check nim(
        """
        proc square(n: int): int = n * n
        let a = spawn square(4)
        let b = spawn square(5)
        ^a + ^b
        """
      ) == "41"

  test "unsupported syntax is reported at its source position":
    check rejects("type Node = ref object\n  next: Node") ==
      "bad.nim:1:13: ref and ptr types are not supported; Clove records are values, so declare 'Node' as an object"
    check rejects("proc `+`(a, b: int): int = a") ==
      "bad.nim:1:6: operator procs are not supported; Clove has no overloading"
    check rejects("let x = 1\nx = 2") ==
      "bad.nim:2:1: cannot assign to 'x'; declare it with var"
    check "undeclared variable 'y'" in rejects("y = 2")
    check "labeled break" in rejects("block outer:\n  while true:\n    break outer")
    check "when is not supported" in rejects("when true:\n  discard")
    check "templates are not supported" in rejects("template t() = discard")
    check "must be a statement" in
      rejects("proc f(x: var int): int = x\nvar a = 1\necho f(a)")
    check "return outside a proc" in rejects("return 1")
    check "format specifiers" in rejects("let x = 1\necho &\"{x:>4}\"")
    check rejects("proc f() =\n  let x = (") == "bad.nim:2:12: invalid indentation"

  test "the example program prints what native Nim prints":
    let example =
      currentSourcePath().parentDir() / ".." / "examples" / "clove" / "inventory.nim"
    check run(@[example]) == (0, inventoryOutput, "")

  test "the clove command line can print the lowered Clojure and report errors":
    let emitted = run(@["--nim", "--emit", "-e", "proc twice(x: int): int = x * 2"])
    check emitted == (0, "(defn twice [x] (* x 2))\n", "")
    check run(@["--nim", "-e", "1 + 2"]) == (0, "3\n", "")
    check run(@["-e", "(+ 1 2)"]) == (0, "3\n", "")
    check run(@["--emit", "-e", "(+ 1 2)"]).code == 2
    check "--nim" in run(@["--help"]).output
    let failed = run(@["--nim", "-e", "let x = @[1]\necho x[4]"])
    check failed.code == 1
    check failed.errors == "<expr>:2:7: IndexDefect: index 4 not in 0 .. 0\n"
