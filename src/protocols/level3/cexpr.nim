## ---------------------------------------------------------------------------
## cexpr <- what C does to a number when it is used
## ---------------------------------------------------------------------------
##
## Def. 1 (promotion)  a number smaller than `int` becomes an `int` first.
## Def. 2 (meeting)    two different types in one operation become one: the
##                     wider one, and the unsigned one when they are equally wide.
##
##   uint8 + uint8    ->  cint                 -1 < 1u  is false in C: -1 becomes
##   cint  + culong   ->  culong                        4294967295 first
##
## Every such change is written into the tree as a hidden eCast. Constants are
## worked out right away.

import std/[strutils, tables, options, math]
import ../types, ../types_tree
import ../level1/constexpr
import ../level2/cparse
import ./clayout
import runePragmas

export options

const
  signedNames = ["int8", "int16", "cshort", "int32", "cint", "clong", "clonglong", "int64", "int", "bindrWchar", "int128"]
  floats = ["cfloat", "cdouble"]
  same = {"int32": "cint", "uint32": "cuint", "int64": "clonglong", "uint64": "culonglong", "csize_t": "culong",
    "uint": "culong", "int": "clong", "int16": "cshort", "uint16": "cushort"}.toTable

let
  tInt* = base("cint")
  tUint* = base("cuint")
  tLong* = base("clong")
  tUlong* = base("culong")
  tBool* = base("bool")
  tChar* = base("cchar")
  tVoid* = CType(kind: ckVoid)
  tVoidPtr* = pointerTo(CType(kind: ckVoid))

func word*(t: CType): string {.role: parser.} = same.getOrDefault(t.name, t.name)

proc isPtr*(S: Parser, t: CType): bool = S.plain(t).kind == ckPointer
proc isFloat*(S: Parser, t: CType): bool =
  let p = S.plain(t)
  result = p.kind == ckBase and p.name in floats
proc isWhole*(S: Parser, t: CType): bool =
  let p = S.plain(t)
  result = p.kind == ckEnum or (p.kind == ckBase and p.name notin floats)

proc isVector*(S: Parser, t: CType): bool = S.plain(t).kind == ckVector

proc enumSigned(S: Parser, name: string): bool {.role: parser.} =
  let i = S.index.getOrDefault($dkEnum & name, -1)
  if i < 0: return false
  for v in S.U.decls[i].values:
    if v.value.kind == cvInt and v.value.i < 0: return true

proc isSigned*(S: Parser, t: CType): bool {.role: parser.} =
  ## A plain char is kept as an unsigned one; `cast2` minds its sign where `charSigned` asks for it.
  let p = S.plain(t)
  if p.kind == ckEnum: return S.enumSigned(p.name)
  result = p.kind == ckBase and p.name in signedNames

proc sameType*(S: Parser, a, b: CType, strict = false, deep = 0): bool {.role: parser.} =
  ## strict: `const` and `volatile` behind a pointer count, as in _Generic.
  let x = S.plain(a)
  let y = S.plain(b)
  if x == y: return true
  if x.kind != y.kind or deep > 40: return false
  if strict and deep > 0 and (a.isConst or x.isConst) != (b.isConst or y.isConst): return false
  if strict and deep > 0 and (a.isVolatile or x.isVolatile) != (b.isVolatile or y.isVolatile): return false
  case x.kind
  of ckVoid, ckVaList: result = true
  of ckBase: result = x.word == y.word
  of ckRecord, ckEnum: result = x.name == y.name
  of ckPointer: result = S.sameType(x.inner, y.inner, strict, deep + 1)
  of ckArray, ckVector: result = x.name == y.name and (x.count == y.count or x.count < 0 or y.count < 0) and
    S.sameType(x.inner, y.inner, strict, deep + 1)
  of ckFunction:
    if x.windows != y.windows or not S.sameType(x.inner, y.inner, strict, deep + 1): return false
    if x.unknown or y.unknown: return true
    if x.params.len != y.params.len or x.variadic != y.variadic: return false
    for i in 0 ..< x.params.len:
      if not S.sameType(x.params[i].typ, y.params[i].typ, strict, deep + 1): return false
    result = true
  of ckNamed: discard

func copied*(t: CType): CType {.role: helper.} =
  new result
  result[] = t[]

proc bare*(t: CType): CType {.role: helper.} =
  ## Without the outermost const and volatile.
  if not (t.isConst or t.isVolatile): return t
  result = copied(t)
  result.isConst = false
  result.isVolatile = false

