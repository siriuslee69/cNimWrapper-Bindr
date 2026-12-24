## ---------------------------------------------------------------------------
## generate <- the whole way from a header to a checked Nim module
## ---------------------------------------------------------------------------
##
##   expand ─▶ lex ─▶ parse ─▶ facts ─▶ emit ─▶ ask both compilers ─▶ write
##                                               (sizes, offsets)     only if equal
##
##   x.nim          the module
##   x_layout.nim   the numbers as asserts: compile it on another platform
##   x.report.txt   what was left out, and why

import std/[os, strutils, sets, tables]
import ../types
import ../level0/lexer
import ../level1/preprocess
import ../level2/[cparse, contract, vkregistry]
import ../level3/[emit_raw, emit_safe, layout]
import runePragmas

type
  Generated* {.role: decision.} = object
    module*, layout*, report*: string
    companion*: string     ## C file for inline functions and checks, or ""
    functions*, exported*: int
    openLayout*: bool      ## the layout check is a file of its own

const
  bundled = {
    "tiny_aes": staticRead("../../contracts/tiny_aes.contract"),
    "blake2": staticRead("../../contracts/blake2.contract"),
    "openssl_buffer": staticRead("../../contracts/openssl_buffer.contract"),
    "openssl_sha": staticRead("../../contracts/openssl_sha.contract"),
    "sodium_sha": staticRead("../../contracts/sodium_sha.contract"),
    "sodium_utils": staticRead("../../contracts/sodium_utils.contract"),
    "oqs_common": staticRead("../../contracts/oqs_common.contract")}
    ## `--contract tiny_aes`: the contracts that come with Bindr

proc readFacts(c: GenConfig, F: seq[Decl]): Contract {.role: dataFetcher.} =
  var
    known: HashSet[string] = initHashSet[string]()
  for d in F: known.incl d.name
  if c.registry.len > 0: return readRegistry(c.registry, known)
  if c.contract.len > 0:
    for (name, text) in bundled:
      if name == c.contract: return readContract(text, name & ".contract")
    if not fileExists(c.contract): fail "no such contract: " & c.contract
    return readContract(readFile(c.contract), c.contract)
  result = Contract(threads: trLock)

proc generate*(c: GenConfig): Generated {.role: metaOrchestrator.} =
  ## c: header, contract and options. Raises BindrError with one clear reason.
  var
    L: Lexed = lex(expandHeader(c), wantedFiles(c))
    U: Unit = parseUnit(L.tokens, L.macros, strict = false)
    E: Emitter = Emitter()
    F: seq[Decl] = @[]
    C: Contract = Contract()
    consts, funcs, types: string = ""
    safe: tuple[code: string, left: seq[string]] = ("", @[])
    imports: string = ""
    helper: string = ""
    sizes: seq[string] = @[]
    module: string = splitFile(c.output).name
  E = initEmitter(U, c.raw)
  F = E.wantedFunctions(c.only, c.load)
  if F.len == 0 and U.decls.len == 0: fail "nothing to wrap in " & c.header
  if not c.raw:
    C = readFacts(c, F)
    E.exportAll = C.open
    E.hideRaw(C, F)
  helper = companion(F, c, C.checks)
  consts = E.constBlock
  funcs = E.functionBlock(F, c)
  if not c.raw: safe = E.safeBlock(C, F)
  if F.len > 0 and safe.left.len == F.len and C.nimCode.len == 0:
    fail "no function here is safe without a contract (first: " & safe.left[0] & "); see --contract and --raw"
  if c.raw or C.open: E.needAll()
  types = E.typeBlock(C.defaults)
  if not c.raw:
    imports = "import std/atomics\n" & (if C.threads == trLock: "import std/locks\n" else: "")
  result.module = prelude(c, helper.len > 0) & imports & "\n" & consts & "\n" & types & "\n" & funcs & "\n" & safe.code & C.nimCode
  result.openLayout = c.raw or C.open
  sizes = probeLines(E, c)
  result.module.add E.bitProbe(sizes)
  result.layout = nimProbe(E, sizes, (if result.openLayout: module else: ""))
  if not result.openLayout: result.module.add "\n" & result.layout
  result.companion = helper
  result.functions = F.len
  result.exported = (if c.raw: F.len else: F.len - safe.left.len)
  for s in U.skipped: result.report.add "not understood  " & s & "\n"
  for s in L.funcMacros: result.report.add "macro           " & s & " (write it in the contract's nim: part if you need it)\n"
  for s in safe.left: result.report.add "no contract     " & s & "\n"

proc checkCompanion*(file: string, c: GenConfig) {.role: actor.} =
  ## Refuses now what would stop the user's build later.
  let r = runTool(pickCompiler(c), @["-w", "-fsyntax-only"] & compilerArgs(c) & @[file])
  if r.code != 0: fail "the C part does not compile:\n" & r.err[0 ..< min(1500, r.err.len)]

proc checkNim*(file, layout: string, exported: bool) {.role: actor.} =
  ## Lets Nim read the module and compare the layout. A private struct cannot
  ## be compared from outside, so those modules carry the check inside.
  var
    r: tuple[text, err: string, code: int] = ("", "", 0)
    target: string = (if exported: layout else: file)
  r = runTool("nim", ["check", "--hints:off", "--warnings:off", "--path:" & parentDir(file), target])
  if r.code != 0:
    var L: seq[string] = @[]
    for s in (r.text & r.err).splitLines:
      if "Error" in s and L.len < 6: L.add s
    fail "Nim refuses the generated module:\n" & L.join("\n")
