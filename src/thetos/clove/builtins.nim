## Core functions available in a Clove evaluation.

import std/[options, sequtils, unicode]
import ./[conversions, values]

const builtinNames* = [
  "+", "-", "*", "/", "quot", "=", "<", "<=", ">", ">=", "not", "list", "vector",
  "hash-map", "hash-set", "get", "contains?", "assoc", "dissoc", "disj", "conj",
  "count", "first", "rest", "nth", "str", "println", "rem", "name", "get-in",
  "assoc-in", "record", "record-type",
]

type BuiltinName = string | cstring

proc checkArity(name: BuiltinName, count, minimum, maximum: int) =
  if count < minimum or count > maximum:
    let expected =
      if minimum == maximum:
        $minimum
      elif maximum == high(int):
        "at least " & $minimum
      else:
        $minimum & " to " & $maximum
    raise newException(
      ValueError, $name & " expected " & expected & " argument(s), got " & $count
    )

proc asInteger(value: Value, name: BuiltinName): int64 =
  if value.kind != ValueKind.Integer:
    raise newException(ValueError, $name & " expected an integer, got " & $value.kind)
  value.integer

proc overflow(name: BuiltinName) {.noreturn.} =
  raise newException(ValueError, $name & " integer overflow")

proc arithmetic[T: int64 | float64](op: static[string], args: openArray[Value]): T =
  template number(arg: Value): T =
    when T is float64:
      fromClove(arg, float64)
    else:
      arg.asInteger(op)

  when op == "-":
    result = number(args[0])
    if args.len == 1:
      return -result
    for i in 1 ..< args.len:
      result -= number(args[i])
  else:
    when op == "*":
      result = T(1)
    for arg in args:
      when op == "+":
        result += number(arg)
      else:
        result *= number(arg)

proc compare(name: BuiltinName, args: openArray[Value]): bool =
  checkArity(name, args.len, 1, high(int))
  if name == "=":
    for i in 1 ..< args.len:
      if args[i - 1] != args[i]:
        return false
  else:
    template ordered(a, b: untyped): bool =
      case name
      of "<":
        a < b
      of "<=":
        a <= b
      of ">":
        a > b
      else:
        a >= b

    var previous = args[0]
    if previous.kind notin {ValueKind.Integer, ValueKind.Float}:
      discard fromClove(previous, float64)
    for i in 1 ..< args.len:
      let current = args[i]
      let inOrder =
        if previous.kind == ValueKind.Float or current.kind == ValueKind.Float:
          ordered(fromClove(previous, float64), fromClove(current, float64))
        else:
          ordered(previous.asInteger(name), current.asInteger(name))
      if not inOrder:
        return false
      previous = current
  true

proc count(value: Value): int =
  case value.kind
  of ValueKind.Nil:
    0
  of ValueKind.String:
    value.text.runeLen
  of ValueKind.List, ValueKind.Vector:
    value.elements.len
  of ValueKind.Map, ValueKind.Record:
    value.entries.len
  of ValueKind.Set:
    value.members.len
  else:
    raise newException(ValueError, "count expected a collection or string")

iterator sequence(value: Value): Value =
  case value.kind
  of ValueKind.Nil:
    discard
  of ValueKind.List, ValueKind.Vector:
    for item in value.elements:
      yield item
  of ValueKind.Map, ValueKind.Record:
    for key, item in value.entries:
      yield Value(kind: ValueKind.Vector, elements: toTrieVec([key, item]))
  of ValueKind.Set:
    for item in value.members:
      yield item
  of ValueKind.String:
    for rune in value.text.runes:
      yield Value(kind: ValueKind.String, text: rune.toUTF8.toImmStr)
  else:
    raise
      newException(ValueError, "expected a collection or string, got " & $value.kind)

proc indexed(collection: Value, index: int64): Option[Value] =
  if index < 0:
    return
  case collection.kind
  of ValueKind.List, ValueKind.Vector:
    if index < collection.elements.len:
      return some(collection.elements[int(index)])
  of ValueKind.String:
    var position = 0
    for rune in collection.text.runes:
      if position == index:
        return some(Value(kind: ValueKind.String, text: rune.toUTF8.toImmStr))
      inc position
  else:
    discard

proc lookup*(collection, key, fallback: Value): Value =
  ## Look up a key, a set member, or a zero-based vector or string index.
  case collection.kind
  of ValueKind.Map, ValueKind.Record:
    return collection.entries.getOrDefault(key, fallback)
  of ValueKind.Set:
    if key in collection.members:
      # Equal nested sequences can have different concrete representations.
      if key.kind in {
        ValueKind.List, ValueKind.Vector, ValueKind.Map, ValueKind.Record, ValueKind.Set
      }:
        for member in collection.members:
          if member == key:
            return member
      return key
  of ValueKind.Vector, ValueKind.String:
    if key.kind == ValueKind.Integer:
      return indexed(collection, key.integer).get(fallback)
  else:
    discard
  fallback

