import std/unittest
import ../examples/clove/values

proc integer(n: int64): Value =
  Value(kind: ValueKind.Integer, integer: n)

proc keyword(name: string): Value =
  Value(kind: ValueKind.Keyword, text: name.toImmStr())

suite "Clove values":
  test "nil and false are the only false values":
    check not Value(kind: ValueKind.Nil).truthy()
    check not Value(kind: ValueKind.Bool, boolean: false).truthy()
    check Value(kind: ValueKind.Bool, boolean: true).truthy()
    check integer(0).truthy()
    check Value(kind: ValueKind.String).truthy()
    check Value(kind: ValueKind.List).truthy()

  test "strings, symbols, and keywords are distinct keys":
    let text = toImmStr("word")
    let symbol = Value(kind: ValueKind.Symbol, text: text)
    let word = Value(kind: ValueKind.String, text: text)
    let key = keyword("word")
    check toTrieSet([symbol, word, key]).len == 3
    check $symbol == "word"
    check $word == "\"word\""
    check $key == ":word"

  test "sequence keys compare by elements across lists and vectors":
    let list =
      Value(kind: ValueKind.List, elements: toTrieVec([integer(1), integer(2)]))
    let vector = Value(kind: ValueKind.Vector, elements: list.elements)
    let reversed =
      Value(kind: ValueKind.List, elements: toTrieVec([integer(2), integer(1)]))
    check list == vector
    check hash(list) == hash(vector)
    check list != reversed
    check $list == "(1 2)"
    check $vector == "[1 2]"
    var table = toTrieMap([(list, integer(3))])
    let before = table
    table[vector] = integer(4)
    check table.len == 1
    check table[list] == integer(4)
    check before[vector] == integer(3)

  test "recursively equal maps and sets can serve as keys":
    let leftSet =
      Value(kind: ValueKind.Set, members: toTrieSet([integer(2), integer(1)]))
    let rightSet =
      Value(kind: ValueKind.Set, members: toTrieSet([integer(1), integer(2)]))
    let left = Value(
      kind: ValueKind.Map,
      entries: toTrieMap(
        [(keyword("b"), Value(kind: ValueKind.List)), (keyword("a"), leftSet)]
      ),
    )
    let right = Value(
      kind: ValueKind.Map,
      entries: toTrieMap(
        [(keyword("a"), rightSet), (keyword("b"), Value(kind: ValueKind.Vector))]
      ),
    )
    check left == right
    check hash(left) == hash(right)
    check toTrieSet([left, right]).len == 1
    check right in toTrieMap([(left, integer(0))])
    check $left == "{:a #{1 2} :b ()}"

  test "printed strings round-trip through the reader":
    let text = toImmStr("quotes \" slash \\ tab\t\n\r\b\f\0\x01\x7f Ω😀")
    let printed = $Value(kind: ValueKind.String, text: text)
    check printed ==
      "\"quotes \\\" slash \\\\ tab\\t\\n\\r\\b\\f\\u0000\\u0001\\u007F Ω😀\""
    check readForms(printed)[0].text == text

  test "function equality uses identity and builtins compare by name":
    let function =
      Value(kind: ValueKind.Function, function: CloveFunction(name: "f".toImmStr()))
    let other =
      Value(kind: ValueKind.Function, function: CloveFunction(name: "f".toImmStr()))
    let alias = function
    check function == alias
    check hash(function) == hash(alias)
    check function != other
    check toTrieSet([function, other, alias]).len == 2
    check $function == "#<fn f>"
    check $Value(kind: ValueKind.Function) == "#<fn>"
    let builtin = Value(kind: ValueKind.Builtin, text: "+".toImmStr())
    check builtin == Value(kind: ValueKind.Builtin, text: "+".toImmStr())
    check builtin != Value(kind: ValueKind.Symbol, text: "+".toImmStr())
    check $builtin == "#<builtin +>"
