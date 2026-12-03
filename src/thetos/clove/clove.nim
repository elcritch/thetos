## Run Clove from a terminal or import its interpreter into a Nim program.

import std/[rdstdin, terminal]
import ./evaluator
export evaluator

when defined(cloveNimSyntax):
  # Build with -d:cloveNimSyntax to run Nim syntax. It imports the Nim
  # compiler's parser, so it also needs the compiler sources on the path.
  import std/strutils
  import ./nimsyntax

  const Usage = """Usage: clove [-e EXPR | FILE | -]
       clove --nim [--emit] [-e CODE | FILE.nim | -]

Evaluate an expression with -e, run a file, or read standard input with -.
With no arguments, Clove opens a prompt in a terminal or evaluates piped input.
A FILE ending in .nim, or --nim, runs Nim syntax. --emit prints the Clojure
it lowers to instead of running it."""
else:
  const Usage = """Usage: clove [-e EXPR | FILE | -]

Evaluate an expression with -e, run a file, or read standard input with -.
With no arguments, Clove opens a prompt in a terminal or evaluates piped input."""

proc repl(vm: var Interpreter): int =
  const sourceName = "<repl>"
  let useTerminal = stdin.isatty() and stdout.isatty()
  var source, incomplete, line: string
  var consumed = 0
  while true:
    let prompt = if incomplete.len == 0: "clove=> " else: "    ... "
    let read =
      if useTerminal:
        readLineFromStdin(prompt, line)
      else:
        stdout.write(prompt)
        stdout.flushFile()
        stdin.readLine(line)
    if not read:
      stdout.writeLine("")
      if incomplete.len > 0:
        stderr.writeLine(incomplete)
        return 1
      return 0
    source.add(line)
    source.add('\n')
    try:
      for form in iterForms(source, sourceName):
        # A previous line may have finished several forms before starting this one.
        if form.span.stop.offset <= consumed:
          continue
        consumed = form.span.stop.offset
        try:
          stdout.write($vm.eval(form, sourceName) & '\n')
        except EvalError as error:
          stderr.writeLine(error.msg)
    except IncompleteInputError as error:
      incomplete = error.msg
      continue
    except ReaderError as error:
      stderr.writeLine(error.msg)
    source.setLen(0)
    incomplete.setLen(0)
    consumed = 0

when defined(cloveNimSyntax):
  proc runNim(args: openArray[string], emit: bool): int =
    ## Run or print Nim source. A final nil value is not printed, since a
    ## Nim program usually ends with a statement.
    var source, sourceName: string
    try:
      if args.len == 2 and args[0] == "-e":
        (source, sourceName) = (args[1], "<expr>")
      elif args.len == 0 or (args.len == 1 and args[0] == "-"):
        (source, sourceName) = (stdin.readAll(), "<stdin>")
      elif args.len == 1 and args[0].len > 0 and args[0][0] != '-':
        (source, sourceName) = (readFile(args[0]), args[0])
      else:
        stderr.writeLine(Usage)
        return 2
      var session: NimSession
      if emit:
        stdout.writeLine(toClojure(session.lower(source, sourceName)))
      else:
        let value = session.eval(source, sourceName)
        if value.kind != ValueKind.Nil:
          stdout.writeLine($value)
    except NimSyntaxError, ReaderError, EvalError, IOError:
      stderr.writeLine(getCurrentExceptionMsg())
      return 1

proc runClove*(args: openArray[string], interactive: bool): int =
  ## Run the CLI using the standard streams. With no arguments, `interactive`
  ## selects the REPL. Return the process exit code.
  if args.len == 1 and args[0] in ["-h", "--help"]:
    stdout.writeLine(Usage)
    return 0

  when defined(cloveNimSyntax):
    var nimMode, emit = false
    var rest: seq[string]
    for arg in args:
      case arg
      of "--nim":
        nimMode = true
      of "--emit":
        emit = true
      else:
        rest.add(arg)
    if rest.len == 1 and rest[0].endsWith(".nim"):
      nimMode = true
    if emit and not nimMode:
      stderr.writeLine(Usage)
      return 2
    if nimMode:
      return runNim(rest, emit)

  var vm: Interpreter
  try:
    if args.len == 0 and interactive:
      return repl(vm)
    let value =
      if args.len == 0 or (args.len == 1 and args[0] == "-"):
        vm.eval(stdin.readAll(), "<stdin>")
      elif args.len == 2 and args[0] == "-e":
        vm.eval(args[1], "<expr>")
      elif args.len == 1 and args[0].len > 0 and args[0][0] != '-':
        vm.eval(readFile(args[0]), args[0])
      else:
        stderr.writeLine(Usage)
        return 2
    stdout.write($value & '\n')
  except ReaderError, EvalError, IOError:
    stderr.writeLine(getCurrentExceptionMsg())
    return 1

when isMainModule:
  import std/os

  quit(runClove(commandLineParams(), stdin.isatty()))
