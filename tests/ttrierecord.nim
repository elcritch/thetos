import std/[unittest, hashes, sets]
import thetos/[trierecord, trievec]
import ./fixtures/trierecordtypes

type
  Level = enum
    low
    high

  Config = object
    name: string
    retries: int = 3
    level: Level = high
    limits: TrieVec[int]
    ratio {.used.}: float = 0.5

  Counter = object
    len: int # shadows the record's `len` for this type
    hits: int

  NoEq = object
    callback: proc(x: int): int {.nimcall.}

  Undeclared = object
    x: int

  Variant = object
    case kind: bool
    of true:
      a: int
    of false:
      b: string

declareTrieRecord(Config)
declareTrieRecord(Counter)
declareTrieRecord(NoEq)

suite "TrieRecord":
  test "fields read their defaults until set":
    let r = initTrieRecord[Config]()
    check r.len == 0
    check r.name == ""
    check r.retries == 3
    check r.level == high
    check r.limits.len == 0
    check r.ratio == 0.5
    check default(TrieRecord[Config]) == r

  test "setters store only fields that differ from their defaults":
    var r = initTrieRecord[Config]()
    r.name = "prod"
    r.retries = 5
    check r.len == 2
    check ConfigField.name in r and ConfigField.retries in r
    check ConfigField.level notin r
    r.retries = 3 # back to the default: removed
    check r.len == 1 and ConfigField.retries notin r
    check r.retries == 3
    r.level = high
    check r.len == 1

  test "getters and setters do not raise":
    proc touch(r: var TrieRecord[Config]): string {.raises: [].} =
      r.retries = r.retries + 1
      r.name

    var r = toTrieRecord(Config(name: "n"))
    check touch(r) == "n" and r.retries == 4

  test "del resets a field":
    var r = toTrieRecord(Config(name: "a", retries: 9))
    r.del(ConfigField.retries)
    check r.retries == 3 and r.name == "a" and r.len == 1

  test "copies are independent":
    var a = initTrieRecord[Config]()
    a.name = "a"
    let b = a
    a.name = "changed"
    a.limits = toTrieVec([1, 2])
    check b.name == "a" and b.limits.len == 0
    check a.name == "changed" and a.limits.len == 2

  test "copyWith":
    let a = toTrieRecord(Config(name: "a"))
    let b = a.copyWith(retries = 5, level = low)
    check a.retries == 3 and a.level == high
    check b.name == "a" and b.retries == 5 and b.level == low

  test "round trips through the object":
    let obj = Config(name: "x", retries: 1, level: low, limits: toTrieVec([4]))
    let r = toTrieRecord(obj)
    check r.len == 4
    check r.toObject == obj
    check toTrieRecord(Config()).len == 0
    check $r == $obj

  test "equal fields make equal records and hashes":
    var a = initTrieRecord[Config]()
    a.name = "x"
    a.retries = 7
    var b = initTrieRecord[Config]()
    b.retries = 7
    b.name = "x"
    b.level = low
    b.level = high
    check a == b
    check hash(a) == hash(b)
    b.retries = 8
    check a != b
    var s = initHashSet[TrieRecord[Config]]()
    s.incl a
    check a in s and b notin s

  test "keys and changes":
    let a = toTrieRecord(Config(name: "a", retries: 1))
    let b = a.copyWith(retries = 2, level = low)
    var stored: seq[ConfigField]
    for k in b.keys:
      stored.add k
    check stored.toHashSet ==
      [ConfigField.name, ConfigField.retries, ConfigField.level].toHashSet
    var changed: seq[ConfigField]
    for k in changes(a, b):
      changed.add k
    check changed.toHashSet == [ConfigField.retries, ConfigField.level].toHashSet

  test "field enum and value type":
    check sizeof(ConfigField) == 1
    check ord(high(ConfigField)) == 4
    check $ConfigField.retries == "retries"

  test "a field named like a record proc":
    var c = initTrieRecord[Counter]()
    c.len = 10
    c.hits = 2
    check c.len == 10 # the field, not the number of stored fields
    check c.toObject == Counter(len: 10, hits: 2)

  test "fields without == are always stored":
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
    check r.len == 2
    let s = r.withSecret(1)
    check s.secretOf == 1 and r.secretOf == 7
    check s.toObject.id == 3
    check AccountField.secret in s
    check not compiles(r.secret)

  test "rejected types":
    check not compiles(declareTrieRecord(Opaque)) # `hidden` is private there
    check not compiles(declareTrieRecord(int))
    check not compiles(declareTrieRecord(Variant))
    check not compiles(declareTrieRecord(ref Config))
    check not compiles(initTrieRecord[Undeclared]().len)
