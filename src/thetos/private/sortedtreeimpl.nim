# Included by sortedmap, sortedset and local with the appropriate Box type.
# AVL nodes share their entries as well as their untouched subtrees. Rotations
# therefore copy only box handles, even for large or fallible key/value types.

type
  NoSortedValue = object

  SortedEntry[K, V] = object
    key: K
    value: V

  AvlNode[K, V] = object
    entry: Box[SortedEntry[K, V]]
    left, right: Box[AvlNode[K, V]]
    height: int

  AvlLink[K, V] = Box[AvlNode[K, V]]

  SortedTree[K, V] = object
    root: AvlLink[K, V]
    size: int

proc avlValue[T](link: Box[T]): lent T {.inline.} =
  # All callers have checked the link or follow a required AVL child or entry.
  when defined(nimony):
    nonEmptyBoxValue(link)
  else:
    link[]

proc avlHeight[K, V](root: AvlLink[K, V]): int {.inline.} =
  if root.isEmpty:
    0
  else:
    avlValue(root).height

proc branch[K, V](
    entry: Box[SortedEntry[K, V]], left, right: AvlLink[K, V]
): AvlLink[K, V] =
  # Nim 2.2 needs a concrete local when boxing a recursive generic node.
  var node = AvlNode[K, V]()
  node.entry = entry
  node.left = left
  node.right = right
  node.height = 1 + max(avlHeight(left), avlHeight(right))
  box(move(node))

proc balanced[K, V](
    entry: Box[SortedEntry[K, V]], left, right: AvlLink[K, V]
): AvlLink[K, V] =
  # Only the path just edited may have changed height. Restore the AVL
  # invariant with a single or double rotation at this level.
  let delta = avlHeight(left) - avlHeight(right)
  if delta > 1:
    let a {.cursor.} = avlValue(left)
    if avlHeight(a.left) >= avlHeight(a.right):
      return branch(a.entry, a.left, branch(entry, a.right, right))
    let pivot {.cursor.} = avlValue(a.right)
    return branch(
      pivot.entry,
      branch(a.entry, a.left, pivot.left),
      branch(entry, pivot.right, right),
    )
  if delta < -1:
    let a {.cursor.} = avlValue(right)
    if avlHeight(a.right) >= avlHeight(a.left):
      return branch(a.entry, branch(entry, left, a.left), a.right)
    let pivot {.cursor.} = avlValue(a.left)
    return branch(
      pivot.entry,
      branch(entry, left, pivot.left),
      branch(a.entry, pivot.right, a.right),
    )
  branch(entry, left, right)

proc newSortedEntry[K, V](key: K, value: var V): Box[SortedEntry[K, V]] =
  var entry = SortedEntry[K, V]()
  resetOnError(entry):
    entry.key = key
    entry.value = move(value)
  box(move(entry))

proc withSortedEntry[K, V](
    root: AvlLink[K, V], key: K, value: var V, added: var bool
): AvlLink[K, V] =
  mixin `<`
  if root.isEmpty:
    added = true
    return branch(newSortedEntry(key, value), root, root)
  let n {.cursor.} = avlValue(root)
  let old {.cursor.} = avlValue(n.entry)
  if key < old.key:
    let left = withSortedEntry(n.left, key, value, added)
    when V is NoSortedValue:
      if not added:
        return root
    return balanced(n.entry, left, n.right)
  if old.key < key:
    let right = withSortedEntry(n.right, key, value, added)
    when V is NoSortedValue:
      if not added:
        return root
    return balanced(n.entry, n.left, right)
  when V is NoSortedValue:
    root
  else:
    branch(newSortedEntry(old.key, value), n.left, n.right)

proc setSortedEntry[K, V](tree: var SortedTree[K, V], key: K, value: sink V) =
  let keep = `=dup`(tree.root)
  let size = tree.size
  var added = false
  var owned = value
  tree.root = withSortedEntry(keep, key, owned, added)
  tree.size = size + ord(added)

proc removeFirst[K, V](
    root: AvlLink[K, V], first: var Box[SortedEntry[K, V]]
): AvlLink[K, V] =
  let n {.cursor.} = avlValue(root)
  if n.left.isEmpty:
    first = n.entry
    return n.right
  balanced(n.entry, removeFirst(n.left, first), n.right)

