## ---------------------------------------------------------------------------
## cparse <- C declarations -> a Unit
## ---------------------------------------------------------------------------
##
## C writes a type around its name, from the inside out:
##
##   int (*handler)(void *data, int n)
##   ├─┘  │└──┬──┘ └───────┬────────┘
##   │    │   name         3. ... taking (data, n)
##   │    2. a pointer to a function ...
##   4. ... that gives an int
##
## `declarator` follows that order: it collects the layers around the name and
## wraps them round the base type afterwards.
##
## The text may be damaged on purpose. Every loop here stops at the end of the
## tokens, nesting has a limit, and a declaration that is not understood is
## skipped to its `;` and listed. It is never guessed.

import std/[strutils, sequtils, tables, sets]
import ../types
import ../level1/constexpr
import runePragmas

type
  Specs* {.role: preparedData.} = object
    typ*: CType
    typedefd*, inlined*, isStatic*, isExtern*, isConst*, isVolatile*, isAuto*, isRegister*: bool
    vector*: int

  Attrs* = object
    counted*: string
    mode*: int             ## mode(byte): the width in bytes, whatever the type says
    packed*, forbidden*, noReturn*, used*: bool
    always*, never*: bool                 ## always_inline, noinline
    windows*: bool                        ## ms_abi: belongs to the function type, see `calledAsWindows`
    carried*: seq[string]                 ## attributes handed on as they were written
    gnuInline*: bool                      ## `inline` means what it meant before 1999, see `onlyCopies` in cbody.nim
    align*, vector*: int
    cleanup*, section*, label*, alias*: string    ## label: __asm__("name"), the real name of a function
    weak*: bool

  ## Hooks: what only the reader of function bodies can answer (level3/cbody.nim).
  ## Without them this file reads headers, and refuses or skips these places.
  Hooks* {.role: configurator.} = object
    typeOf*: proc(S: var Parser): CType                       ## at the `(` behind typeof
    constant*: proc(S: var Parser): ConstValue                ## a constant expression
    isType*: proc(S: Parser, name: string): bool              ## or a variable of that name?
    global*: proc(S: var Parser, f: CField, sp: Specs, a: Attrs)  ## a variable, at `=` or behind it
    function*: proc(S: var Parser, f: CField, sp: Specs, a: Attrs) ## a function, at its `{` or behind it

  Place* {.role: preparedData.} = object
    ## byte: where the field starts. bit: first bit inside that byte, for bit fields.
    byte*, bit*: int

  Layout* = tuple[P: seq[Place], size, align: int]
  Layouts* {.role: memory.} = ref Table[string, Layout]

  Parser* {.role: truthState.} = object
    T*: seq[Token]
    p*: int
    U*: Unit
    typedefs*: Table[string, CType]
    inRows*: HashSet[string]        ## tags of which there are arrays: `struct cqe row[2]`
    inBody*: bool                   ## inside of a function: a struct written here may repeat a name
    tags*: Table[string, string]    ## struct tag -> the name it got in this function
    steps*: Table[string, int]      ## a typedef with `aligned(4)` of its own: it may raise or lower the step
    index*: Table[string, int]      ## "kind name" -> place in U.decls
    layouts*: Layouts               ## struct tag -> where its fields stand; worked out once (clayout.nim)
    anon*: int
    anons*: Table[string, int]   ## how many unnamed structs each place has so far
    depth*: int
    macros: OrderedTable[string, Macro]
    lastAttrs*: Attrs
    H*: Hooks
    ctx*: RootRef                   ## what the hooks remember

  Refused* = object of CatchableError

const
  modes = {"QI": 1, "byte": 1, "HI": 2, "SI": 4, "DI": 8, "TI": 16}.toTable     ## and word, pointer: `wordBytes`
  maxNesting = 400
  qualifiers* = ["const", "volatile", "restrict", "__restrict", "__restrict__", "__const",
    "register", "auto", "__volatile__", "_Atomic", "__extension__", "_Nonnull", "_Nullable",
    "__inline", "__inline__", "inline", "extern", "static", "_Noreturn", "__signed__",
    "_Thread_local", "__thread", "constexpr"]
  baseWords* = ["void", "char", "short", "int", "long", "float", "double", "signed", "unsigned",
    "_Bool", "bool", "__int128", "_Float16", "__int64", "_Complex", "__float128"]
  ## Typedefs whose meaning Nim already has a word for.
  wellKnown = {"size_t": "csize_t", "ssize_t": "int", "int8_t": "int8", "int16_t": "int16",
    "int32_t": "int32", "int64_t": "int64", "uint8_t": "uint8", "uint16_t": "uint16",
    "uint32_t": "uint32", "uint64_t": "uint64", "uintptr_t": "uint", "intptr_t": "int",
    "ptrdiff_t": "int", "wchar_t": "bindrWchar", "off_t": "int64", "FILE": "File0",
    "__u8": "uint8", "__u16": "uint16", "__u32": "uint32", "__u64": "uint64",
    "__s8": "int8", "__s16": "int16", "__s32": "int32", "__s64": "int64"}.toTable

