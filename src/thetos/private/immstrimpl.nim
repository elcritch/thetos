# Included by `thetos/immstr` and `thetos/local`; not a module.
# The including module imports hashing, Unicode, atomic and runtime helpers
# and declares `RcCount`, the type of each node's `rc`.

when not defined(nimony) and (defined(c) or defined(cpp) or defined(objc)):
  from system/ansi_c import c_memchr

type
  ImmStrNode = object
    rc*: RcCount # exported for the generic refcount helpers in core
    len: int
    hash: Atomic[Hash] ## cached on first use; 0 until then
    data: UncheckedArray[char] ## `len` bytes followed by a NUL terminator.

  ImmStr* = object
    ## Immutable string with O(1) copies. Holds bytes like `string`, so
    ## UTF-8 text works as usual. `default(ImmStr)` is the empty string.
    node: ptr ImmStrNode

template strBytes(n: ptr ImmStrNode): ptr UncheckedArray[char] =
  when defined(nimony):
    # Convert the address of the flexible array member to an element pointer.
    cast[ptr UncheckedArray[char]](addr n.data)
  else:
    addr n.data

proc `=destroy`*(s: ImmStr) =
  if s.node != nil and dropRef(s.node):
    freeRaw(s.node)

proc `=wasMoved`*(s: var ImmStr) =
  s.node = nil

proc `=dup`*(s: ImmStr): ImmStr =
  if s.node != nil:
    retain(s.node)
  when defined(nimony):
    result = ImmStr(node: s.node)
  else:
    result.node = s.node

proc `=copy`*(dst: var ImmStr, src: ImmStr) =
  if src.node != nil:
    retain(src.node)
  `=destroy`(dst)
  dst.node = src.node

proc newImmStrNode(len: int): ptr ImmStrNode =
  result = cast[ptr ImmStrNode](allocRawUninit(sizeof(ImmStrNode) + len + 1))
  initRc(result)
  result.len = len
  result.hash.store(0, moRelaxed)
  result.strBytes[len] = '\0'

proc toImmStr*(s: openArray[char]): ImmStr =
  ## Copies `s` (a `string` or any `openArray[char]`) into an `ImmStr`.
  if s.len == 0:
    return ImmStr()
  let n = newImmStrNode(s.len)
  copyMem(n.strBytes, unsafeAddr s[0], s.len)
  result = ImmStr(node: n)

func len*(s: ImmStr): int {.inline.} =
  ## Length in bytes. See `runeLen` for the number of UTF-8 code points.
  if s.node == nil: 0 else: s.node.len

proc high*(s: ImmStr): int {.inline.} =
  s.len - 1

proc low*(s: ImmStr): int {.inline.} =
  0

proc isEmpty*(s: ImmStr): bool {.inline.} =
  s.node == nil

template toOpenArray*(s: ImmStr): untyped =
  {.error: "ImmStr.toOpenArray was removed. Use items or copy the string with $.".}

proc `[]`*(s: ImmStr, i: Natural): char {.inline.} =
  ## Byte `i`.
  if cast[uint](i) >= uint(s.len):
    raiseIndex(i, s.len)
  s.node.strBytes[i]

proc `[]`*(s: ImmStr, i: BackwardsIndex): char {.inline.} =
  let index = s.len - int(i)
  when defined(nimony):
    if index < 0:
      raiseIndex(index, s.len)
    s[Natural(index)]
  else:
    s[index]

proc `[]`*[U, V: Ordinal](s: ImmStr, x: HSlice[U, V]): ImmStr =
  ## Bytes `x.a .. x.b` (`^i` allowed) as a new string. Keep slice bounds
  ## on UTF-8 code point boundaries.
  let a = (when U is BackwardsIndex: s.len - int(x.a) else: int(x.a))
  let b = (when V is BackwardsIndex: s.len - int(x.b) else: int(x.b))
  if b < a:
    return ImmStr()
  if a < 0 or a >= s.len:
    raiseIndex(a, s.len)
  if b >= s.len:
    raiseIndex(b, s.len)
  toImmStr(toOpenArray(s.node.strBytes, a, b))

