## ---------------------------------------------------------------------------
## cbody <- the inside of C functions and starting values, as a typed tree
## ---------------------------------------------------------------------------
##
##   file.c ─cc -E─▶ words ─cparse─▶ types, functions, variables
##                                     │  every `{` of a function is only marked
##                                     ▼
##              bodyOf("gcd") ─────▶ this file reads that one body when asked
##
## A kernel file brings some thousand small functions along with its headers and
## uses a few of them. So a body is read when somebody wants it, not before.
##
## What is not understood raises Refused with the reason; bodyOf hands it on in
## `refused`. Nothing is left out silently.

import std/[strutils, tables, options, sequtils, sets, unicode]
import ../types, ../types_tree
import ../level0/lexer
import ../level1/constexpr
import ../level2/cparse
import ../level3/[clayout, cexpr]
import ./x86_builtins
import runePragmas

type
  Mark = object
    at: int                  ## place of the `{` or of the starting value
    f: CField
    inlined: bool

  Ctx {.role: truthState.} = ref object of RootObj
    scopes: seq[Table[string, CSym]]
    near: seq[string]               ## labels said to belong to one block: __label__ here;
    places: seq[string]             ## labels whose address is taken; the first one has number 1
    waiting: seq[CStmt]             ## every `goto *p` of this function
    syms: OrderedTable[string, CSym]
    bodies, inits: Table[string, Mark]
    ids: int
    fn: string
    result: CType
    held: CExpr              ## an expression read too early (starting values without braces)

  Reading* {.role: truthState.} = object
    S*: Parser

  Goal = object
    ## Where a starting value goes: a field, or the places first..last.
    field: string
    first, last: int

const
  ranks = {"||": 1, "&&": 2, "|": 3, "^": 4, "&": 5, "==": 6, "!=": 6, "<": 7, ">": 7, "<=": 7, ">=": 7,
    "<<": 8, ">>": 8, "+": 9, "-": 9, "*": 10, "/": 10, "%": 10}.toTable
  typeofWords = ["typeof", "__typeof__", "__typeof", "typeof_unqual", "__typeof_unqual__", "__auto_type"]
  asmWords = ["asm", "__asm__", "__asm"]
  ## builtin -> type of its result; the arguments keep their promoted types
  plainBuiltins = {"ctz": "cint", "ctzl": "cint", "ctzll": "cint", "clz": "cint", "clzl": "cint", "clzll": "cint",
    "ffs": "cint", "ffsl": "cint", "ffsll": "cint", "popcount": "cint", "popcountl": "cint", "popcountll": "cint",
    "parityl": "cint", "parity": "cint", "parityll": "cint", "bswap16": "uint16", "bswap32": "uint32", "bswap64": "culonglong",
    "strlen": "culong", "strcmp": "cint", "strncmp": "cint", "memcmp": "cint", "abs": "cint", "labs": "clong"}.toTable
  argBits = {"ctz": "cuint", "clz": "cuint", "popcount": "cuint", "parity": "cuint", "ctzl": "culong", "clzl": "culong",
    "popcountl": "culong", "parityl": "culong", "parityll": "culonglong", "ctzll": "culonglong", "clzll": "culonglong", "popcountll": "culonglong",
    "ffs": "cint", "ffsl": "clong", "ffsll": "clonglong", "bswap16": "uint16", "bswap32": "uint32",
    "bswap64": "culonglong", "abs": "cint", "labs": "clong"}.toTable
  memoryBuiltins = ["memcpy", "memmove", "memset", "strcpy", "strncpy", "strchr", "strcat", "strncat", "memchr", "strrchr",
    "strstr"]

template C(S: Parser): Ctx = Ctx(S.ctx)

proc expr*(S: var Parser): CExpr
proc assignment*(S: var Parser): CExpr
proc unary(S: var Parser): CExpr
proc statement(S: var Parser): seq[CStmt]
proc starting(S: var Parser, t: CType): CExpr
proc finishInit(S: var Parser, y: CSym)

# --- names -------------------------------------------------------------------

proc newSym(S: var Parser, k: SymKind, name: string, t: CType): CSym {.role: helper.} =
  inc S.C.ids
  result = CSym(kind: k, name: name, typ: t, id: S.C.ids, line: S.tok.line, wanted: S.tok.wanted)

proc find(S: Parser, name: string): CSym {.role: parser.} =
  for i in countdown(S.C.scopes.high, 0):
    if name in S.C.scopes[i]: return S.C.scopes[i][name]
  result = S.C.syms.getOrDefault(name)

proc put(S: var Parser, y: CSym) {.role: truthBuilder.} =
  if S.C.scopes.len == 0: S.C.syms[y.name] = y
  else: S.C.scopes[^1][y.name] = y

proc isLocalName(S: Parser, name: string): bool {.role: parser.} =
  for t in S.C.scopes:
    if name in t: return true

proc startsType(S: Parser, at = 0): bool {.role: parser.} =
  ## Does a type begin here? `x * y;` is a product when x is a variable.
  let t = S.ahead(at)
  if t.kind != tkIdent: return false
  if t.text in ["struct", "union", "enum", "typedef", "__builtin_va_list"]: return true
  if t.text in ["bool", "va_list"] and S.isLocalName(t.text): return false      ## words of headers, not of C
  if t.text == "va_list": return true
  if t.text in baseWords or t.text in typeofWords: return true
  if t.text in qualifiers: return true
  if t.text in ["__attribute__", "__attribute"]: return S.ahead(at + 1).text == "("
  result = t.text in S.typedefs and not S.isLocalName(t.text)

proc typeName(S: var Parser): CType {.role: parser.} =
  let sp = S.declSpecs("t_")
  result = S.declarator(sp.typ).typ

# --- expressions ---------------------------------------------------------------

proc text(s: string): CExpr {.role: helper.} =
  CExpr(kind: eText, value: ConstValue(kind: cvText, s: s), typ: CType(kind: ckArray, inner: tChar, count: s.len + 1))

proc numberOf(S: Parser, s: string): CExpr {.role: parser.} =
  ## 12  0x1F  1.5  4UL: C picks the first type the value fits into.
  let low = s.toLowerAscii
  let v = number(s)
  if v.kind == cvFloat:
    return CExpr(kind: eFloat, value: v, typ: base(if low.endsWith("f") and not low.startsWith("0x"): "cfloat" else: "cdouble"))
  if v.kind notin {cvInt, cvUint}: refuse("number " & s)
  var
    tail: string = ""
    i: int = low.high
  while i > 0 and low[i] in {'u', 'l'}:
    tail.add low[i]
    dec i
  let u = 'u' in tail
  let longs = tail.count('l')
  let hex = low.len > 1 and low[0] == '0'
  let bits = cast[uint64](v.i)
  let longest = (if wordBytes == 4: uint64(high(uint32)) else: high(uint64))
  var t: CType = nil
  if longs == 0 and not u and bits <= uint64(high(int32)): t = tInt
  elif longs == 0 and (u or hex) and bits <= uint64(high(uint32)): t = tUint
  elif longs < 2 and not u and bits <= longest shr 1: t = tLong
  elif longs < 2 and (u or hex) and bits <= longest: t = tUlong
  elif not u and bits <= uint64(high(int64)): t = base("clonglong")
  else: t = base("culonglong")
  result = whole(v.i, t)

proc deref(S: Parser, e: CExpr): CExpr {.role: math.} =
  let p = S.decay(e)
  let t = S.plain(p.typ)
  if t.kind != ckPointer: refuse("* on something that is no pointer")
  if p.kind == eDecay and S.plain(p.kids[0].typ).kind == ckFunction: return p.kids[0]
  if p.kind == eAddr: return p.kids[0]
  result = node(eDeref, t.inner, p)

