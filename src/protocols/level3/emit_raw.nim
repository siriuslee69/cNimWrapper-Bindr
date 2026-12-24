## ---------------------------------------------------------------------------
## emit_raw <- a Unit -> Nim declarations, one for one
## ---------------------------------------------------------------------------
##
##   C                                   Nim
##   ──────────────────────────────────  ─────────────────────────────────────
##   typedef struct VkBuffer_T *VkBuffer  VkBuffer* = ptr VkBuffer_T
##   struct { int a; float b[4]; }        object  a*: cint; b*: array[4, cfloat]
##   enum { A, B = 4 }                    const A = 0; B = 4   (type = cint/cuint)
##   void (*cb)(void *data)               proc(data: pointer) {.cdecl, gcsafe, raises: [].}
##   int printf(const char *, ...)        {.varargs.}
##
## A C enum is a number that may hold any value, also ones the header does not
## name. A Nim enum with such a value is undefined behaviour, so enums stay
## numbers here.
##
## A callback must be `gcsafe` and `raises: []`: the C library may call it from
## its own thread, and an exception cannot travel through C code.

import std/[os, strutils, tables, sets]
import ../types
import ../level0/names
import ../level1/preprocess
import runePragmas

type
  Emitter* {.role: truthState.} = object
    U*: Unit
    book*: NameBook
    typedefs, records, enums: Table[string, int]
    called: Table[string, string]  ## struct tag -> the first typedef that names it
    needed: OrderedSet[string]    ## "t:name", "s:tag": types to write
    queue: seq[string]
    exportAll*: bool
    public: HashSet[string]       ## plain structs a safe call hands to the user

const
  wcharAlias = "when defined(windows):\n  type bindrWchar = uint16\nelse:\n  type bindrWchar = int32"

proc initEmitter*(U: Unit, exportAll: bool): Emitter {.role: truthBuilder.} =
  ## Constants get their names first, then functions, then types: a type can
  ## take a `T` at its end, a constant or function would be hard to recognise.
  result = Emitter(U: U, exportAll: exportAll)
  for n in ["load", "File0", "bindrWchar"]: result.book.reserve(n)
  for i, d in U.decls:
    case d.kind
    of dkTypedef:
      result.typedefs[d.name] = i
      if d.typ.kind == ckRecord and d.typ.name notin result.called: result.called[d.typ.name] = d.name
    of dkRecord: result.records[d.name] = i
    of dkEnum:
      result.enums[d.name] = i
      if d.wanted:
        for v in d.values: discard result.book.give("c", v.name, "C")
    of dkConst: discard result.book.give("c", d.name, "C")
    of dkFunction: discard
  for d in U.decls:
    if d.kind == dkFunction and d.wanted: discard result.book.give("f", d.name, "F")

proc typedefTarget*(E: Emitter, name: string): CType {.role: parser.} =
  ## What a typedef stands for; an unknown one is an opaque pointer.
  result = (if name in E.typedefs: E.U.decls[E.typedefs[name]].typ else: CType(kind: ckVoid))

proc recordName*(E: var Emitter, tag: string): string {.role: parser.} =
  ## `typedef struct X {..} Y`: one Nim type, called Y.
  result = (if tag in E.called: E.book.give("t", E.called[tag], "T") else: E.book.give("s", tag, "S"))

proc hasBits*(E: Emitter, t: CType, depth: int = 0): bool {.role: parser.} =
  ## Bit fields: only the C compiler knows how large such a struct is.
  if depth > 40: return false
  case t.kind
  of ckNamed: result = E.hasBits(E.typedefTarget(t.name), depth + 1)
  of ckArray: result = E.hasBits(t.inner, depth + 1)
  of ckRecord:
    if t.name notin E.records: return false
    for f in E.U.decls[E.records[t.name]].fields:
      if f.bits > 0 or E.hasBits(f.typ, depth + 1): return true
  else: discard

proc star(E: Emitter): string = (if E.exportAll: "*" else: "")

proc plainData(E: Emitter, t: CType, depth: int = 0): bool {.role: parser.} =
  ## Numbers all the way down: no pointer that could dangle.
  if depth > 40: return false
  case t.kind
  of ckBase, ckEnum: result = true
  of ckNamed: result = E.plainData(E.typedefTarget(t.name), depth + 1)
  of ckArray: result = t.count >= 0 and E.plainData(t.inner, depth + 1)
  of ckRecord:
    if t.name notin E.records or not E.U.decls[E.records[t.name]].complete: return false
    result = true
    for f in E.U.decls[E.records[t.name]].fields: result = result and E.plainData(f.typ, depth + 1)
  else: result = false

