# Progress

Commit Message: fix windows openssl build flow for full test suite

Features (Planned):
- Keep OpenSSL build portable across Windows and Linux with no machine-specific paths.
- Keep `nimble test_all_full` passing end-to-end.
- Preserve reliable incremental rebuild behavior for OpenSSL artifacts.

Features (Done):
- Windows OpenSSL make now runs with `mingw32-make SHELL=cmd.exe PERL=perl`.
- Added cleanup of stale generated OpenSSL files that break incremental rebuilds.
- Updated generated Makefile patching for cmd-shell compatibility (`CC=`, `rm`, `chmod` patterns).
- Added Windows artifact install step to place `libcrypto.a` into `testBuilds/openssl/install/lib`.
- Verified `nimble test_all_full` passes, including `tests/realworld/openssl3_runner.nim`.

Features (In Progress):
- Monitor whether additional OpenSSL install artifacts are needed for future test coverage beyond `libcrypto.a`.

Notes:
- Last change/problem: OpenSSL build in `test_all_full` failed due shell/path handling in generated Makefile and stale `builddata.pm`.
- Fix attempts: switched make shell/tooling invocation for Windows, patched generated command patterns, and cleared stale generated files; full suite now passes.

Bindr now embeds a shared owner for native pointers in generated modules.
Verified alias cleanup, failed adoption and independent owners on four worker
threads under ARC and ORC. Public raw declarations still need library lifetime
and threading contracts before they can become safe Nim APIs.

Public generation now requires a reviewed contract. Built-in operations cover
tiny-AES-c, BLAKE2, OpenSSL buffers and libsodium utilities. The closed
surface and move-only buffer owner were exercised under ARC/ORC with eight
workers and native address/undefined-behavior sanitizers. Legacy real-world
parser suites select raw mode explicitly.
Plain int/void prototype headers generate checked scalar calls automatically.
The regression harness also verifies exclusive-owner transfer across threads,
custom owner contracts, invalid scalar signatures and native-int overflow.
The final matrix includes a locally built liboqs, both SHA-256 adapters,
CBC and CTR boundaries, and a 64-input malformed-header corpus in safe and
raw mode. All five repositories' legacy vector suites were also exercised.
