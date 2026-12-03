type
  Item = object
    name: string
    qty: int
  Inventory = object
    items: seq[Item]
    log: seq[string]

proc restock(inv: var Inventory, name: string, n = 1): bool =
  for i in 0 ..< inv.items.len:
    if inv.items[i].name == name:
      inv.items[i].qty += n
      inv.log.add "restock " & name
      return true
  inv.log.add "missing " & name
  false

proc firstPair(xs: seq[int], target: int): (int, int) =
  for i in 0 ..< xs.len:
    for j in i + 1 ..< xs.len:
      if xs[i] + xs[j] == target:
        return (i, j)
  (-1, -1)

proc classify(n: int): string =
  case n
  of 0: "zero"
  of 1..9: "digit"
  of 10, 20, 30: "round"
  else:
    if n < 0: "negative" else: "big"

proc collatz(n: int): int =
  var x = n
  while x != 1:
    if x mod 2 == 0:
      x = x div 2
    else:
      x = 3 * x + 1
    inc result

proc sumSkipping(xs: seq[int]): int =
  var total = 0
  for x in xs:
    try:
      if x < 0: raise newException(ValueError, "neg")
      if x == 0: continue
      if x > 100: break
      total += x
    except ValueError:
      total -= 1
  total

var inv = Inventory(items: @[Item(name: "apple", qty: 1), Item(name: "pear", qty: 0)])
let r1 = inv.restock("pear", n = 3)
let r2 = inv.restock("kiwi")
echo r1, " ", r2
echo inv.items[1].qty, " ", inv.log
echo firstPair(@[1, 4, 6, 9], 10), " ", firstPair(@[1], 3)
for n in [0, 5, 20, -3, 99]:
  echo classify(n)
echo collatz(27)
echo sumSkipping(@[1, 0, -5, 2, 200, 7])
var countdownOut: seq[int]
for i in countdown(10, 1, 3):
  countdownOut.add i
echo countdownOut
block:
  var shadow = 1
  if shadow > 0:
    var shadow = 5
    shadow += 1
    echo "inner ", shadow
  echo "outer ", shadow
var word = ""
for c in "héllo":
  if c == 'l': continue
  word.add c
echo word
proc apply(xs: var seq[int], f: proc (x: int): int) =
  for i in 0 ..< xs.len:
    xs[i] = f(xs[i])
var nums = @[1, 2, 3]
let k = 10
apply(nums, proc (x: int): int = x * k)
echo nums
