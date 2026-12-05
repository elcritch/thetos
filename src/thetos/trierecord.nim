## Persistent records: the fields of an object type stored in a `TrieMap`.
##
## `TrieRecord[T]` does not hold a `T`. `declareTrieRecord(T)` generates an
## enum with one member per field of `T` (`TField`), a case object holding
## one field value (`TFieldValue`), and a getter and setter on
## `TrieRecord[T]` for each field. The record stores the fields that have
## been set, as `TrieMap[TField, TFieldValue]` entries.
##
## Copying a record is O(1) and shares all of its fields. Setting a field
## copies one trie node, not the whole object, and leaves other copies
## untouched, so records suit large objects that are copied often and
## changed a few fields at a time. Like the other containers, records can be
## shared between threads without locks.
##
## A record tracks which fields were set, and also compares by value:
##
## * Reading a field that was never set returns its default: the field's
##   default value in `T`, or `default` of its type.
## * `contains`, `len`, `keys`, `del` and `merge` work on the set fields, so
##   a record can serve as a patch: `merge(base, overlay)` applies the fields
##   that `overlay` set, including fields it set to their defaults.
## * `==`, `hash` and `changes` compare field values, as `toObject` would:
##   a field set to its default equals one that was never set.
##   `sameEntries` and `entryChanges` compare the set fields instead.

runnableExamples:
  type Config = object
    name: string
    retries: int = 3
    verbose: bool

  declareTrieRecord(Config) # defines `ConfigField` and the accessors

  var a = initTrieRecord[Config]()
  assert a.retries == 3 # default from `Config`
  a.name = "prod"
  let b = a.copyWith(retries = 5) # `a` is unchanged
  assert a.retries == 3 and b.retries == 5 and b.name == "prod"
  assert ConfigField.retries in b and ConfigField.verbose notin b
  assert b.toObject == Config(name: "prod", retries: 5)

  # Setting a default is remembered, but compares equal to leaving it unset.
  let c = a.copyWith(retries = 3)
  assert ConfigField.retries in c and c == a and not sameEntries(c, a)

  # `merge` applies the fields the second record set.
  let cli = initTrieRecord[Config]().copyWith(verbose = true)
  assert merge(b, cli).toObject == Config(name: "prod", retries: 5, verbose: true)

when defined(nimony):
  {.error: "thetos/trierecord needs Nim 2 macros".}

import std/[hashes, macros]
import ./triemap {.all.}

export DiffKind

type
  NeedsDeclareTrieRecord = object
  NeedsDeclareTrieRecordCall = object

# `TrieRecord[T]` finds its key and value types through these templates,
# which `declareTrieRecord(T)` overloads for `T`. Two overloads make the
# name an open symbol, so it is resolved where the type is instantiated
# (first in the procs that `declareTrieRecord` generates) rather than here.
template trieRecordKey*(T: typedesc[NeedsDeclareTrieRecord]): typedesc =
  ## The field enum of a record type; overloaded by `declareTrieRecord`.
  NeedsDeclareTrieRecord

template trieRecordKey*(T: typedesc[NeedsDeclareTrieRecordCall]): typedesc =
  NeedsDeclareTrieRecordCall

template trieRecordValue*(T: typedesc[NeedsDeclareTrieRecord]): typedesc =
  ## The field value case object of a record type; overloaded by
  ## `declareTrieRecord`.
  NeedsDeclareTrieRecord

template trieRecordValue*(T: typedesc[NeedsDeclareTrieRecordCall]): typedesc =
  NeedsDeclareTrieRecordCall

type TrieRecord*[T] = object
  ## Persistent record with the fields of the object type `T`, stored as a
  ## `TrieMap` from field to value. Needs `declareTrieRecord(T)`.
  map: TrieMap[trieRecordKey(T), trieRecordValue(T)]

proc initTrieRecord*[T](): TrieRecord[T] =
  ## Returns a record with no fields set. `default(TrieRecord[T])` is the
  ## same.
  TrieRecord[T]()

proc len*[T](r: TrieRecord[T]): int {.inline.} =
  ## Number of fields that are set.
  r.map.len

proc contains*[T; K: enum](r: TrieRecord[T], field: K): bool =
  ## Whether `field` is set, as in `ConfigField.name in r`. A field set to
  ## its default counts as set.
  r.map.contains(field)