var
  ## Two things the switches of the C compiler decide. Set before reading.
  wordBytes*: int = 8       ## bytes of an address and of `long`: 8, or 4 for gcc -m32 and -m16
  strictRows*: bool         ## -fstrict-flex-arrays=3: `char a[0]` has no room at all, only `char a[]` is open
  charSigned*: bool         ## without -funsigned-char: a plain char below zero stays below zero

proc refuse*(m: string) {.noreturn.} = raise newException(Refused, m)

proc tok*(S: Parser): Token {.inline.} = S.T[min(S.p, S.T.high)]
proc ahead*(S: Parser, n: int): Token {.inline.} = S.T[min(S.p + n, S.T.high)]
proc isAt*(S: Parser, s: string): bool {.inline.} = S.tok.text == s and S.tok.kind in {tkPunct, tkIdent}

proc accept*(S: var Parser, s: string): bool =
  result = S.isAt(s)
  if result: inc S.p

proc expect*(S: var Parser, s: string) =
  if not S.accept(s): refuse("expected '" & s & "' but found '" & S.tok.text & "'")

proc skipBalanced*(S: var Parser, open, close: string) {.role: parser.} =
  ## Steps over `( ... )` or `{ ... }`, brackets inside included.
  var
    n: int = 0
  while S.tok.kind != tkEnd:
    if S.isAt(open): inc n
    elif S.isAt(close): dec n
    inc S.p
    if n <= 0: return
  refuse("no closing " & close)

proc evalUntil(S: var Parser, stops: openArray[string]): ConstValue {.role: parser.} =
  ## The constant expression up to one of `stops` (not consumed).
  var
    n: int = 0
    start: int = S.p
  if S.H.constant != nil: return S.H.constant(S)
  while S.tok.kind != tkEnd:
    if n == 0 and S.tok.kind == tkPunct and S.tok.text in stops: break
    if S.tok.text in ["(", "[", "{"]: inc n
    if S.tok.text in [")", "]", "}"]: dec n
    if n < 0: break
    inc S.p
  let P = addr S.U.consts
  result = evaluate(S.T[start ..< S.p], proc(name: string): ConstValue = P[].getOrDefault(name))

proc alignment(S: var Parser, at: int): int {.role: parser.} =
  ## The number in aligned(n), which may be a whole expression; without one: the most.
  let back = S.p
  if S.T[at].text != "(": return 16
  if S.H.constant == nil:
    return (if S.T[at + 1].kind == tkNumber: int(evaluate(@[S.T[at + 1]], nil).i) else: 0)
  S.p = at + 1
  result = int(S.H.constant(S).i)
  S.p = back

proc widthOf(mode: string): int {.role: parser.} =
  ## __attribute__((mode(DI))): a whole number of that many bytes
  result = (if mode in ["word", "pointer"]: wordBytes else: modes.getOrDefault(mode))

proc inBrackets(S: Parser, at: int): string {.role: parser.} =
  ## `("sse2")`, as it was written; nothing when no bracket opens there.
  var
    n: int = 0
    i: int = at
  if S.T[at].text != "(": return ""
  while i < S.T.high:
    if S.T[i].text == "(": inc n
    elif S.T[i].text == ")": dec n
    ## `unsigned long` are two words, and stay two
    if S.T[i].kind == tkIdent and S.T[i - 1].kind == tkIdent: result.add " "
    result.add S.T[i].text
    inc i
    if n == 0: return

