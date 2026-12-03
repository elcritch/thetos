## Runtime helpers that give Nim operations their meaning on Clove values.
##
## The Nim front end lowers calls such as `s.add(x)`, `$x`, or `t[k]` to these
## functions. Each name starts with `nim-`, which no Nim identifier can spell.
## Errors are thrown as records named after the Nim exception, such as
## `#KeyError{:msg "key not found: 3"}`, so a lowered `except KeyError` sees them.

import std/[algorithm, strutils, unicode]
import ./evaluator

type NimCallback =
  proc(args: openArray[Value]): Value {.nimcall, gcsafe, raises: [CatchableError].}

proc keyword(name: string): Value =
  Value(kind: ValueKind.Keyword, text: name.toImmStr())

proc stringValue(text: string): Value =
  Value(kind: ValueKind.String, text: text.toImmStr())

proc vector(items: sink TrieVec[Value]): Value =
  Value(kind: ValueKind.Vector, elements: items)

proc nimError*(typeName, message: string): ref ThrownError =
  ## A thrown record that a lowered `except typeName` clause catches.
  var value = Value(kind: ValueKind.Record, recordType: typeName.toImmStr())
  value.entries[keyword("msg")] = stringValue(message)
  newThrownError(value)

proc arity(name: string, args: openArray[Value], minimum, maximum: int) =
  if args.len < minimum or args.len > maximum:
    let expected =
      if minimum == maximum:
        $minimum
      elif maximum == high(int):
        "at least " & $minimum
      else:
        $minimum & " to " & $maximum
    raise nimError(
      "ValueError", name & " expects " & expected & " argument(s), got " & $args.len
    )

proc wrongKind(name: string, value: Value) {.noreturn.} =
  raise nimError("ValueError", name & " does not support a " & $value.kind)

proc integer(name: string, value: Value): int64 =
  if value.kind != ValueKind.Integer:
    raise nimError("ValueError", name & " expects an integer, got " & $value.kind)
  value.integer

proc text(name: string, value: Value): string =
  if value.kind != ValueKind.String:
    raise nimError("ValueError", name & " expects a string, got " & $value.kind)
  $value.text

proc nimRepr*(value: Value, nested = false): string =
  ## Format a value the way Nim's `$` would: `@[1, 2]`, `{"a": 1}`, `(x: 1.0)`.
  ## Maps, sets, and record fields are sorted because Clove does not keep their order.
  case value.kind
  of ValueKind.String:
    if nested:
      quoteString(value.text)
    else:
      $value.text
  of ValueKind.Keyword, ValueKind.Symbol:
    $value.text
  of ValueKind.List, ValueKind.Vector:
    # The front end lowers tuples to lists and seqs to vectors.
    var parts: seq[string]
    for item in value.elements:
      parts.add(nimRepr(item, true))
    if value.kind == ValueKind.List:
      "(" & parts.join(", ") & ")"
    else:
      "@[" & parts.join(", ") & "]"
  of ValueKind.Set:
    var parts: seq[string]
    for item in value.members:
      parts.add(nimRepr(item, true))
    parts.sort()
    "{" & parts.join(", ") & "}"
  of ValueKind.Map, ValueKind.Record:
    var parts: seq[string]
    for key, item in value.entries:
      let label =
        if value.kind == ValueKind.Record and key.kind == ValueKind.Keyword:
          $key.text
        else:
          nimRepr(key, true)
      parts.add(label & ": " & nimRepr(item, true))
    parts.sort()
    if value.kind == ValueKind.Record:
      "(" & parts.join(", ") & ")"
    else:
      "{" & parts.join(", ") & "}"
  else:
    $value

proc runes(value: Value): seq[string] =
  for rune in value.text.runes:
    result.add(rune.toUTF8)

proc sequence(name: string, value: Value): TrieVec[Value] =
  ## The members of a seq, set, or string as a vector, for `items` iteration.
  case value.kind
  of ValueKind.Nil:
    discard
  of ValueKind.Vector, ValueKind.List:
    result = value.elements
  of ValueKind.Set:
    for item in value.members:
      result.add(item)
  of ValueKind.String:
    for rune in runes(value):
      result.add(stringValue(rune))
  of ValueKind.Map, ValueKind.Record:
    raise nimError("ValueError", "iterate a table with keys, values, or pairs")
  else:
    wrongKind(name, value)