func toCString*(s: ImmStr): cstring {.inline.} =
  ## Borrows a NUL-terminated C pointer. Keep `s` alive and treat the bytes as read-only.
  if s.node == nil:
    cstring("")
  else:
    cast[cstring](s.node.strBytes)

template borrowBytes(s: ImmStr): untyped =
  # For internal calls that read the bytes while the owner remains alive.
  system.toOpenArray(cast[ptr UncheckedArray[char]](toCString(s)), 0, s.len - 1)

proc `$`*(s: ImmStr): string =
  ## Copies the bytes into a Nim `string`.
  when defined(nimony):
    result = ""
    if s.len > 0:
      let dest = beginStore(result, s.len)
      copyMem(dest, s.node.strBytes, s.len)
      endStore(result)
  else:
    result = newString(s.len)
    if s.len > 0:
      copyMem(addr result[0], s.node.strBytes, s.len)

iterator items*(s: ImmStr): char =
  let keep = s # keep the bytes alive even if `s` is reassigned
  for i in 0 ..< keep.len:
    yield keep.node.strBytes[i]

iterator pairs*(s: ImmStr): (int, char) =
  let keep = s
  for i in 0 ..< keep.len:
    yield (i, keep.node.strBytes[i])

iterator runes*(s: ImmStr): Rune =
  ## The UTF-8 code points.
  let keep = s
  var i = 0
  while i < keep.len:
    var r: Rune
    fastRuneAt(borrowBytes(keep), i, r, true)
    yield r

proc runeLen*(s: ImmStr): int =
  ## Number of UTF-8 code points.
  runeLen(borrowBytes(s))

proc validateUtf8*(s: ImmStr): int =
  ## The byte index of the first invalid UTF-8 sequence, or -1 if `s` is
  ## valid UTF-8.
  validateUtf8(borrowBytes(s))

proc hash*(s: ImmStr): Hash =
  ## Computed on first use and cached. Equal to `hash` of the same `string`.
  if s.node == nil:
    return hash("")
  var h = s.node.hash.load(moRelaxed)
  if h == 0:
    # Threads that race here compute and store the same value.
    when defined(nimony):
      # Use the same byte mixing as Nimony's native strings.
      for i in 0 ..< s.node.len:
        h = h !& uint(s.node.strBytes[i])
      h = !$h
    else:
      h = hash(toOpenArray(s.node.strBytes, 0, s.node.len - 1))
    s.node.hash.store(h, moRelaxed)
  h

proc cmp*(a, b: ImmStr): int =
  if a.node == b.node:
    return 0
  let n = min(a.len, b.len)
  if n > 0:
    result = cmpMem(a.node.strBytes, b.node.strBytes, n)
    if result != 0:
      return
  result = cmp(a.len, b.len)

proc `==`*(a, b: ImmStr): bool =
  if a.node == b.node:
    return true
  if a.len != b.len:
    return false
  # Cached hashes can reject a match early, but never force a hash.
  let ha = a.node.hash.load(moRelaxed)
  let hb = b.node.hash.load(moRelaxed)
  if ha != 0 and hb != 0 and ha != hb:
    return false
  cmpMem(a.node.strBytes, b.node.strBytes, a.len) == 0

proc `==`*(a: ImmStr, b: openArray[char]): bool =
  if a.len != b.len:
    return false
  a.len == 0 or cmpMem(a.node.strBytes, unsafeAddr b[0], a.len) == 0

proc `==`*(a: openArray[char], b: ImmStr): bool {.inline.} =
  b == a

proc `<`*(a, b: ImmStr): bool {.inline.} =
  cmp(a, b) < 0

proc `<=`*(a, b: ImmStr): bool {.inline.} =
  cmp(a, b) <= 0

proc concat(a, b: openArray[char]): ImmStr =
  let total = a.len + b.len
  if total == 0:
    return ImmStr()
  let n = newImmStrNode(total)
  if a.len > 0:
    copyMem(n.strBytes, unsafeAddr a[0], a.len)
  if b.len > 0:
    copyMem(addr n.strBytes[a.len], unsafeAddr b[0], b.len)
  result = ImmStr(node: n)

