#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$root"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
nim c --hints:off -o:"$work/bindr" c_nim_wrapper_bindr.nim
"$work/bindr" submodules/tiny-AES-c/aes.h "$work/aes.nim"
"$work/bindr" submodules/BLAKE2/ref/blake2.h "$work/blake.nim"
"$work/bindr" submodules/openssl/include/openssl/buffer.h "$work/buffer.nim"
"$work/bindr" submodules/libsodium/src/libsodium/include/sodium/utils.h "$work/sodium.nim"
"$work/bindr" submodules/openssl/include/openssl/sha.h "$work/osslsha.nim"
"$work/bindr" submodules/libsodium/src/libsodium/include/sodium/crypto_hash_sha256.h "$work/sodiumsha.nim"
cp evaluation/tests/contracts/consumer.nim "$work/"
instrument=()
if [[ ${BINDR_SANITIZE:-0} == 1 ]]; then
  instrument=(--passC:-fsanitize=address,undefined --passC:-fno-omit-frame-pointer --passL:-fsanitize=address,undefined)
fi
for mm in arc orc; do
  nim c -r "${instrument[@]}" --mm:"$mm" --threads:on --hints:off --nimcache:"$work/$mm" \
    --compile:"$root/submodules/tiny-AES-c/aes.c" \
    --compile:"$root/submodules/BLAKE2/ref/blake2s-ref.c" \
    --passL:"${BINDR_LIBSODIUM:--lsodium}" --passL:"${BINDR_LIBCRYPTO:--lcrypto}" "$work/consumer.nim"
  echo "$mm consumer passed"
done
bash evaluation/tests/contracts/errors.sh "$work"
bash evaluation/tests/contracts/ownership.sh "$work"
bash evaluation/tests/contracts/malformed.sh "$work"
if [[ -n ${BINDR_LIBOQS:-} ]]; then
  "$work/bindr" submodules/liboqs/src/common/common.h "$work/oqs.nim"
  cat >"$work/oqsconsumer.nim" <<'NIM'
import oqs
doAssert secureEqual([], [])
doAssert secureEqual([byte 1, 2], [byte 1, 2])
doAssert not secureEqual([byte 1, 2], [byte 1, 3])
doAssert not secureEqual([], [byte 0])
NIM
  for mm in arc orc; do
    nim c -r "${instrument[@]}" --mm:"$mm" --hints:off --passL:"$BINDR_LIBOQS" "$work/oqsconsumer.nim"
  done
  echo 'liboqs consumer passed'
fi
