## ---------------------------------------------------------------------------
## emit_safe <- Unit + Contract -> calls that cannot misuse memory
## ---------------------------------------------------------------------------
##
##   C                                          contract              Nim
##   ─────────────────────────────────────────  ────────────────────  ─────────────────────────────
##   int sum(const float *v, size_t n)          v: in[n] align 32     sum(v: openArray[cfloat])
##   int make(T *out)                           out: out  -> zero     make(): T      raises CallError
##   void poke(Dev *d)                          d: exclusive Dev      poke(d: var Dev)
##   int peek(const Dev *d)                     d: borrow Dev         peek(d: Dev)
##
## Def. 1 (exclusive)  the C side changes the object, so one thread at a time.
##   In Nim that is `var`: an owner cannot be copied, so whoever holds the
##   `var` is the only one. No lock is needed.
## Def. 2 (SIMD)  arrays are passed as `openArray`: the address of the first
##   item and the length, nothing is copied. `align 32` is checked before the
##   call, because an aligned load at a wrong address stops the program.

import std/[strutils, tables]
import ../types
import ../level0/names
import ./emit_raw
import runePragmas

type
  Out = tuple[name, typ: string]
  Call {.role: truthState.} = object
    ## One wrapper while it is being put together.
    params, before, args: seq[string]
    late: seq[string]     ## after every check: what cannot be taken back
    outs: seq[Out]
    raws: seq[string]     ## variables the native call writes into

const
  ownersInc = staticRead("../../support/owners.nim.inc")
  guards: array[ThreadRule, string] = [staticRead("../../support/threads_lock.nim.inc"),
    staticRead("../../support/threads_any.nim.inc"), staticRead("../../support/threads_one.nim.inc")]
  safeBases = ["cint", "cuint", "cshort", "cushort", "clong", "culong", "clonglong", "culonglong",
    "int8", "int16", "int32", "int64", "uint8", "uint16", "uint32", "uint64", "int", "uint",
    "csize_t", "cfloat", "cdouble", "bool", "cchar"]

proc resolve*(E: Emitter, t: CType): CType {.role: parser.} =
  ## The type behind the typedefs.
  result = t
  for d in 0 .. 40:
    if result.kind != ckNamed: return
    result = E.typedefTarget(result.name)

proc isNumber(t: CType): bool {.role: parser.} =
  result = t.kind == ckEnum or (t.kind == ckBase and t.name in safeBases)

proc publicInt(t: CType): bool {.role: parser.} =
  ## Counts are asked for as Nim `int` and checked while narrowing.
  result = t.kind == ckBase and t.name in ["cint", "csize_t"]

proc handleName(E: var Emitter, C: Contract, o: OwnerFact, F: Table[string, Decl]): string {.role: parser.} =
  ## The C type an owner holds: what `create` gives back or writes last.
  let d = F[o.create]
  if o.create notin F: fail C.path & "(" & $o.line & "): the header has no " & o.create
  if d.typ.inner.kind in {ckPointer, ckNamed} and E.resolve(d.typ.inner).kind == ckPointer:
    return E.typeStr(d.typ.inner)
  for i in countdown(d.typ.params.high, 0):
    let p = d.typ.params[i].typ
    if p.kind == ckPointer and p.inner.kind in {ckNamed, ckPointer} and E.resolve(p.inner).kind == ckPointer:
      return E.typeStr(p.inner)
  fail C.path & "(" & $o.line & "): " & o.create & " neither returns nor writes a pointer"

proc guess(E: var Emitter, C: Contract, H: Table[string, string], p: CField, f: FnFact, index: int): ParamFact {.
    role: parser.} =
  ## Facts that need no contract: numbers, owners, and counts of arrays.
  let typ = E.typeStr(p.typ)
  for name, q in f.params:
    if q.count == p.name and p.name.len > 0: return ParamFact(role: prLength)
  if E.resolve(p.typ).isNumber: return ParamFact(role: prPlain)
  for name, h in H:
    if h == typ: return ParamFact(role: prBorrow, owner: name)
  let where = (if f.line > 0: C.path & "(" & $f.line & "): " else: "")
  fail where & f.cName & " needs a word for parameter '" & (if p.name.len > 0: p.name else: $index) & "' (" & typ & ")"

