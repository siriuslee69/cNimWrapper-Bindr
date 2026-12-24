# The library belongs to the thread that called it first. An owner dropped on
# another thread is put aside and released by the home thread at its next call.
var
  bindrHome: Atomic[int]
  bindrLate: Atomic[ptr BindrCell]
proc bindrRelease(c: ptr BindrCell) {.gcsafe, raises: [].} =
  let p = c.parent
  c.release((if p == nil: 0'u64 else: p.handle), c.handle)
  deallocShared(c)
  bindrDrop(p)
proc bindrFree(c: ptr BindrCell) =
  if bindrHome.load(moAcquire) == getThreadId(): bindrRelease(c)
  else:
    c.next = bindrLate.load(moRelaxed)
    while not bindrLate.compareExchangeWeak(c.next, c, moRelease, moRelaxed): discard
proc bindrEnter() {.gcsafe.} =
  var
    home: int = 0
    c, n: ptr BindrCell = nil
  if not bindrHome.compareExchange(home, getThreadId(), moAcquireRelease, moAcquire) and home != getThreadId():
    raise newException(ValueError, "this library may only be used from the thread that used it first")
  c = bindrLate.exchange(nil, moAcquire)
  while c != nil:
    n = c.next
    bindrRelease(c)
    c = n
template bindrCallGuard(body: untyped) =
  bindrEnter()
  body
