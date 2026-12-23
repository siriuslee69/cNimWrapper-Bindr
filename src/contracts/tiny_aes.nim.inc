when not declared(bindrHeader):
  const bindrHeader = "aes.h"

type
  NativeAesContext {.importc: "struct AES_ctx", header: bindrHeader, bycopy.} = object
  AesBlock* = array[16, byte]

{.emit: "/*INCLUDESECTION*/\n#include \"" & bindrHeader & "\"\n" & """
#if AES_KEYLEN != 16 || AES_BLOCKLEN != 16
#error Bindr AES-128 contract requires 16-byte keys and blocks
#endif
""".}

proc initContext(ctx: ptr NativeAesContext, key: ptr byte) {.importc: "AES_init_ctx", header: bindrHeader.}
proc encryptContext(ctx: ptr NativeAesContext, buf: ptr byte) {.importc: "AES_ECB_encrypt", header: bindrHeader.}
proc decryptContext(ctx: ptr NativeAesContext, buf: ptr byte) {.importc: "AES_ECB_decrypt", header: bindrHeader.}

proc aesBlockOperation(key, input: AesBlock, encrypt: bool): AesBlock =
  var context: NativeAesContext
  initContext(addr context, unsafeAddr key[0])
  result = input
  if encrypt:
    encryptContext(addr context, addr result[0])
  else:
    decryptContext(addr context, addr result[0])

proc encryptBlock*(key, input: AesBlock): AesBlock =
  result = aesBlockOperation(key, input, true)

proc decryptBlock*(key, input: AesBlock): AesBlock =
  result = aesBlockOperation(key, input, false)

proc initContextIv(ctx: ptr NativeAesContext, key, iv: ptr byte) {.importc: "AES_init_ctx_iv", header: bindrHeader.}
proc encryptCbcNative(ctx: ptr NativeAesContext, data: ptr byte, length: csize_t) {.importc: "AES_CBC_encrypt_buffer", header: bindrHeader.}
proc decryptCbcNative(ctx: ptr NativeAesContext, data: ptr byte, length: csize_t) {.importc: "AES_CBC_decrypt_buffer", header: bindrHeader.}
proc xcryptCtrNative(ctx: ptr NativeAesContext, data: ptr byte, length: csize_t) {.importc: "AES_CTR_xcrypt_buffer", header: bindrHeader.}

proc cbcOperation(key, iv: AesBlock, data: var openArray[byte], encrypt: bool) =
  if data.len mod 16 != 0:
    raise newException(ValueError, "CBC input must contain whole AES blocks")
  if data.len == 0: return
  var context: NativeAesContext
  initContextIv(addr context, unsafeAddr key[0], unsafeAddr iv[0])
  if encrypt:
    encryptCbcNative(addr context, addr data[0], csize_t(data.len))
  else:
    decryptCbcNative(addr context, addr data[0], csize_t(data.len))

proc encryptCbc*(key, iv: AesBlock, data: var openArray[byte]) =
  cbcOperation(key, iv, data, true)

proc decryptCbc*(key, iv: AesBlock, data: var openArray[byte]) =
  cbcOperation(key, iv, data, false)

proc xcryptCtr*(key, counter: AesBlock, data: var openArray[byte]) =
  ## One complete message. The caller supplies its initial counter.
  if data.len == 0: return
  var context: NativeAesContext
  initContextIv(addr context, unsafeAddr key[0], unsafeAddr counter[0])
  xcryptCtrNative(addr context, addr data[0], csize_t(data.len))
