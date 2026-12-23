template bindrOwnedApi(PublicType, constructor, nativeCreate, nativeRelease: untyped) =
  ## Generate an exclusive owner for a zero-argument native constructor.
  type PublicType* = object
    resource: BindrHandle[typeof(nativeCreate())]
  proc `=copy`(dest: var PublicType, source: PublicType) {.error.}
  proc constructor*(): PublicType =
    result.resource = bindrOwn(nativeCreate(), nativeRelease)
  proc nativeBorrow(value: var PublicType): auto {.inject.} =
    bindrBorrow(value.resource)
