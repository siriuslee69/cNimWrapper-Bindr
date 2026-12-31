# Borders

job: reads C (headers, the inside of functions, and Wayland or Vulkan description files) and writes Nim modules that call the library safely
not its job: writing Nim out of the inside of functions (Paw-CTranslator; Bindr only hands it the tree); the libraries themselves, or nicer calls on top of one library (they go to the repo that uses it); generated bindings live in the repo that needs them (Lumen-GpuBindings, Tyr-Crypto)
never imports: Lumen-GpuBindings, Lumen-Renderer, Lumen-Window, Raven-NimUI, Tyr-Crypto
may be imported by: Paw-CTranslator
