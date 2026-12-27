import portable/[handles, math, types]
import std/times as clock
import std/macros
import inline_instances

type OrderedValue* = distinct int

when (NimMajor, NimMinor) >= (2, 4):
  {.push warning[InvalidCmpOp]: off.}
proc `>=`*(a, b: OrderedValue): int =
  if int(a) < 0:
    raise newException(ValueError, "negative left operand")
  int(a) * 10 + int(b)
when (NimMajor, NimMinor) >= (2, 4):
  {.pop.}

proc `==`*(a, b: BorrowedIndex): bool {.borrow.}
proc `$`*(value: BorrowedIndex): string {.borrow.}
proc `+`*(a, b: BorrowedIndex): BorrowedIndex {.borrow.}

type
  LocalIndex* = distinct int
  RangeIndex* = distinct Natural
  HiddenIndex = distinct int

proc `==`*(a, b: LocalIndex): bool {.borrow.}
proc `$`*(value: LocalIndex): string {.borrow.}
proc `+`*(a, b: LocalIndex): LocalIndex {.borrow.}
proc `-`*(value: HiddenIndex): HiddenIndex {.borrow.}
proc `==`*(a, b: RangeIndex): bool {.borrow.}
proc `$`*(value: RangeIndex): string {.borrow.}

# Rooting this ordinary overload must also ignore the borrowed overloads.
proc `==`*(a, b: ExternalValue): bool = a.amount == b.amount

proc producerOnly*(value: int): int = value + 100
proc producerOnly*(value: LocalIndex): LocalIndex {.borrow.}

macro sharedGenericOverloads(declaration: untyped): untyped =
  result = quote do:
    proc sharedValue*[T](value: T): int = int(value) + 10
    proc sharedValue*[T](values: seq[T]): int = int(values[0]) + 20
    proc sharedValue*[T](values: openArray[T], offset: int): int = int(values[0]) + offset
    proc sharedValue*[T: SomeFloat](value: ptr T): int = int(value[]) + 40
    proc sharedValue*[T](kind: typedesc[T]): int = sizeof(T)
  for routine in result:
    routine[0][1].copyLineInfo(declaration)

sharedGenericOverloads:
  proc sharedValue*[T](value: T): int

static:
  let overloads = bindSym("sharedValue", brForceOpen)
  doAssert overloads.len == 5
  let position = overloads[0].getImpl[0].lineInfoObj
  doAssert position.line > 0
  for symbol in overloads:
    doAssert symbol.getImpl[0].lineInfoObj == position
    doAssert symbol.getImpl[2].kind == nnkGenericParams

doAssert sharedValue(1) == 11
doAssert sharedValue(@[2]) == 22
doAssert sharedValue([3], 30) == 33
var pointed_value = 4.0
doAssert sharedValue(addr pointed_value) == 44
doAssert sharedValue(int) == sizeof(int)

proc doubleValue*(value: int): int {.raises: [].} =
  value * 2

proc failValue*(message: string): int =
  raise newException(ValueError, message)

proc initPosition*(value = 21): int = doubleValue(value)

proc failAfter*(duration = clock.initDuration(milliseconds = 250), position = initPosition()) =
  raise newException(ValueError, $clock.inMilliseconds(duration) & " " & $position)

proc defaultPosition*(value = 21, shouldFail = false): int =
  if shouldFail:
    raise newException(ValueError, "default failed")
  value * 2

proc defaultPosition*(value: string): string = value

proc positionValue*(position = defaultPosition()): int = position

proc failingPosition*(position = defaultPosition(shouldFail = true)): int = position

proc toExternalValue*(amount: int): ExternalValue =
  ExternalValue(amount: amount)

proc toExternalValue*(value: ExternalValue): ExternalValue =
  # Varargs conversion also applies to arguments already of the element type.
  value

proc sumPositive*(values: varargs[ExternalValue, toExternalValue]): int =
  for value in values:
    if value.amount < 0:
      raise newException(ValueError, "negative amount")
    result += value.amount

type FlagKind* = enum
  fkPlain
  fkBold

proc flagText*(kind = fkBold, enabled = true, hidden = false): string =
  $kind & " " & $enabled & " " & $hidden

proc joinTexts*(values: varargs[string, `$`]): string =
  for value in values:
    result.add value

proc firstValue*[T](values: openArray[T]): T =
  values[0]

type HiddenValue = object
  amount: int

# A wildcard exports the instance consumers can name and keeps this one private.
doAssert firstValue([HiddenValue(amount: 4)]).amount == 4
doAssert firstValue([5]) == 5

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

# Wildcard signatures retain the dependency's named pointer identity.
proc handleValue*(value: ExternalHandle): ExternalHandle = value
proc handleMarker*(value: ExternalHandle): int = value.marker + value.token

type LocalHandle* = ptr object of ExternalBase
  token*: int

proc localHandleValue*(value: LocalHandle): LocalHandle = value

type
  GeneratedCall*[T] = object
    args*: T
  OrdinaryCall* = object
    args*: int
  GeneratedAlias* = GeneratedCall[int]

macro generatedCall(declaration: untyped): untyped =
  # Like a signal pragma, expansion consumes the marker and returns a call value.
  result = declaration.copyNimTree()
  if declaration[3].len == 1:
    result[3][0] = newTree(nnkBracketExpr, bindSym"GeneratedCall", newTree(nnkTupleTy))
    result[6] = quote do:
      discard
  else:
    result[3][0] = newTree(nnkBracketExpr, bindSym"GeneratedCall", ident"int")
    let value = declaration[3][1][0]
    result[6] = quote do:
      result.args = `value`

proc markedCall*(value: int) {.generatedCall.}
proc markedCall*(value: int, offset: int) {.generatedCall.}
proc markedEmptyCall*() {.generatedCall.}
discard markedCall(1)

proc aliasedCall*(): GeneratedAlias = GeneratedAlias(args: 1)

proc genericCall*[T](value: T): GeneratedCall[T] = GeneratedCall[T](args: value)
discard genericCall(1)
discard genericCall(HiddenIndex(1))

proc ordinaryCall*(): OrdinaryCall = OrdinaryCall(args: 1)
