## Widget classes that consumers subclass through generated stand-ins.
##
## The declarations stay in one ordinary module with their implementation.
## Only `Widget` is configured; `Button` follows it automatically.

type
  Extent* = object
    width*, height*: float32

  Widget* = ref object of RootObj
    name*: string ## Mirrored: consumers read, assign, and construct it.
    extent*: Extent ## Declared here, so the stand-in cannot spell it.
    clicks: int ## Private: opaque to consumers, as in a native build.

  Button* = ref object of Widget
    title*: string
    pressedCount: int

var adopted: seq[Widget]

proc newWidget*(name: string): Widget =
  Widget(name: name, extent: Extent(width: 10, height: 4))

proc newButton*(title: string): Button =
  Button(name: "button", title: title, extent: Extent(width: 80, height: 24))

proc click*(widget: Widget) =
  echo "clicking widget"
  inc widget.clicks
  if widget of Button:
    echo "widget is a button subclass!"
    inc Button(widget).pressedCount

proc clickCount*(widget: Widget): int =
  widget.clicks

proc pressedCount*(button: Button): int =
  button.pressedCount

proc widgetExtent*(widget: Widget): Extent =
  widget.extent

proc `widgetExtent=`*(widget: Widget, extent: Extent) =
  widget.extent = extent

proc isButton*(widget: Widget): bool =
  widget of Button

proc describeWidget*(widget: Widget): string =
  result = widget.name
  if widget of Button:
    result.add " [" & Button(widget).title & "]"

proc adopt*(widget: Widget) =
  ## The producer keeps the reference, whichever image created it.
  adopted.add widget

proc adoptedWidget*(index: int): Widget =
  adopted[index]

proc releaseAdopted*() =
  adopted.setLen 0
