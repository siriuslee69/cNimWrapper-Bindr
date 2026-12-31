## Name, version, description, license and author live in ONE place:
## [project] in configs/default.toml.
when fileExists(thisDir() & "/../Augment-Tasks/src/preset.nims"):
  include "../Augment-Tasks/src/preset.nims"
elif fileExists(thisDir() & "/submodules/Augment-Tasks/src/preset.nims"):
  include "submodules/Augment-Tasks/src/preset.nims"
else:
  {.error: "Augment-Tasks/src/preset.nims not found: git submodule update --init submodules/Augment-Tasks".}

version       = projectValue("version")
author        = projectValue("author")
description   = projectValue("description")
license       = projectValue("license")
srcDir        = "."
bin           = @["c_nim_wrapper_bindr"]

requires "nim >= 2.0.0"

const
  ownTasks: array[1, string] = ["test"]
  cliEntry: string = "c_nim_wrapper_bindr.nim"

task test, "Unit tests, then the safe bindings of six real libraries":
  exec "nim c -r --hints:off -o:build/evaluation/test_bindr evaluation/tests/unit/test_bindr.nim"
  exec "nim c -r --hints:off -o:build/evaluation/test_bodies evaluation/tests/unit/test_bodies.nim"
  exec "bash evaluation/tests/contracts/run.sh"

task test_contracts, "Only the safe bindings (BINDR_SANITIZE=1 adds the C sanitizers)":
  exec "bash evaluation/tests/contracts/run.sh"

task setup, "Fetch the C libraries used by the tests":
  exec "nim r tools/ensure_env.nim -- --submodules --builddirs"

task test_realworld, "Raw bindings against the libraries' own test vectors (builds libsodium and liboqs first)":
  exec "nim r tools/ensure_env.nim -- --submodules --builddirs"
  exec "nim r tools/build_libsodium.nim"
  exec "nim r tools/build_liboqs.nim"
  exec "nim r tools/prepare_libsodium_header.nim"
  exec "nim r tools/prepare_liboqs_header.nim"
  for n in ["tiny_aes_c", "blake2_ref", "libsodium", "liboqs"]:
    exec "nim c -r evaluation/tests/realworld/" & n & "_runner.nim"

task test_realworld_openssl, "The same for OpenSSL (builds it first, takes long)":
  exec "nim r tools/build_openssl.nim"
  exec "nim c -r evaluation/tests/realworld/openssl3_runner.nim"

when fileExists(thisDir() & "/../Augment-Tasks/src/nimbleTasks.nims"):
  include "../Augment-Tasks/src/nimbleTasks.nims"
elif fileExists(thisDir() & "/submodules/Augment-Tasks/src/nimbleTasks.nims"):
  include "submodules/Augment-Tasks/src/nimbleTasks.nims"
else:
  {.error: "Augment-Tasks not found: git submodule update --init submodules/Augment-Tasks".}
