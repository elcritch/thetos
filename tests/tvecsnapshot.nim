when defined(posix):
  import std/[os, oserrors, osproc, posix, sequtils, strutils, tempfiles, unittest]
  import thetos/[trievec, vecsnapshot]

  when compileOption("threads"):
    import std/[locks, typedthreads]

    type WorkerInput = tuple[snapshot: Uint32Snapshot, gate: ptr Lock]

    proc readInThread(input: WorkerInput) {.thread.} =
      withLock input.gate[]:
        discard # the parent releases its view before opening the gate
      for i in 0 ..< 500:
        let copy = `=dup`(input.snapshot)
        doAssert copy[i mod 2] == [0x01234567'u32, high(uint32)][i mod 2]

  const
    header = "TV32\x01\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00\x00"
    fixture = header & "\x67\x45\x23\x01\xff\xff\xff\xff"

  # Re-exec this test binary so the reader has a fresh address space. The
  # inherited descriptor is its only reference to the unlinked shared object.
  if paramCount() == 2 and paramStr(1) == "--read-shared-vector":
    let fd = cint(parseInt(paramStr(2)))
    let snapshot = openUint32Snapshot(fd)
    doAssert posix.close(fd) == 0
    doAssert toSeq(snapshot) == @[0x01234567'u32, high(uint32)]
    quit(0)

  template withTempFile(file, path, body: untyped) =
    block:
      let (file, path) = createTempFile("thetos-vec-", ".bin")
      defer:
        close(file)
        removeFile(path)
      body

  proc sharedFixture(): cint =
    let name = "/thetos-vec-" & $getpid()
    let writer = shm_open(name.cstring, O_RDWR or O_CREAT or O_EXCL, Mode(0o600))
    if writer < 0:
      raiseOSError(osLastError())
    defer:
      discard posix.close(writer)
      doAssert shm_unlink(name.cstring) == 0
    writeUint32Snapshot(writer, toTrieVec([0x01234567'u32, high(uint32)]))
    let reader = shm_open(name.cstring, O_RDONLY, Mode(0))
    if reader < 0:
      raiseOSError(osLastError())
    defer:
      discard posix.close(reader)
    # shm_open sets FD_CLOEXEC. A new duplicate survives exec.
    result = dup(reader)
    if result < 0:
      raiseOSError(osLastError())

  suite "read-only uint32 vector snapshots":
    test "writer matches the little-endian byte fixture and preserves the cursor":
      withTempFile(file, path):
        let fd = getFileHandle(file)
        check lseek(fd, 7, SEEK_SET) == 7
        writeUint32Snapshot(fd, toTrieVec([0x01234567'u32, high(uint32)]))
        check readFile(path) == fixture
        check lseek(fd, 0, SEEK_CUR) == 7
        expect ValueError:
          writeUint32Snapshot(fd, initTrieVec[uint32]())
        check readFile(path) == fixture

    test "independent fixture maps read-only and survives closing its descriptor":
      var snapshot: Uint32Snapshot
      withTempFile(file, path):
        file.write(fixture & "\x00\x00\x00\x00")
        file.flushFile()
        let reader = posix.open(path.cstring, O_RDONLY)
        require reader >= 0
        try:
          check lseek(reader, 6, SEEK_SET) == 6
          snapshot = openUint32Snapshot(reader)
          check lseek(reader, 0, SEEK_CUR) == 6
        finally:
          check posix.close(reader) == 0
      check snapshot.len == 2
      check snapshot[0] == 0x01234567'u32
      check snapshot[1] == high(uint32)
      for index in [low(int), -1, 2, high(int)]:
        expect IndexDefect:
          discard snapshot[index]

    test "empty vectors and default handles have no elements":
      withTempFile(file, path):
        writeUint32Snapshot(getFileHandle(file), initTrieVec[uint32]())
        check readFile(path) == "TV32\x01\x00\x00\x00" & repeat('\0', 8)
        for empty in [openUint32Snapshot(getFileHandle(file)), Uint32Snapshot()]:
          check empty.len == 0
          check toSeq(empty).len == 0
          expect IndexDefect:
            discard empty[0]

    test "multiple pages keep the original vector and iteration pins its view":
      var values = initTrieVec[uint32]()
      for i in 0 ..< 8193:
        values.add(0x80000000'u32 + uint32(i))
      withTempFile(file, path):
        writeUint32Snapshot(getFileHandle(file), values)
        values[1056] = 0'u32
        var snapshot = openUint32Snapshot(getFileHandle(file))
        check snapshot.len == values.len
        check snapshot[1056] == 0x80000420'u32
        var alias = snapshot
        snapshot = Uint32Snapshot()
        var seen = 0
        for i, value in alias:
          if i == 0:
            alias = Uint32Snapshot()
          doAssert value == 0x80000000'u32 + uint32(i)
          inc seen
        check seen == values.len

    test "malformed, unsupported, truncated and overflowing inputs are rejected":
      let invalid = [
        "",
        header[0 ..< 15],
        "BAD!" & fixture[4 .. ^1],
        "TV32\x02" & fixture[5 .. ^1],
        header,
        fixture[0 ..< fixture.high],
        header[0 ..< 8] & repeat('\xff', 8),
      ]
      withTempFile(file, path):
        for bytes in invalid:
          writeFile(path, bytes)
          expect ValueError:
            discard openUint32Snapshot(getFileHandle(file))
      expect OSError:
        discard openUint32Snapshot(-1)
      expect OSError:
        writeUint32Snapshot(-1, initTrieVec[uint32]())

    test "a descriptor with insufficient access is rejected before resizing":
      withTempFile(file, path):
        for mode in [O_RDONLY, O_WRONLY]:
          let fd = posix.open(path.cstring, mode)
          require fd >= 0
          defer:
            discard posix.close(fd)
          expect OSError:
            writeUint32Snapshot(fd, initTrieVec[uint32]())
          check getFileSize(path) == 0

    when compileOption("threads"):
      test "workers retain and release copies after the parent drops its mapping":
        var snapshot: Uint32Snapshot
        withTempFile(file, path):
          file.write(fixture)
          file.flushFile()
          snapshot = openUint32Snapshot(getFileHandle(file))
        var workers: array[4, Thread[WorkerInput]]
        var gate: Lock
        initLock(gate)
        defer:
          deinitLock(gate)
        withLock gate:
          for worker in workers.mitems:
            createThread(worker, readInThread, (snapshot, addr gate))
          snapshot = Uint32Snapshot()
        joinThreads(workers)

    test "a separate process opens a POSIX shared-memory object read-only":
      let inherited = sharedFixture()
      let child = block:
        defer:
          discard posix.close(inherited)
        startProcess(
          getAppFilename(),
          args = ["--read-shared-vector", $inherited],
          options = {poParentStreams},
        )
      defer:
        child.close()
      check child.waitForExit() == 0
