## Experimental JSON documents backed by immutable UTF-8 string slices.
## Views keep the document version alive. Edits share untouched source bytes.

import std/[options, parseutils, unicode]
from std/json import JsonNodeKind
from std/parsejson import JsonParsingError
import ../[immstr, measuredvec]
from ../immstr {.all.} as slicesImpl import borrowBytes
import ../jsonutils as tree

export JsonNodeKind, JsonParsingError

type
  Pieces = MeasuredVec[ImmStrSlice, int]
  Span = tuple[first, past: int]

  PackedValue* = object
    ## A source range in one immutable JSON document. The default is null.
    pieces: Pieces
    span: Span

  PackedJson* = object
    ## One immutable version, including whitespace outside the root value.
    value: PackedValue

  # Initial validation always reads one immutable, NUL-terminated buffer.
  InputCursor = object
    bytes: cstring
    pos: int

  Cursor = object
    pieces: Pieces
    piece: ImmStrSlice
    pieceIndex, pieceStart, piecePast: int
    pos, past: int

  JsonCursor = Cursor | InputCursor

const
  MaxJsonDepth = 1000
  JsonSpace = {' ', '\t', '\r', '\n'}
  Digits = {'0' .. '9'}

proc measure(piece: ImmStrSlice): int =
  piece.len

proc singleton(piece: ImmStrSlice): Pieces =
  toMeasuredVec[ImmStrSlice, int]([piece])

proc seekByte(pieces: Pieces, where: int): tuple[index, before: int] =
  pieces.seek(
    proc(total: int): bool =
      total > where
  )

proc initCursor(pieces: Pieces, span: Span): Cursor =
  result = Cursor(pieces: pieces, pos: span.first, past: span.past)
  if span.first < span.past:
    let hit = pieces.seekByte(span.first)
    result.pieceIndex = hit.index
    result.pieceStart = hit.before
    result.piece = pieces[hit.index]
    result.piecePast = hit.before + result.piece.len

proc nextPiece(c: var Cursor) {.noinline.} =
  inc c.pieceIndex
  c.pieceStart = c.piecePast
  c.piece = c.pieces[c.pieceIndex]
  c.piecePast += c.piece.len

proc peek(c: var Cursor): char {.inline.} =
  if c.pos == c.past:
    return '\0'
  if c.pos == c.piecePast:
    c.nextPiece()
  slicesImpl.borrowBytes(c.piece)[c.pos - c.pieceStart]

template peek(c: InputCursor): char =
  # No token consumes NUL, including the terminator at text.len.
  c.bytes[c.pos]

proc invalid(c: JsonCursor, message: string) {.noinline, noreturn.} =
  raise newException(JsonParsingError, message & " at byte " & $c.pos)

proc expect(c: var JsonCursor, token: char) {.inline.} =
  if c.peek != token:
    c.invalid("Expected " & $token)
  inc c.pos

proc skipSpace(c: var JsonCursor) {.inline.} =
  while c.peek in JsonSpace:
    inc c.pos

proc readHex(c: var JsonCursor): int =
  for _ in 0 ..< 4:
    let digit = c.peek
    let value =
      case digit
      of '0' .. '9':
        ord(digit) - ord('0')
      of 'A' .. 'F':
        ord(digit) - ord('A') + 10
      of 'a' .. 'f':
        ord(digit) - ord('a') + 10
      else:
        c.invalid("Expected a hexadecimal digit")
    result = (result shl 4) or value
    inc c.pos

proc readEscape(c: var JsonCursor): int =
  let ch = c.peek
  if ch notin {'"', '\\', '/', 'b', 'f', 'n', 'r', 't', 'u'}:
    c.invalid("Invalid string escape")
  inc c.pos
  case ch
  of 'b':
    ord('\b')
  of 'f':
    ord('\f')
  of 'n':
    ord('\n')
  of 'r':
    ord('\r')
  of 't':
    ord('\t')
  of 'u':
    let code = c.readHex()
    if code in 0xD800 .. 0xDBFF:
      c.expect('\\')
      c.expect('u')
      let low = c.readHex()
      if low notin 0xDC00 .. 0xDFFF:
        c.invalid("Expected a low surrogate")
      0x10000 + ((code - 0xD800) shl 10) + low - 0xDC00
    elif code in 0xDC00 .. 0xDFFF:
      c.invalid("Unexpected low surrogate")
    else:
      code
  else:
    ord(ch)

