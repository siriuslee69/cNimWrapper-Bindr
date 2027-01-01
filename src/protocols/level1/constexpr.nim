## ---------------------------------------------------------------------------
## constexpr <- work out the value of a C constant expression
## ---------------------------------------------------------------------------
##
##   (1 << 4) | FLAG_A          sizeof(int) * 2         ~0U
##
## One climbing routine handles every operator by its rank (how tightly it
## binds). Anything it does not know gives cvNone: the constant is left out and
## listed as skipped. It is never guessed.

import std/[strutils, tables, math]
import ../types
import ../level0/lexer
import runePragmas

type
  Lookup* = proc(name: string): ConstValue
  Reader {.role: truthState.} = object
    T: seq[Token]
    p: int
    find: Lookup
    bad: bool
    depth: int

const
  ranks = {"||": 1, "&&": 2, "|": 3, "^": 4, "&": 5, "==": 6, "!=": 6, "<": 7, ">": 7,
    "<=": 7, ">=": 7, "<<": 8, ">>": 8, "+": 9, "-": 9, "*": 10, "/": 10, "%": 10}.toTable
  castWords = ["int", "unsigned", "signed", "long", "short", "char", "const", "float", "double",
    "uint8_t", "uint16_t", "uint32_t", "uint64_t", "int8_t", "int16_t", "int32_t", "int64_t",
    "size_t", "uintptr_t", "intptr_t"]
  maxDepth = 64

func intConst*(v: int64, bits: int = 32): ConstValue = ConstValue(kind: cvInt, i: v, bits: bits)

func hexFloat(t: string): ConstValue {.role: parser.} =
  ## 0x1.8p3 = (1 + 8/16) * 2^3 = 12
  let at = t.find('p')
  let dot = t.find('.')
  let digits = t[2 ..< at].replace(".", "")
  let behind = (if dot < 0: 0 else: at - dot - 1)
  try: result = ConstValue(kind: cvFloat, bits: 64,
    f: float(fromHex[BiggestUInt](digits)) * pow(2.0, float(parseInt(t[at + 1 .. ^1].strip(chars = {'f', 'l', '+'})) - 4 * behind)))
  except ValueError: discard

proc number*(s: string): ConstValue {.role: parser.} =
  ## 12  0x1F  010  0b11  1.5f  4U  5ULL
  var
    t: string = s.toLowerAscii.replace("'", "")
    unsigned: bool = false
    long: bool = false
    v: BiggestUInt = 0
  if t.startsWith("0x") and 'p' in t: return t.hexFloat
  if not t.startsWith("0x") and ('.' in t or 'e' in t):
    t = t.strip(leading = false, chars = {'f', 'l'})
    if t.endsWith("."): t.add '0'
    if t.startsWith("."): t = "0" & t
    try: return ConstValue(kind: cvFloat, f: parseFloat(t), bits: 64)
    except ValueError: return
  while t.len > 1 and t[^1] in {'u', 'l'}:
    if t[^1] == 'u': unsigned = true else: long = true
    t.setLen t.len - 1
  try:
    if t.startsWith("0x"): v = fromHex[BiggestUInt](t)
    elif t.startsWith("0b"): v = fromBin[BiggestUInt](t)
    elif t.len > 1 and t[0] == '0': v = fromOct[BiggestUInt](t)
    else: v = parseBiggestUInt(t)
  except ValueError: return
  if v > uint64(high(uint32)): long = true
  if not unsigned and v > uint64(high(int32)) and v <= uint64(high(uint32)) and t.startsWith("0x"): unsigned = true
  if v > uint64(high(int64)): unsigned = true
  result = ConstValue(kind: (if unsigned: cvUint else: cvInt), i: cast[int64](v), bits: (if long: 64 else: 32))

proc textOf*(s: string): string {.role: parser.} =
  ## The inside of a string literal with C's escapes carried out.
  var
    i: int = 1
    n: int = 0
    L: int = s.len - 1
    k: int = 0
  while i < L:
    if s[i] != '\\' or i + 1 >= L:
      result.add s[i]
      inc i
      continue
    inc i
    k = "ntrabfve0".find(s[i])
    if s[i] == 'x':
      n = 0
      inc i
      while i < L and s[i] in HexDigits:
        n = (n * 16 + parseHexInt($s[i])) and 255
        inc i
      result.add char(n)
    elif s[i] in {'0' .. '7'}:
      n = 0
      k = 0
      while i < L and k < 3 and s[i] in {'0' .. '7'}:
        n = (n * 8 + ord(s[i]) - ord('0')) and 255
        inc i
        inc k
      result.add char(n)
    else:
      result.add (if k >= 0: "\n\t\r\a\b\f\v\e"[k] else: s[i])
      inc i

