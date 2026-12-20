# Included by the container modules and by `thetos/local`; not a module.
# The including module imports `std/[hashes, macros, options, typetraits]` and
# `private/core`, and declares `RcCount`, the type of each node's `rc`.

const
  smallLeafWidth = 4
  flexBits = 5
  flexWidth = 1 shl flexBits
  extraSteps = 2 ## extra nodes a concatenation may leave per level (RRB e_max)

template leafBits(T: untyped): int =
  when sizeof(T) == 1 and supportsCopyMem(T): 7 else: flexBits

template leafWidth(T: untyped): int =
  1 shl leafBits(T)

template childShift(T: untyped, level: int): int =
  ## Inner levels advance by flexBits. The lowest level indexes full leaves.
  # A tree level is a bounded bit position. Avoid checked addition for wide leaves.
  cast[int](uint(level) + uint(leafBits(T) - flexBits))

when defined(nimony):
  # Nimony's public facade excludes helpers shared with other containers.
  {.pragma: hideFlexHelper.}
else:
  # On Nim 2 the helpers stay private and are available through {.all.} imports.
  macro hideFlexHelper(declaration: untyped): untyped =
    result = declaration
    result[0] = result[0][1]

type
  MultiKeyObject[K] = object
    code*: uint64
    key*: K

  MultiEntryHeader {.pure, inheritable.} = object

  MultiEntryObject[K, V] = object of MultiEntryHeader
    ## Only the first value in a key's run owns a key header.
    head*: Box[MultiKeyObject[K]]
    value*: V

when defined(nimony):
  type
    MultiKey*[K] = MultiKeyObject[K]
    MultiEntry*[K, V] = MultiEntryObject[K, V]

else:
  type
    MultiKey[K] = MultiKeyObject[K]
    MultiEntry[K, V] = MultiEntryObject[K, V]

template hasKeyHeaders(T: untyped): bool =
  T is MultiEntryHeader

when defined(nimony):
  import std/assertions

  template flexAssert(cond: bool, message: string = "") =
    assert cond, message

else:
  template flexAssert(cond: bool, message: string = "") =
    doAssert cond, message

template multiBoxValue*(b: untyped): untyped {.hideFlexHelper.} =
  # Internal callers have already established that this box is populated.
  when defined(nimony):
    nonEmptyBoxValue(b)
  else:
    b[]

type
  FlexNode[T] = object
    rc*: RcCount # exported for the generic refcount helpers in core
    count: int
    leaf: bool
    compact: bool # four slots in the initial tail of a JSON array
    relaxed: bool ## inner node indexed through its size table
    when hasKeyHeaders(T):
      hasKeys: bool ## this subtree contains at least one run header
      lastHash: uint64 ## hash of its rightmost header when hasKeys is set

  FlexPtr[T] = ptr FlexNode[T]

  FlexNoHead* = object ## Marks `FlexVec`; see `FlexImpl`.
  FlexWithHead* = object ## Marks `FlexDeque`; see `FlexImpl`.

  FlexImpl*[T, H] = object
    ## The shared implementation of `FlexVec` and `FlexDeque`. With `H` set
    ## to `FlexWithHead`, the first elements are kept in a head leaf outside
    ## the tree. (A marker type rather than a `static bool`: Nim 2.2 crashes
    ## generating code for aliases of a type with a static parameter.)
    size: int
    shift: int ## level of `root` in steps of flexBits, 0 for a leaf
    root: FlexPtr[T] ## tree holding all but the head and tail, or nil
    tail: FlexPtr[T] ## leaf holding the final elements, nil when empty
    when H is FlexWithHead:
      head: FlexPtr[T] ## leaf holding the first elements, or nil

  FlexVec*[T] = FlexImpl[T, FlexNoHead]
    ## Immutable, structurally shared vector with O(log n) concatenation
    ## and slicing.

  FlexDeque*[T] = FlexImpl[T, FlexWithHead]
    ## A `FlexVec` that also keeps its first elements in a head leaf, so
    ## `pushFront` and repeated small `drop`s are amortized O(1). Indexing
    ## and concatenation cost slightly more, and values are one word larger.

when not defined(nimony):
  # Nim 2 requires defaults when callers explicitly specify the element type.
  # Nimony currently rejects defaults in generic proc declarations.
  macro flexLayoutDefaults(declaration: untyped): untyped =
    result = declaration
    for param in result[2]:
      if param[0].eqIdent("H") or param[0].eqIdent("G"):
        param[^2] = ident("auto")
        param[^1] = bindSym("FlexNoHead")

else:
  {.pragma: flexLayoutDefaults.}

template hasHead(H: untyped): bool =
  H is FlexWithHead

# Public operations default to the vector layout for calls with explicit
# element types. The layout is inferred from the operands in ordinary calls.

# Future option for 64-bit byte trees: an int32 slot count and int32 cumulative
# sizes fit a 16-byte header, 32 pointers and 32 sizes in 400 bytes. Wider
# tables would still be needed for subtrees larger than high(int32).
# Inner nodes: header | children: array[32, ptr] | sizes: array[32, int].
# `sizes[k]` is the number of elements in children 0..k; it is only
# meaningful while `relaxed` is set. Leaves: header | elements.

func childArr[T](n: FlexPtr[T]): ptr UncheckedArray[FlexPtr[T]] {.inline.} =
  cast[ptr UncheckedArray[FlexPtr[T]]](cast[uint](n) + uint(sizeof(FlexNode[T])))

func sizeArr[T](n: FlexPtr[T]): ptr UncheckedArray[int] {.inline.} =
  cast[ptr UncheckedArray[int]](cast[uint](n) +
    uint(sizeof(FlexNode[T]) + flexWidth * sizeof(pointer)))

func elemArr[T](n: FlexPtr[T]): ptr UncheckedArray[T] {.inline.} =
  cast[ptr UncheckedArray[T]](cast[uint](n) +
    uint(alignUp(sizeof(FlexNode[T]), alignof(T))))

proc lastKeyHash[K, V](n: FlexPtr[MultiEntry[K, V]], code: var uint64): bool =
  if n.leaf:
    for i in countdown(n.count - 1, 0):
      if not n.elemArr[i].head.isEmpty:
        code = multiBoxValue(n.elemArr[i].head).code
        return true
  elif n.hasKeys:
    code = n.lastHash
    return true
  false

template refreshLastHash[T](n: FlexPtr[T]) =
  when hasKeyHeaders(T):
    n.hasKeys = false
    for i in countdown(n.count - 1, 0):
      if lastKeyHash(n.childArr[i], n.lastHash):
        n.hasKeys = true
        break

proc allocFlexLeaf[T](compact = false): FlexPtr[T] =
  when alignof(T) > 16:
    {.error: "element alignment above 16 is unsupported".}
  let capacity =
    if compact:
      smallLeafWidth
    else:
      leafWidth(T)
  result = cast[FlexPtr[T]](allocRaw(
    alignUp(sizeof(FlexNode[T]), alignof(T)) + capacity * sizeof(T)
  ))
  initRc(result)
  result.leaf = true
  result.compact = compact

proc allocFlexInner[T](): FlexPtr[T] =
  # Slots at or past `count`, and sizes of a regular node, are never read,
  # so only the header is initialized.
  result = cast[FlexPtr[T]](allocRawUninit(
    sizeof(FlexNode[T]) + flexWidth * (sizeof(pointer) + sizeof(int))
  ))
  zeroMem(result, sizeof(FlexNode[T]))
  initRc(result)

