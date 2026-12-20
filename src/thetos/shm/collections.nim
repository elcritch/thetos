## Read-only, typed collection snapshots for processes with compatible layouts.
## Backing bytes and size must stay fixed until the last reader releases its view.
## The image contains values and byte offsets. Nim ownership stays process-local.
##
## See `docs/shared_memory.md` for the supported types and publication contract.

when defined(nimony):
  {.error: "thetos/shm/collections requires Nim 2".}
when cpuEndian != littleEndian:
  {.error: "thetos/shm/collections requires a little-endian host".}

import std/[bitops, enumutils, importutils, macros, options, typetraits]
when defined(windows):
  import std/winlean
else:
  import std/posix

import
  ../[
    box, flexstr, flexvec, immstr, immvec, orderedmap, sortedmap, sortedset, triemap,
    trieset, trievec,
  ]
from ../private/core import keyHash, raiseIndex, raiseKeyError
import ./vecsnapshot {.all.}

const
  imageMagic = "TSHM"
  imageVersion = 2'u32
  imageHeaderSize = 24
  wordSize = sizeof(uint64)

type
  Snapshot*[T] = object
    ## A read-only view of a value. Copies and nested views share the mapping.
    ## A default collection view is empty.
    mapping: Box[Mapping]
    span: Span

  Span = object
    start, stop: int # half-open byte range, relative to the mapping start

  ValueView = object
    data: Bytes
    span: Span

  IndexView = object
    value: ValueView
    count, width, slots, payloadStart: int

  Vector = TrieVec | FlexVec | FlexDeque | ImmVec | seq | array
  Map = TrieMap | OrderedMap | SortedMap
  Set = TrieSet | SortedSet
  Collection = Vector | Map | Set
  Hashed = TrieMap | OrderedMap | TrieSet

when defined(windows):
  type SnapshotFile = Handle
else:
  type SnapshotFile = cint

proc mappedBytes(mapping: Mapping): Bytes {.inline.} =
  privateAccess(Mapping)
  mapping.data

proc mappedSize(mapping: Mapping): int {.inline.} =
  privateAccess(Mapping)
  mapping.size

template itemType(T: typedesc): typedesc =
  typeof(items(default(T)), typeOfIter)

template keyType(T: typedesc): typedesc =
  typeof(keys(default(T)), typeOfIter)

template valueType(T: typedesc): typedesc =
  typeof(values(default(T)), typeOfIter)

template optionType(T: typedesc): typedesc =
  typeof(get(default(T)))

macro checkPlainObject(T: typedesc): untyped =
  let typ = T.getTypeInst()[1].getTypeImpl()
  if typ.kind != nnkObjectTy or typ[1].kind != nnkEmpty:
    error("snapshot objects must be final and have no parent", T)
  for field in typ[2]:
    if field.kind != nnkIdentDefs:
      error("snapshot objects cannot have variant fields", T)
  newEmptyNode()

template checkObject(T: typedesc) =
  checkPlainObject(T)
  static:
    doAssert supportsCopyMem(T), "snapshot objects must have trivial ownership"
    doAssert hasDefaultValue(T), "snapshot objects must have a valid default"

func mixLayout(hash: var uint64, number: uint64) =
  for shift in countup(0, 56, 8):
    hash = (hash xor ((number shr shift) and 255)) * 1099511628211'u64

func mixLayout(hash: var uint64, text: string) =
  hash.mixLayout(uint64(text.len))
  for ch in text:
    hash = (hash xor uint64(ch)) * 1099511628211'u64

func layoutKind[T](_: typedesc[T]): string =
  # These tags describe the encoded type. Nim's name(T) can depend on which
  # spelling of a transparent alias first instantiated a generic.
  when T is TrieVec:
    "TrieVec"
  elif T is FlexVec:
    "FlexVec"
  elif T is FlexDeque:
    "FlexDeque"
  elif T is ImmVec:
    "ImmVec"
  elif T is TrieMap:
    "TrieMap"
  elif T is OrderedMap:
    "OrderedMap"
  elif T is SortedMap:
    "SortedMap"
  elif T is TrieSet:
    "TrieSet"
  elif T is SortedSet:
    "SortedSet"
  elif T is seq:
    "seq"
  elif T is array:
    "array"
  elif T is Option:
    "Option"
  elif T is range:
    "range"
  elif T is distinct:
    "distinct"
  elif T is OrdinalEnum:
    "enum"
  elif T is bool:
    "bool"
  elif T is char:
    "char"
  elif T is int:
    "int"
  elif T is uint:
    "uint"
  elif T is SomeSignedInt:
    "signed"
  elif T is SomeUnsignedInt:
    "unsigned"
  elif T is SomeFloat:
    "float"
  elif T is string:
    "string"
  elif T is ImmStr:
    "ImmStr"
  elif T is FlexStr:
    "FlexStr"
  elif T is tuple:
    "tuple"
  elif T is object:
    "object"
  else:
    {.error: "unsupported snapshot value type".}

