# Included by champimpl. Merge nodes at the same hash level, retaining
# children directly whenever all their entries come from one input.

type
  ChampUnion = object
  ChampIntersection = object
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

proc writeEntry[E, F](dst: var E, right, left: ptr E, combine: F) {.inline, canRaise.} =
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

proc mergeCollision[E, F, Mode](
    a, b: ChampPtr[E], mode: typedesc[Mode], combine: F, counts: var MergeCounts[E]
): ChampPtr[E] {.canRaise.} =
  mixin `==`
  let na = int(a.nentries)
  let nb = int(b.nentries)
  var matches = newSeq[int](nb) # index in a plus one, zero if absent
  when Mode is ChampUnion:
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
      when Mode is ChampUnion:
        taken[matches[j] - 1] = true
  counts.matched += common
  let size = (when Mode is ChampIntersection: common
  else: na + (nb - common))
  if size == 0:
    return nil
  var fresh = allocChamp[E](size, 0)
  defer:
    release(fresh)
  fresh.nentries = 0
  for j, match in matches:
    when Mode is ChampIntersection:
      if match == 0:
        continue
    let i = int(fresh.nentries)
    inc fresh.nentries # cleanup includes a partially written entry
    let destination = addr fresh.entryArr[i]
    if match == 0:
      destination[] = b.entryArr[j]
    else:
      writeEntry(destination[], addr b.entryArr[j], addr a.entryArr[match - 1], combine)
  when Mode is ChampUnion:
    for j, used in taken:
      if not used:
        let i = int(fresh.nentries)
        inc fresh.nentries
        fresh.entryArr[i] = a.entryArr[j]
  result = move(fresh)

proc mergeEntryAndNode[E, F, Mode](
    slot: var MergeSlot[E],
    entry: ptr E,
    node: ChampPtr[E],
    entryOnRight: bool,
    shift: int,
    mode: typedesc[Mode],
    combine: F,
    counts: var MergeCounts[E],
) {.canRaise.} =
  let h = keyHash(entry.key)
  let match = champFind(node, entry.key, h, shift)
  let right = (if match == nil or entryOnRight: entry else: match)
  let left = (if match == nil or entryOnRight: match else: entry)
  if match != nil:
    inc counts.matched
  when Mode is ChampIntersection:
    if match != nil:
      slot.entry = right
  else:
    slot.child = shareChamp(node)
    when F is KeepRight:
      if match != nil and not entryOnRight:
        return # the existing right subtree already contains the winning entry
    var replacement = default(E)
    resetOnError(replacement):
      writeEntry(replacement, right, left, combine)
      discard champInsert(slot.child, shift, h, move(replacement))

proc entryAtBit[E](node: ChampPtr[E], bit: uint32): ptr E {.inline.} =
  if (node.datamap and bit) == 0:
    return nil
  addr node.entryArr[index(node.datamap, bit)]

proc childAtBit[E](node: ChampPtr[E], bit: uint32): ChampPtr[E] {.inline.} =
  if (node.nodemap and bit) == 0:
    return nil
  node.childArr[index(node.nodemap, bit)]

proc mergeNodes[E, F, Mode](
    a, b: ChampPtr[E],
    shift: int,
    mode: typedesc[Mode],
    combine: F,
    counts: var MergeCounts[E],
): ChampPtr[E] {.canRaise.} =
  mixin `==`
  when F is KeepRight:
    if a == b:
      counts.shared = true
      return shareChamp(b)
    counts.seenRight += int(b.nentries)
  if shift >= hashBits:
    return mergeCollision(a, b, mode, combine, counts)

  var slots = default(array[32, MergeSlot[E]])
  defer:
    for slot in slots:
      release(slot.child)
  let usedA = a.datamap or a.nodemap
  let usedB = b.datamap or b.nodemap
  var bits = usedA or usedB
  var dataMap, nodeMap = 0'u32
  while bits != 0:
    let pos = firstSetBit(bits) - 1
    let bit = 1'u32 shl pos
    bits = bits and (bits - 1)
    let ea = entryAtBit(a, bit)
    let eb = entryAtBit(b, bit)
    let ca = childAtBit(a, bit)
    let cb = childAtBit(b, bit)
    when F is KeepRight:
      if cb != nil and ca == nil:
        counts.skippedRight.add(cb)
    if ea != nil and eb != nil:
      if ea == eb or ea.key == eb.key:
        inc counts.matched
        slots[pos].entry = eb
        slots[pos].previous = ea
      elif Mode is ChampUnion:
        slots[pos].child = mergeDistinct(ea, eb, shift + champBits)
    elif ca != nil and cb != nil:
      slots[pos].child = mergeNodes(ca, cb, shift + champBits, mode, combine, counts)
      when Mode is ChampIntersection:
        if slots[pos].child != nil and slots[pos].child.nchildren == 0 and
            slots[pos].child.nentries == 1:
          slots[pos].entry = addr slots[pos].child.entryArr[0]
    elif ea != nil and cb != nil:
      mergeEntryAndNode(
        slots[pos], ea, cb, false, shift + champBits, mode, combine, counts
      )
    elif eb != nil and ca != nil:
      mergeEntryAndNode(
        slots[pos], eb, ca, true, shift + champBits, mode, combine, counts
      )
    elif Mode is ChampUnion:
      slots[pos].entry = (if eb != nil: eb else: ea)
      slots[pos].child = shareChamp(if cb != nil: cb else: ca)
    if slots[pos].entry != nil:
      dataMap = dataMap or bit
    elif slots[pos].child != nil:
      nodeMap = nodeMap or bit

  if (dataMap or nodeMap) == 0:
    return nil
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
      let destination = addr fresh.entryArr[i]
      writeEntry(destination[], slot.entry, slot.previous, combine)
    elif slot.child != nil:
      fresh.childArr[children] = move(slot.child)
      inc children
  result = move(fresh)

proc mergeChamp[E, F, Mode](
    a, b: ChampPtr[E],
    sizeA, sizeB: int,
    mode: typedesc[Mode],
    combine: F,
    size: var int,
): ChampPtr[E] {.canRaise.} =
  if a == nil or b == nil:
    when Mode is ChampUnion:
      size = sizeA + sizeB
      return shareChamp(if a == nil: b else: a)
    else:
      return nil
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
  var counts = MergeCounts[E]()
  var fresh = mergeNodes(a, b, 0, mode, combine, counts)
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
  size = (when Mode is ChampIntersection: sizeB - onlyRight
  else: sizeA + onlyRight)
  result = move(fresh)

proc mergeWithoutErrors[E, F, Mode](
    a, b: ChampPtr[E],
    sizeA, sizeB: int,
    mode: typedesc[Mode],
    combine: F,
    size: var int,
): ChampPtr[E] {.inline.} =
  when defined(nimony):
    # Nimony requires a fixed error ABI. Both KeepRight and the nonraising
    # callback overload specialize mergeChamp without a source of errors.
    try:
      return mergeChamp(a, b, sizeA, sizeB, mode, combine, size)
    except:
      panic("unexpected error in structural merge")
  else:
    mergeChamp(a, b, sizeA, sizeB, mode, combine, size)
