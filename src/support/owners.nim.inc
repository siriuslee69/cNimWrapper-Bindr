# ---------------------------------------------------------------------------
# Bindr support: owners
#
#   var buffer = newBuffer(device)     buffer ──▶ cell {count, handle} ──▶ parent cell
#
# One owner per native object. It cannot be copied, only moved, so two threads
# never hold the same one. The cell counts its children, so a device stays
# alive until the last buffer made from it is gone, on whatever thread.
# ---------------------------------------------------------------------------
type
  CallError* = object of CatchableError
    ## A C function reported a failure.
    code*: int
  BindrCell = object
    count: Atomic[int]
    handle: uint64
    parent, next: ptr BindrCell
    release: proc(parent, handle: uint64) {.nimcall, gcsafe, raises: [].}

proc bindrFail(name: string, code: int) {.noinline, noreturn.} =
  raise (ref CallError)(msg: name & " failed (" & $code & ")", code: code)

proc bindrFree(c: ptr BindrCell) {.gcsafe, raises: [].}

proc bindrDrop(c: ptr BindrCell) {.gcsafe, raises: [].} =
  if c != nil and c.count.fetchSub(1, moAcquireRelease) == 1: bindrFree(c)

proc bindrAdopt(handle: uint64, parent: ptr BindrCell,
    release: proc(parent, handle: uint64) {.nimcall, gcsafe, raises: [].}): ptr BindrCell =
  result = cast[ptr BindrCell](allocShared0(sizeof(BindrCell)))
  result.count.store(1, moRelaxed)
  result.handle = handle
  result.release = release
  result.parent = parent
  if parent != nil: discard parent.count.fetchAdd(1, moRelaxed)

proc bindrHandle(c: ptr BindrCell, name: string): uint64 {.inline.} =
  if c == nil: raise newException(ValueError, name & " is empty (it was moved away)")
  result = c.handle

proc bindrSame(a, b: int, names: string) {.inline.} =
  if a != b: raise newException(ValueError, names & " differ in length: " & $a & " and " & $b)

template bindrFits(T: typedesc, n: int, name: string) =
  when sizeof(T) < sizeof(int):
    if BiggestInt(n) < BiggestInt(low(T)) or BiggestInt(n) > BiggestInt(high(T)): raise newException(ValueError, name & " does not fit: " & $n)

template bindrAligned(p: pointer, bytes: int, name: string) =
  if (cast[uint](p) and uint(bytes - 1)) != 0:
    raise newException(ValueError, name & " must start at a multiple of " & $bytes & " bytes (use alignedBytes)")

# ---------------------------------------------------------------------------
# memory that begins at a chosen multiple: what SIMD loads want
# ---------------------------------------------------------------------------
type
  AlignedBytes* = object
    ## Zeroed bytes that begin at a multiple of 64 (AVX-512, a cache line).
    base: pointer
    data: ptr UncheckedArray[byte]
    size: int

proc `=destroy`*(x: AlignedBytes) =
  if x.base != nil: deallocShared(x.base)
proc `=copy`*(d: var AlignedBytes, s: AlignedBytes) {.error.}
proc `=wasMoved`*(x: var AlignedBytes) =
  x.base = nil
  x.data = nil
  x.size = 0

proc alignedBytes*(size: int): AlignedBytes =
  if size < 0: raise newException(ValueError, "negative size")
  result.base = allocShared0(size + 64)
  result.data = cast[ptr UncheckedArray[byte]]((cast[uint](result.base) + 63) and not 63'u)
  result.size = size

proc len*(x: AlignedBytes): int = x.size
template toOpenArray*(x: AlignedBytes): untyped = x.data.toOpenArray(0, x.size - 1)