proc trim*(v: ConstValue): ConstValue {.role: math.} =
  ## 32 bit arithmetic wraps at 32 bits.
  result = v
  if v.bits == 32 and v.kind == cvUint: result.i = int64(cast[uint32](v.i))
  if v.bits == 32 and v.kind == cvInt: result.i = int64(cast[int32](v.i))

proc combine*(op: string, a, b: ConstValue): ConstValue {.role: math.} =
  var
    x: uint64 = cast[uint64](a.i)
    y: uint64 = cast[uint64](b.i)
    unsigned: bool = a.kind == cvUint or b.kind == cvUint
    v: int64 = 0
  if a.kind == cvFloat or b.kind == cvFloat:
    result = ConstValue(kind: cvFloat, bits: 64)
    let fa = (if a.kind == cvFloat: a.f else: float64(a.i))
    let fb = (if b.kind == cvFloat: b.f else: float64(b.i))
    case op
    of "+": result.f = fa + fb
    of "-": result.f = fa - fb
    of "*": result.f = fa * fb
    of "/": result.f = fa / fb
    else: result.kind = cvNone
    return
  case op
  of "+": v = cast[int64](x + y)
  of "-": v = cast[int64](x - y)
  of "*": v = cast[int64](x * y)
  of "/", "%":
    if y == 0 or (b.i == -1 and a.i == low(int64)): return
    if unsigned: v = cast[int64](if op == "/": x div y else: x mod y)
    else: v = (if op == "/": a.i div b.i else: a.i mod b.i)
  of "<<":
    if y > 63: return
    v = cast[int64](x shl y)
  of ">>":
    if y > 63: return
    v = (if unsigned: cast[int64](x shr y) else: ashr(a.i, int(y)))
  of "|": v = cast[int64](x or y)
  of "&": v = cast[int64](x and y)
  of "^": v = cast[int64](x xor y)
  of "==": v = int64(a.i == b.i)
  of "!=": v = int64(a.i != b.i)
  of "<": v = int64(if unsigned: x < y else: a.i < b.i)
  of ">": v = int64(if unsigned: x > y else: a.i > b.i)
  of "<=": v = int64(if unsigned: x <= y else: a.i <= b.i)
  of ">=": v = int64(if unsigned: x >= y else: a.i >= b.i)
  of "&&": v = int64(a.i != 0 and b.i != 0)
  of "||": v = int64(a.i != 0 or b.i != 0)
  else: return
  result = trim(ConstValue(kind: (if unsigned: cvUint else: cvInt), i: v, bits: max(a.bits, b.bits)))

proc peek(S: Reader): Token = S.T[min(S.p, S.T.high)]
proc expr(S: var Reader, least: int): ConstValue

proc castAhead(S: Reader): tuple[ok: bool, typ: string, next: int] {.role: parser.} =
  ## `(uint32_t)` in front of a value. An unknown word in brackets counts as a
  ## cast only when a value follows it: `(GLuint)5` yes, `(FLAG)` no.
  var
    q: int = S.p + 1
    known: bool = true
  while q < S.T.len and S.T[q].kind == tkIdent:
    known = known and (S.T[q].text in castWords or S.T[q].text.endsWith("_t"))
    result.typ.add S.T[q].text & " "
    inc q
  if q == S.p + 1 or q + 1 >= S.T.len or S.T[q].text != ")": return
  result.next = q + 1
  result.ok = known or (q == S.p + 2 and S.find(S.T[S.p + 1].text).kind == cvNone and
    (S.T[q + 1].kind in {tkNumber, tkIdent} or S.T[q + 1].text in ["(", "-", "~"]))

