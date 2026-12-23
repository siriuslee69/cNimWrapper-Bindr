#!/usr/bin/env bash
# Called by run.sh with a private temporary directory.
set -euo pipefail
work=$1
reject() {
  local status=0
  timeout 5 "$@" >"$work/diagnostic" 2>&1 || status=$?
  [[ $status == 1 && -s $work/diagnostic ]]
}
echo 'untouched' > "$work/sentinel.nim"
for input in '' '/* unterminated' 'void (((; }]]{' 'int (*callbacks[4])(void*);' \
  'char *maybe_borrowed(void);' 'void sink(void *p, ...);' '#include "nested.h"'; do
  printf '%s\n' "$input" > "$work/unknown.h"
  reject "$work/bindr" "$work/unknown.h" "$work/sentinel.nim"
  [[ $(cat "$work/sentinel.nim") == untouched ]]
done
reject "$work/bindr"
reject "$work/bindr" "$work/unknown.h" "$work/sentinel.nim" --typo
reject "$work/bindr" "$work/unknown.h" "$work/unknown.h"
reject "$work/bindr" "$work/missing.h" "$work/sentinel.nim"
reject "$work/bindr" "$work/unknown.h" "$work/sentinel.nim" --contract /dev/null
# The owner must be used after the attempted copy to rule out Nim's last-use move.
cat >"$work/badcopy.nim" <<'NIM'
import buffer
var a = newNativeBuffer()
var b = a
a.resize(4)
b.resize(8)
NIM
reject nim c --hints:off "$work/badcopy.nim"
grep -q '=copy' "$work/diagnostic"
echo 'invalid headers, CLI misuse, and owner-copy checks passed'
# A library author can use the same generator on an unrelated header revision.
cp submodules/openssl/include/openssl/buffer.h "$work/other.h"
echo '/* different revision */' >> "$work/other.h"
reject "$work/bindr" "$work/other.h" "$work/custom.nim"
echo 'bindrOwnedApi(MyBuffer, makeBuffer, BUF_MEM_new, BUF_MEM_free)' > "$work/adapter.nim"
"$work/bindr" "$work/other.h" "$work/custom.nim" --contract "$work/adapter.nim"
cat > "$work/customconsumer.nim" <<'NIM'
import custom
static: doAssert not declared(nativeBorrow)
var buffer = makeBuffer()
NIM
nim c -r --mm:orc --hints:off --passL:"${BINDR_LIBCRYPTO:--lcrypto}" "$work/customconsumer.nim"
cat > "$work/scalar.h" <<'HEADER'
#ifndef EXAMPLE_H
#define EXAMPLE_H
int increment(int value);
void reset(void);
#endif
HEADER
cat > "$work/scalar.c" <<'C'
#include "scalar.h"
int increment(int value) { return value < 2147483647 ? value + 1 : value; }
void reset(void) {}
C
"$work/bindr" "$work/scalar.h" "$work/scalar.nim"
cat > "$work/scalarconsumer.nim" <<'NIM'
import scalar
doAssert increment(-2) == -1
reset()
when sizeof(int) > sizeof(cint):
  try:
    discard increment(high(int))
    doAssert false
  except ValueError: discard
NIM
for mm in arc orc; do
  nim c -r --mm:"$mm" --hints:off --compile:"$work/scalar.c" "$work/scalarconsumer.nim"
done
for input in 'int trailing(int a,);' 'int kr();' 'int missing(int);' 'int unterminated(int a' \
             'int ambiguous(int a); void *borrow(void);'; do
  printf '%s\n' "$input" > "$work/unknown.h"
  reject "$work/bindr" "$work/unknown.h" "$work/sentinel.nim"
  [[ $(cat "$work/sentinel.nim") == untouched ]]
done
cat > "$work/wrongabi.nim" <<'NIM'
import aes
var key: AesBlock
discard encryptBlock(key, key)
NIM
reject nim c --parallelBuild:1 --passC:-DAES256=1 --hints:off "$work/wrongabi.nim"
grep -q 'Bindr AES-128 contract' "$work/diagnostic"
reject "$work/bindr" "$work/other.h" "$work/adapter.nim" --contract "$work/adapter.nim"
ln -s "$work/other.h" "$work/alias.nim"
reject "$work/bindr" "$work/other.h" "$work/alias.nim" --raw
