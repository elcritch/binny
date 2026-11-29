import types
import ../protocol
discard sizeof(ExternalBase)
var held: Base
proc make*(baseCounter, childCounter: ptr int): Base =
  ProducerChild(
    name: "base",
    data: "child",
    token: Token(counter: baseCounter),
    extra: Token(counter: childCounter),
  )

proc isProducer*(x: Base): bool =
  x of ProducerChild

proc name*(x: Base): string =
  x.name

proc setSecret*(x: Base, value: string) =
  x.secret = value

proc secretLength*(x: Base): int =
  x.secretLen

proc hold*(x: Base) =
  held = x

proc release*() =
  held = nil

proc roundtrip*(x: Base): Base =
  x

proc roundtripChild*(x: ProducerChild): ProducerChild =
  x

type Hidden* = ref object of Base
  hidden: Token

proc makeHidden*(baseCounter, childCounter: ptr int): Hidden =
  Hidden(
    name: "hidden",
    token: Token(counter: baseCounter),
    hidden: Token(counter: childCounter),
  )

proc callNumber*(x: Base): int {.raises: [].} =
  number(x)