proc arrayParam(E: var Emitter, K: var Call, p: CField, q: ParamFact, n, inner: string) {.role: parser.} =
  ## in[n] / out[n] / inout[n]
  var
    fixed: bool = q.count[0] in Digits
    size: string = (if fixed: "array[" & q.count & ", " & inner & "]" else: "openArray[" & inner & "]")
    isVar: bool = q.role != prIn
    empty: string = clean(p.name) & "Empty"
  if fixed and q.role == prOut:
    K.outs.add (n, size)
    K.before.add "var " & n & ": " & size
    K.args.add "addr " & n & "[0]"
    return
  K.params.add n & ": " & (if isVar: "var " else: "") & size
  if fixed: K.args.add (if isVar: "addr " else: "unsafeAddr ") & n & "[0]"
  else:
    K.before.add "var " & empty & ": " & inner
    K.args.add "(if " & n & ".len == 0: addr " & empty & " else: " & (if isVar: "addr " else: "unsafeAddr ") & n & "[0])"
  if q.align > 0:
    K.before.add (if fixed: "" else: "if " & n & ".len > 0: ") & "bindrAligned(unsafeAddr " & n & "[0], " & $q.align & ", " & n.escape & ")"

proc one(E: var Emitter, K: var Call, C: Contract, f: FnFact, p: CField, q: ParamFact, i: int) {.role: parser.} =
  ## Adds one C parameter to the wrapper.
  var
    n: string = "arg" & $i
    typ: string = E.typeStr(p.typ)
    r: CType = E.resolve(p.typ)
    inner: string = ""
    A: seq[string] = @[]
  if p.name.len > 0: n = argName(p.name)
  if r.kind == ckPointer:
    inner = E.typeStr(r.inner)
    if inner == "void" : inner = "byte"
    if inner == "cchar": inner = "char"
    if q.role in {prIn, prOut, prInOut, prOutOne, prList}: E.publish(r.inner)
  if q.role in {prIn, prOut, prInOut, prOutOne, prList, prText} and r.kind != ckPointer:
    fail C.path & "(" & $f.line & "): '" & p.name & "' of " & f.cName & " is no pointer"
  case q.role
  of prPlain:
    if not r.isNumber: fail C.path & "(" & $f.line & "): '" & p.name & "' of " & f.cName & " is a pointer, not a number"
    if r.publicInt:
      K.params.add n & ": int"
      K.before.add "bindrFits(" & typ & ", " & n & ", " & n.escape & ")"
      if r.name == "csize_t": K.before.add "if " & n & " < 0: raise newException(ValueError, " & (n & " is negative").escape & ")"
      K.args.add typ & "(" & n & ")"
    else:
      K.params.add n & ": " & typ
      K.args.add n
  of prIn, prOut, prInOut:
    if q.count.len == 0:
      K.params.add n & ": " & (if q.role == prInOut: "var " else: "") & inner
      K.args.add (if q.role == prInOut: "addr " else: "unsafeAddr ") & n
    else: E.arrayParam(K, p, q, n, inner)
  of prOutOne:
    K.outs.add (n, inner)
    K.before.add "var " & n & ": " & inner
    K.args.add "addr " & n
  of prText:
    K.params.add n & ": string"
    K.before.add "if '\\0' in " & n & ": raise newException(ValueError, " & (n & " holds a zero character").escape & ")"
    K.args.add (if typ == "cstring": "cstring(" & n & ")" else: "cast[" & typ & "](cstring(" & n & "))")
  of prBorrow, prExclusive:
    if q.owner notin C.owners: fail C.path & "(" & $f.line & "): unknown owner " & q.owner
    K.params.add n & ": " & (if q.role == prExclusive: "var " else: "") & q.owner
    K.args.add "bindrRaw(" & n & ")"
  of prTake:
    K.params.add n & ": sink " & q.owner
    K.late.add "let bindrTaken" & $i & " = bindrTake(" & n & ")"
    K.args.add "bindrTaken" & $i
  of prHandle:
    K.params.add n & ": " & typ
    K.args.add n
  of prNil: K.args.add "nil"
  of prList:
    K.outs.add (n, "seq[" & inner & "]")
    K.before.add "var " & n & ": seq[" & inner & "]"
    K.args.add "(if " & n & ".len == 0: nil else: addr " & n & "[0])"
  of prLength:
    for name, x in f.params:
      if x.count == p.name and x.role in {prIn, prOut, prInOut}: A.add argName(name) & ".len"
      if x.count == p.name and x.role == prList:
        K.before.add "var " & n & ": " & inner
        K.args.add "addr " & n
        return
    for j in 1 ..< A.len: K.before.add "bindrSame(" & A[0] & ", " & A[j] & ", " & (A[0] & " and " & A[j]).escape & ")"
    K.before.add "bindrFits(" & typ & ", " & A[0] & ", \"length\")"
    K.args.add typ & "(" & A[0] & ")"

