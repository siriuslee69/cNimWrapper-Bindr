#!/usr/bin/env bash
# Exercise both the public admission rules and the legacy tokenizer/parser.
set -euo pipefail
work=$1
prefixes=('typedef struct {' 'int f(int a,' '#define M(x) (' 'void (*fp)('
          'enum E {' 'extern "C" {' '/* unfinished' 'int a[0xFFFFFFFF')
suffixes=('' '(((((' ']]};' $'\n# endif\n' 'void);' '...);' '"abc' 'uint8_t **;')
cases=0
for prefix in "${prefixes[@]}"; do
  for suffix in "${suffixes[@]}"; do
    printf '%s%s\n' "$prefix" "$suffix" >"$work/malformed.h"
    status=0
    timeout 3 "$work/bindr" "$work/malformed.h" "$work/rejected.nim" >"$work/message" 2>&1 || status=$?
    [[ $status == 1 && ! -e "$work/rejected.nim" ]]
    grep -q 'no reviewed safe contract' "$work/message"
    timeout 3 "$work/bindr" "$work/malformed.h" "$work/legacy.nim" --raw >/dev/null
    cases=$((cases + 1))
  done
done
echo "$cases malformed-header cases passed in both generator modes"
