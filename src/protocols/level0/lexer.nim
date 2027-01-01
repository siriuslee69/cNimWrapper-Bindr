## ---------------------------------------------------------------------------
## lexer <- expanded C text -> tokens
## ---------------------------------------------------------------------------
##
## The text comes out of `cc -E -dD`, so comments and #if are gone. What is
## left of the preprocessor are two kinds of `#` lines:
##
##   # 12 "/usr/include/x.h" 1 3     "what follows is line 12 of this file"
##   #define NAME body               a macro, for the constants
##
## The file marks tell us which declarations the user asked for and which are
## only the system's.

import std/[strutils, tables]
import ../types
import runePragmas

type
  Lexed* {.role: rawData.} = object
    tokens*: seq[Token]
    macros*: OrderedTable[string, Macro]
    funcMacros*: seq[string]

const
  threeDots = "..."
  pairs = ["->", "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "##"]

proc quotedEnd(s: string, start: int): int {.role: parser.} =
  ## Index just past the closing quote of the literal that begins at `start`.
  var
    q: char = s[start]
  result = start + 1
  while result < s.len and s[result] != q:
    result += (if s[result] == '\\': 2 else: 1)
  result = min(result + 1, s.len)

proc readPack(P: var seq[int], s: string) {.role: truthBuilder.} =
  ## #pragma pack(1)  pack()  pack(push, 1)  pack(pop)   P: what push has put aside, the live number last
  let a = s.find('(')
  let b = s.find(')')
  if s.find("pack") < 0 or a < 0 or b < a: return
  for part in s[a + 1 ..< b].split(','):
    let w = part.strip
    if w == "push": P.add P[^1]
    elif w == "pop":
      if P.len > 1: P.setLen(P.len - 1)
    elif w.len == 0: P[^1] = 0
    elif w.allCharsInSet(Digits): P[^1] = parseInt(w)

proc readTarget(P: var seq[string], s: string) {.role: truthBuilder.} =
  ## #pragma GCC push_options   GCC target("avx2")   GCC pop_options
  ## P: the instructions allowed on top of the compiler's switches, the live ones last
  let w = s["#pragma".len .. ^1].strip
  if not w.startsWith("GCC "): return
  let what = w["GCC ".len .. ^1].strip
  if what.startsWith("push_options"): P.add P[^1]
  elif what.startsWith("pop_options"):
    if P.len > 1: P.setLen(P.len - 1)
  elif what.startsWith("reset_options"): P[^1] = ""
  elif what.startsWith("target"):
    var i = 1
    for part in what.split('"'):
      ## every second piece stands between quotes
      if i mod 2 == 0: P[^1].add (if P[^1].len > 0: "," else: "") & part
      inc i

proc addLine(L: var seq[Token], s: string, line: int, wanted: bool, pack: int = 0, target = "") {.role: parser.} =
  var
    i, j: int = 0
    kind: TokenKind = tkPunct
  while i < s.len:
    j = i + 1
    kind = tkPunct
    case s[i]
    of ' ', '\t', '\r', '\f', '\v':
      i = j
      continue
    of 'a'..'z', 'A'..'Z', '_', '$':
      kind = tkIdent
      while j < s.len and s[j] in IdentChars + {'$'}: inc j
    of '0'..'9':
      kind = tkNumber
      while j < s.len and (s[j] in IdentChars + {'.'} or
          (s[j] in {'+', '-'} and (s[j - 1] in {'p', 'P'} or s[j - 1] in {'e', 'E'} and not s[i ..< j].toLowerAscii.startsWith("0x")))): inc j
    of '"':
      kind = tkString
      j = quotedEnd(s, i)
    of '\'':
      kind = tkChar
      j = quotedEnd(s, i)
    else:
      if s.continuesWith(threeDots, i): j = i + 3
      elif i + 1 < s.len and s[i .. i + 1] in pairs: j = i + 2
    L.add Token(kind: kind, text: s[i ..< j], wanted: wanted, line: line, pack: pack, target: target)
    i = j

proc tokenize*(s: string): seq[Token] {.role: parser.} =
  ## Tokens of one piece of C text (a macro body).
  result = @[]
  addLine(result, s, 0, true)

proc readMarker(s: string): tuple[ok: bool, file: string, line: int] {.role: parser.} =
  ## `# 12 "file"` -> 12, file
  var
    q0: int = s.find('"')
    q1: int = s.rfind('"')
    n: string = ""
  if q0 < 0 or q1 <= q0: return
  n = s[1 ..< q0].strip
  if n.len == 0 or n.len > 9 or not n.allCharsInSet(Digits): return
  result = (true, s[q0 + 1 ..< q1].replace("\\\\", "\\").replace("\\\"", "\""), parseInt(n))

proc readDefine(L: var Lexed, s: string, wanted: bool) {.role: parser.} =
  ## `#define NAME body` or `#define NAME(a) body` (kept by name only).
  var
    rest: string = s["#define".len .. ^1].strip
    n: int = 0
  while n < rest.len and rest[n] in IdentChars: inc n
  if n == 0: return
  if n < rest.len and rest[n] == '(':
    if wanted: L.funcMacros.add rest[0 ..< n]
    return
  L.macros[rest[0 ..< n]] = Macro(name: rest[0 ..< n], body: rest[n .. ^1].strip, wanted: wanted)

proc lex*(text: string, isWanted: proc(file: string): bool): Lexed {.role: parser.} =
  ## text: output of the C preprocessor. isWanted: is this file ours?
  var
    packs: seq[int] = @[0]
    targets: seq[string] = @[""]
    wanted: bool = false
    line: int = 0
    marker: tuple[ok: bool, file: string, line: int] = (false, "", 0)
  for s in text.splitLines:
    inc line
    if s.len == 0: continue
    if s[0] != '#':
      addLine(result.tokens, s, line, wanted, packs[^1], targets[^1])
    elif s.startsWith("#pragma"):
      readPack(packs, s)
      readTarget(targets, s)
    elif s.startsWith("#define "):
      readDefine(result, s, wanted)
    elif s.startsWith("#undef "):
      result.macros.del s["#undef ".len .. ^1].strip
    else:
      marker = readMarker(s)
      if marker.ok:
        wanted = isWanted(marker.file)
        line = marker.line - 1
  result.tokens.add Token(kind: tkEnd, text: "", line: line)
