# Clove

Clove is a small Clojure interpreter built with Thetos. Vectors and lists
use `TrieVec`, maps use `TrieMap`, sets use `TrieSet`, and names and strings
use `ImmStr`. Updating a nested collection lets a program keep both versions.

## Run the example

From the repository root, run the bundled [sharing.clj](sharing.clj).

```console
$ nim r --hints:off src/thetos/clove/clove.nim examples/clove/sharing.clj
[[1 2] [1 2 3]]
```

```clojure
(defn record-hit [state hit]
  (assoc state :hits (conj (:hits state) hit)))

(let [before {:hits [1 2]}
      after  (record-hit before 3)]
  [(:hits before) (:hits after)])
```

In `record-hit`, the keyword `:hits` looks up the vector in `state`. `conj`
appends the new hit, and `assoc` returns a map containing the longer vector.
The final expression looks up `:hits` in each snapshot.

With no arguments, Clove opens a multiline REPL in a terminal. Definitions
persist across prompts. Press Up and Down to recall earlier input lines in
the current session. Use `-e` to evaluate an expression, or pipe a program
on standard input. Each batch run prints the value of its last form.

```console
$ nim r --hints:off src/thetos/clove/clove.nim -e '(count #{:a :b})'
2
```

## Language

| Forms and functions | Behavior |
| --- | --- |
| `quote` or `'` | Read a form as data, including its nested symbols and lists. |
| `if`, `do` | Select one branch or evaluate a body in order. Only `nil` and `false` are false. |
| `let`, `def` | Bind names sequentially in a lexical scope or define a session global. |
| `fn`, `defn` | Create fixed-arity functions with lexical captures. Named functions can call themselves. |
| `loop`, `recur` | Bind loop variables, then rebind them and repeat with `recur`. A function body is also a `recur` target. `recur` must be in tail position. |
| `try`, `catch`, `throw` | Throw any value and catch it with `(catch :default e ...)`. Runtime errors arrive as `EvalError` records. |
| `future`, `deref` | Evaluate a body on a worker and wait for its cached result. |
| `list`, `vector`, `hash-map`, `hash-set` | Construct collections from evaluated arguments. |
| `record`, `record-type` | Build a map tagged with a type name, such as `(record 'Point :x 1)`, or read the tag. |
| `get`, `get-in`, `contains?`, `count`, `first`, `rest`, `nth` | Look up keys or key paths, count members, and access elements. String indices count Unicode code points. |
| `assoc`, `assoc-in`, `dissoc`, `conj`, `disj` | Return updated collections. `conj` appends to vectors and prepends to lists. |
| `+`, `-`, `*`, `/`, `quot`, `rem` | Calculate with signed 64-bit integers or double-precision floats. `/` returns a float. `quot` and `rem` truncate toward zero. |
| `=`, `<`, `<=`, `>`, `>=`, `not` | Test structural equality, order numbers, or negate a truth value. |
| `str`, `println`, `name` | Build a string, print a line, or get a keyword's name. |

Maps, keywords, sets, and vectors can be called for lookup. Lists and vectors
with equal elements compare equal, including when used as keys. Map and set
literals report duplicate keys or members at their source location. The
`hash-map` constructor keeps the last value for a key, and `hash-set`
keeps the first of any equal members.

A record prints as `#Point{:x 1 :y 2}`. It works with `get`, `assoc`,
`contains?`, `count`, and keyword lookup like a map, and equals only a record
with the same type name and entries. Like a Clojure record, it cannot be
called, and `dissoc` returns a plain map.

```clojure
(defn check [x]
  (if (< x 0) (throw (record 'NegativeError :msg "negative" :value x)) x))

(try (check -3) (catch :default e [(record-type e) (:value e)]))
;; => [NegativeError -3]
```

A `catch` receives the thrown value itself, or a record such as
`#EvalError{:msg "nth index out of bounds: 3"}` for a runtime error. An
uncaught record with a `:msg` string reports that message. A thrown value
keeps its identity when `deref` rethrows it from a future. Nim callbacks can
throw a Clove value with `raise newThrownError(value)`. Clove compiles errors
into the code that would run them, so a `catch` also sees a misplaced `recur`
inside its body. `finally` is not supported.

Clove reads floating-point literals such as `1.5` and `2e-3` as `float64`.
Mixed arithmetic and ordering promote integers to `float64`. Equality
distinguishes integer and floating-point values, so `(= 1 1.0)` returns
`false`. `##Inf`, `##-Inf`, and `##NaN` represent IEEE special values.
Clove treats all NaNs as equal for value equality and collection lookup.
Integer overflow follows Nim's overflow-check and panic settings.
With checks enabled and panics disabled, Clove reports overflow at the
arithmetic call site.

## Use from Nim

Reuse an `Interpreter` to evaluate several submissions in the same session.

