# Progress

Commit Message: Bindr rewritten: real C parser, contracts, owners without a lock, Vulkan and Wayland readers

Features (Total / Done):
- a full reader for C declarations (function pointers, `...`, bit fields, unions, attributes)
- constants worked out with C's own rules
- layout check by both compilers before anything is written
- contracts: arrays, texts, lists, owners with parents, thread rules, alignment, C checks
- facts from vk.xml: 46 owners, 338 of 777 functions safe, struct types filled in
- Wayland client modules from protocol files, no libwayland headers needed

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
