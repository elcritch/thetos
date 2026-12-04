## Persistent records: the fields of an object type stored sparsely in a
## `TrieMap`.
##
## `TrieRecord[T]` does not hold a `T`. `declareTrieRecord(T)` generates an
## enum with one member per field of `T` (`TField`), a case object holding
## one field value (`TFieldValue`), and a getter and setter on
## `TrieRecord[T]` for each field. The record stores only the fields that
## differ from their defaults, as `TrieMap[TField, TFieldValue]` entries.
##
## Copying a record is O(1) and shares all of its fields. Setting a field
## copies one trie node, not the whole object, and leaves other copies
## untouched, so records suit large objects that are copied often and
## changed a few fields at a time. Like the other containers, records can be
## shared between threads without locks.
##
## Reading a field missing from the map returns its default: the field's
## default value in `T`, or `default` of its type. Setting a field to its
## default removes it, so records that hold equal fields are `==` and hash
## alike, and `len` counts the fields that differ from `T`'s defaults.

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
  assert toTrieRecord(Config(name: "prod", retries: 5)) == b

when defined(nimony):
  {.error: "thetos/trierecord needs Nim 2 macros".}

import std/[hashes, macros]
import ./triemap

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
  ## Returns a record with every field at its default.
  ## `default(TrieRecord[T])` is the same.
  TrieRecord[T]()

proc len*[T](r: TrieRecord[T]): int {.inline.} =
  ## Number of fields that differ from their defaults.
  r.map.len

proc contains*[T; K: enum](r: TrieRecord[T], field: K): bool =
  ## Whether `field` differs from its default, as in `ConfigField.name in r`.
  r.map.contains(field)

proc del*[T; K: enum](r: var TrieRecord[T], field: K) =
  ## Resets `field` to its default in this record only.
  r.map.del(field)

iterator keys*[T](r: TrieRecord[T]): auto =
  ## Yields the fields that differ from their defaults, in no fixed order.
  for field in r.map.keys:
    yield field

iterator changes*[T](a, b: TrieRecord[T]): auto =
  ## Yields each field whose value differs between `a` and `b`, in no fixed
  ## order. Shared parts of the two records are skipped without comparing
  ## them.
  for d in diff(a.map, b.map):
    yield d.key

proc `==`*[T](a, b: TrieRecord[T]): bool =
  a.map == b.map

proc hash*[T](r: TrieRecord[T]): Hash =
  hash(r.map)

proc `$`*[T](r: TrieRecord[T]): string =
  ## Formats the record as the object it describes, as in
  ## `(name: "prod", retries: 5)`.
  mixin toObject
  $toObject(r)

proc trieRecordSlot*[T; K: enum](r: TrieRecord[T], field: K): lent trieRecordValue(T) =
  ## The stored value of `field`; for `declareTrieRecord`'s getters, which
  ## check `field in r` first. Raises `KeyError` when `field` is at its
  ## default.
  r.map[field]

proc trieRecordStore*[T; K: enum, V](r: var TrieRecord[T], field: K, value: sink V) =
  ## Stores the value of `field`; for `declareTrieRecord`'s setters.
  r.map[field] = value

macro copyWith*(r: TrieRecord, args: varargs[untyped]): untyped =
  ## Returns a record with the named fields replaced, as in
  ## `config.copyWith(name = "prod", retries = 5)`. `r` is unchanged. Only
  ## the trie nodes on the changed fields' paths are copied.
  let value = genSym(nskVar, "record")
  var body = newStmtList(newVarStmt(value, r))
  for arg in args:
    if arg.kind != nnkExprEqExpr:
      error("`copyWith` takes `field = value` arguments", arg)
    body.add newAssignment(newDotExpr(value, arg[0]), arg[1])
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
    else:
      discard

