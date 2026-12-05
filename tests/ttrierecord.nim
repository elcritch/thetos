import std/[unittest, hashes, sets]
import thetos/[trierecord, trievec]
import ./fixtures/trierecordtypes

type
  Level = enum
    low
    high

  Tracked = object ## Counts copies, to check `withValue` borrows.
    id: int

  Config = object
    name: string
    retries: int = 3
    level: Level = high
    limits: TrieVec[int]
    ratio {.used.}: float = 0.5
    payload: Tracked

  Counter = object
    len: int # shadows the record's `len` for this type
    hits: int

  Tagged = object
    field: string # the name the case object's discriminator would take
    field2: int

  NoEq = object
    callback: proc(x: int): int {.nimcall.}

  Mapped = object
    map: int # the name of `TrieRecord`'s own field
    keys: string

  Inferred = object
    retries = 3
    label = "x"

  Bounded = object
    size: range[1 .. 3] = 2
    label: string

  Quoted = object
    `type`: string
    `end`: int

  Compared = object
    number: int
    onCompare: proc()

  Observed = object
    first, second: Compared

  Hashed = object
    hash: string

  Converted = object
    toObject: int

  Conditional = object
    first: int
    when sizeof(int) > 0:
      second: string

  Undeclared = object
    x: int

  MissingDefault = object
    size: range[1 .. 3]

  Variant = object
    case kind: bool
    of true:
      a: int
    of false:
      b: string

var trackedCopies = 0

proc `=copy`(dst: var Tracked, src: Tracked) =
  inc trackedCopies
  dst.id = src.id

proc `=dup`(src: Tracked): Tracked =
  inc trackedCopies
  Tracked(id: src.id)

proc default(T: typedesc[Tracked]): Tracked =
  Tracked(id: 7)

proc `==`(a, b: Compared): bool =
  result = a.number == b.number
  if a.onCompare != nil:
    a.onCompare()
  if b.onCompare != nil:
    b.onCompare()

declareTrieRecord(Config)
declareTrieRecord(Counter)
declareTrieRecord(Tagged)
declareTrieRecord(NoEq)
declareTrieRecord(Mapped)
declareTrieRecord(Inferred)
declareTrieRecord(Bounded)
declareTrieRecord(Quoted)
declareTrieRecord(Observed)

proc fieldSet[T](r: TrieRecord[T]): auto =
  var fields: seq[trieRecordKey(T)]
  for f in r.keys:
    fields.add f
  fields.toHashSet

