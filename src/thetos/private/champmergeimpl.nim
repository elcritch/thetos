# Included by champimpl. Merge nodes at the same hash level, retaining
# children directly whenever all their entries come from one input.

type
  KeepRight = object # On matching keys take the right entry, including its key.

  MergeCounts[E] = object
    matched: int
    shared: bool
    seenRight: int
    skippedRight: seq[ChampPtr[E]]

  MergeSlot[E] = object
    # An inline entry may borrow from an input or a newly collapsed child.
    # Every non-nil child is owned until installed or released.
    entry, previous: ptr E
    child: ChampPtr[E]

proc shareChamp[E](n: ChampPtr[E]): ChampPtr[E] {.inline.} =
  if n != nil:
    retain(n)
  n

proc champSize[E](node: ChampPtr[E]): int =
  result = int(node.nentries)
  for i in 0 ..< int(node.nchildren):
    result += champSize(node.childArr[i])

proc writeEntry[E, F](dst: var E, right, left: ptr E, combine: F) {.inline.} =
  when F isnot KeepRight:
    if left != nil:
      dst.key = right.key
      dst.value = combine(left.value, right.value)
      return
  dst = right[]

proc mergeDistinct[E](left, right: ptr E, shift: int): ChampPtr[E] =
  let ha = keyHash(left.key)
  let hb = keyHash(right.key)
  var a, b: E
  defer:
    reset(a)
    reset(b)
  a = left[]
  b = right[]
  mergeTwo(move(a), ha, move(b), hb, shift)

proc mergeCollision[E, F](
    a, b: ChampPtr[E], intersection: static bool, combine: F, counts: var MergeCounts[E]
): ChampPtr[E] =
  mixin `==`
  let na = int(a.nentries)
  let nb = int(b.nentries)
  var matches = newSeq[int](nb) # index in a plus one, zero if absent
  when not intersection:
    var taken = newSeq[bool](na)
  var common = 0
  for j in 0 ..< nb:
    if a == b:
      matches[j] = j + 1
    else:
      for i in 0 ..< na:
        if a.entryArr[i].key == b.entryArr[j].key:
          matches[j] = i + 1
          break
    if matches[j] != 0:
      inc common
      when not intersection:
        taken[matches[j] - 1] = true
  counts.matched += common
  let size = (when intersection: common else: na + (nb - common))
  if size == 0:
    return
  var fresh = allocChamp[E](size, 0)
  defer:
    release(fresh)
  fresh.nentries = 0
  for j, match in matches:
    when intersection:
      if match == 0:
        continue
    let left = (if match == 0: nil else: addr a.entryArr[match - 1])
    let i = int(fresh.nentries)
    inc fresh.nentries # cleanup includes a partially written entry
    writeEntry(fresh.entryArr[i], addr b.entryArr[j], left, combine)
  when not intersection:
    for j, used in taken:
      if not used:
        let i = int(fresh.nentries)
        inc fresh.nentries
        fresh.entryArr[i] = a.entryArr[j]
  result = move(fresh)

proc mergeEntryAndNode[E, F](
    slot: var MergeSlot[E],
    entry: ptr E,
    node: ChampPtr[E],
    entryOnRight: bool,
    shift: int,
    intersection: static bool,
    combine: F,
    counts: var MergeCounts[E],
) =
  let h = keyHash(entry.key)
  let match = champFind(node, entry.key, h, shift)
  let right = (if match == nil or entryOnRight: entry else: match)
  let left = (if match == nil or entryOnRight: match else: entry)
  if match != nil:
    inc counts.matched
  when intersection:
    if match != nil:
      slot.entry = right
  else:
    slot.child = shareChamp(node)
    when F is KeepRight:
      if match != nil and not entryOnRight:
        return # the existing right subtree already contains the winning entry
    var replacement: E
    resetOnError(replacement):
      writeEntry(replacement, right, left, combine)
      discard champInsert(slot.child, shift, h, move(replacement))

