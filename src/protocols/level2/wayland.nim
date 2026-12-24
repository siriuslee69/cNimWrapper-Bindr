## ---------------------------------------------------------------------------
## wayland <- protocol XML -> the client side as one Nim module
## ---------------------------------------------------------------------------
##
##   <interface name="wl_surface">             WlSurface* = distinct pointer
##     <request name="attach">  opcode 0       proc attach*(o: WlSurface; buffer: WlBuffer; ...)
##     <event name="enter">                    WlSurfaceEvents(enter: proc(output: WlOutput) = ...)
##
## A message is described to libwayland by a short code string:
##   u unsigned  i int  f fixed  s text  o object  n new object  a bytes  h file
##   `?` in front: may be null; a number at the start: since that version

import std/[os, xmlparser, strutils, sets]
import std/xmltree except escape
import ../types
import ../level0/names
import runePragmas

const
  support = staticRead("../../support/wayland.nim.inc")
  codes = {"int": 'i', "uint": 'u', "fixed": 'f', "string": 's', "object": 'o', "new_id": 'n', "array": 'a', "fd": 'h'}

type
  WlArg = object
    name, kind, iface: string
    nullable: bool
  WlMsg = object
    name: string
    since: int
    destroys: bool
    args: seq[WlArg]
  WlIface = object
    name: string
    version: int
    requests, events: seq[WlMsg]
    enums: seq[tuple[name, value: string]]

proc camel(s: string, upper: bool): string {.role: helper.} =
  ## wl_surface -> WlSurface / wlSurface
  var
    up: bool = upper
  for c in s:
    if c == '_': up = true
    else:
      result.add (if up: c.toUpperAscii else: c)
      up = false

proc checkName(s, path: string) {.role: sanitizer.} =
  ## Names go into source text: letters, digits and _ only.
  if s.len == 0 or s.len > 100 or not s.allCharsInSet(IdentChars): fail path & ": bad name '" & s & "'"

proc code(k: string): char {.role: parser.} =
  for (n, c) in codes:
    if n == k: return c
  fail "unknown argument type " & k

proc readMsg(n: XmlNode, path: string): WlMsg {.role: parser.} =
  result = WlMsg(name: n.attr("name"), since: 1, destroys: n.attr("type") == "destructor")
  checkName(result.name, path)
  if n.attr("since").len > 0: result.since = parseInt(n.attr("since"))
  for a in n.findAll("arg"):
    checkName(a.attr("name"), path)
    if a.attr("interface").len > 0: checkName(a.attr("interface"), path)
    result.args.add WlArg(name: a.attr("name"), kind: a.attr("type"), iface: a.attr("interface"),
      nullable: a.attr("allow-null") == "true")

proc readProtocol(path: string): seq[WlIface] {.role: parser.} =
  var
    root: XmlNode = loadXml(path)
    I: WlIface = WlIface()
  for n in root.findAll("interface"):
    I = WlIface(name: n.attr("name"), version: parseInt(n.attr("version")))
    checkName(I.name, path)
    for c in n:
      if c.kind != xnElement: continue
      if c.tag == "request": I.requests.add readMsg(c, path)
      elif c.tag == "event": I.events.add readMsg(c, path)
      elif c.tag == "enum":
        for e in c.findAll("entry"):
          I.enums.add ((I.name & "_" & c.attr("name") & "_" & e.attr("name")).toUpperAscii, e.attr("value"))
    result.add I

proc signature(m: WlMsg): string {.role: parser.} =
  if m.since > 1: result.add $m.since
  for a in m.args:
    if a.kind == "new_id" and a.iface.len == 0: result.add "su"
    if a.nullable: result.add '?'
    result.add code(a.kind)

proc typeSlots(m: WlMsg): seq[string] {.role: parser.} =
  ## The interface of each argument; "" where there is none.
  for a in m.args:
    if a.kind == "new_id" and a.iface.len == 0: result.add ["", ""]
    result.add (if a.kind in ["object", "new_id"]: a.iface else: "")

proc nimType(a: WlArg, known: HashSet[string]): string {.role: parser.} =
  case a.kind
  of "int": "int32"
  of "uint": "uint32"
  of "fixed": "float64"
  of "string": "string"
  of "array": "seq[byte]"
  of "fd": "cint"
  else: (if a.iface in known: camel(a.iface, true) else: "pointer")

proc cType(a: WlArg): string {.role: parser.} =
  case a.kind
  of "int", "fixed": "int32"
  of "uint": "uint32"
  of "string": "cstring"
  of "array": "ptr WlArray"
  of "fd": "cint"
  else: "pointer"

