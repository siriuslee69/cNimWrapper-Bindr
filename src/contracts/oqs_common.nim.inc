proc secureEqual*(a, b: openArray[byte]): bool =
  if a.len != b.len: return false
  if a.len == 0: return true
  result = OQS_MEM_secure_bcmp(unsafeAddr a[0], unsafeAddr b[0], csize_t(a.len)) == 0
