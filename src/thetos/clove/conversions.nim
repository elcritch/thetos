## Convert between Clove values and typed Nim values and Thetos collections.

import ./values

proc toClove*(value: Value): Value =
  value

proc toClove*(value: ImmStr): Value =
  ## Wrap an immutable string, sharing its storage.
  Value(kind: ValueKind.String, text: value)

proc toClove*(value: string): Value =
  toClove(value.toImmStr())

proc toClove*(value: bool): Value =
  Value(kind: ValueKind.Bool, boolean: value)

proc toClove*[T: SomeInteger](value: T): Value =
  ## Convert to a Clove integer. Raise `ValueError` on overflow.
  when T is SomeUnsignedInt:
    if uint64(value) > uint64(high(int64)):
      raise newException(ValueError, "integer is out of range for Clove")
  Value(kind: ValueKind.Integer, integer: int64(value))

proc toClove*(value: float64): Value =
  ## Wrap a Clove double-precision number.
  Value(kind: ValueKind.Float, floating: value)

proc toClove*[T](items: TrieVec[T]): Value
proc toClove*[K, V](items: TrieMap[K, V]): Value
proc toClove*[T](items: TrieSet[T]): Value

proc toClove*[T](items: TrieVec[T]): Value =
  ## Convert to a Clove vector. A `TrieVec[Value]` shares its storage.
  when T is Value:
    Value(kind: ValueKind.Vector, elements: items)
  else:
    var elements: TrieVec[Value]
    for item in items:
      elements.add(toClove(item))
    Value(kind: ValueKind.Vector, elements: move(elements))

proc toClove*[K, V](items: TrieMap[K, V]): Value =
  ## Convert to a Clove map. A `TrieMap[Value, Value]` shares its storage.
  when K is Value and V is Value:
    Value(kind: ValueKind.Map, entries: items)
  else:
    var entries: TrieMap[Value, Value]
    for key, item in items:
      entries[toClove(key)] = toClove(item)
    Value(kind: ValueKind.Map, entries: move(entries))

proc toClove*[T](items: TrieSet[T]): Value =
  ## Convert to a Clove set. A `TrieSet[Value]` shares its storage.
  when T is Value:
    Value(kind: ValueKind.Set, members: items)
  else:
    var members: TrieSet[Value]
    for item in items:
      members.incl(toClove(item))
    Value(kind: ValueKind.Set, members: move(members))

proc wrongKind(value: Value, expected: string) {.noinline, noreturn.} =
  raise newException(ValueError, "expected " & expected & ", got " & $value.kind)

proc fromClove*(value: Value, target: typedesc[Value]): Value =
  value

proc fromClove*(value: Value, target: typedesc[ImmStr]): ImmStr =
  ## Return a Clove string's storage. Raise `ValueError` for another value kind.
  if value.kind != ValueKind.String:
    value.wrongKind("a string")
  value.text

proc fromClove*(value: Value, target: typedesc[string]): string =
  $fromClove(value, ImmStr)

proc fromClove*(value: Value, target: typedesc[bool]): bool =
  if value.kind != ValueKind.Bool:
    value.wrongKind("a boolean")
  value.boolean

proc fromClove*[T: SomeInteger](value: Value, target: typedesc[T]): T =
  ## Convert a Clove integer. Raise `ValueError` on a type mismatch or overflow.
  if value.kind != ValueKind.Integer:
    value.wrongKind("an integer")
  let number = value.integer
  let fits =
    when T is SomeUnsignedInt:
      number >= 0 and uint64(number) in uint64(low(T)) .. uint64(high(T))
    else:
      number in int64(low(T)) .. int64(high(T))
  if not fits:
    raise newException(ValueError, "integer is out of range for " & $T)
  T(number)

proc fromClove*(value: Value, target: typedesc[float64]): float64 =
  ## Return a Clove float or promote a Clove integer to double precision.
  case value.kind
  of ValueKind.Float:
    value.floating
  of ValueKind.Integer:
    float64(value.integer)
  else:
    value.wrongKind("a number")

proc fromClove*[T](value: Value, target: typedesc[TrieVec[T]]): TrieVec[T]
proc fromClove*[K, V](value: Value, target: typedesc[TrieMap[K, V]]): TrieMap[K, V]
proc fromClove*[T](value: Value, target: typedesc[TrieSet[T]]): TrieSet[T]

proc fromClove*[T](value: Value, target: typedesc[TrieVec[T]]): TrieVec[T] =
  ## Convert a Clove vector or list. A `TrieVec[Value]` shares its storage.
  if value.kind notin {ValueKind.Vector, ValueKind.List}:
    value.wrongKind("a vector or list")
  when T is Value:
    value.elements
  else:
    var elements: TrieVec[T]
    for item in value.elements:
      elements.add(fromClove(item, T))
    move(elements)

proc fromClove*[K, V](value: Value, target: typedesc[TrieMap[K, V]]): TrieMap[K, V] =
  ## Convert a Clove map. A `TrieMap[Value, Value]` shares its storage.
  if value.kind != ValueKind.Map:
    value.wrongKind("a map")
  when K is Value and V is Value:
    value.entries
  else:
    var entries: TrieMap[K, V]
    for key, item in value.entries:
      entries[fromClove(key, K)] = fromClove(item, V)
    move(entries)

proc fromClove*[T](value: Value, target: typedesc[TrieSet[T]]): TrieSet[T] =
  ## Convert a Clove set. A `TrieSet[Value]` shares its storage.
  if value.kind != ValueKind.Set:
    value.wrongKind("a set")
  when T is Value:
    value.members
  else:
    var members: TrieSet[T]
    for item in value.members:
      members.incl(fromClove(item, T))
    move(members)