proc publish*(E: var Emitter, t: CType) {.role: truthBuilder.} =
  ## A struct in a safe call becomes public when it is plain data.
  if not E.plainData(t): return
  case t.kind
  of ckNamed:
    E.public.incl "t:" & t.name
    E.publish(E.typedefTarget(t.name))
  of ckArray: E.publish(t.inner)
  of ckRecord:
    if E.public.containsOrIncl("s:" & t.name): return
    for f in E.U.decls[E.records[t.name]].fields: E.publish(f.typ)
  else: discard

proc starOf(E: Emitter, key: string): string = (if E.exportAll or key in E.public: "*" else: "")

proc need(E: var Emitter, key: string) {.role: truthBuilder.} =
  if key notin E.needed:
    E.needed.incl key
    E.queue.add key

proc enumBase(E: Emitter, name: string): string {.role: parser.} =
  ## The compiler picks `unsigned` unless one value is negative.
  result = "cuint"
  if name in E.enums:
    for v in E.U.decls[E.enums[name]].values:
      if v.value.kind == cvInt and v.value.i < 0: return "cint"
      if v.value.i > int64(high(uint32)): return "culonglong"

proc typeStr*(E: var Emitter, t: CType): string
proc callback(E: var Emitter, t: CType): string {.role: parser.} =
  var
    P: seq[string] = @[]
    ret: string = ""
  for i, p in t.params:
    P.add (if p.name.len > 0: argName(p.name) else: "a" & $i) & ": " & E.typeStr(p.typ)
  if t.inner.kind != ckVoid: ret = ": " & E.typeStr(t.inner)
  result = "proc(" & P.join(", ") & ")" & ret & " {.bindrCall, gcsafe, raises: []" &
    (if t.variadic: ", varargs" else: "") & ".}"

proc typeStr*(E: var Emitter, t: CType): string =
  ## The Nim spelling of a type; remembers which named types it uses.
  case t.kind
  of ckVoid: result = "void"
  of ckBase: result = t.name
  of ckVaList: result = "pointer"
  of ckNamed:
    if t.name notin E.typedefs: return "pointer"
    let d = E.U.decls[E.typedefs[t.name]]
    if d.typ.kind == ckBase and not d.wanted and d.typ.name notin ["cint", "cuint"]: return d.typ.name
    if d.typ.kind == ckVoid: return "void"
    E.need("t:" & t.name)
    result = E.book.give("t", t.name, "T")
  of ckRecord:
    E.need("s:" & t.name)
    result = E.recordName(t.name)
  of ckEnum: result = E.enumBase(t.name)
  of ckPointer:
    case t.inner.kind
    of ckVoid: result = "pointer"
    of ckFunction: result = E.callback(t.inner)
    of ckVaList: result = "pointer"
    of ckBase: result = (if t.inner.name == "cchar" and t.inner.isConst: "cstring" else: "ptr " & t.inner.name)
    else:
      result = E.typeStr(t.inner)
      result = (if result == "void": "pointer" else: "ptr " & result)
  of ckArray: result = (if t.count < 0: "UncheckedArray[" & E.typeStr(t.inner) & "]"
                        else: "array[" & $t.count & ", " & E.typeStr(t.inner) & "]")
  of ckFunction: result = E.callback(t)
  of ckVector: result = "array[" & $t.count & ", byte]"

proc isWide*(t: CType): bool = t.kind == ckVector

proc vectorDecl(E: Emitter, name, nim: string, bytes: int): string {.role: parser.} =
  ## SIMD registers keep their real C type, so they are passed in registers.
  var
    header: string = (if name.startsWith("__m"): "<immintrin.h>" elif name.endsWith("_t"): "<arm_neon.h>" else: "")
  result = "  " & nim & E.star & " {.importc: \"" & name & "\"" &
    (if header.len > 0: ", header: \"" & header & "\"" else: ", nodecl") & ", bycopy, completeStruct.} = object\n" &
    "    raw {.align(" & $bytes & ").}: array[" & $bytes & ", byte]"