proc checkIndex(index: int64, length: int) =
  if index < 0 or index >= length:
    raise nimError("IndexDefect", "index " & $index & " not in 0 .. " & $(length - 1))

proc numberOrder(name: string, a, b: Value): int =
  if a.kind == ValueKind.Integer and b.kind == ValueKind.Integer:
    return cmp(a.integer, b.integer)
  if a.kind in {ValueKind.Integer, ValueKind.Float} and
      b.kind in {ValueKind.Integer, ValueKind.Float}:
    return cmp(fromClove(a, float64), fromClove(b, float64))
  if a.kind == ValueKind.String and b.kind == ValueKind.String:
    return cmp($a.text, $b.text)
  raise nimError("ValueError", name & " cannot order " & $a.kind & " and " & $b.kind)

proc nimStr(args: openArray[Value]): Value =
  arity("$", args, 1, 1)
  stringValue(nimRepr(args[0]))

proc nimEcho(args: openArray[Value]): Value =
  var line: string
  for arg in args:
    line.add(nimRepr(arg))
  echo line

proc nimAdd(args: openArray[Value]): Value =
  arity("add", args, 2, 2)
  case args[0].kind
  of ValueKind.String:
    stringValue($args[0].text & text("add", args[1]))
  of ValueKind.Vector, ValueKind.List, ValueKind.Nil:
    var items = sequence("add", args[0])
    items.add(args[1])
    vector(items)
  else:
    wrongKind("add", args[0])

proc nimConcat(args: openArray[Value]): Value =
  arity("&", args, 2, 2)
  case args[0].kind
  of ValueKind.String:
    stringValue($args[0].text & text("&", args[1]))
  of ValueKind.Vector, ValueKind.List:
    var items = args[0].elements
    if args[1].kind in {ValueKind.Vector, ValueKind.List}:
      for item in args[1].elements:
        items.add(item)
    else:
      items.add(args[1])
    vector(items)
  else:
    wrongKind("&", args[0])

proc nimContains(args: openArray[Value]): Value =
  arity("contains", args, 2, 2)
  let found =
    case args[0].kind
    of ValueKind.Nil:
      false
    of ValueKind.Vector, ValueKind.List:
      var seen = false
      for item in args[0].elements:
        if item == args[1]:
          seen = true
          break
      seen
    of ValueKind.Set:
      args[1] in args[0].members
    of ValueKind.Map, ValueKind.Record:
      args[1] in args[0].entries
    of ValueKind.String:
      text("contains", args[1]) in $args[0].text
    else:
      wrongKind("contains", args[0])
  toClove(found)

proc nimIndex(args: openArray[Value]): Value =
  arity("[]", args, 2, 2)
  let collection = args[0]
  case collection.kind
  of ValueKind.Vector, ValueKind.List:
    let index = integer("[]", args[1])
    checkIndex(index, collection.elements.len)
    collection.elements[int(index)]
  of ValueKind.Map, ValueKind.Record:
    if args[1] notin collection.entries:
      raise nimError("KeyError", "key not found: " & nimRepr(args[1], true))
    collection.entries.getOrDefault(args[1], Value())
  of ValueKind.String:
    let index = integer("[]", args[1])
    let chars = runes(collection)
    checkIndex(index, chars.len)
    stringValue(chars[int(index)])
  else:
    wrongKind("[]", collection)

proc nimSlice(args: openArray[Value]): Value =
  ## `coll[a ..< b]`, with `b` exclusive.
  arity("[]", args, 3, 3)
  let start = integer("[]", args[1])
  let stop = integer("[]", args[2])
  let length =
    case args[0].kind
    of ValueKind.Vector, ValueKind.List:
      args[0].elements.len
    of ValueKind.String:
      args[0].text.runeLen
    else:
      wrongKind("[]", args[0])
  if start < 0 or stop > length or start > stop:
    raise nimError(
      "IndexDefect", "slice " & $start & " ..< " & $stop & " out of 0 ..< " & $length
    )
  if args[0].kind == ValueKind.String:
    let chars = runes(args[0])
    stringValue(chars[int(start) ..< int(stop)].join())
  else:
    var items: TrieVec[Value]
    for i in int(start) ..< int(stop):
      items.add(args[0].elements[i])
    vector(items)

