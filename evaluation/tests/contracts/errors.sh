#!/usr/bin/env bash
# What Bindr must refuse: exit code 1, one message, the old output untouched.
# Called by run.sh with its private folder.
set -euo pipefail
bindr=$1/bindr
outer=$1
work=$1/errors
mkdir -p "$work"
reject() {
  local status=0
  timeout 60 "$@" >"$work/diagnostic" 2>&1 || status=$?
  [[ $status == 1 && -s $work/diagnostic ]] || { echo "not refused: $*"; cat "$work/diagnostic"; exit 1; }
  ! grep -q 'unhandled exception' "$work/diagnostic" || { cat "$work/diagnostic"; exit 1; }
}
echo 'untouched' > "$work/sentinel.nim"
for input in '' '/* unterminated' 'void (((; }]]{' 'int (*callbacks[4])(void*);' \
  'char *maybe_borrowed(void);' 'void sink(void *p, ...);' '#include "nested.h"' \
  'int trailing(int a,);' 'int kr();' 'int missing(int);' 'int unterminated(int a'; do
  printf '%s\n' "$input" > "$work/unknown.h"
  reject "$bindr" "$work/unknown.h" "$work/sentinel.nim"
  [[ $(cat "$work/sentinel.nim") == untouched ]]
done
reject "$bindr"
echo 'int fine(int a);' > "$work/fine.h"
reject "$bindr" "$work/fine.h" "$work/sentinel.nim" --typo
reject "$bindr" "$work/fine.h" "$work/fine.h"
reject "$bindr" "$work/missing.h" "$work/sentinel.nim"
reject "$bindr" "$work/fine.h" "$work/sentinel.nim" --contract "$work/nowhere.contract"
reject "$bindr" "$work/fine.h" "$work/sentinel.nim" --raw --contract tiny_aes
ln -s "$work/fine.h" "$work/alias.nim"
reject "$bindr" "$work/fine.h" "$work/alias.nim" --raw

# A contract is compared with the header, so a new library version cannot
# silently make it wrong.
printf 'int fill(char *p, int n);\nvoid *made(void);\nvoid freed(void *p);\n' > "$work/lib.h"
while IFS= read -r line; do
  printf 'threads any\n%s\n' "$line" > "$work/wrong.contract"
  reject "$bindr" "$work/lib.h" "$work/sentinel.nim" --contract "$work/wrong.contract"
  grep -q 'wrong.contract' "$work/diagnostic" || { echo "no place in the message for: $line"; cat "$work/diagnostic"; exit 1; }
done <<'LINES'
fn gone(p: in[n])
fn fill(q: in[n])
fn fill(n: in[n])
fn fill(p: in[n)
fn fill(p: in[n]) -> maybe
fn fill(p: strange)
fn fill(p: borrow Nobody)
owner Thing = made -> lost
owner Thing = lost -> freed
owner Thing made freed
fn made()
fn fill(p: in[n] align 3)
fn fill(p: in[n; quit(1)])
threads sometimes
hello
LINES
[[ $(cat "$work/sentinel.nim") == untouched ]]

# One owner in two hands. The owner is used after the copy, so Nim cannot turn it into a move.
cat >"$outer/badcopy.nim" <<'NIM'
import buffer
var a = newNativeBuffer()
var b = a
a.resize(4)
b.resize(8)
NIM
reject nim c --hints:off --nimcache:"$work/nc_copy" -o:"$work/badcopy" "$outer/badcopy.nim"
grep -q '=copy' "$work/diagnostic"

# The library is built with another key size than its header was read with.
cat > "$outer/wrongabi.nim" <<'NIM'
import aes
var key: AesBlock
discard encryptBlock(key, key)
NIM
reject nim c --parallelBuild:1 --passC:-DAES256=1 --hints:off --nimcache:"$work/nc_abi" -o:"$work/wrongabi" "$outer/wrongabi.nim"
grep -q 'Bindr contract' "$work/diagnostic"

# Numbers need no contract; they are still checked while they get narrower.
printf 'int increment(int value);\nvoid reset(void);\nvoid *hidden(void);\n' > "$work/scalar.h"
printf 'int increment(int v) { return v < 2147483647 ? v + 1 : v; }\nvoid reset(void) {}\nvoid *hidden(void) { return 0; }\n' > "$work/scalar.c"
"$bindr" "$work/scalar.h" "$work/scalar.nim" > /dev/null
grep -q 'hidden' "$work/scalar.report.txt"
cat > "$work/scalarconsumer.nim" <<'NIM'
import scalar
static: doAssert not declared(hidden)
doAssert increment(-2) == -1
reset()
var refused = false
try: discard increment(high(int))
except ValueError: refused = true
doAssert refused
NIM
nim c -r --hints:off --nimcache:"$work/nc_scalar" --compile:"$work/scalar.c" "$work/scalarconsumer.nim"
echo 'refused headers, contracts, options, copies and wrong builds passed'