template scanString(c, emitByte, emitRune: untyped) =
  c.expect('"')
  while true:
    let ch = c.peek
    if ch < ' ':
      c.invalid("Expected string content or a closing quote")
    inc c.pos
    case ch
    of '"':
      break
    of '\\':
      let code = c.readEscape()
      emitRune(code)
    else:
      if ch < '\x80':
        emitByte(ch)
        continue
      let count =
        case ch
        of '\xC2' .. '\xDF':
          1
        of '\xE0' .. '\xEF':
          2
        of '\xF0' .. '\xF4':
          3
        else:
          c.invalid("Invalid UTF-8 lead byte")
      emitByte(ch)
      for i in 0 ..< count:
        let next = c.peek
        if next notin {'\x80' .. '\xBF'} or (
          i == 0 and (
            (ch == '\xE0' and next < '\xA0') or (ch == '\xED' and next >= '\xA0') or
            (ch == '\xF0' and next < '\x90') or (ch == '\xF4' and next >= '\x90')
          )
        ):
          c.invalid("Invalid UTF-8 continuation byte")
        inc c.pos
        emitByte(next)

proc skipString(c: var JsonCursor) =
  template ignore(value: untyped) =
    discard

  scanString(c, ignore, ignore)

proc decodeString(c: var Cursor, capacity: int): string =
  result = newStringOfCap(capacity)
  template emitByte(ch: char) =
    result.add ch

  template emitRune(code: int) =
    var pos = result.len
    fastToUTF8Copy(Rune(code), result, pos)

  scanString(c, emitByte, emitRune)

proc matchString(c: var Cursor, wanted: string): bool =
  var matched = 0
  template emitByte(ch: char) =
    if matched >= 0:
      if matched == wanted.len or wanted[matched] != ch:
        matched = -1
      else:
        inc matched

  template emitRune(code: int) =
    if code < 128:
      emitByte(char(code))
    elif matched >= 0:
      for ch in Rune(code).toUTF8:
        emitByte(ch)

  scanString(c, emitByte, emitRune)
  matched == wanted.len

proc readNumber(c: var JsonCursor): JsonNodeKind =
  result = JInt
  if c.peek == '-':
    inc c.pos
  case c.peek
  of '0':
    inc c.pos
  of '1' .. '9':
    while c.peek in Digits:
      inc c.pos
  else:
    c.invalid("Expected a digit")
  if c.peek == '.':
    result = JFloat
    inc c.pos
    if c.peek notin Digits:
      c.invalid("Expected a digit after the decimal point")
    while c.peek in Digits:
      inc c.pos
  if c.peek in {'e', 'E'}:
    result = JFloat
    inc c.pos
    if c.peek in {'+', '-'}:
      inc c.pos
    if c.peek notin Digits:
      c.invalid("Expected an exponent digit")
    while c.peek in Digits:
      inc c.pos

proc openContainer(c: var JsonCursor, closing: char): bool {.inline.} =
  inc c.pos
  c.skipSpace()
  if c.peek == closing:
    inc c.pos
    return false
  true

proc nextElement(c: var JsonCursor, closing: char): bool {.inline.} =
  c.skipSpace()
  if c.peek == closing:
    inc c.pos
    return false
  c.expect(',')
  c.skipSpace()
  true

proc skipValue(c: var JsonCursor, depth = 0) =
  case c.peek
  of '"':
    c.skipString()
  of '-', '0' .. '9':
    discard c.readNumber()
  of '{', '[':
    if depth > MaxJsonDepth:
      c.invalid("JSON nesting depth exceeds " & $MaxJsonDepth)
    let closing = if c.peek == '{': '}' else: ']'
    var more = c.openContainer(closing)
    while more:
      if closing == '}':
        c.skipString()
        c.skipSpace()
        c.expect(':')
        c.skipSpace()
      c.skipValue(depth + 1)
      more = c.nextElement(closing)
  of 'n':
    for ch in "null":
      c.expect(ch)
  of 't':
    for ch in "true":
      c.expect(ch)
  of 'f':
    for ch in "false":
      c.expect(ch)
  else:
    c.invalid("Expected a JSON value")