proc attributes*(S: var Parser) {.role: parser.} =
  ## __attribute__((packed, aligned(16), vector_size(16))), __asm__("x"), _Alignas(8)
  var
    start: int = 0
    n: int = 0
    before: Attrs = Attrs()      ## working out a size reads types, and they bring attributes of their own
  while true:
    if S.isAt("__attribute__") or S.isAt("__attribute") or S.isAt("__declspec") or S.isAt("_Alignas") or S.isAt("alignas"):
      let alignas = S.tok.text in ["_Alignas", "alignas"]
      inc S.p
      start = S.p
      S.skipBalanced("(", ")")
      if alignas:
        before = S.lastAttrs
        n = S.alignment(start)
        S.lastAttrs = before
        S.lastAttrs.align = n
      for i in start ..< S.p:
        case S.T[i].text.strip(chars = {'_'})
        of "packed": S.lastAttrs.packed = true
        of "error": S.lastAttrs.forbidden = true
        of "alias": S.lastAttrs.alias = textOf(S.T[i + 2].text)
        of "always_inline": S.lastAttrs.always = true
        of "noinline": S.lastAttrs.never = true
        # nothing the reader acts on, but the machine code is another one without them
        of "no_instrument_function", "no_stack_protector", "target", "optimize", "noclone", "zero_call_used_regs",
            "patchable_function_entry", "nocf_check", "indirect_branch", "function_return", "regparm", "visibility",
            "cold", "hot", "alloc_size", "noipa", "flatten", "returns_twice", "preserve_most", "no_callee_saved_registers", "no_caller_saved_registers":
          S.lastAttrs.carried.add S.T[i].text & S.inBrackets(i + 1)
        of "malloc", "const", "pure", "assume_aligned":
          ## malloc(free, 1) names another routine, which may not stand above this one
          if S.T[i].text.strip(chars = {'_'}) != "malloc" or S.T[i + 1].text != "(": S.lastAttrs.carried.add S.T[i].text & S.inBrackets(i + 1)
        of "ms_abi": S.lastAttrs.windows = true
        of "gnu_inline": S.lastAttrs.gnuInline = true
        of "noreturn": S.lastAttrs.noReturn = true
        of "weak": S.lastAttrs.weak = true
        of "section":
          var k = i + 2
          S.lastAttrs.section = ""
          while S.T[i + 1].text == "(" and S.T[k].kind == tkString:
            S.lastAttrs.section.add textOf(S.T[k].text)
            inc k
        of "cleanup": S.lastAttrs.cleanup = S.T[i + 2].text
        of "aligned":
          before = S.lastAttrs
          n = S.alignment(i + 1)
          S.lastAttrs = before
          S.lastAttrs.align = max(S.lastAttrs.align, n)
        of "used": S.lastAttrs.used = true
        of "counted_by":
          if S.T[i + 1].text == "(": S.lastAttrs.counted = S.T[i + 2].text
        of "mode":
          if S.T[i + 1].text == "(": S.lastAttrs.mode = widthOf(S.T[i + 2].text.replace("_", ""))
        of "vector_size":
          if S.T[i + 1].text == "(" and S.T[i + 2].kind == tkNumber:
            S.lastAttrs.vector = int(evaluate(@[S.T[i + 2]], nil).i)
        else: discard
    elif S.isAt("__asm__") or S.isAt("asm") or S.isAt("__asm"):
      inc S.p
      S.lastAttrs.label = ""
      for i in S.p + 1 .. S.T.high:
        if S.T[i].kind != tkString: break
        S.lastAttrs.label.add textOf(S.T[i].text)
      S.skipBalanced("(", ")")
    else: return

proc declSpecs*(S: var Parser, hint: string): Specs
proc declarator*(S: var Parser, base: CType): CField

proc baseType(W: seq[string]): CType {.role: parser.} =
  ## `unsigned long long int` -> culonglong
  var
    longs: int = sequtils.count(W, "long")
    u: bool = "unsigned" in W
  if "void" in W: return CType(kind: ckVoid)
  if "_Bool" in W or "bool" in W: return base("bool")
  if "float" in W: return base("cfloat")
  if "double" in W:
    if longs > 0: refuse("long double has no Nim type")
    return base("cdouble")
  if "__int128" in W: return base(if u: "uint128" else: "int128")
  for w in ["_Float16", "_Complex", "__float128"]:
    if w in W: refuse(w & " has no Nim type")
  if "char" in W: return base(if u: "uint8" elif "signed" in W: "int8" else: "cchar")
  if "short" in W: return base(if u: "cushort" else: "cshort")
  if longs >= 2 or "__int64" in W: return base(if u: "culonglong" else: "clonglong")
  if longs == 1: return base(if u: "culong" else: "clong")
  result = base(if u: "cuint" else: "cint")

