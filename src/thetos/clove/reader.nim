## Read source forms for Clove, the Thetos Clojure demo.

import std/[parseutils, strutils, unicode]
import ../[immstr, trievec]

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
    Float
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
    of FormKind.Float:
      floating*: float64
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

  IncompleteInputError* = object of ReaderError
    ## More source is needed to finish a form.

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

proc fail(
    r: Reader, at: SourcePosition, message: string, incomplete = false
) {.noreturn.} =
  let detail = r.sourceName & ":" & $at.line & ":" & $at.column & ": " & message
  let error: ref ReaderError =
    if incomplete:
      newException(IncompleteInputError, detail)
    else:
      newException(ReaderError, detail)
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
      r.fail(
        r.position,
        "expected four hexadecimal digits in Unicode escape",
        incomplete = r.atEnd(),
      )
    r.advanceOnLine(1)
  discard parseHex(r.input, result, start, maxLen = 4)

proc unicodeEscape(r: var Reader, at: SourcePosition): string =
  let first = r.hexCodeUnit()
  if first in 0xD800 .. 0xDBFF:
    for ch in "\\u":
      if r.atEnd() or r.peek() != ch:
        r.fail(
          at,
          "high surrogate must be followed by a low surrogate escape",
          incomplete = r.atEnd(),
        )
      discard r.advance()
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
        r.fail(at, "unterminated string escape", incomplete = true)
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
  r.fail(start, "unterminated string", incomplete = true)

proc readNumber(r: Reader, span: SourceSpan, token: string): Form =
  let digitsStart = ord(token[0] in {'+', '-'})
  var stop = digitsStart + skipWhile(token, Digits, digitsStart)
  if stop == token.len:
    var number: BiggestInt
    try:
      discard parseutils.parseBiggestInt(token, number)
    except ValueError:
      r.fail(span.start, "integer out of int64 range '" & token & "'")
    return Form(kind: FormKind.Integer, span: span, integer: number)
  if token[stop] notin {'.', 'e', 'E'}:
    r.fail(span.start, "invalid decimal integer '" & token & "'")

  if token[stop] == '.':
    inc stop
    stop += skipWhile(token, Digits, stop)
  if stop < token.len and token[stop] in {'e', 'E'}:
    inc stop
    if stop < token.len and token[stop] in {'+', '-'}:
      inc stop
    let exponentStart = stop
    stop += skipWhile(token, Digits, stop)
    if stop == exponentStart:
      r.fail(span.start, "invalid decimal float '" & token & "'")
    # Nim's parser accumulates the exponent in a native int.
    if stop - exponentStart - skipWhile(token, {'0'}, exponentStart) > 9:
      r.fail(span.start, "float exponent out of range '" & token & "'")

  var number: float64
  if stop != token.len or parseutils.parseFloat(token, number) != token.len:
    r.fail(span.start, "invalid decimal float '" & token & "'")
  Form(kind: FormKind.Float, span: span, floating: number)

proc readToken(r: var Reader, start: SourcePosition): Form =
  let first = r.peek()
  let numberStart = start.offset + ord(first in {'+', '-'})
  let numeric =
    numberStart < r.input.len and (
      r.input[numberStart] in Digits or (
        r.input[numberStart] == '.' and numberStart + 1 < r.input.len and
        r.input[numberStart + 1] in Digits
      )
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
    return r.readNumber(span, token)

  case token
  of "nil":
    result = Form(kind: FormKind.Nil, span: span)
  of "true", "false":
    result = Form(kind: FormKind.Bool, span: span, boolean: token == "true")
  of "##Inf", "##-Inf", "##NaN":
    let number =
      if token == "##Inf":
        Inf
      elif token == "##-Inf":
        NegInf
      else:
        NaN
    result = Form(kind: FormKind.Float, span: span, floating: number)
  else:
    if first == '#':
      r.fail(start, "invalid symbolic float '" & token & "'")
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
  # A reader error must release every node collected before the closing delimiter.
  var collection = Form(kind: kind, span: SourceSpan(start: start))
  while true:
    r.skipIgnored()
    if r.atEnd():
      r.fail(
        start, "unclosed '" & opener & "', expected '" & closer & "'", incomplete = true
      )
    let ch = r.peek()
    if ch == closer:
      discard r.advance()
      collection.span.stop = r.position
      return collection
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
          incomplete = r.atEnd(),
        )
      if r.peek() in ClosingDelimiters:
        r.fail(r.position, "unexpected '" & r.peek() & "' while reading a map value")
      let value = r.readForm()
      collection.entries.add(MapEntry(key: item, value: value))
    else:
      collection.elements.add(item)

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
    if next < r.input.len and r.input[next] == '#':
      return r.readToken(start)
    if next == r.input.len or r.input[next] != '{':
      r.fail(
        start,
        "unsupported reader dispatch, expected '#{' or '##'",
        incomplete = next == r.input.len,
      )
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
        incomplete = r.atEnd(),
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

