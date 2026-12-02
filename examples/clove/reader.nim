## Read source forms for Clove, the Thetos Clojure demo.

import std/[parseutils, strutils, unicode]
import thetos/[immstr, trievec]

export immstr, trievec

type
  SourcePosition* = object
    offset*: int ## Zero-based byte offset.
    line*: int ## One-based line number.
    column*: int ## One-based byte column.

  SourceSpan* = object
    start*: SourcePosition
    stop*: SourcePosition ## Position immediately after the source form.

  FormKind* {.pure.} = enum
    Nil
    Bool
    Integer
    String
    Symbol
    Keyword
    List
    Vector
    Map
    Set

  Form* = object ## An unevaluated source form.
    span*: SourceSpan
    case kind*: FormKind
    of FormKind.Nil:
      discard
    of FormKind.Bool:
      boolean*: bool
    of FormKind.Integer:
      integer*: int64
    of FormKind.String, FormKind.Symbol, FormKind.Keyword:
      text*: ImmStr ## Decoded string or name. Keyword names omit the leading colon.
    of FormKind.List, FormKind.Vector, FormKind.Set:
      elements*: TrieVec[Form] ## Members in source order.
    of FormKind.Map:
      entries*: TrieVec[MapEntry] ## Key/value forms in source order.

  MapEntry* = object
    key*, value*: Form

  ReaderError* = object of ValueError ## Invalid source syntax.
    sourceName*: string
    position*: SourcePosition

  Reader = object
    input, sourceName: string
    position: SourcePosition

const
  IgnoredChars = Whitespace + {','}
  LineBreaks = {'\r', '\n'}
  InlineSeparators = IgnoredChars - LineBreaks
  ClosingDelimiters = {')', ']', '}'}
  UnsupportedMacros = {'@', '^', '`', '~', '\\'}
  TokenEnd =
    IgnoredChars + ClosingDelimiters + {'(', '[', '{', '"', ';'} + UnsupportedMacros

proc atEnd(r: Reader): bool {.inline.} =
  r.position.offset == r.input.len

proc peek(r: Reader): char {.inline.} =
  r.input[r.position.offset]

proc advanceOnLine(r: var Reader, bytes: int) {.inline.} =
  inc r.position.offset, bytes
  inc r.position.column, bytes

proc advance(r: var Reader): char =
  result = r.peek()
  inc r.position.offset
  case result
  of '\r':
    inc r.position.line
    r.position.column = 1
  of '\n':
    let previous = r.position.offset - 2
    if previous < 0 or r.input[previous] != '\r':
      inc r.position.line
    r.position.column = 1
  else:
    inc r.position.column

proc fail(r: Reader, at: SourcePosition, message: string) {.noreturn.} =
  var error = newException(
    ReaderError, r.sourceName & ":" & $at.line & ":" & $at.column & ": " & message
  )
  error.sourceName = r.sourceName
  error.position = at
  raise error

proc skipIgnored(r: var Reader) =
  while not r.atEnd():
    case r.peek()
    of LineBreaks:
      discard r.advance()
    of InlineSeparators:
      r.advanceOnLine(skipWhile(r.input, InlineSeparators, r.position.offset))
    of ';':
      r.advanceOnLine(skipUntil(r.input, LineBreaks, r.position.offset))
    else:
      break

proc hexCodeUnit(r: var Reader): int =
  let start = r.position.offset
  # parseHex also accepts prefixes and underscores. Escapes require four plain digits.
  for i in 0 ..< 4:
    if r.atEnd() or r.peek() notin HexDigits:
      r.fail(r.position, "expected four hexadecimal digits in Unicode escape")
    r.advanceOnLine(1)
  discard parseHex(r.input, result, start, maxLen = 4)

proc unicodeEscape(r: var Reader, at: SourcePosition): string =
  let first = r.hexCodeUnit()
  if first in 0xD800 .. 0xDBFF:
    if r.atEnd() or r.advance() != '\\' or r.atEnd() or r.advance() != 'u':
      r.fail(at, "high surrogate must be followed by a low surrogate escape")
    let second = r.hexCodeUnit()
    if second notin 0xDC00 .. 0xDFFF:
      r.fail(at, "high surrogate must be followed by a low surrogate escape")
    result = Rune(0x10000 + (first - 0xD800) * 0x400 + second - 0xDC00).toUTF8()
  elif first in 0xDC00 .. 0xDFFF:
    r.fail(at, "low surrogate must follow a high surrogate escape")
  else:
    result = Rune(first).toUTF8()

proc readString(r: var Reader, start: SourcePosition): Form =
  discard r.advance()
  var value: string
  while not r.atEnd():
    let at = r.position
    let ch = r.advance()
    case ch
    of '"':
      return Form(
        kind: FormKind.String,
        span: SourceSpan(start: start, stop: r.position),
        text: value.toImmStr(),
      )
    of '\\':
      if r.atEnd():
        r.fail(at, "unterminated string escape")
      let escape = r.advance()
      case escape
      of '"', '\\':
        value.add(escape)
      of 'b':
        value.add('\b')
      of 'f':
        value.add('\f')
      of 'n':
        value.add('\n')
      of 'r':
        value.add('\r')
      of 't':
        value.add('\t')
      of 'u':
        value.add(r.unicodeEscape(at))
      else:
        r.fail(at, "unsupported string escape \\" & escape)
    else:
      value.add(ch)
  r.fail(start, "unterminated string")