proc parsePackedJson*(text: ImmStr): PackedJson =
  ## Validates a complete JSON document and shares its UTF-8 bytes.
  ## Raises JsonParsingError for malformed input or excessive nesting.
  if text.len == 0:
    raise newException(JsonParsingError, "Expected a JSON value at byte 0")
  var c = InputCursor(bytes: text.toCString)
  c.skipSpace()
  let first = c.pos
  c.skipValue()
  let past = c.pos
  c.skipSpace()
  if c.pos != text.len:
    c.invalid("Expected the end of the document")
  PackedJson(value: PackedValue(pieces: singleton(text.toSlice), span: (first, past)))

proc parsePackedJson*(text: openArray[char]): PackedJson =
  ## Validates a JSON document and copies the input to immutable storage.
  parsePackedJson(toImmStr(text))

proc root*(document: PackedJson): PackedValue =
  ## Returns the root view, excluding whitespace outside the value.
  document.value

proc isDefault(value: PackedValue): bool {.inline.} =
  value.pieces.isEmpty

proc kind*(value: PackedValue): JsonNodeKind =
  ## Returns the lexical JSON kind. Large integer literals still have kind JInt.
  if value.isDefault:
    return JNull
  var c = initCursor(value.pieces, value.span)
  case c.peek
  of 'n':
    JNull
  of 't', 'f':
    JBool
  of '"':
    JString
  of '[':
    JArray
  of '{':
    JObject
  else:
    c.readNumber()

proc requireKind(value: PackedValue, expected: JsonNodeKind) =
  let actual = value.kind
  if actual != expected:
    raise newException(ValueError, "Expected " & $expected & ", got " & $actual)

proc containerEnd(bytes: openArray[char], first: int, depth: var int): int =
  # Edits splice whole values. A piece can split a container, but never a
  # string or escape. Skip quoted bytes without interpreting delimiters.
  var i = first
  while i < bytes.len:
    let ch = bytes[i]
    inc i
    case ch
    of '"':
      while i < bytes.len:
        let inner = bytes[i]
        inc i
        if inner == '"':
          break
        if inner == '\\':
          inc i
    of '[', '{':
      inc depth
    of ']', '}':
      dec depth
      if depth == 0:
        return i
    else:
      discard
  return -1

proc skipKnown(c: var Cursor) =
  # Documents are validated on input. Inside a container only delimiters
  # outside quoted strings matter, even across many shared pieces.
  if c.peek notin {'[', '{'}:
    c.skipValue()
    return
  var depth = 0
  while c.pos < c.past:
    if c.pos == c.piecePast:
      c.nextPiece()
    let last =
      containerEnd(slicesImpl.borrowBytes(c.piece), c.pos - c.pieceStart, depth)
    if last >= 0:
      c.pos = c.pieceStart + last
      return
    c.pos = c.piecePast
  c.invalid("Unterminated container")

proc findMember(c: var Cursor, key: string): Span =
  result = (-1, -1)
  var more = c.openContainer('}')
  while more:
    let matches = c.matchString(key)
    c.skipSpace()
    c.expect(':')
    c.skipSpace()
    let first = c.pos
    c.skipKnown()
    if matches:
      result = (first, c.pos)
    more = c.nextElement('}')

proc seekElement(c: var Cursor, index: int): bool =
  if index < 0:
    return false
  var remaining = index
  var more = c.openContainer(']')
  while more:
    if remaining == 0:
      return true
    c.skipKnown()
    dec remaining
    more = c.nextElement(']')

proc get*(value: PackedValue, key: string): Option[PackedValue] =
  ## Returns the last member with this decoded key, if present.
  if value.kind == JObject:
    var c = initCursor(value.pieces, value.span)
    let span = c.findMember(key)
    if span.first >= 0:
      return some(PackedValue(pieces: value.pieces, span: span))

proc get*(value: PackedValue, index: int): Option[PackedValue] =
  ## Returns the array element at index, if present.
  if value.kind == JArray:
    var c = initCursor(value.pieces, value.span)
    if c.seekElement(index):
      let first = c.pos
      c.skipKnown()
      return some(PackedValue(pieces: value.pieces, span: (first, c.pos)))

proc `[]`*(value: PackedValue, key: string): PackedValue =
  ## Returns the last member with this decoded key.
  ## Raises KeyError for a missing key and ValueError for a non-object.
  value.requireKind(JObject)
  let found = value.get(key)
  if found.isNone:
    raise newException(KeyError, key)
  found.get

proc `[]`*(value: PackedValue, index: int): PackedValue =
  ## Returns the indexed array element.
  ## Raises IndexDefect for an invalid index and ValueError for a non-array.
  value.requireKind(JArray)
  let found = value.get(index)
  if found.isNone:
    raise newException(IndexDefect, "Invalid JSON array index " & $index)
  found.get

