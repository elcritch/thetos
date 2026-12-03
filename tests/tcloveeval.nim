import std/[strutils, unittest]
import thetos/atom
import thetos/clove/evaluator
import thetos/private/runtime

static:
  doAssert not compiles(
    block:
      proc registerCapture(vm: var Interpreter) =
        var counter = 0
        vm.defineFunction(
          "captured",
          proc(args: openArray[Value]): Value =
            inc counter
            toClove(counter),
        )

  )

suite "Clove evaluator":
  test "retains both snapshots from the sharing example":
    const source = staticRead("../examples/clove/sharing.clj")
    var vm: Interpreter
    let result = vm.eval(source, "sharing.clj")
    check $result == "[[1 2] [1 2 3]]"

  test "returns the last form and carries definitions across submissions":
    var vm: Interpreter
    check vm.eval("; empty").kind == ValueKind.Nil
    check vm.eval("(def x 10) (+ x 2)").integer == 12
    check vm.eval("(def x (+ x 1))").integer == 11
    let form = readForms("x")[0]
    check vm.eval(form).integer == 11
    var other: Interpreter
    expect EvalError:
      discard other.eval(form)

  test "floats support mixed arithmetic, ordering and float64 interop":
    var vm: Interpreter
    vm.defineValue("fraction", 0.25)
    check $vm.eval(
      "[(+ 2 fraction) (- 3.5 2) (- fraction) (* 2 fraction) (/ 3 2) (/ 4)]"
    ) == "[2.25 1.5 -0.25 0.5 1.5 0.25]"
    check $vm.eval("[(< 0 0.25 1) (>= 1.0 1) (= 1.0 1) (= 1.0 1e0)]") ==
      "[true true false true]"
    check vm.eval("'1e-2").fromClove(float64) == 0.01
    check vm.eval("42").fromClove(float64) == 42.0
    let numbers = toTrieVec([1.5, 1.0000000000000002])
    let value = toClove(numbers)
    check vm.eval($value).fromClove(TrieVec[float64]) == numbers
    expect EvalError:
      discard vm.eval("(quot 3.0 2)")
    expect EvalError:
      discard vm.eval("(+ 1.0 :missing)")
    expect ValueError:
      discard vm.eval("1.0").fromClove(int64)

  test "floating values round trip and act as map keys and set members":
    var vm: Interpreter
    check $vm.eval("[(/ 1.0 0.0) (/ -1.0 0.0) (/ 0.0 0.0)]") == "[##Inf ##-Inf ##NaN]"
    check $vm.eval("[(get {-0.0 :zero} 0.0) (get {##NaN :nan} (/ 0.0 0.0))]") ==
      "[:zero :nan]"
    check $vm.eval("[(contains? #{2.5} 2.5) (contains? #{1.0} 1)]") == "[true false]"

  test "let sees earlier bindings and a closure retains its lexical snapshot":
    var vm: Interpreter
    discard vm.eval("(def x 100)")
    let values = vm.eval(
      """
      (let [x 1
            f (fn [n] (+ x n))
            x (f 10)]
        [(f 20) x (let [x nil] x)])
    """
    )
    check $values == "[21 11 nil]"
    check vm.eval("x").integer == 100
    check vm.eval("(let [])").kind == ValueKind.Nil

  test "if selects one branch and do returns the last value":
    var vm: Interpreter
    check $vm.eval(
      """
      [(if false missing :else)
       (if nil missing)
       (if [] (do :first :last) missing)
       (if 0 true false)
       (do)]
    """
    ) == "[:else nil :last true nil]"

  test "functions can be returned, passed, shadowed, and called recursively":
    var vm: Interpreter
    discard vm.eval(
      """
      (defn make-adder [x] (fn [y] (+ x y)))
      (defn twice [f x] (f (f x)))
      (defn factorial [n] (if (< n 2) 1 (* n (factorial (- n 1)))))
    """
    )
    check vm.eval("(twice (make-adder 3) 2)").integer == 8
    check vm.eval("(factorial 6)").integer == 720
    check vm.eval("(let [+ -] (+ 5 2))").integer == 3
    check vm.eval("(let [+ -] (clojure.core/+ 5 2))").integer == 7
    check vm.eval("((fn sum [n] (if (= n 0) 0 (+ n (sum (- n 1))))) 4)").integer == 10
    discard vm.eval("(defn read-later [] later)")
    check vm.eval("(def later 11) (read-later)").integer == 11

  test "nested closures capture through intermediate frames and keep their own values":
    var vm: Interpreter
    let result = vm.eval(
      """
      (defn make [x]
        (let [make-inner (fn [y] (fn [] [x y]))
              x :shadowed]
          (make-inner 2)))
      (let [a (make 7) b (make 9)] [(a) (b) (= a b)])
      """
    )
    check $result == "[[7 2] [9 2] false]"

  test "deep non-tail recursion keeps pending operands on the VM stack":
    var vm: Interpreter
    let result = vm.eval(
      """
      (defn sum [n] (if (= n 0) 0 (+ n (sum (- n 1)))))
      (sum 12000)
      """
    )
    check result.integer == 72006000

  test "compiled functions resolve globals again on each call":
    var vm: Interpreter
    discard vm.eval("(def combine +) (defn apply-combine [x] (combine x 3))")
    check vm.eval("(apply-combine 5)").integer == 8
    check vm.eval("(def combine -) (apply-combine 5)").integer == 2
    check vm.eval("(list)").kind == ValueKind.List

  test "builtin fallback respects redefinitions and resolves before call arguments":
    var vm: Interpreter
    discard vm.eval("(defn combine [x y] (+ x y))")
    check vm.eval("(combine 5 2)").integer == 7
    check vm.eval("(combine (do (def + -) 5) 2)").integer == 3
    check vm.eval("(def + clojure.core/+) (+ (do (def + -) 5) 2)").integer == 7
    check vm.eval("(combine 5 2)").integer == 3
    check vm.eval("(def + nil) +").kind == ValueKind.Nil
    check vm.eval("(clojure.core/+ 5 2)").integer == 7

  test "a named function can escape through a nested closure and be shadowed":
    var vm: Interpreter
    let value = vm.eval(
      """
      (defn outer [] (fn [] (fn [] outer)))
      (def original outer)
      (def read-back ((outer)))
      (def outer nil)
      [(= (read-back) original)
       ((fn self [self] self) 7)
       ((fn self [] (let [self 9] self)))]
      """
    )
    check $value == "[true 7 9]"

  test "registered Nim procs retain their typed environment as first-class functions":
    proc defineCounter(vm: var Interpreter) =
      vm.defineFunction(
        "next-number",
        newAtomRef(0'i64),
        proc(counter: AtomRef[int64], args: openArray[Value]): Value {.nimcall.} =
          if args.len != 0:
            raise newException(ValueError, "next-number takes no arguments")
          toClove(counter.updateIt(it + 1)),
      )

    let before = liveAllocations()
    block:
      var vm: Interpreter
      vm.defineCounter()
      discard vm.eval("(def saved next-number) (defn call-it [f] (f))")
      check $vm.eval("[(call-it next-number) (saved) (= next-number saved)]") ==
        "[1 2 true]"
      check vm.eval("(defn next-number [] 42) (next-number)").integer == 42
      check vm.eval("(saved)").integer == 3
    check liveAllocations() == before

  test "host callback failures carry the Clove call site":
    var vm: Interpreter
    vm.defineFunction(
      "fail-host",
      proc(args: openArray[Value]): Value {.nimcall.} =
        raise newException(IOError, "host unavailable"),
    )
    try:
      discard vm.eval("(do (fail-host))", "host.clj")
      check false
    except EvalError as error:
      check error.sourceName == "host.clj"
      check error.position == SourcePosition(line: 1, column: 5, offset: 4)
      check error.parent of IOError
      check "host unavailable" in error.msg
    check vm.eval("(+ 1 2)").integer == 3

  test "registering a callback validates the function name and callback":
    var vm: Interpreter
    let callback: NativeFunction = proc(args: openArray[Value]): Value {.nimcall.} =
      Value()
    for name in ["", "a b", ":a", "foo/bar", "8", "a ; trailing input", "&"]:
      expect ValueError:
        vm.defineFunction(name, callback)
    expect ValueError:
      vm.defineFunction("valid-name", nil)
    expect EvalError:
      discard vm.eval("valid-name")

  test "typed Thetos collections pass between the interpreter and Nim callbacks":
    type Hits = TrieMap[ImmStr, TrieVec[int16]]
    let key = "hits".toImmStr()
    let original = toTrieMap({key: toTrieVec([1'i16, 2'i16])})
    var vm: Interpreter
    vm.defineValue("initial", original)
    vm.defineFunction(
      "append-hit",
      key,
      proc(key: ImmStr, args: openArray[Value]): Value {.nimcall.} =
        var state = fromClove(args[0], Hits)
        state[key] = state[key].pushBack(fromClove(args[1], int16))
        toClove(state),
    )
    let updated = fromClove(vm.eval("(append-hit initial 3)"), Hits)
    check updated[key] == toTrieVec([1'i16, 2'i16, 3'i16])
    check fromClove(vm.eval("initial"), Hits) == original
    check original[key].len == 2

  test "conversions handle nested maps, sets, lists, and scalars":
    let nested = toTrieVec([toTrieMap({"odd": toTrieSet([1, 3])})])
    check fromClove(toClove(nested), typeof(nested)) == nested
    var vm: Interpreter
    check fromClove(vm.eval("'(4 5)"), TrieVec[uint8]) == toTrieVec([4'u8, 5'u8])
    check fromClove(toClove("a\0b"), string) == "a\0b"
    check fromClove(toClove(true), bool)
    check fromClove(toClove(uint64(high(int64))), uint64) == uint64(high(int64))

  test "typed maps can preserve Clove keywords and symbols as keys":
    var vm: Interpreter
    let input = vm.eval("{:hits 1 'hits 2 \"hits\" 3}")
    let mapped = fromClove(input, TrieMap[Value, int])
    check mapped[Value(kind: ValueKind.Keyword, text: "hits".toImmStr())] == 1
    check mapped[Value(kind: ValueKind.Symbol, text: "hits".toImmStr())] == 2
    check mapped[toClove("hits")] == 3
    check toClove(mapped) == input

  test "Clove-native Thetos types round-trip without allocating":
    let text = "sample".toImmStr()
    let vec = toTrieVec([toClove(text), toClove(2)])
    let map = toTrieMap({toClove(text): toClove(2)})
    let members = toTrieSet([toClove(text), toClove(2)])
    let before = liveAllocations()
    let textRoundTrip = fromClove(toClove(text), ImmStr)
    let vecRoundTrip = fromClove(toClove(vec), TrieVec[Value])
    let mapRoundTrip = fromClove(toClove(map), TrieMap[Value, Value])
    let setRoundTrip = fromClove(toClove(members), TrieSet[Value])
    check liveAllocations() == before
    check textRoundTrip == text
    check vecRoundTrip == vec
    check mapRoundTrip == map
    check setRoundTrip == members

  test "invalid conversions report errors without replacing bindings":
    var vm: Interpreter
    vm.defineValue("held", toTrieVec([1]))
    let overflow = toTrieVec([1'u64, high(uint64)])
    let mismatched = vm.eval("[1 :not-an-integer]")
    let before = liveAllocations()
    expect ValueError:
      vm.defineValue("held", overflow)
    expect ValueError:
      discard fromClove(mismatched, TrieVec[int])
    check liveAllocations() == before
    expect ValueError:
      discard fromClove(toClove(-1), uint64)
    expect ValueError:
      discard fromClove(toClove(128), int8)
    expect ValueError:
      discard fromClove(vm.eval(":sample"), ImmStr)
    expect ValueError:
      vm.defineValue("invalid/name", 3)
    check fromClove(vm.eval("held"), TrieVec[int]) == toTrieVec([1])

  test "a builtin receives all arguments without consuming surrounding operands":
    var vm: Interpreter
    let result = vm.eval("[:before (+" & repeat(" 1", 65) & ") :after]")
    check $result == "[:before 65 :after]"

  test "malformed forms in skipped branches do not prevent execution":
    var vm: Interpreter
    check vm.eval("(if false (let [x] x) 42)").integer == 42
    expect EvalError:
      discard vm.eval("(if true (let [x] x) 42)")

  test "quote preserves nested symbols and lists as data":
    var vm: Interpreter
    check $vm.eval("'(foo [(+ x 1) :x] {x #{bar}})") == "(foo [(+ x 1) :x] {x #{bar}})"
    check vm.eval("''x") == vm.eval("'(quote x)")
    check vm.eval("()").kind == ValueKind.List

  test "evaluates collection entries and arguments once in source order":
    var vm: Interpreter
    let values = vm.eval(
      """
      (def counter 0)
      (defn tick [] (def counter (+ counter 1)))
      (let [m {(tick) (tick)}
            s #{(tick) (tick)}]
        [(m 1) (s 3) (vector (tick) (tick)) counter])
    """
    )
    check $values == "[2 3 [5 6] 6]"

  test "keywords, maps, vectors, and sets can be called for lookup":
    var vm: Interpreter
    check $vm.eval(
      """
      [(:x {:x nil} :fallback)
       (:x {} :fallback)
       ({[1 2] :found} '(1 2))
       ({:x false} :other :fallback)
       ([:a :b] 1)
       (#{[1 2]} '(1 2))
       (#{:found} :missing)]
    """
    ) == "[nil :fallback :found :fallback :b [1 2] nil]"

  test "rejects duplicate literal keys and members after evaluation":
    var vm: Interpreter
    for source in ["{(+ 1 1) :a 2 :b}", "'{[1] :a (1) :b}", "#{(list 1) [1]}"]:
      expect EvalError:
        discard vm.eval(source)

  test "rejects malformed bindings, arity, and calls through the evaluator":
    var vm: Interpreter
    for source in [
      "(let [x] x)", "(let (x 1) x)", "(let [:x 1] 0)", "(def 1 2)", "(fn (x) x)",
      "(fn [x x] x)", "(fn [& args] args)", "(defn f)", "(quote)", "(if true)",
      "(if true 1 2 3)", "((fn [x] x))", "(1 2)", "([1] -1)", "([1] :x)", "(:k)",
      "(#{} 1 2)", "({} 1 2 3)", "(+ :x)",
    ]:
      checkpoint(source)
      expect EvalError:
        discard vm.eval(source)
    check vm.eval("(+ 2 3)").integer == 5

  test "loop and recur rebind slots without growing the stack":
    var vm: Interpreter
    check $vm.eval(
      "(loop [i 0 acc []] (if (< i 4) (recur (+ i 1) (conj acc (* i i))) acc))"
    ) == "[0 1 4 9]"
    check vm.eval("(loop [i 0] (if (< i 100000) (recur (+ i 1)) i))").integer == 100000
    # recur evaluates every argument before rebinding.
    check $vm.eval("(loop [a 1 b 2 n 0] (if (< n 1) (recur b a 1) [a b]))") == "[2 1]"
    # A function body is also a recur target.
    discard vm.eval("(defn fact [n acc] (if (<= n 1) acc (recur (- n 1) (* n acc))))")
    check vm.eval("(fact 20 1)").integer == 2432902008176640000
    # Closures made in an iteration keep that iteration's values.
    check $vm.eval(
      """
      (let [fs (loop [i 0 fs []] (if (< i 3) (recur (+ i 1) (conj fs (fn [] i))) fs))]
        [((nth fs 0)) ((nth fs 2))])
    """
    ) == "[0 2]"

  test "recur is rejected outside a tail position or target":
    var vm: Interpreter
    for source in [
      "(recur 1)", "(loop [i 0] (+ 1 (recur 1)))", "(loop [i 0] (recur))",
      "((fn [x] (recur 1 2)) 1)", "(loop [i 0] (let [x (recur 1)] x))",
      "(deref (future (recur)))", "(loop [i] i)",
    ]:
      checkpoint(source)
      expect EvalError:
        discard vm.eval(source)
    # Compile errors surface when their code runs, so a surrounding try sees them.
    check "tail position" in
      $vm.eval("(loop [i 0] (try (recur 1) (catch :default e (:msg e))))")

  test "try catches thrown values and runtime errors across frames":
    var vm: Interpreter
    discard vm.eval(
      """
      (defn check-positive [x]
        (if (< x 0) (throw (record 'NegativeError :msg "negative" :value x)) x))
      (defn safe [x]
        (try (check-positive x) (catch :default e [(record-type e) (:value e)])))
    """
    )
    check $vm.eval("[(safe 2) (safe -3)]") == "[2 [NegativeError -3]]"
    check $vm.eval("(try (nth [] 3) (catch Exception e e))") ==
      "#EvalError{:msg \"nth index out of bounds: 3\"}"
    check $vm.eval("(try 1 2 (catch :default e :unused))") == "2"
    check $vm.eval("(try :no-catch)") == ":no-catch"
    # The handler sees bindings from before the try and the stack is restored.
    check $vm.eval("(let [x 1] [x (try (+ 1 (throw x)) (catch :default e (+ e 10)))])") ==
      "[1 11]"
    check $vm.eval(
      "(try (try (throw :inner) (catch :default e (throw [:outer e]))) (catch :default e e))"
    ) == "[:outer :inner]"
    try:
      discard vm.eval("(do\n  (throw (record 'Boom :msg \"kaboom\")))", "throw.clj")
      check false
    except ThrownError as error:
      check error.msg == "throw.clj:2:3: Boom: kaboom"
      check $error.value == "#Boom{:msg \"kaboom\"}"
    for source in [
      "(try 1 (catch e 2))", "(try 1 (catch String e 2))", "(try 1 (finally 2))",
      "(try 1 (catch :default e 2) 3)", "(throw)",
    ]:
      checkpoint(source)
      expect EvalError:
        discard vm.eval(source)

  test "Nim callbacks can throw Clove values":
    var vm: Interpreter
    vm.defineFunction(
      "fail-with",
      proc(args: openArray[Value]): Value {.nimcall.} =
        raise newThrownError(args[0]),
    )
    check $vm.eval("(try (fail-with {:code 7}) (catch :default e (:code e)))") == "7"

  test "records keep a type name and act as maps for lookup and update":
    var vm: Interpreter
    discard vm.eval("(def p (record 'Point :x 1 :y 2))")
    check $vm.eval("p") == "#Point{:x 1 :y 2}"
    check $vm.eval("[(:x p) (get p :y) (contains? p :x) (count p) (record-type p)]") ==
      "[1 2 true 2 Point]"
    check $vm.eval("[(assoc p :x 5) (= p (record 'Point :x 1 :y 2)) (= p {:x 1 :y 2})]") ==
      "[#Point{:x 5 :y 2} true false]"
    check $vm.eval("[(dissoc p :x) (record-type {:x 1}) (assoc-in {:p p} [:p :y] 9)]") ==
      "[{:y 2} nil {:p #Point{:x 1 :y 9}}]"
    check vm.eval("(get #{(record 'A :k 1)} (record 'A :k 1))").kind == ValueKind.Record
    expect EvalError:
      discard vm.eval("(p :x)")

  test "reports a closure body error at its definition in an earlier submission":
    var vm: Interpreter
    let definition = "(defn broken []\n  missing)"
    discard vm.eval(definition, "defs.clj")
    try:
      discard vm.eval("(broken)", "caller.clj")
      check false
    except EvalError as error:
      check error.sourceName == "defs.clj"
      check error.position ==
        SourcePosition(line: 2, column: 3, offset: definition.find("missing"))
      check error.msg.startsWith("defs.clj:2:3:")
      check "missing" in error.msg

  test "reports core operation errors at the calling form":
    var vm: Interpreter
    try:
      discard vm.eval("[0\n  (quot 1 0)]", "call.clj")
      check false
    except EvalError as error:
      check error.sourceName == "call.clj"
      check error.position == SourcePosition(line: 2, column: 3, offset: 5)
      check "zero" in error.msg

  test "failed evaluations release partial collections and closure bindings":
    let before = liveAllocations()
    block:
      var vm: Interpreter
      discard vm.eval("(defn make [x] (fn [] x)) (def snapshot (make {:k [1 2]}))")
      for source in [
        "[:ok [(snapshot)] missing]", "{:a [1 2] :b missing}", "#{[1] [1]}",
        "'(first #{:k :k})", "(do (snapshot) missing)",
        "(let [held (fn [] :x)] [held missing])", "(def invalid [:ok missing])",
        "(conj {} [:a 1] 3)", "(assoc [1] 0 2 :k 1)",
      ]:
        checkpoint(source)
        let baseline = liveAllocations()
        expect EvalError:
          discard vm.eval(source)
        check liveAllocations() == baseline
      check $vm.eval("(snapshot)") == "{:k [1 2]}"
    check liveAllocations() == before