proc recordDecl(E: var Emitter, d: Decl, nim: string, defaults: Table[string, string]): string {.role: parser.} =
  ## defaults: "Struct.field" -> value it always starts with (Vulkan's sType).
  var
    P: seq[string] = @["bycopy"]
    typ: string = ""
    init: string = ""
  if d.isUnion: P.add "union"
  if d.packed: P.add "packed"
  result = "  " & nim & E.starOf("s:" & d.name)
  if not d.complete: return result & " = object    ## only ever seen through a pointer"
  result.add " {." & P.join(", ") & ".} = object"
  for i, f in d.fields:
    typ = E.typeStr(f.typ)
    init = defaults.getOrDefault(d.name & "." & f.name, "")
    result.add "\n    " & quoted(f.name) & E.starOf("s:" & d.name)
    if f.bits > 0: result.add " {.bitsize: " & $f.bits & ".}"
    if i == 0 and d.align > 0: result.add " {.align(" & $d.align & ").}"
    result.add ": " & typ & (if init.len > 0: " = " & init else: "")

proc needAll*(E: var Emitter) {.role: truthBuilder.} =
  ## For raw and open modules: also the types no function mentions. Vulkan
  ## hangs whole families of structs onto a plain `pNext` address.
  for d in E.U.decls:
    if not d.wanted: continue
    if d.kind == dkTypedef: discard E.typeStr(CType(kind: ckNamed, name: d.name))
    elif d.kind == dkRecord and d.complete and "anon" notin d.name: E.need("s:" & d.name)

proc typeBlock*(E: var Emitter, defaults: Table[string, string]): string {.role: orchestrator.} =
  ## Writes every type that was asked for, and the types those use. Plain
  ## numbers come first: a struct may use them for a start value.
  var
    numbers: string = ""
    n: int = 0
    key, name, nim, target: string = ""
    d: Decl = Decl()
  while n < E.queue.len:
    key = E.queue[n]
    inc n
    name = key[2 .. ^1]
    if key[0] == 't':
      d = E.U.decls[E.typedefs[name]]
      nim = E.book.give("t", name, "T")
      if d.typ.kind == ckVector:
        result.add E.vectorDecl(name, nim, d.typ.count) & "\n"
      elif d.typ.kind == ckRecord and d.typ.name notin E.records:
        result.add "  " & nim & E.star & " = object\n"
      else:
        target = E.typeStr(d.typ)
        if target == nim: discard
        elif d.typ.kind in {ckEnum, ckBase}: numbers.add "  " & nim & E.starOf(key) & " = " & target & "\n"
        else: result.add "  " & nim & E.starOf(key) & " = " & target & "\n"
    else:
      nim = E.recordName(name)
      if name in E.records:
        result.add E.recordDecl(E.U.decls[E.records[name]], nim, defaults) & "\n"
      else:
        result.add "  " & nim & E.star & " = object\n"
  if result.len > 0: result = "type\n" & result
  if numbers.len > 0: result = "type\n" & numbers & "\n" & result

proc literal*(v: ConstValue): string {.role: parser.} =
  case v.kind
  of cvNone: result = ""
  of cvInt: result = (if v.i == low(int64): "low(int64)" elif v.bits == 64: $v.i & "'i64" else: $v.i)
  of cvUint: result = (if v.bits == 64: "0x" & toHex(v.i) & "'u64" else: "0x" & toHex(v.i, 8) & "'u32")
  of cvFloat: result = $v.f
  of cvText: result = v.s.escape

proc constBlock*(E: var Emitter): string {.role: orchestrator.} =
  var
    seen: HashSet[string] = initHashSet[string]()
  for d in E.U.decls:
    if d.kind == dkConst and d.wanted and not seen.containsOrIncl(d.name):
      result.add "  " & E.book.give("c", d.name, "C") & "* = " & literal(d.value) & "\n"
    if d.kind == dkEnum and d.wanted:
      for v in d.values:
        if not seen.containsOrIncl(v.name):
          result.add "  " & E.book.give("c", v.name, "C") & "* = " & literal(v.value) & "\n"
  if result.len > 0: result = "const\n" & result

proc usesVaList(d: Decl): bool {.role: parser.} =
  for p in d.typ.params:
    if p.typ.kind == ckVaList: return true

proc signature*(E: var Emitter, d: Decl): string {.role: parser.} =
  var
    P: seq[string] = @[]
  for i, p in d.typ.params:
    P.add (if p.name.len > 0: argName(p.name) else: "a" & $i) & ": " & E.typeStr(p.typ)
  result = "(" & P.join("; ") & ")"
  if d.typ.inner.kind != ckVoid: result.add ": " & E.typeStr(d.typ.inner)

proc wantedFunctions*(E: Emitter, only: seq[string], load: LoadMode): seq[Decl] {.role: parser.} =
  ## A `static inline` function is in no library, so a table could never find it.
  for d in E.U.decls:
    if d.kind != dkFunction or not d.wanted or usesVaList(d) or (d.inlined and load == lmTable): continue
    if only.len == 0: result.add d
    for p in only:
      if d.name.startsWith(p):
        result.add d
        break

