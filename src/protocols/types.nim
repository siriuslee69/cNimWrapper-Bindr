## ---------------------------------------------------------------------------
## types <- every shared word of Bindr
## ---------------------------------------------------------------------------
##
##   header.h ──cc -E──▶ Token ──cparse──▶ Unit (Decl, CType) ──emit──▶ x.nim
##                                            ▲
##   x.contract / vk.xml ───────▶ Contract ───┘   what a header cannot say:
##                                                who frees, how long, which thread
##
## Def. 1 (CType)     the shape of one C type, as a small tree.
## Def. 2 (Decl)      one thing the header declares.
## Def. 3 (Contract)  the facts a C prototype leaves out. Without them a call
##                    cannot be made safe, so it is not exported.

import std/tables
import runePragmas

type
  TokenKind* = enum
    tkIdent, tkNumber, tkString, tkChar, tkPunct, tkEnd

  Token* {.role: rawData.} = object
    kind*: TokenKind
    text*: string
    wanted*: bool          ## from a header we were asked to wrap (not a system one)
    line*: int
    pack*: int             ## the number of the last `#pragma pack(1)` above it; 0: none
    target*: string        ## the instructions `#pragma GCC target("avx2")` allows here

  Macro* {.role: rawData.} = object
    ## One `#define` that is still alive at the end of the header.
    name*, body*: string
    wanted*: bool

  CKind* = enum
    ckVoid, ckBase, ckNamed, ckRecord, ckEnum, ckPointer, ckArray, ckFunction,
    ckVector, ckVaList

  CType* {.role: preparedData.} = ref object
    ## ckBase: `name` is the finished Nim word (cint, uint8, ...).
    ## ckNamed: a typedef. ckRecord / ckEnum: `name` is the tag.
    kind*: CKind
    name*: string
    inner*: CType          ## pointee, element, or result of a function
    count*: int            ## array length (-1 = open), vector bytes
    params*: seq[CField]
    variadic*: bool
    windows*: bool         ## __attribute__((ms_abi)): arguments travel in the registers Windows and firmware use
    unknown*: bool         ## `int f();`: C does not say which arguments it takes
    isConst*, isVolatile*: bool
    isUnion*: bool

  CField* {.role: preparedData.} = object
    name*: string
    typ*: CType
    bits*: int             ## bit field width, 0 = an ordinary field
    align*: int            ## bytes asked for with aligned(n), 0 = the type's own
    packed*: bool
    counted*: string       ## counted_by(n): the field beside it that says how many there are

  DeclKind* = enum
    dkFunction, dkTypedef, dkRecord, dkEnum, dkConst

  Decl* {.role: preparedData.} = object
    kind*: DeclKind
    name*: string
    typ*: CType            ## function type, typedef target, constant's type
    fields*: seq[CField]
    complete*: bool        ## a record whose body was seen
    isUnion*: bool
    packed*: bool          ## of an enum: the smallest number type that holds every value
    inlined*: bool         ## `static inline`: lives only in the header
    align*: int
    bytes*: int            ## of an enum with `mode(byte)`: how wide it was told to be
    pack*: int             ## `#pragma pack(4)`: no field asks for more than this
    values*: seq[tuple[name: string, value: ConstValue]]
    value*: ConstValue
    wanted*: bool

  ConstKind* = enum cvNone, cvInt, cvUint, cvFloat, cvText

  ConstValue* {.role: preparedData.} = object
    kind*: ConstKind
    i*: int64              ## cvInt; cvUint keeps its bits here
    f*: float64
    s*: string
    bits*: int             ## 32 or 64

  Unit* {.role: truthState.} = object
    ## Everything one run of the parser learned.
    decls*: seq[Decl]
    consts*: OrderedTable[string, ConstValue]
    skipped*: seq[string]  ## what was not wrapped, and why
    asmTexts*: seq[string] ## machine code that stands between the functions

  # --- the contract ---------------------------------------------------------

  ParamRole* = enum
    prPlain      ## passed on as it is (numbers)
    prIn         ## in[n]     the C side reads n items; `in` alone: one item
    prOut        ## out[n]    the C side writes n items
    prInOut      ## inout[n]
    prOutOne     ## out       one value written: becomes the result
    prText       ## text      a string, zero-ended
    prBorrow     ## borrow X  read an owner, many threads at once
    prExclusive  ## exclusive X   change an owner, one thread at a time (`var`)
    prTake       ## take X    the C side frees it from now on
    prHandle     ## handle    a bare C handle this library never frees by itself
    prNil        ## nil       always nil
    prList       ## list[n]   ask how many, make room, fetch: becomes a seq
    prLength     ## the count of an array parameter: filled in, not asked for

  ResultRole* = enum
    rrValue, rrIgnore, rrZero, rrNonNil, rrPositive, rrTrueIfZero, rrOwn, rrText

  ThreadRule* = enum
    trLock       ## one lock around the whole library (nothing is known)
    trAny        ## may be called from any thread at any time
    trOne        ## only from the thread that made the first call

  ParamFact* {.role: configurator.} = object
    role*: ParamRole
    count*: string         ## name of the length parameter, or a number
    owner*: string
    align*: int            ## bytes; SIMD code wants 16, 32 or 64

  FnFact* {.role: configurator.} = object
    cName*, nimName*: string
    params*: OrderedTable[string, ParamFact]
    result*: ResultRole
    resultOwner*: string
    threads*: ThreadRule
    hasThreads*: bool
    line*: int

  OwnerFact* {.role: configurator.} = object
    name*: string          ## the Nim type users hold
    create*, release*: string
    more*: seq[string]     ## other functions that make one
    handle*: string        ## C type of the handle
    parent*: string        ## owner that must outlive this one
    line*: int

  Contract* {.role: configurator.} = object
    path*: string
    threads*: ThreadRule
    owners*: OrderedTable[string, OwnerFact]
    fns*: OrderedTable[string, FnFact]
    checks*: seq[string]   ## C conditions that must hold when the program is built
    open*: bool            ## the raw names are exported as well (for renderers)
    defaults*: Table[string, string]  ## "Struct.field" -> its fixed start value
    nimCode*: string       ## hand-written part, appended as it is

  LoadMode* = enum
    lmLink       ## the linker finds the functions
    lmDynlib     ## opened by name when the program starts
    lmTable      ## a table filled at run time (Vulkan, OpenGL)

  GenConfig* {.role: configurator.} = object
    header*, output*: string
    contract*, registry*: string
    raw*: bool
    load*: LoadMode
    library*: string       ## lmDynlib: file name; lmTable: name of the loader
    includes*, defines*: seq[string]
    also*: seq[string]     ## header folders or names wrapped as well
    only*: seq[string]     ## keep functions with these prefixes
    winapi*: bool          ## stdcall on Windows (Vulkan, OpenGL)
    compiler*: string

  BindrError* = object of CatchableError

proc fail*(m: string) {.noreturn, role: helper.} =
  raise newException(BindrError, m)

func pointerTo*(t: CType): CType = CType(kind: ckPointer, inner: t)
func base*(n: string): CType = CType(kind: ckBase, name: n)
