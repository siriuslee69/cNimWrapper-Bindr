proc bindrFree(c: ptr BindrCell) =
  let p = c.parent
  c.release((if p == nil: 0'u64 else: p.handle), c.handle)
  deallocShared(c)
  bindrDrop(p)
template bindrCallGuard(body: untyped) = body
