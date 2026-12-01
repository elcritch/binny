proc inlineDirect*[T](value: T): T {.inline.} =
  value + 1

include inline_generic_body