proc address(S: Parser, e: CExpr): CExpr {.role: math.} =
  if e.kind == eDeref: return e.kids[0]
  if S.plain(e.typ).kind == ckFunction: return node(eDecay, pointerTo(e.typ), e)
  if e.kind notin {eVar, eField, eIndex, eList, eText, eCond, eComma, eBlock, eCast}: refuse("& on a value")
  result = node(eAddr, pointerTo(e.typ), e)

proc field(S: Parser, e: CExpr, name: string): CExpr {.role: parser.} =
  let t = S.plain(e.typ)
  if t.kind != ckRecord: refuse("." & name & " on something that is no struct")
  let path = S.fieldPath(S.record(t.name), name)
  if path.len == 0: refuse("no field " & name & " in struct " & t.name)
  result = e
  for f in path:
    result = node(eField, within(f.typ, result.typ), result)
    result.name = f.name

proc counterOf*(S: Parser, e: CExpr): CExpr {.role: parser.} =
  ## p->items, declared with counted_by(n)  ->  p->n; nil when nobody wrote down a length.
  var x = e
  while x.kind in {eCast, eDecay, eAddr} and x.kids.len > 0: x = x.kids[0]
  if x.kind == eIndex and x.kids[1].kind == eInt and x.kids[1].value.i == 0: x = x.kids[0]
  while x.kind in {eCast, eDecay}: x = x.kids[0]
  if x.kind != eField: return
  var base = x.kids[0]
  for f in S.record(S.plain(base.typ).name).fields:
    if f.name != x.name or f.counted.len == 0: continue
    ## the field may stand in an unnamed struct, the length in the one around it
    while base.kind == eField and S.fieldPath(S.record(S.plain(base.typ).name), f.counted).len == 0: base = base.kids[0]
    if S.fieldPath(S.record(S.plain(base.typ).name), f.counted).len > 0: return S.field(base, f.counted)

proc asArray(S: var Parser, e: CExpr): CExpr {.role: math.} =
  ## v[2] of a vector: its numbers stand in memory as those of an array do
  let row = CType(kind: ckArray, inner: S.plain(e.typ).inner, count: S.lanes(e.typ))
  if e.kind in {eVar, eField, eIndex, eDeref, eList}: return S.deref(node(eCast, pointerTo(within(row, e.typ)), S.address(e)))
  ## a value without an address gets a place first
  let y = S.newSym(syLocal, "lanes", bare(e.typ))
  y.init = e
  result = node(eBlock, pointerTo(row), node(eCast, pointerTo(row), node(eAddr, pointerTo(y.typ), CExpr(kind: eVar, typ: y.typ, sym: y, line: e.line))))
  result.body = @[CStmt(kind: sDecl, sym: y, line: e.line)]
  result = S.deref(result)

proc index(S: var Parser, a, b: CExpr): CExpr {.role: math.} =
  var
    x: CExpr = a
    i: CExpr = b
  if S.isWhole(x.typ): swap(x, i)
  if S.isVector(x.typ): x = S.asArray(x)
  let t = S.plain(x.typ)
  if t.kind notin {ckArray, ckPointer}: refuse("[] on something that is no array")
  result = node(eIndex, (if t.kind == ckArray: within(t.inner, x.typ) else: t.inner), x, S.promote(i))

proc arguments(S: var Parser): seq[CExpr] {.role: parser.} =
  ## Behind the `(`, up to and including the `)`.
  if S.accept(")"): return
  while true:
    result.add S.assignment()
    if not S.accept(","): break
  S.expect(")")

proc call(S: var Parser, f0: CExpr): CExpr {.role: parser.} =
  var
    f: CExpr = f0
    t: CType = S.plain(f0.typ)
    A: seq[CExpr] = S.arguments()
  if t.kind == ckPointer: t = S.plain(t.inner)
  if t.kind != ckFunction: refuse("a call of something that is no function")
  if f.kind == eDecay: f = f.kids[0]
  for i in 0 ..< A.len:
    if i < t.params.len: A[i] = S.cast2(A[i], t.params[i].typ)
    else: A[i] = S.promote(A[i])
  if A.len < t.params.len: refuse("too few arguments")
  result = node(eCall, bare(t.inner), @[f] & A)

proc generic(S: var Parser): CExpr {.role: parser.} =
  ## _Generic(x, int: a, default: b): the branch whose type is that of x.
  var
    other: CExpr = nil
  S.expect("(")
  let q = bare(S.decay(S.assignment()).typ)
  while S.accept(","):
    if S.accept("default"):
      S.expect(":")
      other = S.assignment()
    else:
      let t = S.typeName()
      S.expect(":")
      ## A branch that is not taken need not make sense for this type.
      let back = S.p
      if result == nil and S.sameType(t, q, strict = true): result = S.assignment()
      else:
        try: discard S.assignment()
        except Refused:
          S.p = back
          var n = 0
          while S.tok.kind != tkEnd and not (n == 0 and S.tok.text in [",", ")"]):
            if S.tok.text in ["(", "[", "{"]: inc n
            if S.tok.text in [")", "]", "}"]: dec n
            inc S.p
  S.expect(")")
  if result == nil: result = other
  if result == nil: refuse("_Generic without a fitting branch")

proc offsetPath(S: var Parser): CExpr {.role: parser.} =
  ## __builtin_offsetof(struct s, a.b[2])
  var
    at: CExpr = nil
  S.expect("(")
  let t = S.typeName()
  S.expect(",")
  at = node(eDeref, t, node(eCast, pointerTo(t), whole(0, tUlong)))
  at = S.field(at, S.tok.text)
  inc S.p
  var extra: seq[CExpr] = @[]
  while not S.accept(")"):
    if S.accept("."):
      at = S.field(at, S.tok.text)
      inc S.p
    elif S.accept("["):
      let i = S.cast2(S.expr(), tUlong)
      S.expect("]")
      let el = S.plain(at.typ)
      extra.add S.binary("*", i, whole(S.bytesOf(el.inner), tUlong))
      at = CExpr(kind: eIndex, typ: el.inner, kids: @[at, whole(0, tInt)])
    else: refuse("offsetof")
  ## the offset of a[0] is that of a
  var
    k: CExpr = at
    n: int = 0
  while k.kind in {eField, eIndex}:
    if k.kind == eField: n += S.startOf(S.record(S.plain(k.kids[0].typ).name), k.name)
    k = k.kids[0]
  result = whole(n, tUlong)
  for x in extra: result = S.binary("+", result, x)

proc hasEffect(e: CExpr): bool {.role: parser.} =
  if e == nil: return false
  if e.kind in {eCall, eAssign, eStep, eBlock, eVaArg}: return true
  for k in e.kids:
    if hasEffect(k): return true

func knownText(e: CExpr): CExpr {.role: parser.} =
  ## The text itself, when e is one: `"abc"`, or its address.
  if e.kind == eText: result = e
  elif e.kind == eDecay and e.kids[0].kind == eText: result = e.kids[0]

