when (defined(posix) or defined(windows)) and cpuEndian == littleEndian:
  import std/[os, osproc, streams, tempfiles, unittest]

  const
    compiler = getCurrentCompilerExe()
    testDir = currentSourcePath().parentDir
    src = testDir.parentDir / "src"
    fixture = testDir / "fixtures" / "collectionschema.nim"

  proc run(command: string, args: openArray[string]): bool =
    let process = startProcess(command, args = args, options = {poStdErrToStdOut})
    defer:
      process.close()
    let output = process.outputStream.readAll()
    result = process.waitForExit() == 0
    if not result:
      echo output

  proc build(binary: string, reader: bool): bool =
    var args = @[
      "c",
      "--hints:off",
      "--skipParentCfg",
      "--path:" & src,
      "--nimcache:" & binary & "-cache",
      "--out:" & binary,
    ]
    when defined(windows):
      args.add("--cc:gcc")
    if reader:
      args.add("-d:collectionSchemaReader")
    args.add(fixture)
    run(compiler, args)

  suite "typed snapshots across independent builds":
    test "transparent aliases interoperate and incompatible aliases are rejected":
      let directory = createTempDir("thetos-collection-schema-", "")
      defer:
        removeDir(directory)
      let writer = addFileExt(directory / "writer", ExeExt)
      let reader = addFileExt(directory / "reader", ExeExt)
      require build(writer, reader = false)
      require build(reader, reader = true)
      for kind in ["rows", "measurement"]:
        let args = [kind, directory / kind]
        require run(writer, args)
        check run(reader, args)
