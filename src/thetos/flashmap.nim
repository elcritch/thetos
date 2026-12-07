## Append-only map for caller-managed storage. A root is a record ID and can
## be copied freely. Updates write a new path in a binary radix trie keyed by
## uint32. Values are fixed-width encoded bytes. See `docs/flash_map.md` for
## the storage contract and the steps for publishing roots and reclaiming space.

import std/bitops

type
  FlashStatus* {.pure.} = enum
    Ok
    NotFound
    NoSpace
    IoError
    InvalidData
    InvalidArgument
    ScratchTooSmall

  FlashRoot* = distinct uint32
    ## Root record in one storage area. Zero denotes the empty map.

  FlashRead* = proc(ctx: pointer, id: uint32, data: var openArray[byte]): FlashStatus {.
    nimcall, raises: []
  .}
    ## Reads the entire record at `id` into `data`. Return `IoError` or
    ## `InvalidData` if the record is unavailable or invalid.

  FlashAppend* = proc(ctx: pointer, data: openArray[byte], id: var uint32): FlashStatus {.
    nimcall, raises: []
  .}
    ## Allocates and writes a fresh record. Returns its ID on success.
    ## IDs start at 1 and strictly increase within a storage area.

  FlashMap*[N: static int] = object
    ## Borrows the storage backend. `N` is the number of bytes per value.
    ctx: pointer
    read: FlashRead
    append: FlashAppend

func `==`*(a, b: FlashRoot): bool {.borrow.}

const
  keyBits = 32
  valueOffset = 8

func flashRecordSize*(valueBytes: Positive): int =
  ## Number of bytes each storage callback reads or writes per record.
  max(12, valueOffset + valueBytes)

proc initFlashMap*[N: static int](
    ctx: pointer, read: FlashRead, append: FlashAppend
): FlashMap[N] =
  ## The context and its storage must outlive all operations on the map.
  static:
    doAssert N > 0
  FlashMap[N](ctx: ctx, read: read, append: append)

type
  Record[N: static int] = array[flashRecordSize(N), byte]

  Branch = object
    bit: int
    left, right: uint32

  PathStep = object
    bit: int
    id, sibling: uint32

  Path = object
    steps: array[keyBits, PathStep]
    len: int

func load32(data: openArray[byte], offset: int): uint32 {.inline.} =
  for i in 0 ..< 4:
    result = result or (uint32(data[offset + i]) shl (i shl 3))

proc store32(data: var openArray[byte], offset: int, value: uint32) {.inline.} =
  for i in 0 ..< 4:
    data[offset + i] = byte((value shr (i shl 3)) and 0xff)

func goesRight(key: uint32, bit: int): bool {.inline.} =
  ((key shr bit) and 1) != 0

proc readNode[N](
    m: FlashMap[N], id: uint32, limit: int, data: var Record[N], branch: var Branch
): FlashStatus =
  if m.read == nil:
    return FlashStatus.InvalidArgument
  let status = m.read(m.ctx, id, data)
  if status != FlashStatus.Ok:
    return status
  let tag = load32(data, 0)
  if tag == 0:
    branch.bit = -1
  elif tag > uint32(limit):
    return FlashStatus.InvalidData
  else:
    branch = Branch(bit: int(tag) - 1, left: load32(data, 4), right: load32(data, 8))
    if branch.left == 0 or branch.right == 0 or branch.left == branch.right or
        max(branch.left, branch.right) >= id:
      return FlashStatus.InvalidData
  result = FlashStatus.Ok

proc appendNode[N](
    m: FlashMap[N], data: Record[N], after: uint32, id: var uint32
): FlashStatus =
  if m.append == nil:
    return FlashStatus.InvalidArgument
  var added: uint32
  result = m.append(m.ctx, data, added)
  if result == FlashStatus.Ok:
    if added <= after:
      return FlashStatus.InvalidData
    id = added

proc appendBranch[N](
    m: FlashMap[N], branch: Branch, data: var Record[N], id: var uint32
): FlashStatus =
  data = default(Record[N])
  store32(data, 0, uint32(branch.bit + 1))
  store32(data, 4, branch.left)
  store32(data, 8, branch.right)
  m.appendNode(data, max(branch.left, branch.right), id)