proc `[]`*(document: PackedJson, key: string): PackedValue =
  document.root[key]

proc `[]`*(document: PackedJson, index: int): PackedValue =
  document.root[index]

proc get*(document: PackedJson, key: string): Option[PackedValue] =
  document.root.get(key)

proc get*(document: PackedJson, index: int): Option[PackedValue] =
  document.root.get(index)

iterator items*(value: PackedValue): PackedValue =
  ## Yields the elements of an array in source order.
  value.requireKind(JArray)
  var c = initCursor(value.pieces, value.span)
  var more = c.openContainer(']')
  while more:
    let first = c.pos
    c.skipKnown()
    yield PackedValue(pieces: c.pieces, span: (first, c.pos))
    more = c.nextElement(']')

iterator pairs*(value: PackedValue): (string, PackedValue) =
  ## Yields object entries in source order, including duplicate keys.
  value.requireKind(JObject)
  var c = initCursor(value.pieces, value.span)
  var more = c.openContainer('}')
  while more:
    let key = c.decodeString(0)
    c.skipSpace()
    c.expect(':')
    c.skipSpace()
    let first = c.pos
    c.skipKnown()
    yield (key, PackedValue(pieces: c.pieces, span: (first, c.pos)))
    more = c.nextElement('}')

iterator slices(pieces: Pieces, span: Span): ImmStrSlice =
  let hit = pieces.seekByte(span.first)
  var first = hit.before
  for piece in pieces.drop(hit.index):
    let past = first + piece.len
    if span.first <= first and past <= span.past:
      yield piece
    else:
      yield
        piece.slice(max(first, span.first) - first, min(past, span.past) - first - 1)
    if past >= span.past:
      break
    first = past

proc rawJson*(value: PackedValue): string =
  ## Copies this value's original JSON bytes, including internal whitespace.
  if value.isDefault:
    return "null"
  result = newStringOfCap(value.span.past - value.span.first)
  for piece in slices(value.pieces, value.span):
    result.add(piece)

proc `$`*(value: PackedValue): string =
  value.rawJson()

iterator chunks*(document: PackedJson): ImmStrSlice =
  ## Yields the complete document in source order, including outer whitespace.
  ## Each slice owns a reference to its backing bytes.
  if document.value.isDefault:
    yield toImmStr("null").toSlice
  else:
    for piece in document.value.pieces:
      yield piece

proc compact*(document: PackedJson): PackedJson =
  ## Copies all bytes into one allocation, preserving outer whitespace.
  ## Older views and documents keep their original storage alive.
  if document.value.isDefault:
    return document
  var builder = initImmStrBuilder(document.value.pieces.total)
  for piece in document.chunks:
    builder.add(piece)
  PackedJson(
    value: PackedValue(
      pieces: singleton(builder.toImmStr.toSlice), span: document.value.span
    )
  )

proc `$`*(document: PackedJson): string =
  ## Copies the document exactly, including its outer whitespace.
  if document.value.isDefault:
    return "null"
  result = newStringOfCap(document.value.pieces.total)
  for piece in document.value.pieces:
    result.add(piece)

proc pieceCount*(document: PackedJson): int =
  ## Number of immutable slices in the document's rope.
  document.value.pieces.len

proc getStrSlice*(value: PackedValue): Option[ImmStrSlice] =
  ## Shares unescaped string contents when held in a single piece.
  value.requireKind(JString)
  let hit = value.pieces.seekByte(value.span.first)
  let piece = value.pieces[hit.index]
  if value.span.past - hit.before <= piece.len:
    let content =
      piece.slice(value.span.first - hit.before + 1, value.span.past - hit.before - 2)
    if content.find('\\') < 0:
      return some(content)

proc getStr*(value: PackedValue): string =
  ## Returns the decoded string. Raises ValueError for other kinds.
  let shared = value.getStrSlice()
  if shared.isSome:
    return $shared.get
  var c = initCursor(value.pieces, value.span)
  c.decodeString(value.span.past - value.span.first - 2)

proc getBool*(value: PackedValue): bool =
  ## Returns the boolean. Raises ValueError for other kinds.
  value.requireKind(JBool)
  var c = initCursor(value.pieces, value.span)
  c.peek == 't'

