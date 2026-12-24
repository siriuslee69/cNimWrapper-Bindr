#!/usr/bin/env bash
# Who frees, and when: overwritten, moved, thrown out by an exception, given
# away, dropped on another thread. Called by run.sh with its private folder.
set -euo pipefail
bindr=$1/bindr
work=$1/ownership
mkdir -p "$work"
cd "$work"
cat >items.h <<'HEADER'
typedef struct item item;
item *item_new(void);
void item_release(item *it);
void item_give(item *it);
int released(void);
int home(void);
void fail_next(void);
HEADER
cat >items.c <<'C'
#include <stdlib.h>
#include <stdatomic.h>
#include "items.h"
struct item { int x; };
static atomic_int frees, fail;
static _Thread_local int here;
item *item_new(void) {
  if (fail) { fail = 0; return NULL; }
  here = 1;
  return calloc(1, sizeof(item));
}
void item_release(item *it) { if (!it) abort(); if (!here) frees += 1000; ++frees; free(it); }
void item_give(item *it) { free(it); }
int released(void) { return frees; }
int home(void) { return here; }
void fail_next(void) { fail = 1; }
C
for rule in any lock one; do
  mkdir -p $rule
  printf 'threads %s\nowner Item = item_new -> item_release\nfn item_give(it: take Item) as give\n' $rule > $rule/items.contract
  "$bindr" items.h $rule/items.nim --contract $rule/items.contract >/dev/null
  cat >$rule/consumer.nim <<'NIM'
import items
proc failInScope() =
  var original = newItem()
  var replacement = newItem()
  replacement = move(original)
  doAssert released() == 1
  raise newException(IOError, "test exception")
try: failInScope()
except IOError: discard
doAssert released() == 2
fail_next()
var refused = false
try: discard newItem()
except CallError: refused = true
doAssert refused and released() == 2
give(newItem())
doAssert released() == 2, "the C side owns it now"

var mail: Channel[Item]
proc elsewhere() {.thread.} =
  var x = mail.recv()
  doAssert not x.isNil
mail.open(1)
var t: Thread[void]
createThread(t, elsewhere)
mail.send(newItem())
joinThread(t)
when defined(one):
  # put aside by the other thread, released at home by the next call
  doAssert home() == 1
  doAssert released() == 3
else:
  doAssert released() in [3, 1003]
mail.close()
NIM
  nim c -r -d:$rule --threads:on --mm:$([[ $rule == any ]] && echo arc || echo orc) --hints:off --warnings:off \
    --nimcache:$rule/nc --compile:items.c $rule/consumer.nim
done
echo 'overwritten, moved, thrown, given away and dropped elsewhere passed'
