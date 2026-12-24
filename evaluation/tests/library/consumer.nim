## Uses the generated kitchen binding the way a program would: owners, errors,
## lists, SIMD memory and eight threads at once, with no lock anywhere.
import std/math
import kitchen

static:
  doAssert not declared(k_oven_free), "raw names must stay private"

proc failing(body: proc()): string =
  try: body()
  except CatchableError as e: return e.msg

proc family() =
  var oven = newOven(2)
  var pan = newPan(oven, "omelette")
  doAssert name(pan) == "omelette"
  heat(oven, 180)
  doAssert temperature(oven) == 180
  # the oven goes first; the pan still needs it and keeps it alive
  block:
    var gone = move(oven)
    doAssert temperature(gone) == 180
  doAssert name(pan) == "omelette"
  doAssert k_alive() >= 2

proc work() {.thread.} =
  {.cast(gcsafe).}:
    for round in 0 ..< 300:
      family()
      var data = alignedBytes(64 * sizeof(cfloat))
      var values = cast[ptr UncheckedArray[cfloat]](unsafeAddr data.toOpenArray[0])
      for i in 0 ..< 64: values[i] = cfloat(i)
      scale(values.toOpenArray(0, 63), 2)
      doAssert sum(values.toOpenArray(0, 63)) == cfloat(64 * 63)

family()
doAssert k_alive() == 0
doAssert failing(proc() = discard newOven(0)) == "k_oven_new failed (0)"
doAssert failing(proc() = (var o = newOven(1); heat(o, 999))) == "k_oven_heat failed (-1)"
doAssert failing(proc() = (var o = newOven(1); discard newPan(o, "a name that is much longer than allowed"))) == "k_pan_create failed (7)"
doAssert failing(proc() = (var o = newOven(1); discard newPan(o, "a\0b"))).len > 0
doAssert failing(proc() = (var o = newOven(1); var p = move(o); heat(p, 1); heat(o, 1))) == "Oven is empty (it was moved away)"
doAssert k_alive() == 0
doAssert orders() == @[cint 0, 10, 20]
k_grow_orders(2)
doAssert orders().len == 5
var small = [1'f32, 2, 3]
var mixed = [0'f32, 0, 0]
mix(small, [10'f32, 20, 30], mixed)
doAssert mixed == [11'f32, 22, 33]
doAssert failing(proc() = (var m = [0'f32, 0]; mix([1'f32], [1'f32, 2], m))).len > 0
var odd = alignedBytes(64)
doAssert failing(proc() = scale(cast[ptr UncheckedArray[cfloat]](unsafeAddr odd.toOpenArray[4]).toOpenArray(0, 3), 2)).len > 0
doAssert k_divide(7, 2) == 3
doAssert failing(proc() = discard k_divide(high(int), 1)).len > 0
doAssert k_twice(21) == 42
doAssert K_VERSION == 0x00010203 and K_ALL == 0xFFFFFFFF'u32 and K_NAME == "kitchen \"sink\"" and K_RATIO == 1.5
doAssert K_MASK == 18 and K_FLAG_LAST == 4 and K_MODE_OFF == -1 and K_MODE_AUTO == 7

var workers: array[8, Thread[void]]
for w in workers.mitems: createThread(w, work)
joinThreads(workers)
doAssert k_alive() == 0, "something was not released"
echo "safe consumer ok"
