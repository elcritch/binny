proc newImage*(width, height: uint16): int = int(width) + int(height)
proc copy*(value: int): int = value + 100
proc readImage*(value: uint16): int {.inline.} = int(value) + 200

var stamps = 0
proc defaultStamp*(): int =
  inc stamps
  13
proc stampCalls*(): int = stamps

type Value* = object
  second*: int

proc copy*(value: Value): Value = value