proc listLoop(f: FnFact, native: string, args: seq[string], checked: bool): seq[string] {.role: parser.} =
  ## Ask for the count, make room, fetch. The number may grow in between (a
  ## screen is plugged in): then the whole question is asked again.
  var
    items, count: string = ""
    call: string = (if checked: "bindrStatus = " else: "") & native & "(" & args.join(", ") & ")"
  for name, q in f.params:
    if q.role == prList:
      items = argName(name)
      count = argName(q.count)
  result = @["for bindrTry in 0 .. 8:",
    "  if bindrTry == 8: raise newException(ValueError, \"the list keeps changing\")",
    "  " & items & ".setLen 0",
    "  " & call]
  if checked: result.add "  if int(bindrStatus) < 0: break"
  result.add ["  " & items & ".setLen int(" & count & ")", "  if " & count & " == 0: break", "  " & call]
  if checked: result.add ["  if int(bindrStatus) < 0: break", "  if int(bindrStatus) > 0: continue"]
  result.add ["  " & items & ".setLen min(" & items & ".len, int(" & count & "))", "  break"]

proc finish(E: var Emitter, C: Contract, d: Decl, f: FnFact, K: var Call, native: string): string {.role: parser.} =
  ## Puts the wrapper together: checks, the guarded call, the outcome.
  var
    call: string = native & "(" & K.args.join(", ") & ")"
    ret: string = (if d.typ.inner.kind == ckVoid: "" else: E.typeStr(d.typ.inner))
    r: CType = E.resolve(d.typ.inner)
    body: seq[string] = K.before & K.late
    guard: seq[string] = @[]
    rule: ThreadRule = (if f.hasThreads: f.threads else: C.threads)
    hasList: bool = false
    res: ResultRole = f.result
    outcome: string = ""
  for name, q in f.params: hasList = hasList or q.role == prList
  if ret.len > 0 and res == rrValue and not r.isNumber:
    fail (if f.line > 0: C.path & "(" & $f.line & "): " else: "") & f.cName & " returns a pointer (" & ret & "): say what it is"
  if ret.len > 0: body.add "var bindrStatus: " & ret
  if hasList: guard = listLoop(f, native, K.args, ret.len > 0)
  else: guard = @[(if ret.len > 0: "bindrStatus = " else: "") & call]
  if rule == trAny and C.threads != trAny: body.add guard
  elif rule == C.threads:
    body.add "bindrCallGuard:"
    for g in guard: body.add "  " & g
  else: fail C.path & "(" & $f.line & "): a function may only be freer than the library (threads any)"
  case res
  of rrZero: body.add "if int(bindrStatus) != 0: bindrFail(" & f.cName.escape & ", int(bindrStatus))"
  of rrPositive:
    body.add "if int(bindrStatus) < 0: bindrFail(" & f.cName.escape & ", int(bindrStatus))"
    K.outs.insert ("status", ret)
  of rrNonNil: body.add "if bindrStatus == nil: bindrFail(" & f.cName.escape & ", 0)"
  of rrTrueIfZero:
    body.add "let bindrTruth = int(bindrStatus) == 0"
    K.outs.insert ("ok", "bool")
  of rrText:
    body.add "let bindrText = (if bindrStatus == nil: \"\" else: $cast[cstring](bindrStatus))"
    K.outs.insert ("text", "string")
  of rrOwn: K.outs.insert ("owner", f.resultOwner)
  of rrValue:
    if ret.len > 0: K.outs.insert ("value", (if r.publicInt and r.name == "cint": "int" else: ret))
  of rrIgnore: discard
  proc outValue(o: Out): string =
    case o.name
    of "status": "bindrStatus"
    of "ok": "bindrTruth"
    of "text": "bindrText"
    of "value": (if o.typ == "int": "int(bindrStatus)" else: "bindrStatus")
    of "owner": "bindrWrap" & o.typ & "(bindrStatus, nil)"
    else: (if o.typ.startsWith("seq["): "move(" & o.name & ")" else: o.name)
  if K.outs.len == 1:
    outcome = ": " & K.outs[0].typ
    body.add "result = " & outValue(K.outs[0])
  elif K.outs.len > 1:
    var T, V: seq[string] = @[]
    for o in K.outs:
      T.add o.name & ": " & o.typ
      V.add outValue(o)
    outcome = ": tuple[" & T.join(", ") & "]"
    body.add "result = (" & V.join(", ") & ")"
  if body.len == 0: body.add "discard"
  result = "proc " & quoted(f.nimName) & "*(" & K.params.join("; ") & ")" & outcome & " =\n  " & body.join("\n  ") & "\n"

