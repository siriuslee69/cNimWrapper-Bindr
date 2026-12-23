#!/usr/bin/env bash
set -euo pipefail
work=$1
cat >"$work/lifetime.h" <<'HEADER'
void *item_new(void);
void item_release(void *item);
int released(void);
void fail_next(void);
HEADER
cat >"$work/lifetime.c" <<'C'
#include <stdlib.h>
#include "lifetime.h"
static int frees, fail;
void *item_new(void) {
  if (fail) { fail = 0; return NULL; }
  return malloc(1);
}
void item_release(void *item) {
  if (!item) abort();
  ++frees;
  free(item);
}
int released(void) { return frees; }
void fail_next(void) { fail = 1; }
C
cat >"$work/lifetime_api.nim" <<'NIM'
bindrOwnedApi(Item, newItem, item_new, item_release)
proc releases*(): int = int(released())
proc failNextAllocation*() = fail_next()
NIM
"$work/bindr" "$work/lifetime.h" "$work/items.nim" --contract "$work/lifetime_api.nim"
cat >"$work/lifetime_consumer.nim" <<'NIM'
import items
proc failInScope() =
  var original = newItem()
  var replacement = newItem()
  replacement = move(original)
  doAssert releases() == 1
  raise newException(ValueError, "test exception")
try: failInScope()
except ValueError: discard
doAssert releases() == 2
failNextAllocation()
try:
  discard newItem()
  doAssert false
except ValueError: discard
doAssert releases() == 2
NIM
for mm in arc orc; do
  nim c -r --mm:"$mm" --hints:off --compile:"$work/lifetime.c" "$work/lifetime_consumer.nim"
done
echo 'constructor failure, overwritten owner, move and exception cleanup passed'
