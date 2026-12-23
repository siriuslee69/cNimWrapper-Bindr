bindrOwnedApi(NativeBuffer, newNativeBuffer, BUF_MEM_new, BUF_MEM_free)

proc resize*(buffer: var NativeBuffer, length: int) =
  if length < 0:
    raise newException(ValueError, "negative buffer length")
  let actual = BUF_MEM_grow_clean(nativeBorrow(buffer), csize_t(length))
  if actual != csize_t(length):
    raise newException(ValueError, "OpenSSL could not resize the buffer")
