import std/[random, unittest]
import thetos/flashmap

const
  Width = 6
  RecordSize = flashRecordSize(Width)
  Capacity = 2048

type
  Value = array[Width, byte]

  Bank = object
    records: array[Capacity, array[RecordSize, byte]]
    used, limit, failAt, unreadable: int

proc erase(bank: var Bank) =
  for record in bank.records.mitems:
    for cell in record.mitems:
      cell = 0xff
  bank.used = 0
  bank.limit = Capacity
  bank.failAt = 0
  bank.unreadable = 0

proc read(ctx: pointer, id: uint32, data: var openArray[byte]): FlashStatus =
  let bank = cast[ptr Bank](ctx)
  if data.len != RecordSize or id == 0 or id > uint32(bank.used) or
      id == uint32(bank.unreadable):
    return FlashStatus.IoError
  for i in 0 ..< RecordSize:
    data[i] = bank.records[int(id) - 1][i]
  result = FlashStatus.Ok

proc append(ctx: pointer, data: openArray[byte], id: var uint32): FlashStatus =
  let bank = cast[ptr Bank](ctx)
  if bank.used >= bank.limit:
    return FlashStatus.NoSpace
  if data.len != RecordSize:
    return FlashStatus.IoError
  let index = bank.used
  for cell in bank.records[index]:
    if cell != 0xff:
      return FlashStatus.IoError
  inc bank.used
  if bank.used == bank.failAt:
    bank.records[index][0] = data[0] # Model a partially programmed record.
    return FlashStatus.IoError
  for i in 0 ..< RecordSize:
    bank.records[index][i] = data[i]
  id = uint32(bank.used)
  result = FlashStatus.Ok

proc open(bank: var Bank): FlashMap[Width] =
  initFlashMap[Width](addr bank, read, append)

func value(n: byte): Value =
  [n, 0x31, 0x7f, 0x99, 0xff, n]

proc checkValue(m: FlashMap[Width], root: FlashRoot, key: uint32, expected: Value) =
  var got: Value
  check m.get(root, key, got) == FlashStatus.Ok
  check got == expected