proc findLeaf[N](
    m: FlashMap[N],
    root: FlashRoot,
    key: uint32,
    data: var Record[N],
    id: var uint32,
    path: ptr Path = nil,
): FlashStatus =
  id = uint32(root)
  if id == 0:
    return FlashStatus.NotFound
  var limit = keyBits
  var tested = 0'u32
  while true:
    var branch: Branch
    let status = m.readNode(id, limit, data, branch)
    if status != FlashStatus.Ok:
      return status
    if branch.bit < 0:
      if ((load32(data, 4) xor key) and tested) != 0:
        return FlashStatus.InvalidData
      return FlashStatus.Ok
    tested = tested or (1'u32 shl branch.bit)
    let right = goesRight(key, branch.bit)
    if path != nil:
      let sibling = if right: branch.left else: branch.right
      path.steps[path.len] = PathStep(bit: branch.bit, id: id, sibling: sibling)
      inc path.len
    id = if right: branch.right else: branch.left
    limit = branch.bit

proc get*[N](
    m: FlashMap[N], root: FlashRoot, key: uint32, value: var array[N, byte]
): FlashStatus {.raises: [].} =
  ## Copies the encoded value into `value` on success.
  var
    data: Record[N]
    id: uint32
  result = m.findLeaf(root, key, data, id)
  if result == FlashStatus.Ok:
    if load32(data, 4) != key:
      return FlashStatus.NotFound
    for i in 0 ..< N:
      value[i] = data[valueOffset + i]

func branchFor(bit: int, key, child, sibling: uint32): Branch =
  if goesRight(key, bit):
    Branch(bit: bit, left: sibling, right: child)
  else:
    Branch(bit: bit, left: child, right: sibling)

proc appendPath[N](
    m: FlashMap[N],
    path: Path,
    depth: int,
    key: uint32,
    data: var Record[N],
    id: var uint32,
): FlashStatus =
  for i in countdown(depth - 1, 0):
    let step = path.steps[i]
    let status = m.appendBranch(branchFor(step.bit, key, id, step.sibling), data, id)
    if status != FlashStatus.Ok:
      return status
  result = FlashStatus.Ok

proc put*[N](
    m: FlashMap[N], root: var FlashRoot, key: uint32, value: array[N, byte]
): FlashStatus {.raises: [].} =
  ## Sets `key` and replaces `root` on success. Other roots keep their values.
  var
    data: Record[N]
    path: Path
    leafId: uint32
  let status = m.findLeaf(root, key, data, leafId, addr path)
  var depth = path.len
  var split = -1
  if status == FlashStatus.Ok:
    let leafKey = load32(data, 4)
    if key == leafKey:
      if data.toOpenArray(valueOffset, valueOffset + N - 1) == value:
        return FlashStatus.Ok
    else:
      split = fastLog2(key xor leafKey)
      # Splice the new branch above all existing branches testing lower bits.
      while depth > 0 and path.steps[depth - 1].bit < split:
        dec depth
  elif uint32(root) != 0:
    return status

  data = default(Record[N])
  store32(data, 4, key)
  for i in 0 ..< N:
    data[valueOffset + i] = value[i]
  var id: uint32
  result = m.appendNode(data, uint32(root), id)
  if result == FlashStatus.Ok and split >= 0:
    let sibling =
      if depth == path.len:
        leafId
      else:
        path.steps[depth].id
    result = m.appendBranch(branchFor(split, key, id, sibling), data, id)
  if result == FlashStatus.Ok:
    result = m.appendPath(path, depth, key, data, id)
  if result == FlashStatus.Ok:
    root = FlashRoot(id)

proc del*[N](
    m: FlashMap[N], root: var FlashRoot, key: uint32
): FlashStatus {.raises: [].} =
  ## Removes `key` if present and replaces `root` on success.
  var
    data: Record[N]
    path: Path
    id: uint32
  if uint32(root) == 0:
    return FlashStatus.Ok
  result = m.findLeaf(root, key, data, id, addr path)
  if result == FlashStatus.Ok and load32(data, 4) == key:
    if path.len == 0:
      root = FlashRoot(0)
    else:
      id = path.steps[path.len - 1].sibling
      result = m.appendPath(path, path.len - 1, key, data, id)
      if result == FlashStatus.Ok:
        root = FlashRoot(id)

proc copyTree[N](
    src, dst: FlashMap[N],
    id: uint32,
    limit: int,
    data: var Record[N],
    forwarding: var openArray[FlashRoot],
    copied: var uint32,
): FlashStatus =
  var branch: Branch
  result = src.readNode(id, limit, data, branch)
  if result == FlashStatus.Ok:
    let index =
      if forwarding.len > 0:
        int(id) - 1
      else:
        -1
    if index >= 0 and uint32(forwarding[index]) != 0:
      copied = uint32(forwarding[index])
      return FlashStatus.Ok
    if branch.bit < 0:
      result = dst.appendNode(data, 0, copied)
    else:
      let left = branch.left
      let right = branch.right
      result = copyTree(src, dst, left, branch.bit, data, forwarding, branch.left)
      if result == FlashStatus.Ok:
        result = copyTree(src, dst, right, branch.bit, data, forwarding, branch.right)
      if result == FlashStatus.Ok:
        result = dst.appendBranch(branch, data, copied)
    if result == FlashStatus.Ok and index >= 0:
      forwarding[index] = FlashRoot(copied)

func sameBackend[N](a, b: FlashMap[N]): bool =
  a.ctx == b.ctx and a.append == b.append

proc collect*[N](
    src, dst: FlashMap[N], root: var FlashRoot
): FlashStatus {.raises: [].} =
  ## Copies a single live root into a different storage area with bounded stack
  ## space and no scratch table. Replaces `root` only after a successful copy.
  if src.sameBackend(dst):
    return FlashStatus.InvalidArgument
  if uint32(root) == 0:
    return FlashStatus.Ok
  var
    data: Record[N]
    scratch: array[0, FlashRoot]
    copied: uint32
  result = copyTree(src, dst, uint32(root), keyBits, data, scratch, copied)
  if result == FlashStatus.Ok:
    root = FlashRoot(copied)

proc collect*[N](
    src, dst: FlashMap[N],
    roots: var openArray[FlashRoot],
    scratch: var openArray[FlashRoot],
): FlashStatus {.raises: [].} =
  ## Copies several roots, preserving their shared nodes. `scratch` needs one
  ## entry per record ID through the largest supplied root ID, and must be
  ## separate from `roots`. Replaces all roots together on success.
  if src.sameBackend(dst):
    return FlashStatus.InvalidArgument
  var lastId: uint32
  for root in roots:
    lastId = max(lastId, uint32(root))
  if uint64(lastId) > uint64(scratch.len):
    return FlashStatus.ScratchTooSmall
  for i in 0 ..< int(lastId):
    scratch[i] = FlashRoot(0)
  var data: Record[N]
  for root in roots:
    if uint32(root) != 0:
      var copied: uint32
      result = copyTree(src, dst, uint32(root), keyBits, data, scratch, copied)
      if result != FlashStatus.Ok:
        return result
  for root in roots.mitems:
    if uint32(root) != 0:
      root = scratch[int(uint32(root)) - 1]
  result = FlashStatus.Ok
