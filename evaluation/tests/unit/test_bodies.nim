## ---------------------------------------------------------------------------
## test_bodies <- the inside of C functions, read into a tree
## ---------------------------------------------------------------------------
##
##   "return a + b;"  ->  sReturn( eBinary +( eCast( a ), b ) ) : int
##
## The tree carries every silent step of C (short grows to int, int to unsigned),
## so whoever writes another language out of it has nothing to guess.
import std/[unittest, strutils, options]
import protocols/[types, types_tree]
import protocols/level0/lexer
import protocols/level2/cparse
import protocols/level3/[clayout, cexpr]
import protocols/level4/cbody

proc read(c: string): Reading =
  readFile(lex("# 1 \"x.c\"\n" & c, proc(f: string): bool = f == "x.c"))

proc only(c: string): FnBody =
  ## The body of the function `f`.
  var R = read(c)
  result = R.bodyOf("f")
  check result.refused == ""

proc given(b: FnBody): CExpr =
  ## What the last line gives back.
  check b.body[^1].kind == sReturn
  result = b.body[^1].e

suite "the steps C does not write down":
  # {.testKind: tkUnit, covers: "binary".}
  test "two small numbers are added as int and cut down again":
    let e = given(only("unsigned char f(unsigned char a, unsigned char b) { return a + b; }"))
    check e.kind == eCast
    check e.typ.name == "uint8" or e.typ.name == "cuchar"
    check e.kids[0].kind == eBinary
    check e.kids[0].typ.name == "cint"
    check e.kids[0].kids[0].kind == eCast

  # {.testKind: tkEdgeCase, covers: "binary".}
  test "int against unsigned is compared as unsigned":
    let e = given(only("int f(int a, unsigned b) { return a < b; }"))
    var k = e
    while k.kind == eCast: k = k.kids[0]
    check k.op == "<"
    check k.kids[0].typ.name == "cuint"

  # {.testKind: tkRegression, covers: "known", pins: "a table of base64 was filled with wrong values".}
  test "a constant `a && b` is settled with its own sign":
    var R = read("int t[2] = { (1 && 0) ? 7 : 5, (1 || 0) ? 7 : 5 };")
    let r = R.initOf(R.symbol("t"))
    check r.refused == ""
    check R.S.known(r.e.items[0].value).get == 5
    check R.S.known(r.e.items[1].value).get == 7

suite "statements":
  # {.testKind: tkUnit, covers: "statement".}
  test "goto, label and switch keep their names and values":
    let b = only("int f(int a) { switch (a) { case 1 ... 3: goto out; default: break; } a = 2; out: return a; }")
    check b.body[0].kind == sSwitch
    check b.body[^2].kind == sLabel
    check b.body[^2].name == "out"

  # {.testKind: tkRegression, covers: "asmStatement", pins: "a label swallowed the asm line behind it".}
  test "machine code behind a label stays":
    let b = only("void f(unsigned long v) { again: asm volatile(\"mov %0,%%cr0\" : \"+r\" (v) : : \"memory\"); if (v) goto again; }")
    check b.body[1].kind == sAsm
    check b.body[1].outs.len == 1
    check b.body[1].clobbers == @["memory"]

  # {.testKind: tkEdgeCase, covers: "asmStatement".}
  test "machine code without `:` keeps its % signs":
    let b = only("void f(void) { asm volatile(\"outb %al, $0x80\"); }")
    check b.body[0].name == "outb %%al, $0x80"

suite "types and sizes":
  # {.testKind: tkUnit, covers: "bytesOf".}
  test "a struct has the size C gives it":
    var R = read("struct s { char a; long b; char c[3]; unsigned x : 3, y : 7; }; int f(void) { return sizeof(struct s); }")
    check R.S.known(given(R.bodyOf("f"))).get == 24

  # {.testKind: tkRegression, covers: "paramList", pins: "a list type as parameter was passed as a whole array".}
  test "an array type as parameter is a pointer":
    var R = read("struct e { int a; }; typedef struct e list_t[]; int f(const list_t l) { return l[1].a; }")
    check R.symbol("f").typ.params[0].typ.kind == ckPointer
    check R.bodyOf("f").refused == ""

  # {.testKind: tkUnit, covers: "wideText".}
  test "a wide text becomes a list of numbers":
    var R = read("unsigned short t[] = u\"ab\";")
    let r = R.initOf(R.symbol("t"))
    check r.e.items.len == 3
    check R.S.known(r.e.items[1].value).get == 98

