type ExternalValue* = object
  amount*: int

type BorrowedIndex* = distinct int

type ExternalBase* {.inheritable.} = object
  marker*: int