proc release[T](n: FlexPtr[T]) {.raises: [], gcsafe.} =
  if n != nil and dropRef(n):
    if n.leaf:
      let es = n.elemArr
      for i in 0 ..< n.count:
        destroyStored(es[i])
    else:
      let cs = n.childArr
      for i in 0 ..< n.count:
        release(cs[i])
    freeRaw(n)

proc subtreeSize[T](n: FlexPtr[T], shift: int): int =
  ## Number of elements below `n`, a node at level `shift`.
  result = 0
  var n = n
  var s = shift
  while s > 0:
    if n.relaxed:
      return result + n.sizeArr[n.count - 1]
    result += (n.count - 1) shl childShift(T, s)
    n = n.childArr[n.count - 1]
    s -= flexBits
  result += n.count

proc childStart[T](n: FlexPtr[T], s, j: int): int {.inline.} =
  if n.relaxed:
    (if j == 0: 0 else: n.sizeArr[j - 1])
  else:
    j shl childShift(T, s)

proc childSize[T](n: FlexPtr[T], s, j: int): int =
  if n.relaxed:
    n.sizeArr[j] - childStart(n, s, j)
  elif j < n.count - 1:
    1 shl childShift(T, s)
  else:
    subtreeSize(n.childArr[j], s - flexBits)

template flexOffset(index, base: int): int =
  # Callers establish 0 <= base <= index before subtracting.
  cast[int](uint(index) - uint(base))

