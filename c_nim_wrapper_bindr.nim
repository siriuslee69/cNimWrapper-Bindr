import src/protocols/level5/scalar_module
import src/protocols/level5/safe_module
import os
import strutils
import src/protocols/level1/debugger
import src/protocols/types
import src/protocols/level1/tokenizer
import src/protocols/level1/utils
import src/protocols/level2/parser_core
import src/protocols/level5/default_parsers

proc defaultConfig*(): WrapperConfig =
  ## returns the default wrapper config
  ## Enables template and comment emission by default.
  var
    cfg: WrapperConfig = WrapperConfig(emitTemplates: true, emitComments: true,
      rawBindings: defined(bindrRawOnly), emitIncludeImports: true, outputModuleStem: "")
  result = cfg

proc wrapTextState*(a: string, b: WrapperConfig): ParserState =
  ## a: input C source text
  ## b: wrapper config
  ## Tokenizes and parses input C text into a parser state.
  ## Example: `wrapTextState("int foo(void);", defaultConfig())` yields output lines.
  var
    config = b
    contract = b.contractSource
  if not config.rawBindings:
    config.emitIncludeImports = false
    if contract.len == 0:
      contract = builtinContract(a)
    if contract.strip.len == 0:
      result = initState(@[], config)
      result.output = scalarModule(a, b.headerPath)
      if result.output.len > 0: return
      raise newException(ValueError, "no reviewed safe contract for this header; supply --contract FILE or explicitly select --raw")
  var
    tokens = tokenizeC(a)
    state = initState(tokens, config)
    registry = buildDefaultRegistry()
  parseAll(state, registry)
  const managedSupport = staticRead("src/protocols/level5/managed_handle.nim.inc")
  if config.rawBindings:
    when not defined(bindrRawOnly):
      state.output.add managedSupport
  else:
    state.output = privateDeclarations(state.output)
    if b.headerPath.len > 0:
      state.output.insert("const bindrHeader = " & b.headerPath.escape, 0)
    state.output.add privateDeclarations(managedSupport.splitLines)
    const ownedApi = staticRead("src/protocols/level5/owned_api.nim.inc")
    state.output.add ownedApi
    state.output.add contract
  result = state

proc wrapText*(a: string, b: WrapperConfig): seq[string] =
  ## a: input C source text
  ## b: wrapper config
  ## Tokenizes and parses input C text into Nim output lines.
  ## Example: `wrapText("int foo(void);", defaultConfig())` yields a proc line.
  var
    state: ParserState = wrapTextState(a, b)
  result = state.output

proc rejectAlias(source, destination: string) =
  if fileExists(source) and fileExists(destination) and sameFile(source, destination):
    raise newException(ValueError, "input and output files must be separate: " & destination)

proc wrapFile*(a: string, b: string, c: WrapperConfig) =
  ## a: input file path
  ## b: output file path
  ## c: wrapper config
  ## Reads a C header file and writes a Nim wrapper file.
  var
    inputText: string = readFile(a)
    cfg: WrapperConfig = c
    state: ParserState
    outputText: string = ""
  rejectAlias(a, b)
  rejectAlias(a, debugPathFor(b))
  rejectAlias(b, debugPathFor(b))
  cfg.headerPath = absolutePath(a)
  if cfg.headerPath.find({'\n', '\r', '"'}) >= 0:
    raise newException(ValueError, "header path contains an invalid C include character")
  cfg.outputModuleStem = toLowerAscii(splitFile(b).name)
  state = wrapTextState(inputText, cfg)
  outputText = state.output.join("\n")
  writeFile(b, outputText)
  writeDebugJson(b, state.debugEntries)

proc main*() =
  ## entry point for CLI usage
  ## Parses CLI args and runs a file-to-file wrapper pass.
  ## Example: `cNimWrapper input.h output.nim`.
  var
    args: seq[string] = commandLineParams()
    inputPath: string = ""
    outputPath: string = ""
    config: WrapperConfig
  config = defaultConfig()
  if args.len < 2:
    quit("usage: cNimWrapper <input.h> <output.nim> [--raw | --contract FILE]", 1)
  inputPath = args[0]
  outputPath = args[1]
  try:
    if not outputPath.endsWith(".nim"):
      raise newException(ValueError, "choose a separate .nim output file")
    if args.len == 3 and args[2] == "--raw":
      config.rawBindings = true
    elif args.len == 4 and args[2] == "--contract":
      rejectAlias(args[3], outputPath)
      rejectAlias(args[3], debugPathFor(outputPath))
      config.contractSource = readFile(args[3])
      if config.contractSource.strip.len == 0:
        raise newException(ValueError, "empty binding contract")
    elif args.len != 2:
      raise newException(ValueError, "expected --raw or --contract FILE")
    wrapFile(inputPath, outputPath, config)
  except CatchableError as err:
    quit(err.msg, 1)
  echo "wrote: " & outputPath

when isMainModule:
  main()