proc hasKey(collection, key: Value): bool =
  case collection.kind
  of ValueKind.Map, ValueKind.Record:
    key in collection.entries
  of ValueKind.Set:
    key in collection.members
  of ValueKind.Vector, ValueKind.String:
    key.kind == ValueKind.Integer and key.integer >= 0 and
      key.integer < count(collection)
  of ValueKind.Nil:
    false
  else:
    raise newException(
      ValueError, "contains? expected a map, record, set, vector, or string"
    )

proc associate(collection: Value, pairs: openArray[Value], name: BuiltinName): Value =
  if pairs.len mod 2 != 0:
    raise newException(ValueError, $name & " expected key/value pairs")
  # A sink caller takes ownership on success. Keep partial edits local until then.
  var updated =
    if collection.kind == ValueKind.Nil:
      Value(kind: ValueKind.Map)
    else:
      collection
  case updated.kind
  of ValueKind.Map, ValueKind.Record:
    for i in countup(0, pairs.high, 2):
      updated.entries[pairs[i]] = pairs[i + 1]
  of ValueKind.Vector:
    for i in countup(0, pairs.high, 2):
      let index = pairs[i].asInteger(name)
      if index < 0 or index > updated.elements.len:
        raise newException(ValueError, $name & " index out of bounds: " & $index)
      if index == updated.elements.len:
        updated.elements.add(pairs[i + 1])
      else:
        updated.elements[int(index)] = pairs[i + 1]
  else:
    raise newException(ValueError, $name & " expected a map, record, or vector")
  move(updated)

proc addMapEntry(entries: var TrieMap[Value, Value], entry: Value) =
  if entry.kind != ValueKind.Vector or entry.elements.len != 2:
    raise newException(ValueError, "conj expected a two-element map entry vector")
  entries[entry.elements[0]] = entry.elements[1]

proc includeMembers(members: var TrieSet[Value], additions: openArray[Value]) =
  # Equal lists and vectors can be distinguished when the stored member is retrieved.
  for item in additions:
    if item notin members:
      members.incl(item)

proc conj(args: openArray[Value]): Value =
  if args.len == 0:
    return Value(kind: ValueKind.Vector)
  if args.len == 1:
    return args[0]
  var updated: Value
  case args[0].kind
  of ValueKind.Nil, ValueKind.List:
    updated = Value(kind: ValueKind.List)
    for i in countdown(args.high, 1):
      updated.elements.add(args[i])
    if args[0].kind == ValueKind.List:
      for item in args[0].elements:
        updated.elements.add(item)
  of ValueKind.Vector:
    updated = args[0]
    updated.elements.add(args.toOpenArray(1, args.high))
  of ValueKind.Set:
    updated = args[0]
    updated.members.includeMembers(args.toOpenArray(1, args.high))
  of ValueKind.Map, ValueKind.Record:
    updated = args[0]
    for i in 1 ..< args.len:
      let item = args[i]
      if item.kind == ValueKind.Vector:
        updated.entries.addMapEntry(item)
      elif item.kind in {ValueKind.Map, ValueKind.Record}:
        updated.entries = updated.entries.merge(item.entries)
      else:
        for entry in sequence(item):
          updated.entries.addMapEntry(entry)
  else:
    raise newException(ValueError, "conj expected a collection")
  move(updated)

proc keyPath(path: Value, name: BuiltinName): lent TrieVec[Value] =
  if path.kind notin {ValueKind.List, ValueKind.Vector}:
    raise newException(ValueError, $name & " expected a vector of keys")
  path.elements

proc associateIn(
    collection: Value, path: TrieVec[Value], index: int, item: Value
): Value =
  let key = path[index]
  let nested =
    if index == path.high:
      item
    else:
      associateIn(lookup(collection, key, Value()), path, index + 1, item)
  associate(collection, [key, nested], "assoc-in")

proc nameText(value: Value, name: BuiltinName): ImmStr =
  if value.kind notin {ValueKind.String, ValueKind.Symbol, ValueKind.Keyword}:
    raise newException(
      ValueError, $name & " expected a string, symbol, or keyword, got " & $value.kind
    )
  value.text