proc nimItems(args: openArray[Value]): Value =
  arity("items", args, 1, 1)
  vector(sequence("items", args[0]))

proc pair(a, b: Value): Value =
  vector(toTrieVec([a, b]))

proc nimPairs(args: openArray[Value]): Value =
  arity("pairs", args, 1, 1)
  var items: TrieVec[Value]
  case args[0].kind
  of ValueKind.Map, ValueKind.Record:
    for key, item in args[0].entries:
      items.add(pair(key, item))
  else:
    for i, item in sequence("pairs", args[0]):
      items.add(pair(toClove(i), item))
  vector(items)

proc nimKeys(args: openArray[Value]): Value =
  arity("keys", args, 1, 1)
  if args[0].kind notin {ValueKind.Map, ValueKind.Record}:
    wrongKind("keys", args[0])
  var items: TrieVec[Value]
  for key, _ in args[0].entries:
    items.add(key)
  vector(items)

proc nimValues(args: openArray[Value]): Value =
  arity("values", args, 1, 1)
  if args[0].kind notin {ValueKind.Map, ValueKind.Record}:
    wrongKind("values", args[0])
  var items: TrieVec[Value]
  for _, item in args[0].entries:
    items.add(item)
  vector(items)

proc nimToInt(args: openArray[Value]): Value =
  arity("int", args, 1, 1)
  let value = args[0]
  case value.kind
  of ValueKind.Integer:
    value
  of ValueKind.Float:
    let number = value.floating
    if number != number or number >= 9.223372036854775807e18 or
        number < -9.223372036854775808e18:
      raise nimError("RangeDefect", "float " & $number & " is out of range for int")
    toClove(int64(number))
  of ValueKind.Bool:
    toClove(ord(value.boolean))
  of ValueKind.String:
    let chars = runes(value)
    if chars.len != 1:
      raise nimError("ValueError", "int expects a char, got a string")
    toClove(int(chars[0].runeAt(0)))
  else:
    wrongKind("int", value)

proc nimToFloat(args: openArray[Value]): Value =
  arity("float", args, 1, 1)
  if args[0].kind notin {ValueKind.Integer, ValueKind.Float}:
    wrongKind("float", args[0])
  toClove(fromClove(args[0], float64))

proc nimChr(args: openArray[Value]): Value =
  arity("chr", args, 1, 1)
  let code = integer("chr", args[0])
  if code < 0 or code > 0x10FFFF:
    raise nimError("RangeDefect", "chr " & $code & " is not a code point")
  stringValue(Rune(code).toUTF8)

proc nimToTable(args: openArray[Value]): Value =
  arity("toTable", args, 1, 1)
  case args[0].kind
  of ValueKind.Map:
    result = args[0]
  of ValueKind.Vector, ValueKind.List:
    result = Value(kind: ValueKind.Map)
    for item in args[0].elements:
      if item.kind notin {ValueKind.Vector, ValueKind.List} or item.elements.len != 2:
        raise nimError("ValueError", "toTable expects (key, value) pairs")
      result.entries[item.elements[0]] = item.elements[1]
  else:
    wrongKind("toTable", args[0])

proc nimToSet(args: openArray[Value]): Value =
  arity("toHashSet", args, 1, 1)
  result = Value(kind: ValueKind.Set)
  for item in sequence("toHashSet", args[0]):
    result.members.incl(item)

proc nimFill(args: openArray[Value]): Value =
  ## `newSeq[T](n)`: a vector of `n` copies of a default value.
  arity("newSeq", args, 2, 2)
  let count = integer("newSeq", args[0])
  if count < 0:
    raise nimError("RangeDefect", "newSeq length " & $count & " is negative")
  var items: TrieVec[Value]
  for _ in 0 ..< count:
    items.add(args[1])
  vector(items)

