import std/[strutils, unittest]
import thetos/clove/clove

when compileOption("threads") and
    (defined(gcArc) or defined(gcOrc) or defined(gcAtomicArc)):
  import std/[monotimes, os, times]
  import thetos/atom

  type
    RefEnvironment = tuple[count: ref int]
    ClosureEnvironment = tuple[read: proc(): int {.closure.}]

  proc readCount(env: RefEnvironment, args: openArray[Value]): Value {.nimcall.} =
    toClove(env.count[])

  proc emptyResult(
      env: ClosureEnvironment, args: openArray[Value]
  ): Value {.nimcall, gcsafe.} =
    Value()

  static:
    doAssert compiles(
      block:
        var vm: Interpreter
        vm.defineFunction("count", default(RefEnvironment), readCount)
    ) == defined(gcAtomicArc)
    doAssert compiles(
      block:
        var vm: Interpreter
        vm.defineThreadSafeFunction(
          "empty-result", default(ClosureEnvironment), emptyResult
        )
    ) == defined(gcAtomicArc)

  suite "Clove futures":
    test "workers capture lexical values and use a snapshot of global definitions":
      var vm: Interpreter
      let value = vm.eval(
        """
        (def current 10)
        (let [n 5 f (future (+ n current)) n 7]
          (def current 2)
          [(deref f) (deref f) n current])
        """
      )
      check $value == "[15 15 7 2]"
      check $vm.eval("(let [f (future (def current 99) current)] [(deref f) current])") ==
        "[99 2]"

    test "closures and their captured collections can pass through several futures":
      var vm: Interpreter
      let value = vm.eval(
        """
        (defn make [x] (fn [] (conj x 3)))
        (let [make-result (future (make [1 2]))
              result-fn (deref make-result)
              result (future (result-fn))]
          [(result-fn) (deref result)])
        """
      )
      check $value == "[[1 2 3] [1 2 3]]"

    test "two native workers run concurrently and can await nested futures":
      let arrivals = newAtomRef(0)
      var vm: Interpreter
      vm.defineThreadSafeFunction(
        "rendezvous",
        arrivals,
        proc(
            arrivals: AtomRef[int], args: openArray[Value]
        ): Value {.nimcall, gcsafe.} =
          arrivals.updateIt(it + 1)
          let deadline = getMonoTime() + initDuration(seconds = 5)
          while arrivals.load() < 2:
            if getMonoTime() >= deadline:
              raise newException(
                ValueError, "both future workers must reach the rendezvous"
              )
            sleep(1)
          toClove(getThreadId()),
      )
      let ids = vm
        .eval(
          """
        (defn work [] (let [id (rendezvous)] (deref (future id))))
        (let [a (future (work)) b (future (work)) wait deref]
          [(wait a) (wait b)])
        """
        )
        .fromClove(TrieVec[int])
      check ids[0] != ids[1]
      check ids[0] != getThreadId()
      check ids[1] != getThreadId()
      check arrivals.load() == 2

    test "a future can be dereferenced in later submissions and outlive its session":
      let permitted = newAtomRef(false)
      var future: Value
      block:
        var vm: Interpreter
        vm.defineThreadSafeFunction(
          "wait-for-submission",
          permitted,
          proc(
              permitted: AtomRef[bool], args: openArray[Value]
          ): Value {.nimcall, gcsafe.} =
            let deadline = getMonoTime() + initDuration(seconds = 5)
            while not permitted.load():
              if getMonoTime() >= deadline:
                raise
                  newException(ValueError, "future submission must return before deref")
              sleep(1)
            toClove(9),
        )
        future = vm.eval("(def answer (future (wait-for-submission)))")
        check future.kind == ValueKind.Future
        check $future == "#<future>"
        check vm.eval("(= answer answer)").boolean
      permitted.store(true)
      var receiver: Interpreter
      receiver.defineValue("answer", future)
      check receiver.eval("(clojure.core/deref answer)").integer == 9

    test "worker errors are cached with their original source location":
      var vm: Interpreter
      discard vm.eval("(def failed (future\n  missing))", "worker.clj")
      var prior: ref EvalError
      for i in 0 ..< 2:
        try:
          discard vm.eval("(deref failed)", "caller.clj")
          check false
        except EvalError as error:
          check error.sourceName == "worker.clj"
          check error.position == SourcePosition(line: 2, column: 3, offset: 22)
          check error.msg.contains("unbound symbol")
          check error != prior
          prior = error

    when compileOption("overflowChecks") and not compileOption("panics"):
      test "Nim overflow in a worker reports the Clove source location":
        var vm: Interpreter
        discard
          vm.eval("(def failed (future\n  (+ 9223372036854775807 1)))", "worker.clj")
        try:
          discard vm.eval("(deref failed)", "caller.clj")
          check false
        except EvalError as error:
          check error.sourceName == "worker.clj"
          check error.position.line == 2
          check error.position.column == 3
          check error.msg.contains("+ integer overflow")

    test "concurrent dereferences share one result and keep the future's identity":
      let permitted = newAtomRef(false)
      let calls = newAtomRef(0)
      type Publication = tuple[permitted: AtomRef[bool], calls: AtomRef[int]]
      var vm: Interpreter
      vm.defineThreadSafeFunction(
        "publish",
        Publication((permitted, calls)),
        proc(env: Publication, args: openArray[Value]): Value {.nimcall, gcsafe.} =
          let deadline = getMonoTime() + initDuration(seconds = 5)
          while not env.permitted.load():
            if getMonoTime() >= deadline:
              raise newException(ValueError, "future was not released")
            sleep(1)
          toClove(env.calls.updateIt(it + 1)),
      )
      let future = vm.eval("(def shared (future (publish)))")
      let identities = toTrieSet([future])
      discard vm.eval(
        "(def left (future (deref shared))) (def right (future (deref shared)))"
      )
      permitted.store(true)
      check $vm.eval("[(deref left) (deref right) (deref shared)]") == "[1 1 1]"
      check calls.load() == 1
      check vm.eval("shared") in identities
      let other = vm.eval("(future 1)")
      check vm.eval("(deref shared)").integer == 1
      check other notin identities

    test "workers reject ordinary Nim callbacks without invoking them":
      let calls = newAtomRef(0)
      var vm: Interpreter
      vm.defineFunction(
        "caller-only",
        calls,
        proc(calls: AtomRef[int], args: openArray[Value]): Value {.nimcall.} =
          toClove(calls.updateIt(it + 1)),
      )
      try:
        discard vm.eval("(deref (future (caller-only)))")
        check false
      except EvalError as error:
        check error.msg.contains("restricted to the calling thread")
      check calls.load() == 0
      check vm.eval("(caller-only)").integer == 1

    test "deref requires exactly one future":
      var vm: Interpreter
      for source in ["(deref)", "(deref nil)", "(deref (future 1) 2)"]:
        expect EvalError:
          discard vm.eval(source)
else:
  suite "Clove futures in an unsupported build":
    test "the VM reports the required build options":
      var vm: Interpreter
      try:
        discard vm.eval("(future 1)")
        check false
      except EvalError as error:
        check error.msg.contains(
          "--threads:on and one of --mm:arc, --mm:orc, or --mm:atomicArc"
        )
      check vm.eval("(+ 1 2)").integer == 3
