## Run Clove from a terminal or import its interpreter into a Nim program.

import std/[rdstdin, terminal]
import ./evaluator
export evaluator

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

proc runClove*(args: openArray[string], interactive: bool): int =
  ## Run the CLI using the standard streams. With no arguments, `interactive`
  ## selects the REPL. Return the process exit code.
  if args.len == 1 and args[0] in ["-h", "--help"]:
    stdout.writeLine(Usage)
    return 0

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