proc nimRange(args: openArray[Value]): Value =
  ## `toSeq(a ..< b)`.
  arity("toSeq", args, 2, 2)
  var items: TrieVec[Value]
  for i in integer("toSeq", args[0]) ..< integer("toSeq", args[1]):
    items.add(toClove(i))
  vector(items)

proc nimDel(args: openArray[Value]): Value =
  ## Remove a table key, or remove a seq item by moving the last item into its place.
  arity("del", args, 2, 2)
  case args[0].kind
  of ValueKind.Map:
    result = args[0]
    result.entries.del(args[1])
  of ValueKind.Vector, ValueKind.List:
    let items = args[0].elements
    let index = integer("del", args[1])
    checkIndex(index, items.len)
    var kept: TrieVec[Value]
    for i in 0 ..< items.high:
      kept.add(
        if i == index:
          items[items.high]
        else:
          items[i]
      )
    result = vector(kept)
  of ValueKind.Set:
    result = args[0]
    result.members.excl(args[1])
  else:
    wrongKind("del", args[0])

proc nimDelete(args: openArray[Value]): Value =
  ## Remove a seq item or string char, keeping the order of the rest.
  arity("delete", args, 2, 2)
  let index = integer("delete", args[1])
  case args[0].kind
  of ValueKind.Vector, ValueKind.List:
    let items = args[0].elements
    checkIndex(index, items.len)
    var kept: TrieVec[Value]
    for i, item in items:
      if i != index:
        kept.add(item)
    vector(kept)
  of ValueKind.String:
    var chars = runes(args[0])
    checkIndex(index, chars.len)
    chars.delete(int(index))
    stringValue(chars.join())
  else:
    wrongKind("delete", args[0])

proc nimInsert(args: openArray[Value]): Value =
  arity("insert", args, 2, 3)
  let index =
    if args.len == 3:
      integer("insert", args[2])
    else:
      0
  case args[0].kind
  of ValueKind.Vector, ValueKind.List:
    let items = args[0].elements
    if index < 0 or index > items.len:
      raise nimError("IndexDefect", "insert index " & $index & " out of range")
    var updated: TrieVec[Value]
    for i in 0 .. items.len:
      if i == index:
        updated.add(args[1])
      if i < items.len:
        updated.add(items[i])
    vector(updated)
  of ValueKind.String:
    var chars = runes(args[0])
    if index < 0 or index > chars.len:
      raise nimError("IndexDefect", "insert index " & $index & " out of range")
    chars.insert(text("insert", args[1]), int(index))
    stringValue(chars.join())
  else:
    wrongKind("insert", args[0])

proc extreme(name: string, args: openArray[Value], sign: int): Value =
  if args.len == 0:
    raise nimError("ValueError", name & " expects arguments")
  var items: TrieVec[Value]
  if args.len == 1 and args[0].kind in {ValueKind.Vector, ValueKind.List}:
    items = args[0].elements
  else:
    items = toTrieVec(args)
  if items.len == 0:
    raise nimError("ValueError", name & " of an empty seq")
  result = items[0]
  for item in items:
    if numberOrder(name, item, result) * sign > 0:
      result = item

proc nimMin(args: openArray[Value]): Value =
  extreme("min", args, -1)

proc nimMax(args: openArray[Value]): Value =
  extreme("max", args, 1)

proc nimAbs(args: openArray[Value]): Value =
  arity("abs", args, 1, 1)
  case args[0].kind
  of ValueKind.Integer:
    if args[0].integer == low(int64):
      raise nimError("OverflowDefect", "abs overflow")
    toClove(abs(args[0].integer))
  of ValueKind.Float:
    toClove(abs(args[0].floating))
  else:
    wrongKind("abs", args[0])

proc nimSum(args: openArray[Value]): Value =
  arity("sum", args, 1, 1)
  var total = 0'i64
  var floating = 0.0
  var useFloat = false
  for item in sequence("sum", args[0]):
    case item.kind
    of ValueKind.Integer:
      try:
        total += item.integer
      except OverflowDefect:
        raise nimError("OverflowDefect", "sum overflow")
    of ValueKind.Float:
      useFloat = true
      floating += item.floating
    else:
      wrongKind("sum", item)
  if useFloat:
    toClove(floating + float64(total))
  else:
    toClove(total)