proc builtin(S: var Parser, name: string): CExpr {.role: parser.} =
  ## The functions the compiler has inside. `name` comes without __builtin_.
  var
    A: seq[CExpr] = @[]
  case name
  of "types_compatible_p":
    S.expect("(")
    let a = S.typeName()
    S.expect(",")
    let b = S.typeName()
    S.expect(")")
    return whole(int64(S.sameType(bare(a), bare(b), strict = true)), tInt)
  of "offsetof": return S.offsetPath()
  of "va_arg":
    S.expect("(")
    A.add S.assignment()
    S.expect(",")
    let t = S.typeName()
    S.expect(")")
    return node(eVaArg, t, A)
  of "convertvector":
    ## {1, 2} -> {1.0, 2.0}
    S.expect("(")
    A.add S.assignment()
    S.expect(",")
    let t = S.typeName()
    S.expect(")")
    result = node(eBuiltin, t, A)
    result.name = name
    return
  of "has_attribute":
    dec S.p, 0
    S.skipBalanced("(", ")")
    return whole(0, tInt)
  of "cpu_supports", "cpu_is":
    ## what the machine can do is asked while the program runs; the question is a text
    S.expect("(")
    A.add S.assignment().knownText
    S.expect(")")
    if A[0] == nil: refuse("__builtin_" & name & " without a text")
    result = node(eBuiltin, tInt, A)
    result.name = name
    return
  else: discard
  S.expect("(")
  A = S.arguments()
  case name
  of "constant_p":
    if A[0].knownText != nil or S.known(A[0]).isSome: return whole(1, tInt)
    if hasEffect(A[0]): return whole(0, tInt)
    ## what we do not know, the C compiler may find out once the routine stands in its caller
    result = node(eBuiltin, tInt, A)
    result.name = name
    return
  of "choose_expr":
    let v = S.known(A[0])
    if v.isNone: refuse("__builtin_choose_expr on something unknown")
    return (if v.get != 0: A[1] else: A[2])
  of "expect", "expect_with_probability": return S.cast2(A[0], tLong)
  of "object_size", "dynamic_object_size": 
    ## the C compiler answers this one: only it sees where an address came from
    if hasEffect(A[0]): return whole((if S.known(A[1]).get(0) >= 2: 0'i64 else: -1'i64), tUlong)
    ## the room of the row itself (1), not of all that is around it (0)
    let row = (if A[0].kind == eDecay: A[0].kids[0] else: A[0])
    if strictRows and S.known(A[1]).get(0) == 1 and row.kind == eField and S.plain(row.typ).kind == ckArray and
        S.plain(row.typ).count == 0: return whole(0, tUlong)
    result = node(eBuiltin, tUlong, S.cast2(A[0], tVoidPtr), A[1])
    result.name = name
    return
  of "counted_by_ref":
    ## the kernel's allocators write the length through this address
    let c = S.counterOf(A[0])
    if c == nil: return S.cast2(whole(0, tInt), tVoidPtr)
    return node(eAddr, pointerTo(c.typ), c)
  of "assume_aligned", "launder", "extract_return_addr": return A[0]
  of "isdigit": return S.binary("<", S.binary("-", S.cast2(A[0], tUint), whole(48, tUint)), whole(10, tUint))
  of "is_constant_evaluated": return whole(0, tInt)
  of "unreachable", "trap", "prefetch", "va_start", "va_end", "va_copy", "assume", "cpu_init":
    result = node(eBuiltin, tVoid, A)
  of "return_address", "frame_address": result = node(eBuiltin, tVoidPtr, A)
  of "add_overflow", "sub_overflow", "mul_overflow": result = node(eBuiltin, tBool, A)
  else:
    if name in memoryBuiltins:
      A[0] = S.cast2(A[0], (if name[0] == 'm': tVoidPtr else: pointerTo(tChar)))
      A[1] = S.cast2(A[1], (if name in ["memset", "strchr", "strrchr", "memchr"]: tInt elif name[0] == 'm': tVoidPtr else: pointerTo(tChar)))
      if A.len > 2: A[2] = S.cast2(A[2], tUlong)
      result = node(eBuiltin, A[0].typ, A)
    elif name == "strlen" and A[0].knownText != nil:
      ## a known text has a known length: the kernel chooses its checks by that
      return whole(int64((A[0].knownText.value.s & "\0").find('\0')), tUlong)
    elif name in plainBuiltins:
      for i in 0 ..< A.len:
        if name in argBits: A[i] = S.cast2(A[i], base(argBits[name]))
        elif name == "memcmp": A[i] = S.cast2(A[i], (if i < 2: tVoidPtr else: tUlong))
        else: A[i] = S.cast2(A[i], (if i < 2: pointerTo(tChar) else: tUlong))
      result = node(eBuiltin, base(plainBuiltins[name]), A)
    elif name in ["alloca", "alloca_with_align"]:
      for a in A.mitems: a = S.cast2(a, tUlong)
      result = node(eBuiltin, tVoidPtr, A)
    elif name in ["addcll", "subcll"]:
      for i in 0 .. 2: A[i] = S.cast2(A[i], base("culonglong"))
      A[3] = S.cast2(A[3], pointerTo(base("culonglong")))
      result = node(eBuiltin, base("culonglong"), A)
    elif name.endsWith("_overflow") and name[0] in {'s', 'u'} and name[1 .. 3] in ["add", "sub", "mul"]:
      ## __builtin_uaddll_overflow: the same with the type in its name
      let long = name[4 ..< name.find('_')]
      let t = base("c" & (if name[0] == 'u': "u" else: "") & (case long
        of "ll": "longlong"
        of "l": "long"
        else: "int"))
      for i in 0 .. 1: A[i] = S.cast2(A[i], t)
      result = node(eBuiltin, tBool, A)
      result.name = name[1 .. 3] & "_overflow"
      return
    elif name.startsWith("ia32_"):
      let t = x86Type(name["ia32_".len .. ^1])
      if t == nil or t.params.len != A.len: refuse("__builtin_" & name)
      for i in 0 ..< A.len: A[i] = S.cast2(A[i], t.params[i].typ)
      result = node(eBuiltin, t.inner, A)
      result.ofType = t
    elif name in ["shuffle", "shufflevector"]:
      ## which numbers go where; the C compiler finds the instruction
      if not S.isVector(A[0].typ): refuse("__builtin_" & name)
      let n = (if name == "shuffle": S.lanes(A[0].typ) else: A.len - 2)
      result = node(eBuiltin, CType(kind: ckVector, inner: S.plain(A[0].typ).inner, count: n * S.bytesOf(S.plain(A[0].typ).inner)), A)
    else: refuse("__builtin_" & name)
  result.name = name
  if A.len == 1 and S.known(A[0]).isSome:
    let v = S.known(A[0]).get
    let u = cast[uint64](v)
    case name
    of "ctz", "ctzl", "ctzll":
      if v != 0:
        var n = 0
        while (u shr n and 1) == 0: inc n
        return whole(n, tInt)
    of "clz", "clzl", "clzll":
      if v != 0:
        var n = S.bytesOf(A[0].typ) * 8 - 1
        let top = n
        while (u shr n and 1) == 0: dec n
        return whole(top - n, tInt)
    of "popcount", "popcountl", "popcountll":
      var n = 0
      for i in 0 .. 63: n += int(u shr i and 1)
      return whole(n, tInt)
    of "ffs", "ffsl", "ffsll":
      var n = 0
      while v != 0 and (u shr n and 1) == 0: inc n
      return whole((if v == 0: 0 else: n + 1), tInt)
    of "bswap16": return whole(((v and 0xff) shl 8) or (v shr 8 and 0xff), base("uint16"))
    of "bswap32": 
      return whole(((v and 0xff) shl 24) or ((v and 0xff00) shl 8) or (v shr 8 and 0xff00) or (v shr 24 and 0xff), base("uint32"))
    of "bswap64":
      var r = 0'u64
      for i in 0 .. 7: r = (r shl 8) or (u shr (8 * i) and 0xff)
      return whole(cast[int64](r), base("culonglong"))
    else: discard

proc sizeofExpr(S: var Parser, align: bool): CExpr {.role: parser.} =
  var
    t: CType = nil
  if not align and S.isAt("(") and S.ahead(1).text == "char" and S.ahead(2).text == "[":
    ## sizeof(char[n < 0]): a length that is only known while the program runs is the answer itself
    let back = S.p
    inc S.p, 3
    let n = S.expr()
    if S.known(n).isNone and S.accept("]") and S.accept(")"): return S.cast2(n, tUlong)
    S.p = back
  if S.isAt("(") and S.startsType(1):
    inc S.p
    t = S.typeName()
    S.expect(")")
    if S.isAt("{"): t = S.starting(t).typ
  else: t = S.unary().typ
  result = whole((if align: S.stepOf(t) else: S.bytesOf(t)), tUlong)
  if not align and S.plain(t).kind == ckRecord: result.ofType = bare(t)