suite "TrieRecord":
  test "fields read their defaults until set":
    let r = initTrieRecord[Config]()
    check r.len == 0
    check r.name == ""
    check r.retries == 3
    check r.level == high
    check r.limits.len == 0
    check r.ratio == 0.5
    check default(Tracked).id == 7 and r.payload.id == 0
    check default(TrieRecord[Config]) == r

  test "setters record which fields were set, defaults included":
    var r = initTrieRecord[Config]()
    r.name = "prod"
    r.retries = 3 # the default, but still set
    check r.len == 2
    check ConfigField.name in r and ConfigField.retries in r
    check ConfigField.level notin r
    check r.retries == 3

  test "del unsets a field":
    var r = initTrieRecord[Config]().copyWith(name = "a", retries = 9)
    r.del(ConfigField.retries)
    check r.retries == 3 and r.name == "a" and r.len == 1
    check ConfigField.retries notin r

  test "getters and setters do not raise":
    proc touch(r: var TrieRecord[Config]): string {.raises: [].} =
      r.retries = r.retries + 1
      r.name

    var r = initTrieRecord[Config]().copyWith(name = "n")
    check touch(r) == "n" and r.retries == 4

  test "copies are independent":
    var a = initTrieRecord[Config]()
    a.name = "a"
    let b = a
    a.name = "changed"
    a.limits = toTrieVec([1, 2])
    check b.name == "a" and b.limits.len == 0
    check a.name == "changed" and a.limits.len == 2

  test "copyWith":
    let a = initTrieRecord[Config]().copyWith(name = "a")
    let b = a.copyWith(retries = 5, level = low)
    check a.retries == 3 and a.level == high
    check b.name == "a" and b.retries == 5 and b.level == low

  test "round trips through the object":
    let obj =
      Config(name: "x", retries: 1, level: low, limits: toTrieVec([4]), ratio: 0.5)
    let r = toTrieRecord(obj)
    check r.len == 6 # every field is set
    check r.toObject == obj
    check toTrieRecord(Config()) == initTrieRecord[Config]()
    check $r == $obj

  test "== compares values: a set default equals an unset field":
    let a = initTrieRecord[Config]().copyWith(name = "x")
    let b = a.copyWith(retries = 3, level = high)
    check a == b and b == a
    check hash(a) == hash(b)
    check not sameEntries(a, b)
    check b != a.copyWith(retries = 4)
    check a.copyWith(retries = 4) == b.copyWith(retries = 4)
    var s = initHashSet[TrieRecord[Config]]()
    s.incl a
    check b in s and a.copyWith(retries = 4) notin s
    check toTrieRecord(Config(name: "x")) == a

  test "changes skips setting or unsetting a default":
    let a = initTrieRecord[Config]().copyWith(name = "a", retries = 1)
    let b = a.copyWith(retries = 2, level = low, ratio = 0.5)
    var changed: seq[ConfigField]
    for f in changes(a, b):
      changed.add f
    check changed.toHashSet == [ConfigField.retries, ConfigField.level].toHashSet
    var entries: seq[(ConfigField, DiffKind)]
    for e in entryChanges(a, b):
      entries.add e
    check entries.toHashSet == [
      (ConfigField.retries, dkChanged),
      (ConfigField.level, dkAdded),
      (ConfigField.ratio, dkAdded),
    ].toHashSet

  test "sameEntries compares snapshots even if field equality updates a record":
    let one = Compared(number: 1)
    let two = Compared(number: 2)
    var b = initTrieRecord[Observed]().copyWith(first = one, second = two)
    proc updateComparedRecord() =
      b.first = Compared(number: 3)
      b.second = Compared(number: 4)

    let a = initTrieRecord[Observed]().copyWith(
        first = Compared(number: 1, onCompare: updateComparedRecord), second = two
      )
    check sameEntries(a, b)
    check b.first.number == 3 and b.second.number == 4

  test "merge applies the fields the second record set":
    let defaults = initTrieRecord[Config]().copyWith(name = "base", retries = 5)
    let file = initTrieRecord[Config]().copyWith(level = low)
    let cli = initTrieRecord[Config]().copyWith(retries = 3) # reset to default
    let merged = defaults.merge(file).merge(cli)
    check merged.name == "base" and merged.level == low and merged.retries == 3
    check merged.fieldSet ==
      [ConfigField.name, ConfigField.retries, ConfigField.level].toHashSet

  test "keys":
    let r = initTrieRecord[Config]().copyWith(name = "a", retries = 3)
    check r.fieldSet == [ConfigField.name, ConfigField.retries].toHashSet

  test "withValue borrows a set field without copying":
    var r = initTrieRecord[Config]()
    r.payload = Tracked(id: 7)
    r.name = "n"
    trackedCopies = 0
    var id = 0
    r.withValue(payload, v):
      id = v.id
    check id == 7 and trackedCopies == 0
    var hits: seq[string]
    r.withValue(name, v):
      hits.add v
    do:
      hits.add "no name"
    r.withValue(retries, v):
      hits.add $v
    do:
      hits.add "no retries"
    check hits == @["n", "no retries"]

  test "withValue keeps its value when the body updates the record":
    var r = initTrieRecord[Config]().copyWith(name = "old")
    r.withValue(name, v):
      r.name = "new"
      r.del(ConfigField.name)
      check v == "old"
    check ConfigField.name notin r

  test "withValue values are read-only":
    var r = initTrieRecord[Config]()
    template assignsThroughValue(): untyped =
      r.withValue(payload, v):
        v.id = 3

    check not compiles(assignsThroughValue())

  test "accessor helpers cannot bypass copy-on-write or field types":
    var r = initTrieRecord[Config]()
    check not compiles(trierecord.trieRecordFind(r, ConfigField.name))
    check not compiles(
      trierecord.trieRecordStore(r, ConfigField.name, ConfigFieldValue())
    )

  test "field enum":
    check sizeof(ConfigField) == 1
    check ord(high(ConfigField)) == 5
    check $ConfigField.retries == "retries"

  test "a field named like a record proc":
    var c = initTrieRecord[Counter]()
    c.len = 10
    c.hits = 2
    check c.len == 10 # the field, not the number of set fields
    check c.toObject == Counter(len: 10, hits: 2)

  test "fields named like the discriminator":
    var t = initTrieRecord[Tagged]()
    t.field = "f"
    t.field2 = 2
    check t.toObject == Tagged(field: "f", field2: 2)
    check TaggedField.field in t

  test "fields named like TrieRecord's own field and procs":
    var m = initTrieRecord[Mapped]()
    m.map = 3
    m.keys = "k"
    check m.map == 3 and m.keys == "k"
    check m.toObject == Mapped(map: 3, keys: "k")
    check toTrieRecord(Mapped(map: 4)).map == 4
    check initTrieRecord[Mapped]().copyWith(map = 5, keys = "j").map == 5

  test "fields with inferred types":
    var r = initTrieRecord[Inferred]()
    check r.retries == 3 and r.label == "x"
    r.retries = 4
    check r.toObject == Inferred(retries: 4, label: "x")

  test "the first field can require initialization":
    var r = initTrieRecord[Bounded]()
    check r.size == 2
    r.size = 3
    r.label = "sized"
    check r.toObject == Bounded(size: 3, label: "sized")
    let unset = initTrieRecord[Bounded]()
    let explicitDefault = unset.copyWith(size = 2)
    check unset == explicitDefault
    check hash(unset) == hash(explicitDefault)

  test "copyWith accepts quoted field names":
    let r = initTrieRecord[Quoted]().copyWith(`type` = "example", `end` = 7)
    check r.toObject == Quoted(`type`: "example", `end`: 7)

  test "fields without == are stored and never equal their default":
    proc twice(x: int): int =
      x * 2

    var r = initTrieRecord[NoEq]()
    r.callback = twice
    check (r.callback)(3) == 6
    check NoEqField.callback in r

  test "types from another module":
    var r = initTrieRecord[Account]()
    check r.tags == @["new"] and r.secretOf == 7
    r.id = 3
    r.owner = "ann"
    r.tags = @["new"]
    check r.len == 3
    check r == initTrieRecord[Account]().copyWith(id = 3, owner = "ann")
    let s = r.withSecret(1)
    check s.secretOf == 1 and r.secretOf == 7
    check s.toObject.id == 3
    check AccountField.secret in s
    check not compiles(r.secret)
    var owner = ""
    r.withValue(owner, v):
      owner = v
    check owner == "ann"
    template readsSecret(): untyped =
      s.withValue(secret, v):
        discard v

    check not compiles(readsSecret())

  test "rejected types":
    check not compiles(declareTrieRecord(Opaque)) # `hidden` is private there
    check not compiles(declareTrieRecord(int))
    check not compiles(declareTrieRecord(Variant))
    check not compiles(declareTrieRecord(Conditional))
    check not compiles(declareTrieRecord(Hashed))
    check not compiles(declareTrieRecord(Converted))
    check not compiles(declareTrieRecord(MissingDefault))
    check not compiles(declareTrieRecord(ref Config))
    check not compiles(initTrieRecord[Undeclared]().len)
