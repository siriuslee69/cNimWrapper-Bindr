## ---------------------------------------------------------------------------
## bindr <- C header in, Nim module out
## ---------------------------------------------------------------------------
##
##   bindr aes.h aes.nim --contract aes.contract     safe calls only
##   bindr vulkan.h vulkan.nim --registry vk.xml     safe calls from Khronos' facts
##   bindr foo.h foo.nim --raw                       every C function as it is

import std/[os, strutils]
import src/protocols/types
import src/protocols/level4/generate
import src/protocols/level2/wayland
import runePragmas

export types, generate

const
  usage = """
bindr <header.h> <out.nim> [options]

  --contract FILE     facts the header leaves out (README, "The contract")
  --registry vk.xml   the same facts from Khronos' registry
  --raw               export every C function unchanged; nothing is checked
  --dynlib NAME       open the library when the program starts
  --table NAME        a table filled at run time by loadNAME(find)
  --winapi            the Windows calling convention on Windows
  --only PREFIX       keep functions with this prefix (may be repeated)
  --also PART         wrap files whose path holds PART as well (may be repeated)
  -I DIR  -D NAME[=V] as for the C compiler
  --cc NAME           which C compiler to ask

bindr wayland <out.nim> <protocol.xml>...     client side of Wayland protocols"""

proc readArgs(A: seq[string]): GenConfig {.role: sanitizer.} =
  var
    i: int = 0
    rest: seq[string] = @[]
  proc value(): string =
    inc i
    if i >= A.len: fail A[i - 1] & " needs a value"
    result = A[i]
  while i < A.len:
    case A[i]
    of "--contract": result.contract = value()
    of "--registry": result.registry = value()
    of "--raw": result.raw = true
    of "--winapi": result.winapi = true
    of "--dynlib":
      result.load = lmDynlib
      result.library = value()
    of "--table":
      result.load = lmTable
      result.library = value()
    of "--only": result.only.add value()
    of "--also": result.also.add value()
    of "-I": result.includes.add value()
    of "-D": result.defines.add value()
    of "--cc": result.compiler = value()
    else:
      if A[i].startsWith("-I") and A[i].len > 2: result.includes.add A[i][2 .. ^1]
      elif A[i].startsWith("-D") and A[i].len > 2: result.defines.add A[i][2 .. ^1]
      elif A[i].startsWith("-"): fail "unknown option " & A[i]
      else: rest.add A[i]
    inc i
  if rest.len != 2: fail usage
  result.header = rest[0]
  result.output = rest[1]
  if not result.output.endsWith(".nim"): fail "the output must be a .nim file"
  if result.raw and (result.contract.len > 0 or result.registry.len > 0): fail "--raw takes no contract"
  if not fileExists(result.header): fail "no such header: " & result.header
  for f in [result.header, result.contract, result.registry]:
    if f.len > 0 and fileExists(f) and fileExists(result.output) and sameFile(f, result.output):
      fail "input and output are the same file: " & f

proc replaceFile(path, text: string) {.role: dataWriter.} =
  ## Written beside the target, then renamed: a stopped run leaves the old file.
  writeFile(path & ".new", text)
  moveFile(path & ".new", path)

proc wrapHeader*(c: GenConfig): Generated {.role: metaOrchestrator.} =
  ## Generates, lets Nim check the result in a private folder, then writes it.
  var
    dir: string = getTempDir() / "bindr_out_" & $getCurrentProcessId()
    name: string = splitFile(c.output).name
    base: string = c.output.changeFileExt("")
  result = generate(c)
  createDir(dir)
  defer: removeDir(dir)
  writeFile(dir / name & ".nim", result.module)
  writeFile(dir / name & "_layout.nim", result.layout)
  if result.companion.len > 0:
    writeFile(dir / name & "_inline.c", result.companion)
    checkCompanion(dir / name & "_inline.c", c)
  if getEnv("BINDR_KEEP").len > 0: copyDir(dir, getEnv("BINDR_KEEP"))
  checkNim(dir / name & ".nim", dir / name & "_layout.nim", result.openLayout)
  if result.companion.len > 0: replaceFile(base & "_inline.c", result.companion)
  replaceFile(c.output, result.module)
  if result.openLayout: replaceFile(base & "_layout.nim", result.layout)
  replaceFile(base & ".report.txt", result.report)

proc main() {.role: orchestrator.} =
  var
    A: seq[string] = commandLineParams()
    c: GenConfig = GenConfig()
    g: Generated = Generated()
  try:
    if A.len > 0 and A[0] == "wayland":
      if A.len < 3: fail usage
      replaceFile(A[1], waylandModule(A[2 .. ^1]))
      echo "wrote ", A[1]
      return
    c = readArgs(A)
    g = wrapHeader(c)
    echo "wrote ", c.output, ": ", g.exported, " of ", g.functions, " functions"
    if g.exported < g.functions: echo "  the rest needs a contract: ", c.output.changeFileExt("report.txt")
  except BindrError, IOError, OSError:
    stderr.writeLine "bindr: " & getCurrentExceptionMsg()
    quit 1

when isMainModule: main()