proc tables(P: seq[WlIface], known: HashSet[string]): string {.role: parser.} =
  ## The descriptions libwayland wants, filled in once at start.
  result = "var\n"
  for I in P: result.add "  " & camel(I.name, false) & "Interface*: WlInterface\n"
  result.add "\ntemplate wlTypes(A: varargs[ptr WlInterface]): untyped =\n" &
    "  let p = cast[ptr UncheckedArray[ptr WlInterface]](allocShared0(sizeof(pointer) * max(1, A.len)))\n" &
    "  for i, x in A: p[i] = x\n  p\n" &
    "proc wlMessages(n: int): ptr UncheckedArray[WlMessage] =\n" &
    "  cast[ptr UncheckedArray[WlMessage]](allocShared0(sizeof(WlMessage) * max(1, n)))\n\nproc fillInterfaces() =\n"
  for I in P:
    let v = camel(I.name, false) & "Interface"
    result.add "  " & v & " = WlInterface(name: " & I.name.escape & ", version: " & $I.version & ", methodCount: " &
      $I.requests.len & ", methods: wlMessages(" & $I.requests.len & "), eventCount: " & $I.events.len &
      ", events: wlMessages(" & $I.events.len & "))\n"
    for (field, M) in [("methods", I.requests), ("events", I.events)]:
      for i, m in M:
        var T: seq[string] = @[]
        for t in typeSlots(m):
          T.add (if t in known: "addr " & camel(t, false) & "Interface" else: "nil")
        result.add "  " & v & "." & field & "[" & $i & "] = WlMessage(name: " & m.name.escape & ", signature: " &
          signature(m).escape & ", types: wlTypes(" & T.join(", ") & "))\n"
  result.add "fillInterfaces()\n"

proc request(I: WlIface, m: WlMsg, op: int, known: HashSet[string]): string {.role: parser.} =
  ## One request as a routine.
  var
    T: string = camel(I.name, true)
    P, C: seq[string] = @[]
    made: string = ""
    target: string = "nil"
    version: string = "wlVersion(pointer(o))"
    n: string = ""
  P.add "o: " & (if m.destroys: "var " else: "") & T
  for a in m.args:
    n = argName(camel(a.name, false))
    case a.kind
    of "new_id":
      if a.iface.len == 0:
        # wl_registry.bind: the caller says which interface
        P.add ["target: ptr WlInterface", "version: uint32"]
        C.add ["wlBits(cast[pointer](target.name))", "wlBits(version)", "0'u64"]
        made = "pointer"
        target = "target"
        version = "version"
      else:
        made = nimType(a, known)
        target = (if a.iface in known: "addr " & camel(a.iface, false) & "Interface" else: "nil")
        C.add "0'u64"
    of "object":
      P.add n & ": " & nimType(a, known)
      C.add "wlBits(pointer(" & n & "))"
    of "string":
      P.add n & ": string"
      C.add "wlBits(cast[pointer](cstring(" & n & ")))"
    of "fixed":
      P.add n & ": float64"
      C.add "wlBits(wlFixed(" & n & "))"
    of "array":
      P.add n & ": openArray[byte]"
      C.add "wlBits(addr bindrBytes)"
    of "fd":
      P.add n & ": cint"
      C.add "wlBits(int32(" & n & "))"
    else:
      P.add n & ": " & nimType(a, known)
      C.add "wlBits(" & n & ")"
  result = "proc " & quoted(camel(m.name, false)) & "*(" & P.join("; ") & ")" & (if made.len > 0: ": " & made else: "") & " =\n"
  result.add "  if pointer(o) == nil: raise newException(ValueError, \"" & I.name & " is gone\")\n"
  for a in m.args:
    if a.kind == "array":
      n = argName(camel(a.name, false))
      result.add "  var bindrBytes = WlArray(size: csize_t(" & n & ".len), alloc: csize_t(" & n & ".len), data: (if " & n &
        ".len == 0: nil else: unsafeAddr " & n & "[0]))\n"
    if a.kind == "object" and not a.nullable:
      n = argName(camel(a.name, false))
      result.add "  if pointer(" & n & ") == nil: raise newException(ValueError, \"" & I.name & "." & m.name & ": " & a.name & " is missing\")\n"
  result.add "  var bindrArgs: array[" & $max(1, C.len) & ", uint64] = [" & (if C.len == 0: "0'u64" else: C.join(", ")) & "]\n"
  result.add "  " & (if made.len > 0: "result = " & made & "(" else: "discard ") & "wlMarshal(pointer(o), " & $op & ", " & target &
    ", " & version & ", " & (if m.destroys: "1" else: "0") & ", addr bindrArgs[0])" & (if made.len > 0: ")" else: "") & "\n"
  if m.destroys: result.add "  o = " & T & "(nil)\n"