proc addField(S: var Parser, D: var Decl, f: CField, owner: string) {.role: truthBuilder.} =
  ## Unnamed struct members are kept as `anon0`, so no offset is lost.
  var
    t: CField = f
  if t.name.len == 0 and t.bits == 0: t.name = "anon" & $D.fields.len
  if t.name.len == 0:
    if S.H.constant == nil: refuse("unnamed bit field in " & owner)
    t.name = "pad" & $D.fields.len
  D.fields.add t

proc recordBody(S: var Parser, D: var Decl) {.role: parser.} =
  ## { int a, *b; unsigned c : 3; struct { ... } d; }
  var
    sp: Specs = Specs()
    f: CField = CField()
    v: ConstValue = ConstValue()
  S.expect("{")
  while not S.accept("}"):
    if S.tok.kind == tkEnd: refuse("struct without an end")
    if S.accept(";"): continue
    if S.isAt("_Static_assert"):
      inc S.p
      S.skipBalanced("(", ")")       ## a `;` may stand inside of it
      S.expect(";")
      continue
    S.lastAttrs = Attrs()
    sp = S.declSpecs(D.name & "_")
    if S.isAt(";"):
      if sp.typ.kind != ckEnum: addField(S, D, CField(typ: sp.typ, align: S.lastAttrs.align), D.name)
    while not S.isAt(";"):
      f = (if S.isAt(":"): CField(typ: sp.typ) else: S.declarator(sp.typ))
      if S.accept(":"):
        v = S.evalUntil([",", ";"])
        if v.kind in {cvInt, cvUint} and v.i == 0 and f.name.len == 0 and S.H.constant != nil:
          ## `int : 0;` says: the next bit field starts a new number
          D.fields.add CField(typ: sp.typ, bits: -1, name: "pad" & $D.fields.len)
          if not S.accept(","): break
          continue
        if v.kind notin {cvInt, cvUint} or v.i < 1: refuse("bit field width in " & D.name)
        f.bits = int(v.i)
      S.attributes()
      f.align = S.lastAttrs.align
      f.packed = S.lastAttrs.packed
      f.counted = S.lastAttrs.counted
      addField(S, D, f, D.name)
      if not S.accept(","): break
    S.expect(";")

proc tagHere(S: var Parser, tag: string, kind: DeclKind): string {.role: parser.} =
  ## Two functions may both hold a `struct rec {..}` with other fields: the later one gets a name of its own.
  result = tag
  if not S.inBody: return
  let i = S.index.getOrDefault($kind & tag, -1)
  if S.isAt("{") and i >= 0 and S.U.decls[i].complete:
    inc S.anon
    S.tags[tag] = tag & "_in" & $S.anon
  result = S.tags.getOrDefault(tag, tag)

proc putDecl(S: var Parser, D: Decl) {.role: truthBuilder.} =
  ## Later, fuller knowledge of the same thing replaces the earlier one.
  var
    key: string = $D.kind & D.name
    i: int = S.index.getOrDefault(key, -1)
  if i < 0:
    S.index[key] = S.U.decls.len
    S.U.decls.add D
  elif D.kind != dkRecord or D.complete:
    ## what was worked out with the earlier knowledge may be wrong now
    if S.layouts != nil: S.layouts[].clear
    S.U.decls[i] = D

proc madeName(S: var Parser, hint: string): string {.role: parser.} =
  ## A struct without a name is called after the place it stands in, not after how many came
  ## before it: the same header then gives the same names in every file that reads it.
  ##   struct page { union { ... }; }       -> page_anon1
  ##   typedef struct { ... } seqlock_t;    -> seqlock_t_anon1
  var
    owner: string = hint
    i: int = S.p
    open: int = 0
  if owner.len == 0 and S.isAt("{"):
    while i < S.T.high:
      if S.T[i].text == "{": inc open
      elif S.T[i].text == "}": dec open
      inc i
      if open == 0: break
    while S.T[i].text in ["*", "const"]: inc i
    if S.T[i].kind == tkIdent and not S.T[i].text.startsWith("__attribute"): owner = S.T[i].text & "_"
  inc S.anons.mgetOrPut(owner, 0)
  result = owner & "anon" & $S.anons[owner]

