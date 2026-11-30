## A NimKit-style client. It compiles the generated bindings and the shared
## `agents` dependency, never the producer's application modules.
import bumpy
import agents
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
  doAssert table.xEnabled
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

echo "nimkit consumer OK"