proc nimReversed(args: openArray[Value]): Value =
  arity("reversed", args, 1, 1)
  if args[0].kind == ValueKind.String:
    return stringValue(runes(args[0]).reversed().join())
  let items = sequence("reversed", args[0])
  var updated: TrieVec[Value]
  for i in countdown(items.high, 0):
    updated.add(items[i])
  vector(updated)

proc nimSorted(args: openArray[Value]): Value =
  arity("sorted", args, 1, 1)
  var items: seq[Value]
  for item in sequence("sorted", args[0]):
    items.add(item)
  # Check every pair's kinds before sorting so the comparator cannot raise.
  for i in 1 ..< items.len:
    discard numberOrder("sorted", items[0], items[i])
  items.sort(
    proc(a, b: Value): int =
      try:
        numberOrder("sorted", a, b)
      except CatchableError:
        0
  )
  vector(toTrieVec(items))

proc nimSplit(args: openArray[Value]): Value =
  arity("split", args, 1, 2)
  let source = text("split", args[0])
  let parts =
    if args.len == 1:
      strutils.splitWhitespace(source)
    else:
      source.split(text("split", args[1]))
  var items: TrieVec[Value]
  for part in parts:
    items.add(stringValue(part))
  vector(items)

proc nimJoin(args: openArray[Value]): Value =
  arity("join", args, 1, 2)
  let separator =
    if args.len == 2:
      text("join", args[1])
    else:
      ""
  var parts: seq[string]
  for item in sequence("join", args[0]):
    parts.add(nimRepr(item))
  stringValue(parts.join(separator))

proc nimStrip(args: openArray[Value]): Value =
  arity("strip", args, 1, 1)
  stringValue(text("strip", args[0]).strip())

proc nimStartsWith(args: openArray[Value]): Value =
  arity("startsWith", args, 2, 2)
  toClove(text("startsWith", args[0]).startsWith(text("startsWith", args[1])))

proc nimEndsWith(args: openArray[Value]): Value =
  arity("endsWith", args, 2, 2)
  toClove(text("endsWith", args[0]).endsWith(text("endsWith", args[1])))

proc nimReplace(args: openArray[Value]): Value =
  arity("replace", args, 3, 3)
  stringValue(
    text("replace", args[0]).replace(text("replace", args[1]), text("replace", args[2]))
  )

proc nimParseInt(args: openArray[Value]): Value =
  arity("parseInt", args, 1, 1)
  let source = text("parseInt", args[0])
  try:
    toClove(parseBiggestInt(source))
  except ValueError:
    raise nimError("ValueError", "invalid integer: " & source)

proc nimParseFloat(args: openArray[Value]): Value =
  arity("parseFloat", args, 1, 1)
  let source = text("parseFloat", args[0])
  try:
    toClove(parseFloat(source))
  except ValueError:
    raise nimError("ValueError", "invalid float: " & source)

proc nimToUpper(args: openArray[Value]): Value =
  arity("toUpperAscii", args, 1, 1)
  stringValue(text("toUpperAscii", args[0]).toUpperAscii())

proc nimToLower(args: openArray[Value]): Value =
  arity("toLowerAscii", args, 1, 1)
  stringValue(text("toLowerAscii", args[0]).toLowerAscii())

proc nimRepeat(args: openArray[Value]): Value =
  ## `strutils.repeat` for strings, `sequtils.repeat` for anything else.
  arity("repeat", args, 2, 2)
  let count = integer("repeat", args[1])
  if count < 0:
    raise nimError("RangeDefect", "repeat count " & $count & " is negative")
  if args[0].kind == ValueKind.String:
    return stringValue(($args[0].text).repeat(int(count)))
  nimFill([args[1], args[0]])

proc nimFind(args: openArray[Value]): Value =
  ## The char index of the first match in a string, or -1.
  arity("find", args, 2, 2)
  if args[0].kind in {ValueKind.Vector, ValueKind.List}:
    for i, item in args[0].elements:
      if item == args[1]:
        return toClove(i)
    return toClove(-1)
  let source = text("find", args[0])
  let at = source.find(text("find", args[1]))
  toClove(
    if at < 0:
      -1
    else:
      source[0 ..< at].runeLen
  )

