import portable/[math, types]
import std/times as clock

proc doubleValue*(value: int): int {.raises: [].} =
  value * 2

proc failValue*(message: string): int =
  raise newException(ValueError, message)

proc failAfter*(duration = clock.initDuration(milliseconds = 250), position = doubleValue(21)) =
  raise newException(ValueError, $clock.inMilliseconds(duration) & " " & $position)

proc toExternalValue(amount: int): ExternalValue =
  ExternalValue(amount: amount)

proc sumPositive*(values: varargs[ExternalValue, toExternalValue]): int =
  for value in values:
    if value.amount < 0:
      raise newException(ValueError, "negative amount")
    result += value.amount

proc maybeText*(shouldFail: bool): string =
  if shouldFail:
    raise newException(ValueError, "text failed")
  "text ok"

type TextBatch* = object
  heading*: string
  values*: seq[string]

proc readBatch*(shouldFail: bool): TextBatch =
  if shouldFail:
    raise newException(ValueError, "batch failed")
  TextBatch(heading: "batch", values: @["one", "two", "three"])

proc mutateThenFail*(value: var int) =
  value = 41
  raise newException(ValueError, "mutation failed")

proc privateFailure() =
  raise newException(ValueError, "inferred failure")

proc inferredFailure*() =
  privateFailure()

var storedValue = 7

proc borrowedValue*(shouldFail: bool): var int =
  if shouldFail:
    raise newException(ValueError, "borrow failed")
  storedValue

discard identityValue(ExternalValue(amount: 1))

when not defined(exceptionIncremental):
  iterator valuesThenFail*(): int =
    yield 1
    yield 2
    raise newException(ValueError, "iterator failed")

  iterator closureValuesThenFail*(): int {.closure.} =
    yield 3
    raise newException(ValueError, "closure iterator failed")
