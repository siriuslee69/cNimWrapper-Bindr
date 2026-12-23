type
  BindrResource[T] = object
    value: T
    release: proc(value: T) {.nimcall, gcsafe, raises: [].}
  BindrHandle*[T] = ref BindrResource[T]

proc `=destroy`[T](resource: var BindrResource[T]) =
  if resource.release != nil:
    resource.release(resource.value)

proc `=copy`[T](dest: var BindrResource[T], source: BindrResource[T]) {.error.}

proc bindrBorrow*[T](handle: BindrHandle[T]): T =
  ## Borrow for a synchronous native call while the owner is alive.
  if handle.isNil:
    raise newException(ValueError, "empty Bindr handle")
  result = handle.value

template bindrOwn*(expression, cleanup: untyped): untyped =
  ## Adopt one owned native pointer, evaluating its constructor once.
  block:
    type NativeValue = typeof(expression)
    proc bindrCleanup(value: NativeValue) {.gensym, nimcall, gcsafe, raises: [].} =
      cleanup(value)
    var owner = BindrHandle[NativeValue]()
    owner.value = expression
    if owner.value.isNil:
      raise newException(ValueError, "native constructor returned nil")
    owner.release = bindrCleanup
    owner