template lookupChild[T](n: FlexPtr[T], s, idx: int): untyped =
  # Expand in elementPtr to avoid checking Nim's exception flag at each level.
  # The level is bounded by the word width and the previous prefix is <= idx.
  block:
    ## Child of the inner node `n` (level `s`) holding element `idx`, and the
    ## element's index inside that child.
    let bits = childShift(T, s)
    if n.relaxed:
      let sizes = n.sizeArr
      # Children hold at most `1 shl bits` elements, so this guess is a lower bound.
      var j = idx shr bits
      while sizes[j] <= idx:
        inc j
      (
        j,
        if j == 0:
          idx
        else:
          flexOffset(idx, sizes[flexOffset(j, 1)]),
      )
    else:
      # Build the low-bit mask without a signed overflow check at each level.
      (idx shr bits, idx and cast[int]((1'u shl bits) - 1'u))

func findChild[T](n: FlexPtr[T], s, idx: int): (int, int) {.inline.} =
  lookupChild(n, s, idx)

proc finishInner[T](n: FlexPtr[T], s: int, sizes: openArray[int]): int {.discardable.} =
  ## Fills the size table of a freshly built inner node from the sizes of
  ## its children, marks it regular when every child but the last is full,
  ## and returns its size.
  result = 0
  var regular = true
  for k in 0 ..< n.count:
    if k < n.count - 1 and sizes[k] != 1 shl childShift(T, s):
      regular = false
    result += sizes[k]
    n.sizeArr[k] = result
  n.relaxed = not regular
  refreshLastHash(n)

proc finishInner[T](n: FlexPtr[T], s: int): int {.discardable.} =
  when defined(nimony):
    var sizes = default(array[flexWidth, int])
  else:
    var sizes {.noinit.}: array[flexWidth, int]
  for k in 0 ..< n.count:
    sizes[k] = subtreeSize(n.childArr[k], s - flexBits)
  finishInner(n, s, toOpenArray(sizes, 0, n.count - 1))

proc relax[T](n: FlexPtr[T], s: int) =
  discard finishInner(n, s)
  n.relaxed = true

proc clone[T](n: FlexPtr[T], count: int, compact = false): FlexPtr[T] {.noinline.} =
  ## Copies the first `count` slots of `n`. Kept out of line: inlined into
  ## `ensureOwned` it slowed in-place `[]=` by about a third on amd64.
  if n.leaf:
    var leaf = allocFlexLeaf[T](compact)
    defer:
      release(leaf)
    let src = n.elemArr
    let dst = leaf.elemArr
    for i in 0 ..< count:
      # Count the slot first so cleanup covers a copy that fails partway.
      inc leaf.count
      dst[i] = src[i]
    return move(leaf)
  result = allocFlexInner[T]()
  let src = n.childArr
  let dst = result.childArr
  for i in 0 ..< count:
    dst[i] = src[i]
    retain(src[i])
  if n.relaxed:
    copyMem(result.sizeArr, n.sizeArr, count * sizeof(int))
  result.count = count
  result.relaxed = n.relaxed
  refreshLastHash(result)

proc ensureOwned[T](slot: var FlexPtr[T]) =
  if not isUnique(slot):
    let c = clone(slot, slot.count, slot.compact)
    release(slot)
    slot = c

proc `=destroy`*[T, H](v: FlexImpl[T, H]) =
  release(v.root)
  release(v.tail)
  when hasHead(H):
    release(v.head)

proc `=wasMoved`*[T, H](v: var FlexImpl[T, H]) =
  v.size = 0
  v.shift = 0
  v.root = nil
  v.tail = nil
  when hasHead(H):
    v.head = nil

proc `=dup`*[T, H](v: FlexImpl[T, H]): FlexImpl[T, H] =
  if v.root != nil:
    retain(v.root)
  if v.tail != nil:
    retain(v.tail)
  when hasHead(H):
    if v.head != nil:
      retain(v.head)
    result = FlexImpl[T, H](
      size: v.size, shift: v.shift, root: v.root, tail: v.tail, head: v.head
    )
  else:
    result = FlexImpl[T, H](size: v.size, shift: v.shift, root: v.root, tail: v.tail)

proc `=copy`*[T, H](dst: var FlexImpl[T, H], src: FlexImpl[T, H]) =
  if src.root != nil:
    retain(src.root)
  if src.tail != nil:
    retain(src.tail)
  when hasHead(H):
    if src.head != nil:
      retain(src.head)
  `=destroy`(dst)
  dst.size = src.size
  dst.shift = src.shift
  dst.root = src.root
  dst.tail = src.tail
  when hasHead(H):
    dst.head = src.head

proc initFlexVec*[T](): FlexVec[T] =
  ## Returns an empty vector. `default(FlexVec[T])` is also empty.
  FlexVec[T]()

proc initFlexDeque*[T](): FlexDeque[T] =
  ## Returns an empty deque. `default(FlexDeque[T])` is also empty.
  FlexDeque[T]()

proc len*[T; H](v: FlexImpl[T, H]): int {.inline, flexLayoutDefaults.} =
  v.size

proc high*[T; H](v: FlexImpl[T, H]): int {.inline, flexLayoutDefaults.} =
  v.size - 1

proc low*[T; H](v: FlexImpl[T, H]): int {.inline, flexLayoutDefaults.} =
  0

proc headLen[T, H](v: FlexImpl[T, H]): int {.inline.} =
  when hasHead(H):
    (if v.head == nil: 0 else: v.head.count)
  else:
    0

template tailStart(v: untyped): int =
  ## Index of the first element in the tail.
  (if v.tail == nil: 0 else: v.size - v.tail.count)

proc findKeyStart[K, V](
    n: FlexPtr[MultiEntry[K, V]], level, start: int, code: uint64
): int =
  ## Local offset of the first qualifying run header, or -1.
  if n.leaf:
    for i in start ..< n.count:
      if not n.elemArr[i].head.isEmpty and multiBoxValue(n.elemArr[i].head).code >= code:
        return i
  elif n.hasKeys and n.lastHash >= code:
    let (first, offset) = findChild(n, level, start)
    var skip = offset
    for j in first ..< n.count:
      let found = findKeyStart(n.childArr[j], level - flexBits, skip, code)
      if found >= 0:
        return childStart(n, level, j) + found
      skip = 0
  -1

proc nextKeyStart*[K, V](
    v: FlexVec[MultiEntry[K, V]], start: int, code: uint64
): int {.hideFlexHelper.} =
  ## First run header at or after start with hash >= code, or the vector length.
  if start >= v.size:
    return v.size
  let off = v.tailStart
  if start < off:
    let found = findKeyStart(v.root, v.shift, start, code)
    if found >= 0:
      return found
  let found = findKeyStart(v.tail, 0, max(0, start - off), code)
  if found >= 0:
    off + found
  else:
    v.size

func leafAt[T](root: FlexPtr[T], shift, idx: int): (FlexPtr[T], int) =
  ## The leaf holding element `idx` of the tree and the index of its first
  ## element.
  var n = root
  var s = shift
  var i = idx
  while s > 0:
    let (j, local) = findChild(n, s, i)
    i = local
    n = n.childArr[j]
    s -= flexBits
  (n, idx - i)

template checkFlexIndex(v, i: untyped) =
  if i < 0 or i >= v.size:
    raiseIndex(i, v.size)

proc elementPtr[T, H](v: FlexImpl[T, H], i: Natural): ptr T =
  checkFlexIndex(v, i)
  let off = flexOffset(v.size, v.tail.count) # the tail exists once the index is valid
  if i >= off:
    return addr v.tail.elemArr[flexOffset(i, off)]
  var idx = int(i)
  when hasHead(H):
    let head = v.head
    if head != nil:
      if idx < head.count:
        return addr head.elemArr[idx]
      idx -= head.count
  var n = v.root
  var s = v.shift
  while s > 0:
    let (j, local) = lookupChild(n, s, idx)
    idx = local
    n = n.childArr[j]
    s = flexOffset(s, flexBits)
  addr n.elemArr[idx]

proc `[]`*[T; H](v: FlexImpl[T, H], i: Natural): lent T {.flexLayoutDefaults.} =
  elementPtr(v, i)[]

proc writableElem[T](v: var FlexVec[T], i: Natural): ptr T =
  # Only for element types without subtree metadata to update after a write.
  when hasKeyHeaders(T):
    {.error: "writable value requires an element without key headers".}
  checkFlexIndex(v, i)
  let off = v.size - v.tail.count
  if i >= off:
    ensureOwned(v.tail)
    return addr v.tail.elemArr[i - off]
  var slot = addr v.root
  var idx = int(i)
  var s = v.shift
  while s > 0:
    ensureOwned(slot[])
    let (j, local) = findChild(slot[], s, idx)
    slot = addr slot[].childArr[j]
    idx = local
    s -= flexBits
  ensureOwned(slot[])
  return addr slot[].elemArr[idx]

proc writableValue*[T](v: var FlexVec[T], i: Natural): var T {.hideFlexHelper.} =
  writableElem(v, i)[]

proc `[]`*[T; H](v: FlexImpl[T, H], i: BackwardsIndex): lent T {.flexLayoutDefaults.} =
  let index = v.size - int(i)
  if index < 0:
    raiseIndex(index, v.size)
  v[Natural(index)]

proc first*[T; H](v: FlexImpl[T, H]): lent T {.flexLayoutDefaults.} =
  v[0]

proc last*[T; H](v: FlexImpl[T, H]): lent T {.flexLayoutDefaults.} =
  v[^1]

proc get*[T; H](v: FlexImpl[T, H], i: int): Option[T] {.flexLayoutDefaults.} =
  ## Element `i`, or `none` when `i` is out of range (including negative).
  if i >= 0 and i < v.len:
    storedOption(ownedCopy(v[i]))
  else:
    none[T]()

proc getOrDefault*[T; H](v: FlexImpl[T, H], i: int, def: T): T {.flexLayoutDefaults.} =
  ## Element `i`, or `def` when `i` is out of range (including negative).
  if i >= 0 and i < v.len:
    v[i]
  else:
    def

proc getOrDefault*[T; H](v: FlexImpl[T, H], i: int): T {.flexLayoutDefaults.} =
  getOrDefault(v, i, default(T))

proc newPath[T](level: int, node: FlexPtr[T]): FlexPtr[T] =
  if level == 0:
    return node
  result = allocFlexInner[T]()
  result.childArr[0] = newPath(level - flexBits, node)
  result.count = 1
  refreshLastHash(result)

proc roomOnRight[T](n: FlexPtr[T], shift: int): bool =
  ## True when a leaf can be appended below the inner node `n` without
  ## growing it.
  var n = n
  var s = shift
  while true:
    if n.count < flexWidth:
      return true
    if s == flexBits:
      return false
    n = n.childArr[n.count - 1]
    s -= flexBits

proc pushLeafRec[T](slot: var FlexPtr[T], s: int, leaf: FlexPtr[T], leafSize: int) =
  ensureOwned(slot)
  let n = slot
  let last = n.count - 1
  if s > flexBits and roomOnRight(n.childArr[last], s - flexBits):
    pushLeafRec(n.childArr[last], s - flexBits, leaf, leafSize)
    if n.relaxed:
      n.sizeArr[last] += leafSize
  else:
    # Radix indexing needs every child but the last to be full.
    if not n.relaxed and childSize(n, s, last) != 1 shl childShift(T, s):
      relax(n, s)
    n.childArr[n.count] = newPath(s - flexBits, leaf)
    if n.relaxed:
      n.sizeArr[n.count] = n.sizeArr[last] + leafSize
    inc n.count
  refreshLastHash(n)

proc pushLeaf[T](root: var FlexPtr[T], shift: var int, leaf: FlexPtr[T]) =
  ## Appends `leaf` (ownership transferred) as the last leaf of the tree.
  if root == nil:
    root = leaf
    shift = 0
  elif shift > 0 and roomOnRight(root, shift):
    pushLeafRec(root, shift, leaf, leaf.count)
  else:
    let top = allocFlexInner[T]()
    top.childArr[0] = root
    top.childArr[1] = newPath(shift, leaf)
    top.count = 2
    discard finishInner(top, shift + flexBits)
    root = top
    shift += flexBits

proc normalize[T](root: var FlexPtr[T], shift: var int) =
  ## Drops roots with a single child.
  while shift > 0 and root.count == 1:
    let child = root.childArr[0]
    retain(child)
    release(root)
    root = child
    shift -= flexBits

proc raiseFlexOverflow() {.noinline, noreturn.} =
  raiseOverflow("FlexVec length exceeds high(int)")

proc add*[T; H](v: var FlexImpl[T, H], x: sink T) {.flexLayoutDefaults.} =
  ## Appends `x` to this vector value only; other copies are not affected.
  # Keep the incoming value owned locally while a shared leaf is copied.
  var value = x
  defer:
    reset(value)
  if v.size == high(int):
    raiseFlexOverflow()
  if v.tail == nil:
    v.tail = allocFlexLeaf[T]()
  elif v.tail.count < leafWidth(T):
    when not supportsCopyMem(T):
      if v.tail.compact and v.tail.count == smallLeafWidth:
        # Promote before writing slot five, even when the tail is unique.
        let full = clone(v.tail, smallLeafWidth)
        release(v.tail)
        v.tail = full
      else:
        ensureOwned(v.tail)
    else:
      ensureOwned(v.tail)
  else:
    pushLeaf(v.root, v.shift, v.tail)
    v.tail = nil
    v.tail = allocFlexLeaf[T]()
  v.tail.elemArr[v.tail.count] = move(value)
  inc v.tail.count
  inc v.size

proc addSmall*[T](v: var FlexVec[T], x: sink T) {.hideFlexHelper.} =
  # Only JSON arrays opt in. Plain data uses a separate bulk append path.
  when supportsCopyMem(T):
    {.error: "Small tails require managed elements".}
  if v.tail == nil:
    v.tail = allocFlexLeaf[T](true)
    v.tail.elemArr[0] = x
    v.tail.count = 1
    v.size = 1
  else:
    v.add(x)

proc add*[T; H](v: var FlexImpl[T, H], xs: openArray[T]) {.flexLayoutDefaults.} =
  ## Appends every element of `xs` to this vector value only.
  if xs.len > high(int) - v.size:
    raiseFlexOverflow()
  when supportsCopyMem(T):
    # Plain data: fill the tail a leaf at a time.
    var i = 0
    while i < xs.len:
      if v.tail != nil and v.tail.count < leafWidth(T) and isUnique(v.tail):
        let k = min(leafWidth(T) - v.tail.count, xs.len - i)
        copyMem(addr v.tail.elemArr[v.tail.count], unsafeAddr xs[i], k * sizeof(T))
        v.tail.count += k
        v.size += k
        i += k
      else:
        v.add(xs[i]) # allocates, pushes or unshares the tail
        inc i
  else:
    for x in xs:
      appendCopy(v, x)

proc assocRec[T](slot: var FlexPtr[T], s, idx: int, value: var T) =
  ensureOwned(slot)
  if s == 0:
    slot.elemArr[idx] = move(value)
  else:
    let (j, local) = findChild(slot, s, idx)
    assocRec(slot.childArr[j], s - flexBits, local, value)
    refreshLastHash(slot)

proc `[]=`*[T; H](v: var FlexImpl[T, H], i: Natural, x: sink T) {.flexLayoutDefaults.} =
  ## Replaces element `i` in this vector value only.
  var value = x
  defer:
    reset(value)
  checkFlexIndex(v, i)
  let off = v.size - v.tail.count # the tail exists once the index is valid
  if i >= off:
    ensureOwned(v.tail)
    v.tail.elemArr[i - off] = move(value)
    return
  var idx = int(i)
  when hasHead(H):
    if v.head != nil:
      if idx < v.head.count:
        ensureOwned(v.head)
        v.head.elemArr[idx] = move(value)
        return
      idx -= v.head.count
  assocRec(v.root, v.shift, idx, value)

proc treeTake[T](slot: var FlexPtr[T], s, n: int) =
  ## Keeps the first `n` elements below `slot`, where `0 < n < size` and `n`
  ## falls on a leaf boundary.
  assert s > 0
  let (j, local) = findChild(slot, s, n - 1)
  let m = local + 1
  if isUnique(slot):
    for k in j + 1 ..< slot.count:
      release(slot.childArr[k])
    slot.count = j + 1
  else:
    let c = clone(slot, j + 1)
    release(slot)
    slot = c
  if m < childSize(slot, s, j):
    treeTake(slot.childArr[j], s - flexBits, m)
  if slot.relaxed:
    slot.sizeArr[j] = n
  refreshLastHash(slot)

proc truncate[T, H](v: var FlexImpl[T, H], n: int) =
  ## Keeps the first `n` elements.
  if n >= v.size:
    return
  if n <= 0:
    `=destroy`(v)
    `=wasMoved`(v)
    return
  let off = v.tailStart
  let hc = v.headLen
  if n > off:
    let keep = n - off
    if isUnique(v.tail):
      for k in keep ..< v.tail.count:
        reset(v.tail.elemArr[k])
      v.tail.count = keep
    else:
      let c = clone(v.tail, keep, v.tail.compact)
      release(v.tail)
      v.tail = c
  else:
    when hasHead(H):
      if n <= hc:
        # What is left of the head becomes the tail.
        let newTail = (if n == hc: (retain(v.head); v.head) else: clone(v.head, n))
        release(v.root)
        release(v.tail)
        release(v.head)
        v.root = nil
        v.shift = 0
        v.head = nil
        v.tail = newTail
        v.size = n
        return
    # The leaf holding the new last element becomes the tail.
    let m = n - hc # elements kept in the tree
    let (leaf, start) = leafAt(v.root, v.shift, m - 1)
    var newTail: FlexPtr[T]
    if m - start == leaf.count:
      retain(leaf)
      newTail = leaf
    else:
      newTail = clone(leaf, m - start)
    release(v.tail)
    v.tail = newTail
    if start == 0:
      release(v.root)
      v.root = nil
      v.shift = 0
    else:
      treeTake(v.root, v.shift, start)
      normalize(v.root, v.shift)
  v.size = n

proc treeDrop[T](node: FlexPtr[T], s, n: int): FlexPtr[T] =
  ## A new node holding all but the first `n` elements below `node`, where
  ## `0 < n < size`.
  if s == 0:
    var leaf = allocFlexLeaf[T](node.compact)
    defer:
      release(leaf)
    for k in n ..< node.count:
      inc leaf.count
      leaf.elemArr[leaf.count - 1] = node.elemArr[k]
    return move(leaf)
  let (j, local) = findChild(node, s, n)
  var first: FlexPtr[T]
  if local == 0:
    first = node.childArr[j]
    retain(first)
  else:
    first = treeDrop(node.childArr[j], s - flexBits, local)
  result = allocFlexInner[T]()
  result.childArr[0] = first
  for k in j + 1 ..< node.count:
    result.childArr[k - j] = node.childArr[k]
    retain(node.childArr[k])
  result.count = node.count - j
  discard finishInner(result, s)

proc dropFront[T, H](v: var FlexImpl[T, H], n: int, toHead = true) =
  ## Removes the first `n` elements. With `toHead`, what is left of a
  ## partly dropped tree leaf becomes the head, so further small drops do
  ## not touch the tree; callers that concatenate right away pass false.
  if n <= 0:
    return
  if n >= v.size:
    `=destroy`(v)
    `=wasMoved`(v)
    return
  let hc = v.headLen
  when hasHead(H):
    if n <= hc:
      let head: FlexPtr[T] = (if n == hc: nil else: treeDrop(v.head, 0, n))
      release(v.head)
      v.head = head
      v.size -= n
      return
  let off = v.tailStart
  if n >= off:
    let newTail =
      (if n == off: (retain(v.tail); v.tail) else: treeDrop(v.tail, 0, n - off))
    release(v.root)
    release(v.tail)
    v.root = nil
    v.shift = 0
    v.tail = newTail
    when hasHead(H):
      release(v.head)
      v.head = nil
    v.size -= n
    return
  when hasHead(H):
    if toHead:
      let m = n - hc # elements dropped from the tree
      let (leaf, start) = leafAt(v.root, v.shift, m)
      let next = start + leaf.count
      var head =
        (if m == start: (retain(leaf); leaf) else: treeDrop(leaf, 0, m - start))
      var root: FlexPtr[T] = nil
      var shift = 0
      if next < off - hc:
        root = treeDrop(v.root, v.shift, next)
        shift = v.shift
        normalize(root, shift)
      release(v.root)
      release(v.head)
      v.root = root
      v.shift = shift
      v.head = head
      v.size -= n
      return
  var root = treeDrop(v.root, v.shift, n - hc)
  var shift = v.shift
  normalize(root, shift)
  release(v.root)
  v.root = root
  v.shift = shift
  when hasHead(H):
    release(v.head)
    v.head = nil
  v.size -= n

# Concatenation ----------------------------------------------------------
#
# Follows the RRB concatenation of Bagwell and Rompf with the rebalancing
# plan of L'orange's thesis, as in immer's `rbts/operations.hpp`: the right
# edge of the left tree and the left edge of the right tree are merged level
# by level, redistributing slots only when a level would otherwise exceed
# the optimal node count by more than `extraSteps`.

const maxMerge = 2 * flexWidth
  ## Nodes merged at one level: all but one slot each of `left` and `right`,
  ## and the one or two of `center`.

type MergeBuf[T] = object
  ## Owned nodes made by `executePlan`, released unless handed on.
  nodes: array[maxMerge, FlexPtr[T]]
  sizes: array[maxMerge, int] ## elements below each node
  len: int

proc `=destroy`[T](b: MergeBuf[T]) =
  for i in 0 ..< b.len:
    release(b.nodes[i])

proc `=wasMoved`[T](b: var MergeBuf[T]) =
  b.len = 0

proc `=copy`[T](dst: var MergeBuf[T], src: MergeBuf[T]) {.error.}

proc executePlan[T](all: openArray[FlexPtr[T]], level: int, res: var MergeBuf[T]) =
  ## Redistributes the slots of the nodes in `all` (borrowed, at `level`)
  ## into owned nodes in `res`, reusing nodes that need no change.
  when defined(nimony):
    var plan = default(array[maxMerge, int])
  else:
    var plan {.noinit.}: array[maxMerge, int]
  var total = 0
  for i, n in all:
    plan[i] = n.count
    total += n.count
  var n = all.len
  let width =
    if level == 0:
      leafWidth(T)
    else:
      flexWidth
  let optimal = (total + width - 1) div width
  var i = 0
  while n > optimal + extraSteps:
    while i + 1 < n and plan[i] > width - extraSteps div 2:
      inc i
    if i + 1 >= n:
      break
    var remaining = plan[i]
    while remaining > 0:
      let size = min(remaining + plan[i + 1], width)
      plan[i] = size
      remaining = remaining + plan[i + 1] - size
      inc i
    for j in i ..< n - 1:
      plan[j] = plan[j + 1]
    dec n
    dec i

  var idx = 0
  var offset = 0
  for p in 0 ..< n:
    let target = plan[p]
    if offset == 0 and all[idx].count == target:
      retain(all[idx])
      res.nodes[res.len] = all[idx]
      res.sizes[res.len] = subtreeSize(all[idx], level)
      inc res.len
      inc idx
      continue
    let node = (if level == 0: allocFlexLeaf[T]() else: allocFlexInner[T]())
    res.nodes[res.len] = node
    inc res.len
    var filled = 0
    while filled < target:
      let src = all[idx]
      let take = min(target - filled, src.count - offset)
      if level == 0:
        for k in 0 ..< take:
          inc node.count
          node.elemArr[node.count - 1] = src.elemArr[offset + k]
      else:
        for k in 0 ..< take:
          let child = src.childArr[offset + k]
          retain(child)
          node.childArr[node.count] = child
          inc node.count
      filled += take
      offset += take
      if offset == src.count:
        inc idx
        offset = 0
    res.sizes[res.len - 1] =
      if level > 0:
        finishInner(node, level)
      else:
        node.count

proc rebalance[T](left, center, right: FlexPtr[T], s: int): FlexPtr[T] =
  ## Merges the children of `left` (all but its last), of `center` (owned,
  ## at level `s`) and of `right` (all but its first) into a new node at
  ## level `s + flexBits` holding one or two nodes at level `s`.
  defer:
    release(center)
  assert center.count <= 2
  when defined(nimony):
    var all = default(array[maxMerge, FlexPtr[T]])
  else:
    var all {.noinit.}: array[maxMerge, FlexPtr[T]]
  var count = 0
  if left != nil:
    for k in 0 ..< left.count - 1:
      all[count] = left.childArr[k]
      inc count
  for k in 0 ..< center.count:
    all[count] = center.childArr[k]
    inc count
  if right != nil:
    for k in 1 ..< right.count:
      all[count] = right.childArr[k]
      inc count
  var nodes = MergeBuf[T]()
  executePlan(toOpenArray(all, 0, count - 1), s - flexBits, nodes)
  result = allocFlexInner[T]()
  var sizes = default(array[2, int])
  var k = 0
  while k < nodes.len:
    let n = allocFlexInner[T]()
    let first = k
    while k < nodes.len and n.count < flexWidth:
      n.childArr[n.count] = nodes.nodes[k]
      inc n.count
      inc k
    sizes[result.count] = finishInner(n, s, toOpenArray(nodes.sizes, first, k - 1))
    result.childArr[result.count] = n
    inc result.count
  nodes.len = 0 # handed to the new nodes
  discard finishInner(result, s + flexBits, toOpenArray(sizes, 0, result.count - 1))

proc concatSub[T](left: FlexPtr[T], ls: int, right: FlexPtr[T], rs: int): FlexPtr[T] =
  ## Concatenates `left` (level `ls`) and `right` (level `rs`) into a new
  ## node at level `max(ls, rs) + flexBits` with one or two children.
  if ls > rs:
    let c = concatSub(left.childArr[left.count - 1], ls - flexBits, right, rs)
    result = rebalance[T](left, c, nil, ls)
  elif ls < rs:
    let c = concatSub(left, ls, right.childArr[0], rs - flexBits)
    result = rebalance[T](nil, c, right, rs)
  elif ls == 0:
    var merged: FlexPtr[T]
    if left.count + right.count <= leafWidth(T):
      merged = clone(left, left.count)
      defer:
        release(merged)
      for k in 0 ..< right.count:
        inc merged.count
        merged.elemArr[merged.count - 1] = right.elemArr[k]
      result = allocFlexInner[T]()
      result.childArr[0] = move(merged)
      result.count = 1
    else:
      result = allocFlexInner[T]()
      retain(left)
      retain(right)
      result.childArr[0] = left
      result.childArr[1] = right
      result.count = 2
    discard finishInner(result, flexBits)
  else:
    let c = concatSub(
      left.childArr[left.count - 1], ls - flexBits, right.childArr[0], rs - flexBits
    )
    result = rebalance[T](left, c, right, ls)

proc concatTrees[T](
    left: FlexPtr[T], ls: int, right: FlexPtr[T], rs: int
): (FlexPtr[T], int) =
  ## A new tree holding `left` followed by `right` (both borrowed).
  var root = concatSub(left, ls, right, rs)
  var shift = max(ls, rs) + flexBits
  normalize(root, shift)
  (root, shift)

proc add*[T; H; G](v: var FlexImpl[T, H], w: FlexImpl[T, G]) {.flexLayoutDefaults.} =
  ## Appends every element of `w` to this vector value only, in O(log n).
  if w.size > high(int) - v.size:
    raiseFlexOverflow()
  if w.size == 0:
    return
  if v.size == 0:
    when H is G:
      v = w
    elif hasHead(H):
      v = toFlexDeque(w)
    else:
      v = toFlexVec(w)
    return
  let keep = `=dup`(w) # `w` may alias `v`
  if keep.root == nil:
    # Few elements, all in the head and tail of `w`.
    when supportsCopyMem(T):
      when hasHead(G):
        if keep.head != nil:
          v.add(toOpenArray(keep.head.elemArr, 0, keep.head.count - 1))
      v.add(toOpenArray(keep.tail.elemArr, 0, keep.tail.count - 1))
    else:
      # Append them through a copy so a failing element copy leaves `v`
      # unchanged.
      var res = v
      when hasHead(G):
        if keep.head != nil:
          for k in 0 ..< keep.head.count:
            appendCopy(res, keep.head.elemArr[k])
      for k in 0 ..< keep.tail.count:
        appendCopy(res, keep.tail.elemArr[k])
      v = move(res)
    return
  # The left tree is the tree of `v` followed by its tail and the head of
  # `w`; the head of `v` stays in place.
  var left = FlexVec[T](root: v.root, shift: v.shift)
  when supportsCopyMem(T):
    # Concatenation cannot fail part way, so hand `v`'s references to the
    # left tree; nodes only `v` owns are then edited in place.
    v.root = nil
    pushLeaf(left.root, left.shift, v.tail)
    v.tail = nil
  else:
    # An element copy may fail, so leave `v` untouched until the end.
    if left.root != nil:
      retain(left.root)
    retain(v.tail)
    pushLeaf(left.root, left.shift, v.tail)
  when hasHead(G):
    if keep.head != nil:
      retain(keep.head)
      pushLeaf(left.root, left.shift, keep.head)
  let (root, shift) = concatTrees(left.root, left.shift, keep.root, keep.shift)
  release(v.root)
  release(v.tail)
  v.root = root
  v.shift = shift
  retain(keep.tail)
  v.tail = keep.tail
  v.size += keep.size

proc absorbHead[T](v: var FlexDeque[T]) =
  ## Moves the head leaf into the tree.
  if v.root == nil:
    v.root = v.head
    v.shift = 0
  else:
    let (root, shift) = concatTrees(v.head, 0, v.root, v.shift)
    release(v.root)
    release(v.head)
    v.root = root
    v.shift = shift
  v.head = nil

proc prepend[T](v: var FlexDeque[T], x: sink T) =
  var value = x
  defer:
    reset(value)
  if v.size == high(int):
    raiseFlexOverflow()
  if v.size == 0:
    v.add(move(value))
    return
  if v.head == nil:
    v.head = allocFlexLeaf[T]()
  elif v.head.count == leafWidth(T):
    absorbHead(v)
    v.head = allocFlexLeaf[T]()
  else:
    ensureOwned(v.head)
  let es = v.head.elemArr
  when supportsCopyMem(T):
    moveMem(addr es[1], addr es[0], v.head.count * sizeof(T))
  else:
    for k in countdown(v.head.count, 1):
      var value = move(es[k - 1])
      es[k] = move(value)
  es[0] = move(value)
  inc v.head.count
  inc v.size

proc `&`*[T; H; G](
    a: sink FlexImpl[T, H], b: FlexImpl[T, G]
): FlexImpl[T, H] {.flexLayoutDefaults.} =
  ## Concatenation in O(log n). The result has the type of `a`.
  result = a
  resetOnError(result):
    result.add(b)

proc pop*[T; H](v: var FlexImpl[T, H]): T {.flexLayoutDefaults.} =
  ## Removes and returns the last element.
  if v.size == 0:
    raiseIndex(0, 0)
  let c = v.tail.count
  resetOnError(result):
    if isUnique(v.tail):
      result = move(v.tail.elemArr[c - 1])
    else:
      result = v.tail.elemArr[c - 1]
    truncate(v, v.size - 1)

proc popFirst*[T](v: var FlexDeque[T]): T =
  ## Removes and returns the first element. Raises `IndexDefect` when empty.
  if v.size == 0:
    raiseIndex(0, 0)
  let front = (if v.head != nil: v.head elif v.root == nil: v.tail else: nil)
  if front != nil and isUnique(front):
    let es = front.elemArr
    result = move(es[0])
    if front.count == 1:
      dropFront(v, 1)
    else:
      when supportsCopyMem(T):
        moveMem(addr es[0], addr es[1], (front.count - 1) * sizeof(T))
      else:
        for i in 1 ..< front.count:
          var value = move(es[i])
          es[i - 1] = move(value)
      dec front.count
      dec v.size
  else:
    resetOnError(result):
      result = v.first
      dropFront(v, 1)

proc pushBackImpl[T, H](v: sink FlexImpl[T, H], x: sink T): FlexImpl[T, H] =
  result = v
  resetOnError(result):
    result.add(x)

proc pushBack*[T](v: sink FlexVec[T], x: sink T): FlexVec[T] {.inline.} =
  ## Returns a vector with `x` appended.
  # Keep pushBack[T] usable as a concrete proc value for FlexVec callers.
  pushBackImpl(v, x)

when defined(nimony):
  proc pushBack*[T, H](v: sink FlexImpl[T, H], x: sink T): FlexImpl[T, H] {.inline.} =
    ## Returns a vector or deque with `x` appended.
    pushBackImpl(v, x)

else:
  proc pushBack*[T](v: sink FlexImpl[T, auto], x: sink T): auto {.inline.} =
    ## Returns a vector or deque with `x` appended.
    pushBackImpl(v, x)

proc pushFront*[T; H](
    v: sink FlexImpl[T, H], x: sink T
): FlexImpl[T, H] {.flexLayoutDefaults.} =
  ## Returns a vector with `x` prepended: O(log n) for a `FlexVec`, amortized
  ## O(1) for a `FlexDeque`.
  when hasHead(H):
    result = v
    resetOnError(result):
      result.prepend(x)
  else:
    result = FlexImpl[T, H]()
    resetOnError(result):
      result.add(x)
      result.add(v)

proc popBack*[T; H](v: sink FlexImpl[T, H]): FlexImpl[T, H] {.flexLayoutDefaults.} =
  ## Returns a vector without its last element.
  if v.size == 0:
    raiseIndex(0, 0)
  result = v
  resetOnCopyError(T, result):
    truncate(result, result.size - 1)

proc put*[T; H](
    v: sink FlexImpl[T, H], i: Natural, x: sink T
): FlexImpl[T, H] {.flexLayoutDefaults.} =
  ## Returns a vector with element `i` replaced by `x`.
  result = v
  resetOnError(result):
    result[i] = x

template updateFlexValue(v, i, f: untyped) =
  result = v
  resetOnError(result):
    let next = f(result[i])
    result[i] = next

when defined(nimony):
  # An explicit proc type gives Nimony a type for inline callbacks.
  proc update*[T, H](
      v: sink FlexImpl[T, H], i: Natural, f: proc(x: T): T {.closure.}
  ): FlexImpl[T, H] =
    updateFlexValue(v, i, f)

  proc update*[T, H](
      v: sink FlexImpl[T, H], i: Natural, f: proc(x: T): T {.closure, raises.}
  ): FlexImpl[T, H] {.raises.} =
    updateFlexValue(v, i, f)

else:
  proc update*[T, F; H](
      v: sink FlexImpl[T, H], i: Natural, f: F
  ): FlexImpl[T, H] {.flexLayoutDefaults, canRaise.} =
    ## Returns a vector with element `i` replaced by `f(v[i])`.
    updateFlexValue(v, i, f)

template updateIt*[T; H](
    v: FlexImpl[T, H], i: Natural, op: untyped
): FlexImpl[T, H] {.flexLayoutDefaults.} =
  ## Like `update`, with the new element given as an expression of `it`,
  ## the current element: `v.updateIt(2, it * 10)`.
  block:
    var updated = v
    let index = i
    resetOnError(updated):
      let it {.inject.} = ownedCopy(updated[index])
      var next: T
      resetOnError(next):
        next = op
      updated[index] = move(next)
    updated

proc take*[T; H](
    v: sink FlexImpl[T, H], n: Natural
): FlexImpl[T, H] {.flexLayoutDefaults.} =
  ## Returns the first `n` elements, in O(log n).
  result = v
  resetOnError(result):
    truncate(result, n)

proc drop*[T; H](
    v: sink FlexImpl[T, H], n: Natural
): FlexImpl[T, H] {.flexLayoutDefaults.} =
  ## Returns all but the first `n` elements, in O(log n).
  result = v
  resetOnError(result):
    dropFront(result, n)

proc `[]`*[T; U, V: Ordinal, H](
    v: FlexImpl[T, H], s: HSlice[U, V]
): FlexImpl[T, H] {.flexLayoutDefaults.} =
  ## Returns elements `s.a .. s.b` (`^i` indices allowed), in O(log n).
  let a = (when U is BackwardsIndex: v.size - int(s.a) else: int(s.a))
  let b = (when V is BackwardsIndex: v.size - int(s.b) else: int(s.b))
  if b < a:
    return FlexImpl[T, H]()
  if a < 0 or a >= v.size:
    raiseIndex(a, v.size)
  if b >= v.size:
    raiseIndex(b, v.size)
  result = v
  resetOnError(result):
    dropFront(result, a)
    truncate(result, b - a + 1)

proc insert*[T; H](
    v: sink FlexImpl[T, H], i: Natural, x: sink T
): FlexImpl[T, H] {.flexLayoutDefaults.} =
  ## Returns a vector with `x` inserted before element `i` (`i == len`
  ## appends), in O(log n).
  result = v
  resetOnError(result):
    var value = x
    resetOnError(value):
      if i > result.size:
        raiseIndex(i, result.size + 1)
      var right = result
      resetOnError(right):
        dropFront(right, i, toHead = false)
        truncate(result, i)
        result.add(move(value))
        result.add(right)

proc erase*[T; H](
    v: sink FlexImpl[T, H], i: Natural
): FlexImpl[T, H] {.flexLayoutDefaults.} =
  ## Returns a vector without element `i`, in O(log n).
  result = v
  resetOnError(result):
    checkFlexIndex(result, i)
    var right = result
    resetOnError(right):
      dropFront(right, i + 1, toHead = false)
      truncate(result, i)
      result.add(right)

proc splice*[T; H; G](
    v: sink FlexImpl[T, H], start, deleteCount: Natural, replacement: FlexImpl[T, G]
): FlexImpl[T, H] {.flexLayoutDefaults.} =
  ## Replaces `deleteCount` elements starting at `start` with `replacement`.
  ## The result keeps the receiver's type and shares its untouched subtrees.
  ## `start == len` appends; the deleted range must fit within the vector.
  if start > v.size:
    raiseIndex(start, v.size + 1)
  if deleteCount > v.size - start:
    raiseIndex(deleteCount, v.size - start + 1)
  if replacement.size > high(int) - (v.size - deleteCount):
    raiseFlexOverflow()
  let keep = `=dup`(replacement)
  result = v
  if deleteCount == 0 and keep.size == 0:
    return
  resetOnError(result):
    var right = result
    resetOnError(right):
      dropFront(right, start + deleteCount, toHead = false)
      truncate(result, start)
      result.add(keep)
      result.add(right)

proc toFlexVec*[T](xs: openArray[T]): FlexVec[T] =
  result = FlexVec[T]()
  resetOnError(result):
    result.add(xs)

proc toFlexDeque*[T](xs: openArray[T]): FlexDeque[T] =
  result = FlexDeque[T]()
  resetOnError(result):
    result.add(xs)

proc toFlexDeque*[T](v: FlexVec[T]): FlexDeque[T] =
  ## The same elements as a `FlexDeque`, sharing every node, in O(1).
  if v.root != nil:
    retain(v.root)
  if v.tail != nil:
    retain(v.tail)
  result = FlexDeque[T](size: v.size, shift: v.shift, root: v.root, tail: v.tail)

proc toFlexVec*[T](v: FlexDeque[T]): FlexVec[T] =
  ## The same elements as a `FlexVec`, in O(log n): the head leaf is pushed
  ## into the tree, and every other node is shared.
  var d = v
  if d.head != nil:
    absorbHead(d)
  result = FlexVec[T](size: d.size, shift: d.shift, root: d.root, tail: d.tail)
  d.root = nil
  d.tail = nil

type LeafCursor[T, H] = object
  stack: array[16, tuple[node: FlexPtr[T], next: int]]
  depth: int
  tail: FlexPtr[T]
  when H is FlexWithHead:
    root: FlexPtr[T] ## tree still to walk after the head

func descendLeft[T, H](
    c: var LeafCursor[T, H], subtree: FlexPtr[T]
): FlexPtr[T] {.inline.} =
  var node = subtree
  while not node.leaf:
    c.stack[c.depth] = (node, 1)
    inc c.depth
    node = node.childArr[0]
  node

func firstLeaf[T, H](
    c: var LeafCursor[T, H], v: FlexImpl[T, H]
): FlexPtr[T] {.inline.} =
  # The caller owns the vector throughout the walk.
  when hasHead(H):
    if v.head != nil:
      c.tail = v.tail
      c.root = v.root
      return v.head
  if v.root == nil:
    return v.tail
  c.tail = v.tail
  c.descendLeft(v.root)

func nextLeaf[T, H](c: var LeafCursor[T, H]): FlexPtr[T] {.inline.} =
  while c.depth > 0:
    let top = c.depth - 1
    let (parent, next) = c.stack[top]
    if next < parent.count:
      inc c.stack[top].next
      return c.descendLeft(parent.childArr[next])
    dec c.depth
  when hasHead(H):
    if c.root != nil:
      let root = c.root
      c.root = nil
      return c.descendLeft(root)
  result = c.tail
  c.tail = nil

iterator entriesBetween*[T](
    v: FlexVec[T], first, past: int
): lent T {.hideFlexHelper, canHaveSideEffects.} =
  ## Seek once, then walk consecutive leaves without copying boundary elements.
  if first < past:
    let keep = `=dup`(v)
    var c = LeafCursor[T, FlexNoHead]()
    var leaf = keep.tail
    var offset = first - keep.tailStart
    if offset < 0:
      c.tail = keep.tail
      leaf = keep.root
      offset = first
      var level = keep.shift
      while not leaf.leaf:
        let (j, local) = findChild(leaf, level, offset)
        c.stack[c.depth] = (leaf, j + 1)
        inc c.depth
        leaf = leaf.childArr[j]
        level -= flexBits
        offset = local
    var remaining = past - first
    while remaining > 0:
      let count = min(leaf.count - offset, remaining)
      for i in offset ..< offset + count:
        yield leaf.elemArr[i]
      remaining -= count
      if remaining > 0:
        leaf = c.nextLeaf()
        offset = 0

iterator chunks*[T; H](
    v: FlexImpl[T, H]
): (ptr UncheckedArray[T], int) {.flexLayoutDefaults, canHaveSideEffects.} =
  ## Low-level: the elements in order, as contiguous runs of up to 128 for
  ## trivially copyable one-byte elements and up to 32 otherwise. Each run
  ## is one leaf, given as a read-only pointer and a length. Retain the
  ## iterated version if a pointer is used after iteration.
  let keep = `=dup`(v)
  var c = LeafCursor[T, H]()
  var leaf = c.firstLeaf(keep)
  while leaf != nil:
    yield (leaf.elemArr, leaf.count)
    leaf = c.nextLeaf()

iterator items*[T; H](
    v: FlexImpl[T, H]
): lent T {.flexLayoutDefaults, canHaveSideEffects.} =
  let keep = `=dup`(v) # iterate a snapshot even if `v` is reassigned
  var c = LeafCursor[T, H]()
  var leaf = c.firstLeaf(keep)
  while leaf != nil:
    for k in 0 ..< leaf.count:
      yield leaf.elemArr[k]
    leaf = c.nextLeaf()

iterator pairs*[T; H](
    v: FlexImpl[T, H]
): (int, T) {.flexLayoutDefaults, canHaveSideEffects.} =
  var i = 0
  for x in v:
    yield (i, x)
    inc i

proc toFlexVec*[T](v: TrieVec[T]): FlexVec[T] =
  ## Copies the elements of a `TrieVec` in O(n). The two types use
  ## different node layouts, so no structure is shared.
  result = FlexVec[T]()
  resetOnError(result):
    for x in v:
      appendCopy(result, x)

proc toFlexDeque*[T](v: TrieVec[T]): FlexDeque[T] =
  ## Copies the elements of a `TrieVec` in O(n).
  result = FlexDeque[T]()
  resetOnError(result):
    for x in v:
      appendCopy(result, x)

func sameSnapshotImpl[T, H, G](a: FlexImpl[T, H], b: FlexImpl[T, G]): bool {.inline.} =
  ## Checks in O(1) whether both values share all their nodes in the same
  ## positions. Two empty values also match. Accepts mixed `FlexVec` and
  ## `FlexDeque` operands of the same element type.
  if not (
    system.`==`(a.size, b.size) and system.`==`(a.root, b.root) and
    system.`==`(a.tail, b.tail)
  ):
    return false
  when hasHead(H) and hasHead(G):
    result = system.`==`(a.head, b.head)
  elif hasHead(H):
    result = a.head == nil
  elif hasHead(G):
    result = b.head == nil
  else:
    result = true

when defined(nimony):
  func sameSnapshot*[T, H, G](a: FlexImpl[T, H], b: FlexImpl[T, G]): bool {.inline.} =
    sameSnapshotImpl(a, b)
else:
  func sameSnapshot*[T](a: FlexImpl[T, auto], b: FlexImpl[T, auto]): bool {.inline.} =
    sameSnapshotImpl(a, b)

template elementsEqual(a, b: untyped): bool =
  mixin `==`
  a == b

when not defined(nimony):
  macro sameEqualityCall(actual, builtin: typed): untyped =
    # A user template can expand to a call to system.== with different operands.
    newLit(
      actual.kind in nnkCallKinds and actual.len == 3 and actual[0] == builtin[0] and
        actual[1] == builtin[1] and actual[2] == builtin[2]
    )

  template usesSystemEquality(a, b: untyped): bool =
    mixin `==`
    sameEqualityCall(a == b, system.`==`(a, b))

  # These built-in comparisons are reflexive and do not call element code.
  # Aggregate equality can recurse into floats or a user-defined comparator.
  template canSkipFlexEquality(T: untyped): bool =
    when T is (Ordinal | enum | set | string | cstring | pointer | ptr | ref) and
        T isnot distinct:
      block:
        var left, right: T
        usesSystemEquality(left, right)
    else:
      false

else:
  template canSkipFlexEquality(T: untyped): bool =
    false

proc `==`*[T; H; G](a: FlexImpl[T, H], b: FlexImpl[T, G]): bool {.flexLayoutDefaults.} =
  ## Compares elements in order. A `FlexVec` and a `FlexDeque` may be compared.
  ## Elements such as NaN compare unequal even when they share a leaf.
  if not system.`==`(a.size, b.size):
    return false
  const canSkipShared = canSkipFlexEquality(T)
  when canSkipShared:
    if sameSnapshot(a, b):
      return true
  # Walk both trees leaf by leaf; their leaf boundaries may differ.
  var left = LeafCursor[T, H]()
  var right = LeafCursor[T, G]()
  when canSkipShared:
    var x = left.firstLeaf(a)
    var y = right.firstLeaf(b)
  else:
    # An element comparator can reassign either operand during the walk.
    let keepA = `=dup`(a)
    let keepB = `=dup`(b)
    var x = left.firstLeaf(keepA)
    var y = right.firstLeaf(keepB)
  var i, j = 0
  while x != nil:
    let n = min(x.count - i, y.count - j)
    let xs = cast[ptr UncheckedArray[T]](addr x.elemArr[i])
    let ys = cast[ptr UncheckedArray[T]](addr y.elemArr[j])
    if not canSkipShared or not system.`==`(xs, ys):
      when canSkipShared and sizeof(T) == 1:
        if not equalMem(xs, ys, n):
          return false
      else:
        for k in 0 ..< n:
          if not elementsEqual(xs[k], ys[k]):
            return false
    i += n
    j += n
    if system.`==`(i, x.count):
      x = left.nextLeaf()
      i = 0
    if system.`==`(j, y.count):
      y = right.nextLeaf()
      j = 0
  true

proc hash*[T; H](v: FlexImpl[T, H]): Hash {.flexLayoutDefaults.} =
  mixin hash
  var h: Hash = 0
  for x in v:
    h = h !& hash(x)
  !$h

proc `$`*[T; H](v: FlexImpl[T, H]): string {.flexLayoutDefaults.} =
  result = "["
  var first = true
  for x in v:
    if not first:
      result.add ", "
    first = false
    addStoredQuoted(result, x)
  result.add "]"

when defined(thetosDebug):
  type FlexStats* = object ## Tree shape reported by `checkInvariants`.
    depth*: int ## levels in the tree, 0 when everything is in the tail
    nodes*: int ## tree nodes, excluding the tail
    leaves*: int
    relaxed*: int ## inner nodes indexed through a size table

  proc checkNode[T](n: FlexPtr[T], s: int, stats: var FlexStats): int =
    flexAssert n != nil, "nil node"
    flexAssert refCount(n) >= 1, "dead node"
    let width =
      if s == 0:
        leafWidth(T)
      else:
        flexWidth
    flexAssert n.count in 1 .. width, "bad slot count " & $n.count
    inc stats.nodes
    if s == 0:
      flexAssert n.leaf, "inner node at leaf level"
      inc stats.leaves
      return n.count
    result = 0
    flexAssert not n.leaf, "leaf above leaf level"
    if n.relaxed:
      inc stats.relaxed
    for k in 0 ..< n.count:
      let size = checkNode(n.childArr[k], s - flexBits, stats)
      flexAssert size <= 1 shl childShift(T, s), "child larger than its level allows"
      if n.relaxed:
        flexAssert n.sizeArr[k] == result + size, "stale size table"
      elif k < n.count - 1:
        flexAssert size == 1 shl childShift(T, s), "regular node with a non-full child"
      result += size

  proc checkInvariants*[T; H](v: FlexImpl[T, H]): FlexStats {.flexLayoutDefaults.} =
    ## Verifies the tree structure and returns its shape. Raises
    ## `AssertionDefect` on a violation. Only with `-d:thetosDebug`.
    result = FlexStats()
    if v.size == 0:
      flexAssert v.root == nil and v.tail == nil, "empty vector holds nodes"
      when hasHead(H):
        flexAssert v.head == nil, "empty vector holds a head"
      return
    flexAssert v.tail != nil and v.tail.leaf, "missing tail"
    flexAssert v.tail.count in 1 .. leafWidth(T), "bad tail count"
    var off = v.size - v.tail.count
    when hasHead(H):
      if v.head != nil:
        flexAssert v.head.leaf, "head is not a leaf"
        flexAssert v.head.count in 1 .. leafWidth(T), "bad head count"
        off -= v.head.count
    if v.root == nil:
      flexAssert off == 0 and v.shift == 0, "tree size without a tree"
      return
    flexAssert v.shift mod flexBits == 0, "bad shift"
    if v.shift > 0:
      flexAssert v.root.count >= 2, "root with a single child"
    flexAssert checkNode(v.root, v.shift, result) == off, "tree size mismatch"
    result.depth = v.shift div flexBits + 1