proc shimName(c: GenConfig, name: string): string {.role: helper.} =
  result = "bindr_" & clean(splitFile(c.output).name) & "_" & name

proc companion*(F: seq[Decl], c: GenConfig, checks: seq[string]): string {.role: parser.} =
  ## `static inline` functions have no address in any library. A small C file
  ## beside the module exports a typed pointer to each. It also holds the
  ## contract's `check` lines, so they see the flags the library is built with.
  for x in checks: result.add "#if !(" & x & ")\n#error Bindr contract: this binding needs " & x & "\n#endif\n"
  for d in F:
    if d.inlined: result.add "__typeof__(&" & d.name & ") const " & shimName(c, d.name) & " = " & d.name & ";\n"
  if result.len > 0:
    result = "/* Written by Bindr. Do not edit: run Bindr again. */\n#include " & absolutePath(c.header).escape & "\n" & result

proc functionBlock*(E: var Emitter, F: seq[Decl], c: GenConfig): string {.role: orchestrator.} =
  ## Three ways to reach a C function (LoadMode).
  var
    nim, pragma, table: string = ""
  if c.load == lmTable:
    result = "var\n"
    for d in F:
      nim = E.book.give("f", d.name, "F")
      result.add "  " & nim & E.star & ": proc" & E.signature(d) & " {.bindrCall, gcsafe, raises: []" &
        (if d.typ.variadic: ", varargs" else: "") & ".} = nil\n"
      table.add "    (" & d.name.escape & ", cast[ptr pointer](addr " & nim & ")),\n"
    result.add "\nproc load" & c.library & "*(find: proc(name: cstring): pointer {.gcsafe, raises: [].}): seq[string] =\n" &
      "  ## Fills the table; gives back the names that were not found. Call it once,\n" &
      "  ## before other threads use the functions: afterwards the table is only read.\n" &
      # a list and one loop: a thousand copies of the same `if` keep the C compiler busy for minutes
      "  let slots: array[" & $F.len & ", tuple[name: cstring, slot: ptr pointer]] = [\n" & table & "  ]\n" &
      "  for s in slots:\n" &
      "    let p = find(s.name)\n" &
      "    if p != nil: s.slot[] = p\n" &
      "    elif s.slot[] == nil: result.add $s.name\n"
    return
  for d in F:
    nim = E.book.give("f", d.name, "F")
    pragma = "importc: " & d.name.escape & ", bindrCall, gcsafe, raises: []"
    if d.inlined:
      result.add "let " & nim & E.star & " {.importc: " & shimName(c, d.name).escape & ".}: proc" & E.signature(d) &
        " {.bindrCall, gcsafe, raises: []" & (if d.typ.variadic: ", varargs" else: "") & ".}\n"
      continue
    if c.load == lmDynlib: pragma.add ", dynlib: " & c.library.escape
    if d.typ.variadic: pragma.add ", varargs"
    result.add "proc " & nim & E.star & E.signature(d) & " {." & pragma & ".}\n"

proc prelude*(c: GenConfig, hasCompanion: bool): string {.role: helper.} =
  result = "## Written by Bindr from " & c.header.split('/')[^1] & ". Do not edit: run Bindr again.\n"
  if c.winapi:
    result.add "when defined(windows):\n  {.pragma: bindrCall, stdcall.}\nelse:\n  {.pragma: bindrCall, cdecl.}\n"
  else:
    result.add "{.pragma: bindrCall, cdecl.}\n"
  if hasCompanion:
    result.add "{.compile(" & (splitFile(c.output).name & "_inline.c").escape & ", " & compilerArgs(c).join(" ").escape & ").}\n"
  result.add wcharAlias & "\ntype File0 = object\n"

proc completeRecords*(E: Emitter): seq[Decl] {.role: parser.} =
  ## Records written out in full: the ones whose layout can be compared with C.
  for key in E.needed:
    if key[0] == 's' and key[2 .. ^1] in E.records:
      let d = E.U.decls[E.records[key[2 .. ^1]]]
      if d.complete: result.add d

proc typedefsOf*(E: Emitter): Table[string, string] {.role: parser.} =
  ## tag -> typedef name, for records that C code reaches only by the typedef.
  for d in E.U.decls:
    if d.kind == dkTypedef and d.typ.kind == ckRecord: result[d.typ.name] = d.name
