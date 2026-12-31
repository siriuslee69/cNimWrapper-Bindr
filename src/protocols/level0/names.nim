## ---------------------------------------------------------------------------
## names <- C names -> Nim names that do not clash
## ---------------------------------------------------------------------------
##
## Nim sees `GLint` and `GL_INT` as ONE name (after the first letter, case and
## underscores do not count). C sees two. So names are handed out in a fixed
## order, and a type that loses gets a `T` behind it:
##
##   GL_INT  (constant)  -> GL_INT
##   GLint   (type)      -> GLintT
##   glClear (function)  -> glClear

import std/[strutils, tables, sets]
import runePragmas

const
  keywords* = ["addr", "and", "as", "asm", "bind", "block", "break", "case", "cast", "concept",
    "const", "continue", "converter", "defer", "discard", "distinct", "div", "do", "elif", "else",
    "end", "enum", "except", "export", "finally", "for", "from", "func", "if", "import", "in",
    "include", "interface", "is", "isnot", "iterator", "let", "macro", "method", "mixin", "mod",
    "nil", "not", "notin", "object", "of", "or", "out", "proc", "ptr", "raise", "ref", "return",
    "shl", "shr", "static", "template", "try", "tuple", "type", "using", "var", "when", "while",
    "xor", "yield"]

type
  NameBook* {.role: truthState, expectedCount: 1, lifeCycle: lcForever.} = object
    taken: HashSet[string]
    given: Table[string, string]   ## "kind:cname" -> Nim name

func fold*(s: string): string {.role: helper.} =
  ## The form in which Nim compares names.
  if s.len == 0: return ""
  result = s[0] & s[1 .. ^1].replace("_", "").toLowerAscii

func clean*(s: string): string {.role: sanitizer.} =
  ## A legal Nim name: no leading, trailing or double underscore.
  result = s.replace('$', '_').strip(chars = {'_'})
  while "__" in result: result = result.replace("__", "_")
  if result.len == 0 or result[0] in Digits: result = "c" & result

func quoted*(s: string): string {.role: sanitizer.} =
  ## For fields and parameters: keywords stay readable inside backticks.
  result = clean(s)
  if result.replace("_", "").toLowerAscii in keywords or result == "result": result = "`" & result & "`"

proc reserve*(B: var NameBook, name: string) {.role: truthBuilder.} =
  B.taken.incl fold(name)

func argName*(s: string): string {.role: sanitizer.} =
  ## A parameter must not hide a word the body of the routine needs.
  const busy = ["pointer", "string", "cstring", "byte", "char", "array", "openarray", "seq", "int", "uint", "int32",
    "uint32", "uint64", "float32", "float64", "bool", "cint", "cuint", "csizet", "sizeof", "len", "version", "o",
    "unsafeaddr", "move", "newexception", "valueerror", "wlversion"]
  result = quoted(s)
  if result.replace("_", "").toLowerAscii in busy: result = clean(s) & "Arg"

proc rename*(B: var NameBook, kind, cName, name: string) {.role: truthBuilder.} =
  ## Hands out `name` from now on; the plain name is free for a safe wrapper.
  B.taken.excl fold(B.given.getOrDefault(kind & ":" & cName))
  B.given[kind & ":" & cName] = name
  B.taken.incl fold(name)

proc give*(B: var NameBook, kind, cName, suffix: string): string {.role: truthBuilder.} =
  ## kind: "c" constant, "t" type, "s" struct tag, "f" function.
  ## The same (kind, cName) always gets the same answer.
  var
    key: string = kind & ":" & cName
    n: int = 1
  if key in B.given: return B.given[key]
  result = clean(cName)
  if result.replace("_", "").toLowerAscii in keywords or fold(result) in B.taken: result &= suffix
  while fold(result) in B.taken:
    inc n
    result = clean(cName) & suffix & $n
  B.taken.incl fold(result)
  B.given[key] = result

proc known*(B: NameBook, kind, cName: string): string {.role: parser.} =
  ## The name handed out before; "" when there was none.
  B.given.getOrDefault(kind & ":" & cName)
