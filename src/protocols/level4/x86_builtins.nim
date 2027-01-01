## ---------------------------------------------------------------------------
## x86_builtins <- the types of the special instructions gcc has inside
## ---------------------------------------------------------------------------
##
##   __builtin_ia32_crc32qi  ─▶  x86_builtins.txt  ─▶  proc (cuint, uint8): cuint
##
## Def. 1 (vector)  some numbers side by side in one wide place, all worked on by one instruction:
##                  `__vector(4) int` is four ints in 16 bytes.
##
## The list is made by tools/x86/list_builtins.py out of gcc itself. Nobody types these by hand.
## Not known: numbers of 16 bits with a point (_Float16, __bf16), for which Nim has no type.

import std/[strutils, tables]
import ../types, ../types_tree
import runePragmas

const
  list = "\n" & staticRead("x86_builtins.txt")
  words = {"char": "cchar", "unsigned char": "uint8", "short int": "cshort", "short unsigned int": "cushort", "int": "cint",
    "unsigned int": "cuint", "long long int": "clonglong", "long long unsigned int": "culonglong", "float": "cfloat", "double": "cdouble"}.toTable
  sizes = {"char": 1, "unsigned char": 1, "short int": 2, "short unsigned int": 2, "int": 4, "unsigned int": 4, "long long int": 8,
    "long long unsigned int": 8, "float": 4, "double": 8}.toTable

proc typeOf(s: string): CType {.role: parser.} =
  ## `const __vector(4) float *`; nil when Nim has no such number
  var
    t: string = s.strip
    n: int = 0
  if t.endsWith("*"):
    let isConst = t.startsWith("const ")
    if isConst: t = t["const ".len .. ^1]
    let inner = typeOf(t[0 .. ^2])
    if inner == nil: return
    inner.isConst = isConst
    return CType(kind: ckPointer, inner: inner)
  if t == "void": return CType(kind: ckVoid)
  if t.startsWith("__vector("):
    n = parseInt(t["__vector(".len ..< t.find(')')])
    t = t[t.find(')') + 1 .. ^1].strip
  if t notin words: return
  result = CType(kind: ckBase, name: words[t])
  if n > 0: result = CType(kind: ckVector, inner: result, count: n * sizes[t])

proc x86Type*(name: string): CType {.role: parser.} =
  ## The function type of __builtin_ia32_<name>; nil when it is not in the list.
  let at = list.find("\n" & name & "\t")
  if at < 0: return
  let line = list[at + 2 + name.len ..< list.find('\n', at + 1)]
  var first = line.find('(')
  if line.startsWith("__vector("): first = line.find('(', line.find(')'))
  result = CType(kind: ckFunction, inner: typeOf(line[0 ..< first]))
  if result.inner == nil: return nil
  for p in line[first + 1 .. ^2].split(", "):
    let t = typeOf(p)
    if t == nil: return nil
    if t.kind != ckVoid: result.params.add CField(typ: t)

proc x86Names*(): seq[string] {.role: parser.} =
  ## Every instruction whose types Nim has.
  for l in list.strip.splitLines:
    let name = l[0 ..< l.find('\t')]
    if x86Type(name) != nil: result.add name