proc wrap(E: var Emitter, C: Contract, H: Table[string, string], d: Decl, fact: FnFact): string {.role: orchestrator.} =
  var
    f: FnFact = fact
    K: Call = Call()
  for name in f.params.keys:
    var seen = false
    for p in d.typ.params: seen = seen or p.name == name
    if not seen: fail C.path & "(" & $f.line & "): " & f.cName & " has no parameter '" & name & "' in this header"
  if d.typ.variadic: fail C.path & "(" & $f.line & "): " & f.cName & " takes any number of arguments; wrap it in the nim: part"
  for i, p in d.typ.params:
    let q = (if p.name in f.params: f.params[p.name] else: E.guess(C, H, p, f, i))
    E.one(K, C, f, p, q, i)
  result = E.finish(C, d, f, K, E.book.give("f", d.name, "F"))

proc constructor(E: var Emitter, C: Contract, H: Table[string, string], o: OwnerFact, F: Table[string, Decl],
                 create: string): string {.role: parser.} =
  ## `newX`: calls one create function and wraps what it made.
  var
    n: string = o.name
    h: string = H[n]
    typ: string = ""
    d: Decl = F[create]
    K: Call = Call()
    f: FnFact = C.fns.getOrDefault(create, FnFact(cName: create, line: o.line))
    returns: bool = false
  returns = E.typeStr(d.typ.inner) == h
  if f.nimName.len == 0 or f.nimName == f.cName: f.nimName = "new" & n
  for i, p in d.typ.params:
    typ = E.typeStr(p.typ)
    if not returns and typ == "ptr " & h and p.name notin f.params:
      K.before.add "var bindrMade: " & h
      K.args.add "addr bindrMade"
    elif o.parent.len > 0 and typ == H[o.parent]:
      K.params.add "parent: " & o.parent
      K.args.add "bindrRaw(parent)"
    else:
      let q = (if p.name in f.params: f.params[p.name] else: E.guess(C, H, p, f, i))
      E.one(K, C, f, p, q, i)
  if o.parent.len > 0 and "parent: " & o.parent notin K.params: K.params.insert "parent: " & o.parent
  let parentCell = (if o.parent.len > 0: "parent.cell" else: "nil")
  result.add "proc " & f.nimName & "*(" & K.params.join("; ") & "): " & n & " =\n"
  for b in K.before & K.late: result.add "  " & b & "\n"
  if returns: result.add "  var bindrMade: " & h & "\n"
  let call = E.book.give("f", create, "F") & "(" & K.args.join(", ") & ")"
  if returns: result.add "  bindrCallGuard: bindrMade = " & call & "\n"
  elif d.typ.inner.kind == ckVoid: result.add "  bindrCallGuard: " & call & "\n"
  else:
    result.add "  var bindrStatus: " & E.typeStr(d.typ.inner) & "\n  bindrCallGuard: bindrStatus = " & call & "\n" &
      "  if int(bindrStatus) != 0: bindrFail(" & create.escape & ", int(bindrStatus))\n"
  result.add "  result = bindrWrap" & n & "(bindrMade, " & parentCell & ")\n"

