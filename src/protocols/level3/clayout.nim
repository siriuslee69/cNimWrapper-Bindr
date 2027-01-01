## ---------------------------------------------------------------------------
## clayout <- how large a C type is, and where each field of a struct stands
## ---------------------------------------------------------------------------
##
##   struct s { char a; int b; unsigned c : 3, d : 30; };
##
##   byte   0    1 2 3   4 5 6 7   8 9 10 11   12 13 14 15
##          a    (gap)   b         c (3 bits)  d (30 bits: no room left beside c)
##
## The rules are those of Linux on x86 (gcc and clang agree on them): with 64 bits, or with 32
## (`wordBytes = 4`), where `long` and addresses take 4 bytes and nothing small needs a step above 4.
## A field starts at a multiple of its own alignment; a bit field may not cross
## the border of a whole number of its own type; `packed` drops both rules.

import std/[tables, strutils]
import ../types
import ../level2/cparse
import runePragmas

const
  sizes = {"bool": 1, "cchar": 1, "int8": 1, "uint8": 1, "int16": 2, "uint16": 2, "cshort": 2, "cushort": 2,
    "int32": 4, "uint32": 4, "cint": 4, "cuint": 4, "cfloat": 4, "bindrWchar": 4,
    "clonglong": 8, "culonglong": 8, "int64": 8, "uint64": 8,
    "cdouble": 8, "int128": 16, "uint128": 16}.toTable
  words = ["clong", "culong", "int", "uint", "csize_t"]

proc plain*(S: Parser, t: CType): CType {.role: parser.} =
  ## The type behind any chain of typedefs.
  result = t
  while result != nil and result.kind == ckNamed:
    if result.name notin S.typedefs: refuse("unknown type " & result.name)
    result = S.typedefs[result.name]
  if result == nil: refuse("no type")

proc record*(S: Parser, name: string): Decl {.role: parser.} =
  let i = S.index.getOrDefault($dkRecord & name, -1)
  if i < 0 or not S.U.decls[i].complete: refuse("struct " & name & " is not known here")
  result = S.U.decls[i]

proc isKnown*(S: Parser, name: string): bool {.role: parser.} =
  let i = S.index.getOrDefault($dkRecord & name, -1)
  result = i >= 0 and S.U.decls[i].complete

proc bytesOf*(S: Parser, t: CType): int
proc places*(S: Parser, D: Decl): Layout

proc layoutOf(S: Parser, name: string): tuple[size, align: int] {.role: parser.} =
  ## Structs stand inside of structs inside of structs: each is worked out once and then looked up.
  if S.layouts != nil and name in S.layouts[]:
    S.layouts[].withValue(name, L): return (L.size, L.align)
  let L = S.places(S.record(name))
  result = (L.size, L.align)

proc stepOf*(S: Parser, t: CType): int {.role: math.} =
  ## Its address is a multiple of this. A typedef on the way may have named another number.
  var
    n: CType = t
  while n != nil and n.kind == ckNamed:
    if n.name in S.steps: return S.steps[n.name]
    n = S.typedefs.getOrDefault(n.name)
  let p = S.plain(t)
  case p.kind
  of ckArray: result = S.stepOf(p.inner)
  of ckVaList: result = wordBytes
  of ckVector: result = (if p.name.len > 0: parseInt(p.name) else: p.count)        ## a vector stands on its own size
  of ckRecord: result = S.layoutOf(p.name).align
  of ckVoid, ckFunction: result = 1
  else: result = (if wordBytes == 4: min(4, S.bytesOf(p)) else: S.bytesOf(p))

func up(n, step: int): int {.role: math.} = (n + step - 1) div step * step

proc fieldStep*(S: Parser, D: Decl, f: CField): int {.role: math.} =
  ## The step of one field: `packed` takes away what its type asks for, `aligned` adds to it.
  result = max(f.align, (if D.packed or f.packed: 1 else: S.stepOf(f.typ)))
  if D.pack > 0: result = min(result, D.pack)

