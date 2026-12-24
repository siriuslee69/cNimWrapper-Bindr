## ---------------------------------------------------------------------------
## contract <- reads x.contract: what the header does not say
## ---------------------------------------------------------------------------
##
##   threads any                                    how the library may be called
##   owner Buffer = BUF_MEM_new -> BUF_MEM_free     who frees it
##   owner Font = openFile | openMemory -> close    two ways to make one
##   owner Image in Device = mkImage -> rmImage     Device stays until Image is gone
##   fn SHA256(d: in[n], md: out[32]) -> nonnil as sha256
##   open                                           export the raw names as well
##   check AES_KEYLEN == 16                         refuse to build when it is not so
##   nim:                                           the rest is Nim, taken as it is
##
## Words for a parameter:  in[n]  out[n]  inout[n]  list[n]  in  out  text
##                         borrow X  exclusive X  take X  handle  nil   + align 16
## Words for a result:     value ignore zero nonnil positive truezero text own X

import std/[strutils, tables]
import ../types
import runePragmas

const
  paramWords = {"plain": prPlain, "in": prIn, "out": prOut, "inout": prInOut, "list": prList,
    "text": prText, "borrow": prBorrow, "exclusive": prExclusive, "take": prTake, "handle": prHandle, "nil": prNil}.toTable
  resultWords = {"value": rrValue, "ignore": rrIgnore, "zero": rrZero, "nonnil": rrNonNil,
    "positive": rrPositive, "truezero": rrTrueIfZero, "text": rrText, "own": rrOwn}.toTable
  threadWords = {"lock": trLock, "any": trAny, "one": trOne}.toTable
  maxContractBytes = 4 * 1024 * 1024

proc bad(path: string, line: int, m: string) {.noreturn, role: helper.} =
  fail path & "(" & $line & "): " & m

proc isName(s: string): bool {.role: parser.} =
  result = s.len > 0 and s[0] in IdentStartChars and s.allCharsInSet(IdentChars)

proc readFact(s, path: string, line: int): ParamFact {.role: parser.} =
  ## `in[n] align 16`, `borrow Device`
  var
    W: seq[string] = s.splitWhitespace
    word: string = ""
    i: int = 0
  if W.len == 0: bad(path, line, "a parameter without a word")
  word = W[0]
  if '[' in word:
    i = word.find('[')
    if not word.endsWith("]"): bad(path, line, "missing ] in " & word)
    result.count = word[i + 1 ..< word.high]
    word = word[0 ..< i]
    if not (result.count.isName or (result.count.len in 1 .. 9 and result.count.allCharsInSet(Digits))):
      bad(path, line, "a count is the name of a parameter or a number, not '" & result.count & "'")
  if word notin paramWords: bad(path, line, "unknown word '" & word & "'")
  result.role = paramWords[word]
  i = 1
  if result.role in {prBorrow, prExclusive, prTake}:
    if W.len < 2 or not W[1].isName: bad(path, line, word & " needs the name of an owner")
    result.owner = W[1]
    i = 2
  if result.role == prOut and result.count.len == 0: result.role = prOutOne
  if result.role == prList and not result.count.isName: bad(path, line, "list[...] needs the count parameter")
  if i < W.len:
    if W.len != i + 2 or W[i] != "align" or W[i + 1] notin ["2", "4", "8", "16", "32", "64"]:
      bad(path, line, "expected 'align 16' at the end")
    result.align = parseInt(W[i + 1])