```nim
import thetos/clove/clove

var vm: Interpreter
discard vm.eval("(def hits [1 2])")
doAssert $vm.eval("(conj hits 3)") == "[1 2 3]"
doAssert $vm.eval("hits") == "[1 2]"
```

An `EvalError` carries a source name and position. A function body keeps the
source location from its definition when invoked from a later submission.

Use `defineFunction` to expose a Nim `nimcall` proc in a session. The proc
receives the evaluated arguments and returns a `Value`. To pass state,
register a typed environment before the proc argument. Clove owns that
environment and passes it as the first argument on each call. Catchable
exceptions become `EvalError`s at the Clove call site.

```nim
import thetos/clove/clove
import thetos/atom

proc nextNumber(count: AtomRef[int64], args: openArray[Value]): Value {.nimcall.} =
  if args.len != 0:
    raise newException(ValueError, "next-number takes no arguments")
  toClove(count.updateIt(it + 1))

var vm: Interpreter
vm.defineFunction("next-number", newAtomRef(0'i64), nextNumber)
doAssert $vm.eval("[(next-number) (next-number)]") == "[1 2]"
```

Use `defineValue` to bind a typed Nim value in Clove and `fromClove` to
convert a result back to a named Nim type. A callback can use those same
conversions on its arguments and return `toClove(result)`.

```nim
import thetos/clove/clove

var vm: Interpreter
let samples = toTrieVec([1, 2])
vm.defineValue("samples", samples)
let updated = fromClove(vm.eval("(conj samples 3)"), TrieVec[int])
doAssert updated == toTrieVec([1, 2, 3])
doAssert samples.len == 2
```

The conversions support nested `TrieVec`, `TrieMap`, and `TrieSet`
collections with `ImmStr`, Nim strings, booleans, integers, `float64`, or `Value`
elements. Use a `Value` key type to preserve Clove keywords and symbols
in a typed map. Clove lists and vectors both convert to `TrieVec`.
Collections that already store `Value` share their storage, as do
`ImmStr` strings. A kind mismatch or an out-of-range integer raises
`ValueError`.

Clove compiles each form into instructions for a stack VM. Local bindings use
numbered slots, and closures share boxed function bodies and retain their own
captured values. Compiled instructions live in a flat `ImmVec`. Constants,
source positions, and captures use `TrieVec`. The working stacks use contiguous
buffers so builtins can borrow their arguments as an open array.
The VM dispatches opcodes with a Nim `case` statement.

## Nim syntax

`thetos/clove/nimsyntax` runs a subset of Nim on Clove. It parses source with
the Nim compiler's own parser and lowers it to Clove forms. Objects become
records, so assigning one copies it the way Nim objects do, and a change only
rebinds the variable that holds it.

The `clove` command includes it only when built with `-d:cloveNimSyntax`, so
a default build does not compile the Nim parser. With it, a file ending in
`.nim` runs as Nim, and `--nim` selects Nim for `-e CODE` or standard input.
The REPL stays Clojure.

```console
$ nim r --hints:off -d:cloveNimSyntax src/thetos/clove/clove.nim examples/clove/inventory.nim
true false
3 @["restock pear", "missing kiwi"]
...
```

[inventory.nim](inventory.nim) is also a valid Nim program and prints the same
output when compiled natively. Add `--emit` to print the Clojure instead of
running it.

```nim
type Point = object
  x, y: float

proc translate(p: Point, dx, dy: float): Point =
  result = p
  result.x += dx
  result.y += dy
```

lowers to

```clojure
(defn translate [p dx dy]
  (let [result (record (quote Point) :x 0.0 :y 0.0)
        result p
        result (assoc result :x (+ (get result :x) dx))
        result (assoc result :y (+ (get result :y) dy))]
    result))
```

A `NimSession` keeps types and procs between submissions, which a later call
needs to fill in field defaults and rebind `var` arguments. Its `vm` is an
ordinary `Interpreter`.

```nim
import thetos/clove/nimsyntax

var session: NimSession
discard session.eval("""
type Counter = object
  hits: int
proc hit(c: var Counter) = c.hits += 1
var c = Counter()
hit(c)
""")
doAssert $session.eval("c") == "#Counter{:hits 1}"
doAssert $session.vm.eval("(:hits c)") == "1"
```

Importing `nimsyntax`, or building `clove` with `-d:cloveNimSyntax`, requires
the compiler sources on the search path. This repository's `config.nims` adds
`--path:"$nim"`, which points at the Nim installation.

