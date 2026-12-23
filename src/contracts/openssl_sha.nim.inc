proc sha256Digest*(input: openArray[byte]): array[32, byte] =
  var empty: byte = 0
  var data = if input.len == 0: addr empty else: unsafeAddr input[0]
  if SHA256(data, csize_t(input.len), addr result[0]).isNil:
    raise newException(ValueError, "SHA256 failed")