suite "what is refused":
  # {.testKind: tkUnit, covers: "bodyOf".}
  test "an unknown name is named, and the next function is read all the same":
    var R = read("int f(void) { return missing + 1; }\nint g(void) { return 1; }")
    check "missing" in R.bodyOf("f").refused
    check R.bodyOf("g").refused == ""

  # {.testKind: tkFuzz, covers: "readFile".}
  test "a text cut off anywhere raises nothing but a refusal":
    let c = "struct s { int a[3]; }; int f(struct s *p, int n) { for (int i = 0; i < n; i++) { if (p->a[i] > (n ? 1 : 2)) return ({ int q = i; q * 2; }); } return -1; }"
    for i in 0 .. c.len:
      try:
        var R = read(c[0 ..< i])
        discard (if R.hasBody("f"): R.bodyOf("f").refused else: "")
      except BindrError: discard

  # {.testKind: tkEdgeCase, covers: "bodyOf".}
  test "thousands of brackets are refused, not followed to the end of the stack":
    var R = read("int f(int a) { return " & "(".repeat(20000) & "a" & ")".repeat(20000) & "; }")
    check R.bodyOf("f").refused.len > 0

suite "what a whole kernel asked for":
  # {.testKind: tkRegression, covers: "onlyCopies", pins: "routines other files call were missing from the kernel".}
  test "inline is a copy or a thing of its own, as gnu_inline says":
    proc copies(c: string): bool = read(c).symbol("f").inlined
    check copies("static inline int f(void) { return 1; }")
    check copies("inline int f(void) { return 1; }")
    check not copies("inline __attribute__((gnu_inline)) int f(void) { return 1; }")
    check copies("extern inline __attribute__((gnu_inline)) int f(void) { return 1; }")
    check copies("static inline __attribute__((gnu_inline)) int f(void) { return 1; }")

  # {.testKind: tkRegression, covers: "calledAsWindows", pins: "calls of the firmware put their arguments into the wrong registers".}
  test "ms_abi belongs to the function, wherever it is written":
    proc windows(c: string): bool =
      let R = read(c)
      var t = R.S.plain(R.symbol("f").typ)
      if t.kind == ckPointer: t = R.S.plain(t.inner)
      result = t.windows
    check windows("extern long __attribute__((ms_abi)) f(long a);")
    check windows("extern long f(long a) __attribute__((ms_abi));")
    check windows("extern long (__attribute__((ms_abi)) *f)(long a);")
    check windows("typedef long run_t(long a); extern run_t __attribute__((ms_abi)) *f;")
    check not windows("typedef long run_t(long a); extern run_t __attribute__((ms_abi)) *g; extern run_t *f;")
    check not windows("extern long f(long (__attribute__((ms_abi)) *g)(long a));")

  # {.testKind: tkEdgeCase, covers: "bytesOf stepOf numberOf".}
  test "with 32 bits an address and a long take 4 bytes, and nothing small needs a step of 8":
    wordBytes = 4
    defer: wordBytes = 8
    let R = read("struct s { char a; long long b; long c; void *d; }; struct s f; extern char g[sizeof(4000000000)];")
    check R.S.bytesOf(R.symbol("f").typ) == 20
    check R.S.stepOf(R.symbol("f").typ) == 4
    check R.S.bytesOf(R.symbol("g").typ) == 8
    let Q = read("struct s { int a; unsigned long long b : 1, c : 62; int d; }; struct s f;")
    check Q.S.bytesOf(Q.symbol("f").typ) == 16

  # {.testKind: tkRegression, covers: "declSpecs", pins: "trusted_tpm2.c calls a variable bool, habanalabs one va_list".}
  test "a variable may be called bool or va_list":
    for c in ["int f(void) { unsigned char bool[3], *w = bool; return sizeof(bool) + (w - bool); }", "int f(void) { bool b = 1; return (bool)b; }",
        "struct s { struct s *next; }; struct s *f(struct s *va_list) { return (va_list)->next; }"]:
      var R = read(c)
      check R.bodyOf("f").refused == ""

  # {.testKind: tkRegression, covers: "builtin", pins: "fortify_kunit.c: the length of a known text is a constant".}
  test "the length of a known text is known":
    for (c, n) in [("__builtin_strlen(\"88888888\")", 8), ("__builtin_strlen(\"\")", 0), ("__builtin_strlen(\"ab\\0cd\")", 2)]:
      let f = "int f(void) { return " & c & "; }"
      check read(f).S.known(given(only(f))).get == n

  # {.testKind: tkRegression, covers: "attributes", pins: "slab.h: what an allocator gives back was lost, and `unsigned long` became one word".}
  test "what gcc may think of a routine from another file is kept as it was written":
    let R = read("void *get(int a, unsigned long n) __attribute__((__alloc_size__(2), __malloc__)) __attribute__((assume_aligned(__alignof__(unsigned long long)))); void *use(void) { return get(0, 1); }")
    check R.symbol("get").carried == @["__alloc_size__(2)", "__malloc__", "assume_aligned(__alignof__(unsigned long long))"]
    check read("void drop(void *p); void *get(int a) __attribute__((malloc(drop, 1)));").symbol("get").carried.len == 0

  # {.testKind: tkEdgeCase, covers: "builtin".}
  test "a row of length 0 has no room, an open one is asked for in C":
    strictRows = true
    defer: strictRows = false
    let c = "struct s { int n; char none[0]; char open[]; } *p; unsigned long f(void) { return __builtin_object_size(p->"
    check read(c & "none, 1); }").S.known(given(only(c & "none, 1); }"))).get == 0
    check given(only(c & "none, 0); }")).kind == eBuiltin
    check given(only(c & "open, 1); }")).kind == eBuiltin

  # {.testKind: tkRegression, covers: "statement", pins: "rt5659.c: a thousand cases in a row were read one inside the other".}
  test "two thousand cases in a row":
    var t = "int f(int n) { switch (n) {"
    for i in 1 .. 2000: t.add " case " & $i & ":"
    var R = read(t & " return 1; default: return 0; } }")
    check R.bodyOf("f").refused == ""

  # {.testKind: tkEdgeCase, covers: "cast2".}
  test "a plain char has a sign where the C compiler gives it one":
    proc answer(): int64 = known(read("int f(void) { return (char)200; }").S, given(only("int f(void) { return (char)200; }"))).get
    check answer() == 200
    charSigned = true
    defer: charSigned = false
    check answer() == -56

  # {.testKind: tkRegression, covers: "attributes", pins: "notrace routines were traced".}
  test "attributes only the C compiler acts on are handed on as written":
    let y = read("static __attribute__((no_instrument_function)) __attribute__((target(\"sse2\"))) int f(void) { return 1; }").symbol("f")
    check y.carried == @["no_instrument_function", "target(\"sse2\")"]

  # {.testKind: tkEdgeCase, covers: "primary".}
  test "one wide character is a number of its own size":
    let e = given(only("int f(void) { return u'T' + u'Ä'; }"))
    check read("int a[sizeof(u'T')];").S.plain(read("int a[sizeof(u'T')];").symbol("a").typ).count == 2
    check e.kind == eBinary or e.kind == eInt

  # {.testKind: tkEdgeCase, covers: "sizeofExpr".}
  test "sizeof of a length known only later is worked out while the program runs":
    let e = given(only("unsigned long f(int n) { return sizeof(char[n < 0]); }"))
    check e.kind == eCast
    check given(only("unsigned long f(int n) { return sizeof(char[3]); }")).value.i == 3

  # {.testKind: tkRegression, covers: "declaration", pins: "symbol_get of a part that is not built in broke the link".}
  test "a name made weak inside a routine is weak":
    var R = read("extern int g(void); int f(void) { extern typeof(g) g __attribute__((weak)); return &g != 0; }")
    check R.bodyOf("f").refused == ""
    check R.symbol("g").weak

  # {.testKind: tkRegression, covers: "declaration", pins: "put_user stored into a random register: the first program crashed".}
  test "a variable that lives in one certain register keeps it":
    let L = only("long f(long a) { register long x asm(\"rax\") = a; register long y = a; static long z; return x + y + z; }").body
    check L[0].sym.isRegister and L[0].sym.label == "rax"
    check not L[1].sym.isRegister
    check not L[2].sym.isRegister