proc del*[T; K: enum](r: var TrieRecord[T], field: K) =
  ## Unsets `field` in this record only; it then reads as its default.
  r.map.del(field)

iterator keys*[T](r: TrieRecord[T]): auto =
  ## Yields the fields that are set, in no fixed order.
  for field in r.map.keys:
    yield field

proc merge*[T](a, b: TrieRecord[T]): TrieRecord[T] =
  ## Returns `a` with the fields that `b` sets replaced by `b`'s values.
  ## Shares whole branches of both records.
  TrieRecord[T](map: merge(a.map, b.map))

proc `==`*[T](a, b: TrieRecord[T]): bool =
  ## Whether every field reads the same in `a` and `b`. A field set to its
  ## default equals one that is not set. Parts the two records share are
  ## skipped without comparing them.
  mixin trieRecordIsDefault, `==`
  for (_, old, new) in diffPtrs(a.map, b.map):
    if old == nil:
      if not trieRecordIsDefault(new[]):
        return false
    elif new == nil:
      if not trieRecordIsDefault(old[]):
        return false
    elif not (old[] == new[]):
      return false
  true

proc hash*[T](r: TrieRecord[T]): Hash =
  ## Hash that agrees with `==`: fields set to their defaults are skipped.
  mixin trieRecordIsDefault, hash
  var acc: uint = 0
  for v in valuePtrs(r.map):
    if not trieRecordIsDefault(v[]):
      acc = acc + cast[uint](hash(v[]))
  cast[Hash](acc)

iterator changes*[T](a, b: TrieRecord[T]): auto =
  ## Yields each field that reads differently in `a` and `b`, in no fixed
  ## order. Setting or unsetting a field's default is not a change. Parts the
  ## two records share are skipped without comparing them.
  mixin trieRecordIsDefault, `==`
  for (key, old, new) in diffPtrs(a.map, b.map):
    if old == nil:
      if not trieRecordIsDefault(new[]):
        yield key[]
    elif new == nil:
      if not trieRecordIsDefault(old[]):
        yield key[]
    elif not (old[] == new[]):
      yield key[]

proc sameEntries*[T](a, b: TrieRecord[T]): bool =
  ## Whether `a` and `b` set the same fields to the same values. Unlike `==`,
  ## a field set to its default differs from one that is not set.
  a.map == b.map

iterator entryChanges*[T](a, b: TrieRecord[T]): auto =
  ## Yields `(field, kind)` for each field that `b` sets and `a` does not
  ## (`dkAdded`), that `a` sets and `b` does not (`dkRemoved`), or that both
  ## set to different values (`dkChanged`), in no fixed order.
  mixin `==`
  for (key, old, new) in diffPtrs(a.map, b.map):
    if old == nil:
      yield (key[], dkAdded)
    elif new == nil:
      yield (key[], dkRemoved)
    elif not (old[] == new[]):
      yield (key[], dkChanged)

proc `$`*[T](r: TrieRecord[T]): string =
  ## Formats the record as the object it describes, as in
  ## `(name: "prod", retries: 5)`.
  mixin toObject
  $toObject(r)

proc trieRecordFind*[T; K: enum](
    r: TrieRecord[T], field: K
): ptr trieRecordValue(T) {.inline.} =
  ## The stored value of `field`, or nil when it is not set; for the code
  ## that `declareTrieRecord` generates. Valid while `r` is unchanged.
  findValue(r.map, field)

proc trieRecordStore*[T; K: enum, V](r: var TrieRecord[T], field: K, value: sink V) =
  ## Stores the value of `field`; for `declareTrieRecord`'s setters.
  r.map[field] = value

template withValue*[T](r: TrieRecord[T], field, value, body: untyped) =
  ## Runs `body` with `value` bound to `field`'s value, if `field` is set,
  ## without copying it, as in `r.withValue(name, v): echo v`. `value` is
  ## read-only. The record is held for the duration of `body`, so `body`
  ## may update `r`. `value` borrows from the record and is valid only
  ## inside `body`: copy it before capturing it in a closure.
  block:
    let held = r
    let p = trieRecordFind(held, trieRecordKey(T).field)
    if p != nil:
      let value {.inject, cursor.} = p[].field
      body

