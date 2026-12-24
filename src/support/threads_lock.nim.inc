# Nothing is known about threads: one lock around every call of this library.
var bindrLock: Lock
initLock(bindrLock)
proc bindrFree(c: ptr BindrCell) =
  let p = c.parent
  {.cast(gcsafe).}:
    withLock bindrLock: c.release((if p == nil: 0'u64 else: p.handle), c.handle)
  deallocShared(c)
  bindrDrop(p)
template bindrCallGuard(body: untyped) =
  {.cast(gcsafe).}:
    withLock bindrLock: body
