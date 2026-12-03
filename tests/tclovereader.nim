import std/[math, strutils, unittest]
import thetos/clove/reader
from thetos/private/runtime import liveAllocations

proc checkError(input, message: string, offset, line, column: int) =
  const sourceName = "example.clj"
  try:
    discard readForms(input, sourceName)
    check false
  except ReaderError as error:
    check error.sourceName == sourceName
    check error.position == SourcePosition(offset: offset, line: line, column: column)
    check error.msg.startsWith(sourceName & ":" & $line & ":" & $column & ": ")
    check message in error.msg

suite "Clove reader":
  test "reads nil, booleans, and signed decimal int64 values":
    let forms =
      readForms("nil true false +42 -7 0 -9223372036854775808 9223372036854775807")
    check forms.len == 8
    check forms[0].kind == FormKind.Nil
    check forms[1].kind == FormKind.Bool
    check forms[1].boolean
    check not forms[2].boolean
    check forms[3].kind == FormKind.Integer
    check forms[3].integer == 42
    check forms[4].integer == -7
    check forms[5].integer == 0
    check forms[6].integer == low(int64)
    check forms[7].integer == high(int64)

  test "reports invalid decimal integers and overflow":
    checkError(" 9223372036854775808", "out of int64 range", 1, 1, 2)
    checkError("-9223372036854775809", "out of int64 range", 0, 1, 1)
    checkError("12abc", "invalid decimal integer", 0, 1, 1)
    checkError("-1_000", "invalid decimal integer", 0, 1, 1)

  test "reads decimal floats, exponents, and symbolic IEEE values":
    let forms = readForms("+1.5 -.25 .0 2. 1e3 -2.5e-2 ##Inf ##-Inf ##NaN")
    let numbers = [1.5, -0.25, 0.0, 2.0, 1000.0, -0.025, Inf, NegInf]
    check forms.len == numbers.len + 1
    for i, number in numbers:
      check forms[i].kind == FormKind.Float
      check forms[i].floating == number
    check forms[^1].kind == FormKind.Float
    check forms[^1].floating.isNaN
    for source in ["1e", "1e+", "1.0x", "1.2.3", "1e0_1"]:
      checkError(source, "invalid decimal float", 0, 1, 1)
    checkError("1e99999999999999", "float exponent out of range", 0, 1, 1)
    checkError("##Unknown", "invalid symbolic float", 0, 1, 1)

  test "reads symbols and namespaced keywords":
    let forms = readForms("clojure.core/assoc :person/name + - / valid? -> item' nil?")
    check forms.len == 9
    check forms[0].kind == FormKind.Symbol
    check $forms[0].text == "clojure.core/assoc"
    check forms[1].kind == FormKind.Keyword
    check $forms[1].text == "person/name"
    check $forms[2].text == "+"
    check $forms[3].text == "-"
    check $forms[4].text == "/"
    check $forms[5].text == "valid?"
    check $forms[6].text == "->"
    check $forms[7].text == "item'"
    check $forms[8].text == "nil?"
    checkError(":", "expected a keyword name", 0, 1, 1)
    checkError("::keyword", "auto-resolved keywords are unsupported", 0, 1, 1)

  test "decodes string escapes and preserves literal newlines":
    let forms =
      readForms("\"\\\"\\\\\\b\\f\\n\\r\\t\\u03A9\\uD83D\\uDE00\" \"a\r\nb\" \"\"")
    check forms.len == 3
    check forms[0].kind == FormKind.String
    check $forms[0].text == "\"\\\b\f\n\r\tΩ😀"
    check $forms[1].text == "a\r\nb"
    check $forms[2].text == ""

  test "reports unterminated strings and malformed escapes":
    checkError(" \"abc", "unterminated string", 1, 1, 2)
    checkError("\"abc\\", "unterminated string escape", 4, 1, 5)
    checkError("\"\\q\"", "unsupported string escape", 1, 1, 2)
    checkError("\"\\u00z0\"", "expected four hexadecimal digits", 5, 1, 6)
    checkError("\"\\u0x41\"", "expected four hexadecimal digits", 4, 1, 5)
    checkError("\"\\u0_41\"", "expected four hexadecimal digits", 4, 1, 5)
    checkError("\"\\u123", "expected four hexadecimal digits", 6, 1, 7)
    checkError("\"\\uD800\"", "must be followed by a low surrogate", 1, 1, 2)
    checkError("\"\\uDC00\"", "must follow a high surrogate", 1, 1, 2)

  test "skips commas, comments, and whitespace between forms":
    check readForms(" \t,; empty\r\n").len == 0
    let forms = readForms("a,; first\r\n[1, 2 ; second\r3]\n:b; end")
    check forms.len == 3
    check $forms[0].text == "a"
    check forms[1].kind == FormKind.Vector
    check forms[1].elements.len == 3
    check forms[1].elements[2].span.start ==
      SourcePosition(line: 3, column: 1, offset: 26)
    check $forms[2].text == "b"
    check forms[2].span.start == SourcePosition(line: 4, column: 1, offset: 29)

  test "distinguishes empty collection forms":
    let forms = readForms("() [] {} #{}")
    check forms.len == 4
    check forms[0].kind == FormKind.List
    check forms[0].elements.len == 0
    check forms[1].kind == FormKind.Vector
    check forms[1].elements.len == 0
    check forms[2].kind == FormKind.Map
    check forms[2].entries.len == 0
    check forms[3].kind == FormKind.Set
    check forms[3].elements.len == 0

  test "preserves ordered map pairs and set member forms":
    let forms = readForms("{(f 1) [2], :a 3, :a 4} #{:a, :b, :a}")
    let map = forms[0]
    check map.kind == FormKind.Map
    check map.entries.len == 3
    check map.entries[0].key.kind == FormKind.List
    check map.entries[0].value.kind == FormKind.Vector
    check $map.entries[1].key.text == "a"
    check map.entries[1].value.integer == 3
    check $map.entries[2].key.text == "a"
    check map.entries[2].value.integer == 4
    let set = forms[1]
    check set.kind == FormKind.Set
    check set.elements.len == 3
    check $set.elements[0].text == "a"
    check $set.elements[1].text == "b"
    check $set.elements[2].text == "a"

  test "retains nested forms across trie nodes":
    let pairs = readForms("{" & ":k [\"value\"] ".repeat(65) & "}")[0].entries
    check pairs.len == 65
    for pair in pairs:
      check $pair.key.text == "k"
      check $pair.value.elements[0].text == "value"

  test "expands nested quotes and tracks source spans":
    let form = readForms("''x")[0]
    check form.kind == FormKind.List
    check form.span.start == SourcePosition(offset: 0, line: 1, column: 1)
    check form.span.stop == SourcePosition(offset: 3, line: 1, column: 4)
    check form.elements.len == 2
    let quoteSymbol = form.elements[0]
    check quoteSymbol.kind == FormKind.Symbol
    check $quoteSymbol.text == "quote"
    check quoteSymbol.span.start == form.span.start
    check quoteSymbol.span.stop == SourcePosition(offset: 1, line: 1, column: 2)
    let inner = form.elements[1]
    check inner.kind == FormKind.List
    check $inner.elements[0].text == "quote"
    check $inner.elements[1].text == "x"
    check inner.elements[1].span.start == SourcePosition(offset: 2, line: 1, column: 3)

  test "reads the persistent update example as nested source forms":
    const source =
      "(let [before {:hits [1 2]} after (assoc before :hits (conj (:hits before) 3))] " &
      "[(:hits before) (:hits after)])"
    let forms = readForms(source)
    check forms.len == 1
    let form = forms[0]
    check form.kind == FormKind.List
    check form.span.stop.offset == source.len
    check form.elements.len == 3
    check $form.elements[0].text == "let"
    let bindings = form.elements[1]
    check bindings.kind == FormKind.Vector
    check bindings.elements.len == 4
    check $bindings.elements[0].text == "before"
    let entry = bindings.elements[1].entries[0]
    check entry.key.kind == FormKind.Keyword
    check $entry.key.text == "hits"
    check entry.value.kind == FormKind.Vector
    check entry.value.elements[0].integer == 1
    check entry.value.elements[1].integer == 2
    check $bindings.elements[2].text == "after"
    let assoc = bindings.elements[3]
    check $assoc.elements[0].text == "assoc"
    check $assoc.elements[1].text == "before"
    check $assoc.elements[2].text == "hits"
    let conj = assoc.elements[3]
    check $conj.elements[0].text == "conj"
    check $conj.elements[1].elements[0].text == "hits"
    check $conj.elements[1].elements[1].text == "before"
    check conj.elements[2].integer == 3
    let body = form.elements[2]
    check body.kind == FormKind.Vector
    check $body.elements[0].elements[1].text == "before"
    check $body.elements[1].elements[1].text == "after"

  test "reports delimiter errors and missing forms at their source positions":
    checkError("(\n [1)", "expected ']'", 5, 2, 4)
    checkError("1 }", "unexpected closing delimiter '}'", 2, 1, 3)
    checkError("\n#{1", "unclosed '#{'", 1, 2, 1)
    checkError("{:a 1\r\n :b}", "expected a value for the map key at 2:2", 10, 2, 4)
    checkError("{:a]", "while reading a map value", 3, 1, 4)
    checkError("' ; comment", "expected a form after quote", 11, 1, 12)
    checkError("#_ x", "unsupported reader dispatch", 0, 1, 1)
    checkError("@x", "unsupported reader macro", 0, 1, 1)

  test "yields complete forms before an incomplete form":
    var numbers: seq[int64]
    expect IncompleteInputError:
      for form in iterForms("1 2 [3"):
        numbers.add(form.integer)
    check numbers == @[1'i64, 2]

  test "distinguishes unfinished input from malformed input":
    for input in ["(", "' ", "{:x", "#", "\"abc", "\"a\\", "\"\\u12", "\"\\uD800\\"]:
      expect IncompleteInputError:
        discard readForms(input)
    for input in ["(]", "')", "{:x}", "#x", "\"\\u12x", "\"\\uD800x", "\"\\uD800\\x"]:
      try:
        discard readForms(input)
        check false
      except ReaderError as error:
        check not (error of IncompleteInputError)

  test "prints forms back to reader syntax":
    let source = """(defn f [x] {:k "a\"b\n" :set #{1.5 nil true} :q '(a ##Inf)})"""
    let form = readForms(source)[0]
    check $form ==
      """(defn f [x] {:k "a\"b\n" :set #{1.5 nil true} :q (quote (a ##Inf))})"""
    check $readForms($form)[0] == $form
    let wide = readForms(
      "(defn f [n] (let [alpha 1 beta {:k 2}] (+ alpha beta alpha beta alpha beta)))"
    )[0]
    check toSource(wide, width = 30) == """(defn f [n]
  (let [alpha 1
        beta {:k 2}]
    (+ alpha
      beta
      alpha
      beta
      alpha
      beta)))"""

  test "read errors release complete forms and partially built collections":
    for input in ["[1] :ok {:a [1] :b [2", "[:x 2)", "{:a 1 [2", "{[1] [2)", "{[1]}"]:
      let before = liveAllocations()
      expect ReaderError:
        discard readForms(input)
      check liveAllocations() == before
      expect ReaderError:
        for form in iterForms(input):
          discard form.kind
      check liveAllocations() == before
