import ../dep/common as model
import ../other/common as other

proc blend*(value: model.Value, shade: other.Value, amount = 5): int =
  value.first * shade.second + amount

proc blend*(value: other.Value, shade: model.Value, amount = 5): int =
  value.second - shade.first + amount

proc selectedArity*(): int =
  12

proc selectedArity*(value: int): int =
  value + 1

proc selectedMode*(value: int): int =
  value + 3

proc selectedMode*(value: var int): int =
  value += 5
  value

proc selectedGeneric*[T](value: T): int =
  int(value) + 5

proc selectedGeneric*[T](first, second: T): int =
  int(first) + int(second)

proc weightedTotal*[T](value: T, weight: var int, offset = 2): int =
  result = int(value) * weight + offset
  inc weight

discard selectedGeneric[int](1)
discard selectedGeneric[int](1, 2)
discard selectedGeneric[uint16](1)