proc recordSpec(S: var Parser, hint: string): CType {.role: parser.} =
  ## struct Tag { ... }   |   struct Tag   |   union { ... }
  var
    D: Decl = Decl(kind: dkRecord, isUnion: S.isAt("union"), wanted: S.tok.wanted)
    outer: Attrs = Attrs()
    before: Attrs = S.lastAttrs      ## words in front of `struct` belong to the variable, not to the type
  inc S.p
  S.lastAttrs = Attrs()
  S.attributes()
  outer = S.lastAttrs
  if S.tok.kind == tkIdent:
    D.name = S.tok.text
    inc S.p
  if D.name.len == 0:
    D.name = S.madeName(hint)
  else: D.name = S.tagHere(D.name, dkRecord)
  result = CType(kind: ckRecord, name: D.name, isUnion: D.isUnion)
  if not S.isAt("{"):
    putDecl(S, D)
    S.lastAttrs = before
    return
  D.pack = S.tok.pack
  inc S.depth
  if S.depth > maxNesting: refuse("nested too deeply")
  S.recordBody(D)
  dec S.depth
  S.lastAttrs = outer
  S.attributes()
  D.complete = true
  D.packed = S.lastAttrs.packed
  D.align = S.lastAttrs.align
  if before.section.len == 0: before.section = S.lastAttrs.section
  S.lastAttrs = before
  putDecl(S, D)

func sharedType(V: var seq[tuple[name: string, value: ConstValue]]) {.role: truthBuilder.} =
  ## enum { A = 16, B = 0xfe80000000000000 }   Every name is an int while every value fits into one. As soon as one value does not,
  ## ALL names get the type of the enum, A too:  x < A  then compares without a sign.
  var
    below, above, wide: bool = false
  for v in V:
    let isBig = v.value.kind == cvUint and v.value.i < 0
    below = below or (v.value.i < 0 and not isBig)
    above = above or isBig or v.value.i > int64(high(int32))
    wide = wide or isBig or v.value.i > int64(high(uint32)) or v.value.i < int64(low(int32))
  let needsMore = above or wide
  for v in V.mitems:
    v.value.kind = (if needsMore and not below: cvUint else: cvInt)
    v.value.bits = (if wide or (above and below): 64 else: 32)

proc enumSpec(S: var Parser, hint: string): CType {.role: parser.} =
  ## enum Tag { A, B = 4, C }
  var
    D: Decl = Decl(kind: dkEnum, wanted: S.tok.wanted)
    next: ConstValue = intConst(0)
    name: string = ""
    outer: Attrs = S.lastAttrs
  S.lastAttrs = Attrs()
  inc S.p
  S.attributes()
  if S.tok.kind == tkIdent:
    D.name = S.tok.text
    inc S.p
  if D.name.len == 0:
    D.name = S.madeName(hint)
  else: D.name = S.tagHere(D.name, dkEnum)
  result = CType(kind: ckEnum, name: D.name)
  if S.accept(":"): discard S.declSpecs("")
  if not S.accept("{"):
    S.lastAttrs = outer
    return
  while not S.accept("}"):
    if S.tok.kind != tkIdent: refuse("enum " & D.name & " at '" & S.tok.text & "'")
    name = S.tok.text
    inc S.p
    S.attributes()
    if S.accept("="): next = S.evalUntil([",", "}"])
    if next.kind notin {cvInt, cvUint}: refuse("value of " & name & " in enum " & D.name)
    D.values.add (name, next)
    S.U.consts[name] = next
    next.i += 1
    if not S.accept(",") and not S.isAt("}"): refuse("enum " & D.name)
  sharedType(D.values)
  for v in D.values: S.U.consts[v.name] = v.value
  D.complete = true
  S.attributes()
  D.packed = S.lastAttrs.packed
  D.bytes = S.lastAttrs.mode
  S.lastAttrs = outer
  putDecl(S, D)

