import std/unittest
from thetos/private/runtime import liveAllocations
import thetos/clove/[builtins, values]

proc core(name: string, args: varargs[Value]): Value =
  callBuiltin(name, args)

proc number(n: int64): Value =
  Value(kind: ValueKind.Integer, integer: n)

proc keyword(s: string): Value =
  Value(kind: ValueKind.Keyword, text: s.toImmStr)

proc stringValue(s: string): Value =
  Value(kind: ValueKind.String, text: s.toImmStr)

suite "Clove core functions":
  test "arithmetic uses signed int64, including its boundary values":
    check core("+") == number(0)
    check core("*") == number(1)
    check core("-", number(4)) == number(-4)
    check core("-", number(4), number(2), number(6)) == number(-4)
    check core("quot", number(-7), number(3)) == number(-2)
    let minimum = number(low(int64))
    let maximum = number(high(int64))
    check core("+", minimum, maximum) == number(-1)
    check core("-", minimum, minimum) == number(0)
    check core("*", minimum, number(0)) == number(0)
    check core("*", minimum, number(1)) == minimum
    check core("*", number(low(int64) div 2), number(2)) == minimum
    check core("*", number(-3), number(-3)) == number(9)
    when compileOption("overflowChecks") and not compileOption("panics"):
      for (name, a, b) in [
        ("+", maximum, number(1)),
        ("+", minimum, number(-1)),
        ("-", minimum, number(1)),
        ("-", maximum, number(-1)),
        ("*", minimum, number(-1)),
        ("*", number(-1), minimum),
        ("*", minimum, number(2)),
        ("*", number(2), minimum),
        ("*", number(3037000500), number(3037000500)),
        ("quot", minimum, number(-1)),
      ]:
        expect ValueError:
          discard core(name, a, b)
      expect ValueError:
        discard core("-", minimum)
    expect ValueError:
      discard core("quot", number(1), number(0))

  test "comparisons accept chains and not uses Clove truth values":
    check core("<", number(-1), number(0), number(2)).boolean
    check core("<=", number(0), number(0), number(2)).boolean
    check core(">", number(2), number(0), number(-3)).boolean
    check not core(">=", number(2), number(0), number(1)).boolean
    check core("=", core("list", number(1)), core("vector", number(1))).boolean
    check core("not", Value()).boolean
    check not core("not", number(0)).boolean
    expect ValueError:
      discard core("+", Value())
    expect ValueError:
      discard core("quot", number(1))

  test "map functions distinguish missing keys and nil values and preserve snapshots":
    let k = keyword("hits")
    let k2 = keyword("seen")
    let before = core("hash-map", k, Value())
    let after = core("assoc", before, k, number(2), k2, number(3))
    check core("get", before, k, number(99)).kind == ValueKind.Nil
    check core("get", before, k2, number(99)) == number(99)
    check core("contains?", before, k).boolean
    check not core("contains?", before, k2).boolean
    check not core("contains?", Value(), k).boolean
    check core("dissoc", after, k, k2) == core("hash-map")
    check core("count", after) == number(2)
    check core("assoc", Value(), k, number(1)) == core("hash-map", k, number(1))
    let pair = core("vector", k, number(2))
    check core("conj", before, pair, core("hash-map", k2, number(3))) == after
    check core("conj", before, core("list", pair)) == core("hash-map", k, number(2))
    expect ValueError:
      discard core("hash-map", k)
    expect ValueError:
      discard core("assoc", before, k, number(1), k2)
    expect ValueError:
      discard core("conj", before, core("vector", k))

  test "vector assoc appends at its length and conj preserves earlier versions":
    let before = core("vector", number(1), number(2))
    let after = core("assoc", before, number(1), number(9), number(2), number(3))
    check after == core("vector", number(1), number(9), number(3))
    check core("conj", before, number(3)) ==
      core("vector", number(1), number(2), number(3))
    check $before == "[1 2]"
    check core("contains?", before, number(1)).boolean
    check not core("contains?", before, number(2)).boolean
    check core("get", before, keyword("missing"), number(7)) == number(7)
    check core("get", before, number(high(int64))).kind == ValueKind.Nil
    for invalid in [number(-1), number(high(int64)), keyword("x")]:
      expect ValueError:
        discard core("assoc", before, invalid, Value())

  test "sets return the stored member and support persistent insertion and removal":
    let list = core("list", number(1))
    let vector = core("vector", number(1))
    let before = core("hash-set", list, Value())
    let after = core("conj", before, keyword("new"), Value(), vector)
    check core("count", before) == number(2)
    check core("count", after) == number(3)
    check core("get", before, vector).kind == ValueKind.List
    check core("get", after, vector).kind == ValueKind.List
    check core("get", core("hash-set", vector, list), list).kind == ValueKind.Vector
    check core("get", before, Value(), number(99)).kind == ValueKind.Nil
    check core("contains?", before, vector).boolean
    check core("disj", after, keyword("new"), Value()) == core("hash-set", list)

  test "list insertion and sequential operations follow logical element order":
    let before = core("list", number(4))
    let after = core("conj", before, number(3), number(2), number(1))
    check $before == "(4)"
    check $after == "(1 2 3 4)"
    check $core("conj", Value(), number(2), number(1)) == "(1 2)"
    check core("first", after) == number(1)
    check $core("rest", after) == "(2 3 4)"
    check core("rest", Value()) == core("list")
    check core("first", core("vector")).kind == ValueKind.Nil
    check core("nth", after, number(3)) == number(4)
    check core("nth", after, number(-1), number(7)) == number(7)
    expect ValueError:
      discard core("nth", after, number(4))
    expect ValueError:
      discard core("first", number(9))

  test "string indexing uses Unicode code points and str concatenates display values":
    let input = stringValue("a😀Ω")
    check core("count", input) == number(3)
    check core("get", input, number(1)) == stringValue("😀")
    check core("nth", input, number(2)) == stringValue("Ω")
    check core("nth", input, number(3), number(-1)) == number(-1)
    check core("str", input, keyword("k"), number(3), Value()) ==
      stringValue("a😀Ω:k3")

  test "rem, name, get-in, assoc-in, and record functions":
    check core("rem", number(-7), number(2)) == number(-1)
    check core("rem", number(low(int64)), number(-1)) == number(0)
    expect ValueError:
      discard core("rem", number(1), number(0))
    check core("name", keyword("red")) == stringValue("red")
    let nested =
      core("assoc-in", Value(), core("vector", keyword("a"), number(0)), number(1))
    check $nested == "{:a {0 1}}"
    check core("get-in", nested, core("vector", keyword("a"), number(0))) == number(1)
    check core(
      "get-in", nested, core("vector", keyword("missing"), keyword("x")), keyword("d")
    ) == keyword("d")
    expect ValueError:
      discard core("assoc-in", nested, core("vector"), number(1))
    let point = core("record", keyword("Point"), keyword("x"), number(1))
    check point.kind == ValueKind.Record
    check $core("record-type", point) == "Point"
    check $core("conj", point, core("vector", keyword("y"), number(2))) ==
      "#Point{:x 1 :y 2}"
    expect ValueError:
      discard core("record", stringValue(""))
    expect ValueError:
      discard core("record", keyword("P"), keyword("x"))

  test "failed collection updates release partial results while evaluating arguments":
    let before = liveAllocations()
    block:
      let key = keyword("held")
      let vector = core("vector", key)
      let map = core("hash-map", key, vector)
      let pair = core("vector", keyword("new"), vector)
      var arguments: seq[Value]
      expect ValueError:
        discard callBuiltin("assoc", [vector, number(0), map, number(5), key])
      expect ValueError:
        arguments.add(callBuiltin("assoc", [vector, number(0), map, number(5), key]))
      expect ValueError:
        arguments.add(callBuiltin("conj", [map, pair, vector]))
      expect ValueError:
        arguments.add(callBuiltin("dissoc", [vector, key]))
      expect ValueError:
        arguments.add(callBuiltin("disj", [map, key]))
      check arguments.len == 0
      check vector.elements[0] == key
      check map.entries.len == 1
    check liveAllocations() == before
