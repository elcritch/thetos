when (defined(posix) or defined(windows)) and cpuEndian == littleEndian:
  import std/[hashes, options, os, osproc, sequtils, tempfiles, unittest]
  when defined(windows):
    import std/winlean
    template nativeHandle(file: File): untyped =
      Handle(getOsFileHandle(file))

  else:
    import std/posix
    from std/strutils import parseInt
    template nativeHandle(file: File): untyped =
      getFileHandle(file)

  import thetos
  import thetos/shm/collections

  type
    RowKind = enum
      Small
      Large

    Row = object
      kind: RowKind
      count: uint32
      priority: range[1 .. 4] = 2

    Rows = FlexVec[Row]
    Catalog = TrieMap[string, Rows]

    CollidingKey = object
      number: int

    RawPointer = object
      address: pointer

    Variant = object
      case marked: bool
      of true:
        count: int
      else:
        text: uint64

  proc hash(key: CollidingKey): Hash =
    # The mixed hash starts at slot 31 of 32, forcing a probe across zero.
    29

  const
    schema = 0xe9a203'u64
    row = Row(kind: Large, count: 25, priority: 3)

  proc catalog(): Catalog =
    toTrieMap({"rows": toFlexVec([row, Row(count: 12)]), "empty": Rows()})

  template withTempFile(file, path, body: untyped) =
    block:
      let (file, path) = createTempFile("thetos-collections-", ".bin")
      defer:
        close(file)
        removeFile(path)
      body

  proc roundTrip[T](value: T): Snapshot[T] =
    withTempFile(file, path):
      writeSnapshot(nativeHandle(file), value)
      result = openSnapshot(nativeHandle(file), T)

  proc imageBytes[T](value: T): string =
    withTempFile(file, path):
      writeSnapshot(nativeHandle(file), value)
      result = readFile(path)

  proc writeAs[T, Layout](file: File, value: T, _: typedesc[Layout]) =
    var bytes = imageBytes(value)
    let fingerprint = snapshotLayoutHash(Layout)
    copyMem(addr bytes[8], addr fingerprint, sizeof(fingerprint))
    file.write(bytes)
    file.flushFile()

  proc checkCatalog(snapshot: Snapshot[Catalog]) =
    doAssert snapshot.len == 2
    doAssert "rows" in snapshot and "absent" notin snapshot
    let rows = snapshot.viewAt("rows")
    doAssert rows.len == 2 and rows[0] == row and rows[1].priority == 2
    doAssert snapshot["empty"].len == 0
    doAssert snapshot.toValue == catalog()

  if paramCount() == 2 and paramStr(1) == "--open-collection-mapping":
    when defined(windows):
      checkCatalog(openSnapshotMapping(paramStr(2), Catalog, schema))
    else:
      let fd = cint(parseInt(paramStr(2)))
      let snapshot = openSnapshot(fd, Catalog, schema)
      doAssert posix.close(fd) == 0
      checkCatalog(snapshot)
    quit(0)

  suite "typed shared collection snapshots":
    test "nested views retain the mapping after handles and parent views close":
      let child = block:
        let (file, path) = createTempFile("thetos-collections-", ".bin")
        defer:
          close(file)
          removeFile(path)
        setFilePos(file, 3)
        var original = catalog()
        writeSnapshot(nativeHandle(file), original, schema)
        check getFilePos(file) == 3
        original.del("rows")
        let snapshot = openSnapshot(nativeHandle(file), Catalog, schema)
        check getFilePos(file) == 3
        checkCatalog(snapshot)
        snapshot.viewAt("rows")
      check child[0] == row
      check child.viewAt(1).toValue.count == 12
      check toSeq(child) == @[row, Row(count: 12)]
      expect IndexDefect:
        discard child[-1]
      expect IndexDefect:
        discard child[high(int)]
      check Snapshot[Catalog]().len == 0

    test "hash collisions preserve all keys and distinguish missing keys":
      var source = initTrieMap[CollidingKey, string]()
      for i in 0 ..< 11:
        source[CollidingKey(number: i)] =
          if i == 0:
            ""
          else:
            $i
      let snapshot = roundTrip(source)
      check snapshot.len == source.len
      for key, value in source:
        check key in snapshot
        check snapshot[key] == value
      for key, value in snapshot:
        check value == source[key]
      check snapshot.toValue == source
      let missing = CollidingKey(number: 11)
      check missing notin snapshot
      expect KeyError:
        discard snapshot[missing]
      expect KeyError:
        discard snapshot.viewAt(missing)

    test "ordered and sorted maps keep iteration and lookup semantics":
      let entries = [("z", 1), ("a", 2), ("c", 3)]
      let ordered = roundTrip(toOrderedMap(entries))
      let sorted = roundTrip(toSortedMap(entries))
      check ordered["a"] == 2 and sorted["a"] == 2
      check toSeq(ordered.keys) == @["z", "a", "c"]
      check toSeq(sorted.keys) == @["a", "c", "z"]
      check "b" notin sorted and "z" in sorted
      check ordered.toValue == toOrderedMap(entries)
      check sorted.toValue == toSortedMap(entries)

    test "hash and sorted sets can be queried without materializing them":
      let keys = ["z", "", "a"]
      let hashSet = roundTrip(toTrieSet(keys))
      let sorted = roundTrip(toSortedSet(keys))
      check "" in hashSet and "" in sorted
      check "b" notin hashSet and "b" notin sorted
      check toSeq(sorted) == @["", "a", "z"]
      check hashSet.toValue == toTrieSet(keys)
      check sorted.toValue == toSortedSet(keys)
      check roundTrip(initTrieSet[string]()).len == 0

    test "vector families retain order and can contain other types":
      let elements = [toFlexStr("ab\0c"), toFlexStr(""), toFlexStr("d")]
      let deque = roundTrip(toFlexDeque(elements))
      let immutable = roundTrip(toImmVec(elements))
      let trie = roundTrip(toTrieVec(elements))
      check $deque[0] == "ab\0c"
      check immutable[2] == elements[2]
      check trie.toValue == toTrieVec(elements)
      check toSeq(trie.pairs) == @[(0, elements[0]), (1, elements[1]), (2, elements[2])]
      check roundTrip((label: some(toImmStr("x")), values: @[1, 2])).toValue ==
        (label: some(toImmStr("x")), values: @[1, 2])
      let fixed = [1'i32, 2'i32, 3'i32]
      check roundTrip(fixed).toValue == fixed

    test "layout and caller schema mismatches fail before returning a view":
      withTempFile(file, path):
        let fd = nativeHandle(file)
        writeSnapshot(fd, catalog(), schema)
        expect ValueError:
          discard openSnapshot(fd, Catalog, schema + 1)
        expect ValueError:
          discard openSnapshot(fd, TrieMap[string, TrieVec[Row]], schema)
        expect ValueError:
          writeSnapshot(fd, catalog(), schema)
        checkCatalog(openSnapshot(fd, Catalog, schema))
      check snapshotLayoutHash(Catalog, schema) != snapshotLayoutHash(Catalog)
      check not compiles(snapshotLayoutHash(TrieVec[RawPointer]))
      check not compiles(snapshotLayoutHash(TrieVec[Variant]))
      check not compiles(snapshotLayoutHash(TrieVec[ref int]))

    test "the layout fingerprint describes scalar, collection and field shapes":
      type
        Separate = tuple[x: tuple[a: int], y: int]
        Nested = tuple[x: tuple[a, y: int]]

      check snapshotLayoutHash(int64) != snapshotLayoutHash(float64)
      check snapshotLayoutHash(int64) != snapshotLayoutHash(uint64)
      check snapshotLayoutHash(TrieVec[int]) != snapshotLayoutHash(FlexVec[int])
      check snapshotLayoutHash(array[3, int]) != snapshotLayoutHash(array[1 .. 3, int])
      check snapshotLayoutHash(Separate) != snapshotLayoutHash(Nested)

    test "legacy typed fingerprints are rejected before creating a view":
      withTempFile(file, path):
        var image = imageBytes(toTrieVec([23]))
        image[4] = '\x01'
        file.write(image)
        file.flushFile()
        expect ValueError:
          discard openSnapshot(nativeHandle(file), TrieVec[int])

    test "root and nested array views reject counts inconsistent with their type":
      type Pair = array[2, int]
      withTempFile(file, path):
        writeAs(file, [1, 2, 3], Pair)
        expect ValueError:
          discard openSnapshot(nativeHandle(file), Pair)
      withTempFile(file, path):
        writeAs(file, toTrieVec([[1, 2, 3]]), TrieVec[Pair])
        let snapshot = openSnapshot(nativeHandle(file), TrieVec[Pair])
        expect ValueError:
          discard snapshot.viewAt(0)
      withTempFile(file, path):
        writeAs(file, toTrieMap({"row": [1, 2, 3]}), TrieMap[string, Pair])
        let snapshot = openSnapshot(nativeHandle(file), TrieMap[string, Pair])
        expect ValueError:
          discard snapshot.viewAt("row")

    test "truncated input and out-of-bounds nested offsets are rejected":
      var bytes: string
      withTempFile(file, path):
        writeSnapshot(nativeHandle(file), toTrieVec([@[17'u32]]))
        bytes = readFile(path)
      withTempFile(file, path):
        file.write(bytes[0 ..< bytes.len - 1])
        file.flushFile()
        expect ValueError:
          discard openSnapshot(nativeHandle(file), TrieVec[seq[uint32]])
      withTempFile(file, path):
        # The nested vector starts at byte 40 and its first offset is at 48.
        bytes[48] = '\xff'
        file.write(bytes)
        file.flushFile()
        let root = openSnapshot(nativeHandle(file), TrieVec[seq[uint32]])
        let child = root.viewAt(0)
        expect ValueError:
          discard child[0]

    test "an invalid mapped hash slot cannot be used as an entry offset":
      var bytes: string
      withTempFile(file, path):
        writeSnapshot(nativeHandle(file), toTrieMap({1: "one"}))
        bytes = readFile(path)
      withTempFile(file, path):
        # Both slots refer past the single entry.
        bytes[48] = '\x02'
        bytes[56] = '\x02'
        file.write(bytes)
        file.flushFile()
        let snapshot = openSnapshot(nativeHandle(file), TrieMap[int, string])
        expect ValueError:
          discard snapshot[1]

    test "a separate process opens the same collection mapping":
      var argument: string
      when defined(windows):
        argument = "Local\\thetos-collections-" & $getCurrentProcessId()
        let handle = createSnapshotMapping(catalog(), argument, schema)
        defer:
          discard closeHandle(handle)
        checkCatalog(openSnapshotMapping(handle, Catalog, schema))
      else:
        let name = "/thetos-collections-" & $getpid()
        let writer = shm_open(name.cstring, O_RDWR or O_CREAT or O_EXCL, Mode(0o600))
        require writer >= 0
        defer:
          discard posix.close(writer)
        try:
          writeSnapshot(writer, catalog(), schema)
          let reader = shm_open(name.cstring, O_RDONLY, Mode(0))
          require reader >= 0
          let fd = dup(reader) # clear FD_CLOEXEC for the child
          discard posix.close(reader)
          require fd >= 0
          argument = $fd
        finally:
          discard shm_unlink(name.cstring)
        defer:
          discard posix.close(cint(parseInt(argument)))
      let process = startProcess(
        getAppFilename(),
        args = ["--open-collection-mapping", argument],
        options = {poParentStreams},
      )
      defer:
        process.close()
      check process.waitForExit() == 0