proc nimHigh(args: openArray[Value]): Value =
  arity("high", args, 1, 1)
  toClove(sequence("high", args[0]).len - 1)

template wrap(impl: untyped): NimCallback =
  # Recursive container procs infer a bare `Exception` effect. The helpers only
  # raise catchable errors, so state that for the worker-safe callback type.
  proc(args: openArray[Value]): Value {.nimcall, gcsafe, raises: [CatchableError].} =
    {.cast(gcsafe).}:
      {.cast(raises: [CatchableError]).}:
        result = impl(args)

const callbacks: array[42, (string, NimCallback)] = [
  ("nim-str", wrap(nimStr)),
  ("nim-echo", wrap(nimEcho)),
  ("nim-add", wrap(nimAdd)),
  ("nim-concat", wrap(nimConcat)),
  ("nim-contains", wrap(nimContains)),
  ("nim-index", wrap(nimIndex)),
  ("nim-slice", wrap(nimSlice)),
  ("nim-items", wrap(nimItems)),
  ("nim-pairs", wrap(nimPairs)),
  ("nim-keys", wrap(nimKeys)),
  ("nim-values", wrap(nimValues)),
  ("nim-to-int", wrap(nimToInt)),
  ("nim-to-float", wrap(nimToFloat)),
  ("nim-chr", wrap(nimChr)),
  ("nim-to-table", wrap(nimToTable)),
  ("nim-to-set", wrap(nimToSet)),
  ("nim-fill", wrap(nimFill)),
  ("nim-range", wrap(nimRange)),
  ("nim-del", wrap(nimDel)),
  ("nim-delete", wrap(nimDelete)),
  ("nim-insert", wrap(nimInsert)),
  ("nim-min", wrap(nimMin)),
  ("nim-max", wrap(nimMax)),
  ("nim-abs", wrap(nimAbs)),
  ("nim-sum", wrap(nimSum)),
  ("nim-reversed", wrap(nimReversed)),
  ("nim-sorted", wrap(nimSorted)),
  ("nim-split", wrap(nimSplit)),
  ("nim-join", wrap(nimJoin)),
  ("nim-strip", wrap(nimStrip)),
  ("nim-starts-with", wrap(nimStartsWith)),
  ("nim-ends-with", wrap(nimEndsWith)),
  ("nim-replace", wrap(nimReplace)),
  ("nim-parse-int", wrap(nimParseInt)),
  ("nim-parse-float", wrap(nimParseFloat)),
  ("nim-to-upper", wrap(nimToUpper)),
  ("nim-to-lower", wrap(nimToLower)),
  ("nim-repeat", wrap(nimRepeat)),
  ("nim-find", wrap(nimFind)),
  ("nim-ord", wrap(nimToInt)),
  ("nim-high", wrap(nimHigh)),
  ("nim-to-seq", wrap(nimItems)),
]

const preludeSource = """
(defn nim-map [coll f]
  (let [items (nim-items coll) n (count items)]
    (loop [i 0 out []]
      (if (< i n) (recur (+ i 1) (conj out (f (nth items i)))) out))))
(defn nim-filter [coll f]
  (let [items (nim-items coll) n (count items)]
    (loop [i 0 out []]
      (if (< i n)
        (let [item (nth items i)]
          (recur (+ i 1) (if (f item) (conj out item) out)))
        out))))
(defn nim-any [coll f]
  (let [items (nim-items coll) n (count items)]
    (loop [i 0]
      (if (< i n) (if (f (nth items i)) true (recur (+ i 1))) false))))
(defn nim-all [coll f]
  (let [items (nim-items coll) n (count items)]
    (loop [i 0]
      (if (< i n) (if (f (nth items i)) (recur (+ i 1)) false) true))))
"""

proc defineNimPrelude*(vm: var Interpreter) =
  ## Bind the `nim-` helpers that lowered Nim code calls. Futures can call them too.
  for (name, callback) in callbacks:
    vm.defineThreadSafeFunction(name, callback)
  discard vm.eval(preludeSource, "<nim prelude>")
