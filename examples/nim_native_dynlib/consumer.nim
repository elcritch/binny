import generated/producer_abi
import std/tables

echo "Producer says: ", message()

let values = [3, 5, 8]
doAssert sumNumbers(values) == 16

let spans = [NumberSpan(value: 13), NumberSpan(value: 21)]
doAssert sumSpans(spans) == 34
doAssert sumLabeledSpans([(NumberSpan(value: 5), "abc")]) == 8

let number: Number = 12
doAssert doubleNumber(number) == 24

let renders = Renders(layers: initOrderedTable[Number, RenderList]())
renders.layers[1.Number] = @["first"]
renders.layers[2.Number] = @["second", "third"]
doAssert 1.Number in renders.layers
doAssert renders.layers[2.Number] == @["second", "third"]
var visited: seq[(Number, RenderList)]
for key, value in renders.layers:
  visited.add (key, value)
doAssert visited == @[(1.Number, @["first"]), (2.Number, @["second", "third"])]
doAssert newRenders().layers.len == 0

let payload = newTextPayload("case object")
doAssert payload.kind == pkText
doAssert payload.text == "case object"
doAssert payloadDescription(payload) == "case object"

let derived = newDerived(12, "inherited")
doAssert derived.baseValue == 12
doAssert derived.detail == "inherited"
doAssert derivedDescription(derived) == "12:inherited"

let packed = newPacked(1, 0xAABBCCDD'u32)
doAssert packed.small == 1
doAssert packed.large == 0xAABBCCDD'u32

let imported = newImportedValue("other module")
doAssert imported.label == "other module"
doAssert importedLabel(imported) == "other module"

block customHooks:
  let original = newHooked(7)
  var copied: Hooked
  copied = original
  doAssert copied.value == 7
  doAssert hookedCopyCount() == 1

doAssert hookedDestroyCount() == 2

let moveOnly = newMoveOnly(9)
doAssert moveOnly.value == 9

let renderer = newRenderer("main")
doAssert renderer.name == "main"
doAssert renderer.size.x == 1
doAssert renderer.size.y == 2
doAssert renderer.child.label == "child"
doAssert describe(renderer) == "main:child"

renderer.name = "consumer"
renderer.child.label = "updated"
translate(renderer, Vec2(x: 3, y: 4))

doAssert renderer.name == "consumer"
doAssert renderer.size.x == 4
doAssert renderer.size.y == 6
doAssert describe(renderer) == "consumer:updated"

# Subclass producer classes. `Widget` is a configured stand-in and `Button`
# follows it, so both are real Nim types here without the producer's module.
type
  Toggle = ref object of Button
    on: bool

block subclasses:
  # Mirrored exported fields work in constructors and assignments.
  let toggle = Toggle(name: "power", title: "Power")
  toggle.title = "Power switch"
  toggle.on = true

  # The producer treats the consumer subclass as its own Button.
  click(toggle)
  doAssert isButton(toggle)
  doAssert clickCount(toggle) == 1
  doAssert pressedCount(toggle) == 1
  doAssert describeWidget(toggle) == "power [Power switch]"

  # Producer objects keep their runtime type, and downcasts are checked.
  let plain = newWidget("plain")
  let button: Widget = newButton("OK")
  doAssert button of Button and not (button of Toggle)
  doAssert Button(button).title == "OK"
  doAssertRaises(ObjectConversionDefect):
    discard Button(plain)

  # A subclass survives a round trip through the producer's storage.
  adopt(toggle)
  let returned = adoptedWidget(0)
  doAssert returned of Toggle and Toggle(returned).on
  releaseAdopted()

  # Limitation: private fields are opaque padding, as in a native build.
  static: doAssert not compiles(toggle.clicks)
  # Limitation: `Extent` is reconstructed in the bindings, which import the
  # stand-in, so the stand-in cannot spell it. Use the producer's accessors.
  static: doAssert not compiles(toggle.extent)
  toggle.widgetExtent = Extent(width: 40, height: 16)
  doAssert widgetExtent(toggle).width == 40