proc ownerCode(E: var Emitter, C: Contract, H: Table[string, string], o: OwnerFact, F: Table[string, Decl]): string {.
    role: parser.} =
  ## The type, its cleanup, and `newX`.
  var
    A: seq[string] = @[]
    n: string = o.name
    h: string = H[n]
    typ: string = ""
  if o.release notin F: fail C.path & "(" & $o.line & "): the header has no " & o.release
  for p in F[o.release].typ.params:
    typ = E.typeStr(p.typ)
    if typ == h: A.add "cast[" & h & "](handle)"
    elif o.parent.len > 0 and typ == H[o.parent]: A.add "cast[" & typ & "](parent)"
    elif E.resolve(p.typ).kind == ckPointer: A.add "nil"
    else: fail C.path & "(" & $o.line & "): " & o.release & " wants more than the handle"
  result = "type " & n & "* = object\n  cell: ptr BindrCell\n" &
    "proc `=destroy`*(x: " & n & ") = bindrDrop(x.cell)\n" &
    "proc `=copy`*(d: var " & n & ", s: " & n & ") {.error: \"" & n & " has one owner: use move()\".}\n" &
    "proc `=wasMoved`*(x: var " & n & ") = x.cell = nil\n" &
    "proc isNil*(x: " & n & "): bool = x.cell == nil\n" &
    "proc bindrRaw(x: " & n & "): " & h & " {.inline.} = cast[" & h & "](bindrHandle(x.cell, " & n.escape & "))\n" &
    "proc unsafeHandle*(x: " & n & "): " & h & " = bindrRaw(x)\n  ## The bare C handle. Nothing keeps it alive but `x`.\n" &
    "proc bindrRelease" & n & "(parent, handle: uint64) {.nimcall, gcsafe, raises: [].} =\n  " &
    (if F[o.release].typ.inner.kind != ckVoid: "discard " else: "") & E.book.give("f", o.release, "F") & "(" & A.join(", ") & ")\n" &
    "proc bindrTake(x: sink " & n & "): " & h & " =\n  ## The C side owns it from here on.\n  result = bindrRaw(x)\n" &
    "  x.cell.release = proc(parent, handle: uint64) {.nimcall, gcsafe, raises: [].} = discard\n" &
    "proc bindrWrap" & n & "(h: " & h & ", parent: ptr BindrCell): " & n & " =\n" &
    "  if h == nil: bindrFail(" & o.create.escape & ", 0)\n" &
    "  result.cell = bindrAdopt(cast[uint64](h), parent, bindrRelease" & n & ")\n"
  for c in o.create & o.more: result.add E.constructor(C, H, o, F, c)

proc onlyNumbers(E: Emitter, d: Decl): bool {.role: parser.} =
  ## Safe without a contract: nothing in the prototype is a pointer.
  result = not d.typ.variadic and not d.typ.unknown and (d.typ.inner.kind == ckVoid or E.resolve(d.typ.inner).isNumber)
  for p in d.typ.params: result = result and E.resolve(p.typ).isNumber and p.name.len > 0

proc hideRaw*(E: var Emitter, C: Contract, F: seq[Decl]) {.role: truthBuilder.} =
  ## A wrapper that keeps the C name needs the bare function to step aside.
  var makers: seq[string] = @[]
  for name, o in C.owners: makers.add o.create & o.more & @[o.release]
  for d in F:
    if d.name in makers: continue
    if d.name in C.fns and C.fns[d.name].nimName != d.name: continue
    if d.name notin C.fns and (C.open or not E.onlyNumbers(d)): continue
    E.book.rename("f", d.name, "bindrC_" & clean(d.name))

proc safeBlock*(E: var Emitter, C: Contract, F: seq[Decl]): tuple[code: string, left: seq[string]] {.role: orchestrator.} =
  ## left: functions that stay private because nobody described them.
  var
    byName: Table[string, Decl] = initTable[string, Decl]()
    H: Table[string, string] = initTable[string, string]()
    used: seq[string] = @[]
  for d in F: byName[d.name] = d
  for name, o in C.owners:
    for c in o.create & o.more:
      if c notin byName: fail C.path & "(" & $o.line & "): the header has no " & c
    H[name] = E.handleName(C, o, byName)
    used.add o.create & o.more & @[o.release]
  for name, f in C.fns:
    if name notin byName: fail C.path & "(" & $f.line & "): the header has no " & name
  result.code = ownersInc & "\n" & guards[C.threads] & "\n"
  for name, o in C.owners: result.code.add E.ownerCode(C, H, o, byName) & "\n"
  for d in F:
    if d.name in used: continue
    if d.name in C.fns: result.code.add E.wrap(C, H, d, C.fns[d.name]) & "\n"
    elif not C.open and E.onlyNumbers(d): result.code.add E.wrap(C, H, d, FnFact(cName: d.name, nimName: E.book.give("w", d.name, "F"))) & "\n"
    else: result.left.add d.name