template withValue*[T](r: TrieRecord[T], field, value, body1, body2: untyped) =
  ## Runs `body1` as in the other `withValue` when `field` is set, and
  ## `body2` when it is not.
  block:
    let held = r
    let p = trieRecordFind(held, trieRecordKey(T).field)
    if p != nil:
      let value {.inject, cursor.} = p[].field
      body1
    else:
      body2

macro copyWith*(r: TrieRecord, args: varargs[untyped]): untyped =
  ## Returns a record with the named fields set, as in
  ## `config.copyWith(name = "prod", retries = 5)`. `r` is unchanged. Only
  ## the trie nodes on the changed fields' paths are copied.
  let value = genSym(nskVar, "record")
  var body = newStmtList(newVarStmt(value, r))
  for arg in args:
    if arg.kind != nnkExprEqExpr:
      error("`copyWith` takes `field = value` arguments", arg)
    if arg[0].kind != nnkIdent:
      error("`copyWith` takes `field = value` arguments", arg)
    # An explicit setter call: `record.map = x` could name `TrieRecord`'s own
    # field.
    body.add newCall(nnkAccQuoted.newTree(arg[0], ident"="), value, arg[1])
  body.add value
  result = newBlockStmt(body)

type RecordField = object
  name: NimNode
  exported: bool
  typ: NimNode
  default: NimNode ## the field's default expression, or nil

proc recordFields(typ: NimNode, fields: var seq[RecordField]) =
  ## Collects every field of the object type `typ`, inherited ones first.
  let impl = typ.getImpl()
  if impl.kind != nnkTypeDef or impl[2].kind != nnkObjectTy:
    error("`declareTrieRecord` needs a non-generic object type", typ)
  if impl[1].kind == nnkGenericParams:
    error("`declareTrieRecord` needs a non-generic object type", typ)
  let obj = impl[2]
  if obj[1].kind == nnkOfInherit and not obj[1][0].eqIdent("RootObj"):
    let parent = obj[1][0]
    if parent.kind != nnkSym:
      error("`declareTrieRecord` needs a non-generic parent type", parent)
    recordFields(parent, fields)
  if obj[2].kind == nnkEmpty:
    return
  for n in obj[2]:
    case n.kind
    of nnkIdentDefs:
      for i in 0 ..< n.len - 2:
        var name = n[i]
        if name.kind == nnkPragmaExpr:
          name = name[0]
        let exported = name.kind == nnkPostfix
        if exported:
          name = name[1]
        fields.add RecordField(
          name: ident($name),
          exported: exported,
          typ: n[^2],
          default:
            if n[^1].kind == nnkEmpty:
              nil
            else:
              n[^1].copyNimTree,
        )
    of nnkRecCase:
      error("`declareTrieRecord` does not support case objects", n)
    of nnkRecWhen:
      error("`declareTrieRecord` does not support `when` in object types", n)
    else:
      discard

proc defaultOf(field: RecordField, T: NimNode): NimNode =
  ## The expression for `field`'s default. `T` is the macro's typedesc
  ## argument.
  if field.default != nil:
    field.default.copyNimTree
  else:
    # A type symbol from `getImpl` is typed and cannot be passed to
    # `default` as is.
    newCall(
      ident"default",
      newCall(ident"typeof", newDotExpr(newCall(ident"default", T), field.name)),
    )

proc exportedIf(name: NimNode, cond: bool): NimNode =
  if cond:
    postfix(name, "*")
  else:
    name