macro declareTrieRecord*(T: typedesc): untyped =
  ## Makes `TrieRecord[T]` usable for the object type `T`. Generates:
  ##
  ## * `TField`, a pure enum with one member per field of `T`, named after
  ##   the field, for `contains`, `del`, `keys` and `changes`
  ## * `TFieldValue`, the case object stored for one field
  ## * a getter and setter on `TrieRecord[T]` for each field, exported when
  ##   the field is
  ## * `toTrieRecord(obj: T)` and `toObject(r: TrieRecord[T])`
  ##
  ## Call it once per type, at top level, where every field of `T` is
  ## visible. `T` must not be generic, a `ref` type or a case object;
  ## inherited fields are included. Field types need `==` and `hash` for the
  ## record's `==` and `hash`.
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
  if fields.len > 256:
    error("`declareTrieRecord` supports at most 256 fields", T)

  let
    fieldEnum = ident($typ & "Field")
    valueType = ident($typ & "FieldValue")
    discr = ident"field"
    recordType = nnkBracketExpr.newTree(bindSym"TrieRecord", typ)
    hashType = bindSym"Hash"
    hashProc = bindSym("hash", brOpen)
    mixHash = bindSym"!&"
    finishHash = bindSym"!$"
    slotProc = bindSym"trieRecordSlot"
    storeProc = bindSym"trieRecordStore"
    delProc = bindSym"del"
    r = ident"r"
    value = ident"value"
    obj = ident"obj"
    a = ident"a"
    b = ident"b"
    V = ident"V"

  proc member(field: RecordField): NimNode =
    newDotExpr(fieldEnum, field.name)

  proc slotName(i: int): NimNode =
    ident("v" & $i)

  proc exportedIf(name: NimNode, cond: bool): NimNode =
    if cond:
      postfix(name, "*")
    else:
      name

  proc defaultOf(field: RecordField, T: NimNode): NimNode =
    if field.default != nil:
      field.default.copyNimTree
    else:
      # A type symbol from `getImpl` is typed and cannot be passed to
      # `default` as is.
      newCall(
        ident"default",
        newCall(ident"typeof", newDotExpr(newCall(ident"default", T), field.name)),
      )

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
  #   of TField.a: v0: A
  var enumTy = nnkEnumTy.newTree(newEmptyNode())
  var recCase = nnkRecCase.newTree(newIdentDefs(discr, fieldEnum))
  for i, field in fields:
    enumTy.add field.name
    recCase.add nnkOfBranch.newTree(
      member(field), nnkRecList.newTree(newIdentDefs(slotName(i), field.typ))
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
  let typeArg = newIdentDefs(ident"T", nnkBracketExpr.newTree(ident"typedesc", typ))
  for (name, body) in [("trieRecordKey", fieldEnum), ("trieRecordValue", valueType)]:
    result.add newProc(
      postfix(ident(name), "*"), [ident"typedesc", typeArg], body, nnkTemplateDef
    )

  # `==` and `hash` for the value type. They are generic so that they are
  # only checked when a record is compared or hashed: field types without
  # `==` or `hash` still work for everything else.
  let valueParams = nnkGenericParams.newTree(newIdentDefs(V, valueType))
  var eqCase = nnkCaseStmt.newTree(newDotExpr(a, discr))
  var hashCase = nnkCaseStmt.newTree(newDotExpr(a, discr))
  for i, field in fields:
    let slot = slotName(i)
    eqCase.add nnkOfBranch.newTree(
      member(field), infix(newDotExpr(a, slot), "==", newDotExpr(b, slot))
    )
    hashCase.add nnkOfBranch.newTree(
      member(field),
      newCall(
        finishHash,
        newCall(
          mixHash,
          newCall(hashProc, newDotExpr(a, discr)),
          newCall(hashProc, newDotExpr(a, slot)),
        ),
      ),
    )
  let eqProc = newProc(
    postfix(nnkAccQuoted.newTree(ident"=="), "*"),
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
  eqProc[2] = valueParams
  let hashValueProc =
    newProc(postfix(ident"hash", "*"), [hashType, newIdentDefs(a, V)], hashCase)
  hashValueProc[2] = valueParams.copyNimTree
  result.add eqProc, hashValueProc

  # Getters and setters.
  for i, field in fields:
    let slot = slotName(i)
    let key = member(field)
    # The field is known to be stored, so the lookup cannot raise.
    let res = ident"result"
    let read = nnkPragmaBlock.newTree(
      nnkPragma.newTree(
        nnkCast.newTree(
          newEmptyNode(), nnkExprColonExpr.newTree(ident"raises", nnkBracket.newTree())
        )
      ),
      newAssignment(res, newDotExpr(newCall(slotProc, r, key), slot)),
    )
    result.add newProc(
      exportedIf(field.name, field.exported),
      [field.typ, newIdentDefs(r, recordType)],
      nnkIfStmt.newTree(
        nnkElifBranch.newTree(infix(key, "in", r), read),
        nnkElse.newTree(newAssignment(res, defaultOf(field, T))),
      ),
    )
    let construct = nnkObjConstr.newTree(
      valueType, newColonExpr(discr, key), newColonExpr(slot, value)
    )
    # Defaults are not stored; types without `==` are always stored.
    let isDefault = infix(value, "==", defaultOf(field, T))
    result.add newProc(
      exportedIf(nnkAccQuoted.newTree(field.name, ident"="), field.exported),
      [
        newEmptyNode(),
        newIdentDefs(r, nnkVarTy.newTree(recordType)),
        newIdentDefs(value, nnkCommand.newTree(ident"sink", field.typ)),
      ],
      nnkWhenStmt.newTree(
        nnkElifBranch.newTree(
          newCall(ident"compiles", isDefault),
          nnkIfStmt.newTree(
            nnkElifBranch.newTree(isDefault, newCall(delProc, r, key)),
            nnkElse.newTree(newCall(storeProc, r, key, construct)),
          ),
        ),
        nnkElse.newTree(newCall(storeProc, r, key, construct.copyNimTree)),
      ),
    )

  # toTrieRecord and toObject.
  var fromObj = newStmtList()
  var toObj = nnkObjConstr.newTree(typ)
  for field in fields:
    fromObj.add newAssignment(
      newDotExpr(ident"result", field.name), newDotExpr(obj, field.name)
    )
    toObj.add newColonExpr(field.name, newDotExpr(r, field.name))
  result.add newProc(
    postfix(ident"toTrieRecord", "*"), [recordType, newIdentDefs(obj, typ)], fromObj
  )
  result.add newProc(
    postfix(ident"toObject", "*"), [typ, newIdentDefs(r, recordType)], toObj
  )
  # Several subtrees above are shared between procs. The compiler rewrites
  # nodes in place while checking them, so give every use its own copy.
  result = result.copyNimTree