proc readFn(s, path: string, line: int): FnFact {.role: parser.} =
  ## name(p: fact, ...) -> result as nimName threads any
  var
    open: int = s.find('(')
    close: int = s.rfind(')')
    W: seq[string] = @[]
    i, colon: int = 0
  if open < 1 or close < open: bad(path, line, "expected fn name(...)")
  result.cName = s[0 ..< open].strip
  result.line = line
  if not result.cName.isName: bad(path, line, "not a function name: " & result.cName)
  result.nimName = result.cName
  if s[open + 1 ..< close].strip.len > 0:
    for part in s[open + 1 ..< close].split(','):
      colon = part.find(':')
      if colon < 1: bad(path, line, "expected 'name: word' but found '" & part.strip & "'")
      result.params[part[0 ..< colon].strip] = readFact(part[colon + 1 .. ^1], path, line)
  W = s[close + 1 .. ^1].splitWhitespace
  while i < W.len:
    if i + 1 >= W.len: bad(path, line, "something is missing after " & W[i])
    case W[i]
    of "->":
      if W[i + 1] notin resultWords: bad(path, line, "unknown result word '" & W[i + 1] & "'")
      result.result = resultWords[W[i + 1]]
      if result.result == rrOwn:
        if i + 2 >= W.len or not W[i + 2].isName: bad(path, line, "own needs the name of an owner")
        result.resultOwner = W[i + 2]
        inc i
    of "as":
      if not W[i + 1].isName: bad(path, line, "not a name: " & W[i + 1])
      result.nimName = W[i + 1]
    of "threads":
      if W[i + 1] notin threadWords: bad(path, line, "threads is any, lock or one")
      result.threads = threadWords[W[i + 1]]
      result.hasThreads = true
    else: bad(path, line, "unexpected '" & W[i] & "'")
    i += 2

proc readOwner(s, path: string, line: int): OwnerFact {.role: parser.} =
  ## Buffer in Device = create -> release
  var
    H: seq[string] = s.split('=')
    T: seq[string] = @[]
    N: seq[string] = @[]
    C: seq[string] = @[]
  if H.len != 2: bad(path, line, "expected owner Name = create -> release")
  N = H[0].splitWhitespace
  T = H[1].split("->")
  if T.len != 2 or not T[1].strip.isName: bad(path, line, "expected create -> release")
  for c in T[0].split('|'):
    if not c.strip.isName: bad(path, line, "expected create -> release")
    C.add c.strip
  if N.len notin [1, 3] or not N[0].isName or (N.len == 3 and (N[1] != "in" or not N[2].isName)):
    bad(path, line, "expected owner Name or owner Name in Parent")
  result = OwnerFact(name: N[0], create: C[0], more: C[1 .. ^1], release: T[1].strip, line: line,
    parent: (if N.len == 3: N[2] else: ""))

proc readContract*(text, path: string): Contract {.role: sanitizer.} =
  ## Checks every line; the first bad one stops the run with its place.
  var
    line: int = 0
    s, word, rest: string = ""
    f: FnFact = FnFact()
    o: OwnerFact = OwnerFact()
  if text.len > maxContractBytes: fail path & ": larger than 4 MB"
  result.path = path
  for raw in text.splitLines:
    inc line
    if result.nimCode.len > 0 or word == "nim:":
      result.nimCode.add raw & "\n"
      continue
    s = raw.split('#')[0].strip
    if s.len == 0: continue
    word = s.split({' ', '\t'}, 1)[0]
    rest = s[word.len .. ^1].strip
    case word
    of "threads":
      if rest notin threadWords: bad(path, line, "threads is any, lock or one")
      result.threads = threadWords[rest]
    of "owner":
      o = readOwner(rest, path, line)
      if o.name in result.owners: bad(path, line, "owner " & o.name & " is named twice")
      result.owners[o.name] = o
    of "fn":
      f = readFn(rest, path, line)
      if f.cName in result.fns: bad(path, line, f.cName & " is described twice")
      result.fns[f.cName] = f
    of "open": result.open = true
    of "check":
      if rest.len == 0 or not rest.allCharsInSet(IdentChars + {' ', '=', '!', '<', '>', '&', '|', '(', ')', '+', '-', '*'}):
        bad(path, line, "check wants a plain C condition")
      result.checks.add rest
    of "nim:": discard
    else: bad(path, line, "unknown line '" & word & "'")
  for name, x in result.owners:
    if x.parent.len > 0 and x.parent notin result.owners: bad(path, x.line, "unknown parent " & x.parent)