proc blockValue(S: var Parser): CExpr {.role: parser.} =
  ## ({ int t = a; t * t; })   behind the `({`
  result = CExpr(kind: eBlock, typ: tVoid, line: S.tok.line)
  S.C.scopes.add initTable[string, CSym]()
  while not S.accept("}"):
    if S.tok.kind == tkEnd: refuse("({ without an end")
    result.body.add S.statement()
  discard S.C.scopes.pop
  S.expect(")")
  while result.body.len > 0 and result.body[^1].kind == sEmpty: result.body.setLen result.body.len - 1
  if result.body.len > 0 and result.body[^1].kind == sExpr:
    let last = S.decay(result.body[^1].e)
    result.typ = bare(last.typ)
    if S.plain(result.typ).kind != ckVoid:
      result.kids = @[last]
      result.body.setLen result.body.len - 1
      ## a block of one value is that value
      if result.body.len == 0: return last

proc isBracketedText(S: Parser): bool {.role: parser.} =
  ## ("M")  or  ("one" "two")
  var i = 1
  while S.ahead(i).kind == tkString: inc i
  result = S.isAt("(") and i > 1 and S.ahead(i).text == ")"

proc isWide(S: Parser): bool {.role: parser.} = S.tok.text in ["L", "u"] and S.ahead(1).kind == tkString

proc wideText(S: var Parser): CExpr {.role: parser.} =
  ## L"ab" -> { 'a', 'b', 0 }; the kernel and Windows give each sign 2 bytes, Linux programs 4
  var
    s: string = ""
    kind: CType = base("cuint")
  if S.tok.text == "u" or S.U.consts.getOrDefault("__SIZEOF_WCHAR_T__").i == 2: kind = base("cushort")
  while S.isWide or S.tok.kind == tkString:
    if S.isWide: inc S.p
    s.add textOf(S.tok.text)
    inc S.p
  result = CExpr(kind: eList, typ: CType(kind: ckArray, inner: kind, count: s.runeLen + 1), line: S.tok.line)
  for i, c in s.toRunes & @[Rune(0)]:
    if int(c) > 0xFFFF and kind.name == "cushort": refuse("a wide text with signs that take two places")
    result.items.add ListItem(first: i, last: i, value: whole(int64(c), kind))

proc primary(S: var Parser): CExpr {.role: parser.} =
  let t = S.tok
  case t.kind
  of tkNumber:
    inc S.p
    return S.numberOf(t.text)
  of tkString:
    var s = ""
    while S.tok.kind == tkString or S.tok.text in ["__func__", "__FUNCTION__"]:
      s.add (if S.tok.kind == tkString: textOf(S.tok.text) else: S.C.fn)
      inc S.p
    return text(s)
  of tkChar:
    inc S.p
    let s = textOf("\"" & t.text[1 ..< t.text.high] & "\"")
    if s.len != 1: refuse("character " & t.text)
    return whole(int64(uint8(s[0])), tInt)
  of tkPunct:
    S.expect("(")
    if S.accept("{"): return S.blockValue()
    result = S.expr()
    S.expect(")")
    return
  of tkEnd: refuse("the file ends inside an expression")
  of tkIdent: discard
  if t.text in ["L", "u", "U"] and S.ahead(1).kind == tkChar:
    inc S.p
    let R = textOf(S.tok.text).toRunes
    if R.len != 1 or (t.text == "u" and int(R[0]) > 0xFFFF): refuse("character " & t.text & S.tok.text)
    inc S.p
    return whole(int64(R[0]), (if t.text == "U": base("cuint") elif t.text == "L" and
      S.U.consts.getOrDefault("__SIZEOF_WCHAR_T__").i != 2: tInt else: base("cushort")))
  if S.isWide:
    ## a wide text lives as long as the program, like every other text
    let y = S.newSym(syGlobal, "wide" & $S.p, nil)
    y.init = S.wideText()
    y.typ = y.init.typ
    y.isStatic = true
    return CExpr(kind: eVar, typ: y.typ, sym: y, line: t.line)
  inc S.p
  if t.text == "__extension__": return S.unary()
  if t.text in ["__func__", "__FUNCTION__", "__PRETTY_FUNCTION__"]: return text(S.C.fn)
  if t.text == "_Generic": return S.generic()
  if t.text in ["true", "false"]: return whole(int64(t.text == "true"), tBool)
  if t.text.startsWith("__builtin_"): return S.builtin(t.text["__builtin_".len .. ^1])
  if S.isLocalName(t.text) or t.text notin S.U.consts or t.text in S.C.syms:
    let y = S.find(t.text)
    if y == nil: refuse("unknown name " & t.text)
    if y.kind == syGlobal and S.plain(y.typ).kind == ckArray and S.plain(y.typ).count < 0: S.finishInit(y)
    return CExpr(kind: (if y.kind == syFunc: eFunc else: eVar), typ: y.typ, sym: y, line: t.line)
  let v = S.U.consts[t.text]
  if v.kind notin {cvInt, cvUint}: refuse("value of " & t.text)
  result = whole(v.i, (if v.i >= low(int32) and v.i <= high(int32): tInt elif v.i >= 0 and v.i <= int64(high(uint32)): tUint
    else: tLong), t.line)
  result.name = t.text

proc step(S: Parser, op: string, e: CExpr, prefix: bool): CExpr {.role: helper.} =
  result = node(eStep, bare(e.typ), e)
  result.op = op
  result.prefix = prefix

proc postfix(S: var Parser, e0: CExpr): CExpr {.role: parser.} =
  result = e0
  while S.tok.kind == tkPunct:
    let line = S.tok.line
    case S.tok.text
    of "[":
      inc S.p
      let i = S.expr()
      S.expect("]")
      result = S.index(result, i)
    of "(":
      inc S.p
      result = S.call(result)
    of ".":
      inc S.p
      result = S.field(result, S.tok.text)
      inc S.p
    of "->":
      inc S.p
      result = S.field(S.deref(result), S.tok.text)
      inc S.p
    of "++", "--":
      result = S.step(S.tok.text, result, false)
      inc S.p
    else: return
    result.line = line

proc unary(S: var Parser): CExpr =
  inc S.depth
  defer: dec S.depth
  if S.depth > 600: refuse("nested too deeply")      ## each step takes six calls of this program's own stack
  let t = S.tok
  if t.kind == tkIdent:
    if t.text == "sizeof":
      inc S.p
      return S.sizeofExpr(false)
    if t.text in ["_Alignof", "__alignof__", "__alignof", "alignof"]:
      inc S.p
      return S.sizeofExpr(true)
    if t.text == "__extension__":
      inc S.p
      return S.unary()
  if t.kind != tkPunct: return S.postfix(S.primary())
  inc S.depth
  defer: dec S.depth
  if S.depth > 400: refuse("nested too deeply")
  case t.text
  of "(":
    if not S.startsType(1): return S.postfix(S.primary())
    inc S.p
    let to = S.typeName()
    S.expect(")")
    if S.isAt("{"):
      ## (size_t){ 0 } is a thing with an address, not only a number
      var made = S.starting(to)
      if made.kind != eList: made = CExpr(kind: eList, typ: bare(to), items: @[ListItem(value: made)], line: made.line)
      return S.postfix(made)
    let e = S.unary()
    if S.plain(to).kind == ckVoid: return node(eCast, tVoid, e)
    result = S.cast2(e, to, hidden = false)
  of "++", "--":
    inc S.p
    result = S.step(t.text, S.unary(), true)
  of "*":
    inc S.p
    result = S.deref(S.unary())
  of "&":
    inc S.p
    result = S.address(S.unary())
  of "-", "+", "~", "!":
    inc S.p
    let e = S.promote(S.unary())
    result = node(eUnary, (if t.text == "!": tInt else: bare(e.typ)), e)
    result.op = t.text
    if e.kind == eFloat and t.text == "-":
      result = CExpr(kind: eFloat, typ: e.typ, value: ConstValue(kind: cvFloat, f: -e.value.f, bits: 64))
    result = S.settle(result)
  of "&&":
    ## the address of a label: labels are numbered, and `goto *p` asks for the number (see computedGoto)
    inc S.p
    if S.tok.kind != tkIdent: refuse("&& in front of " & S.tok.text)
    if S.tok.text in S.C.near:
      ## ({ __label__ here; here: barrier(); &&here; }): nobody jumps there, the address itself is wanted (it is shown to people)
      inc S.p
      return CExpr(kind: eBuiltin, name: "this_place", typ: tVoidPtr, line: t.line)
    var n = S.C.places.find(S.tok.text)
    if n < 0:
      n = S.C.places.len
      S.C.places.add S.tok.text
    inc S.p
    result = S.cast2(whole(int64(n + 1), tLong), tVoidPtr)
  else: result = S.postfix(S.primary())
  result.line = t.line

