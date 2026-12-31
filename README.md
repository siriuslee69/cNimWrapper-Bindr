# 🌊 Bindr (cNimWrapper-Bindr)

## Installation

NixOS:

```sh
git clone --recurse-submodules https://github.com/siriuslee69/cNimWrapper-Bindr
cd cNimWrapper-Bindr
nix-shell -p nim gcc
nim c -d:release -o:bindr c_nim_wrapper_bindr.nim
```

Windows 11: install Nim (it brings a C compiler), then the same last two lines
(`-o:bindr.exe`).

Bindr asks a C compiler to read the header, so `gcc`, `clang` or `cc` must be on
the PATH (or `--cc NAME`).

## Usage

```sh
bindr foo.h foo.nim                                # numbers only: safe without help
bindr foo.h foo.nim --contract foo.contract        # everything the contract describes
bindr aes.h aes.nim --contract tiny_aes            # a contract that comes with Bindr
bindr vulkan.h vulkan.nim --registry vk.xml --table Vulkan --winapi
bindr foo.h foo.nim --raw                          # every C function as it is, unchecked
bindr wayland wl.nim wayland.xml xdg-shell.xml     # client side of Wayland protocols
nimble test                                        # all checks (needs libcrypto, libsodium)
```

It writes:

```text
  foo.nim           the module
  foo.report.txt    what was left out, and why
  foo_layout.nim    (raw modules) sizes and places as asserts, for other platforms
  foo_inline.c      only when the header has `static inline` functions or the
                    contract has `check` lines; it is compiled along by itself
```

Contracts that come with Bindr: `tiny_aes blake2 openssl_buffer openssl_sha
sodium_sha sodium_utils oqs_common`.

---

## What it does

A C library comes with a *header*: a list of the functions it has. Bindr reads
that list and writes a Nim file, so a Nim program can call the library.

A header leaves things out. It says "give me an address and a number". It does
not say that the number counts the things at the address, who has to free the
result, or whether two threads may call at once. Programs crash on exactly these
three things. We write them down once, in a small text file, and Bindr turns
them into Nim calls that cannot be used wrongly.

```text
  foo.h ──C compiler──▶ words ──▶ declarations ─┐
                                                ├─▶ foo.nim ──▶ checked by Nim and
  foo.contract  or  vk.xml ──▶ facts ───────────┘               by C, then written
```

**Def. 1 (raw binding).** The C function under its C name, with addresses and
all. In a safe module these stay private.
**Def. 2 (contract).** The text file with the facts a header leaves out.
**Def. 3 (owner).** A Nim object that holds one thing the library made, and gives
it back by itself. It can be moved but not copied.
**Def. 4 (exclusive).** "The library changes this object." Nim's `var`: whoever
has it is the only one, so no lock is needed.
**Def. 5 (alignment).** An address that is a multiple of 16, 32 or 64. SIMD (one
instruction that works on 4 to 16 numbers at once) needs that; a wrong address
stops the program.

## The contract

```text
# foo.contract
threads any                                     any | lock | one
owner Oven = k_oven_new -> k_oven_free          who makes it, who frees it
owner Pan in Oven = k_pan_create -> k_pan_destroy
owner Font = open_file | open_memory -> close   two ways to make one
fn k_pan_create(name: text) as newPan
fn k_oven_heat(oven: exclusive Oven) -> zero as heat
fn k_pan_name(pan: borrow Pan) -> text as name
fn k_scale(values: inout[count] align 16) as scale
check K_VERSION >= 3                            a C condition; the build stops if not so
nim:
proc twice*(o: var Oven) =                      # the rest is Nim, taken as it is
  heat(o, 1)
  heat(o, 1)
```

```nim
var oven = newOven(2)
var pan = newPan(oven, "omelette")    # the pan keeps the oven alive
heat(oven, 180)                       # raises CallError when C reports a failure
echo name(pan)
scale(numbers, 2.0)                   # no copy; the address is checked first
```                                   

Words for a parameter:

```text
  word          C                         Nim
  ────────────  ────────────────────────  ──────────────────────────────────────────
  in[n]         const T *p, size_t n      p: openArray[T]    n is filled in
  out[n]        T *p, size_t n            p: var openArray[T]
  out[32]       T p[32]                   result: array[32, T]
  inout[n]      T *p, size_t n            p: var openArray[T]
  list[n]       uint32_t *n, T *p         result: seq[T]     asks how many, makes
                                                             room, asks again
  in            const T *p                p: T
  out           T *p                      result: T
  text          const char *p             p: string          no zero inside
  borrow X      const X *p                p: X               many threads at once
  exclusive X   X *p                      p: var X           one thread at a time
  take X        X *p                      p: sink X          C frees it from now on
  handle        X p                       the bare handle; its owner is elsewhere
  nil           T *p                      not asked for, always nil
  ... align 32  behind in/out/inout       ValueError when the address does not fit
```

Two arrays that name the same count must be equally long. A parameter that is a
plain number needs no word. A parameter that is an owner's handle counts as
`borrow`.

Words for the result (after `->`):

