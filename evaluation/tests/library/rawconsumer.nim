## The raw binding: callbacks, `...`, bit fields, unions, SIMD registers by value.
import kitchen_raw
var seen: seq[int] = @[]
proc done(user: pointer; code: cint) {.cdecl, gcsafe, raises: [].} =
  cast[ptr seq[int]](user)[].add int(code)
k_run(done, addr seen, 3)
doAssert seen == @[0, 1, 2]
var text: array[64, char]
doAssert k_format(addr text[0], 64, "%s-%d-%.1f", cstring"egg", cint 12, cdouble 2.5) == 10
doAssert $cast[cstring](addr text) == "egg-12-2.5"
var b: k_bits
b.level = 99
doAssert k_bits_level(b) == 99
var wire: k_wire
wire.size = 0xAABBCCDD'u32
doAssert k_wire_size(addr wire) == 0xAABBCCDD'u32 and sizeof(wire) == 5
var shape: k_shape
shape.anon1.rect.w = 3
shape.anon1.rect.h = 4
var area: cfloat
doAssert k_shape_area(addr shape, addr area) == 0 and area == 12
var x, y: array[4, float32]
x = [1'f32, 2, 3, 4]
y = [10'f32, 20, 30, 40]
type V = typeof(k_add4(default(m128), default(m128)))
var vx, vy: V
copyMem(addr vx, addr x, 16)
copyMem(addr vy, addr y, 16)
var vz = k_add4(vx, vy)
copyMem(addr x, addr vz, 16)
doAssert x == [11'f32, 22, 33, 44]
echo "raw consumer ok"