proc getInt*(value: PackedValue): BiggestInt =
  ## Raises ValueError for other kinds or an integer outside BiggestInt.
  value.requireKind(JInt)
  let literal = value.rawJson()
  if parseBiggestInt(literal, result) != literal.len:
    raise newException(ValueError, "Expected an integer")

proc getFloat*(value: PackedValue): float =
  ## Converts a JSON number to a float. Raises ValueError for other kinds.
  if value.kind notin {JInt, JFloat}:
    raise newException(ValueError, "Expected a JSON number")
  let literal = value.rawJson()
  if parseFloat(literal, result) != literal.len:
    raise newException(ValueError, "Expected a JSON number")

proc toJsonValue*(value: PackedValue): tree.JsonValue =
  ## Decodes this subtree into the existing persistent JSON representation.
  tree.parseJsonValue(value.rawJson())

proc detach*(value: PackedValue): PackedJson =
  ## Copies the selected text into a new document with its own allocation.
  if value.isDefault:
    return default(PackedJson)
  let bytes = value.span.past - value.span.first
  var builder = initImmStrBuilder(bytes)
  for piece in slices(value.pieces, value.span):
    builder.add(piece)
  PackedJson(
    value: PackedValue(pieces: singleton(builder.toImmStr.toSlice), span: (0, bytes))
  )

proc exactPieces(value: PackedValue): Pieces =
  if value.isDefault:
    return singleton(toImmStr("null").toSlice)
  let first = value.pieces.seekByte(value.span.first)
  let last = value.pieces.seekByte(value.span.past - 1)
  result = value.pieces.drop(first.index).take(last.index - first.index + 1)
  let prefix = value.span.first - first.before
  if prefix > 0:
    result[0] = result[0].slice(prefix, result[0].high)
  let suffix = value.pieces[last.index].len - (value.span.past - last.before)
  if suffix > 0:
    result[result.high] = result[^1].slice(0, result[^1].high - suffix)

proc replaceSpan(
    document: PackedJson, span: Span, replacement: PackedValue
): PackedJson =
  let source = document.value.pieces
  let first = source.seekByte(span.first)
  let last = source.seekByte(span.past - 1)
  var fresh = replacement.exactPieces()
  let added = fresh.total
  let removed = span.past - span.first
  if added > high(int) - (source.total - removed):
    raise newException(ValueError, "Replacement exceeds the document size limit")
  let prefix = span.first - first.before
  if prefix > 0:
    fresh = singleton(source[first.index].slice(0, prefix - 1)) & fresh
  let tail = source[last.index]
  let suffix = span.past - last.before
  if suffix < tail.len:
    fresh.add(tail.slice(suffix, tail.high))
  result.value = PackedValue(
    pieces: source.splice(first.index, last.index - first.index + 1, fresh),
    span: (document.value.span.first, document.value.span.past - removed + added),
  )

proc replacePath*[P: tuple](
    document: PackedJson, path: P, replacement: PackedValue
): PackedJson =
  ## Replaces one existing value. String steps select the last decoded key.
  ## Integer steps select array elements. A missing step fails before editing.
  let source =
    if document.value.isDefault:
      parsePackedJson("null")
    else:
      document
  var span = source.value.span
  var depth = 0
  for _, step in fieldPairs(path):
    var c = initCursor(source.value.pieces, (span.first, source.value.span.past))
    when step is string:
      if c.peek != '{':
        raise newException(ValueError, "Expected an object at this path step")
      span = c.findMember(step)
      if span.first < 0:
        raise newException(KeyError, step)
    elif step is int:
      if c.peek != '[':
        raise newException(ValueError, "Expected an array at this path step")
      if not c.seekElement(step):
        raise newException(IndexDefect, "Invalid JSON array index " & $step)
      span = (c.pos, -1)
    else:
      {.error: "Packed JSON paths accept string and int steps".}
    inc depth
  # Object lookup already recorded both ends. Only an array step leaves
  # the selected value's end unknown.
  if span.past < 0:
    var target = initCursor(source.value.pieces, (span.first, source.value.span.past))
    target.skipKnown()
    span.past = target.pos
  if not replacement.isDefault:
    var inserted = initCursor(replacement.pieces, replacement.span)
    inserted.skipValue(depth)
  source.replaceSpan(span, replacement)

proc replacePath*[P: tuple](
    document: PackedJson, path: P, replacement: tree.JsonValue
): PackedJson =
  ## Encodes a tree value as JSON before replacing the selected span.
  document.replacePath(path, parsePackedJson($replacement).root)
