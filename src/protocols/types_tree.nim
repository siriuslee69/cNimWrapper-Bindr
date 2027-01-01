## ---------------------------------------------------------------------------
## types_tree <- what is inside a C function, as a tree
## ---------------------------------------------------------------------------
##
##   a >>= 1;                       eAssign ">>"
##   if (a & r) a += b;               ├─ a            : culong
##                                    └─ 1            : cint
##
## Def. 1 (expression)  something with a value. Every one carries its C type.
## Def. 2 (hidden step) C changes number types without saying so (`char + long`).
##                      The reader writes each of these changes into the tree as an
##                      eCast with `hidden = true`. After that both sides of every
##                      operator have the same type, and a writer guesses nothing.
## Def. 3 (symbol)      one variable, parameter or function. Two variables of the
##                      same name are two symbols.

import std/tables
import types
import runePragmas

type
  ExprKind* = enum
    eInt        ## value; `name` when it came from an enum
    eFloat      ## value
    eText       ## value.s; type: array of cchar
    eVar        ## sym
    eFunc       ## sym
    eUnary      ## op: - ~ ! +
    eBinary     ## op: + - * / % & | ^ << >> == != < > <= >=
    eLogic      ## op: && ||
    eAssign     ## op: "" or the operator of `op=`; midType: the type it is computed in
    eStep       ## op: ++ or --; prefix
    eCond       ## kids: question, yes, no
    eCall       ## kids[0] the function, then the arguments
    eBuiltin    ## name, kids; ofType for the ones that take a type
    eIndex      ## kids: array or pointer, number
    eField      ## kids[0] a struct; name
    eDeref      ## *kids[0]
    eAddr       ## &kids[0]
    eCast       ## to `typ`; hidden: C did it by itself
    eDecay      ## an array or function used as an address
    eComma      ## a, b
    eBlock      ## ({ ...; value; })
    eList       ## { ... } for a struct or an array, every item with its place
    eVaArg

  SymKind* = enum syLocal, syParam, syGlobal, syFunc

  CSym* {.role: truthState.} = ref object
    kind*: SymKind
    name*: string
    typ*: CType
    id*: int                 ## unique in one run
    isStatic*, isExtern*: bool
    wanted*: bool            ## stands in the file we were asked for
    used*: bool              ## __attribute__((used)): stays although nobody names it
    isRegister*: bool        ## a name for a register of the processor: `asm("rsp")`
    inlined*: bool           ## `inline`: a copy for whoever calls it, not a thing of its own
    forbidden*: bool         ## __attribute__((error)): only there to stop a build
    noReturn*: bool
    cleanup*: string         ## __attribute__((cleanup(f))): f runs when it goes out of sight
    section*: string         ## __attribute__((section("x"))): the drawer of the finished file it goes into
    label*: string           ## its real name for the linker, when that is another one
    alias*: string           ## __attribute__((alias("x"))): only a second name for x
    always*, never*: bool    ## always_inline, noinline
    carried*: seq[string]    ## other attributes the finished code needs, as they were written: target("sse2")
    weak*: bool              ## gives way when another file has the same name
    align*: int              ## __attribute__((aligned(n))) of the variable itself
    init*: CExpr
    line*: int

  ListItem* = object
    ## One place of an initialiser. field for structs, first..last for arrays.
    field*: string
    first*, last*: int
    value*: CExpr

  AsmPart* = object
    label*, constraint*: string
    e*: CExpr

  CExpr* {.role: preparedData.} = ref object
    kind*: ExprKind
    typ*: CType
    op*, name*: string
    kids*: seq[CExpr]
    value*: ConstValue
    sym*: CSym
    midType*, ofType*: CType
    body*: seq[CStmt]
    items*: seq[ListItem]
    prefix*, hidden*: bool
    line*: int

  StmtKind* = enum
    sEmpty, sExpr, sDecl, sBlock, sIf, sWhile, sDo, sFor, sSwitch, sCase, sDefault,
    sLabel, sGoto, sBreak, sContinue, sReturn, sAsm

  CStmt* {.role: preparedData.} = ref object
    kind*: StmtKind
    e*: CExpr                ## the value, or the question
    step*: CExpr             ## sFor
    init*: seq[CStmt]        ## sFor
    body*, other*: seq[CStmt]
    sym*: CSym               ## sDecl
    name*: string            ## sLabel, sGoto; the text of an sAsm
    first*, last*: int64     ## sCase
    outs*, ins*: seq[AsmPart]
    clobbers*, labels*: seq[string]
    line*: int

  FnBody* {.role: preparedData.} = object
    sym*: CSym
    params*: seq[CSym]
    body*: seq[CStmt]
    refused*: string         ## why it was not understood; "" = it was
    inlined*: bool

  Tree* {.role: truthState.} = object
    unit*: Unit
    typedefs*: Table[string, CType]
    fns*: OrderedTable[string, FnBody]
    syms*: OrderedTable[string, CSym]   ## every global name