proc binaries(S: var Parser, least: int): CExpr {.role: parser.} =
  result = S.unary()
  while S.tok.kind == tkPunct:
    let op = S.tok.text
    let r = ranks.getOrDefault(op, 0)
    ## `a += b` arrives as `+` `=`: the end of this expression
    if r == 0 or r < least or (S.ahead(1).text == "=" and op notin ["==", "!=", "<=", ">=", "&&", "||"]): return
    let line = S.tok.line
    inc S.p
    let b = S.binaries(r + 1)
    result = S.binary(op, result, b)
    result.line = line

proc conditional(S: var Parser): CExpr {.role: parser.} =
  result = S.binaries(1)
  if not S.accept("?"): return
  var
    q: CExpr = S.decay(result)
    yes: CExpr = nil
    t: CType = nil
    kept: CSym = nil
  if S.isAt(":"):
    ## a ?: b   computes a once: it is kept in a variable of its own
    if q.kind in {eVar, eInt}: yes = q
    else:
      let y = S.newSym(syLocal, "kept", bare(q.typ))
      y.init = q
      kept = y
      q = CExpr(kind: eVar, typ: y.typ, sym: y, line: q.line)
      yes = q
  else: yes = S.decay(S.expr())
  S.expect(":")
  var no = S.decay(S.conditional())
  let py = S.isPtr(yes.typ)
  let pn = S.isPtr(no.typ)
  if S.plain(yes.typ).kind == ckVoid or S.plain(no.typ).kind == ckVoid: t = tVoid
  elif py and pn:
    ## a null pointer constant takes the other side's type, void* wins otherwise
    let ny = S.plain(S.plain(yes.typ).inner).kind == ckVoid
    let nn = S.plain(S.plain(no.typ).inner).kind == ckVoid
    if ny and S.known(yes) == some(0'i64): t = no.typ
    elif nn and S.known(no) == some(0'i64): t = yes.typ
    else: t = (if ny: yes.typ else: no.typ)
    if not (ny or nn): t = yes.typ
  elif py: t = yes.typ
  elif pn: t = no.typ
  elif S.plain(yes.typ).kind in {ckRecord, ckVector}: t = yes.typ
  else: t = S.meet(S.promote(yes).typ, S.promote(no).typ)
  let v = S.known(q)
  if t.kind != ckVoid:
    yes = S.cast2(yes, t)
    no = S.cast2(no, t)
  if v.isSome: return (if v.get != 0: yes else: no)
  result = node(eCond, bare(t), q, yes, no)
  if kept != nil:
    result = node(eBlock, result.typ, result)
    result.body = @[CStmt(kind: sDecl, sym: kept, line: q.line)]

proc assignment*(S: var Parser): CExpr =
  result = S.conditional()
  if S.tok.kind != tkPunct: return
  var
    op: string = ""
    r, a: CExpr = nil
  let line = S.tok.line
  if S.isAt("="): inc S.p
  elif S.ahead(1).text == "=" and S.tok.text in ["+", "-", "*", "/", "%", "&", "|", "^", "<<", ">>"]:
    op = S.tok.text
    S.p += 2
  else: return
  if result.kind notin {eVar, eField, eIndex, eDeref, eCast, eBlock, eComma, eCond, eList}: refuse("= behind a value")
  r = S.assignment()
  a = result
  result = node(eAssign, bare(a.typ), a, r)
  result.op = op
  result.line = line
  if op.len == 0:
    result.kids[1] = S.cast2(r, a.typ)
  elif S.isPtr(a.typ):
    result.midType = bare(a.typ)
    result.kids[1] = S.cast2(S.promote(r), tLong)
  elif S.isVector(a.typ):
    result.midType = bare(a.typ)
    result.kids[1] = S.side(r, a.typ)
  else:
    let x = S.promote(a)
    let y = S.promote(r)
    if op in ["<<", ">>"]:
      result.midType = bare(x.typ)
      result.kids[1] = y
    else:
      result.midType = S.meet(x.typ, y.typ)
      result.kids[1] = S.cast2(y, result.midType)

proc expr*(S: var Parser): CExpr =
  result = S.assignment()
  while S.accept(","):
    let b = S.decay(S.assignment())
    result = node(eComma, bare(b.typ), result, b)

# --- starting values -------------------------------------------------------------

proc place(L: CExpr, g: Goal, v: CExpr) {.role: truthBuilder.} =
  ## The later value for the same place wins, as in C.
  for it in L.items.mitems:
    if it.field == g.field and it.first == g.first and it.last == g.last:
      it.value = v
      return
  L.items.add ListItem(field: g.field, first: g.first, last: g.last, value: v)

proc inner(L: CExpr, g: Goal, t: CType): CExpr {.role: truthBuilder.} =
  ## The list that already stands at a place, or a new one.
  for it in L.items:
    if it.field == g.field and it.first == g.first and it.last == g.last and it.value.kind == eList: return it.value
  result = CExpr(kind: eList, typ: t)
  L.place(g, result)

proc list(S: var Parser, t: CType, braced: bool): CExpr
proc fill(S: var Parser, L: CExpr, t: CType, start: int, braced: bool)

proc skip(S: var Parser, word: string) {.role: helper.} = discard S.accept(word)

proc placeAfter(S: Parser, t: CType, g: Goal): int {.role: parser.} =
  ## The number of the place behind g; -1: g was the last one.
  let p = S.plain(t)
  if p.kind == ckArray: return (if p.count >= 0 and g.last + 1 >= p.count: -1 else: g.last + 1)
  let D = S.record(p.name)
  result = -1
  if D.isUnion: return
  for i, f in D.fields:
    if f.name == g.field and i < D.fields.high: return i + 1

proc valueFor(S: var Parser, t: CType): CExpr {.role: parser.} =
  ## One value for a place of type t; `{` may be left out around inner lists.
  let p = S.plain(t)
  if S.C.held == nil and S.isAt("{"): return S.starting(t)
  if p.kind in {ckRecord, ckArray}:
    if S.C.held == nil:
      if p.kind == ckArray and (S.tok.kind == tkString or S.isBracketedText or S.isWide): return S.starting(t)
      S.C.held = S.assignment()
    if S.sameType(S.C.held.typ, t):
      result = S.C.held
      S.C.held = nil
      return
    return S.list(t, braced = false)
  if S.C.held != nil:
    result = S.cast2(S.C.held, t)
    S.C.held = nil
  else: result = S.cast2(S.assignment(), t)

proc designated(S: var Parser, L: CExpr, t: CType, at: var int) {.role: parser.} =
  ## .a.b[2] = v   or   [1 ... 5] = v
  var
    cur: CExpr = L
    ct: CType = t
    G: seq[(Goal, CType)] = @[]
    n: int = 0
  while S.isAt(".") or S.isAt("["):
    let p = S.plain(ct)
    if S.accept("."):
      if p.kind != ckRecord: refuse("." & S.tok.text & " in a list")
      let D = S.record(p.name)
      let path = S.fieldPath(D, S.tok.text)
      if path.len == 0: refuse("no field " & S.tok.text)
      if G.len == 0:
        for i, f in D.fields:
          if f.name == path[0].name: at = i + 1
      inc S.p
      for f in path: G.add (Goal(field: f.name), f.typ)
      ct = path[^1].typ
    else:
      inc S.p
      let a = S.known(S.conditional())
      var b = a
      if S.accept("..."): b = S.known(S.conditional())
      S.expect("]")
      if a.isNone or b.isNone or p.kind != ckArray: refuse("place in a list")
      if G.len == 0: at = int(b.get) + 1
      G.add (Goal(first: int(a.get), last: int(b.get)), p.inner)
      ct = p.inner
  discard S.accept("=")
  var L2: seq[CExpr] = @[cur]
  for i in 0 ..< G.high:
    cur = cur.inner(G[i][0], G[i][1])
    L2.add cur
  cur.place(G[^1][0], S.valueFor(G[^1][1]))
  ## { .a.b = 1, 2 }: the 2 belongs to what follows b inside of a
  for i in countdown(G.high, 1):
    if not S.isAt(",") or S.ahead(1).text in ["}", ".", "["]: return
    n = S.placeAfter(G[i - 1][1], G[i][0])
    if n < 0: continue
    S.skip(",")
    S.fill(L2[i], G[i - 1][1], n, braced = false)

proc list(S: var Parser, t: CType, braced: bool): CExpr =
  ## The values between { and }, or as many as t has places for.
  let p = S.plain(t)
  result = CExpr(kind: eList, typ: bare(t), line: S.tok.line)
  if p.kind in {ckRecord, ckArray}:
    S.fill(result, t, 0, braced)
    return
  if p.kind == ckVector:
    S.fill(result, CType(kind: ckArray, inner: p.inner, count: S.lanes(p)), 0, braced)
    return
  ## { 5 } for a plain number
  result = S.valueFor(t)
  discard S.accept(",")
  if braced: S.expect("}")

proc fill(S: var Parser, L: CExpr, t: CType, start: int, braced: bool) =
  ## Values one after the other, from place number `start` on.
  let p = S.plain(t)
  var
    at: int = start
    most: int = 0
    D: Decl = Decl()
  if p.kind == ckRecord: D = S.record(p.name)
  while true:
    if braced and S.C.held == nil and S.accept("}"): break
    if S.tok.kind == tkEnd: refuse("a list without an end")
    if S.C.held == nil and (S.isAt(".") or S.isAt("[")):
      if not braced: break
      S.designated(L, t, at)
    elif p.kind == ckRecord:
      ## `int : 4;` has no name and takes no value
      while at < D.fields.len and D.fields[at].bits != 0 and D.fields[at].name == "pad" & $at: inc at
      if at >= D.fields.len: 
        if braced: refuse("too many values for struct " & p.name)
        break
      L.place(Goal(field: D.fields[at].name), S.valueFor(D.fields[at].typ))
      at = (if D.isUnion: D.fields.len else: at + 1)
    else:
      if p.count >= 0 and at >= p.count: break
      L.place(Goal(first: at, last: at), S.valueFor(p.inner))
      inc at
    most = max(most, at)
    if not braced and ((p.kind == ckRecord and at >= D.fields.len) or (p.count >= 0 and p.kind == ckArray and at >= p.count)): break
    if not braced and (not S.isAt(",") or S.ahead(1).text in ["}", ".", "["]): break
    if not S.accept(","):
      if braced: S.expect("}")
      break
  if p.kind == ckArray and p.count < 0:
    for it in L.items: most = max(most, it.last + 1)
    L.typ = CType(kind: ckArray, inner: p.inner, count: most, isConst: t.isConst)

proc starting(S: var Parser, t: CType): CExpr =
  ## A starting value: { list }, "text" for an array of characters, or a value.
  let p = S.plain(t)
  if p.kind == ckArray and S.isBracketedText and S.bytesOf(p.inner) == 1:
    ## char name[10] = ("M");
    inc S.p
    result = S.starting(t)
    S.expect(")")
    return
  if p.kind == ckArray and (S.tok.kind == tkString or (S.isAt("{") and S.ahead(1).kind == tkString and
      S.bytesOf(p.inner) == 1)):
    let b = S.accept("{")
    result = S.primary()
    if b:
      discard S.accept(",")
      S.expect("}")
    if S.bytesOf(p.inner) != 1: refuse("a text for wide characters")
    let n = (if p.count < 0: result.value.s.len + 1 else: p.count)
    result.typ = CType(kind: ckArray, inner: p.inner, count: n, isConst: t.isConst)
    return
  if p.kind == ckArray and S.isWide:
    result = S.wideText()
    if p.count >= 0: result.typ = CType(kind: ckArray, inner: p.inner, count: p.count, isConst: t.isConst)
    if p.count >= 0 and result.items.len > p.count: result.items.setLen(p.count)
    return
  if S.accept("{"): return S.list(t, braced = true)
  result = S.cast2(S.assignment(), t)

proc finishInit(S: var Parser, y: CSym) =
  ## `int a[] = {1, 2}`: the length is known once the values were read.
  if y.name notin S.C.inits or y.init != nil: return
  let m = S.C.inits[y.name]
  let back = S.p
  let scopes = S.C.scopes
  S.p = m.at
  S.C.scopes = @[]
  y.init = CExpr(kind: eList, typ: y.typ)
  y.init = S.starting(y.typ)
  if S.plain(y.typ).kind == ckArray and S.plain(y.typ).count < 0: y.typ = y.init.typ
  S.p = back
  S.C.scopes = scopes

# --- statements ------------------------------------------------------------------

proc stmt(S: Parser, k: StmtKind, e: CExpr = nil): CStmt {.role: helper.} =
  CStmt(kind: k, e: e, line: S.tok.line)

proc declaration(S: var Parser): seq[CStmt] {.role: parser.} =
  ## int a = 1, *b;   inside a function
  S.lastAttrs = Attrs()
  if S.accept("__label__"):
    while not S.accept(";"):
      if S.tok.kind == tkIdent: S.C.near.add S.tok.text
      inc S.p
    return
  let sp = S.declSpecs(S.C.fn & "_")
  let outer = S.lastAttrs
  while not S.isAt(";"):
    S.lastAttrs = outer
    let d = S.stmt(sDecl)
    let f = S.declarator((if sp.isAuto: tInt else: sp.typ))
    S.attributes()
    if f.name.len == 0: refuse("a declaration without a name")
    if sp.typedefd:
      S.typedefs[f.name] = f.typ
      S.steps.del(f.name)
      if S.lastAttrs.align > 0: S.steps[f.name] = S.lastAttrs.align
      if not S.accept(","): break
      continue
    let isFn = f.typ.kind == ckFunction
    if isFn or sp.isExtern:
      ## seen from inside, but it lives outside
      if S.C.syms.getOrDefault(f.name) == nil:
        let y = S.newSym((if isFn: syFunc else: syGlobal), f.name, f.typ)
        y.isExtern = true
        S.C.syms[f.name] = y
      let y = S.C.syms[f.name]
      y.forbidden = y.forbidden or S.lastAttrs.forbidden
      y.weak = y.weak or S.lastAttrs.weak       ## symbol_get(x) of the kernel: perhaps nobody has it
      if not S.accept(","): break
      continue
    let y = S.newSym(syLocal, f.name, f.typ)
    y.isStatic = sp.isStatic
    y.cleanup = S.lastAttrs.cleanup
    y.align = S.lastAttrs.align
    y.section = S.lastAttrs.section
    y.label = S.lastAttrs.label
    y.isRegister = y.label.len > 0 and not y.isStatic      ## register long x asm("rax"): x lives in rax and nowhere else
    d.sym = y
    if sp.isAuto:
      S.expect("=")
      y.init = S.decay(S.assignment())
      y.typ = bare(y.init.typ)
      S.put(y)
    else:
      S.put(y)
      if S.accept("="):
        y.init = S.starting(f.typ)
        if S.plain(f.typ).kind == ckArray and S.plain(f.typ).count < 0: y.typ = y.init.typ
    result.add d
    if not S.accept(","): break
  S.expect(";")

proc asmPartsOf(S: var Parser): seq[AsmPart] {.role: parser.} =
  ## [name] "=r" (x), ...
  while S.isAt("[") or S.tok.kind == tkString:
    var a = AsmPart()
    if S.accept("["):
      a.label = S.tok.text
      inc S.p
      S.expect("]")
    while S.tok.kind == tkString:
      a.constraint.add textOf(S.tok.text)
      inc S.p
    S.expect("(")
    a.e = S.expr()
    S.expect(")")
    result.add a
    if not S.accept(","): break

proc asmStatement(S: var Parser): CStmt {.role: parser.} =
  result = S.stmt(sAsm)
  inc S.p
  while S.tok.text in ["volatile", "__volatile__", "inline", "__inline__", "__inline", "goto"]:
    result.name = (if S.tok.text == "goto": "goto" else: result.name)
    inc S.p
  let jumps = result.name == "goto"
  result.name = ""
  S.expect("(")
  while S.tok.kind == tkString:
    result.name.add textOf(S.tok.text)
    inc S.p
  if S.isAt(")"):
    ## without any `:` a % is only a sign, and all of memory may have changed
    result.name = result.name.replace("%", "%%")
    result.clobbers = @["memory"]
  ## `::` may stand for two empty lists; the reader of words keeps `:` single
  if S.accept(":"): result.outs = S.asmPartsOf()
  if S.accept(":"): result.ins = S.asmPartsOf()
  if S.accept(":"):
    while S.tok.kind == tkString:
      result.clobbers.add textOf(S.tok.text)
      inc S.p
      discard S.accept(",")
  if S.accept(":"):
    while S.tok.kind == tkIdent:
      result.labels.add S.tok.text
      inc S.p
      discard S.accept(",")
  if jumps and result.labels.len == 0: refuse("asm goto without labels")
  S.expect(")")
  S.expect(";")

proc scoped(S: var Parser): seq[CStmt] {.role: parser.} =
  ## One statement with names of its own.
  S.C.scopes.add initTable[string, CSym]()
  result = S.statement()
  discard S.C.scopes.pop

proc caseValue(S: var Parser): int64 {.role: parser.} =
  let v = S.known(S.conditional())
  if v.isNone: refuse("a case that is no constant")
  result = v.get

proc computedGoto(S: var Parser, line: int): CStmt {.role: parser.} =
  ## goto *table[op];   ->   switch ((long)table[op]) { case 1: goto A; case 2: goto B; }
  ## Its cases are filled in at the end of the function, when all labels are known.
  let e = S.expr()
  S.expect(";")
  result = CStmt(kind: sSwitch, e: S.cast2(e, tLong), line: line)
  S.C.waiting.add result

proc fillGotos(S: var Parser) {.role: truthBuilder.} =
  for s in S.C.waiting:
    for i, name in S.C.places:
      s.body.add CStmt(kind: sCase, first: int64(i + 1), last: int64(i + 1), line: s.line)
      s.body.add CStmt(kind: sGoto, name: name, line: s.line)
    s.body.add CStmt(kind: sDefault, line: s.line)
    s.body.add CStmt(kind: sExpr, e: node(eBuiltin, tVoid), line: s.line)
    s.body[^1].e.name = "unreachable"

proc statement(S: var Parser): seq[CStmt] =
  ## One statement; a declaration of several names gives several.
  let t = S.tok
  var
    s: CStmt = S.stmt(sEmpty)
  inc S.depth
  defer: dec S.depth
  if S.depth > 400: refuse("nested too deeply")
  if t.kind == tkEnd: refuse("the file ends inside a function")
  if S.accept(";"): return @[s]
  if t.text == "{" and t.kind == tkPunct:
    inc S.p
    s.kind = sBlock
    S.C.scopes.add initTable[string, CSym]()
    while not S.accept("}"): s.body.add S.statement()
    discard S.C.scopes.pop
    return @[s]
  if t.kind == tkIdent:
    if S.ahead(1).text == ":" and S.ahead(1).kind == tkPunct and t.text notin ["default", "case"]:
      s.kind = sLabel
      s.name = t.text
      S.p += 2
      if S.tok.text notin asmWords: S.attributes()
      if S.isAt("}"): return @[s]
      return @[s] & S.statement()
    case t.text
    of "if":
      inc S.p
      S.expect("(")
      s.kind = sIf
      s.e = S.decay(S.expr())
      S.expect(")")
      s.body = S.scoped()
      if S.accept("else"): s.other = S.scoped()
      return @[s]
    of "while":
      inc S.p
      S.expect("(")
      s.kind = sWhile
      s.e = S.decay(S.expr())
      S.expect(")")
      s.body = S.scoped()
      return @[s]
    of "do":
      inc S.p
      s.kind = sDo
      s.body = S.scoped()
      S.expect("while")
      S.expect("(")
      s.e = S.decay(S.expr())
      S.expect(")")
      S.expect(";")
      return @[s]
    of "for":
      inc S.p
      S.expect("(")
      s.kind = sFor
      S.C.scopes.add initTable[string, CSym]()
      if S.startsType(): s.init = S.declaration()
      elif not S.accept(";"):
        s.init = @[CStmt(kind: sExpr, e: S.expr(), line: t.line)]
        S.expect(";")
      if not S.isAt(";"): s.e = S.decay(S.expr())
      S.expect(";")
      if not S.isAt(")"): s.step = S.expr()
      S.expect(")")
      s.body = S.scoped()
      discard S.C.scopes.pop
      return @[s]
    of "switch":
      inc S.p
      S.expect("(")
      s.kind = sSwitch
      s.e = S.promote(S.expr())
      S.expect(")")
      s.body = S.scoped()
      return @[s]
    of "case":
      inc S.p
      s.kind = sCase
      s.first = S.caseValue()
      s.last = (if S.accept("..."): S.caseValue() else: s.first)
      S.expect(":")
      if S.isAt("}"): return @[s]
      ## a table of registers is a thousand cases in a row: one after the other, not one inside the other
      while S.isAt("case"):
        result.add s
        s = S.stmt(sCase)
        inc S.p
        s.first = S.caseValue()
        s.last = (if S.accept("..."): S.caseValue() else: s.first)
        S.expect(":")
        if S.isAt("}"): return result & s
      return result & s & S.statement()
    of "default":
      S.p += 1
      S.expect(":")
      s.kind = sDefault
      if S.isAt("}"): return @[s]
      return @[s] & S.statement()
    of "goto":
      s.kind = sGoto
      s.name = S.ahead(1).text
      if s.name == "*":
        S.p += 2
        return @[S.computedGoto(t.line)]
      S.p += 2
      S.expect(";")
      return @[s]
    of "break", "continue":
      s.kind = (if t.text == "break": sBreak else: sContinue)
      inc S.p
      S.expect(";")
      return @[s]
    of "return":
      inc S.p
      s.kind = sReturn
      if not S.isAt(";"):
        s.e = S.expr()
        if S.plain(S.C.result).kind != ckVoid: s.e = S.cast2(s.e, S.C.result)
      S.expect(";")
      return @[s]
    of "asm", "__asm__", "__asm": return @[S.asmStatement()]
    of "_Static_assert", "static_assert":
      inc S.p
      S.skipBalanced("(", ")")       ## a `;` may stand inside of it
      S.expect(";")
      return @[s]
    of "__attribute__", "__attribute":
      let back = S.p
      S.attributes()
      if S.accept(";"): return @[s]
      if not S.startsType(): return S.statement()
      S.p = back
    else: discard
    if t.text == "__label__" or S.startsType(): return S.declaration()
  s.kind = sExpr
  s.e = S.expr()
  S.expect(";")
  result = @[s]

# --- the hooks of cparse -----------------------------------------------------------

proc hookTypeOf(S: var Parser): CType {.role: parser.} =
  S.expect("(")
  result = (if S.startsType(): S.typeName() else: S.expr().typ)
  S.expect(")")
  result = copied(result)

proc hookConstant(S: var Parser): ConstValue {.role: parser.} =
  let e = S.conditional()
  let v = S.known(e)
  if v.isSome: result = ConstValue(kind: (if S.isSigned(e.typ): cvInt else: cvUint), i: v.get,
    bits: (if S.bytesOf(e.typ) > 4: 64 else: 32))

proc keep(old, y: CSym): CSym {.role: truthBuilder.} =
  ## A second declaration adds what it knows to the first one.
  if old == nil: return y
  result = old
  result.typ = (if y.typ.kind == ckArray and y.typ.count < 0: old.typ else: y.typ)
  result.isStatic = old.isStatic or y.isStatic
  result.forbidden = old.forbidden or y.forbidden
  result.noReturn = old.noReturn or y.noReturn
  result.weak = old.weak or y.weak
  result.always = old.always or y.always
  if y.alias.len > 0: result.alias = y.alias
  result.never = old.never or y.never
  for a in y.carried:
    if a notin result.carried: result.carried.add a
  result.align = max(old.align, y.align)
  if y.section.len > 0: result.section = y.section
  if y.label.len > 0: result.label = y.label
  result.wanted = old.wanted or y.wanted
  result.isRegister = old.isRegister or y.isRegister
  result.used = old.used or y.used
  result.inlined = old.inlined or y.inlined

func onlyCopies(sp: Specs, a: Attrs): bool {.role: parser.} =
  ## Is an `inline` routine nothing but copies inside its callers, or also a thing other files can call?
  ##
  ##                     static inline    extern inline    inline
  ##   since 1999        copies           both             copies
  ##   gnu_inline        copies           copies           both      <- the Linux kernel
  result = sp.inlined and not (a.gnuInline and not sp.isExtern and not sp.isStatic)

proc hookGlobal(S: var Parser, f: CField, sp: Specs, a: Attrs) {.role: truthBuilder.} =
  var
    n: int = 0
    ## `typedef int check(char *); check is_name;` declares a function too
    y: CSym = S.newSym((if S.plain(f.typ).kind == ckFunction: syFunc else: syGlobal), f.name, f.typ)
  y.isStatic = sp.isStatic
  y.isExtern = sp.isExtern
  y.section = a.section
  y.label = a.label
  y.isRegister = sp.isRegister
  y.weak = a.weak
  y.alias = a.alias
  y.used = a.used
  y.inlined = onlyCopies(sp, a)
  y.align = a.align
  y = keep(S.C.syms.getOrDefault(f.name), y)
  S.C.syms[f.name] = y
  if not sp.isExtern and y.kind == syGlobal: y.isExtern = false
  if not S.accept("="): return
  y.isExtern = false
  S.C.inits[f.name] = Mark(at: S.p, f: f)
  while S.tok.kind != tkEnd and not (n == 0 and S.tok.kind == tkPunct and S.tok.text in [",", ";"]):
    if S.tok.kind == tkPunct and S.tok.text in ["(", "[", "{"]: inc n
    if S.tok.kind == tkPunct and S.tok.text in [")", "]", "}"]: dec n
    inc S.p

proc hookFunction(S: var Parser, f: CField, sp: Specs, a: Attrs) {.role: truthBuilder.} =
  let y = S.newSym(syFunc, f.name, f.typ)
  y.isStatic = sp.isStatic
  y.forbidden = a.forbidden
  y.noReturn = a.noReturn
  y.always = a.always
  y.alias = a.alias
  y.used = a.used
  y.inlined = onlyCopies(sp, a)
  y.never = a.never
  y.carried = a.carried
  y.section = a.section
  y.label = a.label
  y.weak = a.weak
  y.isExtern = not S.isAt("{")
  let k = keep(S.C.syms.getOrDefault(f.name), y)
  S.C.syms[f.name] = k
  if not S.isAt("{"): return
  k.typ = f.typ
  if S.tok.target.len > 0 and "target(\"" & S.tok.target & "\")" notin k.carried: k.carried.add "target(\"" & S.tok.target & "\")"
  k.isExtern = false
  S.C.bodies[f.name] = Mark(at: S.p, f: f, inlined: y.inlined)
  S.skipBalanced("{", "}")

proc hookIsType(S: Parser, name: string): bool {.role: parser.} = not S.isLocalName(name)

# --- what others call --------------------------------------------------------------

proc readFile*(L: Lexed): Reading {.role: orchestrator.} =
  ## Reads one preprocessed C file; the bodies wait for bodyOf.
  result.S = Parser(T: L.tokens, ctx: Ctx(), layouts: Layouts())
  result.S.H = Hooks(typeOf: hookTypeOf, constant: hookConstant, isType: hookIsType, global: hookGlobal,
    function: hookFunction)
  for i in 0 ..< L.tokens.len - 3:
    if L.tokens[i].text in ["struct", "union"] and L.tokens[i + 3].text == "[" and L.tokens[i + 1].kind == tkIdent and
        L.tokens[i + 2].kind == tkIdent: result.S.inRows.incl L.tokens[i + 1].text
  result.S.run(strict = false)

proc hasBody*(R: Reading, name: string): bool {.role: parser.} = name in R.S.C.bodies
proc symbol*(R: Reading, name: string): CSym {.role: parser.} = R.S.C.syms.getOrDefault(name)

func isMade(y: CSym, hasBody: bool): bool {.role: parser.} =
  ## Does the C compiler write this thing into the object file? It asks for no file name: a header may
  ## hold functions and variables too (the kernel makes its trace points that way).
  if y.alias.len > 0: return true
  if y.isRegister: return false
  if y.kind == syFunc: return hasBody and (y.wanted or y.used or not (y.isStatic or y.inlined))
  result = y.kind == syGlobal and not y.isExtern and (y.wanted or y.used or not y.isStatic)

iterator allNames*(R: Reading): string =
  ## Every routine and variable the file has heard of, those of its headers included.
  for name in R.S.C.syms.keys: yield name

iterator wantedNames*(R: Reading): CSym =
  ## Functions with a body and variables of the file itself, in their order.
  for name, y in R.S.C.syms:
    if y.isMade(name in R.S.C.bodies): yield y

proc bodyOf*(R: var Reading, name: string): FnBody {.role: orchestrator.} =
  ## The tree of one function. A reason in `refused` when it was not understood.
  let m = Ctx(R.S.ctx).bodies[name]
  let y = Ctx(R.S.ctx).syms[name]
  result = FnBody(sym: y, inlined: m.inlined)
  R.S.p = m.at
  R.S.depth = 0
  let c = Ctx(R.S.ctx)
  c.fn = name
  c.places = @[]
  c.near = @[]
  c.waiting = @[]
  c.held = nil
  c.result = m.f.typ.inner
  c.scopes = @[initTable[string, CSym]()]
  R.S.inBody = true
  R.S.tags.clear
  try:
    for p in m.f.typ.params:
      let s = R.S.newSym(syParam, p.name, p.typ)
      if p.name.len > 0: c.scopes[0][p.name] = s
      result.params.add s
    let B = R.S.statement()
    result.body = B[0].body
    R.S.fillGotos
  except Refused as e:
    result.refused = "line " & $R.S.tok.line & ": " & e.msg
  c.scopes = @[]
  R.S.inBody = false
  R.S.tags.clear

proc initOf*(R: var Reading, y: CSym): tuple[e: CExpr, refused: string] {.role: orchestrator.} =
  ## The starting value of a global variable; nil when it has none.
  Ctx(R.S.ctx).held = nil
  R.S.depth = 0
  try:
    R.S.finishInit(y)
    result.e = y.init
  except Refused as e:
    y.init = nil
    result.refused = y.name & ": " & e.msg
