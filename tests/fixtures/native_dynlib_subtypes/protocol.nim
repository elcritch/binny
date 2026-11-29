type
  ExternalRef*[T] = ref object of RootObj
    value*: T
  ExternalBase* = ExternalRef[int]