proc declSpecs*(S: var Parser, hint: string): Specs =
  ## Everything before the first name: storage words, qualifiers and the type.
  var
    W: seq[string] = @[]
    t: string = ""
  while true:
    S.attributes()
    t = S.tok.text
    if S.tok.kind != tkIdent: break
    if t == "register": result.isRegister = true
    if t == "typedef": result.typedefd = true
    elif t in ["inline", "__inline", "__inline__"]: result.inlined = true
    elif t == "static": result.isStatic = true
    elif t == "extern": result.isExtern = true
    elif t in ["const", "__const"]: result.isConst = true
    elif t in ["volatile", "__volatile__"]: result.isVolatile = true
    elif t == "__auto_type" and S.H.typeOf != nil: result.isAuto = true
    elif t in qualifiers: discard
    elif t == "bool" and (W.len > 0 or result.typ != nil or S.H.isType != nil and not S.H.isType(S, t)):
      ## `bool` is a word of a header, not of C: `unsigned char bool[3]` is allowed
      break
    elif t in baseWords: W.add t
    elif t in ["struct", "union"]:
      if result.typ != nil or W.len > 0: break
      result.typ = S.recordSpec(hint)
      continue
    elif t == "enum":
      if result.typ != nil or W.len > 0: break
      result.typ = S.enumSpec(hint)
      continue
    elif t in ["__builtin_va_list", "va_list", "__gnuc_va_list"]:
      if result.typ != nil or W.len > 0: break
      result.typ = CType(kind: ckVaList)
    elif t in ["__typeof__", "typeof", "__typeof", "typeof_unqual", "__typeof_unqual__"]:
      if S.H.typeOf == nil: refuse("typeof")
      if result.typ != nil or W.len > 0: break
      inc S.p
      result.typ = S.H.typeOf(S)
      if "unqual" in t:
        result.typ.isConst = false
        result.typ.isVolatile = false
      continue
    elif result.typ == nil and W.len == 0 and not result.isAuto and t in S.typedefs and
        (S.H.isType == nil or S.H.isType(S, t)):
      result.typ = CType(kind: ckNamed, name: t)
    else: break
    inc S.p
  if result.isAuto: return
  if result.typ == nil:
    if W.len == 0: refuse("no type at '" & t & "'")
    result.typ = baseType(W)
  result.typ.isConst = result.isConst or result.typ.isConst
  result.typ.isVolatile = result.isVolatile or result.typ.isVolatile

proc paramList(S: var Parser): tuple[P: seq[CField], variadic, unknown: bool] {.role: parser.} =
  ## After the `(`: up to and including the `)`.
  var
    sp: Specs = Specs()
    f: CField = CField()
  if S.accept(")"):
    result.unknown = true
    return
  if S.isAt("void") and S.ahead(1).text == ")":
    S.p += 2
    return
  while true:
    if S.accept("..."):
      result.variadic = true
      break
    sp = S.declSpecs("param_")
    f = S.declarator(sp.typ)
    S.attributes()
    if S.H.typeOf != nil:
      ## `typedef struct entry list_t[]; int f(list_t a)`: an array behind a name is a pointer here too
      var t = f.typ
      for i in 0 .. 20:
        if t.kind == ckNamed and t.name in S.typedefs: t = S.typedefs[t.name]
      if t.kind in {ckArray, ckFunction}: f.typ = t
    case f.typ.kind
    of ckArray: f.typ = CType(kind: ckPointer, inner: f.typ.inner, count: f.typ.count)
    of ckFunction: f.typ = pointerTo(f.typ)
    else: discard
    result.P.add f
    if not S.accept(","): break
  S.expect(")")

proc isParamStart*(S: Parser): bool {.role: parser.} =
  ## Told apart after `(`: a parameter list, or a name in brackets.
  let t = S.ahead(1)
  result = t.text == ")" or t.text == "..." or (t.kind == tkIdent and
    (t.text in baseWords or t.text in ["struct", "union", "enum", "const", "void", "register", "volatile"] or
     (t.text in S.typedefs and (S.H.isType == nil or S.H.isType(S, t.text))) or
     t.text in ["va_list", "__builtin_va_list", "typeof", "__typeof__", "typeof_unqual"]))

proc calledAsWindows(S: Parser, t: CType): CType {.role: truthBuilder.} =
  ## The function type somewhere behind t gets the mark; t itself may be shared and stays as it is.
  var n: CType = t
  while n.kind == ckNamed and n.name in S.typedefs: n = S.typedefs[n.name]
  if n.kind notin {ckFunction, ckPointer, ckArray}: return t
  result = CType()
  result[] = n[]
  if n.kind == ckFunction: result.windows = true
  else: result.inner = S.calledAsWindows(n.inner)

