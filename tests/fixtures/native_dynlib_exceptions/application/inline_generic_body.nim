proc inlineIncluded*[T](value: T): T {.inline.} =
  value + 2