suite "FlashMap":
  test "edits append immutable records and preserve old roots across reopen":
    var bank: Bank
    bank.erase()
    let m = bank.open()
    var root: FlashRoot
    var got = value(7)
    check m.get(root, 0, got) == FlashStatus.NotFound
    check got == value(7)
    require m.put(root, 0x12345678, value(1)) == FlashStatus.Ok
    let first = root
    check bank.records[0][4 .. 7] == [0x78'u8, 0x56, 0x34, 0x12]
    require m.put(root, high(uint32), value(2)) == FlashStatus.Ok
    let both = root
    check bank.used == 3
    check m.put(root, high(uint32), value(2)) == FlashStatus.Ok
    check m.del(root, 0) == FlashStatus.Ok
    check bank.used == 3 and root == both
    require m.put(root, high(uint32), value(3)) == FlashStatus.Ok
    let reopened = bank.open()
    let restored = FlashRoot(uint32(root))
    checkValue(reopened, restored, high(uint32), value(3))
    checkValue(reopened, both, high(uint32), value(2))
    checkValue(reopened, first, 0x12345678, value(1))
    check reopened.get(first, high(uint32), got) == FlashStatus.NotFound
    check reopened.del(root, high(uint32)) == FlashStatus.Ok
    check root == first
    check reopened.del(root, 0x12345678) == FlashStatus.Ok
    check uint32(root) == 0
    check bank.used == 5

  test "a full or interrupted update leaves the last published root readable":
    var bank: Bank
    bank.erase()
    let m = bank.open()
    var root: FlashRoot
    require m.put(root, 0, value(1)) == FlashStatus.Ok
    require m.put(root, 1, value(2)) == FlashStatus.Ok
    let before = root
    bank.limit = bank.used + 1
    check m.put(root, 1, value(3)) == FlashStatus.NoSpace
    check root == before
    checkValue(m, root, 1, value(2))
    bank.limit = Capacity
    bank.failAt = bank.used + 2
    check m.put(root, 1, value(4)) == FlashStatus.IoError
    check root == before
    checkValue(m, root, 1, value(2))
    require m.put(root, 1, value(5)) == FlashStatus.Ok
    checkValue(m, root, 1, value(5))
    checkValue(m, before, 1, value(2))
    bank.unreadable = int(uint32(root))
    let current = root
    check m.del(root, 1) == FlashStatus.IoError
    check root == current

  test "collection reclaims obsolete versions and preserves shared live records":
    var source, destination: Bank
    source.erase()
    destination.erase()
    let src = source.open()
    let dst = destination.open()
    var root: FlashRoot
    require src.put(root, 0, value(1)) == FlashStatus.Ok
    require src.put(root, 1, value(2)) == FlashStatus.Ok
    let old = root
    for n in 3'u8 .. 10'u8:
      require src.put(root, 1, value(n)) == FlashStatus.Ok
    var roots = [old, root, old, FlashRoot(0)]
    let original = roots
    var short: array[1, FlashRoot]
    check collect(src, dst, roots, short) == FlashStatus.ScratchTooSmall
    check collect(src, src, roots, short) == FlashStatus.InvalidArgument
    check destination.used == 0 and roots == original
    var scratch: array[Capacity, FlashRoot]
    destination.limit = 4
    check collect(src, dst, roots, scratch) == FlashStatus.NoSpace
    check roots == original
    checkValue(src, roots[0], 1, value(2))
    checkValue(src, roots[1], 1, value(10))
    # Retry even with the unreachable tail from the first collection attempt.
    destination.limit = Capacity
    let partial = destination.used
    require collect(src, dst, roots, scratch) == FlashStatus.Ok
    check destination.used - partial == 5
    check roots[0] == roots[2] and uint32(roots[3]) == 0
    checkValue(src, original[1], 1, value(10))
    source.erase()
    for retained in roots[0 .. 2]:
      checkValue(dst, retained, 0, value(1))
    checkValue(dst, roots[0], 1, value(2))
    checkValue(dst, roots[1], 1, value(10))
    require dst.put(roots[1], 2, value(11)) == FlashStatus.Ok
    checkValue(dst, roots[1], 2, value(11))

  test "single-root collection handles all 32 branching bits without scratch RAM":
    var source, destination: Bank
    source.erase()
    destination.erase()
    let src = source.open()
    let dst = destination.open()
    var root: FlashRoot
    require src.put(root, 0, value(1)) == FlashStatus.Ok
    for bit in 0 ..< 32:
      require src.put(root, 1'u32 shl bit, value(byte(bit))) == FlashStatus.Ok
    let before = source.used
    require src.put(root, 0, value(2)) == FlashStatus.Ok
    check source.used - before == 33
    require collect(src, dst, root) == FlashStatus.Ok
    check destination.used == 65
    source.erase()
    checkValue(dst, root, 0, value(2))
    for bit in 0 ..< 32:
      checkValue(dst, root, 1'u32 shl bit, value(byte(bit)))
    require dst.del(root, 1) == FlashStatus.Ok
    var got: Value
    check dst.get(root, 1, got) == FlashStatus.NotFound
    checkValue(dst, root, 0, value(2))

  test "invalid record links fail before a root can be replaced":
    var source, destination: Bank
    source.erase()
    destination.erase()
    let src = source.open()
    let dst = destination.open()
    var root: FlashRoot
    require src.put(root, 0, value(1)) == FlashStatus.Ok
    require src.put(root, 1, value(2)) == FlashStatus.Ok
    let id = uint32(root)
    source.records[int(id) - 1][4] = byte(id) # Corrupt the left link into a cycle.
    var got: Value
    check src.get(root, 0, got) == FlashStatus.InvalidData
    check src.put(root, 0, value(3)) == FlashStatus.InvalidData
    check collect(src, dst, root) == FlashStatus.InvalidData
    check uint32(root) == id and destination.used == 0
    source.records[int(id) - 1][4] = 1
    source.records[0][4] = 1 # The key in the left leaf now belongs on the right.
    check src.get(root, 0, got) == FlashStatus.InvalidData
    check src.put(root, 0, value(3)) == FlashStatus.InvalidData
    check uint32(root) == id and source.used == 3

  test "deterministic edits agree with an in-memory model":
    var bank: Bank
    bank.erase()
    let m = bank.open()
    var root: FlashRoot
    var rand = initRand(4)
    var expected: array[64, int]
    for step in 1 .. 220:
      let selected = rand.rand(expected.high)
      let key = uint32(selected) * 0x04104104'u32
      if rand.rand(2) == 0:
        require m.del(root, key) == FlashStatus.Ok
        expected[selected] = 0
      else:
        require m.put(root, key, value(byte(step))) == FlashStatus.Ok
        expected[selected] = step
      for i, n in expected:
        let probe = uint32(i) * 0x04104104'u32
        var got: Value
        if n == 0:
          check m.get(root, probe, got) == FlashStatus.NotFound
        else:
          checkValue(m, root, probe, value(byte(n)))
