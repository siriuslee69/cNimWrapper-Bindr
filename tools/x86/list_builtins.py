#!/usr/bin/env python3
"""Writes src/protocols/level4/x86_builtins.txt: the types of gcc's special instructions.

  immintrin.h ──▶ all names __builtin_ia32_... ──▶ gcc is told something wrong about each of them
                                                          │ "conflicting types ... have 'unsigned int(unsigned int, ...'"
                                                          ▼
  crc32qi <tab> unsigned int(unsigned int,  unsigned char)

gcc has no list to ask for, but its complaint names the true type. Run it again for a newer gcc:

  python3 -I tools/x86/list_builtins.py src/protocols/level4/x86_builtins.txt
"""
# {.role: metaOrchestrator, tag: "x86".}
import glob, os, re, subprocess, sys, tempfile

def said(args):
    return subprocess.run(args, capture_output=True, text=True, env={**os.environ, "LC_ALL": "C"})

def main():
    headers = said(["gcc", "-print-file-name=include"]).stdout.strip()
    text = "".join(open(f, errors="replace").read() for f in sorted(glob.glob(headers + "/*.h")))
    names = [n for n in sorted(set(re.findall(r"__builtin_ia32_\w+", text))) if not n.endswith("_")]
    # the headers say themselves which instruction sets they need: #pragma GCC target("avx2,bmi")
    sets = sorted({"-m" + s for p in re.findall(r'pragma GCC target ?\("([^"]*)"', text) for s in p.split(",") if "=" not in s and s[:3] not in ("no-", "gen")})
    with tempfile.TemporaryDirectory() as d:
        file = d + "/all.c"
        with open(file, "w") as f:
            f.write("struct z;\n")
            for i, n in enumerate(names): f.write(f"extern struct z ***x{i}(void); extern __typeof__({n}) x{i};\n")
        err = said(["gcc", "-fsyntax-only", "-fmax-errors=0", "-fdiagnostics-color=never", *sets, "-march=x86-64-v3", file]).stderr
    R = {names[int(m[1])]: m[2] for m in re.finditer(r"conflicting types for .x(\d+).; have .(.*).\n", err)}
    with open(sys.argv[1], "w") as f:
        for n in sorted(R): f.write(n[len("__builtin_ia32_"):] + "\t" + R[n] + "\n")
    print(len(R), "of", len(names), "instructions; without a type:", ", ".join(n for n in names if n not in R)[:300])

main()
