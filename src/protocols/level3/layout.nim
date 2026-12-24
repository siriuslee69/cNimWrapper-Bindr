## ---------------------------------------------------------------------------
## layout <- does Nim put every field where C puts it?
## ---------------------------------------------------------------------------
##
##   for each struct:   C compiler says   sizeof 56, usage at 32
##                      Nim says          sizeof 56, usage at 32     -> ok
##
## A field one byte off is the worst fault a binding can have: everything
## compiles, and the C side reads its neighbour. So Bindr asks both compilers
## and writes nothing when they disagree.

import std/[os, strutils, tables]
import ../types
import ../level0/names
import ../level1/preprocess
import ./emit_raw
import runePragmas

proc cName(d: Decl, D: Table[string, string]): string {.role: parser.} =
  ## How C code writes this record; "" when it has no name of its own.
  if d.name in D: return D[d.name]
  if "anon" in d.name: return ""
  result = (if d.isUnion: "union " else: "struct ") & d.name

proc cProbe(E: Emitter, c: GenConfig): string {.role: parser.} =
  ## A C file that only compiles when nothing is wrong prints the numbers.
  var
    D: Table[string, string] = E.typedefsOf
    n: string = ""
  result = "#include <stdio.h>\n#include <stddef.h>\n#include " & absolutePath(c.header).escape & "\nint main(void) {\n"
  for d in E.completeRecords:
    n = cName(d, D)
    if n.len == 0: continue
    result.add "  printf(\"" & d.name & " =size %zu\\n\", sizeof(" & n & "));\n"
    for f in d.fields:
      if f.bits == 0 and not f.name.startsWith("anon"):
        result.add "  printf(\"" & d.name & " " & f.name & " %zu\\n\", offsetof(" & n & ", " & f.name & "));\n"
  result.add "  return 0;\n}\n"

proc cNumbers(E: Emitter, c: GenConfig, dir: string): seq[string] {.role: dataFetcher.} =
  var
    src: string = dir / "bindr_probe.c"
    exe: string = dir / "bindr_probe".addFileExt(ExeExt)
    r: tuple[text, err: string, code: int] = ("", "", 0)
  writeFile(src, cProbe(E, c))
  r = runTool(pickCompiler(c), @["-w", "-std=gnu11"] & compilerArgs(c) & @[src, "-o", exe])
  if r.code != 0: fail "the layout probe did not compile:\n" & r.err[0 ..< min(1500, r.err.len)]
  r = runTool(exe, [])
  if r.code != 0: fail "the layout probe did not run"
  result = r.text.strip.splitLines

proc nimProbe*(E: var Emitter, lines: seq[string], module: string): string {.role: parser.} =
  ## The same numbers as `doAssert`s, evaluated while Nim compiles.
  ## module: "" puts the check at the end of the module itself (private structs).
  result = "## The sizes and places the C compiler reported. It stops where Nim and C disagree.\n" &
    (if module.len > 0: "import " & module & "\n" else: "") & "static:\n  discard\n"
  for s in lines:
    if E.hasBits(CType(kind: ckRecord, name: s.split(' ')[0])): continue
    let W = s.split(' ')
    if W.len != 3: continue
    let nim = E.recordName(W[0])
    if W[1] == "=size":
      result.add "  doAssert sizeof(" & nim & ") == " & W[2] & ", \"" & W[0] & " has another size in C\"\n"
    else:
      result.add "  doAssert offsetOf(" & nim & ", " & quoted(W[1]) & ") == " & W[2] & ", \"" & W[0] & "." & W[1] &
        " sits elsewhere in C\"\n"

proc bitProbe*(E: var Emitter, lines: seq[string]): string {.role: parser.} =
  ## Structs with bit fields are compared when the program starts; the C
  ## compiler removes the test when it holds.
  for s in lines:
    let W = s.split(' ')
    if W.len != 3 or W[1] != "=size" or not E.hasBits(CType(kind: ckRecord, name: W[0])): continue
    result.add "doAssert sizeof(" & E.recordName(W[0]) & ") == " & W[2] & ", \"" & W[0] & " has another size in C\"\n"

proc probeLines*(E: Emitter, c: GenConfig): seq[string] {.role: orchestrator.} =
  ## Runs the C side in a private temporary folder.
  var
    dir: string = getTempDir() / "bindr_" & $getCurrentProcessId()
  if E.completeRecords.len == 0: return @[]
  createDir(dir)
  defer: removeDir(dir)
  result = cNumbers(E, c, dir)