```text
  zero       0 is success, all else raises CallError (code = the number)
  positive   below 0 raises; the number comes back as `status`
  nonnil     nil raises
  truezero   0 is true
  text       copied into a string
  own X      a new owner X
  value      handed on (the default for numbers)
  ignore     dropped
```

Every line is compared with the header. A function or parameter that is not
there stops the run, so a new version of the library cannot silently make a
contract wrong.

## Threads

```text
  threads any    no lock. borrow = many readers, exclusive = `var` = one writer.
                 The library must keep no hidden shared state.
  threads lock   one lock around every call of this library. The default when
                 there is no contract, because nothing is known.
  threads one    calls from a second thread raise ValueError. An owner dropped on
                 another thread is put aside and freed at home by the next call.
```

The count inside an owner is atomic (safe to change from several threads at
once), so a parent may be let go on one thread and its child on another.

## SIMD

- Arrays are passed as address and length. Nothing is copied.
- `alignedBytes(n)` gives zeroed memory that begins at a multiple of 64.
- Register types (`__m128`, `__m256i`, `float32x4_t`) keep their C type and
  travel in registers.

## How C becomes Nim

```text
  C                               Nim
  ──────────────────────────────  ───────────────────────────────────────────────
  enum { A, B = 4 }               const A = 0, B = 4      (a C enum may hold any
                                                            number, a Nim enum not)
  typedef struct X {..} Y         Y = object
  struct X;                       X = object, only used behind `ptr`
  unsigned a : 3                  a {.bitsize: 3.}: cuint
  union { int a; float b; };      anon1: a union object with a and b
  void (*cb)(void *)              proc(..) {.cdecl, gcsafe, raises: [].}
  int f(const char *, ...)        {.varargs.}
  #define N (1 << 4)              const N = 16
  #define F(x) ...                left out, named in the report
  GL_INT and GLint                GL_INT and GLintT       (one name for Nim)
  __attribute__((packed))         {.packed.}
```

After writing, Bindr asks the C compiler for the size of every struct and the
place of every field, and has Nim compare. When one differs, nothing is written.

## Three ways to load a library

```text
  (nothing)          the linker finds the functions        --passL:-lfoo
  --dynlib NAME      opened when the program starts        libEGL.so.1
  --table Vulkan     loadVulkan(find) fills a table        for OpenGL and Vulkan
```

## The inside of functions

Bindr reads the lines of a function too. Nothing is written from them here; another
program (Paw-CTranslator) takes the tree and writes Nim.

```nim
import protocols/level0/lexer, protocols/level4/cbody

var R = readFile(lex(readFile("gcd.i"), proc(f: string): bool = f.endsWith("gcd.c")))
let b = R.bodyOf("gcd")     # gcd.i <- cc -E gcd.c
echo b.refused              # "" = understood; otherwise the line and the reason
```

**Def. (tree).** A function as nested parts. `return a + b;` is a "return" that holds
a "+" that holds `a` and `b`. Every part knows its type.

C changes the type of numbers without saying so. The tree says it:

```text
  unsigned char f(unsigned char a, unsigned char b) { return a + b; }

  return ── cut to unsigned char ── + (int) ─┬─ grow to int ── a
                                             └─ grow to int ── b
```

## Files

```text
  c_nim_wrapper_bindr.nim            the command line
  src/protocols/types.nim            every shared type
  src/protocols/level0/lexer.nim     text -> words
  src/protocols/level0/names.nim     names that do not clash
  src/protocols/level1/preprocess    runs the C compiler, with a time limit
  src/protocols/level1/constexpr     works out constants
  src/protocols/level2/cparse        words -> declarations
  src/protocols/level2/contract      reads x.contract
  src/protocols/level2/vkregistry    reads vk.xml into a contract
  src/protocols/level2/wayland       reads Wayland protocol files
  src/protocols/level3/emit_raw      declarations -> Nim
  src/protocols/level3/emit_safe     contract -> checked calls
  src/protocols/level3/layout        sizes and places, asked from both compilers
  src/protocols/level4/generate      the whole way
  src/support/*.nim.inc              Nim text put into generated modules
  src/contracts/                     the contracts that come with Bindr
```

## 🐦‍🔥 Issue playbook

- **"the C compiler refused x.h"**: the header needs another header first. Pass
  `-I folder`, or write a two-line header that includes both.
- **"no function here is safe without a contract"**: write one, or use `--raw`.
- **"x needs a word for parameter 'p'"**: the contract line is not complete.
- **OpenSSL, `configuration.h` not found**: OpenSSL writes that file while it is
  built. Use the headers of an installed OpenSSL (`BINDR_OPENSSL_INCLUDE` for the
  tests).
- **A program hangs in a call with `threads lock`**: the C library calls back into
  Nim, and that code calls the library again. Use `threads any` if the library
  allows it.
- **A contract is a promise by its author.** `threads any` for a library with
  hidden state, or a wrong `[n]`, is not noticed.
- **Structs with bit fields** are compared when the program starts, not while it
  is built: only the C compiler knows their size.
