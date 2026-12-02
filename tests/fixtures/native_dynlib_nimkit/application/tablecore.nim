import std/tables
import bumpy
import agents, stylevalues, tablebasics, controls, viewbase, buttons
export tablebasics

type TableOrder* = enum
  byName, byDate

type TableView* = ref object of Control
  xOptions*: set[TableViewOption] = {
    tvoPointerRowHighlights, tvoFocusedRowHighlight,
  }
  xHighlightedIndex*: int = -1
  xTableRole*: StyleRole = srTableView
  xItemRole*: StyleRole = srRowItem
  xRowCount*: int
  xSelected*: Selection[Button]
  xOrder*: Selection[TableOrder]
  xDuration*: float = defaultDuration()
  xCeiling*: float = Inf
  xPresentedRowIdentifiers*: seq[string]
  xReusableCellViews: Table[string, seq[View]]

proc newTableView*(rows: int): TableView =
  result = TableView(xRowCount: rows)
  result.initViewFields(rect(0, 0, 200, 100), "table")

proc reuseCount*(table: TableView): int =
  table.xReusableCellViews.len

proc enqueueReusable*(table: TableView, identifier: string, view: View) =
  table.xReusableCellViews.mgetOrPut(identifier, @[]).add view

proc highlightsRows*(table: TableView): bool =
  tvoPointerRowHighlights in table.xOptions

proc tableRoleName*(table: TableView): string =
  $table.xTableRole

proc isTable*(view: View): bool =
  view of TableView

proc isButton*(view: View): bool =
  view of Button
