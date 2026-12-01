import binny/native_dynlib/declarations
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

type PrivateContentView = ref object of Base

method number*(x: PrivateContentView): int {.raises: [].} =
  81

proc contentView*(): PrivateContentView =
  PrivateContentView()

proc makeContentView*(): Base =
  contentView()

proc makeHidden*(baseCounter, childCounter: ptr int): Hidden =
  Hidden(
    name: "hidden",
    token: Token(counter: baseCounter),
    hidden: Token(counter: childCounter),
  )

proc roundtripHidden*(value: Hidden): Hidden =
  value

proc callNumber*(x: Base): int {.raises: [].} =
  number(x)

type LabelStyle* {.pure.} = enum
  plain
  annotated

proc formatLabel*(
    label = "widget", style = LabelStyle.annotated, repeatCount = 2, active = true
): string {.raises: [].} =
  if active:
    for index in 0 ..< repeatCount:
      result.add label
      if style == LabelStyle.annotated:
        result.add '!'

var currentLabelStyle = LabelStyle.plain

proc useLabelStyle*(style = currentLabelStyle): LabelStyle {.raises: [].} =
  style

const labelPrefix = "> "
let widgetProtocol* = "widget"
registerNativeNim(widgetProtocol):
  template widgetDescription*(): string = "projected widget"

nativeNim:
  project:
    widgetProtocol
  client:
    const labelPrefix = "> "
  shared:
    template decoratedLabel*(): string =
      labelPrefix & formatLabel()

proc nativeDecoratedLabel*(): string {.raises: [].} =
  decoratedLabel()
import ./[facade_a, facade_b, facade_repeat]
export facade_a
