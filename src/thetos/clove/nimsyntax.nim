## Run Nim syntax on the Clove interpreter.
##
## Nim source is parsed with the Nim compiler's parser and lowered to Clove
## forms by `nimlower`. Objects become records, `seq` becomes a vector,
## `Table` a map, and `HashSet` a set. Values are persistent, so assigning an
## object copies it cheaply and mutation rebinds a variable.
##
## ```nim
## import thetos/clove/nimsyntax
##
## var session: NimSession
## discard session.eval("""
## type Point = object
##   x, y: float
##
## proc moved(p: Point, dx: float): Point =
##   result = p
##   result.x += dx
## """)
## doAssert $session.eval("moved(Point(x: 1.0), 2.0)") == "#Point{:x 3.0 :y 0.0}"
## ```

import ./[evaluator, nimlower, nimprelude, reader]

export evaluator, nimlower, nimprelude

type NimSession* = object
  ## An interpreter session that keeps Nim declarations across submissions.
  vm*: Interpreter
  lowerer: Lowerer
  ready: bool

proc prepare(session: var NimSession) =
  if session.lowerer.isNil:
    session.lowerer = newLowerer()
  if not session.ready:
    session.vm.defineNimPrelude()
    session.ready = true

proc lower*(session: var NimSession, source: string, sourceName = "<nim>"): seq[Form] =
  ## Lower Nim source to Clove forms without running them. Later submissions
  ## see its types and procs. Raise `NimSyntaxError` for unsupported syntax.
  session.prepare()
  session.lowerer.lower(source, sourceName)

proc eval*(session: var NimSession, source: string, sourceName = "<nim>"): Value =
  ## Lower and run Nim source. Return the value of a final expression statement, or nil.
  ## Raise `NimSyntaxError` before running anything, or `EvalError` from a running form.
  for form in session.lower(source, sourceName):
    result = session.vm.eval(form, sourceName)

proc lowerNim*(source: string, sourceName = "<nim>"): seq[Form] =
  ## Lower one Nim module to Clove forms.
  newLowerer().lower(source, sourceName)

proc toClojure*(forms: openArray[Form], width = 80): string =
  ## Print lowered forms as Clojure source, one top-level form per paragraph.
  for i, form in forms:
    if i > 0:
      result.add("\n\n")
    result.add(toSource(form, width))
