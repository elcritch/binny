import types

type Operation* = enum
  failValue ## Shares its name with the producer's raising routine.

proc externalDouble*(value: int): int {.raises: [].} =
  value * 2

proc identityValue*[T](value: T): T {.raises: [].} =
  value