proc castTo(v: ConstValue, typ: string): ConstValue {.role: math.} =
  ## The value after the cast; an unknown type may not change a negative value.
  result = v
  if v.kind notin {cvInt, cvUint}: return
  if "uint8" in typ or "uint16" in typ or "char" in typ or "short" in typ: return
  if "64" in typ or "size_t" in typ or "ptr_t" in typ or "long" in typ:
    result.bits = 64
    if "u" in typ and "int64_t" != typ.strip: result.kind = cvUint
  elif "uint32" in typ or "unsigned" in typ:
    result.bits = 32
    result.kind = cvUint
    result.i = int64(cast[uint32](v.i))
  elif "int" notin typ and "_t" notin typ and v.i < 0:
    result = ConstValue()

proc negate*(v: ConstValue): ConstValue {.role: math.} =
  result = v
  if v.kind == cvFloat: result.f = -v.f
  elif v.kind in {cvInt, cvUint}: result.i = cast[int64](0'u64 - cast[uint64](v.i))
  result = trim(result)

proc unary(S: var Reader): ConstValue {.role: parser.} =
  var
    t: Token = S.peek
    c: tuple[ok: bool, typ: string, next: int] = (false, "", 0)
  inc S.depth
  defer: dec S.depth
  if S.depth > maxDepth or t.kind == tkEnd:
    S.bad = true
    return
  case t.kind
  of tkNumber:
    inc S.p
    return number(t.text)
  of tkString:
    result = ConstValue(kind: cvText)
    while S.peek.kind == tkString:
      result.s.add textOf(S.peek.text)
      inc S.p
    return
  of tkChar:
    inc S.p
    let s = textOf("\"" & t.text[1 ..< t.text.high] & "\"")
    if s.len == 1: return intConst(int64(cast[int8](s[0])))
    S.bad = true
    return
  of tkIdent:
    inc S.p
    return S.find(t.text)
  else: discard
  if t.text == "(":
    c = castAhead(S)
    if c.ok:
      S.p = c.next
      return castTo(unary(S), c.typ)
  inc S.p
  case t.text
  of "(":
    result = S.expr(1)
    if S.peek.text != ")": S.bad = true
    inc S.p
  of "-": result = negate(unary(S))
  of "+": result = unary(S)
  of "~":
    result = unary(S)
    result.i = not result.i
    result = trim(result)
  of "!":
    result = unary(S)
    result = intConst(int64(result.i == 0))
  else: S.bad = true

proc expr(S: var Reader, least: int): ConstValue =
  var
    op: string = ""
    r: int = 0
    b: ConstValue = ConstValue()
  result = unary(S)
  while not S.bad and result.kind != cvNone:
    op = S.peek.text
    r = ranks.getOrDefault(op, 0)
    if op == "?" and least <= 1:
      inc S.p
      let yes = S.expr(1)
      if S.peek.text != ":": S.bad = true
      inc S.p
      let no = S.expr(1)
      result = (if result.i != 0: yes else: no)
      continue
    if r == 0 or r < least or S.peek.kind != tkPunct: return
    inc S.p
    b = S.expr(r + 1)
    if b.kind in {cvNone, cvText} or result.kind == cvText: return ConstValue()
    result = combine(op, result, b)

proc evaluate*(T: seq[Token], find: Lookup): ConstValue {.role: parser.} =
  ## The value of a whole expression, or cvNone.
  var
    S: Reader = Reader(T: T & @[Token(kind: tkEnd)], find: find)
  if T.len == 0: return
  result = S.expr(1)
  if S.bad or S.peek.kind != tkEnd: result = ConstValue()

proc evaluateMacros*(M: OrderedTable[string, Macro], known: OrderedTable[string, ConstValue]):
    OrderedTable[string, ConstValue] {.role: parser.} =
  ## Every wanted object-like macro that has a value.
  var
    busy: seq[string] = @[]
    memo: Table[string, ConstValue] = initTable[string, ConstValue]()
  proc find(name: string): ConstValue =
    if name in known: return known[name]
    if name in memo: return memo[name]
    if name notin M or name in busy or busy.len > maxDepth: return
    busy.add name
    result = evaluate(tokenize(M[name].body), find)
    busy.setLen busy.len - 1
    memo[name] = result
  for name, m in M:
    if not m.wanted: continue
    let v = find(name)
    if v.kind != cvNone: result[name] = v