| Nim | Clove |
| --- | --- |
| `object`, `object of` | A record with every declared field. Missing fields get their declared default or Nim's zero value, including the selected branch of a case object. |
| `seq`, `array` | A vector. `s.add x` becomes `s = (nim-add s x)`. |
| `Table`, `HashSet`, `set` | A map or a set. Printing sorts entries, because Clove maps are unordered. |
| tuple, named tuple | A list, which prints as `(1, 2)`, or a record with the type name `tuple`. |
| `enum` member | A keyword such as `:red`. |
| `char`, `string` | A string. A char is a one-character string, and indexes count Unicode code points. |
| `var` and assignment | Rebinding: `p.x = v` becomes `(let [p (assoc p :x v)] ...)`. Module variables use `def`. |
| `var` parameter | The proc returns the new value, or `[result v1 v2 ...]`, and the caller rebinds its arguments. |
| `while`, `for` | `loop` and `recur`, carrying the variables the body assigns. |
| `return`, `break`, `continue` | Each ends its path. Code after a branch that jumps is copied into the branches that do not. |
| `raise`, `try`/`except` | `throw` and `catch`. Exceptions are records such as `#ValueError{:msg "..."}`, matched by type and subtype. |
| `spawn f(x)`, `^fv` | `future` and `deref`. |

The front end also handles `case` with ranges, `block`, nested procs,
lambdas and `=>`, default and named arguments, `fmt` and `&` strings,
`mapIt`/`filterIt`/`anyIt`/`allIt`, `map`/`filter`, and common `strutils`,
`sequtils`, `tables`, and `sets` calls. The runtime helpers they call start
with `nim-`, a name no Nim identifier can spell, and throw Nim exception
records such as `KeyError` and `IndexDefect`.

Rules that differ from Nim:

* Code is dynamically typed. Type annotations supply defaults and turn integer
  literals into floats where a float is declared. Generic parameters are ignored.
* A call with `var` arguments must be a statement or the whole value of an
  assignment, because Clove has to rebind its arguments right after it.
* A closure captures values. Capturing a variable that is reassigned, or
  assigning an outer variable from a nested proc, is an error.
* `ref` and `ptr` types, overloading and operator procs, templates, macros,
  iterators, methods, `when`, `defer`, `finally`, labeled `break`, format
  specifiers, and `mitems`/`mpairs` are rejected with a `NimSyntaxError` at
  their source position.
* Identifiers are case-sensitive, and names that collide with Clove core
  functions, such as `count`, get a `-nim` suffix.

## Futures

```clojure
(let [base {:hits [1 2]}
      left (future (assoc base :hits (conj (:hits base) 3)))
      right (future (assoc base :hits (conj (:hits base) 4)))]
  [base (deref left) (deref right)])
```

`future` returns immediately after submitting its body to a process-wide
pool of two workers. Each body captures the current lexical bindings and
a snapshot of the session globals. Definitions made by the body stay in
that worker's evaluation. A worker awaiting a queued future can run that
job itself, so nested waits can make progress even with both workers busy.

Repeated calls to `deref` return the cached value or report the cached
error at its original source location. The pool drains its jobs on normal
process exit. Enable futures with `--threads:on` and any of `--mm:arc`,
`--mm:orc`, or `--mm:atomicArc`. Future handles use `AtomRef` for their
shared state, and `deref` creates a fresh exception from cached error data.

Use `defineThreadSafeFunction` for Nim callbacks that may run in a future.
Those procs use `nimcall` and Nim's `gcsafe` effect. Synchronize access to
mutable state. Callbacks registered with `defineFunction` run on the calling
thread. Future jobs retain all callback environments in the globals snapshot.
When futures are enabled, use shared versions of any Thetos containers in
those environments. Environments that contain Nim refs or closures require
`--mm:atomicArc`.

## Read source forms

`readForms` returns the top-level forms in source order. `iterForms` yields each
form as the reader finishes it. Both work independently of the evaluator.

```nim
import thetos/clove/reader

let forms = readForms("""
  (let [before {:hits [1 2]}
        after (assoc before :hits (conj (:hits before) 3))]
    [(:hits before) (:hits after)])
  """, "sharing.clj")

let bindings = forms[0].elements[1].elements
let firstHit = bindings[1].entries[0].value.elements[0]
doAssert firstHit.integer == 1
```

Save either Nim snippet in the repository root and run it with
`nim r --path:src your_file.nim`. Run the evaluator tests with
`nim r tests/tcloveeval.nim` or the whole suite with `nim test`.

The demo reads `nil`, booleans, signed decimal `int64` values, strings, symbols,
keywords, lists, vectors, maps, and sets. It skips ASCII whitespace, commas, and
semicolon comments. A quote such as `'x` expands to `(quote x)`. Strings
support escaped double quotes and backslashes, `\b`, `\f`, `\n`, `\r`,
`\t`, and `\uXXXX` Unicode escapes.

Lists, vectors, and sets store their member forms in `elements`. Maps store
their key/value forms in `entries`. Map pairs and set members retain source
order and repeated forms so that evaluation can determine their meaning.
Keyword text omits its leading colon.

Form spans record zero-based byte offsets and one-based lines and byte columns.
Each span ends immediately after the form. Invalid input raises a
`ReaderError` with the source name and the position of the error.
