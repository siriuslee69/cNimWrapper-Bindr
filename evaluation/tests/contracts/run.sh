#!/usr/bin/env bash
# Safe bindings of real libraries, used by a real program. Parts that do not
# need each other run side by side; every part writes its own log.
#
#   bindr ─▶ 6 modules ─┬▶ consumer   (arc, orc; 8 threads)
#                       ├▶ kitchen    (every odd C construct, arc, orc, raw)
#                       ├▶ errors     (what must be refused)
#                       ├▶ ownership  (who frees, when)
#                       └▶ malformed  (64 broken headers)
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$root"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# OpenSSL writes configuration.h while it is built: a configured copy is needed.
# Looked for: what the caller names, the submodule once built, then nix.
ossl=${BINDR_OPENSSL_INCLUDE:-submodules/openssl/include}
if [[ ! -f $ossl/openssl/configuration.h ]] && command -v nix-build >/dev/null; then
  ossl=$(nix-build '<nixpkgs>' -A openssl.dev --no-out-link 2>/dev/null)/include
fi
if [[ -z ${BINDR_LIBCRYPTO:-} && -z ${BINDR_LIBSODIUM:-} ]] && command -v nix-build >/dev/null; then
  libs() { local p; p=$(nix-build '<nixpkgs>' -A "$1" --no-out-link 2>/dev/null)/lib; echo "-L$p -Wl,-rpath,$p"; }
  export BINDR_LIBCRYPTO="$(libs openssl.out) -lcrypto" BINDR_LIBSODIUM="$(libs libsodium.out) -lsodium"
fi
[[ -f $ossl/openssl/configuration.h ]] || { echo "OpenSSL's built headers are missing: set BINDR_OPENSSL_INCLUDE"; exit 1; }
export root ossl
nim c -d:release --hints:off --warnings:off --nimcache:"$work/nc_bindr" -o:"$work/bindr" c_nim_wrapper_bindr.nim
bindr="$work/bindr"
sodium=submodules/libsodium/src/libsodium/include/sodium
"$bindr" submodules/tiny-AES-c/aes.h "$work/aes.nim" --contract tiny_aes
"$bindr" submodules/BLAKE2/ref/blake2.h "$work/blake.nim" --contract blake2
"$bindr" "$ossl/openssl/buffer.h" "$work/buffer.nim" --contract openssl_buffer -I "$ossl"
"$bindr" "$ossl/openssl/sha.h" "$work/osslsha.nim" --contract openssl_sha -I "$ossl"
"$bindr" $sodium/utils.h "$work/sodium.nim" --contract sodium_utils
"$bindr" $sodium/crypto_hash_sha256.h "$work/sodiumsha.nim" --contract sodium_sha
cp evaluation/tests/contracts/consumer.nim "$work/"
flags=(--threads:on --hints:off --warnings:off)
if [[ ${BINDR_SANITIZE:-0} == 1 ]]; then
  flags+=(-d:useMalloc --passC:-fsanitize=address,undefined --passC:-fno-omit-frame-pointer --passL:-fsanitize=address,undefined)
fi

consumer() {
  nim c -r "${flags[@]}" --mm:"$1" --nimcache:"$work/nc_$1" -o:"$work/consumer_$1" \
    --compile:"$root/submodules/tiny-AES-c/aes.c" --compile:"$root/submodules/BLAKE2/ref/blake2s-ref.c" \
    --passL:"${BINDR_LIBSODIUM:--lsodium}" --passL:"${BINDR_LIBCRYPTO:--lcrypto}" "$work/consumer.nim"
  echo "$1 consumer passed"
}
kitchen() {
  local K=$root/evaluation/tests/library
  mkdir -p "$work/kitchen"
  cd "$work/kitchen"
  "$bindr" "$K/kitchen.h" kitchen.nim --contract "$K/kitchen.contract"
  "$bindr" "$K/kitchen.h" kitchen_raw.nim --raw
  cp "$K"/*.nim .
  nim c -r "${flags[@]}" --mm:arc --nimcache:nc_arc -o:k_arc --compile:"$K/kitchen.c" consumer.nim
  nim c -r "${flags[@]}" --mm:orc --nimcache:nc_orc -o:k_orc --compile:"$K/kitchen.c" consumer.nim
  nim c -r "${flags[@]}" --nimcache:nc_raw -o:k_raw --compile:"$K/kitchen.c" rawconsumer.nim
  ! nim c "${flags[@]}" --nimcache:nc_bad -o:k_bad copied.nim >copied.log 2>&1
  grep -q '=copy' copied.log
  echo 'kitchen passed'
}
oqs() {
  [[ -n ${BINDR_LIBOQS:-} ]] || { echo 'liboqs: not run (BINDR_LIBOQS is not set)'; return 0; }
  "$bindr" submodules/liboqs/src/common/common.h "$work/oqs.nim" --contract oqs_common -I "${BINDR_LIBOQS_INCLUDE:-submodules/liboqs/src}"
  cat >"$work/oqsconsumer.nim" <<'NIM'
import oqs
doAssert secureEqual([], [])
doAssert secureEqual([byte 1, 2], [byte 1, 2])
doAssert not secureEqual([byte 1, 2], [byte 1, 3])
doAssert not secureEqual([], [byte 0])
NIM
  nim c -r "${flags[@]}" --nimcache:"$work/nc_oqs" --passL:"$BINDR_LIBOQS" "$work/oqsconsumer.nim"
  echo 'liboqs consumer passed'
}
parts=()
start() { # name, command...
  local name=$1; shift
  ( set -euo pipefail; "$@" ) >"$work/$name.log" 2>&1 &
  parts+=("$name:$!")
}
start arc consumer arc
start orc consumer orc
start kitchen kitchen
start oqs oqs
start errors bash $PWD/evaluation/tests/contracts/errors.sh "$work"
start ownership bash $PWD/evaluation/tests/contracts/ownership.sh "$work"
start malformed bash $PWD/evaluation/tests/contracts/malformed.sh "$work"
bad=0
for p in "${parts[@]}"; do
  if wait "${p#*:}"; then tail -1 "$work/${p%%:*}.log"
  else bad=1; echo "FAILED ${p%%:*}"; tail -25 "$work/${p%%:*}.log"; fi
done
exit $bad
