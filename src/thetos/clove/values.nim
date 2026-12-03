## Runtime values for Clove. Collections can themselves be keys in a map or set.

import std/[algorithm, hashes, math, strutils]
import ../[triemap, trieset]
import ./[bytecode, futures, reader]

export reader, triemap, trieset
export
  CloveFunction, NativeFunction, NativeFunctionWithEnv, ThreadSafeFunction,
  ThreadSafeFunctionWithEnv, Value, ValueKind

proc hash*(fn: CloveFunction): Hash {.inline.} =
  hash(fn.identity())

proc `==`*(left, right: CloveFunction): bool {.inline.} =
  left.identity() == right.identity()

proc truthy*(value: Value): bool =
  ## Only nil and false are false in a conditional.
  value.kind != ValueKind.Nil and (value.kind != ValueKind.Bool or value.boolean)

proc hash*(value: Value): Hash {.gcsafe.} =
  ## Lists and vectors share a hash when their elements compare equal.
  let tag = if value.kind == ValueKind.Vector: ValueKind.List else: value.kind
  let payload =
    case value.kind
    of ValueKind.Nil:
      Hash(0)
    of ValueKind.Bool:
      hash(value.boolean)
    of ValueKind.Integer:
      hash(value.integer)
    of ValueKind.Float:
      if value.floating.isNaN:
        hash(NaN)
      else:
        hash(value.floating)
    of ValueKind.String, ValueKind.Symbol, ValueKind.Keyword, ValueKind.Builtin:
      hash(value.text)
    of ValueKind.List, ValueKind.Vector:
      hash(value.elements)
    of ValueKind.Map:
      hash(value.entries)
    of ValueKind.Set:
      hash(value.members)
    of ValueKind.Function:
      hash(value.function)
    of ValueKind.Future:
      hash(value.future)
  !$(hash(tag) !& payload)

proc `==`*(left, right: Value): bool {.gcsafe.} =
  ## Sequential values compare element by element. Each closure has its own identity.
  if left.kind != right.kind:
    const sequences = {ValueKind.List, ValueKind.Vector}
    return
      left.kind in sequences and right.kind in sequences and
      left.elements == right.elements
  case left.kind
  of ValueKind.Nil:
    true
  of ValueKind.Bool:
    left.boolean == right.boolean
  of ValueKind.Integer:
    left.integer == right.integer
  of ValueKind.Float:
    left.floating == right.floating or (left.floating.isNaN and right.floating.isNaN)
  of ValueKind.String, ValueKind.Symbol, ValueKind.Keyword, ValueKind.Builtin:
    left.text == right.text
  of ValueKind.List, ValueKind.Vector:
    left.elements == right.elements
  of ValueKind.Map:
    left.entries == right.entries
  of ValueKind.Set:
    left.members == right.members
  of ValueKind.Function:
    left.function == right.function
  of ValueKind.Future:
    left.future == right.future

proc quotedString(text: ImmStr): string =
  result.add('"')
  for ch in text:
    case ch
    of '"':
      result.add("\\\"")
    of '\\':
      result.add("\\\\")
    of '\b':
      result.add("\\b")
    of '\f':
      result.add("\\f")
    of '\n':
      result.add("\\n")
    of '\r':
      result.add("\\r")
    of '\t':
      result.add("\\t")
    else:
      if ch < ' ' or ch == '\x7f':
        result.add("\\u" & toHex(ord(ch), 4))
      else:
        result.add(ch)
  result.add('"')

proc `$`*(value: Value): string =
  ## Print data in reader syntax. Sort maps and sets for reproducible output.
  case value.kind
  of ValueKind.Nil:
    result = "nil"
  of ValueKind.Bool:
    result = $value.boolean
  of ValueKind.Integer:
    result = $value.integer
  of ValueKind.Float:
    result =
      case value.floating.classify()
      of fcInf:
        "##Inf"
      of fcNegInf:
        "##-Inf"
      of fcNan:
        "##NaN"
      else:
        $value.floating
  of ValueKind.String:
    result = quotedString(value.text)
  of ValueKind.Symbol:
    result = $value.text
  of ValueKind.Keyword:
    result = ":" & $value.text
  of ValueKind.Builtin:
    result = "#<builtin " & $value.text & ">"
  of ValueKind.Function:
    if not value.function.isEmpty and value.function[].name.len > 0:
      result = "#<fn " & $value.function[].name & ">"
    else:
      result = "#<fn>"
  of ValueKind.Future:
    result = "#<future>"
  of ValueKind.List, ValueKind.Vector:
    result.add(if value.kind == ValueKind.List: '(' else: '[')
    for i, item in value.elements:
      if i > 0:
        result.add(' ')
      result.add($item)
    result.add(if value.kind == ValueKind.List: ')' else: ']')
  of ValueKind.Map, ValueKind.Set:
    var parts: seq[string]
    if value.kind == ValueKind.Map:
      result = "{"
      for key, entry in value.entries:
        parts.add($key & " " & $entry)
    else:
      result = "#{"
      for member in value.members:
        parts.add($member)
    parts.sort()
    result.add(parts.join(" "))
    result.add('}')
