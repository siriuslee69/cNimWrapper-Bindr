# TODO

One item per problem (WORKFLOW.md section 8). Done items are REMOVED and named in PROGRESS.md.

- [ ] vkCmd* functions stay raw: their command buffer belongs to a pool, and the reader does not map pools yet.
  why: a renderer must use the raw names there and keep the pool alive itself
  start: grep "no contract" vulkan.report.txt after a run with --registry
  done when: vkAllocateCommandBuffers gives an owner `in CommandPool` and vkCmd* take it as `var`
  needs: nobody
  plan: treat vkAllocate*/vkFree* pairs with a pool parameter as owners whose release takes three arguments
