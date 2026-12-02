import binny/nimony_bindings

const
  bindings {.strdefine.} = "bindings.nim"
  library {.strdefine.} = "libproducer.so"

type
  CounterState = object
    value: int
  Counter = ref CounterState
  CounterId = distinct int16
  Label = object
    text: string

var destroyed = 0

proc `=destroy`(state: CounterState) =
  inc destroyed

proc newCounter(initial: int): Counter =
  Counter(value: initial)

proc advance(counter: Counter; amount: CounterId): int =
  if int16(amount) < 0:
    raise newException(ValueError, "negative amount")
  counter.value += int16(amount)
  counter.value

proc positive(counter: Counter): bool =
  counter.value > 0

proc destroyedCount(): int =
  destroyed

proc newLabel(): Label =
  Label(text: "managed string")

proc clearLabel(label: var Label) =
  label.text.setLen(0)

proc labelLength(label: Label): int =
  label.text.len

generateNimonyBindings(
  bindings, library, "counter", newCounter, advance, positive, destroyedCount,
  newLabel, clearLabel, labelLength,
)
