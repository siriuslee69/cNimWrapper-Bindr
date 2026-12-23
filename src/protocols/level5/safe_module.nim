import std/[strutils]
import std/sha1

const
  aes = staticRead("../../contracts/tiny_aes.nim.inc")
  blake = staticRead("../../contracts/blake2.nim.inc")
  buffer = staticRead("../../contracts/openssl_buffer.nim.inc")
  sodium = staticRead("../../contracts/sodium_utils.nim.inc")
  opensslSha = staticRead("../../contracts/openssl_sha.nim.inc")
  sodiumSha = staticRead("../../contracts/sodium_sha.nim.inc")
  oqs = staticRead("../../contracts/oqs_common.nim.inc")

proc builtinContract*(header: string): string =
  ## Select only the reviewed revision, including its type and function declarations.
  case $secureHash(header.replace("\r\n", "\n"))
  of "63E2078989C128A4FF32708D2FA9EAF97589A3FC": result = aes
  of "765063E42A744D5DE3E0347833E71A4D7292F14B": result = blake
  of "0ABAF8E9FCB76780383A8EF44C8FC346A1FF709F": result = buffer
  of "E8F7C8D38CA7877B74090DA59B863EC1214BB6B5": result = sodium
  of "3F2A2A23815E7B34A9B8BDF2781A961A273D1208": result = opensslSha
  of "687A7FB6951103B9CC89825ACC3060EA57286FBC": result = sodiumSha
  of "9086F6D3F02DE93C625437076F0A7BDA8B6D7A24": result = oqs
  else: discard

proc privateDeclarations*(lines: seq[string]): seq[string] =
  ## Remove the declaration's export marker while preserving expression operators.
  for line in lines:
    var marker = line.find('*')
    if marker > 0 and line[marker - 1] in IdentChars and
        line[0 ..< marker].strip.splitWhitespace.len <= 2 and
        not line.strip.startsWith("#"):
      result.add line[0 ..< marker] & line[marker + 1 .. ^1]
    else:
      result.add line