proc `&`*(a, b: ImmStr): ImmStr =
  ## A new string holding `a` then `b`. O(len); see `FlexStr` for O(log n)
  ## concatenation.
  if a.len == 0:
    return b
  if b.len == 0:
    return a
  concat(borrowBytes(a), borrowBytes(b))

proc `&`*(a: ImmStr, b: openArray[char]): ImmStr =
  concat(borrowBytes(a), b)

proc `&`*(a: openArray[char], b: ImmStr): ImmStr =
  concat(a, borrowBytes(b))

proc find*(s: ImmStr, c: char, start: Natural = 0): int =
  ## Byte index of the first `c` at or after `start`, or -1.
  let size = s.len
  if start >= size:
    return -1
  let bytes = s.node.strBytes
  when not defined(nimony) and (defined(c) or defined(cpp) or defined(objc)):
    let found = c_memchr(addr bytes[start], cint(c), csize_t(size - start))
    if found != nil:
      return cast[int](found) -% cast[int](bytes)
  else:
    for i in int(start) ..< size:
      if bytes[i] == c:
        return i
  -1

proc find*(s: ImmStr, sub: openArray[char], start: Natural = 0): int =
  ## Byte index of the first occurrence of `sub` at or after `start`, or -1.
  if sub.len == 0:
    return (if start <= s.len: int(start) else: -1)
  if sub.len == 1:
    return s.find(sub[0], start)
  if sub.len > s.len:
    return -1
  var i = uint(start)
  while i <= uint(s.len) - uint(sub.len):
    # Nimony needs a signed pointer index. The loop bound fits in int.
    let pos = cast[int](i)
    if s.node.strBytes[pos] == sub[0] and
        cmpMem(addr s.node.strBytes[pos], unsafeAddr sub[0], sub.len) == 0:
      return pos
    inc i
  -1

proc contains*(s: ImmStr, sub: openArray[char]): bool {.inline.} =
  s.find(sub) >= 0

proc contains*(s: ImmStr, c: char): bool {.inline.} =
  s.find(c) >= 0

proc startsWith*(s: ImmStr, prefix: openArray[char]): bool =
  prefix.len <= s.len and
    (prefix.len == 0 or cmpMem(s.node.strBytes, unsafeAddr prefix[0], prefix.len) == 0)

proc endsWith*(s: ImmStr, suffix: openArray[char]): bool =
  suffix.len <= s.len and (
    suffix.len == 0 or
    cmpMem(addr s.node.strBytes[s.len - suffix.len], unsafeAddr suffix[0], suffix.len) ==
    0
  )

type
  ImmStrSlice* = object
    ## A byte range of an `ImmStr` that shares its storage. Copying one is a
    ## reference count increment. A slice keeps the whole string alive.
    ## `default(ImmStrSlice)` is empty.
    node: ptr ImmStrNode
    first: int
    size: int

  ImmStrBuilder* = object
    ## Builds an `ImmStr` in place. `toImmStr` freezes the bytes where they
    ## are unless more than a quarter of the capacity is spare. A builder has
    ## one owner and cannot be copied.
    node: ptr ImmStrNode ## Owned alone; `node.len` counts the bytes written.
    capacity: int

proc `=destroy`*(s: ImmStrSlice) =
  if s.node != nil and dropRef(s.node):
    freeRaw(s.node)

proc `=wasMoved`*(s: var ImmStrSlice) =
  s.node = nil
  s.first = 0
  s.size = 0

proc `=dup`*(s: ImmStrSlice): ImmStrSlice =
  if s.node != nil:
    retain(s.node)
  when defined(nimony):
    result = ImmStrSlice(node: s.node, first: s.first, size: s.size)
  else:
    result.node = s.node
    result.first = s.first
    result.size = s.size

proc `=copy`*(dst: var ImmStrSlice, src: ImmStrSlice) =
  if src.node != nil:
    retain(src.node)
  `=destroy`(dst)
  dst.node = src.node
  dst.first = src.first
  dst.size = src.size

proc newSlice(node: ptr ImmStrNode, first, size: int): ImmStrSlice =
  if size <= 0 or node == nil:
    return ImmStrSlice()
  retain(node)
  ImmStrSlice(node: node, first: first, size: size)