proc mergeNodes[E, F](
    a, b: ChampPtr[E],
    shift: int,
    intersection: static bool,
    combine: F,
    counts: var MergeCounts[E],
): ChampPtr[E] =
  mixin `==`
  when F is KeepRight:
    if a == b:
      counts.shared = true
      return shareChamp(b)
    counts.seenRight += int(b.nentries)
  if shift >= hashBits:
    return mergeCollision(a, b, intersection, combine, counts)

  var slots: array[32, MergeSlot[E]]
  defer:
    for slot in slots:
      release(slot.child)
  let usedA = a.datamap or a.nodemap
  let usedB = b.datamap or b.nodemap
  var bits = usedA or usedB
  var dataMap, nodeMap: uint32
  while bits != 0:
    let pos = countTrailingZeroBits(bits)
    let bit = 1'u32 shl pos
    bits = bits and (bits - 1)
    template slot(): untyped =
      slots[pos]

    template data(n): untyped =
      (if (n.datamap and bit) == 0: nil
      else: addr n.entryArr[index(n.datamap, bit)])

    template child(n): untyped =
      (if (n.nodemap and bit) == 0: nil
      else: n.childArr[index(n.nodemap, bit)])

    let ea = data(a)
    let eb = data(b)
    let ca = child(a)
    let cb = child(b)
    when F is KeepRight:
      if cb != nil and ca == nil:
        counts.skippedRight.add(cb)
    if ea != nil and eb != nil:
      if ea == eb or ea.key == eb.key:
        inc counts.matched
        slot.entry = eb
        slot.previous = ea
      elif not intersection:
        slot.child = mergeDistinct(ea, eb, shift + champBits)
    elif ca != nil and cb != nil:
      slot.child = mergeNodes(ca, cb, shift + champBits, intersection, combine, counts)
      when intersection:
        if slot.child != nil and slot.child.nchildren == 0 and slot.child.nentries == 1:
          slot.entry = addr slot.child.entryArr[0]
    elif ea != nil and cb != nil:
      mergeEntryAndNode(
        slot, ea, cb, false, shift + champBits, intersection, combine, counts
      )
    elif eb != nil and ca != nil:
      mergeEntryAndNode(
        slot, eb, ca, true, shift + champBits, intersection, combine, counts
      )
    elif not intersection:
      slot.entry = (if eb != nil: eb else: ea)
      slot.child = shareChamp(if cb != nil: cb else: ca)
    if slot.entry != nil:
      dataMap = dataMap or bit
    elif slot.child != nil:
      nodeMap = nodeMap or bit

  if (dataMap or nodeMap) == 0:
    return
  var fresh = allocChamp[E](countSetBits(dataMap), countSetBits(nodeMap))
  defer:
    release(fresh)
  fresh.datamap = dataMap
  fresh.nodemap = nodeMap
  fresh.nentries = 0
  var children = 0
  for slot in slots.mitems:
    if slot.entry != nil:
      let i = int(fresh.nentries)
      inc fresh.nentries
      writeEntry(fresh.entryArr[i], slot.entry, slot.previous, combine)
    elif slot.child != nil:
      fresh.childArr[children] = move(slot.child)
      inc children
  result = move(fresh)

proc mergeChamp[E, F](
    a, b: ChampPtr[E],
    sizeA, sizeB: int,
    intersection: static bool,
    combine: F,
    size: var int,
): ChampPtr[E] =
  if a == nil or b == nil:
    when not intersection:
      size = sizeA + sizeB
      return shareChamp(if a == nil: b else: a)
    else:
      return
  when F is KeepRight:
    if a == b:
      size = sizeB
      return shareChamp(b)
  # A user callback, hash, equality, or copy hook can reassign either input.
  retain(a)
  retain(b)
  defer:
    release(a)
    release(b)
  var counts: MergeCounts[E]
  var fresh = mergeNodes(a, b, 0, intersection, combine, counts)
  defer:
    release(fresh)
  var onlyRight = sizeB - counts.matched
  when F is KeepRight:
    if counts.shared:
      # Common subtrees were skipped. Count the entries on the right outside
      # them, using just the headers of wholly right-hand branches.
      onlyRight = counts.seenRight - counts.matched
      for n in counts.skippedRight:
        onlyRight += champSize(n)
  size = (when intersection: sizeB - onlyRight else: sizeA + onlyRight)
  result = move(fresh)
