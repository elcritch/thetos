import std/[os, osproc, streams, strutils, tempfiles, unittest]
import ../examples/clove/clove

# Reuse the compiled test executable as the CLI so each run gets its own
# standard streams and exit code. The second mode simulates a terminal on CI.
if paramCount() > 0 and paramStr(1) in ["--clove-child", "--clove-repl"]:
  quit(
    runClove(commandLineParams()[1 .. ^1], interactive = paramStr(1) == "--clove-repl")
  )

proc run(
    args: seq[string] = @[], input = "", interactive = false
): tuple[code: int, output, errors: string] =
  let mode = if interactive: "--clove-repl" else: "--clove-child"
  let child = startProcess(getAppFilename(), args = @[mode] & args, options = {})
  defer:
    child.close()
  child.inputStream.write(input)
  child.inputStream.close()
  result.output = child.outputStream.readAll().replace("\r\n", "\n")
  result.errors = child.errorStream.readAll().replace("\r\n", "\n")
  result.code = child.waitForExit()

suite "Clove command line":
  test "an expression or piped program prints its final value":
    let expr = run(@["-e", "(def x 40) (+ x 2)"])
    check expr == (0, "42\n", "")
    check run(@["-e", "(println \"hits\" 3) :done"]) == (0, "hits 3\n:done\n", "")
    let piped = run(input = "(def xs [1 2])\n(conj xs 3)\n")
    check piped == (0, "[1 2 3]\n", "")
    check run(@["-"], input = ":stdin", interactive = true) == (0, ":stdin\n", "")

  test "files evaluate in order and errors include their location":
    let (file, path) = createTempFile("clove program ", ".clj")
    defer:
      removeFile(path)
    file.write("(def data {:hits [1 2]})\n(count (:hits data))")
    file.close()
    check run(@[path]) == (0, "2\n", "")
    writeFile(path, "1\nunknown-name")
    let failed = run(@[path])
    check failed.code == 1
    check failed.output == ""
    check failed.errors.startsWith(path & ":2:1:")
    check "unknown-name" in failed.errors
    let missing = run(@[path & "-missing"])
    check missing.code == 1
    check path & "-missing" in missing.errors

  test "usage and incomplete batch input report their exit status":
    let help = run(@["--help"])
    check help.code == 0
    check "-e EXPR" in help.output
    check help.errors == ""
    let usage = run(@["-e"])
    check usage.code == 2
    check usage.output == ""
    check usage.errors == help.output
    let partial = run(input = "[:x\n")
    check partial.code == 1
    check partial.output == ""
    check partial.errors.startsWith("<stdin>:1:1:")

  test "the REPL continues open forms and recovers after errors":
    let session = run(
      input = "(def seen 0)\n(def seen (+ seen 1)) (\n+ seen 40)\nmissing 7\n)\nseen\n",
      interactive = true,
    )
    check session.code == 0
    check session.output.startsWith("clove=> ")
    check "    ... 41\n" in session.output
    check "clove=> 7\n" in session.output
    check session.output.endsWith("clove=> 1\nclove=> \n")
    check "missing" in session.errors
    check "unexpected closing delimiter" in session.errors

  test "EOF inside a REPL form shows the outstanding reader error":
    let partial = run(input = "(\n", interactive = true)
    check partial.code == 1
    check partial.errors.startsWith("<repl>:1:1: unclosed")