proc declarator*(S: var Parser, base: CType): CField =
  ## Pointers in front, then the name (or a bracketed inner part), then [n] and (...).
  var
    t: CType = base
    innerStart: int = -1
    innerEnd: int = 0
    windows: bool = false
    counts: seq[int] = @[]
    v: ConstValue = ConstValue()
    P: tuple[P: seq[CField], variadic, unknown: bool] = (@[], false, false)
  inc S.depth
  defer: dec S.depth
  if S.depth > maxNesting: refuse("nested too deeply")
  S.attributes()
  while S.accept("*"):
    t = pointerTo(t)
    while S.tok.kind == tkIdent and S.tok.text in qualifiers:
      if S.tok.text == "const": t.isConst = true
      if S.tok.text in ["volatile", "__volatile__"]: t.isVolatile = true
      inc S.p
    S.attributes()
  if S.isAt("(") and not S.isParamStart():
    innerStart = S.p + 1
    S.skipBalanced("(", ")")
    innerEnd = S.p
  elif S.tok.kind == tkIdent and S.tok.text notin qualifiers:
    result.name = S.tok.text
    inc S.p
  S.attributes()
  if S.accept("("):
    windows = S.lastAttrs.windows
    S.lastAttrs.windows = false      ## it is not about what stands between these brackets
    P = S.paramList()
    S.lastAttrs.windows = windows
    t = CType(kind: ckFunction, inner: t, params: P.P, variadic: P.variadic, unknown: P.unknown)
  while S.accept("["):
    while S.tok.text in ["static", "const", "restrict", "__restrict"]: inc S.p
    if S.isAt("]"): counts.add -1
    else:
      v = S.evalUntil(["]"])
      if v.kind notin {cvInt, cvUint} or v.i < 0 or v.i > int64(high(int32)):
        refuse("array length of " & result.name)
      counts.add int(v.i)
    S.expect("]")
  for i in countdown(counts.high, 0):
    t = CType(kind: ckArray, inner: t, count: counts[i])
  S.attributes()
  if innerStart >= 0:
    let resume = S.p
    S.p = innerStart
    result = S.declarator(t)
    if S.p != innerEnd - 1: refuse("declaration in brackets")
    S.p = resume
  else:
    result.typ = t
  if S.lastAttrs.windows:
    result.typ = S.calledAsWindows(result.typ)
    S.lastAttrs.windows = false

proc widthType(t: CType, bytes: int): CType {.role: helper.} =
  ## `typedef int DItype __attribute__((mode(DI)))`: the sign of the type, the width of the mode
  const
    plain: array[5, string] = ["int8", "cshort", "cint", "clonglong", "int128"]
    above: array[5, string] = ["uint8", "cushort", "cuint", "culonglong", "uint128"]
  let i = (case bytes
    of 1: 0
    of 2: 1
    of 4: 2
    of 8: 3
    else: 4)
  if t.kind != ckBase: return t
  result = base(if t.name[0] in {'u'} or t.name in ["cuint", "cushort", "culong", "culonglong", "cuchar"]: above[i] else: plain[i])

proc vectorType(t: CType, bytes, align: int): CType {.role: helper.} =
  ## `typedef float __m128 __attribute__((vector_size(16)))`
  ## name: "1" when it may stand at any address, as __m128_u does; "" when at a multiple of its size
  result = CType(kind: ckVector, inner: t, count: bytes)
  if align in 1 ..< bytes: result.name = $align