proc places*(S: Parser, D: Decl): Layout {.role: math.} =
  if S.layouts != nil and D.complete and D.name in S.layouts[]: return S.layouts[][D.name]
  var
    at: int = 0          ## in bits
    wide, a, most: int = 0
  result.align = 1
  for f in D.fields:
    a = S.fieldStep(D, f)
    if D.isUnion: at = 0
    if f.bits < 0:
      at = up(at, S.bytesOf(f.typ) * 8)
      most = max(most, at)          ## at the end of a tight struct it is what makes it larger
      result.P.add Place(byte: at div 8)
      continue
    if f.bits > 0:
      wide = S.bytesOf(f.typ) * 8
      ## a number of 64 bits may begin at every fourth byte where an address takes 32
      a = min(wide, S.stepOf(f.typ) * 8)
      if not (D.packed or f.packed or D.pack > 0) and (at mod a + f.bits + a - 1) div a > wide div a: at = up(at, a)
      a = S.fieldStep(D, f)
      result.P.add Place(byte: at div 8, bit: at mod 8)
      at += f.bits
    else:
      at = up(at, a * 8)
      result.P.add Place(byte: at div 8)
      at += max(0, S.bytesOf(f.typ)) * 8
    result.align = max(result.align, a)
    most = max(most, at)
  result.align = max(result.align, D.align)
  result.size = up(up(most, 8) div 8, result.align)
  if S.layouts != nil and D.complete and D.name.len > 0: S.layouts[][D.name] = result

func fits(D: Decl, bits: int): bool {.role: math.} =
  ## Every value of an enum in that many bits, with a sign as soon as one value is below zero.
  var
    below: bool = false
    n: int = bits
  for v in D.values: below = below or (v.value.kind == cvInt and v.value.i < 0)
  if below: dec n
  result = true
  for v in D.values:
    if v.value.kind == cvUint and v.value.i < 0: return false      ## the highest bit of 64 is in use
    if v.value.i > (1'i64 shl n) - 1 or v.value.i < -(1'i64 shl n): return false

proc enumBytes*(S: Parser, name: string): int {.role: math.} =
  ## 4, as an int. `__packed` shrinks it to 1 or 2, a value past 32 bits makes it 8 (gcc).
  let i = S.index.getOrDefault($dkEnum & name, -1)
  result = 4
  if i < 0: return
  let D = S.U.decls[i]
  if D.bytes > 0: return D.bytes
  if D.packed and D.fits(8): return 1
  if D.packed and D.fits(16): return 2
  if not D.fits(32): result = 8

proc bytesOf*(S: Parser, t: CType): int =
  ## Bytes. An open array counts 0, void and functions 1, as gcc does.
  let p = S.plain(t)
  case p.kind
  of ckVoid, ckFunction: result = 1
  of ckBase:
    if p.name in words: return wordBytes
    if p.name notin sizes: refuse("size of " & p.name)
    result = sizes[p.name]
  of ckEnum: result = S.enumBytes(p.name)
  of ckPointer: result = wordBytes
  of ckVaList: result = (if wordBytes == 4: 4 else: 24)
  of ckVector: result = p.count
  of ckArray: result = (if p.count < 0: 0 else: p.count * S.bytesOf(p.inner))
  of ckRecord: result = S.layoutOf(p.name).size
  of ckNamed: discard

proc fieldPath*(S: Parser, D: Decl, name: string): seq[CField] {.role: parser.} =
  ## The way to a field. C lets a program leave out the unnamed structs on it:
  ## `x.a` may mean `x.anon0.a`, and Nim has to write that out.
  for f in D.fields:
    if f.name == name: return @[f]
  for f in D.fields:
    if f.name.len < 4 or f.name[0 .. 3] != "anon": continue
    let t = S.plain(f.typ)
    if t.kind != ckRecord or not S.isKnown(t.name): continue
    let rest = S.fieldPath(S.record(t.name), name)
    if rest.len > 0: return @[f] & rest

proc startOf*(S: Parser, D: Decl, name: string): int {.role: math.} =
  let P = S.places(D).P
  for i, f in D.fields:
    if f.name == name: return P[i].byte
  refuse("no field " & name & " in " & D.name)
