proc blake2sDigest*(data: openArray[byte], key: openArray[byte] = []): array[32, byte] =
  ## Compute a BLAKE2s-256 digest with an optional key of up to 32 bytes.
  if key.len > 32:
    raise newException(ValueError, "BLAKE2s keys must fit in 32 bytes")
  let input = if data.len == 0: nil else: unsafeAddr data[0]
  let secret = if key.len == 0: nil else: unsafeAddr key[0]
  if blake2s(addr result[0], result.len.csize_t, input, data.len.csize_t,
             secret, key.len.csize_t) != 0:
    raise newException(ValueError, "BLAKE2s rejected the input")
