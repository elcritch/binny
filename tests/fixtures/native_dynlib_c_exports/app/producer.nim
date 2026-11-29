import ../dep/pixie
import ../other/common as otherCommon
import std/[macros, unicode]
import unrelated
include "shared.inc"
discard unrelated.otherMarker()

type Owned* = object
  data*: ptr int

var released: int

proc `=destroy`(value: Owned) =
  if value.data != nil:
    dealloc value.data
    inc released
proc `=copy`(destination: var Owned, source: Owned) {.error.}
proc `=dup`(source: Owned): Owned {.error.}

proc newOwned*(value: int): Owned =
  result.data = cast[ptr int](alloc(sizeof(int)))
  result.data[] = value
proc consumeOwned*(value: sink Owned): int {.inline.} = value.data[]
proc releasedCount*(): int = released

proc producerValue*(): int =
  copy(newImage(3, 4), 1).width + otherCommon.newImage(3, 4) + otherCommon.copy(1)

discard producerValue()
markInitialized()
discard runeLenAt("a", 0)

# Both specializations share the template declaration's source location.
template exportOffset(T: typedesc, amount: int) =
  proc applyOffset*(output: var T, value: int) {.inline.} =
    output = T(value + amount)

# Deliberately map the two invocations to one expansion site as well.
macro emitOffsets(first, second: untyped): untyped =
  result = newStmtList()
  for (typ, amount) in [(first, 3), (second, 7)]:
    let expansion = newCall(bindSym"exportOffset", typ, newLit(amount))
    expansion.copyLineInfo(first)
    result.add expansion

emitOffsets(int16, int32)