proc withoutSortedEntry[K, V](
    root: AvlLink[K, V], key: K, removed: var bool
): AvlLink[K, V] =
  mixin `<`
  if root.isEmpty:
    return root
  let n {.cursor.} = avlValue(root)
  let old {.cursor.} = avlValue(n.entry)
  if key < old.key:
    let left = withoutSortedEntry(n.left, key, removed)
    return
      if removed:
        balanced(n.entry, left, n.right)
      else:
        root
  if old.key < key:
    let right = withoutSortedEntry(n.right, key, removed)
    return
      if removed:
        balanced(n.entry, n.left, right)
      else:
        root
  removed = true
  if n.left.isEmpty:
    return n.right
  if n.right.isEmpty:
    return n.left
  var successor = Box[SortedEntry[K, V]]()
  let right = removeFirst(n.right, successor)
  balanced(successor, n.left, right)

proc delSortedEntry[K, V](tree: var SortedTree[K, V], key: K) =
  let keep = `=dup`(tree.root)
  let size = tree.size
  var removed = false
  tree.root = withoutSortedEntry(keep, key, removed)
  tree.size = size - ord(removed)

proc nodePtr[K, V](root: AvlLink[K, V]): ptr AvlNode[K, V] {.inline.} =
  if root.isEmpty:
    return nil
  unsafeAddr avlValue(root)

proc findSorted[K, V](
    root: AvlLink[K, V], key: K, atLeast: bool
): ptr SortedEntry[K, V] =
  mixin `<`
  result = nil
  var n = nodePtr(root)
  while n != nil:
    let e = unsafeAddr avlValue(n.entry)
    if e.key < key:
      n = nodePtr(n.right)
    elif key < e.key:
      if atLeast:
        result = e
      n = nodePtr(n.left)
    else:
      return e

type AvlCursor[K, V] = object
  # An AVL tree of height h has at least F(h+2)-1 entries. Twice the
  # number of bits in len therefore covers every representable tree.
  path: array[2 * sizeof(int) * 8, ptr AvlNode[K, V]]
  count: uint

proc descendLeft[K, V](cursor: var AvlCursor[K, V], first: ptr AvlNode[K, V]) =
  var n = first
  while n != nil:
    cursor.path[cursor.count] = n
    inc cursor.count
    n = nodePtr(n.left)

proc seek[K, V](cursor: var AvlCursor[K, V], first: ptr AvlNode[K, V], low: K) =
  mixin `<`
  var n = first
  while n != nil:
    if avlValue(n.entry).key < low:
      n = nodePtr(n.right)
    else:
      cursor.path[cursor.count] = n
      inc cursor.count
      n = nodePtr(n.left)

proc nextEntry[K, V](cursor: var AvlCursor[K, V]): ptr SortedEntry[K, V] =
  dec cursor.count
  let n = cursor.path[cursor.count]
  cursor.descendLeft(nodePtr(n.right))
  unsafeAddr avlValue(n.entry)

iterator sortedEntries[K, V](
    tree: SortedTree[K, V]
): lent SortedEntry[K, V] {.canHaveSideEffects.} =
  let keep = `=dup`(tree.root)
  var cursor = AvlCursor[K, V]()
  cursor.descendLeft(nodePtr(keep))
  while cursor.count != 0:
    yield cursor.nextEntry()[]

iterator sortedRange[K, V](
    tree: SortedTree[K, V], low, high: K
): lent SortedEntry[K, V] {.canHaveSideEffects.} =
  mixin `<`
  let keep = `=dup`(tree.root)
  var cursor = AvlCursor[K, V]()
  cursor.seek(nodePtr(keep), low)
  while cursor.count != 0:
    let e = cursor.nextEntry()
    if high < e.key:
      break
    yield e[]

proc equalSorted[K, V](a, b: SortedTree[K, V]): bool =
  mixin `<`, `==`
  if a.size != b.size:
    return false
  let keep = `=dup`(b.root)
  var right = AvlCursor[K, V]()
  right.descendLeft(nodePtr(keep))
  for x in sortedEntries(a):
    let y = right.nextEntry()
    if x.key < y.key or y.key < x.key:
      return false
    when V isnot NoSortedValue:
      if not (x.value == y.value):
        return false
  true
