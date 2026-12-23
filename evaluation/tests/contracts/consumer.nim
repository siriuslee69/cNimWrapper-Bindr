import aes, blake, buffer, sodium
import osslsha, sodiumsha
import std/strutils

proc hex(data: openArray[byte]): string =
  for value in data:
    result.add toHex(value, 2).toLowerAscii

static:
  doAssert not declared(AES_ctx)
  doAssert not declared(BUF_MEM_free)
  doAssert not declared(bindrBorrow)
  doAssert not declared(blake2s)
  doAssert not compiles(encryptBlock([byte 1], [byte 2]))

proc exercise() {.thread.} =
  var key, plain = default(AesBlock)
  doAssert encryptBlock(key, plain).hex == "66e94bd4ef8a2c3b884cfa59ca342b2e"
  doAssert decryptBlock(key, encryptBlock(key, plain)) == plain
  var
    message = newSeq[byte](16)
    empty = newSeq[byte]()
  encryptCbc(key, plain, message)
  doAssert message.hex == "66e94bd4ef8a2c3b884cfa59ca342b2e"
  decryptCbc(key, plain, message)
  doAssert message == @plain
  encryptCbc(key, plain, empty)
  decryptCbc(key, plain, empty)
  xcryptCtr(key, plain, empty)
  for size in [1, 15, 17, 31]:
    var partial = newSeq[byte](size)
    try:
      encryptCbc(key, plain, partial)
      doAssert false
    except ValueError: discard
    xcryptCtr(key, plain, partial)
    doAssert partial[0] == 0x66
    xcryptCtr(key, plain, partial)
    doAssert partial == newSeq[byte](size)
  doAssert blake2sDigest([]).hex == "69217a3079908094e11121d042354a7c1f55b6482ca1a51e1b250dfd1ed0eef9"
  doAssert osslsha.sha256Digest([]).hex == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  doAssert sodiumsha.sha256Digest([]) == osslsha.sha256Digest([])
  doAssert sodiumsha.sha256Digest([byte 97, 98, 99]).hex == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  var maxKey = default(array[32, byte])
  for i in 0 ..< maxKey.len: maxKey[i] = byte(i)
  doAssert blake2sDigest([], maxKey).hex == "48a8997da407876b3d79c0d92325ad3b89cbb754d86ab71aee047ad345fd2c49"
  try:
    discard blake2sDigest([], newSeq[byte](33))
    doAssert false
  except ValueError: discard
  doAssert constantTimeEqual([], [])
  doAssert not constantTimeEqual(maxKey, [])
  key[0] = 123
  doAssert not constantTimeEqual(key, plain)
  clearBytes(key)
  doAssert constantTimeEqual(key, plain)
  for i in 0 ..< 100:
    var
      owner = newNativeBuffer()
      moved = move(owner)
    moved.resize(128)
    moved.resize(0)
    try:
      owner.resize(1)
      doAssert false
    except ValueError: discard
    try:
      moved.resize(-1)
      doAssert false
    except ValueError: discard

var workers = default(array[8, Thread[void]])
for worker in workers.mitems: createThread(worker, exercise)
joinThreads(workers)

# createThread transfers the owner through a single-consumer channel.
var mailbox = default(Channel[NativeBuffer])
proc receiveOwner() {.thread.} =
  var owned = mailbox.recv()
  owned.resize(257)

mailbox.open(1)
var
  transferable = newNativeBuffer()
  receiver = default(Thread[void])
createThread(receiver, receiveOwner)
mailbox.send(move(transferable))
joinThread(receiver)
mailbox.close()
