proc constantTimeEqual*(a, b: openArray[byte]): bool =
  ## Compare equal-length byte strings using sodium_memcmp.
  if a.len != b.len: return false
  if a.len == 0: return true
  result = sodium_memcmp(unsafeAddr a[0], unsafeAddr b[0], csize_t(a.len)) == 0

proc clearBytes*(data: var openArray[byte]) =
  if data.len > 0:
    sodium_memzero(addr data[0], csize_t(data.len))
