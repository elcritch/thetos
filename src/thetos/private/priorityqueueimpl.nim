# Included by thetos/priorityqueue and thetos/local with their own RcCount.
type
  HeapNode[T] = object
    rc*: RcCount
    weight: int
    left, right: ptr HeapNode[T]
    value: T

  PriorityQueue*[T] = object
    ## Immutable min-priority queue. The default value is empty.
    root: ptr HeapNode[T]

proc releaseHeap[T](root: ptr HeapNode[T]) {.raises: [], gcsafe.} =
  var node = root
  while node != nil and dropRef(node):
    let left = node.left
    let right = node.right
    destroyStored(node.value)
    freeAlignedRaw(node, alignof(HeapNode[T]))
    # Right subtrees contain at most half the items. The left spine may
    # contain every item, so traverse it without growing the call stack.
    releaseHeap(right)
    node = left

proc `=destroy`*[T](q: PriorityQueue[T]) =
  releaseHeap(q.root)

proc `=wasMoved`*[T](q: var PriorityQueue[T]) =
  q.root = nil

proc shareHeap[T](node: ptr HeapNode[T]): PriorityQueue[T] {.inline.} =
  if node != nil:
    retain(node)
  result = PriorityQueue[T](root: node)

proc `=dup`*[T](q: PriorityQueue[T]): PriorityQueue[T] =
  shareHeap(q.root)

proc `=copy`*[T](dst: var PriorityQueue[T], src: PriorityQueue[T]) =
  if src.root != nil:
    retain(src.root)
  releaseHeap(dst.root)
  dst.root = src.root

func weight[T](n: ptr HeapNode[T]): int {.inline.} =
  if n == nil: 0 else: n.weight

proc initPriorityQueue*[T](): PriorityQueue[T] =
  ## Creates an empty queue.
  PriorityQueue[T]()

func len*[T](q: PriorityQueue[T]): int {.inline.} =
  ## Counts all queued elements, including duplicates.
  weight(q.root)

func isEmpty*[T](q: PriorityQueue[T]): bool {.inline.} =
  q.root == nil

proc peek*[T](q: PriorityQueue[T]): lent T =
  ## Borrows the smallest item. Raises `IndexDefect` when empty.
  if q.root == nil:
    raiseIndex(0, 0)
  q.root.value

proc get*[T](q: PriorityQueue[T]): Option[T] =
  ## Returns the smallest item, or `none` for an empty queue.
  if q.root == nil:
    none[T]()
  else:
    storedOption(ownedCopy(q.root.value))

proc getOrDefault*[T](q: PriorityQueue[T], def: T): T =
  ## Returns the smallest item, or the supplied fallback for an empty queue.
  if q.root == nil:
    ownedCopy(def)
  else:
    ownedCopy(q.root.value)

proc getOrDefault*[T](q: PriorityQueue[T]): T =
  getOrDefault(q, default(T))

proc singletonHeap[T](value: sink T): PriorityQueue[T] =
  let node =
    cast[ptr HeapNode[T]](allocAlignedRaw(sizeof(HeapNode[T]), alignof(HeapNode[T])))
  initRc(node)
  node.weight = 1
  result = PriorityQueue[T](root: node)
  resetOnError(result):
    node.value = value

proc meldHeaps[T](a, b: sink PriorityQueue[T]): PriorityQueue[T] =
  mixin `<`
  if a.root == nil:
    return b
  if b.root == nil:
    return a
  var winner = a
  var other = b
  if other.root.value < winner.root.value:
    swap(winner, other)
  let count = winner.len + other.len
  var joined = meldHeaps(shareHeap(winner.root.right), move(other))
  if isUnique(winner.root):
    result = move(winner)
    releaseHeap(result.root.right)
  else:
    result = singletonHeap(ownedCopy(winner.root.value))
    result.root.left = winner.root.left
    if result.root.left != nil:
      retain(result.root.left)
  result.root.right = move(joined.root)
  if weight(result.root.left) < weight(result.root.right):
    swap(result.root.left, result.root.right)
  result.root.weight = count

proc meld*[T](a, b: sink PriorityQueue[T]): PriorityQueue[T] =
  ## Combines every occurrence from both queues. Melding a queue with
  ## itself doubles its contents. Raises `OverflowDefect` past `high(int)`.
  if b.len > high(int) - a.len:
    raiseOverflow("priority queue length exceeds high(int)")
  meldHeaps(a, b)

proc insert*[T](q: sink PriorityQueue[T], value: sink T): PriorityQueue[T] =
  ## Returns a queue with one additional occurrence of `value`.
  meld(singletonHeap(value), q)

proc push*[T](q: var PriorityQueue[T], value: sink T) =
  ## Adds one occurrence to this queue.
  q = insert(`=dup`(q), value)

proc popMin*[T](q: sink PriorityQueue[T]): PriorityQueue[T] =
  ## Returns a queue with its minimum removed. Raises `IndexDefect` when empty.
  if q.root == nil:
    raiseIndex(0, 0)
  var left = PriorityQueue[T]()
  var right = PriorityQueue[T]()
  if isUnique(q.root):
    left.root = move(q.root.left)
    right.root = move(q.root.right)
  else:
    left = shareHeap(q.root.left)
    right = shareHeap(q.root.right)
  meldHeaps(move(left), move(right))

proc pop*[T](q: var PriorityQueue[T]): T =
  ## Removes and returns the minimum. Raises `IndexDefect` when empty.
  let keep = `=dup`(q)
  resetOnError(result):
    result = keep.peek
    q = keep.popMin()

proc toPriorityQueue*[T](items: openArray[T]): PriorityQueue[T] =
  ## Builds a queue containing all input items.
  result = PriorityQueue[T]()
  resetOnError(result):
    for i in countdown(items.high, 0):
      result.push(ownedCopy(items[i]))

iterator items*[T](q: PriorityQueue[T]): lent T {.canHaveSideEffects.} =
  ## Yields a snapshot in removal order, in O(n log n) total time.
  var remaining = `=dup`(q)
  while not remaining.isEmpty:
    yield remaining.root.value
    remaining = popMin(move(remaining))

proc `==`*[T](a, b: PriorityQueue[T]): bool =
  ## Compares the sequences obtained by repeatedly removing the minimum.
  mixin `==`
  if a.len != b.len:
    return false
  var right = `=dup`(b)
  for item in a:
    if not (item == right.peek):
      return false
    right = popMin(move(right))
  true

proc hash*[T](q: PriorityQueue[T]): Hash =
  ## Hashes the items in removal order, consistently with equality.
  mixin hash
  var h: Hash
  for item in q:
    h = h !& hash(item)
  !$h

proc `$`*[T](q: PriorityQueue[T]): string =
  result = "["
  for item in q:
    if result.len > 1:
      result.add ", "
    result.addStoredQuoted(item)
  result.add ']'
