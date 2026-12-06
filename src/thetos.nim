## thetos: persistent, immutable data structures for Nim, after the C++
## library immer.
##
## * `TrieMap[K, V] <thetos/triemap.html>`_: CHAMP hash map
## * `OrderedMap[K, V] <thetos/orderedmap.html>`_: insertion-ordered hash map
## * `TrieMultiMap[K, V] <thetos/triemultimap.html>`_: RRB hash multimap
## * `TrieBag[T] <thetos/triebag.html>`_: counted multiset
## * `TrieSet[T] <thetos/trieset.html>`_: CHAMP hash set
## * `SortedMap[K, V] <thetos/sortedmap.html>`_ and
##   `SortedSet[T] <thetos/sortedset.html>`_: comparison-ordered AVL trees
## * `PriorityQueue[T] <thetos/priorityqueue.html>`_: meldable min-priority queue
## * `TrieVec[T] <thetos/trievec.html>`_: radix-balanced vector
## * `ImmVec[T] <thetos/immvec.html>`_: immutable vector with flat storage
## * `MeasuredVec[T, M] <thetos/measuredvec.html>`_: persistent vector with
##   running totals of its items' measures, for O(log n) offset lookups
## * `FlexVec[T] <thetos/flexvec.html>`_: relaxed radix-balanced vector with
##   O(log n) concatenation and slicing, and `FlexDeque[T]`, the same with
##   amortized O(1) `pushFront`
## * `Box[T] <thetos/box.html>`_: shared immutable value
## * `TrieRecord[T] <thetos/trierecord.html>`_: the fields of an object type
##   stored sparsely in a `TrieMap`, with generated getters and setters
## * `ImmStr <thetos/immstr.html>`_: immutable string with O(1) copies
## * `FlexStr <thetos/flexstr.html>`_: persistent string (rope) with
##   O(log n) concatenation, slicing and editing
## * `Atom[T] <thetos/atom.html>`_: lock-free cell for publishing new
##   versions between threads, and `AtomRef[T]`, a copyable handle to one
##   shared atom
##
## All containers are value types with O(1) copies and structural sharing.
## Nodes use atomic reference counts and are never mutated while shared,
## so values can be passed between threads under `--mm:arc`, `orc` or
## `atomicArc` without locks.
##
## `thetos/local <thetos/local.html>`_ has thread-local variants of the
## containers (`local.TrieMap` and so on) with plain, non-atomic reference
## counts, for values that never leave one thread. It is not exported from
## this module. A program built with `--threads:off` cannot share values
## between threads at all, so there every container uses plain counts.

import
  thetos/[
    triemap, orderedmap, triemultimap, triebag, trieset, sortedmap, sortedset, trievec,
    flexvec, immvec, measuredvec, atom, immstr, flexstr, priorityqueue,
  ]
# Imported under another name, so that `thetos.box` names the proc rather than
# also naming the module.
import thetos/box as boxes
export
  triemap, orderedmap, triemultimap, triebag, trieset, sortedmap, sortedset, trievec,
  flexvec, immvec, measuredvec, boxes, atom, immstr, flexstr, priorityqueue

when not defined(nimony):
  import thetos/trierecord
  export trierecord
