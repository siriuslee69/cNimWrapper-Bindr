## ---------------------------------------------------------------------------
## vkregistry <- vk.xml -> a Contract, without anybody writing it
## ---------------------------------------------------------------------------
##
## Khronos keeps the facts a header leaves out in one XML file:
##
##   <param len="bindInfoCount">   the array has bindInfoCount items  -> in[..]
##   <param externsync="true">     one thread at a time               -> exclusive
##   successcodes="VK_SUCCESS"     every other answer is a failure     -> zero
##   vkCreateX / vkDestroyX        a pair                              -> owner X
##   <member values="VK_...">      sType always has this value         -> default
##
## A command with a part this reader does not map stays raw. It is counted,
## never guessed.

import std/[xmlparser, strutils, tables, sets]
import std/xmltree except escape
import ../types
import runePragmas

type
  VkParam {.role: preparedData.} = object
    name, typ, length: string
    stars: int
    isConst, sync, optional: bool

proc nimName(s: string): string {.role: helper.} =
  ## vkEnumeratePhysicalDevices -> enumeratePhysicalDevices
  result = s[2 .. ^1]
  result[0] = result[0].toLowerAscii

proc shortType(s: string): string = (if s.startsWith("Vk"): s[2 .. ^1] else: s)

proc readParam(n: XmlNode): VkParam {.role: parser.} =
  for c in n:
    if c.kind == xnElement and c.tag == "type": result.typ = c.innerText
    elif c.kind == xnElement and c.tag == "name": result.name = c.innerText
    elif c.kind == xnText:
      result.stars += c.text.count('*')
      if "const" in c.text: result.isConst = true
      if "[" in c.text: inc result.stars
  result.length = n.attr("len").split(',')[0]
  result.sync = n.attr("externsync") == "true"
  result.optional = n.attr("optional").startsWith("true")

proc mapParam(p: VkParam, P: seq[VkParam], O: Table[string, string], handles: HashSet[string],
              q: var ParamFact): bool {.role: parser.} =
  ## False when the parameter has no safe form.
  result = true
  if p.typ == "VkAllocationCallbacks": q.role = prNil
  elif p.stars == 0 and p.typ in O:
    q = ParamFact(role: (if p.sync: prExclusive else: prBorrow), owner: O[p.typ])
  elif p.stars == 0 and p.typ in handles: q.role = prHandle
  elif p.stars == 0: q.role = prPlain
  elif p.stars == 1 and p.isConst and p.length == "null-terminated": q.role = prText
  elif p.stars == 1 and p.isConst and p.length.len > 0:
    q = ParamFact(role: prIn, count: p.length)
    result = p.length.allCharsInSet(IdentChars)
  elif p.stars == 1 and p.isConst and p.typ != "void": q.role = prIn
  elif p.stars == 1 and not p.isConst and p.length.len > 0:
    q = ParamFact(role: prList, count: p.length)
    result = false
    for x in P:
      if x.name == p.length: result = x.stars == 1 and p.typ != "void"
  elif p.stars == 1 and not p.isConst and p.typ != "void" and not p.optional: q.role = prOutOne
  else: result = false

proc readRegistry*(path: string, known: HashSet[string]): Contract {.role: truthBuilder.} =
  ## known: functions the header really has.
  var
    root: XmlNode = loadXml(path)
    O: Table[string, string] = initTable[string, string]()
    handles, released, taken: HashSet[string] = initHashSet[string]()
    P: seq[VkParam] = @[]
    f: FnFact = FnFact()
    q: ParamFact = ParamFact()
    name, ret, typ, codes: string = ""
    ok: bool = false
  result = Contract(path: path, threads: trAny, open: true)
  for t in root.findAll("type"):
    if t.attr("category") == "handle" and t.child("name") != nil: handles.incl t.child("name").innerText
    if t.attr("category") != "struct": continue
    for m in t.findAll("member"):
      if m.attr("values").len > 0 and ',' notin m.attr("values") and m.child("name") != nil:
        result.defaults[t.attr("name") & "." & m.child("name").innerText] = m.attr("values")
  proc commands(): seq[tuple[name, ret, codes: string, P: seq[VkParam]]] =
    for c in root.findAll("command"):
      if c.child("proto") == nil: continue
      if c.attr("api").len > 0 and "vulkan" notin c.attr("api").split(','): continue    # the safety-critical twin
      let n = c.child("proto").child("name").innerText
      if n notin known: continue
      var A: seq[VkParam] = @[]
      for x in c.findAll("param"):
        if x.attr("api") notin ["", "vulkan"] and "vulkan" notin x.attr("api").split(','): continue
        if x.child("name") != nil: A.add readParam(x)
      result.add (n, c.child("proto").child("type").innerText, c.attr("successcodes"), A)
  let all = commands()
  for c in all:
    if c.name.startsWith("vkDestroy") or c.name == "vkFreeMemory": released.incl c.name
  # owners: a call that writes one handle, whose release exists
  for c in all:
    if not (c.name.startsWith("vkCreate") or c.name == "vkAllocateMemory") or c.P.len == 0: continue
    typ = c.P[^1].typ
    name = (if c.name == "vkAllocateMemory": "vkFreeMemory" else: "vkDestroy" & shortType(typ))
    if c.P[^1].stars != 1 or c.P[^1].length.len > 0 or name notin released or typ notin handles: continue
    ret = (if c.P[0].typ in ["VkDevice", "VkInstance"]: shortType(c.P[0].typ) elif typ == "VkDevice": "Instance" else: "")
    if typ in O: result.owners[shortType(typ)].more.add c.name
    else: result.owners[shortType(typ)] = OwnerFact(name: shortType(typ), create: c.name, release: name, parent: ret)
    O[typ] = shortType(typ)
    for x in [c.name, name]: taken.incl x
    f = FnFact(cName: c.name, nimName: c.name)
    for p in c.P[0 ..< c.P.high]:
      if p.typ in ["VkDevice", "VkInstance"]: continue
      if mapParam(p, c.P, O, handles, q): f.params[p.name] = q
    result.fns[c.name] = f
  for c in all:
    if c.name in taken or c.ret notin ["void", "VkResult"] or c.name.startsWith("vkCmd"): continue
    if c.name.startsWith("vkDestroy") or c.name.startsWith("vkCreate") or c.name.startsWith("vkAllocate") or
       c.name.startsWith("vkFree"): continue
    f = FnFact(cName: c.name, nimName: nimName(c.name))
    ok = true
    for p in c.P:
      var isCount = false
      for x in c.P: isCount = isCount or x.length == p.name
      if isCount: continue
      ok = ok and mapParam(p, c.P, O, handles, q)
      f.params[p.name] = q
    codes = c.codes.replace("VK_INCOMPLETE", "").replace("VK_SUCCESS", "").replace(",", "")
    f.result = (if c.ret == "void": rrValue elif codes.len > 0: rrPositive else: rrZero)
    if ok: result.fns[c.name] = f
