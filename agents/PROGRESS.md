# Progress

Commit Message: The inside of C functions is read into a tree with every type step written out

Features (Total / Done):
- a full reader for C declarations (function pointers, `...`, bit fields, unions, attributes)
- constants worked out with C's own rules
- layout check by both compilers before anything is written
- contracts: arrays, texts, lists, owners with parents, thread rules, alignment, C checks
- facts from vk.xml: 46 owners, 338 of 777 functions safe, struct types filled in
- Wayland client modules from protocol files, no libwayland headers needed

- the inside of functions (level4/cbody.nim): a tree in which every silent step of C is written out,
  for Paw-CTranslator. Out of 320 random kernel files 7,943 functions were read and 95 refused.

Features (In Progress): none

Last big change (2026-12-24): the old generator knew seven headers by their hash
and put one lock around everything else. Real headers broke it (Vulkan 2 errors,
gl.h 25, `...` became one parameter). The front end was written anew.

Checked: unit tests; contract tests under arc, orc and with address and
undefined-behaviour sanitizers; nine real headers; the Vulkan module created an
instance, a device and a buffer on the real driver; the Wayland module listed the
compositor's objects; AES and BLAKE2 vectors through the raw module.
Not run: `test_realworld` for libsodium, liboqs and OpenSSL as a whole (they build
the C libraries first). Their raw modules were generated and compile.