func mixBound[T](hash: var uint64, value: T) =
  when T is float32:
    hash.mixLayout(uint64(cast[uint32](value)))
  elif T is float64:
    hash.mixLayout(cast[uint64](value))
  elif T is SomeSignedInt:
    hash.mixLayout(cast[uint64](int64(value)))
  elif T is SomeUnsignedInt:
    hash.mixLayout(uint64(value))
  else:
    hash.mixLayout(cast[uint64](int64(ord(value))))

func addLayout[T](hash: var uint64, _: typedesc[T]) =
  hash.mixLayout(layoutKind(T))
  hash.mixLayout(uint64(sizeof(T)))
  hash.mixLayout(uint64(alignof(T)))
  when T is Map:
    hash.addLayout(keyType(T))
    hash.addLayout(valueType(T))
  elif T is array:
    hash.mixLayout(uint64(len(T)))
    hash.addLayout(typeof(low(T)))
    hash.addLayout(itemType(T))
  elif T is Vector or T is Set:
    hash.addLayout(itemType(T))
  elif T is Option:
    hash.addLayout(optionType(T))
  elif T is range:
    hash.addLayout(rangeBase(T))
    hash.mixBound(rangeBase(T)(low(T)))
    hash.mixBound(rangeBase(T)(high(T)))
  elif T is distinct:
    static:
      doAssert supportsCopyMem(T), "snapshot distinct types must have trivial ownership"
    hash.addLayout(distinctBase(T))
  elif T is OrdinalEnum:
    hash.mixBound(low(T))
    hash.mixBound(high(T))
    for member in low(T) .. high(T):
      hash.mixLayout(symbolName(member))
  elif T is ImmStr or T is FlexStr:
    discard
  elif T is tuple or T is object:
    when T is object:
      checkObject(T)
    var count = 0
    for field in fields(default(T)):
      inc count
    hash.mixLayout(uint64(count))
    for field, value in fieldPairs(default(T)):
      hash.mixLayout(field)
      hash.addLayout(typeof(value))

