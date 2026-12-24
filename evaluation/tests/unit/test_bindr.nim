## ---------------------------------------------------------------------------
## test_bindr <- every step of Bindr on small inputs, no C library needed
## ---------------------------------------------------------------------------
import std/[unittest, tables, strutils, os, sets]
import protocols/types
import protocols/level0/[lexer, names]
import protocols/level1/constexpr
import protocols/level2/[cparse, contract, wayland, vkregistry]

proc read(c: string): Unit =
  let L = lex("# 1 \"x.h\"\n" & c, proc(f: string): bool = f == "x.h")
  parseUnit(L.tokens, L.macros, strict = false)

proc one(c, name: string): Decl =
  for d in read(c).decls:
    if d.name == name: return d
  fail "no " & name

proc refused(body: proc()): string =
  try: body()
  except BindrError as e: return e.msg

suite "reading C":
  # {.testKind: tkUnit.}
  test "a function keeps its parameter names and types":
    let f = one("unsigned long f(const char *text, int n[4]);", "f")
    check f.typ.params.len == 2
    check f.typ.params[0].name == "text"
    check f.typ.params[0].typ.kind == ckPointer
    check f.typ.params[1].typ.kind == ckPointer
    check f.typ.inner.name == "culong"

  # {.testKind: tkRegression, pins: "`...` became one pointer parameter".}
  test "three dots are not a parameter":
    let f = one("int printf_like(const char *fmt, ...);", "printf_like")
    check f.typ.variadic
    check f.typ.params.len == 1

  # {.testKind: tkRegression, pins: "a callback type became a distinct pointer".}
  test "a function pointer typedef keeps its shape":
    let t = one("typedef void (*done_fn)(void *user, int code);", "done_fn")
    check t.typ.kind == ckPointer
    check t.typ.inner.kind == ckFunction
    check t.typ.inner.params.len == 2

  # {.testKind: tkEdgeCase.}
  test "the declarator reads from the inside out":
    let f = one("int (*pick(int which))(float a);", "pick")
    check f.kind == dkFunction
    check f.typ.inner.kind == ckPointer
    check f.typ.inner.inner.kind == ckFunction
    let a = one("typedef int grid[2][3];", "grid")
    check a.typ.count == 2 and a.typ.inner.count == 3

  # {.testKind: tkEdgeCase.}
  test "int f() says nothing about its arguments":
    check one("int f();", "f").typ.unknown
    check not one("int g(void);", "g").typ.unknown

  # {.testKind: tkUnit.}
  test "structs: bit fields, unions without a name, packing":
    let s = one("struct s { unsigned a:3; union { int b; float c; }; } __attribute__((packed));", "s")
    check s.packed and s.complete
    check s.fields[0].bits == 3
    check s.fields.len == 2

  # {.testKind: tkUnit.}
  test "enum values count on, also from an expression":
    let U = read("enum e { A = 1 << 3, B, C = B * 2, D = -1, E };")
    var V: seq[int64] = @[]
    for d in U.decls:
      if d.kind == dkEnum:
        for v in d.values: V.add v.value.i
    check V == @[8'i64, 9, 18, -1, 0]

suite "constants":
  proc val(c, name: string): ConstValue = one(c, name).value
  # {.testKind: tkUnit.}
  test "numbers follow C's rules for signs and widths":
    check val("#define X (~0U)\n", "X").kind == cvUint
    check uint32(val("#define X (~0U)\n", "X").i) == high(uint32)
    check val("#define X (~0ULL)\n", "X").i == -1
    check val("#define X (-7 / 2)\n", "X").i == -3
    check val("#define X 'A'\n", "X").i == 65
    check val("#define X (1 ? 5 : 6)\n", "X").i == 5
    check val("#define X \"a\\n\" \"b\"\n", "X").s == "a\nb"

  # {.testKind: tkEdgeCase.}
  test "what cannot be known is left out, not guessed":
    for d in read("#define X (sizeof(int) + y)\n#define Z 1/0\nint keep(void);").decls: check d.name == "keep"

suite "names":
  # {.testKind: tkRegression, pins: "GL_INT and GLint are one name to Nim".}
  test "the later one of two equal names steps aside":
    var B = NameBook()
    check B.give("c", "GL_INT", "C") == "GL_INT"
    check B.give("t", "GLint", "T") == "GLintT"
    check B.give("t", "GLint", "T") == "GLintT"
    check B.give("t", "Glint", "T") notin ["Glint", "GLintT"]
    check B.give("f", "type", "F") == "typeF"
    check quoted("end") == "`end`"

  # {.testKind: tkRegression, pins: "an argument called pointer hid the type".}
  test "an argument does not hide a type":
    check argName("pointer") == "pointerArg"
    check argName("size") == "size"

suite "contracts":
  # {.testKind: tkUnit.}
  test "a line becomes facts":
    let C = readContract("threads any\nowner Pan in Oven = mk -> rm\nowner Oven = a | c -> b\n" &
      "fn go(p: in[n] align 32, q: exclusive Pan) -> zero as run\nnim:\nconst x = 1\n", "t")
    check C.threads == trAny
    check C.owners["Pan"].parent == "Oven"
    check C.owners["Oven"].more == @["c"]
    check C.fns["go"].params["p"].align == 32
    check C.fns["go"].nimName == "run"
    check C.nimCode == "const x = 1\n\n"

  # {.testKind: tkFuzz.}
  test "garbage gets a message with its line, never a crash":
    for s in ["fn", "fn (", "fn x)(", "owner", "owner a = b", "fn f(a: in[)", "fn f(a:)", "fn f(: in)", "threads",
              "check \"; rm", "fn f(a: in[n]) ->", "fn f(a: in[n]) as 9", "\0\1\2", "fn f(a: in[99999999999999])"]:
      check refused(proc() = discard readContract("threads any\n" & s, "t.contract")).startsWith("t.contract(2)")

suite "registries":
  # {.testKind: tkUnit.}
  test "a Wayland protocol becomes a module":
    let p = getTempDir() / "bindr_unit.xml"
    writeFile(p, """<protocol name="t"><interface name="wl_thing" version="2">
      <request name="destroy" type="destructor"/>
      <request name="set" since="2"><arg name="type" type="string" allow-null="true"/><arg name="x" type="fixed"/></request>
      <event name="end"><arg name="data" type="array"/></event></interface></protocol>""")
    let m = waylandModule(@[p])
    check "WlThing* = distinct pointer" in m
    check "signature: \"2?sf\"" in m
    check "`end`*: proc(data: seq[byte])" in m
    writeFile(p, "<protocol name=\"t\"><interface name=\"a; quit()\" version=\"1\"/></protocol>")
    check refused(proc() = discard waylandModule(@[p])).contains("bad name")
    removeFile(p)

  # {.testKind: tkUnit.}
  test "vk.xml: a create and destroy pair becomes an owner":
    let p = getTempDir() / "bindr_vk.xml"
    writeFile(p, """<registry><types>
      <type category="handle"><type>VK_DEFINE_HANDLE</type>(<name>VkDevice</name>)</type>
      <type category="handle"><type>X</type>(<name>VkBuffer</name>)</type>
      <type category="struct" name="VkInfo"><member values="VK_INFO"><type>T</type> <name>sType</name></member></type></types>
      <commands><command successcodes="VK_SUCCESS"><proto><type>VkResult</type> <name>vkCreateBuffer</name></proto>
        <param><type>VkDevice</type> <name>device</name></param><param>const <type>VkInfo</type>* <name>info</name></param>
        <param><type>VkBuffer</type>* <name>out</name></param></command>
      <command><proto><type>void</type> <name>vkDestroyBuffer</name></proto>
        <param><type>VkDevice</type> <name>device</name></param><param externsync="true"><type>VkBuffer</type> <name>b</name></param></command>
      </commands></registry>""")
    let C = readRegistry(p, toHashSet(["vkCreateBuffer", "vkDestroyBuffer"]))
    check C.owners["Buffer"].release == "vkDestroyBuffer"
    check C.defaults["VkInfo.sType"] == "VK_INFO"
    removeFile(p)