macro declareTrieRecord*(T: typedesc): untyped =
  ## Makes `TrieRecord[T]` usable for the object type `T`. Generates:
  ##
  ## * `TField`, a pure enum with one member per field of `T`, named after
  ##   the field, for `contains`, `del`, `keys` and `changes`
  ## * `TFieldValue`, the case object stored for one field
  ## * a getter and setter on `TrieRecord[T]` for each field, exported when
  ##   the field is
  ## * `toTrieRecord(obj: T)`, which sets every field, and
  ##   `toObject(r: TrieRecord[T])`
  ##
  ## Call it once per type, at top level, where every field of `T` is
  ## visible. `T` must not be generic, a `ref` type, a case object or have
  ## `when` sections, and no field may be named `hash` or `toObject`;
  ## inherited fields are included. Field types need `==` and `hash` for the
  ## record's `==` and `hash`. A field whose type has no `==` never compares
  ## equal to its default, so setting it always counts for `==`.
  runnableExamples:
    type Point = object
      x, y: int

    declareTrieRecord(Point)
    var p = initTrieRecord[Point]()
    p.x = 4
    assert p.x == 4 and p.y == 0 and p.len == 1
    assert PointField.x in p

  let typ = T.getTypeInst()[1]
  if typ.kind != nnkSym:
    error("`declareTrieRecord` needs a non-generic object type", T)
  var fields: seq[RecordField]
  recordFields(typ, fields)
  if fields.len == 0:
    error("`declareTrieRecord` needs an object type with fields", T)
  for field in fields.mitems:
    # A getter with these names would break hashing or `toObject`.
    if field.name.eqIdent("hash") or field.name.eqIdent("toObject"):
      error(
        "`declareTrieRecord` cannot generate an accessor for field `" & $field.name &
          "`; rename it",
        T,
      )
    if field.typ.kind == nnkEmpty: # `retries = 3`: the type is inferred
      field.typ =
        newCall(ident"typeof", newDotExpr(newCall(ident"default", T), field.name))
  if fields.len > 256:
    error("`declareTrieRecord` supports at most 256 fields", T)

  # The case object's branch fields are named after `T`'s fields, so its
  # discriminator needs a name none of them use.
  proc taken(name: string): bool =
    for field in fields:
      if field.name.eqIdent(name):
        return true

  var discrName = "field"
  var n = 1
  while taken(discrName):
    inc n
    discrName = "field" & $n

  let
    fieldEnum = ident($typ & "Field")
    valueType = ident($typ & "FieldValue")
    discr = ident(discrName)
    recordType = nnkBracketExpr.newTree(bindSym"TrieRecord", typ)
    findProc = bindSym"trieRecordFind"
    storeProc = bindSym"trieRecordStore"
    hashProc = bindSym("hash", brOpen)
    r = ident"r"
    p = ident"p"
    value = ident"value"
    obj = ident"obj"
    a = ident"a"
    b = ident"b"
    V = ident"V"

  proc member(field: RecordField): NimNode =
    newDotExpr(fieldEnum, field.name)

  proc valueProc(name: NimNode, params: openArray[NimNode], body: NimNode): NimNode =
    # Generic over the value type, so that the body is checked only when the
    # proc is used: field types without `==` or `hash` still work for
    # everything else.
    result = newProc(postfix(name, "*"), params, body)
    result[2] = nnkGenericParams.newTree(newIdentDefs(V, valueType))

  result = newStmtList()

  # Every field must be visible here: `toObject` constructs a `T`.
  for field in fields:
    let visible =
      newCall(ident"compiles", newDotExpr(newCall(ident"default", T), field.name))
    let msg = newLit(
      "`declareTrieRecord(" & $typ & ")` needs field `" & $field.name &
        "`, which is not visible here"
    )
    result.add nnkWhenStmt.newTree(
      nnkElifBranch.newTree(
        prefix(visible, "not"), nnkPragma.newTree(newColonExpr(ident"error", msg))
      )
    )

  # type TField* {.pure.} = enum ...
  # type TFieldValue* = object
  #   case field: TField
  #   of TField.a: a: A
  var enumTy = nnkEnumTy.newTree(newEmptyNode())
  var recCase = nnkRecCase.newTree(newIdentDefs(discr, fieldEnum))
  for field in fields:
    enumTy.add field.name
    # Exported with the source field, for `withValue` in other modules.
    recCase.add nnkOfBranch.newTree(
      member(field),
      nnkRecList.newTree(
        newIdentDefs(exportedIf(field.name, field.exported), field.typ)
      ),
    )
  result.add nnkTypeSection.newTree(
    nnkTypeDef.newTree(
      nnkPragmaExpr.newTree(postfix(fieldEnum, "*"), nnkPragma.newTree(ident"pure")),
      newEmptyNode(),
      enumTy,
    ),
    nnkTypeDef.newTree(
      postfix(valueType, "*"),
      newEmptyNode(),
      nnkObjectTy.newTree(newEmptyNode(), newEmptyNode(), nnkRecList.newTree(recCase)),
    ),
  )

  # The overloads `TrieRecord[T]` resolves its map types with.
  for (name, body) in [("trieRecordKey", fieldEnum), ("trieRecordValue", valueType)]:
    let typeArg = newIdentDefs(ident"T", nnkBracketExpr.newTree(ident"typedesc", typ))
    result.add newProc(
      postfix(ident(name), "*"), [ident"typedesc", typeArg], body, nnkTemplateDef
    )

  # `==`, `hash` and `trieRecordIsDefault` for the value type.
  var eqCase = nnkCaseStmt.newTree(newDotExpr(a, discr))
  var hashCase = nnkCaseStmt.newTree(newDotExpr(a, discr))
  var defaultCase = nnkCaseStmt.newTree(newDotExpr(a, discr))
  for field in fields:
    let slot = field.name
    eqCase.add nnkOfBranch.newTree(
      member(field), infix(newDotExpr(a, slot), "==", newDotExpr(b, slot))
    )
    hashCase.add nnkOfBranch.newTree(
      member(field),
      newCall(
        bindSym"!$",
        newCall(
          bindSym"!&",
          newCall(hashProc, newDotExpr(a, discr)),
          newCall(hashProc, newDotExpr(a, slot)),
        ),
      ),
    )
    let isDefault = infix(newDotExpr(a, slot), "==", defaultOf(field, T))
    defaultCase.add nnkOfBranch.newTree(
      member(field),
      nnkWhenStmt.newTree(
        nnkElifBranch.newTree(newCall(ident"compiles", isDefault), isDefault),
        nnkElse.newTree(ident"false"),
      ),
    )
  result.add valueProc(
    nnkAccQuoted.newTree(ident"=="),
    [ident"bool", newIdentDefs(a, V), newIdentDefs(b, V)],
    newStmtList(
      nnkIfStmt.newTree(
        nnkElifBranch.newTree(
          infix(newDotExpr(a, discr), "!=", newDotExpr(b, discr)),
          nnkReturnStmt.newTree(ident"false"),
        )
      ),
      eqCase,
    ),
  )
  result.add valueProc(ident"hash", [bindSym"Hash", newIdentDefs(a, V)], hashCase)
  result.add valueProc(
    ident"trieRecordIsDefault", [ident"bool", newIdentDefs(a, V)], defaultCase
  )

  # Getters and setters.
  for field in fields:
    let key = member(field)
    result.add newProc(
      exportedIf(field.name, field.exported),
      [field.typ, newIdentDefs(r, recordType)],
      newStmtList(
        newLetStmt(p, newCall(findProc, r, key)),
        nnkIfStmt.newTree(
          nnkElifBranch.newTree(
            infix(p, "!=", newNilLit()), newDotExpr(nnkDerefExpr.newTree(p), field.name)
          ),
          nnkElse.newTree(defaultOf(field, T)),
        ),
      ),
    )
    result.add newProc(
      exportedIf(nnkAccQuoted.newTree(field.name, ident"="), field.exported),
      [
        newEmptyNode(),
        newIdentDefs(r, nnkVarTy.newTree(recordType)),
        newIdentDefs(value, nnkCommand.newTree(ident"sink", field.typ)),
      ],
      newCall(
        storeProc,
        r,
        key,
        nnkObjConstr.newTree(
          valueType, newColonExpr(discr, key), newColonExpr(field.name, value)
        ),
      ),
    )

  # toTrieRecord and toObject.
  var fromObj = newStmtList()
  var toObj = nnkObjConstr.newTree(typ)
  for field in fields:
    # Explicit calls: `result.map` could name `TrieRecord`'s own field.
    fromObj.add newCall(
      nnkAccQuoted.newTree(field.name, ident"="),
      ident"result",
      newDotExpr(obj, field.name),
    )
    toObj.add newColonExpr(field.name, newCall(field.name, r))
  result.add newProc(
    postfix(ident"toTrieRecord", "*"), [recordType, newIdentDefs(obj, typ)], fromObj
  )
  result.add newProc(
    postfix(ident"toObject", "*"), [typ, newIdentDefs(r, recordType)], toObj
  )
  # Several subtrees above are shared between procs. The compiler rewrites
  # nodes in place while checking them, so give every use its own copy.
  result = result.copyNimTree