template sliceBytes(s: ImmStrSlice): ptr UncheckedArray[char] =
  # Only for slices with `size > 0`.
  cast[ptr UncheckedArray[char]](addr s.node.strBytes[s.first])

template borrowBytes(s: ImmStrSlice): untyped =
  # For internal calls that read the bytes while the owner remains alive.
  system.toOpenArray(
    cast[ptr UncheckedArray[char]](if s.size == 0:
      cast[pointer](toCString(ImmStr()))
    else:
      cast[pointer](s.sliceBytes)),
    0,
    s.size - 1,
  )

func len*(s: ImmStrSlice): int {.inline.} =
  ## Length in bytes.
  s.size

proc high*(s: ImmStrSlice): int {.inline.} =
  s.size - 1

proc low*(s: ImmStrSlice): int {.inline.} =
  0

proc isEmpty*(s: ImmStrSlice): bool {.inline.} =
  s.size == 0

proc toSlice*(s: ImmStr): ImmStrSlice =
  ## All of `s` as a slice.
  newSlice(s.node, 0, s.len)

proc slice*(s: ImmStr, first, last: int): ImmStrSlice =
  ## Bytes `first .. last` of `s`, sharing its storage. Empty when
  ## `last < first`. Keep bounds on UTF-8 code point boundaries.
  if last < first:
    return ImmStrSlice()
  if first < 0 or first >= s.len:
    raiseIndex(first, s.len)
  if last >= s.len:
    raiseIndex(last, s.len)
  newSlice(s.node, first, last - first + 1)

proc slice*[U, V: Ordinal](s: ImmStr, x: HSlice[U, V]): ImmStrSlice =
  ## Bytes `x.a .. x.b` (`^i` allowed) of `s`, sharing its storage.
  let a = (when U is BackwardsIndex: s.len - int(x.a) else: int(x.a))
  let b = (when V is BackwardsIndex: s.len - int(x.b) else: int(x.b))
  s.slice(a, b)

proc slice*(s: ImmStrSlice, first, last: int): ImmStrSlice =
  ## Bytes `first .. last` of the slice, sharing its storage.
  if last < first:
    return ImmStrSlice()
  if first < 0 or first >= s.size:
    raiseIndex(first, s.size)
  if last >= s.size:
    raiseIndex(last, s.size)
  newSlice(s.node, s.first + first, last - first + 1)

proc slice*[U, V: Ordinal](s: ImmStrSlice, x: HSlice[U, V]): ImmStrSlice =
  let a = (when U is BackwardsIndex: s.size - int(x.a) else: int(x.a))
  let b = (when V is BackwardsIndex: s.size - int(x.b) else: int(x.b))
  s.slice(a, b)

proc `[]`*(s: ImmStrSlice, i: Natural): char {.inline.} =
  ## Byte `i` of the slice.
  if cast[uint](i) >= uint(s.size):
    raiseIndex(i, s.size)
  s.sliceBytes[i]

proc `[]`*(s: ImmStrSlice, i: BackwardsIndex): char {.inline.} =
  let index = s.size - int(i)
  if index < 0:
    raiseIndex(index, s.size)
  s[Natural(index)]

proc `$`*(s: ImmStrSlice): string =
  ## Copies the bytes into a Nim `string`.
  when defined(nimony):
    result = ""
    if s.size > 0:
      let dest = beginStore(result, s.size)
      copyMem(dest, s.sliceBytes, s.size)
      endStore(result)
  else:
    result = newString(s.size)
    if s.size > 0:
      copyMem(addr result[0], s.sliceBytes, s.size)

proc toImmStr*(s: ImmStrSlice): ImmStr =
  ## The slice as a string. Shares the storage when the slice covers its
  ## whole string, and copies otherwise.
  if s.size == 0:
    return ImmStr()
  if s.first == 0 and s.size == s.node.len:
    retain(s.node)
    return ImmStr(node: s.node)
  let n = newImmStrNode(s.size)
  copyMem(n.strBytes, s.sliceBytes, s.size)
  ImmStr(node: n)

