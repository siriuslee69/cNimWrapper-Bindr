## ---------------------------------------------------------------------------
## preprocess <- let the real C compiler expand the header
## ---------------------------------------------------------------------------
##
##   header.h ──▶ cc -E -dD ──▶ plain declarations + the #defines still alive
##
## Guessing at macros is where a hand-made reader goes wrong: in
## `typedef void (VKAPI_PTR *PFN_x)(...)` the word VKAPI_PTR is nothing at all
## on Linux and a calling convention on Windows. The compiler knows.

import std/[os, osproc, strutils, streams, atomics]
import ../types
import runePragmas

proc pickCompiler*(c: GenConfig): string {.role: configurator.} =
  ## --cc, then $CC, then the first compiler on the PATH.
  result = c.compiler
  if result.len == 0: result = getEnv("CC")
  if result.len == 0:
    for n in ["cc", "gcc", "clang"]:
      if findExe(n).len > 0: return n
  if result.len == 0: fail "no C compiler found: install gcc or clang, or pass --cc"

proc compilerArgs*(c: GenConfig): seq[string] {.role: helper.} =
  for d in c.includes: result.add "-I" & d
  for d in c.defines: result.add "-D" & d

const
  toolSeconds = 120      ## a compiler that needs longer is stuck

type
  Watch = object
    p: Process
    done: ptr Atomic[bool]
    late: ptr Atomic[bool]

proc watchTool(w: Watch) {.thread, role: actor.} =
  ## Ends the tool when its time is up; reading its output then stops as well.
  for i in 0 ..< toolSeconds * 20:
    if w.done[].load: return
    sleep 50
  w.late[].store true
  try: w.p.kill()
  except OSError: discard

proc runTool*(exe: string, args: openArray[string]): tuple[text, err: string, code: int] {.role: dataFetcher.} =
  ## Arguments are handed over one by one: no shell reads them.
  var
    p: Process = startProcess(exe, args = args, options = {poUsePath})
    done, late: Atomic[bool]
    watcher: Thread[Watch] = default(Thread[Watch])
  createThread(watcher, watchTool, Watch(p: p, done: addr done, late: addr late))
  p.inputStream.close()
  result.text = p.outputStream.readAll()
  result.err = p.errorStream.readAll()
  result.code = p.waitForExit()
  done.store true
  joinThread(watcher)
  if late.load: fail exe & " did not finish within " & $toolSeconds & " seconds"
  p.close()

proc expandHeader*(c: GenConfig): string {.role: dataFetcher.} =
  ## The header with every #include and #if carried out.
  var
    r: tuple[text, err: string, code: int] = ("", "", 0)
  if not fileExists(c.header): fail "no such header: " & c.header
  r = runTool(pickCompiler(c), @["-E", "-dD", "-x", "c", "-std=gnu11"] & compilerArgs(c) & @[c.header])
  if r.code != 0: fail "the C compiler refused " & c.header & ":\n" & r.err.strip
  result = r.text

proc wantedFiles*(c: GenConfig): proc(file: string): bool {.role: configurator.} =
  ## The header itself, plus everything named with --also.
  var
    main: string = absolutePath(c.header)
    extra: seq[string] = c.also
  result = proc(file: string): bool =
    result = file.len > 0 and file[0] != '<' and (absolutePath(file) == main or file == c.header)
    for e in extra:
      if result: return
      result = e in file
