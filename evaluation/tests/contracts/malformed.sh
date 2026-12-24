#!/usr/bin/env bash
# 64 broken headers, in both modes: a message or a module, never a crash, a
# hang or half a file. Called by run.sh with its private folder.
set -euo pipefail
bindr=$1/bindr
work=$1/malformed
mkdir -p "$work"
prefixes=('typedef struct {' 'int f(int a,' '#define M(x) (' 'void (*fp)('
          'enum E {' 'extern "C" {' '/* unfinished' 'int a[0xFFFFFFFF')
suffixes=('' '(((((' ']]};' $'\n# endif\n' 'void);' '...);' '"abc' 'uint8_t **;')
one() { # number, header text
  local d=$work/$1 status mode
  mkdir -p "$d"
  printf '%s\n' "$2" >"$d/malformed.h"
  for mode in --only= --raw; do
    status=0
    timeout 60 "$bindr" "$d/malformed.h" "$d/out.nim" $([[ $mode == --raw ]] && echo --raw) >"$d/message" 2>&1 || status=$?
    [[ $status -le 1 ]] || { echo "exit $status for: $2"; return 1; }
    ! grep -q 'unhandled exception' "$d/message" || { cat "$d/message"; return 1; }
    [[ $status == 0 || ! -e "$d/out.nim" ]] || { echo "half a file for: $2"; return 1; }
    [[ $mode == --raw || $status == 1 ]] || { echo "accepted: $2"; return 1; }
  done
}
n=0
pids=()
for prefix in "${prefixes[@]}"; do
  for suffix in "${suffixes[@]}"; do
    one $n "$prefix$suffix" &
    pids+=($!)
    n=$((n + 1))
    if (( n % 8 == 0 )); then for p in "${pids[@]}"; do wait "$p"; done; pids=(); fi
  done
done
echo "$n malformed headers passed in both modes"
