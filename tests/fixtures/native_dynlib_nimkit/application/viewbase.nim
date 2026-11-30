## Declarations and implementation in one module, as merenda's viewbase.nim.
import bumpy, chroma
import agents, responders
export responders

type
  ViewProperty* = enum
    vpHidden
    vpOpaque

  AccessibilityTrait* = enum
    atButton
    atHeader

  AccessibilityTraits* = set[AccessibilityTrait]
    ## A named set, as merenda's core/types.nim declares it.

  LayoutLimits* = object
    maxViews*: Natural

  View* = ref object of Responder
    xTag*: int
    xIdentifier*: string
    xProps*: set[ViewProperty]
    xAccessibilityTraits*: AccessibilityTraits
    xFrame*: Rect
    xBackgroundColor*: Color
    xSubviews*: seq[View]
    xSuperview: View
    xLayoutLimits*: LayoutLimits

proc initViewFields*(view: View, frame: Rect, identifier = "") =
  view.xFrame = frame
  view.xIdentifier = identifier
  view.xLayoutLimits = LayoutLimits(maxViews: 64)

proc newView*(frame: Rect, identifier = ""): View =
  result = View()
  result.initViewFields(frame, identifier)

proc addSubview*(parent, child: View) =
  child.xSuperview = parent
  parent.xSubviews.add child

proc superview*(view: View): View =
  view.xSuperview

proc maxViews*(view: View): int =
  view.xLayoutLimits.maxViews

proc isOpaque*(view: View): bool =
  vpOpaque in view.xProps

proc describe*(view: View): string =
  ## Calls a subclass's attached implementation, as NimKit calls protocols.
  view.call("describe", "view:" & view.xIdentifier)

proc describeTree*(root: View): string =
  result = root.describe
  for child in root.xSubviews:
    result.add ";" & child.describeTree
