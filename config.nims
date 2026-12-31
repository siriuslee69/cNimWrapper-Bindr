# begin Nimble config (version 2)
when withDir(thisDir(), system.fileExists("nimble.paths")):
  include "nimble.paths"
# end Nimble config

## Build presets: configs/default.toml, plus configs/<name>.toml with -d:preset=<name>.
when fileExists(thisDir() & "/../Augment-Tasks/src/preset.nims"):
  include "../Augment-Tasks/src/preset.nims"
elif fileExists(thisDir() & "/submodules/Augment-Tasks/src/preset.nims"):
  include "submodules/Augment-Tasks/src/preset.nims"
else:
  proc applyPreset() = echo "config.nims: Augment-Tasks/src/preset.nims not found; configs/*.toml ignored."
applyPreset()

switch("path", thisDir() & "/src")
if dirExists(thisDir() & "/../Augment-Pragmas/meta"):
  switch("path", thisDir() & "/../Augment-Pragmas/meta")
elif dirExists(thisDir() & "/submodules/Augment-Pragmas/meta"):
  switch("path", thisDir() & "/submodules/Augment-Pragmas/meta")
switch("threads", "on")
