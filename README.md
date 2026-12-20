# thetos

*θετός, "placed, fixed"*

Persistent, immutable data structures for Nim, after the C++ library
[immer](https://github.com/arximboldi/immer).

Every container is a value type. Copying one is O(1) and shares all of
its structure; an "update" returns a new version that shares everything
except the changed path, and every older version stays valid. Nodes use
**atomic reference counts** and are **never mutated while shared**, so
versions can be handed between threads with no locks, under `--mm:arc`,
`--mm:orc` or `--mm:atomicArc`.

| thetos          | immer                      | Structure                                   |
|-----------------|----------------------------|---------------------------------------------|
| `TrieMap[K, V]` | `immer::map`               | CHAMP hash trie, 32-way, 64-bit hashes      |
| `OrderedMap[K, V]` | —                       | CHAMP key index and insertion-ordered vector |
| `TrieMultiMap[K, V]` | (no equivalent)       | Packed leaf or RRB tree of grouped values   |
| `TrieBag[T]`    | (no equivalent)            | CHAMP hash trie of occurrence counts        |
| `TrieSet[T]`    | `immer::set`               | CHAMP hash trie                             |
| `SortedMap[K, V]`, `SortedSet[T]` | (no equivalent) | Comparison-ordered AVL tree |
| `PriorityQueue[T]` | (no equivalent)         | Weight-biased leftist min-heap              |
| `TrieVec[T]`    | `immer::vector`            | 32-way radix-balanced tree with tail        |
| `ImmVec[T]`     | (no equivalent)            | immutable vector with flat storage           |
| `FlexVec[T]`    | `immer::flex_vector`       | relaxed radix-balanced (RRB) tree with tail |
| `FlexDeque[T]`  | (no equivalent)            | `FlexVec` with a head buffer too            |
| `MeasuredVec[T, M]` | (no equivalent)        | join-based AVL tree with running totals     |
| `Box[T]`        | `immer::box`               | refcounted immutable value                  |
| `SharedPtr[T]`  | `std::shared_ptr`           | shared ownership of a mutable value         |
| `TrieRecord[T]` | (no equivalent)            | object fields stored sparsely in a `TrieMap` |
| `ImmStr`        | (no equivalent)            | immutable string, O(1) copies               |
| `FlexStr`       | `immer::flex_vector<char>` | persistent string (rope) on an RRB tree     |
| `Atom[T]`       | `immer::atom`              | lock-free cell to publish new versions      |

## Quick start

```nim
import thetos

var a = initTrieMap[string, int]()
a["one"] = 1                  # edits only this map value
let b = a.put("two", 2)       # functional update; `a` is unchanged
assert a.len == 1 and b.len == 2

var v = toTrieVec([1, 2, 3])
let w = v.pushBack(4)
v[0] = 10
assert w[0] == 1              # `w` still sees the old element
```

`import thetos` brings in every container. Each one also has its own
module (`thetos/triemap`, `thetos/orderedmap`, `thetos/triemultimap`, `thetos/triebag`,
`thetos/trieset`, `thetos/sortedmap`, `thetos/sortedset`, `thetos/trievec`,
`thetos/flexvec`, `thetos/immvec`, `thetos/priorityqueue`, `thetos/box`, `thetos/atom`,
`thetos/immstr`, `thetos/flexstr`).
Thread-local variants with
non-atomic reference counts live in `thetos/local`; see
[Thread-local containers](#thread-local-containers).

For a runnable example of updating nested maps and vectors, see the
[Clove interpreter](examples/clove/README.md), which can also run a subset of
Nim syntax.

Use `toImmVec` to freeze a sequence or copy an open array into a fixed-length
vector. `ImmVec` shares its contiguous storage in O(1) and supports O(1)
indexing. Its length and items share one allocation, so reading an item
follows one pointer. The items of a sequence passed with `move` move into
that allocation without being copied, and the sequence's spare capacity is
not kept. `sameVec(a, b)` checks in O(1) whether two vectors share storage.

## How updates work

The API has two styles that share one implementation:

* **In-place on a `var`**: `m[k] = v`, `m.del(k)`, `s.incl(x)`,
  `s.excl(x)`, `v.add(x)`, `v[i] = x`, `v.pop()`. These change only that
  variable's value. Other copies are never affected.
* **Functional, returning a new version**: `put`, `erase`, `update`,
  `insert`, `pushBack`, `popBack`, `take`. They take the receiver as
  `sink`, so the receiver is reused at its last use.

The hash tries and vectors can edit a node in place when its reference count
is 1. Filling a `TrieMap` in a loop with `[]=` (or `m = m.put(...)`) then
costs about the same as filling a mutable table. Shared nodes are path-copied.

Lookups that can fail have non-raising versions: `get` returns an
`Option` and `getOrDefault` a fallback value, for map keys
(`m.get(key)`), vector indices (`v.get(i)`, where an out-of-range or
negative index gives `none`) and boxes (`b.get()` on an empty box).
For pointer-like element types, Nim’s `Option` represents a stored nil
as `none`. Use `getOrDefault` to keep a stored nil and supply a fallback
for a missing entry.

Every `update` that takes a function also has an `updateIt` template that
takes an expression of `it` instead, like `mapIt` in `std/sequtils`:
`m.updateIt("hits", it + 1)`, `v.updateIt(2, it * 10)`,
`counter.updateIt(it + 1)`.

Iterators walk a snapshot, so reassigning the source variable inside the
loop is safe.

## TrieMap

`TrieMap[K, V]` is a hash map. Keys need `hash` and `==`. Lookups and
updates are O(log32 n), which is effectively constant.

```nim
import std/options
import thetos

var prices = toTrieMap({"apple": 3, "pear": 5})
prices["plum"] = 4                      # in place
assert prices["apple"] == 3             # `[]` raises KeyError when missing
assert prices.getOrDefault("kiwi") == 0
assert prices.get("kiwi").isNone

let sale = prices.put("pear", 2).erase("plum")
assert prices["pear"] == 5 and "plum" in prices   # the original is unchanged
assert sale["pear"] == 2 and "plum" notin sale

# `update` applies a function to the current value (`default(V)` if absent).
let counted = sale.update("apple", proc(n: int): int = n + 1)
assert counted["apple"] == 4

var total = 0
for name, price in prices:              # also `keys` and `values`
  total += price
assert total == 12
```

`diff(a, b)` lists what changed between two versions, after `immer::diff`.
It skips every subtree the versions still share. Matching two buckets of
keys with the same full hash can require comparing every pair of keys across
the buckets. The order is unspecified.

```nim
import thetos

let before = toTrieMap({1: "one", 2: "two", 3: "three"})
let after = before.put(2, "deux").erase(3).put(4, "four")

var changes: seq[string]
for d in diff(before, after):
  case d.kind
  of dkAdded: changes.add "added " & $d.key & " = " & d.newValue
  of dkRemoved: changes.add "removed " & $d.key
  of dkChanged: changes.add "changed " & $d.key & ": " & d.oldValue & " -> " & d.newValue
assert changes.len == 3
assert "changed 2: two -> deux" in changes
```

API: `initTrieMap`, `toTrieMap`, `len`, `contains`/`in`, `hasKey`, `[]`,
`getOrDefault`, `get`, `withValue`, `[]=`, `del`, `put`, `erase`, `update`,
`updateIt`, `merge`, `mergeWith`, `pairs`, `keys`, `values`, `diff`, `==`,
`hash`, `$`.

On Nim 2, `withValue` runs a block with a read-only view of a key's value.
It uses the same block syntax as `std/tables` and skips the block when the
key is missing.

```nim
let m = toTrieMap({"a": @[1, 2, 3]})
m.withValue("a", v):
  assert v.len == 3        # `v` borrows the stored seq
do:
  echo "no a"              # optional: runs when the key is missing
```

The map is held for the duration of the block (one reference-count
increment), so the block may update it: the update copies the changed path,
and `v` keeps the old value. `v` borrows from the map and is valid only inside
the block: copy it before capturing it in a closure.

`merge` takes the right-hand value for each key present on both sides.
`mergeWith` calls a function once per common key, passing its left and
right values in that order. This also applies when merging a map with
itself. Both operations can share whole branches that occur on one side.

```nim
let defaults = toTrieMap({"width": 80, "height": 24})
let overrides = toTrieMap({"width": 120})
assert defaults.merge(overrides)["width"] == 120

let morning = toTrieMap({"read": 3, "write": 1})
let evening = toTrieMap({"read": 5, "sync": 2})
let totals = morning.mergeWith(evening, proc(a, b: int): int = a + b)
assert totals == toTrieMap({"read": 8, "write": 1, "sync": 2})
```

## OrderedMap

`OrderedMap[K, V]` traverses keys, values, and pairs in insertion order.
Replacing a value keeps its key's position. Deleting and reinserting a key
appends it. Equality and hashing take insertion order into account.

```nim
import std/sequtils
import thetos

var jobs = toOrderedMap({"build": 1, "test": 2, "publish": 3})
let original = jobs
jobs["test"] = 4
assert toSeq(jobs.values) == @[1, 4, 3]
jobs.del("build")
jobs["build"] = 5
assert toSeq(jobs.keys) == @["test", "publish", "build"]
assert toSeq(original.keys) == @["build", "test", "publish"]
```

A `TrieMap` indexes positions in a `TrieVec` of entries. Copies take O(1).
With well-distributed hashes, lookup, insertion, replacement, and ordinary
deletion take O(log32 n). Deletion clears the slot and releases its key and
value in the new version. When more than half the slots are vacant, deletion
also rebuilds the index and vector in O(n log32 n). Iterators skip vacant slots
and visit at most twice as many slots as there are live entries.

## TrieMultiMap

`TrieMultiMap[K, V]` stores each distinct key in one header alongside its hash.
Values for a key occupy consecutive slots in insertion order, including duplicates.
The map handle is two pointers wide. An empty map allocates nothing. The first
32 associations fit in one packed leaf that grows from one value slot. A 32-bit
bitmap marks the start of each key's values, so repeated slots use only their
value storage. A leaf with up to four distinct keys compares keys directly.
Leaves with more keys search by hash.

The 33rd association promotes the leaf to an RRB tree. Its first slot for each
key points to the same boxed header, and the following slots carry an empty
header pointer. Deletion compacts the tree back into one packed leaf once 16
or fewer associations remain. Keys need `hash` and `==`.

```nim
import thetos

var tags = toTrieMultiMap({"nim": 3, "rrb": 9, "nim": 5})
let before = tags
tags.add("nim", 3)
assert tags.len == 4 and tags.keyCount == 2
assert tags.count("nim") == 3
assert tags["nim"] == @[3, 5, 3]
tags.del("nim", 3)                      # remove the first matching value
assert tags["nim"] == @[5, 3] and before["nim"] == @[3, 5]
tags.del("nim")                         # remove the whole key
assert "nim" notin tags
```

`values(key)` iterates a snapshot directly and yields nothing for a missing
key. `m[key]` copies the values into a sequence and raises `KeyError` on a
miss. `keys` yields distinct keys, and `pairs` yields every association.
`insert` and both forms of `erase` return new versions.

Inner nodes record the largest run-header hash in each subtree that contains
a header. Finding a run takes O(log n) for a unique hash among n associations.
When distinct keys share a hash, lookup checks those keys in turn and skips
their value runs. Iterating a run of k values then takes O(k).

## TrieBag

`TrieBag[T]` is a multiset for inventories and frequency counts. It stores
one positive count per distinct item in a `TrieMap`. Copies take O(1), and
`len` and `keyCount` return the total occurrences and distinct items in O(1).

```nim
import thetos

var stock = toTrieBag(["pear", "lime", "pear"])
let restocked = stock.insert("lime", 4)
stock.del("pear")
assert stock.count("pear") == 1
assert restocked.count("pear") == 2 and restocked.count("lime") == 5
assert restocked.len == 7 and restocked.keyCount == 2
```

`add` and `del` change a variable. `insert` and `erase` return a new bag.
Each takes an optional number of occurrences, defaulting to one. Removal
stops at zero and drops the item. A missing item has count zero. An addition
that would take the total past `high(int)` raises `OverflowDefect`.

`items` yields each occurrence, `keys` yields each distinct item, and `pairs`
yields one `(item, count)` per distinct item. All three iterate a snapshot
in unspecified key order.

## TrieSet

`TrieSet[T]` is a hash set built on the same trie as `TrieMap`.

```nim
import thetos

var tags = toTrieSet(["nim", "trie"])
tags.incl "fast"                         # in place
let fewer = tags.erase("trie")           # functional
assert "trie" in tags and "trie" notin fewer

let a = toTrieSet([1, 2, 3, 4])
let b = toTrieSet([3, 4, 5])
assert a + b == toTrieSet([1, 2, 3, 4, 5])   # union
assert a * b == toTrieSet([3, 4])            # intersection
assert a - b == toTrieSet([1, 2])            # difference
assert toTrieSet([3, 4]) <= a                # subset

var removed: seq[int]
for d in diff(a, b):                         # dkAdded or dkRemoved
  if d.kind == dkRemoved:
    removed.add d.item
assert removed.len == 2 and 1 in removed and 2 in removed
```

API: `initTrieSet`, `toTrieSet`, `len`, `contains`/`in`, `incl`, `excl`,
`insert`, `erase`, `items`, `diff`, `+`, `*`, `-`, `<=`, `==`, `hash`, `$`.

Union and intersection traverse the two tries together and reuse shared
branches when combining related snapshots.

## SortedMap and SortedSet

Use `SortedMap[K, V]` and `SortedSet[T]` to visit keys in ascending order
or scan a window of keys. The key type supplies a strict weak order through
`<`. Two keys are equivalent if neither compares smaller than the other.
Both containers keep the first representative. Assigning an equivalent
key to a map replaces its value.

```nim
import std/options
import thetos

var events = toSortedMap({30: "lunch", 10: "breakfast"})
let morning = events.put(20, "coffee")
assert events.len == 2 and morning.lowerBound(15).get.key == 20
var window: seq[string]
for time, event in morning.pairsBetween(10, 20):
  window.add(event)
assert window == @["breakfast", "coffee"]

let days = toSortedSet([5, 1, 3, 1])
assert days.len == 3 and days.lowerBound(2).get == 3
```

Both types share an AVL implementation. Copying a snapshot is O(1).
Lookup, insertion, and deletion take O(log n) tree operations. An edit
copies its search path and shares untouched subtrees. `lowerBound`
returns the first entry at or above the probe, or `none` past the end.
`pairsBetween(low, high)` and `itemsBetween(low, high)` include both
endpoints and take O(log n + k) for k results. Iterators hold a snapshot.
Map `[]` returns the stored value by copy and raises `KeyError` on a miss.
When hashing a sorted collection, its order-equivalent keys must have
equal hashes.

## PriorityQueue

`PriorityQueue[T]` orders items by `<`. `peek` borrows the minimum in O(1).
`push` and `pop` change a queue variable in O(log n), and `insert` and
`popMin` return new versions. `peek`, `pop`, and `popMin` raise
`IndexDefect` on an empty queue. `get` returns an `Option`, and
`getOrDefault` accepts a fallback.

```nim
import thetos/priorityqueue

var deadlines = toPriorityQueue([12, 4, 9])
let saved = deadlines
deadlines.push(3)
assert deadlines.pop() == 3 and saved.peek == 4

let schedule = saved.meld(toPriorityQueue([4, 6]))
assert schedule.len == 5 and schedule.peek == 4
assert schedule.popMin().peek == 4
```

Melding queues of sizes n and m takes O(log(n + 1) + log(m + 1)).
It shares untouched subtrees and keeps every occurrence from both inputs.
`q.meld(q)` doubles each occurrence. Iteration yields a snapshot in
removal order and takes O(n log n) in total. Equal priorities can come
out in any order. Include a sequence number in the comparison key when
ties need a stable order. Equality and hashing use removal order.

## TrieVec

`TrieVec[T]` is an indexed sequence: a 32-way trie with a tail buffer.
Indexing and `[]=` are O(log32 n); `add` and `pop` are amortized O(1).

```nim
import thetos

var v = toTrieVec([1, 2, 3])
v.add 4                                  # in place
v[0] = 10
assert v[0] == 10 and v[^1] == 4
assert v.first == 10 and v.last == 4
assert v.pop() == 4 and v.len == 3

let longer = v.pushBack(99)              # functional versions
let changed = v.put(1, 20)
let doubled = v.update(2, proc(x: int): int = x * 2)
assert v == toTrieVec([10, 2, 3])        # the original is unchanged
assert longer.len == 4 and changed[1] == 20 and doubled[2] == 6
assert v.take(2) == toTrieVec([10, 2])
assert (v & toTrieVec([7])).len == 4     # O(n) in the right operand

var sum = 0
for i, x in v:                           # also `items`
  sum += i * x
assert sum == 2 + 6
```

API: `initTrieVec`, `toTrieVec`, `len`, `high`, `low`, `[]` (also `^i`),
`first`, `last`, `get`, `getOrDefault`, `[]=`, `add`, `pop`, `pushBack`,
`popBack`, `put`, `update`, `updateIt`, `take`, `&`, `items`, `pairs`, `==`,
`hash`, `$`.

## FlexVec

`FlexVec[T]` is a relaxed radix-balanced (RRB) tree, after
`immer::flex_vector`. It has the whole `TrieVec` API, and concatenation,
slicing, `drop`, `insert`, `erase` and `pushFront` are O(log n) and share
structure with their inputs. Leaves hold up to 128 trivially copyable
one-byte elements or up to 32 elements of other types.

```nim
import thetos

let a = toFlexVec([1, 2, 3, 4, 5])
let b = toFlexVec([6, 7, 8])

let both = a & b                         # O(log n) concatenation
assert both.len == 8 and both[5] == 6
assert both[2 .. 4] == toFlexVec([3, 4, 5])   # slice, `^i` works too
assert both.drop(6) == toFlexVec([7, 8])
assert both.take(2) == toFlexVec([1, 2])

let edited = both.insert(1, 100).erase(0).pushFront(0)
assert edited[0] == 0 and edited[1] == 100 and edited.len == 9

let replaced = a.splice(1, 3, b)         # replace 2, 3, 4 with 6, 7, 8
assert replaced == toFlexVec([1, 6, 7, 8, 5])

var log = toFlexVec(["start"])
log.add toFlexVec(["a", "b"])            # in-place append of another FlexVec
assert log.len == 3

let fromTrie = toFlexVec(toTrieVec([1, 2]))   # copies, O(n)
assert fromTrie.len == 2
```

A `FlexVec` built only by appending stays regular and indexes almost as
fast as a `TrieVec` (about 4.8 ns vs 3.4 ns per random lookup on an Apple
M3 Pro). After concatenations, inner nodes carry size tables and lookups
take a few times longer. Use `TrieVec` when you never need the extra
operations.

API: everything `TrieVec` has, plus `drop`, `[a .. b]`, `add` of another
`FlexVec`, `pushFront`, `insert`, `erase`, `splice`, `sameSnapshot`, and `toFlexVec`
from a `TrieVec`.

`splice(start, deleteCount, replacement)` replaces a range and shares
structure with its inputs. A count of zero inserts at `start`, including
at `len`. An empty replacement deletes the range. The entire range must
fit within the vector.

`==` compares elements in order with their own `==`. With Nim's built-in
float equality, a vector containing NaN compares unequal even to itself.
`sameSnapshot(a, b)` checks in O(1) whether both values share the entire
snapshot. Two empty values also match. Use `sameSnapshot(a, b) or a == b`
to accept a reused snapshot immediately and compare elements for other pairs.

### FlexDeque

`FlexDeque[T]` is a `FlexVec` that also keeps its first elements in a head
buffer outside the tree, like the tail. `pushFront` and repeated small
`drop`s become amortized O(1) (about 40 ns and 65 ns, against 600 ns and
250 ns on a 100,000-element `FlexVec`). In exchange a value is one word
larger, and indexing, `[]=`, concatenation, `insert` and `erase` cost a few
percent more. It has the same API, and `&`, `add`, `==` and `sameSnapshot`
accept the two types mixed.

```nim
var queue = toFlexDeque([3, 4])
queue = queue.pushFront(2).pushFront(1)   # amortized O(1)
assert queue == toFlexVec([1, 2, 3, 4])
assert queue.popFirst() == 1              # removes and returns the front item
let flat: FlexVec[int] = toFlexVec(queue) # O(log n); toFlexDeque is O(1)
assert flat.len == 3
```

## MeasuredVec

`MeasuredVec[T, M]` is a persistent vector that keeps running totals of a
measure of its items. The caller defines `measure(item: T): M` for the item
type; `M` needs an associative `+`, and `default(M)` is its zero. Each item is measured
once when it is added, and each subtree caches its count and total, so
`sumBefore(i)` (the total before an index) and `seek` (the first index where
a running total reaches a target) take O(log n), along with indexing,
`insert`, `erase`, `[]=`, `splice`, `take`, `drop` and concatenation. Use it
for a list of chunks, such as the pieces of a document, where a position in
the whole (a byte offset, a line, a scroll offset) must map to a chunk and
back.

```nim
import std/strutils
import thetos

type Size = object
  bytes, lines: int

proc `+`(a, b: Size): Size =
  Size(bytes: a.bytes + b.bytes, lines: a.lines + b.lines)

proc measure(text: string): Size =
  Size(bytes: text.len, lines: text.count('\n'))

var pieces = toMeasuredVec[string, Size](["one\n", "two\nthree\n", "four"])
assert pieces.total == Size(bytes: 18, lines: 3)
assert pieces.sumBefore(2).bytes == 14
# The piece holding byte 6, and the byte where that piece starts:
let found = pieces.seek(proc(sum: Size): bool = sum.bytes > 6)
assert found.index == 1 and found.before.bytes == 4
let edited = pieces.splice(1, 1, ["2\n"])    # `pieces` is unchanged
assert edited.total.lines == 2 and pieces.total.lines == 3
```

`seek(reached)` returns the first index whose running total, through its own
item, satisfies `reached`, and the total before it, or `(len, total)` when
none does. `reached` must stay true once it becomes true as the total grows.
On Nimony, `reached` is a `{.closure.}` proc.

The items live in a join-based AVL tree of `Box` nodes, two allocations per
item. It suits lists of hundreds to thousands of larger items; for many small
items without measures, `FlexVec` is denser and faster.

API: `initMeasuredVec`, `toMeasuredVec`, `len`, `isEmpty`, `[]` (also `^i`),
`measureAt`, `total`, `sumBefore`, `seek`, `add` (an item or another vector),
`&`, `insert`, `[]=`, `erase`, `splice`, `take`, `drop`, `items`, `pairs`,
`==`, `$`. As with `FlexVec`, `insert`, `erase` and `splice` return a new
vector, while `add` and `[]=` update a variable.

## ImmStr

`ImmStr` is an immutable string whose bytes live in one reference-counted
allocation, with a hash computed once. Copying one is O(1), where copying a
`string` copies every byte. That matters inside thetos: path copying copies
the entries of every node it clones, and every `Atom.load` copies its
payload. Use `ImmStr` for keys and values that are copied around a lot.

```nim
import std/hashes
import thetos

let name = toImmStr("wörld")
let greeting = "hello, " & name               # builds a new ImmStr
assert greeting.len == 13 and greeting.runeLen == 12   # bytes vs code points
assert greeting.startsWith("hello") and greeting.find($name) == 7
assert $greeting[7 .. ^1] == "wörld"
assert hash(name) == hash("wörld")             # same hash as the string

var counts = initTrieMap[ImmStr, int]()        # O(1) key copies
counts[name] = 1
assert counts["wörld"] == 1                   # probe directly with a string
```

Maps with `ImmStr` keys accept plain `string` and `ImmStrSlice` probes in
`[]`, `in`, `hasKey`, `get`, and `getOrDefault`. Reading a JSON object
member by name uses the same lookup and avoids allocating a temporary key.

Like `string`, an `ImmStr` holds bytes, so UTF-8 text works as usual:
`len` and indexing count bytes, and `runes`, `runeLen` and `validateUtf8`
work with code points. Use `items` to iterate over bytes or `$value` to make an
independent string. `toCString` borrows a NUL-terminated C pointer. Keep the
owning `ImmStr` alive and treat the C pointer as read-only. Building a new string
(`&`, slicing) copies. Use `FlexStr` for long text that is edited often.

`ImmStr.toOpenArray()` was removed because experimental byte views could expose
mutable access to shared storage.

### Slices and builders

`slice` returns an `ImmStrSlice`: a byte range that shares the string's
storage, so taking or copying one is a reference count increment. A slice
keeps its whole string alive. It reads like an `ImmStr` (`len`, `[]`, `$`,
`items`, `runes`, `find`, `startsWith`, `==`, `cmp`, `hash`; see the API list
below), its hash equals
the hash of the same bytes as a string, and `dest.add slice` appends its
bytes to a `string` without a temporary. `toImmStr(slice)` shares storage
when the slice covers its whole string and copies otherwise.

`ImmStrBuilder` writes bytes straight into an `ImmStr`'s allocation.
`toImmStr(move builder)` freezes them in place when at most a quarter of the
capacity is spare. More slack is trimmed with `realloc`, which may copy, so
reserve the final size up front when it is known. A builder has one owner and cannot be copied.

```nim
let text = toImmStr("see #usage")
let id = text.slice(5 .. ^1)                  # shares text's bytes
let anchors = toTrieMap({toImmStr("usage"): 3})
assert anchors[id] == 3                       # probes without copying

var builder = initImmStrBuilder()
builder.add "section-"
builder.add id
let label = toImmStr(move builder)            # no copy
assert label == "section-usage"
```

Nim's C-family backends use the platform's `memchr` for character and one-byte
pattern searches.

API: `toImmStr`, `len`, `[]` (also `^i` and slices), `isEmpty`,
`toCString`, `$`, `items`, `pairs`, `runes`, `runeLen`,
`validateUtf8`, `&`, `find`, `contains`/`in`, `startsWith`, `endsWith`,
`==`, `cmp`, `<`, `<=`, `hash`, `add` to a `string`, `slice`, `toSlice`.
`ImmStrSlice`: `slice`, `toSlice`, `len`, `[]` (also `^i`), `isEmpty`, `$`,
`items`, `pairs`, `runes`, `runeLen`, `validateUtf8`, `find`,
`contains`/`in`, `startsWith`, `endsWith`, `==`, `cmp`, `<`, `<=`, `hash`,
`add` to a `string`, `toImmStr`. Slice a slice with `slice`, not `[]`.
`ImmStrBuilder`: `initImmStrBuilder`, `reserve`, `add`, `len`, `[]`,
`setLen`, `toImmStr`.

## FlexStr

`FlexStr` is a persistent string: a rope of bytes on the same
relaxed radix-balanced tree as `FlexVec`, with up to 128 bytes per leaf.
Concatenation, slicing, `insert`, `erase` and `replace` are O(log n) and
share structure with their inputs, and every old version stays valid. That
suits text that is edited often and needs history, like an editor buffer
with undo.

```nim
import thetos

var history = @[toFlexStr("hello wörld")]
history.add history[^1].insert(5, ",")            # O(log n) each
history.add history[^1].replace(7 .. 12, "there")
history.add history[^1] & "!"

assert $history[^1] == "hello, there!"
assert $history[0] == "hello wörld"               # every version is intact
assert history[0].runeLen == 11
```

Offsets count bytes, as with `string`; keep them on UTF-8 code point
boundaries. Indexing a single byte is O(log n), so for short strings that
are mostly read, `ImmStr` or `string` is faster.

The string benchmarks compare `string`, `ImmStr` and `FlexStr` across
copying, hashing, reading, building, and editing.
[String benchmarks on arm64 and amd64](docs/benchmark_std_string.md)

API: `toFlexStr`, `len`, `[]` (also `^i` and slices), `take`, `drop`, `&`,
`add`, `insert`, `erase`, `replace`, `isEmpty`, `$`, `toImmStr`, `items`,
`pairs`, `runes`, `runeLen`, `startsWith`, `endsWith`, `==`, `hash`.

## Persistent JSON

Import `thetos/jsonutils` for a persistent `JsonValue`. Its objects use
`TrieMap`, arrays use `FlexVec`, and strings and object keys use `ImmStr`.
Copying a value is O(1). Edits share unchanged subtrees with earlier
versions. Object member order is unspecified.

```nim
import thetos/jsonutils

let before = parseJsonValue("""{"items":[1,2]}""")
let after = before.put("items", before["items"].pushBack(toJson(3)))
assert before["items"].jsonTo(seq[int]) == @[1, 2]
assert after["items"].jsonTo(seq[int]) == @[1, 2, 3]
```

Typed conversions build and read the persistent tree directly. Define
`toJsonHook` and `fromJsonHook` in scope for your type. The conversion
engine prefers a hook that accepts options and also accepts a hook that
omits them. Options propagate to nested fields and collection elements.

```nim
import thetos/jsonutils

type UserId = distinct string

proc toJsonHook(id: UserId, opt: ToJsonOptions): JsonNode =
  newJString(string(id))

proc fromJsonHook(id: var UserId, node: JsonNode, opt: Joptions) =
  id = UserId(node.getStr)

let ids = parseJson("""["user-7"]""").jsonTo(seq[UserId])
assert toJson(ids) == %*["user-7"]
```

Here `JsonNode` aliases `JsonValue`. The hook signatures, option names,
scalar constructors, `add`, and object assignment support common hook bodies
written for `std/[json, jsonutils]`. Switching imports recompiles those hooks
for the chosen node type. `getStr` returns a Nim string and `getImmStr` shares
the stored bytes. Use `put` to replace nested members while retaining snapshots.
Use `toJsonValue` and `toJsonNode` at boundaries with mutable stdlib trees.

Objects and named tuples encode as objects. Positional tuples, arrays, sequences
and sets encode as arrays. `Option.none` and nil references encode as null.
`Joptions` controls missing and extra object fields, and `ToJsonOptions.enumMode`
selects enum ordinals, symbols, or display strings. Node reference and copy modes
both share the persistent snapshot. Serializing node internals with
`joptJsonNodeAsObject` raises `ValueError`. On native Nim, nested case objects
decode using the active discriminators. With `allowMissingKeys`, existing
fields survive partial updates, including fields of sequence elements.
Sparse enums default to display strings, matching Nim 2.2 and 2.4.
Use `-d:nimPreviewJsonutilsHoleyEnum` to encode their ordinals instead.

On native Nim, `copy` shares a snapshot. Object `add` and `delete` update
a variable while earlier snapshots stay unchanged. Hooks can use `contains`,
`keys`, `values`, `getBiggestInt`, and explicit getter defaults such as
`node.getInt(-1)`. The original no-argument scalar getters remain strict.
`getOrDefault` returns JSON null for a missing key. Use `get` to distinguish a
missing key from an explicit null. `pretty` formats through a temporary
stdlib tree. Mutable stdlib fields and reference identity are unavailable.

Decoded `cstring` values and table keys borrow read-only bytes from the
source snapshot. Keep that snapshot alive and unchanged while using them.
Use `string` for owned text. Untyped `pointer` values round-trip as integer
addresses without dereferencing. Never use an address from untrusted JSON.
Typed `ptr T` values require custom hooks.

### Typed JSON options

```nim
import thetos/jsonutils

type
  JobState = enum
    pending = 1
    complete = 5
  Job = object
    jobState: JobState
    elapsedSeconds: float

let job = Job(jobState: complete, elapsedSeconds: NaN)
let wire = job.toJson(ToJsonOptions(
  fieldCase: jfcSnake, enumMode: joptEnumString, nanAsNull: true))
assert wire == %*{"job_state": "complete", "elapsed_seconds": nil}
let decoded = wire.jsonTo(Job, Joptions(
  fieldCase: jfcSnake, enumInput: jeiString, nanAsNull: true))
assert decoded.jobState == complete
assert decoded.elapsedSeconds != decoded.elapsedSeconds
```

| `fieldCase` on encode and decode | JSON key for `HTTPServerID` |
|---|---|
| `jfcOriginal` (default) | `HTTPServerID` |
| `jfcSnake` | `http_server_id` |
| `jfcKebab` | `http-server-id` |
| `jfcCamel` | `httpServerId` |
| `jfcPascal` | `HttpServerId` |
| `jfcUpperSnake` | `HTTP_SERVER_ID` |

Field naming applies recursively to objects, variant tags and named tuples.
Map keys and keys written directly by custom hooks keep their spelling.
By default, decoding requires exact field and enum names. `Joptions(lenient: true)`
ignores ASCII case, underscores and hyphens, accepting mixed styles. Ambiguous
input names raise `ValueError`. Missing and extra keys still require their own
options. JSON syntax and numeric range checks stay strict.

Use `joptEnumInt` to always emit ordinals, including sparse enums, or
`joptEnumString` to emit display strings. The default `jeiEither` accepts
integers and strings (symbol or display name). Set `enumInput` to
`jeiInteger` or `jeiString` to require one representation.

With `nanAsNull`, NaN encodes as null and null decodes to NaN for a float.
The decoder still accepts `"nan"`. Infinities retain their string encoding.
For `Option[float]`, null always decodes to `none`, so enabling this option
loses the distinction between `some(NaN)` and `none`.

### Collection encodings

| Type | JSON form |
|---|---|
| `ImmStr`, `FlexStr` | String |
| `TrieVec`, `FlexVec`, `FlexDeque`, `TrieSet` | Array. Set order is unspecified. |
| `PriorityQueue` | Array in removal order, including duplicates. |
| `SortedSet` | Array in ascending order |
| `TrieMap` or `SortedMap` with string-like keys (`string`, `ImmStr`, `FlexStr`) | Object |
| `TrieMap` or `SortedMap` with other key types | Array of `[key, value]` pairs |
| `OrderedMap` | Array of `[key, value]` pairs in insertion order, including for string keys |
| `TrieMultiMap` | Array of `[key, value]` pairs preserving duplicates. |
| `TrieBag` | Array of `[item, positiveCount]` pairs. Decoding adds counts for repeated items. |
| `Box` | `[]` when empty, `[value]` when populated |

The JSON benchmarks cover text I/O, typed conversions, and edit history.
[JSON benchmarks on arm64 and amd64](docs/benchmark_jsonutils.md)

## Packed JSON

Import `thetos/unstable/packedjson` to validate a document, read a few fields and
forward the original bytes with selected values replaced. This experimental
API preserves whitespace, duplicate keys, escapes and number spelling.

```nim
import thetos/jsonutils
import thetos/unstable/packedjson

let before = parsePackedJson("""{ "id": 7, "tags": ["a","b"] }""")
let saved = before["tags"][1]
let after = before.replacePath(("id",), toJson(1200))
assert saved.getStr == "b"
assert before["id"].getInt == 7
assert $after == """{ "id": 1200, "tags": ["a","b"] }"""
```

Lookups scan the source. Use `JsonValue` for repeated random access or
frequent edits. See [Packed JSON](docs/packed_json.md) for storage,
ownership and benchmark results.

## Box

`Box[T]` holds one immutable value behind a reference count. Copying a box
is O(1) however large the value is, which makes it a cheap way to share a
big object, or to store one inside other containers. Wrapping a plain
object in a `Box` gives an immutable record that can be shared between
threads, for example through an `Atom`.

```nim
import thetos

type Config* = object
  name*: string
  limits*: TrieVec[int]
  retries*: int = 3

boxAccessors(Config)                      # getters: `b.name` for `b[].name`

let a = box(Config(name: "default", limits: toTrieVec([1, 2])))
let b = a                                 # O(1); both share one Config
assert b.name == "default" and b.retries == 3

# `copyWith` returns a new box with some fields replaced; `a` is unchanged.
let c = a.copyWith(name = "prod", retries = 5)
assert a.name == "default" and c.name == "prod" and c.retries == 5

# `update` applies a function to the whole value.
let d = c.update do (cfg: Config) -> Config:
  result = cfg
  result.limits.add 4
assert c.limits.len == 2 and d.limits.len == 3

# `mget` edits in place when this box is the only owner, and copies first
# when the value is shared, so `d` keeps its own limits.
var e = d
e.mget().retries = 7
assert e.retries == 7 and d.retries == 5

assert default(Box[int]).isEmpty           # `[]` on an empty box raises
assert default(Box[Config]).copyWith(name = "x").retries == 3   # starts from defaults
```

`copyWith` takes the value out of the box, assigns the named fields, and boxes
the result. When the box is not used afterwards and nothing else holds it,
the value is moved rather than copied (`move(a).copyWith(...)` forces this).
Field names and visibility are checked as ordinary field assignments, so
private fields stay private.

`mget` gives copy-on-write `var` access for values that are built up or
edited in several steps. It costs one reference-count check when the box is
the only owner and a single copy of the value when it is shared; an empty box
starts from `default(T)`. Like any `var` access it must not be held across a
copy of the same box.

`unsafeGet` borrows the value like `[]` but skips the empty check, so it
cannot raise. Use it in hot paths after checking `isEmpty`: a proc that can
raise makes every caller check for errors, and under `--exceptions:goto` that
check reads a thread-local flag. Reading an empty box with `unsafeGet`
dereferences nil.

`boxAccessors(T)` generates a getter on `Box[T]` for each field of the
object type `T`, exported when the field is. Fields private to another
module are skipped. Getters return `lent` references, except case-object
fields, which are copied.

Every `copyWith` or `update` copies the whole value unless it can be moved, and
`seq`, `string` and `Table` fields are deep copies in Nim. Use `TrieVec`,
`TrieMap` and the other thetos containers for large fields: they copy in
O(1).

`sameBox(a, b)` checks identity: whether two boxes share one allocation.
Unlike `==` it never compares values, so a cache can use it to confirm that a
value is the very one it saw.

API: `box`, `[]`, `unsafeGet`, `get`, `getOrDefault`, `mget`, `copyWith`,
`update`, `updateIt`, `unbox`, `isEmpty`, `sameBox`, `boxAccessors`, `==`,
`hash`, `$`.

## TrieRecord

`TrieRecord[T]` is available on Nim 2. It stores the fields of an object
type `T` as entries in a `TrieMap`. `declareTrieRecord(T)` generates a pure enum
with one member per field (`ConfigField`), a case object for one field's
value, and a getter and setter on `TrieRecord[T]` for each field, so a
record reads and writes like the object. Copying a record is O(1). Setting
a field copies shared nodes along that field's trie path. Each entry has
space for the record's largest field because the fields share a case
object type.

```nim
import thetos

type Config* = object
  name*: string
  retries*: int = 3
  verbose*: bool

declareTrieRecord(Config)             # ConfigField, getters and setters

var a = initTrieRecord[Config]()
assert a.retries == 3 and a.len == 0  # unset fields read their defaults
a.name = "prod"
let b = a.copyWith(retries = 5)       # `a` is unchanged
assert a.retries == 3 and b.retries == 5 and b.name == "prod"
assert ConfigField.retries in b and ConfigField.verbose notin b

# A record remembers which fields were set, so it works as a patch.
let file = initTrieRecord[Config]().copyWith(verbose = true)
let cli = initTrieRecord[Config]().copyWith(retries = 3)  # back to the default
let config = b.merge(file).merge(cli)
assert config.toObject == Config(name: "prod", retries: 3, verbose: true)

# `==` compares values: a field set to its default equals an unset one.
assert a.copyWith(retries = 3) == a
assert not sameEntries(a.copyWith(retries = 3), a)

for field in changes(a, b):           # fields that read differently: retries
  echo field

b.withValue(name, v):                 # borrow a set field without copying it
  assert v == "prod"
do:
  echo "name not set"
```

The record keeps the fields that were set, including fields set to their
defaults, and a field that was never set reads as its default: the default
value given in `T`, or `default` of its type. That splits the API in two:

| | Works on |
|---|---|
| `contains`/`in`, `len`, `keys`, `del`, `merge`, `withValue` | the fields that are set |
| `==`, `hash`, `changes` | field values, using the field types' equality and hash operations |
| `sameEntries`, `entryChanges` | the fields that are set and their values |

`toTrieRecord(obj)` sets every field, so merging it over another record
replaces all of that record's values. `merge(a, b)` keeps `b`'s value for
each field `b` sets. Field types without `==` never compare equal to their
defaults.

Call `declareTrieRecord(T)` once, at top level, where every field of `T` is
visible. `T` must be a non-generic object type with 1 to 256 fields,
including inherited fields. Case branches, `when` sections, and fields
named `hash` or `toObject` are unsupported. Getters and setters are
exported when their field is. A field whose type has no valid default
needs an explicit default on `T`. Getters return copies. Use `withValue` to
read a large field without copying it.

API: `declareTrieRecord`, `initTrieRecord`, the field getters and setters,
`withValue`, `copyWith`, `toTrieRecord`, `toObject`, `contains`, `del`,
`len`, `keys`, `merge`, `changes`, `sameEntries`, `entryChanges`, `==`,
`hash`, `$`.

## SharedPtr

`thetos/sharedptr` provides a copyable, shared owner for a mutable value.
It can replace `threading/smartptrs` when only `SharedPtr` is needed:

```nim
import thetos/sharedptr

let a = newSharedPtr(12)
let b = a
inc b[]
assert a[] == 13
```

`p[]` returns a mutable borrow of the payload, even through a `let` handle.
`p[] = value` replaces the payload seen by all copies.

The reference count is atomic with threads enabled. It protects the value's
lifetime only: synchronize access whenever a shared value can be mutated
concurrently. Payloads crossing threads must be safe to access and destroy on
those threads. Construction accepts isolated values, including values accepted
by `isolate`; use `unsafeIsolate` only when its isolation contract holds.
Reference cycles are not collected. This module currently targets Nim.

## Atom

`Atom[T]` is the one place shared state changes. Threads `load` a
snapshot, compute a new version with the persistent containers, and
publish it with `store`, `exchange` or `update` (a compare-and-swap loop).
None of these take a lock. An atom is a location, not a value: it cannot
be copied, so keep it in a global or in shared memory.

```nim
import std/typedthreads
import thetos

var state: Atom[TrieMap[int, string]]

proc worker(id: int) {.thread.} =
  for i in 0 ..< 1000:
    state.update(proc(m: TrieMap[int, string]): TrieMap[int, string] =
      m.put(id * 1000 + i, $i))

var ts: array[4, Thread[int]]
for i in 0 ..< ts.len:
  createThread(ts[i], worker, i)
joinThreads(ts)
assert state.load().len == 4000
```

`update` may call its function more than once under contention, so the
function should have no side effects. The other operations:

```nim
import thetos

var current = initAtom(toTrieSet([1]))
let snapshot = current.load()            # O(1)
current.store(snapshot.insert(2))
let previous = current.exchange(toTrieSet([9]))
assert previous == toTrieSet([1, 2])
assert snapshot == toTrieSet([1])        # snapshots never change

# `diff` shows what other threads changed since a snapshot.
var added: seq[int]
for d in diff(snapshot, current.load()):
  if d.kind == dkAdded:
    added.add d.item
assert added == @[9]
```

API: `initAtom`, `load`, `store`, `exchange`, `update`, `updateIt`.

### AtomRef

An `Atom` is a location, so it cannot be copied or passed around.
`AtomRef[T]` is a reference-counted handle to one shared atom: copies are
O(1) and share it, so you can store a handle in other objects or give one
to each thread, and every holder sees every update. The atom is freed when
the last handle goes away. This is what `std::shared_ptr<immer::atom<T>>`
does in C++.

Each store also bumps a version counter. A holder that keeps a snapshot can
call `refresh` as often as it likes: it costs one atomic read, and reloads
the snapshot only when something was stored since.

```nim
import std/typedthreads
import thetos

let settings = newAtomRef(toTrieMap({"mode": "fast"}))

proc worker(s: AtomRef[TrieMap[string, string]]) {.thread.} =
  var snapshot: TrieMap[string, string]
  var seen = -1                          # forces the first load
  while true:
    if s.refresh(snapshot, seen):        # reloads only after a store
      if snapshot.getOrDefault("mode") == "stop":
        break

var t: Thread[AtomRef[TrieMap[string, string]]]
createThread(t, worker, settings)        # the thread gets its own handle
settings.update do (m: TrieMap[string, string]) -> TrieMap[string, string]:
  m.put("mode", "stop")
joinThread(t)
assert settings.version == 1
```

`AtomRef` has the same `load`, `store`, `exchange` and `update` as `Atom`,
and the same compile-time check on what `T` may hold. `==` and `hash`
compare which atom two handles refer to, not the values.

API: `newAtomRef`, `load`, `store`, `exchange`, `update`, `updateIt`,
`version`, `refresh`, `isNil`, `==`, `hash`, `$`.

## Locks

Use these locks when threads need to update related pieces of shared mutable
state together, such as a queue's index and count. Both are opt-in modules
under `thetos/locks/`.

### SpinLock

Import `thetos/locks/spinlock` to guard very short critical sections within one
process. A default `SpinLock` starts unlocked. Acquire and release it on the
same thread.

```nim
import thetos/locks/spinlock

var lock: SpinLock
var pending: int

withLock lock:
  inc pending
```

`withLock` releases the lock on scope exit, including when the body raises.
`tryAcquire` returns immediately, while `acquire` waits by polling. The lock
is non-reentrant. Use `std/locks.Lock` for sections that may block or run long
enough to keep other threads spinning.

API: `tryAcquire`, `acquire`, `release`, `withLock`.

### AdaptiveLock

Import `thetos/locks/adaptivelock` when you need many small locks and want waiting
threads to sleep under sustained contention. Each `AdaptiveLock` occupies
one byte. An uncontended acquire uses one compare-and-swap. A contending
thread backs off between polls, then parks on a queue keyed by the lock's
address. Release normally wakes one waiter to compete with active threads.
Under sustained contention each bucket periodically hands ownership directly
to the oldest waiter for the lock being released. Acquisition order is unspecified.

A default `AdaptiveLock` starts unlocked. Keep it at a stable address once
shared, and acquire and release it on the same thread. It is non-reentrant
and uses the same `tryAcquire`, `acquire`, `release`, and `withLock` API as
`SpinLock`. The two modules can be imported together.

Both lock types reject ordinary copying, last-use moves, direct `move`, and
direct `swap`. Put each lock in its final storage before publishing its
address. Nim can relocate an entire enclosing value or the backing storage of
a growing sequence without calling the element's hooks. For a growable
collection, store references or pointers to separately allocated lock owners.

The adaptive lock follows WebKit's bounded backoff, validated parking, and
barging with periodic direct handoff. Thetos uses a fixed one-millisecond
handoff interval per active bucket and a stack waiter with its own condition
variable for each park. See WebKit's [SpinBackoff](https://github.com/WebKit/WebKit/blob/9240ff34eb906e41a035e152f4a76b17055fa54c/Source/WTF/wtf/SpinBackoff.h),
[lock algorithm](https://github.com/WebKit/WebKit/blob/9240ff34eb906e41a035e152f4a76b17055fa54c/Source/WTF/wtf/LockAlgorithmInlines.h),
and [parking lot](https://github.com/WebKit/WebKit/blob/9240ff34eb906e41a035e152f4a76b17055fa54c/Source/WTF/wtf/ParkingLot.cpp).

### Lock footprint and throughput

Putting a lock on each shared object lets threads update different objects
independently. The one-byte lock also keeps more objects in cache. On a
12-core Apple M3 Pro, one worker updated a million `uint64` counters in
shuffled order. Each locked object contained its own lock. The array sizes
include alignment padding, and the times are medians from the same C++ build.

| Lock | Array size (MB) | Update time (ns/op) |
|---|---:|---:|
| Unlocked | 8 | 1.03 |
| Thetos `AdaptiveLock` | 16 | 3.42 |
| WebKit `WTF::Lock` | 16 | 3.21 |
| Nim `std/locks.Lock` | 72 | 23.10 |

With 128 workers incrementing **one shared counter** on the same machine,
Thetos took 125.2 ns/op and WebKit took 81.6 ns/op. With 128 rounds of
arithmetic inside the critical section, they took 2,309.9 and 2,223.6 ns/op
respectively. The short counter timings varied between runs at this level of
oversubscription. [Full results, workload definitions, and benchmark commands](benchmarks/lock-results.md)

## Thread-safety contract

* Containers can be shared and copied between threads freely. A copy is an
  atomic increment, and nothing reachable from a shared node is ever
  written.
* Element types must themselves be safe to copy from several threads.
  Plain values, `string`, `seq` and thetos containers are. Nim `ref`
  values and closures are only safe under `--mm:atomicArc`, because
  `arc`/`orc` count them non-atomically.
* `Atom[T]` checks this at compile time. Under `--mm:arc` or `--mm:orc`
  with threads on, an `Atom` whose `T` holds a `ref` or closure, at any
  depth and including inside thetos containers, fails to compile. Build
  with `--mm:atomicArc`, or define `thetosUnsafeRefAtom` to turn the check
  off. Passing such values between threads some other way, such as
  `createThread` arguments or channels, is not checked.
* `Atom` is lock-free. It uses split reference counting: the atom word packs
  the cell pointer with a count of in-flight loads (16 bits on 64-bit
  targets, 32 on 32-bit). The old cell stays alive while the writer
  accounts for any in-flight loads. Every store installs a fresh cell,
  so pointer equality has no ABA problem. `update` may call its function
  more than once under contention.
* Under ORC, reference cycles that pass through an thetos container are
  not collected. Persistent values cannot form cycles on their own.

## Thread-local containers

Atomic reference counts cost a little on every copy and update. For values
that never leave one thread, `thetos/local` has the same containers with
plain counts: `local.TrieMap`, `local.OrderedMap`, `local.TrieMultiMap`,
`local.TrieBag`, `local.TrieSet`, `local.SortedMap`, `local.SortedSet`, `local.TrieVec`,
`local.FlexVec`, `local.PriorityQueue`, and `local.Box`. They are built from the same source and
have the same API, but they are distinct types, so a program can use both
kinds side by side.

```nim
import thetos
import thetos/local

# Thread-local scratch state: plain reference counts.
var seen = local.initTrieSet[string]()
for word in ["a", "b", "a"]:
  seen.incl word
assert seen.len == 2

# State shared between threads: atomic reference counts, published through
# an Atom.
var shared: Atom[thetos.TrieMap[string, int]]
shared.store(thetos.toTrieMap({"words": seen.len}))
assert shared.load()["words"] == 2
```

When both modules are imported, qualify types and constructors with the
module name (`local.toTrieVec(...)`, `thetos.TrieMap[K, V]`); other procs
resolve by argument type. Use `thetos.box(x)` for a shared box and
`local.box(x)` for a thread-local box.

With threads enabled, `Atom` rejects thread-local containers in its payload
type, including through aliases and nested fields. Keep these values on the
thread that made them, including when using `createThread` or channels.

On an Apple M3 Pro, plain counts made persistent updates of shared maps and
sets about 20% faster and in-place vector `[]=` about 2 ns faster. Lookups,
iteration and building a container you own alone barely changed.

### Builds without threads

A program built with `--threads:off` cannot share values between threads
at all, so the containers in `thetos` use plain counts there too,
automatically. Nothing in the API changes, and `Atom` still works.

## Append-only storage

On Nim 2, `thetos/flashmap` provides a `FlashMap` for caller-managed storage,
including flash accessed through a driver on a microcontroller without an MMU.
It maps `uint32` keys to fixed-width byte arrays. Updates append immutable
records and replace a small root ID. An explicit `collect` phase copies the
records reachable from the roots you keep into a different storage area. The
[FlashMap guide](docs/flash_map.md) describes the callbacks, the collection
threshold, and how to publish roots before erasing the old area.

## Shared memory

On Nim 2, `thetos/shm/collections` shares read-only vectors, maps, and sets
across processes on little-endian POSIX and Windows hosts. Readers can
look up entries and open nested collection views directly in the mapping.
`thetos/shm/vecsnapshot` also provides a fixed-width `TrieVec[uint32]` format
that works on Nim 2 and Nimony. See the [shared memory guide](docs/shared_memory.md).

## Known limitations

* On Nim 2, if an element's `=copy` hook raises during `add(openArray)`, elements
  already appended remain in the vector. Both `TrieVec` and `FlexVec`
  release partially copied elements and temporary nodes when a copy raises,
  including with plain reference counts.
* thetos requires Nim 2.2.12 or later. Nim 2.2.10 can leak allocations when
  a copy raises during a vector update or `Atom.update`.

## Nimony compatibility

Use `import thetos` for the persistent collections, `Box`, `Atom`, and
`AtomRef` on Nimony's C backend. The module-specific imports also work,
including `thetos/local`, `thetos/jsonutils`, `thetos/shm/vecsnapshot`,
and both lock modules. CI uses Nimony 0.6.5 at commit `7c20d20f7`.

* Container elements must have nonraising `=copy` hooks, including their
  nested fields. If a copy raises, behavior is undefined. The compiler can
  continue with a partially copied value. [Nimony issue #3296](https://github.com/nim-lang/nimony/issues/3296)
* Use nonraising `hash`, `==`, and `<` operators for keys and elements.
  An `update` or `mergeWith` callback can raise. Declare a raising callback
  with `{.raises.}` and handle or propagate the error at the call site.
* `Box.copyWith` takes a named tuple literal on Nimony, for example
  `config.copyWith((name: "prod", retries: 5))`. `boxAccessors(Config)`
  generates the usual field getters.
* `JsonParsingError` maps to Nimony's `ValueError` code. `toJsonNode`
  returns an independent cursor-backed `std/json` node.
* `MeasuredVec.seek` takes a `{.closure.}` proc on Nimony. Declare the
  `measure` proc and the measure type's `+` at module scope, where the
  vector's procs can find them.
* Direct calls such as `pushBack[string](v, s)` work. Nimony 0.6.5 can
  fail during code generation when a partially specialized FlexVec proc
  is assigned to a variable, such as `let append = flexvec.pushBack[string]`.

Run the Nimony suite from the repository root.

```sh
for test in tests/nimony/t*.nim; do
  nimony c -r --path:src -d:thetosTrackAllocs -d:thetosDebug "$test" || exit 1
done
```

## References

The data structures follow these papers:

* Phil Bagwell. *Ideal Hash Trees.* EPFL technical report, 2001. The hash
  array mapped trie (HAMT).
* Michael J. Steindorfer and Jurgen J. Vinju. *Optimizing Hash-Array Mapped
  Tries for Fast and Lean Immutable JVM Collections.* OOPSLA 2015. CHAMP,
  the HAMT variant behind `TrieMap` and `TrieSet`, and the basis for `diff`.
* Phil Bagwell and Tiark Rompf. *RRB-Trees: Efficient Immutable Vectors.*
  EPFL technical report, 2011. Relaxed radix-balanced trees, behind
  `FlexVec` and `FlexStr`; `TrieVec` is the regular (unrelaxed) case.
* Nicolas Stucki, Tiark Rompf, Vlad Ureche and Phil Bagwell. *RRB Vector:
  A Practical General Purpose Immutable Sequence.* ICFP 2015.
* Jean Niklas L'orange. *Improving RRB-Tree Performance through
  Transience.* Master's thesis, NTNU, 2014. The concatenation rebalancing
  plan that `FlexVec` uses.
* Juan Pedro Bolívar Puente. *Persistence for the Masses: RRB-Vectors in a
  Systems Language.* ICFP 2017. The design of immer, which thetos follows.
* Anthony Williams. *C++ Concurrency in Action*, 2nd edition, 2019. Split
  reference counting, which `Atom` uses for lock-free loads.

## Development

```sh
atlas install               # dependencies (none at the moment)
nim test                    # all tests with the default config (atomicArc)
nim testAll                 # arc, orc and atomicArc in debug and release
nim testThreadsOff          # container tests with --threads:off
nim testLocal               # container tests against thetos/local
nim r tests/ttriemap.nim    # one test file
atlas-run tests -- --skipParentCfg --threads:on --mm:arc   # what CI runs, in parallel
```

`tests/tleaks.nim` builds with `-d:thetosTrackAllocs` and checks that
every node is freed. The test suite is also clean under AddressSanitizer
and ThreadSanitizer:

```sh
nim c -r --skipParentCfg --threads:on --mm:arc -d:useMalloc --cc:clang \
  --passC:-fsanitize=thread --passL:-fsanitize=thread tests/tthreads.nim
```