func snapshotLayoutHash*[T](_: typedesc[T], schema = 0'u64): uint64 =
  ## Returns the format and type fingerprint. Supply the same application
  ## schema hash to readers and writers when the schema has extra constraints.
  const layout = block:
    var hash = 14695981039346656037'u64
    hash.mixLayout("thetos collections")
    hash.mixLayout(uint64(imageVersion))
    hash.mixLayout(uint64(sizeof(int)))
    hash.mixLayout(uint64(sizeof(pointer)))
    hash.addLayout(T)
    hash
  result = layout
  result.mixLayout(schema)

proc grow(data: var seq[byte], size: int): int =
  result = data.len
  if size > high(int) - result:
    invalidSnapshot("snapshot exceeds the host address range")
  data.setLen(result + size)

proc store[T](data: var seq[byte], offset: int, value: T) =
  copyMem(addr data[offset], addr value, sizeof(T))

proc append[T](data: var seq[byte], value: T) =
  let offset = data.grow(sizeof(T))
  data.store(offset, value)

proc load[T](view: ValueView, offset: int, _: typedesc[T]): T =
  if offset < view.span.start or offset > view.span.stop - sizeof(T):
    invalidSnapshot("truncated snapshot value")
  copyMem(addr result, addr view.data[offset], sizeof(T))

proc word(view: ValueView, offset: int): int =
  let value = view.load(offset, uint64)
  if value > uint64(high(int)):
    invalidSnapshot("snapshot count or offset exceeds the host address range")
  int(value)

proc slotCount(count: int): int =
  if count < 2:
    return count * 2
  let shift = fastLog2(uint(count - 1)) + 2
  if shift >= sizeof(int) * 8 - 1:
    invalidSnapshot("snapshot index exceeds the host address range")
  1 shl shift

proc indexBytes(count, width, slots: int): int =
  let maxWords = high(int) div wordSize - 1
  if slots > maxWords or count > (maxWords - slots) div width:
    invalidSnapshot("snapshot index exceeds the host address range")
  (1 + count * width + slots) * wordSize

proc readIndex(view: ValueView, width: int, hashed = false): IndexView =
  let count = view.word(view.span.start)
  let slots =
    if hashed:
      slotCount(count)
    else:
      0
  let size = indexBytes(count, width, slots)
  if size > view.span.stop - view.span.start:
    invalidSnapshot("truncated snapshot index")
  result = IndexView(
    value: view,
    count: count,
    width: width,
    slots: slots,
    payloadStart: view.span.start + size,
  )
  if count == 0 and result.payloadStart != view.span.stop:
    invalidSnapshot("invalid empty collection span")

proc readCollectionIndex[T: Collection](view: ValueView, _: typedesc[T]): IndexView =
  const width = when T is Map: 2 else: 1
  result = view.readIndex(width, T is Hashed)
  when T is array:
    if result.count != len(T):
      invalidSnapshot("snapshot array length differs from its type")

proc wordOffset(index: IndexView, i: int): int {.inline.} =
  index.value.span.start + (1 + i) * wordSize

proc entry(index: IndexView, i: int): ValueView =
  let view = index.value
  let start = view.word(index.wordOffset(i))
  let stop =
    if i + 1 == index.count * index.width:
      view.span.stop
    else:
      view.word(index.wordOffset(i + 1))
  if start < index.payloadStart or stop < start or stop > view.span.stop:
    invalidSnapshot("snapshot offset leaves its collection payload")
  ValueView(data: view.data, span: Span(start: start, stop: stop))

proc startIndex(data: var seq[byte], count, width, slots: int): int =
  result = data.grow(indexBytes(count, width, slots))
  data.store(result, uint64(count))

proc startEntry(data: var seq[byte], index, i: int) =
  data.store(index + (1 + i) * wordSize, uint64(data.len))

proc occupied(data: openArray[byte], offset: int): bool {.inline.} =
  var entry: uint64
  copyMem(addr entry, addr data[offset], wordSize)
  entry != 0

proc addSlot(data: var seq[byte], index, count, width, slots, i: int, hash: uint64) =
  let table = index + (1 + count * width) * wordSize
  # Nonempty hash tables have a power-of-two slot count.
  let mask = uint64(slots) - 1'u64
  var slot = hash and mask
  while data.occupied(table + int(slot) * wordSize):
    slot = (slot + 1'u64) and mask
  data.store(table + int(slot) * wordSize, uint64(i + 1))

proc encode[T](data: var seq[byte], value: T) =
  when T is Map:
    let count = value.len
    let slots =
      when T is Hashed:
        slotCount(count)
      else:
        0
    let index = data.startIndex(count, 2, slots)
    var i = 0
    for key, item in value:
      data.startEntry(index, i * 2)
      data.encode(key)
      data.startEntry(index, i * 2 + 1)
      data.encode(item)
      when T is Hashed:
        data.addSlot(index, count, 2, slots, i, keyHash(key))
      inc i
  elif T is Vector or T is Set:
    let count = value.len
    let slots =
      when T is Hashed:
        slotCount(count)
      else:
        0
    let index = data.startIndex(count, 1, slots)
    var i = 0
    for item in value:
      data.startEntry(index, i)
      data.encode(item)
      when T is Hashed:
        data.addSlot(index, count, 1, slots, i, keyHash(item))
      inc i
  elif T is Option:
    data.append(uint8(value.isSome))
    if value.isSome:
      data.encode(value.get)
  elif T is range:
    data.encode(rangeBase(T)(value))
  elif T is distinct:
    data.encode(distinctBase(T)(value))
  elif T is OrdinalEnum:
    data.append(int64(ord(value)))
  elif T is bool:
    data.append(uint8(value))
  elif T is SomeNumber or T is char:
    data.append(value)
  elif T is string:
    if value.len != 0:
      let offset = data.grow(value.len)
      copyMem(addr data[offset], addr value[0], value.len)
  elif T is ImmStr or T is FlexStr:
    data.encode($value)
  elif T is tuple or T is object:
    when T is object:
      checkObject(T)
    var count = 0
    for field in fields(value):
      inc count
    let index = data.startIndex(count, 1, 0)
    var i = 0
    for field in fields(value):
      data.startEntry(index, i)
      data.encode(field)
      inc i
  else:
    {.error: "unsupported snapshot value type".}

proc decode[T](view: ValueView, _: typedesc[T]): T =
  when T is Map:
    let index = view.readCollectionIndex(T)
    for i in 0 ..< index.count:
      let key = index.entry(i * 2).decode(keyType(T))
      let value = index.entry(i * 2 + 1).decode(valueType(T))
      result[key] = value
  elif T is Vector or T is Set:
    let index = view.readCollectionIndex(T)
    type Item = itemType(T)
    when T is array:
      var i = 0
      for item in mitems(result):
        item = index.entry(i).decode(Item)
        inc i
    elif T is ImmVec:
      var items: seq[Item]
      for i in 0 ..< index.count:
        items.add(index.entry(i).decode(Item))
      result = toImmVec(items)
    else:
      for i in 0 ..< index.count:
        let item = index.entry(i).decode(Item)
        when T is Set:
          result.incl(item)
        else:
          result.add(item)
  elif T is Option:
    let tag = view.load(view.span.start, uint8)
    if tag == 1:
      var body = view
      inc body.span.start
      result = some(body.decode(optionType(T)))
    elif tag != 0 or view.span.stop - view.span.start != 1:
      invalidSnapshot("invalid snapshot option")
  elif T is range:
    let value = view.decode(rangeBase(T))
    if not (value >= rangeBase(T)(low(T)) and value <= rangeBase(T)(high(T))):
      invalidSnapshot("snapshot scalar is outside its range")
    result = T(value)
  elif T is distinct:
    result = T(view.decode(distinctBase(T)))
  elif T is OrdinalEnum:
    if view.span.stop - view.span.start != sizeof(int64):
      invalidSnapshot("invalid snapshot enum size")
    let value = view.load(view.span.start, int64)
    if value < int64(ord(low(T))) or value > int64(ord(high(T))):
      invalidSnapshot("snapshot enum is outside its range")
    result = T(value)
  elif T is bool:
    if view.span.stop - view.span.start != sizeof(uint8):
      invalidSnapshot("invalid snapshot bool size")
    let value = view.load(view.span.start, uint8)
    if value > 1:
      invalidSnapshot("invalid snapshot bool")
    result = value != 0
  elif T is SomeNumber or T is char:
    if view.span.stop - view.span.start != sizeof(T):
      invalidSnapshot("invalid snapshot scalar size")
    result = view.load(view.span.start, T)
  elif T is string:
    let size = view.span.stop - view.span.start
    result = newString(size)
    if size != 0:
      copyMem(addr result[0], addr view.data[view.span.start], size)
  elif T is ImmStr:
    result = toImmStr(view.decode(string))
  elif T is FlexStr:
    result = toFlexStr(view.decode(string))
  elif T is tuple or T is object:
    when T is object:
      checkObject(T)
    let index = view.readIndex(1)
    var count = 0
    for field in fields(result):
      inc count
    if count != index.count:
      invalidSnapshot("snapshot field count differs from its type")
    var i = 0
    for field in fields(result):
      field = index.entry(i).decode(typeof(field))
      inc i
  else:
    {.error: "unsupported snapshot value type".}

proc makeImage[T](value: T, schema: uint64): seq[byte] =
  let fingerprint = snapshotLayoutHash(T, schema)
  result = newSeq[byte](imageHeaderSize)
  # Pin the source before encoding it or invoking a user hash.
  let keep = `=dup`(value)
  result.encode(keep)
  copyMem(addr result[0], imageMagic.cstring, imageMagic.len)
  result.store(4, imageVersion)
  result.store(8, fingerprint)
  result.store(16, uint64(result.len))

proc imageSize(data: Bytes, fingerprint: uint64): int =
  let header = ValueView(data: data, span: Span(stop: imageHeaderSize))
  for i, ch in imageMagic:
    if data[i] != byte(ch):
      invalidSnapshot("invalid collection snapshot magic")
  if header.load(4, uint32) != imageVersion:
    invalidSnapshot("unsupported collection snapshot version")
  if header.load(8, uint64) != fingerprint:
    invalidSnapshot("collection snapshot layout fingerprint differs")
  result = header.word(16)
  if result < imageHeaderSize:
    invalidSnapshot("invalid collection snapshot length")

proc borrowedView[T](snapshot: Snapshot[T]): ValueView {.inline.} =
  ValueView(data: mappedBytes(snapshot.mapping.unsafeGet), span: snapshot.span)

proc initView[T](mapping: sink Mapping, _: typedesc[T]): Snapshot[T] =
  let span = Span(start: imageHeaderSize, stop: mapping.mappedSize)
  when T is Collection:
    let view = ValueView(data: mapping.mappedBytes, span: span)
    discard view.readCollectionIndex(T)
  Snapshot[T](mapping: box(mapping), span: span)

proc subview[T](mapping: Box[Mapping], child: ValueView, _: typedesc[T]): Snapshot[T] =
  when T is array:
    discard child.readCollectionIndex(T)
  Snapshot[T](mapping: mapping, span: child.span)

proc writeSnapshot*[T](file: SnapshotFile, value: T, schema = 0'u64) =
  ## Writes to a fresh, empty, exclusively held file or POSIX shared-memory
  ## descriptor. The handle is borrowed and its position is preserved.
  let data = makeImage(value, schema)
  let bytes = cast[Bytes](addr data[0])
  when defined(windows):
    writeSnapshotFile(file):
      writeAll(file, bytes, data.len)
  else:
    if uint64(data.len) > uint64(high(Off)):
      invalidSnapshot("collection snapshot exceeds the host file range")
    writeSnapshotDestination(file, data.len):
      copyMem(mapping.mappedBytes, bytes, data.len)
    do:
      writeAllAt(file, bytes, data.len, 0)

when defined(windows):
  proc openMapping[T](
      mapping: Handle, available: int64, _: typedesc[T], schema: uint64
  ): Snapshot[T] =
    let header = mapView(mapping, imageHeaderSize, FILE_MAP_READ)
    let size = imageSize(header.mappedBytes, snapshotLayoutHash(T, schema))
    if int64(size) > available:
      invalidSnapshot("truncated collection snapshot")
    initView(mapView(mapping, size, FILE_MAP_READ), T)

  proc createSnapshotMapping*[T](value: T, name = "", schema = 0'u64): Handle =
    ## Returns an owned, read-only pagefile mapping handle. Close it with
    ## `CloseHandle`. A named mapping must use a fresh name.
    let data = makeImage(value, schema)
    vecsnapshot.createSnapshotMapping(data.len, name):
      copyMem(view.mappedBytes, addr data[0], data.len)

  proc openSnapshotMapping*[T](
      mapping: Handle, _: typedesc[T], schema = 0'u64
  ): Snapshot[T] =
    ## Borrows an immutable mapping handle. The view can outlive the handle.
    openMapping(mapping, high(int64), T, schema)

  proc openSnapshotMapping*[T](
      name: string, _: typedesc[T], schema = 0'u64
  ): Snapshot[T] =
    ## Opens an immutable mapping by name with read-only access.
    withNamedSnapshotMapping(name):
      openSnapshotMapping(mapping, T, schema)

proc openSnapshot*[T](file: SnapshotFile, _: typedesc[T], schema = 0'u64): Snapshot[T] =
  ## Maps an immutable image after checking its header, layout and extent.
  ## The file handle is borrowed and can be closed after opening the view.
  ## Invalid headers and data raise `ValueError`. OS failures raise `OSError`.
  when defined(windows):
    openSnapshotFile(file, imageHeaderSize):
      openMapping(mapping, available, T, schema)
  else:
    let available = backingStat(file).st_size
    if available < Off(imageHeaderSize):
      invalidSnapshot("truncated collection snapshot header")
    let header = mapBytes(file, imageHeaderSize, PROT_READ)
    let size = imageSize(header.mappedBytes, snapshotLayoutHash(T, schema))
    if uint64(size) > uint64(available):
      invalidSnapshot("truncated collection snapshot")
    initView(mapBytes(file, size, PROT_READ), T)

proc toValue*[T](snapshot: Snapshot[T]): T =
  ## Materializes this value as an ordinary process-local value of type `T`.
  ## A default snapshot returns the default value of its type, if it has one.
  let keep = `=dup`(snapshot)
  if keep.mapping.isEmpty:
    when hasDefaultValue(T):
      return default(T)
    else:
      invalidSnapshot("empty snapshot has no default value")
  keep.borrowedView.decode(T)

proc len*[T: Collection](snapshot: Snapshot[T]): int =
  ## Returns the number of items, keys or pairs.
  if snapshot.mapping.isEmpty:
    0
  else:
    snapshot.borrowedView.readCollectionIndex(T).count

proc viewAt*[T: Vector](snapshot: Snapshot[T], i: int): auto =
  ## Returns a mapped subview at the zero-based position `i`.
  if snapshot.mapping.isEmpty:
    raiseIndex(i, 0)
  let index = snapshot.borrowedView.readCollectionIndex(T)
  if i < 0 or i >= index.count:
    raiseIndex(i, index.count)
  subview(snapshot.mapping, index.entry(i), itemType(T))

proc `[]`*[T: Vector](snapshot: Snapshot[T], i: int): auto =
  ## Reads an element at the zero-based position `i`.
  snapshot.viewAt(i).toValue

proc locate[K](index: IndexView, key: K, sorted: static bool): int =
  mixin `==`, `<`
  when sorted:
    var low = 0
    var high = index.count
    while low < high:
      let mid = low + (high - low) div 2
      let candidate = index.entry(mid * index.width).decode(K)
      if candidate < key:
        low = mid + 1
      elif key < candidate:
        high = mid
      else:
        return mid
  else:
    if index.slots != 0:
      let mask = uint64(index.slots) - 1'u64
      let table = index.count * index.width
      var slot = keyHash(key) and mask
      for probe in 0 ..< index.slots:
        let i = index.value.word(index.wordOffset(table + int(slot)))
        if i == 0:
          return -1
        if i > index.count:
          invalidSnapshot("snapshot hash slot refers to an invalid entry")
        if index.entry((i - 1) * index.width).decode(K) == key:
          return i - 1
        slot = (slot + 1'u64) and mask
      invalidSnapshot("snapshot hash index has no empty slot")
  -1

proc findKey[T: Map](snapshot: Snapshot[T], key: keyType(T)): int =
  if snapshot.mapping.isEmpty:
    return -1
  snapshot.borrowedView.readCollectionIndex(T).locate(key, T is SortedMap)

proc contains*[T: Map](snapshot: Snapshot[T], key: keyType(T)): bool =
  ## Checks for a key without decoding its value.
  let keep = `=dup`(snapshot)
  keep.findKey(key) >= 0

proc contains*[T: Set](snapshot: Snapshot[T], item: itemType(T)): bool =
  ## Checks whether an element is present in the mapped set.
  let keep = `=dup`(snapshot)
  not keep.mapping.isEmpty and
    keep.borrowedView.readCollectionIndex(T).locate(item, T is SortedSet) >= 0

proc viewAt*[T: Map](snapshot: Snapshot[T], key: keyType(T)): auto =
  ## Returns a mapped subview for the key. Raises `KeyError` when it is missing.
  let keep = `=dup`(snapshot)
  let i = keep.findKey(key)
  if i < 0:
    raiseKeyError(key)
  let child = keep.borrowedView.readCollectionIndex(T).entry(i * 2 + 1)
  subview(keep.mapping, child, valueType(T))

proc `[]`*[T: Map](snapshot: Snapshot[T], key: keyType(T)): auto =
  ## Reads the value for a key. Raises `KeyError` when the key is missing.
  snapshot.viewAt(key).toValue

iterator items*[T: Vector | Set](snapshot: Snapshot[T]): auto =
  ## Reads elements in the original collection's iteration order.
  let keep = `=dup`(snapshot)
  if not keep.mapping.isEmpty:
    let index = keep.borrowedView.readCollectionIndex(T)
    for i in 0 ..< index.count:
      yield index.entry(i).decode(itemType(T))

iterator pairs*[T: Vector](snapshot: Snapshot[T]): auto =
  ## Reads zero-based positions and values in vector order.
  var i = 0
  for item in snapshot:
    yield (i, item)
    inc i

iterator pairs*[T: Map](snapshot: Snapshot[T]): auto =
  ## Reads pairs in the original map's iteration order.
  let keep = `=dup`(snapshot)
  if not keep.mapping.isEmpty:
    let index = keep.borrowedView.readCollectionIndex(T)
    for i in 0 ..< index.count:
      yield (
        index.entry(i * 2).decode(keyType(T)),
        index.entry(i * 2 + 1).decode(valueType(T)),
      )

iterator keys*[T: Map](snapshot: Snapshot[T]): auto =
  ## Reads keys without materializing values.
  let keep = `=dup`(snapshot)
  if not keep.mapping.isEmpty:
    let index = keep.borrowedView.readCollectionIndex(T)
    for i in 0 ..< index.count:
      yield index.entry(i * 2).decode(keyType(T))