proc add*(dest: var string, s: ImmStrSlice) =
  ## Appends the slice's bytes to `dest`.
  when defined(nimony):
    for i in 0 ..< s.size:
      dest.add s.sliceBytes[i]
  else:
    if s.size > 0:
      let start = dest.len
      dest.setLen(start + s.size)
      copyMem(addr dest[start], s.sliceBytes, s.size)

proc add*(dest: var string, s: ImmStr) =
  ## Appends the string's bytes to `dest`.
  dest.add s.toSlice()

iterator items*(s: ImmStrSlice): char =
  let keep = s
  for i in 0 ..< keep.size:
    yield keep.sliceBytes[i]

iterator pairs*(s: ImmStrSlice): (int, char) =
  let keep = s
  for i in 0 ..< keep.size:
    yield (i, keep.sliceBytes[i])

iterator runes*(s: ImmStrSlice): Rune =
  ## The UTF-8 code points.
  let keep = s
  var i = 0
  while i < keep.size:
    var r: Rune
    fastRuneAt(borrowBytes(keep), i, r, true)
    yield r

proc runeLen*(s: ImmStrSlice): int =
  ## Number of UTF-8 code points.
  runeLen(borrowBytes(s))

proc validateUtf8*(s: ImmStrSlice): int =
  ## The byte index of the first invalid UTF-8 sequence, or -1.
  validateUtf8(borrowBytes(s))

proc hash*(s: ImmStrSlice): Hash =
  ## Equal to `hash` of an `ImmStr` or `string` with the same bytes, so a
  ## slice can probe maps keyed by `ImmStr`. Not cached.
  when defined(nimony):
    var h: Hash = 0
    for i in 0 ..< s.size:
      h = h !& uint(s.sliceBytes[i])
    !$h
  else:
    if s.size == 0:
      hash("")
    else:
      hash(toOpenArray(s.sliceBytes, 0, s.size - 1))

proc cmp*(a, b: ImmStrSlice): int =
  let n = min(a.size, b.size)
  if n > 0 and not (a.node == b.node and a.first == b.first):
    result = cmpMem(a.sliceBytes, b.sliceBytes, n)
    if result != 0:
      return
  result = cmp(a.size, b.size)

proc `==`*(a, b: ImmStrSlice): bool =
  a.size == b.size and (
    a.size == 0 or (a.node == b.node and a.first == b.first) or
    cmpMem(a.sliceBytes, b.sliceBytes, a.size) == 0
  )

proc `==`*(a: ImmStrSlice, b: openArray[char]): bool =
  a.size == b.len and (
    a.size == 0 or cmpMem(a.sliceBytes, unsafeAddr b[0], a.size) == 0
  )

proc `==`*(a: openArray[char], b: ImmStrSlice): bool {.inline.} =
  b == a

proc `==`*(a: ImmStr, b: ImmStrSlice): bool =
  a.toSlice() == b

proc `==`*(a: ImmStrSlice, b: ImmStr): bool {.inline.} =
  b == a

proc `<`*(a, b: ImmStrSlice): bool {.inline.} =
  cmp(a, b) < 0

proc `<=`*(a, b: ImmStrSlice): bool {.inline.} =
  cmp(a, b) <= 0

proc find*(s: ImmStrSlice, c: char, start: Natural = 0): int =
  ## Byte index in the slice of the first `c` at or after `start`, or -1.
  for i in int(start) ..< s.size:
    if s.sliceBytes[i] == c:
      return i
  -1

proc find*(s: ImmStrSlice, sub: openArray[char], start: Natural = 0): int =
  ## Byte index in the slice of the first `sub` at or after `start`, or -1.
  if sub.len == 0:
    return (if start <= s.size: int(start) else: -1)
  if sub.len > s.size:
    return -1
  var i = uint(start)
  while i <= uint(s.size) - uint(sub.len):
    # Nimony needs a signed pointer index. The loop bound fits in int.
    let pos = cast[int](i)
    if s.sliceBytes[pos] == sub[0] and
        cmpMem(addr s.sliceBytes[pos], unsafeAddr sub[0], sub.len) == 0:
      return pos
    inc i
  -1

proc contains*(s: ImmStrSlice, sub: openArray[char]): bool {.inline.} =
  s.find(sub) >= 0