proc within*(t, around: CType): CType {.role: helper.} =
  ## What stands inside something const or volatile is const or volatile too.
  result = t
  if not (around.isConst and not t.isConst) and not (around.isVolatile and not t.isVolatile): return
  result = copied(t)
  result.isConst = t.isConst or around.isConst
  result.isVolatile = t.isVolatile or around.isVolatile

# --- constants -------------------------------------------------------------

proc fits*(S: Parser, v: int64, t: CType): int64 {.role: math.} =
  ## The bits of v that a number of type t keeps.
  let n = S.bytesOf(t) * 8
  if S.plain(t).name == "bool": return int64(v != 0)
  if n >= 64: return v
  let cut = cast[uint64](v) and ((1'u64 shl n) - 1)
  result = cast[int64](cut)
  if S.isSigned(t) and (cut shr (n - 1)) == 1: result = cast[int64](cut or not ((1'u64 shl n) - 1))

proc whole*(v: int64, t: CType, line = 0): CExpr {.role: helper.} =
  CExpr(kind: eInt, typ: t, value: ConstValue(kind: cvInt, i: v, bits: 64), line: line)

proc asConst(S: Parser, e: CExpr): ConstValue {.role: helper.} =
  ## The form `combine` works with: 32 or 64 bits, signed or not.
  ConstValue(kind: (if S.isSigned(e.typ): cvInt else: cvUint), i: e.value.i, bits: (if S.bytesOf(e.typ) > 4: 64 else: 32))

proc knownFloat(S: Parser, e: CExpr): Option[float] {.role: math.} =
  ## A number with a point that is written down, perhaps cut to a `float` on the way.
  if e.kind == eFloat: return some(if S.plain(e.typ).name == "cfloat": float(float32(e.value.f)) else: e.value.f)
  if e.kind != eCast or not S.isFloat(e.typ): return
  result = S.knownFloat(e.kids[0])
  if result.isSome and S.plain(e.typ).name == "cfloat": result = some(float(float32(result.get)))

proc wholeOf(S: Parser, f: float, t: CType): int64 {.role: math.} =
  ## (int)2.9 is 2. C leaves open what (int)1e20 is. gcc leaves it to the processor, and x86 answers with the lowest
  ## number of the register it converts in: 32 bits for an int and less, 64 for everything larger.
  const
    lowest = low(int64)
    edge = 9223372036854775808.0      ## 2 to the power of 63
  let size = S.bytesOf(t)
  if S.plain(t).name == "bool": return int64(f != 0.0)
  if size < 4 or (size == 4 and S.isSigned(t)):
    if trunc(f) < -2147483648.0 or trunc(f) > 2147483647.0 or f.isNaN: return S.fits(-2147483648, t)
  elif size == 8 and not S.isSigned(t) and f >= edge:
    return (if f - edge >= edge: 0'i64 else: int64(f - edge) xor lowest)
  if f.isNaN or f < -edge or f >= edge: return S.fits(lowest, t)
  result = S.fits(int64(f), t)

proc known*(S: Parser, e: CExpr): Option[int64] {.role: math.} =
  ## The value of a constant expression.
  var
    a, b: Option[int64]
  case e.kind
  of eInt: return some(e.value.i)
  of eCast:
    if not S.isWhole(e.typ) and not S.isPtr(e.typ): return
    if S.isFloat(e.kids[0].typ):
      let f = S.knownFloat(e.kids[0])
      if f.isSome: return some(S.wholeOf(f.get, e.typ))
      return
    a = S.known(e.kids[0])
    if a.isSome: return some(if S.isPtr(e.typ): a.get else: S.fits(a.get, e.typ))
  of eUnary:
    a = S.known(e.kids[0])
    if a.isNone or not S.isWhole(e.typ): return
    case e.op
    of "-": return some(S.fits(cast[int64](0'u64 - cast[uint64](a.get)), e.typ))
    of "~": return some(S.fits(not a.get, e.typ))
    of "!": return some(int64(a.get == 0))
    else: return a
  of eLogic:
    a = S.known(e.kids[0])
    if a.isNone: return
    if e.op == "&&" and a.get == 0: return some(0'i64)
    if e.op == "||" and a.get != 0: return some(1'i64)
    b = S.known(e.kids[1])
    if b.isSome: return some(int64(b.get != 0))
  of eBinary:
    if S.isFloat(e.kids[0].typ): return
    a = S.known(e.kids[0])
    if a.isNone: return
    b = S.known(e.kids[1])
    if b.isNone or S.isPtr(e.kids[0].typ) and e.op in ["+", "-"]: return
    let L = whole(a.get, (if S.isPtr(e.kids[0].typ): tUlong else: e.kids[0].typ))
    let R = whole(b.get, (if S.isPtr(e.kids[1].typ): tUlong else: e.kids[1].typ))
    var y = S.asConst(R)
    if e.op in ["<<", ">>"]: y = ConstValue(kind: (if S.isSigned(e.typ): cvInt else: cvUint), i: b.get, bits: 32)
    let v = combine(e.op, S.asConst(L), y)
    if v.kind in {cvInt, cvUint}: return some(S.fits(v.i, e.typ))
  of eCond:
    a = S.known(e.kids[0])
    if a.isSome: return S.known(e.kids[if a.get != 0: 1 else: 2])
  of eAddr:
    ## &((struct s *)0)->field, the old way to ask for an offset
    var
      k: CExpr = e.kids[0]
      n: int64 = 0
    while k.kind == eField:
      let t = S.plain(k.kids[0].typ)
      n += S.startOf(S.record(t.name), k.name)
      k = k.kids[0]
    if k.kind == eDeref:
      a = S.known(k.kids[0])
      if a.isSome: return some(a.get + n)
  else: discard

proc settle*(S: Parser, e: CExpr): CExpr {.role: math.} =
  ## The constant, when it is one.
  result = e
  if e.kind in {eInt, eFloat, eText} or not S.isWhole(e.typ) or S.bytesOf(e.typ) > 8: return
  let v = S.known(e)
  if v.isSome: result = whole(v.get, bare(e.typ), e.line)

# --- conversions -----------------------------------------------------------

proc node*(k: ExprKind, t: CType, kids: varargs[CExpr]): CExpr {.role: helper.} =
  result = CExpr(kind: k, typ: t, kids: @kids)
  if kids.len > 0: result.line = kids[0].line

proc decay*(S: Parser, e: CExpr): CExpr {.role: math.} =
  ## An array used as a value is the address of its first element.
  let t = S.plain(e.typ)
  case t.kind
  of ckArray:
    result = node(eDecay, pointerTo(within(t.inner, e.typ)), e)
  of ckFunction: result = node(eDecay, pointerTo(e.typ), e)
  else: result = e

proc cast2*(S: Parser, e: CExpr, t: CType, hidden = true): CExpr {.role: math.} =
  ## e as a t. Nothing is added when the types are the same already.
  var
    x: CExpr = S.decay(e)
    goal: CType = S.plain(t)
  if goal.kind in {ckArray, ckFunction} and S.sameType(e.typ, t): return e
  if goal.kind == ckRecord:
    if S.sameType(x.typ, t): return x
    if goal.isUnion: return node(eCast, bare(t), x)
    refuse("a cast to struct " & goal.name)
  if (goal.kind == ckVector or S.isVector(x.typ)) and goal.kind != ckVoid:
    ## the bits stay, only their meaning changes
    if S.sameType(x.typ, t): return x
    if S.bytesOf(goal) != S.bytesOf(x.typ): refuse("a cast between a vector and something of another size")
    return node(eCast, bare(t), x)
  if S.sameType(x.typ, t) and (goal.kind != ckPointer or S.sameType(x.typ, t, strict = true)):
    if x.kind == eInt and x.name.len == 0: x.typ = bare(t)
    return x
  ## 'char' -1 is kept as 255: on the way to a wider number it gets its sign back
  if charSigned and S.plain(x.typ).word == "cchar" and goal.kind == ckBase and goal.word notin ["cchar", "int8", "uint8", "bool"]:
    x = S.settle(node(eCast, base("int8"), x))
    x.hidden = true
  result = node(eCast, bare(t), x)
  result.hidden = hidden
  if goal.kind != ckVoid: result = S.settle(result)

func bitsOf(D: Decl, name: string): int =
  for f in D.fields:
    if f.name == name: return f.bits

proc promote*(S: Parser, e: CExpr): CExpr {.role: math.} =
  ## Def. 1. A bit field that fits into an int becomes one, whatever its type says.
  var
    n: int = 0
  result = S.decay(e)
  if not S.isWhole(result.typ): return
  if result.kind == eField: n = bitsOf(S.record(S.plain(result.kids[0].typ).name), result.name)
  let size = S.bytesOf(result.typ)
  if size < 4 or (n > 0 and (n < 32 or (n == 32 and S.isSigned(result.typ)))): result = S.cast2(result, tInt)
  elif S.plain(result.typ).kind == ckEnum and size == 8: result = S.cast2(result, (if S.isSigned(result.typ): tLong else: tUlong))
  elif S.plain(result.typ).kind == ckEnum: result = S.cast2(result, (if S.isSigned(result.typ): tInt else: tUint))

func rank(t: string): int {.role: math.} =
  case t
  of "cint", "cuint": 1
  of "clong", "culong": 2
  of "clonglong", "culonglong": 3
  of "int128", "uint128": 4
  of "cfloat": 8
  of "cdouble": 9
  else: 0

proc meet*(S: Parser, a, b: CType): CType {.role: math.} =
  ## Def. 2, for two promoted types.
  let x = S.plain(a).word
  let y = S.plain(b).word
  if x == y: return bare(a)
  let r = max(rank(x), rank(y))
  if r >= 8: return base(if r == 9: "cdouble" else: "cfloat")
  let (hi, lo) = (if rank(x) >= rank(y): (a, b) else: (b, a))
  if rank(x) == rank(y): return bare(if S.isSigned(a): b else: a)
  if not S.isSigned(hi) or S.isSigned(lo) or S.bytesOf(hi) > S.bytesOf(lo): return bare(hi)
  ## clonglong and culong are equally wide: the unsigned form of the higher one
  result = base(if rank(S.plain(hi).word) == 3: "culonglong" else: "culong")

proc lanes*(S: Parser, t: CType): int {.role: math.} =
  ## How many numbers stand side by side in a vector.
  let p = S.plain(t)
  result = p.count div S.bytesOf(p.inner)

proc maskOf(S: Parser, t: CType): CType {.role: math.} =
  ## a < b of two vectors: a vector of whole numbers as wide, -1 for yes and 0 for no
  let p = S.plain(t)
  result = CType(kind: ckVector, count: p.count, inner: base(case S.bytesOf(p.inner)
    of 1: "int8"
    of 2: "cshort"
    of 4: "cint"
    else: "clonglong"))

proc side*(S: Parser, e: CExpr, v: CType): CExpr {.role: math.} =
  ## One side of an operation with vectors of type v: a vector as it is, a single number in the type of its neighbours
  result = (if S.isVector(e.typ): e else: S.cast2(e, S.plain(v).inner))

proc onVectors(S: Parser, op: string, a, b: CExpr): CExpr {.role: math.} =
  ## Every pair on its own: {1, 2} + {10, 20} = {11, 22}, and {1, 2} * 3 = {3, 6}
  if op in ["&&", "||"]: refuse(op & " of vectors")
  let v = (if S.isVector(a.typ): a.typ else: b.typ)
  result = node(eBinary, (if op in ["==", "!=", "<", ">", "<=", ">="]: S.maskOf(v) else: bare(v)), S.side(a, v), S.side(b, v))
  result.op = op

proc binary*(S: Parser, op: string, a0, b0: CExpr): CExpr {.role: math.} =
  var
    a: CExpr = S.promote(a0)
    b: CExpr = S.promote(b0)
    t: CType = nil
  let pa = S.isPtr(a.typ)
  let pb = S.isPtr(b.typ)
  if S.isVector(a.typ) or S.isVector(b.typ): return S.onVectors(op, a, b)
  if op in ["&&", "||"]:
    result = node(eLogic, tInt, a, b)
    result.op = op
    return S.settle(result)
  if op in ["<<", ">>"]: t = bare(a.typ)
  elif op in ["==", "!=", "<", ">", "<=", ">="]:
    if pa and pb:
      if not S.sameType(a.typ, b.typ): b = S.cast2(b, a.typ)
    elif pa: b = S.cast2(b, a.typ)
    elif pb: a = S.cast2(a, b.typ)
    else:
      t = S.meet(a.typ, b.typ)
      a = S.cast2(a, t)
      b = S.cast2(b, t)
    t = tInt
  elif pa and pb:
    if op != "-": refuse("pointer " & op & " pointer")
    t = tLong
    if not S.sameType(a.typ, b.typ): b = S.cast2(b, a.typ)
  elif pa or pb:
    if op notin ["+", "-"]: refuse("pointer " & op & " number")
    if pb: swap(a, b)
    t = bare(a.typ)
    b = S.cast2(b, tLong)
  else:
    if not (S.isWhole(a.typ) or S.isFloat(a.typ)) or not (S.isWhole(b.typ) or S.isFloat(b.typ)):
      refuse("numbers expected at " & op)
    t = S.meet(a.typ, b.typ)
    a = S.cast2(a, t)
    b = S.cast2(b, t)
  result = node(eBinary, t, a, b)
  result.op = op
  result = S.settle(result)
