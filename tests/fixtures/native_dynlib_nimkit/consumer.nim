## A NimKit-style client. It compiles the generated bindings and the shared
## `agents` dependency, never the producer's application modules.
import bumpy
import agents
import stylevalues
import nimkit_abi

type
  Panel = ref object of View
    title: string
  FancyTable = ref object of TableView
    caption: string

proc describePanel(agent: DynamicAgent): string =
  "panel:" & Panel(agent).title

block hierarchy:
  let root = newView(rect(0, 0, 320, 200), "root")
  let panel = Panel(title: "inspector")
  panel.initViewFields(rect(0, 0, 100, 100), "panel")
  panel.implement("describe", describePanel)
  root.addSubview(panel)
  root.addSubview(newButton("OK"))

  # The library stores, returns and dispatches to the consumer's subclass.
  doAssert root.xSubviews[0] of Panel
  doAssert Panel(root.xSubviews[0]).title == "inspector"
  doAssert root.xSubviews[0].superview == root
  doAssert root.xSubviews[1] of Button and isButton(root.xSubviews[1])
  doAssert Button(root.xSubviews[1]).xTitle == "OK"
  doAssert describeTree(root) == "view:root;panel:inspector;button:OK"

  # Mirrored fields: imported types, sets of a moved enum, plain values.
  doAssert panel.xFrame == rect(0, 0, 100, 100)
  doAssert panel.xIdentifier == "panel"
  panel.xProps.incl vpOpaque
  doAssert isOpaque(panel)
  doAssert maxViews(panel) == 64

  # Private fields and fields of types only the producer declares stay opaque.
  static: doAssert not compiles(panel.xSuperview)
  static: doAssert not compiles(panel.xLayoutLimits)
  static: doAssert not compiles(panel.xNextResponder)

block table_defaults:
  # merenda's TableView defaults: a set of a reconstructed enum, an int and
  # an imported enum.
  let table = FancyTable(caption: "orders", xRowCount: 3)
  table.initViewFields(rect(0, 0, 200, 100), "fancy")
  doAssert table.xOptions == {tvoPointerRowHighlights, tvoFocusedRowHighlight}
  doAssert table.xHighlightedIndex == -1
  doAssert table.xTableRole == srTableView and table.xItemRole == srRowItem
  table.xSelected.value = newButton("Selected")
  doAssert table.xSelected.value.xTitle == "Selected"
  table.xOrder.value = byDate
  doAssert table.xOrder.value == byDate
  doAssert table.xEnabled
  doAssert table.xDuration == 0.5
  doAssert table.xCeiling == Inf
  doAssert highlightsRows(table) and tableRoleName(table) == "srTableView"
  doAssert isTable(table) and not isButton(table)
  table.enqueueReusable("cell", newView(rect(0, 0, 10, 10)))
  doAssert reuseCount(table) == 1
  table.action = "open"
  doAssert table.action == "open"

block producer_table:
  let table = newTableView(5)
  let asView: View = table
  doAssert asView of TableView and not (asView of FancyTable)
  doAssert TableView(asView).xRowCount == 5
  doAssert TableView(asView).xOptions == {tvoPointerRowHighlights, tvoFocusedRowHighlight}

block binding_scope:
  # An inferred stand-in whose private table holds a private Responder
  # subclass. The private types stay in the library.
  let scope = newBindingScope(BindingOptions(preview: true))
  doAssert bindingCount(scope) == 1
  let responder: Responder = scope
  doAssert responder of BindingScope

block private_table_instance:
  # A private subclass of an inferred stand-in, held in a private table that
  # only producer procs realize, stays in the library.
  let markdown = newMarkdownView()
  doAssert headingCount(markdown) == 1
  doAssert markdown.xSubviews.len == 1

block named_set_field:
  # A named set alias is spelled with the stand-in enum module.
  let view = newView(rect(0, 0, 1, 1))
  view.xAccessibilityTraits.incl atHeader
  doAssert atHeader in view.xAccessibilityTraits

block consumer_value_module:
  # Both imports refer to the same enum, object and named set declarations.
  let role: StyleRole = styleRole()
  let value = StyleInsets(amount: 4, role: role)
  doAssert styleAmount(value) == 4
  doAssert styleAmount() == DefaultInset
  doAssert role == srButton
  doAssert hasViewRole() and hasViewRole(StyleRoles({srView, srButton}))
  doAssert styleValue(StyleValue[int](value: 12)) == 12
  doAssert constantInset() == DefaultInset
  doAssert paginate() == 7
  doAssert paginate(initTextOptions(9)) == 9
  let view = newView(rect(0, 0, 1, 1))
  view.xStyle = value
  doAssert view.xStyle.amount == 4
  doAssert view.xStyleRoles == {srView}
  static: doAssert not compiles(unsupportedStyleDefault())
  doAssert unsupportedStyleDefault(6) == 6

block animations:
  # PauseAnimation is an inferred opaque subclass of the opaque Animation.
  let pause = newPauseAnimation(1.0)
  let animation: Animation = pause
  doAssert animation of PauseAnimation and isPause(animation)
  doAssert not toOpaque(animation, PauseAnimation).isNil
  start(animation)
  doAssert isRunning(animation)
  let delayed = newDelayedAnimation()
  doAssert delayed of DelayedAnimation
  doAssert not toOpaque(delayed, DelayedAnimation).isNil
  static:
    doAssert not declared(TimedAnimation)
    doAssert not declared(UnusedAnimation)
  # A generic type is exported through its named specialization.
  let faded: Animation = fadeTo(0.5)
  doAssert faded of FloatAnimation and not isPause(faded)
  # A routine with a typedesc parameter has no C entry point and stays in
  # the library; routines that instantiate it are exported.
  doAssert zeroAlpha() == 0
  static: doAssert not declared(zeroOf)

block qualifier_collisions:
  let animation = newPauseAnimation()
  doAssert modifierKey(animation) == ModifierKey.system
  doAssert modifierKey(animation, ModifierKey.system_Binny) == ModifierKey.system_Binny
  doAssert modifierKey(animation, ModifierKey.binny_Runtime) == ModifierKey.binny_Runtime
  doAssert chroma(ModifierKey.system) == ModifierKey.system
  doAssert missingAnimation()
  doAssert missingAnimation(nil)
  doAssert not missingAnimation(animation)
  doAssert defaultSentinels()
  let view = newView(rect(0, 0, 1, 1))
  doAssert view.xQualifier == FieldQualifier.bumpy
  view.xQualifier = FieldQualifier.agents
  doAssert view.xQualifier == FieldQualifier.agents

echo "nimkit consumer OK"

block bool_defaults_after_enum:
  doAssert roleFlags() == "srButton true false"
  doAssert roleFlags(srButton, false, true) == "srButton false true"