proc contains*(s: ImmStrSlice, c: char): bool {.inline.} =
  s.find(c) >= 0

proc startsWith*(s: ImmStrSlice, prefix: openArray[char]): bool =
  prefix.len <= s.size and
    (prefix.len == 0 or cmpMem(s.sliceBytes, unsafeAddr prefix[0], prefix.len) == 0)

proc endsWith*(s: ImmStrSlice, suffix: openArray[char]): bool =
  suffix.len <= s.size and (
    suffix.len == 0 or
    cmpMem(addr s.sliceBytes[s.size - suffix.len], unsafeAddr suffix[0], suffix.len) == 0
  )

proc `=destroy`*(b: ImmStrBuilder) =
  if b.node != nil:
    freeRaw(b.node)

proc `=wasMoved`*(b: var ImmStrBuilder) =
  b.node = nil
  b.capacity = 0

proc `=copy`*(dst: var ImmStrBuilder, src: ImmStrBuilder) {.error.}
proc `=dup`*(src: ImmStrBuilder): ImmStrBuilder {.error.}

func len*(b: ImmStrBuilder): int {.inline.} =
  ## Bytes written so far.
  if b.node == nil: 0 else: b.node.len

proc reserve*(b: var ImmStrBuilder, capacity: int) =
  ## Make room for at least `capacity` bytes in total.
  if capacity <= b.capacity:
    return
  let size = sizeof(ImmStrNode) + capacity + 1
  if b.node == nil:
    b.node = cast[ptr ImmStrNode](allocRawUninit(size))
    initRc(b.node)
    b.node.len = 0
  else:
    b.node = cast[ptr ImmStrNode](reallocRaw(b.node, size))
  b.capacity = capacity

proc initImmStrBuilder*(capacity = 0): ImmStrBuilder =
  ## A builder with room for `capacity` bytes before it grows.
  result = ImmStrBuilder()
  if capacity > 0:
    result.reserve(capacity)

proc grow(b: var ImmStrBuilder, extra: int) {.inline.} =
  let needed = b.len + extra
  if needed > b.capacity:
    b.reserve(max(needed, max(2 * b.capacity, 16)))

proc `[]`*(b: ImmStrBuilder, i: Natural): char {.inline.} =
  if cast[uint](i) >= uint(b.len):
    raiseIndex(i, b.len)
  b.node.strBytes[i]

proc add*(b: var ImmStrBuilder, c: char) =
  b.grow(1)
  b.node.strBytes[b.node.len] = c
  inc b.node.len

proc add*(b: var ImmStrBuilder, s: openArray[char]) =
  if s.len > 0:
    b.grow(s.len)
    copyMem(addr b.node.strBytes[b.node.len], unsafeAddr s[0], s.len)
    b.node.len += s.len

proc add*(b: var ImmStrBuilder, s: ImmStrSlice) =
  if s.size > 0:
    b.grow(s.size)
    copyMem(addr b.node.strBytes[b.node.len], s.sliceBytes, s.size)
    b.node.len += s.size

proc add*(b: var ImmStrBuilder, s: ImmStr) =
  b.add s.toSlice()

proc setLen*(b: var ImmStrBuilder, len: Natural) =
  ## Shorten the bytes written to `len`.
  if len > b.len:
    raiseIndex(len, b.len + 1)
  if b.node != nil:
    b.node.len = len

proc toImmStr*(b: sink ImmStrBuilder): ImmStr =
  ## Freeze the builder's bytes as an `ImmStr`. Up to a quarter of the
  ## capacity may be spare and is kept, so the bytes stay where they are.
  ## More slack is trimmed with `realloc`, which may copy them; reserve the
  ## final size up front to avoid that.
  let size = b.len
  if size == 0:
    return ImmStr()
  var node = b.node
  b.node = nil
  if b.capacity - size > b.capacity div 4:
    node = cast[ptr ImmStrNode](reallocRaw(node, sizeof(ImmStrNode) + size + 1))
  b.capacity = 0
  node.strBytes[size] = '\0'
  node.hash.store(0, moRelaxed)
  ImmStr(node: node)