iterator iterForms*(input: string, sourceName = "<input>"): Form =
  ## Yield each complete top-level form in source order. Raise `ReaderError` on invalid syntax.
  var r = Reader(
    input: input, sourceName: sourceName, position: SourcePosition(line: 1, column: 1)
  )
  r.skipIgnored()
  while not r.atEnd():
    yield r.readForm()
    r.skipIgnored()

proc readForms*(input: string, sourceName = "<input>"): TrieVec[Form] =
  ## Read all top-level forms in order. Raise `ReaderError` on invalid syntax.
  var forms: TrieVec[Form]
  for form in iterForms(input, sourceName):
    forms.add(form)
  result = move(forms)

proc quoteString*(text: ImmStr): string =
  ## Write a string in reader syntax, escaping quotes and control characters.
  result.add('"')
  for ch in text:
    case ch
    of '"':
      result.add("\\\"")
    of '\\':
      result.add("\\\\")
    of '\b':
      result.add("\\b")
    of '\f':
      result.add("\\f")
    of '\n':
      result.add("\\n")
    of '\r':
      result.add("\\r")
    of '\t':
      result.add("\\t")
    else:
      if ch < ' ' or ch == '\x7f':
        result.add("\\u" & toHex(ord(ch), 4))
      else:
        result.add(ch)
  result.add('"')

proc addSource(result: var string, form: Form, indent: int, width: int)

proc oneLine(form: Form): string =
  result.addSource(form, 0, high(int))

proc headArguments(form: Form): int =
  ## How many arguments stay on a broken list's first line, after its head.
  let head = form.elements[0]
  if head.kind != FormKind.Symbol:
    return 0
  case $head.text
  of "defn":
    2
  of "fn":
    if form.elements.len > 1 and form.elements[1].kind == FormKind.Symbol: 2 else: 1
  of "catch":
    2
  of "do", "try":
    0
  else:
    1

proc addPairs(result: var string, form: Form, indent: int, width: int) =
  ## Print a binding vector with one name and value per line.
  result.add('[')
  let inner = indent + 1
  for i, item in form.elements:
    if i > 0:
      if i mod 2 == 0:
        result.add('\n')
        result.add(spaces(inner))
      else:
        result.add(' ')
    let column =
      if i mod 2 == 0:
        inner
      else:
        inner + oneLine(form.elements[i - 1]).len + 1
    result.addSource(item, column, width)
  result.add(']')

proc addSource(result: var string, form: Form, indent: int, width: int) =
  case form.kind
  of FormKind.Nil:
    result.add("nil")
  of FormKind.Bool:
    result.add($form.boolean)
  of FormKind.Integer:
    result.add($form.integer)
  of FormKind.Float:
    let number = form.floating
    if number != number:
      result.add("##NaN")
    elif number == Inf:
      result.add("##Inf")
    elif number == NegInf:
      result.add("##-Inf")
    else:
      result.add($number)
  of FormKind.String:
    result.add(quoteString(form.text))
  of FormKind.Symbol:
    result.add($form.text)
  of FormKind.Keyword:
    result.add(':')
    result.add($form.text)
  of FormKind.List, FormKind.Vector, FormKind.Set, FormKind.Map:
    let (opener, closer) =
      case form.kind
      of FormKind.List:
        ("(", ")")
      of FormKind.Vector:
        ("[", "]")
      of FormKind.Set:
        ("#{", "}")
      else:
        ("{", "}")
    var parts: seq[Form]
    if form.kind == FormKind.Map:
      for entry in form.entries:
        parts.add(entry.key)
        parts.add(entry.value)
    else:
      for item in form.elements:
        parts.add(item)
    var flat = opener
    for i, part in parts:
      if i > 0:
        flat.add(' ')
      flat.add(oneLine(part))
    flat.add(closer)
    if indent + flat.len <= width or parts.len < 2:
      result.add(flat)
      return
    result.add(opener)
    if form.kind != FormKind.List:
      # Align members under the first one. Maps keep each key with its value.
      let inner = indent + opener.len
      for i, part in parts:
        if i > 0:
          if form.kind == FormKind.Map and i mod 2 == 1:
            result.add(' ')
          else:
            result.add('\n')
            result.add(spaces(inner))
        result.addSource(part, inner, width)
      result.add(closer)
      return
    # Keep the head and its leading arguments on the first line; indent the body by two.
    let keep = min(form.headArguments(), parts.len - 1)
    let binds =
      parts[0].kind == FormKind.Symbol and $parts[0].text in ["let", "loop"] and
      parts.len > 1 and parts[1].kind == FormKind.Vector
    var column = indent + 1
    for i in 0 .. keep:
      if i > 0:
        result.add(' ')
        inc column
      if i == 1 and binds:
        result.addPairs(parts[i], column, width)
      else:
        result.addSource(parts[i], column, width)
      column += oneLine(parts[i]).len
    for i in keep + 1 .. parts.high:
      result.add('\n')
      result.add(spaces(indent + 2))
      result.addSource(parts[i], indent + 2, width)
    result.add(closer)

proc `$`*(form: Form): string =
  ## Print a form in reader syntax on one line.
  oneLine(form)

proc toSource*(form: Form, width = 80): string =
  ## Print a form in reader syntax, breaking collections wider than `width`.
  result.addSource(form, 0, width)