proc external(S: var Parser) {.role: orchestrator.} =
  ## One declaration at file level.
  var
    sp: Specs = Specs()
    f: CField = CField()
    wanted: bool = S.tok.wanted
    D: Decl = Decl()
  S.lastAttrs = Attrs()
  if S.accept(";"): return
  if S.isAt("_Static_assert") or S.isAt("static_assert"):
    ## its condition may hold a `;` of its own: ({ ...; })
    inc S.p
    if S.isAt("("): S.skipBalanced("(", ")")
    while S.tok.kind != tkEnd and not S.accept(";"): inc S.p
    return
  if S.tok.text in ["asm", "__asm__", "__asm"]:
    ## machine code between the functions: handed on as text
    let start = S.p
    while S.tok.kind != tkEnd and not S.accept(";"): inc S.p
    if S.H.function != nil:
      S.U.asmTexts.add ""
      for i in start ..< S.p:
        if S.T[i].kind == tkString: S.U.asmTexts[^1].add textOf(S.T[i].text)
    return
  sp = S.declSpecs("")
  let specAttrs = S.lastAttrs
  while not S.isAt(";"):
    S.lastAttrs = specAttrs
    f = S.declarator(sp.typ)
    S.attributes()
    if S.lastAttrs.windows: f.typ = S.calledAsWindows(f.typ)
    if f.name.len == 0: refuse("declaration without a name")
    if sp.typedefd:
      if S.lastAttrs.vector > 0: f.typ = vectorType(f.typ, S.lastAttrs.vector, S.lastAttrs.align)
      if S.lastAttrs.mode > 0: f.typ = widthType(f.typ, S.lastAttrs.mode)
      if f.name in wellKnown and not (f.name == "wchar_t" and S.H.function != nil): f.typ = base(wellKnown[f.name])
      S.typedefs[f.name] = f.typ
      if S.lastAttrs.align > 0: S.steps[f.name] = S.lastAttrs.align
      putDecl(S, Decl(kind: dkTypedef, name: f.name, typ: f.typ, wanted: wanted))
    elif f.typ.kind == ckFunction:
      D = Decl(kind: dkFunction, name: f.name, typ: f.typ, wanted: wanted, inlined: sp.isStatic or sp.inlined)
      putDecl(S, D)
      if S.H.function != nil: S.H.function(S, f, sp, S.lastAttrs)
      if S.isAt("{"):
        S.skipBalanced("{", "}")
        return
      if S.T[S.p - 1].text == "}" and not S.isAt(";"): return
    elif S.H.global != nil: S.H.global(S, f, sp, S.lastAttrs)
    elif S.accept("="):
      let v = S.evalUntil([",", ";"])
      if v.kind != cvNone and (sp.isConst or f.typ.isConst):
        S.U.consts[f.name] = v
        if wanted: S.U.decls.add Decl(kind: dkConst, name: f.name, typ: f.typ, value: v, wanted: true)
    elif wanted:
      S.U.skipped.add f.name & ": a global variable"
    if not S.accept(","): break
  S.expect(";")

proc resync(S: var Parser, start: int) {.role: helper.} =
  ## After a declaration that was not understood: go to its end.
  var
    n: int = 0
    isBody: bool = false      ## `... ) {` opens a function; nothing follows its `}`
  S.p = start
  S.depth = 0
  while S.tok.kind != tkEnd:
    if S.isAt("{"):
      if n == 0: isBody = S.p > start and S.T[S.p - 1].text == ")"
      inc n
    if S.isAt("}"):
      dec n
      if n <= 0 and isBody:
        inc S.p
        return
      if n <= 0 and S.ahead(1).text != ";" and S.ahead(1).kind != tkIdent and S.ahead(1).text != "*":
        inc S.p
        return
    if S.isAt(";") and n <= 0:
      inc S.p
      return
    inc S.p

proc snippet(S: Parser, start: int): string {.role: helper.} =
  for i in start ..< min(S.T.high, start + 9): result.add S.T[i].text & " "

proc run*(S: var Parser, strict: bool) {.role: orchestrator.} =
  ## Reads every declaration of S.T. strict: a wanted one that is not understood stops the run.
  var
    start: int = 0
  if S.T.len == 0: S.T = @[Token(kind: tkEnd)]
  for n in ["__int128_t", "__uint128_t"]: S.typedefs[n] = base(n.strip(chars = {'_', 't'}))
  while S.tok.kind != tkEnd:
    start = S.p
    try:
      S.external()
    except Refused as e:
      if S.T[start].wanted:
        if strict: fail "not understood: " & S.snippet(start) & " (" & e.msg & ")"
        S.U.skipped.add S.snippet(start) & ": " & e.msg
      S.resync(start)
      if S.p == start: inc S.p

proc parseUnit*(T: seq[Token], M: OrderedTable[string, Macro], strict: bool): Unit {.role: orchestrator.} =
  ## The declarations and constants of a header.
  var
    S: Parser = Parser(T: T, macros: M, layouts: Layouts())
  S.run(strict)
  result = S.U
  for name, v in evaluateMacros(M, result.consts):
    result.decls.add Decl(kind: dkConst, name: name, value: v, wanted: true)
    result.consts[name] = v