proc callBuiltin*(name: BuiltinName, args: openArray[Value]): Value =
  ## Apply a core function to evaluated arguments. Invalid calls raise ValueError.
  template arity(minimum, maximum: int) =
    checkArity(name, args.len, minimum, maximum)

  template checkedInteger(expression: untyped): Value =
    try:
      toClove(expression)
    except OverflowDefect:
      overflow(name)

  template numericResult(op: static[string]): Value =
    if args.anyIt(it.kind == ValueKind.Float):
      toClove(arithmetic[float64](op, args))
    else:
      checkedInteger(arithmetic[int64](op, args))

  case name
  of "+":
    result = numericResult("+")
  of "-":
    arity(1, high(int))
    result = numericResult("-")
  of "*":
    result = numericResult("*")
  of "/":
    arity(1, high(int))
    var number = fromClove(args[0], float64)
    if args.len == 1:
      number = 1.0 / number
    else:
      for i in 1 ..< args.len:
        number /= fromClove(args[i], float64)
    result = toClove(number)
  of "quot":
    arity(2, 2)
    let a = args[0].asInteger(name)
    let b = args[1].asInteger(name)
    if b == 0:
      raise newException(ValueError, "quot division by zero")
    result = checkedInteger(a div b)
  of "rem":
    arity(2, 2)
    let a = args[0].asInteger(name)
    let b = args[1].asInteger(name)
    if b == 0:
      raise newException(ValueError, "rem division by zero")
    # low(int64) rem -1 would trap in C, and the remainder is zero.
    result = toClove(
      if b == -1:
        0'i64
      else:
        a mod b
    )
  of "=", "<", "<=", ">", ">=":
    result = Value(kind: ValueKind.Bool, boolean: compare(name, args))
  of "not":
    arity(1, 1)
    result = Value(kind: ValueKind.Bool, boolean: not args[0].truthy)
  of "list":
    result = Value(kind: ValueKind.List, elements: toTrieVec(args))
  of "vector":
    result = Value(kind: ValueKind.Vector, elements: toTrieVec(args))
  of "hash-set":
    result = Value(kind: ValueKind.Set)
    result.members.includeMembers(args)
  of "hash-map":
    result = associate(Value(), args, name)
  of "get":
    arity(2, 3)
    let fallback =
      if args.len == 3:
        args[2]
      else:
        Value()
    result = lookup(args[0], args[1], fallback)
  of "contains?":
    arity(2, 2)
    result = Value(kind: ValueKind.Bool, boolean: hasKey(args[0], args[1]))
  of "assoc":
    arity(3, high(int))
    result = associate(args[0], args.toOpenArray(1, args.high), name)
  of "conj":
    result = conj(args)
  of "dissoc", "disj":
    arity(1, high(int))
    if args[0].kind == ValueKind.Nil:
      return
    var updated = args[0]
    if name == "dissoc" and updated.kind == ValueKind.Record:
      # Like a Clojure record, removing a key leaves a plain map.
      updated = Value(kind: ValueKind.Map, entries: updated.entries)
    if name == "dissoc" and updated.kind == ValueKind.Map:
      for i in 1 ..< args.len:
        updated.entries.del(args[i])
    elif name == "disj" and updated.kind == ValueKind.Set:
      for i in 1 ..< args.len:
        updated.members.excl(args[i])
    else:
      raise
        newException(ValueError, $name & " cannot remove keys from " & $updated.kind)
    result = move(updated)
  of "count":
    arity(1, 1)
    result = Value(kind: ValueKind.Integer, integer: count(args[0]))
  of "first":
    arity(1, 1)
    for item in sequence(args[0]):
      return item
  of "rest":
    arity(1, 1)
    result = Value(kind: ValueKind.List)
    var skipFirst = true
    for item in sequence(args[0]):
      if skipFirst:
        skipFirst = false
      else:
        result.elements.add(item)
  of "nth":
    arity(2, 3)
    let index = args[1].asInteger(name)
    if args[0].kind notin
        {ValueKind.Nil, ValueKind.List, ValueKind.Vector, ValueKind.String}:
      raise newException(ValueError, "nth expected a list, vector, or string")
    let item = indexed(args[0], index)
    if item.isSome:
      result = item.get()
    elif args.len == 3:
      result = args[2]
    elif args[0].kind != ValueKind.Nil:
      raise newException(ValueError, "nth index out of bounds: " & $index)
  of "name":
    arity(1, 1)
    result = Value(kind: ValueKind.String, text: nameText(args[0], name))
  of "get-in":
    arity(2, 3)
    result = args[0]
    for key in keyPath(args[1], name):
      result = lookup(result, key, Value())
      if result.kind == ValueKind.Nil:
        break
    if result.kind == ValueKind.Nil and args.len == 3:
      result = args[2]
  of "assoc-in":
    arity(3, 3)
    let path = keyPath(args[1], name)
    if path.len == 0:
      raise newException(ValueError, "assoc-in expected at least one key")
    result = associateIn(args[0], path, 0, args[2])
  of "record":
    arity(1, high(int))
    let typeName = nameText(args[0], name)
    if typeName.len == 0:
      raise newException(ValueError, "record expected a type name")
    result = associate(Value(kind: ValueKind.Map), args.toOpenArray(1, args.high), name)
    result =
      Value(kind: ValueKind.Record, entries: result.entries, recordType: typeName)
  of "record-type":
    arity(1, 1)
    if args[0].kind == ValueKind.Record:
      result = Value(kind: ValueKind.Symbol, text: args[0].recordType)
  of "str", "println":
    var line: string
    for i, arg in args:
      if name == "println" and i > 0:
        line.add(' ')
      if arg.kind == ValueKind.String:
        line.add($arg.text)
      elif arg.kind != ValueKind.Nil or name == "println":
        line.add($arg)
    if name == "println":
      line.add('\n')
      stdout.write(line)
    else:
      result = Value(kind: ValueKind.String, text: line.toImmStr)
  else:
    raise newException(ValueError, "unknown core function " & $name)