proc readToken(r: var Reader, start: SourcePosition): Form =
  let first = r.peek()
  let numeric =
    first in Digits or (
      first in {'+', '-'} and start.offset + 1 < r.input.len and
      r.input[start.offset + 1] in Digits
    )
  let endChars =
    if numeric:
      TokenEnd + {'#', '\'', '%'}
    else:
      TokenEnd
  var token: string
  r.advanceOnLine(parseUntil(r.input, token, endChars, start.offset))
  let span = SourceSpan(start: start, stop: r.position)

  if numeric:
    let digitsStart = if first in {'+', '-'}: 1 else: 0
    if skipWhile(token, Digits, digitsStart) != token.len - digitsStart:
      r.fail(start, "invalid decimal integer '" & token & "'")
    var number: BiggestInt
    try:
      discard parseutils.parseBiggestInt(token, number)
    except ValueError:
      r.fail(start, "integer out of int64 range '" & token & "'")
    return Form(kind: FormKind.Integer, span: span, integer: number)

  case token
  of "nil":
    result = Form(kind: FormKind.Nil, span: span)
  of "true", "false":
    result = Form(kind: FormKind.Bool, span: span, boolean: token == "true")
  else:
    if first == ':':
      if token.len == 1:
        r.fail(start, "expected a keyword name after ':'")
      if token[1] == ':':
        r.fail(start, "auto-resolved keywords are unsupported")
      result = Form(
        kind: FormKind.Keyword,
        span: span,
        text: token.toOpenArray(1, token.high).toImmStr(),
      )
    else:
      result = Form(kind: FormKind.Symbol, span: span, text: token.toImmStr())

proc readForm(r: var Reader): Form

proc readCollection(
    r: var Reader, start: SourcePosition, opener: string, closer: char, kind: FormKind
): Form =
  r.advanceOnLine(opener.len)
  result = Form(kind: kind, span: SourceSpan(start: start))
  while true:
    r.skipIgnored()
    if r.atEnd():
      r.fail(start, "unclosed '" & opener & "', expected '" & closer & "'")
    let ch = r.peek()
    if ch == closer:
      discard r.advance()
      result.span.stop = r.position
      break
    if ch in ClosingDelimiters:
      r.fail(
        r.position,
        "unexpected '" & ch & "', expected '" & closer & "' to close '" & opener &
          "' at " & $start.line & ":" & $start.column,
      )

    let item = r.readForm()
    if kind == FormKind.Map:
      r.skipIgnored()
      if r.atEnd() or r.peek() == closer:
        r.fail(
          r.position,
          "expected a value for the map key at " & $item.span.start.line & ":" &
            $item.span.start.column,
        )
      if r.peek() in ClosingDelimiters:
        r.fail(r.position, "unexpected '" & r.peek() & "' while reading a map value")
      result.entries.add(MapEntry(key: item, value: r.readForm()))
    else:
      result.elements.add(item)

proc readForm(r: var Reader): Form =
  let start = r.position
  case r.peek()
  of '(':
    result = r.readCollection(start, "(", ')', FormKind.List)
  of '[':
    result = r.readCollection(start, "[", ']', FormKind.Vector)
  of '{':
    result = r.readCollection(start, "{", '}', FormKind.Map)
  of '#':
    let next = start.offset + 1
    if next == r.input.len or r.input[next] != '{':
      r.fail(start, "unsupported reader dispatch, expected '#{'")
    result = r.readCollection(start, "#{", '}', FormKind.Set)
  of '"':
    result = r.readString(start)
  of '\'':
    discard r.advance()
    let marker = SourceSpan(start: start, stop: r.position)
    r.skipIgnored()
    if r.atEnd() or r.peek() in ClosingDelimiters:
      r.fail(
        r.position,
        "expected a form after quote at " & $start.line & ":" & $start.column,
      )
    let target = r.readForm()
    let symbol = Form(kind: FormKind.Symbol, span: marker, text: "quote".toImmStr())
    result = Form(
      kind: FormKind.List,
      span: SourceSpan(start: start, stop: r.position),
      elements: toTrieVec([symbol, target]),
    )
  of ClosingDelimiters:
    r.fail(start, "unexpected closing delimiter '" & r.peek() & "'")
  of UnsupportedMacros:
    r.fail(start, "unsupported reader macro '" & r.peek() & "'")
  else:
    result = r.readToken(start)

proc readForms*(input: string, sourceName = "<input>"): TrieVec[Form] =
  ## Read all top-level forms in order. Raise `ReaderError` on invalid syntax.
  var r = Reader(
    input: input, sourceName: sourceName, position: SourcePosition(line: 1, column: 1)
  )
  r.skipIgnored()
  while not r.atEnd():
    result.add(r.readForm())
    r.skipIgnored()
