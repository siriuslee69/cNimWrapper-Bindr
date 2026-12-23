import std/[strutils, sets]
import ../types
import ../name_mangle
import ../level1/tokenizer

type ScalarProc = object
  name: string
  returnsInt: bool
  args: seq[string]

proc prototypeWords(header: string): seq[string] =
  ## Accept a plain declaration list, optionally enclosed in a single include guard.
  var
    lines: seq[seq[string]] = @[]
    current: seq[string] = @[]
  for part in tokenizeC(header):
    if part.kind != tkNewline:
      current.add part.text
    elif current.len > 0:
      lines.add move(current)
  if current.len > 0: lines.add current
  var
    first = 0
    limit = lines.len
  if limit > 0 and lines[0] == @["#", "pragma", "once"]: inc first
  if limit - first >= 3 and lines[first].len == 3 and lines[first][0..1] == @["#", "ifndef"]:
    var guard = lines[first][2]
    if not isValidIdent(guard) or lines[first+1] != @["#", "define", guard] or
        lines[^1] != @["#", "endif"]: return
    first += 2
    dec limit
  for i in first ..< limit: result.add lines[i]

proc readPrototype(words: seq[string], pos: var int, decl: var ScalarProc): bool =
  if pos + 4 >= words.len or words[pos] notin ["int", "void"] or words[pos+2] != "(": return
  decl.name = words[pos+1]
  decl.returnsInt = words[pos] == "int"
  if not isValidIdent(decl.name) or sanitizeIdent(decl.name, "c_") != decl.name or
      decl.name.contains("__"): return
  pos += 3
  if words[pos] == "void":
    inc pos
  else:
    while pos + 2 < words.len:
      if words[pos] != "int" or not isValidIdent(words[pos+1]) or
          words[pos+1] in ["int", "void"] or words[pos+1] in decl.args: return
      decl.args.add words[pos+1]
      pos += 2
      if words[pos] != ",": break
      if pos+1 >= words.len or words[pos+1] != "int": return
      inc pos
    if decl.args.len == 0: return
  if pos + 1 >= words.len or words[pos] != ")" or words[pos+1] != ";": return
  pos += 2
  result = true

proc emitScalar(decl: ScalarProc, nativeName, pragma: string): seq[string] =
  var
    arguments, nativeParams, publicParams, checks: seq[string] = @[]
    nativeReturn = if decl.returnsInt: ": cint" else: ""
    publicReturn = if decl.returnsInt: ": int" else: ""
  for i in 0 ..< decl.args.len:
    var arg = "arg" & $i
    publicParams.add arg & ": int"
    nativeParams.add arg & ": cint"
    arguments.add "cint(" & arg & ")"
    checks.add "  if " & arg & " < int(low(cint)) or " & arg & " > int(high(cint)):"
    checks.add "    raise newException(ValueError, \"argument outside native int range\")"
  result.add "proc " & nativeName & "(" & nativeParams.join(", ") & ")" & nativeReturn &
    " {.importc: " & decl.name.escape & pragma & ".}"
  result.add "proc " & decl.name & "*(" & publicParams.join(", ") & ")" & publicReturn & " ="
  result.add checks
  result.add "  withLock bindrLock:"
  var call = nativeName & "(" & arguments.join(", ") & ")"
  result.add(if decl.returnsInt: "    result = int(" & call & ")" else: "    " & call)

proc scalarModule*(header, path: string): seq[string] =
  ## Reject the whole header if any declaration falls outside the by-value subset.
  var
    words = prototypeWords(header)
    lines = @["import std/locks", "var bindrLock: Lock", "initLock(bindrLock)"]
    names = initHashSet[string]()
    pos = 0
    pragma = ", cdecl"
  if path.len > 0: pragma.add ", header: " & path.escape
  while pos < words.len:
    var decl = ScalarProc()
    if not readPrototype(words, pos, decl): return
    var normalized = decl.name.toLowerAscii.replace("_", "")
    if normalized.startsWith("bindr") or normalized in names: return
    names.incl normalized
    lines.add emitScalar(decl, "bindrCall" & $names.len, pragma)
  if names.len > 0: result = lines