proc listeners(I: WlIface, known: HashSet[string]): string {.role: parser.} =
  ## The event table: a ref object with one closure per event.
  var
    T: string = camel(I.name, true)
    slots: string = ""
  if I.events.len == 0: return
  result = "type " & T & "Events* = ref object\n"
  for m in I.events:
    var P: seq[string] = @[]
    for a in m.args: P.add argName(camel(a.name, false)) & ": " & nimType(a, known)
    result.add "  " & quoted(camel(m.name, false)) & "*: proc(" & P.join("; ") & ") {.closure.}\n"
  for i, m in I.events:
    var P: seq[string] = @["data, proxy: pointer"]
    var A: seq[string] = @[]
    for j, a in m.args:
      let n = "a" & $j
      P.add n & ": " & cType(a)
      A.add (case a.kind
        of "fixed": "wlFloat(" & n & ")"
        of "string": "wlText(" & n & ")"
        of "array": "wlBytes(" & n & ")"
        of "object", "new_id": nimType(a, known) & "(" & n & ")"
        else: n)
    let f = quoted(camel(m.name, false))
    let c = camel(I.name, false) & "On" & camel(m.name, true)
    result.add "proc " & c & "(" & P.join("; ") & ") {.cdecl, gcsafe, raises: [].} =\n  {.cast(gcsafe), cast(raises: []).}:\n" &
      "    let L = cast[" & T & "Events](data)\n    if L." & f & " != nil: wlGuard: L." & f & "(" & A.join(", ") & ")\n"
    slots.add (if i > 0: ", " else: "") & "cast[pointer](" & c & ")"
  result.add "var " & camel(I.name, false) & "Table: array[" & $I.events.len & ", pointer] = [" & slots & "]\n"
  result.add "proc listen*(o: " & T & "; L: " & T & "Events) =\n" &
    "  ## L stays alive as long as the object does.\n" &
    "  if pointer(o) == nil: raise newException(ValueError, \"" & I.name & " is gone\")\n" &
    "  GC_ref(L)\n  if wlAddListener(pointer(o), addr " & camel(I.name, false) & "Table, cast[pointer](L)) != 0:\n" &
    "    GC_unref(L)\n    raise newException(ValueError, \"" & I.name & " already has a listener\")\n"

proc waylandModule*(files: seq[string]): string {.role: orchestrator.} =
  ## files: protocol XML files; an interface they mention but do not define becomes a bare pointer.
  var
    P: seq[WlIface] = @[]
    known: HashSet[string] = initHashSet[string]()
    seen: HashSet[string] = initHashSet[string]()
  for f in files:
    if not fileExists(f): fail "no such protocol: " & f
    P.add readProtocol(f)
  for I in P:
    if known.containsOrIncl(I.name): fail "interface " & I.name & " is defined twice"
  result = "## Written by Bindr from Wayland protocol files. Do not edit: run Bindr again.\nimport std/os\n" & support & "\ntype\n"
  for I in P: result.add "  " & camel(I.name, true) & "* = distinct pointer\n"
  result.add "\n"
  for I in P:
    let T = camel(I.name, true)
    result.add "proc isNil*(o: " & T & "): bool = pointer(o) == nil\nproc version*(o: " & T & "): uint32 = wlVersion(pointer(o))\n" &
      "proc `==`*(a, b: " & T & "): bool = pointer(a) == pointer(b)\n"
  result.add "\nconst\n"
  for I in P:
    for e in I.enums:
      if e.name.allCharsInSet(IdentChars) and e.value.allCharsInSet(HexDigits + {'x'}) and not seen.containsOrIncl(fold(e.name)):
        result.add "  " & e.name & "* = " & e.value & "\n"
  result.add "\n" & tables(P, known) & "\n"
  for I in P:
    var ended = false
    for i, m in I.requests:
      if I.name == "wl_display" and m.name == "sync": discard
      result.add request(I, m, i, known)
      ended = ended or (m.destroys and m.name == "destroy")
    if not ended:
      result.add "proc forget*(o: var " & camel(I.name, true) & ") =\n  ## The protocol has no request for this: only our side is freed.\n" &
        "  if pointer(o) != nil: wlDestroyProxy(pointer(o))\n  o = " & camel(I.name, true) & "(nil)\n"
    result.add listeners(I, known)
  result.add "proc displayObject*(d: WlDisplayConn): WlDisplay = WlDisplay(d.raw)\n" &
    "  ## The first object: getRegistry and sync start here.\n"
