import bumpy
import agents, controls, viewbase

type Button* = ref object of Control
  xTitle*: string

proc describeButton(agent: DynamicAgent): string =
  "button:" & Button(agent).xTitle

proc newButton*(title: string): Button =
  result = Button(xTitle: title)
  result.initViewFields(rect(0, 0, 80, 24), "button")
  result.implement("describe", describeButton)
