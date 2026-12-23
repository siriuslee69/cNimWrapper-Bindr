proc sha256Digest*(input: openArray[byte]): array[32, byte] =
  var empty: byte = 0
  var data = if input.len == 0: addr empty else: unsafeAddr input[0]
  if crypto_hash_sha256(addr result[0], data, culonglong(input.len)) != 0:
    raise newException(ValueError, "SHA256 failed")
