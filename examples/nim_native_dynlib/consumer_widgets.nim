## Included by `consumer.nim` when the C backend builds the widgets.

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
